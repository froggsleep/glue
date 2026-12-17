import AppKit
import ApplicationServices
import Foundation

/// Saves an existing local TextEdit, Pages or Numbers file through the attached numeric window.
/// No Save As, keyboard shortcut, front-document fallback or automatic retry.
package enum DocumentSave {
    package struct FileIdentity: Equatable {
        let path: String
        let device: String
        let inode: String
    }

    package static func identity(document: String?) throws -> FileIdentity {
        guard let document, let url = URL(string: document), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              url.standardizedFileURL.resolvingSymlinksInPath().path == url.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let device = attrs[.systemNumber] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber else {
            throw DocumentEdit.Failure(message: "the attached document has no verified existing local file; no save was sent and Save As was not opened", code: "save_source_changed")
        }
        return FileIdentity(path: url.path, device: device.stringValue, inode: inode.stringValue)
    }

    package static func supports(bundleID: String) -> Bool {
        [.textEdit, .pages, .numbers].contains(DocumentEdit.family(bundleID: bundleID))
    }

    package static func script(bundleID: String) throws -> String {
        guard supports(bundleID: bundleID) else {
            throw DocumentEdit.Failure(message: "glue doc save supports existing local TextEdit, Pages and Numbers files only; no save was sent", code: "unsupported_target")
        }
        // iWork exposes its document URL as a file alias; TextEdit exposes a POSIX path.
        // Both are resolved again from the numeric window before dispatch, never by title or front document.
        let textSuite = DocumentEdit.family(bundleID: bundleID) == .textEdit
        let targetPath = textSuite
            ? "path of document of window id wanted"
            : "POSIX path of (file of document of window id wanted as alias)"
        let frontPath = textSuite
            ? "path of document of window 1"
            : "POSIX path of (file of document of window 1 as alias)"
        return """
    use framework "Foundation"
    use scripting additions
    \(textSuite ? DocumentEdit.textEditIdenticalTextScript + "\n" + DocumentEdit.textEditAppendInputScript : "")
    on run argv
      set wanted to (item 1 of argv) as integer
      set expectedPath to item 2 of argv
      set expectedDevice to item 3 of argv
      set expectedInode to item 4 of argv
      tell application id "\(bundleID)"
        if not (exists window id wanted) then error "glue: no window" number 1001
        set actualPath to \(targetPath)
        if actualPath is missing value or actualPath is not expectedPath then error "glue: save identity mismatch" number 1012
        if frontmost then
          if (id of window 1 is wanted) or ((\(frontPath)) is expectedPath) then error "glue: person in document" number 1004
        end if
        set wasModified to modified of document of window id wanted
      end tell
      set attrs to current application's NSFileManager's defaultManager()'s attributesOfItemAtPath:expectedPath |error|:(missing value)
      if attrs is missing value then error "glue: save file missing" number 1012
      if ((attrs's objectForKey:"NSFileType") as text) is not "NSFileTypeRegular" then error "glue: save file changed" number 1012
      if ((attrs's objectForKey:"NSFileSystemNumber") as text) is not expectedDevice then error "glue: save file changed" number 1012
      if ((attrs's objectForKey:"NSFileSystemFileNumber") as text) is not expectedInode then error "glue: save file changed" number 1012
      tell application id "\(bundleID)"
        if not (exists window id wanted) then error "glue: no window" number 1001
        if (\(targetPath)) is not expectedPath then error "glue: save identity mismatch" number 1012
        if frontmost then
          if (id of window 1 is wanted) or ((\(frontPath)) is expectedPath) then error "glue: person in document" number 1004
        end if
        \(textSuite ? "if (count of argv) is 5 then\n          if not my textEditTextIsIdentical(text of document of window id wanted as text, my textEditAppendText(item 5 of argv)) then error \"glue: save source changed\" number 1012\n        end if" : "")
        save document of window id wanted
        if (\(targetPath)) is not expectedPath then error "glue: save identity changed after dispatch" number 1013
        set stillModified to modified of document of window id wanted
        if stillModified then error "glue: document still modified after save" number 1013
        return "saved existing document; modified before=" & wasModified & "; modified after=" & stillModified
      end tell
    end run
    """
    }

    package static func interpret(output: String, error: String, status: Int32) throws -> String {
        if status == 0 { return output.trimmingCharacters(in: .newlines) }
        let number = AppleScriptError.number(error)
        if ["save identity mismatch", "save file missing", "save file changed", "save source changed"].contains(where: {
            AppleScriptError.isGuard(error, code: 1012, message: $0)
        }) {
            throw DocumentEdit.Failure(message: "the attached document or existing file changed before saving; no save was sent", code: "save_source_changed", scriptError: number)
        }
        if ["save identity changed after dispatch", "document still modified after save"].contains(where: {
            AppleScriptError.isGuard(error, code: 1013, message: $0)
        }) {
            throw DocumentEdit.Failure(message: "save was sent but its result could not be verified; inspect the document and file before trying again", code: "save_unverified", scriptError: number)
        }
        return try DocumentEdit.interpret(output: output, error: error, status: status)
    }

    // TextEdit may compose Unicode during native RTF Save. Canonical equivalents
    // retain the same text; actual content changes must still be rejected.
    package static func textEditRTFBody(data: Data, expected: String) -> String? {
        guard let decoded = try? NSAttributedString(data: data,
                    options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil),
              Array(decoded.string.precomposedStringWithCanonicalMapping.utf8)
                == Array(expected.precomposedStringWithCanonicalMapping.utf8) else { return nil }
        return decoded.string
    }

    package static func textEditSaveBody(pid: pid_t, windowNumber: Int, path: String) throws -> String? {
        guard URL(fileURLWithPath: path).pathExtension.lowercased() == "rtf" else { return nil }
        func fail(file: String = #fileID, line: Int = #line) -> DocumentEdit.Failure {
            DocumentEdit.Failure(message: "TextEdit's RTF export could not preserve canonically equivalent text; no save was sent. The document remains open with its current text.", code: "save_unverified", file: file, line: line)
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let windows = TargetWindow.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let matches = windows.filter { BackgroundKeyRelay.exactNumber($0).map(Int.init) == windowNumber }
        guard matches.count == 1,
              (TargetWindow.attribute(matches[0], kAXDocumentAttribute) as? String).flatMap({ URL(string: $0)?.path }) == path else { throw fail() }
        func editors(_ e: AXUIElement, depth: Int = 0) -> [AXUIElement] {
            guard depth < 24 else { return [] }
            if TargetWindow.attribute(e, kAXRoleAttribute) as? String == kAXTextAreaRole { return [e] }
            return (TargetWindow.attribute(e, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap { editors($0, depth: depth + 1) }
        }
        let fields = editors(matches[0])
        guard fields.count == 1, let body = TargetWindow.attribute(fields[0], kAXValueAttribute) as? String else { throw fail() }
        if !body.isEmpty {
            var range = CFRange(location: 0, length: body.utf16.count)
            var value: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(fields[0], kAXRTFForRangeParameterizedAttribute as CFString,
                        AXValueCreate(.cfRange, &range)!, &value) == .success,
                  let data = value as? Data,
                  textEditRTFBody(data: data, expected: body) != nil else { throw fail() }
        }
        guard let confirmed = TargetWindow.attribute(fields[0], kAXValueAttribute) as? String,
              Array(confirmed.utf8) == Array(body.utf8) else { throw fail() }
        return body
    }

    package static func run(pid: pid_t, windowNumber: Int?, document: String?, windowTitle: String = "") async throws -> String {
        try Task.checkCancellation()
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        let script = try script(bundleID: bundleID)
        guard let windowNumber else {
            throw DocumentEdit.Failure(message: "the attached window has no exact window number; no save was sent", code: "window_gone")
        }
        let file = try identity(document: document)
        // Numbers save commits an open cell editor even while another app is in front.
        if TableCommand.isNumbers(bundleID: bundleID), DocumentEdit.numbersEditorOpen(pid: pid, windowTitle: windowTitle, windowNumber: windowNumber) {
            throw DocumentEdit.Failure(message: "the person has a cell open for typing in this document, so glue did not save; saving would finish their entry. Wait until they finish the entry (Return or Tab) or leave the cell", code: "document_busy")
        }
        let checkedBody = DocumentEdit.family(bundleID: bundleID) == .textEdit
            ? try textEditSaveBody(pid: pid, windowNumber: windowNumber, path: file.path) : nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, String(windowNumber), file.path, file.device, file.inode] + (checkedBody.map { [DocumentEdit.textEditAppendArgument($0)] } ?? [])
        do {
            let result = try await DocumentProcess.run(process, timeout: 15)
            let reply = try interpret(output: result.output, error: result.error, status: result.status)
            guard let checkedBody else { return reply }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: file.path)),
                  let savedBody = textEditRTFBody(data: data, expected: checkedBody) else {
                throw DocumentEdit.Failure(message: "save was sent but the saved RTF text could not be verified as canonically equivalent; inspect the document and file before trying again", code: "save_unverified")
            }
            let normalizationChanged = Array(savedBody.utf8) != Array(checkedBody.utf8)
            return reply + "; normalization_changed=\(normalizationChanged)"
        } catch DocumentProcess.Failure.timedOut {
            throw DocumentEdit.Failure(message: "the save script timed out; a dispatched save may still finish. Inspect the document and file before trying again", code: "script_timeout")
        } catch DocumentProcess.Failure.outputLimit {
            throw DocumentEdit.Failure(message: "the save script returned too much output; inspect the document and file before trying again", code: "script_failed")
        } catch DocumentProcess.Failure.cleanupIncomplete(let childPID) {
            throw DocumentEdit.Failure(message: "the save script (pid \(childPID)) has not stopped; inspect the document and process before trying again", code: "script_timeout")
        }
    }
}
