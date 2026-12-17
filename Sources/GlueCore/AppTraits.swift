import AppKit
import Foundation

/// What glue can learn about an app from its bundle, without asking which app it is.
/// Branches on a trait shared by every app that has it (a UI toolkit's accessibility bridge,
/// a declared web URL handler, a scripting dictionary command), never on a bundle identifier.
package enum AppTraits {
    package enum Toolkit: Hashable {
        /// Qt's Cocoa platform plugin. Its accessibility bridge applies AXValue outside the
        /// editor's document model and can crash in accessibilitySelectedChildren (Qt Creator 20).
        case qt
        /// A bundled Java runtime (Swing/AWT accessibility bridge). Reading some attributes of an
        /// inactive app creates transient proxies whose destruction makes the editor stale (IntelliJ).
        case java
    }

    private static let lock = NSLock()
    private static var toolkitCache: [pid_t: Set<Toolkit>] = [:]
    private static var webCache: [pid_t: Bool] = [:]
    private static var dictionaryCache: [pid_t: String] = [:]

    package static func toolkits(_ pid: pid_t) -> Set<Toolkit> {
        lock.lock()
        if let known = toolkitCache[pid] { lock.unlock(); return known }
        lock.unlock()
        let found = NSRunningApplication(processIdentifier: pid)?.bundleURL.map(toolkits(bundle:)) ?? []
        lock.lock(); toolkitCache[pid] = found; lock.unlock()
        return found
    }

    package static func uses(_ toolkit: Toolkit, pid: pid_t) -> Bool { toolkits(pid).contains(toolkit) }

    package static func toolkits(bundle: URL) -> Set<Toolkit> {
        let contents = bundle.appendingPathComponent("Contents")
        let files = FileManager.default
        func exists(_ path: String) -> Bool { files.fileExists(atPath: contents.appendingPathComponent(path).path) }
        var found = Set<Toolkit>()
        if exists("PlugIns/platforms/libqcocoa.dylib") || exists("Frameworks/QtGui.framework") { found.insert(.qt) }
        let plugins = (try? files.contentsOfDirectory(atPath: contents.appendingPathComponent("PlugIns").path)) ?? []
        if exists("jbr") || exists("runtime/Contents/Home") || exists("Java")
            || plugins.contains(where: { $0.hasSuffix(".jdk") || $0.hasSuffix(".jre") }) { found.insert(.java) }
        return found
    }

    /// Whether the app declares itself a handler of http(s) URLs, the way every web browser does.
    package static func handlesWebURLs(_ pid: pid_t) -> Bool {
        lock.lock()
        if let known = webCache[pid] { lock.unlock(); return known }
        lock.unlock()
        let info = NSRunningApplication(processIdentifier: pid)?.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary } ?? [:]
        let found = declaresWebSchemes(info)
        lock.lock(); webCache[pid] = found; lock.unlock()
        return found
    }

    package static func declaresWebSchemes(_ info: [String: Any]) -> Bool {
        let types = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        return types.contains { type in
            (type["CFBundleURLSchemes"] as? [String] ?? []).contains { ["http", "https"].contains($0.lowercased()) }
        }
    }

    /// The app's AppleScript dictionary (sdef) text, empty when it ships none.
    package static func scriptingDictionary(_ pid: pid_t) -> String {
        lock.lock()
        if let known = dictionaryCache[pid] { lock.unlock(); return known }
        lock.unlock()
        var text = ""
        if let url = NSRunningApplication(processIdentifier: pid)?.bundleURL, let bundle = Bundle(url: url),
           let name = bundle.infoDictionary?["OSAScriptingDefinition"] as? String,
           let path = bundle.path(forResource: (name as NSString).deletingPathExtension,
                                  ofType: (name as NSString).pathExtension.isEmpty ? "sdef" : (name as NSString).pathExtension) {
            text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        }
        lock.lock(); dictionaryCache[pid] = text; lock.unlock()
        return text
    }
}
