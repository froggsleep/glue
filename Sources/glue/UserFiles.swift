import GlueCore
import AppKit
import UniformTypeIdentifiers

/// Files crossing the sandbox line in either direction: what the person attaches to a question
/// (copied under the work folder, where the model's tools can read it) and what the model made for
/// them (copied out to Downloads with `glue save`, since the model cannot write outside the work folder).
enum UserFiles {
    /// Where attached files live: under the work folder so claude's Read tool and codex's sandbox reach them.
    static let attachments: URL = {
        let dir = Runner.workDirectory.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func isImage(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
    }

    /// Copy the person's files in, one folder per question so two attachments can share a name.
    static func stage(_ files: [URL], into directory: URL = attachments, now: Date = Date()) throws -> [URL] {
        guard !files.isEmpty else { return [] }
        let fm = FileManager.default
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let folder = unique(directory.appendingPathComponent(stamp.string(from: now), isDirectory: true))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return try files.map { file in
            let destination = unique(folder.appendingPathComponent(file.lastPathComponent))
            try fm.copyItem(at: file, to: destination)
            return destination
        }
    }

    /// A pasted or dragged picture that is not a file yet, written out as PNG so it can be staged like one.
    static func write(_ image: NSImage, named name: String = "image") -> URL? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glue-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("\(name).png")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
            return url
        } catch { return nil }
    }

    /// What the prompt says about attached files. Claude reads an image with its Read tool; codex
    /// gets images with each turn as well, so the path is for reference there.
    static func promptLines(_ files: [URL], provider: Provider) -> [String] {
        guard !files.isEmpty else { return [] }
        var lines = ["<attachments>", "The user attached these files to this question:"]
        for file in files {
            lines.append(isImage(file) ? "\(file.path) (read this image file)" : "\(file.path) (a file to read with your tools)")
        }
        lines.append("</attachments>")
        return lines
    }

    /// What the chip under a question says about the files that went along.
    static func summary(_ files: [URL]) -> String? {
        switch files.count {
        case 0: return nil
        case 1: return files[0].lastPathComponent
        default: return "\(files.count) files"
        }
    }

    /// `glue save <path> [name]`: the model's file, copied out to Downloads. `path` is absolute, `~`, or
    /// relative to the work folder. The copy never replaces a file already there.
    static func save(_ path: String, as name: String? = nil, workDirectory: URL = Runner.workDirectory,
                     downloads: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]) throws -> URL {
        let source = resolvedPath(path, workDirectory: workDirectory)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &directory) else {
            throw HandError("no file at \(source.path); write it under the work folder first", code: "not_found")
        }
        guard !directory.boolValue else { throw HandError("\(source.path) is a folder; save one file at a time", code: "invalid_request") }
        let chosen = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !chosen.contains("/"), chosen != "..", chosen != "." else { throw HandError("the name is a file name, not a path", code: "invalid_request") }
        let destination = unique(downloads.appendingPathComponent(chosen.isEmpty ? source.lastPathComponent : chosen))
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    /// `name.pdf`, then `name 2.pdf`, `name 3.pdf`, … until nothing is in the way.
    static func unique(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for n in 2... {
            var candidate = url.deletingLastPathComponent().appendingPathComponent("\(stem) \(n)")
            if !ext.isEmpty { candidate = candidate.appendingPathExtension(ext) }
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return url
    }

    /// A link destination as something the panel can open. `file://` and web links stay; a bare path
    /// becomes a file URL, `~` expands, and a relative path is looked up under the work folder. A bare
    /// host like `example.com/page` that is not a file there is read as a web address.
    static func resolvedLink(_ link: URL, workDirectory: URL = Runner.workDirectory) -> URL {
        guard link.scheme == nil else { return link }
        let path = link.path
        guard !path.isEmpty else { return link }
        if path.hasPrefix("/") || path.hasPrefix("~") { return resolvedPath(path, workDirectory: workDirectory) }
        let local = resolvedPath(path, workDirectory: workDirectory)
        if FileManager.default.fileExists(atPath: local.path) { return local }
        let host = path.split(separator: "/").first ?? ""
        if host.contains("."), !host.hasPrefix("."), let web = URL(string: "https://" + link.absoluteString) { return web }
        return local
    }

    static func resolvedPath(_ path: String, workDirectory: URL) -> URL {
        let expanded = NSString(string: path).expandingTildeInPath
        let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : workDirectory.appendingPathComponent(expanded)
        return url.standardizedFileURL
    }

    /// CommonMark drops a link whose destination has a space in it, which a path under
    /// "Application Support" always has. Spaces inside `](…)` are encoded before parsing.
    static func encodeLinkSpaces(_ text: String) -> String {
        guard text.contains("](") else { return text }
        var out = ""
        var rest = text[...]
        while let open = rest.range(of: "](") {
            out += rest[..<open.upperBound]
            let after = rest[open.upperBound...]
            guard let close = after.firstIndex(of: ")"), !after[..<close].contains("\n"),
                  !after.hasPrefix("<") else { rest = after; continue }
            let destination = after[..<close]
            out += destination.contains(" ") ? destination.replacingOccurrences(of: " ", with: "%20") : String(destination)
            rest = after[close...]
        }
        out += rest
        return out
    }
}
