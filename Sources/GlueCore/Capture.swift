import AppKit
import ScreenCaptureKit

/// What gets sent with a question: the attached window only, as a picture and as text.
package struct WindowContext {
    package static func preview(_ target: TargetWindow, _ url: URL, _ state: String) -> WindowContext {
        WindowContext(app: target.appName, title: target.currentTitle, imagePath: url, text: state, note: nil)
    }

    package let app: String
    package let title: String
    package let imagePath: URL?
    package var text: String
    package let note: String?   // why the picture is missing, if it is
    package var wholeScreen = false
    package var hands = false
    package var handsUnavailable = false

    /// What the chip under a question says: how much of the window went along.
    package var detail: String {
        var parts: [String] = []
        if imagePath != nil { parts.append("Screenshot") }
        if !text.isEmpty { parts.append("\(text.count.formatted()) characters") }
        return parts.isEmpty ? "Nothing readable" : parts.joined(separator: " · ")
    }


}

package enum Capture {
    package static let maxChars = 20_000
    /// How a question's text ends when `maxChars` cut it.
    package static let cutMark = "\n…"

    package static func context(of target: TargetWindow, into directory: URL, readWindowText: Bool = true, maxDimension: Int = 1600) async -> WindowContext {
        async let text = readWindowText ? readText(target.element) : ""
        var imagePath: URL?
        var note: String?
        if !CGPreflightScreenCaptureAccess() {
            note = "no Screen Recording permission — text only"
        } else {
            do {
                imagePath = try await screenshot(target, into: directory, maxDimension: maxDimension).url
            } catch {
                note = error.localizedDescription
            }
        }
        return WindowContext(app: target.appName, title: target.currentTitle,
                             imagePath: imagePath, text: await text, note: note)
    }

    /// The eye is off but the hands are on: the window's name only — no screenshot, no text — so the
    /// model knows it may act and reads the window itself with `glue state` when it needs to.
    package static func handsOnly(of target: TargetWindow) -> WindowContext {
        WindowContext(app: target.appName, title: target.currentTitle, imagePath: nil, text: "", note: nil)
    }

    /// The whole screen a free panel sits on, minus glue's own windows, plus the text of the front window.
    package static func screen(under panelFrame: NSRect, into directory: URL) async -> WindowContext {
        let front = TargetWindow.frontmostElement()
        async let text = frontText(front?.0)
        let screen = WindowGeometry.screen(containing: panelFrame) ?? NSScreen.main
        var imagePath: URL?
        var note: String?
        if !CGPreflightScreenCaptureAccess() {
            note = "no Screen Recording permission — text only"
        } else {
            do {
                imagePath = try await screenshot(of: screen, into: directory)
            } catch {
                note = error.localizedDescription
            }
        }
        return WindowContext(app: front?.1.localizedName ?? "", title: screen?.localizedName ?? "Screen",
                             imagePath: imagePath, text: await text, note: note, wholeScreen: true)
    }

    // MARK: - Picture

    private static func screenshot(of screen: NSScreen?, into directory: URL) async throws -> URL {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let id = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else {
            throw CaptureError.windowNotFound
        }
        let mine = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let limit: CGFloat = 2000
        let fit = min(1, limit / max(CGFloat(display.width) * scale, CGFloat(display.height) * scale))
        config.width = Int(CGFloat(display.width) * scale * fit)
        config.height = Int(CGFloat(display.height) * scale * fit)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return try write(image, named: "screen", into: directory)
    }

    /// Removes PNGs in `directory` last written before `now - age`; returns how many went.
    /// How long to keep them is the person's choice in Settings.
    @discardableResult
    package static func prune(_ directory: URL, olderThan age: TimeInterval = 24 * 60 * 60, now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return 0 }
        let cutoff = now.addingTimeInterval(-age)
        var removed = 0
        for file in files where file.pathExtension == "png" {
            guard let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  date < cutoff, (try? fm.removeItem(at: file)) != nil else { continue }
            removed += 1
        }
        return removed
    }

    private static func write(_ image: CGImage, named name: String, into directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("\(name)-\(UUID().uuidString).png")
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CaptureError.encode }
        try data.write(to: url)
        return url
    }

    /// A window picture and how many of its pixels make one screen point.
    package struct Shot {
        let url: URL
        let pixelsPerPoint: CGFloat
        /// The screen area in the picture: the window, and any sheet that reaches past it.
        let area: CGRect
    }

    package static func screenshot(_ target: TargetWindow, into directory: URL, maxDimension: Int = 1600) async throws -> Shot {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let frame = target.screenFrame else { throw CaptureError.windowNotFound }
        let candidates = content.windows.filter { $0.owningApplication?.processID == target.pid }
        // Other Spaces can contain same-sized documents at the same coordinates. Capture only
        // the exact attached window; geometry alone is acceptable only when it is unambiguous.
        guard let index = matchingWindow(number: BackgroundKeyRelay.exactNumber(target.element), frame: frame,
                                        windows: candidates.map { ($0.windowID, $0.frame) }) else {
            throw CaptureError.windowNotFound
        }
        let window = candidates[index]

        // A sheet larger than its window (TextEdit's print sheet) is its own window; a capture of the
        // document window alone shrinks both into the window's size, so the click mapping was wrong.
        // An open menu hanging below a small window (Pages' Find & Replace options) does the same.
        let sheets = overhangFrames(target.element).compactMap { sheet in
            candidates.first { $0.windowID != window.windowID && distance($0.frame, sheet) < 8 }
        }
        let area = sheets.reduce(window.frame) { $0.union($1.frame) }
        let union = !sheets.isEmpty && area != window.frame
        let limit = CGFloat(maxDimension)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        let filter: SCContentFilter
        if !union {
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            guard let display = content.displays.first(where: { $0.frame.intersects(area) }) else { throw CaptureError.windowNotFound }
            filter = SCContentFilter(display: display, including: [window] + sheets)
            config.sourceRect = area.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        }
        let scale = CGFloat(filter.pointPixelScale)
        // Enough to read text, small enough to keep the request light.
        let fit = min(1, limit / max(area.width * scale, area.height * scale))
        config.width = Int(area.width * scale * fit)
        config.height = Int(area.height * scale * fit)

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return Shot(url: try write(image, named: "window", into: directory),
                    pixelsPerPoint: area.width > 0 ? CGFloat(image.width) / area.width : 1,
                    // Without a sheet the picture starts where the window does, as accessibility places it.
                    area: union ? area : frame)
    }

    /// Sheets of the window, and menus open a few levels under it; each is a window of its own.
    package static func overhangFrames(_ window: AXUIElement) -> [CGRect] {
        var frames: [CGRect] = []
        var budget = 600
        func search(_ element: AXUIElement, depth: Int) {
            for child in (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                guard budget > 0 else { return }
                budget -= 1
                let role = TargetWindow.attribute(child, kAXRoleAttribute) as? String
                // The Emoji & Symbols palette's whole content is a popover on a 2×14 anchor window.
                if ["AXSheet", kAXPopoverRole].contains(role) && depth == 1 || role == kAXMenuRole {
                    if let frame = HandState.frame(child) { frames.append(frame) }
                }
                // Submenus and a sheet's pop-up menus sit deeper; a web page's menus are drawn inside the window.
                if depth < 5, role != "AXWebArea" { search(child, depth: depth + 1) }
            }
        }
        search(window, depth: 1)
        return frames
    }

    package static func matchingWindow(number: UInt32?, frame: CGRect, windows: [(UInt32, CGRect)]) -> Int? {
        let matches = windows.indices.filter {
            (number == nil || windows[$0].0 == number) && distance(windows[$0].1, frame) < 8
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
    }

    package enum CaptureError: LocalizedError {
        case windowNotFound, encode
        package var errorDescription: String? {
            switch self {
            case .windowNotFound: "nothing found to capture"
            case .encode: "could not encode the screenshot"
            }
        }
    }

    private static func frontText(_ element: AXUIElement?) async -> String {
        guard let element else { return "" }
        return await readText(element)
    }

    /// The same bounded tree walk for readable context and numbered hands state.
    /// With `skippingRows`, a long native list, table or outline gives only the rows it says are shown, and
    /// the callback gets how many it left out before and after them.
    @discardableResult package static func walk(_ root: AXUIElement, budget: Int = 5_000, seconds: TimeInterval = 2.5, prioritizeWindowControls: Bool = false,
                                        skippingRows: ((_ before: Int, _ after: Int) -> Void)? = nil,
                                        visit: (AXUIElement, HandAttributes, Int) -> Bool) -> Bool {
        var cutShort = false
        var visited = 0
        let deadline = Date().addingTimeInterval(seconds)
        var seen = Set<HandRegistry.Key>()
        func descend(_ element: AXUIElement, depth: Int, parentRole: String? = nil) {
            guard depth < 40, visited < budget, Date() < deadline else { cutShort = true; return }
            guard seen.insert(HandRegistry.Key(element: element)).inserted else { return }
            visited += 1
            let attributes = HandAttributes(element)
            guard visit(element, attributes, depth) else { return }
            if !attributes.descends {
                // A context menu opened on a text view, or a pop-up button's open menu, is the leaf's
                // child (TextEdit); so is the popover list Numbers' Conditional Highlighting
                // style pop-up opens. A leaf with many children is web text; leave it.
                if attributes.children.count <= 4 {
                    for child in attributes.children
                    where [kAXMenuRole, kAXPopoverRole].contains(TargetWindow.attribute(child, kAXRoleAttribute) as? String) {
                        descend(child, depth: depth + 1)
                    }
                }
                guard attributes.role == kAXTextFieldRole else { return }
                for child in attributes.children {
                    guard visited < budget, Date() < deadline else { cutShort = true; break }
                    guard seen.insert(HandRegistry.Key(element: child)).inserted else { continue }
                    let childAttributes = HandAttributes(child)
                    guard attributes.keepsChild(childAttributes) else { continue }
                    visited += 1
                    _ = visit(child, childAttributes, depth + 1)
                }
                return
            }
            var children = attributes.children
            if attributes.role == kAXMenuRole { children = withoutHiddenAlternates(children, menu: element) }
            if let skippingRows, let kept = shownRows(children, of: element, role: attributes.role) {
                children = kept.children
                skippingRows(kept.before, kept.after)
            }
            let order: [Int]
            if prioritizeWindowControls, ordersControlsFirst(role: attributes.role, depth: depth, parentRole: parentRole) {
                order = windowChildOrder(children.map { TargetWindow.attribute($0, kAXRoleAttribute) as? String ?? "" })
            } else { order = Array(children.indices) }
            for index in order {
                let child = children[index]
                if visited >= budget || Date() >= deadline { cutShort = true; break }
                descend(child, depth: depth + 1, parentRole: attributes.role)
            }
        }
        descend(root, depth: 0)
        return cutShort
    }

    /// An open menu holds its ⌥ alternates ("Always Open With" under "Open With", Finder) as
    /// children too, at the very frame of the item they replace, but leaves them out of AXVisibleChildren.
    /// Items merely scrolled out of a long menu keep their own frames and stay.
    package static func withoutHiddenAlternates(_ children: [AXUIElement], menu: AXUIElement) -> [AXUIElement] {
        guard let visible = TargetWindow.attribute(menu, "AXVisibleChildren") as? [AXUIElement], !visible.isEmpty,
              visible.count < children.count else { return children }
        let keep = keptMenuItems(frames: children.map { HandState.frame($0) },
                                 shown: children.map { child in visible.contains { CFEqual($0, child) } })
        return children.indices.filter { keep[$0] }.map { children[$0] }
    }

    package static func keptMenuItems(frames: [CGRect?], shown: [Bool]) -> [Bool] {
        let shownFrames = frames.indices.filter { shown[$0] }.compactMap { frames[$0] }
        return frames.indices.map { shown[$0] || frames[$0].map { !shownFrames.contains($0) } ?? true }
    }

    /// A file browser column of /tmp holds 2,053 rows and 15 on screen; reading every row used up the time
    /// and the Open panel's Open and Cancel went unlisted (Preview). Short lists stay whole so
    /// their out-of-view counts are exact. Columns and headers are not rows and stay.
    package static let longList = 200
    package static func shownRows(_ children: [AXUIElement], of element: AXUIElement, role: String?)
        -> (children: [AXUIElement], before: Int, after: Int)? {
        guard children.count > longList else { return nil }
        let attribute: String
        switch role {
        case kAXListRole: attribute = "AXVisibleChildren"
        case kAXTableRole, kAXOutlineRole: attribute = "AXVisibleRows"
        default: return nil
        }
        guard let visible = TargetWindow.attribute(element, attribute) as? [AXUIElement], !visible.isEmpty else { return nil }
        let rows = Set((role == kAXListRole ? children : TargetWindow.attribute(element, kAXRowsAttribute) as? [AXUIElement] ?? [])
            .map { HandRegistry.Key(element: $0) })
        let shown = Set(visible.map { HandRegistry.Key(element: $0) })
        let keep = keptRows(isRow: children.map { rows.contains(HandRegistry.Key(element: $0)) },
                            shown: children.map { shown.contains(HandRegistry.Key(element: $0)) })
        guard let keep else { return nil }
        return (children.indices.filter { keep.kept[$0] }.map { children[$0] }, keep.before, keep.after)
    }

    /// Rows before the first shown row count as before, the rest of the left-out rows as after. Nil when no
    /// shown row is among the children (the attribute disagrees with the tree; walk all of it).
    package static func keptRows(isRow: [Bool], shown: [Bool]) -> (kept: [Bool], before: Int, after: Int)? {
        guard let first = shown.firstIndex(of: true) else { return nil }
        let kept = isRow.indices.map { !isRow[$0] || shown[$0] }
        let before = isRow.indices.filter { $0 < first && isRow[$0] && !shown[$0] }.count
        let after = isRow.indices.filter { $0 > first && isRow[$0] && !shown[$0] }.count
        return (kept, before, after)
    }

    /// The window, a sheet, and the one container a sheet wraps its panel in. Create ML's save sheet is
    /// AXSheet > AXSplitGroup with the file browser ahead of Create and Cancel; a /tmp column of 2,000
    /// files used up the time and the buttons went unlisted.
    package static func ordersControlsFirst(role: String?, depth: Int, parentRole: String?) -> Bool {
        if depth == 0 { return role == kAXWindowRole }
        if role == "AXSheet" { return true }
        return parentRole == "AXSheet" && [kAXSplitGroupRole, kAXGroupRole].contains(role ?? "")
    }

    /// Keep a sheet, toolbars and window controls reachable before large native tables consume the
    /// budget. The sheet comes first: it blocks the window, and Instruments' save sheet went unlisted
    /// when its call tree used up the time. Preserve order within each group; never
    /// reorder descendants or web content.
    package static func windowChildOrder(_ roles: [String]) -> [Int] {
        let bulk = Set([kAXScrollAreaRole, kAXTableRole, kAXOutlineRole])
        let controls = Set([kAXToolbarRole, kAXButtonRole, kAXTextFieldRole, kAXPopUpButtonRole, kAXMenuButtonRole])
        let rest = roles.indices.filter { roles[$0] != "AXSheet" }
        return roles.indices.filter { roles[$0] == "AXSheet" }
            + rest.filter { controls.contains(roles[$0]) }
            + rest.filter { !controls.contains(roles[$0]) && !bulk.contains(roles[$0]) }
            + rest.filter { bulk.contains(roles[$0]) }
    }

    // MARK: - Text

    /// Walks the window's accessibility tree and keeps the readable strings, in order, deduplicated.
    package static func readText(_ root: AXUIElement) async -> String {
        (try? await HandWalk.perform {
            var pid: pid_t = 0
            if AXUIElementGetPid(root, &pid) == .success { WebAccess.prepare(pid, window: root, wait: 3) }
            return readableText(root)
        }) ?? ""
    }

    /// One stretch of a window's text. `nextFrom` is set when more follows.
    package struct TextPage: Equatable {
        package let text: String
        package let from: Int
        package let nextFrom: Int?
        package var cutShort = false

        /// What `glue text` prints: the stretch, then a line saying how to read on if it was cut.
        package var rendered: String {
            if text.isEmpty { return from == 0 ? "no readable text" : "no readable text after character \(from)" }
            guard let nextFrom else { return text }
            return text + "\n… [cut at character \(nextFrom); continue with glue text --from \(nextFrom)]"
        }
    }

    /// The stretch of `whole` starting at `from`, in the same characters `glue text` counts.
    package nonisolated static func page(_ whole: String, from: Int, limit: Int = maxChars) -> TextPage {
        let rest = whole.dropFirst(from)
        let shown = rest.prefix(limit)
        return TextPage(text: String(shown), from: from, nextFrom: rest.count > limit ? from + limit : nil)
    }

    /// Search also keeps labels on containers. Secure fields contribute nothing, including children.
    static func collectText(_ attributes: HandAttributes, search: Bool, add: (Any?) -> Void) -> Bool {
        guard !attributes.secure else { return false }
        let role = attributes.role
        if [kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole, "AXHeading"].contains(role) {
            add(attributes[kAXValueAttribute])
        } else if search {
            add(attributes[kAXTitleAttribute] ?? attributes[kAXDescriptionAttribute])
        } else if [kAXButtonRole, "AXLink", kAXCellRole, kAXRowRole, "AXTab", kAXImageRole].contains(role) {
            add(attributes[kAXTitleAttribute])
            add(attributes[kAXDescriptionAttribute])
        }
        if role == kAXCellRole { add(attributes[kAXHelpAttribute]) }
        return role != kAXTextAreaRole
    }

    static func pageBudget(from: Int) -> Int { min(from, Int.max - maxChars - 1) + maxChars + 1 }

    /// The window's whole text as `glue text` pages through it: long values stay whole, and the walk
    /// stops once it has one character past this page, so a first read costs what it always did.
    package static func readablePage(_ root: AXUIElement, from: Int) async -> TextPage {
        (try? await HandWalk.perform {
            var pid: pid_t = 0
            if AXUIElementGetPid(root, &pid) == .success { WebAccess.prepare(pid, window: root, wait: 3) }
            var out: [String] = []
            var seen = Set<String>()
            var total = 0
            let wanted = pageBudget(from: from)
            func add(_ value: Any?) {
                guard let string = value as? String else { return }
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
                out.append(trimmed)
                total += trimmed.count + (out.count > 1 ? 1 : 0)
            }
            let cut = walk(root, budget: 60_000, seconds: 8) { _, attributes, _ in
                guard total < wanted else { return false }
                return collectText(attributes, search: false, add: add)
            }
            var result = page(out.joined(separator: "\n"), from: from)
            result.cutShort = cut
            return result
        }) ?? TextPage(text: "", from: from, nextFrom: nil, cutShort: true)
    }

    package static func searchPage(_ root: AXUIElement, query: String) async -> TextPage {
        // A search reads the whole page, past the 20,000 characters a question carries, and keeps
        // repeated strings, so a table cell keeps its neighbours.
        let (lines, cut): ([String], Bool) = (try? await HandWalk.perform {
            var pid: pid_t = 0
            if AXUIElementGetPid(root, &pid) == .success { WebAccess.prepare(pid, window: root, wait: 3) }
            var out: [String] = []
            let cut = walk(root, budget: 60_000, seconds: 8) { _, attributes, _ in
                collectText(attributes, search: true) { value in
                    if let string = value as? String { out += searchLines(string) }
                }
            }
            return (out, cut)
        }) ?? ([], true)
        var keep = IndexSet()
        for (index, line) in lines.enumerated() where line.localizedCaseInsensitiveContains(query) {
            keep.insert(integersIn: max(0, index - 2)...min(lines.count - 1, index + 2))
        }
        var out: [String] = []
        var last = -2
        for index in keep { if index != last + 1 { out.append("…") }; out.append(lines[index]); last = index }
        let text = keep.isEmpty ? "nothing matches \(HandState.quote(query)) in the page text" : out.joined(separator: "\n")
        return TextPage(text: text, from: 0, nextFrom: nil, cutShort: cut)
    }

    /// A text area's value is one string; split it so a search keeps the lines near the match, not the whole document.
    package static func searchLines(_ string: String) -> [String] {
        string.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Long values (a crash report, a file in an editor) keep their start instead of vanishing.
    package static let longValue = 8_000
    package static func readableValue(_ trimmed: String) -> String {
        guard trimmed.count > longValue else { return trimmed }
        return String(trimmed.prefix(longValue)) + "\n… \(trimmed.count - longValue) more characters; `glue text \"word\"` finds lines in all of it"
    }

    private static func readableText(_ root: AXUIElement) -> String {
        var out: [String] = []
        var seen = Set<String>()
        var total = 0

        func add(_ value: Any?) {
            guard let string = value as? String else { return }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            // The first long value is usually the document itself and keeps the whole 20,000-character budget.
            let shown = out.isEmpty ? trimmed : readableValue(trimmed)
            out.append(shown)
            total += shown.count
        }

        walk(root) { _, attributes, _ in
            guard total < maxChars else { return false }
            return collectText(attributes, search: false, add: add)
        }
        let joined = out.joined(separator: "\n")
        return joined.count > maxChars ? String(joined.prefix(maxChars)) + cutMark : joined
    }
}
