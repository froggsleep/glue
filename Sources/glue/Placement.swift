import GlueCore
import AppKit

enum Placement {
    static let defaultWidth: CGFloat = 360
    static let minWidth: CGFloat = 300
    static let maxWidth: CGFloat = 1000
    static let gap: CGFloat = 8
    static let minHeight: CGFloat = 280
    private static let widthKey = "panelWidth"

    /// The width the reader last dragged a panel to, shared by every panel and every app.
    static var width: CGFloat {
        get {
            let stored = UserDefaults.standard.double(forKey: widthKey)
            return stored > 0 ? min(max(stored, minWidth), maxWidth) : defaultWidth
        }
        set { UserDefaults.standard.set(Double(min(max(newValue, minWidth), maxWidth)), forKey: widthKey) }
    }

    /// Beside the window on the right, else on the left, else laid over the window's right edge at full width:
    /// a panel the reader widened stays wide rather than shrinking to whatever room is left.
    /// The height follows the window; a longer conversation scrolls inside the panel.
    static func frame(for window: NSRect, on screen: NSRect) -> NSRect {
        GluePanelLayout.frame(for: window, on: screen, width: width, minHeight: minHeight, gap: gap)
    }

    /// The slot beside a window, on the screen that holds most of it.
    static func home(beside window: NSRect) -> NSRect? {
        guard let visible = (screen(containing: window) ?? NSScreen.main)?.visibleFrame else { return nil }
        return frame(for: window, on: visible)
    }

    /// Window-server bounds (top-left origin) to AppKit (bottom-left origin).
    static func appKitRect(_ bounds: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height)
    }

    static func screen(containing rect: NSRect) -> NSScreen? { WindowGeometry.screen(containing: rect) }
}
