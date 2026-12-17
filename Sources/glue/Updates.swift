import GlueCore
import AppKit
import Security
import Sparkle
import SwiftUI

/// Pure policy: development builds must never contact the update feed.
enum UpdatePolicy {
    static func disabledReason(publicKey: String?, developerID: Bool) -> String? {
        guard developerID else { return "Updates are unavailable in development builds." }
        guard let publicKey, let data = Data(base64Encoded: publicKey), data.count == 32 else {
            return "Updates are unavailable: no valid update public key."
        }
        return nil
    }
}

final class Updates: ObservableObject {
    static let shared = Updates()
    let disabledReason: String?
    let controller: SPUStandardUpdaterController?
    @Published private(set) var automaticallyChecks = false
    private var observation: NSKeyValueObservation?

    private init() {
        disabledReason = UpdatePolicy.disabledReason(
            publicKey: Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            developerID: Self.isDeveloperID())
        if disabledReason == nil {
            let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
            self.controller = controller
            observation = controller.updater.observe(\.automaticallyChecksForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
                self?.automaticallyChecks = updater.automaticallyChecksForUpdates
            }
        } else {
            controller = nil
        }
    }

    func setAutomaticallyChecks(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    private static func isDeveloperID() -> Bool {
        var code: SecCode?
        var requirement: SecRequirement?
        // Apple-issued Developer ID Application certificate; a local certificate name is insufficient.
        let rule = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

struct UpdatesSettingsRow: View {
    @ObservedObject var updates: Updates

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle("Automatically check for updates", isOn: Binding(
                get: { updates.automaticallyChecks },
                set: { updates.setAutomaticallyChecks($0) }))
                .disabled(updates.controller == nil)
            if let reason = updates.disabledReason {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
