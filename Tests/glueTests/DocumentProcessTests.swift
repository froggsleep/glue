@testable import GlueCore
@testable import glue
import XCTest

final class DocumentProcessTests: XCTestCase {
    private func child(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script]
        return process
    }

    func testDrainsLargeStdoutAndStderrWithoutDeadlock() async throws {
        let process = child("print STDOUT 'o' x 262144; print STDERR 'e' x 262144;")
        let result = try await DocumentProcess.run(process, timeout: 3)
        XCTAssertEqual(result.output, String(repeating: "o", count: 262144))
        XCTAssertEqual(result.error, String(repeating: "e", count: 262144))
        XCTAssertEqual(result.status, 0)
        XCTAssertFalse(process.isRunning)
    }

    func testSmallOutputAndNonzeroExitArePreserved() async throws {
        let result = try await DocumentProcess.run(child("print 'ok'; print STDERR 'bad'; exit 7;"), timeout: 3)
        XCTAssertEqual(result.output, "ok")
        XCTAssertEqual(result.error, "bad")
        XCTAssertEqual(result.status, 7)
    }

    func testTimeoutReapsChildThatIgnoresTerminate() async throws {
        let process = child("$SIG{TERM}='IGNORE'; sleep 10;")
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await DocumentProcess.run(process, timeout: 0.2)
            XCTFail("expected timeout")
        } catch DocumentProcess.Failure.timedOut { }
        XCTAssertFalse(process.isRunning)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testOutputLimitStopsAndReapsContinuousWriter() async throws {
        let process = child("$|=1; while (1) { print 'x' x 16384; }")
        do {
            _ = try await DocumentProcess.run(process, timeout: 3, outputLimit: 65536)
            XCTFail("expected output limit")
        } catch DocumentProcess.Failure.outputLimit { }
        XCTAssertFalse(process.isRunning)
    }

    func testCancellationAfterEffectReapsWithoutReplaying() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let process = child("open(my $f, '>>', $ARGV[0]) or die; print $f 'once'; close($f); sleep 10;")
        process.arguments!.append(marker.path)
        let task = Task { try await DocumentProcess.run(process, timeout: 10) }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !FileManager.default.fileExists(atPath: marker.path) && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancellation") }
        catch is CancellationError { }
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(try String(contentsOf: marker), "once")
    }
}
