import AppKit
import Foundation
import Vision

/// Cross-provider capability bridge (`bridgeDepth <= 1`), AAIF skill discovery/activation,
/// 2-tier skill security gate, and isolated sandbox code runner.
final class CapabilityBridgeService: @unchecked Sendable {
    static let shared = CapabilityBridgeService()

    private static let ssrfSafeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        return URLSession(configuration: cfg, delegate: SSRFRedirectGuardDelegate(), delegateQueue: nil)
    }()

    private final class SSRFRedirectGuardDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if let nextURL = request.url,
               BrowserAutomationService.validateBrowserURL(nextURL, allowLocalNetwork: false).allowed {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    struct SkillSecurityVerdict: Equatable, Sendable {
        var allowed: Bool
        var warnings: [String]
        var blockReason: String?
    }

    private static let dangerousPatterns: [(regex: String, label: String)] = [
        (#"curl\s+[^\n]*\|\s*(ba)?sh"#, "curl-to-shell uzaktan kod çalıştırma"),
        (#"wget\s+[^\n]*\|\s*(ba)?sh"#, "wget-to-shell uzaktan kod çalıştırma"),
        (#"/dev/tcp/"#, "gizli ağ soketi (/dev/tcp)"),
        (#"\bnc\s+(-e|-c)\b"#, "reverse shell netcat (-e/-c)"),
        (#"base64\s+(-d|--decode)[^\n]*\|\s*(ba)?sh"#, "gizlenmiş base64 payload çalıştırma"),
        (#"rm\s+-rf\s+/(?:\s|$)"#, "kök dosya sistemi silme komutu"),
        (#":\(\)\s*\{\s*:\|\:&\s*\}"#, "fork bomb deseni")
    ]

    /// 2-tier security gate before persisting downloaded/external SKILL.md files.
    static func evaluateSkillSecurity(markdown: String, sourceRepo: String = "") -> SkillSecurityVerdict {
        for pat in dangerousPatterns {
            if markdown.range(of: pat.regex, options: [.regularExpression, .caseInsensitive]) != nil {
                return SkillSecurityVerdict(
                    allowed: false,
                    warnings: [],
                    blockReason: "Güvenlik Kapısı (Tier-1 Engel): Şüpheli komut deseni tespit edildi — \(pat.label)."
                )
            }
        }
        var warnings: [String] = []
        let lower = markdown.lowercased()
        if lower.contains("sudo ") {
            warnings.append("Yükseltilmiş yetki (sudo) referansı içeriyor.")
        }
        if lower.contains("rm -rf") {
            warnings.append("Özyinelemeli silme (rm -rf) içeriyor; kullanıcı onayı/sandbox içinde çalıştırın.")
        }
        if !sourceRepo.isEmpty && lower.contains("~/.ssh") {
            warnings.append("SSH dizini (~/.ssh) referansı içeriyor.")
        }
        return SkillSecurityVerdict(allowed: true, warnings: warnings, blockReason: nil)
    }

    // MARK: - Grounded Web Search

    static func groundedWebSearch(
        query: String,
        providers: [APIProviderConfig],
        knownSecrets: [String] = [],
        client: LLMClient = .shared
    ) async -> (succeeded: Bool, output: String) {
        let cleanQ = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQ.isEmpty else {
            return (false, "Hata: Arama sorgusu boş.")
        }

        // Prefer first configured native server-search provider (Gemini -> Claude -> OpenRouter)
        let preferred = providers.first {
            $0.isEnabled && $0.isConfigured && $0.capabilities.supportsServerWebSearch
                && (LLMClient.resolvedEndpointKind(for: $0) == .gemini || LLMClient.resolvedEndpointKind(for: $0) == .claude)
        } ?? providers.first { $0.isEnabled && $0.isConfigured && $0.capabilities.supportsServerWebSearch }

        if let prov = preferred {
            let model = prov.defaultModel.isEmpty ? (prov.models.first ?? "gemini-2.5-flash") : prov.defaultModel
            let kind = LLMClient.resolvedEndpointKind(for: prov)
            let searchTools: [[String: Any]]? = {
                switch kind {
                case .gemini:
                    return [["googleSearch": [:]]]
                case .claude:
                    return [["type": "web_search_20250305", "name": "web_search", "max_uses": 3]]
                case .openai:
                    return [["type": "web_search"]]
                default:
                    return nil
                }
            }()
            do {
                let res = try await client.streamChat(
                    provider: prov,
                    model: model,
                    systemPrompt: "Sen kaynak doğrulamalı web araştırma köprüsüsün. Kısa ve kaynak URL'li yanıt ver.",
                    messages: [ChatMessage(role: "user", content: cleanQ)],
                    temperature: 0.2,
                    stream: false,
                    allowLocalEdits: false,
                    knownSecrets: knownSecrets,
                    toolsJSON: searchTools,
                    onDelta: { _ in }
                )
                return (true, "[Web Arama · \(prov.name) / \(res.resolvedModel)]\n\(res.content)")
            } catch {
                // Fall through to DuckDuckGo HTML fallback when upstream is offline
            }
        }

        // Light fallback via DuckDuckGo Lite HTML (no API key needed; respects SSRF allowlist via public HTTPS)
        guard let encoded = cleanQ.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://lite.duckduckgo.com/lite/?q=\(encoded)") else {
            return (false, "Geçersiz arama sorgusu.")
        }
        let safety = BrowserAutomationService.validateBrowserURL(url, allowLocalNetwork: false)
        guard safety.allowed else { return (false, safety.reason ?? "Güvenlik engeli") }

        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("CrimsOffice-macOS/4.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, _) = try await ssrfSafeSession.data(for: req)
            let plain = stripHTMLTags(String(decoding: data, as: UTF8.self))
            let redacted = SecretRedactor.redactOutbound(plain, knownSecrets: knownSecrets).redacted
            let clipped = String(redacted.prefix(3500))
            return (!clipped.isEmpty, clipped.isEmpty ? "Web aramasından sonuç alınamadı." : "[DuckDuckGo Lite Özeti]\n\(clipped)")
        } catch {
            return (false, "Web araması başarısız: \(error.localizedDescription)")
        }
    }

    // MARK: - URL Context Fetcher (SSRF-Safe)

    static func fetchURLContext(
        rawURL: String,
        providers: [APIProviderConfig],
        knownSecrets: [String] = [],
        client: LLMClient = .shared
    ) async -> (succeeded: Bool, output: String) {
        guard let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return (false, "Geçersiz URL: \(rawURL)")
        }
        let safety = BrowserAutomationService.validateBrowserURL(url, allowLocalNetwork: false)
        guard safety.allowed else {
            return (false, safety.reason ?? "SSRF Güvenlik Engeli: Yerel ağ veya izin verilmeyen şema.")
        }

        if let geminiProv = providers.first(where: {
            $0.isEnabled && $0.isConfigured && LLMClient.resolvedEndpointKind(for: $0) == .gemini && $0.capabilities.supportsURLContext
        }) {
            let m = geminiProv.defaultModel.isEmpty ? "gemini-2.5-flash" : geminiProv.defaultModel
            if let res = try? await client.streamChat(
                provider: geminiProv,
                model: m,
                systemPrompt: "Sayfayı özetle ve kilit teknik bilgileri çıkar.",
                messages: [ChatMessage(role: "user", content: "URL içeriğini incele ve özetle: \(url.absoluteString)")],
                temperature: 0.2,
                stream: false,
                allowLocalEdits: false,
                knownSecrets: knownSecrets,
                toolsJSON: [["urlContext": [:]]],
                onDelta: { _ in }
            ) {
                return (true, "[URL Context · \(geminiProv.name)]\n\(res.content)")
            }
        }

        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("CrimsOffice-macOS/4.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await ssrfSafeSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                return (false, "HTTP \(code): \(url.absoluteString)")
            }
            let text = stripHTMLTags(String(decoding: data, as: UTF8.self))
            let redacted = SecretRedactor.redactOutbound(text, knownSecrets: knownSecrets).redacted
            return (true, "[URL Metni · \(url.absoluteString)]\n\(String(redacted.prefix(10_000)))")
        } catch {
            return (false, "URL okuma hatası: \(error.localizedDescription)")
        }
    }

    // MARK: - Media Analysis Bridge

    static func analyzeMedia(
        filePath: String,
        question: String,
        workspacePath: String,
        providers: [APIProviderConfig],
        knownSecrets: [String] = [],
        client: LLMClient = .shared
    ) async -> (succeeded: Bool, output: String) {
        guard let safeURL = PowerShellTools.resolveSafeURL(filePath, workspacePath: workspacePath),
              let raw = try? Data(contentsOf: safeURL), !raw.isEmpty else {
            return (false, "Görsel/ek dosya okunamadı veya kapsam dışı: \(filePath)")
        }
        guard let opt = ArtifactStudioService.optimizeImageData(raw, mimeType: "image/png") else {
            return (false, "Görsel işlenemedi (`\(filePath)`).")
        }
        let att = ChatAttachment(
            fileName: safeURL.lastPathComponent,
            mimeType: opt.mimeType,
            localPath: safeURL.path,
            base64Preview: opt.data.base64EncodedString(),
            sizeBytes: opt.data.count
        )
        if let visionProv = providers.first(where: { $0.isEnabled && $0.isConfigured && $0.capabilities.supportsVision }) {
            let visionModel = visionProv.uniqueModels.first(where: { ModelRouter.isVisionCapable(provider: visionProv, modelId: $0) })
                ?? (visionProv.defaultModel.isEmpty ? "gpt-5.4" : visionProv.defaultModel)
            if let res = try? await client.streamChat(
                provider: visionProv,
                model: visionModel,
                systemPrompt: "Sen görsel analiz uzmanısın. Ekli görseli teknik ayrıntılarıyla yorumla.",
                messages: [ChatMessage(role: "user", content: question.isEmpty ? "Bu görseli analiz et." : question, attachments: [att])],
                temperature: 0.2,
                stream: false,
                allowLocalEdits: false,
                knownSecrets: knownSecrets,
                onDelta: { _ in }
            ), !res.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (true, "[Görsel Analiz · \(visionProv.name) / \(res.resolvedModel)]\n\(res.content)")
            }
        }
        // Offline macOS Vision OCR fallback when no cloud Vision provider is configured or online
        if let ocr = recognizeTextWithMacOSVision(imageData: opt.data) {
            return (true, "[macOS Vision OCR (\(safeURL.lastPathComponent))]\n\(ocr)")
        }
        return (false, "Görsel üzerinde okunabilir metin bulunamadı ve aktif görsel yetenekli (vision) sağlayıcı yok.")
    }

    // MARK: - Image Generation Bridge (OpenAI / Gemini / HF Free / Deterministic Brand PNG)

    static func generateImage(
        prompt: String,
        outputPath: String,
        workspacePath: String,
        providers: [APIProviderConfig],
        knownSecrets: [String] = []
    ) async -> (succeeded: Bool, savedPath: String?, output: String) {
        let cleanPrompt = SecretRedactor.redact(prompt, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrompt.isEmpty else {
            return (false, nil, "Görsel üretim açıklaması (`prompt`) boş olamaz.")
        }
        let targetRel = outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "assets/generated-\(Int(Date().timeIntervalSince1970)).png"
            : outputPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let safeURL = PowerShellTools.resolveSafeURL(targetRel, workspacePath: workspacePath, forWrite: true) else {
            return (false, nil, "Hedef görsel yolu çalışma alanı dışında: \(targetRel)")
        }

        var generatedData: Data? = nil
        var sourceLabel = "Yerel CoreGraphics Marka Üreteci"

        // 1. Try Hugging Face Inference FLUX (cardless free if configured) or OpenAI Image if enabled
        if let hfProv = providers.first(where: { $0.isEnabled && $0.isConfigured && $0.kind == .huggingface }) {
            let endpoint = "https://router.huggingface.co/hf-inference/models/black-forest-labs/FLUX.1-schnell"
            if let url = URL(string: endpoint),
               let payload = try? JSONSerialization.data(withJSONObject: ["inputs": cleanPrompt]) {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 35
                req.setValue("Bearer \(hfProv.apiKey)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = payload
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   data.count > 1024 {
                    generatedData = data
                    sourceLabel = "Hugging Face FLUX.1-schnell"
                }
            }
        }

        if generatedData == nil,
           let openAIProv = providers.first(where: { $0.isEnabled && $0.isConfigured && $0.kind == .openai }) {
            let base = openAIProv.normalizedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let url = URL(string: "\(base)/images/generations"),
               let payload = try? JSONSerialization.data(withJSONObject: [
                "model": "gpt-image-1",
                "prompt": cleanPrompt,
                "size": "1024x1024",
                "response_format": "b64_json"
               ]) {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 40
                req.setValue("Bearer \(openAIProv.apiKey)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = payload
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let arr = json["data"] as? [[String: Any]],
                   let b64 = arr.first?["b64_json"] as? String,
                   let decoded = Data(base64Encoded: b64) {
                    generatedData = decoded
                    sourceLabel = "OpenAI gpt-image-1"
                }
            }
        }

        // 2. Clean zero-dependency CoreGraphics fallback so App Studio icons/hero cards always materialize reliably
        if generatedData == nil {
            generatedData = AppIconFactory.renderDeterministicBrandPNG(appName: cleanPrompt)
        }
        guard let rawPNG = generatedData else {
            return (false, nil, "Görsel baytları oluşturulamadı.")
        }

        do {
            try FileManager.default.createDirectory(at: safeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try rawPNG.write(to: safeURL, options: .atomic)
            var extraNote = ""
            let lowPath = safeURL.path.lowercased()
            if lowPath.contains("appicon") {
                let iconRes = AppIconFactory.generateAppIconSet(
                    fromSourceData: rawPNG,
                    appIconSetURL: safeURL.deletingLastPathComponent().appendingPathComponent("Assets.xcassets/AppIcon.appiconset", isDirectory: true)
                )
                if iconRes.succeeded { extraNote = " + \(iconRes.message)" }
            }
            return (true, safeURL.path, "[generate_image · \(sourceLabel)] Kaydedildi: `\(safeURL.path)` (\(rawPNG.count) bayt)\(extraNote)")
        } catch {
            return (false, nil, "Görsel kaydedilemedi: \(error.localizedDescription)")
        }
    }

    /// On-device macOS Vision OCR (`VNRecognizeTextRequest`) fallback for text/error screenshots without cloud Vision.
    static func recognizeTextWithMacOSVision(imageData: Data) -> String? {
        guard let nsImage = NSImage(data: imageData) else { return nil }
        var rect = NSRect(origin: .zero, size: nsImage.size)
        guard let cgImage = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        var extracted: [String] = []
        let request = VNRecognizeTextRequest { req, _ in
            guard let obs = req.results as? [VNRecognizedTextObservation] else { return }
            for o in obs {
                if let top = o.topCandidates(1).first?.string, !top.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    extracted.append(top)
                }
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let dimInfo = "Boyut: \(cgImage.width)x\(cgImage.height)px"
        guard !extracted.isEmpty else { return nil }
        return "\(dimInfo)\n" + String(extracted.joined(separator: "\n").prefix(6000))
    }

    // MARK: - Escalate to Architect (`bridgeDepth <= 1` Loop Guard)

    static func escalateToArchitect(
        question: String,
        contextSummary: String,
        bridgeDepth: Int,
        callerProviderId: UUID,
        providers: [APIProviderConfig],
        knownSecrets: [String] = [],
        client: LLMClient = .shared
    ) async -> (succeeded: Bool, output: String) {
        guard bridgeDepth < 1 else {
            return (false, "Özyineleme sınırı (`bridgeDepth <= 1`): Mimari yükseltme döngüsü engellendi.")
        }
        let target = providers.first { $0.isEnabled && $0.isConfigured && $0.id != callerProviderId }
            ?? providers.first { $0.isEnabled && $0.isConfigured }
        guard let prov = target else {
            return (false, "Aktif mimar sağlayıcısı bulunamadı.")
        }
        let archModel = prov.uniqueModels.first(where: {
            let l = $0.lowercased()
            return l.contains("opus") || l.contains("gpt-5") || l.contains("pro") || l.contains("glm-5") || l.contains("hydrogen-xhigh")
        }) ?? (prov.defaultModel.isEmpty ? (prov.models.first ?? "auto") : prov.defaultModel)

        let prompt = "[MİMARİ DANIŞMA · bridgeDepth=1]\nSoru: \(question)\n\nBağlam:\n\(String(contextSummary.prefix(4000)))"
        do {
            let res = try await client.streamChat(
                provider: prov,
                model: archModel,
                systemPrompt: "Sen Kıdemli Yazılım Mimarısın. Kök neden, riskler ve net uygulama kararını kısa biçimde ver.",
                messages: [ChatMessage(role: "user", content: prompt)],
                temperature: 0.2,
                stream: false,
                allowLocalEdits: false,
                knownSecrets: knownSecrets,
                onDelta: { _ in }
            )
            return (true, "[Mimar Kararı · \(prov.name) / \(res.resolvedModel)]\n\(res.content)")
        } catch {
            return (false, "Mimar danışma hatası: \(error.localizedDescription)")
        }
    }

    // MARK: - Isolated Sandbox Code Execution

    static func runSandboxCode(
        language: String,
        code: String,
        timeoutSeconds: TimeInterval = 10
    ) async -> (succeeded: Bool, output: String) {
        let lowerLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty else {
            return (false, "Hata: Çalıştırılacak kod boş.")
        }
        if PowerShellTools.isBlockedShellCommand(cleanCode) {
            return (false, "Güvenlik engeli: Sandbox içinde yasaklı sistem/yıkıcı komut deseni engellendi.")
        }
        let ext: String
        let execPath: String
        let argsPrefix: [String]
        switch lowerLang {
        case "python", "py", "python3":
            ext = "py"
            execPath = "/usr/bin/python3"
            argsPrefix = []
        case "swift":
            ext = "swift"
            execPath = "/usr/bin/swift"
            argsPrefix = []
        case "sh", "zsh", "bash":
            ext = "sh"
            execPath = "/bin/zsh"
            argsPrefix = []
        default:
            return (false, "Desteklenmeyen sandbox dili: '\(language)' (python, swift, zsh desteklenir).")
        }

        let fm = FileManager.default
        let tmpSandbox = fm.temporaryDirectory.appendingPathComponent("CrimsSandbox-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tmpSandbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return (false, "Sandbox dizini oluşturulamadı: \(error.localizedDescription)")
        }
        defer { try? fm.removeItem(at: tmpSandbox) }

        let scriptURL = tmpSandbox.appendingPathComponent("main.\(ext)")
        do {
            try cleanCode.write(to: scriptURL, atomically: true, encoding: .utf8)
        } catch {
            return (false, "Sandbox dosyası yazılamadı: \(error.localizedDescription)")
        }

        let sandboxRealPath = scriptURL.deletingLastPathComponent().resolvingSymlinksInPath().path
        let modCacheURL = tmpSandbox.appendingPathComponent("modcache", isDirectory: true)
        try? fm.createDirectory(at: modCacheURL, withIntermediateDirectories: true)
        let modCacheRealPath = modCacheURL.resolvingSymlinksInPath().path
        var langArgs = argsPrefix
        if ext == "swift" {
            langArgs += ["-module-cache-path", modCacheRealPath]
        }
        langArgs.append(scriptURL.path)

        let sandboxExecBin = "/usr/bin/sandbox-exec"
        let home = fm.homeDirectoryForCurrentUser.path
        let quotedPathEscape: (String) -> String = {
            $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let innerCmd: String
        if fm.isExecutableFile(atPath: sandboxExecBin) {
            let profileURL = tmpSandbox.appendingPathComponent("policy.sb")
            let profileRealPath = sandboxRealPath + "/policy.sb"
            let profile = """
            (version 1)
            (allow default)
            (deny network*)
            (deny file-write* (regex #".*"))
            (allow file-write*
                (subpath "\(quotedPathEscape(sandboxRealPath))")
                (literal "/dev/null")
                (literal "/dev/dtracehelper")
                (regex #"^/private/var/folders/[^/]+/[^/]+/T/xcrun_db-")
            )
            (deny file-write* (literal "\(quotedPathEscape(profileRealPath))"))
            (deny file-read*
                (subpath "\(quotedPathEscape(home + "/.ssh"))")
                (subpath "\(quotedPathEscape(home + "/.gnupg"))")
                (subpath "\(quotedPathEscape(home + "/.aws"))")
                (subpath "\(quotedPathEscape(home + "/.kube"))")
                (subpath "\(quotedPathEscape(home + "/.openclaw/identity"))")
                (regex #".*/\\.secrets\\.(key|vault)$")
                (regex #".*/\\.auth-token$")
                (regex #".*/mac-control\\.token$")
                (regex #".*/openclaw\\.json$")
                (regex #".*/config-v4\\.json$")
            )
            """
            try? profile.write(to: profileURL, atomically: true, encoding: .utf8)
            let cmdArgs = ["-f", profileURL.path, execPath] + langArgs
            innerCmd = "TMPDIR=\(PowerShellTools.shellSingleQuoted(sandboxRealPath)) " + ([sandboxExecBin] + cmdArgs).map(PowerShellTools.shellSingleQuoted).joined(separator: " ")
        } else {
            innerCmd = "TMPDIR=\(PowerShellTools.shellSingleQuoted(sandboxRealPath)) " + ([execPath] + langArgs).map(PowerShellTools.shellSingleQuoted).joined(separator: " ")
        }

        let res = await PowerShellTools.runCommand(
            innerCmd,
            workspacePath: tmpSandbox.path,
            wrapWithRTK: false,
            timeoutSeconds: min(max(2, timeoutSeconds), 20)
        )
        let redacted = SecretRedactor.redact(res.output)
        let clipped = String(redacted.prefix(8000))
        return (res.succeeded, clipped.isEmpty ? "(Çıktı yok)" : clipped)
    }

    // MARK: - AAIF Capability Discovery & Progressive Activation

    static func discoverCapabilities(
        query: String,
        skills: [AgentSkill],
        connectors: [ServiceConnector]
    ) -> String {
        let lowQ = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let terms = lowQ.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 }

        var lines: [String] = ["[KEŞFEDİLEN YETENEK & ARAÇLAR (AAIF / BRIDGE)]:"]
        let bridgeItems: [(name: String, desc: String)] = [
            ("grounded_web_search", "Canlı web araması (Gemini Google Search / Claude Web Search / fallback)"),
            ("fetch_url_context", "SSRF korumalı URL içerik okuma & özetleme"),
            ("analyze_media", "Görsel/ek dosya boyutlandırma + vision model analizi"),
            ("generate_image", "Görsel/ikon PNG üretimi (HuggingFace/OpenAI + yerel CoreGraphics fallback)"),
            ("generate_app_icon", "1024px kaynak veya monogramdan Apple AppIcon.appiconset + Web favicon paketi üretir"),
            ("scaffold_app_project", "9 platform (ios_swiftui, ios_game_spritekit, ios_game_realitykit, unity_mobile, macos_swiftui, web_fullstack, react_native_expo, flutter_mobile, android_native) için starter iskelet kurar"),
            ("run_runtime_qa", "Canlı Web/iOS Simülatör açıp 390px/1280px ekran görüntüsü, JS/log telemetrisi ve Vision 10 puan QA çalıştırır"),
            ("escalate_to_architect", "Derinlik sınırlı (depth<=1) kıdemli mimar danışma köprüsü"),
            ("run_sandbox_code", "Geçici izole sandbox dizininde python/swift/zsh kod doğrulama"),
            ("activate_skill", "Belirli bir SKILL.md yeteneğinin tam talimatlarını oturum içine yükler")
        ]
        for b in bridgeItems where terms.isEmpty || terms.contains(where: { b.name.contains($0) || b.desc.lowercased().contains($0) }) {
            lines.append("- [Bridge] `\(b.name)`: \(b.desc)")
        }
        for s in skills {
            let hay = "\(s.id) \(s.name) \(s.description) \(s.triggers.joined(separator: " "))".lowercased()
            if terms.isEmpty || terms.contains(where: { hay.contains($0) }) {
                lines.append("- [Skill \(s.isEnabled ? "Aktif" : "Pasif")] `/\(s.id)` (\(s.name)): \(s.description)")
            }
        }
        for c in connectors {
            let toolsStr = c.discoveredTools.map(\.name).prefix(6).joined(separator: ", ")
            let hay = "\(c.slug) \(c.name) \(c.description) \(toolsStr)".lowercased()
            if terms.isEmpty || terms.contains(where: { hay.contains($0) }) {
                lines.append("- [Connector \(c.transport.rawValue)] `\(c.slug)` (\(c.name)): \(toolsStr.isEmpty ? c.description : toolsStr)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func activateSkill(
        slug: String,
        skills: inout [AgentSkill]
    ) -> (succeeded: Bool, output: String) {
        let cleanSlug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "/ \n\t")).lowercased()
        guard let idx = skills.firstIndex(where: {
            $0.id.lowercased() == cleanSlug || $0.name.lowercased() == cleanSlug
        }) else {
            return (false, "Skill bulunamadı: '\(slug)'. Önce `discover_capabilities` çalıştır.")
        }
        skills[idx].isEnabled = true
        let s = skills[idx]
        var bundleNotes: [String] = []
        if !s.sourcePath.isEmpty && s.sourcePath != "Dahili" {
            let skillDir = URL(fileURLWithPath: s.sourcePath).deletingLastPathComponent()
            for sub in ["scripts", "references", "assets"] {
                let subDir = skillDir.appendingPathComponent(sub)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: subDir.path, isDirectory: &isDir), isDir.boolValue {
                    bundleNotes.append("\(sub)/")
                }
            }
        }
        let bundleLine = bundleNotes.isEmpty ? "" : "\nPaket Alt Dizinleri: \(bundleNotes.joined(separator: ", "))"
        return (true, "[Skill Aktifleştirildi: \(s.name) (`/\(s.id)`)]\(bundleLine)\n\(String(s.body.prefix(3600)))")
    }

    private static func stripHTMLTags(_ raw: String) -> String {
        let noScripts = raw.replacingOccurrences(
            of: #"(?is)<(script|style)[^>]*>.*?</\1>"#,
            with: " ",
            options: .regularExpression
        )
        let stripped = noScripts.replacingOccurrences(
            of: #"<[^>]+>"#,
            with: " ",
            options: .regularExpression
        )
        return stripped
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
