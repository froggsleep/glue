import Foundation
import GlueCore

/// The only data that can reach Markdown, JSON or the issue form. Never encode a log record here.
struct HandReport: Encodable {
    let version: String
    let engine: String?
    let appName, bundleID: String
    let environment: Environment
    let age: String?
    let laterActions, laterSucceeded: Int
    private(set) var steps: [Step]
    private(set) var omittedSteps = 0
    let notice = "This report shows control types. For non-password fields, it can also show roughly how long the text was, whether it had line breaks and which writing systems it used. It leaves out the text itself, window titles, screen contents and replies. Check the report before posting it publicly."

    private static func known(_ value: String?, _ choices: Set<String>) -> String? {
        value.flatMap { choices.contains($0) ? $0 : nil }
    }

    private static func versionNumber(_ value: String?) -> String? {
        value.flatMap { $0.wholeMatch(of: #/[0-9]{1,12}(?:\.[0-9]{1,12}){0,4}/#) != nil ? $0 : nil }
    }

    private static let roles = Set("""
        AXApplication AXSystemWide AXWindow AXSheet AXDrawer AXGrowArea AXImage AXUnknown AXButton AXRadioButton
        AXCheckBox AXPopUpButton AXMenuButton AXTabGroup AXTable AXColumn AXRow AXOutline AXBrowser AXScrollArea
        AXScrollBar AXRadioGroup AXList AXGroup AXValueIndicator AXComboBox AXSlider AXIncrementor AXBusyIndicator
        AXProgressIndicator AXRelevanceIndicator AXToolbar AXDisclosureTriangle AXTextField AXTextArea AXStaticText
        AXHeading AXMenuBar AXMenuBarItem AXMenu AXMenuItem AXSplitGroup AXSplitter AXColorWell AXTimeField AXDateField
        AXHelpTag AXMatte AXDockItem AXRuler AXRulerMarker AXGrid AXLevelIndicator AXCell AXLayoutArea AXLayoutItem
        AXHandle AXPopover AXLink AXWebArea AXTab AXDialog AXSecureTextField AXDateTimeArea AXSwitch AXSearchField
        AXCloseButton AXMinimizeButton AXZoomButton AXFullScreenButton AXToolbarButton AXStandardWindow AXDialog
        AXSystemDialog AXFloatingWindow AXSystemFloatingWindow AXDecorative AXTableRow AXOutlineRow AXTabButton
        AXIncrementArrow AXDecrementArrow AXIncrementPage AXDecrementPage AXSortButton AXApplicationDialog
        AXApplicationAlertDialog AXAlertDialog AXFormulaTextArea AXToggle AXTextEntryArea AXContentList AXSourceList
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static func role(_ name: String) -> String { roles.contains(name) ? name : "custom" }

    private static let actions: Set<String> = [
        "AXPress", "AXIncrement", "AXDecrement", "AXConfirm", "AXCancel", "AXShowMenu", "AXPick",
        "AXRaise", "AXOpen", "AXDelete", "AXScrollToVisible", "AXShowAlternateUI", "AXShowDefaultUI"
    ]

    private static let codes = Set("""
        activation_failed address_field_missing address_input_unverified address_mismatch ambiguous ambiguous_option
        ambiguous_target ambiguous_window app_unresponsive automation_denied automation_pending automation_required
        automation_unavailable ax_error busy capture_encoding capture_failed capture_unavailable close_unverified commit_unverified
        consent_required disabled document_busy document_changed document_unverified editor_unavailable failed focus_lost foreground_changed formula_unverified
        foreground_required foreign_tab hands_off incomplete_state input_blocked input_not_restored invalid_request io_error line_unverified
        menu_item_not_found menu_open menu_unavailable no_focus no_match no_window not_a_field not_found not_running obscured option_not_found
        option_unverified options_unavailable other_window_focused out_of_view outside_dialog page_missing_covered panel_window_mismatch
        paste_refused paste_unverified permission_required point_outside protocol_mismatch rename_unverified save_source_changed save_unverified
        script_disabled script_exception script_failed script_no_result script_timeout secure_field selection_unverified
        selection_would_collapse selection_unavailable value_not_settable stale_element stopped submenu_required tab_unavailable text_mismatch text_unverified
        unavailable unknown_element unsupported unsupported_command unsupported_protocol unsupported_target value_mismatch window_gone
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    // The engines construct reasons from literal text only. This check protects
    // the layout. A person who edits the local log can change its contents.
    private static func template(_ value: String) -> String? {
        guard value.utf8.count <= 400, value.contains(where: \.isLetter),
              value.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate: false
                  default: true
                  }
              }) else { return nil }
        return value
    }

    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: #"([\\`*_{}\[\]()<>#+.!|~@&$-])"#, with: #"\\$1"#, options: .regularExpression)
    }

    struct Environment: Encodable {
        var macOS, osBuild, chip, model, architecture, language: String?
        var appVersion, appBuild, appArchitecture: String?
        var toolkits: [String]?
        var foreground, accessibility, recording, monitoring, panel: Bool?
        var displays: Int?
        var scale: Double?
        var windowRole, windowSubrole: String?
        var width, height: Int?
        var minimized, fullScreen, activeSpace: Bool?

        init(_ d: HandDiagnostics?) {
            guard let d else { return }
            macOS = versionNumber(d.macOS)
            osBuild = d.osBuild.flatMap { $0.wholeMatch(of: #/[0-9]{1,3}[A-Z][0-9]{1,6}[a-z]?/#) != nil ? $0 : nil }
            chip = d.chip.flatMap {
                $0.wholeMatch(of: #/Apple [MA][0-9]{1,2}(?: Pro| Max| Ultra| Fusion| Bionic)?/#) != nil ? $0 :
                    $0.hasPrefix("Intel(R)") ? "Intel" : nil
            }
            model = d.model.flatMap {
                $0.wholeMatch(of: #/(?:Mac|MacBook|MacBookPro|MacBookAir|Macmini|MacPro|iMac|iMacPro|MacStudio)[0-9]{1,3},[0-9]{1,3}/#) != nil ? $0 : nil
            }
            architecture = known(d.architecture, ["arm64", "x86_64"])
            language = d.language.flatMap { $0.wholeMatch(of: #/[a-z]{2,3}/#) != nil ? $0 : nil }
            appVersion = versionNumber(d.appVersion)
            appBuild = versionNumber(d.appBuild)
            appArchitecture = known(d.appArchitecture, ["arm64", "x86_64"])
            toolkits = d.toolkits.map { Set($0).intersection(["Qt", "Java", "Chromium", "Electron", "WebKit", "Catalyst"]).sorted() }
            foreground = d.foreground
            accessibility = d.accessibility
            recording = d.recording
            monitoring = d.monitoring
            panel = d.panel
            displays = d.displays
            scale = d.scale
            windowRole = d.windowRole.map(role)
            windowSubrole = d.windowSubrole.map(role)
            width = d.width.map { $0 / 10 * 10 }
            height = d.height.map { $0 / 10 * 10 }
            minimized = d.minimized
            fullScreen = d.fullScreen
            activeSpace = d.activeSpace
        }

        var lines: [String] {
            let size = width.flatMap { w in height.map { "\(w)×\($0) pt" } }
            return [
                line("Mac", [macOS.map { "macOS " + $0 }, osBuild, chip, model, architecture, language]),
                line("Target", [appVersion, appBuild.map { "build " + $0 }, appArchitecture, toolkits?.joined(separator: ", ")]),
                line("Window", [windowRole, windowSubrole, size, fullScreen.map { $0 ? "full screen" : "windowed" },
                                minimized.map { $0 ? "minimized" : "not minimized" },
                                activeSpace.map { $0 ? "on the active Space" : "on another Space" },
                                displays.map { $0 == 1 ? "1 display" : "\($0) displays" }, scale.map { "\($0)× scale" }]),
                line("Access", [flag("foreground control", foreground), flag("Accessibility", accessibility),
                                flag("Screen Recording", recording), flag("Input Monitoring", monitoring)])
            ].compactMap { $0 }
        }
    }

    private static func flag(_ label: String, _ value: Bool?) -> String? {
        value.map { label + ($0 ? " on" : " off") }
    }

    private static func line(_ label: String, _ fields: [String?]) -> String? {
        let text = fields.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return text.isEmpty ? nil : "\(label) · \(text)"
    }

    struct Step: Encodable {
        let relativeMS: Int?
        let chosen: Bool
        let command: String
        let flags: [String]
        let argumentCount: Int
        let outcome: String
        let code: String?
        let delivery: String?
        let retry: String?
        let durationMS: Int?
        let agent: String
        var origin, reason: String?
        var changedProperty, propertyStatus: String?
        var axError, scriptError: Int?
        var elements, readMS, settleMS: Int?
        var complete, pageLoading: Bool?
        var role, subrole: String?
        var ancestors, actions, routes: [String]?
        var enabled, focused, editable, settable, web, sheet, popover: Bool?
        var verification: String?
        var appeared, disappeared, changed: Int?
        var focusChanged, windowChanged, frontChanged: Bool?
        var length: String?
        var scripts: [String]?
        var newline: Bool?
        var key, direction: String?
        var menuDepth: Int?

        init(_ record: HandLogRecord, relativeMS: Int?, chosen: Bool = false) {
            self.relativeMS = relativeMS
            self.chosen = chosen
            let allowed = HandRequest.flagsByCommand[record.command]
            command = allowed != nil || ["human", "stop"].contains(record.command) ? record.command : "unknown"
            var names = Set(record.flags.filter(\.value).keys.map { allowed?.contains($0) == true ? $0 : "unknown" })
            if record.window != nil { names.insert("window") }
            if record.app != nil { names.insert("app") }
            flags = names.sorted()
            argumentCount = record.args.count
            outcome = known(record.outcome, ["ok", "error"]) ?? "unknown"
            code = record.code.map { known($0, codes) ?? "unknown" }
            delivery = record.delivery.map { HandReply.Delivery(rawValue: $0)?.rawValue ?? "unknown" }
            retry = record.retry.map { HandReply.Retry(rawValue: $0)?.rawValue ?? "unknown" }
            durationMS = Int(exactly: record.durationMS.rounded())
            let model = (Catalog.shared.models + Catalog.builtIn).first { HandActor.panel($0.display) == record.actor }
            agent = model?.provider.rawValue ?? known(record.actor.lowercased(), ["claude", "codex"]) ?? "other"
            guard let d = record.diagnostics else { return }
            if outcome == "error" {
                origin = d.origin.flatMap {
                    $0.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_]{0,63}\.(?:swift|rs):[1-9][0-9]{0,6}/#) != nil ? $0 : nil
                }
                reason = d.reason.flatMap(template)
                propertyStatus = known(d.propertyStatus, ["changed", "needsRefresh", "vanished"])
                if propertyStatus == "changed" || propertyStatus == "needsRefresh" {
                    changedProperty = known(d.changedProperty, ["role", "name", "value", "selected", "rowSelected",
                                                                 "focused", "enabled", "expanded", "screenRect"])
                }
                scriptError = d.scriptError.flatMap { $0 != 0 && Int32(exactly: $0) != nil ? $0 : nil }
            }
            // AXError.h defines the errors from failure through notEnoughPrecision.
            axError = d.axError.flatMap { (-25214 ... -25200).contains($0) ? $0 : nil }
            elements = d.elements
            readMS = d.readMS
            settleMS = d.settleMS
            complete = d.complete
            pageLoading = d.pageLoading
            role = d.role.map(HandReport.role)
            subrole = d.subrole.map(HandReport.role)
            ancestors = d.ancestors.map { $0.prefix(4).map(HandReport.role) }
            actions = d.actions.map { Set($0).intersection(HandReport.actions).sorted() }
            routes = d.routes.map { $0.prefix(16).compactMap { HandDiagnostics.Route(rawValue: $0)?.rawValue } }
            enabled = d.enabled
            focused = d.focused
            editable = d.editable
            settable = d.settable
            web = d.web
            sheet = d.sheet
            popover = d.popover
            verification = known(d.verification, ["direct", "readback", "effect", "unverified"])
                ?? (delivery == "delivered_unverified" ? "unverified" : nil)
            appeared = d.appeared
            disappeared = d.disappeared
            changed = d.changed
            focusChanged = d.focusChanged
            windowChanged = d.windowChanged
            frontChanged = d.frontChanged
            switch command {
            case "type", "set":
                guard role != "AXSecureTextField", subrole != "AXSecureTextField", code != "secure_field",
                      let bucket = known(d.length, ["0", "1-10", "11-100", "101-1000", "1000+"]) else { return }
                length = bucket
                scripts = d.scripts.map { Set($0).intersection(["ASCII", "Hangul", "CJK", "emoji", "other"]).sorted() }
                newline = d.newline
            case "key": key = d.key.flatMap(HandDiagnostics.safeKey)
            case "scroll": direction = known(d.direction, ["up", "down", "left", "right"])
            case "menu": menuDepth = d.menuDepth
            default: break
            }
        }

        var argument: String? {
            [length.map { "\($0) characters" }, scripts?.joined(separator: ", "), newline.map { $0 ? "with line breaks" : "one line" },
             key, direction, menuDepth.map { "depth \($0)" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        }

        private var stale: String? {
            switch propertyStatus {
            case "vanished": return "The element disappeared or another took its place."
            case "changed": return (changedProperty ?? "Element") + " changed"
            case "needsRefresh": return (changedProperty ?? "Element") + " needs a fresh read"
            default: return nil
            }
        }

        var counts: String? {
            guard let appeared, let disappeared, let changed else { return nil }
            return "\(appeared)+ \(disappeared)- \(changed)~"
        }

        var detail: [String] {
            [
                line("Result", [outcome, code, origin, delivery, retry.map { "retry " + $0 }, durationMS.map { "\($0) ms" }]),
                line("Reason", [reason.map(escaped), stale, axError.map { "AX error \($0)" },
                                scriptError.map { "Script error \($0)" }]),
                line("Input", [argument]),
                line("Control", [role, subrole, web.map { $0 ? "web" : "native" }, sheet.map { $0 ? "inside a sheet" : "outside sheets" },
                                 popover.map { $0 ? "inside a popover" : "outside popovers" },
                                 enabled.map { $0 ? "enabled" : "disabled" }, focused.map { $0 ? "has focus" : "lacks focus" },
                                 editable.map { $0 ? "editable" : "read-only" }, settable.map { $0 ? "AX can set the value" : "AX cannot set the value" }]),
                line("Parents", [ancestors?.joined(separator: " / ")]),
                line("AX actions", [actions?.joined(separator: ", ")]),
                line("Route", [routes?.joined(separator: " → ")]),
                line("Observation", [verification, pageLoading.map { $0 ? "page still loading" : "page finished loading" }, appeared.map { "\($0) appeared" }, disappeared.map { "\($0) disappeared" },
                                     changed.map { "\($0) changed" }, focusChanged.map { $0 ? "focus changed" : "focus unchanged" },
                                     windowChanged.map { $0 ? "window changed" : "window unchanged" },
                                     frontChanged.map { $0 ? "front app changed" : "front app unchanged" }]),
                line("Read", [elements.map { "\($0) elements" }, complete.map { $0 ? "complete" : "incomplete" }, readMS.map { "\($0) ms" },
                              settleMS.map { "settled in \($0) ms" }])
            ].compactMap { $0 }
        }

        var cells: [String] {
            let names = flags.map { $0 == "unknown" ? $0 : "--" + $0 }.joined(separator: " ")
            let evidence = [verification, counts].compactMap { $0 }.joined(separator: " ")
            return [relativeMS.map(String.init), (chosen ? "▶ " : "") + command, names, String(argumentCount), outcome,
                    code, delivery, retry, durationMS.map(String.init), role, origin, argument,
                    routes?.joined(separator: "→"), evidence].map { $0 ?? "" }
        }
    }

    private static func eligible(_ record: HandLogRecord) -> Bool {
        guard !HandRequest.localCommands.contains(record.command) else { return false }
        switch record.code {
        case "unsupported_command", "unsupported_protocol": return false
        case "invalid_request":
            return record.command != "invalid" && record.command != "stop" &&
                (record.targetPID != nil || record.appName != nil || record.bundleID != nil || record.engine != nil)
        default: return true
        }
    }

    // Count individual batch steps, never the duplicate "do" receipt.
    private static func action(_ record: HandLogRecord) -> Bool {
        guard record.command != "do", Hands.reportsDelivery(record.command), eligible(record) else { return false }
        return record.command != "doc" || record.args.first?.lowercased() != "objects"
    }

    private struct Later {
        var actions = 0, succeeded = 0
        var rows: [HandLogRecord] = []
    }

    static func latest(count: Int, last: Bool = false, directory: URL = HandLog.directory,
                       now: Date = Date()) throws -> HandReport? {
        var records: [HandLogRecord] = []
        var later = [String: Later]()
        try HandLog.scan(directory: directory, now: now) { record, _ in
            // The step has its own timing, input shape and original error.
            if record.command == "do", record.diagnostics?.batchStepFailed == true { return true }
            if let chosen = records.first {
                guard record.panelID == chosen.panelID else { return true }
            } else if !(last ? action(record) : record.outcome == "error" && eligible(record)) {
                guard !record.panelID.isEmpty, eligible(record), record.command != "do" else { return true }
                let id = record.panelID
                if action(record) {
                    later[id, default: Later()].actions += 1
                    if record.outcome == "ok" { later[id, default: Later()].succeeded += 1 }
                }
                later[id, default: Later()].rows.append(record)
                if later[id]!.rows.count > 3 { later[id]!.rows.removeFirst() }
                return true
            }
            records.append(record)
            return !record.panelID.isEmpty && records.count <= count
        }
        guard let selected = records.first else { return nil }
        return HandReport(selected, records: records, later: later[selected.panelID] ?? Later(), now: now)
    }

    private init(_ selected: HandLogRecord, records: [HandLogRecord], later: Later, now: Date) {
        version = selected.version.flatMap {
            $0.wholeMatch(of: #/[0-9]{1,6}(?:\.[0-9]{1,6}){1,2}(?: \([0-9]{1,10}\))?/#) != nil ? $0 : nil
        } ?? "unknown"
        engine = selected.engine.flatMap { GlueEngine(rawValue: $0)?.rawValue }
        environment = Environment(selected.diagnostics)
        // Only observed target metadata. Never substitute --app, a title or a selector.
        appName = selected.appName.flatMap { name in
            guard !name.isEmpty, name.utf8.count <= 128, !name.contains("/") else { return nil }
            return name.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
        } ?? "unknown"
        bundleID = selected.bundleID.flatMap {
            $0.wholeMatch(of: #/[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/#) != nil && $0.utf8.count <= 255 ? $0 : nil
        } ?? "unknown"
        laterActions = later.actions
        laterSucceeded = later.succeeded
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let seconds = ISO8601DateFormatter()
        func date(_ text: String) -> Date? { formatter.date(from: text) ?? seconds.date(from: text) }
        let origin = date(selected.timestamp)
        age = origin.map {
            let elapsed = now.timeIntervalSince($0)
            if elapsed < 0 { return "the log time is ahead of this Mac’s clock" }
            if elapsed < 60 { return "under a minute ago" }
            if elapsed < 3600 { return "\(Int((elapsed / 60).rounded())) min ago" }
            if elapsed < 86400 { return "\(Int((elapsed / 3600).rounded())) h ago" }
            return "\(Int((elapsed / 86400).rounded())) d ago"
        }
        steps = (Array(records.reversed()) + later.rows.reversed()).enumerated().map { i, record in
            let offset = origin.flatMap { start in
                date(record.timestamp).flatMap { Int(exactly: ($0.timeIntervalSince(start) * 1000).rounded()) }
            }
            return Step(record, relativeMS: offset, chosen: i == records.count - 1)
        }
    }

    private var diagnostics: String {
        let name = Self.escaped(appName)
        let chosen = steps.first(where: \.chosen)!
        let heading = ["glue " + version, engine, name, bundleID == "unknown" ? nil : "`\(bundleID)`"]
            .compactMap { $0 }.joined(separator: " · ")
        let caller = environment.panel.map { $0 ? "panel" : "command line" }
        let later: String
        switch laterActions {
        case 0: later = "No actions ran in this panel afterward."
        case 1: later = "One more action ran in this panel. It " + (laterSucceeded == 1 ? "succeeded." : "failed.")
        default: later = "This panel ran \(laterActions) more actions. \(laterSucceeded) succeeded."
        }
        let title = [chosen.command, age, chosen.agent, caller].compactMap { $0 }.joined(separator: " · ")
        let headers = ["±ms", "Command", "Flags", "Args", "Outcome", "Code", "Delivery", "Retry", "ms",
                       "Control", "Origin", "Input", "Route", "Evidence"]
        let rows = steps.map(\.cells)
        let columns = headers.indices.filter { i in rows.contains { !$0[i].isEmpty } }
        func row(_ cells: [String]) -> String {
            "| " + columns.map { cells[$0] }.joined(separator: " | ") + " |"
        }
        let table = [row(headers), row(headers.map { _ in "---" })] + rows.map(row)
        let legend = steps.contains { $0.counts != nil }
            ? "Evidence counts show how many elements appeared (+), disappeared (-) or changed (~)." : ""
        let omitted = omittedSteps > 0
            ? "This report leaves out \(omittedSteps) \(omittedSteps == 1 ? "step" : "steps") to fit the issue link. Paste the full `glue report` output here." : ""
        return [([heading] + environment.lines).joined(separator: "  \n"),
                "#### " + title + "\n\n" + later, chosen.detail.joined(separator: "  \n"),
                omitted, table.joined(separator: "\n"), legend, notice].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var markdown: String {
        "### What did you try to do?\n\n…\n\n### What happened instead?\n\n…\n\n" + diagnostics
    }

    private mutating func issueURL() throws -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "github.com"
        parts.path = "/froggsleep/glue/issues/new"
        while true {
            parts.queryItems = [URLQueryItem(name: "template", value: "bug_report.yml"),
                                URLQueryItem(name: "report", value: diagnostics)]
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            if let url = parts.url, url.absoluteString.utf8.count <= 8000 { return url }
            guard let index = steps.firstIndex(where: { !$0.chosen }) else {
                throw HandError("The report is too long to open. Run glue report and paste it manually.")
            }
            steps.remove(at: index)
            omittedSteps += 1
        }
    }

    static func output(_ request: HandRequest, directory: URL = HandLog.directory, open: (URL) -> Bool) throws -> String {
        try request.validate()
        let json = request.flags["json"] == true
        let last = request.flags["last"] == true
        guard var report = try latest(count: request.reportCount, last: last, directory: directory) else {
            var message = last ? "The log contains no window actions." : "The log contains no failed actions."
            if !last, try latest(count: 0, last: true, directory: directory) != nil {
                message += " Run glue report --last to see the latest action."
            }
            return json ? #"{"message":"\#(message)"}"# : message
        }
        if request.flags["open"] == true, !open(try report.issueURL()) {
            throw HandError("glue could not open the issue form. Run glue report and paste it manually.")
        }
        guard json else { return report.markdown }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }
}
