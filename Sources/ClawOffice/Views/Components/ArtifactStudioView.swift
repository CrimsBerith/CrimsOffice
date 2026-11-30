import AppKit
import SwiftUI
@preconcurrency import WebKit

/// Custom URL scheme serving local bundled assets (`mermaid.min.js`) strictly offline to the Artifact WebView.
final class ClawArtifactAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(domain: "ArtifactAsset", code: 404))
            return
        }
        let requestedPath = url.path
        if requestedPath.hasSuffix("mermaid.min.js"),
           let fileURL = ArtifactStudioService.mermaidBundleURL(),
           let data = try? Data(contentsOf: fileURL) {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/javascript; charset=utf-8"]
            ) ?? URLResponse(url: url, mimeType: "application/javascript", expectedContentLength: data.count, textEncodingName: "utf-8")
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
            return
        }
        urlSchemeTask.didFailWithError(NSError(domain: "ArtifactAsset", code: 404, userInfo: [NSLocalizedDescriptionKey: "Asset not found: \(url.absoluteString)"]))
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

struct ArtifactWKWebViewRepresentable: NSViewRepresentable {
    let artifact: GeneratedArtifact
    let isDarkMode: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: "claw-asset")

        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 820, height: 560), configuration: cfg)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        loadIfNeeded(view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        loadIfNeeded(nsView, coordinator: context.coordinator)
    }

    private func loadIfNeeded(_ webView: WKWebView, coordinator: Coordinator) {
        let signature = "\(artifact.id.uuidString):\(artifact.sourceCode.hashValue):\(isDarkMode)"
        guard coordinator.lastRenderedSignature != signature else { return }
        coordinator.lastRenderedSignature = signature
        let html = ArtifactStudioService.buildSandboxedHTML(for: artifact, isDarkMode: isDarkMode, inlineMermaidForExport: false)
        webView.loadHTMLString(html, baseURL: URL(string: "claw-asset://localhost/"))
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let schemeHandler = ClawArtifactAssetSchemeHandler()
        var lastRenderedSignature: String = ""

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            if scheme == "claw-asset" || scheme == "about" || scheme == "data" || scheme.isEmpty {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}

struct ArtifactStudioView: View {
    @EnvironmentObject var engine: OfficeEngine
    @Environment(\.colorScheme) private var colorScheme
    @State private var showSource = false
    @State private var statusFeedback = ""

    private var selectedArtifact: GeneratedArtifact? {
        if let sid = engine.selectedArtifactId,
           let hit = engine.artifacts.first(where: { $0.id == sid }) {
            return hit
        }
        return engine.artifacts.first
    }

    var body: some View {
        ZStack {
            AmbientGlassBackdrop()
            VStack(spacing: 14) {
                HStack(spacing: 12) {
                    GlassSectionHeader(
                        title: "Artifact Studio",
                        subtitle: "Çevrimdışı Mermaid diyagramları, SVG, interaktif HTML ve tarayıcı yakalamaları (\(engine.artifacts.count) çıktı)",
                        systemImage: "sparkles.rectangle.stack.fill"
                    )
                    Spacer()
                    if !statusFeedback.isEmpty {
                        Text(statusFeedback)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    if !engine.artifacts.isEmpty {
                        Button("Tümünü Temizle") {
                            engine.artifacts.removeAll()
                            engine.selectedArtifactId = nil
                        }
                        .liquidGlassButton(prominent: false, tint: .red)
                        .controlSize(.small)
                    }
                }

                if engine.artifacts.isEmpty {
                    VStack(spacing: 12) {
                        Spacer()
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("Henüz üretilmiş Artifact yok")
                            .font(.headline)
                        Text("Ajanlardan bir Mermaid diyagramı, SVG grafiği, chart JSON veya interaktif HTML oluşturmasını isteyin; ya da Canlı Browser'dan 'Snapshot → Artifact' butonunu kullanın.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .liquidGlassCard(cornerRadius: 16)
                } else {
                    HStack(alignment: .top, spacing: 14) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(engine.artifacts) { art in
                                    let isSelected = art.id == selectedArtifact?.id
                                    Button {
                                        engine.selectedArtifactId = art.id
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: art.kind.systemImage)
                                                .foregroundStyle(isSelected ? Color.primary : .secondary)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(art.title)
                                                    .font(.caption.bold())
                                                    .lineLimit(1)
                                                Text(art.metadataSummary.isEmpty ? art.agentName : art.metadataSummary)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                        .padding(10)
                                        .liquidGlassCard(cornerRadius: 12, tint: isSelected ? Color(hex: "#64748B") : nil, interactive: true)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(width: 260)

                        if let active = selectedArtifact {
                            VStack(spacing: 10) {
                                HStack(spacing: 8) {
                                    Label(active.title, systemImage: active.kind.systemImage)
                                        .font(.headline)
                                        .lineLimit(1)
                                    Spacer()
                                    Picker("Görünüm", selection: $showSource) {
                                        Text("Önizleme").tag(false)
                                        Text("Kaynak Kod").tag(true)
                                    }
                                    .pickerStyle(.segmented)
                                    .frame(width: 180)

                                    Button("Kopyala") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(active.sourceCode, forType: .string)
                                        statusFeedback = "Kaynak kopyalandı."
                                    }
                                    .liquidGlassButton(prominent: false)
                                    .controlSize(.small)

                                    Button("Dışa Aktar") {
                                        exportArtifactPanel(active)
                                    }
                                    .liquidGlassButton(prominent: true)
                                    .controlSize(.small)
                                }
                                .padding(10)
                                .liquidGlassCard(cornerRadius: 14, interactive: false)

                                if showSource {
                                    SmokedGlassSurface(cornerRadius: 14) {
                                        ScrollView {
                                            Text(active.sourceCode)
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .textSelection(.enabled)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(14)
                                        }
                                    }
                                } else {
                                    ArtifactWKWebViewRepresentable(artifact: active, isDarkMode: colorScheme == .dark)
                                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .stroke(Color.white.opacity(0.16), lineWidth: 1)
                                        )
                                }
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func exportArtifactPanel(_ artifact: GeneratedArtifact) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let baseName = artifact.title
            .replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "-", options: .regularExpression)
            .prefix(40)
        panel.nameFieldStringValue = "\(baseName).\(artifact.kind.defaultFileExtension)"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try ArtifactStudioService.exportArtifact(artifact, to: url)
                statusFeedback = "Dışa aktarıldı: \(url.lastPathComponent)"
            } catch {
                statusFeedback = "Dışa aktarma hatası: \(error.localizedDescription)"
            }
        }
    }
}
