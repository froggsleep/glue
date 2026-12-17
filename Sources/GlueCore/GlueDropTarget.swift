import AppKit

/// Another app's window that a dragged host panel could attach to.
public struct GlueWindowTarget: Sendable, Equatable {
    public let processID: Int32
    /// The WindowServer number `GlueSession.attach(processID:windowID:)` takes.
    public let windowID: UInt32
    /// AppKit screen coordinates.
    public let frame: CGRect
    public let appName: String?

    /// The topmost window under an AppKit screen point that glue can attach to.
    /// The host's own windows are skipped, so the panel being dragged never finds itself.
    @MainActor public static func under(_ point: NSPoint) -> GlueWindowTarget? {
        guard let (element, app, bounds) = TargetWindow.element(under: point),
              let number = BackgroundKeyRelay.exactNumber(element) else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return GlueWindowTarget(processID: app.processIdentifier, windowID: number,
                                frame: CGRect(x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height),
                                appName: app.localizedName)
    }
}

/// A ring in the accent colour over the window a dragged panel would land on.
/// A window that already has a panel gets a grey ring and no fill: dropping there does nothing.
/// Use it from the main thread.
public final class GlueDropHighlight {
    private let ring = CALayer()
    private var current: CGRect?

    private lazy var window: NSWindow = {
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        // Above the window it marks, below the panel being dragged.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        window.hasShadow = false
        window.animationBehavior = .none
        let view = NSView()
        view.wantsLayer = true
        ring.cornerRadius = 14
        ring.cornerCurve = .continuous
        ring.borderWidth = 3
        view.layer?.addSublayer(ring)
        window.contentView = view
        return window
    }()

    public init() {}

    /// Rings `frame` (AppKit screen coordinates). Returns true when the ring moved to a different window.
    @discardableResult
    public func show(over windowFrame: NSRect, taken: Bool) -> Bool {
        let frame = windowFrame.insetBy(dx: -3, dy: -3)
        let moved = current != frame
        current = frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = CGRect(origin: .zero, size: frame.size)
        let tint = taken ? NSColor.secondaryLabelColor : NSColor.controlAccentColor
        ring.borderColor = tint.cgColor
        ring.backgroundColor = taken ? nil : tint.withAlphaComponent(0.1).cgColor
        CATransaction.commit()
        window.setFrame(frame, display: true)
        if moved {
            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                window.animator().alphaValue = 1
            }
        }
        return moved
    }

    public func hide() {
        current = nil
        window.orderOut(nil)
    }
}
