import SwiftUI
import AppKit

enum AvatarImageLoader {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()

    /// Paketlenmiş .app içinde Bundle.module fatalError riskine girmeden güvenli görsel yükleyici
    /// (swift test ortamında ise Bundle.module fallback'i ile tüm asset testlerini geçirir)
    static func nsImage(named assetName: String) -> NSImage? {
        guard !assetName.isEmpty else { return nil }
        let key = assetName as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let directCandidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("avatars/\(assetName).png"),
            Bundle.main.resourceURL?.appendingPathComponent("ClawOffice_ClawOffice.bundle/avatars/\(assetName).png"),
            Bundle.main.bundleURL.appendingPathComponent("ClawOffice_ClawOffice.bundle/avatars/\(assetName).png"),
            Bundle.main.url(forResource: assetName, withExtension: "png", subdirectory: "avatars"),
            safeSwiftPMResourceBundle()?.url(forResource: assetName, withExtension: "png", subdirectory: "avatars")
        ]

        for url in directCandidates.compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: url.path),
               let img = NSImage(contentsOf: url) {
                cache.setObject(img, forKey: key)
                return img
            }
        }

        // Son çare: yalnızca .app olmayan geliştirme / XCTest ortamında Bundle.module kullan
        if !Bundle.main.bundlePath.hasSuffix(".app"),
           let url = Bundle.module.url(forResource: assetName, withExtension: "png", subdirectory: "avatars"),
           let img = NSImage(contentsOf: url) {
            cache.setObject(img, forKey: key)
            return img
        }

        return nil
    }

    private static func safeSwiftPMResourceBundle() -> Bundle? {
        let bundleName = "ClawOffice_ClawOffice.bundle"
        let searchRoots: [URL] = [
            Bundle.main.bundleURL,
            Bundle.main.resourceURL ?? Bundle.main.bundleURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/debug"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/release")
        ]
        for root in searchRoots {
            let candidate = root.appendingPathComponent(bundleName)
            if FileManager.default.fileExists(atPath: candidate.path),
               let b = Bundle(url: candidate) {
                return b
            }
        }
        return nil
    }
}

enum AvatarDisplayMode {
    case compactBadge
    case floorSprite
}

struct CrimsBrandLogoView: View {
    var size: CGFloat = 28

    var body: some View {
        Group {
            if let nsImg = AvatarImageLoader.nsImage(named: "crims_logo") {
                Image(nsImage: nsImg)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                    .shadow(color: Color.black.opacity(0.28), radius: 4, y: 1.5)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(hex: "#0369A1"), Color(hex: "#0EA5E9"), Color(hex: "#38BDF8")],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: "sparkles")
                        .font(.system(size: size * 0.52, weight: .bold))
                        .foregroundStyle(.white)
                }
                .frame(width: size, height: size)
            }
        }
    }
}

// MARK: - Yuvarlak Stüdyo İkonu & Masaüstü Avatar Rozeti

struct AgentAvatarView: View {
    let agent: OfficeAgent
    var size: CGFloat = 44
    var showStatusDot: Bool = true
    var isSelected: Bool = false
    var isWalking: Bool = false
    var strideIntensity: Double = 1.0
    var facingLeft: Bool = false
    var mode: AvatarDisplayMode = .compactBadge

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accent: Color { Color(hex: agent.accentHex) }
    private var resolvedAsset: String { OfficeAvatarPreset.resolvedAsset(for: agent) }

    private var statusColor: Color {
        switch agent.status {
        case .idle: return .green
        case .chatting: return .teal
        case .thinking: return .cyan
        case .working: return .purple
        case .runningTool: return .orange
        case .collaborating: return .blue
        case .improving: return .mint
        case .error: return .red
        }
    }

    var body: some View {
        switch mode {
        case .compactBadge:
            circularIconBody(iconSize: size, showGroundShadow: false)
        case .floorSprite:
            circularIconBody(iconSize: max(42, size * 0.72), showGroundShadow: true)
        }
    }

    @ViewBuilder
    private func circularIconBody(iconSize: CGFloat, showGroundShadow: Bool) -> some View {
        let activePulse = agent.status.isBusy
        let dotColor = isWalking ? Color.cyan : statusColor
        let dotSize = showGroundShadow ? max(10, iconSize * 0.23) : max(8, iconSize * 0.24)
        let walkScale: CGFloat = (isWalking && !reduceMotion) ? (1.0 + CGFloat(min(1.0, max(0.0, strideIntensity))) * 0.04) : 1.0
        let walkLift: CGFloat = (isWalking && !reduceMotion) ? -CGFloat(min(1.0, max(0.0, strideIntensity))) * 2.0 : 0.0

        ZStack {
            if showGroundShadow {
                Ellipse()
                    .fill(
                        RadialGradient(
                            colors: [(isSelected ? accent : Color.black).opacity(isSelected ? 0.32 : 0.24), .clear],
                            center: .center,
                            startRadius: 1,
                            endRadius: iconSize * 0.55
                        )
                    )
                    .frame(width: iconSize * 0.88, height: iconSize * 0.22)
                    .offset(y: iconSize * 0.52)
            }

            if activePulse {
                PulseRingView(color: statusColor, size: iconSize)
            } else if isSelected {
                Circle()
                    .stroke(accent.opacity(0.65), lineWidth: showGroundShadow ? 1.8 : 1.5)
                    .frame(width: iconSize + 6, height: iconSize + 6)
            }

            AIVectorCoreBadgeView(
                assetName: resolvedAsset,
                fallbackSymbol: agent.symbolName,
                accent: accent,
                size: iconSize,
                isSelected: isSelected || isWalking
            )
            .scaleEffect(walkScale)
            .offset(y: walkLift)

            if showStatusDot {
                Circle()
                    .fill(dotColor)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: iconSize * 0.35, y: iconSize * 0.35 + walkLift)
            }
        }
        .frame(width: iconSize + (showGroundShadow ? 16 : 8), height: iconSize + (showGroundShadow ? 18 : 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(agent.name), \(isWalking ? "Senkronize oluyor" : agent.status.rawValue)"))
    }
}

/// Resolution-independent vector glass badge rendered natively at Retina DPI (eliminates bitmap downscaling artifacts/dots).
struct AIVectorCoreBadgeView: View {
    let assetName: String
    var fallbackSymbol: String = "cpu.fill"
    let accent: Color
    var size: CGFloat = 44
    var isSelected: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    private var symbolName: String {
        switch assetName {
        case "ai_architect_brain": return "brain.fill"
        case "ai_researcher_lens": return "sparkle.magnifyingglass"
        case "ai_coder_kernel": return "chevron.left.forwardslash.chevron.right"
        case "ai_auditor_shield": return "checkmark.shield.fill"
        case "ai_orchestrator_nexus": return "atom"
        case "ai_analyst_graph": return "chart.xyaxis.line"
        case "ai_designer_prism": return "cube.transparent.fill"
        case "ai_devops_cluster": return "server.rack"
        case "ai_browser_orbital": return "globe"
        case "ai_synth_resonator": return "waveform"
        default: return fallbackSymbol.isEmpty ? "cpu.fill" : fallbackSymbol
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color(red: 0.125, green: 0.155, blue: 0.210), Color(red: 0.055, green: 0.070, blue: 0.100)]
                            : [Color(red: 0.20, green: 0.24, blue: 0.31), Color(red: 0.11, green: 0.14, blue: 0.19)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(0.22), accent.opacity(0.0)],
                        center: .center,
                        startRadius: 0,
                        endRadius: size * 0.52
                    )
                )

            Circle()
                .fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.18), Color.white.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
                .padding(size * 0.05)

            Image(systemName: symbolName)
                .font(.system(size: size * 0.44, weight: .medium))
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.white.opacity(0.95), accent.opacity(0.88))

            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            (isSelected ? accent : Color.white).opacity(isSelected ? 0.78 : 0.30),
                            Color.white.opacity(0.06)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: isSelected ? max(1.3, size * 0.032) : max(0.85, size * 0.022)
                )
        }
        .frame(width: size, height: size)
        .shadow(color: Color.black.opacity(isSelected ? 0.30 : 0.18), radius: size > 48 ? 5 : 3, y: 1.5)
    }
}

typealias BikiniAvatarPickerStrip = CircularAvatarPickerStrip
typealias AIAvatarPickerStrip = CircularAvatarPickerStrip

struct CircularAvatarPickerStrip: View {
    @Binding var selectedAsset: String
    var accentHex: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AI Çekirdek İkonu (10 Rol Modülü)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(OfficeAvatarPreset.allPresets) { preset in
                        let isSel = selectedAsset == preset.assetName
                        Button {
                            selectedAsset = preset.assetName
                        } label: {
                            VStack(spacing: 5) {
                                AIVectorCoreBadgeView(
                                    assetName: preset.assetName,
                                    accent: Color(hex: preset.accentHex),
                                    size: 42,
                                    isSelected: isSel
                                )

                                Text(preset.label.components(separatedBy: " · ").first ?? preset.label)
                                    .font(.system(size: 8.5, weight: isSel ? .bold : .medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .frame(width: 82)
                            .liquidGlassCard(
                                cornerRadius: 12,
                                tint: isSel ? Color(hex: accentHex) : nil,
                                interactive: false
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(isSel ? Color(hex: accentHex).opacity(0.75) : .clear, lineWidth: 1.2)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

private struct PulseRingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let color: Color
    let size: CGFloat
    @State private var animate = false

    var body: some View {
        Circle()
            .stroke(color.opacity(0.55), lineWidth: 2.2)
            .frame(width: size * 1.16, height: size * 1.16)
            .scaleEffect(reduceMotion ? 1.05 : (animate ? 1.18 : 0.94))
            .opacity(reduceMotion ? 0.65 : (animate ? 0.08 : 0.88))
            .onAppear {
                guard !reduceMotion else { return }
                animate = false
                withAnimation(.easeInOut(duration: 1.25).repeatForever(autoreverses: false)) {
                    animate = true
                }
            }
    }
}
