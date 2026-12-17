import Foundation
import Darwin

/// Keep the call site across wrappers. #fileID is module/basename, never a build path.
package protocol HandFailure: Error {
    var origin: String { get }
    var reason: String? { get }
    var axError: Int? { get }
    var scriptError: Int? { get }
    var changedProperty: String? { get }
    var propertyStatus: String? { get }
}

extension HandFailure {
    package var reason: String? { nil }
    package var axError: Int? { nil }
    package var scriptError: Int? { nil }
    package var changedProperty: String? { nil }
    package var propertyStatus: String? { nil }
}

package func handOrigin(_ file: String, _ line: Int) -> String {
    "\(file.split(separator: "/").last ?? ""):\(line)"
}

/// Only literal segments can enter the diagnostic template. A runtime String
/// takes the other overload and supplies no template at all.
package struct HandMessage: ExpressibleByStringInterpolation, StringInterpolationProtocol {
    private(set) var text = ""
    private(set) var template = ""
    package init(stringLiteral value: String) { appendLiteral(value) }
    package init(literalCapacity: Int, interpolationCount: Int) {}
    package init(stringInterpolation: HandMessage) { self = stringInterpolation }
    package mutating func appendLiteral(_ value: String) {
        text += value
        template += value
    }
    package mutating func appendInterpolation<T>(_ value: T) {
        text += "\(value)"
        template += "…"
    }
}

package struct HandError: LocalizedError, HandFailure {
    package var origin: String
    package var reason: String?
    package var axError, scriptError: Int?
    package var changedProperty, propertyStatus: String?
    package let message: String
    /// A stable name for the reply's `code`, where callers branch on the kind rather than the wording.
    package var code: String?
    package init(_ message: HandMessage, code: String? = nil, axError: Int32? = nil,
                 changedProperty: String? = nil, propertyStatus: String? = nil,
                 file: String = #fileID, line: Int = #line) {
        self.init(message.text, code: code, axError: axError, file: file, line: line)
        self.changedProperty = changedProperty
        self.propertyStatus = propertyStatus
        reason = message.template
    }

    // Keep this overload generic. With two concrete overloads Swift can
    // prefer String for a literal when a caller omits default arguments.
    @_disfavoredOverload
    package init(_ message: some StringProtocol, code: String? = nil, axError: Int32? = nil, wrapping error: Error? = nil,
                 file: String = #fileID, line: Int = #line) {
        self.message = String(message)
        self.code = code
        let cause = error as? HandFailure
        origin = cause?.origin ?? handOrigin(file, line)
        reason = cause?.reason
        self.axError = cause?.axError ?? axError.map(Int.init)
        scriptError = cause?.scriptError
        changedProperty = cause?.changedProperty
        propertyStatus = cause?.propertyStatus
    }
    package var errorDescription: String? { message }
}

package struct HandVersion: Codable, Equatable {
    package let version, build: String
    package let protocolVersion: Int

    package init(version: String, build: String, protocolVersion: Int = 1) {
        self.version = version
        self.build = build
        self.protocolVersion = protocolVersion
    }

    package var label: String { build.isEmpty ? "glue " + version : "glue \(version) (\(build))" }
}

package struct HandRequest: Codable {
    package var client: HandVersion?
    package var panel = ""
    package var token = ""
    package let command: String
    package var args: [String] = []
    package var flags: [String: Bool] = [:]
    package var window: String?
    package var app: String?
    package var actor: String?
    package var since: String?
    package var callerPID: Int32?
    package var reader: String?
    package var stateToken: String?
    /// `glue text --from N`: where in the page's text to start reading.
    package var from: Int?
    package var audit: HandAudit? = nil
    package var fromPanel: Bool?
    package var composePanelHangul: Bool?

    // A panel tool may deliver decomposed syllables even when the source
    // document used precomposed Hangul. Leave other scripts and selectors alone.
    package mutating func preparePanelText(_ enabled: Bool) {
        guard enabled else { return }
        if command == "do" { composePanelHangul = true; return }
        guard command == "type" || command == "set", let text = args.last,
              text.unicodeScalars.contains(where: { (0x1100...0x11FF).contains($0.value) }) else { return }
        var result = ""
        for character in text {
            if character.unicodeScalars.allSatisfy({ (0x1100...0x11FF).contains($0.value) }) {
                result += String(character).precomposedStringWithCanonicalMapping
            } else { result.append(character) }
        }
        args[args.count - 1] = result
    }

    package init(panel: String = "", token: String = "", command: String, args: [String] = [], flags: [String: Bool] = [:], window: String? = nil, app: String? = nil, actor: String? = nil, since: String? = nil, callerPID: Int32? = nil, reader: String? = nil, stateToken: String? = nil, from: Int? = nil, audit: HandAudit? = nil) {
        self.panel = panel; self.token = token; self.command = command; self.args = args; self.flags = flags
        self.window = window; self.app = app; self.actor = actor; self.since = since; self.callerPID = callerPID
        self.reader = reader; self.stateToken = stateToken; self.from = from; self.audit = audit
    }

    package enum CodingKeys: String, CodingKey {
        case client, panel, token, command, args, flags, window, app, actor, since, callerPID, stateToken, reader, from, composePanelHangul, fromPanel
    }

    /// Every command and the flags it accepts.
    package static let flagsByCommand: [String: Set<String>] = [
        "windows": ["json"], "attach": [], "detach": [], "chat": ["short"], "save": [], "log": ["json"],
        "report": ["open", "json", "last"], "help": [], "skill": [], "version": [],
        "state": ["full", "screenshot", "json"], "click": ["right", "double", "pointer", "json"], "type": ["enter", "json"],
        "find": ["json"], "do": ["json"], "set": ["json"], "key": ["json"], "scroll": ["json"], "press": ["json"], "actions": ["json"],
        "focus": ["json"], "screenshot": ["json"], "wait": [], "hover": ["json"], "drag": ["pointer", "json"], "select": ["json"],
        "text": ["json"], "open": ["new-tab", "json"], "close-tab": ["json"], "menu": ["json"], "js": ["json"], "paste": ["json"], "doc": ["json"],
    ]

    /// Commands the glue app answers itself: choosing windows, its chat and its own files.
    /// A host's session never runs them; it binds its window through `GlueSession.attach`.
    package static let localCommands: Set<String> = ["log", "report", "help", "skill", "version"]
    package static let appCommands = localCommands.union(["windows", "attach", "detach", "chat", "save"])

    package var reportCount: Int { args.first.flatMap(Int.init) ?? (args.isEmpty ? 10 : -1) }

    /// Command signatures from the skill reference, shared by CLI and wire validation.
    package static let signatures: [String: (arity: ClosedRange<Int>, arguments: String)] = [
        "windows": (0...0, " [--json]"),
        "attach": (0...1, " <id> | glue attach --app <name> [--window <title>]"),
        "detach": (0...0, ""),
        "chat": (0...1, " [N] [--since HH:MM[:SS]] [--short]"),
        "save": (1...2, " <path> [name]"),
        "log": (0...1, " [N] [--json]"),
        "report": (0...1, " [N] [--last] [--open] [--json]"),
        "help": (0...1, " [command]"),
        "skill": (0...0, ""),
        "version": (0...0, ""),
        "state": (0...0, " [--full] [--screenshot] [--json]"),
        "find": (1...1, " <text>"),
        "click": (1...1, " <N|X,Y> [--right] [--double] [--pointer]"),
        "type": (1...2, " [<N>] <text> [--enter]"),
        "set": (2...2, " <N> <value>"),
        "key": (1...1, " <combo>"),
        "scroll": (2...3, " <N|X,Y> <up|down|left|right> [pages]"),
        "press": (2...2, " <N> <action>"),
        "actions": (1...1, " <N>"),
        "focus": (0...0, ""),
        "screenshot": (0...0, ""),
        "wait": (0...1, " [ms]"),
        "hover": (1...1, " <N|X,Y>"),
        "drag": (2...2, " <N|X,Y> <N|X,Y> [--pointer]"),
        "select": (2...Int.max, " <N> <text>"),
        "text": (0...1, " [<word> | --from <offset>]"),
        "open": (1...1, " <address> [--new-tab]"),
        "close-tab": (0...0, ""),
        "menu": (1...1, " <path>"),
        "js": (1...1, " \"<code>\""),
        "paste": (1...1, " \"<text>\""),
        "doc": (1...3, " <save|text|append|paragraph|cell|objects|move|size> [arguments]"),
        "do": (1...Int.max, " <steps>..."),
    ]

    static func suggestion(_ name: String) -> String? {
        guard (2...16).contains(name.utf8.count) else { return nil }
        let word = Array(name.lowercased())
        func distance(_ command: String) -> Int {
            var row = Array(0...word.count)
            for letter in command {
                var next = [row[0] + 1]
                for (i, typed) in word.enumerated() {
                    next.append(min(next[i] + 1, row[i + 1] + 1, row[i] + (letter == typed ? 0 : 1)))
                }
                row = next
            }
            return row.last!
        }
        let scores = signatures.keys.map { ($0, distance($0)) }.sorted { $0.1 < $1.1 }
        return scores[0].1 <= (word.count >= 4 ? 2 : 1) && scores[0].1 < scores[1].1 ? scores[0].0 : nil
    }

    package static func invalid(_ message: String, command: String?, file: String = #fileID, line: Int = #line) -> HandError {
        let usage = command.flatMap { name in signatures[name].map { "glue " + name + $0.arguments } } ?? "glue <command> [arguments]"
        return HandError(message + "\nusage: " + usage, code: "invalid_request", file: file, line: line)
    }

    private static let directions = ["up", "down", "left", "right"]

    package struct ParseInfo {
        package var command = ""
        package var json = false
        package init() {}
    }

    package static func parse(_ arguments: [String]) throws -> HandRequest {
        var info = ParseInfo()
        return try parse(arguments, info: &info)
    }

    // Finish scanning even after a bad option so a later real --json controls the error stream.
    package static func parse(_ arguments: [String], info: inout ParseInfo) throws -> HandRequest {
        let values = ["--window": "a title substring", "--app": "an app name", "--as": "an actor name",
                      "--since": "a time like 12:56:55", "--reader": "a stable consumer ID",
                      "--state-token": "a token from glue state", "--from": "a character offset such as 20000"]
        var options: [String: String] = [:]
        var words: [String] = []
        var flags: [String: Bool] = [:]
        var problem: String?
        var index = 0
        var literal = false
        var commandIndex: Int?
        while index < arguments.count {
            let word = arguments[index]
            index += 1
            if literal || (words.first == "do" && word.contains(where: \.isWhitespace)
                           && !values.keys.contains(where: { word.hasPrefix($0 + "=") })) {
                words.append(word)
            } else if word == "--" {
                literal = true
            } else if word == "-h" || word == "--help" {
                if index == 1 { words.append("help") }
                else if index == arguments.count, commandIndex == index - 1 {
                    if words.first != "help" { words.insert("help", at: 0) }
                } else { words.append(word) }
            } else if index == 1, word == "-V" || word == "--version" {
                words.append("version")
            } else if word.hasPrefix("--") {
                let pair = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(pair[0])
                if let hint = values[name] {
                    let value: String
                    if pair.count == 2 { value = String(pair[1]) }
                    else if index < arguments.count, !arguments[index].hasPrefix("--") {
                        value = arguments[index]
                        index += 1
                    } else { value = "" }
                    if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        problem = problem ?? "\(name) needs \(hint)"
                    }
                    options[name] = value
                } else {
                    let flag = word == "--all" && words.first == "state" ? "full" : String(word.dropFirst(2))
                    if !flagsByCommand.values.contains(where: { $0.contains(flag) }) {
                        problem = problem ?? "unknown flag \(word)"
                    }
                    flags[flag] = true
                }
            } else {
                if words.isEmpty { commandIndex = index }
                words.append(word)
            }
        }
        info.json = flags["json"] == true
        info.command = words.first ?? ""
        func invalid(_ message: String) -> HandError { Self.invalid(message, command: words.first) }
        if let problem { throw invalid(problem) }
        let window = options["--window"], app = options["--app"], actor = options["--as"]
        let reader = options["--reader"], stateToken = options["--state-token"], since = options["--since"]
        let from = options["--from"].flatMap(Int.init)
        if options["--from"] != nil, (from ?? -1) < 0 { throw invalid("--from needs a nonnegative character offset") }
        if words == ["see"] || words == ["list"] || words == ["look"] { words = ["state"] }
        if words == ["read"] { words = ["text"] }
        guard let command = words.first else { throw invalid("choose a command with glue help") }
        info.command = command
        guard let accepted = flagsByCommand[command] else {
            let hint = suggestion(command).map { ". Did you mean glue \($0)?" } ?? ""
            throw invalid("unknown command \(command)" + hint)
        }
        guard Set(flags.keys).isSubset(of: accepted) else { throw invalid("unsupported flag for \(command)") }
        guard app == nil || command == "attach" else { throw invalid("unsupported flag for \(command)") }
        guard since == nil || command == "chat" else { throw invalid("unsupported flag for \(command)") }
        guard from == nil || (command == "text" && words.count == 1) else {
            throw invalid("--from continues a whole-page glue text; it does not combine with a search or another command")
        }
        if command == "scroll", words.count >= 3, directions.contains(words[1]), !directions.contains(words[2]) {
            words.swapAt(1, 2)
        }
        return HandRequest(panel: ProcessInfo.processInfo.environment["GLUE_PANEL"] ?? "",
                           command: command, args: Array(words.dropFirst()), flags: flags, window: window, app: app,
                           actor: actor, since: since, callerPID: getpid(), reader: reader, stateToken: stateToken, from: from)
    }

    // Expand into ordinary steps before validation, dispatch and per-step logging.
    package static func expandClicks(_ arguments: [String]) throws -> [String] {
        guard arguments.first == "clicks" else { return arguments }
        let labels = arguments.dropFirst()
        guard !labels.isEmpty else { throw Self.invalid("clicks needs at least one button label", command: "do") }
        for (index, label) in labels.enumerated() {
            guard !label.isEmpty, label.first != " ", label.last != " ",
                  label.unicodeScalars.allSatisfy({ $0 == " " || CharacterSet.alphanumerics.contains($0) }) else {
                throw Self.invalid("step \(index + 1) needs a plain button label. Nothing ran", command: "do")
            }
        }
        return labels.map { "click \"@\($0)\"" }
    }

    package func validate(buttonLabels: Bool = false) throws {
        if stateToken != nil, !Hands.mutatesState(command) || command == "do" {
            throw Self.invalid("--state-token requires a single action command", command: command)
        }
        guard let arity = Self.signatures[command]?.arity else { throw Self.invalid("unknown command \(command)", command: command) }
        if command == "scroll", args.count < 2 {
            throw Self.invalid("Supply a target and direction, e.g. glue scroll 12 down. Use glue state to locate the scroll area", command: command)
        }
        func point(_ word: String) -> Bool {
            let parts = word.split(separator: ",", omittingEmptySubsequences: false)
            return parts.count == 2 && parts.allSatisfy { Double($0)?.isFinite == true }
        }
        if command == "click", args.count == 1, UInt32(args[0]) == nil {
            if buttonLabels, args[0].hasPrefix("@") {
                let label = String(args[0].dropFirst())
                guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !label.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
                      flags.keys.allSatisfy({ $0 == "json" }) else {
                    throw Self.invalid("Use a plain click with a nonempty @button label", command: command)
                }
            } else {
                guard point(args[0]) else {
                    throw Self.invalid("Use glue find to look up a label, then click its number. A point needs two finite coordinates X,Y", command: command)
                }
            }
        }
        if command == "click", args.count != 1 {
            throw Self.invalid("click needs one target. Use glue click 12 for an element or glue click 340,120 for a point", command: command)
        }
        if command == "screenshot", !args.isEmpty {
            throw Self.invalid("glue screenshot returns the capture path. Omit the filename", command: command)
        }
        guard arity.contains(args.count) else { throw Self.invalid("wrong number of arguments for glue \(command)", command: command) }
        guard app == nil || command == "attach" else { throw Self.invalid("unsupported flag for \(command)", command: command) }
        if command == "type", args.count == 2 {
            guard flags["enter"] != true else {
                throw Self.invalid("numbered typing cannot use --enter. Nothing was typed", command: command)
            }
            guard let id = UInt32(args[0]), id > 0 else { throw Self.invalid("use glue type <element number> \"text\" to insert into a specific field", command: command) }
        }
        guard Set(flags.keys).isSubset(of: Self.flagsByCommand[command] ?? []) else {
            throw Self.invalid("unsupported flag for \(command)", command: command)
        }
        if ["version", "skill", "log"].contains(command), window != nil || reader != nil {
            throw Self.invalid("glue \(command) does not use --window or --reader", command: command)
        }
        if ["chat", "log"].contains(command), let word = args.first, (Int(word) ?? -1) < 0 {
            throw Self.invalid("\(command) needs a nonnegative count", command: command)
        }
        if ["set", "press", "actions", "select"].contains(command), UInt32(args[0]) == nil {
            throw Self.invalid("expected a nonnegative element number", command: command)
        }
        if ["hover", "drag", "scroll"].contains(command) {
            for word in args.prefix(command == "drag" ? 2 : 1) where UInt32(word) == nil && !point(word) {
                throw Self.invalid("expected an element number or two finite coordinates X,Y", command: command)
            }
        }
        if ["key", "menu", "doc"].contains(command) {
            do {
                if command == "key" { _ = try Hands.keyCombination(args[0]) }
                else if command == "menu" { _ = try Hands.menuPath(args[0]) }
                else if args[0].lowercased() == "save" {
                    guard args.count == 1 else { throw HandError("use glue doc save without a destination") }
                } else {
                    let (operation, parameters) = try DocumentEdit.parse(args)
                    if operation == .move || operation == .size, parameters.dropFirst().contains(where: { Int32($0) == nil }) {
                        throw HandError("document coordinates must fit a signed 32-bit integer")
                    }
                }
            } catch { throw Self.invalid(error.localizedDescription, command: command) }
        }
        if ["select", "press"].contains(command), args.dropFirst().contains("") {
            throw Self.invalid("supply a nonempty selection or action", command: command)
        }
        if command == "open", !Hands.validAddress(args[0]) {
            throw Self.invalid("expected a browser address", command: command)
        }
        if let since {
            guard command == "chat" else { throw Self.invalid("--since requires chat", command: command) }
            do { _ = try Self.since(since) } catch { throw Self.invalid(error.localizedDescription, command: command) }
        }
        if let from, command != "text" || !args.isEmpty || from < 0 {
            throw Self.invalid("--from requires a whole-page text read and a nonnegative offset", command: command)
        }
        if command == "report" {
            guard window == nil, reader == nil, (0...100).contains(reportCount) else {
                throw Self.invalid("report takes a count from 0 to 100 and no window or reader", command: command)
            }
        }
        if command == "wait", let word = args.first {
            guard let n = UInt64(word), n <= 60_000 else {
                throw Self.invalid("wait needs 0 to 60000 milliseconds", command: command)
            }
        }
        if command == "scroll" {
            guard Self.directions.contains(args[1]) else {
                throw Self.invalid("scroll direction must be up, down, left or right", command: command)
            }
            if args.count == 3, !(Double(args[2]).map { $0.isFinite && $0 > 0 } ?? false) {
                throw Self.invalid("scroll pages must be a number greater than 0", command: command)
            }
        }
        if command == "attach" {
            guard (args.count == 1 && app == nil && window == nil) || (args.isEmpty && app != nil),
                  app?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true else {
                throw Self.invalid("choose a window with glue attach <id> or glue attach --app \"<app name>\" [--window \"<title substring>\"]", command: command)
            }
        }
    }
}

/// Split action strings without invoking a shell or expanding their contents.
package struct HandStep {
    package let source: String
    package let words: [String]

    package func request(buttonLabels: Bool = false) throws -> HandRequest {
        let request = try HandRequest.parse(words)
        guard ["click", "type", "set", "key", "scroll", "press", "focus", "wait", "hover", "drag", "select", "open", "menu"].contains(request.command) else {
            throw HandError("do only takes actions", code: "invalid_request")
        }
        guard request.window == nil else { throw HandError("do steps cannot select another window", code: "invalid_request") }
        try request.validate(buttonLabels: buttonLabels)
        return request
    }

    /// The CLI can reach either engine. Only the Rust panel has single-step dialog commands.
    private func validateDialog() throws {
        if words.first == "go-line", words.count == 2, let n = UInt(words[1]), n > 0, String(n) == words[1] { return }
        if words.first == "rename-tab", words.count == 4, words[1] != words[2],
           words[1...2].allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
               && $0.rangeOfCharacter(from: .controlCharacters) == nil }),
           let path = try? Hands.menuPath(words[3]), path.count == 2 {
            func title(_ s: String) -> String {
                Hands.straightQuotes(s.lowercased()).replacingOccurrences(of: "(…|\\.\\.\\.)$", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
            if !title(path[0]).isEmpty, title(path[1]) == "rename " + title(path[0]) { return }
        }
        throw HandRequest.invalid("use go-line 42 or rename-tab \"old\" \"new\" \"Menu > Rename Menu…\" alone", command: "do")
    }

    /// Validate the whole plan before a menu, focus relay or first input can run.
    /// Element identity and other live properties still need per-step checks.
    package static func plan(_ arguments: [String], foreground: Bool, panelExtensions: Bool = false) throws -> [HandStep] {
        let steps = try parse(panelExtensions ? HandRequest.expandClicks(arguments) : arguments)
        for (i, step) in steps.enumerated() {
            do {
                if panelExtensions, ["rename-tab", "go-line"].contains(step.words.first ?? "") {
                    guard steps.count == 1 else { throw HandRequest.invalid("a dialog step must run alone", command: "do") }
                    try step.validateDialog()
                    continue
                }
                let r = try step.request(buttonLabels: panelExtensions)
                if r.reader != nil || r.actor != nil {
                    throw HandError("do cannot change reader or actor", code: "invalid_request")
                }
                if !foreground && (r.command == "focus" || r.flags["pointer"] == true ||
                    (r.command == "press" && r.args[1] == "AXRaise")) {
                    throw HandError("foreground control is off", code: "foreground_required")
                }
            } catch let e as HandError {
                let message = "step \(i+1) failed before execution. Nothing ran. \(e.localizedDescription)"
                if e.code == "invalid_request", !message.contains("\nusage: ") { throw HandRequest.invalid(message, command: "do") }
                throw HandError(message, code: e.code, wrapping: e)
            }
        }
        return steps
    }

    package static func parse(_ arguments: [String]) throws -> [HandStep] {
        var steps: [HandStep] = []
        for argument in arguments {
            var words: [String] = [], word = "", source = ""
            var quote: Character?, escaped = false, started = false
            func endWord() {
                if started { words.append(word) }
                word = ""
                started = false
            }
            func endStep() {
                endWord()
                if !words.isEmpty { steps.append(HandStep(source: source.trimmingCharacters(in: .whitespacesAndNewlines), words: words)) }
                words = []
                source = ""
            }
            var index = argument.startIndex
            while index < argument.endIndex {
                let character = argument[index]
                index = argument.index(after: index)
                if escaped, quote != nil, character == "u" {
                    let digits = argument[index...].prefix(4)
                    var literal = "\\u" + digits
                    if let unit = UInt16(digits, radix: 16), (0xD800...0xDBFF).contains(unit) {
                        literal += argument[digits.endIndex...].prefix(6)
                    }
                    guard digits.count == 4,
                          let decoded = try? JSONDecoder().decode(String.self, from: Data(("\"" + literal + "\"").utf8)) else {
                        throw HandRequest.invalid("step \(steps.count + 1) has an invalid Unicode escape. Nothing ran", command: "do")
                    }
                    index = argument.index(index, offsetBy: literal.count - 2)
                    word += decoded
                    source += literal.dropFirst()
                    escaped = false
                    continue
                }
                if escaped, quote != nil, character == "n" || character == "t" {
                    word += character == "n" ? "\n" : "\t"
                    source.append(character)
                    escaped = false
                    continue
                }
                if escaped {
                    if quote != nil, !["\"", "\\", "$", "`", "\n"].contains(character) { word.append("\\") }
                    if character != "\n" { word.append(character) }
                    source.append(character)
                    escaped = false
                } else if character == "\\" {
                    source.append(character)
                    escaped = true
                    started = true
                } else if let current = quote {
                    source.append(character)
                    if character == current { quote = nil } else { word.append(character) }
                } else if character == "'" || character == "\"" {
                    source.append(character)
                    quote = character
                    started = true
                } else if character == ";" {
                    endStep()
                } else if character.isWhitespace {
                    source.append(character)
                    endWord()
                } else {
                    source.append(character)
                    word.append(character)
                    started = true
                }
            }
            guard quote == nil, !escaped else { throw HandRequest.invalid("step \(steps.count + 1) has an unterminated quote or escape. Nothing ran", command: "do") }
            endStep()
        }
        guard !steps.isEmpty else { throw HandRequest.invalid("do needs at least one action", command: "do") }
        return steps
    }
}

package struct HandReply: Codable {
    package var server: HandVersion?
    package let ok: Bool
    package var text: String?
    package var error: String?
    /// For commands that act: whether anything reached the app. Absent for reads.
    package var delivery: Delivery?
    /// `safe` only when nothing reached the app or the command only reads; otherwise read state before trying again.
    package var retry: Retry?
    /// Stable error kind. Unknown failures still use `failed`.
    package var code: String?
    package var origin: String?
    package var reason: String?
    package var axError, scriptError: Int?
    package var changedProperty, propertyStatus: String?
    package var diagnostics: HandDiagnostics?
    // Rust panel receipts only. The log keeps rounded dimensions and display scale.
    package var windowFrame: [Double]?
    package var publicText: Bool?

    package enum Delivery: String, Codable {
        case notDelivered = "not_delivered"
        case deliveredUnverified = "delivered_unverified"
        case deliveredVerified = "delivered_verified"
    }
    package enum Retry: String, Codable { case safe, unsafe }

    package init(text: String) { ok = true; self.text = text }

    package init(error: HandMessage, code: String? = nil, file: String = #fileID, line: Int = #line) {
        self.init(error: error.text, code: code, file: file, line: line)
        reason = error.template
    }

    @_disfavoredOverload
    package init(error: some StringProtocol, code: String? = nil, cause: Error? = nil,
                 file: String = #fileID, line: Int = #line) {
        ok = false
        self.error = String(error)
        self.code = code
        let failure = cause as? HandFailure
        origin = failure?.origin ?? handOrigin(file, line)
        reason = failure?.reason
        axError = failure?.axError
        scriptError = failure?.scriptError
        changedProperty = failure?.changedProperty
        propertyStatus = failure?.propertyStatus
    }

    /// An acting command's outcome. Only a request that sent nothing is safe to repeat.
    package func delivered(_ delivery: Delivery) -> HandReply {
        var reply = self
        reply.delivery = delivery
        reply.retry = delivery == .notDelivered ? .safe : .unsafe
        return reply
    }

    /// Fills what a path that never reached Hands left out: such errors sent nothing.
    package func settled(acting: Bool) -> HandReply {
        guard !ok, retry == nil else { return self }
        var reply = acting ? delivered(.notDelivered) : self
        reply.retry = .safe
        reply.code = reply.code ?? "failed"
        return reply
    }

    /// The one line a text reader needs to decide on a retry.
    package var deliveryLine: String? {
        guard let retry else { return nil }
        return [delivery.map { "delivery: \($0.rawValue)" }, "retry: \(retry.rawValue)", code.map { "code: \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}


extension HandRequest {
    package static func since(_ text: String, now: Date = Date(), calendar: Calendar = .current) throws -> Date {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard (2...3).contains(parts.count), !parts.contains(nil),
              let hour = parts[0], let minute = parts[1], (0..<24).contains(hour), (0..<60).contains(minute) else {
            throw HandError("--since needs a time like 12:56 or 12:56:55", code: "invalid_request")
        }
        let second = parts.count == 3 ? parts[2]! : 0
        guard (0..<60).contains(second) else { throw HandError("--since needs a time like 12:56 or 12:56:55", code: "invalid_request") }
        var day = calendar.dateComponents([.year, .month, .day], from: now)
        day.hour = hour; day.minute = minute; day.second = second
        guard let today = calendar.date(from: day) else { throw HandError("--since needs a time like 12:56 or 12:56:55", code: "invalid_request") }
        return today > now ? calendar.date(byAdding: .day, value: -1, to: today) ?? today : today
    }

}
