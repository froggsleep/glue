import AppKit
import ApplicationServices

/// App-local activation records, never a WindowServer front-process change.
/// Availability and exact key-window ownership are checked before sending input.
@MainActor package final class BackgroundKeyRelay {
    private typealias Post = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
    private typealias WindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias Resolve = @convention(c) (Int32, UnsafeMutableRawPointer) -> Int32
    private static let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private let post: Post
    private var psn = [UInt32](repeating: 0, count: 2)
    private let target: TargetWindow
    package var pid: pid_t { target.pid }
    private let app: AXUIElement
    private let number: UInt32
    private let front: pid_t
    private var previous: UInt32?
    private var previousElement: AXUIElement?
    private let validateOwnership: () throws -> Void
    private let validateRestoration: () throws -> Void
    private var relinquished = false
    // Observation only: input guards and restoration actions do not depend on this monitor.
    private var handoverMonitor: Hands.PersonWindowClickMonitor?

    package struct Handover: LocalizedError, HandFailure {
        package var origin: String
        package init(file: String = #fileID, line: Int = #line) { origin = handOrigin(file, line) }
        var actionNote: String?
        var cause: HandFailure?
        package var reason: String? { cause?.reason }
        package var axError: Int? { cause?.axError }
        package var scriptError: Int? { cause?.scriptError }
        package var changedProperty: String? { cause?.changedProperty }
        package var propertyStatus: String? { cause?.propertyStatus }
        package var errorDescription: String? {
            let message = "the person took over the attached window; input stopped and their chosen window remains selected. Earlier input may have taken effect"
            return actionNote.map { message + "\nRequest stopped: " + $0 } ?? message
        }
    }
    private static var batches: [pid_t: BackgroundKeyRelay] = [:]

    package static func validateAccess(to target: TargetWindow, file: String = #fileID, line: Int = #line) throws {
        guard let batch = batches[target.pid] else { return }
        guard CFEqual(batch.target.element, target.element) else {
            throw HandError("another background batch holds this app's input window; wait for it to finish", code: "busy", file: file, line: line)
        }
        guard PopupKeyRouter.frontPID() == batch.front else {
            throw HandError("the foreground application changed during the batch; later actions were not sent", code: "foreground_changed", file: file, line: line)
        }
    }

    package init(target: TargetWindow, validateOwnership: @escaping () throws -> Void = {},
         validateRestoration: (() throws -> Void)? = nil) throws {
        self.validateOwnership = validateOwnership
        self.validateRestoration = validateRestoration ?? validateOwnership
        guard let library = Self.library, let symbol = dlsym(library, "SLPSPostEventRecordTo"),
              let resolveSymbol = dlsym(dlopen(nil, RTLD_NOW), "GetProcessForPID"),
              let number = Self.exactNumber(target.element),
              TargetWindow.windowExists(pid: target.pid, number: Int(number), element: target.element),
              TargetWindow.attribute(target.element, kAXMinimizedAttribute) as? Bool != true else {
            throw HandError("background keyboard delivery is unavailable; no key was sent", code: "foreground_required")
        }
        self.post = unsafeBitCast(symbol, to: Post.self)
        self.target = target
        self.app = AXUIElementCreateApplication(target.pid)
        self.number = UInt32(number)
        guard let front = PopupKeyRouter.frontPID() else {
            throw HandError("the foreground application could not be read; no key was sent", code: "no_focus")
        }
        self.front = front
        let resolve = unsafeBitCast(resolveSymbol, to: Resolve.self)
        let (status, tries) = Self.resolveWithRetry { psn.withUnsafeMutableBytes { resolve(target.pid, $0.baseAddress!) } }
        if tries > 1 { NSLog("hands: GetProcessForPID pid %d status %d after %d tries", target.pid, status, tries) }
        guard status == 0 else {
            throw HandError("could not address the target application (GetProcessForPID \(status) after \(tries) tries); no key was sent")
        }
        if let window = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)) ?? HandState.element(TargetWindow.attribute(app, kAXMainWindowAttribute)) {
            previous = Self.exactNumber(window)
            previousElement = window
        }
    }

    /// GetProcessForPID has failed once in ~55 background keys while the person typed in another app
    /// and never on an immediate retry. Retry briefly before refusing.
    package nonisolated static func resolveWithRetry(attempts: Int = 3, pause: useconds_t = 50_000, _ resolve: () -> Int32) -> (status: Int32, tries: Int) {
        var status: Int32 = -1
        for attempt in 1...max(1, attempts) {
            status = resolve()
            if status == 0 { return (0, attempt) }
            if attempt < attempts { usleep(pause) }
        }
        return (status, max(1, attempts))
    }

    /// Remote save-panel views ignore process-directed keys. Use their explicit Cancel control.
    /// Refuse other raw keys rather than reporting a delivery that the sheet silently ignores.
    package static func handleSheetKey(_ combo: String, target: TargetWindow) async throws -> (text: String, confirmed: Bool)? {
        let app = AXUIElementCreateApplication(target.pid)
        guard let sheet = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
              TargetWindow.attribute(sheet, kAXRoleAttribute) as? String == kAXSheetRole else { return nil }
        guard HandState.contains(sheet, in: target) else {
            throw HandError("another window has a modal dialog; no key was sent", code: "outside_dialog")
        }
        if ["cmd+a", "command+a", "backspace"].contains(combo.lowercased()) { return nil }
        if Self.confirmsFileDialog(combo, identifier: TargetWindow.attribute(sheet, kAXIdentifierAttribute) as? String) {
            func defaultButton(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
                guard depth < 16 else { return nil }
                if TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXButtonRole,
                   TargetWindow.attribute(element, kAXIdentifierAttribute) as? String == "OKButton" { return element }
                for child in TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    if let button = defaultButton(child, depth: depth + 1) { return button }
                }
                return nil
            }
            guard let button = HandState.element(TargetWindow.attribute(sheet, kAXDefaultButtonAttribute)) ?? defaultButton(sheet),
                  HandState.contains(button, in: target), TargetWindow.attribute(button, kAXEnabledAttribute) as? Bool == true else {
                throw HandError("the file dialog's default action is unavailable or disabled; nothing was confirmed", code: "disabled")
            }
            let saving = TargetWindow.attribute(sheet, kAXIdentifierAttribute) as? String == "save-panel"
            let earlier = Self.documentPath(target.element)
            let status = HandInput.perform(button, kAXPressAction as CFString)
            guard status == .success else { throw HandAXActionError(action: "Confirm", code: status.rawValue) }
            // Pressing Save only sends the request. Report what was observed: the dialog closing,
            // and for a save, the window's document becoming a file that exists.
            for _ in 0..<100 {
                let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute))
                if let focused, !CFEqual(focused, sheet), TargetWindow.attribute(focused, kAXRoleAttribute) as? String == kAXSheetRole {
                    let title = (TargetWindow.attribute(focused, kAXDescriptionAttribute) as? String) ?? (TargetWindow.attribute(focused, kAXTitleAttribute) as? String) ?? ""
                    return ("pressed the file dialog's default action; another dialog is now open\(title.isEmpty ? "" : " (\(title))") and nothing is confirmed yet — read it with glue state", false)
                }
                if focused.map({ !CFEqual($0, sheet) }) ?? true {
                    guard saving else { return ("confirmed the attached file dialog · dialog closed", false) }
                    if let path = Self.documentPath(target.element), path != earlier, FileManager.default.fileExists(atPath: path) {
                        return ("saved \(path) · verified", true)
                    }
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            return ("pressed the file dialog's default action, but no saved file was observed; inspect the window or file before retrying", false)
        }
        guard ["escape", "esc"].contains(combo.lowercased()) else {
            throw HandError("this dialog needs accessibility controls; use glue state, then type or click its elements. No key was sent", code: "unsupported_target")
        }
        func cancelButton(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
            guard depth < 16 else { return nil }
            if TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXButtonRole,
               TargetWindow.attribute(element, kAXIdentifierAttribute) as? String == "CancelButton" { return element }
            for child in TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if let button = cancelButton(child, depth: depth + 1) { return button }
            }
            return nil
        }
        guard let cancel = HandState.element(TargetWindow.attribute(sheet, kAXCancelButtonAttribute)) ?? cancelButton(sheet),
              HandState.contains(cancel, in: target),
              TargetWindow.attribute(cancel, kAXEnabledAttribute) as? Bool == true else {
            throw HandError("this dialog has no accessible Cancel control; no key was sent", code: "not_found")
        }
        let status = HandInput.perform(cancel, kAXPressAction as CFString)
        guard status == .success else { throw HandAXActionError(action: "Cancel", code: status.rawValue) }
        func stillContainsSheet(_ element: AXUIElement, depth: Int = 0) -> Bool {
            if CFEqual(element, sheet) { return true }
            guard depth < 16 else { return false }
            return (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains {
                stillContainsSheet($0, depth: depth + 1)
            }
        }
        for _ in 0..<25 {
            let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute))
            if (focused.map({ !CFEqual($0, sheet) }) ?? true), !stillContainsSheet(target.element) { return ("cancelled the attached window's dialog · verified", true) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw HandError("the dialog did not confirm cancellation; inspect its state before retrying")
    }

    /// True when the target window's focused child is an attached sheet: keys must go through its controls.
    package static func hasAttachedSheet(_ target: TargetWindow) -> Bool {
        let app = AXUIElementCreateApplication(target.pid)
        guard let sheet = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
              TargetWindow.attribute(sheet, kAXRoleAttribute) as? String == kAXSheetRole else { return false }
        return HandState.contains(sheet, in: target)
    }

    package static func documentPath(_ window: AXUIElement) -> String? {
        guard let document = TargetWindow.attribute(window, kAXDocumentAttribute) as? String,
              let url = URL(string: document), url.isFileURL else { return nil }
        return url.path
    }

    package nonisolated static func confirmsFileDialog(_ combo: String, identifier: String?) -> Bool {
        ["return", "enter"].contains(combo.lowercased()) && ["save-panel", "open-panel"].contains(identifier ?? "")
    }

    package nonisolated static func exactNumber(_ window: AXUIElement) -> UInt32? {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "_AXUIElementGetWindow") else { return nil }
        let get = unsafeBitCast(symbol, to: WindowID.self)
        var number: UInt32 = 0
        return get(window, &number) == 0 && number != 0 ? number : nil
    }

    package static func record(window: UInt32, direction: UInt8, makeKey: Bool) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[4] = 0xf8
        bytes[8] = makeKey ? direction : 0x0d
        if makeKey {
            bytes[0x3a] = 0x10
            for index in 0x20..<0x30 { bytes[index] = 0xff }
        } else { bytes[0x8a] = direction }
        for index in 0..<4 { bytes[0x3c + index] = UInt8(truncatingIfNeeded: window >> (index * 8)) }
        return bytes
    }

    private func send(_ window: UInt32, _ direction: UInt8, key: Bool = false) throws {
        let bytes = Self.record(window: window, direction: direction, makeKey: key)
        let status = psn.withUnsafeBytes { p in bytes.withUnsafeBufferPointer { post(p.baseAddress!, $0.baseAddress!) } }
        guard status == 0 else { throw HandError("background input state could not be delivered (\(status)); inspect the window before retrying") }
    }

    private func verify() throws {
        guard PopupKeyRouter.frontPID() == front else {
            throw HandError("the foreground application changed during input; input stopped", code: "foreground_changed")
        }
        let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute))
        if focused.map({ CFEqual($0, target.element) }) == true { return }
        // Finder's inline rename field is an app child and reports no focused AXWindow.
        // Reuse the main-window/editor ownership proof, then require its real backing window
        // to belong to this process. A bridged Open/Save service is not this input destination.
        if focused == nil, let editor = HandState.detachedEditor(in: target), let editorNumber = Self.exactNumber(editor) {
            let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
            if windows.contains(where: {
                $0[kCGWindowNumber as String] as? UInt32 == editorNumber &&
                    $0[kCGWindowOwnerPID as String] as? pid_t == target.pid
            }) { return }
        }
        throw HandError("the target window did not retain background keyboard focus; input stopped", code: "focus_lost")
    }

    /// Set when the app's own editing overlay on the target (Numbers' formula editor) holds key focus at the start;
    /// keys then go to that overlay, as they would for a person looking at the open editor.
    private(set) var overlay: AXUIElement?
    private var overlayField: AXUIElement?

    private func checkOwnership() throws {
        try Self.checkOwnership(relinquished: &relinquished, validate: validateOwnership)
    }

    // Kept independent of AX so cancellation and actual loss can be tested separately.
    package nonisolated static func checkOwnership(relinquished: inout Bool, validate: () throws -> Void) throws {
        do { try validate() }
        catch is CancellationError { throw CancellationError() }
        catch { relinquished = true; throw error }
    }

    private func checkRestoration() throws {
        try Self.checkOwnership(relinquished: &relinquished, validate: validateRestoration)
        if let previous, previous != number {
            guard let previousElement,
                  TargetWindow.windowExists(pid: pid, number: Int(previous), element: previousElement),
                  TargetWindow.attribute(previousElement, kAXMinimizedAttribute) as? Bool == false else {
                relinquished = true
                throw HandError("the original input window is no longer available; it was not restored", code: "input_not_restored")
            }
        }
    }

    package func post(_ event: CGEvent, validate: () throws -> Void = {}) throws {
        if event.type != .keyUp {
            try checkOwnership()
            if let overlay {
                // Escape or Return closes the overlay and gives the keys back to the target window.
                guard PopupKeyRouter.frontPID() == front,
                      let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
                      CFEqual(focused, overlay) || CFEqual(focused, target.element) else {
                    throw HandError("the target window did not retain background keyboard focus; input stopped", code: "focus_lost")
                }
            } else { try verify() }
            try validate()
        }
        event.send(toPid: target.pid)
        HandTiming.mark(event.type == .keyUp ? "key_up_posted" : "key_down_posted")
    }

    /// The app's own editing overlay over the target window (Numbers' formula editor) that a key sent
    /// through this relay opened. It must be the app's focused window, owned by the app, and lie on the target.
    package func openedOverlay() -> AXUIElement? {
        guard PopupKeyRouter.frontPID() == front else { return nil }
        return Self.focusedOverlay(on: target)
    }

    /// The app's focused window when it is the app's own editing overlay lying on the target window.
    package static func focusedOverlay(on target: TargetWindow) -> AXUIElement? {
        let app = AXUIElementCreateApplication(target.pid)
        guard let window = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
              !CFEqual(window, target.element),
              TargetWindow.attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              let parent = HandState.element(TargetWindow.attribute(window, kAXParentAttribute)), CFEqual(parent, app),
              HandState.isEditingOverlay(subrole: TargetWindow.attribute(window, kAXSubroleAttribute) as? String),
              let bounds = HandState.frame(window), let frame = target.screenFrame, frame.intersects(bounds) else { return nil }
        return window
    }

    /// The element sits inside the overlay window (its window attribute or a parent within a few levels).
    package static func lies(_ element: AXUIElement, in overlay: AXUIElement) -> Bool {
        if let window = HandState.element(TargetWindow.attribute(element, kAXWindowAttribute)), CFEqual(window, overlay) { return true }
        var node = HandState.element(TargetWindow.attribute(element, kAXParentAttribute))
        for _ in 0..<6 {
            guard let current = node else { return false }
            if CFEqual(current, overlay) { return true }
            node = HandState.element(TargetWindow.attribute(current, kAXParentAttribute))
        }
        return false
    }

    /// Send a key into an overlay returned by `openedOverlay`, only while it is still the app's focused window.
    package func post(_ event: CGEvent, into overlay: AXUIElement) throws {
        if event.type != .keyUp {
            let exact = currentFormulaEditor()
            try checkOwnership()
            guard PopupKeyRouter.frontPID() == front,
                  let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
                  CFEqual(focused, overlay) else {
                throw HandError("the app's editor over the target window lost keyboard focus; input stopped", code: "focus_lost")
            }
            // Bind restoration to the exact editor receiving this owned input,
            // including the enclosing batch. Never adopt a later replacement.
            if let exact, CFEqual(exact.window, overlay) {
                self.overlay = overlay
                self.overlayField = exact.field
                if let batch = Self.batches[pid], CFEqual(batch.target.element, target.element) {
                    batch.overlay = overlay
                    batch.overlayField = exact.field
                }
            }
        }
        event.send(toPid: target.pid)
        HandTiming.mark(event.type == .keyUp ? "key_up_posted" : "key_down_posted")
    }

    /// The focused window is the target again (an overlay closed).
    package func targetFocused() -> Bool {
        guard let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)) else { return false }
        return CFEqual(focused, target.element)
    }

    private func prepareFocus() throws {
        if let open = openedOverlay() {
            if TableCommand.isNumbers(pid) {
                guard let exact = currentFormulaEditor(), CFEqual(exact.window, open) else {
                    throw HandError("the current formula editor does not belong to the target document; no keys were sent", code: "other_window_focused")
                }
                overlay = open
                overlayField = exact.field
            } else if let main = HandState.element(TargetWindow.attribute(app, kAXMainWindowAttribute)), CFEqual(main, target.element) {
                overlay = open
            } else { overlay = nil; try verify() }
        } else { overlay = nil; try verify() }
    }

    private func begin() throws {
        HandInput.counter.route(.backgroundRelay)
        handoverMonitor = Hands.PersonWindowClickMonitor.start()
        try checkOwnership()
        guard PopupKeyRouter.frontPID() == front else {
            throw HandError("the foreground application changed before input; no keys were sent", code: "foreground_changed")
        }
        try send(number, 1)
        Thread.sleep(forTimeInterval: 0.04)
        // Activation can overlap a new foreground choice. Do not select the old
        // target window after that choice, even if later key delivery would stop.
        try checkOwnership()
        guard PopupKeyRouter.frontPID() == front else {
            throw HandError("the foreground application changed before input; no keys were sent", code: "foreground_changed")
        }
        try send(number, 1, key: true)
        try send(number, 2, key: true)
        Thread.sleep(forTimeInterval: 0.04)
        try prepareFocus()
    }

    /// Numbers can keep main on another document while its exact formula editor
    /// owns keys. Main-window identity is not an input-ownership proof.
    private func currentFormulaEditor() -> (window: AXUIElement, field: AXUIElement)? {
        guard TableCommand.isNumbers(pid),
              let open = Self.focusedOverlay(on: target),
              HandState.documentFormulaEditors(inWindow: target.element).contains(where: { CFEqual($0, open) }),
              let field = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
              TargetWindow.attribute(field, kAXSubroleAttribute) as? String == "AXFormulaTextArea",
              Self.lies(field, in: open) else { return nil }
        return (open, field)
    }

    /// An AX reply acknowledges the app-local transition before the next record.
    /// Recheck ownership after these synchronous reads; they may have let a person take over.
    private func confirmRestorationActivation(_ active: Bool) throws {
        for attempt in 0..<10 {
            let observed = TargetWindow.attribute(app, kAXFrontmostAttribute) as? Bool
            let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute))
            let focusedNumber = focused.flatMap { Self.exactNumber($0) }
            let editor = currentFormulaEditor()
            let ownsEditor = focused.map { current in
                editor.map { CFEqual(current, $0.window) } == true
                    && overlay.map { CFEqual(current, $0) } == true
                    && editor.map { exact in overlayField.map { CFEqual($0, exact.field) } == true } == true
            } == true
            try checkRestoration()
            guard PopupKeyRouter.frontPID() == front,
                  focusedNumber == number || (previous != nil && focusedNumber == previous) || ownsEditor else {
                throw HandError("the input window changed while restoring background focus; inspect the result before retrying", code: "input_not_restored")
            }
            if observed == active { return }
            // No input or focus exception during this wait; every sample rechecks ownership.
            if attempt < 9 { Thread.sleep(forTimeInterval: 0.01) }
        }
        throw HandError("the background activation transition was not observed; inspect the result before retrying", code: "activation_failed")
    }

    private func end() throws {
        HandTiming.mark("relay_restore_begin")
        defer {
            handoverMonitor?.finish(); handoverMonitor = nil
            HandTiming.mark("relay_restore_finished")
        }
        // Resolve the extra window reads before the live foreground/reclaim checks below.
        let cyclePrevious: Bool = {
            guard front != pid, let previous, previous != number, let previousElement,
                  TargetWindow.attribute(previousElement, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  TargetWindow.attribute(previousElement, kAXMinimizedAttribute) as? Bool == false else { return false }
            return TargetWindow.windowExists(pid: pid, number: Int(previous), element: previousElement)
        }()
        let currentEditor = currentFormulaEditor()
        let sameEditorField = currentEditor.map { exact in
            overlayField.map { CFEqual($0, exact.field) } == true
        } == true
        // A synchronous relay can block NSWorkspace activation notifications. Read
        // WindowServer directly so ending input cannot deactivate the app just chosen.
        let currentFront = PopupKeyRouter.frontPID()
        guard currentFront == front else {
            // Do not deactivate an app the person just chose, or restore its old key window.
            if let currentFront, currentFront != pid { try? send(number, 2) }
            // A foreground change alone may be caused by the app. Require the click
            // and its exact destination before reporting an intentional handover.
            if currentFront == pid,
               let key = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
               CFEqual(key, target.element),
               handoverMonitor?.accepts(window: number, at: ProcessInfo.processInfo.systemUptime) == true {
                throw Handover()
            }
            throw HandError("the foreground application changed during input; inspect the result before retrying", code: "foreground_changed")
        }
        var ownershipError: Error?
        do { try checkRestoration() } catch { ownershipError = error }
        let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute))
        let ownsFocus = focused.map { current in
            CFEqual(current, target.element) || (overlay.map { CFEqual(current, $0) } == true
                && (overlayField == nil || sameEditorField))
                || previous.map { Self.exactNumber(current) == $0 } == true
        } ?? false
        // A newer key window or an explicit reclaim supersedes the relay's saved window.
        // Only balance background activation; never deactivate the person's current app.
        if relinquished || ownershipError != nil || !ownsFocus {
            if currentFront != pid { try send(number, 2) }
            // A missing restoration validator still fails closed on cancellation.
            // Balancing activation does not claim that the saved window was restored.
            if let ownershipError, !(ownershipError is CancellationError) { throw ownershipError }
            return
        }
        var restoreError: Error?
        do {
            if let previous, previous != number {
                // A native app can ignore a key-window record while its app-local
                // activation is still held. Cycle only for the same live standard window,
                // after an owned background action; a closed editor is not restorable.
                if cyclePrevious {
                    try send(number, 2)
                    try confirmRestorationActivation(false)
                    try send(previous, 1)
                    try confirmRestorationActivation(true)
                }
                // Recheck after the synchronous window reads and before changing keys.
                try checkRestoration()
                guard PopupKeyRouter.frontPID() == front else {
                    throw HandError("the foreground application changed before restoring input", code: "foreground_changed")
                }
                try send(previous, 1, key: true)
                try send(previous, 2, key: true)
                Thread.sleep(forTimeInterval: 0.04)
            }
        } catch { restoreError = error }
        // The acknowledgement reads above can overlap a foreground change.
        if !cyclePrevious || PopupKeyRouter.frontPID() != pid { try send(number, 2) }
        if let restoreError { throw restoreError }
    }

    /// The action ran and only putting the app's key window back failed, most often because the person
    /// switched apps meanwhile. A command that reads its own result back need not fail over this.
    package nonisolated static let inputNotRestored = "input_not_restored"

    package nonisolated static func completed<T>(action: Result<T, Error>, restoration: Result<Void, Error>) throws -> T {
        if case .failure(var handover as Handover) = restoration {
            if case .failure(let error) = action, !(error is CancellationError) {
                handover.actionNote = error.localizedDescription
                if let failure = error as? HandFailure {
                    handover.cause = failure
                    handover.origin = failure.origin
                }
            }
            throw handover
        }
        switch (action, restoration) {
        case (.success(let value), .success): return value
        case (.failure(let error), .success): throw error
        case (.success, .failure(let error)):
            throw HandError("the action returned, but restoring background input failed: \(error.localizedDescription). Inspect the result before retrying", code: inputNotRestored, wrapping: error)
        case (.failure(let actionError), .failure(let restorationError)):
            let reason = actionError is CancellationError ? "stopped" : actionError.localizedDescription
            throw HandError("\(reason)\nRestoring background input also failed: \(restorationError.localizedDescription). Inspect the result before retrying", code: Hands.failureCode(actionError), wrapping: actionError)
        }
    }

    package func run(_ action: () throws -> String) throws -> String {
        if Self.batches[pid] != nil {
            HandInput.counter.route(.backgroundRelay)
            try Self.validateAccess(to: target)
            try prepareFocus()
            return try action()
        }
        var result: Result<String, Error>
        do {
            try begin()
            result = .success(try action())
            Thread.sleep(forTimeInterval: 0.10)
        } catch { result = .failure(error) }
        let restoration: Result<Void, Error> = Result { try end() }
        return try Self.completed(action: result, restoration: restoration)
    }

    /// Posted keys are asynchronous in the receiving app. Cancellation must not
    /// skip the delivery interval and acknowledge detach ahead of an already posted key.
    package nonisolated static func settlePostedKeys() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
                continuation.resume()
            }
        }
    }

    /// Yield between input chunks while retaining the app's existing batch ownership.
    package func runAsync(_ action: () async throws -> String) async throws -> String {
        func settledAction() async throws -> String {
            let result: Result<String, Error>
            do { result = .success(try await action()) } catch { result = .failure(error) }
            HandTiming.mark("posted_keys_settle_begin")
            await Self.settlePostedKeys()
            HandTiming.mark("posted_keys_settle_finished")
            return try result.get()
        }
        if Self.batches[pid] != nil {
            HandInput.counter.route(.backgroundRelay)
            try Self.validateAccess(to: target)
            try prepareFocus()
            return try await settledAction()
        }
        return try await runBatch { try await settledAction() }
    }

    /// Keep an inline editor alive between the explicitly grouped steps of one native batch.
    /// Other windows of this app cannot act while this scope is suspended for observation.
    package func runBatch<T>(_ action: () async throws -> T) async throws -> T {
        guard Self.batches[pid] == nil else {
            throw HandError("a background batch already holds this app; wait for it to finish", code: "busy")
        }
        var result: Result<T, Error>
        do {
            try begin()
            Self.batches[pid] = self
            result = .success(try await action())
        } catch { result = .failure(error) }
        if Self.batches[pid] === self { Self.batches.removeValue(forKey: pid) }
        let restoration: Result<Void, Error> = Result { try end() }
        return try Self.completed(action: result, restoration: restoration)
    }
}
