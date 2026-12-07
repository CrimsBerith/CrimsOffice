import Foundation

enum LLMClientError: LocalizedError {
    case invalidURL(String)
    case missingAPIKey(String)
    case httpError(Int, String)
    case cliError(Int32, String)
    case emptyResponse
    case decodingError(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let u): return "Geçersiz API adresi: \(u)"
        case .missingAPIKey(let n): return "\(n) için API anahtarı girilmemiş."
        case .httpError(let c, let d): return "HTTP \(c): \(d)"
        case .cliError(let c, let d): return "CLI Çıkış \(c): \(d)"
        case .emptyResponse: return "Modelden boş yanıt döndü."
        case .decodingError(let m): return "Yanıt çözümlenemedi: \(m)"
        }
    }
}

struct LLMStreamDelta: Sendable {
    let contentChunk: String
    let reasoningChunk: String
    let resolvedModel: String?
    var activeToolBubble: String? = nil
    var completedToolCall: ToolCallRecord? = nil
    var touchedFilePath: String? = nil
    var conversationId: String? = nil
}

struct TouchedFileSnapshot: Sendable, Hashable {
    let filePath: String
    let backupPath: String
    let wasNewFile: Bool
}

enum HTTPFailureCategory: Equatable, Sendable {
    case auth
    case rateLimit(retryAfterSeconds: TimeInterval?)
    case contextOverflow
    case transient
    case clientFatal
}

struct ProviderRateLimitSnapshot: Sendable, Hashable {
    var remainingRequestsMinute: Int? = nil
    var remainingRequestsDay: Int? = nil
}

struct LLMFinalResponse: Sendable {
    let content: String
    let reasoning: String
    let resolvedModel: String
    let latencyMs: Int
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cachedTokens: Int = 0
    var reasoningTokens: Int = 0
    var cacheCreationTokens: Int = 0
    var toolCalls: [ToolCallRecord] = []
    var touchedFiles: [String] = []
    var touchedFileSnapshots: [TouchedFileSnapshot] = []
    var agyConversationId: String? = nil
    var opaqueReasoning: OpaqueReasoningState? = nil
    var rateLimits: ProviderRateLimitSnapshot? = nil

    func attachingRateLimits(from response: URLResponse?) -> LLMFinalResponse {
        guard let http = response as? HTTPURLResponse,
              let snap = LLMClient.extractRateLimitSnapshot(from: http.allHeaderFields) else {
            return self
        }
        var copy = self
        copy.rateLimits = snap
        return copy
    }
}

private struct ClassifiedHTTPFailure: Error {
    let error: LLMClientError
    let category: HTTPFailureCategory
}

final class LLMClient: Sendable {
    static let shared = LLMClient()
    private let session: URLSession

    convenience init() {
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieStorage = nil
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 35
        // Hard cap only; real hangs are caught by the per-stream first-token / inter-chunk stall watchdog.
        // 300 s cut off long but healthy generations (large patches, reasoning models) mid-stream.
        cfg.timeoutIntervalForResource = 900
        self.init(session: URLSession(configuration: cfg))
    }

    init(session: URLSession) {
        self.session = session
    }

    static func resolvedEndpointKind(for provider: APIProviderConfig) -> ProviderKind {
        let lower = provider.normalizedBaseURL.lowercased()
        if provider.kind == .claude || lower.contains("api.anthropic.com") {
            return .claude
        }
        if provider.kind == .gemini || lower.contains("generativelanguage.googleapis.com") {
            return lower.contains("/openai") ? .custom : .gemini
        }
        if provider.kind == .openai || lower.contains("api.openai.com") {
            return .openai
        }
        return provider.kind
    }

    static func extractRateLimitSnapshot(from headers: [AnyHashable: Any]?) -> ProviderRateLimitSnapshot? {
        guard let headers else { return nil }
        var rpmLeft: Int? = nil
        var rpdLeft: Int? = nil
        for (k, v) in headers {
            let key = String(describing: k).lowercased()
            let valStr = String(describing: v).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let num = Int(valStr) else { continue }
            if key == "x-ratelimit-remaining-requests-day" || key == "x-ratelimit-remaining-rpd" {
                rpdLeft = num
            } else if key == "x-ratelimit-remaining-requests" || key == "anthropic-ratelimit-requests-remaining" || key == "x-ratelimit-remaining-rpm" {
                rpmLeft = num
            }
        }
        if rpmLeft == nil && rpdLeft == nil { return nil }
        return ProviderRateLimitSnapshot(remainingRequestsMinute: rpmLeft, remainingRequestsDay: rpdLeft)
    }

    static func parseRetryAfterSeconds(from headers: [AnyHashable: Any]?, rawBody: String = "") -> TimeInterval? {
        if let headers {
            for (k, v) in headers {
                if String(describing: k).caseInsensitiveCompare("Retry-After") == .orderedSame {
                    if let sec = TimeInterval(String(describing: v).trimmingCharacters(in: .whitespacesAndNewlines)), sec >= 0 {
                        return sec
                    }
                }
            }
        }
        if let d = rawBody.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let num = json["retry_after"] as? NSNumber {
                return max(0, num.doubleValue)
            }
            if let err = json["error"] as? [String: Any], let num = err["retry_after"] as? NSNumber {
                return max(0, num.doubleValue)
            }
        }
        return nil
    }

    static func classifyHTTPFailure(
        code: Int,
        message: String,
        headers: [AnyHashable: Any]? = nil,
        rawBody: String = "",
        providerKind: ProviderKind? = nil
    ) -> HTTPFailureCategory {
        let lower = message.lowercased()
        if code == 401 || code == 403 {
            if providerKind == .evren && code == 403 &&
                (lower.contains("term") || lower.contains("şart") || lower.contains("accept")) {
                return .clientFatal
            }
            return .auth
        }
        if code == 429 {
            return .rateLimit(retryAfterSeconds: parseRetryAfterSeconds(from: headers, rawBody: rawBody))
        }
        if [400, 413, 422].contains(code) {
            if lower.contains("maximum context")
                || lower.contains("context_length_exceeded")
                || lower.contains("too many tokens")
                || lower.contains("prompt is too long")
                || lower.contains("token limit") {
                return .contextOverflow
            }
            return .clientFatal
        }
        if [408, 500, 502, 503, 504, 529].contains(code) {
            return .transient
        }
        return .clientFatal
    }

    static func loadPDFBase64IfWithinLimit(from att: ChatAttachment, maxBytes: Int = 12_000_000) -> String? {
        let isPDF = att.mimeType == "application/pdf" || att.fileName.lowercased().hasSuffix(".pdf")
        guard isPDF else { return nil }
        if let cached = att.base64Preview, !cached.isEmpty {
            return cached
        }
        guard !att.localPath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: att.localPath)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sz = (attrs[.size] as? NSNumber)?.intValue,
              sz > 0, sz <= maxBytes,
              let data = try? Data(contentsOf: url),
              data.count <= maxBytes else {
            return nil
        }
        return data.base64EncodedString()
    }

    /// Canonical cross-provider message sanitizer: redacts known secret literals and strips foreign provider thinking signatures.
    static func sanitizeMessagesForProvider(
        _ messages: [ChatMessage],
        targetProvider: APIProviderConfig,
        targetModel: String? = nil,
        knownSecrets: [String] = []
    ) -> [ChatMessage] {
        let targetKind = resolvedEndpointKind(for: targetProvider)
        let allowImages = targetModel.map {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? true : ModelRouter.isVisionCapable(provider: targetProvider, modelId: trimmed)
        } ?? true
        let allowNativePDF = targetProvider.capabilities.supportsNativePDF
        return messages.map { msg in
            var cleaned = msg
            if !cleaned.attachments.isEmpty {
                cleaned.attachments = cleaned.attachments.filter { att in
                    if att.mimeType.hasPrefix("image/") { return allowImages }
                    if att.mimeType == "application/pdf" || att.fileName.lowercased().hasSuffix(".pdf") { return allowNativePDF }
                    return true
                }
            }
            if !knownSecrets.isEmpty || !cleaned.content.isEmpty {
                cleaned.content = SecretRedactor.redactOutbound(cleaned.content, knownSecrets: knownSecrets).redacted
            }
            if let reason = cleaned.reasoning, !reason.isEmpty {
                cleaned.reasoning = SecretRedactor.redactOutbound(reason, knownSecrets: knownSecrets).redacted
            }
            if let opaque = cleaned.opaqueReasoning, opaque.providerKind != targetKind {
                cleaned.opaqueReasoning = nil
            }
            return cleaned
        }
    }

    static func resolvePingURLRequest(for provider: APIProviderConfig, buildBaseRequest: (APIProviderConfig, String) throws -> URLRequest) throws -> URLRequest {
        let resolvedKind = Self.resolvedEndpointKind(for: provider)
        if resolvedKind == .kilo,
           provider.normalizedBaseURL.lowercased().contains("api.kilo.ai"),
           let profileURL = URL(string: "https://api.kilo.ai/api/profile") {
            var req = try buildBaseRequest(provider, "/models")
            req.url = profileURL
            return req
        }
        let pingPath: String
        switch resolvedKind {
        case .evren: pingPath = "/terms/status"
        case .openRouter: pingPath = "/auth/key"
        default: pingPath = "/models"
        }
        return try buildBaseRequest(provider, pingPath)
    }

    func ping(provider: APIProviderConfig) async -> (isOnline: Bool, latencyMs: Int, message: String) {
        if provider.kind == .antigravityCLI {
            let start = Date()
            if let bin = APIProviderConfig.resolveAntigravityCLIPath(hint: provider.normalizedBaseURL) {
                let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                return (true, max(1, elapsed), "agy CLI hazır (\(URL(fileURLWithPath: bin).lastPathComponent))")
            }
            return (false, 0, "agy CLI bulunamadı (~/.local/bin/agy)")
        }
        if !provider.isConfigured && provider.authStyle != .none {
            if provider.normalizedBaseURL.lowercased().contains("{account_id}") {
                return (false, 0, "{ACCOUNT_ID} kimliği Base URL içine girilmedi")
            }
            return (false, 0, "API anahtarı girilmedi")
        }
        let start = Date()
        do {
            var req = try Self.resolvePingURLRequest(for: provider) { prov, path in
                try self.buildRequest(provider: prov, path: path)
            }
            req.timeoutInterval = 4.5
            let (_, resp) = try await session.data(for: req)
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            if let http = resp as? HTTPURLResponse {
                if (200...399).contains(http.statusCode) {
                    return (true, elapsed, "Aktif (\(http.statusCode)) · \(elapsed) ms")
                } else if http.statusCode == 403 && provider.kind == .evren {
                    return (true, elapsed, "Şart Onayı Bekliyor (403) · \(elapsed) ms")
                } else if http.statusCode == 401 || http.statusCode == 403 {
                    return (false, elapsed, "Yetki Gerekli / needsAuth (\(http.statusCode)) · \(elapsed) ms")
                } else if http.statusCode == 429 {
                    return (false, elapsed, "Hız Sınırı (429) · \(elapsed) ms")
                } else {
                    return (false, elapsed, "HTTP \(http.statusCode) · \(elapsed) ms")
                }
            }
            return (true, elapsed, "\(elapsed) ms")
        } catch {
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            let desc = (error as NSError).localizedDescription
            return (false, elapsed, desc.prefix(40).description)
        }
    }

    private func buildRequest(provider: APIProviderConfig, path: String, method: String = "GET", body: Data? = nil) throws -> URLRequest {
        let base = provider.normalizedBaseURL
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard !base.isEmpty,
              let url = URL(string: base + cleanPath),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty else {
            throw LLMClientError.invalidURL(base + cleanPath)
        }
        let key = provider.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider.authStyle != .none && key.isEmpty {
            throw LLMClientError.missingAPIKey(provider.name)
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("CrimsOffice-macOS/4.0", forHTTPHeaderField: "User-Agent")

        let resolvedKind = Self.resolvedEndpointKind(for: provider)
        switch resolvedKind {
        case .claude:
            if !key.isEmpty { req.setValue(key, forHTTPHeaderField: "x-api-key") }
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            req.setValue("prompt-caching-2024-07-31", forHTTPHeaderField: "anthropic-beta")
        case .gemini:
            // API key must travel exclusively in header, never as URL query parameter.
            if !key.isEmpty { req.setValue(key, forHTTPHeaderField: "x-goog-api-key") }
        default:
            if (provider.kind == .gemini || base.lowercased().contains("generativelanguage.googleapis.com"))
                && base.lowercased().contains("/openai") && !key.isEmpty {
                req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            } else {
                switch provider.authStyle {
                case .bearer:
                    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                case .xApiKey:
                    req.setValue(key, forHTTPHeaderField: "x-api-key")
                case .bearerAndXApiKey:
                    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    req.setValue(key, forHTTPHeaderField: "x-api-key")
                case .none:
                    if !key.isEmpty {
                        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    }
                }
            }
        }
        if resolvedKind == .openRouter {
            req.setValue("https://crimsoffice.local", forHTTPHeaderField: "HTTP-Referer")
            req.setValue("Crims Office macOS", forHTTPHeaderField: "X-Title")
        }
        req.httpBody = body
        return req
    }

    static func isAnthropicAPI(_ provider: APIProviderConfig) -> Bool {
        provider.kind == .claude || provider.normalizedBaseURL.lowercased().contains("api.anthropic.com")
    }

    func fetchModels(provider: APIProviderConfig) async throws -> [String] {
        if provider.kind == .antigravityCLI {
            return try await fetchAntigravityCLIModels(provider: provider)
        }
        let resolvedKind = Self.resolvedEndpointKind(for: provider)
        let req = try buildRequest(provider: provider, path: "/models")
        let (data, resp) = try await session.data(for: req)
        try validate(resp, data: data, provider: provider)

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var freeList: [String] = []
            var standardList: [String] = []

            if resolvedKind == .gemini, let gModels = json["models"] as? [[String: Any]] {
                for item in gModels {
                    guard let rawName = item["name"] as? String, !rawName.isEmpty else { continue }
                    let methods = item["supportedGenerationMethods"] as? [String] ?? []
                    if !methods.isEmpty && !methods.contains("generateContent") { continue }
                    let cleanId = rawName.hasPrefix("models/") ? String(rawName.dropFirst("models/".count)) : rawName
                    if !cleanId.isEmpty && !standardList.contains(cleanId) {
                        standardList.append(cleanId)
                    }
                }
                let gPriority = ["gemini-2.5-pro", "gemini-2.5-flash", "gemini-2.5-flash-lite"]
                standardList.sort()
                for p in gPriority.reversed() {
                    if let idx = standardList.firstIndex(of: p) {
                        standardList.remove(at: idx)
                        standardList.insert(p, at: 0)
                    }
                }
                if !standardList.isEmpty { return standardList }
            }

            if let arr = json["data"] as? [[String: Any]] {
                var rateEntries: [(modelId: String, promptUSDPerToken: Double, completionUSDPerToken: Double)] = []
                for item in arr {
                    guard let id = item["id"] as? String, !id.isEmpty else { continue }
                    let lower = id.lowercased()
                    guard ModelRouter.isChatCapableModel(id) else { continue }
                    if provider.kind == .evren {
                        let nonChat = ["ocr", "embedding", "reranker", "asr", "guard", "voxcpm", "clef", "laya"]
                        if nonChat.contains(where: { lower.contains($0) }) { continue }
                    }
                    if resolvedKind == .openai {
                        let isChatFamily = lower.hasPrefix("gpt-") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.hasPrefix("chatgpt")
                        let isNonChat = ["whisper", "tts", "dall-e", "embedding", "moderation", "realtime", "transcribe", "audio", "image"].contains { lower.contains($0) }
                        if !isChatFamily || isNonChat { continue }
                    }
                    let pricingDict = item["pricing"] as? [String: Any]
                    let numericValue: (Any?) -> Double? = { raw in
                        if let s = raw as? String { return Double(s) }
                        if let n = raw as? NSNumber { return n.doubleValue }
                        return nil
                    }
                    let nestedInputPrice = (pricingDict?["input"] as? [String: Any]).flatMap { numericValue($0["price_per_million_t"]) }
                    let nestedOutputPrice = (pricingDict?["output"] as? [String: Any]).flatMap { numericValue($0["price_per_million_t"]) }
                    let pRate = numericValue(pricingDict?["prompt"])
                        ?? numericValue(pricingDict?["promptTextTokens"])
                        ?? nestedInputPrice
                    let cRate = numericValue(pricingDict?["completion"])
                        ?? numericValue(pricingDict?["completionTextTokens"])
                        ?? nestedOutputPrice
                        ?? pRate.map { $0 * 3.0 }
                    if let pRate, let cRate {
                        let scaleToPerToken = (nestedInputPrice != nil) ? (1.0 / 1_000_000.0) : 1.0
                        rateEntries.append((id, pRate * scaleToPerToken, cRate * scaleToPerToken))
                    }
                    let isZeroPrice = (pRate == 0.0 && (cRate ?? 0.0) == 0.0)
                    let isFree = (item["isFree"] as? Bool) == true
                        || provider.kind == .pollinations
                        || provider.kind == .ovhcloud
                    if isFree || isZeroPrice || id.contains(":free") || lower.hasSuffix("-free") || lower == "big-pickle" || lower.contains("free") {
                        if !freeList.contains(id) { freeList.append(id) }
                    } else {
                        if !standardList.contains(id) { standardList.append(id) }
                    }
                }
                if !rateEntries.isEmpty {
                    BudgetGuardService.shared.registerOpenRouterModelRates(rateEntries)
                }
                freeList.sort()
                standardList.sort()
                var ids = freeList + standardList
                if resolvedKind == .claude {
                    for m in ["claude-sonnet-4-6", "claude-opus-4-6", "claude-haiku-4-5"].reversed() {
                        if let idx = ids.firstIndex(of: m) { ids.remove(at: idx); ids.insert(m, at: 0) }
                    }
                } else if resolvedKind == .openai {
                    for m in ["gpt-5.4", "gpt-5.4-mini", "o4-mini", "gpt-4.1"].reversed() {
                        if let idx = ids.firstIndex(of: m) { ids.remove(at: idx); ids.insert(m, at: 0) }
                    }
                }
                if provider.kind == .evren {
                    let priority = ["deepseek-v4.1-flash", "qwen3.8-flash-next", "gemma-4-31b", "glm-5.3", "qwen3-vl-30b"]
                    for p in priority.reversed() {
                        if let idx = ids.firstIndex(of: p) {
                            ids.remove(at: idx)
                            ids.insert(p, at: 0)
                        }
                    }
                    if let idx = ids.firstIndex(of: "auto") { ids.remove(at: idx); ids.append("auto") }
                }
                if provider.kind == .kilo || provider.kind == .openRouter {
                    let flagship = ["google/gemini-4-hydrogen", "google/gemini-4-neon", "google/gemini-4-carbon"]
                    for m in flagship.reversed() {
                        if let idx = ids.firstIndex(of: m) {
                            ids.remove(at: idx)
                            let insertPos = min(1, ids.count)
                            ids.insert(m, at: insertPos)
                        }
                    }
                }
                if provider.kind == .kilo {
                    for m in ["kilo-auto/free", "kilo/auto"].reversed() {
                        if let idx = ids.firstIndex(of: m) {
                            ids.remove(at: idx)
                            ids.insert(m, at: 0)
                        }
                    }
                }
                if !ids.isEmpty { return ids }
            }
        }
        throw LLMClientError.decodingError("Model listesi boş veya biçimi tanınamadı.")
    }

    func acceptEvrenTerms(provider: APIProviderConfig) async throws -> (version: String, summary: String) {
        let statusReq = try buildRequest(provider: provider, path: "/terms/status")
        let (sData, sResp) = try await session.data(for: statusReq)
        try validate(sResp, data: sData, provider: provider)

        let obj = (try? JSONSerialization.jsonObject(with: sData) as? [String: Any]) ?? [:]
        let version: String
        if let vStr = obj["current_version"] as? String {
            version = vStr
        } else if let vInt = obj["current_version"] as? Int {
            version = "\(vInt)"
        } else if let vStr2 = obj["version"] as? String {
            version = vStr2
        } else if let vInt2 = obj["version"] as? Int {
            version = "\(vInt2)"
        } else {
            version = "1"
        }

        if (obj["accepted"] as? Bool) == true {
            return (version, "EVREN kullanım şartları zaten onaylı (Sürüm: \(version)).")
        }
        guard !version.isEmpty else {
            throw LLMClientError.decodingError("current_version alınamadı.")
        }
        let body = try JSONSerialization.data(withJSONObject: ["version": version])
        let accReq = try buildRequest(provider: provider, path: "/terms/accept", method: "POST", body: body)
        let (aData, aResp) = try await session.data(for: accReq)
        try validate(aResp, data: aData, provider: provider)
        return (version, "EVREN kullanım şartları onaylandı (Sürüm: \(version)).")
    }

    func fetchEvrenQuota(provider: APIProviderConfig) async throws -> String {
        let req = try buildRequest(provider: provider, path: "/quota")
        let (data, resp) = try await session.data(for: req)
        try validate(resp, data: data, provider: provider)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var parts: [String] = []
            if let cr = json["remaining_cr"] {
                parts.append("Kalan Kredi: \(cr)")
            }
            if let dailyRem = json["daily_remaining_tokens"] as? Int {
                let m = Double(dailyRem) / 1_000_000.0
                parts.append("Günlük Token: \(String(format: "%.1f", m))M")
            }
            if let lvl = json["level"] as? String {
                parts.append("Durum: \(lvl.uppercased())")
            }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        return String(data: data, encoding: .utf8) ?? "Kota alındı."
    }

    static func usesEvrenReasoningParams(provider: APIProviderConfig, model: String) -> Bool {
        let lowerModel = model.lowercased()
        let isFastVariant = lowerModel.contains("flash")
            || lowerModel.contains("fast")
            || lowerModel.contains("lite")
            || lowerModel.contains("mini")
            || lowerModel.contains("nano")
            || lowerModel.contains("haiku")
            || lowerModel.contains("gemma")
            || lowerModel.contains("auto")
        let isExplicitReasoning = lowerModel.contains("-r1")
            || lowerModel.contains("deepseek-r")
            || lowerModel.contains("o1")
            || lowerModel.contains("o3")
            || lowerModel.contains("o4")
            || lowerModel.contains("qwq")
            || lowerModel.contains("thinking")
            || lowerModel.contains("xhigh")
            || lowerModel.contains("reasoning")
        if isExplicitReasoning {
            return true
        }
        if isFastVariant {
            return false
        }
        // Only emit explicit CoT `reasoning` payload on dedicated reasoning models; standard EVREN chat/tool models (glm-5.3, deepseek, qwen) reply ~5x faster without hidden reasoning.
        return false
    }

    /// Computes reasoning effort without forcing expensive `high` CoT latency on everyday turns or free gateways.
    private static func recommendedReasoningEffort(provider: APIProviderConfig, model: String, messageCount: Int) -> String {
        let lower = model.lowercased()
        if lower.contains("xhigh") || lower.contains("-r1") || lower.contains("opus") || lower.contains("thinking") {
            return messageCount <= 2 ? "medium" : "high"
        }
        if provider.kind == .evren || lower.contains(":free") {
            return "low"
        }
        return "medium"
    }

    private static func extractTextContent(from value: Any?) -> String {
        if let s = value as? String {
            return s
        }
        if let parts = value as? [[String: Any]] {
            var chunks: [String] = []
            for part in parts {
                if let t = part["text"] as? String, !t.isEmpty {
                    chunks.append(t)
                } else if let c = part["content"] as? String, !c.isEmpty {
                    chunks.append(c)
                }
            }
            return chunks.joined()
        }
        return ""
    }

    /// Public entry with strict HTTP triage matrix + retry before first emitted delta + EVREN 403 terms recovery + Antigravity CLI backend
    func streamChat(
        provider: APIProviderConfig,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        stream: Bool,
        workspacePath: String? = nil,
        allowLocalEdits: Bool = true,
        agyConversationId: String? = nil,
        streamTimeouts: (firstToken: TimeInterval, interChunk: TimeInterval)? = nil,
        knownSecrets: [String] = [],
        enableZDR: Bool = false,
        toolsJSON: [[String: Any]]? = nil,
        onDelta: @escaping @Sendable (LLMStreamDelta) -> Void
    ) async throws -> LLMFinalResponse {
        if provider.kind == .antigravityCLI {
            return try await executeAntigravityCLIChat(
                provider: provider,
                model: model,
                systemPrompt: systemPrompt,
                messages: messages,
                workspacePath: workspacePath,
                allowLocalEdits: allowLocalEdits,
                agyConversationId: agyConversationId,
                onDelta: onDelta
            )
        }
        let redactedSystem = SecretRedactor.redactOutbound(systemPrompt, knownSecrets: knownSecrets).redacted
        let sanitizedMessages = Self.sanitizeMessagesForProvider(messages, targetProvider: provider, targetModel: model, knownSecrets: knownSecrets)
        var transientAttempts = 0
        var rateLimitAttempts = 0
        var evrenRecovered = false
        var useReasoningParams = Self.usesEvrenReasoningParams(provider: provider, model: model)
            || Self.resolvedEndpointKind(for: provider) == .claude
            || Self.resolvedEndpointKind(for: provider) == .openai
            || Self.resolvedEndpointKind(for: provider) == .gemini
        var includeStreamOptions = true
        var useParallelToolCalls = provider.capabilities.supportsParallelToolCalls
        var activeToolsJSON = toolsJSON

        func shouldRetryClientCompatibility(code: Int, message: String) async throws -> Bool {
            if provider.kind == .evren && code == 403 && !evrenRecovered {
                let lowerMsg = message.lowercased()
                if lowerMsg.contains("term") || lowerMsg.contains("şart") || lowerMsg.contains("accept") {
                    evrenRecovered = true
                    _ = try await acceptEvrenTerms(provider: provider)
                    return true
                }
            }
            if (code == 400 || code == 422) && useReasoningParams {
                useReasoningParams = false
                return true
            }
            if (code == 400 || code == 422) && useParallelToolCalls && activeToolsJSON != nil {
                useParallelToolCalls = false
                return true
            }
            if (code == 400 || code == 422) && includeStreamOptions {
                includeStreamOptions = false
                return true
            }
            if (code == 400 || code == 422) && activeToolsJSON != nil {
                activeToolsJSON = nil
                return true
            }
            return false
        }

        final class DeltaTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var _emitted = false
            var emitted: Bool {
                get { lock.lock(); defer { lock.unlock() }; return _emitted }
                set { lock.lock(); _emitted = newValue; lock.unlock() }
            }
        }

        while true {
            try Task.checkCancellation()
            let deltaTracker = DeltaTracker()
            do {
                return try await dispatchProviderStreamOnce(
                    provider: provider,
                    model: model,
                    systemPrompt: redactedSystem,
                    messages: sanitizedMessages,
                    temperature: temperature,
                    stream: stream,
                    includeReasoningParams: useReasoningParams,
                    includeStreamOptions: includeStreamOptions,
                    includeParallelToolCalls: useParallelToolCalls,
                    enableZDR: enableZDR,
                    toolsJSON: activeToolsJSON,
                    streamTimeouts: streamTimeouts,
                    onDelta: { delta in
                        if !delta.contentChunk.isEmpty || !delta.reasoningChunk.isEmpty {
                            deltaTracker.emitted = true
                        }
                        onDelta(delta)
                    }
                )
            } catch let failure as ClassifiedHTTPFailure {
                if deltaTracker.emitted {
                    throw failure.error
                }
                switch failure.category {
                case .auth:
                    throw failure.error
                case .rateLimit(let retryAfter):
                    if rateLimitAttempts < 2 {
                        rateLimitAttempts += 1
                        let baseWait = retryAfter ?? (0.8 * pow(2.0, Double(rateLimitAttempts - 1)))
                        let jitter = Double.random(in: 0.05...0.3)
                        let delay = min(max(baseWait + jitter, 0.2), 4.0)
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        try Task.checkCancellation()
                        continue
                    }
                    throw failure.error
                case .transient:
                    if transientAttempts < 2 {
                        transientAttempts += 1
                        let delay = 0.8 + Double.random(in: 0.0...0.3)
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        try Task.checkCancellation()
                        continue
                    }
                    throw failure.error
                case .contextOverflow:
                    throw failure.error
                case .clientFatal:
                    if case .httpError(let code, let msg) = failure.error,
                       try await shouldRetryClientCompatibility(code: code, message: msg) {
                        continue
                    }
                    throw failure.error
                }
            } catch let err as LLMClientError {
                if deltaTracker.emitted {
                    throw err
                }
                if case .httpError(let code, let msg) = err {
                    let cat = Self.classifyHTTPFailure(code: code, message: msg, providerKind: provider.kind)
                    if cat == .auth {
                        throw err
                    }
                    // Stream watchdog timeouts ("akışı durdu") mean the socket already stalled past timeout;
                    // abort immediately so failover can switch models rather than re-stalling 2 more times.
                    if code == 504 && (msg.contains("akışı durdu") || streamTimeouts != nil) {
                        throw err
                    }
                    if try await shouldRetryClientCompatibility(code: code, message: msg) {
                        continue
                    }
                    if cat == .transient && transientAttempts < 2 {
                        transientAttempts += 1
                        try await Task.sleep(nanoseconds: 800_000_000)
                        try Task.checkCancellation()
                        continue
                    }
                }
                throw err
            } catch {
                if Task.isCancelled { throw error }
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && (ns.code == NSURLErrorCancelled || ns.code == NSURLErrorTimedOut) {
                    throw error
                }
                if deltaTracker.emitted {
                    throw error
                }
                if transientAttempts < 2 {
                    transientAttempts += 1
                    try await Task.sleep(nanoseconds: 800_000_000)
                    try Task.checkCancellation()
                    continue
                }
                throw error
            }
        }
    }

    private func dispatchProviderStreamOnce(
        provider: APIProviderConfig,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        stream: Bool,
        includeReasoningParams: Bool,
        includeStreamOptions: Bool,
        includeParallelToolCalls: Bool,
        enableZDR: Bool,
        toolsJSON: [[String: Any]]?,
        streamTimeouts: (firstToken: TimeInterval, interChunk: TimeInterval)?,
        onDelta: @escaping @Sendable (LLMStreamDelta) -> Void
    ) async throws -> LLMFinalResponse {
        switch Self.resolvedEndpointKind(for: provider) {
        case .claude:
            return try await executeAnthropicChatOnce(
                provider: provider,
                model: model,
                systemPrompt: systemPrompt,
                messages: messages,
                temperature: temperature,
                stream: stream,
                includeReasoningParams: includeReasoningParams,
                toolsJSON: toolsJSON,
                streamTimeouts: streamTimeouts,
                onDelta: onDelta
            )
        case .openai:
            return try await executeOpenAIResponsesOnce(
                provider: provider,
                model: model,
                systemPrompt: systemPrompt,
                messages: messages,
                temperature: temperature,
                stream: stream,
                includeReasoningParams: includeReasoningParams,
                toolsJSON: toolsJSON,
                streamTimeouts: streamTimeouts,
                onDelta: onDelta
            )
        case .gemini:
            return try await executeGeminiChatOnce(
                provider: provider,
                model: model,
                systemPrompt: systemPrompt,
                messages: messages,
                temperature: temperature,
                stream: stream,
                includeReasoningParams: includeReasoningParams,
                toolsJSON: toolsJSON,
                streamTimeouts: streamTimeouts,
                onDelta: onDelta
            )
        default:
            return try await executeStreamChatOnce(
                provider: provider,
                model: model,
                systemPrompt: systemPrompt,
                messages: messages,
                temperature: temperature,
                stream: stream,
                includeReasoningParams: includeReasoningParams,
                includeStreamOptions: includeStreamOptions,
                includeParallelToolCalls: includeParallelToolCalls,
                enableZDR: enableZDR,
                toolsJSON: toolsJSON,
                streamTimeouts: streamTimeouts,
                onDelta: onDelta
            )
        }
    }

    private final class StreamProgressTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var lastActivityAt = Date()
        private var hasReceivedPayload = false
        private var initialHeaderRecorded = false

        func recordActivity(isContentDelta: Bool) {
            lock.lock()
            if isContentDelta {
                lastActivityAt = Date()
                hasReceivedPayload = true
            } else if !initialHeaderRecorded {
                // Record HTTP header arrival once; subsequent empty keepalive frames must NOT reset first-token timeout
                initialHeaderRecorded = true
                lastActivityAt = Date()
            } else if hasReceivedPayload {
                // Only extend inter-chunk idle window for real metadata/usage frames once content already started
                lastActivityAt = Date()
            }
            lock.unlock()
        }

        func status(now: Date = Date()) -> (idleSeconds: TimeInterval, hasPayload: Bool) {
            lock.lock()
            let idle = now.timeIntervalSince(lastActivityAt)
            let has = hasReceivedPayload
            lock.unlock()
            return (idle, has)
        }
    }

    private struct AccumulatedToolCall {
        var name: String = ""
        var arguments: String = ""
    }

    private static func serializeOpenAIToolCalls(_ map: [Int: AccumulatedToolCall]) -> String {
        guard !map.isEmpty else { return "" }
        let sortedKeys = map.keys.sorted()
        let tags: [String] = sortedKeys.compactMap { idx in
            guard let item = map[idx], !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return PowerShellTools.serializeToolTag(name: item.name, argumentsDict: nil, rawArguments: item.arguments)
        }
        return tags.joined(separator: "\n")
    }

    static func extractNativeToolCallTags(fromMessageDict msg: [String: Any]) -> String {
        guard let rawCalls = msg["tool_calls"] as? [[String: Any]], !rawCalls.isEmpty else { return "" }
        var map: [Int: AccumulatedToolCall] = [:]
        for (idx, tc) in rawCalls.enumerated() {
            let fn = (tc["function"] as? [String: Any]) ?? tc
            let name = (fn["name"] as? String) ?? ""
            let argsStr: String
            if let s = fn["arguments"] as? String {
                argsStr = s
            } else if let obj = fn["arguments"] as? [String: Any],
                      let data = try? JSONSerialization.data(withJSONObject: obj),
                      let s = String(data: data, encoding: .utf8) {
                argsStr = s
            } else {
                argsStr = ""
            }
            map[idx] = AccumulatedToolCall(name: name, arguments: argsStr)
        }
        return serializeOpenAIToolCalls(map)
    }

    static func stripCacheBoundaryMarkers(_ systemPrompt: String) -> String {
        systemPrompt
            .replacingOccurrences(of: "\n<!-- CACHE_BOUNDARY -->\n", with: "\n\n")
            .replacingOccurrences(of: "\n<!-- CACHE_BOUNDARY_DYNAMIC -->\n", with: "\n\n")
            .replacingOccurrences(of: "<!-- CACHE_BOUNDARY -->", with: "")
            .replacingOccurrences(of: "<!-- CACHE_BOUNDARY_DYNAMIC -->", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Separates cache-stable Blocks 1+2 (`stableSystem`) from per-turn dynamic Block 3 (`dynamicTail`) so OpenAI/Gemini/OpenRouter prefixes stay byte-identical across turns.
    static func splitSystemAndDynamicTail(_ systemPrompt: String) -> (stableSystem: String, dynamicTail: String) {
        let dynSplit = systemPrompt.components(separatedBy: "\n<!-- CACHE_BOUNDARY_DYNAMIC -->\n")
        if dynSplit.count > 1 {
            let stable = dynSplit[0]
                .replacingOccurrences(of: "\n<!-- CACHE_BOUNDARY -->\n", with: "\n\n")
                .replacingOccurrences(of: "<!-- CACHE_BOUNDARY -->", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = dynSplit.dropFirst().joined(separator: "\n\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (stable, tail)
        }
        return (stripCacheBoundaryMarkers(systemPrompt), "")
    }

    /// Attaches dynamic Blok 3 context onto the final user turn (or appends a final user turn) without invalidating KV-cached prefixes.
    private static func attachDynamicTailToTailText(
        _ dynamicTail: String,
        into messages: inout [[String: Any]],
        roleKey: String = "role",
        targetRole: String = "user",
        textPartType: String = "input_text"
    ) {
        let cleanTail = dynamicTail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTail.isEmpty else { return }
        let block = "\n\n<turn_context>\n\(cleanTail)\n</turn_context>"
        if let idx = messages.lastIndex(where: { ($0[roleKey] as? String) == targetRole }) {
            if let str = messages[idx]["content"] as? String {
                messages[idx]["content"] = str + block
            } else if var parts = messages[idx]["content"] as? [[String: Any]] {
                parts.append(["type": textPartType, "text": "<turn_context>\n\(cleanTail)\n</turn_context>"])
                messages[idx]["content"] = parts
            } else if var parts = messages[idx]["parts"] as? [[String: Any]] {
                parts.append(["text": "<turn_context>\n\(cleanTail)\n</turn_context>"])
                messages[idx]["parts"] = parts
            }
        } else {
            messages.append([roleKey: targetRole, "content": "<turn_context>\n\(cleanTail)\n</turn_context>"])
        }
    }

    static func buildAnthropicSystemBlocks(_ systemPrompt: String) -> Any {
        let dynSplit = systemPrompt.components(separatedBy: "\n<!-- CACHE_BOUNDARY_DYNAMIC -->\n")
        let stablePart = dynSplit[0]
        let dynamicTail = dynSplit.count > 1 ? dynSplit.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) : ""

        let stableParts = stablePart.components(separatedBy: "\n<!-- CACHE_BOUNDARY -->\n")
        var blocks: [[String: Any]] = []
        if stableParts.count > 1 {
            let block1 = stableParts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let block2 = stableParts.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !block1.isEmpty {
                blocks.append(["type": "text", "text": block1, "cache_control": ["type": "ephemeral"]])
            }
            if !block2.isEmpty {
                blocks.append(["type": "text", "text": block2, "cache_control": ["type": "ephemeral"]])
            }
            if !dynamicTail.isEmpty {
                // Volatile tail (RAG, skills, dirty git count) intentionally has NO cache_control to prevent cache-busting prefixes.
                blocks.append(["type": "text", "text": dynamicTail])
            }
            return blocks.isEmpty ? stripCacheBoundaryMarkers(systemPrompt) : blocks
        }
        let cleaned = stripCacheBoundaryMarkers(systemPrompt)
        if cleaned.count > 1024 {
            return [[
                "type": "text",
                "text": cleaned,
                "cache_control": ["type": "ephemeral"]
            ]]
        }
        return cleaned
    }

    private func executeAnthropicChatOnce(
        provider: APIProviderConfig,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        stream: Bool,
        includeReasoningParams: Bool = true,
        toolsJSON: [[String: Any]]? = nil,
        streamTimeouts: (firstToken: TimeInterval, interChunk: TimeInterval)? = nil,
        onDelta: @escaping @Sendable (LLMStreamDelta) -> Void
    ) async throws -> LLMFinalResponse {
        let started = Date()
        var anthropicMsgs: [[String: Any]] = []
        for m in messages where !m.content.isEmpty || !m.attachments.isEmpty || (m.opaqueReasoning?.providerKind == .claude) {
            let role = (m.role == "assistant") ? "assistant" : "user"
            var blocks: [[String: Any]] = []
            if role == "assistant",
               let opaque = m.opaqueReasoning,
               opaque.providerKind == .claude,
               let sig = opaque.anthropicSignature,
               !sig.isEmpty,
               let thinkingText = m.reasoning, !thinkingText.isEmpty {
                blocks.append([
                    "type": "thinking",
                    "thinking": thinkingText,
                    "signature": sig
                ])
            }
            let imageAtts = m.attachments.filter { $0.mimeType.hasPrefix("image/") && ($0.base64Preview?.isEmpty == false) }
            for att in imageAtts {
                if let b64 = att.base64Preview {
                    blocks.append([
                        "type": "image",
                        "source": ["type": "base64", "media_type": att.mimeType, "data": b64]
                    ])
                }
            }
            if provider.capabilities.supportsNativePDF {
                for att in m.attachments {
                    if let pdfB64 = Self.loadPDFBase64IfWithinLimit(from: att) {
                        blocks.append([
                            "type": "document",
                            "source": ["type": "base64", "media_type": "application/pdf", "data": pdfB64]
                        ])
                    }
                }
            }
            if !m.content.isEmpty {
                blocks.append(["type": "text", "text": m.content])
            }
            if blocks.isEmpty { continue }

            if let last = anthropicMsgs.last, (last["role"] as? String) == role {
                var prevBlocks: [[String: Any]] = (last["content"] as? [[String: Any]]) ?? {
                    let s = (last["content"] as? String) ?? ""
                    return s.isEmpty ? [] : [["type": "text", "text": s]]
                }()
                prevBlocks.append(contentsOf: blocks)
                anthropicMsgs[anthropicMsgs.count - 1]["content"] = prevBlocks
            } else if blocks.count == 1, let txt = blocks[0]["text"] as? String, blocks[0]["type"] as? String == "text" {
                anthropicMsgs.append(["role": role, "content": txt])
            } else {
                anthropicMsgs.append(["role": role, "content": blocks])
            }
        }
        if let firstRole = anthropicMsgs.first?["role"] as? String, firstRole == "assistant" {
            anthropicMsgs.insert(["role": "user", "content": "[Önceki konuşma bağlamı]"], at: 0)
        }
        if anthropicMsgs.isEmpty {
            anthropicMsgs.append(["role": "user", "content": "."])
        }

        let lowerModel = model.lowercased()
        let enableThinking = includeReasoningParams
            && (lowerModel.contains("opus") || lowerModel.contains("sonnet-4") || lowerModel.contains("thinking"))
        var payload: [String: Any] = [
            "model": model,
            "max_tokens": enableThinking ? 16384 : 8192,
            "temperature": enableThinking ? 1.0 : temperature,
            "messages": anthropicMsgs,
            "stream": stream
        ]
        if enableThinking {
            payload["thinking"] = ["type": "enabled", "budget_tokens": 4096]
        }
        if !systemPrompt.isEmpty {
            payload["system"] = Self.buildAnthropicSystemBlocks(systemPrompt)
        }
        if let tools = toolsJSON, !tools.isEmpty {
            // Convert OpenAI function-style wrapper into Anthropic flat tool schema if needed, tagging last tool cache_control
            var converted: [[String: Any]] = tools.map { t in
                if (t["type"] as? String) == "function", let fn = t["function"] as? [String: Any] {
                    return [
                        "name": fn["name"] ?? "tool",
                        "description": fn["description"] ?? "",
                        "input_schema": fn["parameters"] ?? ["type": "object", "properties": [:]]
                    ]
                }
                return t
            }
            if !converted.isEmpty {
                converted[converted.count - 1]["cache_control"] = ["type": "ephemeral"]
            }
            payload["tools"] = converted
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let firstTokenTimeout: TimeInterval = streamTimeouts?.firstToken ?? 35.0
        let interChunkTimeout: TimeInterval = streamTimeouts?.interChunk ?? 30.0
        var req = try buildRequest(provider: provider, path: "/messages", method: "POST", body: body)
        req.timeoutInterval = max(55.0, firstTokenTimeout + 15.0)

        if !stream {
            let (data, resp) = try await session.data(for: req)
            try validate(resp, data: data, provider: provider)
            return try parseAnthropicJSONResponse(data, fallbackModel: model, started: started, onDelta: onDelta).attachingRateLimits(from: resp)
        }

        let tracker = StreamProgressTracker()

        return try await withThrowingTaskGroup(of: LLMFinalResponse.self) { group in
            group.addTask { [self] in
                let (bytes, resp) = try await session.bytes(for: req)
                tracker.recordActivity(isContentDelta: false)
                guard let http = resp as? HTTPURLResponse else { throw LLMClientError.emptyResponse }
                if !(200...299).contains(http.statusCode) {
                    var errBytes = Data()
                    errBytes.reserveCapacity(4096)
                    for try await b in bytes {
                        errBytes.append(b)
                        if errBytes.count >= 16_384 { break }
                    }
                    throw makeClassifiedHTTPError(http.statusCode, raw: String(decoding: errBytes, as: UTF8.self), headers: http.allHeaderFields, provider: provider)
                }

                var fullContent = ""
                var fullReasoning = ""
                var capturedSignature = ""
                var resolvedModel = model
                var usageTotals = (input: 0, output: 0, cached: 0, cacheCreation: 0)
                var toolAccum: [Int: AccumulatedToolCall] = [:]
                var sawMessageStop = false

                for try await raw in bytes.lines {
                    try Task.checkCancellation()
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("data:") else { continue }
                    tracker.recordActivity(isContentDelta: false)
                    let payloadStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    if payloadStr.isEmpty || payloadStr == "[DONE]" { continue }
                    guard let d = payloadStr.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let evType = obj["type"] as? String else { continue }

                    switch evType {
                    case "message_start":
                        if let msgObj = obj["message"] as? [String: Any] {
                            if let m = msgObj["model"] as? String, !m.isEmpty { resolvedModel = m }
                            if let u = msgObj["usage"] as? [String: Any] {
                                usageTotals.input = max(usageTotals.input, (u["input_tokens"] as? NSNumber)?.intValue ?? 0)
                                usageTotals.cached = max(usageTotals.cached, (u["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0)
                                usageTotals.cacheCreation = max(usageTotals.cacheCreation, (u["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0)
                            }
                        }
                    case "content_block_start":
                        if let idx = obj["index"] as? Int,
                           let cb = obj["content_block"] as? [String: Any],
                           (cb["type"] as? String) == "tool_use",
                           let name = cb["name"] as? String {
                            tracker.recordActivity(isContentDelta: true)
                            toolAccum[idx] = AccumulatedToolCall(name: name, arguments: "")
                        }
                    case "content_block_delta":
                        if let delta = obj["delta"] as? [String: Any],
                           let dt = delta["type"] as? String {
                            if dt == "text_delta", let txt = delta["text"] as? String, !txt.isEmpty {
                                tracker.recordActivity(isContentDelta: true)
                                fullContent += txt
                                onDelta(LLMStreamDelta(contentChunk: txt, reasoningChunk: "", resolvedModel: resolvedModel))
                            } else if dt == "thinking_delta", let th = delta["thinking"] as? String, !th.isEmpty {
                                tracker.recordActivity(isContentDelta: true)
                                fullReasoning += th
                                onDelta(LLMStreamDelta(contentChunk: "", reasoningChunk: th, resolvedModel: resolvedModel))
                            } else if dt == "signature_delta", let sig = delta["signature"] as? String, !sig.isEmpty {
                                capturedSignature += sig
                            } else if dt == "input_json_delta",
                                      let idx = obj["index"] as? Int,
                                      let pj = delta["partial_json"] as? String {
                                tracker.recordActivity(isContentDelta: true)
                                toolAccum[idx, default: AccumulatedToolCall()].arguments += pj
                            }
                        }
                    case "message_delta":
                        if let u = obj["usage"] as? [String: Any] {
                            usageTotals.input = max(usageTotals.input, (u["input_tokens"] as? NSNumber)?.intValue ?? 0)
                            usageTotals.output = max(usageTotals.output, (u["output_tokens"] as? NSNumber)?.intValue ?? 0)
                            usageTotals.cached = max(usageTotals.cached, (u["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0)
                            usageTotals.cacheCreation = max(usageTotals.cacheCreation, (u["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0)
                        }
                    case "message_stop":
                        sawMessageStop = true
                    case "error":
                        let errObj = obj["error"] as? [String: Any]
                        let errMsg = errObj?["message"] as? String ?? "Anthropic akış hatası"
                        throw makeClassifiedHTTPError(502, raw: errMsg, headers: nil, provider: provider)
                    default:
                        break
                    }
                    if sawMessageStop { break }
                }

                let (strippedProse, extractedThink) = splitInlineThinkTags(fullContent)
                let toolTags = Self.serializeOpenAIToolCalls(toolAccum)
                let cleanContent = [strippedProse, toolTags].filter { !$0.isEmpty }.joined(separator: "\n")
                let mergedReasoning = [fullReasoning, extractedThink].filter { !$0.isEmpty }.joined(separator: "\n")
                if cleanContent.isEmpty {
                    if !mergedReasoning.isEmpty {
                        throw LLMClientError.httpError(502, "Model yalnızca düşünce (reasoning) döndürdü, yanıt veya araç üretmedi; sıradaki modele geçiliyor.")
                    }
                    if !sawMessageStop {
                        throw LLMClientError.httpError(502, "Anthropic akışı `message_stop` olmadan kesildi.")
                    }
                    throw LLMClientError.emptyResponse
                }
                let opaque: OpaqueReasoningState? = capturedSignature.isEmpty ? nil : OpaqueReasoningState(
                    providerKind: .claude,
                    anthropicSignature: capturedSignature
                )
                return LLMFinalResponse(
                    content: cleanContent,
                    reasoning: mergedReasoning,
                    resolvedModel: resolvedModel,
                    latencyMs: Int(Date().timeIntervalSince(started) * 1000),
                    inputTokens: usageTotals.input,
                    outputTokens: usageTotals.output,
                    cachedTokens: usageTotals.cached,
                    cacheCreationTokens: usageTotals.cacheCreation,
                    opaqueReasoning: opaque
                ).attachingRateLimits(from: http)
            }

            group.addTask {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let st = tracker.status()
                    let limit = st.hasPayload ? interChunkTimeout : firstTokenTimeout
                    if st.idleSeconds >= limit {
                        throw LLMClientError.httpError(504, "Claude akışı durdu (\(Int(limit)) sn); sıradaki modele geçiliyor.")
                    }
                }
                throw CancellationError()
            }

            guard let first = try await group.next() else { throw LLMClientError.emptyResponse }
            group.cancelAll()
            return first
        }
    }

    private func parseAnthropicJSONResponse(_ data: Data, fallbackModel: String, started: Date, onDelta: @escaping @Sendable (LLMStreamDelta) -> Void) throws -> LLMFinalResponse {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMClientError.decodingError("Anthropic JSON çözümlenemedi.")
        }
        if (obj["type"] as? String) == "error" || obj["error"] != nil {
            let errDict = obj["error"] as? [String: Any]
            let msg = (errDict?["message"] as? String) ?? (obj["error"] as? String) ?? "Anthropic HTTP 200 hata yanıtı"
            throw LLMClientError.httpError(502, msg)
        }
        let blocks = obj["content"] as? [[String: Any]] ?? []
        var textBlocks: [String] = []
        var toolTags: [String] = []
        var thinks: [String] = []
        var signature = ""
        for b in blocks {
            let t = b["type"] as? String ?? ""
            if t == "text", let txt = b["text"] as? String, !txt.isEmpty {
                textBlocks.append(txt)
            } else if t == "thinking", let th = b["thinking"] as? String, !th.isEmpty {
                thinks.append(th)
                if let s = b["signature"] as? String, !s.isEmpty { signature = s }
            } else if t == "tool_use", let name = b["name"] as? String {
                let inputDict = b["input"] as? [String: Any]
                toolTags.append(PowerShellTools.serializeToolTag(name: name, argumentsDict: inputDict))
            }
        }
        let (strippedText, extractedThink) = splitInlineThinkTags(textBlocks.joined(separator: "\n"))
        if !extractedThink.isEmpty { thinks.append(extractedThink) }
        let content = ([strippedText] + toolTags).filter { !$0.isEmpty }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let reasoning = thinks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if content.isEmpty {
            if !reasoning.isEmpty {
                throw LLMClientError.httpError(502, "Model yalnızca düşünce (reasoning) döndürdü, yanıt veya araç üretmedi; sıradaki modele geçiliyor.")
            }
            throw LLMClientError.emptyResponse
        }
        let resolved = (obj["model"] as? String) ?? fallbackModel
        let u = obj["usage"] as? [String: Any]
        onDelta(LLMStreamDelta(contentChunk: content, reasoningChunk: reasoning, resolvedModel: resolved))
        return LLMFinalResponse(
            content: content,
            reasoning: reasoning,
            resolvedModel: resolved,
            latencyMs: Int(Date().timeIntervalSince(started) * 1000),
            inputTokens: (u?["input_tokens"] as? NSNumber)?.intValue ?? 0,
            outputTokens: (u?["output_tokens"] as? NSNumber)?.intValue ?? 0,
            cachedTokens: (u?["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0,
            cacheCreationTokens: (u?["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0,
            opaqueReasoning: signature.isEmpty ? nil : OpaqueReasoningState(providerKind: .claude, anthropicSignature: signature)
        )
    }

    // MARK: - OpenAI Responses API (/v1/responses, store:false ZDR, encrypted reasoning)

    static func buildOpenAIResponsesPayload(
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        stream: Bool,
        includeReasoningParams: Bool,
        toolsJSON: [[String: Any]]?
    ) -> [String: Any] {
        var inputItems: [[String: Any]] = []
        for m in messages where !m.content.isEmpty || !m.attachments.isEmpty || (m.opaqueReasoning?.providerKind == .openai) {
            if m.role == "assistant",
               let enc = m.opaqueReasoning?.openAIEncryptedItem,
               m.opaqueReasoning?.providerKind == .openai,
               !enc.isEmpty {
                inputItems.append(["type": "reasoning", "encrypted_content": enc, "summary": []])
            }
            let mappedRole = (m.role == "system") ? "developer" : (m.role == "assistant" ? "assistant" : "user")
            let imageAtts = m.attachments.filter { $0.mimeType.hasPrefix("image/") && ($0.base64Preview?.isEmpty == false) }
            if imageAtts.isEmpty {
                let textType = mappedRole == "assistant" ? "output_text" : "input_text"
                inputItems.append([
                    "role": mappedRole,
                    "content": [["type": textType, "text": m.content]]
                ])
            } else {
                var parts: [[String: Any]] = []
                if !m.content.isEmpty {
                    parts.append(["type": mappedRole == "assistant" ? "output_text" : "input_text", "text": m.content])
                }
                for att in imageAtts {
                    if let b64 = att.base64Preview {
                        parts.append(["type": "input_image", "image_url": "data:\(att.mimeType);base64,\(b64)"])
                    }
                }
                inputItems.append(["role": mappedRole, "content": parts])
            }
        }
        let (stableSystem, dynamicTail) = splitSystemAndDynamicTail(systemPrompt)
        attachDynamicTailToTailText(dynamicTail, into: &inputItems, textPartType: "input_text")
        if inputItems.isEmpty {
            inputItems.append(["role": "user", "content": [["type": "input_text", "text": "."]]])
        }

        let lower = model.lowercased()
        let isOSeries = lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4")
        let supportsReasoning = isOSeries || lower.hasPrefix("gpt-5")
        var payload: [String: Any] = [
            "model": model,
            "input": inputItems,
            "store": false,
            "stream": stream,
            "max_output_tokens": supportsReasoning ? 16384 : 8192
        ]
        if !stableSystem.isEmpty { payload["instructions"] = stableSystem }
        payload["prompt_cache_key"] = "clawoffice:\(model)"
        if !isOSeries { payload["temperature"] = temperature }
        if includeReasoningParams && supportsReasoning {
            payload["reasoning"] = ["effort": "medium"]
            payload["include"] = ["reasoning.encrypted_content"]
        }
        if let toolsJSON, !toolsJSON.isEmpty {
            let flatTools: [[String: Any]] = toolsJSON.map { t in
                if (t["type"] as? String) == "function", let fn = t["function"] as? [String: Any] {
                    return [
                        "type": "function",
                        "name": fn["name"] ?? "tool",
                        "description": fn["description"] ?? "",
                        "parameters": fn["parameters"] ?? ["type": "object", "properties": [:]]
                    ]
                }
                return t
            }
            payload["tools"] = flatTools
            payload["parallel_tool_calls"] = true
            payload["tool_choice"] = "auto"
        }
        return payload
    }

    private func executeOpenAIResponsesOnce(
        provider: APIProviderConfig,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        stream: Bool,
        includeReasoningParams: Bool,
        toolsJSON: [[String: Any]]?,
        streamTimeouts: (firstToken: TimeInterval, interChunk: TimeInterval)?,
        onDelta: @escaping @Sendable (LLMStreamDelta) -> Void
    ) async throws -> LLMFinalResponse {
        let started = Date()
        let payload = Self.buildOpenAIResponsesPayload(
            model: model,
            systemPrompt: systemPrompt,
            messages: messages,
            temperature: temperature,
            stream: stream,
            includeReasoningParams: includeReasoningParams,
            toolsJSON: toolsJSON
        )
        let body = try JSONSerialization.data(withJSONObject: payload)
        let firstTokenTimeout: TimeInterval = streamTimeouts?.firstToken ?? 35.0
        let interChunkTimeout: TimeInterval = streamTimeouts?.interChunk ?? 30.0
        var req = try buildRequest(provider: provider, path: "/responses", method: "POST", body: body)
        req.timeoutInterval = max(55.0, firstTokenTimeout + 15.0)

        if !stream {
            let (data, resp) = try await session.data(for: req)
            try validate(resp, data: data, provider: provider)
            return try parseOpenAIResponsesJSON(data, fallbackModel: model, provider: provider, started: started, onDelta: onDelta).attachingRateLimits(from: resp)
        }

        let tracker = StreamProgressTracker()
        return try await withThrowingTaskGroup(of: LLMFinalResponse.self) { group in
            group.addTask { [self] in
                let (bytes, resp) = try await session.bytes(for: req)
                tracker.recordActivity(isContentDelta: false)
                guard let http = resp as? HTTPURLResponse else { throw LLMClientError.emptyResponse }
                if !(200...299).contains(http.statusCode) {
                    var errBytes = Data()
                    for try await b in bytes {
                        errBytes.append(b)
                        if errBytes.count >= 16_384 { break }
                    }
                    throw makeClassifiedHTTPError(http.statusCode, raw: String(decoding: errBytes, as: UTF8.self), headers: http.allHeaderFields, provider: provider)
                }

                var fullContent = ""
                var fullReasoning = ""
                var encryptedReasoning = ""
                var resolvedModel = model
                var usageTotals = (input: 0, output: 0, cached: 0, reasoning: 0)
                var toolCallsByKey: [String: AccumulatedToolCall] = [:]
                var keyOrder: [String] = []
                var sawCompleted = false

                for try await raw in bytes.lines {
                    try Task.checkCancellation()
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("data:") else { continue }
                    tracker.recordActivity(isContentDelta: false)
                    let payloadStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    if payloadStr.isEmpty || payloadStr == "[DONE]" { continue }
                    guard let d = payloadStr.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                    let evType = (obj["type"] as? String) ?? ""

                    switch evType {
                    case "response.output_text.delta":
                        if let delta = obj["delta"] as? String, !delta.isEmpty {
                            tracker.recordActivity(isContentDelta: true)
                            fullContent += delta
                            onDelta(LLMStreamDelta(contentChunk: delta, reasoningChunk: "", resolvedModel: resolvedModel))
                        }
                    case "response.reasoning_summary_text.delta", "response.reasoning.delta":
                        if let delta = obj["delta"] as? String, !delta.isEmpty {
                            tracker.recordActivity(isContentDelta: true)
                            fullReasoning += delta
                            onDelta(LLMStreamDelta(contentChunk: "", reasoningChunk: delta, resolvedModel: resolvedModel))
                        }
                    case "response.output_item.added":
                        if let item = obj["item"] as? [String: Any], (item["type"] as? String) == "function_call" {
                            let itemKey = (item["id"] as? String) ?? "\(obj["output_index"] as? Int ?? keyOrder.count)"
                            if toolCallsByKey[itemKey] == nil { keyOrder.append(itemKey) }
                            toolCallsByKey[itemKey] = AccumulatedToolCall(name: (item["name"] as? String) ?? "", arguments: "")
                            tracker.recordActivity(isContentDelta: true)
                        }
                    case "response.function_call_arguments.delta":
                        if let delta = obj["delta"] as? String, !delta.isEmpty {
                            let itemKey = (obj["item_id"] as? String) ?? "\(obj["output_index"] as? Int ?? max(0, keyOrder.count - 1))"
                            if toolCallsByKey[itemKey] == nil { keyOrder.append(itemKey) }
                            toolCallsByKey[itemKey, default: AccumulatedToolCall()].arguments += delta
                            tracker.recordActivity(isContentDelta: true)
                        }
                    case "response.output_item.done":
                        if let item = obj["item"] as? [String: Any],
                           (item["type"] as? String) == "reasoning",
                           let enc = item["encrypted_content"] as? String, !enc.isEmpty {
                            encryptedReasoning = enc
                        }
                    case "response.completed":
                        sawCompleted = true
                        if let rObj = obj["response"] as? [String: Any] {
                            if let m = rObj["model"] as? String, !m.isEmpty { resolvedModel = m }
                            if let u = Self.parseUsageDict(rObj["usage"] as? [String: Any]) {
                                usageTotals = u
                            }
                        }
                    case "error", "response.failed":
                        let errMsg = (obj["error"] as? [String: Any])?["message"] as? String
                            ?? ((obj["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                            ?? "OpenAI Responses akış hatası"
                        throw makeClassifiedHTTPError(502, raw: errMsg, headers: nil, provider: provider)
                    default:
                        break
                    }
                }

                var orderedMap: [Int: AccumulatedToolCall] = [:]
                for (i, k) in keyOrder.enumerated() {
                    if let call = toolCallsByKey[k] { orderedMap[i] = call }
                }
                let toolTags = Self.serializeOpenAIToolCalls(orderedMap)
                let (strippedProse, extractedThink) = splitInlineThinkTags(fullContent)
                let cleanContent = [strippedProse, toolTags].filter { !$0.isEmpty }.joined(separator: "\n")
                let mergedReasoning = [fullReasoning, extractedThink].filter { !$0.isEmpty }.joined(separator: "\n")
                if cleanContent.isEmpty {
                    if !mergedReasoning.isEmpty {
                        throw LLMClientError.httpError(502, "Model yalnızca düşünce (reasoning) döndürdü, yanıt veya araç üretmedi; sıradaki modele geçiliyor.")
                    }
                    if !sawCompleted {
                        throw LLMClientError.httpError(502, "OpenAI Responses akışı tamamlanmadan kesildi.")
                    }
                    throw LLMClientError.emptyResponse
                }
                return LLMFinalResponse(
                    content: cleanContent,
                    reasoning: mergedReasoning,
                    resolvedModel: resolvedModel,
                    latencyMs: Int(Date().timeIntervalSince(started) * 1000),
                    inputTokens: usageTotals.input,
                    outputTokens: usageTotals.output,
                    cachedTokens: usageTotals.cached,
                    reasoningTokens: usageTotals.reasoning,
                    opaqueReasoning: encryptedReasoning.isEmpty ? nil : OpaqueReasoningState(providerKind: .openai, openAIEncryptedItem: encryptedReasoning)
                ).attachingRateLimits(from: http)
            }

            group.addTask {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let st = tracker.status()
                    let limit = st.hasPayload ? interChunkTimeout : firstTokenTimeout
                    if st.idleSeconds >= limit {
                        throw LLMClientError.httpError(504, "OpenAI Responses akışı durdu (\(Int(limit)) sn); sıradaki modele geçiliyor.")
                    }
                }
                throw CancellationError()
            }
            guard let first = try await group.next() else { throw LLMClientError.emptyResponse }
            group.cancelAll()
            return first
        }
    }

    private func parseOpenAIResponsesJSON(_ data: Data, fallbackModel: String, provider: APIProviderConfig, started: Date, onDelta: @escaping @Sendable (LLMStreamDelta) -> Void) throws -> LLMFinalResponse {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMClientError.decodingError("OpenAI Responses JSON çözümlenemedi.")
        }
        if let errObj = obj["error"] as? [String: Any], let msg = errObj["message"] as? String {
            throw makeClassifiedHTTPError(502, raw: msg, headers: nil, provider: provider)
        }
        let outputItems = obj["output"] as? [[String: Any]] ?? []
        var texts: [String] = []
        var toolTags: [String] = []
        var reasons: [String] = []
        var encrypted = ""
        for item in outputItems {
            let t = item["type"] as? String ?? ""
            if t == "message", let parts = item["content"] as? [[String: Any]] {
                for p in parts where (p["type"] as? String) == "output_text" {
                    if let txt = p["text"] as? String, !txt.isEmpty { texts.append(txt) }
                }
            } else if t == "reasoning" {
                if let enc = item["encrypted_content"] as? String, !enc.isEmpty { encrypted = enc }
                if let summary = item["summary"] as? [[String: Any]] {
                    for s in summary { if let txt = s["text"] as? String, !txt.isEmpty { reasons.append(txt) } }
                }
            } else if t == "function_call", let name = item["name"] as? String {
                let rawArgs = (item["arguments"] as? String) ?? ""
                toolTags.append(PowerShellTools.serializeToolTag(name: name, argumentsDict: nil, rawArguments: rawArgs))
            }
        }
        if texts.isEmpty, let outText = obj["output_text"] as? String, !outText.isEmpty {
            texts.append(outText)
        }
        let cleanContent = (texts + toolTags).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let mergedReasoning = reasons.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanContent.isEmpty {
            throw LLMClientError.emptyResponse
        }
        let resolved = (obj["model"] as? String) ?? fallbackModel
        let u = Self.parseUsageDict(obj["usage"] as? [String: Any])
        onDelta(LLMStreamDelta(contentChunk: cleanContent, reasoningChunk: mergedReasoning, resolvedModel: resolved))
        return LLMFinalResponse(
            content: cleanContent,
            reasoning: mergedReasoning,
            resolvedModel: resolved,
            latencyMs: Int(Date().timeIntervalSince(started) * 1000),
            inputTokens: u?.input ?? 0,
            outputTokens: u?.output ?? 0,
            cachedTokens: u?.cached ?? 0,
            reasoningTokens: u?.reasoning ?? 0,
            opaqueReasoning: encrypted.isEmpty ? nil : OpaqueReasoningState(providerKind: .openai, openAIEncryptedItem: encrypted)
        )
    }

    // MARK: - Google Gemini Native Adapter (:streamGenerateContent?alt=sse / :generateContent)

    static func buildGeminiPayload(
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        includeReasoningParams: Bool,
        toolsJSON: [[String: Any]]?
    ) -> [String: Any] {
        var contents: [[String: Any]] = []
        for m in messages where !m.content.isEmpty || !m.attachments.isEmpty {
            let role = (m.role == "assistant") ? "model" : "user"
            var parts: [[String: Any]] = []
            for att in m.attachments {
                if att.mimeType.hasPrefix("image/"), let b64 = att.base64Preview, !b64.isEmpty {
                    parts.append(["inlineData": ["mimeType": att.mimeType, "data": b64]])
                } else if let pdfB64 = loadPDFBase64IfWithinLimit(from: att) {
                    parts.append(["inlineData": ["mimeType": "application/pdf", "data": pdfB64]])
                }
            }
            if !m.content.isEmpty {
                var textPart: [String: Any] = ["text": m.content]
                if role == "model",
                   m.opaqueReasoning?.providerKind == .gemini,
                   let sig = m.opaqueReasoning?.geminiThoughtSignature, !sig.isEmpty {
                    textPart["thoughtSignature"] = sig
                }
                parts.append(textPart)
            }
            if !parts.isEmpty {
                contents.append(["role": role, "parts": parts])
            }
        }
        let (stableSystem, dynamicTail) = splitSystemAndDynamicTail(systemPrompt)
        attachDynamicTailToTailText(dynamicTail, into: &contents, targetRole: "user", textPartType: "text")
        if contents.isEmpty {
            contents.append(["role": "user", "parts": [["text": "."]]])
        }

        var genConfig: [String: Any] = [
            "temperature": temperature,
            "maxOutputTokens": 8192
        ]
        let lower = model.lowercased()
        if includeReasoningParams && (lower.contains("2.5") || lower.contains("gemini-3") || lower.contains("thinking")) {
            genConfig["thinkingConfig"] = ["thinkingBudget": 4096, "includeThoughts": true]
        }

        var payload: [String: Any] = [
            "contents": contents,
            "generationConfig": genConfig
        ]
        if !stableSystem.isEmpty {
            payload["systemInstruction"] = ["parts": [["text": stableSystem]]]
        }
        if let toolsJSON, !toolsJSON.isEmpty {
            var fnDecls: [[String: Any]] = []
            var specialTools: [[String: Any]] = []
            for t in toolsJSON {
                if t["googleSearch"] != nil || t["google_search"] != nil {
                    specialTools.append(["googleSearch": [:]])
                } else if t["urlContext"] != nil || t["url_context"] != nil {
                    specialTools.append(["urlContext": [:]])
                } else if (t["type"] as? String) == "function", let fn = t["function"] as? [String: Any] {
                    fnDecls.append([
                        "name": fn["name"] ?? "tool",
                        "description": fn["description"] ?? "",
                        "parameters": fn["parameters"] ?? ["type": "object", "properties": [:]]
                    ])
                }
            }
            var finalTools: [[String: Any]] = specialTools
            if !fnDecls.isEmpty {
                finalTools.append(["functionDeclarations": fnDecls])
            }
            if !finalTools.isEmpty { payload["tools"] = finalTools }
        }
        return payload
    }

    private func executeGeminiChatOnce(
        provider: APIProviderConfig,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        stream: Bool,
        includeReasoningParams: Bool,
        toolsJSON: [[String: Any]]?,
        streamTimeouts: (firstToken: TimeInterval, interChunk: TimeInterval)?,
        onDelta: @escaping @Sendable (LLMStreamDelta) -> Void
    ) async throws -> LLMFinalResponse {
        let started = Date()
        let payload = Self.buildGeminiPayload(
            model: model,
            systemPrompt: systemPrompt,
            messages: messages,
            temperature: temperature,
            includeReasoningParams: includeReasoningParams,
            toolsJSON: toolsJSON
        )
        let body = try JSONSerialization.data(withJSONObject: payload)
        let cleanModel = model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
        let path = stream ? "/models/\(cleanModel):streamGenerateContent?alt=sse" : "/models/\(cleanModel):generateContent"
        let firstTokenTimeout: TimeInterval = streamTimeouts?.firstToken ?? 35.0
        let interChunkTimeout: TimeInterval = streamTimeouts?.interChunk ?? 30.0
        var req = try buildRequest(provider: provider, path: path, method: "POST", body: body)
        req.timeoutInterval = max(55.0, firstTokenTimeout + 15.0)

        if !stream {
            let (data, resp) = try await session.data(for: req)
            try validate(resp, data: data, provider: provider)
            return try parseGeminiJSONResponse(data, fallbackModel: cleanModel, provider: provider, started: started, onDelta: onDelta).attachingRateLimits(from: resp)
        }

        let tracker = StreamProgressTracker()
        return try await withThrowingTaskGroup(of: LLMFinalResponse.self) { group in
            group.addTask { [self] in
                let (bytes, resp) = try await session.bytes(for: req)
                tracker.recordActivity(isContentDelta: false)
                guard let http = resp as? HTTPURLResponse else { throw LLMClientError.emptyResponse }
                if !(200...299).contains(http.statusCode) {
                    var errBytes = Data()
                    for try await b in bytes {
                        errBytes.append(b)
                        if errBytes.count >= 16_384 { break }
                    }
                    throw makeClassifiedHTTPError(http.statusCode, raw: String(decoding: errBytes, as: UTF8.self), headers: http.allHeaderFields, provider: provider)
                }

                var fullContent = ""
                var fullReasoning = ""
                var thoughtSignature = ""
                var toolTags: [String] = []
                var usageTotals = (input: 0, output: 0, cached: 0, reasoning: 0)

                for try await raw in bytes.lines {
                    try Task.checkCancellation()
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("data:") else { continue }
                    tracker.recordActivity(isContentDelta: false)
                    let payloadStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    if payloadStr.isEmpty || payloadStr == "[DONE]" { continue }
                    guard let d = payloadStr.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                    if let errObj = obj["error"] as? [String: Any], let msg = errObj["message"] as? String {
                        let code = (errObj["code"] as? NSNumber)?.intValue ?? 502
                        throw makeClassifiedHTTPError(code, raw: msg, headers: nil, provider: provider)
                    }
                    if let um = obj["usageMetadata"] as? [String: Any] {
                        usageTotals.input = max(usageTotals.input, (um["promptTokenCount"] as? NSNumber)?.intValue ?? 0)
                        usageTotals.output = max(usageTotals.output, (um["candidatesTokenCount"] as? NSNumber)?.intValue ?? 0)
                        usageTotals.cached = max(usageTotals.cached, (um["cachedContentTokenCount"] as? NSNumber)?.intValue ?? 0)
                        usageTotals.reasoning = max(usageTotals.reasoning, (um["thoughtsTokenCount"] as? NSNumber)?.intValue ?? 0)
                    }
                    if let cands = obj["candidates"] as? [[String: Any]], let first = cands.first,
                       let content = first["content"] as? [String: Any],
                       let parts = content["parts"] as? [[String: Any]] {
                        for p in parts {
                            if let sig = p["thoughtSignature"] as? String, !sig.isEmpty {
                                thoughtSignature = sig
                            }
                            let isThought = (p["thought"] as? Bool) == true
                            if let txt = p["text"] as? String, !txt.isEmpty {
                                tracker.recordActivity(isContentDelta: true)
                                if isThought {
                                    fullReasoning += txt
                                    onDelta(LLMStreamDelta(contentChunk: "", reasoningChunk: txt, resolvedModel: cleanModel))
                                } else {
                                    fullContent += txt
                                    onDelta(LLMStreamDelta(contentChunk: txt, reasoningChunk: "", resolvedModel: cleanModel))
                                }
                            } else if let fc = p["functionCall"] as? [String: Any],
                                      let fname = fc["name"] as? String {
                                tracker.recordActivity(isContentDelta: true)
                                toolTags.append(PowerShellTools.serializeToolTag(name: fname, argumentsDict: fc["args"] as? [String: Any]))
                            }
                        }
                    }
                }

                let (strippedProse, extractedThink) = splitInlineThinkTags(fullContent)
                let cleanContent = ([strippedProse] + toolTags).filter { !$0.isEmpty }.joined(separator: "\n")
                let mergedReasoning = [fullReasoning, extractedThink].filter { !$0.isEmpty }.joined(separator: "\n")
                if cleanContent.isEmpty {
                    if !mergedReasoning.isEmpty {
                        throw LLMClientError.httpError(502, "Gemini yalnızca düşünce döndürdü, nihai yanıt üretmedi.")
                    }
                    throw LLMClientError.emptyResponse
                }
                return LLMFinalResponse(
                    content: cleanContent,
                    reasoning: mergedReasoning,
                    resolvedModel: cleanModel,
                    latencyMs: Int(Date().timeIntervalSince(started) * 1000),
                    inputTokens: usageTotals.input,
                    outputTokens: usageTotals.output,
                    cachedTokens: usageTotals.cached,
                    reasoningTokens: usageTotals.reasoning,
                    opaqueReasoning: thoughtSignature.isEmpty ? nil : OpaqueReasoningState(providerKind: .gemini, geminiThoughtSignature: thoughtSignature)
                ).attachingRateLimits(from: http)
            }

            group.addTask {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let st = tracker.status()
                    let limit = st.hasPayload ? interChunkTimeout : firstTokenTimeout
                    if st.idleSeconds >= limit {
                        throw LLMClientError.httpError(504, "Gemini akışı durdu (\(Int(limit)) sn); sıradaki modele geçiliyor.")
                    }
                }
                throw CancellationError()
            }
            guard let first = try await group.next() else { throw LLMClientError.emptyResponse }
            group.cancelAll()
            return first
        }
    }

    private func parseGeminiJSONResponse(_ data: Data, fallbackModel: String, provider: APIProviderConfig, started: Date, onDelta: @escaping @Sendable (LLMStreamDelta) -> Void) throws -> LLMFinalResponse {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMClientError.decodingError("Gemini JSON çözümlenemedi.")
        }
        if let errObj = obj["error"] as? [String: Any], let msg = errObj["message"] as? String {
            let code = (errObj["code"] as? NSNumber)?.intValue ?? 502
            throw makeClassifiedHTTPError(code, raw: msg, headers: nil, provider: provider)
        }
        let cands = obj["candidates"] as? [[String: Any]] ?? []
        let parts = (cands.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        var texts: [String] = []
        var thoughts: [String] = []
        var toolTags: [String] = []
        var thoughtSignature = ""
        for p in parts {
            if let sig = p["thoughtSignature"] as? String, !sig.isEmpty { thoughtSignature = sig }
            if (p["thought"] as? Bool) == true, let txt = p["text"] as? String, !txt.isEmpty {
                thoughts.append(txt)
            } else if let txt = p["text"] as? String, !txt.isEmpty {
                texts.append(txt)
            } else if let fc = p["functionCall"] as? [String: Any], let fname = fc["name"] as? String {
                toolTags.append(PowerShellTools.serializeToolTag(name: fname, argumentsDict: fc["args"] as? [String: Any]))
            }
        }
        let cleanContent = (texts + toolTags).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let mergedReasoning = thoughts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanContent.isEmpty { throw LLMClientError.emptyResponse }
        let um = obj["usageMetadata"] as? [String: Any]
        onDelta(LLMStreamDelta(contentChunk: cleanContent, reasoningChunk: mergedReasoning, resolvedModel: fallbackModel))
        return LLMFinalResponse(
            content: cleanContent,
            reasoning: mergedReasoning,
            resolvedModel: fallbackModel,
            latencyMs: Int(Date().timeIntervalSince(started) * 1000),
            inputTokens: (um?["promptTokenCount"] as? NSNumber)?.intValue ?? 0,
            outputTokens: (um?["candidatesTokenCount"] as? NSNumber)?.intValue ?? 0,
            cachedTokens: (um?["cachedContentTokenCount"] as? NSNumber)?.intValue ?? 0,
            reasoningTokens: (um?["thoughtsTokenCount"] as? NSNumber)?.intValue ?? 0,
            opaqueReasoning: thoughtSignature.isEmpty ? nil : OpaqueReasoningState(providerKind: .gemini, geminiThoughtSignature: thoughtSignature)
        )
    }

    private func executeStreamChatOnce(
        provider: APIProviderConfig,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        stream: Bool,
        includeReasoningParams: Bool = true,
        includeStreamOptions: Bool = true,
        includeParallelToolCalls: Bool = true,
        enableZDR: Bool = false,
        toolsJSON: [[String: Any]]? = nil,
        streamTimeouts: (firstToken: TimeInterval, interChunk: TimeInterval)? = nil,
        onDelta: @escaping @Sendable (LLMStreamDelta) -> Void
    ) async throws -> LLMFinalResponse {
        let started = Date()
        let (stableSystem, dynamicTail) = Self.splitSystemAndDynamicTail(systemPrompt)
        let stableOnlyPrompt = systemPrompt.components(separatedBy: "\n<!-- CACHE_BOUNDARY_DYNAMIC -->\n").first ?? systemPrompt
        var payloadMsgs: [[String: Any]] = []
        let lower = model.lowercased()
        let supportsCacheBlockSystem = provider.capabilities.supportsExplicitCacheControl
            && (lower.contains("claude") || lower.contains("anthropic/") || lower.contains("gemini") || lower.contains("google/"))
        if !stableSystem.isEmpty {
            if supportsCacheBlockSystem && stableSystem.count > 1200 {
                payloadMsgs.append([
                    "role": "system",
                    "content": Self.buildAnthropicSystemBlocks(stableOnlyPrompt)
                ])
            } else {
                payloadMsgs.append(["role": "system", "content": stableSystem])
            }
        }
        for m in messages where !m.content.isEmpty || !m.attachments.isEmpty {
            let imageAtts = m.attachments.filter { $0.mimeType.hasPrefix("image/") && ($0.base64Preview?.isEmpty == false) }
            if imageAtts.isEmpty {
                payloadMsgs.append(["role": m.role, "content": m.content])
            } else {
                var parts: [[String: Any]] = []
                if !m.content.isEmpty {
                    parts.append(["type": "text", "text": m.content])
                }
                for att in imageAtts {
                    if let b64 = att.base64Preview {
                        parts.append([
                            "type": "image_url",
                            "image_url": ["url": "data:\(att.mimeType);base64,\(b64)"]
                        ])
                    }
                }
                payloadMsgs.append(["role": m.role, "content": parts])
            }
        }
        Self.attachDynamicTailToTailText(dynamicTail, into: &payloadMsgs, textPartType: "text")
        var payloadDict: [String: Any] = [
            "model": model,
            "messages": payloadMsgs,
            "temperature": temperature,
            "stream": stream,
            "max_tokens": 8192
        ]
        if stream && includeStreamOptions {
            payloadDict["stream_options"] = ["include_usage": true]
        }
        if enableZDR && provider.kind == .openRouter {
            payloadDict["provider"] = ["data_collection": "deny"]
        }
        if let toolsJSON, !toolsJSON.isEmpty {
            payloadDict["tools"] = toolsJSON
            if includeParallelToolCalls {
                payloadDict["parallel_tool_calls"] = true
                payloadDict["tool_choice"] = "auto"
            }
        }
        if includeReasoningParams && Self.usesEvrenReasoningParams(provider: provider, model: model) {
            let effort = Self.recommendedReasoningEffort(provider: provider, model: model, messageCount: messages.count)
            payloadDict["reasoning_effort"] = effort
            payloadDict["reasoning"] = [
                "effort": effort,
                "enabled": true
            ]
            payloadDict["include_reasoning"] = true
            payloadDict["max_tokens"] = effort == "high" ? 16384 : 8192
        }
        let body = try JSONSerialization.data(withJSONObject: payloadDict)
        let firstTokenTimeout: TimeInterval = streamTimeouts?.firstToken
            ?? ((provider.kind == .evren || provider.kind == .openRouter || provider.kind == .kilo || provider.kind == .opencodeZen || provider.kind == .routeway || provider.kind == .pollinations || provider.kind == .ovhcloud) ? 22.0 : 20.0)
        let interChunkTimeout: TimeInterval = streamTimeouts?.interChunk ?? 25.0
        var req = try buildRequest(provider: provider, path: "/chat/completions", method: "POST", body: body)
        req.timeoutInterval = max(55.0, firstTokenTimeout + 15.0)

        if !stream {
            let (data, resp) = try await session.data(for: req)
            try validate(resp, data: data, provider: provider)
            return try parseJSONResponse(data, provider: provider, fallbackModel: model, started: started, onDelta: onDelta).attachingRateLimits(from: resp)
        }

        let tracker = StreamProgressTracker()

        return try await withThrowingTaskGroup(of: LLMFinalResponse.self) { group in
            group.addTask { [self] in
                let (bytes, resp) = try await session.bytes(for: req)
                tracker.recordActivity(isContentDelta: false)
                guard let http = resp as? HTTPURLResponse else { throw LLMClientError.emptyResponse }
                if !(200...299).contains(http.statusCode) {
                    var errBytes = Data()
                    errBytes.reserveCapacity(4096)
                    for try await b in bytes {
                        errBytes.append(b)
                        if errBytes.count >= 16_384 { break }
                    }
                    let errBody = String(decoding: errBytes, as: UTF8.self)
                    throw makeClassifiedHTTPError(http.statusCode, raw: errBody, headers: http.allHeaderFields, provider: provider)
                }

                var fullContent = ""
                var fullReasoning = ""
                var resolvedModel = model
                var rawFallback = ""
                var sawSSE = false
                var sseDataLines: [String] = []
                var usageTotals = (input: 0, output: 0, cached: 0, reasoning: 0)
                var sseToolCalls: [Int: AccumulatedToolCall] = [:]

                func processSSEPayload(_ payload: String) throws -> Bool {
                    let trimmedPayload = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedPayload.isEmpty { return false }
                    if trimmedPayload == "[DONE]" { return true }
                    guard let d = trimmedPayload.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
                    if let errObj = obj["error"] as? [String: Any],
                       let msg = errObj["message"] as? String {
                        let code = (errObj["code"] as? Int) ?? Int((errObj["code"] as? String) ?? "") ?? 502
                        throw makeHTTPError(code, raw: msg, provider: provider)
                    }
                    if let errStr = obj["error"] as? String, !errStr.isEmpty {
                        throw makeHTTPError(502, raw: errStr, provider: provider)
                    }
                    if let m = obj["model"] as? String, !m.isEmpty { resolvedModel = m }
                    if let u = Self.parseUsageDict(obj["usage"] as? [String: Any]) {
                        usageTotals = (
                            max(usageTotals.input, u.input),
                            max(usageTotals.output, u.output),
                            max(usageTotals.cached, u.cached),
                            max(usageTotals.reasoning, u.reasoning)
                        )
                    }
                    if let choices = obj["choices"] as? [[String: Any]], let first = choices.first {
                        let delta = (first["delta"] as? [String: Any]) ?? (first["message"] as? [String: Any]) ?? [:]
                        let c = Self.extractTextContent(from: delta["content"])
                        var r = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String) ?? ""
                        if r.isEmpty, let rDetails = delta["reasoning_details"] as? [[String: Any]] {
                            r = rDetails.compactMap { $0["text"] as? String }.joined()
                        }
                        if let tcs = delta["tool_calls"] as? [[String: Any]], !tcs.isEmpty {
                            tracker.recordActivity(isContentDelta: true)
                            for tc in tcs {
                                let idx = (tc["index"] as? Int) ?? 0
                                let fn = (tc["function"] as? [String: Any]) ?? tc
                                if let name = fn["name"] as? String, !name.isEmpty {
                                    sseToolCalls[idx, default: AccumulatedToolCall()].name += name
                                }
                                if let argFrag = fn["arguments"] as? String, !argFrag.isEmpty {
                                    sseToolCalls[idx, default: AccumulatedToolCall()].arguments += argFrag
                                }
                            }
                        }
                        if !c.isEmpty || !r.isEmpty {
                            tracker.recordActivity(isContentDelta: true)
                            fullContent += c
                            fullReasoning += r
                            onDelta(LLMStreamDelta(contentChunk: c, reasoningChunk: r, resolvedModel: resolvedModel))
                        }
                    }
                    return false
                }

                for try await raw in bytes.lines {
                    try Task.checkCancellation()
                    let line = raw.trimmingCharacters(in: .newlines)
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty {
                        if !sseDataLines.isEmpty {
                            let joined = sseDataLines.joined(separator: "\n")
                            sseDataLines.removeAll(keepingCapacity: true)
                            if try processSSEPayload(joined) { break }
                        }
                        continue
                    }
                    if trimmed.hasPrefix(":") {
                        // SSE keepalive comments must not indefinitely mask an unresponsive upstream model.
                        sawSSE = true
                        continue
                    }
                    if trimmed.hasPrefix("event:") || trimmed.hasPrefix("id:") || trimmed.hasPrefix("retry:") {
                        sawSSE = true
                        continue
                    }
                    if trimmed.hasPrefix("data:") {
                        sawSSE = true
                        tracker.recordActivity(isContentDelta: false)
                        let part = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        if part == "[DONE]" {
                            if !sseDataLines.isEmpty {
                                _ = try processSSEPayload(sseDataLines.joined(separator: "\n"))
                                sseDataLines.removeAll()
                            }
                            break
                        }
                        // Try standalone JSON object per data: line immediately for low-latency streaming; buffer multi-line JSON otherwise
                        if sseDataLines.isEmpty,
                           let d = part.data(using: .utf8),
                           (try? JSONSerialization.jsonObject(with: d)) != nil {
                            if try processSSEPayload(part) { break }
                        } else {
                            sseDataLines.append(part)
                        }
                    } else if !sawSSE {
                        tracker.recordActivity(isContentDelta: true)
                        rawFallback += line + "\n"
                    }
                }
                if !sseDataLines.isEmpty {
                    _ = try processSSEPayload(sseDataLines.joined(separator: "\n"))
                }

                if !sawSSE && !rawFallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return try parseJSONResponse(Data(rawFallback.utf8), provider: provider, fallbackModel: model, started: started, onDelta: onDelta).attachingRateLimits(from: http)
                }

                // Extract <think> BEFORE appending native tool tags so an unclosed <think> cannot truncate tool calls.
                let (strippedProse, extractedThink) = splitInlineThinkTags(fullContent)
                let nativeToolTags = Self.serializeOpenAIToolCalls(sseToolCalls)
                let cleanContent = [strippedProse, nativeToolTags].filter { !$0.isEmpty }.joined(separator: "\n")
                let mergedReasoning = [fullReasoning, extractedThink].filter { !$0.isEmpty }.joined(separator: "\n")
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                if cleanContent.isEmpty {
                    if !mergedReasoning.isEmpty {
                        throw LLMClientError.httpError(502, "Model yalnızca düşünce (reasoning) döndürdü, yanıt veya araç üretmedi; sıradaki modele geçiliyor.")
                    }
                    throw LLMClientError.emptyResponse
                }
                return LLMFinalResponse(
                    content: cleanContent,
                    reasoning: mergedReasoning,
                    resolvedModel: resolvedModel,
                    latencyMs: ms,
                    inputTokens: usageTotals.input,
                    outputTokens: usageTotals.output,
                    cachedTokens: usageTotals.cached,
                    reasoningTokens: usageTotals.reasoning
                ).attachingRateLimits(from: http)
            }

            group.addTask {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let st = tracker.status()
                    let limit = st.hasPayload ? interChunkTimeout : firstTokenTimeout
                    if st.idleSeconds >= limit {
                        throw LLMClientError.httpError(
                            504,
                            "Model akışı durdu (\(Int(limit)) sn yanıt gelmedi); diğer modele geçiliyor."
                        )
                    }
                }
                throw CancellationError()
            }

            guard let firstResult = try await group.next() else {
                throw LLMClientError.emptyResponse
            }
            group.cancelAll()
            return firstResult
        }
    }

    func splitInlineThinkTags(_ text: String) -> (content: String, think: String) {
        var remaining = text
        var thoughts: [String] = []

        while let s = remaining.range(of: "<think>") {
            if let e = remaining.range(of: "</think>", range: s.upperBound..<remaining.endIndex) {
                let thought = String(remaining[s.upperBound..<e.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !thought.isEmpty { thoughts.append(thought) }
                remaining.removeSubrange(s.lowerBound..<e.upperBound)
            } else {
                let thought = String(remaining[s.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !thought.isEmpty { thoughts.append(thought) }
                remaining.removeSubrange(s.lowerBound..<remaining.endIndex)
                break
            }
        }

        return (remaining.trimmingCharacters(in: .whitespacesAndNewlines), thoughts.joined(separator: "\n"))
    }

    private func parseJSONResponse(_ data: Data, provider: APIProviderConfig, fallbackModel: String, started: Date, onDelta: @escaping @Sendable (LLMStreamDelta) -> Void) throws -> LLMFinalResponse {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMClientError.decodingError("JSON çözümlenemedi.")
        }
        if let errObj = obj["error"] as? [String: Any],
           let msg = errObj["message"] as? String {
            let code = (errObj["code"] as? Int) ?? Int((errObj["code"] as? String) ?? "") ?? 502
            throw makeHTTPError(code, raw: msg, provider: provider)
        }
        if let errStr = obj["error"] as? String, !errStr.isEmpty {
            throw makeHTTPError(502, raw: errStr, provider: provider)
        }
        guard let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else {
            throw LLMClientError.decodingError("JSON choices alanı bulunamadı.")
        }
        let msg = (first["message"] as? [String: Any]) ?? [:]
        let rawText = Self.extractTextContent(from: msg["content"])
        var rawReasoning = (msg["reasoning_content"] as? String) ?? (msg["reasoning"] as? String) ?? ""
        if rawReasoning.isEmpty, let rDetails = msg["reasoning_details"] as? [[String: Any]] {
            rawReasoning = rDetails.compactMap { $0["text"] as? String }.joined()
        }
        let (strippedProse, thinkPart) = splitInlineThinkTags(rawText)
        let nativeTags = Self.extractNativeToolCallTags(fromMessageDict: msg)
        let cleanContent = [strippedProse, nativeTags].filter { !$0.isEmpty }.joined(separator: "\n")
        let mergedReasoning = [rawReasoning, thinkPart].filter { !$0.isEmpty }.joined(separator: "\n")
        if cleanContent.isEmpty {
            if !mergedReasoning.isEmpty {
                throw LLMClientError.httpError(502, "Model yalnızca düşünce (reasoning) döndürdü, yanıt veya araç üretmedi; sıradaki modele geçiliyor.")
            }
            throw LLMClientError.emptyResponse
        }
        let resolved = (obj["model"] as? String) ?? fallbackModel
        let u = Self.parseUsageDict(obj["usage"] as? [String: Any])
        if !cleanContent.isEmpty || !mergedReasoning.isEmpty {
            onDelta(LLMStreamDelta(contentChunk: cleanContent, reasoningChunk: mergedReasoning, resolvedModel: resolved))
        }
        return LLMFinalResponse(
            content: cleanContent,
            reasoning: mergedReasoning,
            resolvedModel: resolved,
            latencyMs: Int(Date().timeIntervalSince(started) * 1000),
            inputTokens: u?.input ?? 0,
            outputTokens: u?.output ?? 0,
            cachedTokens: u?.cached ?? 0,
            reasoningTokens: u?.reasoning ?? 0
        )
    }

    private static func parseUsageDict(_ usage: [String: Any]?) -> (input: Int, output: Int, cached: Int, reasoning: Int)? {
        guard let usage else { return nil }
        func intVal(_ v: Any?) -> Int? {
            if let i = v as? Int { return i }
            if let n = v as? NSNumber { return n.intValue }
            return nil
        }
        let input = intVal(usage["prompt_tokens"]) ?? intVal(usage["input_tokens"]) ?? intVal(usage["input"]) ?? 0
        let output = intVal(usage["completion_tokens"]) ?? intVal(usage["output_tokens"]) ?? intVal(usage["output"]) ?? 0
        let promptDetails = usage["prompt_tokens_details"] as? [String: Any]
        let compDetails = usage["completion_tokens_details"] as? [String: Any]
        let cached = intVal(usage["cached_tokens"]) ?? intVal(promptDetails?["cached_tokens"]) ?? intVal(usage["cache_read_input_tokens"]) ?? 0
        let reasoning = intVal(usage["reasoning_tokens"]) ?? intVal(compDetails?["reasoning_tokens"]) ?? intVal(usage["thinking_tokens"]) ?? 0
        return (input, output, cached, reasoning)
    }

    private func validate(_ resp: URLResponse, data: Data, provider: APIProviderConfig) throws {
        guard let http = resp as? HTTPURLResponse else { throw LLMClientError.emptyResponse }
        if !(200...299).contains(http.statusCode) {
            throw makeClassifiedHTTPError(
                http.statusCode,
                raw: String(decoding: data, as: UTF8.self),
                headers: http.allHeaderFields,
                provider: provider
            )
        }
    }

    private func makeClassifiedHTTPError(
        _ code: Int,
        raw: String,
        headers: [AnyHashable: Any]?,
        provider: APIProviderConfig
    ) -> ClassifiedHTTPFailure {
        let err = makeHTTPError(code, raw: raw, provider: provider)
        let msg: String
        if case .httpError(_, let m) = err { msg = m } else { msg = raw }
        let cat = Self.classifyHTTPFailure(
            code: code,
            message: msg,
            headers: headers,
            rawBody: raw,
            providerKind: Self.resolvedEndpointKind(for: provider)
        )
        return ClassifiedHTTPFailure(error: err, category: cat)
    }

    private func makeHTTPError(_ code: Int, raw: String, provider: APIProviderConfig) -> LLMClientError {
        var detail = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let d = raw.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let m = err["message"] as? String { detail = m }
            else if let errStr = json["error"] as? String { detail = errStr }
            else if let m = json["detail"] as? String { detail = m }
            else if let m = json["message"] as? String { detail = m }
        }
        if provider.kind == .evren && code == 403 {
            detail += " — İpucu: EVREN kullanım şartları onayı gerekli (Sağlayıcılar sekmesinden onaylayabilirsiniz)."
        } else if (code == 401 || code == 403) && !detail.lowercased().contains("needsauth") {
            detail = "needsAuth: \(detail)"
        }
        return .httpError(code, String(detail.prefix(340)))
    }

    // MARK: - Antigravity CLI (`agy`) Native Backend (Gemini 4 Hydrogen XHigh / IDE Session)

    private static func sanitizedCLIEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAWOFFICE_") {
            env.removeValue(forKey: key)
        }
        // Keep ARG_MAX headroom clear of giant inherited environment variables.
        for (key, value) in env where value.utf8.count > 8192 {
            env.removeValue(forKey: key)
        }
        env["PATH"] = PowerShellTools.extendedEnvPath()
        if (env["XDG_CACHE_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            let xdgCache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache").path
            try? FileManager.default.createDirectory(atPath: xdgCache, withIntermediateDirectories: true)
            env["XDG_CACHE_HOME"] = xdgCache
        }
        return env
    }

    private func fetchAntigravityCLIModels(provider: APIProviderConfig) async throws -> [String] {
        guard let bin = APIProviderConfig.resolveAntigravityCLIPath(hint: provider.normalizedBaseURL) else {
            throw LLMClientError.invalidURL("Antigravity CLI (agy) bulunamadı.")
        }

        final class ProcBox: @unchecked Sendable {
            private let lock = NSLock()
            private var proc: Process?
            func set(_ p: Process) { lock.lock(); proc = p; lock.unlock() }
            func terminate() {
                lock.lock()
                let p = proc
                lock.unlock()
                guard let p, p.isRunning else { return }
                p.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                }
            }
        }

        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func fire() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }

        let box = ProcBox()
        let timedOut = OnceFlag()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["models"]
        p.standardInput = FileHandle.nullDevice
        p.environment = Self.sanitizedCLIEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        let (exitCode, raw, errText, didTimeout) = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let exitResumeFlag = OnceFlag()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 15.0)
            timer.setEventHandler {
                _ = timedOut.fire()
                box.terminate()
            }
            timer.resume()
            var outTask: Task<Data, Never>? = nil
            var errTask: Task<Data, Never>? = nil
            defer {
                timer.cancel()
                outTask?.cancel()
                errTask?.cancel()
                try? outPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForReading.close()
            }

            let startedOutTask = Task.detached(priority: .utility) { () -> Data in
                PowerShellTools.readBoundedPipeData(from: outPipe.fileHandleForReading, maxBytes: 65_536).data
            }
            let startedErrTask = Task.detached(priority: .utility) { () -> Data in
                PowerShellTools.readBoundedPipeData(from: errPipe.fileHandleForReading, maxBytes: 8_192).data
            }
            outTask = startedOutTask
            errTask = startedErrTask

            let status: Int32 = try await withCheckedThrowingContinuation { cont in
                p.terminationHandler = { finishedProc in
                    if exitResumeFlag.fire() {
                        cont.resume(returning: finishedProc.terminationStatus)
                    }
                }
                do {
                    try p.run()
                    box.set(p)
                    if Task.isCancelled {
                        box.terminate()
                    }
                } catch {
                    p.terminationHandler = nil
                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()
                    if exitResumeFlag.fire() {
                        cont.resume(throwing: error)
                    }
                }
            }

            let outStr = String(decoding: await startedOutTask.value, as: UTF8.self)
            let errStr = String(decoding: await startedErrTask.value, as: UTF8.self)
            let wasTimedOut = !timedOut.fire()
            return (status, outStr, errStr, wasTimedOut)
        } onCancel: {
            box.terminate()
        }

        try Task.checkCancellation()
        if didTimeout {
            throw LLMClientError.cliError(408, "agy models 15 sn içinde yanıt vermedi.")
        }
        if exitCode != 0 {
            let detail = errText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw LLMClientError.cliError(exitCode, detail.isEmpty ? "agy models çıkış kodu \(exitCode)" : String(detail.prefix(300)))
        }

        var ids: [String] = []
        for line in raw.components(separatedBy: .newlines) {
            let cleanLine = line.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanLine.isEmpty,
                  !cleanLine.lowercased().contains("fetching available models"),
                  let firstToken = cleanLine.split(whereSeparator: { $0.isWhitespace }).first else { continue }
            let id = String(firstToken)
            if id.contains("-") && !ids.contains(id) {
                ids.append(id)
            }
        }
        if ids.isEmpty {
            throw LLMClientError.decodingError("agy models çıktısı okunamadı.")
        }
        return ids
    }

    private func shouldRetryWithoutResume(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        let msg = error.localizedDescription.lowercased()
        let fatalMarkers = ["401", "403", "429", "unauthorized", "forbidden", "quota", "rate limit", "model not found", "zaman aşım"]
        if fatalMarkers.contains(where: { msg.contains($0) }) {
            return false
        }
        return true
    }

    private func executeAntigravityCLIChat(
        provider: APIProviderConfig,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        workspacePath: String?,
        allowLocalEdits: Bool,
        agyConversationId: String? = nil,
        onDelta: @escaping @Sendable (LLMStreamDelta) -> Void
    ) async throws -> LLMFinalResponse {
        guard let bin = APIProviderConfig.resolveAntigravityCLIPath(hint: provider.normalizedBaseURL) else {
            throw LLMClientError.invalidURL("Antigravity CLI (agy) bulunamadı (~/.local/bin/agy).")
        }

        let started = Date()
        let chosenModel = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (provider.defaultModel.isEmpty ? "gemini-4-hydrogen-xhigh" : provider.defaultModel)
            : model

        let fm = FileManager.default
        var isDir: ObjCBool = false
        let cwd: String
        if let ws = workspacePath, !ws.isEmpty, fm.fileExists(atPath: ws, isDirectory: &isDir), isDir.boolValue {
            cwd = ws
        } else {
            cwd = fm.homeDirectoryForCurrentUser.path
        }

        let cleanResumeId = agyConversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let deltaPrompt = buildAntigravityResumePrompt(messages: messages)
        if let resumeId = cleanResumeId, !resumeId.isEmpty,
           !deltaPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                return try await runAntigravityInvocation(
                    bin: bin,
                    prompt: deltaPrompt,
                    chosenModel: chosenModel,
                    cwd: cwd,
                    allowLocalEdits: allowLocalEdits,
                    resumeConversationId: resumeId,
                    started: started,
                    onDelta: onDelta
                )
            } catch {
                if !shouldRetryWithoutResume(error) {
                    throw error
                }
            }
        }

        let packagedPrompt = buildAntigravityPrompt(systemPrompt: systemPrompt, messages: messages)
        guard !packagedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMClientError.cliError(400, "Antigravity CLI için boş istem gönderilemez.")
        }
        return try await runAntigravityInvocation(
            bin: bin,
            prompt: packagedPrompt,
            chosenModel: chosenModel,
            cwd: cwd,
            allowLocalEdits: allowLocalEdits,
            resumeConversationId: nil,
            started: started,
            onDelta: onDelta
        )
    }

    private func runAntigravityInvocation(
        bin: String,
        prompt: String,
        chosenModel: String,
        cwd: String,
        allowLocalEdits: Bool,
        resumeConversationId: String?,
        started: Date,
        onDelta: @escaping @Sendable (LLMStreamDelta) -> Void
    ) async throws -> LLMFinalResponse {
        var args: [String] = []
        if let cid = resumeConversationId, !cid.isEmpty {
            args.append(contentsOf: ["--conversation", cid])
        }
        args.append(contentsOf: [
            "-p", prompt,
            "--model", chosenModel,
            "--output-format", "stream-json",
            "--disable-slash-commands"
        ])
        if allowLocalEdits {
            args.append("--dangerously-skip-permissions")
        } else {
            args.append("--sandbox")
        }

        final class ProcessHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var process: Process?
            func set(_ p: Process) { lock.lock(); process = p; lock.unlock() }
            func terminate() {
                lock.lock()
                let p = process
                lock.unlock()
                guard let p, p.isRunning else { return }
                p.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) {
                    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                }
            }
        }

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = false
            var value: Bool {
                get { lock.lock(); defer { lock.unlock() }; return _value }
                set { lock.lock(); _value = newValue; lock.unlock() }
            }
        }

        final class TerminationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var exitCode: Int32? = nil
            private var waiter: CheckedContinuation<Int32, Never>? = nil

            func complete(_ status: Int32) {
                lock.lock()
                if exitCode == nil { exitCode = status }
                let cont = waiter
                waiter = nil
                let code = exitCode ?? status
                lock.unlock()
                cont?.resume(returning: code)
            }

            func wait() async -> Int32 {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if let code = exitCode {
                        lock.unlock()
                        cont.resume(returning: code)
                    } else {
                        waiter = cont
                        lock.unlock()
                    }
                }
            }
        }

        let holder = ProcessHolder()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        p.standardInput = FileHandle.nullDevice
        p.environment = Self.sanitizedCLIEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let timedOutBox = FlagBox()
            let stalledBox = FlagBox()
            let lastCLILineLock = NSLock()
            var lastCLIActivityAt = Date()
            func touchCLIActivity() {
                lastCLILineLock.lock()
                lastCLIActivityAt = Date()
                lastCLILineLock.unlock()
            }
            func cliIdleSeconds() -> TimeInterval {
                lastCLILineLock.lock()
                let diff = Date().timeIntervalSince(lastCLIActivityAt)
                lastCLILineLock.unlock()
                return diff
            }

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 300.0)
            timer.setEventHandler {
                timedOutBox.value = true
                holder.terminate()
            }

            let stallTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            stallTimer.schedule(deadline: .now() + 5.0, repeating: 5.0)
            stallTimer.setEventHandler {
                if cliIdleSeconds() >= 55.0 {
                    stalledBox.value = true
                    holder.terminate()
                }
            }

            // Resume timers BEFORE p.run() so defer { cancel() } never cancels a suspended DispatchSource
            touchCLIActivity()
            timer.resume()
            stallTimer.resume()

            let termBox = TerminationBox()
            p.terminationHandler = { finishedProc in
                termBox.complete(finishedProc.terminationStatus)
            }

            var errTask: Task<String, Never>? = nil
            defer {
                timer.cancel()
                stallTimer.cancel()
                holder.terminate()
                errTask?.cancel()
                try? outPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForReading.close()
            }

            do {
                try p.run()
            } catch {
                p.terminationHandler = nil
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                termBox.complete(-1)
                throw error
            }
            holder.set(p)
            if !p.isRunning {
                termBox.complete(p.terminationStatus)
            }
            if Task.isCancelled {
                holder.terminate()
                throw CancellationError()
            }

            let startedErrTask = Task.detached(priority: .utility) { () -> String in
                let res = PowerShellTools.readBoundedPipeData(from: errPipe.fileHandleForReading, maxBytes: 16_384)
                return String(decoding: res.data, as: UTF8.self)
            }
            errTask = startedErrTask

            var fullContent = ""
            var fullReasoning = ""
            var resultResponse: String? = nil
            var resultError: String? = nil
            var resolvedModel = chosenModel
            var capturedConversationId: String? = resumeConversationId
            var recordedTools: [ToolCallRecord] = []
            var touchedFiles: [String] = []
            var touchedSnapshotMap: [String: TouchedFileSnapshot] = [:]
            let editToolNames: Set<String> = ["edit_file", "replace_file_content", "multi_replace_file_content", "write_to_file", "write_file", "patch_file", "sed_file"]
            var sawToolSinceLastProse = false
            var usageTotals = (input: 0, output: 0, cached: 0, reasoning: 0)

            func extractEditTargetPath(_ params: [String: Any]) -> String? {
                let raw = (params["AbsolutePath"] as? String)
                    ?? (params["Path"] as? String)
                    ?? (params["path"] as? String)
                    ?? (params["TargetFile"] as? String)
                    ?? (params["target_file"] as? String)
                    ?? (params["file_path"] as? String)
                    ?? (params["FilePath"] as? String)
                    ?? (params["file"] as? String)
                guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                    return nil
                }
                if trimmed.hasPrefix("/") { return trimmed }
                let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleanCwd.isEmpty ? trimmed : URL(fileURLWithPath: cleanCwd).appendingPathComponent(trimmed).path
            }

            func accumulateCLIUsage(_ usageObj: [String: Any]?) {
                guard let usageObj else { return }
                let inTok = (usageObj["input_tokens"] as? Int) ?? (usageObj["prompt_tokens"] as? Int) ?? 0
                let outTok = (usageObj["output_tokens"] as? Int) ?? (usageObj["completion_tokens"] as? Int) ?? 0
                let cacheTok = (usageObj["cache_read_tokens"] as? Int) ?? (usageObj["cached_tokens"] as? Int) ?? 0
                let reasonTok = (usageObj["thinking_tokens"] as? Int) ?? (usageObj["reasoning_tokens"] as? Int) ?? 0
                usageTotals.input = max(usageTotals.input, inTok)
                usageTotals.output = max(usageTotals.output, outTok)
                usageTotals.cached = max(usageTotals.cached, cacheTok)
                usageTotals.reasoning = max(usageTotals.reasoning, reasonTok)
            }

            for try await rawLine in outPipe.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                touchCLIActivity()
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("{"),
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let eventType = obj["event"] as? String else { continue }

                if let topCid = obj["conversation_id"] as? String, !topCid.isEmpty {
                    capturedConversationId = topCid
                }

                switch eventType {
                case "init":
                    if let initObj = obj["init"] as? [String: Any] {
                        if let m = initObj["model"] as? String, !m.isEmpty { resolvedModel = m }
                        if let cid = (initObj["conversation_id"] as? String) ?? (initObj["session_id"] as? String), !cid.isEmpty {
                            capturedConversationId = cid
                        }
                    }

                case "step_update":
                    guard let su = obj["step_update"] as? [String: Any],
                          let stepType = su["step_type"] as? String else { continue }
                    if let cid = su["conversation_id"] as? String, !cid.isEmpty {
                        capturedConversationId = cid
                    }
                    accumulateCLIUsage(su["usage"] as? [String: Any])

                    if stepType == "agent_response" {
                        if let thinkDelta = su["thinking_delta"] as? String, !thinkDelta.isEmpty {
                            fullReasoning += thinkDelta
                            onDelta(LLMStreamDelta(contentChunk: "", reasoningChunk: thinkDelta, resolvedModel: resolvedModel, conversationId: capturedConversationId))
                        }
                        if let delta = su["text_delta"] as? String, !delta.isEmpty {
                            var chunk = delta
                            if sawToolSinceLastProse && !fullContent.isEmpty && !fullContent.hasSuffix("\n\n") && !delta.hasPrefix("\n") {
                                chunk = "\n\n" + delta
                            }
                            sawToolSinceLastProse = false
                            fullContent += chunk
                            onDelta(LLMStreamDelta(contentChunk: chunk, reasoningChunk: "", resolvedModel: resolvedModel, conversationId: capturedConversationId))
                        }
                    } else if stepType == "thinking" {
                        if let thinkDelta = (su["thinking_delta"] as? String) ?? (su["text_delta"] as? String), !thinkDelta.isEmpty {
                            fullReasoning += thinkDelta
                            onDelta(LLMStreamDelta(contentChunk: "", reasoningChunk: thinkDelta, resolvedModel: resolvedModel, conversationId: capturedConversationId))
                        }
                    } else if stepType == "tool" {
                        let state = (su["state"] as? String) ?? ""
                        let toolName = (su["tool_name"] as? String) ?? ((su["tool_info"] as? [String: Any])?["name"] as? String) ?? "tool"
                        let toolInfo = su["tool_info"] as? [String: Any] ?? [:]
                        let params = toolInfo["parameters"] as? [String: Any] ?? [:]
                        let argSummary = summarizeToolParams(toolName: toolName, params: params)

                        if state == "ACTIVE" {
                            if editToolNames.contains(toolName),
                               let targetPath = extractEditTargetPath(params),
                               touchedSnapshotMap[targetPath] == nil {
                                let fm = FileManager.default
                                let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
                                let backupBase = cleanCwd.isEmpty
                                    ? fm.homeDirectoryForCurrentUser.appendingPathComponent(".clawoffice-backups/pre-agy", isDirectory: true)
                                    : URL(fileURLWithPath: cleanCwd).appendingPathComponent(".clawoffice-backups/pre-agy", isDirectory: true)
                                var isDir: ObjCBool = false
                                if fm.fileExists(atPath: targetPath, isDirectory: &isDir), !isDir.boolValue {
                                    let attrs = try? fm.attributesOfItem(atPath: targetPath)
                                    let fileSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                                    if fileSize <= 16 * 1024 * 1024 {
                                        try? fm.createDirectory(at: backupBase, withIntermediateDirectories: true)
                                        let snapURL = backupBase.appendingPathComponent("\(UUID().uuidString)_\(URL(fileURLWithPath: targetPath).lastPathComponent)")
                                        if let data = try? Data(contentsOf: URL(fileURLWithPath: targetPath)) {
                                            do {
                                                try data.write(to: snapURL, options: [.atomic])
                                                touchedSnapshotMap[targetPath] = TouchedFileSnapshot(filePath: targetPath, backupPath: snapURL.path, wasNewFile: false)
                                            } catch {}
                                        }
                                    }
                                } else if !isDir.boolValue {
                                    touchedSnapshotMap[targetPath] = TouchedFileSnapshot(filePath: targetPath, backupPath: "", wasNewFile: true)
                                }
                            }
                            onDelta(LLMStreamDelta(
                                contentChunk: "",
                                reasoningChunk: "",
                                resolvedModel: resolvedModel,
                                activeToolBubble: "⚡️ \(toolName): \(String(argSummary.prefix(22)))",
                                conversationId: capturedConversationId
                            ))
                        } else if state == "DONE" {
                            sawToolSinceLastProse = true
                            let rawError = toolInfo["error"]
                            let errorString: String? = {
                                if let s = rawError as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return s }
                                if let dict = rawError as? [String: Any], let m = dict["message"] as? String, !m.isEmpty { return m }
                                return nil
                            }()
                            let outText = (toolInfo["output"] as? String)
                                ?? errorString
                                ?? (toolInfo["result"] as? String)
                                ?? "(Tamamlandı)"
                            let hasNonNullError: Bool = {
                                guard let rawError, !(rawError is NSNull) else { return false }
                                if errorString != nil { return true }
                                if let s = rawError as? String { return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                                if let d = rawError as? [String: Any] { return !d.isEmpty }
                                if let b = rawError as? Bool { return b }
                                return true
                            }()
                            let isErr = hasNonNullError || outText.lowercased().contains("error in tool execution")
                            let record = ToolCallRecord(name: toolName, argument: argSummary, output: outText, succeeded: !isErr)
                            recordedTools.append(record)

                            var touched: String? = nil
                            if !isErr && editToolNames.contains(toolName) {
                                touched = extractEditTargetPath(params)
                                if let t = touched, !t.isEmpty, !touchedFiles.contains(t) {
                                    touchedFiles.append(t)
                                }
                            }

                            onDelta(LLMStreamDelta(
                                contentChunk: "",
                                reasoningChunk: "",
                                resolvedModel: resolvedModel,
                                activeToolBubble: nil,
                                completedToolCall: record,
                                touchedFilePath: touched,
                                conversationId: capturedConversationId
                            ))
                        }
                    }

                case "result":
                    if let resObj = obj["result"] as? [String: Any] {
                        if let cid = (resObj["conversation_id"] as? String) ?? (resObj["session_id"] as? String), !cid.isEmpty {
                            capturedConversationId = cid
                        }
                        accumulateCLIUsage(resObj["usage"] as? [String: Any])
                        let status = (resObj["status"] as? String)?.uppercased() ?? "SUCCESS"
                        if let respText = resObj["response"] as? String, !respText.isEmpty {
                            resultResponse = respText
                        }
                        if status != "SUCCESS" {
                            resultError = (resObj["error"] as? String)
                                ?? (resObj["message"] as? String)
                                ?? "agy CLI durum: \(status)"
                        }
                    }

                default:
                    break
                }
            }

            let exitStatus = await termBox.wait()
            let errText = await startedErrTask.value
            try Task.checkCancellation()

            if stalledBox.value {
                throw LLMClientError.cliError(408, "Antigravity CLI (agy) 55 sn yanıt vermeden durdu; sıradaki modele geçiliyor.")
            }
            if timedOutBox.value {
                throw LLMClientError.cliError(408, "Antigravity CLI (agy) 300 sn zaman aşımına uğradı.")
            }
            if let rErr = resultError {
                throw LLMClientError.cliError(500, rErr)
            }
            if exitStatus != 0 && resultResponse == nil {
                let errDetail = errText.trimmingCharacters(in: .whitespacesAndNewlines)
                if fullContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !errDetail.isEmpty {
                    throw LLMClientError.cliError(exitStatus, errDetail.isEmpty ? "agy CLI çıkış kodu \(exitStatus)" : String(errDetail.prefix(340)))
                }
            }

            let rawFinal = (resultResponse?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? resultResponse!.trimmingCharacters(in: .whitespacesAndNewlines)
                : fullContent.trimmingCharacters(in: .whitespacesAndNewlines)
            let (finalContent, inlineThink) = splitInlineThinkTags(rawFinal)
            let mergedReasoning = [fullReasoning, inlineThink]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if finalContent.isEmpty {
                throw LLMClientError.emptyResponse
            }

            for (path, snap) in touchedSnapshotMap where !touchedFiles.contains(path) && !snap.backupPath.isEmpty {
                try? FileManager.default.removeItem(atPath: snap.backupPath)
            }
            let orderedSnapshots = touchedFiles.compactMap { touchedSnapshotMap[$0] }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return LLMFinalResponse(
                content: finalContent,
                reasoning: mergedReasoning,
                resolvedModel: resolvedModel,
                latencyMs: ms,
                inputTokens: usageTotals.input,
                outputTokens: usageTotals.output,
                cachedTokens: usageTotals.cached,
                reasoningTokens: usageTotals.reasoning,
                toolCalls: recordedTools,
                touchedFiles: touchedFiles,
                touchedFileSnapshots: orderedSnapshots,
                agyConversationId: capturedConversationId
            )
        } onCancel: {
            holder.terminate()
        }
    }

    private func buildAntigravityResumePrompt(messages: [ChatMessage]) -> String {
        if let latest = messages.last {
            let attSuffix = latest.attachments.isEmpty ? "" : "\n\n\(ArtifactStudioService.formatAttachmentPromptContext(latest.attachments))"
            return String((latest.content + attSuffix).prefix(24000))
        }
        return ""
    }

    private func buildAntigravityPrompt(systemPrompt: String, messages: [ChatMessage]) -> String {
        var parts: [String] = []
        let cleanSys = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSys.isEmpty {
            parts.append("[CLAWOFFICE ROL & SİSTEM TALİMATI]\n\(String(cleanSys.prefix(16000)))")
        }

        let summaryMsgs = messages.dropLast().filter { ContextCompactor.isSummaryMessage($0) }
        let nonSummaryTail = messages.filter { !ContextCompactor.isSummaryMessage($0) }
        let recent = Array(nonSummaryTail.suffix(10))

        var contextSections: [String] = []
        if let latestSummary = summaryMsgs.last {
            let cleanSum = latestSummary.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanSum.isEmpty {
                contextSections.append(String(cleanSum.prefix(4500)))
            }
        }
        if recent.count > 1 {
            let histLines = recent.dropLast().compactMap { m -> String? in
                let c = m.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !c.isEmpty else { return nil }
                let roleLabel = m.role == "user" ? "Kullanıcı" : "Ajan"
                return "[\(roleLabel)]: \(String(c.prefix(2400)))"
            }
            contextSections.append(contentsOf: histLines)
        }
        if !contextSections.isEmpty {
            parts.append("[ÖNCEKİ KONUŞMA BAĞLAMI]\n" + contextSections.joined(separator: "\n\n"))
        }

        if let latest = messages.last {
            let attSuffix = latest.attachments.isEmpty ? "" : "\n\n\(ArtifactStudioService.formatAttachmentPromptContext(latest.attachments))"
            parts.append("[GÜNCEL GÖREV]\n\(String((latest.content + attSuffix).prefix(24000)))")
        }

        return parts.joined(separator: "\n\n---\n\n")
    }

    private func summarizeToolParams(toolName: String, params: [String: Any]) -> String {
        let priorityKeys = ["TargetFile", "Path", "AbsolutePath", "CommandLine", "Query", "SearchPath", "DirectoryPath", "Description", "CodeItemName"]
        for k in priorityKeys {
            if let v = params[k] as? String, !v.isEmpty {
                return v
            }
        }
        if let firstStr = params.values.compactMap({ $0 as? String }).first(where: { !$0.isEmpty }) {
            return firstStr
        }
        return toolName
    }
}