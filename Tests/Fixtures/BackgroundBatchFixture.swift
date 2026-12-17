import AppKit
final class Fixture: NSObject {
    func record(_ message: String) {
        let line = "\(Date()) \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
    let root = URL(fileURLWithPath: "/tmp/glue-batch-fixture", isDirectory: true)
    var windows: [NSWindow] = []
    var fields: [NSTextField] = []
    var panels: [NSSavePanel] = []
    func start() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (index, label) in ["A", "B"].enumerated() {
            let window = NSWindow(contentRect: NSRect(x: 40 + index * 50, y: 90 + index * 40, width: 420, height: 180),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "glue batch fixture " + label
            window.isReleasedWhenClosed = false
            let input = NSTextField(string: "Original " + label)
            input.frame = NSRect(x: 20, y: 90, width: 360, height: 30)
            input.setAccessibilityLabel("Batch input " + label)
            window.contentView?.addSubview(input)
            window.initialFirstResponder = input
            for (title, action, x) in [("Save test file", #selector(save(_:)), 20), ("Open test file", #selector(openFile(_:)), 210)] {
                let button = NSButton(title: title, target: self, action: action)
                button.tag = index
                button.frame = NSRect(x: x, y: 25, width: 180, height: 30)
                window.contentView?.addSubview(button)
            }
            window.orderBack(nil)
            windows.append(window); fields.append(input)
        }
    }
    @objc func save(_ sender: NSButton) {
        let panel = NSSavePanel(); panels.append(panel)
        panel.directoryURL = root
        panel.nameFieldStringValue = "fixture-save.txt"
        panel.beginSheetModal(for: windows[sender.tag]) { [self] response in
            record("save callback response=\(response.rawValue) url=\(panel.url?.path ?? "nil") name=\(panel.nameFieldStringValue)")
            guard response == .OK, let url = panel.url,
                  url.deletingLastPathComponent().resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path else { record("save rejected by fixture guard"); return }
            do {
                try fields[sender.tag].stringValue.write(to: url, atomically: true, encoding: .utf8)
                record("write completed \(url.path)")
            } catch { record("write failed \(error)") }
        }
    }
    @objc func openFile(_ sender: NSButton) {
        let panel = NSOpenPanel(); panels.append(panel)
        panel.directoryURL = root
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: windows[sender.tag]) { [self] response in
            guard response == .OK, let url = panel.url,
                  url.deletingLastPathComponent().resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            fields[sender.tag].stringValue = text
        }
    }
}
let application = NSApplication.shared
application.setActivationPolicy(.regular)
let fixture = Fixture()
try fixture.start()
application.run()
