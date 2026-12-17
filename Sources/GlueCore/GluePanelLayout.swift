import AppKit

/// Panel geometry in AppKit screen coordinates; the host owns width preferences.
public enum GluePanelLayout {
    public static func frame(for window: NSRect, on screen: NSRect, width: CGFloat, minHeight: CGFloat = 280, gap: CGFloat = 8) -> NSRect {
        let width = min(width, screen.width)
        let height = max(min(window.height, screen.height), minHeight)
        var y = window.maxY - height
        y = min(max(y, screen.minY), screen.maxY - height)

        let right = window.maxX + gap
        if right + width <= screen.maxX {
            return NSRect(x: right, y: y, width: width, height: height)
        }
        let left = window.minX - gap - width
        if left >= screen.minX {
            return NSRect(x: left, y: y, width: width, height: height)
        }
        let inside = min(window.maxX, screen.maxX) - gap - width
        return NSRect(x: max(inside, screen.minX), y: y, width: width, height: height)
    }

}
