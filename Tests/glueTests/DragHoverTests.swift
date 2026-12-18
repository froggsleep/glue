import AppKit
import XCTest
@testable import glue

final class DragHoverTests: XCTestCase {
    // Exercise the same nested event loop AppKit uses while holding the header.
    @MainActor private func track(until done: () -> Bool) {
        let limit = Date().addingTimeInterval(2)
        while !done(), Date() < limit {
            _ = RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(done())
    }

    @MainActor func testSlowWindowDoesNotBlockMovementOrReplayOldPoints() {
        _ = NSApplication.shared
        let gate = DispatchSemaphore(value: 0)
        var points: [CGFloat] = []
        var previews: [CGFloat] = []
        let hover = DragHover(lookup: { point in
            XCTAssertFalse(Thread.isMainThread)
            if point.x == 1 { XCTAssertEqual(gate.wait(timeout: .now() + 2), .success) }
            points.append(point.x)
            return DragHover.Hit(element: AXUIElementCreateApplication(getpid()),
                                 bounds: CGRect(x: point.x, y: 0, width: 5, height: 50))
        }, preview: { hit in
            XCTAssertTrue(Thread.isMainThread)
            previews.append(hit?.bounds.minX ?? -1)
        })
        for x in 1...100 { hover.move(to: CGPoint(x: x, y: 1)) }
        gate.signal()
        track { !previews.isEmpty }
        XCTAssertEqual(points, [1, 100])
        XCTAssertEqual(previews, [100])
        hover.move(to: CGPoint(x: 101, y: 1))
        hover.cancel()
        XCTAssertEqual(previews, [100, -1])
    }

    @MainActor func testLateResponseCannotReviveHighlightAfterDrop() {
        _ = NSApplication.shared
        let gate = DispatchSemaphore(value: 0)
        let first = DragHover(lookup: { _ in
            _ = gate.wait(timeout: .now() + 2)
            return DragHover.Hit(element: AXUIElementCreateApplication(getpid()), bounds: .zero)
        }, preview: { _ in XCTFail("Obsolete preview") })
        first.move(to: .zero)
        first.cancel()
        gate.signal()
        var received = false
        let second = DragHover(lookup: { _ in
            DragHover.Hit(element: AXUIElementCreateApplication(getpid()), bounds: .zero)
        }, preview: { _ in received = true })
        second.move(to: .zero)
        withExtendedLifetime((first, second)) { track { received } }
    }
}
