import Darwin
import Foundation

/// One full-duplex, newline-delimited JSON connection. Deliver messages and EOF
/// in order on the main queue, even when the last read also contains a result.
final class CLIProcess {
    typealias JSON = [String: Any]
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let writes = DispatchQueue(label: "glue.cli.stdin")
    private var buffer = Data() // used only by stdout's serial readability handler
    private var diagnostics = Data()
    var onMessage: ((JSON) -> Void)?
    var onDisconnect: ((String) -> Void)?
    var isRunning: Bool { process.isRunning }

    init(binary: URL, arguments: [String], directory: URL, environment: [String: String]) throws {
        process.executableURL = binary
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // The child can die between an isRunning check and a write. Never let
        // a broken pipe take down the other panels (or change global SIGPIPE).
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // A tool may outlive its parent with stdout still open. Normally EOF
        // delivers the final result first. Bound the wait for inherited pipes.
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.disconnected() }
        }
        try process.run()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                DispatchQueue.main.async { [weak self] in self?.disconnected() }
            } else {
                self?.receive(data)
            }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                diagnostics.append(data)
                diagnostics = diagnostics.suffix(4096)
            }
        }
    }

    private func receive(_ data: Data) {
        var cursor = buffer.endIndex
        buffer.append(data)
        var start = buffer.startIndex
        defer { buffer.removeSubrange(..<start) }
        while let end = buffer[cursor...].firstIndex(of: 10) {
            let line = buffer[start..<end]
            start = end + 1
            cursor = start
            guard !line.isEmpty else { continue }
            guard let message = try? JSONSerialization.jsonObject(with: line) as? JSON else {
                DispatchQueue.main.async { [weak self] in self?.onDisconnect?("Glue couldn’t read the reply. Check the window before trying again.") }
                return
            }
            DispatchQueue.main.async { [weak self] in self?.onMessage?(message) }
        }
    }

    private func disconnected() {
        let tail = String(decoding: diagnostics, as: UTF8.self).split(separator: "\n").suffix(3).joined(separator: "\n")
        onDisconnect?(tail.isEmpty ? "The agent stopped mid-reply. Check the window before trying again." : tail)
    }

    func send(_ message: JSON) {
        // A full window snapshot can exceed a pipe's capacity.
        writes.async { [weak self, handle = input.fileHandleForWriting] in
            do {
                var data = try JSONSerialization.data(withJSONObject: message)
                data.append(10)
                try handle.write(contentsOf: data)
            } catch {
                DispatchQueue.main.async { [weak self] in self?.onDisconnect?(error.localizedDescription) }
            }
        }
    }

    func close() {
        onMessage = nil
        onDisconnect = nil
        writes.async { [handle = input.fileHandleForWriting] in try? handle.close() }
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
