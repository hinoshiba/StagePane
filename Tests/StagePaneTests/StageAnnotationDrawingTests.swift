import Combine
import StagePaneCore
import SwiftUI
import XCTest
@testable import StagePane

final class StageAnnotationDrawingTests: XCTestCase {
    @MainActor
    private func makeStore() throws -> StageAnnotationStore {
        let name = "StagePane.AnnotationDrawingTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return StageAnnotationStore(defaults: defaults)
    }

    @MainActor
    func testRejectedInputAtCapacityLeavesAllExistingInkInPlace() throws {
        let store = try makeStore()
        let size = CGSize(width: 960, height: 540)
        for index in 0..<256 {
            XCTAssertTrue(store.beginStroke(at: CGPoint(x: index, y: index), canvasSize: size))
            store.endStroke()
        }
        let original = store.document
        XCTAssertFalse(store.beginStroke(at: CGPoint(x: CGFloat.nan, y: 0), canvasSize: size))
        XCTAssertFalse(store.beginStroke(at: .zero, canvasSize: .zero))
        XCTAssertFalse(store.beginStroke(at: .zero, canvasSize: CGSize(width: CGFloat.infinity, height: 1)))
        XCTAssertEqual(store.document, original)

        XCTAssertTrue(store.beginStroke(at: .zero, canvasSize: size))
        store.endStroke()
        XCTAssertEqual(store.document.strokes.count, 256)
        XCTAssertEqual(Array(store.document.strokes.dropLast()), Array(original.strokes.dropFirst()))
        store.undo()
        XCTAssertEqual(store.document.strokes, Array(original.strokes.dropFirst()))
    }

    @MainActor
    func testRepeatedClampedPointsDoNotPublishExtraFrames() throws {
        let store = try makeStore()
        let size = CGSize(width: 320, height: 240)
        XCTAssertTrue(store.beginStroke(at: .zero, canvasSize: size))
        let original = store.document
        var changes = 0
        let observer = store.$document.dropFirst().sink { _ in changes += 1 }
        defer { observer.cancel() }
        store.appendPoint(at: CGPoint(x: -50, y: -40), canvasSize: size)
        store.appendPoint(at: CGPoint(x: 0.5, y: 0.5), canvasSize: size)
        XCTAssertEqual(changes, 0)
        store.appendPoint(at: CGPoint(x: 10, y: 10), canvasSize: size)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(original.strokes.first?.points.count, 1)
        XCTAssertEqual(store.document.strokes.first?.points.count, 2)
        store.removeAll()
        XCTAssertTrue(store.isEmpty)
    }

    func testProjectedPathsMatchOrderedSegmentsAtEachCanvasSize() throws {
        var builder = StageAnnotationPathBuilder()
        let points = (0..<4_096).map { index -> StageAnnotationPoint in
            let x = Double((index * 17) % 983) / 983
            let y = Double((index * 37) % 991) / 991
            return StageAnnotationPoint(x: x, y: y)
        }
        let sizes = [
            CGSize(width: 640, height: 480),
            CGSize(width: 1_919.5, height: 1_080.25),
            CGSize(width: 1_080, height: 1_920),
            CGSize(width: 3_840, height: 2_160)
        ]
        for count in [4_096, 2, 17, 513, 3] {
            for kind in [StageAnnotationStrokeKind.ink, .eraser] {
                let stroke = StageAnnotationStroke(kind: kind, points: Array(points.prefix(count)))
                for size in sizes {
                    var reference = Path()
                    reference.move(to: try XCTUnwrap(stroke.points[0].point(in: size)))
                    for point in stroke.points.dropFirst() {
                        reference.addLine(to: try XCTUnwrap(point.point(in: size)))
                    }
                    let actual = try XCTUnwrap(builder.line(for: stroke, in: size))
                    XCTAssertTrue(actual.cgPath == reference.cgPath)
                }
                XCTAssertNil(builder.line(for: stroke, in: .zero))
            }
        }
        XCTAssertNil(builder.line(for: StageAnnotationStroke(), in: sizes[0]))
        XCTAssertNil(builder.line(for: StageAnnotationStroke(points: [points[0]]), in: sizes[0]))
    }
}
