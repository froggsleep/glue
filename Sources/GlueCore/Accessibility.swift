import ApplicationServices

package enum Accessibility {
    package static var isTrusted: Bool { AXIsProcessTrusted() }

    package static func promptIfNeeded() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
}
