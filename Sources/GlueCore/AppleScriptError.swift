import Foundation

/// osascript appends the actual error number after the message. Numbers in paths,
/// quoted values and source offsets do not identify a failure.
package enum AppleScriptError {
    package static func number(_ error: String) -> Int? {
        let text = error.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = text.range(of: #"\(-?[0-9]+\)\z"#, options: .regularExpression) else { return nil }
        return Int(text[range].dropFirst().dropLast())
    }

    /// Custom guard replies also require the script's own message; a native app
    /// error with the same positive number does not prove that no write was sent.
    package static func isGuard(_ error: String, code: Int, message: String) -> Bool {
        let text = error.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = "glue: \(message) (\(code))"
        return text == suffix || text.hasSuffix(": " + suffix)
    }
}
