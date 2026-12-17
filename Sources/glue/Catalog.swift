import GlueCore
import Foundation

enum Provider: String, Codable, CaseIterable {
    case claude, codex

    var binary: String { rawValue }
    var title: String { self == .claude ? "Claude" : "Codex" }

    /// Effort levels each CLI actually accepts.
    var efforts: [String] {
        switch self {
        case .claude: ["low", "medium", "high", "xhigh", "max"]
        case .codex: ["low", "medium", "high", "xhigh"]
        }
    }
}

struct ModelChoice: Codable, Hashable {
    var provider: Provider
    var model: String

    var short: String { model.replacingOccurrences(of: "claude-", with: "") }

    /// "opus-5-5" → "Opus 5.5", "gpt-6.1-sol" → "GPT-6.1 Sol".
    var display: String {
        if provider == .claude {
            let parts = short.split(separator: "-")
            guard let name = parts.first else { return short }
            return ([name.capitalized] + [parts.dropFirst().joined(separator: ".")]).joined(separator: " ")
        }
        let parts = model.split(separator: "-")
        guard parts.count >= 3 else { return model.uppercased() }
        return "GPT-\(parts[1]) \(parts[2...].map { $0.capitalized }.joined(separator: " "))"
    }
}

enum Catalog {
    static let models: [ModelChoice] = [
        ModelChoice(provider: .claude, model: "claude-opus-5-5"),
        ModelChoice(provider: .claude, model: "claude-fable-5-1"),
        ModelChoice(provider: .claude, model: "claude-sonnet-5-5"),
        ModelChoice(provider: .claude, model: "claude-haiku-5-5"),
        ModelChoice(provider: .codex, model: "gpt-6.1-sol"),
        ModelChoice(provider: .codex, model: "gpt-6-astra"),
        ModelChoice(provider: .codex, model: "gpt-6-luna"),
        ModelChoice(provider: .codex, model: "gpt-5.6-terra"),
    ]
}

/// The selection survives relaunches.
struct Selection: Codable, Equatable {
    var model: ModelChoice
    var effort: String?

    static let fallback = Selection(model: Catalog.models[0], effort: nil)
    private static let key = "selection"

    static func load() -> Selection {
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode(Selection.self, from: data) else { return fallback }
        return saved
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    var label: String {
        effort.map { "\(model.display) · \(Self.title(effort: $0))" } ?? model.display
    }

    static func title(effort: String) -> String {
        effort == "xhigh" ? "Extra High" : effort.capitalized
    }
}
