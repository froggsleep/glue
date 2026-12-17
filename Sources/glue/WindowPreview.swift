import AppKit
import ScreenCaptureKit
import GlueCore

// Compare the last window surface in memory on the serial callback queue.
// A complete frame can repeat with no visual changes. Ignore row padding.
// panelContext still owns the screenshot and the coordinate mapping in Rust.
private final class ChangeSignal: NSObject, SCStreamOutput, SCStreamDelegate {
    private var previous: CVPixelBuffer?
    private func equal(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        guard CVPixelBufferGetWidth(b) == w, CVPixelBufferGetHeight(b) == h,
              CVPixelBufferGetPixelFormatType(a) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let x = CVPixelBufferGetBaseAddress(a), let y = CVPixelBufferGetBaseAddress(b) else { return false }
        let sa = CVPixelBufferGetBytesPerRow(a), sb = CVPixelBufferGetBytesPerRow(b)
        if sa == w*4 && sb == sa { return memcmp(x,y,h*sa) == 0 }
        for row in 0..<h where memcmp(x.advanced(by: row*sa), y.advanced(by: row*sb), w*4) != 0 { return false }
        return true
    }
    let notify: (Bool) -> Void
    init(_ notify: @escaping (Bool) -> Void) { self.notify = notify }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.notify(false) }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let code = info.first?[.status] as? Int, let state = SCFrameStatus(rawValue: code)
        else { return }
        if state == .idle || state == .started { return }
        guard state == .complete, let buffer = sampleBuffer.imageBuffer else {
            previous = nil
            DispatchQueue.main.async { self.notify(false) }
            return
        }
        if let previous, equal(previous,buffer) { return }
        previous = buffer
        DispatchQueue.main.async { self.notify(true) }
    }
}

// The preview lasts until the first send, handover, cancellation or idle timeout.
// Send always reads the controls again, including when their names changed silently.
final class WindowPreview {
    let target: TargetWindow
    private let hands: Hands
    private let size: Int
    private let number: Int?
    private var stream: SCStream?
    private var signal: ChangeSignal?
    private var observer: HandObserver?
    private var pixels = 0, controls = 0
    private var cached: (bytes: Data, frame: CGRect, title: String)?
    private var pending: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var ready = false, stopped = false, submitting = false

    init(_ target: TargetWindow, _ hands: Hands) {
        self.target = target
        self.hands = hands
        size = Settings.shared.screenshotSize
        number = target.exactWindowNumber
    }

    private var available: Bool {
        !stopped && number == target.exactWindowNumber && !target.isGone
            && !target.isMinimized && !target.isAppHidden
    }

    @MainActor func start() async {
        guard !stopped, let number, CGPreflightScreenCaptureAccess() else { return }
        do {
            let list = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard !stopped, let w = list.windows.first(where: { Int($0.windowID) == number && $0.owningApplication?.processID == target.pid }) else { return }
            let callback = ChangeSignal { [weak self] valid in
                guard let self, !self.stopped else { return }
                self.pixels += 1
                self.ready = valid
                self.cached = nil
                if valid { self.schedule() }
            }
            let config = SCStreamConfiguration()
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            config.capturesAudio = false
            let filter = SCContentFilter(desktopIndependentWindow: w)
            let scale = min(CGFloat(filter.pointPixelScale), CGFloat(size) / max(1, max(w.frame.width,w.frame.height)))
            config.width = max(1, Int(w.frame.width * scale))
            config.height = max(1, Int(w.frame.height * scale))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.queueDepth = 3
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            let s = SCStream(filter: filter,
                             configuration: config, delegate: callback)
            try s.addStreamOutput(callback, type: .screen, sampleHandlerQueue: DispatchQueue(label: "glue.window.changes"))
            observer = HandObserver(target)
            observer?.onChange = { [weak self] e,n in
                guard let self, !self.stopped, self.observer?.otherWindow(e,n) != true else { return }
                self.controls += 1
            }
            signal = callback
            stream = s
            try await s.startCapture()
            if stopped { try? await s.stopCapture(); return }
        } catch {
            // Capture may be unavailable. Send can still request a fresh context.
            observer?.invalidate()
            observer = nil
            signal = nil
            stream = nil
            ready = false
            cached = nil
            HandTiming.mark("preview_unavailable")
        }
    }

    private func schedule() {
        guard !stopped, !submitting, ready, worker == nil else { return }
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 32_000_000) } catch { return }
            guard let self, !self.submitting, self.available, self.ready,
                  self.worker == nil, !Task.isCancelled else { return }
            self.worker = Task { @MainActor in
                let generation = self.pixels
                await self.fill()
                self.worker = nil
                if self.pixels != generation { self.schedule() }
            }
        }
    }

    @MainActor private func fill() async {
        guard available, !submitting, let bounds = target.screenFrame,
              CGPreflightScreenCaptureAccess() else { return }
        let generation = pixels, title = target.currentTitle
        let shot = await hands.panelContext(target)
        guard let path = shot.imagePath else { return }
        defer { try? FileManager.default.removeItem(at: path) }
        if available, ready, pixels == generation, bounds == target.screenFrame,
           title == target.currentTitle, let bytes = try? Data(contentsOf: path) {
            cached = (bytes, bounds, title)
            HandTiming.mark("preview_ready")
        }
    }

    @MainActor func submit(reader: String, sent: UInt64) async throws -> WindowContext {
        submitting = true
        pending?.cancel()
        await worker?.value
        guard available else { throw CancellationError() }
        let image = pixels, revision = controls
        if let cached, ready, cached.frame == target.screenFrame, cached.title == target.currentTitle,
           size == Settings.shared.screenshotSize, CGPreflightScreenCaptureAccess() {
            let text = try await hands.snapshot(target, reader: reader)
            // Overlap the fresh control read with pending display updates.
            let now = DispatchTime.now().uptimeNanoseconds
            let deadline = sent + 36_000_000
            if now < deadline { try await Task.sleep(nanoseconds: deadline - now) }
            if available, image == pixels, revision == controls, ready, cached.frame == target.screenFrame,
               cached.title == target.currentTitle, size == Settings.shared.screenshotSize,
               CGPreflightScreenCaptureAccess() {
                let path = Runner.captures.appendingPathComponent("window-\(UUID().uuidString).png")
                if FileManager.default.createFile(atPath: path.path, contents: cached.bytes,
                                                 attributes: [.posixPermissions: 0o600]) {
                    HandTiming.mark("preview_hit")
                    return WindowContext.preview(target, path, text)
                }
            }
        }
        HandTiming.mark("preview_miss")
        // The picture may never settle. Only accept controls from two matching
        // full observations on the same window, with no intervening AX change.
        var previous: (state: String, revision: Int, bounds: CGRect, title: String)?
        for _ in 0..<2 {
            guard available else { throw CancellationError() }
            let x = pixels, y = controls, bounds = target.screenFrame, title = target.currentTitle
            var shot = await hands.panelContext(target)
            var keep = false
            defer {
                if !keep, let url = shot.imagePath { try? FileManager.default.removeItem(at: url) }
            }
            guard available else { throw CancellationError() }
            shot.text = try await hands.snapshot(target, reader: reader)
            guard available else { throw CancellationError() }
            if x == pixels, y == controls, bounds == target.screenFrame, title == target.currentTitle {
                keep = true
                return shot
            }
            HandTiming.mark("preview_retry")
            if x != pixels, y == controls, let bounds, bounds == target.screenFrame,
               title == target.currentTitle {
                if let previous, previous.revision == controls, previous.bounds == bounds,
                   previous.title == title, Self.sameControls(previous.state, shot.text) {
                    HandTiming.mark("controls_only")
                    var context = Capture.handsOnly(of: target)
                    context.text = shot.text + "\nThe picture was changing. Use only numbered controls and verify the result."
                    return context
                }
                previous = (shot.text, controls, bounds, title)
            } else { previous = nil }
        }
        throw HandError("The window is still changing. Try again when it settles.")
    }

    static func sameControls(_ first: String, _ second: String) -> Bool {
        func controls(_ text: String) -> Substring? {
            guard text.hasPrefix("state-token: "), let line = text.firstIndex(of: "\n"),
                  text.contains("] "), text.contains("\nfull · "),
                  !text.contains("cut short ·"), !text.contains("omitted (use --full)"),
                  !text.contains("State changed during observation") else { return nil }
            return text[line...]
        }
        guard let a = controls(first), let b = controls(second) else { return false }
        return a.utf8.elementsEqual(b.utf8)
    }

    // The external controller has taken over this panel. Never queue up new
    // speculative reads behind it or retry its command on its behalf.
    @MainActor func relinquish() async {
        let inFlight = worker
        HandTiming.mark("preview_handover")
        stop()
        await inFlight?.value
    }
    func stop() {
        guard !stopped else { return }
        stopped = true; pending?.cancel(); worker?.cancel()
        observer?.invalidate(); observer = nil
        cached = nil; signal = nil
        if let s = stream { stream = nil; s.stopCapture { _ in } }
        HandTiming.mark("preview_stopped")
    }
    deinit { stop() }
}
