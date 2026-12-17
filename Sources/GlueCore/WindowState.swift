import Foundation

/// A published view of observations, not an atomic capture of the application.
package struct WindowState: Codable {
    package struct Observation: Codable, Equatable {
        var source: String
        var value: String
        var observedAt: Date
    }
    package struct Property: Codable, Equatable {
        enum Status: String, Codable { case observed, needsRefresh, conflict, unknown }
        var status: Status
        var evidence: [Observation]
        static func unknown() -> Self { Self(status: .unknown, evidence: []) }
        static func observed(_ value: String?, at: Date, source: String = "AX") -> Self {
            guard let value else { return .unknown() }
            return Self(status: .observed, evidence: [.init(source: source, value: value, observedAt: at)])
        }
        // Call only after matching entity and property semantics, never just screen position.
        mutating func merge(_ observation: Observation) {
            if let old = evidence.first(where: { $0.source == observation.source }), old.observedAt > observation.observedAt { return }
            evidence.removeAll { $0.source == observation.source }
            evidence.append(observation)
            status = Set(evidence.map(\.value)).count > 1 ? .conflict : .observed
        }
    }
    package struct Element: Codable {
        var id: Int
        var parent: Int?
        var properties: [String: Property]
        var generation: String = ""
        var line: String = ""
        var presence: String = "present"
        mutating func invalidate() {
            for key in Array(properties.keys) where properties[key]?.evidence.isEmpty == false { properties[key]?.status = .needsRefresh }
        }
    }
    package struct Coverage: Codable {
        var offscreenRequested: Bool
        var cutShort: Bool
        var omitted: Int
        var above: Int
        var below: Int
        var partial: Bool
    }
    package struct Picture: Codable {
        var path: String
        var observedAt: Date
        var screenRect: [Double]
        var pixelsPerPoint: Double
        var needsRefresh: Bool
    }
    package struct ActionResult: Codable {
        var command: String
        var basedOnRevision: Int
        var outcome: String
        var requestedChangeObserved = false
        var taskResultVerified = false
    }
    package var schemaVersion = 1
    package var attachmentID: String
    package var revision: Int
    package var publishedAt: Date
    package var pid: Int32
    package var app: String
    package var title: Property
    package var elements: [Element]
    package var coverage: Coverage
    package var picture: Picture?
    package var lastAction: ActionResult?
    package var documentText: Property? = nil
    package var token: String { "\(attachmentID):\(revision)" }

    package mutating func invalidate() {
        revision += 1
        publishedAt = Date()
        title.status = title.evidence.isEmpty ? .unknown : .needsRefresh
        for i in elements.indices {
            for key in Array(elements[i].properties.keys) where elements[i].properties[key]?.evidence.isEmpty == false {
                elements[i].properties[key]?.status = .needsRefresh
            }
        }
        picture?.needsRefresh = true
        documentText?.status = .needsRefresh
    }
    package func render(since previous: WindowState?) -> String {
        let active = elements.filter { $0.presence == "present" }
        var lines = ["state-token: \(token)"]
        if title.status == .needsRefresh || active.contains(where: { $0.properties.values.contains { $0.status == .needsRefresh } }) {
            lines.append("State changed during observation; affected information needs refresh before use.")
        }
        if let previous, previous.attachmentID == attachmentID {
            let old = Dictionary(previous.elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var changes = 0
            for entry in elements {
                if let before = old[entry.id], before.generation == entry.generation {
                    if entry.line != before.line || entry.presence != before.presence || entry.parent != before.parent ||
                        entry.properties.mapValues({ $0.status }) != before.properties.mapValues({ $0.status }) ||
                        entry.properties.mapValues({ $0.evidence.map(\.value) }) != before.properties.mapValues({ $0.evidence.map(\.value) }) {
                        lines.append("~ " + entry.line + (entry.presence == "present" ? "" : " [\(entry.presence)]")); changes += 1
                    }
                } else if entry.presence == "present" { lines.append("+ " + entry.line); changes += 1 }
            }
            lines.append(changes == 0 ? "unchanged · \(active.count) accessibility elements; visual content may have changed" : "changed · \(changes) lines (--full for everything)")
        } else {
            lines += active.map(\.line)
            lines.append("full · \(active.count) elements")
        }
        if coverage.cutShort { lines.append("cut short · further elements unobserved") }
        if coverage.omitted > 0 { lines.append("… \(coverage.omitted) omitted (use --full)") }
        if coverage.above + coverage.below > 0 { lines.append("out of view · \(coverage.above) above, \(coverage.below) below" + (coverage.partial ? " (lower bounds)" : "")) }
        return lines.joined(separator: "\n")
    }

    // A cached full read or retained history can exceed the ordinary listing size.
    mutating func capListing() {
        guard elements.count > 400 else { return }
        coverage.omitted = max(coverage.omitted, elements.count - 400)
        elements.removeLast(elements.count - 400)
    }

    package func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var object = try JSONSerialization.jsonObject(with: encoder.encode(self)) as! [String: Any]
        object["stateToken"] = token
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
}
