import AppKit
import ApplicationServices

/// A process-local tap for a background menu that steals keys without becoming the
/// foreground app. Only keys delivered to the menu's process are forwarded; system
/// shortcuts and input delivered to other apps keep their normal WindowServer route.
/// No event contents are retained or logged. Scope this to one popup selection.
package final class PopupKeyRouter: @unchecked Sendable {
    private typealias Front = @convention(c) (UnsafeMutableRawPointer) -> Int16
    private typealias PID = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<pid_t>) -> Int32
    private static let frontSymbol = dlsym(dlopen(nil, RTLD_NOW), "GetFrontProcess")
    private static let pidSymbol = dlsym(dlopen(nil, RTLD_NOW), "GetProcessPID")
    private let target: pid_t
    private let person: pid_t
    private let lock = NSLock()
    private var ended = false
    private var failed = false
    private var port: CFMachPort?
    private let ready = DispatchSemaphore(value: 0)
    private let done = DispatchSemaphore(value: 0)

    package static func frontPID() -> pid_t? {
        guard let f = frontSymbol, let p = pidSymbol else { return nil }
        let front = unsafeBitCast(f, to: Front.self), pidFor = unsafeBitCast(p, to: PID.self)
        var psn = [UInt32](repeating: 0, count: 2), pid: pid_t = 0
        guard psn.withUnsafeMutableBytes({ front($0.baseAddress!) }) == 0,
              psn.withUnsafeBytes({ pidFor($0.baseAddress!, &pid) }) == 0, pid > 0 else { return nil }
        return pid
    }

    package static func shouldRoute(source: pid_t, own: pid_t, front: pid_t?, person: pid_t, target: pid_t) -> Bool {
        source != own && person > 0 && person != target && front == person
    }

    private init(target: pid_t, person: pid_t) { self.target = target; self.person = person }

    package static func start(target: pid_t, person: pid_t) -> PopupKeyRouter? {
        guard target != person, frontPID() == person else { return nil }
        let router = PopupKeyRouter(target: target, person: person)
        Thread.detachNewThread { router.watch() }
        guard router.ready.wait(timeout: .now() + 1) == .success, router.healthy else {
            router.finish(); return nil
        }
        return router
    }

    package var healthy: Bool {
        lock.lock(); defer { lock.unlock() }
        return !ended && !failed && port.map { CGEvent.tapIsEnabled(tap: $0) } == true
    }

    package func finish() {
        lock.lock(); ended = true; lock.unlock()
        _ = done.wait(timeout: .now() + 1)
    }

    private func watch() {
        let callback: CGEventTapCallBack = { _, type, event, context in
            let router = Unmanaged<PopupKeyRouter>.fromOpaque(context!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                router.lock.lock(); router.failed = true; router.lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            router.lock.lock(); let stopped = router.ended || router.failed; router.lock.unlock()
            let front = PopupKeyRouter.frontPID()
            guard !stopped, front == router.person else {
                router.lock.lock(); router.failed = true; router.lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            guard PopupKeyRouter.shouldRoute(source: pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID)),
                                   own: getpid(), front: front, person: router.person, target: router.target) else {
                return Unmanaged.passUnretained(event)
            }
            event.postToPid(router.person)
            return nil
        }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreateForPid(pid: target, place: .headInsertEventTap, options: .defaultTap,
                                               eventsOfInterest: mask, callback: callback,
                                               userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            lock.lock(); failed = true; lock.unlock(); ready.signal(); done.signal(); return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        lock.lock(); port = tap; lock.unlock(); ready.signal()
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            lock.lock(); let stop = ended || failed; lock.unlock()
            if stop { break }
            CFRunLoopRunInMode(.defaultMode, 0.01, false)
        }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        CFMachPortInvalidate(tap)
        lock.lock(); if !ended { failed = true }; port = nil; lock.unlock()
        done.signal()
    }
}
