import GlueCore
import Foundation

/// A panel's conversation kept on disk per window, so a glue restart reattaching to the same window
/// picks up where it left off. The key is the owning process and the window server's number, which
/// both outlive glue but not the window: a closed window or a quit app ends its conversation.
struct ChatStore {
    struct Saved: Codable {
        struct Entry: Codable {
            let kind: String
            let author: String
            let body: String
            let attachment: String?
            let noteDetail: String?
            let date: Date
        }
        var messages: [Entry]
        var sessions: [String: String]
    }

    static var directory = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/glue/chats")
    static let keepFor: TimeInterval = 7 * 24 * 3600

    static func key(pid: pid_t, windowNumber: Int?) -> String? {
        windowNumber.map { "\(pid)-\($0)" }
    }

    static func url(_ key: String) -> URL { directory.appendingPathComponent("\(key).json") }

    static func save(_ messages: [Message], sessions: [Provider: String], to key: String) {
        // A panel nobody has talked in leaves nothing behind.
        if messages.isEmpty, sessions.isEmpty { return remove(key) }
        let saved = Saved(
            messages: messages.map { message in
                let kind = switch message.kind { case .user: "user"; case .agent: "agent"; case .error: "error"; case .note: "note" }
                return .init(kind: kind, author: message.author, body: message.body, attachment: message.attachment,
                             noteDetail: message.noteDetail, date: message.date)
            },
            sessions: Dictionary(uniqueKeysWithValues: sessions.map { ($0.key.rawValue, $0.value) }))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: url(key), options: .atomic)
        } catch {
            NSLog("glue: could not save the conversation for \(key): \(error.localizedDescription)")
        }
    }

    static func load(_ key: String) -> (messages: [Message], sessions: [Provider: String])? {
        guard let data = try? Data(contentsOf: url(key)),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        let messages = saved.messages.compactMap { entry -> Message? in
            let kind: Message.Kind
            switch entry.kind {
            case "user": kind = .user
            case "agent": kind = .agent
            case "error": kind = .error
            case "note": kind = .note
            default: return nil
            }
            return Message(kind: kind, author: entry.author, body: entry.body, attachment: entry.attachment,
                           noteDetail: entry.noteDetail, date: entry.date)
        }
        var sessions: [Provider: String] = [:]
        for (name, id) in saved.sessions { if let provider = Provider(rawValue: name) { sessions[provider] = id } }
        return (messages, sessions)
    }

    static func remove(_ key: String) {
        try? FileManager.default.removeItem(at: url(key))
    }

    /// Drop conversations that are empty, whose app or window is gone, or that have not been touched for a week.
    static func prune(now: Date = Date(), isRunning: (pid_t) -> Bool = { kill($0, 0) == 0 || errno == EPERM },
                      windowExists: (pid_t, Int) -> Bool = TargetWindow.windowExists) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.pathExtension == "json" {
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-")
            let pid = parts.first.flatMap { pid_t($0) }
            let number = parts.count == 2 ? Int(parts[1]) : nil
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let alive = pid.map(isRunning) == true && number.map { windowExists(pid!, $0) } == true
            let empty = load(file.deletingPathExtension().lastPathComponent).map { $0.messages.isEmpty && $0.sessions.isEmpty } ?? true
            if !alive || empty || now.timeIntervalSince(modified) > keepFor {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}
