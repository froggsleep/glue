@testable import GlueCore
import XCTest
import ApplicationServices
@testable import glue

final class DocumentModificationTests: XCTestCase {
    // AX handles are opaque keys only: the fixture makes no OS AX calls.
    final class Fixture {
        let window = AXUIElementCreateApplication(41001)
        let close = AXUIElementCreateApplication(41002)
        let other = AXUIElementCreateApplication(41003)
        let path = "/owned/a.txt"
        var closePID: pid_t = 123
        var windowPID: pid_t = 123
        var closeOwnerMatches = true
        var role = kAXButtonRole
        var subrole = kAXCloseButtonSubrole
        var document = "file:///owned/a.txt"
        var values: [CFTypeRef?] = [kCFBooleanFalse, kCFBooleanFalse]
        var windowValues: [CFTypeRef?] = [nil, nil]
        var swapControl = false
        var switchDocumentAt = Int.max
        var closeReads = 0, documentReads = 0, flagReads = 0, windowFlagReads = 0
        var calls: [String] = []
        func observe() -> DocumentModification.Evidence {
            let access = DocumentModificationAX.Access(attribute: { [self] element, key in
                calls.append(key)
                if CFEqual(element, window) {
                    switch key {
                    case kAXRoleAttribute: return kAXWindowRole as CFString
                    case kAXDocumentAttribute:
                        documentReads += 1
                        return (documentReads >= switchDocumentAt ? "file:///owned/b.txt" : document) as CFString
                    case kAXCloseButtonAttribute:
                        closeReads += 1
                        return swapControl && closeReads > 1 ? other : close
                    case "AXEdited":
                        defer { windowFlagReads += 1 }
                        return windowValues[min(windowFlagReads, windowValues.count - 1)]
                    default: return nil
                    }
                }
                if CFEqual(element, close) {
                    switch key {
                    case kAXRoleAttribute: return role as CFString
                    case kAXSubroleAttribute: return subrole as CFString
                    case kAXWindowAttribute: return closeOwnerMatches ? window : other
                    case "AXEdited":
                        defer { flagReads += 1 }
                        return values[min(flagReads, values.count - 1)]
                    default: return nil
                    }
                }
                return nil
            }, pid: { [self] element in CFEqual(element, window) ? windowPID : closePID })
            return DocumentModificationAX.observe(window: window, pid: 123, path: path, access: access)
        }
    }

    func testStableCloseFlagIsOnlyWindowScoped() {
        for value in [false, true] {
            let f = Fixture(); f.values = [value ? kCFBooleanTrue : kCFBooleanFalse]
            let result = f.observe()
            XCTAssertEqual(result.windowEdited, value)
            XCTAssertNil(result.documentModified)
            XCTAssertEqual(result.source, "window AXCloseButton.AXEdited")
            XCTAssertEqual(f.flagReads, 2)
            XCTAssertEqual(f.documentReads, 3)
            XCTAssertFalse(f.calls.contains(kAXChildrenAttribute))
        }
    }

    func testWrongOwnerPIDWindowAndRoleAreUnknown() {
        let fixtures = (0..<6).map { _ in Fixture() }
        fixtures[0].windowPID = 999; fixtures[1].closePID = 999
        fixtures[2].closeOwnerMatches = false
        fixtures[3].role = kAXTextFieldRole; fixtures[4].subrole = "AXUnknown"
        fixtures[5].document = "file:///other/a.txt" // Same basename, different document.
        for f in fixtures {
            XCTAssertNil(f.observe().windowEdited)
            XCTAssertNil(f.observe().documentModified)
        }
    }

    func testMissingNumericAndStringFlagsDoNotBecomeFalse() {
        for value: CFTypeRef? in [nil, "false" as CFString, NSNumber(value: 0), NSNumber(value: 1)] {
            let f = Fixture(); f.values = [value]
            XCTAssertNil(f.observe().windowEdited)
        }
    }

    func testRequeryRejectsDirtyTransitionDisconnectAndControlReplacement() {
        for values: [CFTypeRef?] in [[kCFBooleanFalse, kCFBooleanTrue], [kCFBooleanFalse, nil]] {
            let f = Fixture(); f.values = values
            XCTAssertNil(f.observe().windowEdited)
        }
        let replaced = Fixture(); replaced.swapControl = true
        XCTAssertNil(replaced.observe().windowEdited)
        for read in [2, 3] {
            let switched = Fixture(); switched.switchDocumentAt = read
            XCTAssertNil(switched.observe().windowEdited)
        }
    }

    func testConflictingAndChangingWindowFlagAreUnknown() {
        let conflict = Fixture(); conflict.windowValues = [kCFBooleanTrue]
        XCTAssertNil(conflict.observe().windowEdited)
        let changed = Fixture(); changed.windowValues = [nil, kCFBooleanFalse]
        XCTAssertNil(changed.observe().windowEdited)
    }

    func testOtherDirtyDocumentDisconnectedAndAmbiguousTabsNeverAuthorize() {
        // A true aggregate may belong to another tab; false may suppress disconnected
        // buffers. Neither observation identifies the current document's state.
        for aggregate in [kCFBooleanTrue, kCFBooleanFalse] {
            let f = Fixture(); f.values = [aggregate]
            let observation = f.observe()
            XCTAssertNotNil(observation.windowEdited)
            XCTAssertNil(observation.documentModified)
        }
        // We do not traverse tabs or use duplicate filenames to infer document scope.
        let f = Fixture(); _ = f.observe()
        XCTAssertFalse(f.calls.contains(kAXChildrenAttribute))
        XCTAssertFalse(f.calls.contains(kAXSelectedAttribute))
    }

    func testWindowObservationCannotPassHistoricalMarkerContract() {
        let id = MarkerObservation.Identity(pid: 123, window: 456, frame: [0,0,800,600],
            frontPID: 123, keyWindow: 456, document: "/owned/a.txt", diskSize: 20,
            diskSHA256: String(repeating: "a", count: 64))
        let f = Fixture()
        let before = MarkerObservation.Snapshot(identity: id, capturedAt: 100, title: "a.txt",
            modification: f.observe(), lines: [.init(text: "first row", bounds: [10,10,100,20]),
                                               .init(text: "second row", bounds: [10,40,100,20])])
        let dirty = Fixture(); dirty.values = [kCFBooleanTrue]
        var after = before; after.capturedAt = 30_000_200; after.modification = dirty.observe()
        after.lines[1].text += "z"; after.lines[1].bounds[2] += 8
        let result = MarkerObservation.validate(before: before, after: after, dispatchAt: 200, targetLine: 1, marker: "z")
        XCTAssertFalse(result.accepted)
        XCTAssertEqual(result.reason, "clean-to-modified transition was not observed")
        var background = before; background.identity.frontPID = 999
        let unsupported = MarkerObservation.validate(before: background, after: background, dispatchAt: 200, targetLine: 1, marker: "z")
        XCTAssertFalse(unsupported.accepted)
        XCTAssertTrue(unsupported.reason.contains("focus"))
    }
}
