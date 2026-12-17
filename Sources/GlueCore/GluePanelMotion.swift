import AppKit

/// A damped spring on one point: the panel's motion toward wherever it should be.
public struct GluePanelMotion {
    public var position: NSPoint
    public var velocity = CGVector.zero
    public var goal: NSPoint
    /// Stiffness and damping ratio: brisk — at rest within about a fifth of a second — with just enough
    /// overshoot left that it reads as settling, not sliding.
    public static let stiffness: CGFloat = 520
    public static let dampingRatio: CGFloat = 0.86

    public init(at point: NSPoint) {
        position = point
        goal = point
    }

    /// Advance by dt. Returns true once at rest on the goal.
    public mutating func step(dt: CGFloat) -> Bool {
        let dx = goal.x - position.x, dy = goal.y - position.y
        if abs(dx) < 0.5, abs(dy) < 0.5, abs(velocity.dx) < 4, abs(velocity.dy) < 4 {
            position = goal
            velocity = .zero
            return true
        }
        let damping = 2 * Self.dampingRatio * Self.stiffness.squareRoot()
        velocity.dx += (Self.stiffness * dx - damping * velocity.dx) * dt
        velocity.dy += (Self.stiffness * dy - damping * velocity.dy) * dt
        position.x += velocity.dx * dt
        position.y += velocity.dy * dt
        return false
    }
}
