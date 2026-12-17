@testable import GlueCore
import XCTest
import ApplicationServices
import Carbon.HIToolbox
@testable import glue

final class HandsTests: XCTestCase {
    func testLinkPressNeverDispatchesWhileAnotherWindowOwnsKeys() throws {
        var dispatched = 0
        XCTAssertThrowsError(try Hands.withLinkKeyProtection(action: "AXPress", role: "AXLink",
            foregroundControl: false, anotherWindowHasKey: true) { dispatched += 1 })
        XCTAssertEqual(dispatched, 0, "returning focus after the action cannot undo misplaced keys")
        for (action, role, control, other) in [
            ("AXPress", "AXLink", true, true),
            ("AXPress", "AXLink", false, false),
            ("AXPress", "AXButton", false, true),
            ("AXShowMenu", "AXLink", false, true)
        ] {
            XCTAssertEqual(try Hands.withLinkKeyProtection(action: action, role: role,
                foregroundControl: control, anotherWindowHasKey: other) { "dispatched" }, "dispatched")
        }
        enum Failure: Error { case original }
        XCTAssertThrowsError(try Hands.withLinkKeyProtection(action: "AXPress", role: "AXButton",
            foregroundControl: false, anotherWindowHasKey: true) { throw Failure.original }) { error in
            XCTAssertTrue(error is Failure)
        }
    }

    func testBackgroundSelectRequiresOneCompleteOption() {
        let options = [("Blue Green", true), ("Blue", true), ("Green", true)]
        XCTAssertEqual(Hands.pickOption(options, wanted: "Blue", exact: true), 1)
        for text in ["Gre", "Blue G", "missing", " "] {
            XCTAssertNil(Hands.pickOption(options, wanted: text, exact: true))
        }
        XCTAssertNil(Hands.pickOption([("Blue", true), ("Blue", true)], wanted: "Blue"))
        XCTAssertNil(Hands.pickOption([("Blue", false), ("Blue", false)], wanted: "Blue", exact: true))
        XCTAssertEqual(Hands.pickOption([("Blue", false), ("Blue", true)], wanted: "Blue", exact: true), 1)
    }

    func testPopupRoutingKeepsOwnKeysAndNewForegroundUntouched() {
        XCTAssertTrue(PopupKeyRouter.shouldRoute(source: 0, own: 100, front: 200, person: 200, target: 300))
        XCTAssertTrue(PopupKeyRouter.shouldRoute(source: 400, own: 100, front: 200, person: 200, target: 300))
        XCTAssertFalse(PopupKeyRouter.shouldRoute(source: 100, own: 100, front: 200, person: 200, target: 300))
        XCTAssertFalse(PopupKeyRouter.shouldRoute(source: 0, own: 100, front: 300, person: 200, target: 300))
        XCTAssertFalse(PopupKeyRouter.shouldRoute(source: 0, own: 100, front: 400, person: 200, target: 300))
        XCTAssertFalse(PopupKeyRouter.shouldRoute(source: 0, own: 100, front: nil, person: 200, target: 300))
        XCTAssertFalse(PopupKeyRouter.shouldRoute(source: 0, own: 100, front: 200, person: 200, target: 200))
        XCTAssertFalse(PopupKeyRouter.shouldRoute(source: 0, own: 100, front: 0, person: 0, target: 300))
    }

    func testRetainedPopupNeedsAValueReadBackAsOneOfItsOwnOptions() {
        // Whether items survive the menu is learned from the live menu; this is only the confirmation contract.
        let titles = ["Lines", "At Least", "Exactly", "Between"]
        XCTAssertTrue(RetainedPopupOptions.usable(value: "Exactly", titles: titles))
        XCTAssertTrue(RetainedPopupOptions.usable(value: "Bold", titles: ["Regular", "Bold"]), "no app or control name is required")
        XCTAssertFalse(RetainedPopupOptions.usable(value: "1.5", titles: titles), "a value that is not an option title cannot confirm a press")
        XCTAssertFalse(RetainedPopupOptions.usable(value: nil, titles: titles))
        XCTAssertFalse(RetainedPopupOptions.usable(value: "", titles: titles))
        XCTAssertFalse(RetainedPopupOptions.usable(value: "Lines", titles: ["Lines"]))
        XCTAssertFalse(RetainedPopupOptions.usable(value: "Lines", titles: ["Lines", "Lines", "Exactly"]), "duplicate titles are ambiguous")
    }

    func testIgnoredValueWriteIsOnlyAnUnchangedFieldOverTheWholeWait() async {
        let unchanged = await Hands.valueStayed(at: "old", checks: 4, interval: 1_000_000) { "old" }
        XCTAssertTrue(unchanged)
        var reads = ["old", "old", "new", "new"]
        let applied = await Hands.valueStayed(at: "old", checks: 4, interval: 1_000_000) { reads.removeFirst() }
        XCTAssertFalse(applied, "a late change is a write the app took; it must not be retyped")
        var partial = ["old", "ol"]
        let edited = await Hands.valueStayed(at: "old", checks: 4, interval: 1_000_000) { partial.removeFirst() }
        XCTAssertFalse(edited, "a partial edit must not be handed to another input path")
        let unreadable = await Hands.valueStayed(at: "old", checks: 2, interval: 1_000_000) { nil }
        XCTAssertFalse(unreadable)
    }

    func testGridCellsAreRecognisedByTheirCoordinateTitle() {
        for title in ["A1", "Z99", "AB12", "XFD1048576"] { XCTAssertTrue(Hands.isGridCoordinate(title), title) }
        for title in ["", "A0", "1A", "a1", "A01", "Cell A1", "A1:B2"] { XCTAssertFalse(Hands.isGridCoordinate(title), title) }
    }

    func testRetainedPopupExpiresOnChangesMissingObserverAndClockDiscontinuity() {
        let captured = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(RetainedPopupOptions.fresh(created: captured, now: captured.addingTimeInterval(29.9), changes: 7, currentChanges: 7))
        XCTAssertFalse(RetainedPopupOptions.fresh(created: captured, now: captured.addingTimeInterval(30), changes: 7, currentChanges: 7))
        XCTAssertFalse(RetainedPopupOptions.fresh(created: captured, now: captured, changes: 7, currentChanges: 8))
        XCTAssertFalse(RetainedPopupOptions.fresh(created: captured, now: captured, changes: 7, currentChanges: nil))
        XCTAssertFalse(RetainedPopupOptions.fresh(created: captured, now: captured.addingTimeInterval(-1), changes: 7, currentChanges: 7))
    }

    func testBackgroundPolicyStopsBeforeForegroundSideEffects() throws {
        var raised = false
        XCTAssertThrowsError(try Hands.withForegroundControl(allowed: false) { raised = true }) { error in
            XCTAssertTrue(String(describing: error).contains("Foreground control is off"))
        }
        XCTAssertFalse(raised)
        try Hands.withForegroundControl(allowed: true) { raised = true }
        XCTAssertTrue(raised)
        raised = false
        XCTAssertThrowsError(try Hands.withForegroundControl(allowed: false) { raised = true })
        XCTAssertFalse(raised, "Turning the setting off must revoke permission immediately")
    }

    func testUnchangedListingIsFoundBelowAnOutOfViewLine() {
        XCTAssertTrue(Hands.listingUnchanged("unchanged · 16 accessibility elements; visual content may have changed"))
        XCTAssertTrue(Hands.listingUnchanged("out of view · 19 below — glue scroll to bring them in\nunchanged · 52 accessibility elements; visual content may have changed"))
        XCTAssertFalse(Hands.listingUnchanged("~   [13] datetime value=\"1:29 PM\"\nchanged · 1 lines (--full for everything)"))
        XCTAssertFalse(Hands.listingUnchanged("[3] text \"unchanged · not a summary\" \nchanged · 1 lines"))
    }

    func testAnAppCountsAsQuitOnlyWithEvidence() {
        XCTAssertFalse(Hands.appQuit(terminated: nil, processGone: false))
        XCTAssertFalse(Hands.appQuit(terminated: false, processGone: false))
        XCTAssertTrue(Hands.appQuit(terminated: true, processGone: false))
        XCTAssertTrue(Hands.appQuit(terminated: nil, processGone: true))
    }

    func testCellCaptionNamesALoneCheckboxFromItsCellText() {
        XCTAssertEqual(HandState.cellCaption(texts: ["Cap"], others: 1), "Cap")
        XCTAssertNil(HandState.cellCaption(texts: ["Cap", "Version 2"], others: 1))
        XCTAssertNil(HandState.cellCaption(texts: ["Cap"], others: 2))
        XCTAssertNil(HandState.cellCaption(texts: [""], others: 1))
        XCTAssertNil(HandState.cellCaption(texts: [], others: 1))
    }

    func testSwitchCaptionIsTheTextThatStartsItsRow() {
        let toggle = CGRect(x: 820, y: 647, width: 36, height: 16)
        let texts: [(label: String, frame: CGRect)] = [("bash", CGRect(x: 458, y: 647, width: 30, height: 16)),
                                                       ("Item from unidentified developer.", CGRect(x: 458, y: 665, width: 174, height: 14)),
                                                       ("ExampleUpdater", CGRect(x: 458, y: 594, width: 83, height: 16))]
        XCTAssertEqual(HandState.switchCaption(for: toggle, among: texts), "bash")
        XCTAssertEqual(HandState.switchCaption(for: toggle, among: [("Show:", CGRect(x: 400, y: 647, width: 40, height: 16)), texts[0]]), "Show")
        XCTAssertNil(HandState.switchCaption(for: toggle, among: [("Right", CGRect(x: 870, y: 647, width: 30, height: 16))]))
        XCTAssertNil(HandState.switchCaption(for: toggle, among: [texts[1], texts[2]]))
    }

    func testLoneRowCaptionIgnoresDistanceButNotCrowding() {
        let popup = CGRect(x: 784, y: 429, width: 72, height: 24)
        let label = (label: "Dock position on screen", frame: CGRect(x: 416, y: 432, width: 147, height: 16))
        XCTAssertNil(HandState.rowCaption(for: popup, among: [label]))
        XCTAssertEqual(HandState.loneRowCaption(for: popup, among: [label]), "Dock position on screen")
        XCTAssertNil(HandState.loneRowCaption(for: popup, among: [label, ("Size", CGRect(x: 600, y: 432, width: 30, height: 16))]))
        XCTAssertNil(HandState.loneRowCaption(for: popup, among: [("Updated 3 times.", label.frame)]))
        XCTAssertNil(HandState.loneRowCaption(for: popup, among: [("Right", CGRect(x: 870, y: 432, width: 30, height: 16))]))
    }

    func testTwinButtonsTakeTheirRowCaption() {
        // TextEdit settings: "Plain text font:" [Change...] Menlo, "Rich text font:" [Change...] Helvetica.
        let button = CGRect(x: 153, y: 296, width: 72, height: 22)
        let texts: [(label: String, frame: CGRect)] = [
            ("Plain text font:", CGRect(x: 41, y: 299, width: 100, height: 16)),
            ("Menlo Regular 11", CGRect(x: 236, y: 299, width: 110, height: 16)),
            ("Rich text font:", CGRect(x: 41, y: 324, width: 92, height: 16)),
        ]
        let caption = HandState.rowCaption(for: button, among: texts)
        XCTAssertEqual(caption, "Plain text font")
        XCTAssertEqual(HandState.rowTagged("  button \"Change...\" disabled", label: "Change...", caption: "Plain text font"),
                       "  button \"Change...\" row=\"Plain text font\" disabled")
        XCTAssertNil(HandState.rowTagged("  button \"Change...\" row=\"Plain text font\"", label: "Change...", caption: "Plain text font"))
        XCTAssertNil(HandState.rowTagged("  checkbox \"Change...\"", label: "Change...", caption: "Plain text font"))
    }

    func testCustomActionNamesAnOtherwiseUnnamedButton() {
        XCTAssertEqual(HandState.customActionName(["AXPress", "Name:Decrease Font Size\nTarget:0x0\nSelector:(null)"]), "Decrease Font Size")
        XCTAssertNil(HandState.customActionName(["AXPress"]))
        XCTAssertNil(HandState.customActionName(["AXPress", "Name:Move previous\nTarget:0x0", "Name:Move next\nTarget:0x0"]))
        XCTAssertNil(HandState.customActionName(["Name:\nTarget:0x0"]))
    }

    func testRowCaptionNamesAnUnnamedControlFromTheTextOnItsRow() {
        // Preview's Adjust Color: "Tint:" sits after its slider in AX order but left of it on screen.
        let slider = CGRect(x: 729, y: 484, width: 160, height: 17)
        let texts: [(label: String, frame: CGRect)] = [
            ("Temperature:", CGRect(x: 626, y: 463, width: 90, height: 16)),
            ("Tint:", CGRect(x: 672, y: 484, width: 44, height: 16)),
            ("Sepia:", CGRect(x: 663, y: 505, width: 53, height: 16)),
        ]
        XCTAssertEqual(HandState.rowCaption(for: slider, among: texts), "Tint")
        // A caption on another row or to the right does not name it, nor does a text without a colon
        // that reads as a value or follows another text on the row.
        XCTAssertNil(HandState.rowCaption(for: slider, among: [("50 pt", CGRect(x: 672, y: 484, width: 44, height: 16))]))
        XCTAssertNil(HandState.rowCaption(for: slider, among: [("pt", CGRect(x: 690, y: 484, width: 26, height: 16))]))
        XCTAssertEqual(HandState.rowCaption(for: slider, among: [("Size:", CGRect(x: 600, y: 484, width: 30, height: 16)),
                                                               ("Tint", CGRect(x: 672, y: 484, width: 44, height: 16))]), "Size")
        // Pages' Spacing rows: "Before Paragraph" starts the row, 77 pt left of its field.
        let field = CGRect(x: 1397, y: 619, width: 46, height: 22)
        XCTAssertEqual(HandState.rowCaption(for: field, among: [("Before Paragraph", CGRect(x: 1219, y: 622, width: 101, height: 17)),
                                                              ("After Paragraph", CGRect(x: 1219, y: 653, width: 92, height: 17))]), "Before Paragraph")
        XCTAssertNil(HandState.rowCaption(for: slider, among: [("Sepia:", CGRect(x: 663, y: 505, width: 53, height: 16))]))
        XCTAssertNil(HandState.rowCaption(for: slider, among: [("Max:", CGRect(x: 900, y: 484, width: 30, height: 16))]))
        XCTAssertNil(HandState.rowCaption(for: slider, among: [("Far:", CGRect(x: 400, y: 484, width: 30, height: 16))]))
    }

    func testTileCaptionNamesAThumbnailFromTheTextUnderIt() {
        // GarageBand project chooser item: thumbnail button, "Empty Project" 10 pt under it.
        let thumb = CGRect(x: 733, y: 432, width: 152, height: 100)
        XCTAssertEqual(HandState.tileCaption(for: thumb, among: [("Empty Project", CGRect(x: 760, y: 542, width: 98, height: 18))]), "Empty Project")
        // Too far down, beside it, or two candidates: no name.
        XCTAssertNil(HandState.tileCaption(for: thumb, among: [("Empty Project", CGRect(x: 760, y: 560, width: 98, height: 18))]))
        XCTAssertNil(HandState.tileCaption(for: thumb, among: [("Empty Project", CGRect(x: 900, y: 542, width: 98, height: 18))]))
        XCTAssertNil(HandState.tileCaption(for: thumb, among: [("A", CGRect(x: 760, y: 542, width: 98, height: 18)),
                                                               ("Bee", CGRect(x: 780, y: 540, width: 30, height: 18))]))
    }

    func testAboveCaptionNamesAControlFromTheTextJustOverIt() {
        // Keynote's Animate pane: "Delivery" sits 5 pt over its full-width pop-up, same left edge.
        let delivery = CGRect(x: 1665, y: 468, width: 240, height: 22)
        let keynote: [(label: String, frame: CGRect)] = [
            ("Text Animation", CGRect(x: 1665, y: 314, width: 240, height: 17)),
            ("Order", CGRect(x: 1665, y: 395, width: 166, height: 17)),
            ("Delivery", CGRect(x: 1665, y: 446, width: 240, height: 17)),
        ]
        XCTAssertEqual(HandState.aboveCaption(for: delivery, among: keynote), "Delivery")
        // Finder's Info window: the caption starts after the disclosure triangle, 10 pt in.
        let name = CGRect(x: 67, y: 397, width: 243, height: 26)
        let finder: [(label: String, frame: CGRect)] = [("Name & Extension:", CGRect(x: 77, y: 376, width: 101, height: 16))]
        XCTAssertEqual(HandState.aboveCaption(for: name, among: finder), "Name & Extension")
        // A collapsed section's "Fetching…" at the same spot is a status, not a caption.
        XCTAssertEqual(HandState.aboveCaption(for: name, among: finder + [("Fetching…", CGRect(x: 85, y: 377, width: 57, height: 16))]),
                       "Name & Extension")
        // Two captions, a text far above, one off to the side, a value or a wider sentence name nothing.
        XCTAssertNil(HandState.aboveCaption(for: name, among: finder + [("Kind:", CGRect(x: 72, y: 378, width: 40, height: 16))]))
        XCTAssertNil(HandState.aboveCaption(for: delivery, among: [("Delivery", CGRect(x: 1665, y: 420, width: 240, height: 17))]))
        XCTAssertNil(HandState.aboveCaption(for: delivery, among: [("Delivery", CGRect(x: 1720, y: 446, width: 100, height: 17))]))
        XCTAssertNil(HandState.aboveCaption(for: delivery, among: [("1 s", CGRect(x: 1665, y: 446, width: 40, height: 17))]))
        XCTAssertNil(HandState.aboveCaption(for: name, among: [("Use this application to open all documents",
                                                                 CGRect(x: 67, y: 376, width: 300, height: 16))]))
    }

    func testColorWellTakesTheCaptionOnItsRow() {
        // Grapher's Inspector: "Color:" at x 1113–1147, the well at 1153, same row; the line well has no caption.
        let nodes = [node(950, 0, "AXWindow", "Inspector", frame: CGRect(x: 972, y: 344, width: 300, height: 202)),
                     node(951, 1, "AXStaticText", frame: CGRect(x: 1113, y: 512, width: 34, height: 16), extra: [kAXValueAttribute: "Color:"]),
                     node(952, 1, "AXColorWell", frame: CGRect(x: 1153, y: 504, width: 62, height: 32), extra: [kAXValueAttribute: "rgb 0.5 0.5 0.5 0.5"]),
                     node(953, 1, "AXColorWell", frame: CGRect(x: 1095, y: 389, width: 62, height: 32), extra: [kAXValueAttribute: "rgb 0 0 0 1"])]
        let state = HandState(nodes: nodes, window: CGRect(x: 972, y: 344, width: 300, height: 202), full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.label), ["Inspector", "Color:", "Color", ""])
    }

    func testUntitledSelectedRowMarksItsFirstListedItem() {
        // The Fonts panel: rows have no title; the selected one holds "Aa" and "Helvetica" texts.
        let nodes = [node(970, 0, "AXWindow", "Fonts", frame: CGRect(x: 1400, y: 600, width: 480, height: 300)),
                     node(971, 1, "AXRow", frame: CGRect(x: 1413, y: 778, width: 235, height: 32), extra: [kAXSelectedAttribute: true]),
                     node(972, 2, "AXCell", frame: CGRect(x: 1423, y: 778, width: 215, height: 32)),
                     node(973, 3, "AXStaticText", frame: CGRect(x: 1430, y: 785, width: 18, height: 18), extra: [kAXValueAttribute: "Aa"]),
                     node(974, 3, "AXStaticText", frame: CGRect(x: 1457, y: 785, width: 173, height: 18), extra: [kAXValueAttribute: "Helvetica"]),
                     node(980, 3, "AXCheckBox", "favorite", frame: CGRect(x: 1620, y: 785, width: 16, height: 16), extra: [kAXValueAttribute: NSNumber(value: 0)]),
                     node(981, 3, "AXDisclosureTriangle", frame: CGRect(x: 1415, y: 785, width: 12, height: 16), extra: [kAXValueAttribute: NSNumber(value: 0)]),
                     node(978, 2, "AXCell", frame: CGRect(x: 1640, y: 778, width: 60, height: 32)),
                     node(979, 3, "AXStaticText", frame: CGRect(x: 1640, y: 785, width: 60, height: 18), extra: [kAXValueAttribute: "4 styles"]),
                     node(975, 1, "AXRow", frame: CGRect(x: 1413, y: 810, width: 235, height: 32), extra: [kAXSelectedAttribute: false]),
                     node(976, 2, "AXCell", frame: CGRect(x: 1423, y: 810, width: 215, height: 32)),
                     node(977, 3, "AXStaticText", frame: CGRect(x: 1457, y: 817, width: 173, height: 18), extra: [kAXValueAttribute: "Helvetica Neue"])]
        let state = HandState(nodes: nodes, window: CGRect(x: 1400, y: 600, width: 480, height: 300), full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map { $0.text.hasSuffix(" selected") }, [false, true, true, false, false, false, false])
    }

    func testValueFieldTakesTheNameOfTheSliderBesideIt() {
        // The Colors panel: "Brightness" above the slider (63–221), its "50%" field at 227 on the same row.
        let nodes = [node(960, 0, "AXWindow", "Colors", frame: CGRect(x: 50, y: 680, width: 240, height: 320)),
                     node(961, 1, "AXStaticText", frame: CGRect(x: 63, y: 787, width: 59, height: 16), extra: [kAXValueAttribute: "Brightness"]),
                     node(962, 1, "AXSlider", frame: CGRect(x: 63, y: 803, width: 158, height: 17), extra: [kAXValueAttribute: NSNumber(value: 0.5)]),
                     node(963, 1, "AXTextField", frame: CGRect(x: 227, y: 799, width: 52, height: 24), extra: [kAXValueAttribute: "50%"]),
                     node(964, 1, "AXTextField", frame: CGRect(x: 227, y: 900, width: 52, height: 24), extra: [kAXValueAttribute: "7"])]
        let state = HandState(nodes: nodes, window: CGRect(x: 50, y: 680, width: 240, height: 320), full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.label), ["Colors", "Brightness", "Brightness", "Brightness", ""])
    }

    func testNoMenuIsOnScreenForAProcessThatDoesNotExist() {
        XCTAssertFalse(Hands.menuOnScreen(pid: -1))
        let a = CGRect(x: 0, y: 0, width: 100, height: 100), far = CGRect(x: 500, y: 0, width: 50, height: 50)
        XCTAssertTrue(Hands.frontWindowCovers(2, frontPid: 7, order: [(1, 7, a), (2, 9, a)]))
        XCTAssertFalse(Hands.frontWindowCovers(2, frontPid: 7, order: [(2, 9, a), (1, 7, a)]))
        XCTAssertFalse(Hands.frontWindowCovers(2, frontPid: 7, order: [(1, 7, far), (2, 9, a)]))
        XCTAssertFalse(Hands.frontWindowCovers(2, frontPid: 7, order: [(3, 8, a), (2, 9, a)]))
        XCTAssertEqual(Hands.frontWindowOwner(7, order: [(1, 8, a), (2, 7, a)]), 7)
        XCTAssertEqual(Hands.frontWindowOwner(5, order: [(1, 8, a), (2, 7, a)]), 8)
        XCTAssertNil(Hands.frontWindowOwner(5, order: []))
        // The front app's own window above the target counts too: a right-click would lift the target over it.
        XCTAssertTrue(Hands.frontWindowCovers(2, frontPid: 9, order: [(1, 9, a), (2, 9, a)]))
    }

    func testCoverRefusalNamesTheOverlapAndTheBackgroundWayThrough() {
        let note = Hands.overlapNote(front: "TextEdit", covering: [CGRect(x: 358, y: 222, width: 569, height: 471)],
                                     target: CGRect(x: 438, y: 30, width: 1036, height: 1050))
        XCTAssertTrue(note.contains("TextEdit's window at 358,222 569×471 lies over this window at 438,30 1036×1050"), note)
        XCTAssertTrue(note.contains("does not overlap"), note)
        XCTAssertTrue(note.contains("only if it is yours to arrange"), note)
    }

    func testBackgroundMenuWaitsForThePersonsPointerToRest() {
        XCTAssertTrue(Hands.pointerResting(sinceLastEvent: 1.2, buttonDown: false))
        XCTAssertFalse(Hands.pointerResting(sinceLastEvent: 0.3, buttonDown: false))
        // A held button is a drag in progress however long the pointer has been still.
        XCTAssertFalse(Hands.pointerResting(sinceLastEvent: 5, buttonDown: true))
        let reply = Hands.handsBusyRefusal("This press opens a menu.")
        XCTAssertTrue(reply.hasPrefix("the person is using the mouse or keyboard, so the menu was not opened and nothing was chosen."), reply)
        XCTAssertTrue(reply.contains("typed letters pick menu items, Return chooses one"), reply)
        XCTAssertTrue(Hands.personKeyEvents.contains(.keyDown), "typing counts as busy hands, not only the pointer")
    }

    func testMenuInputNoteOnlyWhenThePersonActedWhileTheMenuWasOpen() {
        XCTAssertEqual(Hands.menuInputNote(open: 0.6, sinceKey: 4, sinceClick: 9), "")
        XCTAssertTrue(Hands.menuInputNote(open: 0.6, sinceKey: 0.2, sinceClick: 9).contains("The person typed while the menu was open"))
        XCTAssertTrue(Hands.menuInputNote(open: 0.6, sinceKey: 0.2, sinceClick: 0.1).contains("typed and clicked"))
        XCTAssertEqual(Hands.menuInputNote(since: nil), "")
    }

    func testBackgroundDragRefusalSaysAnObjectMoveNeedsThePointer() {
        let reply = Hands.backgroundDragRefusal("the drag does not start and end in one accessible text field")
        XCTAssertTrue(reply.hasPrefix("the drag does not start and end in one accessible text field; nothing was dragged"))
        XCTAssertTrue(reply.contains("Moving or resizing a shape"))
        XCTAssertTrue(reply.contains("foreground control"))
    }

    func testBackgroundDragIntoAnotherWindowSaysNothingMovedAndWhatToDoInstead() {
        let reply = Hands.backgroundDragOutsideRefusal
        XCTAssertTrue(reply.hasPrefix("the drag ends outside this window; nothing was dragged"))
        XCTAssertTrue(reply.contains("foreground control"))
        XCTAssertTrue(reply.contains("the other window"))
    }

    func testBackgroundDisabledMenuRefusalSaysGlueWaitedForRevalidation() {
        let reply = Hands.backgroundDisabledMenuRefusal("Format > Font > Outline")
        XCTAssertTrue(reply.hasPrefix("menu item \"Format > Font > Outline\" reads as disabled; no menu item was chosen"))
        XCTAssertTrue(reply.contains("1.5 seconds"))
        XCTAssertTrue(reply.contains("stayed disabled"))
        XCTAssertTrue(reply.contains("no keyboard shortcut"))
        XCTAssertFalse(reply.contains("disabled for this window"))
    }

    func testContextMenuReplySaysHowToLeaveTheMenu() {
        let reply = Hands.contextMenuOpenedReply("[17] textarea")
        XCTAssertTrue(reply.hasPrefix("opened the context menu of [17] textarea"))
        XCTAssertTrue(reply.contains("glue key escape"))
        XCTAssertTrue(reply.contains("no script"))
    }

    func testMenuRolesCountAsInsideAMenu() {
        XCTAssertTrue(Hands.isMenuRole("AXMenuItem"))
        XCTAssertTrue(Hands.isMenuRole("AXMenu"))
        XCTAssertTrue(Hands.isMenuRole("AXMenuBarItem"))
        XCTAssertFalse(Hands.isMenuRole("AXCheckBox"))
        XCTAssertFalse(Hands.isMenuRole("AXPopUpButton"))
        XCTAssertFalse(Hands.isMenuRole(nil))
        XCTAssertFalse(Hands.menuTakesInput(pid: -1))
    }

    func testAttachSaysWhenTheAskedAppIsRunningWithoutWindows() {
        let running = [(name: "Finder", hidden: false), (name: "Bluetooth File Exchange", hidden: false), (name: "Notes", hidden: true)]
        XCTAssertTrue(Attachments.windowlessNote("bluetooth", nil, running: running)?
            .hasPrefix("\"Bluetooth File Exchange\" is running but has no window on screen") == true)
        XCTAssertTrue(Attachments.windowlessNote("Notes", nil, running: running)?.contains("is hidden") == true)
        XCTAssertNil(Attachments.windowlessNote("Notes", "Shopping", running: running))
        XCTAssertNil(Attachments.windowlessNote("Pages", nil, running: running))
    }

    func testStepperTakesTheNameOfTheFieldBesideIt() {
        // TextEdit's Table panel: fields at x 204–261, steppers at 267, rows 46 pt apart.
        let fields: [(label: String, frame: CGRect)] = [("Rows", CGRect(x: 204, y: 630, width: 57, height: 24)),
                                                        ("Columns", CGRect(x: 204, y: 676, width: 57, height: 24))]
        XCTAssertEqual(HandState.stepperField(for: CGRect(x: 267, y: 674, width: 22, height: 28), among: fields), "Columns")
        XCTAssertEqual(HandState.stepperField(for: CGRect(x: 267, y: 628, width: 22, height: 28), among: fields), "Rows")
        XCTAssertNil(HandState.stepperField(for: CGRect(x: 320, y: 674, width: 22, height: 28), among: fields))
        XCTAssertNil(HandState.stepperField(for: CGRect(x: 180, y: 674, width: 22, height: 28), among: fields))
    }

    func testSetPreservesNumericAXTypesWithoutChangingTextFields() throws {
        for role in [kAXSliderRole, kAXIncrementorRole] {
            let value = try Hands.accessibilityValue("-1.25e2", role: role)
            XCTAssertEqual(CFGetTypeID(value), CFNumberGetTypeID())
            XCTAssertEqual((value as? NSNumber)?.doubleValue, -125)
            for invalid in ["", "hello", "nan", "inf", "1e999"] {
                XCTAssertThrowsError(try Hands.accessibilityValue(invalid, role: role))
            }
        }
        for role in [kAXTextFieldRole, kAXTextAreaRole, "AXComboBox"] {
            let value = try Hands.accessibilityValue("001.50", role: role)
            XCTAssertEqual(CFGetTypeID(value), CFStringGetTypeID())
            XCTAssertEqual(value as? String, "001.50")
        }
    }

    func testBackgroundSetFieldGuardCoversEditingKeysButAllowsDocumentCommands() {
        for key in ["tab", "shift+tab", "return", "enter", "escape", "left", "alt+right", "a", "shift+a"] {
            XCTAssertTrue(Hands.requiresFieldDestination(key), key)
        }
        for key in ["cmd+s", "command+w", "CMD+Z", "ctrl+a", "control+e"] {
            XCTAssertFalse(Hands.requiresFieldDestination(key), key)
        }
    }

    func testSetFocusesUnfocusedTextFieldsOnly() {
        for role in [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole] {
            XCTAssertTrue(Hands.focusesBeforeSet(role: role, focused: false))
            XCTAssertTrue(Hands.focusesBeforeSet(role: role, focused: nil))
            XCTAssertFalse(Hands.focusesBeforeSet(role: role, focused: true))
        }
        for role in [kAXSliderRole, kAXIncrementorRole] {
            XCTAssertFalse(Hands.focusesBeforeSet(role: role, focused: false))
        }
        XCTAssertFalse(Hands.focusesBeforeSet(role: nil, focused: false))
    }

    func testWindowControlsPrecedeBulkContentWithoutReorderingPeers() {
        let roles = [kAXScrollAreaRole, kAXToolbarRole, kAXButtonRole, kAXTableRole, kAXTextFieldRole]
        XCTAssertEqual(Capture.windowChildOrder(roles), [1, 2, 4, 0, 3])
        XCTAssertEqual(Capture.windowChildOrder([kAXGroupRole, kAXToolbarRole, kAXButtonRole]), [1, 2, 0])
        XCTAssertEqual(Capture.windowChildOrder([]), [])
        XCTAssertEqual(Capture.windowChildOrder([kAXGroupRole, kAXScrollAreaRole, kAXButtonRole, "AXSheet"]), [3, 2, 0, 1])
    }

    func testUnknownNumberBeforeAnyReadSaysToReadFirst() {
        XCTAssertEqual(Hands.unknownElementMessage("11", numbered: true), "element 11 is gone — run `glue state`")
        let fresh = Hands.unknownElementMessage("11", numbered: false)
        XCTAssertFalse(fresh.contains("gone"))
        XCTAssertTrue(fresh.contains("glue state"))
    }

    func testPressErrorCountsAsDoneOnlyWhenTheBoxChanged() {
        XCTAssertTrue(Hands.pressToggled(role: kAXCheckBoxRole, before: NSNumber(value: 0), after: NSNumber(value: 1)))
        XCTAssertTrue(Hands.pressToggled(role: kAXRadioButtonRole, before: NSNumber(value: 0), after: NSNumber(value: 1)))
        XCTAssertFalse(Hands.pressToggled(role: kAXCheckBoxRole, before: NSNumber(value: 0), after: NSNumber(value: 0)))
        XCTAssertFalse(Hands.pressToggled(role: kAXCheckBoxRole, before: NSNumber(value: 0), after: nil))
        XCTAssertFalse(Hands.pressToggled(role: kAXCheckBoxRole, before: nil, after: NSNumber(value: 1)))
        XCTAssertTrue(Hands.pressToggled(role: kAXDisclosureTriangleRole, before: NSNumber(value: 0), after: NSNumber(value: 1)))
        XCTAssertFalse(Hands.pressToggled(role: kAXButtonRole, before: NSNumber(value: 0), after: NSNumber(value: 1)))
    }

    func testSheetPanelListsItsButtonsBeforeTheFileBrowser() {
        // Create ML save sheet: AXSheet > AXSplitGroup [sidebar, splitter, browser, nav, back/fwd, Where:, search, buttons].
        let panel = [kAXScrollAreaRole, kAXSplitterRole, kAXSplitGroupRole, kAXGroupRole, kAXMenuButtonRole,
                     kAXPopUpButtonRole, kAXTextFieldRole, kAXButtonRole, kAXButtonRole]
        XCTAssertEqual(Capture.windowChildOrder(panel), [4, 5, 6, 7, 8, 1, 2, 3, 0])
        XCTAssertTrue(Capture.ordersControlsFirst(role: kAXWindowRole, depth: 0, parentRole: nil))
        XCTAssertTrue(Capture.ordersControlsFirst(role: "AXSheet", depth: 1, parentRole: kAXWindowRole))
        XCTAssertTrue(Capture.ordersControlsFirst(role: kAXSplitGroupRole, depth: 2, parentRole: "AXSheet"))
        XCTAssertTrue(Capture.ordersControlsFirst(role: kAXGroupRole, depth: 2, parentRole: "AXSheet"))
        // The browser inside the panel, and ordinary window content, keep the app's order.
        XCTAssertFalse(Capture.ordersControlsFirst(role: kAXSplitGroupRole, depth: 3, parentRole: kAXSplitGroupRole))
        XCTAssertFalse(Capture.ordersControlsFirst(role: kAXSplitGroupRole, depth: 1, parentRole: kAXWindowRole))
        XCTAssertFalse(Capture.ordersControlsFirst(role: kAXGroupRole, depth: 0, parentRole: nil))
    }

    func testRepeatedNodesKeepTheirFirstPlace() {
        // Numbers: an orphan row walked again yields cells the table walk already listed.
        XCTAssertEqual(HandState.firstSeen([1, 2, 3, 9, 2, 3, 4], key: { $0 }), [1, 2, 3, 9, 4])
        XCTAssertEqual(HandState.firstSeen([Int](), key: { $0 }), [])
    }

    func testFocusOrphanedFromItsParentIsFound() {
        // Numbers: textarea 5 ⊂ scroll 4 ⊂ popover 3, whose parent table 2 lists rows but not the popover.
        let parents = [5: 4, 4: 3, 3: 2, 2: 1, 1: 0]
        let children = [0: [1], 1: [2], 2: [10, 11], 3: [4], 4: [5]]
        func links(from start: Int, children: [Int: [Int]] = children, parents: [Int: Int] = parents) -> [[Int]] {
            HandState.orphanLinks(from: start, isTarget: { $0 == 0 }, parent: { parents[$0] },
                                  lists: { children[$0, default: []].contains($1) }).map { [$0.0, $0.1] }
        }
        func link(from start: Int, children: [Int: [Int]] = children, parents: [Int: Int] = parents) -> [Int]? {
            links(from: start, children: children, parents: parents).first
        }
        XCTAssertEqual(link(from: 5), [3, 2])
        // Every link listed: the walk left that part out on purpose.
        XCTAssertNil(link(from: 5, children: children.merging([2: [3]]) { $1 }))
        // The chain ends somewhere other than the attached window.
        XCTAssertNil(link(from: 5, parents: parents.merging([1: 9]) { $1 }))
        // The topmost broken link wins, so the whole popover is walked.
        XCTAssertEqual(link(from: 5, children: children.merging([3: []]) { $1 }), [3, 2])
        // Preview's text box: the lower break is kept too, or a walk from the popover never reaches the field.
        XCTAssertEqual(links(from: 5, children: children.merging([3: []]) { $1 }), [[3, 2], [4, 3]])
        XCTAssertEqual(links(from: 5, children: children.merging([2: [3]]) { $1 }), [])
    }

    func testOnlyScrollBarsMarksUndescribedCanvas() {
        // Pages before it is asked for its tree: the document scroll area lists two scroll bars.
        XCTAssertTrue(WebAccess.onlyScrollBars([kAXScrollBarRole, kAXScrollBarRole]))
        XCTAssertFalse(WebAccess.onlyScrollBars([kAXScrollBarRole, "AXLayoutArea", kAXScrollBarRole]))
        XCTAssertFalse(WebAccess.onlyScrollBars([kAXTableRole]))
        // An empty scroll area is just empty, not a canvas waiting to be described.
        XCTAssertFalse(WebAccess.onlyScrollBars([]))
    }

    func testPictureMappingConvertsPixelsToContentPoints() {
        // Pages on a 1x display: the picture starts at the title bar, 28 points above the content.
        XCTAssertEqual(Hands.pictureMapping(scale: 1, offset: CGPoint(x: 0, y: 28)),
                       "To click a spot in this picture: X = picture x, Y = picture y − 28.")
        XCTAssertEqual(Hands.pictureMapping(scale: 2, offset: CGPoint(x: 0, y: 28)),
                       "To click a spot in this picture: X = picture x ÷ 2.00, Y = picture y ÷ 2.00 − 28.")
        XCTAssertEqual(Hands.pictureMapping(scale: 0.8, offset: .zero),
                       "To click a spot in this picture: X = picture x ÷ 0.80, Y = picture y ÷ 0.80.")
    }

    func testNewTabFlagSurvivesCLIWireAndBatch() throws {
        let request = try HandRequest.parse(["open", "about:blank", "--new-tab"])
        try request.validate()
        let decoded = try JSONDecoder().decode(HandRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(decoded.command, "open")
        XCTAssertEqual(decoded.args, ["about:blank"])
        XCTAssertEqual(decoded.flags, ["new-tab": true])
        let step = try HandStep.parse(["open example.com --new-tab"])[0].request()
        XCTAssertEqual(step.flags, ["new-tab": true])
        XCTAssertThrowsError(try HandRequest.parse(["key", "cmd+t", "--new-tab"]))
    }

    func testPointerDragFlagSurvivesParseAndBatch() throws {
        let request = try HandRequest.parse(["drag", "12", "640,300", "--pointer"])
        try request.validate()
        XCTAssertEqual(request.flags, ["pointer": true])
        let decoded = try JSONDecoder().decode(HandRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(decoded.flags, ["pointer": true])
        let step = try HandStep.parse(["drag 10,20 30,40 --pointer"])[0].request()
        XCTAssertEqual(step.flags, ["pointer": true])
        XCTAssertThrowsError(try HandRequest.parse(["drag", "12", "13", "--right"]))
    }

    func testAttachableWindowSubroles() {
        for role in [kAXStandardWindowSubrole, kAXDialogSubrole, kAXSystemDialogSubrole, kAXFloatingWindowSubrole, kAXSystemFloatingWindowSubrole, "AXUnknown", "Quick Look"] {
            XCTAssertTrue(TargetWindow.isAttachableSubrole(role))
        }
        for role in [nil, "AXMenu", "AXDesktop"] as [String?] {
            XCTAssertFalse(TargetWindow.isAttachableSubrole(role))
        }
    }

    func testPanelManagementParsing() throws {
        for command in ["windows", "detach"] {
            var request = try HandRequest.parse([command])
            request.panel = "" // These commands do not need a conversation environment.
            try request.validate()
            XCTAssertEqual(request.command, command)
            XCTAssertEqual(request.args, [])
            XCTAssertEqual(request.flags, [:])
        }
        let byID = try HandRequest.parse(["attach", "w12"])
        try byID.validate()
        XCTAssertEqual(byID.args, ["w12"])
        XCTAssertNil(byID.app)
        let byApp = try HandRequest.parse(["attach", "--app", "Google Chrome"])
        try byApp.validate()
        XCTAssertEqual(byApp.app, "Google Chrome")
        let byTitle = try HandRequest.parse(["--app", "Chrome", "attach", "--window", "Project notes"])
        try byTitle.validate()
        XCTAssertEqual(byTitle.app, "Chrome")
        XCTAssertEqual(byTitle.window, "Project notes")
        XCTAssertEqual(byTitle.args, [])
        var detach = try HandRequest.parse(["detach", "--window", "Project"])
        try detach.validate()
        XCTAssertEqual(detach.window, "Project")
        detach.panel = "panel-id"
        try detach.validate()
        let literal = try HandRequest.parse(["attach", "--", "--app"])
        try literal.validate()
        XCTAssertEqual(literal.args, ["--app"])
        XCTAssertNil(literal.app)
    }

    func testChatParsingAndTranscript() throws {
        try HandRequest.parse(["chat"]).validate()
        let counted = try HandRequest.parse(["chat", "5", "--window", "Notes"])
        try counted.validate()
        XCTAssertEqual(counted.args, ["5"])
        XCTAssertThrowsError(try HandRequest.parse(["chat", "5", "6"]).validate())
        XCTAssertTrue(Hands.panelCommands.contains("glue chat"))
        XCTAssertFalse(Hands.commands.contains("glue chat"))

        let chat = ChatModel()
        XCTAssertEqual(chat.transcript(last: 20), "no messages in this panel yet")
        chat.messages = [
            Message(kind: .user, author: "Sam", body: "open example.com"),
            Message(kind: .note, author: "", body: "alex clicked link\nsecond line"),
            Message(kind: .agent, author: "Opus", body: "done"),
        ]
        let lines = chat.transcript(last: 2).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasSuffix(" · note: alex clicked link"))
        XCTAssertEqual(lines[1], "    second line")
        XCTAssertTrue(lines[2].hasSuffix(" · Opus: done"))
        XCTAssertEqual(chat.transcript(last: 0), "no messages in this panel yet")
    }

    func testChatSinceAndShort() throws {
        let parsed = try HandRequest.parse(["chat", "--since", "12:56:55", "--short", "--window", "Notes"])
        try parsed.validate()
        XCTAssertEqual(parsed.since, "12:56:55")
        XCTAssertEqual(parsed.flags["short"], true)
        XCTAssertThrowsError(try HandRequest.parse(["chat", "--since"]))
        XCTAssertThrowsError(try HandRequest.parse(["chat", "--since", "25:00"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["chat", "--since", "noon"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["state", "--since", "12:00"]))
        XCTAssertThrowsError(try HandRequest.parse(["state", "--short"]))

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = ISO8601DateFormatter().date(from: "2026-10-13T13:00:00Z")!
        XCTAssertEqual(try ChatModel.since("12:56:55", now: now, calendar: calendar),
                       ISO8601DateFormatter().date(from: "2026-10-13T12:56:55Z"))
        XCTAssertEqual(try ChatModel.since("23:30", now: now, calendar: calendar),
                       ISO8601DateFormatter().date(from: "2026-10-12T23:30:00Z"))

        let base = Date(timeIntervalSince1970: 1_000_000)
        let chat = ChatModel()
        var old = Message(kind: .user, author: "Sam", body: "what is this page")
        old.date = base
        var sameSecond = Message(kind: .agent, author: "Opus", body: "seen already")
        sameSecond.date = base.addingTimeInterval(0.4)
        var later = Message(kind: .agent, author: "Opus", body: "## Dashboard\n\n- one\n- two")
        later.date = base.addingTimeInterval(5)
        chat.messages = [old, sameSecond, later]

        let fresh = chat.transcript(last: .max, since: base).components(separatedBy: "\n")
        XCTAssertTrue(fresh[0].hasSuffix(" · Opus: ## Dashboard"))
        XCTAssertEqual(fresh.count, 4)
        XCTAssertTrue(chat.transcript(last: .max, since: base, short: true).hasSuffix(" · Opus: ## Dashboard (+2 lines)"))
        XCTAssertEqual(chat.transcript(last: .max, since: base.addingTimeInterval(5)), "no new messages")

        var long = Message(kind: .agent, author: "Opus", body: String(repeating: "a", count: 300))
        long.date = base.addingTimeInterval(9)
        chat.messages = [long]
        let clipped = chat.transcript(last: 1, short: true)
        XCTAssertTrue(clipped.hasSuffix(String(repeating: "a", count: 159) + "…"))
    }

    func testPanelManagementRejectsWrongArityAndSelectors() {
        for arguments in [["windows", "extra"], ["detach", "extra"], ["attach"], ["attach", "w1", "w2"],
                          ["attach", "--window", "Title"], ["attach", "w1", "--app", "Chrome"],
                          ["attach", "w1", "--window", "Title"], ["attach", "--app", "   "]] {
            XCTAssertThrowsError(try HandRequest.parse(arguments).validate(), arguments.joined(separator: " "))
        }
        XCTAssertThrowsError(try HandRequest.parse(["attach", "--app"])) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("--app needs an app name\nusage: glue attach "))
        }
        XCTAssertThrowsError(try HandRequest.parse(["attach", "--app", "Chrome", "--window"]))
    }

    func testPanelManagementRejectsUnsupportedFlagsAndBatching() throws {
        for command in ["windows", "attach", "detach", "chat"] {
            for flag in ["full", "screenshot", "right", "double", "enter", "pointer"] {
                XCTAssertThrowsError(try HandRequest.parse([command, "--" + flag]))
                XCTAssertThrowsError(try HandRequest(command: command, flags: [flag: true]).validate())
            }
            XCTAssertThrowsError(try HandStep.parse([command])[0].request())
        }
        for command in ["windows", "detach", "state", "find", "click", "do"] {
            XCTAssertThrowsError(try HandRequest.parse([command, "--app", "Chrome"]))
            XCTAssertThrowsError(try HandRequest(command: command, app: "Chrome").validate())
        }
    }

    func testAppSelectorSocketRoundTrip() throws {
        let request = try HandRequest.parse(["attach", "--app", "Chrome", "--window", "Notes"])
        let decoded = try JSONDecoder().decode(HandRequest.self, from: JSONEncoder().encode(request))
        try decoded.validate()
        XCTAssertEqual(decoded.app, "Chrome")
        XCTAssertEqual(decoded.window, "Notes")
        // Older clients omit the optional app field.
        let legacy = Data(#"{"panel":"","token":"","command":"state","args":[],"flags":{}}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(HandRequest.self, from: legacy).app)
    }

    func testNovemberUsageErrorsAndScrollOrder() throws {
        let examples = [["click"], ["click", "1", "2"], ["scroll", "down"], ["text", "--from"],
                        ["focus", "18729"], ["paste"], ["doc"], ["scroll", "7", "near"], ["click", "--bad"]]
        for args in examples {
            XCTAssertThrowsError(try HandRequest.parse(args).validate(), args.description) { error in
                XCTAssertEqual((error as? HandError)?.code, "invalid_request")
                XCTAssertTrue(error.localizedDescription.components(separatedBy: "\n").last?.hasPrefix("usage: glue " + args[0]) == true)
            }
        }
        for args in [["scroll", "down", "3000"], ["scroll", "3000", "down"]] {
            let request = try HandRequest.parse(args)
            XCTAssertEqual(request.args, ["3000", "down"])
            try request.validate()
        }
    }

    func testBatchDecodesQuotedUnicodeAndControls() throws {
        let source = #"type "\uD55C\uD83D\uDE00\n\t\"\\u0041"; type '\u0041'"#
        let steps = try HandStep.parse([source])
        XCTAssertEqual(try steps[0].request().args, ["한😀\n\t\"\\u0041"])
        XCTAssertEqual(try steps[1].request().args, ["A"])
        XCTAssertThrowsError(try HandStep.parse([#"type "\uD800""#]))
        XCTAssertEqual(try HandRequest.parse(["type", #"\u0041"#]).args, [#"\u0041"#])
    }

    func testBatchQuotingAndArguments() throws {
        let request = try HandRequest.parse(["do", "click 12; type \"hello; world\" --enter", "key return"])
        XCTAssertEqual(request.command, "do")
        let steps = try HandStep.parse(request.args)
        XCTAssertEqual(steps.map(\.source), ["click 12", "type \"hello; world\" --enter", "key return"])
        XCTAssertEqual(try steps[1].request().args, ["hello; world"])
        XCTAssertEqual(try steps[1].request().flags, ["enter": true])
        XCTAssertEqual(try HandStep.parse([#"type 'a;b'; type "a\"b\\c\q"; type ''; type a\ b"#]).map(\.words),
                       [["type", "a;b"], ["type", "a\"b\\c\\q"], ["type", ""], ["type", "a b"]])
    }

    func testBatchRejectsNonActionsAndMalformedSteps() throws {
        for command in ["state", "find Library", "screenshot", "actions 1", "do 'click 1'"] {
            let step = try XCTUnwrap(HandStep.parse([command]).first)
            XCTAssertThrowsError(try step.request()) { XCTAssertEqual($0.localizedDescription, "do only takes actions") }
        }
        for source in ["type 'unfinished", "type trailing\\", " ; ; "] {
            XCTAssertThrowsError(try HandStep.parse([source]))
        }
        XCTAssertThrowsError(try HandRequest.parse(["do", "click 1", "--right"]))
        XCTAssertThrowsError(try HandStep.parse(["click 1 --window elsewhere"])[0].request())
        XCTAssertThrowsError(try HandStep.parse(["set 1"])[0].request())
    }

    private func entry(_ pid: pid_t, _ text: String, parent: AXUIElement? = nil, role: String = "AXButton") -> HandState.Entry {
        HandState.Entry(element: AXUIElementCreateApplication(pid), text: text, role: role, parent: parent)
    }

    func testStableNumbersAndDiffsIgnoreOrder() {
        let registry = HandRegistry()
        var first = [entry(101, "button A"), entry(102, "button B")]
        registry.assign(&first)
        var second = [entry(103, "button C"), entry(102, "    button B"), entry(101, "button A")]
        registry.assign(&second)
        XCTAssertEqual(second.map(\.number), [2, 1, 0])
        let diff = HandState(entries: second).output(since: HandState(entries: first), full: false)
        XCTAssertEqual(diff, "+ [2] button C\nchanged · 1 lines (--full for everything)")
        var third = [entry(101, "button A changed")]
        registry.assign(&third)
        let nextDiff = HandState(entries: third).output(since: HandState(entries: second), full: false)
        XCTAssertTrue(nextDiff.contains("~ [0] button A changed"))
        XCTAssertTrue(nextDiff.contains("-     [1] button B"))
        XCTAssertNotNil(registry.element(1)) // An older listing's object is still available for live AX validation.
        XCTAssertEqual(HandState(entries: second).output(since: nil, full: true).components(separatedBy: "\n").first, "[2] button C")
    }

    func testKeptElementMovedIntoANewContainerShowsThere() {
        let registry = HandRegistry()
        let list = AXUIElementCreateApplication(260), column = AXUIElementCreateApplication(263)
        var first = [entry(260, "scrollarea \"list\"", role: "AXScrollArea"), entry(261, "  textfield value=\"alpha.txt\"", parent: list, role: "AXTextField"),
                     entry(262, "button Back")]
        registry.assign(&first)
        var second = [entry(263, "scrollarea \"columns\"", role: "AXScrollArea"), entry(261, "  textfield value=\"alpha.txt\"", parent: column, role: "AXTextField"),
                      entry(262, "button Back")]
        registry.assign(&second)
        let diff = HandState(entries: second).output(since: HandState(entries: first), full: false)
        XCTAssertEqual(diff, "+ [\(second[0].number)] scrollarea \"columns\"\n~   [\(first[1].number)] textfield value=\"alpha.txt\"\n- [\(first[0].number)] scrollarea \"list\"\nchanged · 3 lines (--full for everything)")
    }

    func testMenuDropsHiddenAlternatesButKeepsScrolledItems() {
        let open = CGRect(x: 518, y: 252, width: 261, height: 24), with = CGRect(x: 518, y: 276, width: 261, height: 24)
        let below = CGRect(x: 518, y: 1100, width: 261, height: 24)
        XCTAssertEqual(Capture.keptMenuItems(frames: [open, with, with, below, nil], shown: [true, true, false, false, false]),
                       [true, true, false, true, true])
    }

    func testLongListKeepsShownRowsAndCountsTheRest() {
        // Table children: column, header, rows 0–5 with rows 2–3 on screen.
        let kept = Capture.keptRows(isRow: [false, false, true, true, true, true, true, true],
                                    shown: [false, false, false, false, true, true, false, false])
        XCTAssertEqual(kept?.kept, [true, true, false, false, true, true, false, false])
        XCTAssertEqual(kept?.before, 2)
        XCTAssertEqual(kept?.after, 2)
        XCTAssertNil(Capture.keptRows(isRow: [true, true], shown: [false, false]))
    }

    func testSortRetryOnlyWhereHeadersStateADirection() {
        XCTAssertEqual(Hands.statedSortDirections(["AXUnknownSortDirection", "AXDescendingSortDirection", nil]),
                       ["AXUnknownSortDirection", "AXDescendingSortDirection", "AXUnknownSortDirection"])
        XCTAssertNil(Hands.statedSortDirections(["AXUnknownSortDirection", nil]))
    }

    func testButtonShowsAShortStateValueButNotItsName() {
        XCTAssertTrue(HandState.buttonValueShown("Passed", label: "Annotation Line 4: Line: 4"))
        XCTAssertFalse(HandState.buttonValueShown("Heading 1", label: "Heading 1"))
        XCTAssertFalse(HandState.buttonValueShown("", label: "Save"))
        XCTAssertFalse(HandState.buttonValueShown(String(repeating: "x", count: 41), label: "Save"))
    }

    func testFloatingMenuCountsOnlyWhenItTouchesTheWindow() {
        let window = CGRect(x: 100, y: 100, width: 920, height: 432)
        // Finder's search suggestions hang from the toolbar field, inside the window's top right.
        XCTAssertTrue(HandState.touches(CGRect(x: 772, y: 145, width: 240, height: 118), window))
        XCTAssertTrue(HandState.touches(CGRect(x: 1024, y: 120, width: 200, height: 80), window))
        XCTAssertFalse(HandState.touches(CGRect(x: 1400, y: 600, width: 200, height: 80), window))
    }

    func testAddedValueNamesTheUnchangedLabelBeforeIt() {
        let registry = HandRegistry()
        let parent = AXUIElementCreateApplication(250)
        var first = [entry(251, "text \"Used:\"", parent: parent, role: "AXStaticText"),
                     entry(252, "text \"12.27 GB\"", parent: parent, role: "AXStaticText"),
                     entry(253, "text \"Free\"", parent: parent, role: "AXStaticText")]
        first[0].label = "Used:"; first[1].label = "12.27 GB"; first[2].label = "Free"
        registry.assign(&first)
        var second = [first[0], entry(254, "text \"421 GB\"", parent: parent, role: "AXStaticText"),
                      entry(255, "button \"Eject\"", parent: parent), first[2]]
        second[1].label = "421 GB"; second[2].label = "Eject"
        registry.assign(&second)
        let diff = HandState(entries: second).output(since: HandState(entries: first), full: false).components(separatedBy: "\n")
        XCTAssertEqual(diff[0], "+ [\(second[1].number)] text \"421 GB\" (after [\(first[0].number)] \"Used:\")")
        XCTAssertEqual(diff[1], "+ [\(second[2].number)] button \"Eject\"") // the line before it is listed already
        var third = [first[0], entry(256, "menu", parent: parent, role: "AXMenu"), first[2]]
        registry.assign(&third)
        let menu = HandState(entries: third).output(since: HandState(entries: first), full: false).components(separatedBy: "\n")
        XCTAssertEqual(menu[0], "+ [\(third[1].number)] menu")
    }

    func testRebuiltElementsPairAcrossParentsButKeepRoles() {
        let registry = HandRegistry()
        let parent = AXUIElementCreateApplication(200)
        var first = [entry(201, "text title", parent: parent, role: "AXStaticText"), entry(202, "button same", parent: parent)]
        registry.assign(&first)
        var second = [entry(203, "  text title", parent: parent, role: "AXStaticText"), entry(202, "button same", parent: parent)]
        registry.assign(&second)
        XCTAssertEqual(second.map(\.number), first.map(\.number))
        XCTAssertTrue(CFEqual(registry.element(first[0].number), second[0].element))
        XCTAssertEqual(HandState(entries: second).output(since: HandState(entries: first), full: false), "unchanged · 2 accessibility elements; visual content may have changed")
        var third = [entry(204, "text title", parent: AXUIElementCreateApplication(205), role: "AXStaticText")]
        registry.assign(&third)
        XCTAssertEqual(third[0].number, first[0].number)
        var fourth = [entry(206, "text title", parent: AXUIElementCreateApplication(205), role: "AXButton")]
        registry.assign(&fourth)
        XCTAssertNotEqual(fourth[0].number, third[0].number)
    }

    func testRebuiltTwinMustStayInPlaceOrKeepItsSize() {
        // Finder smart folder: the toolbar search field collapses into a button while the rule row adds
        // an empty field elsewhere; the new field must not inherit the old field's number.
        let registry = HandRegistry()
        func field(_ pid: pid_t, _ frame: CGRect) -> HandState.Entry {
            var entry = entry(pid, "textfield value=\"\" focused", role: "AXTextField")
            entry.frame = frame
            return entry
        }
        var first = [field(701, CGRect(x: 1196, y: 186, width: 240, height: 36))]
        registry.assign(&first)
        var second = [field(702, CGRect(x: 899, y: 266, width: 252, height: 21))]
        registry.assign(&second)
        XCTAssertNotEqual(second[0].number, first[0].number)
        // Rebuilt in place, or moved by a scroll with the same size: same number.
        var third = [field(703, CGRect(x: 900, y: 268, width: 250, height: 21))]
        registry.assign(&third)
        XCTAssertEqual(third[0].number, second[0].number)
        var fourth = [field(704, CGRect(x: 900, y: 500, width: 250, height: 21))]
        registry.assign(&fourth)
        XCTAssertEqual(fourth[0].number, second[0].number)
    }

    func testTwinCannotStealAnIdentityStillInTheTree() {
        let registry = HandRegistry()
        var first = [entry(301, "text duplicate", role: "AXStaticText")]
        registry.assign(&first)
        var second = [entry(302, "text duplicate", role: "AXStaticText"), entry(301, "text duplicate", role: "AXStaticText")]
        registry.assign(&second)
        XCTAssertEqual(second.map(\.number), [1, 0])
    }

    func testRebuiltPagePairsTwiceInDocumentOrder() {
        let registry = HandRegistry()
        let parentA = AXUIElementCreateApplication(501), parentB = AXUIElementCreateApplication(502)
        var first = [entry(501, "group A", role: "AXGroup"), entry(503, "text same", parent: parentA, role: "AXStaticText"),
                     entry(502, "group B", role: "AXGroup"), entry(504, "text same", parent: parentB, role: "AXStaticText")]
        registry.assign(&first)
        XCTAssertEqual(first.map(\.number), [0, 1, 2, 3])
        let rebuiltA = AXUIElementCreateApplication(511), rebuiltB = AXUIElementCreateApplication(512)
        // Reserve B's parent-specific twin before A's child can claim it in the loose pass.
        var second = [entry(511, "group A changed", role: "AXGroup"), entry(513, "text same", parent: rebuiltA, role: "AXStaticText"),
                      entry(512, "group B", role: "AXGroup"), entry(514, "text same", parent: rebuiltB, role: "AXStaticText")]
        registry.assign(&second)
        XCTAssertEqual(second.map(\.number), [4, 1, 2, 3])
        XCTAssertEqual(second[1].parentNumber, 4)
        XCTAssertEqual(second[3].parentNumber, 2)
        // Both parents now change, so equal labels pair by document order in the second pass.
        var third = [entry(521, "group C", role: "AXGroup"), entry(523, "text same", parent: AXUIElementCreateApplication(521), role: "AXStaticText"),
                     entry(522, "group D", role: "AXGroup"), entry(524, "text same", parent: AXUIElementCreateApplication(522), role: "AXStaticText")]
        registry.assign(&third)
        XCTAssertEqual(third.map(\.number), [5, 1, 6, 3])
    }

    func testRebuiltListPairsEqualButtonsBesideTheSameText() {
        // Accessibility Inspector: expanding "Children" rebuilds the SwiftUI list. The only arrow before
        // (the Close Button row's) must not move to the new first row's arrow.
        let registry = HandRegistry()
        let list = AXUIElementCreateApplication(600)
        var first = [entry(600, "scrollarea", role: "AXScrollArea"),
                     entry(601, "  text \"Close Button\"", parent: list, role: "AXStaticText"),
                     entry(602, "  text \"(close button)\"", parent: list, role: "AXStaticText"),
                     entry(603, "  button \"arrow\"", parent: list)]
        registry.assign(&first)
        var second = [entry(600, "scrollarea", role: "AXScrollArea"),
                      entry(611, "  text \"(scroll area)\"", parent: list, role: "AXStaticText"),
                      entry(612, "  button \"arrow\"", parent: list),
                      entry(613, "  text \"(close button)\"", parent: list, role: "AXStaticText"),
                      entry(614, "  button \"arrow\"", parent: list),
                      entry(615, "  text \"Close Button\"", parent: list, role: "AXStaticText"),
                      entry(616, "  text \"(close button)\"", parent: list, role: "AXStaticText"),
                      entry(617, "  button \"arrow\"", parent: list)]
        registry.assign(&second)
        XCTAssertNotEqual(second[2].number, first[3].number)
        XCTAssertEqual(second[5].number, first[1].number)
        XCTAssertEqual(second[6].number, first[2].number)
        XCTAssertEqual(second[7].number, first[3].number)
        // The expanded rows push the Close Button row out of view: no new arrow takes its number.
        var third = [entry(600, "scrollarea", role: "AXScrollArea"),
                     entry(621, "  text \"(scroll area)\"", parent: list, role: "AXStaticText"),
                     entry(622, "  button \"arrow\"", parent: list),
                     entry(623, "  text \"(full screen)\"", parent: list, role: "AXStaticText"),
                     entry(624, "  button \"arrow\"", parent: list)]
        registry.assign(&third)
        XCTAssertFalse(third.contains { $0.number == first[3].number })
        XCTAssertEqual(third[1].number, second[1].number)
    }

    private let windowFrame = CGRect(x: 0, y: 0, width: 800, height: 600)
    private func node(_ pid: pid_t, _ depth: Int, _ role: String, _ label: String = "", frame: CGRect? = nil,
                      extra: [String: Any] = [:]) -> HandState.Node {
        let frame = frame ?? windowFrame
        var point = frame.origin, size = frame.size
        var values: [String: Any] = [kAXRoleAttribute: role, kAXTitleAttribute: label,
            kAXPositionAttribute: AXValueCreate(.cgPoint, &point)!, kAXSizeAttribute: AXValueCreate(.cgSize, &size)!]
        values.merge(extra) { _, new in new }
        return HandState.Node(element: AXUIElementCreateApplication(pid), attributes: HandAttributes(values: values), depth: depth)
    }

    func testOpenMenuBelowASmallWindowCountsAsShown() {
        // Pages' Find & Replace window is 81 points tall; its options menu runs 100 points below it.
        let window = CGRect(x: 700, y: 472, width: 520, height: 81)
        let menu = CGRect(x: 720, y: 537, width: 130, height: 117)
        let native = [node(990, 0, "AXWindow", frame: window), node(991, 1, "AXMenuButton", frame: window),
                      node(992, 2, "AXMenu", frame: menu)]
        XCTAssertEqual(HandState.shownArea(window, nodes: native).maxY, menu.maxY)
        // A web page's menu scrolled past the bottom is content, still out of view.
        let web = [node(993, 0, "AXWindow", frame: window), node(994, 1, "AXWebArea", frame: window),
                   node(995, 2, "AXMenu", frame: menu)]
        XCTAssertEqual(HandState.shownArea(window, nodes: web), window)
        // Only a sheet directly on the window grows the area.
        let sheet = [node(996, 0, "AXWindow", frame: window), node(997, 1, "AXSheet", frame: menu)]
        XCTAssertEqual(HandState.shownArea(window, nodes: sheet).maxY, menu.maxY)
    }

    func testMenuItemMarkReadsAsChecked() {
        XCTAssertEqual(HandState.menuMark("✓"), "checked")
        XCTAssertEqual(HandState.menuMark("•"), "checked")
        XCTAssertEqual(HandState.menuMark("-"), "mixed")
        XCTAssertNil(HandState.menuMark(""))
        XCTAssertNil(HandState.menuMark(nil))
        let menu = HandState(nodes: [node(998, 0, "AXWindow"), node(999, 1, "AXMenuItem", "Match Case", extra: [kAXMenuItemMarkCharAttribute: "✓"])],
                             window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertTrue(menu.entries.contains { $0.content == "menuitem \"Match Case\" checked" })
    }

    func testEmptyButtonAroundANamedToolIsLeftOut() {
        // Preview's markup bar: an unnamed button (193, 40 wide) around "Shapes" (193, 30 wide) and its arrow;
        // another around the Border Color well, which starts 5 points in. A lone unnamed button stays.
        let state = HandState(nodes: [node(1010, 0, "AXWindow"),
                                      node(1011, 1, "AXGroup", "Markup"),
                                      node(1012, 2, "AXButton", frame: CGRect(x: 193, y: 92, width: 40, height: 22)),
                                      node(1013, 2, "AXButton", frame: CGRect(x: 193, y: 93, width: 30, height: 21), extra: [kAXDescriptionAttribute: "Shapes"]),
                                      node(1014, 2, "AXButton", frame: CGRect(x: 446, y: 91, width: 46, height: 24)),
                                      node(1015, 2, "AXColorWell", frame: CGRect(x: 451, y: 92, width: 24, height: 24), extra: [kAXDescriptionAttribute: "Border Color"]),
                                      node(1016, 2, "AXButton", frame: CGRect(x: 600, y: 92, width: 30, height: 22))],
                              window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.role), ["AXWindow", "AXGroup", "AXButton", "AXColorWell", "AXButton"])
        XCTAssertEqual(state.entries.map(\.label), ["", "Markup", "Shapes", "Border Color", ""])
    }

    func testSwitchButtonShowsItsState() {
        // Pages' Track Changes switch: AXButton, subrole AXSwitch, value 1 while tracking is on.
        let state = HandState(nodes: [node(1000, 0, "AXWindow"),
                                      node(1001, 1, "AXButton", extra: [kAXDescriptionAttribute: "Tracking", kAXSubroleAttribute: "AXSwitch", kAXValueAttribute: NSNumber(value: 1)]),
                                      node(1002, 1, "AXButton", extra: [kAXDescriptionAttribute: "Paused", kAXSubroleAttribute: "AXSwitch", kAXValueAttribute: NSNumber(value: 0)]),
                                      node(1003, 1, "AXButton", "Accept", extra: [kAXValueAttribute: NSNumber(value: 1)])],
                              window: windowFrame, full: true, registry: HandRegistry())
        let lines = state.entries.map(\.content)
        XCTAssertTrue(lines.contains("checkbox \"Tracking\" checked"), "\(lines)")
        XCTAssertTrue(lines.contains("checkbox \"Paused\""), "\(lines)")
        XCTAssertTrue(lines.contains("button \"Accept\""), "\(lines)")
    }

    func testUntitledButtonIsNamedByItsTextValueBeforeItsHelp() {
        // Pages' paragraph style rows: no title, the style name in the value, a shared help line.
        let help = "Press to apply the selected style."
        let state = HandState(nodes: [node(980, 0, "AXWindow"),
                                      node(981, 1, "AXButton", extra: [kAXValueAttribute: "Heading 2", kAXHelpAttribute: help]),
                                      node(982, 1, "AXButton", extra: [kAXHelpAttribute: help]),
                                      node(983, 1, "AXButton", extra: [kAXValueAttribute: NSNumber(value: 1), kAXHelpAttribute: "Toggle"])],
                              window: windowFrame, full: true, registry: HandRegistry())
        let contents = state.entries.map(\.content)
        XCTAssertTrue(contents.contains("button \"Heading 2\""))
        XCTAssertTrue(contents.contains("button \"\(help)\""))
        XCTAssertTrue(contents.contains("button \"Toggle\""))
    }

    func testFocusClaimedByManyElementsIsNotPrinted() {
        // Emoji & Symbols: every character button reports AXFocused; one claim is still believed.
        let many = HandState(nodes: [node(960, 0, "AXWindow"), node(961, 1, "AXButton", "A", extra: [kAXFocusedAttribute: true]),
                                     node(962, 1, "AXButton", "B", extra: [kAXFocusedAttribute: true])],
                             window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertFalse(many.entries.contains { $0.content.hasSuffix("focused") })
        let one = HandState(nodes: [node(963, 0, "AXWindow"), node(964, 1, "AXTextField", "Search", extra: [kAXFocusedAttribute: true])],
                            window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertTrue(one.entries.contains { $0.content.hasSuffix("focused") })
    }

    func testPopoverOnATinyAnchorWindowIsShown() {
        let anchor = CGRect(x: 554, y: 467, width: 2, height: 14), popover = CGRect(x: 382, y: 481, width: 346, height: 470)
        let nodes = [node(965, 0, "AXWindow", frame: anchor), node(966, 1, "AXPopover", frame: popover)]
        XCTAssertEqual(HandState.shownArea(anchor, nodes: nodes), anchor.union(popover))
    }

    func testMenuSeparatorIsLeftOut() {
        let state = HandState(nodes: [node(970, 0, "AXWindow"), node(971, 1, "AXMenu", frame: CGRect(x: 10, y: 10, width: 200, height: 70)),
                                      node(972, 2, "AXMenuItem", "Cut", frame: CGRect(x: 10, y: 10, width: 200, height: 24)),
                                      node(973, 2, "AXMenuItem", frame: CGRect(x: 10, y: 34, width: 200, height: 11), extra: [kAXEnabledAttribute: false]),
                                      node(974, 2, "AXMenuItem", frame: CGRect(x: 10, y: 45, width: 200, height: 24), extra: [kAXEnabledAttribute: false])],
                              window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.content), ["window", "menu", "menuitem \"Cut\"", "menuitem disabled"])
    }

    func testContextMenuInsideAScrollAreaIsNotClippedByIt() {
        // TextEdit: window 474,338 656×422; the text view's context menu runs to y 1017.
        let window = CGRect(x: 474, y: 338, width: 656, height: 422)
        let scroll = CGRect(x: 474, y: 370, width: 656, height: 390)
        let menu = CGRect(x: 775, y: 734, width: 225, height: 283)
        let state = HandState(nodes: [node(1000, 0, "AXWindow", "doc", frame: window), node(1001, 1, "AXScrollArea", frame: scroll),
                                      node(1002, 2, "AXTextArea", frame: scroll), node(1003, 3, "AXMenu", frame: menu),
                                      node(1004, 4, "AXMenuItem", "Paste", frame: CGRect(x: 775, y: 900, width: 225, height: 22))],
                              window: window, full: true, registry: HandRegistry())
        XCTAssertTrue(state.entries.contains { $0.content == "menuitem \"Paste\"" })
        XCTAssertEqual(state.below, 0)
    }

    func testClosedSubmenuIsNotCountedAsScrolledOutOfView() {
        // TextEdit context menu: a closed submenu and its items report frame 0,1080 0×0 (measured).
        let window = CGRect(x: 474, y: 338, width: 656, height: 422)
        let menu = CGRect(x: 775, y: 734, width: 225, height: 283)
        let closed = CGRect(x: 0, y: 1080, width: 0, height: 0)
        let nodes = [node(1000, 0, "AXWindow", "doc", frame: window), node(1001, 1, "AXMenu", frame: menu),
                     node(1002, 2, "AXMenuItem", "Font", frame: CGRect(x: 775, y: 857, width: 225, height: 24)),
                     node(1003, 3, "AXMenu", frame: closed), node(1004, 4, "AXMenuItem", "Show Fonts", frame: closed),
                     node(1005, 2, "AXMenuItem", "Speech", frame: CGRect(x: 775, y: 929, width: 225, height: 24))]
        let state = HandState(nodes: nodes, window: window, full: true, registry: HandRegistry())
        XCTAssertTrue(state.entries.contains { $0.content == "menuitem \"Speech\"" })
        XCTAssertFalse(state.entries.contains { $0.content.contains("Show Fonts") })
        XCTAssertEqual(state.above + state.below, 0)
        let search = HandState(nodes: nodes, window: window, full: true, registry: HandRegistry(), offscreen: true)
        XCTAssertTrue(search.entries.contains { $0.content.contains("Show Fonts") })
    }

    func testZeroSizeScrollBarPartsAreNotCountedAsScrolledOutOfView() {
        // FileMerge: a legacy scroll bar's arrow buttons are 0×0 and the empty page part 11×0.
        let window = CGRect(x: 424, y: 51, width: 800, height: 732)
        let state = HandState(nodes: [node(1000, 0, "AXWindow", "diff", frame: window),
                                      node(1001, 1, "AXButton", "increment arrow button", frame: CGRect(x: 1209, y: 129, width: 0, height: 0)),
                                      node(1002, 1, "AXButton", "decrement page button", frame: CGRect(x: 1210, y: 132, width: 11, height: 0)),
                                      node(1003, 1, "AXButton", "increment page button", frame: CGRect(x: 1210, y: 468, width: 11, height: 266)),
                                      node(1004, 1, "AXButton", "Below", frame: CGRect(x: 500, y: 900, width: 80, height: 20))],
                              window: window, full: true, registry: HandRegistry())
        XCTAssertTrue(state.entries.contains { $0.content == "button \"increment page button\"" })
        XCTAssertEqual(state.above, 0)
        XCTAssertEqual(state.below, 1)
    }

    func testZeroSizeOnlyChildTakesItsWrapperFrame() {
        // Accessibility Inspector: the Device pop-up is 0×0 inside a list that wraps only it.
        let window = CGRect(x: 635, y: 96, width: 650, height: 901)
        let only = [AXUIElementCreateApplication(1002)]
        let state = HandState(nodes: [node(1000, 0, "AXWindow", "", frame: window),
                                      node(1001, 1, kAXListRole, "path", frame: CGRect(x: 642, y: 134, width: 159, height: 24),
                                           extra: [kAXChildrenAttribute: only]),
                                      node(1002, 2, kAXPopUpButtonRole, "Device", frame: CGRect(x: 643, y: 157, width: 0, height: 0))],
                              window: window, full: true, registry: HandRegistry())
        XCTAssertTrue(state.entries.contains { $0.content.hasPrefix("popup \"Device\"") })
        XCTAssertEqual(state.above + state.below, 0)
        // Its open menu's items each hold a closed 0×0 submenu as their only child; those stay hidden.
        let item = CGRect(x: 628, y: 142, width: 190, height: 22)
        let submenu = [AXUIElementCreateApplication(1005)]
        let open = HandState(nodes: [node(1000, 0, "AXWindow", "", frame: window),
                                     node(1003, 1, kAXMenuRole, "", frame: CGRect(x: 628, y: 134, width: 190, height: 56)),
                                     node(1004, 2, kAXMenuItemRole, "Alex’s Mac mini", frame: item, extra: [kAXChildrenAttribute: submenu]),
                                     node(1005, 3, kAXMenuRole, "", frame: CGRect(x: 0, y: 1080, width: 0, height: 0))],
                             window: window, full: true, registry: HandRegistry())
        XCTAssertEqual(open.entries.filter { $0.content == "menu" }.count, 1)
    }

    func testZeroSizeControlsInARowTakeTheirSliceOfTheWrapper() {
        // Accessibility Inspector after choosing a process: Device and Process are both 0×0 at their left
        // edges inside the path list. Each gets the list from its edge to the next one.
        let window = CGRect(x: 635, y: 96, width: 650, height: 901)
        let two = [AXUIElementCreateApplication(1002), AXUIElementCreateApplication(1003)]
        let state = HandState(nodes: [node(1000, 0, "AXWindow", "", frame: window),
                                      node(1001, 1, kAXListRole, "path", frame: CGRect(x: 642, y: 134, width: 221, height: 24),
                                           extra: [kAXChildrenAttribute: two]),
                                      node(1002, 2, kAXPopUpButtonRole, "Device", frame: CGRect(x: 643, y: 157, width: 0, height: 0)),
                                      node(1003, 2, kAXPopUpButtonRole, "Process", frame: CGRect(x: 784, y: 157, width: 0, height: 0))],
                              window: window, full: true, registry: HandRegistry())
        let device = state.entries.first { $0.content.hasPrefix("popup \"Device\"") }
        let process = state.entries.first { $0.content.hasPrefix("popup \"Process\"") }
        XCTAssertEqual(device?.frame, CGRect(x: 643, y: 134, width: 141, height: 24))
        XCTAssertEqual(process?.frame, CGRect(x: 784, y: 134, width: 79, height: 24))
        XCTAssertEqual(state.above + state.below, 0)
        // Zero-size arrows in a scroll bar stay collapsed even when every part is zero-size.
        let arrows = [AXUIElementCreateApplication(1005), AXUIElementCreateApplication(1006)]
        let bar = HandState(nodes: [node(1000, 0, "AXWindow", "", frame: window),
                                    node(1004, 1, kAXScrollBarRole, "", frame: CGRect(x: 1209, y: 129, width: 15, height: 600),
                                         extra: [kAXChildrenAttribute: arrows]),
                                    node(1005, 2, kAXButtonRole, "increment arrow button", frame: CGRect(x: 1209, y: 129, width: 0, height: 0)),
                                    node(1006, 2, kAXButtonRole, "decrement arrow button", frame: CGRect(x: 1210, y: 130, width: 0, height: 0))],
                            window: window, full: true, registry: HandRegistry())
        XCTAssertFalse(bar.entries.contains { $0.content.contains("arrow button") })
        XCTAssertEqual(bar.above + bar.below, 0)
    }

    func testSwiftUIToolbarWrapperAndUnknownRowLabel() {
        // Print Center: toolbar items are a button wrapping one same-named button, and the sidebar row's
        // label is an AXUnknown with only a description.
        let window = CGRect(x: 533, y: 330, width: 900, height: 450)
        let inner = [AXUIElementCreateApplication(702)]
        let state = HandState(nodes: [node(700, 0, "AXWindow", "Printer", frame: window),
                                      node(701, 1, kAXButtonRole, "", frame: CGRect(x: 744, y: 330, width: 47, height: 52),
                                           extra: [kAXDescriptionAttribute: "Hide Sidebar", kAXChildrenAttribute: inner]),
                                      node(702, 2, kAXButtonRole, "", frame: CGRect(x: 750, y: 344, width: 35, height: 24),
                                           extra: [kAXDescriptionAttribute: "Hide Sidebar"]),
                                      node(703, 1, kAXButtonRole, "", frame: CGRect(x: 1347, y: 330, width: 41, height: 52),
                                           extra: [kAXDescriptionAttribute: "Printer Info…", kAXChildrenAttribute: [AXUIElementCreateApplication(704)]]),
                                      node(704, 2, kAXImageRole, "", frame: CGRect(x: 1357, y: 342, width: 28, height: 28)),
                                      node(705, 1, "AXUnknown", "", frame: CGRect(x: 559, y: 391, width: 68, height: 14),
                                           extra: [kAXDescriptionAttribute: "All Jobs, 0 jobs pending"])],
                              window: window, full: true, registry: HandRegistry())
        let lines = state.entries.map(\.text)
        XCTAssertEqual(lines.filter { $0.contains("Hide Sidebar") }, ["  button \"Hide Sidebar\""])
        XCTAssertTrue(lines.contains("  button \"Printer Info…\""))
        XCTAssertTrue(lines.contains("  text \"All Jobs, 0 jobs pending\""))
    }

    func testLongFieldValuePrintsItsEndsAndStillDiffsInTheMiddle() {
        let report = "HEAD-LINE\n" + String(repeating: "x", count: 20_000) + "\nTAIL-LINE"
        let edited = "HEAD-LINE\n" + String(repeating: "x", count: 9_000) + "y" + String(repeating: "x", count: 10_999) + "\nTAIL-LINE"
        func state(_ value: String) -> HandState {
            HandState(nodes: [node(980, 0, "AXWindow", "Report"), node(981, 1, "AXTextArea", extra: [kAXValueAttribute: value])],
                      window: windowFrame, full: true, registry: HandRegistry())
        }
        let line = state(report).output(since: nil, full: true)
        XCTAssertTrue(line.contains("HEAD-LINE") && line.contains("TAIL-LINE"), line)
        XCTAssertTrue(line.contains("characters not shown; glue text with a word"), line)
        XCTAssertLessThan(line.count, 2_400)
        let registry = HandRegistry()
        let nodes = [node(982, 0, "AXWindow", "Report"), node(983, 1, "AXTextArea", extra: [kAXValueAttribute: report])]
        let before = HandState(nodes: nodes, window: windowFrame, full: true, registry: registry)
        let after = HandState(nodes: [nodes[0], node(983, 1, "AXTextArea", extra: [kAXValueAttribute: edited])],
                              window: windowFrame, full: true, registry: registry)
        XCTAssertTrue(after.output(since: before, full: false).hasPrefix("~ "))
        XCTAssertFalse(after.matches(before))
        XCTAssertEqual(state("short").output(since: nil, full: true).components(separatedBy: "\n")[1], "  [1] textarea value=\"short\"")
    }

    func testTextSearchSplitsATextAreaIntoLines() {
        XCTAssertEqual(Capture.searchLines("a\n\n  b  \r\nc"), ["a", "b", "c"])
        let long = String(repeating: "z", count: 9_000)
        XCTAssertTrue(Capture.readableValue(long).hasSuffix("1000 more characters; `glue text \"word\"` finds lines in all of it"))
        XCTAssertEqual(Capture.readableValue("short"), "short")
    }

    func testListingDropsEchoesAndNumbersOnlyListedAncestors() {
        let nodes = [node(600, 0, "AXWindow", "Test"), node(601, 1, "AXGroup"), node(602, 2, "AXLink", "Draft 13"),
                     node(603, 3, "AXGroup"), node(604, 4, "AXStaticText", "Draft"), node(605, 4, "AXStaticText", "13"),
                     node(606, 2, "AXButton", "Browse files"), node(607, 3, "AXStaticText", "Browse files"),
                     node(608, 2, "AXHeading", "Hello"), node(609, 3, "AXStaticText", "Hello"),
                     node(610, 2, "AXStaticText", "  "), node(611, 2, "AXStaticText", "Readable"),
                     node(612, 2, "AXLink", "Brand"), node(613, 3, "AXImage", extra: [kAXDescriptionAttribute: "Brand"])]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.number), Array(0..<6))
        XCTAssertEqual(state.entries.map(\.label), ["Test", "Draft 13", "Browse files", "Hello", "Readable", "Brand"])
        XCTAssertEqual(state.entries[1].line(), "  [1] link \"Draft 13\"")
        XCTAssertEqual(state.entries[4].line(), "  [4] text \"Readable\"")
        XCTAssertEqual(state.entries[5].parentNumber, 0)
    }

    func testImagesKeepTitleWhenDescriptionIsMissing() {
        let nodes = [node(640, 0, "AXWindow", "Media"),
                     node(641, 1, "AXImage", "Title only"),
                     node(642, 1, "AXImage", "Fallback", extra: [kAXDescriptionAttribute: "Preferred description"]),
                     node(643, 1, "AXImage", "  "),
                     node(644, 1, "AXImage", "Trimmed", extra: [kAXDescriptionAttribute: "  "])]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.filter { $0.role == "AXImage" }.map(\.label),
                       ["Title only", "Preferred description", "Trimmed"])
    }

    func testTextKeepsDescriptionWhenValueIsOnlyATag() {
        let nodes = [node(620, 0, "AXWindow", "Clock"),
                     node(621, 1, "AXStaticText", extra: [kAXDescriptionAttribute: "Lap 2, 1.85 seconds", kAXValueAttribute: "Fastest"]),
                     node(622, 1, "AXStaticText", extra: [kAXDescriptionAttribute: "Lap 3, 0 seconds", kAXValueAttribute: ""]),
                     node(623, 1, "AXStaticText", extra: [kAXDescriptionAttribute: "Total", kAXValueAttribute: "Total 4.73"]),
                     node(624, 1, "AXStaticText", extra: [kAXValueAttribute: "Plain"])]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.label), ["Clock", "Lap 2, 1.85 seconds · Fastest", "Lap 3, 0 seconds", "Total 4.73", "Plain"])
    }

    func testNamesStateWordsAndScrollClipping() {
        let scroll = CGRect(x: 0, y: 0, width: 100, height: 100)
        let nodes = [node(700, 0, "AXWindow"), node(701, 1, "AXScrollArea", frame: scroll),
                     node(702, 2, "AXComboBox", "Search", frame: scroll,
                          extra: [kAXValueAttribute: "", "AXPlaceholderValue": "Type here", kAXFocusedAttribute: true, "AXExpanded": false]),
                     node(703, 2, "AXStaticText", "Offscreen", frame: CGRect(x: 0, y: 101, width: 50, height: 10)),
                     node(704, 2, "AXScrollArea", frame: CGRect(x: 0, y: 50, width: 100, height: 100)),
                     node(705, 3, "AXStaticText", "Outside outer scroll", frame: CGRect(x: 0, y: 110, width: 50, height: 10)),
                     node(713, 1, "AXScrollArea", frame: CGRect(x: 900, y: 0, width: 100, height: 100)),
                     node(714, 2, "AXStaticText", "Inside invisible scroll", frame: scroll),
                     node(706, 1, "AXCheckBox", "Choice", extra: [kAXValueAttribute: 2]),
                     node(707, 1, "AXDisclosureTriangle", "More", extra: ["AXExpanded": true]),
                     node(708, 1, "AXLink", extra: ["AXURL": URL(string: "https://example.com/account")!]),
                     node(709, 1, "AXButton", extra: [kAXHelpAttribute: "Help name"]),
                     node(710, 1, "AXButton", extra: [kAXRoleDescriptionAttribute: "close button"]),
                     node(711, 1, "AXButton", extra: [kAXRoleDescriptionAttribute: "button", kAXChildrenAttribute: [AXUIElementCreateApplication(712)]]),
                     node(712, 2, "AXImage", extra: [kAXDescriptionAttribute: "Picture name"])]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        let output = state.output(since: nil, full: true)
        XCTAssertFalse(output.contains("Offscreen"))
        XCTAssertFalse(output.contains("Outside outer scroll"))
        XCTAssertFalse(output.contains("Inside invisible scroll"))
        XCTAssertTrue(output.contains("combobox \"Search\" value=\"\" placeholder=\"Type here\" focused collapsed"))
        XCTAssertTrue(output.contains("checkbox \"Choice\" mixed"))
        XCTAssertTrue(output.contains("disclosure \"More\" expanded"))
        XCTAssertTrue(state.entries.contains { $0.label == "→ example.com/account" })
        XCTAssertTrue(state.entries.contains { $0.label == "Help name" })
        XCTAssertTrue(state.entries.contains { $0.label == "close button" })
        XCTAssertEqual(state.entries.filter { $0.label == "Picture name" }.map(\.role), ["AXButton"])
        XCTAssertEqual(state.entries.map(\.number), Array(0..<state.entries.count))
    }

    func testFindParsingAncestorsAndFullWalk() throws {
        let request = try HandRequest.parse(["find", "Sign in", "--window", "Aside"])
        try request.validate()
        XCTAssertEqual(request.args, ["Sign in"])
        XCTAssertEqual(request.window, "Aside")
        XCTAssertThrowsError(try HandRequest.parse(["find", "x", "--full"]))
        XCTAssertThrowsError(try HandRequest.parse(["find"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["find", "a", "b"]).validate())
        let parsed = try HandStep.parse([#"find "Sign in""#])[0]
        XCTAssertEqual(parsed.words, ["find", "Sign in"])
        XCTAssertThrowsError(try parsed.request()) // Search is read-only, not a batch action.
        let nodes = [node(800, 0, "AXWindow", "Root"), node(801, 1, "AXGroup", "Fields")] +
            (0..<405).map { node(pid_t(802 + $0), 2, "AXTextField", "Field \($0)", extra: [kAXValueAttribute: $0 >= 403 ? "Sign IN" : "other"]) }
        let registry = HandRegistry()
        let capped = HandState(nodes: nodes, window: windowFrame, full: false, registry: registry)
        XCTAssertEqual(capped.omitted, 7)
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: registry)
        let result = try state.find("sign in")
        XCTAssertEqual(result.components(separatedBy: "\n").count, 5)
        XCTAssertTrue(result.hasPrefix("[0] window \"Root\"\n  [1] group \"Fields\""))
        XCTAssertTrue(result.contains("[405]"))
        XCTAssertTrue(result.hasSuffix("found · 2 of 407 elements"))
        XCTAssertThrowsError(try state.find("missing")) { XCTAssertEqual($0.localizedDescription, "nothing matches \"missing\" among 407 accessible elements read; hidden or inaccessible content may be missing") }
    }

    func testNavigationQuietHistorySkipsOnlyRedundantWait() {
        let action = Date(timeIntervalSinceReferenceDate: 100)
        let settle = action.addingTimeInterval(0.8)
        // No navigation: the previous 800 ms of silence already cover 120 ms.
        XCTAssertTrue(HandObserver.quiet(start: settle, lastChange: action, now: settle, cap: 1.5, observedSince: action))
        XCTAssertFalse(HandObserver.quiet(start: settle, lastChange: action, now: settle, cap: 1.5))
        // A change at the end of navigation detection must still get a full quiet period.
        let change = action.addingTimeInterval(0.79)
        XCTAssertFalse(HandObserver.quiet(start: settle, lastChange: change, now: settle, cap: 1.5, observedSince: action))
        XCTAssertTrue(HandObserver.quiet(start: settle, lastChange: change, now: action.addingTimeInterval(0.911), cap: 1.5, observedSince: action))
        // Even long detection cannot consume the new settling call's deadline.
        let longWait = action.addingTimeInterval(3)
        XCTAssertFalse(HandObserver.quiet(start: longWait, lastChange: longWait, now: longWait, cap: 0.4, observedSince: action))
        XCTAssertTrue(HandObserver.quiet(start: longWait, lastChange: longWait.addingTimeInterval(0.39), now: longWait.addingTimeInterval(0.401), cap: 0.4, observedSince: action))
    }

    func testNavigationLoadedResultStartsFreshQuietPeriod() {
        let action = Date(timeIntervalSinceReferenceDate: 100)
        for loadDuration in [0.01, 0.79] {
            let loaded = action.addingTimeInterval(loadDuration)
            let result = Hands.NavigationResult(note: "page loaded")
            XCTAssertNil(result.quietSince)
            XCTAssertFalse(HandObserver.quiet(start: loaded, lastChange: action, now: loaded, cap: 1.5, observedSince: result.quietSince))
            XCTAssertTrue(HandObserver.quiet(start: loaded, lastChange: action, now: loaded.addingTimeInterval(0.121), cap: 1.5, observedSince: result.quietSince))
        }
        XCTAssertNil(Hands.NavigationResult().quietSince)
    }

    func testQuietPeriodMinimumNotificationsAndDeadline() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        XCTAssertFalse(HandObserver.quiet(start: start, lastChange: .distantPast, now: start.addingTimeInterval(0.059), cap: 1.5))
        XCTAssertFalse(HandObserver.quiet(start: start, lastChange: start, now: start.addingTimeInterval(0.119), cap: 1.5))
        XCTAssertTrue(HandObserver.quiet(start: start, lastChange: start, now: start.addingTimeInterval(0.121), cap: 1.5))
        XCTAssertFalse(HandObserver.quiet(start: start, lastChange: start.addingTimeInterval(0.1), now: start.addingTimeInterval(0.2), cap: 1.5))
        XCTAssertTrue(HandObserver.quiet(start: start, lastChange: start.addingTimeInterval(1.49), now: start.addingTimeInterval(1.5), cap: 1.5))
        XCTAssertTrue(HandObserver.quiet(start: start, lastChange: start.addingTimeInterval(0.39), now: start.addingTimeInterval(0.4), cap: 0.4))
    }

    func testWalkRunsOffMainThreadOnItsSerialQueue() async throws {
        let key = DispatchSpecificKey<String>()
        HandWalk.queue.setSpecific(key: key, value: "hands.walk")
        defer { HandWalk.queue.setSpecific(key: key, value: nil) }
        let result = try await HandWalk.perform {
            (Thread.isMainThread, DispatchQueue.getSpecific(key: key))
        }
        XCTAssertFalse(result.0)
        XCTAssertEqual(result.1, "hands.walk")
    }

    func testLeafDescentRules() {
        for role in ["AXStaticText", "AXImage", "AXSlider", "AXCheckBox", "AXRadioButton", "AXTextField", "AXTextArea", "AXPopUpButton", "AXDisclosureTriangle"] {
            XCTAssertFalse(HandAttributes(values: [kAXRoleAttribute: role]).descends)
        }
        XCTAssertFalse(HandAttributes(values: [kAXRoleAttribute: "AXMenuBarItem"]).descends)
        XCTAssertTrue(HandAttributes(values: [kAXRoleAttribute: "AXMenuBarItem", "AXExpanded": true]).descends)
        XCTAssertTrue(HandAttributes(values: [kAXRoleAttribute: "AXComboBox"]).descends)
    }

    func testEditingOverlayWindows() {
        XCTAssertTrue(HandState.isEditingOverlay(subrole: "AXFormulaEditingWindow"))
        for subrole in ["AXStandardWindow", "AXDialog", "AXFloatingWindow", "AXUnknown", "", nil] as [String?] {
            XCTAssertFalse(HandState.isEditingOverlay(subrole: subrole), subrole ?? "nil")
        }
    }

    func testTextFieldKeepsOnlyControlChildren() {
        let field = HandAttributes(values: [kAXRoleAttribute: "AXTextField", kAXSubroleAttribute: "AXSearchField"])
        XCTAssertTrue(field.keepsChild(HandAttributes(values: [kAXRoleAttribute: "AXButton", kAXTitleAttribute: "1 of 3 matches"])))
        XCTAssertTrue(field.keepsChild(HandAttributes(values: [kAXRoleAttribute: "AXCheckBox", kAXTitleAttribute: "Show Only Included Tests"])))
        XCTAssertFalse(field.keepsChild(HandAttributes(values: [kAXRoleAttribute: "AXImage"])))
        XCTAssertTrue(field.keepsChild(HandAttributes(values: [kAXRoleAttribute: "AXStaticText", kAXValueAttribute: "3"])))
        let typed = HandAttributes(values: [kAXRoleAttribute: "AXTextField", kAXSubroleAttribute: "AXSearchField", kAXValueAttribute: "apple"])
        XCTAssertFalse(typed.keepsChild(HandAttributes(values: [kAXRoleAttribute: "AXStaticText", kAXValueAttribute: "apple"])))
        XCTAssertFalse(typed.keepsChild(HandAttributes(values: [kAXRoleAttribute: "AXStaticText", kAXValueAttribute: ""])))
        let plain = HandAttributes(values: [kAXRoleAttribute: "AXTextField", kAXValueAttribute: "apple"])
        XCTAssertFalse(plain.keepsChild(HandAttributes(values: [kAXRoleAttribute: "AXStaticText", kAXValueAttribute: "3"])))
        let area = HandAttributes(values: [kAXRoleAttribute: "AXTextArea"])
        XCTAssertFalse(area.keepsChild(HandAttributes(values: [kAXRoleAttribute: "AXButton"])))
    }

    func testCutShortFootersAndOmittedCount() {
        let entry = HandState.Entry(element: AXUIElementCreateApplication(401), text: "window", role: "AXWindow", parent: nil, number: 0)
        let state = HandState(entries: [entry], omitted: 231, cutShort: true)
        let expected = "… 231 more (use --full)\ncut short · 232 elements seen (the window is large)"
        XCTAssertTrue(state.output(since: nil, full: true).hasSuffix(expected))
        XCTAssertEqual(state.output(since: state, full: false), expected)
    }

    func testUTF16ChunksKeepGraphemesWhole() throws {
        for text in ["", String(repeating: "x", count: 41), String(repeating: "😀", count: 20), String(repeating: "👨‍👩‍👧‍👦", count: 5), "a\u{301}😀hello"] {
            let chunks = try Hands.unicodeChunks(text)
            XCTAssertTrue(chunks.allSatisfy { $0.count <= 20 })
            XCTAssertEqual(chunks.flatMap { $0 }, Array(text.utf16))
            for chunk in chunks { XCTAssertFalse(String(decoding: chunk, as: UTF16.self).contains("�")) }
            let graphemes = chunks.flatMap { Array(String(decoding: $0, as: UTF16.self)) }
            XCTAssertEqual(graphemes, Array(text))
        }
        XCTAssertThrowsError(try Hands.unicodeChunks("a" + String(repeating: "\u{301}", count: 20)))
    }

    func testRunnerToolFlags() {
        let selection = Selection(model: ModelChoice(provider: .claude, model: "claude-opus-5-5"), effort: nil)
        for hands in [true, false] {
            let args = Runner.arguments(selection: selection, session: nil, hands: hands)
            XCTAssertTrue(args.contains("--strict-mcp-config"))
            XCTAssertEqual(args[args.firstIndex(of: "--tools")! + 1], hands ? "Bash,Read" : "Read")
            XCTAssertEqual(args.contains("Bash(glue:*)"), hands)
            XCTAssertFalse(args.contains("--setting-sources"))
            XCTAssertFalse(args.contains("--mcp-config"))
        }
        let codex = Selection(model: ModelChoice(provider: .codex, model: "gpt-6.1-sol"), effort: nil)
        let args = Runner.arguments(selection: codex, session: nil, hands: true)
        XCTAssertTrue(args.contains("notify=[]"))
        XCTAssertTrue(args.contains("sandbox_workspace_write.network_access=true"))
        XCTAssertFalse(args.contains("mcp_servers={}")) // Requires a successful token and live transport measurement.
    }

    func testIncompleteButtonListsRequestElementNumbers() {
        for suffix in ["out of view · 0 above, 13 below (lower bounds)",
                       "cut short · further elements unobserved", "… 2 omitted (use --full)"] {
            let context = WindowContext(app: "App", title: "Test", imagePath: nil,
                                        text: "[24] button 7\n" + suffix, note: nil, hands: true)
            for provider in [Provider.claude, .codex] {
                let prompt = context.prompt(question: "go", provider: provider, buttonLabels: true)
                XCTAssertTrue(prompt.contains("Use the listed element numbers"))
                XCTAssertFalse(prompt.contains("click @7"))
                XCTAssertFalse(prompt.contains("glue do clicks"))
            }
        }
    }

    func testExactButtonLabelsAreScopedToSupportedPanels() throws {
        var context = WindowContext(app: "App", title: "Test", imagePath: nil, text: "[24] button \"2\"", note: nil, hands: true)
        for provider in [Provider.claude, .codex] {
            let prompt = context.prompt(question: "go", provider: provider, buttonLabels: true)
            XCTAssertTrue(prompt.contains("click @7"))
            XCTAssertFalse(prompt.contains("act on those numbers directly"))
            XCTAssertFalse(context.prompt(question: "go", provider: provider).contains("click @7"))
        }
        context.hands = false
        XCTAssertFalse(context.prompt(question: "go", provider: .claude, buttonLabels: true).contains("click @7"))
        for label in ["@2", "@Next step", "@확인"] {
            let click = try HandRequest.parse(["click", label])
            XCTAssertThrowsError(try click.validate())
            XCTAssertNoThrow(try click.validate(buttonLabels: true))
        }
        for args in [["click","@"], ["click","@ "], ["click","@x\ny"], ["click","@OK","--pointer"]] {
            XCTAssertThrowsError(try HandRequest.parse(args).validate(buttonLabels: true))
        }
        let steps = try HandStep.parse([#"click "@A;B"; click @2"#])
        XCTAssertEqual(try steps.map { try $0.request(buttonLabels: true).args }, [["@A;B"], ["@2"]])
        XCTAssertThrowsError(try HandStep.plan(["click 12; click @7"], foreground: false))
    }

    func testLineCommandRequiresTheExactMenu() {
        let titles = ["Go to Line…", "Line Number", "Line Number…"]
        XCTAssertEqual(Hands.exactTitleIndex(in: titles, matching: "Line Number…"), 2)
        XCTAssertNil(Hands.exactTitleIndex(in: Array(titles.prefix(2)), matching: "Line Number…"))
        XCTAssertNil(Hands.exactTitleIndex(in: titles + ["Line Number…"], matching: "Line Number…"))
        var context = WindowContext(app: "Editor", title: "File", imagePath: nil,
                                    text: "[3] textarea", note: nil, hands: true)
        for provider in [Provider.claude, .codex] {
            let prompt = context.prompt(question: "jump", provider: provider, nativeActions: true)
            XCTAssertTrue(prompt.contains("glue menu"))
            XCTAssertFalse(prompt.contains("go-line"))
            XCTAssertTrue(context.prompt(question: "jump", provider: provider, nativeActions: true,
                                         lineMenu: true).contains("go-line 42"))
        }
        context.hands = false
        XCTAssertFalse(context.prompt(question: "jump", provider: .codex, nativeActions: true,
                                      lineMenu: true).contains("go-line"))
    }

    func testTabDialogGuidanceOnlyForRustHands() throws {
        var context = WindowContext(app: "Editor", title: "Book", imagePath: nil, text: "[2] tab", note: nil, hands: true)
        let sample = #"rename-tab "Old" "New" "Sheet > Rename Sheet…""#
        let prompt = context.prompt(question: "edit", provider: .codex, nativeActions: true)
        XCTAssertTrue(prompt.contains(sample))
        XCTAssertFalse(prompt.contains("go-line"))
        XCTAssertTrue(context.prompt(question: "jump", provider: .codex, nativeActions: true,
                                     lineMenu: true).contains("go-line 42"))
        XCTAssertTrue(prompt.contains("agreement or permission prompt"))
        XCTAssertFalse(context.prompt(question: "jump", provider: .codex).contains("go-line"))
        XCTAssertFalse(context.prompt(question: "edit", provider: .codex).contains("rename-tab"))
        context.hands = false
        XCTAssertFalse(context.prompt(question: "edit", provider: .codex, nativeActions: true).contains("rename-tab"))
        let request = try HandRequest.parse(["do", sample])
        try request.validate()
        let audit = HandAudit(request)
        XCTAssertFalse(audit.clean(sample).contains("Old"))
        XCTAssertFalse(audit.clean(sample).contains("New"))
    }

    func testQuestionPromptAndHandsOffSession() {
        var context = WindowContext(app: "TextEdit", title: "Test", imagePath: nil, text: "[7] textarea value=\"\"", note: nil, hands: true)
        let prompt = context.prompt(question: "type hello", provider: .codex)
        XCTAssertTrue(prompt.contains("Elements of the window, numbered for glue:\n[7]"))
        XCTAssertTrue(prompt.contains("act on those numbers directly"))
        XCTAssertTrue(prompt.contains("inside a glue panel"))
        XCTAssertTrue(prompt.contains("for external agents"))
        XCTAssertTrue(prompt.contains("without --as or --window"))
        XCTAssertTrue(prompt.contains("Never replay a partially completed batch"))
        XCTAssertTrue(prompt.contains("Act only when the user asked"))
        XCTAssertTrue(prompt.contains("select the unique suffix"))
        XCTAssertTrue(prompt.contains("select 12 \"old\"; type 12 \"new\""))
        var hidden = context
        hidden.text = ""
        let blind = hidden.prompt(question: "read", provider: .codex)
        XCTAssertTrue(blind.contains("run `glue state` to see it before you act"))
        XCTAssertFalse(blind.contains("act on those numbers directly"))
        XCTAssertTrue(prompt.contains("glue find \"Sign in\""))
        XCTAssertTrue(prompt.contains("glue do 'click 12; type \"x\"; key return'"))
        context.hands = false
        context.handsUnavailable = true
        let off = context.prompt(question: "read this", provider: .codex)
        XCTAssertFalse(off.contains("<hands>"))
        XCTAssertFalse(off.contains("inside a glue panel"))
        XCTAssertFalse(off.contains("select the unique suffix"))
        XCTAssertTrue(off.contains("The glue command is not available for this question"))
    }

    func testClampedSliversAreOutOfViewAndCountedButFoundBySearch() {
        // Chromium reports scrolled-away elements clamped to the viewport edge, one point thick.
        let viewport = CGRect(x: 0, y: 0, width: 800, height: 600)
        let nodes = [node(800, 0, "AXWindow", "Page"), node(801, 1, "AXScrollArea", frame: viewport),
                     node(802, 2, "AXLink", "Visible", frame: CGRect(x: 10, y: 10, width: 80, height: 20)),
                     node(803, 2, "AXLink", "Below", frame: CGRect(x: 10, y: 599, width: 80, height: 1)),
                     node(804, 2, "AXLink", "Above", frame: CGRect(x: 10, y: 0, width: 80, height: 1)),
                     node(805, 2, "AXPopUpButton", "", frame: CGRect(x: 10, y: 40, width: 80, height: 20),
                          extra: [kAXValueAttribute: "Option 2"]),
                     node(806, 2, "AXStaticText", "", frame: CGRect(x: 10, y: 70, width: 80, height: 20),
                          extra: [kAXValueAttribute: "\u{FFFC}"]),
                     node(807, 1, "AXTab", "Docs - Memory usage - 37.6 MB", frame: CGRect(x: 0, y: 0, width: 100, height: 20))]
        let state = HandState(nodes: nodes, window: viewport, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.label), ["Page", "", "Visible", "", "Docs"])
        XCTAssertEqual(state.above, 1)
        XCTAssertEqual(state.below, 1)
        XCTAssertTrue(state.entries[3].line().hasSuffix("popup value=\"Option 2\""))
        XCTAssertTrue(state.output(since: nil, full: true).contains("out of view · 1 above, 1 below"))
        let search = HandState(nodes: nodes, window: viewport, full: true, registry: HandRegistry(), offscreen: true)
        XCTAssertTrue(try search.find("Below").contains("link \"Below\" offscreen"))
    }

    func testObjectMarksInsideTextAreDroppedAndSearchable() {
        let nodes = [node(820, 0, "AXWindow", "Open Quickly"),
                     node(821, 1, "AXStaticText", "", extra: [kAXValueAttribute: "\u{FFFC} MyPackage \u{FFFC} Sources \u{FFFC} MyPackage"]),
                     node(822, 1, "AXStaticText", "", extra: [kAXValueAttribute: "Read more\u{FFFC}"])]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.label), ["Open Quickly", "MyPackage Sources MyPackage", "Read more"])
        XCTAssertTrue(try state.find("MyPackage Sources").contains("text \"MyPackage Sources MyPackage\""))
    }

    func testHugeOrFractionalValuesPrintWithoutTrapping() {
        let nodes = [node(900, 0, "AXWindow", "Page"),
                     node(901, 1, "AXProgressIndicator", extra: [kAXValueAttribute: NSNumber(value: 1e300)]),
                     node(902, 1, "AXIncrementor", extra: [kAXValueAttribute: NSNumber(value: 42.0)]),
                     node(903, 1, "AXSlider", extra: [kAXValueAttribute: NSNumber(value: 2.5)]),
                     node(904, 1, "AXColorWell", extra: [kAXValueAttribute: "rgb 0.75 0.75 0.75 1"])]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertTrue(state.entries[4].line().hasSuffix("colorwell value=\"rgb 0.75 0.75 0.75 1\""))
        XCTAssertEqual(HandState.shownNumber(5.960464477539062e-08), "0")
        XCTAssertEqual(HandState.shownNumber(0.9999990463256836), "1")
        XCTAssertEqual(HandState.shownNumber(2.9934), "2.9934")
        XCTAssertEqual(HandState.shownNumber(-0.25), "-0.25")
        XCTAssertEqual(HandState.shownNumber(43.20000076293945), "43.2")
        XCTAssertTrue(state.entries[1].line().hasPrefix("  [1] progress value="))
        XCTAssertTrue(state.entries[2].line().hasSuffix("stepper value=\"42\""))
        XCTAssertTrue(state.entries[3].line().hasSuffix("slider value=\"2.5\""))
    }

    func testForegroundChangeAfterALinkNamesItsAddressAndTheBackgroundWay() {
        let plain = Hands.foregroundChangedMessage(linkURL: nil)
        XCTAssertTrue(plain.hasPrefix("the foreground app changed during this background request"))
        XCTAssertFalse(plain.contains("--new-tab"))
        XCTAssertEqual(Hands.foregroundChangedMessage(linkURL: ""), plain)
        let link = Hands.foregroundChangedMessage(linkURL: "http://127.0.0.1:58204/tab")
        XCTAssertTrue(link.hasPrefix(plain))
        XCTAssertTrue(link.contains("http://127.0.0.1:58204/tab"))
        XCTAssertTrue(link.contains("--new-tab"))
    }

    func testForegroundChangeForAPageDialogSaysWhatIsWaitingAndHowToAnswer() {
        let plain = Hands.foregroundChangedMessage(linkURL: nil)
        XCTAssertEqual(Hands.foregroundChangedMessage(linkURL: nil, pageDialog: ""), plain)
        let summary = BrowserScript.dialogSummary(title: "127.0.0.1:58204 says", texts: ["Glue local alert"], buttons: ["OK"])
        let dialog = Hands.foregroundChangedMessage(linkURL: "http://127.0.0.1:58204/tab", pageDialog: summary)
        XCTAssertTrue(dialog.hasPrefix(plain))
        XCTAssertTrue(dialog.contains("\"127.0.0.1:58204 says\" saying \"Glue local alert\" with \"OK\""))
        XCTAssertTrue(dialog.contains("attach it from glue windows"))
        XCTAssertFalse(dialog.contains("--new-tab"), "a dialog, not the link, is what raised the browser")
    }

    func testNavigationGraceCoversActionsThatCanLoadAPage() {
        XCTAssertEqual(Hands.navigationGrace(command: "open", args: ["example.com"], flags: [:], link: false), 3)
        XCTAssertEqual(Hands.navigationGrace(command: "click", args: ["12"], flags: [:], link: true), 1.5)
        XCTAssertEqual(Hands.navigationGrace(command: "click", args: ["12"], flags: [:], link: false), 0.8)
        XCTAssertNil(Hands.navigationGrace(command: "click", args: ["12"], flags: ["right": true], link: true))
        XCTAssertEqual(Hands.navigationGrace(command: "type", args: ["q"], flags: ["enter": true], link: false), 1.5)
        XCTAssertNil(Hands.navigationGrace(command: "type", args: ["q"], flags: [:], link: false))
        XCTAssertEqual(Hands.navigationGrace(command: "key", args: ["Return"], flags: [:], link: false), 1.5)
        XCTAssertEqual(Hands.navigationGrace(command: "key", args: ["cmd+["], flags: [:], link: false), 1.5)
        XCTAssertNil(Hands.navigationGrace(command: "key", args: ["cmd+a"], flags: [:], link: false))
        XCTAssertNil(Hands.navigationGrace(command: "scroll", args: ["3", "down"], flags: [:], link: false))
        XCTAssertNil(Hands.navigationGrace(command: "hover", args: ["3"], flags: [:], link: false))
    }

    func testOnlyARunningAppThatCannotAnswerKeepsItsWindow() {
        XCTAssertTrue(TargetWindow.unresponsive(.cannotComplete, running: true))
        XCTAssertFalse(TargetWindow.unresponsive(.cannotComplete, running: false), "a quit app's window is gone")
        XCTAssertFalse(TargetWindow.unresponsive(.invalidUIElement, running: true), "a closed window is gone")
        XCTAssertFalse(TargetWindow.unresponsive(.success, running: true))
        XCTAssertTrue(Hands.unresponsiveMessage("Script Editor").hasPrefix("Script Editor is not responding"))
    }

    func testBusyNoteExplainsMissingWindows() {
        XCTAssertEqual(TargetWindow.busyNote([]), "")
        let one = TargetWindow.busyNote(["Script Editor"])
        XCTAssertTrue(one.hasPrefix("\"Script Editor\" has windows on screen but is not responding"), one)
        XCTAssertTrue(one.contains("its windows are not listed"))
        XCTAssertTrue(TargetWindow.busyNote(["A", "B"]).contains("have windows on screen but are"))
    }

    func testSetOnAFocusedAppKitFieldSuggestsFinishingTheEdit() {
        XCTAssertNotNil(Hands.unfinishedEditNote(role: "AXTextField", observed: true, focused: true, web: false))
        XCTAssertNil(Hands.unfinishedEditNote(role: "AXTextField", observed: true, focused: true, web: true))
        XCTAssertTrue(Hands.unfinishedEditNote(role: "AXTextField", observed: true, focused: false, web: false)?.contains("click the field") == true)
        XCTAssertNil(Hands.unfinishedEditNote(role: "AXTextField", observed: true, focused: false, web: true))
        XCTAssertNil(Hands.unfinishedEditNote(role: "AXTextField", observed: false, focused: true, web: false))
        XCTAssertNil(Hands.unfinishedEditNote(role: "AXTextArea", observed: true, focused: true, web: false))
        XCTAssertTrue(Hands.unfinishedEditNote(role: "AXComboBox", observed: true, focused: false, web: false)?.contains("click it") == true)
        XCTAssertTrue(Hands.unfinishedEditNote(role: "AXComboBox", observed: true, focused: true, web: false)?.contains("key return") == true)
        XCTAssertNil(Hands.unfinishedEditNote(role: "AXComboBox", observed: true, focused: false, web: true))
        XCTAssertNil(Hands.unfinishedEditNote(role: "AXComboBox", observed: false, focused: false, web: false))
        XCTAssertTrue(Hands.unfinishedEditNote(role: "AXSlider", observed: true, focused: false, web: false, id: "292")?.contains("press 292 AXIncrement") == true)
        XCTAssertNil(Hands.unfinishedEditNote(role: "AXSlider", observed: true, focused: false, web: true))
        XCTAssertNil(Hands.unfinishedEditNote(role: "AXSlider", observed: false, focused: false, web: false))
        XCTAssertEqual(Hands.plainRole("AXSlider"), "slider")
        XCTAssertEqual(Hands.plainRole("element"), "element")
        XCTAssertEqual(Hands.plainRole("AXPopUpButton"), "popup")
        XCTAssertEqual(Hands.plainRole("AXIncrementor"), "stepper")
    }


    func testPickOptionPrefersPickableAmongEqualTitles() {
        // Chrome lists a <select>'s options twice: in the page (no AXPick) and in its native menu.
        let options: [(title: String, pickable: Bool)] = [("apple", false), ("cherry", false), ("apple", true), ("Cherry", true)]
        XCTAssertEqual(Hands.pickOption(options, wanted: "cherry"), 3)
        XCTAssertEqual(Hands.pickOption(options, wanted: "APPLE"), 2)
        // An exact title still beats a pickable partial one.
        XCTAssertEqual(Hands.pickOption([("red", false), ("dark red", true)], wanted: "red"), 0)
        XCTAssertNil(Hands.pickOption([("dark red", false), ("light red", true)], wanted: "red"))
        XCTAssertNil(Hands.pickOption([("Camera Store", true), ("Department Store", true)], wanted: "Store"))
        XCTAssertNil(Hands.pickOption([("10", true), ("11", true)], wanted: "1"))
        XCTAssertNil(Hands.pickOption([("Only", true)], wanted: "  "))
        XCTAssertEqual(Hands.pickOption([("19", true), ("09", true)], wanted: "9"), 1)
        XCTAssertEqual(Hands.pickOption([("12-December", true)], wanted: "December"), 0)
        XCTAssertEqual(Hands.pickOption([("단어  하나", true)], wanted: "단어 하나"), 0)
        XCTAssertEqual(Hands.optionFailure(["Camera Store", "Department Store"], wanted: "Store").code, "ambiguous_option")
        XCTAssertEqual(Hands.optionFailure([], wanted: "text").code, "options_unavailable")
        XCTAssertEqual(Hands.optionFailure(["A"], wanted: "B").code, "option_not_found")
        XCTAssertEqual(Hands.pickOption([("one", false)], wanted: "one"), 0)
        XCTAssertNil(Hands.pickOption([("one", true)], wanted: "two"))
    }

    func testStepsTowardTheWantedValueAndStopsThere() {
        XCTAssertEqual(Hands.stepAction(current: 3, wanted: 7), "AXIncrement")
        XCTAssertEqual(Hands.stepAction(current: 7, wanted: 3), "AXDecrement")
        XCTAssertNil(Hands.stepAction(current: 7, wanted: 7))
        XCTAssertEqual(Hands.number("2.5"), 2.5)
        XCTAssertEqual(Hands.number(NSNumber(value: 4)), 4)
        XCTAssertNil(Hands.number("abc"))
    }

    func testRewritesOnlyWhileEachWriteMovesCloser() {
        // GarageBand tempo: one unit per write toward the requested value.
        XCTAssertTrue(Hands.approaches(from: 110, to: 109, wanted: 95))
        XCTAssertTrue(Hands.approaches(from: 96, to: 95, wanted: 95))
        XCTAssertTrue(Hands.approaches(from: 3, to: 4, wanted: 7))
        XCTAssertFalse(Hands.approaches(from: 110, to: 110, wanted: 95)) // stuck
        XCTAssertFalse(Hands.approaches(from: 96, to: 90, wanted: 95))   // passed it
        XCTAssertFalse(Hands.approaches(from: 110, to: 111, wanted: 95)) // wrong way
        XCTAssertFalse(Hands.approaches(from: 95, to: 94, wanted: 95))   // already there
        // Keynote's opacity reads back a 32-bit float: 0.537 → 0.5370000004768372.
        XCTAssertTrue(Hands.approaches(from: 0.75, to: 0.5370000004768372, wanted: 0.537))
        XCTAssertNil(Hands.stepAction(current: 0.5370000004768372, wanted: 0.537))
    }

    func testDetachCanChooseAPanelWhoseWindowIsGone() {
        let live: (String) -> Bool = { $0.hasPrefix("live") }
        XCTAssertEqual(Attachments.candidates(["gone Fonts"], includingGone: false, live: live), [])
        XCTAssertEqual(Attachments.candidates(["gone Fonts"], includingGone: true, live: live), ["gone Fonts"])
        XCTAssertEqual(Attachments.candidates(["gone a", "live b"], includingGone: true, live: live), ["live b"])
        XCTAssertTrue(Attachments.sameTitle(" resize-test.png", "Resize-Test.png "))
        XCTAssertFalse(Attachments.sameTitle("Adjust Color - resize-test.png", "resize-test.png"))
        XCTAssertTrue(Attachments.titleContains("What’s New in Instruments", "what's new"))
        XCTAssertTrue(Attachments.sameTitle("“a” copy", "\"a\" copy"))
        XCTAssertFalse(Attachments.titleContains("What’s New in Instruments", "Choose"))
        XCTAssertEqual(Attachments.candidates(["gone a", "gone b"], includingGone: true, live: live).count, 2)
    }

    func testOnlyChangedIgnoresTheFieldAndFocusMoves() {
        let field = AXUIElementCreateApplication(501)
        func state(_ field: String, _ other: String, extra: Bool = false) -> HandState {
            var entries = [HandState.Entry(element: AXUIElementCreateApplication(501), text: field, role: "AXTextField", parent: nil, number: 1),
                           HandState.Entry(element: AXUIElementCreateApplication(502), text: other, role: "AXTextField", parent: nil, number: 2)]
            if extra { entries.append(HandState.Entry(element: AXUIElementCreateApplication(503), text: "text \"4 styles\"", role: "AXStaticText", parent: nil, number: 3)) }
            return HandState(entries: entries)
        }
        let before = state("textfield value=\"4.5 in\"", "textfield value=\"0°\" focused")
        XCTAssertTrue(state("textfield value=\"5 in\" focused", "textfield value=\"0°\"").onlyChanged(field, since: before))
        XCTAssertFalse(state("textfield value=\"5 in\" focused", "textfield value=\"0°\"", extra: true).onlyChanged(field, since: before))
        XCTAssertFalse(state("textfield value=\"5 in\"", "textfield value=\"1°\"").onlyChanged(field, since: before))
    }

    func testScrollPageIsTheContainerOrTheWindowContent() {
        let window = CGRect(x: 0, y: 0, width: 1000, height: 640)
        XCTAssertEqual(Hands.scrollPageHeight(container: CGRect(x: 0, y: 100, width: 300, height: 400), window: window, element: 20, content: 612), 400)
        XCTAssertEqual(Hands.scrollPageHeight(container: CGRect(x: 0, y: 630, width: 300, height: 400), window: window, element: 20, content: 612), 20)
        XCTAssertEqual(Hands.scrollPageHeight(container: nil, window: window, element: 20, content: 612), 612)
    }

    func testASpreadsheetCellSelectionTakesTyping() {
        XCTAssertTrue(Hands.typesIntoSelectedCell(cells: 1, rows: 0))
        XCTAssertFalse(Hands.typesIntoSelectedCell(cells: 4, rows: 1), "a Finder list row")
        XCTAssertFalse(Hands.typesIntoSelectedCell(cells: 0, rows: 0))
    }

    func testTypeNamesAFocusedElementThatIsNotAField() {
        XCTAssertEqual(Hands.typeDestinationNote(takesText: true, name: "[47] textarea"), "")
        let outline = Hands.typeDestinationNote(takesText: false, name: "outline \"Issue Navigator\"")
        XCTAssertTrue(outline.hasPrefix(" into outline \"Issue Navigator\", which is not a text field"))
    }

    func testTypeNamesTheSiblingThatChangedWhenFocusIsMisreported() {
        XCTAssertEqual(Hands.onlyChanged(before: ["0 hours", "15 minutes", "0 seconds"], after: ["0 hours", "5 minutes", "0 seconds"]), 1)
        XCTAssertNil(Hands.onlyChanged(before: ["a", "b"], after: ["a", "b"]))
        XCTAssertNil(Hands.onlyChanged(before: ["a", "b"], after: ["x", "y"]), "two changed: no single destination")
        XCTAssertNil(Hands.onlyChanged(before: ["a"], after: ["a", "b"]), "the children changed")
        XCTAssertNil(Hands.onlyChanged(before: [], after: []))
        let note = Hands.focusMismatchNote(name: "[14] \"slider\"", value: "5 minutes")
        XCTAssertTrue(note.hasPrefix("; it went to [14]"), note)
        XCTAssertFalse(note.contains("click the field"), note)
    }

    func testDialogMenuShortcutRequiresAnUncoveredWindow() {
        XCTAssertTrue(Hands.menuOpensDialog("Print…"))
        XCTAssertTrue(Hands.menuOpensDialog("Export... "))
        XCTAssertFalse(Hands.menuOpensDialog("Undo Typing"))
        XCTAssertFalse(Hands.menuOpensDialog("Find … in Selection"))
        let target = CGRect(x: 438, y: 30, width: 1051, height: 1050)
        let person = CGRect(x: 213, y: 77, width: 656, height: 422)
        XCTAssertTrue(Hands.frontWindowCovers(1, frontPid: 8, order: [(2, 8, person), (1, 9, target)]))
        XCTAssertFalse(Hands.frontWindowCovers(1, frontPid: 8, order: [(1, 9, target), (2, 8, person)]))
        XCTAssertFalse(Hands.frontWindowCovers(1, frontPid: 8, order: [(2, 8, person.offsetBy(dx: 2000, dy: 0)), (1, 9, target)]))
    }

    func testRaisedNoteNamesOtherAppsWindowsNowCovered() {
        let te = CGRect(x: 213, y: 77, width: 656, height: 422), numbers = CGRect(x: 700, y: 30, width: 990, height: 1050)
        let editor = CGRect(x: 897, y: 203, width: 310, height: 106), far = CGRect(x: 2000, y: 0, width: 100, height: 100)
        // Chrome (1) front, TextEdit (2) over Numbers (3); "=" opens Numbers' editor (4) and lifts the document.
        let before: [(number: Int, pid: pid_t, bounds: CGRect)] = [(1, 7, far), (2, 8, te), (3, 9, numbers)]
        let after: [(number: Int, pid: pid_t, bounds: CGRect)] = [(1, 7, far), (4, 9, editor), (3, 9, numbers), (2, 8, te)]
        let covered = Hands.raisedOver(before: before, after: after, raised: 9, ignoring: 5)
        XCTAssertEqual(covered.map(\.pid), [8])
        XCTAssertTrue(Hands.raisedOver(before: before, after: before, raised: 9, ignoring: 5).isEmpty, "nothing moved")
        let apart: [(number: Int, pid: pid_t, bounds: CGRect)] = [(1, 7, far), (2, 8, te), (3, 9, far.offsetBy(dx: 0, dy: 300))]
        XCTAssertTrue(Hands.raisedOver(before: apart, after: [apart[0], apart[2], apart[1]], raised: 9, ignoring: 5).isEmpty,
                      "a raise over a window it does not overlap covers nothing")
        XCTAssertTrue(Hands.raisedOver(before: [(2, 5, te), (3, 9, numbers)], after: [(3, 9, numbers), (2, 5, te)], raised: 9, ignoring: 5).isEmpty,
                      "glue's own panel does not count")
        XCTAssertTrue(Hands.raisedOver(before: [(3, 9, numbers)], after: [(3, 9, numbers), (2, 8, te)], raised: 9, ignoring: 5).isEmpty,
                      "a window that opened under the target was not covered by a raise")
        let note = Hands.raisedNote(app: "Numbers", covered: [("TextEdit", te)])
        XCTAssertTrue(note.contains("Numbers brought its window forward over TextEdit's window at 213,77 656×422"), note)
        XCTAssertFalse(note.contains("front app did not change"), "window order alone does not establish foreground preservation")
        XCTAssertEqual(Hands.raisedNote(app: "Numbers", covered: []), "")
    }

    func testNewSheetDoesNotReportAlreadyCoveredWindows() {
        // Recorded CG geometry: B stays above the document; C is genuinely raised over.
        let b = CGRect(x: 213, y: 77, width: 656, height: 422)
        let c = CGRect(x: 242, y: 106, width: 656, height: 422)
        let document = CGRect(x: 438, y: 30, width: 1051, height: 1050)
        let sheet = CGRect(x: 574, y: 222, width: 780, height: 666)
        let editor = CGRect(x: 360, y: 140, width: 1200, height: 800)
        let table = CGRect(x: 330, y: 30, width: 1260, height: 1050)
        let before: [(number: Int, pid: pid_t, bounds: CGRect)] = [
            (1, 8, b), (2, 8, c), (3, 9, document), (4, 7, editor), (5, 6, table)
        ]
        let after = [before[0], (6, pid_t(9), sheet), before[2], before[1], before[3], before[4]]
        XCTAssertEqual(Hands.raisedOver(before: before, after: after, raised: 9, ignoring: 10).map(\.number), [2])
        let restored = [before[0], before[1], (6, pid_t(9), sheet), before[2], before[3], before[4]]
        XCTAssertTrue(Hands.raisedOver(before: before, after: restored, raised: 9, ignoring: 10).isEmpty)
    }

    func testNewSheetReportsOnlyAddedCoverage() {
        let person = CGRect(x: 0, y: 0, width: 100, height: 100)
        let document = CGRect(x: 0, y: 0, width: 50, height: 100)
        let before: [(number: Int, pid: pid_t, bounds: CGRect)] = [(1, 9, document), (2, 8, person)]
        func reported(_ sheet: CGRect) -> [Int] {
            Hands.raisedOver(before: before, after: [(3, 9, sheet)] + before, raised: 9, ignoring: 10).map(\.number)
        }
        XCTAssertEqual(reported(CGRect(x: 10, y: 10, width: 20, height: 20)), [])
        XCTAssertEqual(reported(document), [], "identical footprint adds nothing")
        XCTAssertEqual(reported(CGRect(x: 49, y: 10, width: 2, height: 20)), [2], "one new pixel column still counts")
        XCTAssertEqual(reported(CGRect(x: 120, y: 10, width: 20, height: 20)), [], "outside the other window")
        XCTAssertEqual(reported(CGRect(x: 100, y: 10, width: 20, height: 20)), [], "edge contact has zero area")
        let behind = [before[1], before[0]]
        XCTAssertEqual(Hands.raisedOver(before: behind, after: [(3, 9, document)] + behind, raised: 9, ignoring: 10).map(\.number), [2],
                       "a document behind the person supplies no prior coverage")
    }

    func testNewSheetSubtractsTheUnionWithoutFillingGaps() {
        let person = CGRect(x: 0, y: 0, width: 100, height: 100)
        func reported(secondX: CGFloat) -> [Int] {
            let before: [(number: Int, pid: pid_t, bounds: CGRect)] = [
                (1, 9, CGRect(x: 0, y: 0, width: 50, height: 100)),
                (2, 9, CGRect(x: secondX, y: 0, width: 50, height: 100)), (3, 8, person)
            ]
            return Hands.raisedOver(before: before, after: [(4, 9, person)] + before, raised: 9, ignoring: 10).map(\.number)
        }
        XCTAssertEqual(reported(secondX: 50), [], "two documents cover the whole new sheet")
        XCTAssertEqual(reported(secondX: 51), [3], "the one-pixel gap is newly covered")
        XCTAssertEqual(reported(secondX: 49), [3], "overlapping rectangles must not double-count area")
    }

    func testNewSheetDoesNotBorrowCoverageFromAnotherAppOrNewGeometry() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let before: [(number: Int, pid: pid_t, bounds: CGRect)] = [(1, 7, rect), (2, 8, rect)]
        XCTAssertEqual(Hands.raisedOver(before: before, after: [(3, 9, rect)] + before, raised: 9, ignoring: 10).map(\.number), [1, 2])
        let old: [(number: Int, pid: pid_t, bounds: CGRect)] = [(1, 9, rect), (2, 8, rect)]
        let moved: [(number: Int, pid: pid_t, bounds: CGRect)] = [
            (3, 9, rect.offsetBy(dx: 100, dy: 0)), (1, 9, rect.offsetBy(dx: 100, dy: 0)), (2, 8, rect.offsetBy(dx: 100, dy: 0))
        ]
        XCTAssertEqual(Hands.raisedOver(before: old, after: moved, raised: 9, ignoring: 10).map(\.number), [2],
                       "old coverage comes from before geometry, not the document's new bounds")
    }

    func testFrontAppWindowsCoveredByARaiseGoBackInTheirOldOrder() {
        let a = CGRect(x: 0, y: 0, width: 600, height: 400), b = CGRect(x: 100, y: 100, width: 600, height: 400)
        let numbers = CGRect(x: 300, y: 50, width: 900, height: 800)
        // TextEdit (8) front with two windows over Numbers (9); Numbers rises over both and over Chrome (7).
        let before: [(number: Int, pid: pid_t, bounds: CGRect)] = [(1, 8, a), (2, 8, b), (5, 7, numbers), (3, 9, numbers)]
        let after: [(number: Int, pid: pid_t, bounds: CGRect)] = [(3, 9, numbers), (1, 8, a), (2, 8, b), (5, 7, numbers)]
        let covered = Hands.raisedOver(before: before, after: after, raised: 9, ignoring: 4)
        XCTAssertEqual(covered.map(\.number), [1, 2, 5])
        XCTAssertEqual(Hands.frontRaiseOrder(covered: covered, before: before, front: 8), [2, 1], "back one first, front one last")
        let note = Hands.restoredNote(app: "Numbers", front: "TextEdit", restored: [a])
        XCTAssertTrue(note.contains("over TextEdit's window at 0,0 600×400, the front app's; glue raised it back on top"), note)
        XCTAssertEqual(Hands.restoredNote(app: "Numbers", front: "TextEdit", restored: []), "")
    }

    func testPersonWindowClickIgnoresOwnEventsAndCommandClick() {
        let monitor = Hands.PersonWindowClickMonitor()
        monitor.click(source: 100, own: 100, command: false, window: 2, at: 1)
        XCTAssertFalse(monitor.accepts(window: 2, at: 1.1), "glue's own click cannot authorize a focus change")
        monitor.click(source: 0, own: 100, command: false, window: 2, at: 2)
        monitor.click(source: 100, own: 100, command: false, window: 1, at: 2.01)
        XCTAssertTrue(monitor.accepts(window: 2, at: 2.1), "an own event must not erase the person's choice")
        monitor.click(source: 0, own: 100, command: true, window: 2, at: 3)
        XCTAssertFalse(monitor.accepts(window: 2, at: 3.1), "Command-click operates without choosing a key window")
        monitor.click(source: 77, own: 100, command: false, window: nil, at: 4)
        XCTAssertFalse(monitor.accepts(window: 2, at: 4.1), "missing window ownership is not intent")
    }

    func testPersonWindowClickStopsAcceptingAfterTapFailureOrFinish() {
        let failed = Hands.PersonWindowClickMonitor()
        failed.click(source: 0, own: 100, command: false, window: 2, at: 1)
        failed.failedTap()
        XCTAssertFalse(failed.accepts(window: 2, at: 1.1), "a disabled tap cannot authorize a pending focus change")
        failed.click(source: 0, own: 100, command: false, window: 2, at: 2)
        XCTAssertFalse(failed.accepts(window: 2, at: 2.1), "failure remains terminal for this request")
        let ended = Hands.PersonWindowClickMonitor()
        ended.click(source: 0, own: 100, command: false, window: 2, at: 1)
        ended.finish()
        XCTAssertFalse(ended.accepts(window: 2, at: 1.1), "request completion invalidates pending intent")
        ended.click(source: 0, own: 100, command: false, window: 2, at: 2)
        XCTAssertFalse(ended.accepts(window: 2, at: 2.1))
    }

    func testPersonWindowChoiceNeedsMatchingFreshFocusAndIsConsumed() {
        var intent = Hands.PersonWindowIntent()
        XCTAssertFalse(intent.accepts(window: 2, at: 1), "agent focus without a click is not person intent")
        intent.click(window: 2, at: 2)
        XCTAssertFalse(intent.accepts(window: 1, at: 2.01), "mouse-down can precede the app's focus change")
        XCTAssertTrue(intent.accepts(window: 2, at: 2.08))
        XCTAssertFalse(intent.accepts(window: 2, at: 2.09), "one click cannot excuse a later theft")
        intent.click(window: 1, at: 3)
        XCTAssertFalse(intent.accepts(window: 2, at: 3.08), "typing/clicking the old window must not exempt the target")
        intent.click(window: 2, at: 4)
        XCTAssertFalse(intent.accepts(window: 2, at: 4.51), "a stale click cannot excuse a later app action")
        intent.click(window: 2, at: 5)
        intent.click(window: nil, at: 5.01)
        XCTAssertFalse(intent.accepts(window: 2, at: 5.08), "a later unrelated click invalidates the earlier choice")
    }

    func testPersonKeyIsReturnedOnlyWhenTheActionTookIt() {
        let eq: (Int, Int) -> Bool = (==)
        // Person types in Chrome window 1, glue works in window 2; a target=_blank click makes 2 key.
        XCTAssertTrue(Hands.tookPersonKey(person: 1, now: 2, attached: 2, existing: [1, 2], appStillFront: true, same: eq))
        XCTAssertTrue(Hands.tookPersonKey(person: 1, now: 3, attached: 2, existing: [1, 2], appStillFront: true, same: eq), "a window the action opened")
        XCTAssertFalse(Hands.tookPersonKey(person: 1, now: 1, attached: 2, existing: [1, 2], appStillFront: true, same: eq), "nothing moved")
        XCTAssertFalse(Hands.tookPersonKey(person: 1, now: 3, attached: 2, existing: [1, 2, 3], appStillFront: true, same: eq),
                       "the person moved to another window of their own")
        XCTAssertFalse(Hands.tookPersonKey(person: 1, now: 2, attached: 2, existing: [1, 2], appStillFront: false, same: eq),
                       "the person left the app; nothing to give back")
        XCTAssertFalse(Hands.tookPersonKey(person: 1, now: nil, attached: 2, existing: [1, 2], appStillFront: true, same: eq))
        let returned = Hands.keyWindowNote(app: "Google Chrome", personTitle: "notes", returned: true)
        XCTAssertTrue(returned.contains("taking keys from the person's window \"notes\"; glue raised that window again"), returned)
        let stuck = Hands.keyWindowNote(app: "Google Chrome", personTitle: "", returned: false)
        XCTAssertTrue(stuck.contains("the person's Google Chrome window, and glue could not give it back"), stuck)
    }

    func testNewWindowNoteNamesWindowsWithoutAttaching() {
        XCTAssertEqual(Hands.newWindowNote(app: "Disk Utility", titles: []), "")
        let one = Hands.newWindowNote(app: "Disk Utility", titles: ["Data Info"])
        XCTAssertTrue(one.contains("Disk Utility opened a new window"))
        XCTAssertTrue(one.contains("Data Info"))
        XCTAssertTrue(one.contains("not attached"))
        let many = Hands.newWindowNote(app: "Keynote", titles: ["", "deck", ""])
        XCTAssertTrue(many.contains("3 new windows (\"deck\", 2 without a title)"), many)
        XCTAssertTrue(many.contains("None is attached"))
        XCTAssertFalse(many.contains("Untitled"), "glue windows lists these with an empty title")
        XCTAssertTrue(Hands.newWindowNote(app: "Keynote", titles: [""]).contains("(1 without a title)"))
        XCTAssertEqual(Hands.openedWindowTitles([(role: "AXScrollArea", title: nil), (role: "AXWindow", title: "alpha.txt Info"),
                                                 (role: "AXWindow", title: nil)]), ["alpha.txt Info", ""])
        XCTAssertEqual(Hands.unresponsiveMessage("Finder", acted: []), Hands.unresponsiveMessage("Finder"))
        XCTAssertEqual(Hands.unresponsiveMessage("Finder", acted: ["pressed ⌘I"]),
                       "ok · pressed ⌘I\n" + Hands.unresponsiveMessage("Finder"))
        XCTAssertFalse(Hands.mayOpenWindows("state"))
        XCTAssertTrue(Hands.mayOpenWindows("click"))
    }

    func testKeyTableNamesPunctuationShortcuts() {
        XCTAssertEqual(Hands.keys["="], kVK_ANSI_Equal)
        XCTAssertEqual(Hands.keys["equal"], kVK_ANSI_Equal)
        XCTAssertEqual(Hands.keys[","], kVK_ANSI_Comma)
        XCTAssertEqual(Hands.keys["["], kVK_ANSI_LeftBracket)
        XCTAssertEqual(Hands.keys["\\"], kVK_ANSI_Backslash)
        XCTAssertEqual(Hands.keys["-"], kVK_ANSI_Minus)
        XCTAssertNil(Hands.keys[""], "cmd++ must stay an error rather than send an empty key")
    }

    func testSecureValuesAreRedactedBeforeStateAndDiffFormatting() {
        let secret = "private\"" + String(repeating: "z", count: 200)
        let nodes = [node(980, 0, "AXWindow", "Page"),
                     node(981, 1, "AXTextField", "Password", extra: [kAXSubroleAttribute: "AXSecureTextField", kAXValueAttribute: secret]),
                     node(982, 1, "AXSecureTextField", "PIN", extra: [kAXValueAttribute: "1234"])]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        let output = state.output(since: nil, full: true)
        XCTAssertFalse(output.contains("private"))
        XCTAssertFalse(output.contains("1234"))
        XCTAssertTrue(output.contains("[secret: 208 chars]"))
        XCTAssertTrue(output.contains("[secret: 4 chars]"))
        XCTAssertFalse(state.entries.contains { $0.value == secret })
        XCTAssertTrue(state.entries.allSatisfy { $0.observedValue == nil })
    }

    func testMenuRetryRequiresKnownCollapsedMenuControl() {
        for role in ["AXPopUpButton", "AXComboBox"] {
            XCTAssertTrue(Hands.mayRetryMenu(role: role, expanded: false))
            XCTAssertFalse(Hands.mayRetryMenu(role: role, expanded: true))
            XCTAssertFalse(Hands.mayRetryMenu(role: role, expanded: nil))
        }
        for role in ["AXButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXSlider"] {
            XCTAssertFalse(Hands.mayRetryMenu(role: role, expanded: false))
        }
        XCTAssertFalse(Hands.mayRetryMenu(role: nil, expanded: false))
    }

    func testFailedSearchReportsObservationScopeAndTruncation() {
        let state = HandState(entries: [], cutShort: true)
        XCTAssertThrowsError(try state.find("Nationwide")) { error in
            XCTAssertTrue(error.localizedDescription.contains("accessible elements read"))
            XCTAssertTrue(error.localizedDescription.contains("traversal was cut short"))
            XCTAssertTrue(error.localizedDescription.contains("inaccessible content may be missing"))
        }
    }

    func testObservationUsesCapturedValuesAndPreservesMissingAttribute() {
        let nodes = [node(990, 0, "AXWindow", "Page"),
                     node(991, 1, "AXSlider", "Distance", extra: [kAXValueAttribute: 3]),
                     node(992, 1, "AXCheckBox", "Internal", extra: [kAXValueAttribute: 0]),
                     node(993, 1, "AXTextField", "Empty", extra: [kAXValueAttribute: ""]),
                     node(994, 1, "AXTextField", "Unreadable")]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map(\.observedValue), [nil, "3", "0", "", nil])
        let write = HandObservation(element: nodes[1].element, id: "1", role: "AXSlider", before: "3", requested: "4")
        XCTAssertTrue(write.result(in: state).hasSuffix("application unverified (accessibility value differs from request and may be stale; inspect the screenshot and application result before retrying)"))
        let click = HandObservation(element: nodes[2].element, id: "2", role: "AXCheckBox", before: "0", requested: nil)
        XCTAssertTrue(click.result(in: state).hasSuffix("after=unchecked · unchanged"))
    }

    func testWebDialogsAreNamedAndListedEvenWithAStaleClampedFrame() {
        let clamped = CGRect(x: windowFrame.minX, y: windowFrame.maxY - 1, width: 300, height: 1)
        let nodes = [node(950, 0, "AXWindow", "Page"),
                     node(951, 1, "AXGroup", "Infobar", extra: [kAXSubroleAttribute: "AXApplicationDialog"]),
                     node(952, 1, "AXWebArea", "Site"),
                     node(953, 2, "AXGroup", "Your Privacy Choices", frame: clamped, extra: [kAXSubroleAttribute: "AXApplicationDialog"]),
                     node(954, 3, "AXButton", "Accept", frame: clamped),
                     node(955, 2, "AXGroup", frame: clamped, extra: [kAXSubroleAttribute: "AXApplicationAlertDialog"]),
                     node(956, 3, "AXButton", "OK", frame: clamped),
                     node(957, 2, "AXButton", "Below", frame: clamped)]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.map { $0.line().trimmingCharacters(in: .whitespaces) },
                       ["[0] window \"Page\"", "[1] group \"Infobar\"", "[2] dialog \"Your Privacy Choices\"", "[3] button \"Accept\"",
                        "[4] dialog", "[5] button \"OK\""])
        XCTAssertEqual(state.below, 1)
    }

    func testACoveredWindowNeedsEveryPartHidden() {
        // The fixture: Chrome 520,400 500x420 under an opaque 800x650 window.
        let chrome = CGRect(x: 520, y: 400, width: 500, height: 420)
        XCTAssertTrue(TargetWindow.fullyCovered(chrome, by: [CGRect(x: 400, y: 300, width: 800, height: 650)]))
        // Two windows side by side cover it together.
        XCTAssertTrue(TargetWindow.fullyCovered(chrome, by: [CGRect(x: 500, y: 380, width: 300, height: 500),
                                                             CGRect(x: 790, y: 380, width: 300, height: 500)]))
        // A strip left over keeps Chrome drawing the page.
        XCTAssertFalse(TargetWindow.fullyCovered(chrome, by: [CGRect(x: 530, y: 300, width: 800, height: 650)]))
        XCTAssertFalse(TargetWindow.fullyCovered(chrome, by: [CGRect(x: 400, y: 300, width: 800, height: 515)]))
        XCTAssertFalse(TargetWindow.fullyCovered(chrome, by: []))
    }

    func testPointerEventsInsideASheetGoToTheSheetWindow() {
        // Xcode Edit Scheme: the sheet is an AXSheet child but window 119845 to the window server.
        let windows = [(number: 119845, bounds: CGRect(x: 486, y: 303, width: 949, height: 504)),
                       (number: 119840, bounds: CGRect(x: 260, y: 105, width: 1400, height: 900))]
        let sheet = CGRect(x: 486, y: 303, width: 949, height: 504)
        XCTAssertEqual(TargetWindow.sheetWindow(at: CGPoint(x: 590, y: 407), sheets: [sheet], windows: windows)?.number, 119845)
        XCTAssertNil(TargetWindow.sheetWindow(at: CGPoint(x: 300, y: 150), sheets: [sheet], windows: windows))
        XCTAssertNil(TargetWindow.sheetWindow(at: CGPoint(x: 590, y: 407), sheets: [sheet], windows: Array(windows.dropFirst())))
    }

    func testPointerEventsInsideAPopoverGoToThePopoverWindow() {
        // Keynote Add Slide: AXPopover under a toolbar button, window 120253 to the window server.
        let popover = CGRect(x: 136, y: 80, width: 400, height: 637)
        let chain: [(role: String?, frame: CGRect?, isTarget: Bool)] = [
            (kAXStaticTextRole, nil, false), (kAXButtonRole, nil, false), ("AXPopover", popover, false),
            (kAXButtonRole, nil, false), (kAXWindowRole, nil, true)]
        XCTAssertEqual(TargetWindow.popoverFrame(in: chain), popover)
        XCTAssertNil(TargetWindow.popoverFrame(in: chain.dropLast() + [(kAXWindowRole, nil, false)]))
        XCTAssertNil(TargetWindow.popoverFrame(in: [(kAXButtonRole, nil, false), (kAXWindowRole, nil, true)]))
        let windows = [(number: 120253, bounds: popover), (number: 119737, bounds: CGRect(x: 47, y: 30, width: 1873, height: 1050))]
        XCTAssertEqual(TargetWindow.sheetWindow(at: CGPoint(x: 330, y: 300), sheets: [popover], windows: windows)?.number, 120253)
    }

    func testWindowGoneReplyNamesWhatAlreadyRan() {
        let quit = Hands.goneMessage(acted: ["chose \"Image Capture > Quit Image Capture\""], appName: "Image Capture")
        XCTAssertTrue(quit.hasPrefix("ok · chose \"Image Capture > Quit Image Capture\"\nImage Capture quit"))
        XCTAssertEqual(Hands.goneMessage(acted: [], appName: nil), Hands.windowUnavailableMessage)
        XCTAssertTrue(Hands.goneMessage(acted: ["pressed ⌘W"], appName: nil).hasSuffix(Hands.windowUnavailableMessage))
    }

    func testFilePanelsAreRecognizedAsWindowsOrSheets() {
        // TextEdit: ⌘O opens a window "open-panel"; Export as PDF… a sheet "save-panel".
        let sheet = CGRect(x: 562, y: 429, width: 422, height: 182)
        XCTAssertTrue(TargetWindow.filePanel(at: CGPoint(x: 845, y: 579), window: "open-panel", sheets: []))
        XCTAssertTrue(TargetWindow.filePanel(at: CGPoint(x: 845, y: 579), window: "_NS:34", sheets: [("save-panel", sheet)]))
        XCTAssertFalse(TargetWindow.filePanel(at: CGPoint(x: 460, y: 330), window: "_NS:34", sheets: [("save-panel", sheet)]))
        XCTAssertFalse(TargetWindow.filePanel(at: CGPoint(x: 845, y: 579), window: nil, sheets: [(nil, sheet)]))
        XCTAssertTrue(Hands.filePanelPointerMessage.contains("nothing was sent"))
        // TextEdit's File > Open as its own window takes the same item actions as the sheet.
        XCTAssertTrue(Hands.isFilePanelWindow(identifier: "open-panel"))
        XCTAssertTrue(Hands.isFilePanelWindow(identifier: "save-panel"))
        XCTAssertFalse(Hands.isFilePanelWindow(identifier: "_NS:34"))
        XCTAssertTrue(Hands.openedDespiteError(ownWindow: true, windowGone: true, sheetGone: false))
        XCTAssertFalse(Hands.openedDespiteError(ownWindow: true, windowGone: false, sheetGone: true))
        XCTAssertTrue(Hands.openedDespiteError(ownWindow: false, windowGone: false, sheetGone: true))
        XCTAssertFalse(Hands.openedDespiteError(ownWindow: false, windowGone: false, sheetGone: false))
        XCTAssertFalse(Hands.isFilePanelWindow(identifier: nil))
    }

    func testMenuPathsAndTitles() throws {
        XCTAssertEqual(try Hands.menuPath("Moves > Take Back Move"), ["Moves", "Take Back Move"])
        XCTAssertEqual(try Hands.menuPath(" File>Export To > PDF… "), ["File", "Export To", "PDF…"])
        for bad in ["Save", "File >", "> Save", "File >> Save"] {
            XCTAssertThrowsError(try Hands.menuPath(bad), bad)
        }
        XCTAssertTrue(Hands.menuTitleMatches("Save As…", "save as"))
        XCTAssertTrue(Hands.menuTitleMatches("Edit Scheme...", "Edit Scheme…"))
        XCTAssertFalse(Hands.menuTitleMatches("Save As…", "Save"))
        XCTAssertTrue(Hands.menuTitleMatches("Last Saved — Today, 8:59\u{202F}AM", "Last Saved — Today, 8:59 AM"))
        XCTAssertTrue(Hands.menuTitleMatches("Compress “alpha.txt”", "Compress \"alpha.txt\""))
        XCTAssertTrue(Hands.menuTitleMatches("Undo Move of “a.txt”", "undo move of \"a.txt\""))
        XCTAssertTrue(Hands.menuTitleMatches("Alex’s Mac mini", "Alex's Mac mini"))
        XCTAssertTrue(Hands.menuTitleMatches("Undo Move", "Undo"))
        XCTAssertTrue(Hands.menuTitleMatches("Redo Add Row", "redo"))
        XCTAssertFalse(Hands.menuTitleMatches("Undo Move", "Undo Typing"))
        XCTAssertFalse(Hands.menuTitleMatches("Undock", "Undo"))
        XCTAssertTrue(Hands.refreshesOnOpen(" Undo "))
        XCTAssertTrue(Hands.refreshesOnOpen("Redo Insert"))
        XCTAssertFalse(Hands.refreshesOnOpen("Undock"))
        XCTAssertFalse(Hands.refreshesOnOpen("Save"))
        XCTAssertEqual(Hands.menuShortcut(char: "C", modifiers: 2).map { [$0.glyphs, $0.combo] }, ["⌥⌘C", "alt+cmd+c"])
        XCTAssertEqual(Hands.menuShortcut(char: "Z", modifiers: 1).map { [$0.glyphs, $0.combo] }, ["⇧⌘Z", "shift+cmd+z"])
        XCTAssertEqual(Hands.menuShortcut(char: "f", modifiers: 12).map { [$0.glyphs, $0.combo] }, ["⌃F", "ctrl+f"])
        XCTAssertEqual(Hands.menuShortcut(char: "\u{8}", modifiers: 2)?.combo, "alt+cmd+backspace")
        XCTAssertEqual(Hands.menuShortcut(char: "\r", modifiers: 4)?.combo, "ctrl+cmd+return")
        XCTAssertEqual(Hands.menuShortcut(char: "\u{f702}", modifiers: 2)?.combo, "alt+cmd+left")
        XCTAssertNil(Hands.menuShortcut(char: "\u{8}", modifiers: 8))
        XCTAssertEqual(Hands.menuShortcut(char: "+", modifiers: 0)?.combo, "shift+cmd+equal")
        XCTAssertEqual(Hands.menuShortcut(char: "+", modifiers: 1)?.combo, "shift+cmd+equal")
        XCTAssertEqual(Hands.menuShortcut(char: "-", modifiers: 0)?.combo, "cmd+-")
        XCTAssertEqual(Hands.menuShortcut(char: "]", modifiers: 0)?.combo, "cmd+]")
        XCTAssertNil(Hands.menuShortcut(char: "🐸", modifiers: 0))
        XCTAssertNil(Hands.menuShortcut(char: nil, modifiers: 0))
        XCTAssertNil(Hands.menuShortcut(char: "`", modifiers: 8))
        XCTAssertTrue(Hands.sameCombo("command+R", "cmd+r"))
        XCTAssertTrue(Hands.sameCombo("cmd+leftbracket", Hands.menuShortcut(char: "[", modifiers: 0)!.combo))
        XCTAssertTrue(Hands.sameCombo("cmd+option+i", "alt+cmd+i"))
        XCTAssertFalse(Hands.sameCombo("cmd+shift+r", "cmd+r"))
        XCTAssertFalse(Hands.sameCombo("cmd+r", "ctrl+r"))
        XCTAssertFalse(Hands.sameCombo("cmd+nosuchkey", "cmd+nosuchkey"))
        let step = try HandStep.parse(["menu \"Moves > Take Back Move\""])[0].request()
        XCTAssertEqual(step.args, ["Moves > Take Back Move"])
        XCTAssertThrowsError(try HandRequest.parse(["menu", "a > b", "c"]).validate())
        XCTAssertTrue(Hands.mayOpenWindows("menu"))
    }

    // System Settings' Night Shift schedule: two time pickers listed only as "stepper value=0.5",
    // and `set` on that stepper moved From by an hour while glue said nothing changed.
    func testDatePickersListTheirTimeAndTakeTimesAndDates() {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = la
        let us = Locale(identifier: "en_US")
        let tenPM = Date(timeIntervalSince1970: -62135596800 + 86400 + 5 * 3600 + 52 * 60 + 58)   // 0001-01-02 05:52:58 UTC
        XCTAssertEqual(calendar.component(.hour, from: tenPM), 22)
        let timeOnly = DateTimeValue.parts(components: 12, date: tenPM, calendar: calendar)
        XCTAssertEqual(timeOnly, .init(date: false, time: true, seconds: false))
        XCTAssertEqual(DateTimeValue.parts(components: nil, date: tenPM, calendar: calendar), timeOnly)
        XCTAssertEqual(DateTimeValue.parts(components: 0xe0, date: tenPM, calendar: calendar), .init(date: true, time: false, seconds: false))
        XCTAssertEqual(DateTimeValue.parts(components: 0xee, date: tenPM, calendar: calendar), .init(date: true, time: true, seconds: true))
        func show(_ date: Date?, _ parts: DateTimeValue.Parts = timeOnly) -> String? {
            date.map { DateTimeValue.shown($0, parts: parts, timeZone: la, locale: us) }
        }
        XCTAssertEqual(show(tenPM), "10:00 PM")
        for (text, expected) in [("22:30", "10:30 PM"), ("10:30 PM", "10:30 PM"), ("10:30pm", "10:30 PM"), ("7:05 a.m.", "7:05 AM"),
                                 ("12:00 AM", "12:00 AM"), ("0:15", "12:15 AM")] {
            let date = DateTimeValue.parse(text, replacing: tenPM, calendar: calendar)
            XCTAssertEqual(show(date), expected, text)
            XCTAssertEqual(date.map { calendar.component(.year, from: $0) }, 1, "a time keeps the picker's day: \(text)")
        }
        let both = DateTimeValue.Parts(date: true, time: true, seconds: false)
        XCTAssertEqual(show(DateTimeValue.parse("2026-10-01", replacing: tenPM, calendar: calendar), .init(date: true, time: false, seconds: false)), "10/1/2026")
        XCTAssertEqual(show(DateTimeValue.parse("2026-10-14", replacing: tenPM, calendar: calendar), both), "10/14/2026, 10:00 PM")
        XCTAssertEqual(show(DateTimeValue.parse("2026-10-14T09:05", replacing: tenPM, calendar: calendar), both), "10/14/2026, 9:05 AM")
        let dateOnly = DateTimeValue.Parts(date: true, time: false, seconds: false)
        let first = DateTimeValue.parse("2026-10-01 08:00", replacing: tenPM, calendar: calendar)!
        let last = DateTimeValue.parse("2026-10-31 23:59:59", replacing: tenPM, calendar: calendar)!
        func range(_ text: String) -> String? {
            DateTimeValue.outOfRange(DateTimeValue.parse(text, replacing: first, calendar: calendar)!, min: first, max: last,
                                     parts: dateOnly, timeZone: la, locale: us)
        }
        XCTAssertEqual(range("2026-11-15"), "11/15/2026 is after the latest date it allows (from 10/1/2026 to 10/31/2026)")
        XCTAssertEqual(range("2026-09-30"), "9/30/2026 is before the earliest date it allows (from 10/1/2026 to 10/31/2026)")
        XCTAssertNil(range("2026-10-01 07:00"), "a date-only picker takes its first day whatever the bound's time")
        XCTAssertNil(range("2026-10-31"))
        XCTAssertNil(DateTimeValue.outOfRange(last, min: nil, max: nil, parts: dateOnly))
        XCTAssertEqual(show(DateTimeValue.parse("10/5/2026", replacing: tenPM, calendar: calendar, locale: us), both), "10/5/2026, 10:00 PM")
        XCTAssertEqual(show(DateTimeValue.parse("10/ 5/2026", replacing: tenPM, calendar: calendar, locale: us), both), "10/5/2026, 10:00 PM")
        XCTAssertEqual(show(DateTimeValue.parse("10/5/2026, 9:05 AM", replacing: tenPM, calendar: calendar, locale: us), both), "10/5/2026, 9:05 AM")
        for bad in ["22.5", "25:00", "13:00 PM", "10:60", "2026-02-30", "tomorrow", ""] where !bad.isEmpty {
            XCTAssertNil(DateTimeValue.parse(bad, replacing: tenPM, calendar: calendar, locale: us), bad)
        }

        let nodes = [node(910, 0, "AXWindow", "Displays"),
                     node(911, 1, "AXDateTimeArea", extra: [kAXDescriptionAttribute: "From", kAXValueAttribute: Date(),
                                                            DateTimeValue.componentsAttribute: NSNumber(value: 12)]),
                     node(912, 2, "AXIncrementor", extra: [kAXValueAttribute: NSNumber(value: 0.5)]),
                     node(913, 3, "AXButton", extra: [kAXRoleDescriptionAttribute: "increment arrow button", kAXSubroleAttribute: "AXIncrementArrow"])]
        let state = HandState(nodes: nodes, window: windowFrame, full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.count, 3, "the picker's own stepper is not listed")
        XCTAssertTrue(state.entries[1].line().contains("datetime \"From\" value=\""), state.entries[1].line())
        XCTAssertFalse(state.entries.contains { $0.line().contains("0.5") })
        XCTAssertTrue(state.entries[2].line().contains("button \"increment arrow button\""))
    }

    func testWindowGroupRestorationRequiresTheOriginalVisibleFrontGroup() {
        let before: [(number: Int, pid: pid_t)] = [(90, 9), (11, 1), (12, 1), (21, 2), (31, 3)]
        let raised: [(number: Int, pid: pid_t)] = [(90, 9), (11, 1), (22, 2), (21, 2), (12, 1), (31, 3)]
        func allows(_ old: [(Int, pid_t)] = [], _ now: [(Int, pid_t)] = [], windows: [Int] = [11, 12], key: Int = 11) -> Bool {
            Hands.canRestoreWindowGroup(before: old.isEmpty ? before : old,
                                        current: now.isEmpty ? raised : now,
                                        front: 1, ignoring: 9, windows: windows, key: key)
        }
        XCTAssertTrue(allows())
        XCTAssertFalse(allows([(11, 1), (31, 3), (12, 1), (21, 2)]), "Do not uncover an intentionally covered window")
        XCTAssertFalse(allows(windows: [11, 12, 13]), "Do not bring a hidden or newly opened window forward")
        XCTAssertFalse(allows(windows: [11]), "Do not restore a closed window")
        XCTAssertFalse(allows(windows: [11, 11]), "Window identity must be exact")
        XCTAssertFalse(allows(key: 12), "The person selected a different document")
        XCTAssertFalse(allows([], [(12, 1), (21, 2), (11, 1)]), "The person reordered the documents")
        XCTAssertFalse(Hands.canRestoreWindowGroup(before: [], current: raised, front: 1, ignoring: 9, windows: [], key: 11))
    }

    func testInterleavedRestorationOnlyReinsertsAGapBelowTheUnchangedKey() {
        let old: [(Int, pid_t)] = [(90, 9), (11, 1), (31, 3), (32, 3), (12, 1), (13, 1), (21, 2)]
        let raised: [(Int, pid_t)] = [(90, 9), (11, 1), (22, 2), (21, 2), (31, 3), (32, 3), (12, 1), (13, 1)]
        func plan(_ before: [(Int, pid_t)]? = nil, _ current: [(Int, pid_t)]? = nil,
                  windows: [Int] = [11, 12, 13], key: Int = 11) -> [Int]? {
            Hands.interleavedRestoreOrder(before: before ?? old, current: current ?? raised,
                                           front: 1, ignoring: 9, windows: windows, key: key)
        }
        XCTAssertEqual(plan(), [32, 31], "Insert the background windows back to front")
        XCTAssertNil(plan(windows: [11, 12, 13, 14]), "Do not raise a new or hidden window")
        XCTAssertNil(plan(windows: [11, 12]), "Do not restore a closed document")
        XCTAssertNil(plan(key: 12), "Do not undo the person's document switch")
        XCTAssertNil(plan(nil, [(11, 1), (21, 2), (32, 3), (31, 3), (12, 1), (13, 1)]), "Do not undo gap reordering")
        XCTAssertNil(plan(nil, [(11, 1), (21, 2), (31, 3), (12, 1), (13, 1)]), "A gap window disappeared")
        XCTAssertNil(plan([(11, 1), (31, 3), (12, 1), (32, 3), (13, 1), (21, 2)]), "Deeper gaps cannot be restored with AXRaise")
        XCTAssertNil(plan([(11, 1), (12, 1), (13, 1), (21, 2)]), "A contiguous group uses the existing path")
        XCTAssertNil(plan([(31, 3), (11, 1), (12, 1), (13, 1), (21, 2)]), "Do not uncover a window intentionally above the key")
    }

    func testTrailingWindowRestorationRaisesOnlyTheUnchangedBlockBeforeTheTarget() {
        let old: [(Int, pid_t)] = [(90, 9), (11, 1), (12, 1), (31, 3), (32, 3), (21, 2)]
        let now: [(Int, pid_t)] = [(11, 1), (22, 2), (21, 2), (12, 1), (31, 3), (32, 3)]
        func plan(_ before: [(Int, pid_t)]? = nil, _ current: [(Int, pid_t)]? = nil,
                  windows: [Int] = [11, 12], key: Int = 11) -> [Int]? {
            Hands.trailingRestoreOrder(before: before ?? old, current: current ?? now,
                front: 1, ignoring: 9, windows: windows, key: key, raised: 2)
        }
        XCTAssertEqual(plan(), [32, 31])
        XCTAssertNil(plan(windows: [11, 12, 13]))
        XCTAssertNil(plan(windows: [11]))
        XCTAssertNil(plan(key: 12))
        XCTAssertNil(plan(nil, [(11, 1), (21, 2), (12, 1), (32, 3), (31, 3)]))
        XCTAssertNil(plan(nil, [(11, 1), (21, 2), (12, 1), (31, 3)]))
        XCTAssertNil(plan([(11, 1), (31, 3), (12, 1), (21, 2)]))
        XCTAssertNil(plan([(11, 1), (12, 1), (21, 2), (31, 3)]))
    }

    func testNumbersCellTitleGivesTheShownValue() {
        XCTAssertEqual(Hands.cellShownValue(title: "9, num-test, Row: 2, Column: 2", table: "num-test"), "9")
        XCTAssertEqual(Hands.cellShownValue(title: "1, 2, Table 1, Row: 3, Column: 1, Row header cell", table: "Table 1"), "1, 2")
        XCTAssertEqual(Hands.cellShownValue(title: "Apple, Table 1, Row: 2, Column: 1", table: nil), "Apple")
        XCTAssertEqual(Hands.cellShownValue(title: "plain", table: nil), "plain")
        XCTAssertEqual(Hands.cellShownValue(title: "num-test, Row: 4, Column: 3", table: "num-test"), "")
        XCTAssertEqual(Hands.cellShownValue(title: "num-test, Row: 4, Column: 3", table: nil), "")
    }

    func testOverlayTypingAcceptsOneInsertionAnywhere() {
        // Typed into an open formula editor: the result must be the earlier text with the typed text added once.
        XCTAssertTrue(Hands.insertedOnce("+1", before: "=B4×2", after: "=B4×2+1"))
        XCTAssertTrue(Hands.insertedOnce("*3", before: "=B4+B2", after: "=B4×3+B2"))
        XCTAssertFalse(Hands.insertedOnce("+1", before: "=B4×2", after: "=B4×2+11"))
        XCTAssertFalse(Hands.insertedOnce("+1", before: "=B4×2", after: "=B4+1"))
        XCTAssertFalse(Hands.insertedOnce("+1", before: "=B4", after: nil))
    }

    func testFormulaEditorTextComparesAsTyped() {
        // Numbers shows "B4*2" as a reference token and "×"; typed text and shown tokens compare equal.
        XCTAssertEqual(Hands.formulaComparable("B4×2"), Hands.formulaComparable("b4 * 2"))
        XCTAssertEqual(Hands.formulaComparable("SUM(B2:B4)−B4÷2"), "SUM(B2:B4)-B4/2")
        // Numbers reads a one-cell range back as the cell.
        XCTAssertEqual(Hands.formulaComparable("SUM(B2:B2)"), Hands.formulaComparable("SUM(B2)"))
        XCTAssertEqual(Hands.formulaComparable("SUM($B$2:$B$2)+AB12:AB12"), "SUM($B$2)+AB12")
        XCTAssertEqual(Hands.formulaComparable("SUM(B2:B22)"), "SUM(B2:B22)", "a longer range is not one cell")
        XCTAssertEqual(Hands.formulaComparable("SUM(AB2:B2)"), "SUM(AB2:B2)")
        XCTAssertNotEqual(Hands.formulaComparable("B4×2"), Hands.formulaComparable("B4×3"))
        XCTAssertEqual(Hands.formulaTokenText("right paren, closing function SUM"), ")")
        XCTAssertEqual(Hands.formulaTokenText("SUM("), "SUM(")
        let aliases = ["QTY PLUM": "B4", "QTY APPLE": "B2"]
        XCTAssertEqual(Hands.formulaTokenText("Qty Plum", aliases: aliases), "B4")
        XCTAssertEqual(Hands.formulaTokenText("Qty Apple:Qty Plum", aliases: aliases), "B2:B4")
        XCTAssertEqual(Hands.formulaTokenText("Price Kiwi", aliases: aliases), "Price Kiwi")
        XCTAssertEqual(Hands.columnLetters(0), "A")
        XCTAssertEqual(Hands.columnLetters(25), "Z")
        XCTAssertEqual(Hands.columnLetters(26), "AA")
        XCTAssertEqual(Hands.columnLetters(701), "ZZ")
    }
    func testFormulaComparisonPreservesStringLiterals() {
        for (a, b) in [(#""a b""#, #""ab""#), (#""a""#, #""A""#),
                       (#""×""#, #""*""#), (#""B2:B2""#, #""B2""#)] {
            XCTAssertNotEqual(Hands.formulaComparable(a), Hands.formulaComparable(b))
        }
        XCTAssertEqual(Hands.formulaComparable(#" if(b2:b2 = "a b", "×", "B2:B2") "#),
                       #"IF(B2="a b","×","B2:B2")"#)
        XCTAssertEqual(Hands.formulaComparable(#""a "" b" & lower("MiX")"#),
                       #""a "" b"&LOWER("MiX")"#)
        XCTAssertEqual(Hands.formulaComparable(#""unfinished a b"#), #""unfinished a b"#)
        XCTAssertTrue(Hands.insertedOnce(#"&" b""#, before: #""a""#, after: #""a"&" b""#))
        XCTAssertFalse(Hands.insertedOnce(#"&" b""#, before: #""a""#, after: #""a"&"b""#))
        XCTAssertTrue(Hands.insertedOnce(" b", before: #""a""#, after: #""a b""#))
        XCTAssertTrue(Hands.insertedOnce(" ", before: #""ab""#, after: #""a b""#))
        XCTAssertFalse(Hands.insertedOnce("b", before: #""a""#, after: #""aB""#))
        XCTAssertFalse(Hands.insertedOnce(" b", before: #""a""#, after: #""ab""#))
        XCTAssertFalse(Hands.insertedOnce(" ", before: #""ab""#, after: #""ab""#))
    }

    func testNumbersCellAddressNamesTheExactTableAndCell() {
        XCTAssertEqual(Hands.numbersCellAddress(table: "Other table", row: NSRange(location: 1, length: 1), column: NSRange(location: 2, length: 1)), "Other table::C2")
        XCTAssertEqual(Hands.numbersCellAddress(table: "한글 표", row: NSRange(location: 11, length: 1), column: NSRange(location: 26, length: 1)), "한글 표::AA12")
        for table in [nil, "", " Other table", "Sheet::Table"] as [String?] {
            XCTAssertNil(Hands.numbersCellAddress(table: table, row: NSRange(location: 1, length: 1), column: NSRange(location: 2, length: 1)))
        }
        XCTAssertNil(Hands.numbersCellAddress(table: "Table 1", row: NSRange(location: 1, length: 2), column: NSRange(location: 2, length: 1)))
        XCTAssertNil(Hands.numbersCellAddress(table: "Table 1", row: NSRange(location: NSNotFound, length: 1), column: NSRange(location: 2, length: 1)))
    }

    func testNumbersTableNameRequiresObservedDimensions() {
        XCTAssertEqual(Hands.numbersTableName(title: "Table 1, 22 rows, 7 columns", rows: 22, columns: 7), "Table 1")
        XCTAssertEqual(Hands.numbersTableName(title: "A, 22 rows, 7 columns, 22 rows, 7 columns", rows: 22, columns: 7), "A, 22 rows, 7 columns")
        XCTAssertNil(Hands.numbersTableName(title: "Table 1, 22 rows, 7 columns", rows: 23, columns: 7))
        XCTAssertNil(Hands.numbersTableName(title: "Table 1", rows: 22, columns: 7))
    }

}
