@testable import GlueCore
import XCTest
@testable import glue

final class KeyRelayOwnershipTests: XCTestCase {
    func testCancellationStopsInputWithoutClaimingOwnershipWasLost() {
        var relinquished = false
        var writes = 0
        XCTAssertThrowsError(try {
            try BackgroundKeyRelay.checkOwnership(relinquished: &relinquished) { throw CancellationError() }
            writes += 1
        }()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(writes, 0)
        XCTAssertFalse(relinquished)
    }

    func testActualOwnershipLossStaysLatchedAcrossCancellationAndSuccessfulChecks() throws {
        enum Lost: Error { case attachment, foreground, previousWindow, directReclaim }
        for reason in [Lost.attachment, .foreground, .previousWindow, .directReclaim] {
            var relinquished = false
            XCTAssertThrowsError(try BackgroundKeyRelay.checkOwnership(relinquished: &relinquished) { throw reason })
            XCTAssertTrue(relinquished)
            XCTAssertThrowsError(try BackgroundKeyRelay.checkOwnership(relinquished: &relinquished) { throw CancellationError() })
            XCTAssertTrue(relinquished)
            try BackgroundKeyRelay.checkOwnership(relinquished: &relinquished) {}
            XCTAssertTrue(relinquished)
        }
    }

    func testValidOwnershipDoesNotRelinquish() throws {
        var relinquished = false
        try BackgroundKeyRelay.checkOwnership(relinquished: &relinquished) {}
        XCTAssertFalse(relinquished)
    }
    func testCancelledTaskStillChecksEachRestorationFailure() async {
        let task = Task { () -> [Bool] in
            withUnsafeCurrentTask { $0?.cancel() }
            var observed = [Bool]()
            for reason in ["attachment", "foreground", "previous window", "direct reclaim"] {
                var relinquished = false
                var checked = false
                do {
                    try BackgroundKeyRelay.checkOwnership(relinquished: &relinquished) {
                        checked = true
                        throw HandError(reason)
                    }
                    observed.append(false)
                } catch {
                    observed.append(checked && relinquished && error.localizedDescription == reason)
                }
            }
            var relinquished = false
            do {
                try BackgroundKeyRelay.checkOwnership(relinquished: &relinquished) {}
                observed.append(!relinquished && Task.isCancelled)
            } catch { observed.append(false) }
            return observed
        }
        let observed = await task.value
        XCTAssertEqual(observed, [true, true, true, true, true])
    }
}
