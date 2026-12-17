import GlueCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatView: View {
    @ObservedObject var model: ChatModel
    let onDetach: () -> Void
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        VStack(spacing: 0) {
            Header(model: model, onDetach: onDetach)
            if model.messages.isEmpty {
                EmptyState(model: model)
            } else {
                messages
            }
            if model.running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.currentAction ?? "Thinking…")
                        .font(.system(size: settings.typography.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Metrics.inset)
                .frame(height: 28)
                .accessibilityElement(children: .combine)
            }
            Composer(model: model)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
        }
        .environment(\.typography, settings.typography)
        .ignoresSafeArea()
    }

    private var messages: some View {
        TranscriptView(messages: model.messages.filter { !$0.isActionNote }, working: model.running, typography: settings.typography)
            // Lines fade out under the header instead of running into it.
            .mask(VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 14)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 8)
            })
    }
}

// MARK: - Header

/// The window this panel belongs to. The whole row is the handle for dragging the panel to another window.
private struct Header: View {
    @Environment(\.typography) private var typography
    @ObservedObject var model: ChatModel
    let onDetach: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let icon = model.targetIcon {
                Image(nsImage: icon).resizable().frame(width: 18, height: 18)
            } else if model.free {
                Image(systemName: "display").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(model.targetApp.isEmpty ? "Not attached" : model.targetApp)
                    .font(.system(size: typography.body, weight: .semibold))
                    .layoutPriority(1)
                if !model.targetTitle.isEmpty {
                    Text(model.targetTitle)
                        .font(.system(size: typography.caption))
                        .foregroundStyle(.secondary)
                        .truncationMode(.middle)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            if !model.free {
                IconButton(symbol: model.hands ? "hand.raised" : "hand.raised.slash",
                           help: model.hands ? "Stop the model clicking and typing" : "Let the model click and type",
                           active: model.hands) { model.hands.toggle() }
                IconButton(symbol: model.pinned ? "pin.fill" : "pin",
                           help: model.pinned ? "Hide while using other apps" : "Show while using other apps",
                           active: model.pinned) { model.pinned.toggle() }
            }
            IconButton(symbol: model.sendScreen ? "eye" : "eye.slash",
                       help: model.sendScreen ? "Stop sending the \(model.free ? "screen" : "window") with each question"
                                              : "Send the \(model.free ? "screen" : "window") with each question",
                       active: model.sendScreen) { model.sendScreen.toggle() }
            IconButton(symbol: "xmark", help: model.free ? "Close" : "Detach", action: onDetach)
        }
        .padding(.leading, Metrics.inset)
        .padding(.trailing, 10)
        .frame(height: AttachedPanel.headerHeight)
        .help(model.free ? "Drag onto a window to attach this panel to it"
                         : "Drag onto another window to move this panel there, or onto empty space to let go")
    }
}

// MARK: - Empty state

private struct EmptyState: View {
    @Environment(\.typography) private var typography
    @ObservedObject var model: ChatModel
    private let starters = ["Summarize this window", "What needs my attention here?", "Explain what I'm looking at"]

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            if let icon = model.targetIcon {
                Image(nsImage: icon).resizable().frame(width: 48, height: 48)
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            } else if model.free {
                Image(systemName: "display").font(.system(size: 40, weight: .light)).foregroundStyle(.secondary)
                    .frame(width: 48, height: 48)
            }
            Text(model.free ? "Ask about your screen" : model.targetApp.isEmpty ? "Ask about this window" : "Ask about \(model.targetApp)")
                .font(.system(size: typography.title, weight: .semibold))
                .padding(.top, 12)
            Text(model.free ? (model.sendScreen ? "Each question carries a screenshot of this whole screen and the text of the front window. Drop the panel on a window to narrow it to that one."
                                                : "The screen is not sent; questions go as plain chat. Turn the eye back on, or drop the panel on a window.")
                            : model.sendScreen ? "Each question carries a screenshot and the text of this one window. Nothing else on your screen is sent."
                                               : "The window is not sent; questions go as plain chat. With hands on, the model can still look and act. Turn the eye back on to send it.")
                .font(.system(size: typography.caption))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
                .padding(.horizontal, 28)
            VStack(spacing: 6) {
                ForEach(starters, id: \.self) { starter in
                    StarterButton(text: starter) { model.send(starter) }
                }
            }
            .padding(.top, 18)
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct StarterButton: View {
    @Environment(\.typography) private var typography
    let text: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: typography.caption))
                .foregroundStyle(hover ? .primary : .secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(.primary.opacity(hover ? 0.1 : 0.05)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover in withAnimation(Motion.quick) { self.hover = hover } }
    }
}

// MARK: - Messages

/// The whole conversation as one attributed string, so a selection can start in a question and run
/// through the replies after it, and ⌘C copies exactly what is highlighted. The string only leaves
/// room for bubbles; TranscriptTextView paints them behind the ranges listed in `boxes`.
enum Transcript {
    /// A tinted rounded box behind a range of text. A box that `hugs` wraps the text it holds (a
    /// question); the others span the full width (an error).
    struct Box: Equatable {
        let range: NSRange
        let color: NSColor
        let hugs: Bool
        let padding: CGSize
        let radius: CGFloat
    }

    /// Space between messages.
    static let gap: CGFloat = 16

    static func build(_ messages: [Message], working: Bool, typography: Typography = Typography(),
                      width: CGFloat = Placement.defaultWidth - Metrics.inset * 2) -> (text: NSAttributedString, boxes: [Box]) {
        let out = NSMutableAttributedString()
        var boxes: [Box] = []
        let messages = messages.filter { !$0.isActionNote }
        for (index, message) in messages.enumerated() {
            let start = out.length
            switch message.kind {
            case .note:
                out.append(note(message, typography: typography))
            case .error:
                out.append(error(message.body, typography: typography))
                boxes.append(Box(range: NSRange(location: start, length: out.length - start),
                                 color: NSColor.systemOrange.withAlphaComponent(0.08), hugs: false,
                                 padding: CGSize(width: 10, height: 10), radius: 10))
            case .user:
                let body = question(message.body, typography: typography)
                boxes.append(Box(range: NSRange(location: start, length: body.length),
                                 color: NSColor.labelColor.withAlphaComponent(0.07), hugs: true,
                                 padding: CGSize(width: 12, height: 8), radius: Metrics.bubbleRadius))
                out.append(body)
                if let attachment = message.attachment {
                    out.append(NSAttributedString(string: "\n", attributes: out.attributes(at: out.length - 1, effectiveRange: nil)))
                    out.append(chip(attachment, snapshot: message.snapshot, typography: typography))
                }
            case .agent:
                out.append(reply(message, working: working, typography: typography, width: width))
            }
            guard index < messages.count - 1 else { break }
            // The break belongs to the message before it, so it carries that message's style.
            out.append(NSAttributedString(string: "\n", attributes: out.attributes(at: out.length - 1, effectiveRange: nil)))
            paragraphs(of: out, in: NSRange(location: start, length: out.length - start)) { style, _, last in
                if last { style.paragraphSpacing += gap }
            }
        }
        return (out, boxes)
    }

    /// Left-aligned text, with room on the left to distinguish a question from a reply.
    /// The box behind it is drawn by the text view.
    private static func question(_ body: String, typography: Typography) -> NSMutableAttributedString {
        let text = Markdown.inlineAttributed(body, font: .systemFont(ofSize: typography.body))
        paragraphs(of: text) { style, first, last in
            style.alignment = .left
            style.lineSpacing = 2
            style.firstLineHeadIndent = 40
            style.headIndent = 40
            style.tailIndent = -12
            if first { style.paragraphSpacingBefore = 8 }
            if last { style.paragraphSpacing = 8 }
        }
        return text
    }

    /// What went along with a question: the thumbnail, then the summary. Clicking the thumbnail
    /// opens the screenshot; the URL rides on the attachment character.
    private static func chip(_ text: String, snapshot: URL?, typography: Typography) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let attachment = NSTextAttachment()
        if let snapshot, let image = thumbnail(of: snapshot) {
            attachment.image = image
            attachment.bounds = CGRect(x: 0, y: -7, width: image.size.width, height: image.size.height)
            out.append(NSAttributedString(attachment: attachment))
            out.addAttribute(.snapshot, value: snapshot, range: NSRange(location: 0, length: out.length))
        } else {
            attachment.image = symbol("macwindow", color: .tertiaryLabelColor, size: 11)
            attachment.bounds = CGRect(x: 0, y: -2, width: 14, height: 11)
            out.append(NSAttributedString(attachment: attachment))
        }
        out.append(NSAttributedString(string: "  " + text, attributes: [
            .font: NSFont.systemFont(ofSize: typography.label), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        paragraphs(of: out) { style, _, _ in
            style.alignment = .right
            style.paragraphSpacingBefore = 6
            style.lineBreakMode = .byTruncatingMiddle
        }
        return out
    }

    private static func reply(_ message: Message, working: Bool, typography: Typography, width: CGFloat) -> NSAttributedString {
        let label = NSMutableParagraphStyle()
        label.paragraphSpacing = 5
        let out = NSMutableAttributedString(string: message.author + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: typography.label, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: label,
        ])
        if message.body.isEmpty {
            if working {
                out.append(NSAttributedString(string: "Thinking…", attributes: [
                    .font: NSFont.systemFont(ofSize: typography.body), .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
        } else {
            out.append(Markdown.attributed(message.body, typography: typography, width: width))
        }
        return out
    }

    private static func error(_ body: String, typography: Typography) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let icon = NSTextAttachment()
        icon.image = symbol("exclamationmark.triangle.fill", color: .systemOrange, size: 12)
        icon.bounds = CGRect(x: 0, y: -2, width: 14, height: 12)
        out.append(NSAttributedString(attachment: icon))
        out.append(NSAttributedString(string: "\t" + body, attributes: [
            .font: NSFont.systemFont(ofSize: typography.caption), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        paragraphs(of: out) { style, first, last in
            style.firstLineHeadIndent = first ? 10 : 32
            style.headIndent = 32
            style.tailIndent = -10
            style.tabStops = [NSTextTab(textAlignment: .left, location: 32)]
            if first { style.paragraphSpacingBefore = 10 }
            if last { style.paragraphSpacing = 10 }
        }
        return out
    }

    static func note(_ message: Message, typography: Typography = Typography()) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingMiddle
        style.paragraphSpacingBefore = 6
        style.paragraphSpacing = 6
        let out = NSMutableAttributedString()
        let body = message.body
        let name: String? = if body.hasPrefix("Moved to ") { "arrow.turn.down.right" }
            else if body.hasPrefix("Let go") { "macwindow" }
            else if body.hasPrefix("New ") && body.hasSuffix(" session") { "sparkles" }
            else if ["Clicked", "Typed", "Pressed", "Set", "Scrolled", "Focused", "Waited"].contains(where: { body.hasPrefix($0) }) { "hand.tap" }
            else { nil }
        if let name {
            let icon = NSTextAttachment()
            icon.image = symbol(name, color: .tertiaryLabelColor, size: typography.symbol)
            icon.bounds = CGRect(x: 0, y: -2, width: typography.symbol + 2, height: typography.symbol)
            out.append(NSAttributedString(attachment: icon))
            out.append(NSAttributedString(string: " "))
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: typography.note), .foregroundColor: NSColor.secondaryLabelColor,
        ]
        out.append(NSAttributedString(string: body, attributes: attributes))
        if let detail = message.noteDetail {
            let short = detail.count > 48 ? String(detail.prefix(24)) + "…" + String(detail.suffix(23)) : detail
            var lighter = attributes
            lighter[.foregroundColor] = NSColor.tertiaryLabelColor
            out.append(NSAttributedString(string: " — " + short, attributes: lighter))
        }
        out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
        return out
    }

    /// Runs `change` over the paragraph style of each paragraph in `range`, saying which are first and last.
    private static func paragraphs(of text: NSMutableAttributedString, in range: NSRange? = nil,
                                   _ change: (NSMutableParagraphStyle, _ first: Bool, _ last: Bool) -> Void) {
        let string = text.string as NSString
        let whole = range ?? NSRange(location: 0, length: text.length)
        var location = whole.location
        var first = true
        while location < whole.upperBound {
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            guard paragraph.length > 0 else { break }
            let clipped = NSIntersectionRange(paragraph, whole)
            let existing = text.attribute(.paragraphStyle, at: clipped.location, effectiveRange: nil) as? NSParagraphStyle
            let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            change(style, first, paragraph.upperBound >= whole.upperBound)
            text.addAttribute(.paragraphStyle, value: style, range: clipped)
            first = false
            location = paragraph.upperBound
        }
    }

    /// A symbol filled with one color, since template images do not take a tint inside an attachment.
    private static func symbol(_ name: String, color: NSColor, size: CGFloat) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return nil }
        return NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    private static let thumbnails: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 40
        return cache
    }()

    /// The screenshot scaled to fill a small rounded tile, rendered once so redraws do not touch the file.
    private static func thumbnail(of url: URL) -> NSImage? {
        if let cached = thumbnails.object(forKey: url as NSURL) { return cached }
        guard let source = NSImage(contentsOf: url), source.size.width > 0, source.size.height > 0 else { return nil }
        let size = CGSize(width: 34, height: 22)
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let rect = CGRect(origin: .zero, size: size)
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).addClip()
        let fill = max(size.width / source.size.width, size.height / source.size.height)
        let fitted = CGSize(width: source.size.width * fill, height: source.size.height * fill)
        source.draw(in: CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                               width: fitted.width, height: fitted.height))
        NSColor.separatorColor.setStroke()
        let border = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 4, yRadius: 4)
        border.lineWidth = 0.5
        border.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        thumbnails.setObject(image, forKey: url as NSURL)
        return image
    }
}

extension NSAttributedString.Key {
    /// On a thumbnail attachment: the screenshot it stands for.
    static let snapshot = NSAttributedString.Key("glue.snapshot")
}

/// The transcript in its own scroll view. Rebuilt whenever the messages change; the selection and the
/// scroll position survive the rebuild, and the view follows the bottom while a reply streams in unless
/// the reader has scrolled up to look at something.
struct TranscriptView: NSViewRepresentable {
    let messages: [Message]
    let working: Bool
    var typography = Typography()

    final class Coordinator {
        var messages: [Message] = []
        var working = false
        var typography: Typography?
        /// The text width the transcript was last laid out for; tables are measured against it.
        var width: CGFloat = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let view = TranscriptTextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.textContainerInset = CGSize(width: Metrics.inset, height: 12)
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]

        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TranscriptTextView else { return }
        let state = context.coordinator
        // A wider or narrower panel lays the tables out again for the new width.
        view.onWidthChange = { [weak scroll, weak state] in
            guard let scroll, let state else { return }
            Self.render(into: scroll, state: state, arrived: false)
        }
        guard state.messages != messages || state.working != working || state.typography != typography else { return }
        let arrived = state.messages.count != messages.count
        let submitted = Self.hasNewQuestion(before: state.messages, after: messages)
        state.messages = messages
        state.working = working
        state.typography = typography
        Self.render(into: scroll, state: state, arrived: arrived, submitted: submitted)
    }

    static func hasNewQuestion(before: [Message], after: [Message]) -> Bool {
        guard let question = after.last(where: { $0.kind == .user }) else { return false }
        return question.id != before.last(where: { $0.kind == .user })?.id
    }

    private static func render(into scroll: NSScrollView, state: Coordinator, arrived: Bool, submitted: Bool = false) {
        guard let view = scroll.documentView as? TranscriptTextView, let storage = view.textStorage else { return }
        let measured = view.bounds.width - view.textContainerInset.width * 2
        state.width = measured > 40 ? measured : Placement.width - Metrics.inset * 2

        let clip = scroll.contentView
        let atBottom = clip.bounds.maxY >= view.frame.maxY - 40
        let selection = view.selectedRanges

        let built = Transcript.build(state.messages, working: state.working, typography: state.typography ?? Typography(),
                                     width: state.width)
        storage.setAttributedString(built.text)
        view.boxes = built.boxes
        if let layout = view.textLayoutManager {
            layout.ensureLayout(for: layout.documentRange)
        }
        view.sizeToFit()

        // Streaming only appends, so the old selection still points at the same words.
        let length = built.text.length
        let kept = selection.compactMap { value -> NSValue? in
            let range = value.rangeValue
            guard range.location <= length else { return nil }
            return NSValue(range: NSRange(location: range.location, length: min(range.length, length - range.location)))
        }
        if !kept.isEmpty { view.setSelectedRanges(kept, affinity: .downstream, stillSelecting: false) }
        view.window?.invalidateCursorRects(for: view)

        if atBottom || submitted {
            DispatchQueue.main.async {
                // TextKit can revise the document height after sizeToFit. Reveal the actual
                // final character instead of scrolling to a height from the previous layout.
                let end = max(0, (view.string as NSString).length - 1)
                view.scrollRangeToVisible(NSRange(location: end, length: end > 0 ? 1 : 0))
                scroll.scrollToBottom(animated: false)
            }
        }
    }
}

/// NSTextView that paints bubbles behind ranges, opens a screenshot when its thumbnail is clicked,
/// and answers ⌘C and ⌘A itself since a menu bar app has no Edit menu to route them through.
final class TranscriptTextView: NSTextView {
    var boxes: [Transcript.Box] = [] {
        didSet { if boxes != oldValue { needsDisplay = true } }
    }
    var onWidthChange: () -> Void = {}

    override func setFrameSize(_ newSize: NSSize) {
        let changed = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        // Rebuilding mid-drag would relayout every frame; once the width settles is enough.
        if changed, !(window?.inLiveResize ?? false) { DispatchQueue.main.async { self.onWidthChange() } }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onWidthChange()
    }

    override func draw(_ rect: NSRect) {
        drawBoxes()
        super.draw(rect)
    }

    private func drawBoxes() {
        guard let layout = textLayoutManager, let container = textContainer else { return }
        let origin = textContainerOrigin
        for box in boxes {
            guard let range = textRange(box.range) else { continue }
            var union: CGRect?
            layout.enumerateTextSegments(in: range, type: .standard, options: [.rangeNotRequired]) { _, frame, _, _ in
                union = union.map { $0.union(frame) } ?? frame
                return true
            }
            guard var frame = union, !frame.isEmpty else { continue }
            if !box.hugs {
                frame.origin.x = 0
                frame.size.width = container.size.width
            }
            frame = frame.insetBy(dx: -box.padding.width, dy: -box.padding.height).offsetBy(dx: origin.x, dy: origin.y)
            box.color.setFill()
            NSBezierPath(roundedRect: frame, xRadius: box.radius, yRadius: box.radius).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let url = snapshots().first(where: { $0.frame.contains(point) })?.url {
            NSWorkspace.shared.open(url)
            return
        }
        super.mouseDown(with: event)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for snapshot in snapshots() { addCursorRect(snapshot.frame, cursor: .pointingHand) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers {
        case "c": copy(nil)
        case "a": selectAll(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    /// Where each screenshot thumbnail sits, in view coordinates.
    private func snapshots() -> [(frame: CGRect, url: URL)] {
        guard let storage = textStorage, let layout = textLayoutManager else { return [] }
        let origin = textContainerOrigin
        var found: [(frame: CGRect, url: URL)] = []
        storage.enumerateAttribute(.snapshot, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let url = value as? URL, let textRange = textRange(range) else { return }
            layout.enumerateTextSegments(in: textRange, type: .standard, options: [.rangeNotRequired]) { _, frame, _, _ in
                found.append((frame.offsetBy(dx: origin.x, dy: origin.y), url))
                return true
            }
        }
        return found
    }

    private func textRange(_ range: NSRange) -> NSTextRange? {
        guard let content = textLayoutManager?.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }
}

private extension NSScrollView {
    func scrollToBottom(animated: Bool) {
        guard let document = documentView else { return }
        let target = NSPoint(x: 0, y: max(0, document.frame.height - contentView.bounds.height))
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                contentView.animator().setBoundsOrigin(target)
            }
        } else {
            contentView.setBoundsOrigin(target)
        }
        reflectScrolledClipView(contentView)
    }
}

// MARK: - Composer

/// The question, with whatever the person drops, pastes, picks or dictates into it.
struct Composer: View {
    @Environment(\.typography) private var typography
    @ObservedObject var model: ChatModel
    @State private var text = ""
    @State private var files: [URL] = []
    @State private var dropping = false
    /// What was in the field when dictation started; the transcript is appended to it as it grows.
    @State private var dictationBase = ""
    @StateObject private var dictation = Dictation()
    @FocusState private var focused: Bool

    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !files.isEmpty {
                AttachmentStrip(files: files, typography: typography) { file in files.removeAll { $0 == file } }
            }
            TextField(model.free ? "Ask about your screen" : model.targetApp.isEmpty ? "Ask anything" : "Ask about \(model.targetApp)",
                      text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: typography.body))
                .lineLimit(1...8)
                .focused($focused)
                .onSubmit(send)
                .padding(.horizontal, 4)
                .padding(.top, 4)
            HStack(spacing: 6) {
                ModelMenu(model: model)
                Spacer()
                if let error = dictation.error {
                    Text(error).font(.system(size: typography.caption)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(error)
                }
                ToolButton(symbol: "paperclip", help: "Attach a file or picture (or drop or paste one here)", action: chooseFiles)
                if dictation.available {
                    ToolButton(symbol: dictation.listening ? "mic.fill" : "mic", active: dictation.listening,
                               help: dictation.listening ? "Stop dictating" : "Dictate", action: toggleDictation)
                }
                SendButton(running: model.running || model.acting, enabled: !isEmpty, action: model.running || model.acting ? model.stop : send)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .surface(radius: Metrics.fieldRadius)
        .overlay(RoundedRectangle(cornerRadius: Metrics.fieldRadius).strokeBorder(Color.accentColor, lineWidth: dropping ? 1.5 : 0))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear { focused = true }
        .onExitCommand { if model.running || model.acting { model.stop() } }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { providers in add(providers); return true }
        .onPasteCommand(of: [.fileURL, .image]) { providers in add(providers) }
        .onChange(of: dictation.transcript) { _, words in text = dictationBase + words }
        .animation(Motion.quick, value: dropping)
        .animation(Motion.quick, value: files)
    }

    private func send() {
        guard !isEmpty, !model.running else { return }
        if dictation.listening { dictation.stop() }
        model.send(text, files: files)
        text = ""
        files = []
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Attach to your question"
        // A menu bar app is never active; the chooser needs to be, so this is the one place glue comes forward.
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK else { return }
            files += panel.urls
        }
    }

    private func toggleDictation() {
        if !dictation.listening {
            dictationBase = isEmpty ? "" : text.trimmingCharacters(in: .whitespacesAndNewlines) + " "
        }
        dictation.toggle()
    }

    /// Dropped or pasted items: files by their URL, a picture that is not a file yet written out as PNG.
    private func add(_ providers: [NSItemProvider]) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    DispatchQueue.main.async { files.append(url) }
                }
            } else if provider.canLoadObject(ofClass: NSImage.self) {
                _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
                    guard let image = object as? NSImage, let url = UserFiles.write(image, named: "Pasted image") else { return }
                    DispatchQueue.main.async { files.append(url) }
                }
            }
        }
    }
}

/// The files waiting to go with the next question, each with a way to take it back out.
private struct AttachmentStrip: View {
    let files: [URL]
    let typography: Typography
    let onRemove: (URL) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(files, id: \.self) { file in
                    HStack(spacing: 5) {
                        if UserFiles.isImage(file), let image = NSImage(contentsOf: file) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                                .frame(width: 22, height: 16).clipShape(RoundedRectangle(cornerRadius: 3))
                        } else {
                            Image(systemName: "doc").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Text(file.lastPathComponent).font(.system(size: typography.label))
                            .lineLimit(1).truncationMode(.middle).frame(maxWidth: 140)
                        Button { onRemove(file) } label: {
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove")
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 4)
        }
    }
}

/// A small round button next to Send: attach, dictate.
private struct ToolButton: View {
    let symbol: String
    var active = false
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? Color.white : Color.secondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.clear)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .animation(Motion.snap, value: active)
    }
}

private struct SendButton: View {
    let running: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: running ? "stop.fill" : "arrow.up")
                .font(.system(size: running ? 9 : 12, weight: .bold))
                .foregroundStyle(running || enabled ? Color.white : Color.secondary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 26)
                .background(Circle().fill(running ? AnyShapeStyle(Color.primary.opacity(0.75))
                                          : enabled ? AnyShapeStyle(Color.accentColor)
                                          : AnyShapeStyle(Color.primary.opacity(0.08))))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled && !running)
        .help(running ? "Stop (Esc)" : "Send (Return)")
        .animation(Motion.snap, value: running)
        .animation(Motion.snap, value: enabled)
    }
}

enum Markdown {
    /// Bold, italics, code and links; line breaks stay as written.
    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let guarded = guardStrong(UserFiles.encodeLinkSpaces(text))
        return (try? AttributedString(markdown: guarded, options: options)) ?? AttributedString(guarded)
    }

    /// CommonMark will not close `**` when the closer sits between punctuation and a letter, which is
    /// how Korean reads: "**14/17회(82%)**였습니다". Each `**…**` pair outside code is wrapped in
    /// private marks before parsing; `inlineAttributed` makes the span bold and drops the marks.
    static let strongOpen = "\u{E000}", strongClose = "\u{E001}"

    static func guardStrong(_ text: String) -> String {
        var out = ""
        var open = false
        var code = false
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character == "`" { code.toggle() }
            if !code, character == "*", next < text.endIndex, text[next] == "*" {
                let after = text.index(after: next)
                if !open, after < text.endIndex, !text[after].isWhitespace {
                    out += strongOpen; open = true; index = after; continue
                }
                if open, !text[text.index(before: index)].isWhitespace {
                    out += strongClose; open = false; index = after; continue
                }
            }
            out.append(character)
            index = next
        }
        if open, let range = out.range(of: strongOpen, options: .backwards) { out.replaceSubrange(range, with: "**") }
        return out
    }

    enum Block: Hashable {
        case paragraph(String)
        case heading(String)
        case item(marker: String, text: String, depth: Int)
        case code(String)
        case table(header: [String], rows: [[String]], alignments: [TableAlignment])
    }

    enum TableAlignment: Hashable {
        case left, center, right
    }

    /// Just enough block structure for chat replies: headings, lists, fenced code, tables, paragraphs.
    static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: [String]?

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }

        let lines = text.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let lines = code {
                    blocks.append(.code(lines.joined(separator: "\n")))
                    code = nil
                } else {
                    flush()
                    code = []
                }
                continue
            }
            if code != nil {
                code?.append(line)
                continue
            }
            if let header = cells(trimmed), index < lines.count,
               let separators = cells(lines[index]), separators.count == header.count,
               separators.allSatisfy({ $0.range(of: #"^:?-{2,}:?$"#, options: .regularExpression) != nil }) {
                flush()
                index += 1
                var rows: [[String]] = []
                while index < lines.count, let row = cells(lines[index]) {
                    rows.append(Array((row + Array(repeating: "", count: header.count)).prefix(header.count)))
                    index += 1
                }
                let alignments: [TableAlignment] = separators.map {
                    $0.hasSuffix(":") ? ($0.hasPrefix(":") ? .center : .right) : .left
                }
                blocks.append(.table(header: header, rows: rows, alignments: alignments))
                continue
            }
            let depth = (line.prefix { $0 == " " }.count) / 2
            if trimmed.isEmpty {
                flush()
            } else if let range = trimmed.range(of: #"^#{1,6} "#, options: .regularExpression) {
                flush()
                blocks.append(.heading(String(trimmed[range.upperBound...])))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flush()
                blocks.append(.item(marker: "•", text: String(trimmed.dropFirst(2)), depth: depth))
            } else if let range = trimmed.range(of: #"^\d+[.)] "#, options: .regularExpression) {
                flush()
                let marker = trimmed[range].trimmingCharacters(in: .whitespaces)
                blocks.append(.item(marker: marker, text: String(trimmed[range.upperBound...]), depth: depth))
            } else {
                paragraph.append(trimmed)
            }
        }
        if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    private static func cells(_ line: String) -> [String]? {
        var line = Substring(line.trimmingCharacters(in: .whitespaces))
        guard line.contains("|") else { return nil }
        if line.hasPrefix("|") { line = line.dropFirst() }
        if line.hasSuffix("|"), !line.hasSuffix("\\|") { line = line.dropLast() }
        // Escaped pipes belong to the cell, not the table structure.
        var cells: [String] = []
        var cell = ""
        var escaped = false
        for character in line {
            if character == "|", !escaped {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(character)
            }
            escaped = character == "\\" && !escaped
        }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }
}
extension Markdown {
    /// The block structure as one attributed string for NSTextView.
    static func attributed(_ text: String, typography: Typography = Typography(),
                           width: CGFloat = Placement.defaultWidth - Metrics.inset * 2) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: typography.body)
        let blocks = blocks(text)
        for (index, block) in blocks.enumerated() {
            let last = index == blocks.count - 1
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacing = last ? 0 : 8
            let piece: NSMutableAttributedString
            switch block {
            case .table(let header, let rows, let alignments):
                let table = table(header: header, rows: rows, alignments: alignments, font: body, width: width)
                if !last {
                    let range = (table.string as NSString).paragraphRange(for: NSRange(location: table.length - 1, length: 0))
                    let existing = table.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
                    let ending = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                    ending.paragraphSpacing = 8
                    table.addAttribute(.paragraphStyle, value: ending, range: range)
                    table.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: ending]))
                }
                out.append(table)
                continue
            case .paragraph(let text):
                piece = inlineAttributed(text, font: body)
            case .heading(let text):
                piece = inlineAttributed(text, font: .systemFont(ofSize: typography.body, weight: .semibold))
                style.paragraphSpacingBefore = index == 0 ? 0 : 4
            case .item(let marker, let text, let depth):
                let indent = CGFloat(depth) * 14 + 2
                let hang = indent + (marker == "•" ? 14 : 20)
                piece = NSMutableAttributedString(string: marker + "\t",
                    attributes: [.font: body, .foregroundColor: NSColor.secondaryLabelColor])
                piece.append(inlineAttributed(text, font: body))
                style.firstLineHeadIndent = indent
                style.headIndent = hang
                style.tabStops = [NSTextTab(textAlignment: .left, location: hang)]
                if case .item = blocks[safe: index + 1] ?? .paragraph("") { style.paragraphSpacing = 4 }
            case .code(let text):
                piece = NSMutableAttributedString(string: text, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: typography.code, weight: .regular),
                    .foregroundColor: NSColor.labelColor,
                    .backgroundColor: NSColor.labelColor.withAlphaComponent(0.05),
                ])
                style.lineSpacing = 2
            }
            if !last { piece.append(NSAttributedString(string: "\n")) }
            piece.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: piece.length))
            out.append(piece)
        }
        return out
    }

    /// Tabs keep the transcript on TextKit 2, with ordinary selectable text in every cell.
    private static func table(header: [String], rows: [[String]], alignments: [TableAlignment],
                              font: NSFont, width: CGFloat) -> NSMutableAttributedString {
        let bold = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        let rendered = ([header] + rows).enumerated().map { index, row in
            row.map { inlineAttributed($0.replacingOccurrences(of: "\t", with: " "), font: index == 0 ? bold : font) }
        }
        let available = max(1, width - 1)
        let gutter = min(16, available / CGFloat(header.count * 2))
        let contentWidths = header.indices.map { column in
            rendered.map { $0[column].size().width }.max() ?? 0
        }
        let total = contentWidths.reduce(0, +)
        guard total + gutter * CGFloat(header.count) <= available else {
            return stacked(rendered, font: font)
        }
        let widths = contentWidths.map { $0 + gutter }
        var position: CGFloat = 1
        let tabs = widths.enumerated().map { column, width -> NSTextTab in
            defer { position += width }
            switch alignments[column] {
            case .left: return NSTextTab(textAlignment: .left, location: position)
            case .center: return NSTextTab(textAlignment: .center, location: position + (width - gutter) / 2)
            case .right: return NSTextTab(textAlignment: .right, location: position + width - gutter)
            }
        }
        let out = NSMutableAttributedString()
        for (index, cells) in rendered.enumerated() {
            let row = NSMutableAttributedString()
            for (column, cell) in cells.enumerated() {
                row.append(NSAttributedString(string: "\t", attributes: [.font: font]))
                row.append(truncated(cell, width: max(0, widths[column] - gutter)))
            }
            row.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            let style = NSMutableParagraphStyle()
            style.tabStops = tabs
            style.defaultTabInterval = available + 1
            style.lineBreakMode = .byTruncatingTail
            style.lineSpacing = 2
            style.paragraphSpacing = index == 0 ? 2 : 0
            row.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: row.length))
            out.append(row)
            if index == 0 {
                let ruleWidth = min(available, widths.reduce(0, +))
                let rule = NSTextAttachment()
                rule.image = NSImage(size: CGSize(width: ruleWidth, height: 1), flipped: false) { rect in
                    NSColor.separatorColor.setFill()
                    rect.fill()
                    return true
                }
                rule.bounds = CGRect(x: 0, y: 0, width: ruleWidth, height: 1)
                let line = NSMutableAttributedString(attachment: rule)
                line.append(NSAttributedString(string: "\n"))
                let ruleStyle = NSMutableParagraphStyle()
                ruleStyle.minimumLineHeight = 1
                ruleStyle.maximumLineHeight = 1
                ruleStyle.paragraphSpacing = 2
                line.addAttributes([.font: NSFont.systemFont(ofSize: 1), .paragraphStyle: ruleStyle],
                                   range: NSRange(location: 0, length: line.length))
                out.append(line)
            }
        }
        // Leave the final paragraph open so the next block/message owns the line break.
        if out.length > 0 { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }

    /// Rows as short records when the columns will not fit side by side: the first cell as the
    /// row's title, then each remaining column as "header  value", wrapping as text does.
    private static func stacked(_ rendered: [[NSAttributedString]], font: NSFont) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        let header = rendered[0]
        let label = NSFont.systemFont(ofSize: font.pointSize - 1)
        for cells in rendered.dropFirst() {
            let title = NSMutableAttributedString()
            let name = cells[0].length > 0 ? cells[0] : header[0]
            title.append(name)
            title.addAttribute(.font, value: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold),
                               range: NSRange(location: 0, length: title.length))
            let titleStyle = NSMutableParagraphStyle()
            titleStyle.lineSpacing = 2
            titleStyle.paragraphSpacing = 1
            title.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            title.addAttribute(.paragraphStyle, value: titleStyle, range: NSRange(location: 0, length: title.length))
            out.append(title)
            for column in 1..<cells.count {
                let line = NSMutableAttributedString(string: header[column].string + "  ", attributes: [
                    .font: label, .foregroundColor: NSColor.secondaryLabelColor,
                ])
                line.append(cells[column])
                line.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 2
                style.firstLineHeadIndent = 12
                style.headIndent = 12
                style.paragraphSpacing = column == cells.count - 1 ? 8 : 1
                line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
                out.append(line)
            }
        }
        if out.length > 0 { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }

    private static func truncated(_ cell: NSAttributedString, width: CGFloat) -> NSAttributedString {
        // Half a point of slack: the widths come back through a sum and a difference, and a last-bit
        // error there used to shave a character off the widest cell.
        guard cell.size().width > width + 0.5, cell.length > 0 else { return cell }
        let attributes = cell.attributes(at: cell.length - 1, effectiveRange: nil)
        let ellipsis = NSAttributedString(string: "…", attributes: attributes)
        guard ellipsis.size().width <= width else { return NSAttributedString(string: "") }
        let result = NSMutableAttributedString(attributedString: cell)
        while result.length > 0, result.size().width + ellipsis.size().width > width {
            let range = (result.string as NSString).rangeOfComposedCharacterSequence(at: result.length - 1)
            result.deleteCharacters(in: range)
        }
        result.append(ellipsis)
        return result
    }

    /// Inline markdown with the fonts resolved, since NSTextView does not read presentation intents.
    static func inlineAttributed(_ text: String, font: NSFont) -> NSMutableAttributedString {
        let parsed = inline(text)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor]
            var traits: NSFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if intent.contains(.emphasized) { traits.insert(.italic) }
            if intent.contains(.code) {
                attributes[.font] = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
                attributes[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.06)
            } else if traits.isEmpty {
                attributes[.font] = font
            } else {
                attributes[.font] = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            // A bare path the model wrote becomes a file URL, so clicking it opens the file instead of failing.
            if let link = run.link { attributes[.link] = UserFiles.resolvedLink(link) }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        // Spans guarded before parsing (see guardStrong): bold the words between the marks, drop the marks.
        let string = out.string as NSString
        var search = NSRange(location: 0, length: string.length)
        var spans: [NSRange] = []
        while search.length > 0 {
            let open = string.range(of: strongOpen, range: search)
            guard open.location != NSNotFound else { break }
            let rest = NSRange(location: open.upperBound, length: string.length - open.upperBound)
            let close = string.range(of: strongClose, range: rest)
            guard close.location != NSNotFound else { break }
            spans.append(NSRange(location: open.location, length: close.upperBound - open.location))
            search = NSRange(location: close.upperBound, length: string.length - close.upperBound)
        }
        for span in spans.reversed() {
            let inner = NSRange(location: span.location + 1, length: span.length - 2)
            out.enumerateAttribute(.font, in: inner) { value, range, _ in
                guard let current = value as? NSFont else { return }
                let bold = NSFont(descriptor: current.fontDescriptor.withSymbolicTraits(current.fontDescriptor.symbolicTraits.union(.bold)),
                                  size: current.pointSize) ?? current
                out.addAttribute(.font, value: bold, range: range)
            }
            out.deleteCharacters(in: NSRange(location: span.upperBound - 1, length: 1))
            out.deleteCharacters(in: NSRange(location: span.location, length: 1))
        }
        out.mutableString.replaceOccurrences(of: strongOpen, with: "**", options: [], range: NSRange(location: 0, length: out.length))
        out.mutableString.replaceOccurrences(of: strongClose, with: "**", options: [], range: NSRange(location: 0, length: out.length))
        return out
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
