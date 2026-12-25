import Combine
import os
import StagePaneCore
import SwiftUI

/// Owns the presentation ink for the current in-memory Stage session.
///
/// Strokes are deliberately not persisted. Both the private preview and the
/// public Stage observe the same normalized document, so changing either
/// window's size never changes where the ink appears.
@MainActor
final class StageAnnotationStore: ObservableObject {
    private static let maximumStrokes = 256
    private static let maximumPointsPerStroke = 4_096
    private static let maximumTotalPoints = 32_768
    private static let minimumPointDistance: CGFloat = 1.5
    // Projecting short strokes on demand costs less than retaining paths
    // through continuous resizing. Keep the active stroke uncached too.
    private static let minimumPointsToCache = 64
    private static let preferencesKey = "stage.inkPreferences"

    // Keep the mutable value local. Publishing the whole document makes
    // every append copy the current stroke even when no frame needs it.
    private(set) var document = StageAnnotationDocument()
    // Only finished strokes are immutable. Keep the same lifetime as the ink
    // so Undo, eviction and Clear also release its projected geometry.
    private(set) var finishedLines: [UUID: StageFinishedInkLine] = [:]
    // Reuse the same ObservableObject publisher as the tool preferences.
    // Only the overlay needs each point. Parent views need empty transitions.
    private lazy var documentWillChange = objectWillChange
    private let presence = CurrentValueSubject<Bool, Never>(false)
    var annotationPresence: AnyPublisher<Bool, Never> { presence.eraseToAnyPublisher() }

    @Published private(set) var preferences: StageInkPreferences
    @Published private(set) var isEraserAtCapacity = false

    private let defaults: UserDefaults
    private var activeStrokeID: UUID?
    private var lastCanvasPoint: CGPoint?
    private var totalPointCount = 0

    var isEmpty: Bool { document.strokes.isEmpty }
    var canUndo: Bool { !document.strokes.isEmpty }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.preferencesKey),
           let storedPreferences = try? JSONDecoder().decode(
               StageInkPreferences.self,
               from: data
           ) {
            preferences = storedPreferences
        } else {
            preferences = .defaultPreferences
        }
    }

    func selectTool(_ tool: StageInkTool) {
        updatePreferences(tool: tool)
    }

    func selectColor(_ colorPreset: StageInkColorPreset) {
        updatePreferences(colorPreset: colorPreset)
    }

    func setNormalizedWidth(_ normalizedWidth: Double) {
        updatePreferences(normalizedWidth: normalizedWidth)
    }

    func setEraserNormalizedWidth(_ normalizedWidth: Double) {
        updatePreferences(eraserNormalizedWidth: normalizedWidth)
    }

    @discardableResult
    func beginStroke(at location: CGPoint, canvasSize: CGSize) -> Bool {
        endStroke()
        // A rejected gesture must never evict existing ink at capacity.
        guard let point = StageAnnotationPoint(point: location, in: canvasSize) else {
            return false
        }
        if preferences.tool == .eraser {
            // Never evict the ink an eraser is meant to edit. At the hard
            // memory bound, ignore a new erase gesture rather than silently
            // changing the visible document before that gesture is recorded.
            guard document.containsInkStroke else { return false }
            guard document.strokes.count < Self.maximumStrokes,
                  totalPointCount < Self.maximumTotalPoints else {
                reportEraserCapacityIfNeeded()
                return false
            }
        }

        documentWillChange.send()
        if preferences.tool != .eraser {
            while document.strokes.count >= Self.maximumStrokes ||
                    totalPointCount >= Self.maximumTotalPoints,
                  let oldestStroke = document.strokes.first {
                totalPointCount = max(0, totalPointCount - oldestStroke.points.count)
                _ = document.removeStroke(oldestStroke.id)
                finishedLines[oldestStroke.id] = nil
            }
        }
        let strokeID = UUID()
        guard document.beginStroke(
            id: strokeID,
            at: point,
            kind: preferences.tool.strokeKind,
            style: preferences.style
        ) else { return false }
        totalPointCount += 1
        activeStrokeID = strokeID
        lastCanvasPoint = location
        if !presence.value { presence.send(true) }
        if isEraserAtCapacity { isEraserAtCapacity = false }
        return true
    }

    // Release the endpoint snapshot before appending, so the active stroke
    // can grow in place unless a renderer really holds an earlier frame.
    private func accepts(_ point: StageAnnotationPoint, for id: UUID) -> Bool {
        guard let stroke = document.strokes.last, stroke.id == id else { return false }
        return stroke.points.count < Self.maximumPointsPerStroke && stroke.points.last != point
    }

    func appendPoint(at location: CGPoint, canvasSize: CGSize) {
        guard let activeStrokeID, totalPointCount < Self.maximumTotalPoints,
              let point = StageAnnotationPoint(point: location, in: canvasSize),
              accepts(point, for: activeStrokeID) else { return }
        if let lastCanvasPoint {
            let distance = hypot(
                location.x - lastCanvasPoint.x,
                location.y - lastCanvasPoint.y
            )
            guard distance >= Self.minimumPointDistance else { return }
        }
        documentWillChange.send()
        if document.append(point, to: activeStrokeID) {
            totalPointCount += 1
            lastCanvasPoint = location
        }
    }

    func endStroke() {
        if let activeStrokeID, let stroke = document.strokes.last,
           stroke.id == activeStrokeID, stroke.points.count >= Self.minimumPointsToCache {
            finishedLines[activeStrokeID] = StageFinishedInkLine(stroke: stroke)
        }
        activeStrokeID = nil
        lastCanvasPoint = nil
    }

    func undo() {
        endStroke()
        guard let lastStroke = document.strokes.last else { return }
        documentWillChange.send()
        if document.removeStroke(lastStroke.id) {
            finishedLines[lastStroke.id] = nil
            totalPointCount = max(0, totalPointCount - lastStroke.points.count)
            if isEraserAtCapacity { isEraserAtCapacity = false }
            if isEmpty { presence.send(false) }
        }
    }

    func removeAll() {
        endStroke()
        guard !isEmpty else { return }
        documentWillChange.send()
        document.removeAll()
        finishedLines.removeAll()
        totalPointCount = 0
        if isEraserAtCapacity { isEraserAtCapacity = false }
        presence.send(false)
    }

    private func updatePreferences(
        tool: StageInkTool? = nil,
        colorPreset: StageInkColorPreset? = nil,
        normalizedWidth: Double? = nil,
        eraserNormalizedWidth: Double? = nil
    ) {
        endStroke()
        let updatedPreferences = StageInkPreferences(
            tool: tool ?? preferences.tool,
            colorPreset: colorPreset ?? preferences.colorPreset,
            normalizedWidth: normalizedWidth ?? preferences.normalizedWidth,
            eraserNormalizedWidth:
                eraserNormalizedWidth ?? preferences.eraserNormalizedWidth
        )
        guard updatedPreferences != preferences else { return }
        preferences = updatedPreferences
        if updatedPreferences.tool != .eraser, isEraserAtCapacity {
            isEraserAtCapacity = false
        }
        if let data = try? JSONEncoder().encode(updatedPreferences) {
            defaults.set(data, forKey: Self.preferencesKey)
        }
    }

    private func reportEraserCapacityIfNeeded() {
        guard !isEraserAtCapacity else { return }
        isEraserAtCapacity = true
        AccessibilityNotification.Announcement(L10n.text(
            "手書きの操作上限です。取り消すか、すべて消してから続けてください。",
            "The drawing action limit was reached. Undo or clear the drawing to continue."
        )).post()
    }
}

/// Preview and Stage can render on different queues. Share only immutable
/// paths at the exact canvas size. A miss builds outside the lock so the
/// other canvas can draw while this one resizes.
final class StageFinishedInkLine: Sendable {
    private let stroke: StageAnnotationStroke
    // A resize on one canvas should not keep evicting the other canvas.
    // Keep two exact sizes and replace whichever was used less recently.
    struct Paths {
        private var first: (size: CGSize, path: Path)?
        private var second: (size: CGSize, path: Path)?
        private var replaceFirst = true

        mutating func path(in size: CGSize) -> Path? {
            if let first, first.size == size {
                replaceFirst = false
                return first.path
            }
            if let second, second.size == size {
                replaceFirst = true
                return second.path
            }
            return nil
        }

        mutating func insert(_ path: Path, in size: CGSize) {
            // Another renderer can finish the same projection while the lock is released.
            guard self.path(in: size) == nil else { return }
            if replaceFirst {
                first = (size, path)
            } else {
                second = (size, path)
            }
            replaceFirst.toggle()
        }
    }

    private let paths = OSAllocatedUnfairLock(initialState: Paths())

    init(stroke: StageAnnotationStroke) {
        self.stroke = stroke
    }

    func line(in size: CGSize, using builder: inout StageAnnotationPathBuilder) -> Path? {
        if let hit = paths.withLock({ $0.path(in: size) }) { return hit }
        guard let line = builder.line(for: stroke, in: size) else { return nil }
        paths.withLock { $0.insert(line, in: size) }
        return line
    }
}

/// One scratch buffer per canvas draw. Project directly at the destination
/// size so resizing never scales a path rounded for a different canvas.
struct StageAnnotationPathBuilder {
    private var projected: [CGPoint] = []

    mutating func line(for stroke: StageAnnotationStroke, in size: CGSize) -> Path? {
        guard stroke.points.count > 1,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        projected.removeAll(keepingCapacity: true)
        projected.reserveCapacity(stroke.points.count)
        for point in stroke.points {
            projected.append(CGPoint(x: size.width * point.x, y: size.height * point.y))
        }
        var path = Path()
        path.addLines(projected)
        return path
    }
}

/// Read-only vector ink shared by the private preview and public Stage.
struct StageAnnotationOverlay: View {
    @ObservedObject var store: StageAnnotationStore

    var body: some View {
        // Give the asynchronous renderer one immutable, ordered frame.
        let strokes = store.document.strokes
        let finishedLines = store.finishedLines
        Canvas(rendersAsynchronously: true) { context, size in
            guard !strokes.isEmpty else { return }
            // All annotation actions share one isolated layer. Destination-out
            // therefore subtracts only earlier ink in this document, never the
            // captured source, Stage background, watermark, or pointer.
            context.drawLayer { annotationLayer in
                var builder = StageAnnotationPathBuilder()
                for stroke in strokes {
                    guard let lineWidth = stroke.style.lineWidth(in: size) else { continue }
                    var strokeContext = annotationLayer
                    let color: Color
                    switch stroke.kind {
                    case .ink:
                        strokeContext.blendMode = .normal
                        color = Color(
                            red: stroke.style.color.red,
                            green: stroke.style.color.green,
                            blue: stroke.style.color.blue,
                            opacity: stroke.style.color.alpha
                        )
                    case .eraser:
                        strokeContext.blendMode = .destinationOut
                        color = .white
                    }

                    if stroke.points.count == 1,
                       let firstPoint = stroke.points.first?.point(in: size) {
                        let radius = lineWidth / 2
                        strokeContext.fill(
                            Path(ellipseIn: CGRect(
                                x: firstPoint.x - radius,
                                y: firstPoint.y - radius,
                                width: lineWidth,
                                height: lineWidth
                            )),
                            with: .color(color)
                        )
                        continue
                    }

                    let finished = finishedLines[stroke.id]?.line(in: size, using: &builder)
                    guard let path = finished ?? builder.line(for: stroke, in: size) else { continue }
                    strokeContext.stroke(
                        path,
                        with: .color(color),
                        style: StrokeStyle(
                            lineWidth: lineWidth,
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
