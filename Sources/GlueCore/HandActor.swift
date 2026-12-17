import Foundation
import Darwin

/// Identity is descriptive, not authentication; the socket token remains the access check.
package enum HandActor {
    package struct ProcessEntry {
        let name: String
        let parent: pid_t
    }

    package static func resolve(explicit: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
                        parent: pid_t = getppid(), lookup: (pid_t) -> ProcessEntry? = process) -> String {
        if let explicit { return explicit }
        if let agent = environment["GLUE_AGENT"], !agent.isEmpty { return agent }
        var pid = parent
        var fallback: String?
        for _ in 0..<8 {
            guard pid > 1, let entry = lookup(pid) else { break }
            let name = URL(fileURLWithPath: entry.name).lastPathComponent
            if fallback == nil, !name.isEmpty { fallback = name }
            let lower = name.lowercased()
            if ["claude", "codex", "hermes", "openclaw", "node", "python", "terminal", "iterm", "ghostty", "warp", "alacritty", "kitty"].contains(where: { lower.contains($0) }) {
                return name
            }
            guard entry.parent != pid else { break }
            pid = entry.parent
        }
        return fallback ?? "unknown"
    }

    private static func process(_ pid: pid_t) -> ProcessEntry? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let name: String
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 { name = String(cString: path) }
        else { name = withUnsafePointer(to: &info.pbi_comm) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
        } }
        return ProcessEntry(name: name, parent: pid_t(info.pbi_ppid))
    }

    package static func panel(_ display: String) -> String { "glue · \(display)" }
    package static func note(_ text: String, actor: String, ownActor: String) -> String {
        actor == ownActor ? text : "\(actor) · \(text.prefix(1).lowercased())\(text.dropFirst())"
    }
}
