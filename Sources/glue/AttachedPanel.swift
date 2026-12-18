import GlueCore
import AppKit
import SwiftUI
import Combine

/// A panel that takes typing without pulling focus away from the app it sits beside.
final class AttachedPanel: NSPanel {
    enum DragPhase { case changed(start: NSPoint), ended }

    init(chat: ChatModel, onDetach: @escaping () -> Void, onDrag: @escaping (DragPhase) -> Void) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Placement.width, height: 480),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false
        )
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        // An empty toolbar gives the panel the same corner radius as the windows it sits beside.
        toolbar = NSToolbar()
        toolbarStyle = .unifiedCompact
        isMovable = false
        // Only the width gives: the side edges can be dragged to read more per line. The height follows the window.
        minSize = NSSize(width: Placement.minWidth, height: Placement.minHeight)
        maxSize = NSSize(width: Placement.maxWidth, height: CGFloat.greatestFiniteMagnitude)
        delegate = self
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        animationBehavior = .none
        self.onDrag = onDrag

        let host = NSHostingView(rootView: ChatView(model: chat, onDetach: onDetach))
        // The panel's size comes from the window it follows, never from its content.
        host.sizingOptions = []
        contentView = Self.backdrop(around: host)
    }

    /// Liquid glass where the system has it, so more of the window behind shows through; a popover material before that.
    private static func backdrop(around host: NSView) -> NSView {
        let container = PanelBackdrop(host: host)
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = Metrics.panelRadius
            glass.contentView = container
            return glass
        }
        let backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = Metrics.panelRadius
        backdrop.layer?.masksToBounds = true
        container.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            container.topAnchor.constraint(equalTo: backdrop.topAnchor),
            container.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
        ])
        return backdrop
    }

    /// Sit just above one window of another app, in the ordinary stack, instead of floating over everything.
    func stack(above windowNumber: Int?) {
        level = .normal
        if let windowNumber { order(.above, relativeTo: windowNumber) } else { orderBack(nil) }
    }

    /// Beside a window it is that window's panel, out of Mission Control and ⌘` cycling; let go and
    /// asking about the whole screen, it stands on its own and Mission Control shows it.
    func setAttached(_ attached: Bool) {
        collectionBehavior = attached ? [.fullScreenAuxiliary, .transient] : [.fullScreenAuxiliary, .managed]
    }

    func float() {
        level = .floating
        orderFrontRegardless()
    }

    private var onDrag: (DragPhase) -> Void = { _ in }
    static let headerHeight: CGFloat = 44

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Fade in while sliding the last few points out from the window it belongs to.
    func present(at frame: NSRect, from side: CGFloat) {
        alphaValue = 0
        setFrame(frame.offsetBy(dx: -side * 10, dy: 0), display: false)
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            animator().alphaValue = 1
            animator().setFrame(frame, display: true)
        }
    }

    func dismiss() {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: {
            // Holds the panel until the fade finishes, even after its attachment is gone.
            self.orderOut(nil)
            self.alphaValue = 1
        })
    }

    /// The header row is a handle: drag it onto another window to move the panel there.
    /// Handled here rather than in SwiftUI so the first click works even when the panel is not key.
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown,
              event.locationInWindow.y > frame.height - Self.headerHeight,
              event.locationInWindow.x < frame.width - 100 else {  // the header buttons
            super.sendEvent(event)
            return
        }
        let start = NSEvent.mouseLocation
        var dragging = false
        // Poll as well as wait: if the button-up is ever lost, the drag still ends when the button is.
        while NSEvent.pressedMouseButtons & 1 == 1 {
            let next = nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                 until: Date().addingTimeInterval(0.05), inMode: .eventTracking, dequeue: true)
            if next?.type == .leftMouseUp { break }
            let now = NSEvent.mouseLocation
            if !dragging, hypot(now.x - start.x, now.y - start.y) < 3 { continue }
            if !dragging { NSCursor.closedHand.push() }
            dragging = true
            onDrag(.changed(start: start))
        }
        if dragging {
            NSCursor.pop()
            onDrag(.ended)
        }
    }
}

/// Resolves the dynamic tint again whenever the system appearance changes.
private final class PanelBackdrop: NSView {
    private let tint = NSView()
    private var observation: AnyCancellable?

    init(host: NSView) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Metrics.panelRadius
        layer?.masksToBounds = true
        tint.wantsLayer = true
        for child in [tint, host] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: leadingAnchor),
                child.trailingAnchor.constraint(equalTo: trailingAnchor),
                child.topAnchor.constraint(equalTo: topAnchor),
                child.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        observation = Settings.shared.$background.sink { [weak self] value in self?.updateTint(value) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTint(Settings.shared.background)
    }

    private func updateTint(_ value: Double) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tint.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(value / 100).cgColor
            CATransaction.commit()
        }
    }
}

extension AttachedPanel: NSWindowDelegate {
    /// Dragging any edge or corner changes the width only.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(width: frameSize.width, height: sender.frame.height)
    }
}
