import AppKit
import WebKit

// Local WebKit page with an out-of-process DOM value readback for installed CLI tests.
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let control = CommandLine.arguments[1]
let panel = NSPanel(contentRect: NSRect(x: 360, y: 40, width: 420, height: 300),
                    styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
panel.title = "glue web state fixture"
let web = WKWebView(frame: panel.contentView!.bounds)
web.autoresizingMask = [.width, .height]
panel.contentView!.addSubview(web)
web.loadHTMLString("""
<!doctype html><title>glue web state fixture</title>
<label>Web amount <input id="amount" aria-label="Web amount" value="42"></label>
<p id="other">Other</p>
""", baseURL: nil)
panel.orderBack(nil)
var last = ""
let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
    guard !web.isLoading else { return }
    web.evaluateJavaScript("document.getElementById('amount').value") { value, error in
        if let value = value as? String { try? value.write(toFile: control + ".observed", atomically: true, encoding: .utf8) }
    }
    guard let text = try? String(contentsOfFile: control, encoding: .utf8), text != last else { return }
    last = text
    let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2, let data = try? JSONSerialization.data(withJSONObject: parts[1], options: .fragmentsAllowed),
          let value = String(data: data, encoding: .utf8) else { return }
    let code: String
    switch parts[0] {
    case "value": code = "document.getElementById('amount').value = \(value)"
    case "other": code = "document.getElementById('other').textContent = \(value)"
    case "replace": code = "let old = document.getElementById('amount'); let next = old.cloneNode(); next.value = \(value); old.replaceWith(next)"
    default: return
    }
    web.evaluateJavaScript("(() => { " + code + " })()") { _, error in
        if let error { try? error.localizedDescription.write(toFile: control + ".error", atomically: true, encoding: .utf8) }
    }
}
app.run()
