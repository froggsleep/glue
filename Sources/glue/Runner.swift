import GlueCore
import Foundation

/// Owned by one panel. A request ends at the provider's terminal event;
/// the connection stays open until its settings change or the panel closes.
final class Runner {
    enum Update {
        case session(String)
        case text(String)
        case failed(String)
        case finished
    }

    private typealias JSON = CLIProcess.JSON

    private struct Binding: Equatable {
        let selection: Selection
        let panel: String
        let hands: Bool
        var session: String?
    }

    private final class Turn {
        let update: (Update) -> Void
        var sawText = false
        var input: [JSON] = []
        var turnID: String?

        init(_ update: @escaping (Update) -> Void) { self.update = update }
    }

    private let executable: (String) -> URL?
    private var connection: CLIProcess?
    private var binding: Binding?
    private var turn: Turn?
    // A handshake can start before a user turn exists. Keep its validated
    // thread private until the first send so an unused panel has no session.
    private var pending: (id: Int, method: String)?
    private var preparedThread: String?
    private var requestID = 0
    var isRunning: Bool { turn != nil }

    init(executable: @escaping (String) -> URL? = Runner.locate) {
        self.executable = executable
    }

    deinit { connection?.close() }

    /// Start the process and, for Codex, an empty thread. No user content goes to either CLI here.
    func prepare(selection: Selection, panel: String, hands: Bool, unusedTimeout: TimeInterval = 60) {
        guard !panel.isEmpty, connection == nil, turn == nil else { return }
        let key = Binding(selection: selection, panel: panel, hands: hands, session: nil)
        guard connect(key) == nil, let child = connection else { return }
        if selection.model.provider == .codex { initializeCodex() }
        DispatchQueue.main.asyncAfter(deadline: .now() + unusedTimeout) { [weak self, weak child] in
            guard let self, let child, self.connection === child,
                  self.turn == nil, self.binding?.session == nil else { return }
            self.disconnect()
        }
    }

    private func connect(_ key: Binding) -> String? {
        let name = key.selection.model.provider.binary
        guard let binary = executable(name) else { return "\(name) not found on PATH" }
        do {
            let child = try CLIProcess(binary: binary, arguments: Self.arguments(selection: key.selection, session: key.session, hands: key.hands),
                                       directory: Self.workDirectory, environment: Self.environment(for: key))
            binding = key
            connection = child
            child.onMessage = { [weak self] in self?.receive($0) }
            child.onDisconnect = { [weak self] in self?.fail($0) }
            return nil
        } catch { return error.localizedDescription }
    }

    func run(prompt: String, images: [URL] = [], selection: Selection, session: String?, panel: String,
             hands: Bool, onUpdate: @escaping (Update) -> Void) {
        guard turn == nil else {
            onUpdate(.failed("Wait for the current reply to finish."))
            onUpdate(.finished)
            return
        }
        let key = Binding(selection: selection, panel: panel, hands: hands, session: session)
        if key != binding || connection?.isRunning != true { disconnect() }
        let current = Turn(onUpdate)
        turn = current
        let reuse = connection != nil
        if !reuse, let reason = connect(key) { fail(reason); return }

        switch selection.model.provider {
        case .claude:
            connection?.send(["type": "user", "message": ["role": "user", "content": prompt]])
        case .codex:
            current.input = images.map { ["type": "localImage", "path": $0.path] }
            current.input.append(["type": "text", "text": prompt, "text_elements": []])
            if reuse, let session {
                startCodexTurn(session, selection)
            } else if let id = preparedThread {
                preparedThread = nil
                remember(id)
                startCodexTurn(id, selection)
            } else if pending == nil {
                initializeCodex()
            }
            // Otherwise the in-flight handshake will submit this input once.
        }
    }

    func stop() {
        disconnect()
        finish()
    }

    private func disconnect() {
        connection?.close()
        connection = nil
        binding = nil
        pending = nil
        preparedThread = nil
    }

    private func finish() {
        pending = nil
        let current = turn
        turn = nil
        current?.update(.finished)
    }

    private func fail(_ reason: String) {
        // The last command may already have acted on the window. Only the
        // next explicit user request can reopen the saved conversation.
        disconnect()
        turn?.update(.failed(reason))
        finish()
    }

    private func remember(_ id: String) {
        binding?.session = id
        turn?.update(.session(id))
    }

    private func receive(_ message: JSON) {
        guard let binding else { return }
        switch binding.selection.model.provider {
        case .claude: receiveClaude(message)
        case .codex: receiveCodex(message, binding)
        }
    }

    // MARK: - Claude Code streaming input

    private func receiveClaude(_ message: JSON) {
        guard let turn, !(message["parent_tool_use_id"] is String) else { return }
        if let id = message["session_id"] as? String, !id.isEmpty {
            if let expected = binding?.session, id != expected { fail("Claude opened a different conversation. Glue stopped the request."); return }
            if binding?.session == nil { remember(id) }
        }
        switch message["type"] as? String {
        case "stream_event":
            guard let event = message["event"] as? JSON else { return }
            if let delta = event["delta"] as? JSON, delta["type"] as? String == "text_delta",
               let text = delta["text"] as? String, !text.isEmpty {
                turn.sawText = true
                turn.update(.text(text))
            } else if event["type"] as? String == "content_block_start",
                      (event["content_block"] as? JSON)?["type"] as? String == "text",
                      (event["index"] as? Int ?? 0) > 0, turn.sawText {
                turn.update(.text("\n\n"))
            }
        case "result":
            let result = message["result"] as? String
            if message["is_error"] as? Bool == true || (message["subtype"] as? String)?.hasPrefix("error") == true {
                fail(result ?? (message["errors"] as? [String])?.first ?? "Claude could not finish the request.")
                return
            }
            if !turn.sawText, let result { turn.update(.text(result)) }
            finish()
        default: break
        }
    }

    // MARK: - Codex app-server

    private func initializeCodex() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        request("initialize", ["clientInfo": ["name": "glue", "version": version]])
    }

    private func request(_ method: String, _ params: JSON) {
        requestID += 1
        let id = requestID
        pending = (id, method)
        connection?.send(["id": id, "method": method, "params": params])
        // Bound RPC acknowledgement time, never the length of the model's work.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            if self?.pending?.id == id { self?.fail("Codex didn’t respond within 30 seconds (\(method)).") }
        }
    }

    private func startCodexTurn(_ session: String, _ selection: Selection) {
        guard let turn else { return }
        var params: JSON = ["threadId": session, "input": turn.input, "model": selection.model.model]
        if let effort = selection.effort { params["effort"] = effort }
        request("turn/start", params)
        turn.input = []
    }

    private func receiveCodex(_ message: JSON, _ key: Binding) {
        if let id = message["id"], message["method"] != nil {
            // No interactive approvals: do not leave a server request hanging.
            connection?.send(["id": id, "error": ["code": -32601, "message": "Unsupported request"]])
            return
        }
        if let pending, message["id"] as? Int == pending.id {
            self.pending = nil
            guard let result = message["result"] as? JSON else {
                fail((message["error"] as? JSON)?["message"] as? String ?? "Codex failed to respond to \(pending.method).")
                return
            }
            switch pending.method {
            case "initialize":
                connection?.send(["method": "initialized"])
                var params: JSON = ["model": key.selection.model.model, "cwd": Self.workDirectory.path,
                                    "sandbox": key.hands ? "workspace-write" : "read-only", "approvalPolicy": "never"]
                if let session = key.session {
                    params["threadId"] = session
                    params["excludeTurns"] = true
                }
                request(key.session == nil ? "thread/start" : "thread/resume", params)
            case "thread/start", "thread/resume":
                guard let id = (result["thread"] as? JSON)?["id"] as? String, !id.isEmpty,
                      key.session == nil || id == key.session else { fail("Codex could not open this conversation."); return }
                guard let sandbox = result["sandbox"] as? JSON,
                      sandbox["type"] as? String == (key.hands ? "workspaceWrite" : "readOnly"),
                      sandbox["networkAccess"] as? Bool == key.hands else {
                    fail("Codex could not use this panel’s permissions. Glue did not send your message.")
                    return
                }
                guard turn != nil else {
                    preparedThread = id
                    return
                }
                remember(id)
                startCodexTurn(id, key.selection)
            case "turn/start":
                guard let id = (result["turn"] as? JSON)?["id"] as? String else { fail("Codex did not confirm the new request."); return }
                turn?.turnID = id
            default: break
            }
            return
        }
        guard let turn, let id = turn.turnID, let params = message["params"] as? JSON,
              params["threadId"] as? String == key.session else { return }
        switch message["method"] as? String {
        case "item/completed":
            guard params["turnId"] as? String == id, let item = params["item"] as? JSON,
                  item["type"] as? String == "agentMessage", let text = item["text"] as? String else { return }
            turn.update(.text(text + "\n\n"))
        case "turn/completed":
            guard let completed = params["turn"] as? JSON, completed["id"] as? String == id else { return }
            if completed["status"] as? String == "completed" {
                finish()
            } else {
                fail((completed["error"] as? JSON)?["message"] as? String ?? "Codex did not finish the request.")
            }
        case "error":
            if params["turnId"] as? String == id, params["willRetry"] as? Bool == false {
                fail((params["error"] as? JSON)?["message"] as? String ?? "Codex could not complete the request.")
            }
        default: break
        }
    }

    // MARK: - Command lines

    static func arguments(selection: Selection, session: String?, hands: Bool) -> [String] {
        switch selection.model.provider {
        case .claude:
            var args = ["-p", "--input-format", "stream-json",
                        "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                        // --tools without strict MCP config inlines every MCP schema (208k tokens measured).
                        "--strict-mcp-config", "--tools", hands ? "Bash,Read" : "Read"]
            if selection.model.model != "default" { args.insert(contentsOf: ["--model", selection.model.model], at: 1) }
            if hands { args += ["--allowedTools", "Bash(glue:*)", "--allowedTools", "Bash(\(Hands.commandPath):*)"] }
            if let effort = selection.effort { args += ["--effort", effort] }
            if let session { args += ["--resume", session] }
            return args
        case .codex:
            // Only a hands-enabled panel may reach glue over loopback TCP.
            // Disable the ChatGPT app's separate computer-use notification hook.
            var args = ["app-server", "--stdio", "-c", hands ? "sandbox_mode=\"workspace-write\"" : "sandbox_mode=\"read-only\"",
                        "-c", "notify=[]"]
            if hands { args += ["-c", "sandbox_workspace_write.network_access=true"] }
            if let effort = selection.effort { args += ["-c", "model_reasoning_effort=\"\(effort)\""] }
            return args
        }
    }

    private static func environment(for key: Binding) -> [String: String] {
        var env = cliEnvironment
        env["GLUE_PANEL"] = key.panel
        env["GLUE_AGENT"] = HandActor.panel(key.selection.model.display)
        env["GLUE_PANEL_READER"] = env["GLUE_AGENT"]
        return env
    }

    static var cliEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ([URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent().path] + searchPath + [env["PATH"] ?? ""]).joined(separator: ":")
        return env
    }

    // MARK: - Environment

    /// Apps opened from Finder get a bare PATH; look where the CLIs are usually installed.
    private static let searchPath: [String] = {
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin"]
    }()

    static func locate(_ name: String) -> URL? {
        let fm = FileManager.default
        let dirs = searchPath + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return dirs.lazy.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// Screenshots live under the working directory so claude's Read tool can open them.
    static let captures: URL = {
        let dir = workDirectory.appendingPathComponent("captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Where the agent runs and where the files it makes land; the sandbox lets it write here only.
    static let workDirectory: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("glue/work", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}
