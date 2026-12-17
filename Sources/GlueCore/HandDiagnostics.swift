import AppKit

/// Optional observations from one operation. Never encode this type into an issue.
package struct HandDiagnostics: Codable {
    package var origin, reason: String?
    package var changedProperty, propertyStatus: String?
    package var axError, scriptError: Int?

    package var macOS, osBuild, chip, model, architecture, language: String?
    package var appVersion, appBuild, appArchitecture: String?
    package var toolkits: [String]?
    package var foreground, accessibility, recording, monitoring, panel: Bool?
    package var displays: Int?
    package var scale: Double?
    package var windowRole, windowSubrole: String?
    package var width, height: Int?
    package var minimized, fullScreen, activeSpace: Bool?
    package var elements, readMS, settleMS: Int?
    package var complete, pageLoading, batchStepFailed: Bool?
    package var role, subrole: String?
    package var ancestors, actions, routes: [String]?
    package var enabled, focused, editable, settable, web, sheet, popover: Bool?
    package var verification: String?
    package var appeared, disappeared, changed: Int?
    package var focusChanged, windowChanged, frontChanged: Bool?
    package var length: String?
    package var scripts: [String]?
    package var newline: Bool?
    package var key, direction: String?
    package var menuDepth: Int?

    package init() {}

    mutating func failure(_ reply: HandReply) {
        origin = reply.origin ?? origin
        reason = reply.reason ?? reason
        changedProperty = reply.changedProperty ?? changedProperty
        propertyStatus = reply.propertyStatus ?? propertyStatus
        axError = reply.axError ?? axError
        scriptError = reply.scriptError ?? scriptError
    }

    package enum Route: String {
        case axPress, axAction, axFocus, axValue, axText, axSelection, axWrite, axRaise
        case pointerClick, pointerMove, pointerDrag, scroll, keyEvent, backgroundRelay, documentScript, pageScript
    }

    private static func system(_ key: String) -> String? {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0, size < 256 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(cString: bytes)
    }

    private static let machine: HandDiagnostics = {
        var d = HandDiagnostics()
        let os = ProcessInfo.processInfo.operatingSystemVersion
        d.macOS = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        d.osBuild = system("kern.osversion")
        d.model = system("hw.model")
        d.chip = system("machdep.cpu.brand_string")
        #if arch(arm64)
        d.architecture = "arm64"
        #else
        d.architecture = "x86_64"
        #endif
        d.language = Locale.preferredLanguages.first.flatMap { Locale(identifier: $0).language.languageCode?.identifier }
        return d
    }()

    /// Runs on the log queue. No AX queries, permission prompts or report-time lookups.
    mutating func environment(app: NSRunningApplication?) {
        let m = Self.machine
        macOS = m.macOS
        osBuild = m.osBuild
        model = m.model
        chip = m.chip
        architecture = m.architecture
        language = m.language
        accessibility = AXIsProcessTrusted()
        recording = CGPreflightScreenCaptureAccess()
        monitoring = CGPreflightListenEventAccess()
        guard let app, !app.isTerminated else { return }
        let info = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary }
        appVersion = info?["CFBundleShortVersionString"] as? String
        appBuild = info?["CFBundleVersion"] as? String
        switch app.executableArchitecture {
        case NSBundleExecutableArchitectureARM64: appArchitecture = "arm64"
        case NSBundleExecutableArchitectureX86_64: appArchitecture = "x86_64"
        default: break
        }
        let pid = app.processIdentifier
        var traits = Set(toolkits ?? [])
        if AppTraits.uses(.qt, pid: pid) { traits.insert("Qt") }
        if AppTraits.uses(.java, pid: pid) { traits.insert("Java") }
        if WebAccess.isChromiumFamily(pid) { traits.insert("Chromium") }
        if !traits.isEmpty { toolkits = traits.sorted() }
    }

    mutating func window(_ frame: CGRect, screens: [NSScreen]) {
        width = Int(exactly: (frame.width / 10).rounded() * 10)
        height = Int(exactly: (frame.height / 10).rounded() * 10)
        guard let first = screens.first else { return }
        let center = CGPoint(x: frame.midX, y: first.frame.height - frame.midY)
        if let screen = screens.first(where: { $0.frame.contains(center) }) { scale = Double(screen.backingScaleFactor) }
    }

    mutating func control(_ element: AXUIElement, in state: HandState) {
        let nodes = state.sourceNodes
        guard let i = nodes.firstIndex(where: { CFEqual($0.element, element) }) else { return }
        let a = nodes[i].attributes
        role = a.role
        subrole = a[kAXSubroleAttribute] as? String
        enabled = a[kAXEnabledAttribute] as? Bool
        focused = a[kAXFocusedAttribute] as? Bool
        editable = a["AXEditable"] as? Bool
        var depth = nodes[i].depth
        var parents = [String]()
        for parent in nodes[..<i].reversed() where parent.depth < depth {
            depth = parent.depth
            parents.append(parent.attributes.role)
            if depth == 0 { break }
        }
        ancestors = Array(parents.prefix(4))
        web = parents.contains("AXWebArea")
        sheet = parents.contains("AXSheet")
        popover = parents.contains("AXPopover")
    }

    mutating func changes(from before: HandState, to after: HandState) {
        var old = Dictionary(before.entries.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        var added = 0, updated = 0
        for entry in after.entries {
            guard let prior = old.removeValue(forKey: entry.number) else { added += 1; continue }
            if prior.text != entry.text || prior.frame != entry.frame || prior.observedValue != entry.observedValue {
                updated += 1
            }
        }
        appeared = added
        disappeared = old.count
        changed = updated
        func focus(_ state: HandState) -> Int? {
            let claims = state.entries.lazy.filter { $0.properties["focused"]?.evidence.first?.value == "true" }.prefix(2)
            return claims.count == 1 ? claims.first?.number : nil
        }
        let a = focus(before), b = focus(after)
        if a != nil || b != nil { focusChanged = a != b }
        if let a = before.sourceWindow, let b = after.sourceWindow {
            let oldTitle = before.sourceNodes.first?.attributes[kAXTitleAttribute] as? String
            let newTitle = after.sourceNodes.first?.attributes[kAXTitleAttribute] as? String
            windowChanged = a != b || oldTitle != newTitle
        }
    }

    package static func safeKey(_ value: String) -> String? {
        let parts = value.lowercased().split(separator: "+", omittingEmptySubsequences: false)
        guard (1...5).contains(parts.count), let key = parts.last,
              parts.dropLast().allSatisfy({ ["cmd", "command", "alt", "opt", "option", "ctrl", "control", "shift"].contains($0) }) else { return nil }
        guard Hands.keys[String(key)] != nil || key == "forwarddelete",
              key.count > 1 || (parts.count > 1 && key.wholeMatch(of: #/[a-z0-9]/#) != nil) else { return nil }
        return parts.joined(separator: "+")
    }

    mutating func arguments(_ request: HandRequest, publicText: Bool) {
        switch request.command {
        case "menu": menuDepth = request.args.first.flatMap { try? Hands.menuPath($0).count }
        case "scroll":
            if let word = request.args.dropFirst().first, ["up", "down", "left", "right"].contains(word) { direction = word }
        case "key": key = request.args.first.flatMap(Self.safeKey)
        case "type", "set":
            guard publicText, let text = HandAudit.input(request),
                  role != "AXSecureTextField", subrole != "AXSecureTextField" else { return }
            switch text.count {
            case 0: length = "0"
            case 1...10: length = "1-10"
            case 11...100: length = "11-100"
            case 101...1000: length = "101-1000"
            default: length = "1000+"
            }
            newline = text.contains(where: \.isNewline)
            var found = Set<String>()
            for scalar in text.unicodeScalars {
                switch scalar.value {
                case 0...127: found.insert("ASCII")
                case 0x1100...0x11ff, 0x3130...0x318f, 0xa960...0xa97f, 0xac00...0xd7ff: found.insert("Hangul")
                case 0x2e80...0x9fff, 0xf900...0xfaff, 0x20000...0x323af: found.insert("CJK")
                default: found.insert(scalar.properties.isEmoji ? "emoji" : "other")
                }
            }
            scripts = found.sorted()
        default: break
        }
    }
}
