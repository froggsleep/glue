import AppKit
import GlueCore

/// A preview belongs to one drag. Only the lookup runs off the main thread.
/// Never queue a trail of obsolete cursor positions behind a slow application.
final class DragHover {
    struct Hit {
        let element: AXUIElement
        let bounds: CGRect  // AppKit coordinates
    }

    private static let queue = DispatchQueue(label: "glue.drag.hover", qos: .userInitiated)
    private let lookup: (CGPoint) -> Hit?
    private let preview: (Hit?) -> Void
    private var latest: CGPoint?
    private var inFlight = false
    private var cancelled = false
    private var visible: Hit?

    init(lookup: @escaping (CGPoint) -> Hit?, preview: @escaping (Hit?) -> Void) {
        self.lookup = lookup
        self.preview = preview
    }

    static func windowLookup() -> (CGPoint) -> Hit? {
        // Freeze z-order for this preview only. Repeated WindowServer queries can stall
        // AppKit commits even on a worker queue. Drop still checks the live list.
        let windows = TargetWindow.visibleWindows()
        let height = NSScreen.screens.first?.frame.height ?? 0
        return { point in
            let probe = CGPoint(x: point.x, y: height - point.y)
            guard let (element, _, bounds) = TargetWindow.element(atScreenPoint: probe, in: windows) else { return nil }
            return Hit(element: element, bounds: CGRect(x: bounds.minX, y: height - bounds.maxY,
                                                       width: bounds.width, height: bounds.height))
        }
    }

    func move(to point: CGPoint) {
        guard !cancelled else { return }
        latest = point
        if let visible, !visible.bounds.contains(point) { show(nil) }
        if !inFlight { start(point) }
    }

    func cancel() {
        cancelled = true
        show(nil)
    }

    private func show(_ hit: Hit?) {
        if let visible, let hit, visible.bounds == hit.bounds, CFEqual(visible.element, hit.element) { return }
        if visible == nil && hit == nil { return }
        visible = hit
        preview(hit)
    }

    private func start(_ point: CGPoint) {
        inFlight = true
        Self.queue.async { [weak self, lookup] in
            guard self != nil else { return }
            let hit = lookup(point)
            // sendEvent runs a nested tracking loop until mouse-up.
            RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
                guard let self, !cancelled, let latest else { return }
                inFlight = false
                if latest == point || hit?.bounds.contains(latest) == true { show(hit) }
                if latest != point { start(latest) }
            }
        }
    }
}
