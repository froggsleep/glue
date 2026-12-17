import Foundation

/// The wire format between an agent and a `GlueSession` in another host.
///
/// glue owns this format. A host app forwards the request bytes to `GlueSession.handle`
/// and the response bytes back without reading them, so an agent, the relay and the host never
/// depend on one another's versions: only on `GlueProtocol.version` and `capabilities`.
///
/// A request carries the same words as the glue CLI after `glue`, for example
/// `["click", "12", "--double"]`. See docs/protocol.md.
public enum GlueProtocol {
    /// Raised when a field changes meaning or a required field is added.
    /// Adding an optional field or a command does not raise it; `capabilities` lists commands.
    public static let version = 1
    /// Versions this build answers. A request outside it is refused with `unsupported_protocol`.
    public static let supported: ClosedRange<Int> = 1...1

    public struct Request: Codable, Sendable, Equatable {
        public var version: Int
        /// Chosen by the caller and returned unchanged, so a relay can pair replies with requests.
        public var id: String
        public var args: [String]
        /// Stops the running request with this `id` instead of starting one. `args` stays empty.
        public var stop: Bool

        public init(version: Int = GlueProtocol.version, id: String, args: [String] = [], stop: Bool = false) {
            self.version = version; self.id = id; self.args = args; self.stop = stop
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(Int.self, forKey: .version)
            id = try c.decode(String.self, forKey: .id)
            args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
            stop = try c.decodeIfPresent(Bool.self, forKey: .stop) ?? false
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(version, forKey: .version)
            try c.encode(id, forKey: .id)
            if stop { try c.encode(true, forKey: .stop) } else { try c.encode(args, forKey: .args) }
        }

        private enum CodingKeys: String, CodingKey { case version = "protocol", id, args, stop }
    }

    /// A file the reply names, sent along because the caller may be on another machine.
    public struct File: Codable, Sendable, Equatable {
        /// The path as it appears in `text`.
        public let path: String
        public let type: String
        public let base64: String
    }

    public struct Response: Codable, Sendable, Equatable {
        public var version: Int
        public var id: String
        public var ok: Bool
        public var text: String?
        public var error: String?
        /// For commands that act: `not_delivered`, `delivered_unverified` or `delivered_verified`.
        public var delivery: String?
        /// `safe` only when nothing reached the app or the command only reads.
        public var retry: String?
        /// The kind of failure, for branching without parsing `error`.
        public var code: String?
        /// Captures named in `text`, with their bytes.
        public var files: [File]?

        public init(id: String, ok: Bool, text: String? = nil, error: String? = nil,
                    delivery: String? = nil, retry: String? = nil, code: String? = nil, files: [File]? = nil) {
            version = GlueProtocol.version
            self.id = id; self.ok = ok; self.text = text; self.error = error
            self.delivery = delivery; self.retry = retry; self.code = code; self.files = files
        }

        private enum CodingKeys: String, CodingKey { case version = "protocol", id, ok, text, error, delivery, retry, code, files }
    }

    public struct Command: Codable, Sendable, Equatable {
        public let name: String
        public let flags: [String]
        /// Changes the window, so it needs the host's action grant and reports `delivery`.
        public let acts: Bool
    }

    /// What a host announces when it connects. An agent picks commands from this list
    /// instead of reading the host's or glue's version.
    public struct Capabilities: Codable, Sendable, Equatable {
        public let version: Int
        public let supported: [Int]
        public let commands: [Command]

        private enum CodingKeys: String, CodingKey { case version = "protocol", supported, commands }
    }

    /// The commands a session runs. App-only commands (`windows`, `attach`, `chat`…) are absent:
    /// the host binds its window itself and keeps its own conversation.
    public static let capabilities = Capabilities(
        version: version, supported: Array(supported),
        commands: HandRequest.flagsByCommand.keys
            .filter { !HandRequest.appCommands.contains($0) }
            .sorted()
            .map { Command(name: $0, flags: (HandRequest.flagsByCommand[$0] ?? []).sorted(), acts: Hands.reportsDelivery($0)) })

    public static func capabilitiesJSON() -> Data { encode(capabilities) }

    static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Every field is a string, number, bool or array of them, so encoding cannot fail.
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    /// Refusals decided before the session sees the request.
    static func refusal(for request: Request) -> Response? {
        guard supported.contains(request.version) else {
            return Response(id: request.id, ok: false,
                            error: "protocol \(request.version) is not supported; this glue answers \(supported.lowerBound)...\(supported.upperBound)",
                            retry: "safe", code: "unsupported_protocol")
        }
        // A request that does not parse is left to the session, which names what is wrong with it.
        guard let parsed = try? HandRequest.parse(request.args) else { return nil }
        guard capabilities.commands.contains(where: { $0.name == parsed.command }) else {
            let hint = parsed.command == "windows" ? ". This session is limited to its attached window. Use glue state" : ""
            return Response(id: request.id, ok: false, error: "glue does not run \(parsed.command) for a host" + hint,
                            retry: "safe", code: "unsupported_command")
        }
        // The session has one window, and the host says who asked.
        for (flag, value) in [("--window", parsed.window), ("--app", parsed.app), ("--as", parsed.actor)] where value != nil {
            return Response(id: request.id, ok: false, error: "\(flag) has no meaning for a host's session",
                            retry: "safe", code: "invalid_request")
        }
        return nil
    }

    /// Captures in `directory` whose names appear in `text`. Matching by name holds whether
    /// the text spells the path through /var or /private/var.
    static func files(named text: String?, in directory: URL) -> [File]? {
        guard let text, text.contains(".png"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        let found = names.filter { $0.hasSuffix(".png") && text.contains($0) }.sorted().compactMap { name -> File? in
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url) else { return nil }
            return File(path: url.path, type: "image/png", base64: data.base64EncodedString())
        }
        return found.isEmpty ? nil : found
    }
}

extension GlueSession {
    /// Runs one wire request on this session's window and returns the wire response.
    /// `actor` names who asked (the relay knows; the request body does not say).
    public func handle(_ request: GlueProtocol.Request, actor: String? = nil) async -> GlueProtocol.Response {
        let started = Date()
        func logged(_ response: GlueProtocol.Response, as words: [String]) -> GlueProtocol.Response {
            _ = log(Result(ok: response.ok, text: response.text, error: response.error, delivery: response.delivery,
                           retry: response.retry, code: response.code),
                    arguments: words, actor: actor, wireID: request.id, started: started)
            return response
        }
        if request.stop {
            guard GlueProtocol.supported.contains(request.version) else { return logged(GlueProtocol.refusal(for: request)!, as: ["stop"]) }
            guard request.args.isEmpty else {
                return logged(GlueProtocol.Response(id: request.id, ok: false, error: "a stop request carries no args",
                                                    retry: "safe", code: "invalid_request"), as: ["stop"])
            }
            guard runningWireID == request.id else {
                return logged(GlueProtocol.Response(id: request.id, ok: false, error: "no running request has this id",
                                                    retry: "safe", code: "not_running"), as: ["stop"])
            }
            await stop()
            return logged(GlueProtocol.Response(id: request.id, ok: true, text: "stopped"), as: ["stop"])
        }
        // Help describes only host commands and needs no attached window.
        if GlueProtocol.supported.contains(request.version), [["help"], ["--help"], ["-h"]].contains(request.args) {
            return logged(GlueProtocol.Response(id: request.id, ok: true, text: Hands.commands), as: ["help"])
        }
        if let refusal = GlueProtocol.refusal(for: request) { return logged(refusal, as: request.args) }
        // A request that arrives while another runs is answered `busy` by the session and never owns the id.
        let owns = runningWireID == nil
        if owns { runningWireID = request.id }
        let result = await perform(request.args, actor: actor, wireID: request.id)
        if owns { runningWireID = nil }
        return GlueProtocol.Response(id: request.id, ok: result.ok, text: result.text, error: result.error,
                                     delivery: result.delivery, retry: result.retry, code: result.code,
                                     files: GlueProtocol.files(named: result.text, in: captureDirectory))
    }

    /// Bytes in, bytes out, for a host that relays without reading. Never throws:
    /// a body that does not decode gets a response with `code: invalid_request`.
    public func handle(_ body: Data, actor: String? = nil) async -> Data {
        guard let request = try? JSONDecoder().decode(GlueProtocol.Request.self, from: body) else {
            let id = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["id"] as? String ?? ""
            let response = GlueProtocol.Response(id: id, ok: false, error: "the request is not a glue protocol request",
                                                 retry: "safe", code: "invalid_request")
            // Never persist the undecodable body itself.
            _ = log(Result(ok: false, text: nil, error: response.error, retry: "safe", code: "invalid_request"),
                    arguments: [], actor: actor, wireID: id.isEmpty ? nil : id, started: Date())
            return GlueProtocol.encode(response)
        }
        return GlueProtocol.encode(await handle(request, actor: actor))
    }
}
