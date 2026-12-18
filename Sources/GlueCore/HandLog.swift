import AppKit

package struct HandLogRecord: Codable {
    package var timestamp: String
    package var actor: String
    package var callerPID: Int32?
    package var panelID: String
    package var appName: String?
    package var bundleID: String?
    package var targetPID: Int32?
    package var windowTitle: String?
    package var command: String
    package var args: [String]
    package var flags: [String: Bool]
    package var window: String?
    package var app: String?
    package var outcome: String
    package var delivery: String?
    package var retry: String?
    package var code: String?
    package var reply: String
    package var replyOriginalLength: Int
    package var durationMS: Double
    package var version: String?
    package var engine: String?
    package var diagnostics: HandDiagnostics?
    package var stepIndex: Int?
    package var requestID: String
    /// Which front door the request came through: `glue` for the glue app's socket, or the
    /// `GlueSession.hostName` of an embedding app. One format for every host.
    package var host: String?
    /// The machine that ran it, so logs gathered from several Macs stay apart.
    package var machine: String?
    /// The wire request `id` (glue protocol), to line a record up with the relay and the agent's turn.
    package var wireID: String?
    /// `human` records only: `input` when the person's keyboard or mouse reached the app just before
    /// the change, `unknown` when Input Monitoring is off and only the timing says it was not glue.
    package var evidence: String?
    /// `human` records only: the agent request the change followed, and how long after it ended.
    package var afterRequestID: String?
    package var afterWireID: String?
    package var afterMS: Double?

    package init(request: HandRequest, reply: HandReply, started: Date, ended: Date = Date(),
         secrets: [String] = [], requestID: String = UUID().uuidString, stepIndex: Int? = nil) {
        func clean(_ text: String) -> String { HandLog.redact(text, secrets: secrets + [request.token].filter { !$0.isEmpty }) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = HandLog.timeZone
        timestamp = formatter.string(from: started)
        actor = clean(request.actor ?? "unknown")
        callerPID = request.callerPID
        panelID = clean(request.panel)
        command = clean(request.command)
        if request.command == "do" {
            args = (try? HandStep.parse(request.args))?.map { step in
                step.words.map { HandState.quote(clean($0)) }.joined(separator: " ")
            } ?? ["[unparsed actions omitted]"]
        } else { args = request.args.map(clean) }
        flags = request.flags.reduce(into: [:]) { $0[clean($1.key)] = $1.value }
        window = request.window.map(clean)
        app = request.app.map(clean)
        outcome = reply.ok ? "ok" : "error"
        delivery = reply.delivery?.rawValue
        retry = reply.retry?.rawValue
        code = reply.code
        let original = reply.text ?? reply.error ?? ""
        replyOriginalLength = original.count
        self.reply = String(clean(original).prefix(4096))
        durationMS = max(0, ended.timeIntervalSince(started) * 1000)
        let info = Bundle.main.infoDictionary ?? [:]
        version = (info["CFBundleShortVersionString"] as? String).map {
            $0 + ((info["CFBundleVersion"] as? String).map { " (\($0))" } ?? "")
        }
        self.requestID = requestID
        self.stepIndex = stepIndex
        diagnostics = reply.diagnostics
        if !reply.ok {
            if diagnostics == nil { diagnostics = HandDiagnostics() }
            diagnostics?.failure(reply)
        }
    }
}

/// Mutable only on the request's execution thread; immutable snapshots go to the writer queue.
package final class HandAudit {
    package let request: HandRequest
    package let started: Date
    package let id = UUID().uuidString
    private var privateText: [String: Bool] = [:]
    private var confirmedSecrets: Set<String> = []
    private var panelID: String?
    private var appName: String?
    private var bundleID: String?
    private var targetPID: Int32?
    private var windowTitle: String?
    package let host: String?
    package let wireID: String?
    package var engine: GlueEngine?
    private var application: NSRunningApplication?
    package var details = HandDiagnostics()
    var before, after: HandState?
    var control: AXUIElement?
    var publicText = false
    private var failedStep = false

    func read(_ state: HandState, elapsed: TimeInterval) {
        details.elements = state.entries.count
        details.complete = !state.cutShort && !state.partial && state.omitted == 0
        details.readMS = Int(elapsed * 1000)
        let window = state.sourceNodes.first?.attributes
        details.windowRole = window?.role
        details.windowSubrole = window?[kAXSubroleAttribute] as? String
        details.minimized = window?[kAXMinimizedAttribute] as? Bool
        details.fullScreen = window?["AXFullScreen"] as? Bool
        if before != nil { after = state }
        else { before = state }
    }

    func beginStep() {
        let foreground = details.foreground
        details = HandDiagnostics()
        details.foreground = foreground
        before = nil
        after = nil
        control = nil
        publicText = false
        HandInput.counter.resetRoutes()
    }

    package init(_ request: HandRequest, started: Date = Date(), host: String? = nil, wireID: String? = nil) {
        self.request = request
        self.started = started
        self.host = host
        self.wireID = wireID
        func reserve(_ request: HandRequest) {
            if let text = Self.input(request) { privateText[text] = true }
        }
        reserve(request)
        if request.command == "do" {
            if let steps = try? HandStep.parse(request.args) {
                for step in steps {
                    if let action = try? HandRequest.parse(step.words) { reserve(action) }
                    else {
                        privateText[step.source] = true
                        for word in step.words { privateText[word] = true }
                    }
                }
            } else {
                for argument in request.args { privateText[argument] = true }
            }
        }
    }

    package static func input(_ request: HandRequest) -> String? {
        if request.command == "type" { return request.args.last }
        if request.command == "set", request.args.count > 1 { return request.args[1] }
        return nil
    }

    package func privacy(_ request: HandRequest, secure: Bool) {
        guard let text = Self.input(request) else { return }
        if secure { confirmedSecrets.insert(text) }
        privateText[text] = secure || confirmedSecrets.contains(text)
        publicText = privateText[text] == false
    }

    package var secrets: [String] { privateText.filter(\.value).map(\.key) + [request.token].filter { !$0.isEmpty } }
    package func clean(_ text: String) -> String { HandLog.redact(text, secrets: secrets) }

    package func target(_ attachment: any HandAttachment) {
        panelID = attachment.id.uuidString
        guard let target = attachment.target else { return }
        appName = target.appName
        application = NSRunningApplication(processIdentifier: target.pid)
        bundleID = application?.bundleIdentifier
        targetPID = target.pid
        windowTitle = target.currentTitle
    }

    package func finish(_ reply: HandReply, step: HandRequest? = nil, index: Int? = nil, started: Date? = nil, ended: Date = Date()) {
        let request = step ?? self.request
        let started = started ?? self.started
        let secrets = self.secrets, id = self.id
        let panelID = self.panelID ?? self.request.panel
        let appName = self.appName, bundleID = self.bundleID, targetPID = self.targetPID, windowTitle = self.windowTitle
        let host = self.host, wireID = self.wireID, engine = self.engine
        let application = self.application
        let before = self.before, after = self.after, control = self.control
        let publicText = self.publicText, panel = self.request.fromPanel
        var details = reply.diagnostics ?? self.details
        details.foreground = self.details.foreground
        details.panel = panel
        if step != nil { failedStep = !reply.ok }
        if step == nil && failedStep { details.batchStepFailed = true }
        if Thread.isMainThread {
            let screens = NSScreen.screens
            details.displays = screens.count
            if let frame = (before ?? after)?.sourceWindow {
                details.window(frame, screens: screens)
            } else if let f = reply.windowFrame, f.count == 4 {
                details.window(CGRect(x: f[0], y: f[1], width: f[2], height: f[3]), screens: screens)
            }
        }
        let snapshot = details
        HandLog.append {
            var details = snapshot
            details.environment(app: application)
            if let before, let control { details.control(control, in: before) }
            if let before, let after { details.changes(from: before, to: after) }
            details.arguments(request, publicText: (reply.publicText ?? publicText) && reply.code != "secure_field")
            if !reply.ok { details.failure(reply) }
            func clean(_ text: String) -> String { HandLog.redact(text, secrets: secrets) }
            var record = HandLogRecord(request: request, reply: reply, started: started, ended: ended,
                                       secrets: secrets, requestID: id, stepIndex: index)
            record.diagnostics = details
            // The panel's UUID and the app's name and bundle ID come from glue and macOS, never from
            // typed text. Redacting a short secret inside them only mangled the name and showed
            // where the secret's letters sit, as in "ManyFi[secret: 1 chars]ture".
            record.panelID = UUID(uuidString: panelID) == nil ? clean(panelID) : panelID
            record.appName = appName
            record.bundleID = bundleID
            record.targetPID = targetPID
            record.windowTitle = windowTitle.map(clean)
            record.host = host
            record.engine = engine?.rawValue
            record.machine = HandLog.machine
            record.wireID = wireID.map(clean)
            return record
        }
    }
}

package enum HandLog {
    /// Local, so times and day files read the way the user lived them; tests pin it.
    package static var timeZone = TimeZone.current
    /// Both test targets share this default for reads and writes, including release builds.
    package static var directory: URL = {
        if Bundle.allBundles.contains(where: { $0.bundleURL.pathExtension == "xctest" }) {
            return FileManager.default.temporaryDirectory.appendingPathComponent("glue-log-\(UUID().uuidString)")
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/glue")
    }()
    /// The kernel host name. `ProcessInfo.hostName` can resolve the name over the network,
    /// which makes macOS ask for Local Network access on first launch.
    package static let machine: String = {
        var name = [CChar](repeating: 0, count: 256)
        guard gethostname(&name, name.count) == 0 else { return "mac" }
        return String(cString: name).replacingOccurrences(of: ".local", with: "")
    }()
    private static let queue = DispatchQueue(label: "glue.hands.log", qos: .utility)

    package static func secret(_ text: String) -> String { "[secret: \(text.count) chars]" }
    package static func redact(_ text: String, secrets: [String]) -> String {
        if text.isEmpty, secrets.contains("") { return secret("") }
        var replacements: [String: String] = [:]
        for value in secrets where !value.isEmpty {
            replacements[value] = secret(value)
            replacements[String(HandState.quote(value).dropFirst().dropLast())] = secret(value)
        }
        guard !replacements.isEmpty else { return text }
        let pattern = #"\[secret: \d+ chars\]|"# + replacements.keys.sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let result = NSMutableString(string: text)
        // Match the original once, so a short secret cannot corrupt a redaction marker.
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let value = (text as NSString).substring(with: match.range)
            result.replaceCharacters(in: match.range, with: replacements[value] ?? value)
        }
        return result as String
    }

    package static func append(_ record: @escaping () -> HandLogRecord) {
        let directory = directory
        queue.async {
            // Best effort: full disks and permissions must not affect hands.
            try? write(record(), directory: directory)
        }
    }

    /// Waits for queued records to reach disk (tests, and hosts reading back what they just wrote).
    package static func flush() { queue.sync {} }

    package static func write(_ record: HandLogRecord, directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The filename takes the timestamp's local date, so a day's file matches the user's day.
        let url = directory.appendingPathComponent("actions-\(record.timestamp.prefix(10)).jsonl")
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw HandError("could not open action log") }
        defer { Darwin.close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw HandError("could not secure action log") }
        var data = try JSONEncoder().encode(record)
        data.append(10)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw HandError("could not append action log") }
                offset += count
            }
        }
    }

    package static func read(count: Int, directory: URL = directory, now: Date = Date()) throws -> [String] {
        guard count > 0 else { return [] }
        var result: [String] = []
        try scan(directory: directory, now: now) { _, line in
            result.append(String(decoding: line, as: UTF8.self))
            return result.count < count
        }
        return result.reversed()
    }

    /// Visit complete records newest first until the caller returns false.
    package static func scan(directory: URL = directory, now: Date = Date(),
                             _ visit: (HandLogRecord, Data) -> Bool) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let local = ISO8601DateFormatter()
        local.timeZone = timeZone
        let today = String(local.string(from: now).prefix(10))
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("actions-") && $0.pathExtension == "jsonl" && $0.lastPathComponent <= "actions-\(today).jsonl" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        let decoder = JSONDecoder()
        for file in files {
            // Scan backwards in chunks: reading twenty records should not load a day's whole log.
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var offset = try handle.seekToEnd()
            var tail = Data()
            while offset > 0 {
                let size = min(offset, 65536)
                offset -= size
                try handle.seek(toOffset: offset)
                tail.insert(contentsOf: try handle.read(upToCount: Int(size)) ?? Data(), at: 0)
                let chunks = tail.split(separator: 10, omittingEmptySubsequences: false)
                // Discard a partial first/last record, including an append currently in progress.
                let complete = chunks.dropLast().dropFirst(offset > 0 ? 1 : 0)
                for line in complete.reversed() {
                    guard let record = try? decoder.decode(HandLogRecord.self, from: line) else { continue }
                    if !visit(record, line) { return }
                }
                // Carry only the split line (including its terminator) into the next chunk.
                if let end = tail.firstIndex(of: 10) { tail = Data(tail[...end]) }
            }
        }
    }

    package static func format(_ line: String) throws -> String {
        let record = try JSONDecoder().decode(HandLogRecord.self, from: Data(line.utf8))
        func oneLine(_ text: String) -> String {
            text.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\t", with: "\\t")
        }
        let time = String(record.timestamp.dropFirst(11).prefix(12))
        let args = record.args.map { $0.contains(where: \.isWhitespace) ? HandState.quote(oneLine($0)) : oneLine($0) }
        let command = ([record.command] + args + record.flags.filter(\.value).keys.sorted().map { "--" + $0 }).joined(separator: " ")
        // The glue app's own records read as before; other hosts say where they came from.
        let host = record.host.flatMap { $0 == "glue" ? nil : " (\(oneLine($0)))" } ?? ""
        return "\(time) · \(oneLine(record.actor))\(host) · \(oneLine(record.appName ?? "—")) — \(oneLine(record.windowTitle ?? "—")) · \(command) · \(record.outcome)"
    }
}
