import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import StagePaneCore
import XCTest
@testable import StagePane

final class StageSnapshotAuthorizationTests: XCTestCase {
    private struct Frame: @unchecked Sendable {
        let sampleBuffer: CMSampleBuffer
    }

    private final class Harness: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.snapshot.authorization")
        let renderer: SampleBufferRenderer
        let token = UUID()
        let generation = UUID()

        init() {
            renderer = SampleBufferRenderer(renderQueue: queue)
            renderer.activate(token: token, showsCursor: false,
                              presentationGeneration: generation)
        }

        func onQueue(_ operation: @escaping @Sendable () -> Void) async {
            await withCheckedContinuation { continuation in
                queue.async {
                    operation()
                    continuation.resume()
                }
            }
        }
    }

    /// Injects a render-queue boundary after all source images are converted,
    /// at the point AppKit begins assembling them into the export bitmap.
    private final class SnapshotRootView: NSView {
        var beforeCaching: (() -> Void)?
        var afterCaching: (() -> Void)?

        override func cacheDisplay(in rect: NSRect, to bitmapImageRep: NSBitmapImageRep) {
            beforeCaching?()
            super.cacheDisplay(in: rect, to: bitmapImageRep)
            afterCaching?()
        }
    }

    @MainActor
    private func makeLens(
        renderer: SampleBufferRenderer, root: NSView
    ) throws -> (StageMagnifierSourcesNSView, StageCompositeEntry, StageMagnifierGeometry) {
        let geometry = try XCTUnwrap(StageMagnifierGeometry(
            canvasSize: root.bounds.size, normalizedPosition: CGPoint(x: 0.5, y: 0.5)
        ))
        let lens = StageMagnifierSourcesNSView(frame: geometry.lensFrame)
        root.addSubview(lens)
        let entry = StageCompositeEntry(
            id: StageSourceID(rawValue: "synthetic-lens"),
            frame: NormalizedStageRect(x: 0, y: 0, width: 1, height: 1),
            sourceCrop: .fullSource, isVisible: true, renderer: renderer
        )
        lens.update(entries: [entry], geometry: geometry)
        return (lens, entry, geometry)
    }

    @MainActor
    func testAnExportRequiresTheSameSurfaceMaskThroughComposition() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 144), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let tile = try XCTUnwrap(root.subviews.first?.subviews.first as? CroppedSampleBufferNSView)
        let video = try XCTUnwrap(tile.subviews.first)
        let layer = try XCTUnwrap(video.layer)
        let crop = NormalizedSourceRect(x: 0.2, y: 0.1, width: 0.5, height: 0.6)
        tile.update(sourceCrop: crop)
        let original = try StageWindowSnapshotter.capture(contentView: root)
        let mask = try XCTUnwrap(layer.mask)
        let clipped = mask.frame
        XCTAssertNotEqual(clipped, video.bounds)
        for detach in [false, true] {
            root.beforeCaching = {
                if detach { layer.mask = nil } else { mask.frame = video.bounds }
            }
            XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
                XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
            }
            root.beforeCaching = nil
            let retried = try StageWindowSnapshotter.capture(contentView: root)
            XCTAssertTrue(layer.mask === mask)
            XCTAssertEqual(mask.frame, clipped)
            XCTAssertEqual(retried.pngData, original.pngData)
        }

        // Without another AppKit layout, check the installed mask and
        // inner video placement as they stand when caching returns.
        for move in [false, true] {
            root.afterCaching = {
                if move {
                    video.setFrameOrigin(CGPoint(x: 3, y: 1))
                } else {
                    layer.mask = nil
                }
            }
            XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
                XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
            }
            root.afterCaching = nil
            XCTAssertTrue(layer.mask === mask)
            XCTAssertEqual(try StageWindowSnapshotter.capture(contentView: root).pngData, original.pngData)
        }
    }

    @MainActor
    func testReusingSourceIDCannotDisplayOrExportThePreviousRenderer() async throws {
        let first = Harness()
        let second = Harness()
        defer {
            first.renderer.deactivate(token: first.token)
            second.renderer.deactivate(token: second.token)
        }
        try await accept(makeFrame(value: 64), in: first)
        let (window, root) = makeCanvas(renderers: [first.renderer])
        defer { window.contentView = nil }
        let composite = try XCTUnwrap(root.subviews.first as? StageCompositeNSView)
        let previous = try XCTUnwrap(composite.subviews.first)
        let original = try StageWindowSnapshotter.capture(contentView: root)
        let replacement = StageCompositeEntry(
            id: StageSourceID(rawValue: "synthetic-0"), frame: .fullCanvas,
            sourceCrop: .fullSource, isVisible: true, renderer: second.renderer
        )

        // Another canvas may still legitimately be using the earlier renderer.
        composite.update(entries: [replacement])
        let current = try XCTUnwrap(composite.subviews.first as? CroppedSampleBufferNSView)
        XCTAssertNil(previous.superview)
        XCTAssertFalse(previous === current)
        XCTAssertTrue(try XCTUnwrap(current.subviews.first).isHidden)
        XCTAssertNil(current.makeBitmapSnapshot())
        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
        }

        try await accept(makeFrame(value: 240), in: second)
        XCTAssertTrue(second.renderer.displayLayer.superlayer === current.subviews.first?.layer)
        let updated = try StageWindowSnapshotter.capture(contentView: root)
        XCTAssertNotEqual(updated.pngData, original.pngData)
        first.renderer.revokeSnapshotAcceptance(token: first.token)
        XCTAssertNoThrow(try StageWindowSnapshotter.capture(contentView: root))
    }

    @MainActor
    func testPreviousCanvasCannotExportOrHideTheNewHostsVideo() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 144), in: harness)
        let (first, oldRoot) = makeCanvas(renderers: [harness.renderer])
        defer { first.contentView = nil }
        let tile = try XCTUnwrap(oldRoot.subviews.first?.subviews.first as? CroppedSampleBufferNSView)
        let frame = try XCTUnwrap(tile.makeBitmapSnapshotImage())
        let original = try StageWindowSnapshotter.capture(contentView: oldRoot)
        let (second, newRoot) = makeCanvas(renderers: [harness.renderer])
        defer { second.contentView = nil }
        let video = harness.renderer.displayLayer
        let newLayer = try XCTUnwrap(newRoot.subviews.first?.subviews.first?.subviews.first?.layer)
        XCTAssertTrue(video.superlayer === newLayer)
        XCTAssertNil(tile.makeBitmapSnapshot())
        let replacement = tile.installBitmapSnapshotImage(frame)
        XCTAssertNil(replacement)
        replacement?.restore()
        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: oldRoot)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
        }
        XCTAssertFalse(video.isHidden)
        XCTAssertTrue(video.superlayer === newLayer)
        let current = try StageWindowSnapshotter.capture(contentView: newRoot)
        XCTAssertEqual(original.pngData, current.pngData)
    }

    @MainActor
    func testDisplayLayerTransferDuringCompositionInvalidatesOnlyThatExport() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 160), in: harness)
        let (first, root) = makeCanvas(renderers: [harness.renderer])
        var next: (NSWindow, SnapshotRootView)?
        defer {
            first.contentView = nil
            next?.0.contentView = nil
        }
        root.beforeCaching = { next = self.makeCanvas(renderers: [harness.renderer]) }
        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
        }
        root.beforeCaching = nil
        let current = try XCTUnwrap(next?.1)
        XCTAssertFalse(harness.renderer.displayLayer.isHidden)
        XCTAssertNoThrow(try StageWindowSnapshotter.capture(contentView: current))
    }

    @MainActor
    func testReturningDisplayLayerBeforeEncodingDoesNotReviveAnExport() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 208), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        root.beforeCaching = { [unowned root] in
            let (other, _) = self.makeCanvas(renderers: [harness.renderer])
            window.contentView = nil
            window.contentView = root
            other.contentView = nil
        }
        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
        }
        root.beforeCaching = nil
        XCTAssertFalse(harness.renderer.displayLayer.isHidden)
        XCTAssertNoThrow(try StageWindowSnapshotter.capture(contentView: root))
    }

    @MainActor
    func testReplacingAVisibleRendererDuringCompositionRejectsThatExport() async throws {
        let first = Harness()
        let second = Harness()
        defer {
            first.renderer.deactivate(token: first.token)
            second.renderer.deactivate(token: second.token)
        }
        try await accept(makeFrame(value: 64), in: first)
        try await accept(makeFrame(value: 240), in: second)
        let (window, root) = makeCanvas(renderers: [first.renderer])
        defer { window.contentView = nil }
        let composite = try XCTUnwrap(root.subviews.first as? StageCompositeNSView)
        let replacement = StageCompositeEntry(
            id: StageSourceID(rawValue: "synthetic-0"), frame: .fullCanvas,
            sourceCrop: .fullSource, isVisible: true, renderer: second.renderer
        )
        root.beforeCaching = { composite.update(entries: [replacement]) }
        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
        }
        root.beforeCaching = nil
        XCTAssertNoThrow(try StageWindowSnapshotter.capture(contentView: root))
    }

    @MainActor
    func testCropOrFrameChangeDuringExportRejectsEvenAReusedSourceView() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 64), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let composite = try XCTUnwrap(root.subviews.first as? StageCompositeNSView)
        let tile = try XCTUnwrap(composite.subviews.first as? CroppedSampleBufferNSView)
        let crop = NormalizedSourceRect(x: 0, y: 0, width: 0.5, height: 1)
        for frame in [NormalizedStageRect.fullCanvas, .init(x: 0, y: 0, width: 0.6, height: 1)] {
            let entry = StageCompositeEntry(
                id: StageSourceID(rawValue: "synthetic-0"), frame: frame,
                sourceCrop: crop, isVisible: true, renderer: harness.renderer
            )
            root.beforeCaching = { composite.update(entries: [entry]) }
            XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
                XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
            }
            XCTAssertTrue(composite.subviews.first === tile)
            // The same update is harmless after the new crop has settled.
            XCTAssertNoThrow(try StageWindowSnapshotter.capture(contentView: root))
            XCTAssertFalse(harness.renderer.displayLayer.isHidden)
            root.beforeCaching = nil
        }
    }

    @MainActor
    func testRestoringTheOriginalCropAfterCompositionStillInvalidatesThatExport() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 95), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let tile = try XCTUnwrap(root.subviews.first?.subviews.first as? CroppedSampleBufferNSView)
        let restricted = NormalizedSourceRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        tile.update(sourceCrop: restricted)
        root.beforeCaching = { tile.update(sourceCrop: .fullSource) }
        root.afterCaching = { tile.update(sourceCrop: restricted) }
        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
        }
        root.beforeCaching = nil
        root.afterCaching = nil
        XCTAssertFalse(StageWindowSnapshotter.isComposing)
        XCTAssertNoThrow(try StageWindowSnapshotter.capture(contentView: root))
        XCTAssertFalse(StageWindowSnapshotter.isComposing)
    }

    @MainActor
    func testExportCannotMixAnOldCanvasWithAChangedOrDetachedLens() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 100), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let (lens, entry, geometry) = try makeLens(renderer: harness.renderer, root: root)
        defer { lens.stop() }
        let moved = try XCTUnwrap(StageMagnifierGeometry(
            canvasSize: root.bounds.size, normalizedPosition: CGPoint(x: 0.2, y: 0.3)
        ))
        let cropped = StageCompositeEntry(
            id: entry.id, frame: entry.frame,
            sourceCrop: NormalizedSourceRect(x: 0.5, y: 0, width: 0.5, height: 1),
            isVisible: true, renderer: harness.renderer
        )
        let changes: [() -> Void] = [
            { lens.update(entries: [cropped], geometry: geometry) },
            { lens.update(entries: [cropped], geometry: moved) },
            { lens.removeFromSuperview() },
            { root.addSubview(lens) }
        ]
        for change in changes {
            root.beforeCaching = change
            XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
                XCTAssertEqual(error as? StageWindowSnapshotError, .magnifierFrameUnavailable)
            }
            root.beforeCaching = nil
            XCTAssertNoThrow(try StageWindowSnapshotter.capture(contentView: root))
        }
        root.beforeCaching = { lens.update(entries: [cropped], geometry: moved) }
        XCTAssertNoThrow(try StageWindowSnapshotter.capture(contentView: root))
        root.beforeCaching = nil
    }

    @MainActor
    func testLensOnlyPollsOverlappingVisibleTilesAndRecoversWithoutAnotherLayout() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let (lens, entry, center) = try makeLens(renderer: harness.renderer, root: root)
        defer { lens.stop() }

        // A visible tile with a delayed first frame must keep polling.
        XCTAssertTrue(lens.isRefreshing)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
        try await accept(makeFrame(value: 99), in: harness)
        lens.refreshFrames()
        let layer = try XCTUnwrap(lens.layer?.sublayers?.first)
        XCTAssertNotNil(layer.contents)
        XCTAssertEqual(lens.installedBitmaps.count, 1)

        let tile = StageCompositeEntry(
            id: entry.id, frame: NormalizedStageRect(x: 0, y: 0, width: 0.3, height: 1),
            sourceCrop: entry.sourceCrop, isVisible: true, renderer: entry.renderer
        )
        lens.update(entries: [tile], geometry: center)
        XCTAssertFalse(lens.isRefreshing)
        XCTAssertNil(layer.contents)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
        let left = try XCTUnwrap(StageMagnifierGeometry(
            canvasSize: root.bounds.size, normalizedPosition: CGPoint(x: 0.15, y: 0.5)
        ))
        lens.update(entries: [tile], geometry: left)
        XCTAssertTrue(lens.isRefreshing)
        XCTAssertNotNil(layer.contents)
        let hidden = StageCompositeEntry(
            id: tile.id, frame: tile.frame, sourceCrop: tile.sourceCrop, isVisible: false, renderer: tile.renderer
        )
        lens.update(entries: [hidden], geometry: left)
        lens.refreshFrames()
        XCTAssertFalse(lens.isRefreshing)
        XCTAssertNil(layer.contents)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)

        lens.update(entries: [entry], geometry: center)
        XCTAssertTrue(lens.isRefreshing)
        XCTAssertNotNil(layer.contents)
        lens.update(entries: [], geometry: center)
        XCTAssertFalse(lens.isRefreshing)
        XCTAssertNil(layer.contents)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
    }

    @MainActor
    func testLensTimerFollowsCanvasSizeAndWindowLifetime() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 65), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let (lens, _, geometry) = try makeLens(renderer: harness.renderer, root: root)

        lens.frame = .zero
        lens.layoutSubtreeIfNeeded()
        XCTAssertFalse(lens.isRefreshing)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
        lens.frame = geometry.lensFrame
        lens.layoutSubtreeIfNeeded()
        XCTAssertTrue(lens.isRefreshing)
        XCTAssertEqual(lens.installedBitmaps.count, 1)
        lens.removeFromSuperview()
        XCTAssertFalse(lens.isRefreshing)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
        root.addSubview(lens)
        XCTAssertTrue(lens.isRefreshing)
        XCTAssertEqual(lens.installedBitmaps.count, 1)
        lens.stop()
        lens.refreshFrames()
        XCTAssertFalse(lens.isRefreshing)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
    }

    @MainActor
    func testColorInversionRefreshesAStationaryLensWithoutAnotherFrame() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 64), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let (lens, _, _) = try makeLens(renderer: harness.renderer, root: root)
        defer { lens.stop() }
        let original = try XCTUnwrap(lens.installedBitmaps.first)
        let originalBytes = try XCTUnwrap(original.image.dataProvider?.data) as Data
        let canvas = try XCTUnwrap(harness.renderer.makeBitmapSnapshot { _ in })

        harness.renderer.setColorInverted(true)
        XCTAssertFalse(original.isStillAuthorized)
        XCTAssertFalse(canvas.isStillAuthorized)
        lens.refreshFrames()
        let inverted = try XCTUnwrap(lens.installedBitmaps.first)
        XCTAssertNotEqual(try XCTUnwrap(inverted.image.dataProvider?.data) as Data, originalBytes)
        harness.renderer.setColorInverted(true)
        lens.refreshFrames()
        XCTAssertTrue(inverted.isStillAuthorized)
        XCTAssertTrue(lens.installedBitmaps.first?.image === inverted.image)

        harness.renderer.setColorInverted(false)
        lens.refreshFrames()
        let restored = try XCTUnwrap(lens.installedBitmaps.first)
        XCTAssertEqual(try XCTUnwrap(restored.image.dataProvider?.data) as Data, originalBytes)
        XCTAssertFalse(original.isStillAuthorized)
        XCTAssertFalse(inverted.isStillAuthorized)
        XCTAssertTrue(restored.isStillAuthorized)
    }

    @MainActor
    func testColorInversionDuringExportInvalidatesOnlyTheCurrentComposition() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 64), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        root.beforeCaching = {
            harness.renderer.setColorInverted(true)
            harness.renderer.setColorInverted(false)
        }
        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
        }
        root.beforeCaching = nil
        _ = try StageWindowSnapshotter.capture(contentView: root)
        XCTAssertFalse(harness.renderer.displayLayer.isHidden)
    }

    @MainActor
    func testStationaryLensReusesOnlyTheSameFrameAndProjection() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 64), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let (lens, entry, geometry) = try makeLens(renderer: harness.renderer, root: root)
        defer { lens.stop() }
        let layer = try XCTUnwrap(lens.layer?.sublayers?.first)
        let original = try XCTUnwrap(layer.contents) as AnyObject
        lens.refreshFrames()
        XCTAssertTrue(original === layer.contents as AnyObject?)

        let moved = try XCTUnwrap(StageMagnifierGeometry(
            canvasSize: root.bounds.size, normalizedPosition: CGPoint(x: 0.65, y: 0.5)
        ))
        lens.update(entries: [entry], geometry: moved)
        let shifted = try XCTUnwrap(layer.contents) as AnyObject
        XCTAssertFalse(original === shifted)
        lens.refreshFrames()
        XCTAssertTrue(shifted === layer.contents as AnyObject?)

        let next = try makeFrame(value: 192)
        await harness.onQueue {
            harness.renderer.enqueue(next.sampleBuffer, token: harness.token,
                                     presentationGeneration: harness.generation)
        }
        // The media renderer can temporarily apply backpressure. Await the
        // actual second presentation before inspecting its patch.
        for _ in 0..<200 {
            let count = harness.queue.sync { harness.renderer.progressSnapshotOnRenderQueue().enqueuedFrames }
            if count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        lens.refreshFrames()
        let advanced = try XCTUnwrap(layer.contents) as AnyObject
        XCTAssertFalse(advanced === shifted)
        lens.refreshFrames()
        XCTAssertTrue(advanced === layer.contents as AnyObject?)

        harness.renderer.revokeSnapshotAcceptance(token: harness.token)
        lens.refreshFrames()
        XCTAssertNil(layer.contents)
        lens.update(entries: [entry], geometry: geometry)
        XCTAssertNil(layer.contents)
    }

    @MainActor
    func testMagnifierCacheFollowsCropResolutionAndRendererIdentity() async throws {
        let first = Harness()
        let second = Harness()
        defer {
            first.renderer.deactivate(token: first.token)
            second.renderer.deactivate(token: second.token)
        }
        try await accept(makeFrame(value: 64), in: first)
        try await accept(makeFrame(value: 192), in: second)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let geometry = try XCTUnwrap(StageMagnifierGeometry(
            canvasSize: bounds.size, normalizedPosition: CGPoint(x: 0.5, y: 0.5)
        ))
        func patch(
            _ harness: Harness, _ previous: SourceMagnifierSnapshot?,
            crop: NormalizedSourceRect = .fullSource, scale: CGFloat = 1
        ) throws -> SourceMagnifierSnapshot {
            try XCTUnwrap(harness.renderer.makeMagnifierSnapshot(
                sourceCrop: crop, destinationFrame: bounds, magnifier: geometry,
                backingScale: scale, reusing: previous
            ))
        }
        let start = try patch(first, nil)
        let reused = try patch(first, start)
        XCTAssertTrue(start.bitmap.image === reused.bitmap.image)
        let retina = try patch(first, reused, scale: 2)
        XCTAssertGreaterThan(retina.bitmap.image.width, start.bitmap.image.width)
        let cropped = try patch(first, retina, crop: NormalizedSourceRect(
            x: 0.25, y: 0.25, width: 0.5, height: 0.5
        ), scale: 2)
        XCTAssertFalse(cropped.bitmap.image === retina.bitmap.image)

        // Both renderers have accepted exactly one frame with the same geometry.
        let switched = try patch(second, start)
        XCTAssertNotEqual(start.bitmap.image.dataProvider?.data as Data?,
                          switched.bitmap.image.dataProvider?.data as Data?)
        first.renderer.revokeSnapshotAcceptance(token: first.token)
        XCTAssertFalse(start.bitmap.isStillAuthorized)
        XCTAssertTrue(switched.bitmap.isStillAuthorized)
    }

    @MainActor
    func testLensMovementClearsDepartedTilesAndStillTracksOrderAndRevocation() async throws {
        let left = Harness()
        let right = Harness()
        defer {
            left.renderer.deactivate(token: left.token)
            right.renderer.deactivate(token: right.token)
        }
        try await accept(makeFrame(value: 64), in: left)
        try await accept(makeFrame(value: 192), in: right)
        let (window, root) = makeCanvas(renderers: [left.renderer, right.renderer])
        defer { window.contentView = nil }
        let (lens, _, center) = try makeLens(renderer: left.renderer, root: root)
        defer { lens.stop() }

        let tiles = [left, right].enumerated().map { index, source in
            StageCompositeEntry(
                id: StageSourceID(rawValue: "tile-\(index)"),
                frame: NormalizedStageRect(x: Double(index) / 2, y: 0, width: 0.5, height: 1),
                sourceCrop: .fullSource, isVisible: true, renderer: source.renderer
            )
        }
        func position(_ x: CGFloat) throws -> StageMagnifierGeometry {
            try XCTUnwrap(StageMagnifierGeometry(
                canvasSize: root.bounds.size, normalizedPosition: CGPoint(x: x, y: 0.5)
            ))
        }

        lens.update(entries: tiles, geometry: try position(0.25))
        let first = try XCTUnwrap(lens.layer?.sublayers?.first)
        let last = try XCTUnwrap(lens.layer?.sublayers?.last)
        XCTAssertNotNil(first.contents)
        XCTAssertNil(last.contents)

        lens.update(entries: tiles, geometry: try position(0.75))
        XCTAssertNil(first.contents)
        XCTAssertNotNil(last.contents)
        XCTAssertEqual(lens.installedBitmaps.count, 1)

        let reversed = Array(tiles.reversed())
        lens.update(entries: reversed, geometry: center)
        XCTAssertTrue(lens.layer?.sublayers?.first === last)
        XCTAssertTrue(lens.layer?.sublayers?.last === first)
        XCTAssertEqual(lens.installedBitmaps.count, 2)

        right.renderer.revokeSnapshotAcceptance(token: right.token)
        lens.update(entries: reversed, geometry: center)
        XCTAssertNil(last.contents)
        XCTAssertNotNil(first.contents)
        XCTAssertEqual(lens.installedBitmaps.count, 1)
    }

    @MainActor
    func testHiddenReplacedAndDetachedMagnifierSourcesReleaseTheirPatches() async throws {
        let first = Harness()
        let second = Harness()
        defer {
            first.renderer.deactivate(token: first.token)
            second.renderer.deactivate(token: second.token)
        }
        try await accept(makeFrame(value: 64), in: first)
        try await accept(makeFrame(value: 192), in: second)
        let (window, root) = makeCanvas(renderers: [first.renderer])
        defer { window.contentView = nil }
        let (lens, entry, geometry) = try makeLens(renderer: first.renderer, root: root)
        defer { lens.stop() }
        let original = try XCTUnwrap(lens.layer?.sublayers?.first)
        let hidden = StageCompositeEntry(
            id: entry.id, frame: entry.frame, sourceCrop: entry.sourceCrop,
            isVisible: false, renderer: first.renderer
        )
        lens.update(entries: [hidden], geometry: geometry)
        XCTAssertNil(original.contents)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
        lens.update(entries: [entry], geometry: geometry)
        XCTAssertNotNil(original.contents)
        let replacement = StageCompositeEntry(
            id: entry.id, frame: entry.frame, sourceCrop: entry.sourceCrop,
            isVisible: true, renderer: second.renderer
        )
        lens.update(entries: [replacement], geometry: geometry)
        XCTAssertNil(original.contents)
        XCTAssertNil(original.superlayer)
        let active = try XCTUnwrap(lens.layer?.sublayers?.first)
        XCTAssertFalse(active === original)
        XCTAssertNotNil(active.contents)
        lens.removeFromSuperview()
        XCTAssertNil(active.contents)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
        root.addSubview(lens)
        XCTAssertNotNil(active.contents)
        lens.stop()
        XCTAssertNil(active.contents)
        XCTAssertTrue(lens.installedBitmaps.isEmpty)
    }

    @MainActor
    func testExportChecksTheLensEvenWhileItsSourceDiffersFromTheCanvas() async throws {
        let main = Harness()
        let other = Harness()
        defer {
            main.renderer.deactivate(token: main.token)
            other.renderer.deactivate(token: other.token)
        }
        try await accept(makeFrame(value: 64), in: main)
        try await accept(makeFrame(value: 192), in: other)
        let (window, root) = makeCanvas(renderers: [main.renderer])
        defer { window.contentView = nil }
        // Model a view update where the lens still represents the prior source.
        let (lens, _, _) = try makeLens(renderer: other.renderer, root: root)
        defer { lens.stop() }
        _ = try StageWindowSnapshotter.capture(contentView: root)
        var didRevoke = false
        root.beforeCaching = {
            XCTAssertNotNil(lens.layer?.sublayers?.first?.contents)
            other.renderer.revokeSnapshotAcceptance(token: other.token)
            didRevoke = true
        }
        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .magnifierFrameUnavailable)
        }
        XCTAssertTrue(didRevoke)
        XCTAssertFalse(main.renderer.displayLayer.isHidden)
        root.beforeCaching = nil
        _ = try StageWindowSnapshotter.capture(contentView: root)
        XCTAssertNil(lens.layer?.sublayers?.first?.contents)
    }

    @MainActor
    func testRevocationDuringSourceConversionRejectsTheImage() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 64), in: harness)
        XCTAssertNotNil(harness.renderer.makeBitmapSnapshot(synchronizeGeometry: { _ in }))

        let snapshot = harness.renderer.makeBitmapSnapshot { _ in
            // This callback is after the renderer copies its accepted pixels
            // and geometry, but before Core Image converts those pixels.
            harness.renderer.revokeSnapshotAcceptance(token: harness.token)
        }

        XCTAssertNil(snapshot)
        XCTAssertNil(harness.renderer.presentationGeometry())
    }

    @MainActor
    func testOrdinaryNewFrameDoesNotRevokeAnAuthorizedImage() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 64), in: harness)
        let original = try XCTUnwrap(harness.renderer.makeBitmapSnapshot(synchronizeGeometry: { _ in }))
        let newerFrame = try makeFrame(value: 192)

        let concurrentSnapshot = try XCTUnwrap(harness.renderer.makeBitmapSnapshot { _ in
            harness.queue.sync {
                harness.renderer.enqueue(newerFrame.sampleBuffer, token: harness.token,
                                         presentationGeneration: harness.generation)
            }
        })

        XCTAssertTrue(original.isStillAuthorized)
        XCTAssertTrue(concurrentSnapshot.isStillAuthorized)
        XCTAssertEqual(concurrentSnapshot.image.dataProvider?.data as Data?,
                       original.image.dataProvider?.data as Data?,
                       "An explicit snapshot remains coherent while ordinary video advances")
        let latest = try XCTUnwrap(harness.renderer.makeBitmapSnapshot(synchronizeGeometry: { _ in }))
        XCTAssertNotEqual(latest.image.dataProvider?.data as Data?, original.image.dataProvider?.data as Data?)
    }

    @MainActor
    func testFinalExportRejectsAnEarlierSourceRevokedDuringComposition() async throws {
        let first = Harness()
        let second = Harness()
        defer {
            first.renderer.deactivate(token: first.token)
            second.renderer.deactivate(token: second.token)
        }
        try await accept(makeFrame(value: 64), in: first)
        try await accept(makeFrame(value: 192), in: second)
        let (window, root) = makeCanvas(renderers: [first.renderer, second.renderer])
        defer { window.contentView = nil }
        var didRevoke = false
        root.beforeCaching = {
            first.queue.sync {
                first.renderer.invalidatePresentationOnRenderQueue(
                    token: first.token, presentationGeneration: UUID(), completion: {}
                )
            }
            didRevoke = true
        }

        XCTAssertThrowsError(try StageWindowSnapshotter.capture(contentView: root)) { error in
            XCTAssertEqual(error as? StageWindowSnapshotError, .sourceFrameUnavailable(index: 0))
        }
        XCTAssertTrue(didRevoke, "The source must be revoked after conversion, during assembly")
        XCTAssertFalse(first.renderer.displayLayer.isHidden)
        XCTAssertFalse(second.renderer.displayLayer.isHidden)
    }

    @MainActor
    func testReturnedPNGRemainsAnExplicitSnapshotAfterLaterRevocation() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 64), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let snapshot = try StageWindowSnapshotter.capture(contentView: root)

        harness.renderer.revokeSnapshotAcceptance(token: harness.token)

        let decoded = try XCTUnwrap(NSBitmapImageRep(data: snapshot.pngData))
        XCTAssertEqual(decoded.pixelsWide, snapshot.pixelWidth)
        XCTAssertEqual(decoded.pixelsHigh, snapshot.pixelHeight)
        XCTAssertNil(harness.renderer.makeBitmapSnapshot(synchronizeGeometry: { _ in }))
    }

    @MainActor
    func testPendingExportsKeepTheirExactPNGAndDimensionsAfterTeardown() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        try await accept(makeFrame(value: 96), in: harness)
        let (window, root) = makeCanvas(renderers: [harness.renderer])
        defer { window.contentView = nil }
        let sizes = StagePreset.allCases.map(StageSnapshotSize.init(preset:))
        let pending = try sizes.map { size in
            try autoreleasepool {
                try StageWindowSnapshotter.capture(contentView: root, outputSize: size)
            }
        }

        harness.renderer.revokeSnapshotAcceptance(token: harness.token)
        window.contentView = nil
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("stage.png")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        for (snapshot, size) in zip(pending, sizes) {
            XCTAssertEqual(snapshot.pixelWidth, size.width)
            XCTAssertEqual(snapshot.pixelHeight, size.height)
            let decoded = try XCTUnwrap(NSBitmapImageRep(data: snapshot.pngData))
            XCTAssertEqual(decoded.pixelsWide, size.width)
            XCTAssertEqual(decoded.pixelsHigh, size.height)
            try snapshot.writePNG(to: destination)
            XCTAssertEqual(try Data(contentsOf: destination), snapshot.pngData)
            XCTAssertTrue(snapshot.copyPNG(to: board))
            XCTAssertEqual(board.data(forType: .png), snapshot.pngData)
        }
    }

    @MainActor
    func testRevocationFencesQueuedShowAcknowledgementAndLateFrames() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        let frame = try makeFrame(value: 64)
        let revoked = expectation(description: "Revoke before the initial show acknowledgement")
        var didRevoke = false
        let observer = harness.renderer.addPresentationGeometryObserver { update in
            if update.geometry != nil, !didRevoke {
                didRevoke = true
                harness.renderer.revokeSnapshotAcceptance(token: harness.token)
                revoked.fulfill()
            }
        }
        defer { harness.renderer.removePresentationGeometryObserver(observer) }
        await harness.onQueue {
            harness.renderer.enqueue(frame.sampleBuffer, token: harness.token,
                                     presentationGeneration: harness.generation)
        }
        await fulfillment(of: [revoked], timeout: 3)
        await harness.onQueue {
            // The stream can still deliver samples while asynchronous Stop is
            // in flight. They must not reopen synchronous snapshot acceptance.
            harness.renderer.enqueue(frame.sampleBuffer, token: harness.token,
                                     presentationGeneration: harness.generation)
        }
        await Task.yield()
        await harness.onQueue {}
        XCTAssertNil(harness.renderer.presentationGeometry())
        XCTAssertNil(harness.renderer.makeBitmapSnapshot(synchronizeGeometry: { _ in }))
    }

    @MainActor
    func testQueuedGenerationChangesCannotReauthorizeRevokedSnapshots() async throws {
        let harness = Harness()
        defer { harness.renderer.deactivate(token: harness.token) }
        let frame = try makeFrame(value: 64)
        try await accept(frame, in: harness)
        let oldSnapshot = try XCTUnwrap(harness.renderer.makeBitmapSnapshot(synchronizeGeometry: { _ in }))
        harness.renderer.revokeSnapshotAcceptance(token: harness.token)
        let resumeGeneration = UUID()
        let replacementGeneration = UUID()
        let invalidationFinished = expectation(description: "Presentation invalidation flush completed")

        await harness.onQueue {
            harness.renderer.advanceEmptyPresentationGenerationOnRenderQueue(
                token: harness.token, presentationGeneration: resumeGeneration
            )
            harness.renderer.enqueue(frame.sampleBuffer, token: harness.token,
                                     presentationGeneration: resumeGeneration)
            harness.renderer.invalidatePresentationOnRenderQueue(
                token: harness.token, presentationGeneration: replacementGeneration
            ) {
                harness.renderer.finishPresentationInvalidationOnRenderQueue(
                    token: harness.token, presentationGeneration: replacementGeneration
                )
                invalidationFinished.fulfill()
            }
            harness.renderer.enqueue(frame.sampleBuffer, token: harness.token,
                                     presentationGeneration: replacementGeneration)
        }
        await fulfillment(of: [invalidationFinished], timeout: 3)
        await harness.onQueue {
            harness.renderer.enqueue(frame.sampleBuffer, token: harness.token,
                                     presentationGeneration: replacementGeneration)
        }
        // Wait for the actual pending-frame path to drain, including the
        // MainActor hide acknowledgement. No AVF-duration assumption is needed.
        let drainDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        var hasPendingFrame = true
        while hasPendingFrame, ContinuousClock.now < drainDeadline {
            await Task.yield()
            hasPendingFrame = await withCheckedContinuation { continuation in
                harness.queue.async {
                    continuation.resume(returning:
                        harness.renderer.progressSnapshotOnRenderQueue().hasPendingFrame)
                }
            }
        }
        XCTAssertFalse(hasPendingFrame, "The late complete frame must finish its presentation path")
        await harness.onQueue {}
        XCTAssertFalse(oldSnapshot.isStillAuthorized)
        XCTAssertNil(harness.renderer.presentationGeometry())
        XCTAssertNil(harness.renderer.makeBitmapSnapshot(synchronizeGeometry: { _ in }))
    }

    @MainActor
    private func accept(_ frame: Frame, in harness: Harness) async throws {
        let accepted = expectation(description: "Synthetic geometry accepted")
        var didAccept = false
        let observer = harness.renderer.addPresentationGeometryObserver { update in
            if update.geometry != nil, !didAccept {
                didAccept = true
                accepted.fulfill()
            }
        }
        defer { harness.renderer.removePresentationGeometryObserver(observer) }
        await harness.onQueue {
            harness.renderer.enqueue(frame.sampleBuffer, token: harness.token,
                                     presentationGeneration: harness.generation)
        }
        await fulfillment(of: [accepted], timeout: 3)
        // Geometry observers run before the presentation transaction commits.
        // An observer callback and one queue hop do not prove that the render
        // queue has acknowledged the show yet. Wait for this exact renderer
        // to authorize a snapshot, leaving the rejection checks independent.
        let deadline = ContinuousClock.now + .seconds(3)
        while harness.renderer.makeBitmapSnapshot(synchronizeGeometry: { _ in }) == nil {
            guard ContinuousClock.now < deadline else {
                return XCTFail("The synthetic frame never became available for export")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @MainActor
    private func makeCanvas(renderers: [SampleBufferRenderer]) -> (NSWindow, SnapshotRootView) {
        _ = NSApplication.shared
        let root = SnapshotRootView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let composite = StageCompositeNSView(frame: root.bounds)
        root.addSubview(composite)
        let window = NSWindow(contentRect: root.bounds, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        let width = 1 / Double(renderers.count)
        composite.update(entries: renderers.enumerated().map { index, renderer in
            StageCompositeEntry(
                id: StageSourceID(rawValue: "synthetic-\(index)"),
                frame: NormalizedStageRect(x: Double(index) * width, y: 0, width: width, height: 1),
                sourceCrop: .fullSource,
                isVisible: true,
                renderer: renderer
            )
        })
        return (window, root)
    }

    private func makeFrame(value: Int32) throws -> Frame {
        var pixels: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 200, 100,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &pixels), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pixels)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, value, CVPixelBufferGetBytesPerRow(pixelBuffer) * 100)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: .invalid,
                                       presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                       decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescription: try XCTUnwrap(format), sampleTiming: &timing,
            sampleBufferOut: &sample), noErr)
        let buffer = try XCTUnwrap(sample)
        let array = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true))
        let attachments = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: NSMutableDictionary.self)
        attachments[SCStreamFrameInfo.status.rawValue] = SCFrameStatus.complete.rawValue
        attachments[SCStreamFrameInfo.contentRect.rawValue] =
            CGRect(x: 0, y: 0, width: 200, height: 100).dictionaryRepresentation
        attachments[SCStreamFrameInfo.contentScale.rawValue] = CGFloat(1)
        attachments[SCStreamFrameInfo.scaleFactor.rawValue] = CGFloat(1)
        return Frame(sampleBuffer: buffer)
    }
}
