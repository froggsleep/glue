import AppKit
import GlueCore

/// A separate package, using only public API. No GUI input or permission prompts.
@main struct CoreHost {
    @MainActor static func main() async {
        let frame = GluePanelLayout.frame(for: CGRect(x: 100, y: 100, width: 600, height: 500),
                                          on: CGRect(x: 0, y: 0, width: 1440, height: 900), width: 360)
        precondition(frame.minX == 708 && frame.height == 500)
        var motion = GluePanelMotion(at: frame.origin)
        precondition(motion.step(dt: 1 / 60))
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        let result = await session.perform(["state"])
        precondition(!result.ok && result.error != nil)
        let wire = await session.handle(Data(#"{"protocol":1,"id":"x","args":["state"]}"#.utf8), actor: "CoreHost")
        precondition(String(decoding: wire, as: UTF8.self).contains(#""id":"x""#))
        precondition(!GlueProtocol.capabilities.commands.isEmpty)
        // Drag-to-attach is public too; calling it would read the screen, so only link it here.
        let _: (NSPoint) -> GlueWindowTarget? = GlueWindowTarget.under
        _ = GlueDropHighlight.self
        await session.detach()
        precondition(!session.actionsEnabled && !session.isAttached)
        print("GlueCore imported without glue: detached request refused and teardown completed")
    }
}
