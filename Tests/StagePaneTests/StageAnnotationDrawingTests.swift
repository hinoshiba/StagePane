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
        let observer = store.objectWillChange.sink { _ in changes += 1 }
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

    @MainActor
    func testAvailabilityTracksOnlyTransitionsAndReplaysForTheActiveGroup() throws {
        let store = try makeStore()
        let size = CGSize(width: 800, height: 600)
        var active: [Bool] = []
        let observer = store.annotationPresence.sink { active.append($0) }
        defer { observer.cancel() }

        store.selectTool(.eraser)
        XCTAssertFalse(store.beginStroke(at: .zero, canvasSize: size))
        store.selectTool(.pen)
        XCTAssertTrue(store.beginStroke(at: .zero, canvasSize: size))
        for index in 1...128 {
            store.appendPoint(at: CGPoint(x: index * 2, y: 10), canvasSize: size)
        }
        store.endStroke()
        let firstFrame = store.document
        store.selectTool(.eraser)
        XCTAssertTrue(store.beginStroke(at: CGPoint(x: 20, y: 10), canvasSize: size))
        store.endStroke()
        XCTAssertEqual(store.document.strokes.map(\.kind), [.ink, .eraser])
        XCTAssertEqual(active, [false, true])

        var replay: [Bool] = []
        let late = store.annotationPresence.sink { replay.append($0) }
        defer { late.cancel() }
        XCTAssertEqual(replay, [true])
        store.undo()
        XCTAssertEqual(store.document, firstFrame)
        XCTAssertEqual(replay, [true])
        store.undo()
        store.undo()
        store.removeAll()
        XCTAssertEqual(active, [false, true, false])
        XCTAssertEqual(replay, [true, false])

        store.selectTool(.highlighter)
        XCTAssertTrue(store.beginStroke(at: .zero, canvasSize: size))
        store.removeAll()
        XCTAssertEqual(active, [false, true, false, true, false])
        XCTAssertEqual(firstFrame.strokes.first?.points.count, 129)
        XCTAssertFalse(store.canUndo)
    }

    @MainActor
    func testCanvasObservesEditsAndPreferencesEvenWhenSubscribingAfterFirstPoint() throws {
        let store = try makeStore()
        let size = CGSize(width: 800, height: 600)
        XCTAssertTrue(store.beginStroke(at: .zero, canvasSize: size))
        var previousFrames: [StageAnnotationDocument] = []
        let observer = store.objectWillChange.sink { [weak store] _ in
            if let store { previousFrames.append(store.document) }
        }
        defer { observer.cancel() }
        store.appendPoint(at: CGPoint(x: 4, y: 4), canvasSize: size)
        store.appendPoint(at: CGPoint(x: 4, y: 4), canvasSize: size)
        store.appendPoint(at: CGPoint(x: 8, y: 4), canvasSize: size)
        store.endStroke()
        store.selectColor(.green)
        store.undo()
        store.removeAll()
        XCTAssertEqual(previousFrames.compactMap { $0.strokes.last?.points.count }, [1, 2, 3, 3])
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

    @MainActor
    func testFinishedPathsFollowInkEraserUndoAndClear() throws {
        let store = try makeStore()
        let canvas = CGSize(width: 800, height: 600)
        for tool in [StageInkTool.pen, .eraser] {
            store.selectTool(tool)
            XCTAssertTrue(store.beginStroke(at: .zero, canvasSize: canvas))
            for index in 1..<96 {
                store.appendPoint(at: CGPoint(x: index * 3, y: index % 23), canvasSize: canvas)
            }
            let stroke = try XCTUnwrap(store.document.strokes.last)
            XCTAssertNil(store.finishedLines[stroke.id])
            store.endStroke()
            let finished = try XCTUnwrap(store.finishedLines[stroke.id])
            var builder = StageAnnotationPathBuilder()
            for size in [canvas, CGSize(width: 1_919.5, height: 1_080.25), canvas,
                         CGSize(width: 640, height: 480), canvas] {
                let path = try XCTUnwrap(finished.line(in: size, using: &builder))
                let direct = try XCTUnwrap(builder.line(for: stroke, in: size))
                XCTAssertTrue(path.cgPath == direct.cgPath)
            }
            XCTAssertNil(finished.line(in: .zero, using: &builder))
            XCTAssertNil(finished.line(in: CGSize(width: CGFloat.infinity, height: 480), using: &builder))
        }
        let ids = store.document.strokes.map(\.id)
        let ink = { [weak line = store.finishedLines[ids[0]]] in line }
        let erased = { [weak line = store.finishedLines[ids[1]]] in line }
        XCTAssertNotNil(ink())
        XCTAssertNotNil(erased())
        store.undo()
        XCTAssertNil(erased())
        XCTAssertNotNil(ink())
        store.removeAll()
        XCTAssertNil(ink())
        XCTAssertTrue(store.finishedLines.isEmpty)
    }

    @MainActor
    func testEvictingTheOldestStrokeReleasesItsPathsAndDotsDoNotRetainPaths() throws {
        let store = try makeStore()
        let size = CGSize(width: 960, height: 540)
        XCTAssertTrue(store.beginStroke(at: .zero, canvasSize: size))
        for i in 1..<128 {
            store.appendPoint(at: CGPoint(x: i * 2, y: i), canvasSize: size)
        }
        store.endStroke()
        let oldest = { [weak line = store.finishedLines.values.first] in line }
        XCTAssertNotNil(oldest())
        for i in 0..<256 {
            XCTAssertTrue(store.beginStroke(at: CGPoint(x: i, y: i), canvasSize: size))
            store.endStroke()
        }
        XCTAssertEqual(store.document.strokes.count, 256)
        XCTAssertTrue(store.finishedLines.isEmpty)
        XCTAssertNil(oldest())
    }

    func testResizingOneCanvasRetainsTheOtherWithoutKeepingOldSizes() {
        let stage = CGSize(width: 1_920, height: 1_080)
        let ink = Path(ellipseIn: CGRect(x: 0, y: 0, width: 6, height: 4))
        var paths = StageFinishedInkLine.Paths()
        paths.insert(ink, in: stage)
        var previous = CGSize(width: 721, height: 431)
        paths.insert(Path(), in: previous)
        for step in 1...120 {
            let current = CGSize(width: 721 + CGFloat(step) / 8, height: 431)
            XCTAssertEqual(paths.path(in: stage), ink)
            XCTAssertNil(paths.path(in: current))
            paths.insert(Path(), in: current)
            XCTAssertNil(paths.path(in: previous))
            XCTAssertEqual(paths.path(in: current), Path())
            previous = current
        }

        // Two renders can miss on the same size before either inserts it.
        paths.insert(Path(), in: stage)
        XCTAssertEqual(paths.path(in: stage), ink)
        XCTAssertEqual(paths.path(in: previous), Path())
        paths.insert(ink, in: CGSize(width: 900, height: 540))
        XCTAssertNil(paths.path(in: stage))
        XCTAssertNotNil(paths.path(in: previous))
    }

    func testConcurrentPreviewAndStageUseOnlyTheirOwnExactGeometry() {
        let points = (0..<350).map { i in
            StageAnnotationPoint(x: Double(i) / 349, y: Double(i % 57) / 57)
        }
        let stroke = StageAnnotationStroke(points: points)
        let line = StageFinishedInkLine(stroke: stroke)
        DispatchQueue.concurrentPerform(iterations: 240) { i in
            let size = CGSize(width: 711.5 + CGFloat(i % 7) / 8, height: 470.25 + CGFloat(i % 3))
            var builder = StageAnnotationPathBuilder()
            let cached = line.line(in: size, using: &builder)
            let projected = builder.line(for: stroke, in: size)
            XCTAssertNotNil(cached)
            XCTAssertTrue(cached?.cgPath == projected?.cgPath)
        }
    }
}
