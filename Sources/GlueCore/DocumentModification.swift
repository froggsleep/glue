import Foundation

/// A native window's edited flag can aggregate several buffers, omit disconnected
/// buffers, or remain false for an autosaving document. It is never document-clean proof.
package enum DocumentModification {
    package struct Evidence: Codable, Equatable {
        let pid: Int32
        let document: String
        let windowEdited: Bool?
        let source: String
        let reason: String

        // No document-scoped producer has been established for this observation.
        // Keeping the scope explicit prevents marker/Undo callers from promoting it.
        var documentModified: Bool? { nil }
    }
}
