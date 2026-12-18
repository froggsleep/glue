import GlueCore
import AppKit
import ApplicationServices
import Sparkle

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var hotKey: HotKey?
    private let attachments = Attachments()
    private let setup = SetupWindow()
    private let settings = SettingsWindow()
    private var handServer: HandServer?
    private var pruneTimer: Timer?

    private func pruneCaptures() {
        let days = Settings.shared.keepScreenshots
        guard days > 0 else { return }
        DispatchQueue.global(qos: .utility).async { Capture.prune(Runner.captures, olderThan: TimeInterval(days) * 24 * 60 * 60) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isolatedTest = ProcessInfo.processInfo.environment["GLUE_TEST_HAND_PORT_FILE"] != nil
        if isolatedTest && !AXIsProcessTrusted() { NSApp.terminate(nil); return }
        if isolatedTest, let port = ProcessInfo.processInfo.environment["GLUE_TEST_HAND_PORT_FILE"] {
            ChatStore.directory = URL(fileURLWithPath: port).deletingLastPathComponent().appendingPathComponent("chats")
        }
        if !isolatedTest { ChatStore.prune() }
        handServer = HandServer { [weak self] request, reply in
            guard let self else { reply(HandReply(error: "glue is quitting", code: "not_running")); return }
            func refuse(_ error: Error) {
                let failure = HandReply(error: error.localizedDescription, code: Hands.failureCode(error), cause: error)
                reply(failure.code == "panel_window_mismatch" ? failure.delivered(.notDelivered) : failure)
            }
            do {
                // Panel management bypasses the per-panel hands toggle and busy guard.
                if ["windows", "attach", "detach", "chat", "save"].contains(request.command) {
                    try request.validate()
                    switch request.command {
                    case "windows": reply(HandReply(text: try attachments.windows(title: request.window, json: request.flags["json"] == true)))
                    case "attach": reply(HandReply(text: try attachments.attach(request)))
                    case "chat":
                        let since = try request.since.map { try ChatModel.since($0) }
                        let fallback = since == nil ? 20 : Int.max
                        let count = request.args.first.flatMap(Int.init) ?? (request.args.isEmpty ? fallback : -1)
                        guard count >= 0 else { throw HandError("chat needs a nonnegative message count", code: "invalid_request") }
                        let attachment = try attachments.resolve(request)
                        request.audit?.target(attachment)
                        reply(HandReply(text: attachment.chat.transcript(last: count, since: since,
                                                                         short: request.flags["short"] == true)))
                    case "save":
                        // The model cannot write outside the work folder; the app copies the file out for it.
                        let attachment = !request.panel.isEmpty && request.window != nil
                            ? try attachments.resolve(request) : try? attachments.resolve(request)
                        let destination = try UserFiles.save(request.args[0], as: request.args.count > 1 ? request.args[1] : nil)
                        if let attachment {
                            request.audit?.target(attachment)
                            attachment.chat.noteAction("Saved \(destination.lastPathComponent) to Downloads")
                        }
                        reply(HandReply(text: "saved · \(destination.path)\nlink it as [\(destination.lastPathComponent)](\(destination.absoluteString))"))
                    default:
                        let attachment = try attachments.resolve(request, includingGone: true)
                        request.audit?.target(attachment)
                        attachment.chat.noteOutsideAction("Detached panel", actor: request.actor ?? "unknown")
                        HandTiming.mark("detach_begin")
                        attachments.detach(attachment)
                        Task { @MainActor in
                            await attachment.hands.waitUntilFinished()
                            HandTiming.mark("detach_finished")
                            reply(HandReply(text: "detached · \(attachment.id.uuidString)"))
                        }
                    }
                    return
                }
                let attachment = try attachments.resolve(request)
                request.audit?.target(attachment)
                if let current = attachment.chat.preview {
                    Task { @MainActor in
                        do {
                            guard await attachment.chat.handOver(current),
                                  try self.attachments.resolve(request) === attachment else {
                                reply(HandReply(error: "Panel changed before the command.", code: "stale_element"))
                                return
                            }
                            attachment.hands.run(request, on: attachment, reply: reply)
                        } catch { refuse(error) }
                    }
                    return
                }
                attachment.hands.run(request, on: attachment, reply: reply)
            } catch { refuse(error) }
        }
        do { try handServer?.start() }
        catch { NSLog("Hands: %@", error.localizedDescription) }
        // A parallel test candidate owns only its endpoint and explicitly attached test windows.
        if isolatedTest { return }
        pruneCaptures()
        Catalog.shared.refresh()
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            self?.pruneCaptures()
            Catalog.shared.refresh()
        }
        installEditMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // The bundled mark; a bare `swift run` has no bundle resources, so it keeps the system symbol.
        if let image = Bundle.main.image(forResource: "MenuBarIcon")
            ?? NSImage(systemSymbolName: "rectangle.righthalf.inset.filled", accessibilityDescription: "glue") {
            image.isTemplate = true
            image.accessibilityDescription = "glue"
            statusItem.button?.image = image
        } else {
            statusItem.button?.title = "glue"
        }
        let menu = NSMenu()
        // The key equivalent is only shown here; the global shortcut does the work.
        let attach = menu.addItem(withTitle: "Attach to Front Window", action: #selector(toggle), keyEquivalent: "g")
        attach.keyEquivalentModifierMask = [.control, .option, .command]
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit glue", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        let updates = Updates.shared
        let check = NSMenuItem(title: "Check for Updates…",
                              action: updates.controller == nil ? nil : #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                              keyEquivalent: "")
        check.target = updates.controller
        check.isEnabled = updates.controller != nil
        check.toolTip = updates.disabledReason
        menu.insertItem(check, at: 2)
        statusItem.menu = menu

        hotKey = HotKey(keyCode: 5 /* G */, modifiers: [.control, .option, .command]) { [weak self] in
            self?.toggle()
        }

        if !setup.ready { setup.show() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Catalog.shared.stop()
        attachments.shutdown()
        handServer?.stop()
    }

    /// A menu bar app shows no menu, but ⌘C, ⌘V, ⌘A and friends only work when an Edit menu exists for
    /// the key equivalents to route through. The menu is never seen; it only carries the standard actions.
    private func installEditMenu() {
        let main = NSMenu()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        main.addItem(item)
        NSApp.mainMenu = main
    }

    @objc private func showSettings() {
        settings.show()
    }

    @objc private func toggle() {
        guard Accessibility.isTrusted else {
            setup.show()
            return
        }
        attachments.toggle()
    }
}
