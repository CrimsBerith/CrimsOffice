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
                    .shadow(color: Color(hex: "#E11D48").opacity(0.45), radius: 5, y: 2)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(hex: "#9F1239"), Color(hex: "#E11D48")],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: "flame.fill")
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
        let walkScale: CGFloat = (isWalking && !reduceMotion) ? (1.0 + CGFloat(min(1.0, max(0.0, strideIntensity))) * 0.06) : 1.0
        let walkLift: CGFloat = (isWalking && !reduceMotion) ? -CGFloat(min(1.0, max(0.0, strideIntensity))) * 2.5 : 0.0

        ZStack {
            if showGroundShadow {
                Ellipse()
                    .fill(
                        RadialGradient(
                            colors: [(isSelected || isWalking ? accent : Color.black).opacity(isSelected ? 0.50 : 0.34), .clear],
                            center: .center,
                            startRadius: 1,
                            endRadius: iconSize * 0.55
                        )
                    )
                    .frame(width: iconSize * 0.92, height: iconSize * 0.26)
                    .offset(y: iconSize * 0.52)
            }

            if activePulse {
                PulseRingView(color: statusColor, size: iconSize)
            } else if isSelected {
                Circle()
                    .stroke(accent.opacity(0.85), lineWidth: showGroundShadow ? 2.4 : 2.0)
                    .frame(width: iconSize + 7, height: iconSize + 7)
                    .shadow(color: accent.opacity(0.5), radius: 6)
            }

            if let nsImg = AvatarImageLoader.nsImage(named: resolvedAsset) {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [accent.opacity(0.38), Color(red: 0.08, green: 0.11, blue: 0.19).opacity(0.90)],
                            center: .topLeading,
                            startRadius: 1,
                            endRadius: iconSize * 0.75
                        )
                    )
                    .frame(width: iconSize, height: iconSize)
                    .overlay(
                        Image(nsImage: nsImg)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .scaleEffect(x: facingLeft ? -1.96 : 1.96, y: 1.96, anchor: .top)
                            .offset(y: iconSize * 0.08)
                            .frame(width: iconSize, height: iconSize)
                            .clipShape(Circle())
                    )
                    .overlay(
                        Circle().strokeBorder(
                            (isSelected || isWalking ? accent : Color.white).opacity(isSelected ? 0.92 : 0.52),
                            lineWidth: showGroundShadow ? 1.8 : 1.4
                        )
                    )
                    .shadow(color: accent.opacity(isSelected ? 0.52 : 0.34), radius: showGroundShadow ? 7 : 5, y: 2.5)
                    .scaleEffect(walkScale)
                    .offset(y: walkLift)
            } else {
                fallbackBadge(iconSize: iconSize)
                    .scaleEffect(walkScale)
                    .offset(y: walkLift)
            }

            if showStatusDot {
                Circle()
                    .fill(dotColor)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.7))
                    .shadow(color: dotColor.opacity(0.75), radius: 2.5)
                    .offset(x: iconSize * 0.35, y: iconSize * 0.35 + walkLift)
            }
        }
        .frame(width: iconSize + (showGroundShadow ? 16 : 8), height: iconSize + (showGroundShadow ? 18 : 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(agent.name), \(isWalking ? "Yürüyor" : agent.status.rawValue)"))
    }

    private func fallbackBadge(iconSize: CGFloat) -> some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [
                        accent.opacity(0.96),
                        accent.opacity(0.72),
                        Color(red: 0.07, green: 0.10, blue: 0.17)
                    ],
                    center: .topLeading,
                    startRadius: 2,
                    endRadius: iconSize * 0.95
                )
            )
            .frame(width: iconSize, height: iconSize)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.48), lineWidth: 1.4))
            .overlay(
                Text(agent.emoji.isEmpty ? "✨" : agent.emoji)
                    .font(.system(size: iconSize * 0.46))
            )
            .shadow(color: accent.opacity(isSelected ? 0.50 : 0.32), radius: isSelected ? 8 : 5, y: 2.5)
    }
}

typealias BikiniAvatarPickerStrip = CircularAvatarPickerStrip

struct CircularAvatarPickerStrip: View {
    @Binding var selectedAsset: String
    var accentHex: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Yuvarlak Ajan İkonu (10 Özgün Avatar)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(OfficeAvatarPreset.allPresets) { preset in
                        let isSel = selectedAsset == preset.assetName
                        let presetColor = Color(hex: preset.accentHex)
                        Button {
                            selectedAsset = preset.assetName
                        } label: {
                            VStack(spacing: 5) {
                                ZStack {
                                    Circle()
                                        .fill(
                                            RadialGradient(
                                                colors: [presetColor.opacity(0.36), Color(red: 0.08, green: 0.11, blue: 0.19).opacity(0.90)],
                                                center: .topLeading,
                                                startRadius: 1,
                                                endRadius: 28
                                            )
                                        )
                                        .frame(width: 44, height: 44)
                                    if let nsImg = AvatarImageLoader.nsImage(named: preset.assetName) {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .interpolation(.high)
                                            .aspectRatio(contentMode: .fill)
                                            .scaleEffect(1.96, anchor: .top)
                                            .offset(y: 44 * 0.08)
                                            .frame(width: 44, height: 44)
                                            .clipShape(Circle())
                                    }
                                    Circle()
                                        .strokeBorder(isSel ? Color(hex: accentHex) : Color.white.opacity(0.45), lineWidth: isSel ? 2.2 : 1.2)
                                        .frame(width: 44, height: 44)
                                }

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
                                    .stroke(isSel ? Color(hex: accentHex) : .clear, lineWidth: 1.8)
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
