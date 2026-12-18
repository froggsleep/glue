import Foundation

/// Only perform the CLI handshake. No prompt, thread, files or panel permissions.
final class ModelDiscovery {
    typealias JSON = CLIProcess.JSON
    private let provider: Provider
    private let child: CLIProcess
    private var requestID = 1
    private var cursors = Set<String>()
    private var choices = [ModelChoice]()
    private var completion: (([ModelChoice]) -> Void)?

    init(provider: Provider, binary: URL, directory: URL, timeout: TimeInterval = 15,
         completion: @escaping ([ModelChoice]) -> Void) throws {
        self.provider = provider
        self.completion = completion
        let arguments: [String]
        switch provider {
        case .claude:
            arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json",
                         "--verbose", "--strict-mcp-config", "--tools", "", "--no-session-persistence"]
        case .codex:
            arguments = ["app-server", "--stdio", "-c", "notify=[]"]
        }
        child = try CLIProcess(binary: binary, arguments: arguments, directory: directory,
                               environment: Runner.cliEnvironment)
        child.onMessage = { [weak self] message in self?.receive(message) }
        child.onDisconnect = { [weak self] _ in self?.finish([]) }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish([]) }
        switch provider {
        case .claude:
            child.send(["type": "control_request", "request_id": "catalog", "request": ["subtype": "initialize"]])
        case .codex:
            child.send(["id": requestID, "method": "initialize",
                        "params": ["clientInfo": ["name": "glue", "version": "1"]]])
        }
    }

    deinit { if completion != nil { child.close() } }

    private func finish(_ models: [ModelChoice]) {
        guard let done = completion else { return }
        completion = nil
        child.close()
        done(models)
    }

    private func receive(_ message: JSON) {
        switch provider {
        case .claude:
            guard let response = message["response"] as? JSON,
                  response["request_id"] as? String == "catalog" else { return }
            guard response["subtype"] as? String == "success",
                  let result = response["response"] as? JSON, let rows = result["models"] as? [JSON]
            else { finish([]); return }
            finish(Self.parse(rows, provider: .claude))
        case .codex:
            guard message["method"] == nil, message["id"] as? Int == requestID else { return }
            guard let result = message["result"] as? JSON else { finish([]); return }
            var params: JSON = ["includeHidden": false]
            if requestID == 1 {
                child.send(["method": "initialized"])
            } else {
                guard let rows = result["data"] as? [JSON] else { finish([]); return }
                choices += Self.parse(rows, provider: .codex)
                guard let cursor = result["nextCursor"] as? String, !cursor.isEmpty else {
                    finish(choices)
                    return
                }
                guard cursors.insert(cursor).inserted else { finish([]); return }
                params["cursor"] = cursor
            }
            requestID += 1
            child.send(["id": requestID, "method": "model/list", "params": params])
        }
    }

    static func parse(_ rows: [JSON], provider: Provider) -> [ModelChoice] {
        rows.compactMap { row in
            guard row["hidden"] as? Bool != true else { return nil }
            let id: String?
            let efforts: [String]?
            switch provider {
            case .claude:
                id = row["value"] as? String
                if row["supportsEffort"] as? Bool == false {
                    efforts = []
                } else if let levels = row["supportedEffortLevels"] as? [String] {
                    efforts = levels
                } else {
                    efforts = row["supportsEffort"] as? Bool == true ? nil : []
                }
            case .codex:
                id = row["model"] as? String ?? row["id"] as? String
                efforts = (row["supportedReasoningEfforts"] as? [JSON])?.compactMap { $0["reasoningEffort"] as? String }
            }
            guard let id, !id.isEmpty, !id.hasPrefix("-"), id.count <= 256,
                  id.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)) == nil
            else { return nil }
            let label = (row["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let levels = efforts?.filter { $0.wholeMatch(of: #/[a-z][a-z0-9_-]{0,31}/#) != nil }
            return ModelChoice(provider: provider, model: id, name: label?.isEmpty == false ? label : nil,
                               levels: levels)
        }
    }
}
