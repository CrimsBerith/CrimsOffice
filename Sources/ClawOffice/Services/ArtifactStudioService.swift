import AppKit
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum ArtifactKind: String, Codable, CaseIterable, Hashable, Sendable {
    case mermaid
    case html
    case svg
    case chart
    case markdown

    var displayLabel: String {
        switch self {
        case .mermaid: return "Mermaid Diyagram"
        case .html: return "İnteraktif HTML"
        case .svg: return "SVG Vektör"
        case .chart: return "Grafik / Chart"
        case .markdown: return "Rapor / Doküman"
        }
    }

    var systemImage: String {
        switch self {
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .html: return "macwindow"
        case .svg: return "scribble.variable"
        case .chart: return "chart.bar.xaxis"
        case .markdown: return "doc.richtext"
        }
    }

    var defaultFileExtension: String {
        switch self {
        case .mermaid: return "html"
        case .html: return "html"
        case .svg: return "svg"
        case .chart: return "html"
        case .markdown: return "md"
        }
    }
}

struct GeneratedArtifact: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var title: String
    var kind: ArtifactKind
    var sourceCode: String
    var agentName: String
    var sourceMessageId: UUID? = nil
    var createdAt: Date = Date()
    var metadataSummary: String = ""
}

struct A2UIFieldSpec: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var label: String
    var type: String // text, textarea, number, toggle, select
    var defaultValue: String = ""
    var options: [String] = []
    var required: Bool = false
}

struct A2UIFormSpec: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var formId: String
    var title: String
    var description: String = ""
    var submitLabel: String = "Gönder"
    var fields: [A2UIFieldSpec]
    var rawJSON: String = ""
}

enum ArtifactStudioService {
    private static let supportedFenceLanguages: Set<String> = [
        "mermaid", "mmd", "html", "htm", "svg", "chart", "echarts", "chartjs"
    ]

    /// Safe locator for bundled offline `mermaid.min.js` avoiding Bundle.module fatal errors inside `.app` builds.
    static func mermaidBundleURL() -> URL? {
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("artifacts/mermaid.min.js"),
            Bundle.main.resourceURL?.appendingPathComponent("ClawOffice_ClawOffice.bundle/artifacts/mermaid.min.js"),
            Bundle.main.bundleURL.appendingPathComponent("ClawOffice_ClawOffice.bundle/artifacts/mermaid.min.js"),
            Bundle.main.url(forResource: "mermaid.min", withExtension: "js", subdirectory: "artifacts"),
            safeSwiftPMArtifactsBundle()?.url(forResource: "mermaid.min", withExtension: "js", subdirectory: "artifacts"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Sources/ClawOffice/Resources/artifacts/mermaid.min.js"),
            URL(fileURLWithPath: "/Volumes/DATA/Builds/ClawOffice/Sources/ClawOffice/Resources/artifacts/mermaid.min.js")
        ]
        for url in candidates.compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        if !Bundle.main.bundlePath.hasSuffix(".app"),
           let url = Bundle.module.url(forResource: "mermaid.min", withExtension: "js", subdirectory: "artifacts") {
            return url
        }
        return nil
    }

    private static func safeSwiftPMArtifactsBundle() -> Bundle? {
        let bundleName = "ClawOffice_ClawOffice.bundle"
        let roots: [URL] = [
            Bundle.main.bundleURL,
            Bundle.main.resourceURL ?? Bundle.main.bundleURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/release"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/arm64-apple-macosx/debug")
        ]
        for root in roots {
            let candidate = root.appendingPathComponent(bundleName)
            if let b = Bundle(url: candidate) {
                return b
            }
        }
        return nil
    }

    // MARK: - Extraction (Fenced Artifacts + A2UI Forms)

    private struct ExtractedFenceBlock {
        let language: String
        let body: String
    }

    private static func extractFencedBlocks(from rawMarkdown: String) -> [ExtractedFenceBlock] {
        let normalized = rawMarkdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [ExtractedFenceBlock] = []
        var activeFence: Character? = nil
        var activeFenceLen = 0
        var activeLang = ""
        var buf: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let f = activeFence {
                let runLen = trimmed.prefix(while: { $0 == f }).count
                let rest = trimmed.dropFirst(runLen).trimmingCharacters(in: .whitespaces)
                if trimmed.first == f && runLen >= activeFenceLen && rest.isEmpty {
                    let body = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty {
                        blocks.append(ExtractedFenceBlock(language: activeLang, body: body))
                    }
                    activeFence = nil
                    activeFenceLen = 0
                    activeLang = ""
                    buf.removeAll(keepingCapacity: true)
                } else {
                    buf.append(line)
                }
            } else if let first = trimmed.first, first == "`" || first == "~" {
                let runLen = trimmed.prefix(while: { $0 == first }).count
                if runLen >= 3 {
                    activeFence = first
                    activeFenceLen = runLen
                    activeLang = String(trimmed.dropFirst(runLen))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .components(separatedBy: .whitespaces)
                        .first?
                        .lowercased() ?? ""
                }
            }
        }
        return blocks
    }

    static func extractArtifacts(from markdown: String, agentName: String, messageId: UUID? = nil) -> [GeneratedArtifact] {
        let blocks = extractFencedBlocks(from: markdown)
        var results: [GeneratedArtifact] = []
        var countsByKind: [ArtifactKind: Int] = [:]

        for block in blocks {
            let lang = block.language
            guard supportedFenceLanguages.contains(lang) || (lang == "xml" && block.body.lowercased().contains("<svg")) else {
                continue
            }
            let kind: ArtifactKind
            switch lang {
            case "mermaid", "mmd":
                kind = .mermaid
            case "svg", "xml":
                kind = .svg
            case "chart", "echarts", "chartjs":
                kind = .chart
            default:
                kind = .html
            }

            // Skip trivial snippet examples under 18 chars
            guard block.body.count >= 18 else { continue }
            let idx = (countsByKind[kind] ?? 0) + 1
            countsByKind[kind] = idx
            let title = deriveTitle(kind: kind, body: block.body, index: idx, agentName: agentName)
            let lineCount = max(1, block.body.components(separatedBy: "\n").count)
            results.append(GeneratedArtifact(
                title: title,
                kind: kind,
                sourceCode: block.body,
                agentName: agentName,
                sourceMessageId: messageId,
                metadataSummary: "\(kind.displayLabel) · \(lineCount) satır"
            ))
        }

        // Also extract explicit <artifact title="..." kind="...">...</artifact> tags
        if let rx = try? NSRegularExpression(pattern: #"(?is)<artifact(?:\s+([^>]*))?>([\s\S]*?)</artifact>"#) {
            let ns = markdown as NSString
            for m in rx.matches(in: markdown, range: NSRange(location: 0, length: ns.length)) {
                let attrRaw = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
                let bodyRaw = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines) : ""
                guard bodyRaw.count >= 12 else { continue }
                let rawKind = extractXMLAttr(named: "kind", in: attrRaw)
                    ?? extractXMLAttr(named: "type", in: attrRaw)
                    ?? (bodyRaw.lowercased().contains("<svg") ? "svg" : (bodyRaw.lowercased().contains("flowchart") ? "mermaid" : "html"))
                let kind: ArtifactKind = {
                    switch rawKind.lowercased() {
                    case "mermaid", "mmd": return .mermaid
                    case "svg": return .svg
                    case "chart", "echarts", "chartjs": return .chart
                    case "markdown", "md": return .markdown
                    default: return .html
                    }
                }()
                let idx = (countsByKind[kind] ?? 0) + 1
                countsByKind[kind] = idx
                let title = extractXMLAttr(named: "title", in: attrRaw) ?? deriveTitle(kind: kind, body: bodyRaw, index: idx, agentName: agentName)
                let lineCount = max(1, bodyRaw.components(separatedBy: "\n").count)
                if !results.contains(where: { $0.sourceCode == bodyRaw && $0.kind == kind }) {
                    results.append(GeneratedArtifact(
                        title: title,
                        kind: kind,
                        sourceCode: bodyRaw,
                        agentName: agentName,
                        sourceMessageId: messageId,
                        metadataSummary: "\(kind.displayLabel) · \(lineCount) satır"
                    ))
                }
            }
        }
        return results
    }

    private static func extractXMLAttr(named name: String, in raw: String) -> String? {
        guard !raw.isEmpty,
              let rx = try? NSRegularExpression(pattern: #"\b"# + NSRegularExpression.escapedPattern(for: name) + #"\s*=\s*["']([^"']+)["']"#, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = raw as NSString
        guard let m = rx.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)),
              m.range(at: 1).location != NSNotFound else { return nil }
        let val = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return val.isEmpty ? nil : val
    }

    static func extractA2UIForms(from markdown: String) -> [A2UIFormSpec] {
        let blocks = extractFencedBlocks(from: markdown)
        var forms: [A2UIFormSpec] = []

        for block in blocks {
            let lang = block.language
            guard lang == "a2ui" || (lang == "json" && block.body.contains("\"fields\"") && (block.body.contains("\"a2ui\"") || block.body.contains("\"formId\"") || block.body.contains("\"submitLabel\""))) else {
                continue
            }
            guard let data = block.body.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let rawFields = (root["fields"] as? [[String: Any]]) ?? []
            let fields: [A2UIFieldSpec] = rawFields.enumerated().compactMap { idx, dict in
                let fid = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = (fid?.isEmpty == false) ? fid! : "field_\(idx)"
                let label = (dict["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? key
                let rawType = ((dict["type"] as? String) ?? "text").lowercased()
                let normType: String = ["text", "textarea", "number", "toggle", "checkbox", "radio", "multiselect", "select", "bool", "boolean"].contains(rawType)
                    ? (rawType == "bool" || rawType == "boolean" || rawType == "checkbox" ? "toggle" : rawType)
                    : "text"
                let defVal: String = {
                    if let s = dict["defaultValue"] as? String { return s }
                    if let b = dict["defaultValue"] as? Bool { return b ? "true" : "false" }
                    if let n = dict["defaultValue"] as? NSNumber { return n.stringValue }
                    return ""
                }()
                let opts = (dict["options"] as? [Any])?.map { "\($0)" } ?? []
                let req = (dict["required"] as? Bool) ?? false
                return A2UIFieldSpec(id: key, label: label, type: normType, defaultValue: defVal, options: opts, required: req)
            }
            guard !fields.isEmpty else { continue }
            let formId = (root["formId"] as? String) ?? "a2ui-\(forms.count + 1)"
            let title = (root["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Etkileşimli Form"
            let desc = (root["description"] as? String) ?? ""
            let submit = (root["submitLabel"] as? String) ?? "Yanıtı Gönder"
            forms.append(A2UIFormSpec(
                formId: formId,
                title: title,
                description: desc,
                submitLabel: submit,
                fields: fields,
                rawJSON: block.body
            ))
        }
        return forms
    }

    private static func deriveTitle(kind: ArtifactKind, body: String, index: Int, agentName: String) -> String {
        if kind == .html {
            if let range = body.range(of: "<title>([\\s\\S]*?)</title>", options: [.regularExpression, .caseInsensitive]) {
                let inner = String(body[range])
                    .replacingOccurrences(of: "(?i)</?title>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty {
                    return String(inner.prefix(64))
                }
            }
        }
        let firstLine = body.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if kind == .mermaid {
            return "\(agentName) · Mermaid #\(index) (\(firstLine.prefix(28)))"
        }
        return "\(agentName) · \(kind.displayLabel) #\(index)"
    }

    // MARK: - Sandboxed Offline HTML Rendering & Security CSP

    static func sanitizeHTMLBody(_ raw: String) -> String {
        var cleaned = raw
        // Strip external script src="http(s)://..." and meta refresh redirects to keep rendering strictly offline
        let patterns = [
            "(?is)<script[^>]*\\bsrc\\s*=\\s*[\"']https?://[^>]*>[\\s\\S]*?</script>",
            "(?is)<iframe\\b[^>]*>[\\s\\S]*?</iframe>",
            "(?is)<meta[^>]*http-equiv\\s*=\\s*[\"']refresh[\"'][^>]*>"
        ]
        for pat in patterns {
            cleaned = cleaned.replacingOccurrences(of: pat, with: "", options: .regularExpression)
        }
        return cleaned
    }

    static func buildSandboxedHTML(
        for artifact: GeneratedArtifact,
        isDarkMode: Bool = true,
        inlineMermaidForExport: Bool = false
    ) -> String {
        let csp = "default-src 'none'; script-src 'unsafe-inline' claw-asset:; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; object-src 'none'; base-uri 'none';"
        let bgHex = isDarkMode ? "#0B1120" : "#F8FAFC"
        let fgHex = isDarkMode ? "#E2E8F0" : "#0F172A"
        let cardHex = isDarkMode ? "rgba(30,41,59,0.72)" : "rgba(255,255,255,0.88)"
        let borderHex = isDarkMode ? "rgba(148,163,184,0.22)" : "rgba(15,23,42,0.14)"

        let mermaidScriptTag: String = {
            if artifact.kind != .mermaid { return "" }
            if inlineMermaidForExport,
               let url = mermaidBundleURL(),
               let js = try? String(contentsOf: url, encoding: .utf8) {
                let safeJS = js.replacingOccurrences(of: "</script>", with: "<\\/script>", options: .caseInsensitive)
                return "<script>\(safeJS)</script>"
            }
            return "<script src=\"claw-asset://artifacts/mermaid.min.js\"></script>"
        }()

        let bodyHTML: String
        switch artifact.kind {
        case .mermaid:
            let escaped = htmlEscaped(artifact.sourceCode)
            bodyHTML = """
            <div class="stage">
              <div class="mermaid" id="mmd-target">\(escaped)</div>
              <pre id="mmd-fallback" style="display:none;color:#f87171;white-space:pre-wrap;font-size:12px;"></pre>
            </div>
            \(mermaidScriptTag)
            <script>
            (async () => {
              try {
                if (typeof mermaid === 'undefined') {
                  throw new Error('Çevrimdışı Mermaid motoru yüklenemedi.');
                }
                mermaid.initialize({ startOnLoad: false, securityLevel: 'strict', theme: '\(isDarkMode ? "dark" : "default")' });
                await mermaid.run({ nodes: [document.getElementById('mmd-target')] });
              } catch (err) {
                const fb = document.getElementById('mmd-fallback');
                fb.style.display = 'block';
                fb.textContent = 'Mermaid render uyarısı: ' + (err && err.message ? err.message : String(err));
              }
            })();
            </script>
            """
        case .svg:
            let sanitizedSVG = sanitizeHTMLBody(artifact.sourceCode)
            bodyHTML = """
            <div class="stage svg-wrap">
              \(sanitizedSVG)
            </div>
            """
        case .html:
            let sanitized = sanitizeHTMLBody(artifact.sourceCode)
            if sanitized.lowercased().contains("<html") {
                if let headRange = sanitized.range(of: "<head>", options: .caseInsensitive) {
                    var injected = sanitized
                    injected.insert(contentsOf: "\n<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">", at: headRange.upperBound)
                    return injected
                }
            }
            bodyHTML = """
            <div class="html-frame">
              \(sanitized)
            </div>
            """
        case .chart:
            let jsonSafe = artifact.sourceCode
                .replacingOccurrences(of: "</script>", with: "<\\/script>", options: .caseInsensitive)
            bodyHTML = """
            <div class="stage">
              <canvas id="chart-canvas" width="760" height="420" style="max-width:100%;height:auto;"></canvas>
              <pre id="chart-raw" style="margin-top:12px;font-size:11px;opacity:0.75;white-space:pre-wrap;">\(htmlEscaped(jsonSafe))</pre>
            </div>
            <script>
            (() => {
              try {
                const spec = JSON.parse(\(jsonStringLiteral(jsonSafe)));
                const canvas = document.getElementById('chart-canvas');
                const ctx = canvas.getContext('2d');
                const series = Array.isArray(spec.values) ? spec.values : (Array.isArray(spec.data) ? spec.data : (spec.series && spec.series[0] && Array.isArray(spec.series[0].data) ? spec.series[0].data : []));
                const labels = Array.isArray(spec.labels) ? spec.labels : (spec.xAxis && Array.isArray(spec.xAxis.data) ? spec.xAxis.data : series.map((_, i) => '#' + (i + 1)));
                if (!series.length) return;
                document.getElementById('chart-raw').style.display = 'none';
                const nums = series.map(v => Number(typeof v === 'object' && v ? (v.value ?? 0) : v) || 0);
                const maxV = Math.max(1, ...nums);
                const pad = 44, w = canvas.width - pad * 2, h = canvas.height - pad * 2;
                const barW = Math.max(14, (w / nums.length) * 0.62);
                const step = w / nums.length;
                ctx.fillStyle = '\(fgHex)';
                ctx.font = 'bold 14px -apple-system, sans-serif';
                ctx.fillText(String(spec.title?.text || spec.title || 'Grafik Önizleme'), pad, 24);
                nums.forEach((val, idx) => {
                  const bh = (val / maxV) * (h - 24);
                  const x = pad + idx * step + (step - barW) / 2;
                  const y = pad + h - bh;
                  ctx.fillStyle = '#38BDF8';
                  ctx.fillRect(x, y, barW, bh);
                  ctx.fillStyle = '\(fgHex)';
                  ctx.font = '11px ui-monospace, monospace';
                  ctx.fillText(String(val), x, Math.max(38, y - 6));
                  ctx.fillText(String(labels[idx] || ''), x, canvas.height - 14);
                });
              } catch (_) {}
            })();
            </script>
            """
        case .markdown:
            bodyHTML = "<pre style=\"white-space:pre-wrap;font-size:13px;line-height:1.5;\">\(htmlEscaped(artifact.sourceCode))</pre>"
        }

        return """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta http-equiv="Content-Security-Policy" content="\(csp)">
          <title>\(htmlEscaped(artifact.title))</title>
          <style>
            * { box-sizing: border-box; }
            html, body { margin: 0; padding: 14px; background: \(bgHex); color: \(fgHex); font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; }
            .stage { background: \(cardHex); border: 1px solid \(borderHex); border-radius: 14px; padding: 16px; overflow: auto; }
            .svg-wrap svg { max-width: 100%; height: auto; display: block; margin: 0 auto; }
            .mermaid svg { max-width: 100%; height: auto; display: block; margin: 0 auto; }
          </style>
        </head>
        <body>
        \(bodyHTML)
        </body>
        </html>
        """
    }

    static func exportArtifact(_ artifact: GeneratedArtifact, to destinationURL: URL) throws {
        if artifact.kind == .svg || artifact.kind == .markdown {
            try artifact.sourceCode.write(to: destinationURL, atomically: true, encoding: .utf8)
        } else {
            let standaloneHTML = buildSandboxedHTML(for: artifact, isDarkMode: true, inlineMermaidForExport: true)
            try standaloneHTML.write(to: destinationURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Multimodal Attachment Helpers (Files, Dropped Items, Clipboard Images)

    static func prepareAttachments(from urls: [URL], workspacePath: String) -> [ChatAttachment] {
        var prepared: [ChatAttachment] = []
        let fm = FileManager.default
        let attachDir = attachmentStorageDirectory(workspacePath: workspacePath)
        try? fm.createDirectory(at: attachDir, withIntermediateDirectories: true)

        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 12 * 1024 * 1024 else {
                continue
            }
            let mime = detectMimeType(for: url)
            let safeName = url.lastPathComponent.replacingOccurrences(of: "[^a-zA-Z0-9._-]", with: "_", options: .regularExpression)
            let destURL = attachDir.appendingPathComponent("\(UUID().uuidString.prefix(8))_\(safeName)")
            do {
                try data.write(to: destURL, options: [.atomic])
                var b64: String? = nil
                if mime.hasPrefix("image/") {
                    b64 = encodedImageBase64(from: data, mimeType: mime)
                }
                prepared.append(ChatAttachment(
                    fileName: url.lastPathComponent,
                    mimeType: mime,
                    localPath: destURL.path,
                    base64Preview: b64,
                    sizeBytes: data.count
                ))
            } catch {
                continue
            }
        }
        return prepared
    }

    static func prepareImageAttachment(from image: NSImage, fileName: String = "pasted-image.png", workspacePath: String) -> ChatAttachment? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            return nil
        }
        let fm = FileManager.default
        let attachDir = attachmentStorageDirectory(workspacePath: workspacePath)
        try? fm.createDirectory(at: attachDir, withIntermediateDirectories: true)
        let destURL = attachDir.appendingPathComponent("\(UUID().uuidString.prefix(8))_\(fileName)")
        do {
            try pngData.write(to: destURL, options: [.atomic])
            let b64 = encodedImageBase64(from: pngData, mimeType: "image/png")
            return ChatAttachment(
                fileName: fileName,
                mimeType: "image/png",
                localPath: destURL.path,
                base64Preview: b64,
                sizeBytes: pngData.count
            )
        } catch {
            return nil
        }
    }

    static func formatAttachmentPromptContext(_ attachments: [ChatAttachment]) -> String {
        guard !attachments.isEmpty else { return "" }
        var lines: [String] = ["[KULLANICI EK DOSYALARI (\(attachments.count) ek)]:"]
        var remainingTextBudget = 12_000

        for att in attachments {
            let sizeKB = max(1, att.sizeBytes / 1024)
            let isPDF = att.mimeType == "application/pdf" || att.fileName.lowercased().hasSuffix(".pdf")
            if isPDF, let pdfDoc = PDFDocument(url: URL(fileURLWithPath: att.localPath)) {
                let pageCount = pdfDoc.pageCount
                var extracted = ""
                for idx in 0..<pageCount {
                    if let txt = pdfDoc.page(at: idx)?.string, !txt.isEmpty {
                        extracted += "\n[Sayfa \(idx + 1)]\n\(txt)"
                    }
                    if extracted.count >= 60_000 && pageCount <= 5 { break }
                }
                let trimmedPDF = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
                if pageCount > 5 {
                    let archiveId = MemoryIndexService.shared.archiveObservation(
                        toolName: "pdf_index:\(att.fileName)",
                        content: trimmedPDF.isEmpty ? "(Boş/taranmış PDF)" : trimmedPDF
                    )
                    let preview = String(trimmedPDF.prefix(600))
                    lines.append("- `\(att.fileName)` (PDF, \(pageCount) sayfa, ~\(sizeKB) KB) · Arşiv ID: `\(archiveId)` — tam metin için `<tool name=\"memory_fetch\">\(archiveId)</tool>` çağır.")
                    if !preview.isEmpty {
                        lines.append("```text\n\(preview)\n```")
                    }
                } else {
                    lines.append("- `\(att.fileName)` (PDF, \(pageCount) sayfa, ~\(sizeKB) KB) · yerel yol: `\(att.localPath)`")
                    if !trimmedPDF.isEmpty && remainingTextBudget > 300 {
                        let clip = String(trimmedPDF.prefix(min(4000, remainingTextBudget)))
                        remainingTextBudget -= clip.count
                        lines.append("```text\n\(clip)\n```")
                    }
                }
                continue
            }

            lines.append("- `\(att.fileName)` (\(att.mimeType), ~\(sizeKB) KB) · yerel yol: `\(att.localPath)`")
            if !att.mimeType.hasPrefix("image/"),
               let data = try? Data(contentsOf: URL(fileURLWithPath: att.localPath)) {
                if data.count > 40 * 1024, let fullText = String(data: data, encoding: .utf8), !fullText.isEmpty {
                    let archiveId = MemoryIndexService.shared.archiveObservation(
                        toolName: "log_index:\(att.fileName)",
                        content: fullText
                    )
                    let allLines = fullText.components(separatedBy: .newlines)
                    let head = allLines.prefix(40).joined(separator: "\n")
                    let tail = allLines.count > 80 ? allLines.suffix(40).joined(separator: "\n") : ""
                    lines.append("  * Büyük dosya (\(data.count / 1024) KB, \(allLines.count) satır) SQLite arşive alındı. Tamamı için `<tool name=\"memory_fetch\">\(archiveId)</tool>`. İlk/son 40 satır:")
                    lines.append("```text\n\(head)\(tail.isEmpty ? "" : "\n...\n\(tail)")\n```")
                } else if remainingTextBudget > 300,
                          let text = String(data: data.prefix(4500), encoding: .utf8),
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let snippet = String(text.prefix(min(4000, remainingTextBudget)))
                    remainingTextBudget -= snippet.count
                    lines.append("```\n\(snippet)\n```")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func hasVisionAttachment(in messages: [ChatMessage]) -> Bool {
        messages.contains { msg in
            msg.attachments.contains { $0.mimeType.hasPrefix("image/") }
        }
    }

    /// Downscales image so longest side <= 1568px, strips all EXIF/GPS metadata, and compresses to <= 800KB.
    static func optimizeImageData(_ data: Data, mimeType: String) -> (data: Data, mimeType: String)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1568,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }

        let maxBytes = 800 * 1024
        let isPNG = mimeType.lowercased().contains("png")

        func encodeStrippingEXIF(uti: String, quality: Double?) -> Data? {
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, uti as CFString, 1, nil) else { return nil }
            var props: [CFString: Any] = [:]
            if let quality {
                props[kCGImageDestinationLossyCompressionQuality] = quality
            }
            // Only pixel buffer + optional quality are written; all EXIF/GPS dictionaries are stripped.
            CGImageDestinationAddImage(dest, cgImg, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return out as Data
        }

        if isPNG, let png = encodeStrippingEXIF(uti: UTType.png.identifier, quality: nil), png.count <= maxBytes {
            return (png, "image/png")
        }
        for q in [0.85, 0.72, 0.58, 0.45, 0.32] {
            if let jpg = encodeStrippingEXIF(uti: UTType.jpeg.identifier, quality: q), jpg.count <= maxBytes {
                return (jpg, "image/jpeg")
            }
        }
        if let fallback = encodeStrippingEXIF(uti: UTType.jpeg.identifier, quality: 0.25) {
            return (fallback, "image/jpeg")
        }
        return nil
    }

    private static func attachmentStorageDirectory(workspacePath: String) -> URL {
        let cleanWS = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanWS.isEmpty {
            return URL(fileURLWithPath: cleanWS).appendingPathComponent(".clawoffice-backups/attachments", isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("CrimsOfficeAttachments", isDirectory: true)
    }

    private static func detectMimeType(for url: URL) -> String {
        if let ut = UTType(filenameExtension: url.pathExtension),
           let preferred = ut.preferredMIMEType {
            return preferred
        }
        switch url.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "swift", "py", "ts", "js", "rs", "go", "md", "txt", "log": return "text/plain"
        case "json": return "application/json"
        default: return "application/octet-stream"
        }
    }

    private static func encodedImageBase64(from data: Data, mimeType: String) -> String? {
        if let optimized = optimizeImageData(data, mimeType: mimeType) {
            return optimized.data.base64EncodedString()
        }
        return data.count <= 800 * 1024 ? data.base64EncodedString() : nil
    }

    private static func htmlEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func jsonStringLiteral(_ s: String) -> String {
        if let d = try? JSONSerialization.data(withJSONObject: [s]),
           let arr = String(data: d, encoding: .utf8),
           arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }
}

// MARK: - Zero-Dependency CoreGraphics AppIcon & Web Brand Asset Factory

enum AppIconFactory {
    struct IconSpec {
        let filename: String
        let pixels: Int
        let idiom: String
        let sizePt: String
        let scale: String
    }

    static func resizeOpaquePNG(from cgImage: CGImage, pixels: Int, stripAlpha: Bool = true) -> Data? {
        guard pixels >= 8, pixels <= 2048 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = stripAlpha ? .noneSkipLast : .premultipliedLast
        guard let ctx = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: pixels * 4,
            space: colorSpace,
            bitmapInfo: alphaInfo.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        if stripAlpha {
            ctx.setFillColor(red: 0.05, green: 0.09, blue: 0.16, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let outCG = ctx.makeImage() else { return nil }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, outCG, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    static func renderDeterministicBrandPNG(
        appName: String,
        primaryHex: String = "#0EA5E9",
        accentHex: String = "#6366F1",
        pixels: Int = 1024
    ) -> Data? {
        let dim = max(128, min(1024, pixels))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: dim,
            height: dim,
            bitsPerComponent: 8,
            bytesPerRow: dim * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        func rgb(_ hex: String) -> (CGFloat, CGFloat, CGFloat) {
            let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            var val: UInt64 = 0
            Scanner(string: clean).scanHexInt64(&val)
            guard clean.count == 6 else { return (0.06, 0.55, 0.90) }
            return (CGFloat((val >> 16) & 0xff) / 255.0, CGFloat((val >> 8) & 0xff) / 255.0, CGFloat(val & 0xff) / 255.0)
        }
        let c1 = rgb(primaryHex)
        let c2 = rgb(accentHex)
        let nsColors: [CGColor] = [
            CGColor(colorSpace: colorSpace, components: [c1.0, c1.1, c1.2, 1.0])!,
            CGColor(colorSpace: colorSpace, components: [c2.0, c2.1, c2.2, 1.0])!
        ]
        if let grad = CGGradient(colorsSpace: colorSpace, colors: nsColors as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: dim, y: dim), options: [])
        }
        // Soft inner specular glow ring
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.14)
        let ringRect = CGRect(x: CGFloat(dim) * 0.16, y: CGFloat(dim) * 0.16, width: CGFloat(dim) * 0.68, height: CGFloat(dim) * 0.68)
        ctx.fillEllipse(in: ringRect)

        // Centered monogram text rendered with AppKit onto CGContext
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let monogram: String = {
            if words.count >= 2, let a = words[0].first, let b = words[1].first {
                return String([a, b]).uppercased()
            }
            return String((trimmed.isEmpty ? "CA" : trimmed).prefix(2)).uppercased()
        }()

        let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        let gfx = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gfx
        let font = NSFont.systemFont(ofSize: CGFloat(dim) * 0.36, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let str = monogram as NSString
        let sz = str.size(withAttributes: attrs)
        str.draw(at: NSPoint(x: (CGFloat(dim) - sz.width) / 2.0, y: (CGFloat(dim) - sz.height) / 2.0), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        return rep.representation(using: .png, properties: [:])
    }

    static func generateAppIconSet(
        fromSourceData data: Data,
        appIconSetURL: URL,
        includeIOS: Bool = true,
        includeMacOS: Bool = true
    ) -> (succeeded: Bool, writtenFiles: [String], message: String) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let baseCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return (false, [], "Kaynak ikon görseli çözümlenemedi.")
        }

        var specs: [IconSpec] = []
        if includeIOS {
            specs.append(contentsOf: [
                IconSpec(filename: "ios-120.png", pixels: 120, idiom: "iphone", sizePt: "60x60", scale: "2x"),
                IconSpec(filename: "ios-180.png", pixels: 180, idiom: "iphone", sizePt: "60x60", scale: "3x"),
                IconSpec(filename: "ipad-152.png", pixels: 152, idiom: "ipad", sizePt: "76x76", scale: "2x"),
                IconSpec(filename: "ipad-167.png", pixels: 167, idiom: "ipad", sizePt: "83.5x83.5", scale: "2x"),
                IconSpec(filename: "ios-marketing-1024.png", pixels: 1024, idiom: "ios-marketing", sizePt: "1024x1024", scale: "1x")
            ])
        }
        if includeMacOS {
            specs.append(contentsOf: [
                IconSpec(filename: "mac-16.png", pixels: 16, idiom: "mac", sizePt: "16x16", scale: "1x"),
                IconSpec(filename: "mac-32.png", pixels: 32, idiom: "mac", sizePt: "16x16", scale: "2x"),
                IconSpec(filename: "mac-128.png", pixels: 128, idiom: "mac", sizePt: "128x128", scale: "1x"),
                IconSpec(filename: "mac-256.png", pixels: 256, idiom: "mac", sizePt: "128x128", scale: "2x"),
                IconSpec(filename: "mac-512.png", pixels: 512, idiom: "mac", sizePt: "512x512", scale: "1x"),
                IconSpec(filename: "mac-1024.png", pixels: 1024, idiom: "mac", sizePt: "512x512", scale: "2x")
            ])
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: appIconSetURL, withIntermediateDirectories: true)
            var written: [String] = []
            var jsonImages: [[String: Any]] = []
            for spec in specs {
                guard let png = resizeOpaquePNG(from: baseCG, pixels: spec.pixels, stripAlpha: true) else { continue }
                let dest = appIconSetURL.appendingPathComponent(spec.filename)
                try png.write(to: dest, options: .atomic)
                written.append(spec.filename)
                jsonImages.append([
                    "filename": spec.filename,
                    "idiom": spec.idiom,
                    "scale": spec.scale,
                    "size": spec.sizePt
                ])
            }
            let manifest: [String: Any] = [
                "images": jsonImages,
                "info": ["author": "crimsoffice", "version": 1]
            ]
            let jsonData = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            try jsonData.write(to: appIconSetURL.appendingPathComponent("Contents.json"), options: .atomic)
            written.append("Contents.json")
            return (true, written, "AppIcon.appiconset oluşturuldu (\(written.count) dosya).")
        } catch {
            return (false, [], "AppIcon yazma hatası: \(error.localizedDescription)")
        }
    }

    static func generateWebIconBundle(
        fromSourceData data: Data,
        publicDirURL: URL
    ) -> (succeeded: Bool, writtenFiles: [String], message: String) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let baseCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return (false, [], "Web ikon kaynak görseli okunamadı.")
        }
        let targets: [(String, Int)] = [
            ("favicon-32.png", 32),
            ("apple-touch-icon.png", 180),
            ("icon-192.png", 192),
            ("icon-512.png", 512)
        ]
        do {
            try FileManager.default.createDirectory(at: publicDirURL, withIntermediateDirectories: true)
            var written: [String] = []
            for (name, px) in targets {
                if let png = resizeOpaquePNG(from: baseCG, pixels: px, stripAlpha: true) {
                    try png.write(to: publicDirURL.appendingPathComponent(name), options: .atomic)
                    written.append(name)
                }
            }
            return (!written.isEmpty, written, "Web ikon paketi hazır (\(written.joined(separator: ", "))).")
        } catch {
            return (false, [], "Web ikon hatası: \(error.localizedDescription)")
        }
    }
}
