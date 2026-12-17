import Foundation

/// Validates evidence for a one-character input probe on an otherwise opaque document.
/// This value never posts input or grants access by itself. Acquisition must supply actual
/// frame/dispatch timestamps from the same monotonic clock, not CLI response timestamps.
package enum MarkerObservation {
    package struct Identity: Codable, Equatable {
        var pid: Int32
        var window: UInt32
        var frame: [Double]
        var frontPID: Int32
        var keyWindow: UInt32
        var document: String
        var diskSize: Int
        var diskSHA256: String
    }
    package struct Line: Codable, Equatable {
        var text: String
        var bounds: [Double]
    }
    package struct Snapshot: Codable {
        var identity: Identity
        var capturedAt: UInt64?
        var title: String
        /// Only a document-scoped observation may supply this value. Window chrome
        /// never does, even if it names the current document and returns false.
        var modification: DocumentModification.Evidence
        var modified: Bool? { modification.documentModified }
        var lines: [Line]
    }
    package struct Receipt: Codable {
        var accepted: Bool
        var reason: String
        var frameDelayNanoseconds: UInt64?
    }
    package static func validate(before: Snapshot, after: Snapshot, dispatchAt: UInt64?,
                         targetLine: Int, marker: String) -> Receipt {
        func reject(_ reason: String, _ delay: UInt64? = nil) -> Receipt {
            Receipt(accepted: false, reason: reason, frameDelayNanoseconds: delay)
        }
        let id = before.identity
        guard id.pid > 0, id.window > 0, id.frontPID == id.pid, id.keyWindow == id.window,
              id.frame.count == 4, id.frame.allSatisfy(\.isFinite), id.frame[2] > 0, id.frame[3] > 0,
              !id.document.isEmpty, id.diskSize >= 0,
              id.diskSHA256.count == 64, id.diskSHA256.allSatisfy({ $0.isHexDigit }),
              id == after.identity else { return reject("document, window, geometry, revision or focus is unknown or changed") }
        guard let beforeAt = before.capturedAt, let dispatchAt, let afterAt = after.capturedAt,
              beforeAt <= dispatchAt, dispatchAt < afterAt else {
            return reject("ordered frame and dispatch timestamps are missing")
        }
        let delay = afterAt - dispatchAt
        guard delay <= 50_000_000 else { return reject("post-key frame exceeded 50 ms", delay) }
        guard before.modified == false, after.modified == true,
              !before.title.isEmpty, before.title == after.title else {
            return reject("clean-to-modified transition was not observed", delay)
        }
        guard marker.unicodeScalars.count == 1,
              let scalar = marker.unicodeScalars.first,
              !CharacterSet.controlCharacters.contains(scalar),
              !CharacterSet.whitespacesAndNewlines.contains(scalar),
              before.lines.count >= 2, before.lines.count == after.lines.count,
              before.lines.indices.contains(targetLine),
              !before.lines.contains(where: { $0.text.contains(marker) }),
              Set(before.lines.map { Data($0.text.utf8) }).count == before.lines.count else {
            return reject("marker or visible line identity is ambiguous", delay)
        }
        for index in before.lines.indices {
            let a = before.lines[index], b = after.lines[index]
            guard a.bounds.count == 4, b.bounds.count == 4,
                  a.bounds.allSatisfy(\.isFinite), b.bounds.allSatisfy(\.isFinite),
                  a.bounds[2] > 0, a.bounds[3] > 0, b.bounds[2] > 0, b.bounds[3] > 0 else {
                return reject("line geometry is unknown", delay)
            }
            let expected = a.text + (index == targetLine ? marker : "")
            guard Data(b.text.utf8) == Data(expected.utf8),
                  abs(a.bounds[0] - b.bounds[0]) <= 2,
                  abs(a.bounds[1] - b.bounds[1]) <= 2,
                  abs(a.bounds[3] - b.bounds[3]) <= 2,
                  index == targetLine || abs(a.bounds[2] - b.bounds[2]) <= 2 else {
                return reject("marker appeared outside the target line or the viewport changed", delay)
            }
        }
        return Receipt(accepted: true, reason: "one marker observed at the target line end", frameDelayNanoseconds: delay)
    }
}
