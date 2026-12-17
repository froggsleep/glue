import GlueCore
import AppKit
import SwiftUI

/// Motion shared across the app. Springs settle without overshoot so nothing wobbles beside someone's work.
enum Motion {
    static let arrive = Animation.spring(response: 0.38, dampingFraction: 0.86)
    static let snap = Animation.spring(response: 0.26, dampingFraction: 0.9)
    static let quick = Animation.easeOut(duration: 0.16)
}

enum Metrics {
    static let panelRadius: CGFloat = 16
    static let fieldRadius: CGFloat = 18
    static let bubbleRadius: CGFloat = 16
    static let inset: CGFloat = 14
}

/// All chat type sizes follow the selected body size.
struct Typography: Equatable {
    var body: CGFloat = 13
    var label: CGFloat { body - 2 }
    var caption: CGFloat { body - 1 }
    var note: CGFloat { body - 2 }
    var symbol: CGFloat { body - 3 }
    var code: CGFloat { body - 1.5 }
    var title: CGFloat { body + 2 }
}

private struct TypographyKey: EnvironmentKey {
    static let defaultValue = Typography()
}

extension EnvironmentValues {
    var typography: Typography {
        get { self[TypographyKey.self] }
        set { self[TypographyKey.self] = newValue }
    }
}

extension NSRunningApplication {
    /// The app's own icon, or a generic one if it has none.
    var displayIcon: NSImage {
        icon ?? NSWorkspace.shared.icon(for: .application)
    }
}

/// Glass on systems that have it, a thick material elsewhere.
struct Surface: ViewModifier {
    var radius: CGFloat
    var interactive = false

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: .rect(cornerRadius: radius))
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
        }
    }
}

extension View {
    func surface(radius: CGFloat, interactive: Bool = false) -> some View {
        modifier(Surface(radius: radius, interactive: interactive))
    }
}

/// A small round button that only shows its ground on hover, like the controls in a title bar.
struct IconButton: View {
    let symbol: String
    let help: String
    var active = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(active ? AnyShapeStyle(Color.accentColor)
                                 : hover ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 22, height: 22)
                .background(Circle().fill(.primary.opacity(hover ? 0.1 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hover in withAnimation(Motion.quick) { self.hover = hover } }
    }
}

/// Text that a light passes over while the reply has no words yet.
struct Shimmer: View {
    let text: String
    @State private var phase: CGFloat = -1

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .overlay {
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .primary.opacity(0.85), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.6)
                        .offset(x: phase * geo.size.width * 1.6)
                }
                .mask(Text(text).font(.system(size: 13)))
            }
            .onAppear {
                withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { phase = 1 }
            }
    }
}
