#if GLUE_RUST
import AppKit
import GlueBridge

extension HandRequest {
    // Selection and authentication belong to the socket. Keep literals such as
    // "--pointer" after the delimiter so model text cannot change permissions.
    var rustArguments: [String] {
        var words = [command]
        for flag in flags.keys.sorted() where flags[flag] == true { words.append("--" + flag) }
        if let stateToken { words += stateToken.hasPrefix("--") ? ["--state-token=" + stateToken] : ["--state-token", stateToken] }
        if let from { words += ["--from", String(from)] }
        return words + ["--"] + args
    }
}

// All operations hold a strong reference until the worker returns. gc_cancel
// interrupts work without closing a handle still in use by another thread.
private final class RustHandle: @unchecked Sendable {
    private let raw: UnsafeMutableRawPointer

    init(pid: Int32, number: UInt32, directory: String) throws {
        guard let p = gc_attach(pid, number, directory) else {
            throw HandError("Could not connect to this window. Reattach the panel.", code: "window_gone")
        }
        raw = p
    }
    deinit {
        let address = UInt(bitPattern: raw)
        DispatchQueue.global(qos: .utility).async { gc_close(UnsafeMutableRawPointer(bitPattern: address)) }
    }
    func cancel() { gc_cancel(raw) }
    func prepare(actions: Bool, foreground: Bool) throws {
        guard gc_prepare(raw, actions, foreground) else {
            throw HandError("The window session ended. Reattach the panel.", code: "window_gone")
        }
    }
    func call(_ body: String) throws -> Data {
        guard let result = gc_call(raw, body) else { throw RustPanel.Uncertain() }
        defer { gc_drop(result) }
        return Data(bytes: result, count: strlen(result))
    }
}

// One instance per panel, never shared across windows. The session owns the
// element registry used by both the model's snapshot and subsequent commands.
final class RustPanel {
    struct Uncertain: Error {}
    private weak var target: TargetWindow?
    private var handle: RustHandle?
    private var generation = 0
    private var pending = false

    func stop() {
        generation &+= 1
        handle?.cancel()
    }
    func reset() {
        stop()
        handle = nil
        target = nil
    }

    @MainActor private func invoke(_ window: TargetWindow, _ config: HandConfiguration,
                                  _ payload: [String: Any], actions: Bool = false) async throws -> Data {
        guard !pending else { throw HandError("A window request is running.", code: "busy") }
        pending = true
        defer { pending = false }
        let version = generation
        if handle == nil {
            guard let number = BackgroundKeyRelay.exactNumber(window.element) else {
                throw HandError("The attached window is gone.", code: "window_gone")
            }
            let pid = window.pid, path = config.captureDirectory.path
            let session = try await Task.detached(priority: .userInitiated) {
                try RustHandle(pid: pid, number: number, directory: path)
            }.value
            guard version == generation, !Task.isCancelled else { throw CancellationError() }
            handle = session
            target = window
        }
        guard let handle, target === window else {
            throw HandError("The panel changed windows. Read state again.", code: "stale_element")
        }
        try Task.checkCancellation()
        var body = payload
        body["protocol"] = 1
        body["panel"] = true
        body["max"] = config.screenshotSize()
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        try handle.prepare(actions: actions, foreground: config.foregroundControl())
        let data = try await Task.detached(priority: .userInitiated) { try handle.call(json) }.value
        // Never discard a delivery receipt after a cancellation.
        if !actions, version != generation { throw CancellationError() }
        return data
    }

    @MainActor func context(_ window: TargetWindow, _ config: HandConfiguration) async -> WindowContext {
        struct Shot: Decodable { let ok: Bool; let path, note, error: String? }
        do {
            let data = try await invoke(window, config, ["id": UUID().uuidString, "op": "context"])
            let shot = try JSONDecoder().decode(Shot.self, from: data)
            return WindowContext(app: window.appName, title: window.currentTitle,
                                 imagePath: shot.path.map { URL(fileURLWithPath: $0) }, text: "",
                                 note: shot.ok ? shot.note : shot.error)
        } catch {
            return WindowContext(app: window.appName, title: window.currentTitle, imagePath: nil,
                                 text: "", note: error.localizedDescription)
        }
    }

    @MainActor func snapshot(_ window: TargetWindow, _ config: HandConfiguration,
                             reader: String, full: Bool) async throws -> String {
        let data = try await invoke(window, config, ["id": UUID().uuidString, "reader": reader,
                                                     "fresh": true, "args": full ? ["state", "--full"] : ["state"]])
        let reply = try JSONDecoder().decode(HandReply.self, from: data)
        guard reply.ok, let text = reply.text else {
            var error = HandError(reply.error ?? "Could not read window state.", code: reply.code)
            if let origin = reply.origin { error.origin = origin }
            error.reason = reply.reason ?? reply.diagnostics?.reason
            error.axError = reply.diagnostics?.axError
            error.scriptError = reply.diagnostics?.scriptError
            error.changedProperty = reply.diagnostics?.changedProperty
            error.propertyStatus = reply.diagnostics?.propertyStatus
            throw error
        }
        return text
    }

    @MainActor func run(_ request: HandRequest, window: TargetWindow, config: HandConfiguration,
                        chat: any HandConversation) async -> HandReply {
        let acting = Hands.reportsDelivery(request.command)
        do {
            var request = request
            if request.command == "do" {
                request.args = try HandRequest.expandClicks(request.args)
            }
            try request.validate(buttonLabels: true)
            let actor = request.actor ?? "unknown"
            let id = request.audit?.id ?? UUID().uuidString
            let data = try await invoke(window, config, [
                "id": id, "args": request.rustArguments, "reader": request.reader ?? actor,
                "compose": request.composePanelHangul == true, "requestID": id,
                "host": request.audit?.host ?? "glue"
            ], actions: true)
            guard let reply = try? JSONDecoder().decode(HandReply.self, from: data) else { throw Uncertain() }
            if let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let notes = meta["actionNotes"] as? [String] {
                    for text in notes {
                        chat.noteAction(HandActor.note(request.audit?.clean(text) ?? text, actor: actor,
                                                       ownActor: HandActor.panel(chat.handActorName)))
                    }
                }
                if let results = meta["steps"] as? [[String: Any]] { Self.logSteps(results, request: request) }
            }
            return reply.settled(acting: acting)
        } catch is CancellationError {
            return HandReply(error: "stopped", code: "stopped").settled(acting: acting)
        } catch let error as HandError {
            return HandReply(error: error.message, code: error.code, cause: error).settled(acting: acting)
        } catch {
            var failure = HandReply(error: "The window engine did not reply. Check the window before retrying.", code: "failed")
            failure.retry = acting ? .unsafe : .safe
            return failure
        }
    }

    static func logSteps(_ results: [[String: Any]], request: HandRequest) {
        guard let audit = request.audit, let steps = try? HandStep.parse(request.args) else { return }
        var sent = false
        for (i, result) in results.enumerated() where i < steps.count {
            guard var step = try? steps[i].request(buttonLabels: true),
                  let bytes = try? JSONSerialization.data(withJSONObject: result),
                  var value = try? JSONDecoder().decode(HandReply.self, from: bytes),
                  let delivery = value.delivery else { continue }
            step.actor = step.actor ?? request.actor
            step.callerPID = request.callerPID
            step.preparePanelText(request.composePanelHangul == true)
            let elapsed = (result["duration"] as? NSNumber)?.doubleValue ?? 0
            let start = (result["started"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                ?? Date().addingTimeInterval(-elapsed)
            if value.ok { value.text = "ok" } else { value.error = "Step failed" }
            sent = sent || delivery != .notDelivered
            value.retry = sent ? .unsafe : .safe
            audit.finish(value, step: step, index: i + 1, started: start, ended: start.addingTimeInterval(elapsed))
        }
    }
}
#endif
