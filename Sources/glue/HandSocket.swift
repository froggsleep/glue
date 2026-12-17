import GlueCore
import AppKit
/// One newline-delimited request and reply over loopback TCP. A Unix socket would be tidier, but the
/// sandbox codex runs its commands in blocks those outright while allowing localhost; the port and a
/// per-launch token live in a file only this user can read.
enum HandSocket {
    static let portFile = ProcessInfo.processInfo.environment["GLUE_TEST_HAND_PORT_FILE"]
        ?? NSHomeDirectory() + "/Library/Application Support/glue/hand.port"
    static let maxBytes = 1_048_576
    // Replies include structured window evidence; requests retain the smaller bound.
    static let maxReplyBytes = 16 * maxBytes

    struct Endpoint {
        let port: UInt16
        let token: String
    }

    static func protocolRefusal(client: HandVersion?, server: HandVersion) -> HandReply? {
        guard let client, client.protocolVersion != server.protocolVersion else { return nil }
        return HandReply(error: "Running \(server.label) uses protocol \(server.protocolVersion). CLI \(client.label) uses protocol \(client.protocolVersion). Quit and reopen glue.",
                         code: "protocol_mismatch").delivered(.notDelivered)
    }

    static func readEndpoint() -> Endpoint? {
        guard let text = try? String(contentsOfFile: portFile, encoding: .utf8) else { return nil }
        let parts = text.split(separator: " ", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 2, let port = UInt16(parts[0]), !parts[1].isEmpty else { return nil }
        return Endpoint(port: port, token: parts[1])
    }

    static func address<T>(port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) rethrows -> T {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    static func configure(_ fd: Int32) {
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func readLine(_ fd: Int32, limit: Int = maxBytes) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= limit {
            let count = recv(fd, &buffer, min(buffer.count, limit + 1 - data.count), 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw HandError("the hands connection closed before replying") }
            data.append(contentsOf: buffer.prefix(count))
            if let end = data.firstIndex(of: 10) { return Data(data[..<end]) }
        }
        throw HandError("the hands message is too large")
    }

    static func write<T: Encodable>(_ value: T, to fd: Int32) throws {
        var data = try JSONEncoder().encode(value)
        data.append(10)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw HandError("could not send the hands message") }
                offset += count
            }
        }
    }
}

enum HandClient {
    // --as labels the audit trail. A panel's numbered snapshot still belongs
    // to the reader that received the prompt, even when a tool changes its label.
    static func identify(_ request: inout HandRequest, environment: [String: String]) {
        request.actor = HandActor.resolve(explicit: request.actor, environment: environment)
        request.fromPanel = false
        if !request.panel.isEmpty, request.panel == environment["GLUE_PANEL"],
           let reader = environment["GLUE_PANEL_READER"], !reader.isEmpty {
            request.fromPanel = true
            if request.reader == nil { request.reader = reader }
            request.preparePanelText(environment["GLUE_LITERAL_TEXT"] != "1")
        }
    }

    static func run(_ arguments: [String]) -> Int32 {
        var info = HandRequest.ParseInfo()
        do {
            var request = try HandRequest.parse(arguments, info: &info)
            try request.validate(buttonLabels: true)
            if request.command == "do" {
                _ = try HandStep.plan(request.args, foreground: true, panelExtensions: true)
            }
            if request.command == "help" {
                print(try request.args.first.map(HandHelp.topic) ?? HandHelp.overview)
                return 0
            }
            if request.command == "version" {
                print(version())
                return 0
            }
            if request.command == "skill" {
                FileHandle.standardOutput.write(try skill())
                return 0
            }
            if request.command == "report" {
                print(try HandReport.output(request) { NSWorkspace.shared.open($0) })
                return 0
            }
            identify(&request, environment: ProcessInfo.processInfo.environment)
            if request.command == "log" {
                let count = request.args.first.flatMap(Int.init) ?? (request.args.isEmpty ? 20 : -1)
                for line in try HandLog.read(count: count) {
                    print(request.flags["json"] == true ? line : try HandLog.format(line))
                }
                return 0
            }
            guard let endpoint = HandSocket.readEndpoint() else {
                notRunning(json: request.flags["json"] == true)
                return 2
            }
            request.token = endpoint.token
            request.client = current
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw HandError("could not open a socket") }
            defer { Darwin.close(fd) }
            HandSocket.configure(fd)
            let connected = HandSocket.address(port: endpoint.port) { connect(fd, $0, $1) }
            guard connected == 0 else {
                if errno == ECONNREFUSED {
                    notRunning(json: request.flags["json"] == true)
                    return 2
                }
                throw HandError("could not connect to glue: \(String(cString: strerror(errno)))")
            }
            try HandSocket.write(request, to: fd)
            let reply = try readReply(fd, warn: writeError)
            if request.flags["json"] == true {
                // A read prints its own object; an action, or any failure, prints the reply envelope so `code` stays readable.
                if reply.ok, !Hands.reportsDelivery(request.command) { print(reply.text ?? "{}"); return 0 }
                print(String(decoding: try envelope(reply, command: request.command), as: UTF8.self))
                return reply.ok ? 0 : 1
            }
            if reply.ok { print(reply.text ?? ""); return 0 }
            writeError((reply.error ?? "the hands request failed") + (reply.deliveryLine.map { "\n" + $0 } ?? ""))
        } catch {
            // Errors raised before glue answers (parsing, connecting) still owe a --json caller an object.
            var reply = HandReply(error: error.localizedDescription, code: (error as? HandError)?.code ?? "failed")
            if reply.code == "invalid_request", Hands.reportsDelivery(info.command) {
                reply = reply.delivered(.notDelivered)
            }
            if info.json, let data = try? envelope(reply, command: info.command) {
                print(String(decoding: data, as: UTF8.self))
                return 1
            }
            writeError(error.localizedDescription + (reply.deliveryLine.map { "\n" + $0 } ?? ""))
        }
        return 1
    }

    /// `--json` on an acting command: the reply with its delivery fields, keys sorted so it diffs cleanly.
    private static func notRunning(json: Bool) {
        guard json, let data = try? envelope(HandReply(error: "glue is not running", code: "not_running"), command: "") else {
            writeError("glue is not running"); return
        }
        print(String(decoding: data, as: UTF8.self))
    }

    static func envelope(_ reply: HandReply, command: String) throws -> Data {
        struct Envelope: Encodable {
            let ok: Bool, command: String
            let text: String?, error: String?, delivery: String?, retry: String?, code: String?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Envelope(ok: reply.ok, command: command, text: reply.text, error: reply.error,
                                           delivery: reply.delivery?.rawValue, retry: reply.retry?.rawValue, code: reply.code))
    }

    static let current = identity(executable: Bundle.main.executableURL)

    static func readReply(_ fd: Int32, warn: (String) -> Void) throws -> HandReply {
        let data = try HandSocket.readLine(fd, limit: HandSocket.maxReplyBytes)
        let reply = try JSONDecoder().decode(HandReply.self, from: data)
        if let server = reply.server, let refusal = HandSocket.protocolRefusal(client: current, server: server) {
            return refusal
        }
        if reply.server != current {
            let running = reply.server.map { "\($0.label) is running" } ?? "An older glue app is running"
            warn("\(running), but this command comes from \(current.label). If you just updated, quit and reopen glue.")
        }
        return reply
    }

    static func version(executable: URL? = Bundle.main.executableURL) -> String {
        identity(executable: executable).label
    }

    private static func identity(executable: URL?) -> HandVersion {
        let plist = executable?.resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Info.plist")
        let info = plist.flatMap { try? Data(contentsOf: $0) }.flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        return identity(info: info)
    }

    static func version(info: [String: Any]?) -> String {
        identity(info: info).label
    }

    private static func identity(info: [String: Any]?) -> HandVersion {
        guard let version = info?["CFBundleShortVersionString"] as? String,
              let build = info?["CFBundleVersion"] as? String else { return HandVersion(version: "dev", build: "") }
        return HandVersion(version: version, build: build)
    }

    /// Read only this executable’s bundled skill, never a possibly mismatched checkout copy.
    static func skill(executable: URL? = Bundle.main.executableURL) throws -> Data {
        let resources = executable?.resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/SKILL.md")
        guard let resources, let data = try? Data(contentsOf: resources) else {
            throw HandError("the bundled glue skill is missing; rebuild or reinstall glue.app")
        }
        return data
    }

    private static func writeError(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}

/// Socket I/O stays off the main thread; the handler does all AX work on it.
final class HandServer {
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "glue.hands.socket")
    private let handler: (HandRequest, @escaping (HandReply) -> Void) -> Void

    init(handler: @escaping (HandRequest, @escaping (HandReply) -> Void) -> Void) { self.handler = handler }

    private let token = UUID().uuidString
    private let version = HandClient.current

    func start() throws {
        let directory = URL(fileURLWithPath: HandSocket.portFile).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Another running copy keeps its port; do not take the file from under it.
        if let existing = HandSocket.readEndpoint() {
            let probe = socket(AF_INET, SOCK_STREAM, 0)
            if probe >= 0 {
                let connected = HandSocket.address(port: existing.port) { connect(probe, $0, $1) }
                Darwin.close(probe)
                guard connected != 0 else { throw HandError("another glue app is already serving hands") }
            }
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HandError("could not open the hands socket") }
        HandSocket.configure(fd)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bound = sockaddr_in()
        guard HandSocket.address(port: 0, { bind(fd, $0, $1) }) == 0, listen(fd, 16) == 0,
              withUnsafeMutablePointer(to: &bound, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }) == 0 else {
            Darwin.close(fd)
            throw HandError("could not listen on the hands socket")
        }
        let port = UInt16(bigEndian: bound.sin_port)
        try "\(port) \(token)\n".write(toFile: HandSocket.portFile, atomically: true, encoding: .utf8)
        chmod(HandSocket.portFile, 0o600)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            while let self {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { break }
                HandSocket.configure(client)
                DispatchQueue.global(qos: .userInitiated).async { self.receive(client) }
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        self.source = source
        source.resume()
    }

    func stop() {
        guard let source else { return }
        self.source = nil
        source.cancel()
        unlink(HandSocket.portFile)
    }

    private func receive(_ fd: Int32) {
        // An accepted socket inherits the listener's non-blocking flag; reads here must block.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let reply: (HandReply) -> Void = { [version] value in
            DispatchQueue.global(qos: .userInitiated).async {
                var response = value
                response.server = version
                try? HandSocket.write(response, to: fd)
                HandTiming.mark("socket_write_finished")
                Darwin.close(fd)
            }
        }
        let started = Date()
        var decoded: HandRequest?
        do {
            var request = try JSONDecoder().decode(HandRequest.self, from: HandSocket.readLine(fd))
            decoded = request
            guard request.token == token else { throw HandError("the hands token does not match; is glue running twice?") }
            HandTiming.mark("server_received_" + request.command)
            let audit = HandAudit(request, started: started, host: "glue")
            if let refusal = HandSocket.protocolRefusal(client: request.client, server: version) {
                audit.finish(refusal)
                reply(refusal)
                return
            }
            request.audit = audit
            DispatchQueue.main.async {
                HandTiming.mark("main_dispatch_" + request.command)
                self.handler(request) { value in
                    HandTiming.mark("handler_reply_" + request.command)
                    let value = value.settled(acting: Hands.reportsDelivery(request.command))
                    audit.finish(value)
                    var response = value
                    response.windowFrame = nil
                    response.publicText = nil
                    response.diagnostics = nil
                    reply(response)
                }
            }
        } catch {
            let acting = decoded.map { Hands.reportsDelivery($0.command) } ?? false
            let value = HandReply(error: decoded == nil ? "invalid hands request" : error.localizedDescription, code: "invalid_request", cause: error)
                .settled(acting: acting)
            // Never persist undecodable payloads (which may contain credentials or the token).
            HandAudit(decoded ?? HandRequest(command: "invalid"), started: started, host: "glue").finish(value)
            reply(HandReply(error: error.localizedDescription, code: "invalid_request").settled(acting: acting))
        }
    }
}
