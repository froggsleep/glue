import GlueCore
import Foundation
import Combine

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
    var name: String? = nil
    var levels: [String]? = nil
    var efforts: [String] { levels ?? provider.efforts }

    var short: String { model.replacingOccurrences(of: "claude-", with: "") }

    /// "opus-5-5" → "Opus 5.5", "gpt-6.1-sol" → "GPT-6.1 Sol".
    var display: String {
        if let name { return name }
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

final class Catalog: ObservableObject {
    static let shared = Catalog()
    static let builtIn: [ModelChoice] = [
        ModelChoice(provider: .claude, model: "claude-opus-5-5"),
        ModelChoice(provider: .claude, model: "claude-fable-5-1"),
        ModelChoice(provider: .claude, model: "claude-sonnet-5-5"),
        ModelChoice(provider: .claude, model: "claude-haiku-5-5"),
        ModelChoice(provider: .codex, model: "gpt-6.1-sol"),
        ModelChoice(provider: .codex, model: "gpt-6-astra"),
        ModelChoice(provider: .codex, model: "gpt-6-luna"),
        ModelChoice(provider: .codex, model: "gpt-5.6-terra"),
    ]

    @Published private(set) var models: [ModelChoice]
    private let defaults: UserDefaults
    private let executable: (String) -> URL?
    private var queries: [Provider: ModelDiscovery] = [:]
    private var lastAttempt: [Provider: Date] = [:]
    private static let key = "modelCatalog.v1"

    init(defaults: UserDefaults = .standard, executable: @escaping (String) -> URL? = Runner.locate) {
        self.defaults = defaults
        self.executable = executable
        let cached = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([ModelChoice].self, from: $0) } ?? []
        models = Provider.allCases.flatMap { provider -> [ModelChoice] in
            let saved = cached.filter { $0.provider == provider }
            return saved.isEmpty ? Self.builtIn.filter { $0.provider == provider } : saved
        }
    }

    func refresh() {
        for provider in Provider.allCases {
            guard queries[provider] == nil, lastAttempt[provider].map({ -$0.timeIntervalSinceNow >= 300 }) ?? true,
                  let binary = executable(provider.binary) else { continue }
            lastAttempt[provider] = Date()
            do {
                queries[provider] = try ModelDiscovery(provider: provider, binary: binary,
                    directory: Runner.workDirectory) { [weak self] choices in
                        self?.queries[provider] = nil
                        self?.replace(provider, with: choices)
                    }
            } catch { NSLog("Could not launch %@ for model discovery", provider.binary) }
        }
    }

    func stop() { queries.removeAll() }

    func replace(_ provider: Provider, with choices: [ModelChoice]) {
        var seen = Set<String>()
        let fresh = choices.filter { $0.provider == provider && seen.insert($0.model).inserted }
        guard !fresh.isEmpty else {
            NSLog("No model list from %@. Keeping previous choices.", provider.binary)
            return
        }
        models = models.filter { $0.provider != provider } + fresh
        if let data = try? JSONEncoder().encode(models) { defaults.set(data, forKey: Self.key) }
    }

    /// Preserve a pinned version even when the CLI now offers only an alias.
    func choices(for provider: Provider, keeping selected: ModelChoice) -> [ModelChoice] {
        var items = models.filter { $0.provider == provider }
        if selected.provider == provider, !items.contains(where: { $0.model == selected.model }) {
            items.removeAll { $0.display == selected.display }
            items.append(selected)
        }
        return items
    }

    func resolve(_ selection: Selection) -> Selection {
        let choice = models.first { $0.provider == selection.model.provider && $0.model == selection.model.model }
        return selection.choosing(choice ?? selection.model)
    }
}

/// The selection survives relaunches.
struct Selection: Codable, Equatable {
    var model: ModelChoice
    var effort: String?

    static let fallback = Selection(model: Catalog.builtIn[0], effort: nil)
    private static let key = "selection"

    func choosing(_ choice: ModelChoice) -> Selection {
        Selection(model: choice, effort: effort.flatMap { choice.efforts.contains($0) ? $0 : nil })
    }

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
