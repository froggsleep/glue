import AppKit

/// What a host sends along with a question: the attached window (or the whole screen) as a
/// picture and as text — the same capture the glue app makes before each question.
/// It only reads, so it needs no action grant.
public struct GlueContext: Sendable {
    public let app: String
    public let title: String
    /// Accessibility text of the window, capped at `characterLimit`.
    public let text: String
    /// True when the window has more text than `characterLimit`.
    public let truncated: Bool
    /// PNG bytes of the window, or nil when it could not be taken (`note` says why).
    public let screenshot: Data?
    /// Why the picture is missing, if it is.
    public let note: String?
    /// True when nothing was attached and the whole screen was captured instead.
    public let wholeScreen: Bool

    public static let characterLimit = Capture.maxChars

    package init(_ context: WindowContext) {
        app = context.app
        title = context.title
        text = context.text
        truncated = context.text.hasSuffix(Capture.cutMark)
        screenshot = context.imagePath.flatMap { try? Data(contentsOf: $0) }
        note = context.note
        wholeScreen = context.wholeScreen
        if let path = context.imagePath { try? FileManager.default.removeItem(at: path) }
    }
}

extension GlueSession {
    /// The attached window now, or nil when nothing is attached.
    public func context(maxDimension: Int = 1600) async -> GlueContext? {
        guard let target else { return nil }
        let captured = await Capture.context(of: target, into: captureDirectory, maxDimension: maxDimension)
        // A window swapped mid-capture would mix two windows into one answer.
        guard self.target === target else { return nil }
        return GlueContext(captured)
    }

    /// The screen under `panelFrame` (AppKit coordinates), minus this app's windows, with the front window's text.
    public static func screenContext(under panelFrame: NSRect, into directory: URL) async -> GlueContext {
        GlueContext(await Capture.screen(under: panelFrame, into: directory))
    }
}
