import GlueCore
import AppKit

if CommandLine.arguments.count > 1 {
    exit(HandClient.run(Array(CommandLine.arguments.dropFirst())))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
