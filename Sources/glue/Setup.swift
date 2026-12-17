import GlueCore
import AppKit
import ScreenCaptureKit
import SwiftUI

/// The two permissions glue needs, on one screen, opened at launch until both are on.
final class SetupModel: ObservableObject {
    /// One model for the welcome window and Settings, so both show the same state.
    static let shared = SetupModel()
    @Published var accessibility = AXIsProcessTrusted()
    @Published var screen = CGPreflightScreenCaptureAccess()
    /// Optional: tells the person's own corrections apart from the app changing itself in the action log.
    @Published var input = GlueInputMonitoring.permitted
    /// Screen Recording only takes effect in a fresh process.
    @Published var screenAskedThisRun = false
    private var timer: Timer?

    var ready: Bool { accessibility && screen }

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            accessibility = AXIsProcessTrusted()
            input = GlueInputMonitoring.permitted
            let granted = CGPreflightScreenCaptureAccess()
            if granted && !screen { Self.confirmCapture() }
            screen = granted
        }
        if screen { Self.confirmCapture() }
    }

    /// The Screen Recording switch is not the whole consent: the first direct capture also asks
    /// to bypass the system window picker. Touch the capture API now so that question comes up here,
    /// at launch or setup, instead of in the middle of someone's first question.
    static func confirmCapture() {
        Task.detached { _ = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }
    }

    deinit { timer?.invalidate() }

    func grantAccessibility() {
        Accessibility.promptIfNeeded()
        Self.open("Privacy_Accessibility")
    }

    func grantInput() {
        if GlueInputMonitoring.request() { return }
        Self.open("Privacy_ListenEvent")
    }

    func grantScreen() {
        screenAskedThisRun = true
        if CGRequestScreenCaptureAccess() { return }
        // macOS 27 shows the system alert for a real ScreenCaptureKit call but still leaves an app
        // without a Developer ID team out of the Screen Recording list. Open the pane with glue
        // selected in Finder beside it, so adding it is one drag instead of a hunt through +.
        Task.detached {
            _ = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            await MainActor.run {
                Self.open("Privacy_ScreenCapture")
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
        }
    }

    func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5; open \"\(path)\""]
        try? task.run()
        NSApp.terminate(nil)
    }

    private static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct SetupView: View {
    @ObservedObject var model: SetupModel
    let done: () -> Void

    private var needsRelaunch: Bool { model.screenAskedThisRun && !model.screen }

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
            Text("Welcome to glue")
                .font(.system(size: 22, weight: .bold))
                .padding(.top, 10)
            Text("glue sits beside the window you're working in and answers questions about it. It needs two permissions to do that.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.horizontal, 12)

            VStack(spacing: 0) {
                PermissionRow(symbol: "accessibility", tint: .blue,
                              title: "Accessibility",
                              detail: "Find the window you attach to, follow it as it moves, and read its text.",
                              granted: model.accessibility, action: model.grantAccessibility)
                Divider().padding(.leading, 52)
                PermissionRow(symbol: "record.circle", tint: .red,
                              title: "Screen Recording",
                              detail: "Take a picture of that one window, only when you ask a question.",
                              granted: model.screen, action: model.grantScreen)
            }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
            .padding(.top, 22)

            Group {
                if needsRelaunch {
                    Label("Not in the list? Drag glue from Finder into it, then relaunch.", systemImage: "arrow.clockwise")
                } else {
                    Label("Press ⌃⌥⌘G in any window to attach.", systemImage: "keyboard")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .padding(.top, 16)

            Group {
                if needsRelaunch {
                    Button("Relaunch glue", action: model.relaunch)
                } else {
                    Button(model.ready ? "Get Started" : "Not Now", action: done)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 18)
        }
        .padding(.horizontal, 32)
        .padding(.top, 36)
        .padding(.bottom, 28)
        .frame(width: 460)
        .animation(Motion.snap, value: model.accessibility)
        .animation(Motion.snap, value: model.screen)
        .animation(Motion.snap, value: needsRelaunch)
    }
}

private struct PermissionRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint.gradient))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 18))
                    .foregroundStyle(.green)
                    .help("Allowed")
                    .transition(.scale.combined(with: .opacity))
            } else {
                Button("Open Settings…", action: action)
                    .controlSize(.small)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }
}

final class SetupWindow {
    private var window: NSWindow?
    private let model = SetupModel.shared

    var ready: Bool { model.ready }

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            // Above the attached panels, which float; otherwise a pinned panel can cover this.
            window.level = .floating
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.contentView = NSHostingView(rootView: SetupView(model: model) { [weak window] in window?.close() })
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// The same two permissions as a Settings row, for checking or fixing them later.
struct PermissionSettingsRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Allowed")
            } else {
                Button("Open Settings…", action: action)
            }
        }
    }
}

struct PermissionsSection: View {
    @ObservedObject var model: SetupModel

    var body: some View {
        Section("Permissions") {
            PermissionSettingsRow(title: "Accessibility",
                                  detail: "Find, follow and read the window you attach to",
                                  granted: model.accessibility, action: model.grantAccessibility)
            PermissionSettingsRow(title: "Screen Recording",
                                  detail: "Take a picture of that window when you ask",
                                  granted: model.screen, action: model.grantScreen)
            PermissionSettingsRow(title: "Input Monitoring (optional)",
                                  detail: "Tell your own edits apart from the app's in the local action log; keys are never recorded",
                                  granted: model.input, action: model.grantInput)
            if model.screenAskedThisRun && !model.screen {
                HStack {
                    Text("Not in the list? Drag glue from Finder into it, then relaunch.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Relaunch", action: model.relaunch)
                }
            }
        }
    }
}
