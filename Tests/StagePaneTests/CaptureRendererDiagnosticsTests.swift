import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import StagePaneCore
import XCTest
@testable import StagePane

final class CaptureRendererDiagnosticsTests: XCTestCase {
    /// ScreenCaptureKit's delivery contract: the synthetic sample is immutable
    /// after it crosses to the renderer's serial queue.
    private struct Frame: @unchecked Sendable {
        let sampleBuffer: CMSampleBuffer
    }

    private final class WeakRenderer {
        weak var value: SampleBufferRenderer?
    }

    private final class Harness: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.capture.renderer.diagnostics")
        let token = UUID()
        let generation = UUID()
        let renderer: SampleBufferRenderer

        init() {
            renderer = SampleBufferRenderer(renderQueue: queue)
        }

        func onQueue(_ operation: @escaping @Sendable () -> Void) async {
            await withCheckedContinuation { continuation in
                queue.async {
                    operation()
                    continuation.resume()
                }
            }
        }

        func progress() async -> CaptureRendererProgressSnapshot {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    continuation.resume(returning: renderer.progressSnapshotOnRenderQueue())
                }
            }
        }
    }

    @MainActor
    func testPointerAppearanceOnlyWritesDependentLayerProperties() throws {
        final class Dot: CAShapeLayer {
            var outlines = 0
            var colors = 0
            var opacities = 0
            var radii = 0
            override var path: CGPath? { didSet { outlines += 1 } }
            override var fillColor: CGColor? { didSet { colors += 1 } }
            override var shadowOpacity: Float { didSet { opacities += 1 } }
            override var shadowRadius: CGFloat { didSet { radii += 1 } }
        }
        let dot = Dot()
        var previous: PointerAppearance?
        func apply(_ appearance: PointerAppearance) {
            SampleBufferNSView.applyPointerAppearance(appearance, replacing: previous, to: dot)
            previous = appearance
        }
        let first = PointerAppearance.presentationDefault
        apply(first)
        let outline = try XCTUnwrap(dot.path)
        XCTAssertEqual(dot.shadowPath, outline)
        XCTAssertEqual(dot.shadowOffset, .zero)
        XCTAssertNotNil(dot.strokeColor)
        XCTAssertEqual(dot.shadowColor, dot.fillColor)
        for _ in 0..<60 { apply(first) }

        let brighter = PointerAppearance(diameter: first.diameter, color: first.color, glow: 1)
        apply(brighter)
        XCTAssertEqual(dot.path, outline)
        XCTAssertEqual(dot.shadowOpacity, 0.88, accuracy: 0.0001)
        XCTAssertEqual(dot.shadowRadius, first.diameter * 0.38, accuracy: 0.0001)
        XCTAssertEqual([dot.outlines, dot.colors, dot.opacities, dot.radii], [1, 1, 2, 2])

        let blue = try XCTUnwrap(PointerRGBColor(hexRGB: "#0077FF"))
        apply(PointerAppearance(diameter: first.diameter, color: blue, glow: 1))
        XCTAssertEqual(dot.fillColor, NSColor(srgbRed: 0, green: 119.0 / 255, blue: 1, alpha: 1).cgColor)
        XCTAssertEqual(dot.shadowColor, dot.fillColor)
        XCTAssertEqual([dot.outlines, dot.colors, dot.opacities, dot.radii], [1, 2, 2, 2])

        apply(PointerAppearance(diameter: 64, color: blue, glow: 1))
        XCTAssertNotEqual(dot.path, outline)
        XCTAssertEqual(dot.path, dot.shadowPath)
        XCTAssertEqual(dot.bounds, CGRect(x: 0, y: 0, width: 64, height: 64))
        XCTAssertEqual(dot.lineWidth, 4.8, accuracy: 0.0001)
        XCTAssertEqual(dot.shadowRadius, 64 * 0.38, accuracy: 0.0001)
        XCTAssertEqual([dot.outlines, dot.colors, dot.opacities, dot.radii], [2, 2, 2, 3])
    }

    @MainActor
    func testPointerDotOnlyWritesForChangesAndReappearsAtTheSamePosition() {
        final class Dot: CAShapeLayer {
            var moves = 0
            var visibilityChanges = 0
            override var position: CGPoint { didSet { moves += 1 } }
            override var isHidden: Bool { didSet { visibilityChanges += 1 } }
        }
        let dot = Dot()
        dot.isHidden = true
        let first = CGPoint(x: 18.25, y: 76.125)
        let next = CGPoint(x: 18.5, y: 76.125)
        for _ in 0..<60 { SampleBufferNSView.presentPointerDot(dot, at: first) }
        XCTAssertEqual(dot.position, first)
        XCTAssertFalse(dot.isHidden)
        XCTAssertEqual(dot.moves, 1)
        XCTAssertEqual(dot.visibilityChanges, 2)

        SampleBufferNSView.presentPointerDot(dot, at: next)
        XCTAssertEqual(dot.position, next)
        XCTAssertEqual(dot.moves, 2)
        XCTAssertEqual(dot.visibilityChanges, 2)
        for _ in 0..<60 { SampleBufferNSView.presentPointerDot(dot, at: nil) }
        XCTAssertTrue(dot.isHidden)
        XCTAssertEqual(dot.visibilityChanges, 3)
        SampleBufferNSView.presentPointerDot(dot, at: next)
        XCTAssertFalse(dot.isHidden)
        XCTAssertEqual(dot.position, next)
        XCTAssertEqual(dot.visibilityChanges, 4)
        SampleBufferNSView.presentPointerDot(dot, at: CGPoint(x: CGFloat.nan, y: 2))
        XCTAssertTrue(dot.isHidden)
        XCTAssertEqual(dot.position, next)
        XCTAssertNil(dot.animationKeys())
    }

    // Exercise AppKit visibility and layer ownership without ordering a window
    // onto the desktop or consulting the system pointer.
    @MainActor
    private final class PointerTestWindow: NSWindow {
        var presented = true
        override var isVisible: Bool { presented }
    }

    @MainActor
    func testStaticPointerRestartsWhenItsAncestorOrWindowReturns() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        harness.renderer.setPointerStyle(.redDot)
        harness.renderer.activate(token: harness.token, showsCursor: false,
                                  presentationGeneration: harness.generation)
        try await accept(makeFrame(status: .complete), in: harness, generation: harness.generation)
        let (window, root) = pointerCanvas()
        defer { window.contentView = nil }
        let parent = NSView(frame: root.bounds)
        root.addSubview(parent)
        var samples = 0
        let view = SampleBufferNSView(renderer: harness.renderer) {
            samples += 1
            return CGPoint(x: 20, y: 20)
        }
        view.frame = parent.bounds
        parent.addSubview(view)
        view.setPointerOverlayEnabled(true)
        let dot = try XCTUnwrap(view.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        XCTAssertFalse(dot.isHidden)
        let original = dot.position
        parent.isHidden = true
        XCTAssertTrue(dot.isHidden)
        let idle = samples
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(samples, idle)
        parent.isHidden = false
        XCTAssertFalse(dot.isHidden)
        XCTAssertGreaterThan(samples, idle)
        XCTAssertEqual(dot.position, original)

        window.presented = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(dot.isHidden)
        window.presented = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(dot.isHidden)
        view.setVisibleSurfaceCrop(nil)
        parent.isHidden = true
        parent.isHidden = false
        XCTAssertTrue(dot.isHidden)
        view.setVisibleSurfaceCrop(CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertFalse(dot.isHidden)
        view.setPointerOverlayEnabled(false)
        parent.isHidden = true
        parent.isHidden = false
        XCTAssertTrue(dot.isHidden)
    }

    @MainActor
    func testOnlyTheCurrentDisplayLayerHostMayShowOrSampleTheDot() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        harness.renderer.setPointerStyle(.redDot)
        harness.renderer.activate(token: harness.token, showsCursor: false,
                                  presentationGeneration: harness.generation)
        try await accept(makeFrame(status: .complete), in: harness, generation: harness.generation)
        let (window, root) = pointerCanvas()
        defer { window.contentView = nil }
        var firstSamples = 0
        let first = SampleBufferNSView(renderer: harness.renderer) {
            firstSamples += 1
            return CGPoint(x: 20, y: 20)
        }
        first.frame = root.bounds
        root.addSubview(first)
        first.setPointerOverlayEnabled(true)
        let oldDot = try XCTUnwrap(first.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        XCTAssertFalse(oldDot.isHidden)
        let replacement = SampleBufferNSView(renderer: harness.renderer) { CGPoint(x: 30, y: 30) }
        replacement.frame = root.bounds
        root.addSubview(replacement)
        XCTAssertTrue(oldDot.isHidden)
        replacement.setPointerOverlayEnabled(true)
        let newDot = try XCTUnwrap(replacement.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        XCTAssertFalse(newDot.isHidden)
        let idle = firstSamples
        first.isHidden = true
        first.isHidden = false
        first.needsLayout = true
        first.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertEqual(firstSamples, idle)
        XCTAssertTrue(oldDot.isHidden)
        XCTAssertFalse(newDot.isHidden)

        first.removeFromSuperview()
        root.addSubview(first)
        XCTAssertTrue(newDot.isHidden)
        XCTAssertFalse(oldDot.isHidden)
        XCTAssertGreaterThan(firstSamples, idle)
        XCTAssertTrue(harness.renderer.displayLayer.superlayer === first.layer)
    }

    @MainActor
    private func pointerCanvas() -> (PointerTestWindow, NSView) {
        _ = NSApplication.shared
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let window = PointerTestWindow(contentRect: root.bounds, styleMask: .borderless,
                                       backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        return (window, root)
    }

    func testContinuousBackpressureRequestsOneRecoveryAtTheDeadline() {
        var pressure = RendererBackpressure()
        for index in 0...600 {
            let timestamp = 100 + Double(index) / 60
            XCTAssertEqual(pressure.shouldRecover(at: timestamp), index == 60,
                           "Only one recovery while the renderer cannot accept frames")
        }
    }

    func testBackpressureRestartsAfterAGapOrClockDiscontinuity() {
        var pressure = RendererBackpressure()
        for timestamp: TimeInterval in [0, 0.5, 1.01, 1.5, 0.75, 1.25] {
            XCTAssertFalse(pressure.shouldRecover(at: timestamp))
        }
        XCTAssertTrue(pressure.shouldRecover(at: 1.75))
    }

    func testIsolatedFramesAndRepeatedCallbacksNeverRequestRecovery() {
        var pressure = RendererBackpressure()
        for index in 0...60 {
            let now = Double(index)
            XCTAssertFalse(pressure.shouldRecover(at: now))
            XCTAssertFalse(pressure.shouldRecover(at: now))
        }
        XCTAssertFalse(pressure.shouldRecover(at: .infinity))
        XCTAssertFalse(pressure.shouldRecover(at: .nan))
    }

    @MainActor
    func testQuietMonitorPreservesStaticImageGeometryAndLaserWithoutRecovery() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        let frame = try makeFrame(status: .complete)
        harness.renderer.setPointerStyle(.redDot)
        harness.renderer.activate(token: harness.token, showsCursor: false,
                                  presentationGeneration: harness.generation)
        try await accept(frame, in: harness, generation: harness.generation)

        let view = CroppedSampleBufferNSView(renderer: harness.renderer)
        view.update(frame: CGRect(x: 0, y: 0, width: 400, height: 200),
                    sourceCrop: .fullSource)
        let geometry = try XCTUnwrap(harness.renderer.presentationGeometry())
        let image = try XCTUnwrap(view.makeBitmapSnapshotImage())
        let pointer = try XCTUnwrap(harness.renderer.pointerOverlaySnapshot(at: CGPoint(x: 20, y: 20)))
        XCTAssertTrue(harness.renderer.shouldSamplePointerLocation())

        // The production monitor first fires after ten seconds, with one
        // second of permitted timer leeway. A legitimately static source may
        // send neither complete nor idle callbacks throughout this interval.
        try await Task.sleep(for: .seconds(12))
        let progress = await harness.progress()

        XCTAssertEqual(progress.completeFrames, 1)
        XCTAssertEqual(progress.idleFrames, 0)
        XCTAssertEqual(progress.enqueuedFrames, 1)
        XCTAssertEqual(progress.recoveryFlushes, 0,
                       "Quiet input is diagnostic information, not permission to reset rendering")
        XCTAssertFalse(progress.hasPendingFrame)
        XCTAssertFalse(progress.isRecovering)
        XCTAssertFalse(progress.isFlushingPresentation)
        XCTAssertEqual(harness.renderer.presentationGeometry(), geometry)
        XCTAssertTrue(harness.renderer.shouldSamplePointerLocation())
        let retainedPointer = try XCTUnwrap(harness.renderer.pointerOverlaySnapshot(at: CGPoint(x: 20, y: 20)))
        XCTAssertEqual(retainedPointer.normalizedPosition, pointer.normalizedPosition)
        XCTAssertEqual(retainedPointer.surfaceSize, pointer.surfaceSize)
        let retainedImage = try XCTUnwrap(view.makeBitmapSnapshotImage())
        XCTAssertEqual(retainedImage.width, image.width)
        XCTAssertEqual(retainedImage.height, image.height)
        XCTAssertEqual(retainedImage.dataProvider?.data as Data?, image.dataProvider?.data as Data?)
    }

    @MainActor
    func testGenerationBoundaryRejectsStaleCallbacksWithoutChangingCurrentProgress() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        let complete = try makeFrame(status: .complete)
        let idle = try makeFrame(status: .idle)
        harness.renderer.activate(token: harness.token, showsCursor: false,
                                  presentationGeneration: harness.generation)
        try await accept(complete, in: harness, generation: harness.generation)

        let nextGeneration = UUID()
        await harness.onQueue {
            harness.renderer.invalidatePresentationOnRenderQueue(
                token: harness.token,
                presentationGeneration: nextGeneration
            ) {
                harness.renderer.finishPresentationInvalidationOnRenderQueue(
                    token: harness.token,
                    presentationGeneration: nextGeneration
                )
            }
        }
        XCTAssertNil(harness.renderer.presentationGeometry())
        try await accept(complete, in: harness, generation: nextGeneration)
        await harness.onQueue {
            harness.renderer.enqueue(idle.sampleBuffer, token: harness.token,
                                     presentationGeneration: nextGeneration)
        }
        let acceptedGeometry = try XCTUnwrap(harness.renderer.presentationGeometry())

        await harness.onQueue {
            harness.renderer.enqueue(complete.sampleBuffer, token: harness.token,
                                     presentationGeneration: harness.generation)
            harness.renderer.enqueue(idle.sampleBuffer, token: UUID(),
                                     presentationGeneration: nextGeneration)
            harness.renderer.invalidatePresentationOnRenderQueue(
                token: UUID(), presentationGeneration: UUID(), completion: {}
            )
            harness.renderer.advanceEmptyPresentationGenerationOnRenderQueue(
                token: UUID(), presentationGeneration: UUID()
            )
        }
        let progress = await harness.progress()
        XCTAssertEqual(progress.completeFrames, 1)
        XCTAssertEqual(progress.idleFrames, 1)
        XCTAssertEqual(progress.enqueuedFrames, 1)
        XCTAssertEqual(progress.recoveryFlushes, 0)
        XCTAssertFalse(progress.hasPendingFrame)
        XCTAssertFalse(progress.isRecovering)
        XCTAssertFalse(progress.isFlushingPresentation)
        XCTAssertEqual(harness.renderer.presentationGeometry(), acceptedGeometry,
                       "Obsolete callbacks must neither refill nor clear the current presentation")
    }

    @MainActor
    func testProgressTimerDoesNotRetainADeactivatedRenderer() async throws {
        let queue = DispatchQueue(label: "test.capture.renderer.diagnostics.lifetime")
        let token = UUID()
        let generation = UUID()
        let frame = try makeFrame(status: .idle)
        var renderer: SampleBufferRenderer? = SampleBufferRenderer(renderQueue: queue)
        let releasedRenderer = WeakRenderer()
        releasedRenderer.value = renderer
        renderer?.activate(token: token, showsCursor: false, presentationGeneration: generation)
        // An idle callback arms the actual production timer without requiring
        // any AppKit view or geometry observer to own the renderer.
        await withCheckedContinuation { continuation in
            let activeRenderer = renderer!
            queue.async {
                activeRenderer.enqueue(frame.sampleBuffer, token: token,
                                       presentationGeneration: generation)
                continuation.resume()
            }
        }
        await withCheckedContinuation { continuation in
            renderer?.deactivate(token: token) { continuation.resume() }
        }
        renderer = nil
        // Let already queued MainActor suppression notifications finish. This
        // must not require waiting for the next ten-second timer deadline.
        for _ in 0..<20 where releasedRenderer.value != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(releasedRenderer.value)
    }

    @MainActor
    private func accept(_ frame: Frame, in harness: Harness, generation: UUID) async throws {
        let accepted = expectation(description: "Synthetic frame geometry is published")
        var observed = false
        let observer = harness.renderer.addPresentationGeometryObserver { update in
            if update.geometry != nil, !observed {
                observed = true
                accepted.fulfill()
            }
        }
        defer { harness.renderer.removePresentationGeometryObserver(observer) }
        await harness.onQueue {
            harness.renderer.enqueue(frame.sampleBuffer, token: harness.token,
                                     presentationGeneration: generation)
        }
        await fulfillment(of: [accepted], timeout: 3)
        await harness.onQueue {}
        XCTAssertNotNil(harness.renderer.presentationGeometry())
    }

    private func makeFrame(status: SCFrameStatus) throws -> Frame {
        let width = 200
        let height = 100
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &pixelBuffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        if let base = CVPixelBufferGetBaseAddress(pixels) {
            memset(base, 64, CVPixelBufferGetBytesPerRow(pixels) * height)
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: .invalid,
                                       presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                       decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixels,
            formatDescription: try XCTUnwrap(format), sampleTiming: &timing,
            sampleBufferOut: &sample), noErr)
        let buffer = try XCTUnwrap(sample)
        let array = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true))
        let attachments = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: NSMutableDictionary.self)
        let rect = CGRect(x: 0, y: 0, width: width, height: height).dictionaryRepresentation
        attachments[SCStreamFrameInfo.status.rawValue] = status.rawValue
        attachments[SCStreamFrameInfo.contentRect.rawValue] = rect
        attachments[SCStreamFrameInfo.screenRect.rawValue] = rect
        attachments[SCStreamFrameInfo.contentScale.rawValue] = CGFloat(1)
        attachments[SCStreamFrameInfo.scaleFactor.rawValue] = CGFloat(1)
        return Frame(sampleBuffer: buffer)
    }
}
