import GlueCore
import AppKit
import SwiftUI

/// Whether each agent CLI is installed and signed in. glue never holds the login itself:
/// the CLI owns it, so signing in means running the CLI's own login command.
final class Connections: ObservableObject {
    static let shared = Connections()

    enum Status: Equatable {
        case checking
        case missing
        case signedOut
        case signedIn(String?)
    }

    @Published private(set) var status: [Provider: Status] = [:]
    private var observer: NSObjectProtocol?

    init() {
        // Coming back from the Terminal login is the moment the answer changes.
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                          object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    func refresh() {
        for provider in Provider.allCases {
            if status[provider] == nil { status[provider] = .checking }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.check(provider)
                DispatchQueue.main.async { self.status[provider] = result }
            }
        }
    }

    static func check(_ provider: Provider) -> Status {
        guard let binary = Runner.locate(provider.binary) else { return .missing }
        switch provider {
        case .claude:
            guard let (_, out) = run(binary, ["auth", "status"]),
                  let json = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any] else { return .signedOut }
            return json["loggedIn"] as? Bool == true ? .signedIn(json["email"] as? String) : .signedOut
        case .codex:
            guard let (code, out) = run(binary, ["login", "status"]), code == 0 else { return .signedOut }
            // "Logged in using ChatGPT" or "… using an API key"
            let how = out.components(separatedBy: "using ").dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .signedIn(how == nil || how == "ChatGPT" ? nil : "via \(how!)")
        }
    }

    private static func run(_ binary: URL, _ arguments: [String]) -> (Int32, String)? {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        guard (try? process.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// The login opens a browser from the CLI, so it runs where its prompts can be seen.
    func signIn(_ provider: Provider) {
        guard let binary = Runner.locate(provider.binary) else { return }
        let command = provider == .claude ? "auth login" : "login"
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("glue-\(provider.binary)-login.command")
        let body = "#!/bin/sh\n'\(binary.path)' \(command)\necho\necho 'Done. You can close this window and go back to glue.'\n"
        guard (try? body.write(to: script, atomically: true, encoding: .utf8)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        NSWorkspace.shared.open(script)
    }

    func install(_ provider: Provider) {
        if let url = URL(string: provider.installPage) { NSWorkspace.shared.open(url) }
    }
}

extension Provider {
    /// The subscription the CLI signs in with, which is what people recognise.
    var account: String { self == .claude ? "Claude" : "ChatGPT" }
    var cliName: String { self == .claude ? "Claude Code" : "Codex" }
    var installPage: String {
        self == .claude ? "https://code.claude.com/docs/en/setup" : "https://learn.chatgpt.com/docs/codex/cli"
    }
}

struct ConnectionRow: View {
    let provider: Provider
    @ObservedObject var connections: Connections

    var body: some View {
        let status = connections.status[provider] ?? .checking
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.account)
                Text(detail(status)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            switch status {
            case .checking:
                ProgressView().controlSize(.small)
            case .missing:
                Button("Install…") { connections.install(provider) }
            case .signedOut:
                Button("Sign In…") { connections.signIn(provider) }
            case .signedIn:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Connected")
            }
        }
    }

    private func detail(_ status: Status) -> String {
        switch status {
        case .checking: "Checking…"
        case .missing: "Needs \(provider.cliName)"
        case .signedOut: "\(provider.cliName) is not signed in"
        case .signedIn(let who): who.map { "Connected · \($0)" } ?? "Connected"
        }
    }

    typealias Status = Connections.Status
}
