import AppKit
import StagePaneCore
import SwiftUI

/// Read-only artwork shared by Preview and Audience. Input stays in Workspace.
struct StageMagnifierOverlay: View {
    let entries: [StageCompositeEntry]
    let theme: StageTheme
    @ObservedObject var annotations: StageAnnotationStore
    let position: CGPoint?
    var magnification: Double = 2

    var body: some View {
        GeometryReader { proxy in
            if let position,
               let geometry = StageMagnifierGeometry(
                canvasSize: proxy.size,
                normalizedPosition: position,
                magnification: magnification
               ) {
                ZStack(alignment: .topLeading) {
                    magnifiedCanvas(geometry) {
                        StageBackground(theme: theme)
                    }
                    StageMagnifierSources(entries: entries, geometry: geometry)
                        .frame(
                            width: geometry.lensFrame.width,
                            height: geometry.lensFrame.height
                        )
                    magnifiedCanvas(geometry) {
                        StageAnnotationOverlay(store: annotations)
                    }
                }
                .frame(
                    width: geometry.lensFrame.width,
                    height: geometry.lensFrame.height,
                    alignment: .topLeading
                )
                .background(StageBackground(theme: theme))
                .clipShape(Circle())
                .overlay {
                    Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2)
                }
                .shadow(color: .black.opacity(0.35), radius: 7, y: 3)
                .position(x: geometry.lensFrame.midX, y: geometry.lensFrame.midY)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func magnifiedCanvas<Content: View>(
        _ geometry: StageMagnifierGeometry,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(width: geometry.canvasSize.width, height: geometry.canvasSize.height)
            .clipped()
            .scaleEffect(geometry.magnification, anchor: .topLeading)
            .offset(
                x: -geometry.sampledStageRect.minX * geometry.magnification,
                y: -geometry.sampledStageRect.minY * geometry.magnification
            )
            .frame(
                width: geometry.lensFrame.width,
                height: geometry.lensFrame.height,
                alignment: .topLeading
            )
            .clipped()
    }
}

private struct StageMagnifierSources: NSViewRepresentable {
    let entries: [StageCompositeEntry]
    let geometry: StageMagnifierGeometry

    func makeNSView(context: Context) -> StageMagnifierSourcesNSView {
        let view = StageMagnifierSourcesNSView()
        view.update(entries: entries, geometry: geometry)
        return view
    }

    func updateNSView(_ nsView: StageMagnifierSourcesNSView, context: Context) {
        nsView.update(entries: entries, geometry: geometry)
    }

    static func dismantleNSView(_ nsView: StageMagnifierSourcesNSView, coordinator: ()) {
        nsView.stop()
    }
}

/// Separate bitmap layers leave each zero-copy video layer with its one owner.
/// Normal backing layers also participate in the existing Audience PNG path.
final class StageMagnifierSourcesNSView: NSView {
    /// A layer, its one reusable patch and the observer that invalidates both
    /// always belong to the same renderer, even when a source ID is reused.
    @MainActor
    private final class Registration {
        let renderer: SampleBufferRenderer
        let layer = CALayer()
        private var observerID: UUID?
        private(set) var patch: SourceMagnifierSnapshot?

        init(renderer: SampleBufferRenderer) {
            self.renderer = renderer
            layer.suppressImplicitPresentationActions()
            layer.contentsGravity = .resize
            observerID = renderer.addPresentationGeometryObserver { [weak self] _ in
                // This includes a new frame awaiting layout acknowledgement.
                self?.clear()
            }
        }

        deinit {
            if let observerID { renderer.removePresentationGeometryObserver(observerID) }
        }

        func clear() {
            guard patch != nil else { return }
            layer.contents = nil
            patch = nil
        }

        func display(_ snapshot: SourceMagnifierSnapshot, height: CGFloat) {
            let target = CGRect(
                x: snapshot.frame.minX,
                y: height - snapshot.frame.maxY,
                width: snapshot.frame.width,
                height: snapshot.frame.height
            )
            if layer.frame != target { layer.frame = target }
            if patch?.bitmap.image !== snapshot.bitmap.image {
                layer.contents = snapshot.bitmap.image
            }
            patch = snapshot
        }
    }

    private(set) var snapshotLayoutRevision: UInt64 = 0
    private var entries: [StageCompositeEntry] = []
    private var geometry: StageMagnifierGeometry?
    private var registrations: [StageSourceID: Registration] = [:]
    private struct Sample {
        let registration: Registration
        let frame: CGRect
        let crop: NormalizedSourceRect
    }

    private var samples: [Sample] = []
    private var refreshTimer: Timer?
    var isRefreshing: Bool { refreshTimer != nil }

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let backingLayer = CALayer()
        backingLayer.suppressImplicitPresentationActions()
        backingLayer.backgroundColor = NSColor.clear.cgColor
        backingLayer.masksToBounds = true
        layer = backingLayer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(entries: [StageCompositeEntry], geometry: StageMagnifierGeometry) {
        // Moving the lens does not change the registration or stacking order.
        // Always refresh the frame so new pixels and revocations still apply.
        var hierarchyChanged = self.entries.count != entries.count
        var layoutChanged = self.geometry != geometry
        if !hierarchyChanged {
            for index in entries.indices {
                let old = self.entries[index], new = entries[index]
                guard old.id == new.id, old.renderer === new.renderer else {
                    hierarchyChanged = true
                    break
                }
                if !layoutChanged, !old.hasSamePlacement(as: new) { layoutChanged = true }
            }
        }
        guard hierarchyChanged || layoutChanged else {
            refreshFrames()
            return
        }
        if StageWindowSnapshotter.isComposing { snapshotLayoutRevision &+= 1 }
        self.entries = entries
        self.geometry = geometry
        if hierarchyChanged {
            let wantedIDs = Set(entries.map(\.id))
            for id in Array(registrations.keys) where !wantedIDs.contains(id) {
                removeSource(id)
            }
            for entry in entries {
                if let old = registrations[entry.id], old.renderer !== entry.renderer {
                    removeSource(entry.id)
                }
                if registrations[entry.id] == nil {
                    registrations[entry.id] = Registration(renderer: entry.renderer)
                }
            }
            layer?.sublayers = entries.compactMap { registrations[$0.id]?.layer }
        }
        // Only a layout change can move a visible tile into the lens.
        // Keep intersecting tiles even if they have no usable pixels yet.
        samples.removeAll(keepingCapacity: true)
        for entry in entries {
            guard let registration = registrations[entry.id] else { continue }
            let frame = CGRect(
                x: CGFloat(entry.frame.x) * geometry.canvasSize.width,
                y: CGFloat(entry.frame.y) * geometry.canvasSize.height,
                width: CGFloat(entry.frame.width) * geometry.canvasSize.width,
                height: CGFloat(entry.frame.height) * geometry.canvasSize.height
            )
            guard entry.isVisible, geometry.sampledStageRect.intersects(frame) else {
                registration.clear()
                continue
            }
            samples.append(Sample(registration: registration, frame: frame, crop: entry.sourceCrop))
        }
        refreshFrames()
    }

    override func layout() {
        super.layout()
        refreshFrames()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            stopRefreshing()
            clearPatches()
            return
        }
        refreshFrames()
    }

    private func startRefreshingIfNeeded() {
        guard refreshTimer == nil, window != nil else { return }
        let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                guard self.window?.isVisible == true else { return }
                self.refreshFrames()
            }
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    func stop() {
        snapshotLayoutRevision &+= 1
        stopRefreshing()
        samples.removeAll()
        for id in Array(registrations.keys) {
            removeSource(id)
        }
        entries.removeAll()
        geometry = nil
    }

    /// The exporter holds these authorizations through the PNG encode, even
    /// if the lens and canvas are updating their source lists separately.
    var installedBitmaps: [SourceBitmapSnapshot] {
        samples.compactMap { $0.registration.patch?.bitmap }
    }

    /// May also be called synchronously by the Audience snapshotter before
    /// caching the view to avoid waiting for the next animation refresh.
    func refreshFrames() {
        let bounds = self.bounds
        guard let geometry, !samples.isEmpty, bounds.width > 0, bounds.height > 0 else {
            stopRefreshing()
            clearPatches()
            return
        }
        startRefreshingIfNeeded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let backingScale = window?.backingScaleFactor ?? 2
        for sample in samples {
            let registration = sample.registration
            guard let snapshot = registration.renderer.makeMagnifierSnapshot(
                    sourceCrop: sample.crop,
                    destinationFrame: sample.frame,
                    magnifier: geometry,
                    backingScale: backingScale,
                    reusing: registration.patch
                  ) else {
                registration.clear()
                continue
            }
            registration.display(snapshot, height: bounds.height)
        }
    }

    private func clearPatches() {
        for registration in registrations.values { registration.clear() }
    }

    private func removeSource(_ id: StageSourceID) {
        if let registration = registrations.removeValue(forKey: id) {
            registration.clear()
            registration.layer.removeFromSuperlayer()
        }
    }
}
