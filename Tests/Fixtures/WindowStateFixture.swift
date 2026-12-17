import AppKit

// Standalone fixture. Control-file changes exercise real AX notifications without keyboard input.
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let control = CommandLine.arguments[1]
let panel = NSPanel(contentRect: NSRect(x: 40, y: 40, width: 300, height: 140), styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
panel.title = "glue state reuse fixture"
var amount = NSTextField(frame: NSRect(x: 20, y: 70, width: 180, height: 28))
amount.stringValue = "42"
amount.setAccessibilityLabel("Fixture amount")
let label = NSTextField(labelWithString: "Other")
label.frame = NSRect(x: 20, y: 25, width: 180, height: 24)
panel.contentView?.addSubview(amount)
panel.contentView?.addSubview(label)
panel.orderBack(nil)
var last = ""
let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
    try? amount.stringValue.write(toFile: control + ".observed", atomically: true, encoding: .utf8)
    guard let text = try? String(contentsOfFile: control, encoding: .utf8), text != last else { return }
    last = text
    let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { return }
    if parts[0] == "value" {
        amount.stringValue = parts[1]
        NSAccessibility.post(element: amount, notification: .valueChanged)
    } else if parts[0] == "replace" {
        let old = amount
        amount = NSTextField(frame: old.frame)
        amount.stringValue = parts[1]
        amount.setAccessibilityLabel("Fixture amount")
        old.removeFromSuperview()
        panel.contentView?.addSubview(amount)
        NSAccessibility.post(element: panel, notification: .layoutChanged)
    } else if parts[0] == "move" {
        amount.frame.origin.x = CGFloat(Double(parts[1]) ?? 20)
        NSAccessibility.post(element: panel, notification: .layoutChanged)
    } else if parts[0] == "other" {
        label.stringValue = parts[1]
        NSAccessibility.post(element: label, notification: .valueChanged)
    }
}
app.run()
