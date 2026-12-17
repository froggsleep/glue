import AppKit

/// The host owns its conversation and permission switch; core owns window actions.
package protocol HandConversation: AnyObject {
    var hands: Bool { get }
    var acting: Bool { get set }
    var handActorName: String { get }
    func noteAction(_ text: String)
}
package protocol HandAttachment: AnyObject {
    var id: UUID { get }
    var target: TargetWindow? { get }
    var handConversation: any HandConversation { get }
}
package struct HandConfiguration {
    package var foregroundControl: () -> Bool = { false }
    package var screenshotSize: () -> Int = { 1600 }
    package var captureDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("GlueCore-captures")
    package init(foregroundControl: @escaping () -> Bool = { false }, screenshotSize: @escaping () -> Int = { 1600 }, captureDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("GlueCore-captures")) {
        self.foregroundControl = foregroundControl
        self.screenshotSize = screenshotSize
        self.captureDirectory = captureDirectory
    }
}
