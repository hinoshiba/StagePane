import AppKit
import StagePaneCore
import XCTest
@testable import StagePane

final class StageCompositeDisplayTests: XCTestCase {
    @MainActor
    func testStableOrderStillUpdatesVisibilityAndSupportsReorderAndRemoval() throws {
        let composite = StageCompositeNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 450))
        let back = SampleBufferRenderer(renderQueue: DispatchQueue(label: "test.back"))
        let front = SampleBufferRenderer(renderQueue: DispatchQueue(label: "test.front"))
        func entry(_ id: String, _ renderer: SampleBufferRenderer, visible: Bool = true) -> StageCompositeEntry {
            StageCompositeEntry(id: StageSourceID(rawValue: id), frame: .fullCanvas,
                                sourceCrop: .fullSource, isVisible: visible, renderer: renderer)
        }
        let a = entry("a", back)
        let b = entry("b", front)
        composite.update(entries: [a, b])
        let original = composite.subviews
        XCTAssertEqual(original.count, 2)
        let backView = try XCTUnwrap(original.first)
        let frontView = try XCTUnwrap(original.last)
        composite.update(entries: [entry("a", back, visible: false), b])
        XCTAssertEqual(composite.subviews, original)
        XCTAssertTrue(backView.isHidden)
        composite.update(entries: [b, a])
        XCTAssertEqual(composite.subviews, [frontView, backView])
        XCTAssertFalse(backView.isHidden)
        composite.update(entries: [a])
        XCTAssertEqual(composite.subviews, [backView])
        XCTAssertNil(frontView.superview)
        composite.update(entries: [])
        XCTAssertTrue(composite.subviews.isEmpty)
    }

    @MainActor
    func testRebindingMiddleSourcePreservesOrderAndUsesNewBoundsForIdenticalEntries() throws {
        let composite = StageCompositeNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 450))
        func entry(_ id: String) -> StageCompositeEntry {
            StageCompositeEntry(
                id: StageSourceID(rawValue: id),
                frame: NormalizedStageRect(x: 0.25, y: 0, width: 0.5, height: 1),
                sourceCrop: .fullSource, isVisible: true,
                renderer: SampleBufferRenderer(renderQueue: DispatchQueue(label: "test.composite.\(id)"))
            )
        }
        let back = entry("back")
        let front = entry("front")
        composite.update(entries: [back, entry("middle"), front])
        let original = composite.subviews
        let previous = try XCTUnwrap(original.dropFirst().first)
        let replacements = [back, entry("middle"), front]
        composite.update(entries: replacements)
        let current = composite.subviews
        XCTAssertEqual(current.count, 3)
        XCTAssertNil(previous.superview)
        XCTAssertTrue(current.first === original.first)
        XCTAssertTrue(current.last === original.last)
        let middle = try XCTUnwrap(current.dropFirst().first)
        XCTAssertFalse(middle === previous)

        composite.setFrameSize(CGSize(width: 600, height: 400))
        composite.update(entries: replacements)
        XCTAssertEqual(middle.frame, CGRect(x: 150, y: 0, width: 300, height: 400))
        composite.update(entries: replacements)
        XCTAssertEqual(composite.subviews, current)
    }

    @MainActor
    func testCompositionAppliesNewAndChangedFramesWithoutResizing() {
        let composite = StageCompositeNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 450))
        let renderer = SampleBufferRenderer(renderQueue: DispatchQueue(label: "test.composite"))
        let sourceID = StageSourceID(rawValue: "synthetic-source")
        func entry(_ frame: NormalizedStageRect) -> StageCompositeEntry {
            StageCompositeEntry(id: sourceID, frame: frame, sourceCrop: .fullSource,
                                isVisible: true, renderer: renderer)
        }

        composite.update(entries: [entry(.fullCanvas)])
        XCTAssertEqual(composite.subviews.first?.frame, composite.bounds)

        composite.update(entries: [entry(NormalizedStageRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6))])
        XCTAssertEqual(composite.subviews.first?.frame, CGRect(x: 200, y: 90, width: 400, height: 270))
        XCTAssertEqual(composite.bounds.size, CGSize(width: 800, height: 450))
    }
}
