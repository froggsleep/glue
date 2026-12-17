import AppKit

package enum WindowGeometry {
    package static func screen(containing rect: NSRect) -> NSScreen? {
        NSScreen.screens.max { a, b in
            let x = a.frame.intersection(rect), y = b.frame.intersection(rect)
            return (x.isNull ? 0 : x.width * x.height) < (y.isNull ? 0 : y.width * y.height)
        }
    }
}
