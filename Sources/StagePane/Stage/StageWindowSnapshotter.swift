import AppKit
import QuartzCore
import StagePaneCore

enum StageWindowSnapshotError: LocalizedError, Equatable {
    case missingContentView
    case invalidContentBounds
    case sourceFrameUnavailable(index: Int)
    case magnifierFrameUnavailable
    case sourceBackingLayerUnavailable(index: Int)
    case bitmapAllocationFailed
    case imageEncodingFailed

    var errorDescription: String? {
        switch self {
        case .missingContentView:
            "The Stage window has no content to capture."
        case .invalidContentBounds:
            "The Stage must have a visible, nonzero canvas size before taking a screenshot."
        case let .sourceFrameUnavailable(index):
            "Stage source \(index + 1) does not have a complete frame yet."
        case .magnifierFrameUnavailable:
            L10n.text(
                "画像の作成中に拡大鏡の映像が切り替わりました。",
                "The magnified source changed during capture."
            )
        case let .sourceBackingLayerUnavailable(index):
            "Stage source \(index + 1) is not ready to render a screenshot."
        case .bitmapAllocationFailed:
            "The Stage screenshot bitmap could not be allocated."
        case .imageEncodingFailed:
            "The Stage screenshot could not be encoded as PNG."
        }
    }
}

/// Only the encoded frame and its dimensions need to survive while
/// the user chooses a destination. Do not keep the raw canvas alive.
struct StageSnapshot: Sendable {
    let pngData: Data
    let pixelWidth: Int
    let pixelHeight: Int

    func writePNG(to url: URL) throws {
        try pngData.write(to: url, options: .atomic)
    }

    /// Places the lossless PNG itself on the pasteboard instead of asking
    /// AppKit to re-encode an `NSImage` as TIFF.
    @MainActor
    @discardableResult
    func copyPNG(to pasteboard: NSPasteboard = .general) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(pngData, forType: .png) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
}

/// Captures only the Stage window's content view, excluding window chrome and
/// every private editor/control surface.
///
/// `NSView.cacheDisplay(in:to:)` includes the SwiftUI artwork, annotations,
/// watermark, curtain, safe-area guide, and pointer layer, but it cannot
/// rasterize `AVSampleBufferDisplayLayer`. For the duration of this one
/// synchronous main-actor call, each media layer is hidden (never removed) and
/// its already-authorized latest frame is installed as immutable backing-layer
/// contents. Every layer mutation is restored in `defer` before the main actor
/// can process another event.
@MainActor
enum StageWindowSnapshotter {
    /// Reentrant layout updates only need to track revisions during synchronous
    /// composition. Normal live lens motion should do no extra comparisons.
    private(set) static var isComposing = false

    static func capture(
        window: NSWindow,
        outputSize: StageSnapshotSize? = nil
    ) throws -> StageSnapshot {
        guard let contentView = window.contentView else {
            throw StageWindowSnapshotError.missingContentView
        }
        return try capture(contentView: contentView, outputSize: outputSize)
    }

    static func capture(
        contentView: NSView,
        outputSize: StageSnapshotSize? = nil
    ) throws -> StageSnapshot {
        // A modal save panel can keep the outer AppKit event alive. Drain
        // temporary bitmap and layer objects before entering that run loop.
        try autoreleasepool {
            try render(contentView: contentView, outputSize: outputSize)
        }
    }

    private static func render(
        contentView: NSView,
        outputSize: StageSnapshotSize?
    ) throws -> StageSnapshot {
        contentView.layoutSubtreeIfNeeded()
        contentView.displayIfNeeded()

        let bounds = contentView.bounds
        guard bounds.width.isFinite,
              bounds.height.isFinite,
              bounds.width > 0,
              bounds.height > 0 else {
            throw StageWindowSnapshotError.invalidContentBounds
        }

        let alreadyComposing = isComposing
        isComposing = true
        defer { isComposing = alreadyComposing }
        let scene = visibleSources(in: contentView)
        let sourceSnapshots = try scene.tiles.enumerated().map { index, tile in
            guard let snapshot = tile.view.makeBitmapSnapshot() else {
                throw StageWindowSnapshotError.sourceFrameUnavailable(index: index)
            }
            return snapshot
        }
        var lensSnapshots: [SourceBitmapSnapshot] = []
        for lens in scene.lenses {
            lens.view.refreshFrames()
            lensSnapshots.append(contentsOf: lens.view.installedBitmaps)
        }

        let bitmap: NSBitmapImageRep
        do {
            var restorationStates: [SampleBufferBitmapSnapshotLayerState] = []
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer {
                for state in restorationStates.reversed() {
                    state.restore()
                }
                CATransaction.commit()
            }

            for (index, pair) in zip(scene.tiles, sourceSnapshots).enumerated() {
                guard pair.1.isStillAuthorized else {
                    throw StageWindowSnapshotError.sourceFrameUnavailable(index: index)
                }
                guard let state = pair.0.view.installBitmapSnapshotImage(pair.1.image) else {
                    throw StageWindowSnapshotError.sourceBackingLayerUnavailable(
                        index: index
                    )
                }
                restorationStates.append(state)
            }

            bitmap = try makeBitmap(
                for: contentView,
                bounds: bounds,
                outputSize: outputSize
            )
            contentView.cacheDisplay(in: bounds, to: bitmap)
            for (index, state) in restorationStates.enumerated() where !state.hasOriginalClip {
                throw StageWindowSnapshotError.sourceFrameUnavailable(index: index)
            }
        }

        guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
            throw StageWindowSnapshotError.imageEncodingFailed
        }
        // Conversion, composition, and encoding can overlap a render-queue
        // permission/source boundary. Reject the entire in-progress export if
        // any captured source was revoked, including one converted before a
        // later source. A successfully returned PNG remains the user's explicit
        // snapshot and is independent of subsequent live capture changes.
        // The same live renderer may now have a different crop or appear
        // under a different lens. Confirm placement and order as well.
        let current = visibleSources(in: contentView)
        for (index, snapshot) in sourceSnapshots.enumerated() {
            guard current.tiles.indices.contains(index),
                  current.tiles[index] == scene.tiles[index],
                  current.tiles[index].view.isCurrentSnapshotSource,
                  snapshot.isStillAuthorized else {
                throw StageWindowSnapshotError.sourceFrameUnavailable(index: index)
            }
        }
        guard current.tiles.count == scene.tiles.count else {
            throw StageWindowSnapshotError.sourceFrameUnavailable(index: scene.tiles.count)
        }
        guard current.lenses == scene.lenses,
              lensSnapshots.allSatisfy({ $0.isStillAuthorized }) else {
            throw StageWindowSnapshotError.magnifierFrameUnavailable
        }
        return StageSnapshot(
            pngData: pngData,
            pixelWidth: bitmap.pixelsWide,
            pixelHeight: bitmap.pixelsHigh
        )
    }

    private static func makeBitmap(
        for contentView: NSView,
        bounds: CGRect,
        outputSize: StageSnapshotSize?
    ) throws -> NSBitmapImageRep {
        if let outputSize {
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: outputSize.width,
                pixelsHigh: outputSize.height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                throw StageWindowSnapshotError.bitmapAllocationFailed
            }
            bitmap.size = bounds.size
            return bitmap
        }

        guard let bitmap = contentView.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw StageWindowSnapshotError.bitmapAllocationFailed
        }
        return bitmap
    }

    /// Hold the actual views through encoding, so a new view cannot reuse the
    /// identity of a removed one. Compare placement in canvas coordinates to
    /// catch parent layout changes even when the immediate frame is unchanged.
    private struct Placement<View: NSView>: Equatable {
        let view: View
        let revision: UInt64
        let bounds: CGRect
        let canvasFrame: CGRect

        @MainActor
        init(_ view: View, revision: UInt64, canvas: NSView) {
            self.view = view
            self.revision = revision
            self.bounds = view.bounds
            self.canvasFrame = view.convert(view.bounds, to: canvas)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.view === rhs.view && lhs.revision == rhs.revision &&
                lhs.bounds == rhs.bounds && lhs.canvasFrame == rhs.canvasFrame
        }
    }

    private struct VisibleSources {
        var tiles: [Placement<CroppedSampleBufferNSView>] = []
        var lenses: [Placement<StageMagnifierSourcesNSView>] = []
    }

    /// A cropped tile deliberately hides its child while exact accepted-frame
    /// geometry is unavailable. Still include the tile so an incomplete source
    /// fails export. Collect lens hosts in the same pass, including empty lenses
    /// that could gain a source during composition.
    private static func visibleSources(in root: NSView) -> VisibleSources {
        var result = VisibleSources()
        guard !root.isHiddenOrHasHiddenAncestor else { return result }
        func visit(_ view: NSView) {
            guard !view.isHidden else { return }
            if let tile = view as? CroppedSampleBufferNSView {
                if tile.alphaValue > 0, tile.bounds.width > 0, tile.bounds.height > 0 {
                    result.tiles.append(Placement(
                        tile, revision: tile.snapshotLayoutRevision, canvas: root
                    ))
                }
                return
            }
            if let lens = view as? StageMagnifierSourcesNSView {
                result.lenses.append(Placement(
                    lens, revision: lens.snapshotLayoutRevision, canvas: root
                ))
            }
            for child in view.subviews { visit(child) }
        }
        visit(root)
        return result
    }
}
