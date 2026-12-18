import AppKit
import XCTest
@testable import glue

final class WindowFollowTests: XCTestCase {
    func testBurstsRetargetWithoutJumpingOrResettingVelocity() {
        for hz in [60, 120] {
            var motion = PanelMotion()
            let dt = 1.0 / Double(hz)
            motion.settle(from: .zero, to: CGPoint(x: 100, y: 0))
            let first = motion.step(dt: dt)!
            XCTAssertGreaterThan(first.x, 0)
            XCTAssertLessThan(first.x, 20)
            let velocity = motion.spring!.velocity
            for x in 101...200 {
                motion.settle(from: first, to: CGPoint(x: x, y: 0))
            }
            XCTAssertEqual(motion.spring?.position, first)
            XCTAssertEqual(motion.spring?.velocity, velocity)
            let next = motion.step(dt: dt)!
            XCTAssertGreaterThan(next.x, first.x)
            XCTAssertLessThan(next.x, 100)
            // A release while the panel is still in flight keeps the final destination.
            let drop = CGPoint(x: 180, y: -40)
            motion.settle(from: next, to: drop)
            var last = next
            for _ in 0..<hz {
                if let point = motion.step(dt: dt) { last = point }
            }
            XCTAssertEqual(last, drop)
            XCTAssertNil(motion.spring)
        }
    }

    @MainActor func testLastMoveDuringReadGetsOneFreshSample() {
        let finish = DispatchSemaphore(value: 0)
        var reads = 0
        let tracker = WindowFollow {
            reads += 1
            if reads == 1 { XCTAssertEqual(finish.wait(timeout: .now() + 2), .success) }
            return CGRect(x: reads, y: 0, width: 30, height: 30)
        }
        var positions = [CGFloat]()
        tracker.sample { positions.append($0.minX) }
        for _ in 0..<100 { tracker.sample { _ in XCTFail("Intermediate move") } }
        tracker.sample { positions.append($0.minX) }
        finish.signal()
        let deadline = Date().addingTimeInterval(3)
        while positions.count < 2, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(positions, [1, 2])
    }

    @MainActor func testSlowReadCannotQueueFramesOrInterruptNextGesture() {
        let started = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        var received = false
        var reads = 0
        let tracker = WindowFollow {
            XCTAssertFalse(Thread.isMainThread)
            reads += 1
            if reads == 1 {
                started.signal()
                XCTAssertEqual(finish.wait(timeout: .now() + 2), .success)
            }
            return CGRect(x: reads, y: 0, width: 30, height: 30)
        }
        tracker.sample { _ in XCTFail("A drag superseded this read") }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        for _ in 0..<100 { tracker.sample { _ in XCTFail("Queued behind a slow read") } }
        tracker.invalidate()
        finish.signal()
        let deadline = Date().addingTimeInterval(3)
        while !received, Date() < deadline {
            tracker.sample { rect in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertEqual(rect.minX, 2)
                received = true
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(received)
    }
}
