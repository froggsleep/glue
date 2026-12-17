import Foundation
// Opt-in timing diagnostics contain stage names only, never input or tokens.
// GLUE_HAND_TIMING=1 logs through NSLog; GLUE_HAND_TIMING_FILE=<path> appends the same lines to a file,
// because unified logging does not keep NSLog lines from an app started with `open`.
package enum HandTiming {
    private static let environment = ProcessInfo.processInfo.environment
    private static let file: FileHandle? = environment["GLUE_HAND_TIMING_FILE"].flatMap { path in
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }
    private static let enabled = environment["GLUE_HAND_TIMING"] == "1" || file != nil
    private static let lock = NSLock()
    package static func mark(_ stage: String) {
        guard enabled else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if let file {
            lock.withLock { file.seekToEndOfFile(); file.write(Data("HAND_TIMING \(now) \(stage)\n".utf8)) }
        } else {
            NSLog("HAND_TIMING %llu %@", now, stage)
        }
    }
}
