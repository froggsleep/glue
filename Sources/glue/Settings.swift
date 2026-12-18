import GlueCore
import AppKit
import SwiftUI

/// Shared presentation preferences and the last choices used when creating a panel.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let defaults: UserDefaults
    #if GLUE_RUST
    @Published var rustPanels: Bool { didSet { defaults.set(rustPanels, forKey: "rustPanels") } }
    #else
    let rustPanels = false
    #endif

    @Published var background: Double { didSet { defaults.set(background, forKey: "background") } }
    @Published var textSize: Int { didSet { defaults.set(textSize, forKey: "textSize") } }
    @Published var pinned: Bool { didSet { defaults.set(pinned, forKey: "pinned") } }
    @Published var foregroundControl: Bool { didSet { defaults.set(foregroundControl, forKey: "foregroundControl") } }
    @Published var hands: Bool { didSet { defaults.set(hands, forKey: "hands") } }
    @Published var screenshotSize: Int { didSet { defaults.set(screenshotSize, forKey: "screenshotSize") } }
    /// Days to keep screenshots on disk; 0 keeps them forever.
    @Published var keepScreenshots: Int { didSet { defaults.set(keepScreenshots, forKey: "keepScreenshots") } }
    /// Model and thinking level for new panels; a panel's own choice writes back here.
    @Published var selection: Selection { didSet { selection.save() } }

    init(defaults: UserDefaults = .standard,
         macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) {
        self.defaults = defaults
        #if GLUE_RUST
        // An explicit choice, including a switch back to Swift, survives relaunches.
        rustPanels = GlueEngine.preferred(rust: defaults.object(forKey: "rustPanels") as? Bool,
                                          macOSMajorVersion: macOSMajorVersion) == .rust
        #endif
        background = (defaults.object(forKey: "background") as? Double).map { min(100, max(0, $0)) } ?? 50
        let size = defaults.integer(forKey: "textSize")
        textSize = [12, 13, 14].contains(size) ? size : 13
        pinned = defaults.bool(forKey: "pinned")
        foregroundControl = defaults.bool(forKey: "foregroundControl")
        hands = (defaults.object(forKey: "hands") as? Bool) ?? true
        let capture = defaults.integer(forKey: "screenshotSize")
        screenshotSize = [1280, 1600, 2000].contains(capture) ? capture : 1600
        let keep = (defaults.object(forKey: "keepScreenshots") as? Int) ?? 7
        keepScreenshots = [0, 1, 7, 30].contains(keep) ? keep : 7
        let env = ProcessInfo.processInfo.environment
        if env["GLUE_TEST_HAND_PORT_FILE"] != nil, let name = env["GLUE_TEST_MODEL"],
           let model = Catalog.builtIn.first(where: { $0.display == name }) {
            selection = Selection(model: model, effort: nil)
        } else {
            selection = Selection.load()
        }
    }

    var typography: Typography { Typography(body: CGFloat(textSize)) }
}

struct SettingsView: View {
    @ObservedObject var settings: Settings
    @ObservedObject private var catalog = Catalog.shared
    private var current: Selection { catalog.resolve(settings.selection) }

    var body: some View {
        Form {
            Section("Panel") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Background")
                        Spacer()
                        Text("\(Int(settings.background))%")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    Slider(value: $settings.background, in: 0...100)
                        .accessibilityLabel("Background")
                    HStack {
                        Text("Clear")
                        Spacer()
                        Text("Solid")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Text size", selection: $settings.textSize) {
                    Text("Small").tag(12)
                    Text("Default").tag(13)
                    Text("Large").tag(14)
                }
                .pickerStyle(.segmented)
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Show panels while using other apps", isOn: $settings.pinned)
                    Text("Panels stay beside their window and are covered when it is.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Brain") {
                Picker("Default model", selection: modelBinding) {
                    ForEach(Provider.allCases, id: \.self) { provider in
                        Section(provider.title) {
                            ForEach(catalog.choices(for: provider, keeping: current.model), id: \.self) { choice in
                                Text(choice.display).tag(choice)
                            }
                        }
                    }
                }
                Picker("Thinking", selection: effortBinding) {
                    Text("Default").tag(String?.none)
                    ForEach(current.model.efforts, id: \.self) { level in
                        Text(Selection.title(effort: level)).tag(String?.some(level))
                    }
                }
                ConnectionRow(provider: .claude, connections: .shared)
                ConnectionRow(provider: .codex, connections: .shared)
            }
            Section("Eyes") {
                Picker("Screenshot size", selection: $settings.screenshotSize) {
                    Text("1280").tag(1280)
                    Text("1600").tag(1600)
                    Text("2000").tag(2000)
                }
                .pickerStyle(.segmented)
                Text("Smaller is cheaper and faster; larger reads small text better.")
                    .font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Picker("Keep screenshots", selection: $settings.keepScreenshots) {
                        Text("1 day").tag(1)
                        Text("1 week").tag(7)
                        Text("30 days").tag(30)
                        Text("Forever").tag(0)
                    }
                    Text("Older screenshots are deleted at launch and every hour.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Hands") {
                #if GLUE_RUST
                Toggle("Use Rust for new panels", isOn: $settings.rustPanels)
                #endif
                Toggle("Let the model click and type", isOn: $settings.hands)
                Toggle("Allow foreground control", isOn: $settings.foregroundControl)
                Text("Off by default. Keeps your current app and pointer in place. Actions that need foreground control stop instead.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Updates") {
                UpdatesSettingsRow(updates: .shared)
            }
            PermissionsSection(model: .shared)
            Section("For Other Agents") {
                CommandLineRow(tool: .shared)
            }
        }
        .formStyle(.grouped)
        .frame(width: 380, height: 930)
    }

    private var modelBinding: Binding<ModelChoice> {
        Binding(get: { current.model }, set: { settings.selection = current.choosing($0) })
    }

    private var effortBinding: Binding<String?> {
        Binding(get: { current.effort }, set: { settings.selection = Selection(model: current.model, effort: $0) })
    }
}

final class SettingsWindow {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 880),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "glue Settings"
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.contentView = NSHostingView(rootView: SettingsView(settings: .shared))
            window.center()
            self.window = window
        }
        Catalog.shared.refresh()
        Connections.shared.refresh()
        CommandLineTool.shared.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
