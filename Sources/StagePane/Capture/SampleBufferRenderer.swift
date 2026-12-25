import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import OSLog
import QuartzCore
import ScreenCaptureKit
import StagePaneCore

/// One decoder reset per continuous run of complete frames that the
/// renderer refuses to accept. Quiet sources and a single pending frame
/// cannot trigger this policy. A successful enqueue or invalidation resets it.
struct RendererBackpressure {
    private static let maximumFrameGap: TimeInterval = 0.5
    private static let stallDuration: TimeInterval = 1
    private var first: TimeInterval?
    private var last: TimeInterval?
    private var requested = false

    mutating func shouldRecover(at now: TimeInterval) -> Bool {
        guard !requested, now.isFinite else { return false }
        defer { last = now }
        guard let first, let last, now >= last, now - last <= Self.maximumFrameGap else {
            self.first = now
            return false
        }
        guard now - first >= Self.stallDuration else { return false }
        requested = true
        return true
    }
}

/// Counts only local pipeline activity; never includes source pixels or names.
struct CaptureRendererProgressSnapshot: Sendable {
    let completeFrames: UInt64
    let idleFrames: UInt64
    let enqueuedFrames: UInt64
    let recoveryFlushes: UInt64
    let hasPendingFrame: Bool
    let isRecovering: Bool
    let isFlushingPresentation: Bool
    let isReadyForMoreMediaData: Bool
}

/// A converted source image remains usable only while its presentation is
/// authorized. The export checks this again after assembling all source images;
/// ordinary newer frames with unchanged presentation do not revoke it.
struct SourceBitmapSnapshot {
    let image: CGImage
    fileprivate let remainsAuthorized: @Sendable () -> Bool

    var isStillAuthorized: Bool { remainsAuthorized() }
}

/// The current display patch only. It shares the immutable image with the
/// lens layer and holds no reference to the original capture buffer.
struct SourceMagnifierSnapshot {
    let bitmap: SourceBitmapSnapshot
    fileprivate let renderer: ObjectIdentifier
    fileprivate let frameNumber: UInt64
    fileprivate let projection: StageMagnifierSourceProjection
    fileprivate let outputSize: CGSize

    var frame: CGRect { projection.lensRect }
}

private typealias PointerAvailabilityHandler = @MainActor @Sendable () -> Void

/// A monotonic presentation state delivered to AppKit consumers. Geometry is
/// nil while the renderer is intentionally fail-closed. Consumers retain the
/// revision so a delayed MainActor task from an older frame cannot make a
/// source visible again after a newer suppression boundary.
struct PresentationGeometryUpdate: Sendable {
    let revision: UInt64
    let geometry: SourcePresentationGeometry?
}

typealias PresentationGeometryHandler = @MainActor @Sendable (
    PresentationGeometryUpdate
) -> Void

/// Core Animation's default implicit actions must never run on a Stage layer.
///
/// Every Stage view assigns its own backing layer (`wantsLayer = true` followed
/// by `layer = CALayer()`), which makes the view layer-*hosting*: AppKit does
/// not install itself as that layer's delegate, so nothing answers
/// `actionForLayer:forKey:` with `NSNull` and Core Animation falls back to its
/// default actions. The renderer's display layer, the visible-surface mask and
/// the pointer dot are manually created sublayers with no delegate either, so
/// the same fallback applies to them.
///
/// The consequence is audience-visible. A plain `isHidden` write installs a
/// quarter-second cross-fade in *both* directions, so every legitimate
/// hide/reveal — Pause/Resume, a content or source replacement, a genuine
/// source aspect change, a stream restart — dissolves the tile through the
/// Stage background instead of swapping it in a single frame. A direct
/// `layer.frame` write installs a quarter-second `position`/`bounds` pair, so
/// the video glides towards its new frame while its hard mask snaps, exposing a
/// moving band of Stage background along the tile edges. To an audience both
/// read as a flash, and the fail-closed hides in `CroppedSampleBufferNSView`
/// keep pixels the app has already decided to stop showing partly visible for
/// the length of the dissolve.
///
/// Suppression is installed once, at layer construction, rather than by
/// wrapping every write. An implicit animation that is already attached is not
/// removed by a later disabled-actions transaction, so suppression has to be in
/// place *before* the write; and several of the writes have no call site to
/// wrap at all, because AppKit performs them (`removeFromSuperview`,
/// `insertSublayer`, an ancestor's layout pass). An `actions` dictionary
/// survives `addSubview`, every commit and a move to another window, so the
/// invariant holds for the layer's whole lifetime. The existing
/// `CATransaction.setDisableActions(true)` blocks stay as they are: they are
/// cheap, and they cover properties this dictionary deliberately does not name,
/// such as the `CAShapeLayer` paint keys the pointer dot rewrites.
extension CALayer {
    /// Keys whose default action would animate a Stage presentation change.
    ///
    /// `hidden`, `bounds`, `position` and `sublayers` are the load-bearing
    /// ones: `hidden` is the only key that suppresses the hide/reveal fade,
    /// `bounds` *and* `position` are both required to suppress a `frame` write,
    /// and `sublayers` on the parent is the only key that suppresses the
    /// cross-fade an added or removed sublayer installs on its host.
    /// `contentsScale` and `contents` are the two keys that are rewritten
    /// after their layer's first commit: the pointer dot rescales when the
    /// window changes display, and the Audience PNG export substitutes a bitmap
    /// into a live tile's backing layer and restores it again. That export
    /// already wraps the whole substitute-and-restore sequence in one outer
    /// disabled-actions transaction, so naming them here is belt-and-braces for
    /// a path that is covered, not a fix for one that is not. The remaining
    /// keys name properties that are only written before a layer's first commit
    /// today — where Core Animation attaches no action at all — and are listed
    /// so the dictionary stays complete by construction rather than complete
    /// only for the current call sites. `frame` has no default action of its
    /// own and is kept purely as documentation of intent.
    static let stagePresentationActionKeys = [
        "hidden",
        "bounds",
        "position",
        "frame",
        "contents",
        "contentsScale",
        "opacity",
        "mask",
        "masksToBounds",
        "backgroundColor",
        "sublayers",
        "onOrderIn",
        "onOrderOut"
    ]

    /// Answers every presentation key with `NSNull`, which Core Animation
    /// treats as "no action", for the lifetime of this layer.
    func suppressImplicitPresentationActions() {
        var suppressed: [String: any CAAction] = [:]
        for key in Self.stagePresentationActionKeys {
            suppressed[key] = NSNull()
        }
        actions = suppressed
    }
}

/// Owns the zero-copy display layer used by the public share stage.
///
/// `AVSampleBufferVideoRenderer` is the macOS 14 API intended for safely
/// enqueueing buffers away from the main thread. All renderer state and all
/// sample-buffer operations are confined to `renderQueue`; AppKit only touches
/// the layer hierarchy on the main thread.
final class SampleBufferRenderer: @unchecked Sendable {
    private typealias GeometryTransitionContext =
        PresentationTransitionGate.Context

    @MainActor
    private static let snapshotImageContext = CIContext(options: [
        .cacheIntermediates: false
    ])

    /// A presentation effect, independent of capture/cursor generations. Keep
    /// it on the video layer so the local laser pointer retains its own color.
    @MainActor
    private var isColorInverted = false

    @MainActor
    func setColorInverted(_ isInverted: Bool) {
        guard isColorInverted != isInverted else { return }
        // A static source may never deliver another frame. Invalidate its
        // converted pixels without disturbing pending geometry acknowledgements.
        snapshotFrameLock.lock()
        snapshotColorRevision &+= 1
        snapshotFrameLock.unlock()
        isColorInverted = isInverted
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.filters = isInverted ? [CIFilter.colorInvert()] : nil
        CATransaction.commit()
    }

    /// Bitmap exports and magnifier patches bypass the live media layer, so
    /// apply the same effect once while materializing their accepted pixels.
    @MainActor
    private func presentationImage(for pixelBuffer: CVPixelBuffer) -> CIImage {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        return isColorInverted ? image.applyingFilter("CIColorInvert") : image
    }

    private struct PendingVideoFrame {
        let sampleBuffer: CMSampleBuffer
        let token: UUID
        let presentationGeneration: UUID
        let presentationGeometry: SourcePresentationGeometry
        let pointerGeometry: PointerFrameGeometry?
        /// Captured when ScreenCaptureKit delivers the frame, before a later
        /// configuration completion can change the stream's cursor state.
        let isConfirmedCursorless: Bool
        /// Only a frame received after this exact transition was committed may
        /// enable the overlay when the renderer eventually becomes ready.
        let qualifyingRedDotTransitionID: UUID?
    }

    private struct RedDotTransition {
        let id: UUID
        let token: UUID
        var isConfigurationCommitted = false
    }

    let displayLayer: AVSampleBufferDisplayLayer

    private let videoRenderer: AVSampleBufferVideoRenderer
    private let renderQueue: DispatchQueue
    private static let progressLogger = Logger(
        subsystem: "com.hinoshiba.stagepane", category: "CaptureProgress"
    )
    /// Ephemeral diagnostic identity, unrelated to source titles or permissions.
    private let progressID = UUID().uuidString
    private var progressTimer: DispatchSourceTimer?
    private var completeFrameCount: UInt64 = 0
    private var idleFrameCount: UInt64 = 0
    private var enqueuedFrameCount: UInt64 = 0
    private var recoveryFlushCount: UInt64 = 0
    private var lastInputTime: TimeInterval?
    private var pendingObservationTime: TimeInterval?
    private var reportedQuietInput = false
    private var reportedPendingFrame = false
    /// Retains the exact complete frame most recently accepted by the live
    /// renderer. AppKit view caching does not rasterize
    /// `AVSampleBufferDisplayLayer`, so the Stage screenshot path converts
    /// this already-authorized source frame to an immutable `CGImage` when
    /// the user asks for a screenshot. The active magnifier copies only its
    /// inspected region at a bounded output resolution.
    private let snapshotFrameLock = NSLock()
    private var snapshotPixelBuffer: CVPixelBuffer?
    /// Ordinary frames can reuse both a surface and a presentation revision.
    /// Give each accepted frame its own number under the same lock.
    private var snapshotFrameNumber: UInt64 = 0
    /// The geometry AppKit has been told to lay out, which describes
    /// `snapshotPixelBuffer` exactly or, on the layout-equivalent path, to
    /// within the bound `PresentationGeometryEquivalence` documents: under
    /// half a point on the largest Stage destination and under one point at
    /// the Audience export ceiling, for a pair that spends every admitted
    /// tolerance at once.
    /// Keeping the pair under one lock prevents a crop view from combining a
    /// new IOSurface layout with pixels retained from an older presentation.
    /// The committed layout, rather than the frame's own geometry, is also the
    /// right value for the Audience PNG: `synchronizeSnapshotGeometry`
    /// (StageCompositeDisplayView.swift:181-184) then re-applies the layout
    /// that is already committed for the live tile instead of a slightly
    /// different one, so the export cannot disagree with what is on screen.
    private var snapshotPresentationGeometry: SourcePresentationGeometry?
    /// False between geometry publication and the MainActor crop-layout
    /// acknowledgement. Audience PNG must not use or reveal that frame early.
    private var snapshotPresentationIsAcknowledged = false
    /// Incremented under `snapshotFrameLock` for every published geometry or
    /// suppression boundary, including lifecycle changes that are already nil.
    private var snapshotPresentationRevision: UInt64 = 0
    private var snapshotColorRevision: UInt64 = 0

    private struct BitmapRevision: Equatable, Sendable {
        let presentation: UInt64
        let color: UInt64
    }

    /// Read with the buffer under snapshotFrameLock. Toggling inversion
    /// twice must still cancel an export spanning both changes.
    private var bitmapRevisionLocked: BitmapRevision {
        BitmapRevision(presentation: snapshotPresentationRevision, color: snapshotColorRevision)
    }

    /// Snapshot publication is fenced independently from the render queue so a
    /// teardown caller can revoke an in-flight callback before its queued token
    /// invalidation runs.
    private var snapshotToken: UUID?
    private var snapshotPresentationGeneration: UUID?
    private var snapshotInterruption: UUID?
    private let presentationGeometryObserverLock = NSLock()
    private var presentationGeometryObservers: [UUID: PresentationGeometryHandler] = [:]
    private var rendererNotificationObservers: [NSObjectProtocol] = []
    private let pointerSnapshotLock = NSLock()
    private var desiredToken: UUID?
    private var activeToken: UUID?
    /// Accessed only on renderQueue. A retained callback or pending frame from
    /// an earlier source presentation must never repopulate a cleared surface.
    private var activePresentationGeneration: UUID?
    /// New-generation frames are retained, not enqueued, until both source
    /// renderers have completed removal of their previous displayed images.
    private var presentationFlushGeneration: UUID?
    /// Resume can advance to a fresh empty generation while Pause's
    /// remove-image flush is still in flight. The original generation keeps
    /// ownership of that uncancellable completion and reopens only this newer
    /// generation afterward.
    private var deferredPresentationGenerationAfterFlush: UUID?
    /// A decoder-health reset preserves the displayed image and presentation
    /// geometry. Frames arriving before its asynchronous completion replace
    /// `pendingVideoFrame`, so recovery drains only the newest complete frame.
    private var rendererRecoveryFlushID: UUID?
    /// Accessed only on renderQueue.
    private var redDotTransition: RedDotTransition?
    /// Accessed only on renderQueue. Real-time input keeps at most one frame.
    private var pendingVideoFrame: PendingVideoFrame?
    /// Accessed only on renderQueue.
    private var geometryTransitionGate = PresentationTransitionGate()
    /// Accessed only on renderQueue.
    private var isRequestingMediaData = false
    private var backpressure = RendererBackpressure()
    /// Cursor state accepted by ScreenCaptureKit for newly delivered frames.
    /// Accessed only on renderQueue.
    private var nativeCursorIsHidden = false
    /// Whether the image currently enqueued in the layer was received after a
    /// cursorless configuration boundary. Accessed only on renderQueue.
    private var displayedFrameIsConfirmedCursorless = false
    /// Accessed only on renderQueue.
    private var latestPointerSnapshot: PointerOverlaySnapshot?
    /// Accessed only while holding pointerSnapshotLock.
    private var requestedPointerStyle: StagePaneCore.PointerStyle = .system
    /// Accessed only while holding pointerSnapshotLock. This is visual state
    /// only and deliberately does not participate in cursor-safety transitions.
    private var requestedPointerAppearance: PointerAppearance = .presentationDefault
    /// Accessed only while holding pointerSnapshotLock.
    private var requestedPointerToken: UUID?
    /// Accessed only while holding pointerSnapshotLock.
    private var deferredRedDotToken: UUID?
    /// Accessed only while holding pointerSnapshotLock.
    private var publishedPointerSnapshot: PointerOverlaySnapshot?
    /// Accessed only while holding pointerSnapshotLock.
    private var pointerAvailabilityHandler: PointerAvailabilityHandler?

    init(renderQueue: DispatchQueue) {
        let layer = AVSampleBufferDisplayLayer()
        // This layer is created here and never acquires a delegate, so Core
        // Animation would animate its geometry and its hidden state. Suppress
        // before any other configuration so the invariant is visibly the first
        // property of the shared display layer.
        layer.suppressImplicitPresentationActions()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.clear.cgColor
        layer.isOpaque = false
        layer.preventsCapture = false

        let renderer = layer.sampleBufferRenderer
        self.displayLayer = layer
        self.videoRenderer = renderer
        self.renderQueue = renderQueue
        let notificationCenter = NotificationCenter.default
        rendererNotificationObservers = [
            notificationCenter.addObserver(
                forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
                object: renderer,
                queue: nil
            ) { [weak self] _ in
                self?.rendererHealthDidChange()
            },
            notificationCenter.addObserver(
                forName: AVSampleBufferVideoRenderer
                    .requiresFlushToResumeDecodingDidChangeNotification,
                object: renderer,
                queue: nil
            ) { [weak self] _ in
                self?.rendererHealthDidChange()
            }
        ]
    }

    deinit {
        progressTimer?.cancel()
        let notificationCenter = NotificationCenter.default
        for observer in rendererNotificationObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    @MainActor
    fileprivate func setPointerAvailabilityHandler(_ handler: PointerAvailabilityHandler?) {
        pointerSnapshotLock.lock()
        let previous = pointerAvailabilityHandler
        pointerAvailabilityHandler = handler
        pointerSnapshotLock.unlock()
        // The display layer is already in its new host. Give the old host
        // a chance to stop polling and hide its dot in this same transaction.
        previous?()
        handler?()
    }

    /// Multiple views and the coordinator can independently follow the exact
    /// geometry accepted by this renderer. Observers are always invoked on the
    /// main actor; the current value is delivered immediately on registration.
    @MainActor
    @discardableResult
    func addPresentationGeometryObserver(
        _ observer: @escaping PresentationGeometryHandler
    ) -> UUID {
        let id = UUID()
        presentationGeometryObserverLock.lock()
        presentationGeometryObservers[id] = observer
        presentationGeometryObserverLock.unlock()
        observer(presentationGeometryUpdate())
        return id
    }

    func removePresentationGeometryObserver(_ id: UUID) {
        presentationGeometryObserverLock.lock()
        presentationGeometryObservers.removeValue(forKey: id)
        presentationGeometryObserverLock.unlock()
    }

    /// A lock-backed snapshot suitable for synchronizing a main-thread layout
    /// before a queued observer notification has run.
    func presentationGeometry() -> SourcePresentationGeometry? {
        snapshotFrameLock.lock()
        let geometry = snapshotPresentationGeometry
        snapshotFrameLock.unlock()
        return geometry
    }

    private func presentationGeometryUpdate() -> PresentationGeometryUpdate {
        snapshotFrameLock.lock()
        let update = PresentationGeometryUpdate(
            revision: snapshotPresentationRevision,
            geometry: snapshotPresentationGeometry
        )
        snapshotFrameLock.unlock()
        return update
    }

    func setPointerStyle(_ value: StagePaneCore.PointerStyle) {
        pointerSnapshotLock.lock()
        if value == .redDot, deferredRedDotToken != nil {
            pointerSnapshotLock.unlock()
            return
        }
        requestedPointerStyle = value
        deferredRedDotToken = nil
        var availabilityHandler: PointerAvailabilityHandler?
        if value != .redDot {
            availabilityHandler = replacePublishedPointerSnapshotLocked(with: nil)
        }
        pointerSnapshotLock.unlock()
        notifyPointerAvailabilityChange(using: availabilityHandler)

        renderQueue.async { [self] in
            redDotTransition = nil
            publishPointerSnapshot(latestPointerSnapshot)
        }
    }

    func setPointerAppearance(_ value: PointerAppearance) {
        pointerSnapshotLock.lock()
        guard requestedPointerAppearance != value else {
            pointerSnapshotLock.unlock()
            return
        }
        requestedPointerAppearance = value
        let handler = pointerAvailabilityHandler
        pointerSnapshotLock.unlock()
        notifyPointerAvailabilityChange(using: handler)
    }

    func pointerAppearance() -> PointerAppearance {
        pointerSnapshotLock.lock()
        let value = requestedPointerAppearance
        pointerSnapshotLock.unlock()
        return value
    }

    /// Records that an active stream should become red-dot mode without
    /// reusing its currently displayed frame. The coordinator follows this by
    /// either updating ScreenCaptureKit or committing an already-cursorless
    /// configuration. A proven cursorless displayed frame can be reused;
    /// otherwise the renderer waits for a later complete frame.
    func requestDeferredRedDot(token: UUID) {
        pointerSnapshotLock.lock()
        guard requestedPointerToken == token else {
            pointerSnapshotLock.unlock()
            return
        }
        requestedPointerStyle = .redDot
        deferredRedDotToken = token
        let availabilityHandler = replacePublishedPointerSnapshotLocked(with: nil)
        pointerSnapshotLock.unlock()
        notifyPointerAvailabilityChange(using: availabilityHandler)
    }

    /// Called on renderQueue immediately before the configuration update starts.
    func prepareRedDotTransitionOnRenderQueue(token: UUID) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        pointerSnapshotLock.lock()
        guard requestedPointerToken == token else {
            pointerSnapshotLock.unlock()
            return
        }
        if requestedPointerStyle == .redDot {
            deferredRedDotToken = token
        }
        pointerSnapshotLock.unlock()
        // Keep an already retained frame: it can still replace stale video,
        // but its missing transition ID prevents it from enabling the overlay.
        redDotTransition = RedDotTransition(id: UUID(), token: token)
    }

    /// Marks every frame delivered after a cursor-visible update begins as
    /// unsafe for red-dot reuse. The currently displayed cursorless proof is
    /// retained until an actual replacement frame is enqueued.
    func prepareSystemCursorTransitionOnRenderQueue(token: UUID) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == token, desiredToken == token else { return }
        nativeCursorIsHidden = false
        if redDotTransition?.token == token { redDotTransition = nil }
    }

    /// Called on renderQueue after ScreenCaptureKit reports that a cursorless
    /// configuration was applied, or when red dot is requested while that
    /// configuration is already active. A previously confirmed cursorless image
    /// can be reused; otherwise only a later complete frame may enable the dot.
    func commitCursorlessConfigurationOnRenderQueue(token: UUID) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == token, desiredToken == token else { return }
        nativeCursorIsHidden = true

        pointerSnapshotLock.lock()
        let wantsRedDot = requestedPointerToken == token &&
            requestedPointerStyle == .redDot &&
            deferredRedDotToken == token
        if !wantsRedDot, deferredRedDotToken == token {
            deferredRedDotToken = nil
        }
        pointerSnapshotLock.unlock()
        guard wantsRedDot else {
            if redDotTransition?.token == token { redDotTransition = nil }
            return
        }

        if displayedFrameIsConfirmedCursorless,
           pendingVideoFrame?.isConfirmedCursorless != false,
           latestPointerSnapshot?.token == token {
            if redDotTransition?.token == token { redDotTransition = nil }
            completeDeferredRedDotTransition(token: token)
            return
        }

        if var transition = redDotTransition, transition.token == token {
            transition.isConfigurationCommitted = true
            redDotTransition = transition
        } else {
            // The prepared transition can disappear during a rapid
            // Red Dot -> Off -> Red Dot sequence. Recreate a committed
            // generation and wait for the next complete frame rather than
            // enabling the overlay over a possibly native-cursor frame.
            redDotTransition = RedDotTransition(
                id: UUID(),
                token: token,
                isConfigurationCommitted: true
            )
        }
    }

    /// Records a successful cursor-visible configuration. Frames already
    /// delivered before this boundary keep their captured cursorless proof, but
    /// newly delivered frames are no longer eligible for a red-dot overlay.
    func commitSystemCursorConfigurationOnRenderQueue(token: UUID) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == token, desiredToken == token else { return }
        nativeCursorIsHidden = false
        if redDotTransition?.token == token { redDotTransition = nil }
    }

    func cancelRedDotTransitionOnRenderQueue(token: UUID) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        if redDotTransition?.token == token { redDotTransition = nil }
        pointerSnapshotLock.lock()
        if deferredRedDotToken == token { deferredRedDotToken = nil }
        pointerSnapshotLock.unlock()
    }

    func pointerOverlaySnapshot(at globalPointer: CGPoint) -> PointerOverlayPosition? {
        pointerSnapshotLock.lock()
        let snapshot = publishedPointerSnapshot
        pointerSnapshotLock.unlock()

        guard let snapshot,
              let normalizedPosition = snapshot.geometry.normalizedPosition(
                  for: globalPointer
              ) else { return nil }
        return PointerOverlayPosition(
            normalizedPosition: normalizedPosition,
            surfaceSize: snapshot.geometry.surfacePointSize
        )
    }

    func shouldSamplePointerLocation() -> Bool {
        pointerSnapshotLock.lock()
        let shouldSample = publishedPointerSnapshot != nil
        pointerSnapshotLock.unlock()
        return shouldSample
    }

    /// Makes a stream's frames eligible for display. Initial activation uses an
    /// empty layer; every later activation follows a completed `deactivate`, so
    /// another asynchronous flush here would only create a frame-drop window.
    func activate(
        token: UUID,
        showsCursor: Bool,
        presentationGeneration: UUID
    ) {
        replaceSnapshotAcceptance(
            token: token,
            presentationGeneration: presentationGeneration,
            isActivation: true
        )
        pointerSnapshotLock.lock()
        requestedPointerToken = token
        deferredRedDotToken = nil
        let availabilityHandler = replacePublishedPointerSnapshotLocked(with: nil)
        pointerSnapshotLock.unlock()
        notifyPointerAvailabilityChange(using: availabilityHandler)
        renderQueue.async { [self] in
            resetProgressTrackingOnRenderQueue()
            cancelGeometryTransitionOnRenderQueue()
            clearPendingVideoFrameOnRenderQueue()
            desiredToken = token
            activeToken = token
            activePresentationGeneration = presentationGeneration
            presentationFlushGeneration = nil
            deferredPresentationGenerationAfterFlush = nil
            rendererRecoveryFlushID = nil
            redDotTransition = nil
            nativeCursorIsHidden = !showsCursor
            displayedFrameIsConfirmedCursorless = false
            latestPointerSnapshot = nil
        }
    }

    /// Invalidates a stream before asynchronous ScreenCaptureKit teardown.
    /// The callback runs only after queued frame callbacks have drained and the
    /// displayed image has been removed.
    func deactivate(token: UUID, completion: (@Sendable () -> Void)? = nil) {
        revokeSnapshotAcceptance(token: token)
        pointerSnapshotLock.lock()
        var availabilityHandler: PointerAvailabilityHandler?
        if requestedPointerToken == token {
            requestedPointerToken = nil
            deferredRedDotToken = nil
            availabilityHandler = replacePublishedPointerSnapshotLocked(with: nil)
        }
        pointerSnapshotLock.unlock()
        notifyPointerAvailabilityChange(using: availabilityHandler)
        renderQueue.async { [self] in
            if activeToken == token || desiredToken == token {
                resetProgressTrackingOnRenderQueue()
            }
            cancelGeometryTransitionOnRenderQueue()
            if desiredToken == token { desiredToken = nil }
            if activeToken == token {
                activeToken = nil
                activePresentationGeneration = nil
                presentationFlushGeneration = nil
                deferredPresentationGenerationAfterFlush = nil
                rendererRecoveryFlushID = nil
                displayedFrameIsConfirmedCursorless = false
                latestPointerSnapshot = nil
            }
            if redDotTransition?.token == token { redDotTransition = nil }
            clearPendingVideoFrameOnRenderQueue(token: token)
            // A callback that was already executing could race the synchronous
            // revocation above. Re-clear after queue-confined token invalidation.
            clearSnapshotFrame()
            videoRenderer.flush(removingDisplayedImage: true) {
                completion?()
            }
        }
    }

    func flush(completion: (@Sendable () -> Void)? = nil) {
        revokeAllSnapshotAcceptance()
        pointerSnapshotLock.lock()
        requestedPointerToken = nil
        deferredRedDotToken = nil
        let availabilityHandler = replacePublishedPointerSnapshotLocked(with: nil)
        pointerSnapshotLock.unlock()
        notifyPointerAvailabilityChange(using: availabilityHandler)
        renderQueue.async { [self] in
            resetProgressTrackingOnRenderQueue()
            cancelGeometryTransitionOnRenderQueue()
            desiredToken = nil
            activeToken = nil
            activePresentationGeneration = nil
            presentationFlushGeneration = nil
            deferredPresentationGenerationAfterFlush = nil
            rendererRecoveryFlushID = nil
            redDotTransition = nil
            nativeCursorIsHidden = false
            displayedFrameIsConfirmedCursorless = false
            clearPendingVideoFrameOnRenderQueue()
            latestPointerSnapshot = nil
            clearSnapshotFrame()
            videoRenderer.flush(removingDisplayedImage: true) {
                completion?()
            }
        }
    }

    /// Fails a presentation closed while keeping the capture stream alive.
    /// Both display and screenshot state stay empty until a complete frame for
    /// this exact generation is accepted.
    func invalidatePresentationOnRenderQueue(
        token: UUID,
        presentationGeneration: UUID,
        completion: @escaping @Sendable () -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == token, desiredToken == token else {
            completion()
            return
        }
        resetProgressTrackingOnRenderQueue()
        cancelGeometryTransitionOnRenderQueue()
        activePresentationGeneration = presentationGeneration
        presentationFlushGeneration = presentationGeneration
        deferredPresentationGenerationAfterFlush = nil
        rendererRecoveryFlushID = nil
        replaceSnapshotAcceptance(
            token: token,
            presentationGeneration: presentationGeneration
        )
        clearPendingVideoFrameOnRenderQueue(token: token)
        displayedFrameIsConfirmedCursorless = false
        latestPointerSnapshot = nil
        clearPublishedPointerSnapshot(token: token)
        videoRenderer.flush(removingDisplayedImage: true) { [weak self] in
            self?.renderQueue.async(execute: completion)
        }
    }

    /// Called only after both display renderers have completed their old-image
    /// flush, so the public Stage and private preview reopen together.
    func finishPresentationInvalidationOnRenderQueue(
        token: UUID,
        presentationGeneration: UUID
    ) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == token,
              desiredToken == token,
              presentationFlushGeneration == presentationGeneration else { return }
        let generationToReopen =
            deferredPresentationGenerationAfterFlush ?? presentationGeneration
        presentationFlushGeneration = nil
        deferredPresentationGenerationAfterFlush = nil
        guard activePresentationGeneration == generationToReopen else {
            clearPendingVideoFrameOnRenderQueue(token: token)
            return
        }
        if pendingVideoFrame != nil {
            requestMediaDataWhenReadyIfNeeded()
        }
    }

    /// Advances Resume to a new, still-empty generation without starting a
    /// second remove-image flush. Pause already removed (or is removing) the
    /// old image; complete frames for this generation remain pending until that
    /// original flush barrier has finished.
    func advanceEmptyPresentationGenerationOnRenderQueue(
        token: UUID,
        presentationGeneration: UUID
    ) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == token, desiredToken == token else { return }
        resetProgressTrackingOnRenderQueue()
        cancelGeometryTransitionOnRenderQueue()
        activePresentationGeneration = presentationGeneration
        clearPendingVideoFrameOnRenderQueue(token: token)
        if presentationFlushGeneration != nil {
            deferredPresentationGenerationAfterFlush = presentationGeneration
        } else {
            deferredPresentationGenerationAfterFlush = nil
        }
        replaceSnapshotAcceptance(
            token: token,
            presentationGeneration: presentationGeneration
        )
        displayedFrameIsConfirmedCursorless = false
        latestPointerSnapshot = nil
        clearPublishedPointerSnapshot(token: token)
    }

    /// Called synchronously by a per-stream output proxy on `renderQueue`.
    /// Real-time input never grows a backlog: if AVF is temporarily not ready,
    /// only the newest complete frame is retained and drained when readiness
    /// returns. This matters for static sources that may send no later frame.
    func enqueue(
        _ sampleBuffer: CMSampleBuffer,
        token: UUID,
        presentationGeneration: UUID
    ) {
        guard sampleBuffer.isValid, let frame = CaptureFrame(sampleBuffer) else { return }
        enqueue(frame, token: token, presentationGeneration: presentationGeneration)
    }

    func enqueue(_ frame: CaptureFrame, token: UUID, presentationGeneration: UUID) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == token, activePresentationGeneration == presentationGeneration,
              frame.sampleBuffer.isValid else { return }
        let status = frame.status

        if status == .complete || status == .idle {
            recordInputProgressOnRenderQueue(status: status)
        }
        guard status == .complete else {
            // An idle frame means the pixels did not change, so the most recent
            // geometry remains valid while the independent pointer ticker moves.
            // Non-pixel lifecycle markers are ignored; explicit Pause performs
            // its own generation invalidation before stopping the stream. Blank
            // or suspended content must remove every presentation copy.
            if status == .blank || status == .suspended {
                invalidatePresentationOnRenderQueue(
                    token: token,
                    presentationGeneration: presentationGeneration
                ) { [weak self] in
                    self?.finishPresentationInvalidationOnRenderQueue(
                        token: token,
                        presentationGeneration: presentationGeneration
                    )
                }
            }
            return
        }

        let isConfirmedCursorless = nativeCursorIsHidden
        let qualifyingRedDotTransitionID = qualifyingRedDotTransitionID(for: token)
        guard let geometry = frame.geometry else {
            // A malformed complete callback has no trustworthy crop geometry.
            // Drop only that callback: the previously accepted, picker-approved
            // frame remains safe and may be the only image a static source sends.
            return
        }
        let incomingVideoFrame = PendingVideoFrame(
            sampleBuffer: frame.sampleBuffer,
            token: token,
            presentationGeneration: presentationGeneration,
            presentationGeometry: geometry.presentation,
            pointerGeometry: geometry.pointer,
            isConfirmedCursorless: isConfirmedCursorless,
            qualifyingRedDotTransitionID: qualifyingRedDotTransitionID
        )
        if presentationFlushGeneration != nil {
            pendingVideoFrame = incomingVideoFrame
            return
        }
        if rendererRecoveryFlushID != nil {
            pendingVideoFrame = incomingVideoFrame
            return
        }
        if case .suppressed = geometryTransitionGate.phase {
            beginGeometryTransition(with: incomingVideoFrame)
            return
        }
        if !geometryTransitionGate.isVisible {
            pendingVideoFrame = incomingVideoFrame
            if case .hidden = geometryTransitionGate.phase {
                drainHiddenGeometryTransitionIfReady(inputTime: lastInputTime)
            }
            return
        }
        if videoRenderer.status == .failed || videoRenderer.requiresFlushToResumeDecoding {
            pendingVideoFrame = incomingVideoFrame
            beginRendererRecoveryOnRenderQueue(pointerToken: token)
            return
        }
        if videoRenderer.isReadyForMoreMediaData {
            clearPendingVideoFrameOnRenderQueue()
            enqueueOrBeginGeometryTransition(incomingVideoFrame)
        } else {
            pendingVideoFrame = incomingVideoFrame
            waitForRendererOnRenderQueue(inputTime: lastInputTime)
        }
    }

    /// Only new, valid input contributes to a stall. Callbacks for a request
    /// or geometry acknowledgement can rearm delivery without new input.
    private func waitForRendererOnRenderQueue(inputTime: TimeInterval?) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        if let frame = pendingVideoFrame,
           frame.token == desiredToken,
           let inputTime,
           backpressure.shouldRecover(at: inputTime) {
            // AVFoundation can stay unready without reporting a decoder
            // error. Keep the displayed image and the newest pending input.
            beginRendererRecoveryOnRenderQueue(pointerToken: frame.token)
            return
        }
        requestMediaDataWhenReadyIfNeeded()
    }

    private func requestMediaDataWhenReadyIfNeeded() {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard !isRequestingMediaData,
              presentationFlushGeneration == nil,
              rendererRecoveryFlushID == nil,
              pendingVideoFrame != nil,
              geometryTransitionGate.canRequestMediaData else { return }
        isRequestingMediaData = true
        videoRenderer.requestMediaDataWhenReady(on: renderQueue) { [weak self] in
            self?.drainPendingVideoFrameIfReady()
        }
    }

    private func drainPendingVideoFrameIfReady() {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard isRequestingMediaData else { return }
        guard presentationFlushGeneration == nil else { return }
        guard rendererRecoveryFlushID == nil else { return }
        guard geometryTransitionGate.canRequestMediaData else {
            stopRequestingMediaDataOnRenderQueue()
            return
        }
        guard let pendingVideoFrame else {
            clearPendingVideoFrameOnRenderQueue()
            return
        }
        guard activeToken == pendingVideoFrame.token,
              desiredToken == pendingVideoFrame.token,
              activePresentationGeneration ==
                pendingVideoFrame.presentationGeneration else {
            clearPendingVideoFrameOnRenderQueue(token: pendingVideoFrame.token)
            return
        }
        guard pendingVideoFrame.sampleBuffer.isValid else {
            clearPendingVideoFrameOnRenderQueue(token: pendingVideoFrame.token)
            displayedFrameIsConfirmedCursorless = false
            latestPointerSnapshot = nil
            clearPublishedPointerSnapshot(token: pendingVideoFrame.token)
            return
        }
        if videoRenderer.status == .failed || videoRenderer.requiresFlushToResumeDecoding {
            beginRendererRecoveryOnRenderQueue(
                pointerToken: pendingVideoFrame.token
            )
            return
        }
        guard videoRenderer.isReadyForMoreMediaData else { return }
        self.pendingVideoFrame = nil
        stopRequestingMediaDataOnRenderQueue()
        if case .hidden(let context) = geometryTransitionGate.phase {
            acceptFrameAfterGeometryHide(pendingVideoFrame, context: context)
        } else {
            enqueueOrBeginGeometryTransition(pendingVideoFrame)
        }
    }

    private func enqueueOrBeginGeometryTransition(_ frame: PendingVideoFrame) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard geometryTransitionGate.isVisible else {
            pendingVideoFrame = frame
            return
        }
        let published = presentationGeometry()
        switch PresentationGeometryEquivalence.relation(
            published: published,
            incoming: frame.presentationGeometry
        ) {
        case .identical:
            enqueueReadyFrame(frame)
        case .layoutEquivalent:
            // Absolute surface size cancels out of SourceCropProjection, so the
            // committed sourceView frame, display-layer bounds and surface mask
            // already describe this IOSurface. Keep publishing the acknowledged
            // geometry so the comparison baseline cannot drift frame to frame.
            enqueueReadyFrame(frame, publishingGeometry: published)
        case .requiresTransition:
            beginGeometryTransition(with: frame)
        }
    }

    private func beginGeometryTransition(with frame: PendingVideoFrame) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == frame.token,
              desiredToken == frame.token,
              activePresentationGeneration == frame.presentationGeneration else { return }
        let context = geometryTransitionGate.begin(
            token: frame.token,
            presentationGeneration: frame.presentationGeneration
        )
        pendingVideoFrame = frame
        stopRequestingMediaDataOnRenderQueue()

        // The old video may remain in AVFoundation until AppKit confirms that
        // the complete crop wrapper is hidden. Clear every other publication
        // now so neither screenshots nor a laser can bridge the transition.
        latestPointerSnapshot = nil
        clearPublishedPointerSnapshot(token: frame.token)
        let suppression = suppressSnapshotFrameForGeometryTransition()
        notifyPresentationGeometryObservers(
            with: suppression,
            completion: { [weak self] in
                self?.finishGeometryHideOnRenderQueue(context: context)
            }
        )
    }

    private func finishGeometryHideOnRenderQueue(
        context: GeometryTransitionContext
    ) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == context.token,
              desiredToken == context.token,
              activePresentationGeneration == context.presentationGeneration,
              geometryTransitionGate.acknowledgeHide(context) else { return }
        drainHiddenGeometryTransitionIfReady()
    }

    private func drainHiddenGeometryTransitionIfReady(inputTime: TimeInterval? = nil) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard case .hidden(let context) = geometryTransitionGate.phase,
              presentationFlushGeneration == nil,
              rendererRecoveryFlushID == nil,
              let frame = pendingVideoFrame else { return }
        guard frame.token == context.token,
              frame.presentationGeneration == context.presentationGeneration,
              activeToken == frame.token,
              desiredToken == frame.token,
              activePresentationGeneration == frame.presentationGeneration else {
            cancelGeometryTransitionOnRenderQueue()
            clearPendingVideoFrameOnRenderQueue(token: frame.token)
            return
        }
        guard frame.sampleBuffer.isValid else {
            cancelGeometryTransitionOnRenderQueue()
            clearPendingVideoFrameOnRenderQueue(token: frame.token)
            return
        }
        if videoRenderer.status == .failed || videoRenderer.requiresFlushToResumeDecoding {
            beginRendererRecoveryOnRenderQueue(pointerToken: frame.token)
            return
        }
        guard videoRenderer.isReadyForMoreMediaData else {
            waitForRendererOnRenderQueue(inputTime: inputTime)
            return
        }
        pendingVideoFrame = nil
        stopRequestingMediaDataOnRenderQueue()
        acceptFrameAfterGeometryHide(frame, context: context)
    }

    private func acceptFrameAfterGeometryHide(
        _ frame: PendingVideoFrame,
        context: GeometryTransitionContext
    ) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard geometryTransitionGate.phase == .hidden(context) else {
            pendingVideoFrame = frame
            return
        }
        enqueueReadyFrame(frame, geometryTransitionContext: context)
    }

    private func finishGeometryShowOnRenderQueue(
        context: GeometryTransitionContext
    ) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == context.token,
              desiredToken == context.token,
              activePresentationGeneration == context.presentationGeneration,
              geometryTransitionGate.phase == .awaitingShow(context) else { return }
        guard acknowledgeSnapshotPresentation(context: context) else {
            _ = geometryTransitionGate.suppress(context)
            clearPendingVideoFrameOnRenderQueue(token: context.token)
            return
        }
        guard geometryTransitionGate.acknowledgeShow(context) else { return }
        // The frame that completed this geometry transition may remain visible
        // during a decoder recovery, but no newer pending frame may enter AVF
        // until that uncancellable flush has completed. Recovery completion
        // restarts the normal latest-frame drain once this phase is visible.
        guard rendererRecoveryFlushID == nil else { return }
        guard let pendingVideoFrame else { return }
        guard pendingVideoFrame.token == context.token,
              pendingVideoFrame.presentationGeneration == context.presentationGeneration else {
            clearPendingVideoFrameOnRenderQueue(token: pendingVideoFrame.token)
            return
        }
        if videoRenderer.isReadyForMoreMediaData {
            self.pendingVideoFrame = nil
            enqueueOrBeginGeometryTransition(pendingVideoFrame)
        } else {
            requestMediaDataWhenReadyIfNeeded()
        }
    }

    private func cancelGeometryTransitionOnRenderQueue() {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        geometryTransitionGate.cancel()
    }

    private func acknowledgeSnapshotPresentation(
        context: GeometryTransitionContext
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        snapshotFrameLock.lock()
        let mayAcknowledge = snapshotToken == context.token &&
            snapshotPresentationGeneration == context.presentationGeneration &&
            snapshotPixelBuffer != nil && snapshotPresentationGeometry != nil
        if mayAcknowledge {
            snapshotPresentationIsAcknowledged = true
        }
        snapshotFrameLock.unlock()
        return mayAcknowledge
    }

    /// `publishingGeometry` is non-nil only when the caller has established
    /// that the already published geometry describes this frame's IOSurface as
    /// well, so the frame may be presented through the layout AppKit has
    /// already committed for it.
    private func enqueueReadyFrame(
        _ frame: PendingVideoFrame,
        geometryTransitionContext: GeometryTransitionContext? = nil,
        publishingGeometry: SourcePresentationGeometry? = nil
    ) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken == frame.token,
              desiredToken == frame.token,
              activePresentationGeneration == frame.presentationGeneration else { return }
        videoRenderer.enqueue(frame.sampleBuffer)
        backpressure = RendererBackpressure()
        enqueuedFrameCount &+= 1
        pendingObservationTime = nil
        if reportedQuietInput || reportedPendingFrame {
            Self.progressLogger.info("Presentation advanced renderer=\(self.progressID, privacy: .public) complete=\(self.completeFrameCount) idle=\(self.idleFrameCount) enqueued=\(self.enqueuedFrameCount)")
        }
        reportedQuietInput = false
        reportedPendingFrame = false
        displayedFrameIsConfirmedCursorless = frame.isConfirmedCursorless
        // Pointer proof belongs to the same frame as the geometry publication.
        // Populate or clear it before a MainActor observer can reveal the view.
        updatePointerSnapshot(frame.pointerGeometry, token: frame.token)
        let geometryUpdate = publishSnapshotFrame(
            from: frame.sampleBuffer,
            geometry: frame.presentationGeometry,
            reusingPublishedGeometry: publishingGeometry,
            token: frame.token,
            presentationGeneration: frame.presentationGeneration,
            forceGeometryNotification: geometryTransitionContext != nil
        )
        if let geometryTransitionContext {
            guard geometryTransitionGate.beginShow(
                geometryTransitionContext
            ) else { return }
            let update = geometryUpdate ?? presentationGeometryUpdate()
            notifyPresentationGeometryObservers(
                with: update,
                completion: { [weak self] in
                    self?.finishGeometryShowOnRenderQueue(
                        context: geometryTransitionContext
                    )
                }
            )
        } else if let geometryUpdate {
            notifyPresentationGeometryObservers(with: geometryUpdate)
        }
        guard let transition = redDotTransition,
              transition.token == frame.token,
              transition.isConfigurationCommitted,
              (frame.isConfirmedCursorless ||
                frame.qualifyingRedDotTransitionID == transition.id) else { return }
        redDotTransition = nil
        completeDeferredRedDotTransition(token: frame.token)
    }

    /// Queue-confined diagnostics, also usable by synthetic-frame tests.
    func progressSnapshotOnRenderQueue() -> CaptureRendererProgressSnapshot {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        return CaptureRendererProgressSnapshot(
            completeFrames: completeFrameCount,
            idleFrames: idleFrameCount,
            enqueuedFrames: enqueuedFrameCount,
            recoveryFlushes: recoveryFlushCount,
            hasPendingFrame: pendingVideoFrame != nil,
            isRecovering: rendererRecoveryFlushID != nil,
            isFlushingPresentation: presentationFlushGeneration != nil,
            isReadyForMoreMediaData: videoRenderer.isReadyForMoreMediaData
        )
    }

    private func recordInputProgressOnRenderQueue(status: SCFrameStatus) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        let now = ProcessInfo.processInfo.systemUptime
        lastInputTime = now
        if status == .complete { completeFrameCount &+= 1 }
        if status == .idle { idleFrameCount &+= 1 }
        guard progressTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.schedule(deadline: .now() + 10, repeating: 10, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.reportQuietProgressOnRenderQueue()
        }
        progressTimer = timer
        timer.resume()
    }

    private func reportQuietProgressOnRenderQueue() {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard activeToken != nil,
              presentationFlushGeneration == nil,
              rendererRecoveryFlushID == nil,
              let lastInputTime else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let progress = progressSnapshotOnRenderQueue()
        if progress.hasPendingFrame {
            if pendingObservationTime == nil { pendingObservationTime = now }
        } else {
            pendingObservationTime = nil
        }
        if let pendingObservationTime, now - pendingObservationTime >= 10,
           !reportedPendingFrame {
            reportedPendingFrame = true
            Self.progressLogger.notice("Presentation waiting renderer=\(self.progressID, privacy: .public) complete=\(progress.completeFrames) idle=\(progress.idleFrames) enqueued=\(progress.enqueuedFrames) ready=\(progress.isReadyForMoreMediaData)")
        }
        // Quiet capture alone is not proof of failure: a static source can
        // legitimately stop sending callbacks. Log once, without flushing or
        // restarting it, and keep its image and cursor proof unchanged.
        if now - lastInputTime >= 10, !reportedQuietInput {
            reportedQuietInput = true
            Self.progressLogger.info("Frame delivery quiet (possibly static source) renderer=\(self.progressID, privacy: .public) complete=\(progress.completeFrames) idle=\(progress.idleFrames) enqueued=\(progress.enqueuedFrames) pending=\(progress.hasPendingFrame) ready=\(progress.isReadyForMoreMediaData)")
        }
    }

    private func resetProgressTrackingOnRenderQueue() {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        progressTimer?.cancel()
        progressTimer = nil
        completeFrameCount = 0
        idleFrameCount = 0
        enqueuedFrameCount = 0
        recoveryFlushCount = 0
        lastInputTime = nil
        pendingObservationTime = nil
        reportedQuietInput = false
        reportedPendingFrame = false
    }

    private func qualifyingRedDotTransitionID(for token: UUID) -> UUID? {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard let transition = redDotTransition,
              transition.token == token,
              transition.isConfigurationCommitted else { return nil }
        return transition.id
    }

    /// Notifications may arrive without another ScreenCaptureKit sample. A
    /// renderer reset is not a capture-authorization boundary, so preserve the
    /// displayed image, matching screenshot geometry, and newest pending frame.
    /// Static sources may emit only idle callbacks after this point. Pointer
    /// proof is revoked independently until a later complete frame refreshes it.
    private func rendererHealthDidChange() {
        renderQueue.async { [weak self] in
            guard let self,
                  videoRenderer.status == .failed ||
                    videoRenderer.requiresFlushToResumeDecoding else { return }
            if presentationFlushGeneration != nil {
                // Presentation invalidation already owns an uncancellable flush.
                // Its fail-closed boundary and newest pending frame remain in
                // charge; do not start a competing renderer reset.
                displayedFrameIsConfirmedCursorless = false
                latestPointerSnapshot = nil
                clearPublishedPointerSnapshot(token: activeToken)
                return
            }
            beginRendererRecoveryOnRenderQueue(pointerToken: activeToken)
        }
    }

    /// Resets decoder state without treating it as a capture or presentation
    /// invalidation. The displayed image and its acknowledged snapshot geometry
    /// remain valid because the picker-authorized source has not changed.
    private func beginRendererRecoveryOnRenderQueue(pointerToken: UUID?) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard presentationFlushGeneration == nil,
              rendererRecoveryFlushID == nil else { return }

        displayedFrameIsConfirmedCursorless = false
        latestPointerSnapshot = nil
        clearPublishedPointerSnapshot(token: pointerToken)
        stopRequestingMediaDataOnRenderQueue()

        recoveryFlushCount &+= 1
        Self.progressLogger.notice("Decoder recovery renderer=\(self.progressID, privacy: .public) complete=\(self.completeFrameCount) idle=\(self.idleFrameCount) enqueued=\(self.enqueuedFrameCount) recoveries=\(self.recoveryFlushCount)")
        let recoveryID = UUID()
        rendererRecoveryFlushID = recoveryID
        videoRenderer.flush(removingDisplayedImage: false) { [weak self] in
            self?.renderQueue.async { [weak self] in
                guard let self,
                      rendererRecoveryFlushID == recoveryID else { return }
                rendererRecoveryFlushID = nil
                if pendingVideoFrame != nil {
                    requestMediaDataWhenReadyIfNeeded()
                }
            }
        }
    }

    private func updatePointerSnapshot(_ geometry: PointerFrameGeometry?, token: UUID) {
        guard let geometry else {
            latestPointerSnapshot = nil
            clearPublishedPointerSnapshot(token: token)
            return
        }
        let snapshot = PointerOverlaySnapshot(token: token, geometry: geometry)
        latestPointerSnapshot = snapshot
        publishPointerSnapshot(snapshot)
    }

    /// Returns an immutable copy suitable for a synchronous AppKit view
    /// snapshot. Reading is lock-backed because ScreenCaptureKit publishes
    /// frames on `renderQueue` while screenshot capture runs on the main actor.
    @MainActor
    func makeBitmapSnapshot(
        synchronizeGeometry: (SourcePresentationGeometry?) -> Void
    ) -> SourceBitmapSnapshot? {
        snapshotFrameLock.lock()
        let pixelBuffer = snapshotPixelBuffer
        let geometry = snapshotPresentationGeometry
        let revision = bitmapRevisionLocked
        let token = snapshotToken
        let generation = snapshotPresentationGeneration
        let isPresentationAcknowledged = snapshotPresentationIsAcknowledged
        snapshotFrameLock.unlock()
        guard isPresentationAcknowledged, let pixelBuffer,
              let token, let generation else { return nil }
        // Apply the geometry copied in the same critical section as the pixel
        // buffer. The synchronous Stage snapshot then rasterizes one coherent
        // accepted frame even if the render queue advances again meanwhile.
        synchronizeGeometry(geometry)

        let image = presentationImage(for: pixelBuffer)
        guard !image.extent.isEmpty,
              image.extent.width.isFinite,
              image.extent.height.isFinite else { return nil }
        guard let bitmap = Self.snapshotImageContext.createCGImage(image, from: image.extent) else { return nil }
        return authorizedBitmap(bitmap, revision: revision, token: token, generation: generation)
    }

    /// Both full tiles and lens patches must survive the same checks after
    /// conversion and again after composing the Audience PNG.
    private func authorizedBitmap(
        _ bitmap: CGImage, revision: BitmapRevision, token: UUID, generation: UUID
    ) -> SourceBitmapSnapshot? {
        guard snapshotRemainsAuthorized(revision: revision, token: token,
                                        presentationGeneration: generation) else { return nil }
        return SourceBitmapSnapshot(image: bitmap) { [weak self] in
            self?.snapshotRemainsAuthorized(revision: revision, token: token,
                                            presentationGeneration: generation) == true
        }
    }

    private func snapshotRemainsAuthorized(
        revision: BitmapRevision,
        token: UUID,
        presentationGeneration: UUID
    ) -> Bool {
        snapshotFrameLock.lock()
        defer { snapshotFrameLock.unlock() }
        return bitmapRevisionLocked == revision &&
            snapshotToken == token &&
            snapshotPresentationGeneration == presentationGeneration &&
            snapshotPresentationIsAcknowledged && snapshotPixelBuffer != nil
    }

    /// Copies just the visible portion under the magnifier, at its display
    /// resolution. The image and crop are derived from one acknowledged
    /// buffer/geometry pair without borrowing the live display layer.
    @MainActor
    func makeMagnifierSnapshot(
        sourceCrop: NormalizedSourceRect,
        destinationFrame: CGRect,
        magnifier: StageMagnifierGeometry,
        backingScale: CGFloat,
        reusing previous: SourceMagnifierSnapshot?
    ) -> SourceMagnifierSnapshot? {
        snapshotFrameLock.lock()
        let pixelBuffer = snapshotPixelBuffer
        let frameNumber = snapshotFrameNumber
        let token = snapshotToken
        let generation = snapshotPresentationGeneration
        let geometry = snapshotPresentationGeometry
        let revision = bitmapRevisionLocked
        let isAcknowledged = snapshotPresentationIsAcknowledged
        snapshotFrameLock.unlock()
        guard isAcknowledged, let pixelBuffer, let geometry, let token, let generation,
              let projection = magnifier.sourceProjection(
                presentation: geometry,
                sourceCrop: sourceCrop,
                destinationFrame: destinationFrame
              ) else { return nil }

        // Bound each patch even on a very large Audience display. Crop and
        // resample inside Core Image before making any CPU-backed CGImage.
        let requestedScale = backingScale.isFinite ? max(1, backingScale) : 1
        let scale = min(requestedScale, 1_024 / max(
            projection.lensRect.width,
            projection.lensRect.height
        ))
        let outputSize = CGSize(
            width: max(1, ceil(projection.lensRect.width * scale)),
            height: max(1, ceil(projection.lensRect.height * scale))
        )

        // The projection includes the exact source crop and lens placement.
        // Neither a recycled buffer address nor an unchanged layout proves
        // that the frame is unchanged.
        if let previous, previous.renderer == ObjectIdentifier(self),
           previous.frameNumber == frameNumber, previous.projection == projection,
           previous.outputSize == outputSize, previous.bitmap.isStillAuthorized {
            return previous
        }

        let image = presentationImage(for: pixelBuffer)
        let crop = projection.normalizedSurfaceRect
        // Core Image's crop uses a bottom-left origin; composition geometry
        // and the accepted surface crop both use a top-left origin.
        let pixelRect = CGRect(
            x: image.extent.minX + crop.minX * image.extent.width,
            y: image.extent.minY + (1 - crop.maxY) * image.extent.height,
            width: crop.width * image.extent.width,
            height: crop.height * image.extent.height
        ).intersection(image.extent)
        guard !pixelRect.isNull, !pixelRect.isEmpty else { return nil }

        let patch = image.cropped(to: pixelRect)
            .transformed(by: CGAffineTransform(
                translationX: -pixelRect.minX,
                y: -pixelRect.minY
            ))
            .transformed(by: CGAffineTransform(
                scaleX: outputSize.width / pixelRect.width,
                y: outputSize.height / pixelRect.height
            ))
        guard let bitmap = Self.snapshotImageContext.createCGImage(
            patch,
            from: CGRect(origin: .zero, size: outputSize)
        ) else { return nil }

        guard let authorized = authorizedBitmap(
            bitmap, revision: revision, token: token, generation: generation
        ) else { return nil }
        return SourceMagnifierSnapshot(
            bitmap: authorized, renderer: ObjectIdentifier(self), frameNumber: frameNumber,
            projection: projection, outputSize: outputSize
        )
    }

    /// `reusingPublishedGeometry` is the geometry AppKit has already laid out,
    /// passed back in when the caller has established that it also describes
    /// this frame. Storing it instead of the frame's own geometry keeps the
    /// comparison baseline anchored to the acknowledged layout, so the admitted
    /// error can never accumulate across frames, and it leaves `geometryChanged`
    /// false so no revision, no observer notification and therefore no
    /// main-actor work is produced for a frame that changes no layout.
    private func publishSnapshotFrame(
        from sampleBuffer: CMSampleBuffer,
        geometry: SourcePresentationGeometry?,
        reusingPublishedGeometry: SourcePresentationGeometry? = nil,
        token: UUID,
        presentationGeneration: UUID,
        forceGeometryNotification: Bool
    ) -> PresentationGeometryUpdate? {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
        snapshotFrameLock.lock()
        var update: PresentationGeometryUpdate?
        if snapshotInterruption == nil, snapshotToken == token,
           snapshotPresentationGeneration == presentationGeneration {
            snapshotPixelBuffer = pixelBuffer
            snapshotFrameNumber &+= 1
            // Fail-safe for the window between the render-queue read of the
            // published geometry and this write. If anything nulled or replaced
            // it meanwhile, publish the frame's own geometry with its normal
            // notification, which is a nil-to-non-nil reveal carrying the
            // correct layout, rather than reviving a geometry that is gone.
            let publishedGeometry: SourcePresentationGeometry?
            if let reusingPublishedGeometry,
               snapshotPresentationGeometry == reusingPublishedGeometry {
                publishedGeometry = reusingPublishedGeometry
            } else {
                publishedGeometry = geometry
            }
            let geometryChanged = snapshotPresentationGeometry != publishedGeometry
            snapshotPresentationGeometry = publishedGeometry
            if forceGeometryNotification {
                snapshotPresentationIsAcknowledged = false
            }
            if geometryChanged || forceGeometryNotification {
                snapshotPresentationRevision &+= 1
                update = PresentationGeometryUpdate(
                    revision: snapshotPresentationRevision,
                    geometry: publishedGeometry
                )
            }
        }
        snapshotFrameLock.unlock()
        return update
    }

    private func replaceSnapshotAcceptance(
        token: UUID,
        presentationGeneration: UUID,
        isActivation: Bool = false
    ) {
        snapshotFrameLock.lock()
        // Pause/resume or replacement work may already be queued when Stop
        // synchronously revokes snapshots. Those generation updates cannot
        // reclaim a revoked token; only an explicit activation can do so.
        guard isActivation || snapshotToken == token else {
            snapshotFrameLock.unlock()
            return
        }
        if isActivation { snapshotInterruption = nil }
        snapshotToken = token
        snapshotPresentationGeneration = presentationGeneration
        snapshotPixelBuffer = nil
        snapshotPresentationGeometry = nil
        snapshotPresentationIsAcknowledged = false
        snapshotPresentationRevision &+= 1
        let update = PresentationGeometryUpdate(
            revision: snapshotPresentationRevision,
            geometry: nil
        )
        snapshotFrameLock.unlock()
        notifyPresentationGeometryObservers(with: update)
    }

    /// Blank or inactive input can arrive while the render queue is blocked.
    /// Retire earlier exports immediately and prevent a queued publish from
    /// restoring pixels until the ordinary presentation invalidation runs.
    func suspendSnapshots(token: UUID, until boundary: UUID) {
        snapshotFrameLock.lock()
        defer { snapshotFrameLock.unlock() }
        guard snapshotToken == token else { return }
        snapshotInterruption = boundary
        snapshotPixelBuffer = nil
        snapshotPresentationRevision &+= 1
    }

    func finishSnapshotInterruption(_ boundary: UUID) {
        snapshotFrameLock.lock()
        defer { snapshotFrameLock.unlock() }
        if snapshotInterruption == boundary { snapshotInterruption = nil }
    }

    /// Synchronously closes bitmap and magnifier access before asynchronous
    /// stream teardown. The existing tracked teardown still owns AVF flushing;
    /// queued frames and acknowledgements cannot restore this revoked token.
    func revokeSnapshotAcceptance(token: UUID) {
        snapshotFrameLock.lock()
        var update: PresentationGeometryUpdate?
        if snapshotToken == token {
            snapshotToken = nil
            snapshotPresentationGeneration = nil
            snapshotPixelBuffer = nil
            snapshotPresentationGeometry = nil
            snapshotPresentationIsAcknowledged = false
            snapshotPresentationRevision &+= 1
            update = PresentationGeometryUpdate(
                revision: snapshotPresentationRevision,
                geometry: nil
            )
        }
        snapshotFrameLock.unlock()
        if let update {
            notifyPresentationGeometryObservers(with: update)
        }
    }

    private func revokeAllSnapshotAcceptance() {
        snapshotFrameLock.lock()
        snapshotToken = nil
        snapshotPresentationGeneration = nil
        snapshotPixelBuffer = nil
        snapshotPresentationGeometry = nil
        snapshotPresentationIsAcknowledged = false
        snapshotPresentationRevision &+= 1
        let update = PresentationGeometryUpdate(
            revision: snapshotPresentationRevision,
            geometry: nil
        )
        snapshotFrameLock.unlock()
        notifyPresentationGeometryObservers(with: update)
    }

    private func clearSnapshotFrame() {
        snapshotFrameLock.lock()
        let hadFrame = snapshotPixelBuffer != nil || snapshotPresentationGeometry != nil
        snapshotPixelBuffer = nil
        snapshotPresentationGeometry = nil
        snapshotPresentationIsAcknowledged = false
        var update: PresentationGeometryUpdate?
        if hadFrame {
            snapshotPresentationRevision &+= 1
            update = PresentationGeometryUpdate(
                revision: snapshotPresentationRevision,
                geometry: nil
            )
        }
        snapshotFrameLock.unlock()
        if let update {
            notifyPresentationGeometryObservers(with: update)
        }
    }

    private func suppressSnapshotFrameForGeometryTransition()
        -> PresentationGeometryUpdate {
        snapshotFrameLock.lock()
        snapshotPixelBuffer = nil
        snapshotPresentationGeometry = nil
        snapshotPresentationIsAcknowledged = false
        snapshotPresentationRevision &+= 1
        let update = PresentationGeometryUpdate(
            revision: snapshotPresentationRevision,
            geometry: nil
        )
        snapshotFrameLock.unlock()
        return update
    }

    private func notifyPresentationGeometryObservers(
        with update: PresentationGeometryUpdate,
        completion: (@Sendable () -> Void)? = nil
    ) {
        presentationGeometryObserverLock.lock()
        let observers = Array(presentationGeometryObservers.values)
        presentationGeometryObserverLock.unlock()
        Task { @MainActor [self, renderQueue] in
            // Unstructured MainActor tasks are not an ordering primitive. If a
            // newer suppression or geometry was published while this task was
            // waiting, deliver that current state instead; an older callback
            // must never reveal a source that is now fail-closed.
            let currentUpdate = presentationGeometryUpdate()
            let deliveredUpdate = currentUpdate.revision > update.revision
                ? currentUpdate
                : update
            for observer in observers {
                observer(deliveredUpdate)
            }
            if let completion {
                // The acknowledgement is a presentation barrier, not merely a
                // Swift callback barrier. Commit AppKit/Core Animation's hide
                // or crop-frame mutations before AVFoundation can receive the
                // corresponding new IOSurface.
                CATransaction.flush()
                renderQueue.async(execute: completion)
            }
        }
    }

    private func clearPendingVideoFrameOnRenderQueue(token: UUID? = nil) {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        if token == nil || pendingVideoFrame?.token == token {
            pendingVideoFrame = nil
        }
        if pendingVideoFrame == nil {
            backpressure = RendererBackpressure()
            pendingObservationTime = nil
            stopRequestingMediaDataOnRenderQueue()
        }
    }

    private func stopRequestingMediaDataOnRenderQueue() {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        guard isRequestingMediaData else { return }
        videoRenderer.stopRequestingMediaData()
        isRequestingMediaData = false
    }

    /// Called on renderQueue after the target frame is enqueued.
    private func completeDeferredRedDotTransition(token: UUID) {
        pointerSnapshotLock.lock()
        guard deferredRedDotToken == token,
              requestedPointerToken == token,
              requestedPointerStyle == .redDot else {
            pointerSnapshotLock.unlock()
            return
        }
        deferredRedDotToken = nil
        requestedPointerStyle = .redDot
        pointerSnapshotLock.unlock()
        publishPointerSnapshot(latestPointerSnapshot)
    }

    private func publishPointerSnapshot(_ snapshot: PointerOverlaySnapshot?) {
        pointerSnapshotLock.lock()
        let availabilityHandler: PointerAvailabilityHandler?
        if requestedPointerStyle == .redDot,
           deferredRedDotToken == nil,
           snapshot?.token == requestedPointerToken {
            availabilityHandler = replacePublishedPointerSnapshotLocked(with: snapshot)
        } else {
            availabilityHandler = replacePublishedPointerSnapshotLocked(with: nil)
        }
        pointerSnapshotLock.unlock()
        notifyPointerAvailabilityChange(using: availabilityHandler)
    }

    private func clearPublishedPointerSnapshot(token: UUID? = nil) {
        pointerSnapshotLock.lock()
        var availabilityHandler: PointerAvailabilityHandler?
        if token == nil || publishedPointerSnapshot?.token == token {
            availabilityHandler = replacePublishedPointerSnapshotLocked(with: nil)
        }
        pointerSnapshotLock.unlock()
        notifyPointerAvailabilityChange(using: availabilityHandler)
    }

    /// Must be called while holding `pointerSnapshotLock`.
    private func replacePublishedPointerSnapshotLocked(
        with snapshot: PointerOverlaySnapshot?
    ) -> PointerAvailabilityHandler? {
        let availabilityChanged =
            (publishedPointerSnapshot == nil) != (snapshot == nil)
        publishedPointerSnapshot = snapshot
        return availabilityChanged ? pointerAvailabilityHandler : nil
    }

    private func notifyPointerAvailabilityChange(
        using handler: PointerAvailabilityHandler?
    ) {
        guard let handler else { return }
        Task { @MainActor in
            handler()
        }
    }
}

private struct PointerOverlaySnapshot: Sendable {
    let token: UUID
    let geometry: PointerFrameGeometry
}

struct PointerOverlayPosition: Sendable {
    let normalizedPosition: CGPoint
    let surfaceSize: CGSize
}

/// The minimal layer state changed while AppKit rasterizes a Stage screenshot.
/// The live display layer is never removed or reparented; restoration happens
/// synchronously on the main actor before the snapshot call returns.
@MainActor
struct SampleBufferBitmapSnapshotLayerState {
    let backingLayer: CALayer
    let displayLayer: AVSampleBufferDisplayLayer
    let previousContents: Any?
    let previousContentsGravity: CALayerContentsGravity
    let displayLayerWasHidden: Bool
    let sourceView: SampleBufferNSView
    let mask: CALayer
    let maskFrame: CGRect
    let maskRevision: UInt64
    let sourceBounds: CGRect
    let sourceFrame: CGRect

    /// The replacement bitmap covers the entire accepted surface. A
    /// changed clip or child placement invalidates the whole composition.
    var hasOriginalClip: Bool {
        sourceView.layer === backingLayer && backingLayer.mask === mask &&
            sourceView.snapshotMaskRevision == maskRevision &&
            mask.frame == maskFrame && sourceView.bounds == sourceBounds &&
            sourceView.frame == sourceFrame
    }

    func restore() {
        // Repair the current crop before returning to live presentation.
        // Never restore an old mask over a newer choice.
        if !hasOriginalClip { sourceView.updateVisibleSurfaceMask() }
        backingLayer.contents = previousContents
        backingLayer.contentsGravity = previousContentsGravity
        displayLayer.isHidden = displayLayerWasHidden
    }
}

final class SampleBufferNSView: NSView {
    private let renderer: SampleBufferRenderer
    /// Clips every audience-facing representation owned by the backing layer:
    /// live video, the local pointer, and the temporary bitmap used by PNG
    /// export. The crop wrapper can be wider or taller than the aspect-fitted
    /// crop, so clipping only at the wrapper bounds would reveal excluded
    /// source pixels in that margin.
    private let visibleSurfaceMaskLayer = CALayer()
    fileprivate private(set) var snapshotMaskRevision: UInt64 = 0
    private let pointerDotLayer = CAShapeLayer()
    private var pointerTimer: Timer?
    private let pointerLocation: () -> CGPoint?
    /// Normalized in the full accepted IOSurface. The crop wrapper moves the
    /// entire child view; this rectangle masks pixels outside the selected
    /// region and rejects a dot whose center is not audience-visible.
    private var visibleSurfaceCrop: CGRect? = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// The compositor grants pointer ownership to exactly one source view.
    /// This is independent of the renderer's cursor-safety state: inactive
    /// views keep receiving cursorless frames but never draw a local dot.
    private var isPointerOverlayEnabled = false
    private var pointerAppearance: PointerAppearance?

    override var isOpaque: Bool { false }

    init(renderer: SampleBufferRenderer,
         pointerLocation: @escaping () -> CGPoint? = { CGEvent(source: nil)?.location }) {
        self.renderer = renderer
        self.pointerLocation = pointerLocation
        super.init(frame: .zero)
        wantsLayer = true
        // Assigning the layer makes this view layer-hosting; suppress the
        // default actions before the layer is adopted. Without this, hiding or
        // revealing this view dissolves it, and re-hosting the shared display
        // layer in `viewDidMoveToWindow` cross-fades the whole tile.
        let backingLayer = CALayer()
        backingLayer.suppressImplicitPresentationActions()
        layer = backingLayer
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        layer?.masksToBounds = true
        // The mask and the pointer dot are manually created sublayers and are
        // delegate-less for the same reason. Their own writes are already made
        // inside disabled-actions transactions; suppressing here keeps that
        // true even if a future write forgets the transaction.
        visibleSurfaceMaskLayer.suppressImplicitPresentationActions()
        pointerDotLayer.suppressImplicitPresentationActions()
        visibleSurfaceMaskLayer.backgroundColor = NSColor.black.cgColor
        visibleSurfaceMaskLayer.isOpaque = true
        layer?.mask = visibleSurfaceMaskLayer
        configurePointerDotLayer()
        layer?.addSublayer(pointerDotLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updateVisibleSurfaceMask()
        synchronizeDisplayFrame()
        updatePointerOverlay()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateWindowStateObservers()
        guard window != nil else {
            // A view leaving its window must never steal the renderer from a
            // newer visible view that has already claimed the single layer.
            stopPointerTimer()
            return
        }
        if renderer.displayLayer.superlayer !== layer {
            renderer.displayLayer.removeFromSuperlayer()
            layer?.insertSublayer(renderer.displayLayer, at: 0)
        }
        if pointerDotLayer.superlayer !== layer {
            pointerDotLayer.removeFromSuperlayer()
            layer?.addSublayer(pointerDotLayer)
        }
        renderer.setPointerAvailabilityHandler { [weak self] in
            guard let self else { return }
            applyPointerAppearance(renderer.pointerAppearance())
            updatePointerTimerState()
        }
        synchronizeDisplayFrame()
        updatePointerTimerState()
    }

    override func viewDidHide() {
        super.viewDidHide()
        stopPointerTimer()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        // A ready but static source may never send another frame.
        updatePointerTimerState()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pointerDotLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    func setPointerOverlayEnabled(_ enabled: Bool) {
        guard isPointerOverlayEnabled != enabled else { return }
        isPointerOverlayEnabled = enabled
        if enabled {
            updatePointerTimerState()
        } else {
            stopPointerTimer()
        }
    }

    func setVisibleSurfaceCrop(_ crop: CGRect?) {
        guard visibleSurfaceCrop != crop else {
            updateVisibleSurfaceMask()
            return
        }
        visibleSurfaceCrop = crop
        updateVisibleSurfaceMask()
        updatePointerTimerState()
        updatePointerOverlay()
    }

    /// Commits the media layer's frame before a crop wrapper reveals this
    /// view. The explicit assignment preserves the invariant even when the
    /// view is hidden and currently owns the renderer's single shared display
    /// layer. Do not force an AppKit layout pass here: the geometry observer
    /// can run from its parent's existing `layout()` pass.
    func synchronizePresentationLayoutBeforeReveal(surfaceCrop: CGRect) {
        needsLayout = true
        // Always refresh the mask for the current bounds, even for the same
        // crop. setVisibleSurfaceCrop performs that update synchronously.
        setVisibleSurfaceCrop(surfaceCrop)
        synchronizeDisplayFrame()
    }

    /// A moving tile often keeps the same inner bounds. Check the live
    /// layer every time: another host may have resized or claimed it.
    private func synchronizeDisplayFrame() {
        let display = renderer.displayLayer
        guard display.superlayer === layer, display.frame != bounds else { return }
        // Snap video and mask together, including after a host transfer.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.frame = bounds
        CATransaction.commit()
    }

    /// `visibleSurfaceCrop` uses the compositor's top-left normalized
    /// coordinate system, while a non-flipped backing layer uses a bottom-left
    /// origin. Commit the one Y flip synchronously before a source is revealed.
    fileprivate func updateVisibleSurfaceMask() {
        let topLeftFrame = visibleSurfaceCrop.flatMap {
            SourceCropProjection.visibleSurfaceFrame(
                surfaceCrop: $0,
                surfaceSize: bounds.size
            )
        }
        let maskFrame = topLeftFrame.map {
            CGRect(
                x: bounds.minX + $0.minX,
                y: bounds.maxY - $0.maxY,
                width: $0.width,
                height: $0.height
            )
        } ?? .zero

        // Even with an unchanged crop, verify the actual clip before
        // reveal. A previous layout is not proof the layer still has it.
        guard let layer else { return }
        let detached = layer.mask !== visibleSurfaceMaskLayer
        let previous = visibleSurfaceMaskLayer.frame
        guard detached || previous != maskFrame else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        visibleSurfaceMaskLayer.frame = maskFrame
        if detached { layer.mask = visibleSurfaceMaskLayer }
        CATransaction.commit()
        // AppKit can lay out again *inside* cacheDisplay. Do not accept
        // an export just because that pass repaired its clip in time for
        // the final check. Compare actual frames after CA rounding.
        if StageWindowSnapshotter.isComposing,
           detached || previous != visibleSurfaceMaskLayer.frame {
            snapshotMaskRevision &+= 1
        }
    }

    /// Prepares an immutable replacement for the media layer, which AppKit's
    /// `cacheDisplay(in:to:)` cannot rasterize directly.
    func makeBitmapSnapshotImage() -> CGImage? {
        makeBitmapSnapshot()?.image
    }

    // A renderer has a single live display layer. A previous host must never
    // export that renderer or temporarily hide the video in a newer host.
    // Offscreen tiles can prepare frames before the first window attachment.
    var isCurrentSnapshotHost: Bool {
        guard let host = renderer.displayLayer.superlayer else { return window == nil }
        return host === layer
    }

    func makeBitmapSnapshot() -> SourceBitmapSnapshot? {
        guard isCurrentSnapshotHost else { return nil }
        return renderer.makeBitmapSnapshot { [weak self] geometry in
            (self?.superview as? CroppedSampleBufferNSView)?
                .synchronizeSnapshotGeometry(geometry)
        }
    }

    /// Installs the replacement behind existing pointer artwork. The caller
    /// owns one outer disabled-actions transaction and must restore the
    /// returned state in `defer` before yielding the main actor.
    func installBitmapSnapshotImage(
        _ image: CGImage
    ) -> SampleBufferBitmapSnapshotLayerState? {
        guard isCurrentSnapshotHost, let backingLayer = layer,
              backingLayer.mask === visibleSurfaceMaskLayer,
              !visibleSurfaceMaskLayer.frame.isEmpty else { return nil }
        let state = SampleBufferBitmapSnapshotLayerState(
            backingLayer: backingLayer,
            displayLayer: renderer.displayLayer,
            previousContents: backingLayer.contents,
            previousContentsGravity: backingLayer.contentsGravity,
            displayLayerWasHidden: renderer.displayLayer.isHidden,
            sourceView: self,
            mask: visibleSurfaceMaskLayer,
            maskFrame: visibleSurfaceMaskLayer.frame,
            maskRevision: snapshotMaskRevision,
            sourceBounds: bounds,
            sourceFrame: frame
        )
        backingLayer.contents = image
        backingLayer.contentsGravity = .resizeAspect
        renderer.displayLayer.isHidden = true
        return state
    }

    private func configurePointerDotLayer() {
        pointerDotLayer.isHidden = true
        pointerDotLayer.contentsScale = 2
        applyPointerAppearance(.presentationDefault)
    }

    private func applyPointerAppearance(_ appearance: PointerAppearance) {
        Self.applyPointerAppearance(appearance, replacing: pointerAppearance, to: pointerDotLayer)
        pointerAppearance = appearance
    }

    /// A slider can update both the preview and the Stage many times per
    /// second. Reuse the dot outline and colors while only the glow changes.
    static func applyPointerAppearance(
        _ appearance: PointerAppearance,
        replacing previous: PointerAppearance?,
        to dot: CAShapeLayer
    ) {
        guard previous != appearance else { return }
        let diameter = CGFloat(appearance.diameter)
        let sizeChanged = previous?.diameter != appearance.diameter
        let glowChanged = previous?.glow != appearance.glow

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if previous == nil {
            dot.strokeColor = NSColor.white.withAlphaComponent(0.74).cgColor
            dot.shadowOffset = .zero
        }
        if sizeChanged {
            let lineWidth = max(1, diameter * 0.075)
            let inset = max(1, lineWidth * 0.65)
            let bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            let path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
            dot.bounds = bounds
            dot.path = path
            dot.lineWidth = lineWidth
            dot.shadowPath = path
        }
        if previous?.color != appearance.color {
            let color = NSColor(
                srgbRed: CGFloat(appearance.color.red),
                green: CGFloat(appearance.color.green),
                blue: CGFloat(appearance.color.blue),
                alpha: 1
            ).cgColor
            dot.fillColor = color
            dot.shadowColor = color
        }
        if glowChanged {
            dot.shadowOpacity = Float(appearance.glow * 0.88)
        }
        if sizeChanged || glowChanged {
            dot.shadowRadius = diameter * CGFloat(0.10 + (appearance.glow * 0.28))
        }
        CATransaction.commit()
    }

    private var canTrackPointer: Bool {
        guard isPointerOverlayEnabled, visibleSurfaceCrop != nil,
              let layer, renderer.displayLayer.superlayer === layer,
              !isHiddenOrHasHiddenAncestor, let window, window.isVisible,
              !window.isMiniaturized, !NSApp.isHidden else { return false }
        return renderer.shouldSamplePointerLocation()
    }

    private func updatePointerTimerState() {
        guard canTrackPointer else {
            stopPointerTimer()
            return
        }
        guard pointerTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.updatePointerOverlay() }
        }
        pointerTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        updatePointerOverlay()
    }

    private func stopPointerTimer() {
        pointerTimer?.invalidate()
        pointerTimer = nil
        Self.presentPointerDot(pointerDotLayer, at: nil)
    }

    private func updateWindowStateObservers() {
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: window
        )
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowVisibilityDidChange(_:)),
                name: name,
                object: window
            )
        }
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowVisibilityDidChange(_:)),
                name: name,
                object: NSApp
            )
        }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        stopPointerTimer()
    }

    @objc private func windowVisibilityDidChange(_ notification: Notification) {
        updatePointerTimerState()
    }

    private func updatePointerOverlay() {
        guard canTrackPointer, let visibleSurfaceCrop else {
            stopPointerTimer()
            return
        }
        guard let globalPointer = pointerLocation(),
              let overlay = renderer.pointerOverlaySnapshot(at: globalPointer),
              overlay.normalizedPosition.x >= visibleSurfaceCrop.minX,
              overlay.normalizedPosition.x <= visibleSurfaceCrop.maxX,
              overlay.normalizedPosition.y >= visibleSurfaceCrop.minY,
              overlay.normalizedPosition.y <= visibleSurfaceCrop.maxY,
              let stagePoint = PointerProjection.stagePoint(
                  normalizedPosition: overlay.normalizedPosition,
                  surfaceSize: overlay.surfaceSize,
                  stageSize: bounds.size
              ) else {
            Self.presentPointerDot(pointerDotLayer, at: nil)
            return
        }

        Self.presentPointerDot(
            pointerDotLayer, at: CGPoint(x: stagePoint.x, y: bounds.height - stagePoint.y)
        )
    }

    /// The overlay is sampled at display cadence. Consult the layer itself so
    /// hiding, then re-entering at the same point still reveals the dot.
    static func presentPointerDot(_ dot: CAShapeLayer, at position: CGPoint?) {
        guard let position, position.x.isFinite, position.y.isFinite else {
            guard !dot.isHidden else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.isHidden = true
            CATransaction.commit()
            return
        }

        let hidden = dot.isHidden
        guard hidden || dot.position != position else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.position = position
        if hidden { dot.isHidden = false }
        CATransaction.commit()
    }
}
