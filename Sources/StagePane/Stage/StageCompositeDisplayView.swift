import AppKit
import StagePaneCore
import SwiftUI

struct StageCompositeEntry: Identifiable {
    let id: StageSourceID
    let frame: NormalizedStageRect
    let sourceCrop: NormalizedSourceRect
    /// Keeps a transparent logical layer in z-order while its capture pixels
    /// are paused or awaiting a fresh presentation frame.
    let isVisible: Bool
    let renderer: SampleBufferRenderer
}

struct StageCompositeDisplayView: NSViewRepresentable {
    let entries: [StageCompositeEntry]

    func makeNSView(context: Context) -> StageCompositeNSView {
        let view = StageCompositeNSView()
        view.update(entries: entries)
        return view
    }

    func updateNSView(_ nsView: StageCompositeNSView, context: Context) {
        nsView.update(entries: entries)
    }
}

final class StageCompositeNSView: NSView {
    private var sourceViews: [StageSourceID: CroppedSampleBufferNSView] = [:]
    private var sourceOrder: [StageSourceID] = []
    private var sourceFrames: [StageSourceID: NormalizedStageRect] = [:]

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Layer-hosting, therefore delegate-less: see
        // `suppressImplicitPresentationActions()`. Without it, removing one
        // source view cross-fades the entire Stage picture, and hiding a child
        // fades this composite as well as the child.
        let backingLayer = CALayer()
        backingLayer.suppressImplicitPresentationActions()
        layer = backingLayer
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(entries: [StageCompositeEntry]) {
        // This view owns the subview order. Reconcile the hierarchy only on
        // membership or z-order changes, without asking AppKit for a new
        // subviews array on every geometry or visibility update.
        let orderChanged = !sourceOrder.elementsEqual(entries) { $0 == $1.id }
        if orderChanged {
            // Disable the previous pointer before a new top layer can own it.
            if let previousOwner = sourceOrder.last, previousOwner != entries.last?.id {
                sourceViews[previousOwner]?.setPointerOverlayEnabled(false)
            }
            sourceOrder = entries.map(\.id)
            let wantedIDs = Set(sourceOrder)
            let removedIDs = sourceViews.keys.filter { !wantedIDs.contains($0) }
            for sourceID in removedIDs {
                sourceViews.removeValue(forKey: sourceID)?.removeFromSuperview()
                sourceFrames.removeValue(forKey: sourceID)
            }
        }

        var previousView: NSView?
        for entry in entries {
            let sourceView: CroppedSampleBufferNSView
            if let existing = sourceViews[entry.id] {
                sourceView = existing
            } else {
                sourceView = CroppedSampleBufferNSView(renderer: entry.renderer)
                sourceViews[entry.id] = sourceView
            }
            sourceFrames[entry.id] = entry.frame
            // A ready renderer may already have delivered its geometry while
            // the new crop wrapper still had zero bounds. Commit placement,
            // crop, and media-layer geometry together instead of waiting for
            // another AppKit layout (which may only arrive on window resize).
            sourceView.update(
                frame: sourceFrame(for: entry.frame),
                sourceCrop: entry.sourceCrop
            )
            sourceView.isHidden = !entry.isVisible

            if orderChanged {
                if let previousView {
                    addSubview(sourceView, positioned: .above, relativeTo: previousView)
                } else {
                    addSubview(sourceView, positioned: .below, relativeTo: nil)
                }
                previousView = sourceView
            }
        }
        if orderChanged, let pointerSourceID = sourceOrder.last {
            sourceViews[pointerSourceID]?.setPointerOverlayEnabled(true)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        for (sourceID, sourceView) in sourceViews {
            guard let normalized = sourceFrames[sourceID] else { continue }
            sourceView.updateFrame(sourceFrame(for: normalized))
        }
    }

    private func sourceFrame(for normalized: NormalizedStageRect) -> CGRect {
        CGRect(
            x: bounds.width * CGFloat(normalized.x),
            y: bounds.height * CGFloat(normalized.y),
            width: bounds.width * CGFloat(normalized.width),
            height: bounds.height * CGFloat(normalized.height)
        )
    }
}

/// Clips a complete picker-authorized source view to one local composition
/// region. The child view remains the owner of video, pointer, and bitmap
/// snapshot artwork, so every audience-facing path shares the same crop.
final class CroppedSampleBufferNSView: NSView {
    private let renderer: SampleBufferRenderer
    private let sourceView: SampleBufferNSView
    private var sourceCrop = NormalizedSourceRect.fullSource
    private var presentationGeometry: SourcePresentationGeometry?
    private var presentationRevision: UInt64?
    private var presentationGeometryObserverID: UUID?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    init(renderer: SampleBufferRenderer) {
        self.renderer = renderer
        self.sourceView = SampleBufferNSView(renderer: renderer)
        super.init(frame: .zero)
        wantsLayer = true
        // Layer-hosting, therefore delegate-less: see
        // `suppressImplicitPresentationActions()`. This is the parent of every
        // fail-closed hide and of the reveal that follows
        // `synchronizePresentationLayoutBeforeReveal()`, so an implicit
        // cross-fade here is exactly the flash the reveal path is built to
        // avoid.
        let backingLayer = CALayer()
        backingLayer.suppressImplicitPresentationActions()
        layer = backingLayer
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        addSubview(sourceView)
        presentationGeometryObserverID = renderer.addPresentationGeometryObserver {
            [weak self] update in
            self?.presentationGeometryDidChange(update)
        }
    }

    deinit {
        if let presentationGeometryObserverID {
            renderer.removePresentationGeometryObserver(presentationGeometryObserverID)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(sourceCrop: NormalizedSourceRect) {
        self.sourceCrop = sourceCrop
        applyPresentationLayout(using: presentationGeometry)
        needsLayout = true
    }

    func update(frame: CGRect, sourceCrop: NormalizedSourceRect) {
        self.sourceCrop = sourceCrop
        updateFrame(frame)
    }

    /// Synchronize the inner video/mask even when AppKit skips layout for a
    /// hidden or unchanged-size child. No recursive layout pass is needed.
    func updateFrame(_ frame: CGRect) {
        self.frame = frame
        applyPresentationLayout(using: presentationGeometry)
        needsLayout = true
    }

    func setPointerOverlayEnabled(_ enabled: Bool) {
        sourceView.setPointerOverlayEnabled(enabled)
    }

    /// Produces and installs screenshots through the same crop wrapper used by
    /// the live Stage. A non-full crop is not exportable until the retained
    /// pixel buffer has matching presentation geometry; returning nil preserves
    /// the snapshotter's existing complete-frame requirement.
    func makeBitmapSnapshotImage() -> CGImage? {
        makeBitmapSnapshot()?.image
    }

    func makeBitmapSnapshot() -> SourceBitmapSnapshot? {
        guard let snapshot = sourceView.makeBitmapSnapshot(),
              !sourceView.isHidden else { return nil }
        return snapshot
    }

    func installBitmapSnapshotImage(
        _ image: CGImage
    ) -> SampleBufferBitmapSnapshotLayerState? {
        sourceView.installBitmapSnapshotImage(image)
    }

    override func layout() {
        super.layout()
        applyPresentationLayout(using: presentationGeometry)
    }

    /// Called synchronously while the Audience snapshotter holds a pixel buffer
    /// and geometry copied from the same renderer lock. Applying the frame
    /// directly avoids a later layout query racing ahead to a newer IOSurface.
    func synchronizeSnapshotGeometry(_ geometry: SourcePresentationGeometry?) {
        presentationGeometry = geometry
        applyPresentationLayout(using: geometry)
    }

    private func applyPresentationLayout(
        using presentationGeometry: SourcePresentationGeometry?
    ) {
        guard let presentationGeometry else {
            sourceView.frame = bounds
            // A geometry transition suppresses full-source and cropped views
            // alike. Revealing even an identity crop before its MainActor
            // acknowledgement could expose a newly enqueued padded IOSurface
            // through layout retained from the previous accepted frame.
            sourceView.isHidden = true
            sourceView.setVisibleSurfaceCrop(nil)
            return
        }

        guard let frame = SourceCropProjection.sourceFrame(
            presentation: presentationGeometry,
            sourceCrop: sourceCrop,
            destinationSize: bounds.size
        ), let surfaceCrop = SourceCropProjection.surfaceCropRect(
            presentation: presentationGeometry,
            sourceCrop: sourceCrop
        ) else {
            sourceView.isHidden = true
            sourceView.setVisibleSurfaceCrop(nil)
            sourceView.frame = bounds
            return
        }

        sourceView.frame = frame
        sourceView.setVisibleSurfaceCrop(surfaceCrop)
        // A presentation acknowledgement may let the renderer enqueue its
        // IOSurface immediately after this MainActor callback. Synchronize the
        // media-layer bounds while the child is still hidden so a first frame
        // or a surface-size transition cannot be revealed through a stale
        // zero/previous display-layer frame.
        sourceView.synchronizePresentationLayoutBeforeReveal()
        sourceView.isHidden = false
    }

    private func presentationGeometryDidChange(
        _ update: PresentationGeometryUpdate
    ) {
        if let presentationRevision,
           update.revision < presentationRevision { return }
        presentationRevision = update.revision
        presentationGeometry = update.geometry
        applyPresentationLayout(using: update.geometry)
        needsLayout = true
    }
}
