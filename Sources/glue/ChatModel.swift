import GlueCore
import AppKit

struct Message: Identifiable, Equatable {
    enum Kind { case user, agent, error, note }

    let id = UUID()
    let kind: Kind
    let author: String
    var body: String
    var attachment: String?
    var snapshot: URL?
    var noteDetail: String?
    var date = Date()

    // Older conversations persisted every tool action as a note.
    var isActionNote: Bool {
        kind == .note && !body.hasPrefix("Moved to ") && !body.hasPrefix("Let go —")
    }
}

final class ChatModel: ObservableObject {
    @Published var messages: [Message] = [] {
        didSet { scheduleSave() }
    }
    /// Where this conversation is kept on disk; nil while free or when the window has no number.
    var storeKey: String? {
        didSet { if storeKey != nil { scheduleSave() } }
    }
    private var pendingSave: DispatchWorkItem?
    @Published var target: String?
    @Published var targetApp = ""
    @Published var targetTitle = ""
    @Published var targetIcon: NSImage?
    /// The attached window; each question captures it fresh.
    var window: TargetWindow? {
        didSet { if oldValue !== window { stopReply() } }
    }
    /// No window: the panel was dropped on empty space and each question captures the whole screen it is on.
    @Published var free = false
    /// Whether each question carries what the panel sits on: its window when attached, the screen under
    /// it when free. Off, nothing of it goes; with hands on the model is still told it may act and reads
    /// the window itself. Set per panel.
    @Published var sendScreen = true { didSet { if !sendScreen { endPreview() } } }
    var panelFrame: () -> NSRect = { .zero }
    var yieldComposer: (TargetWindow) -> Void = { _ in }
    /// The panel height that would show the whole conversation without scrolling; the attachment
    /// grows the panel toward it, past the window it sits beside, up to the screen.
    @Published var running = false {
        didSet { if !running { currentAction = nil } }
    }
    @Published var currentAction: String?
    @Published var acting = false
    var panelID = ""
    var stopHands: () -> Void = {}
    weak var windowHands: Hands?
    @Published var hands = Settings.shared.hands {
        didSet {
            Settings.shared.hands = hands
            if !hands { stopHands() }
            if oldValue != hands { stopReply() }
        }
    }
    /// Stay visible when another app comes to the front. The last choice becomes the default for new panels.
    @Published var pinned = Settings.shared.pinned {
        didSet { Settings.shared.pinned = pinned }
    }
    @Published var selection = Settings.shared.selection {
        didSet { selectionChanged(from: oldValue) }
    }

    let me = NSFullUserName().isEmpty ? "me" : NSFullUserName()

    private let runner: Runner
    private var activeReply: UUID?
    // A catalog update must not rename the reader partway through a turn.
    private var activeModel: ModelChoice?

    init(runner: Runner = Runner()) {
        self.runner = runner
    }

    /// Session per provider; the model can change inside one, the provider cannot.
    private var sessions: [Provider: String] = [:]

    private(set) var preview: WindowPreview?

    /// Run after restoring existing sessions. A resumed conversation has its own binding.
    func preparePanel() {
        guard !running, let window, sessions[selection.model.provider] == nil else { return }
        runner.prepare(selection: Catalog.shared.resolve(selection), panel: panelID, hands: hands)
        guard sendScreen, hands, let windowHands, windowHands.usesRust else { return }
        endPreview()
        let next = WindowPreview(window, windowHands)
        preview = next
        Task { @MainActor in await next.start() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self, weak next] in
            guard let self, let next, preview === next, !running else { return }
            endPreview()
        }
    }

    @MainActor func handOver(_ current: WindowPreview) async -> Bool {
        guard preview === current, !running else { return false }
        await current.relinquish()
        guard preview === current, !running, window === current.target, hands else { return false }
        preview = nil
        return true
    }
    private func endPreview() {
        preview?.stop()
        preview = nil
    }
    private static func hasLineMenu(_ pid: pid_t?) async -> Bool {
        guard let pid else { return false }
        return await Hands.hasExactMenuItem(["Go", "Line Number…"], pid: pid)
    }

    func send(_ text: String, files: [URL] = []) {
        let sentAt = DispatchTime.now().uptimeNanoseconds
        HandTiming.mark("submit")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !running else { return }
        let selection = Catalog.shared.resolve(self.selection)
        let provider = selection.model.provider
        // The person's files go under the work folder first, where the model's tools are allowed to read.
        let staged: [URL]
        do { staged = try UserFiles.stage(files) } catch {
            messages.append(Message(kind: .error, author: selection.model.display, body: "could not attach the files: \(error.localizedDescription)"))
            return
        }
        if let window, hands, windowHands?.usesRust == true { yieldComposer(window) }
        let fileNote = UserFiles.summary(staged)
        let reading = window != nil && sendScreen ? "Reading window…" : free && sendScreen ? "Reading screen…" : nil
        let notes = [reading, fileNote].compactMap { $0 }
        let question = Message(kind: .user, author: me, body: trimmed,
                               attachment: notes.isEmpty ? nil : notes.joined(separator: " · "),
                               snapshot: staged.first(where: UserFiles.isImage))
        messages.append(question)

        let reply = Message(kind: .agent, author: selection.model.display, body: "")
        messages.append(reply)
        activeModel = selection.model
        activeReply = reply.id
        running = true

        Task { @MainActor in
            // Closing or moving the panel can invalidate a question before the
            // CLI starts. A later question may already be running when we wake.
            guard activeReply == reply.id else { return }
            var prompt = trimmed
            var images: [URL] = []
            let capturedWindow = window
            let capturedHands = hands
            let capturedEye = sendScreen
            // Query in parallel with capture. Do not inspect a window with Eyes or Hands off.
            let native = windowHands?.usesRust == true
            let menuPID = native && capturedEye && capturedHands ? capturedWindow?.pid : nil
            async let lineMenu = Self.hasLineMenu(menuPID)
            let observed: WindowContext?
            if let preview, capturedEye, capturedHands, preview.target === capturedWindow {
                do {
                    observed = try await preview.submit(reader: HandActor.panel(selection.model.display), sent: sentAt)
                } catch {
                    HandTiming.mark("context_error")
                    if activeReply == reply.id {
                        endPreview()
                        messages.append(Message(kind: .error, author: selection.model.display, body: error.localizedDescription))
                        finishReply(reply.id)
                    }
                    return
                }
            } else { observed = nil }
            let context: WindowContext? = if let observed { observed } else if let capturedWindow, capturedEye {
                if capturedHands, let windowHands {
                    await windowHands.panelContext(capturedWindow)
                } else {
                    await Capture.context(of: capturedWindow, into: Runner.captures, readWindowText: !capturedHands, maxDimension: Settings.shared.screenshotSize)
                }
            } else if let capturedWindow, capturedHands {
                Capture.handsOnly(of: capturedWindow)
            } else if free && sendScreen {
                await Capture.screen(under: panelFrame(), into: Runner.captures)
            } else { nil }
            let supportsLineMenu = await lineMenu
            guard activeReply == reply.id, capturedEye == sendScreen else {
                if let path = context?.imagePath { try? FileManager.default.removeItem(at: path) }
                if activeReply == reply.id { finishReply(reply.id) }
                return
            }
            if var context {
                context.hands = capturedHands && capturedWindow != nil
                if observed == nil, context.hands, capturedEye, let capturedWindow {
                    do {
                        guard let windowHands else { throw HandError("hands are unavailable for this panel") }
                        context.text = try await windowHands.snapshot(capturedWindow, reader: HandActor.panel(selection.model.display))
                    } catch {
                        guard activeReply == reply.id else { return }
                        messages.append(Message(kind: .error, author: selection.model.display, body: error.localizedDescription))
                        finishReply(reply.id)
                        return
                    }
                    guard activeReply == reply.id, sendScreen else {
                        if let path = context.imagePath { try? FileManager.default.removeItem(at: path) }
                        if activeReply == reply.id { finishReply(reply.id) }
                        return
                    }
                }
                context.handsUnavailable = !context.hands && sessions[provider] != nil
                prompt = context.prompt(question: trimmed, provider: provider, nativeActions: native,
                                        buttonLabels: native, lineMenu: supportsLineMenu)
                if provider == .codex, let image = context.imagePath { images.append(image) }
                let detail = [context.detail + (context.note.map { " · \($0)" } ?? ""), fileNote].compactMap { $0 }
                setAttachment(question.id, detail.joined(separator: " · "), context.imagePath ?? staged.first(where: UserFiles.isImage))
            }
            if !staged.isEmpty {
                prompt = (UserFiles.promptLines(staged, provider: provider) + ["", prompt]).joined(separator: "\n")
                if provider == .codex { images += staged.filter(UserFiles.isImage) }
            }
            HandTiming.mark("invoke")
            endPreview()
            run(prompt: prompt, images: images, selection: selection, replyID: reply.id)
        }
    }

    private func run(prompt: String, images: [URL], selection: Selection, replyID: UUID) {
        let provider = selection.model.provider
        runner.run(prompt: prompt, images: images, selection: selection, session: sessions[provider], panel: panelID, hands: hands && window != nil) { [weak self] update in
            guard let self, activeReply == replyID else { return }
            switch update {
            case .session(let id):
                sessions[provider] = id
                scheduleSave()
            case .text(let chunk):
                edit(replyID) { body in
                    // Paragraph breaks only between pieces of text, never before the first one.
                    if body.isEmpty && chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
                    body += chunk
                }
            case .failed(let reason):
                messages.append(Message(kind: .error, author: selection.model.display, body: reason))
            case .finished:
                finishReply(replyID)
            }
        }
    }

    private func setAttachment(_ id: UUID, _ summary: String, _ snapshot: URL?) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index].attachment = summary
        messages[index].snapshot = snapshot
    }

    /// Keeps the effort only if the new provider has that level.
    func choose(_ model: ModelChoice) {
        selection = Catalog.shared.resolve(selection).choosing(model)
    }

    /// The conversation as an outside agent reads it with `glue chat`: oldest first, one entry per message.
    /// `since` keeps messages stamped after that second; `short` keeps each message's first line.
    func transcript(last count: Int, since: Date? = nil, short: Bool = false) -> String {
        let after = since.map { $0.addingTimeInterval(1) }
        let shown = messages.filter { after == nil || $0.date >= after! }.suffix(count)
        guard !shown.isEmpty else { return since == nil ? "no messages in this panel yet" : "no new messages" }
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        return shown.map { message in
            let who: String
            switch message.kind {
            case .user, .agent: who = message.author
            case .error: who = "error"
            case .note: who = "note"
            }
            let lines = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n")
            let body: String
            if short {
                let first = lines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
                let clipped = first.count > 160 ? String(first.prefix(159)) + "…" : first
                let rest = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count - 1
                body = rest > 0 ? "\(clipped) (+\(rest) lines)" : clipped
            } else {
                body = lines.joined(separator: "\n    ")
            }
            return "\(clock.string(from: message.date)) · \(who): \(body)"
        }.joined(separator: "\n")
    }

    /// The most recent past moment matching `HH:MM` or `HH:MM:SS` on the local clock, as `glue chat` prints it.
    static func since(_ text: String, now: Date = Date(), calendar: Calendar = .current) throws -> Date {
        try HandRequest.since(text, now: now, calendar: calendar)
    }

    /// Bring back what was said in this window before glue restarted. Only an empty panel takes it.
    func restore(from key: String) {
        guard messages.isEmpty, let saved = ChatStore.load(key) else { return }
        sessions = saved.sessions
        messages = saved.messages
    }

    /// Streaming edits arrive many times a second; write once things settle.
    private func scheduleSave() {
        pendingSave?.cancel()
        guard let key = storeKey else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, storeKey == key else { return }
            ChatStore.save(messages, sessions: sessions, to: key)
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Write now, before the panel goes away.
    func saveNow() {
        pendingSave?.cancel()
        guard let key = storeKey else { return }
        ChatStore.save(messages, sessions: sessions, to: key)
    }

    func noteOutsideAction(_ text: String, actor: String) {
        let own = HandActor.panel(handActorName)
        guard actor != own else { return }
        noteAction(HandActor.note(text, actor: actor, ownActor: own))
    }

    func noteAction(_ text: String) {
        if running { currentAction = text }
    }

    func noteMoved() {
        guard target != nil, !messages.isEmpty else { return }
        messages.append(Message(kind: .note, author: "", body: "Moved to \(targetApp)",
                                noteDetail: targetTitle.isEmpty ? nil : targetTitle))
    }

    func noteReleased() {
        guard !messages.isEmpty else { return }
        messages.append(Message(kind: .note, author: "", body: "Let go — now asking about the whole screen"))
    }

    func stop() {
        stopHands()
        stopReply()
    }

    private func stopReply() {
        endPreview()
        runner.stop()
        if let activeReply { finishReply(activeReply) } // still capturing
    }

    private func finishReply(_ id: UUID) {
        activeModel = nil
        activeReply = nil
        edit(id) { $0 = $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        messages.removeAll { $0.id == id && $0.body.isEmpty }
        running = false
    }

    private func edit(_ id: UUID, _ change: (inout String) -> Void) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[index].body)
    }

    private func selectionChanged(from old: Selection) {
        if old != selection { stopReply() }
        Settings.shared.selection = selection
        if old != selection { preparePanel() }
        if old.model.provider != selection.model.provider, !messages.isEmpty {
            messages.append(Message(kind: .note, author: "", body: "New \(selection.model.provider.title) session"))
        }
    }
}

extension ChatModel: HandConversation {
    var handActorName: String { (activeModel ?? Catalog.shared.resolve(selection).model).display }
}
