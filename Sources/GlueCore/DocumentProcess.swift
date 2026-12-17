import Foundation
import Darwin

/// Drain both streams while the document script runs; waiting for exit first can fill a pipe.
package enum DocumentProcess {
    package enum Failure: Error {
        case timedOut
        case outputLimit
        case cleanupIncomplete(pid_t)
    }

    package static func run(_ process: Process, timeout: TimeInterval,
                    outputLimit: Int = 8 * 1024 * 1024) async throws -> (output: String, error: String, status: Int32) {
        try Task.checkCancellation()
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let handles = [out.fileHandleForReading, err.fileHandleForReading]
        defer { handles.forEach { try? $0.close() } }
        for handle in handles {
            let fd = handle.fileDescriptor
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) != -1 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        HandInput.counter.route(.documentScript)
        HandInput.mark()
        try process.run()
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        var data = [Data(), Data()]
        var eof = [false, false]
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        do {
            while true {
                try Task.checkCancellation()
                // A bounded batch keeps a continuously writing child from starving timeout/cancel.
                for i in handles.indices where !eof[i] {
                    for _ in 0..<16 {
                        let count = Darwin.read(handles[i].fileDescriptor, &bytes, bytes.count)
                        if count > 0 {
                            guard data[i].count <= outputLimit - count else { throw Failure.outputLimit }
                            data[i].append(contentsOf: bytes.prefix(count))
                        } else if count == 0 {
                            eof[i] = true
                            break
                        } else if errno == EAGAIN || errno == EWOULDBLOCK {
                            break
                        } else if errno != EINTR {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                    }
                }
                if !process.isRunning && eof.allSatisfy({ $0 }) { break }
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timedOut }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        } catch {
            // Do not return while our exact Process is still running. Cancellation must not skip cleanup.
            if process.isRunning {
                process.terminate()
                await reap(process, for: 0.3)
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    await reap(process, for: 0.5)
                }
                if process.isRunning { throw Failure.cleanupIncomplete(process.processIdentifier) }
            }
            throw error
        }
        return (String(decoding: data[0], as: UTF8.self), String(decoding: data[1], as: UTF8.self), process.terminationStatus)
    }

    private static func reap(_ process: Process, for seconds: TimeInterval) async {
        await Task.detached {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                usleep(10_000)
            }
        }.value
    }
}
