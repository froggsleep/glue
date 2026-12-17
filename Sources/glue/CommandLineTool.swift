import GlueCore
import AppKit
import SwiftUI

/// The `glue` command for the person's own terminal and agents. Turns glue starts already find it
/// without this; the link only matters outside glue. Same place and rules as scripts/bundle.sh.
final class CommandLineTool: ObservableObject {
    static let shared = CommandLineTool()

    enum Status: Equatable {
        case installed
        case missing
        case otherCopy      // a link to some other glue.app
        case blocked        // something else already owns the name
    }

    @Published private(set) var status: Status = .missing
    @Published private(set) var error: String?

    static let link = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/glue")
    private var executable: URL? { Bundle.main.executableURL?.resolvingSymlinksInPath() }

    func refresh() {
        let fm = FileManager.default
        guard let target = try? fm.destinationOfSymbolicLink(atPath: Self.link.path) else {
            status = fm.fileExists(atPath: Self.link.path) ? .blocked : .missing
            return
        }
        if URL(fileURLWithPath: target).resolvingSymlinksInPath() == executable {
            status = .installed
        } else {
            status = target.hasSuffix("/glue.app/Contents/MacOS/glue") ? .otherCopy : .blocked
        }
    }

    func install() {
        guard let executable else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: Self.link.deletingLastPathComponent(), withIntermediateDirectories: true)
            if status == .otherCopy { try fm.removeItem(at: Self.link) }
            try fm.createSymbolicLink(at: Self.link, withDestinationURL: executable)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        refresh()
    }
}

struct CommandLineRow: View {
    @ObservedObject var tool: CommandLineTool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("glue CLI")
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            switch tool.status {
            case .installed:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Installed")
            case .missing:
                Button("Install") { tool.install() }
            case .otherCopy:
                Button("Update") { tool.install() }
            case .blocked:
                EmptyView()
            }
        }
        .onAppear { tool.refresh() }
    }

    private var detail: String {
        if let error = tool.error { return error }
        switch tool.status {
        case .installed: return "In ~/.local/bin, for your own terminal and agents"
        case .missing: return "Adds ~/.local/bin/glue for your own terminal and agents"
        case .otherCopy: return "~/.local/bin/glue points to another copy of glue"
        case .blocked: return "Something else is already at ~/.local/bin/glue"
        }
    }
}
