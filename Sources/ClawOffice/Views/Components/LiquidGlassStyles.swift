import SwiftUI

// MARK: - macOS Tahoe 26+ Native Liquid Glass & Multi-Layer Frosted Fallbacks

/// Subtle atmospheric canvas placed behind glass toolbars and cards so translucency & refraction stay legible in both Light and Dark mode.
struct AmbientGlassBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    var accent: Color = Color(hex: "#64748B")

    var body: some View {
        ZStack {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.032, green: 0.042, blue: 0.060), Color(red: 0.048, green: 0.062, blue: 0.086)]
                    : [Color(red: 0.957, green: 0.965, blue: 0.978), Color(red: 0.925, green: 0.937, blue: 0.956)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [
                    accent.opacity(colorScheme == .dark ? 0.065 : 0.050),
                    accent.opacity(0.0)
                ],
                center: UnitPoint(x: 0.25, y: 0.14),
                startRadius: 40,
                endRadius: 680
            )
        }
        .ignoresSafeArea()
        .modifier(BackgroundExtensionIfAvailableModifier())
    }
}

private struct BackgroundExtensionIfAvailableModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.backgroundExtensionEffect()
        } else {
            content
        }
    }
}

private struct GlassIDIfAvailableModifier<ID: Hashable & Sendable>: ViewModifier {
    let id: ID
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffectID(id, in: namespace)
        } else {
            content
        }
    }
}

private struct SoftScrollEdgeIfAvailableModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        } else {
            content
        }
    }
}

/// Groups adjacent Liquid Glass views on macOS 26+ into a shared optical container.
struct LiquidGlassContainer<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

struct LiquidGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var cornerRadius: CGFloat = 16
    var tint: Color? = nil
    var interactive: Bool = false

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder((tint ?? Color.primary).opacity(0.28), lineWidth: 1)
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.10), radius: 8, y: 3)
        } else if #available(macOS 26.0, *) {
            let baseGlass: Glass = {
                var g = Glass.regular
                if let tint {
                    g = g.tint(tint.opacity(colorScheme == .dark ? 0.07 : 0.05))
                }
                if interactive {
                    g = g.interactive()
                }
                return g
            }()
            content
                .glassEffect(baseGlass, in: .rect(cornerRadius: cornerRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.15 : 0.48),
                                    Color.white.opacity(0.03),
                                    Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.75
                        )
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.20 : 0.05), radius: 10, y: 4)
        } else {
            content
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.ultraThinMaterial)
                        if let tint {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .fill(tint.opacity(colorScheme == .dark ? 0.05 : 0.04))
                        }
                    }
                    .allowsHitTesting(false)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.16 : 0.52),
                                    Color.white.opacity(0.04),
                                    Color.primary.opacity(0.08)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.8
                        )
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.20 : 0.05), radius: 10, y: 4)
        }
    }
}

struct LiquidGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var tint: Color? = nil
    var interactive: Bool = true

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Capsule().fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(Capsule().strokeBorder((tint ?? Color.primary).opacity(0.24), lineWidth: 0.9))
        } else if #available(macOS 26.0, *) {
            let baseGlass: Glass = {
                var g = Glass.regular
                if let tint {
                    g = g.tint(tint.opacity(colorScheme == .dark ? 0.08 : 0.06))
                }
                if interactive {
                    g = g.interactive()
                }
                return g
            }()
            content
                .glassEffect(baseGlass, in: .capsule)
                .overlay(
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.16 : 0.45),
                                    Color.white.opacity(0.04)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.65
                        )
                        .allowsHitTesting(false)
                )
        } else {
            content
                .background(
                    ZStack {
                        Capsule().fill(.ultraThinMaterial)
                        if let tint {
                            Capsule().fill(tint.opacity(colorScheme == .dark ? 0.06 : 0.05))
                        }
                    }
                    .allowsHitTesting(false)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10),
                            lineWidth: 0.75
                        )
                        .allowsHitTesting(false)
                )
        }
    }
}

struct LiquidGlassBarModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var tint: Color? = nil

    func body(content: Content) -> some View {
        content
            .background(
                ZStack {
                    if reduceTransparency {
                        Color(nsColor: .windowBackgroundColor)
                    } else {
                        Rectangle().fill(.ultraThinMaterial)
                        if let tint {
                            tint.opacity(colorScheme == .dark ? 0.025 : 0.02)
                        }
                    }
                }
            )
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
                    .frame(height: 0.5)
            }
    }
}

struct GlassActionButtonModifier: ViewModifier {
    var prominent: Bool = false
    var tint: Color? = nil

    private var normalizedAccent: Color? {
        guard let tint else { return nil }
        if tint == .red || tint == .green || tint == .orange {
            return tint
        }
        return Color.accentColor
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                content
                    .buttonStyle(.glassProminent)
                    .tint(normalizedAccent ?? .accentColor)
            } else {
                content
                    .buttonStyle(.glass)
                    .tint(nil)
            }
        } else {
            if prominent {
                content
                    .buttonStyle(.borderedProminent)
                    .tint(normalizedAccent ?? .accentColor)
            } else {
                content
                    .buttonStyle(.bordered)
                    .tint(nil)
            }
        }
    }
}

/// Smoked dark glass container used for terminal output, command consoles, and code blocks.
struct SmokedGlassSurface<Content: View>: View {
    var cornerRadius: CGFloat = 12
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .environment(\.colorScheme, .dark)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color(red: 0.05, green: 0.065, blue: 0.105).opacity(0.88))
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial.opacity(0.35))
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.22), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(0.26), radius: 10, y: 4)
    }
}

/// Consistent section hero banner with glass medallion icon.
struct GlassSectionHeader: View {
    let title: String
    let subtitle: String
    let systemImage: String
    var tint: Color = Color(hex: "#64748B")

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .frame(width: 38, height: 38)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(tint.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    )
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.85))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension View {
    func liquidGlassCard(cornerRadius: CGFloat = 16, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
    }

    func liquidGlassCapsule(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(LiquidGlassCapsuleModifier(tint: tint, interactive: interactive))
    }

    func liquidGlassBar(tint: Color? = nil) -> some View {
        modifier(LiquidGlassBarModifier(tint: tint))
    }

    func liquidGlassButton(prominent: Bool = false, tint: Color? = nil) -> some View {
        modifier(GlassActionButtonModifier(prominent: prominent, tint: tint))
    }

    func liquidGlassID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        modifier(GlassIDIfAvailableModifier(id: id, namespace: namespace))
    }

    func softScrollEdgeEffect() -> some View {
        modifier(SoftScrollEdgeIfAvailableModifier())
    }
}
