import GlueCore
import SwiftUI

/// The model and thinking level, chosen from a native menu at the foot of the composer.
struct ModelMenu: View {
    @Environment(\.typography) private var typography
    @ObservedObject var model: ChatModel
    @State private var hover = false

    var body: some View {
        Menu {
            Picker("Model", selection: modelBinding) {
                ForEach(Provider.allCases, id: \.self) { provider in
                    Section(provider.title) {
                        ForEach(Catalog.models.filter { $0.provider == provider }, id: \.self) { choice in
                            Text(choice.display).tag(choice)
                        }
                    }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            Divider()

            Picker("Thinking", selection: effortBinding) {
                Text("Default").tag(String?.none)
                Divider()
                ForEach(model.selection.model.provider.efforts, id: \.self) { level in
                    Text(Selection.title(effort: level)).tag(String?.some(level))
                }
            }
            .pickerStyle(.menu)
        } label: {
            HStack(spacing: 4) {
                Text(model.selection.label)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: typography.label, weight: .medium))
            .foregroundStyle(hover ? .primary : .secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(.primary.opacity(hover ? 0.08 : 0)))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.running)
        .onHover { hover in withAnimation(Motion.quick) { self.hover = hover } }
        .help("Model and thinking level")
    }

    private var modelBinding: Binding<ModelChoice> {
        Binding(get: { model.selection.model }, set: { model.choose($0) })
    }

    private var effortBinding: Binding<String?> {
        Binding(get: { model.selection.effort }, set: { model.selection.effort = $0 })
    }
}
