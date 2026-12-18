import AppKit
import GlueCore

/// Geometry for display only. Never use a preview to address input or decide a window closed.
final class WindowFollow {
    private let read: () -> CGRect?
    private var inFlight = false
    private var pending: ((CGRect) -> Void)?
    private var revision = 0

    init(read: @escaping () -> CGRect?) { self.read = read }

    convenience init(_ window: TargetWindow) {
        // Read the original AX element, even if another window covers it exactly.
        // Window-list queries here can contend with AppKit's own frame commit.
        let element = window.element
        self.init { Self.snapshot(element) ?? HandState.frame(element) }
    }

    // Fetch position and size in one round trip, including during live resize.
    private static func snapshot(_ element: AXUIElement) -> CGRect? {
        var result: CFArray?
        let names = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var position = CGPoint.zero, size = CGSize.zero
        guard AXUIElementCopyMultipleAttributeValues(element, names, [], &result) == .success,
              let pair = result as? [Any], pair.count == 2,
              pair.allSatisfy({ CFGetTypeID($0 as CFTypeRef) == AXValueGetTypeID() }),
              AXValueGetValue(pair[0] as! AXValue, .cgPoint, &position),
              AXValueGetValue(pair[1] as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    func invalidate() {
        pending = nil
        revision += 1
    }

    /// Skip intermediate ticks during a slow read. A new gesture supersedes its result.
    func sample(_ apply: @escaping (CGRect) -> Void) {
        guard !inFlight else {
            // Preserve the last move even if the drag ends during a slow read.
            pending = apply
            return
        }
        inFlight = true
        let started = revision
        DispatchQueue.global(qos: .userInteractive).async { [weak self, read] in
            let bounds = read()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if started == revision, let bounds { apply(bounds) }
                inFlight = false
                if let next = pending {
                    pending = nil
                    sample(next)
                }
            }
        }
    }
}

/// Input only retargets the spring. The display link owns position and velocity.
struct PanelMotion {
    // Run the same spring slightly faster, keeping the existing long-frame limit.
    private static let playbackRate: CGFloat = 1.08
    private(set) var spring: GluePanelMotion?

    mutating func settle(from origin: CGPoint, to goal: CGPoint) {
        if spring == nil, origin != goal { spring = GluePanelMotion(at: origin) }
        spring?.goal = goal
    }

    mutating func step(dt: CGFloat) -> CGPoint? {
        guard var motion = spring else { return nil }
        spring = motion.step(dt: min(dt * Self.playbackRate, 1.0 / 30)) ? nil : motion
        return motion.position
    }
}
