import Foundation
import SwiftUI

/// Decodes an array without failing the entire container if a single legacy or malformed element fails.
struct LossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct FailableElement: Decodable {
        let value: Element?
        init(from decoder: Decoder) {
            self.value = try? Element(from: decoder)
        }
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        while !container.isAtEnd {
            if let item = try? container.decode(FailableElement.self), let v = item.value {
                decoded.append(v)
            } else {
                // Skip invalid token by consuming AnyDecodable placeholder if possible
                _ = try? container.decode(SkipCodableValue.self)
            }
        }
        self.elements = decoded
    }
}

private struct SkipCodableValue: Decodable {}

// MARK: - API Providers (Kilo, EVREN, OpenRouter, Groq, NVIDIA NIM, Custom)

struct ProviderQuotaProfile: Sendable, Hashable {
    let requestsPerMinute: Int?
    let requestsPerDay: Int?
    let tokensPerMinute: Int?
    let recommendedMaxConcurrency: Int
    let quotaBadge: String
    let isCardlessFreeTier: Bool
    let verificationNote: String
    let allowsTrainingOnFreeTier: Bool
}

struct ProviderQuotaUsage: Sendable, Hashable {
    var recentRequestTimestamps: [Date] = []
    var rateLimitHits: Int = 0
    var lastRateLimitAt: Date? = nil
    var serverRemainingRequestsMinute: Int? = nil
    var serverRemainingRequestsDay: Int? = nil
    var serverUpdatedAt: Date? = nil

    mutating func prune(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-86_400)
        recentRequestTimestamps.removeAll { $0 < cutoff }
        if let sAt = serverUpdatedAt, now.timeIntervalSince(sAt) > 3600 {
            serverRemainingRequestsMinute = nil
            serverRemainingRequestsDay = nil
        }
    }

    func requestsLastMinute(now: Date = Date()) -> Int {
        let cutoff = now.addingTimeInterval(-60)
        return recentRequestTimestamps.reduce(0) { $0 + ($1 >= cutoff ? 1 : 0) }
    }

    func requestsLastHour(now: Date = Date()) -> Int {
        let cutoff = now.addingTimeInterval(-3600)
        return recentRequestTimestamps.reduce(0) { $0 + ($1 >= cutoff ? 1 : 0) }
    }

    func requestsToday(now: Date = Date()) -> Int {
        let cutoff = now.addingTimeInterval(-86_400)
        return recentRequestTimestamps.reduce(0) { $0 + ($1 >= cutoff ? 1 : 0) }
    }
}

enum ProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case antigravityCLI, claude, openai, gemini, kilo, evren, openRouter, groq, nvidia
    case opencodeZen, routeway, pollinations, ovhcloud
    case mistral, cloudflare, zai, cohere, sambanova, cerebras, huggingface
    case custom
    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? "custom"
        self = ProviderKind(rawValue: raw) ?? .custom
    }

    /// Forever-free AI API platforms & free-model routers requiring zero credit card verification.
    static let cardlessFreeKinds: [ProviderKind] = [
        .gemini, .groq, .openRouter, .kilo, .opencodeZen, .routeway, .pollinations, .ovhcloud,
        .nvidia, .mistral, .cloudflare, .zai, .cohere, .sambanova, .cerebras, .huggingface
    ]

    var displayName: String {
        switch self {
        case .antigravityCLI: return "Antigravity CLI (Gemini 4 Hydrogen)"
        case .claude: return "Claude (Anthropic)"
        case .openai: return "ChatGPT (OpenAI)"
        case .gemini: return "Google AI Studio (Gemini)"
        case .kilo: return "Kilo Gateway"
        case .evren: return "EVREN (SAYZEK)"
        case .openRouter: return "OpenRouter"
        case .opencodeZen: return "OpenCode Zen"
        case .routeway: return "Routeway"
        case .pollinations: return "Pollinations AI"
        case .ovhcloud: return "OVHcloud AI Endpoints"
        case .groq: return "Groq Cloud"
        case .nvidia: return "NVIDIA NIM"
        case .mistral: return "Mistral (La Plateforme)"
        case .cloudflare: return "Cloudflare Workers AI"
        case .zai: return "Z.ai (Zhipu AI)"
        case .cohere: return "Cohere"
        case .sambanova: return "SambaNova Cloud"
        case .cerebras: return "Cerebras Inference"
        case .huggingface: return "Hugging Face Inference"
        case .custom: return "Özel API (OpenAI Uyumlu)"
        }
    }

    var symbolName: String {
        switch self {
        case .antigravityCLI: return "sparkles.rectangle.stack.fill"
        case .claude: return "sparkles"
        case .openai: return "cpu.fill"
        case .gemini: return "atom"
        case .kilo: return "bolt.horizontal.circle.fill"
        case .evren: return "square.stack.3d.up.fill"
        case .openRouter: return "point.3.connected.trianglepath.dotted"
        case .opencodeZen: return "terminal.fill"
        case .routeway: return "arrow.triangle.branch"
        case .pollinations: return "sparkles.tv.fill"
        case .ovhcloud: return "cloud.fill"
        case .groq: return "hare.fill"
        case .nvidia: return "cpu.fill"
        case .mistral: return "wind"
        case .cloudflare: return "cloud.bolt.fill"
        case .zai: return "bolt.shield.fill"
        case .cohere: return "text.badge.checkmark"
        case .sambanova: return "waveform.circle.fill"
        case .cerebras: return "flame.fill"
        case .huggingface: return "hands.sparkles.fill"
        case .custom: return "server.rack"
        }
    }

    var accentHex: String {
        switch self {
        case .antigravityCLI: return "#64748B"
        case .claude: return "#818CF8"
        case .openai: return "#2DD4BF"
        case .gemini: return "#38BDF8"
        case .kilo: return "#60A5FA"
        case .evren: return "#38BDF8"
        case .openRouter: return "#818CF8"
        case .opencodeZen: return "#14B8A6"
        case .routeway: return "#A855F7"
        case .pollinations: return "#84CC16"
        case .ovhcloud: return "#0EA5E9"
        case .groq: return "#F97316"
        case .nvidia: return "#22C55E"
        case .mistral: return "#F59E0B"
        case .cloudflare: return "#FB923C"
        case .zai: return "#06B6D4"
        case .cohere: return "#10B981"
        case .sambanova: return "#EC4899"
        case .cerebras: return "#EF4444"
        case .huggingface: return "#EAB308"
        case .custom: return "#64748B"
        }
    }

    var quotaProfile: ProviderQuotaProfile {
        switch self {
        case .gemini:
            return ProviderQuotaProfile(requestsPerMinute: 15, requestsPerDay: 1500, tokensPerMinute: 1_000_000, recommendedMaxConcurrency: 5, quotaBadge: "15/dk · 1M tok/dk · Yüksek gün", isCardlessFreeTier: true, verificationNote: "Kart yok (Google hesabı)", allowsTrainingOnFreeTier: true)
        case .groq:
            return ProviderQuotaProfile(requestsPerMinute: 30, requestsPerDay: 1400, tokensPerMinute: 14_400, recommendedMaxConcurrency: 8, quotaBadge: "30/dk · 1K-14.4K/gün · Ultra hızlı", isCardlessFreeTier: true, verificationNote: "Kart & SMS yok", allowsTrainingOnFreeTier: false)
        case .openRouter:
            return ProviderQuotaProfile(requestsPerMinute: 20, requestsPerDay: 50, tokensPerMinute: nil, recommendedMaxConcurrency: 4, quotaBadge: "20/dk · 50/gün (:free)", isCardlessFreeTier: true, verificationNote: "Kart yok ($10 bakiye 1000/gün)", allowsTrainingOnFreeTier: true)
        case .kilo:
            return ProviderQuotaProfile(requestsPerMinute: 30, requestsPerDay: 4800, tokensPerMinute: nil, recommendedMaxConcurrency: 8, quotaBadge: "200/saat ücretsiz katman", isCardlessFreeTier: true, verificationNote: "Kart yok", allowsTrainingOnFreeTier: false)
        case .opencodeZen:
            return ProviderQuotaProfile(requestsPerMinute: 20, requestsPerDay: 200, tokensPerMinute: nil, recommendedMaxConcurrency: 4, quotaBadge: "-free modeller & big-pickle", isCardlessFreeTier: true, verificationNote: "Kart yok (Zen anahtar / public)", allowsTrainingOnFreeTier: false)
        case .routeway:
            return ProviderQuotaProfile(requestsPerMinute: 20, requestsPerDay: 200, tokensPerMinute: nil, recommendedMaxConcurrency: 4, quotaBadge: "200/gün ücretsiz (:free modeller)", isCardlessFreeTier: true, verificationNote: "Kart yok (routeway.ai ücretsiz)", allowsTrainingOnFreeTier: true)
        case .pollinations:
            return ProviderQuotaProfile(requestsPerMinute: 15, requestsPerDay: nil, tokensPerMinute: nil, recommendedMaxConcurrency: 4, quotaBadge: "Anahtarsız ücretsiz + Quest Pollen", isCardlessFreeTier: true, verificationNote: "Kart yok (Anahtarsız veya sk_/pk_)", allowsTrainingOnFreeTier: true)
        case .ovhcloud:
            return ProviderQuotaProfile(requestsPerMinute: 12, requestsPerDay: nil, tokensPerMinute: nil, recommendedMaxConcurrency: 4, quotaBadge: "Anahtarsız sınırlı ücretsiz + Token", isCardlessFreeTier: true, verificationNote: "Kart yok (Anonim veya ücretsiz token)", allowsTrainingOnFreeTier: false)
        case .nvidia:
            return ProviderQuotaProfile(requestsPerMinute: 40, requestsPerDay: nil, tokensPerMinute: nil, recommendedMaxConcurrency: 12, quotaBadge: "40/dk · Günlük sınır yok", isCardlessFreeTier: true, verificationNote: "Kart yok · SMS olabilir", allowsTrainingOnFreeTier: false)
        case .mistral:
            return ProviderQuotaProfile(requestsPerMinute: 30, requestsPerDay: 1200, tokensPerMinute: 500_000, recommendedMaxConcurrency: 3, quotaBadge: "Experiment · Yüksek aylık token", isCardlessFreeTier: true, verificationNote: "Kart yok · SMS & veri onayı", allowsTrainingOnFreeTier: true)
        case .cloudflare:
            return ProviderQuotaProfile(requestsPerMinute: 40, requestsPerDay: 300, tokensPerMinute: nil, recommendedMaxConcurrency: 6, quotaBadge: "10.000 Neuron/gün", isCardlessFreeTier: true, verificationNote: "Kart yok · Account ID gerekir", allowsTrainingOnFreeTier: false)
        case .zai:
            return ProviderQuotaProfile(requestsPerMinute: 15, requestsPerDay: 1000, tokensPerMinute: nil, recommendedMaxConcurrency: 1, quotaBadge: "1 eşzamanlı istek · 200K bağlam", isCardlessFreeTier: true, verificationNote: "Kart yok", allowsTrainingOnFreeTier: false)
        case .cohere:
            return ProviderQuotaProfile(requestsPerMinute: 20, requestsPerDay: 33, tokensPerMinute: nil, recommendedMaxConcurrency: 2, quotaBadge: "20/dk · 1.000/ay (Ticari dışı)", isCardlessFreeTier: true, verificationNote: "Kart yok · Ticari dışı", allowsTrainingOnFreeTier: true)
        case .sambanova:
            return ProviderQuotaProfile(requestsPerMinute: 20, requestsPerDay: 500, tokensPerMinute: nil, recommendedMaxConcurrency: 6, quotaBadge: "Sürekli ücretsiz · Dakika/gün limiti", isCardlessFreeTier: true, verificationNote: "Kart & SMS yok", allowsTrainingOnFreeTier: false)
        case .cerebras:
            return ProviderQuotaProfile(requestsPerMinute: 30, requestsPerDay: 1000, tokensPerMinute: 1_000_000, recommendedMaxConcurrency: 10, quotaBadge: "30/dk · 1M tok/gün · Aşırı hızlı", isCardlessFreeTier: true, verificationNote: "Kart & SMS yok", allowsTrainingOnFreeTier: false)
        case .huggingface:
            return ProviderQuotaProfile(requestsPerMinute: 15, requestsPerDay: 400, tokensPerMinute: nil, recommendedMaxConcurrency: 4, quotaBadge: "Saatlik kota · <10GB açık model", isCardlessFreeTier: true, verificationNote: "Kart yok (Büyük modelde sıra)", allowsTrainingOnFreeTier: false)
        case .evren:
            return ProviderQuotaProfile(requestsPerMinute: nil, requestsPerDay: nil, tokensPerMinute: nil, recommendedMaxConcurrency: 3, quotaBadge: "Maks 4 eşzamanlı · Token kotası", isCardlessFreeTier: false, verificationNote: "SAYZEK anahtarı & şart onayı", allowsTrainingOnFreeTier: false)
        case .antigravityCLI:
            return ProviderQuotaProfile(requestsPerMinute: nil, requestsPerDay: nil, tokensPerMinute: nil, recommendedMaxConcurrency: 3, quotaBadge: "Yerel agy CLI · Oturum kotası", isCardlessFreeTier: false, verificationNote: "Yerel kurulu agy", allowsTrainingOnFreeTier: false)
        case .claude, .openai, .custom:
            return ProviderQuotaProfile(requestsPerMinute: nil, requestsPerDay: nil, tokensPerMinute: nil, recommendedMaxConcurrency: 12, quotaBadge: "Ücretli / Özel Kota", isCardlessFreeTier: false, verificationNote: "API anahtarı", allowsTrainingOnFreeTier: false)
        }
    }
}

enum ModelSelectionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case locked
    case lockedWithFallback
    case auto

    var id: String { rawValue }

    var label: String {
        switch self {
        case .locked: return "Tam Kilit"
        case .lockedWithFallback: return "Yedekli Kilit"
        case .auto: return "Akıllı Otomatik"
        }
    }

    var displayBadge: String {
        switch self {
        case .locked: return "🔒 Kilitli"
        case .lockedWithFallback: return "🔒+ Yedekli"
        case .auto: return "⚡ Otomatik"
        }
    }

    var shortIcon: String {
        switch self {
        case .locked: return "🔒"
        case .lockedWithFallback: return "🔒+"
        case .auto: return "⚡"
        }
    }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? "lockedWithFallback"
        self = ModelSelectionMode(rawValue: raw) ?? .lockedWithFallback
    }
}

struct ProviderCapabilities: Codable, Hashable, Sendable {
    var supportsExplicitCacheControl: Bool
    var supportsImplicitCaching: Bool
    var supportsNativeTools: Bool
    var supportsParallelToolCalls: Bool
    var supportsReasoningParam: Bool
    var supportsServerWebSearch: Bool
    var supportsURLContext: Bool
    var supportsVision: Bool
    var supportsNativePDF: Bool
    var supportsZDR: Bool

    static func defaults(for kind: ProviderKind, baseURL: String = "") -> ProviderCapabilities {
        let lowerURL = baseURL.lowercased()
        let isAnthropicEndpoint = kind == .claude || lowerURL.contains("api.anthropic.com")
        let isGeminiEndpoint = kind == .gemini || lowerURL.contains("generativelanguage.googleapis.com")
        let isOpenAIEndpoint = kind == .openai || lowerURL.contains("api.openai.com")

        if isAnthropicEndpoint {
            return ProviderCapabilities(
                supportsExplicitCacheControl: true,
                supportsImplicitCaching: false,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: true,
                supportsServerWebSearch: true,
                supportsURLContext: true,
                supportsVision: true,
                supportsNativePDF: true,
                supportsZDR: false
            )
        }
        if isGeminiEndpoint {
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: true,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: true,
                supportsServerWebSearch: true,
                supportsURLContext: true,
                supportsVision: true,
                supportsNativePDF: true,
                supportsZDR: false
            )
        }
        if isOpenAIEndpoint {
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: true,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: true,
                supportsServerWebSearch: true,
                supportsURLContext: false,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: true
            )
        }
        switch kind {
        case .antigravityCLI:
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: true,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: true,
                supportsServerWebSearch: true,
                supportsURLContext: true,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: false
            )
        case .openRouter:
            return ProviderCapabilities(
                supportsExplicitCacheControl: true,
                supportsImplicitCaching: true,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: true,
                supportsServerWebSearch: true,
                supportsURLContext: false,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: true
            )
        case .kilo:
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: true,
                supportsNativeTools: true,
                supportsParallelToolCalls: false,
                supportsReasoningParam: true,
                supportsServerWebSearch: false,
                supportsURLContext: false,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: false
            )
        case .evren:
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: false,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: true,
                supportsServerWebSearch: false,
                supportsURLContext: false,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: false
            )
        case .opencodeZen, .routeway:
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: true,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: true,
                supportsServerWebSearch: false,
                supportsURLContext: false,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: false
            )
        case .pollinations, .ovhcloud:
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: false,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: false,
                supportsServerWebSearch: false,
                supportsURLContext: false,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: false
            )
        case .mistral, .cloudflare:
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: false,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: false,
                supportsServerWebSearch: false,
                supportsURLContext: false,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: false
            )
        case .zai:
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: false,
                supportsNativeTools: true,
                supportsParallelToolCalls: false,
                supportsReasoningParam: false,
                supportsServerWebSearch: false,
                supportsURLContext: false,
                supportsVision: true,
                supportsNativePDF: false,
                supportsZDR: false
            )
        case .groq, .nvidia, .cohere, .sambanova, .cerebras, .huggingface, .custom, .claude, .openai, .gemini:
            return ProviderCapabilities(
                supportsExplicitCacheControl: false,
                supportsImplicitCaching: false,
                supportsNativeTools: true,
                supportsParallelToolCalls: true,
                supportsReasoningParam: false,
                supportsServerWebSearch: false,
                supportsURLContext: false,
                supportsVision: false,
                supportsNativePDF: false,
                supportsZDR: false
            )
        }
    }
}

struct OpaqueReasoningState: Codable, Hashable, Sendable {
    let providerKind: ProviderKind
    let anthropicSignature: String?
    let openAIEncryptedItem: String?
    let geminiThoughtSignature: String?

    init(
        providerKind: ProviderKind,
        anthropicSignature: String? = nil,
        openAIEncryptedItem: String? = nil,
        geminiThoughtSignature: String? = nil
    ) {
        self.providerKind = providerKind
        self.anthropicSignature = anthropicSignature
        self.openAIEncryptedItem = openAIEncryptedItem
        self.geminiThoughtSignature = geminiThoughtSignature
    }

    var isEmpty: Bool {
        (anthropicSignature?.isEmpty ?? true)
            && (openAIEncryptedItem?.isEmpty ?? true)
            && (geminiThoughtSignature?.isEmpty ?? true)
    }
}

struct BudgetPolicy: Codable, Hashable, Sendable {
    var maxTaskUSD: Double = 0.0
    var maxDailyUSD: Double = 0.0
    var maxTokensPerTask: Int = 0
    var maxTurnsPerTask: Int = 0
    var enableZDR: Bool = false

    enum CodingKeys: String, CodingKey {
        case maxTaskUSD, maxDailyUSD, maxTokensPerTask, maxTurnsPerTask, enableZDR
    }

    init(
        maxTaskUSD: Double = 0.0,
        maxDailyUSD: Double = 0.0,
        maxTokensPerTask: Int = 0,
        maxTurnsPerTask: Int = 0,
        enableZDR: Bool = false
    ) {
        self.maxTaskUSD = maxTaskUSD
        self.maxDailyUSD = maxDailyUSD
        self.maxTokensPerTask = maxTokensPerTask
        self.maxTurnsPerTask = maxTurnsPerTask
        self.enableZDR = enableZDR
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.maxTaskUSD = max(0.0, (try? c.decodeIfPresent(Double.self, forKey: .maxTaskUSD)) ?? 0.0)
        self.maxDailyUSD = max(0.0, (try? c.decodeIfPresent(Double.self, forKey: .maxDailyUSD)) ?? 0.0)
        self.maxTokensPerTask = max(0, (try? c.decodeIfPresent(Int.self, forKey: .maxTokensPerTask)) ?? 0)
        self.maxTurnsPerTask = max(0, (try? c.decodeIfPresent(Int.self, forKey: .maxTurnsPerTask)) ?? 0)
        self.enableZDR = (try? c.decodeIfPresent(Bool.self, forKey: .enableZDR)) ?? false
    }
}

enum AuthHeaderStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case bearer, xApiKey, bearerAndXApiKey, none
    var id: String { rawValue }

    var label: String {
        switch self {
        case .bearer: return "Authorization: Bearer"
        case .xApiKey: return "X-API-Key"
        case .bearerAndXApiKey: return "Bearer + X-API-Key (EVREN)"
        case .none: return "Anahtarsız (Public / Yerel)"
        }
    }
}

struct ProviderHealthStatus: Identifiable, Codable, Hashable, Sendable {
    var id: UUID { providerId }
    var providerId: UUID
    var isOnline: Bool = true
    var latencyMs: Int = 0
    var lastChecked: Date = Date()
    var statusMessage: String = "Bağlantı kontrol edilmedi"
}

struct APIProviderConfig: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var kind: ProviderKind
    var baseURL: String
    var apiKey: String = ""
    var authStyle: AuthHeaderStyle = .bearer
    var models: [String] = []
    var defaultModel: String = ""
    var isEnabled: Bool = true
    var evrenTermsAcceptedVersion: String? = nil
    var lastQuotaSummary: String? = nil
    var fallbackProviderId: UUID? = nil
    var capabilities: ProviderCapabilities = ProviderCapabilities.defaults(for: .custom)

    var normalizedBaseURL: String {
        var t = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.count > 1 && t.hasSuffix("/") { t.removeLast() }
        return t == "/" ? "" : t
    }

    static func resolveAntigravityCLIPath(hint: String = "") -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let rawTrimmed = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedHint: String? = {
            guard !rawTrimmed.isEmpty else { return nil }
            if rawTrimmed == "~" { return home }
            if rawTrimmed.hasPrefix("~/") {
                return home + String(rawTrimmed.dropFirst())
            }
            return rawTrimmed
        }()
        let candidates = [
            expandedHint,
            home + "/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy"
        ].compactMap { $0 }
        return candidates.first { path in
            var isDir: ObjCBool = false
            return path.hasPrefix("/")
                && fm.fileExists(atPath: path, isDirectory: &isDir)
                && !isDir.boolValue
                && fm.isExecutableFile(atPath: path)
        }
    }

    var isConfigured: Bool {
        if kind == .antigravityCLI {
            return Self.resolveAntigravityCLIPath(hint: normalizedBaseURL) != nil
        }
        let cleaned = normalizedBaseURL
        let lowCleaned = cleaned.lowercased()
        guard !cleaned.isEmpty,
              !lowCleaned.contains("{account_id}"),
              !cleaned.contains("{"),
              !cleaned.contains("}"),
              let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        if authStyle == .none {
            return true
        }
        return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case id, name, kind, baseURL, apiKey, authStyle, models, defaultModel, isEnabled, evrenTermsAcceptedVersion, lastQuotaSummary, fallbackProviderId, capabilities
    }

    init(
        id: UUID = UUID(),
        name: String,
        kind: ProviderKind,
        baseURL: String,
        apiKey: String = "",
        authStyle: AuthHeaderStyle = .bearer,
        models: [String] = [],
        defaultModel: String = "",
        isEnabled: Bool = true,
        evrenTermsAcceptedVersion: String? = nil,
        lastQuotaSummary: String? = nil,
        fallbackProviderId: UUID? = nil,
        capabilities: ProviderCapabilities? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.authStyle = authStyle
        self.models = models
        self.defaultModel = defaultModel
        self.isEnabled = isEnabled
        self.evrenTermsAcceptedVersion = evrenTermsAcceptedVersion
        self.lastQuotaSummary = lastQuotaSummary
        self.fallbackProviderId = fallbackProviderId
        self.capabilities = capabilities ?? ProviderCapabilities.defaults(for: kind, baseURL: baseURL)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "API Sağlayıcısı"
        let decodedKind = (try? c.decodeIfPresent(ProviderKind.self, forKey: .kind)) ?? .custom
        let decodedBaseURL = (try? c.decodeIfPresent(String.self, forKey: .baseURL)) ?? ""
        self.id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = decodedName
        self.kind = decodedKind
        self.baseURL = decodedBaseURL
        self.apiKey = (try? c.decodeIfPresent(String.self, forKey: .apiKey)) ?? ""
        self.authStyle = (try? c.decodeIfPresent(AuthHeaderStyle.self, forKey: .authStyle)) ?? .bearer
        self.models = (try? c.decodeIfPresent(LossyDecodableArray<String>.self, forKey: .models))?.elements ?? []
        self.defaultModel = (try? c.decodeIfPresent(String.self, forKey: .defaultModel)) ?? ""
        self.isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
        self.evrenTermsAcceptedVersion = try? c.decodeIfPresent(String.self, forKey: .evrenTermsAcceptedVersion)
        self.lastQuotaSummary = try? c.decodeIfPresent(String.self, forKey: .lastQuotaSummary)
        self.fallbackProviderId = try? c.decodeIfPresent(UUID.self, forKey: .fallbackProviderId)
        self.capabilities = (try? c.decodeIfPresent(ProviderCapabilities.self, forKey: .capabilities))
            ?? ProviderCapabilities.defaults(for: decodedKind, baseURL: decodedBaseURL)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(kind, forKey: .kind)
        try c.encode(baseURL, forKey: .baseURL)
        // ConfigStore scrubs apiKey before writing config-v4.json when KeychainStore persists it.
        try c.encode(apiKey, forKey: .apiKey)
        try c.encode(authStyle, forKey: .authStyle)
        try c.encode(models, forKey: .models)
        try c.encode(defaultModel, forKey: .defaultModel)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encodeIfPresent(evrenTermsAcceptedVersion, forKey: .evrenTermsAcceptedVersion)
        try c.encodeIfPresent(lastQuotaSummary, forKey: .lastQuotaSummary)
        try c.encodeIfPresent(fallbackProviderId, forKey: .fallbackProviderId)
        try c.encode(capabilities, forKey: .capabilities)
    }

    static func presetProvider(for kind: ProviderKind, apiKey: String = "") -> APIProviderConfig {
        switch kind {
        case .claude:
            return APIProviderConfig(
                name: "Claude (Anthropic)",
                kind: .claude,
                baseURL: "https://api.anthropic.com/v1",
                apiKey: apiKey,
                authStyle: .xApiKey,
                models: ["claude-sonnet-4-6", "claude-opus-4-6", "claude-haiku-4-5"],
                defaultModel: "claude-sonnet-4-6"
            )
        case .openai:
            return APIProviderConfig(
                name: "OpenAI",
                kind: .openai,
                baseURL: "https://api.openai.com/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: ["gpt-5.4", "gpt-5.4-mini", "o4-mini"],
                defaultModel: "gpt-5.4"
            )
        case .gemini:
            return APIProviderConfig(
                name: "Google AI Studio (Gemini)",
                kind: .gemini,
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                apiKey: apiKey,
                authStyle: .xApiKey,
                models: ["gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-2.5-pro", "gemma-3-27b-it"],
                defaultModel: "gemini-2.5-flash"
            )
        case .openRouter:
            return APIProviderConfig(
                name: "OpenRouter",
                kind: .openRouter,
                baseURL: "https://openrouter.ai/api/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: [
                    "openrouter/free",
                    "google/gemma-4-31b-it:free",
                    "google/gemma-4-26b-a4b-it:free",
                    "nvidia/nemotron-3-ultra-550b-a55b:free",
                    "nvidia/nemotron-3.5-super-vl:free",
                    "nvidia/nemotron-3.5-lightning:free",
                    "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free",
                    "baidu/ernie-5.5-flash-preview:free",
                    "recursive/flint-v1.1:free",
                    "scaledown/toolcall:free",
                    "liquid/lfm-3-1.7b:free",
                    "particle-ai/particle-1:free"
                ],
                defaultModel: "openrouter/free"
            )
        case .kilo:
            return APIProviderConfig(
                name: "Kilo Gateway",
                kind: .kilo,
                baseURL: "https://api.kilo.ai/api/gateway",
                apiKey: apiKey,
                authStyle: .bearer,
                models: [
                    "kilo-auto/free",
                    "nvidia/nemotron-3.5-super-vl:free",
                    "nvidia/nemotron-3-ultra-550b-a55b:free",
                    "nvidia/nemotron-3.5-lightning:free",
                    "baidu/ernie-5.5-flash-preview:free",
                    "recursive/flint-v1.1:free",
                    "scaledown/toolcall:free",
                    "openrouter/free"
                ],
                defaultModel: "kilo-auto/free"
            )
        case .opencodeZen:
            return APIProviderConfig(
                name: "OpenCode Zen",
                kind: .opencodeZen,
                baseURL: "https://opencode.ai/zen/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: [
                    "deepseek-v4.1-flash-free",
                    "mimo-v2.6-flash-free",
                    "big-pickle",
                    "nemotron-3.5-lightning-free",
                    "nemotron-3.5-super-vl-free",
                    "flint-40b-free",
                    "hy4-flash-free"
                ],
                defaultModel: "deepseek-v4.1-flash-free"
            )
        case .routeway:
            return APIProviderConfig(
                name: "Routeway",
                kind: .routeway,
                baseURL: "https://api.routeway.ai/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: [
                    "gemma-4-26b-a4b-it-chimerax:free",
                    "gemma-4-26b-a4b-it-darksoul:free",
                    "gemma-4-26b-a4b-it-luminous:free",
                    "gemma-4-26b-a4b-it-moonlight:free"
                ],
                defaultModel: "gemma-4-26b-a4b-it-chimerax:free"
            )
        case .pollinations:
            let useUnifiedGen = !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return APIProviderConfig(
                name: "Pollinations AI",
                kind: .pollinations,
                baseURL: useUnifiedGen ? "https://gen.pollinations.ai/v1" : "https://text.pollinations.ai/openai",
                apiKey: apiKey,
                authStyle: useUnifiedGen ? .bearer : .none,
                models: useUnifiedGen
                    ? ["openai/gpt-5.4-nano", "google/gemma-4-31b-it:turbo", "tencent/hy4-flash", "openai-fast"]
                    : ["openai-fast"],
                defaultModel: useUnifiedGen ? "openai/gpt-5.4-nano" : "openai-fast"
            )
        case .ovhcloud:
            return APIProviderConfig(
                name: "OVHcloud AI Endpoints",
                kind: .ovhcloud,
                baseURL: "https://oai.endpoints.kepler.ai.cloud.ovh.net/v1",
                apiKey: apiKey,
                authStyle: .none,
                models: [
                    "Mistral-Small-3.2-24B-Instruct-2506",
                    "DeepSeek-V4.1-Flash-1017",
                    "Qwen3.6-27B",
                    "qwen3.6-35b-a3b",
                    "gpt-oss-120b",
                    "Meta-Llama-3_3-70B-Instruct",
                    "Qwen2.5-VL-72B-Instruct",
                    "qwen3-vl-30b-a3b"
                ],
                defaultModel: "Mistral-Small-3.2-24B-Instruct-2506"
            )
        case .evren:
            return APIProviderConfig(
                name: "EVREN (SAYZEK)",
                kind: .evren,
                baseURL: "https://evren-llmapi.ssyz.org.tr/v1",
                apiKey: apiKey,
                authStyle: .bearerAndXApiKey,
                models: ["deepseek-v4.1-flash", "qwen3.8-flash-next", "gemma-4-31b", "glm-5.3", "qwen3-vl-30b"],
                defaultModel: "deepseek-v4.1-flash"
            )
        case .groq:
            return APIProviderConfig(
                name: "Groq Cloud",
                kind: .groq,
                baseURL: "https://api.groq.com/openai/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: ["llama-3.3-70b-versatile", "qwen/qwen3-32b", "openai/gpt-oss-120b", "llama-3.1-8b-instant"],
                defaultModel: "llama-3.3-70b-versatile"
            )
        case .nvidia:
            return APIProviderConfig(
                name: "NVIDIA NIM",
                kind: .nvidia,
                baseURL: "https://integrate.api.nvidia.com/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: [
                    "deepseek-ai/deepseek-v3.2",
                    "qwen/qwen3-coder-480b-a35b-instruct",
                    "deepseek-ai/deepseek-r1",
                    "nvidia/llama-3.3-nemotron-super-49b-v1.5",
                    "meta/llama-3.3-70b-instruct"
                ],
                defaultModel: "deepseek-ai/deepseek-v3.2"
            )
        case .mistral:
            return APIProviderConfig(
                name: "Mistral (La Plateforme)",
                kind: .mistral,
                baseURL: "https://api.mistral.ai/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: ["mistral-small-latest", "codestral-latest", "devstral-small-latest", "mistral-large-latest", "pixtral-large-latest"],
                defaultModel: "mistral-small-latest"
            )
        case .cloudflare:
            return APIProviderConfig(
                name: "Cloudflare Workers AI",
                kind: .cloudflare,
                baseURL: "https://api.cloudflare.com/client/v4/accounts/{ACCOUNT_ID}/ai/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: [
                    "@cf/qwen/qwen2.5-coder-32b-instruct",
                    "@cf/meta/llama-3.3-70b-instruct-fp8-fast",
                    "@cf/deepseek-ai/deepseek-r1-distill-qwen-32b",
                    "@cf/mistralai/mistral-small-3.1-24b-instruct",
                    "@cf/meta/llama-3.1-8b-instruct-fast"
                ],
                defaultModel: "@cf/qwen/qwen2.5-coder-32b-instruct"
            )
        case .zai:
            return APIProviderConfig(
                name: "Z.ai (Zhipu AI)",
                kind: .zai,
                baseURL: "https://api.z.ai/api/paas/v4",
                apiKey: apiKey,
                authStyle: .bearer,
                models: ["glm-4.7-flash", "glm-4.6v-flash", "glm-4.5-flash"],
                defaultModel: "glm-4.7-flash"
            )
        case .cohere:
            return APIProviderConfig(
                name: "Cohere",
                kind: .cohere,
                baseURL: "https://api.cohere.ai/compatibility/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: ["command-a-03-2025", "command-r-plus-08-2024", "command-r7b-12-2024", "c4ai-aya-expanse-32b"],
                defaultModel: "command-a-03-2025"
            )
        case .sambanova:
            return APIProviderConfig(
                name: "SambaNova Cloud",
                kind: .sambanova,
                baseURL: "https://api.sambanova.ai/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: ["DeepSeek-V3-0324", "DeepSeek-R1-0528", "Meta-Llama-3.3-70B-Instruct", "Qwen3-32B"],
                defaultModel: "DeepSeek-V3-0324"
            )
        case .cerebras:
            return APIProviderConfig(
                name: "Cerebras Inference",
                kind: .cerebras,
                baseURL: "https://api.cerebras.ai/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: ["qwen-3-32b", "llama-3.3-70b", "gpt-oss-120b", "llama3.1-8b"],
                defaultModel: "qwen-3-32b"
            )
        case .huggingface:
            return APIProviderConfig(
                name: "Hugging Face Inference",
                kind: .huggingface,
                baseURL: "https://router.huggingface.co/v1",
                apiKey: apiKey,
                authStyle: .bearer,
                models: ["Qwen/Qwen2.5-Coder-32B-Instruct", "Qwen/Qwen3-32B", "meta-llama/Llama-3.3-70B-Instruct", "deepseek-ai/DeepSeek-R1"],
                defaultModel: "Qwen/Qwen2.5-Coder-32B-Instruct"
            )
        case .antigravityCLI:
            return APIProviderConfig(
                name: "Antigravity CLI (Gemini 4 Hydrogen)",
                kind: .antigravityCLI,
                baseURL: resolveAntigravityCLIPath() ?? "~/.local/bin/agy",
                apiKey: "",
                authStyle: .none,
                models: ["gemini-4-hydrogen-medium", "gemini-4-hydrogen-high", "gemini-3.8-flash-high", "claude-sonnet-4-6"],
                defaultModel: "gemini-4-hydrogen-medium"
            )
        case .custom:
            return APIProviderConfig(
                name: "Özel OpenAI-Uyumlu API",
                kind: .custom,
                baseURL: "https://api.example.com/v1",
                apiKey: apiKey,
                authStyle: .bearer
            )
        }
    }

    /// Deduplicates `models` while preserving display order (prevents SwiftUI ForEach/Picker duplicate-ID warnings).
    var uniqueModels: [String] {
        var seen = Set<String>()
        return models.filter { seen.insert($0).inserted }
    }

    static func defaultProviders() -> [APIProviderConfig] {
        let antigravityId = UUID(uuidString: "66666666-6666-6666-6666-666666666666") ?? UUID()
        let evrenId = UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID()
        let kiloId = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
        let openRouterId = UUID(uuidString: "33333333-3333-3333-3333-333333333333") ?? UUID()
        let groqId = UUID(uuidString: "55555555-5555-5555-5555-555555555555") ?? UUID()

        return [
            APIProviderConfig(
                id: antigravityId,
                name: "Antigravity CLI (Gemini 4 Hydrogen)",
                kind: .antigravityCLI,
                baseURL: resolveAntigravityCLIPath() ?? (FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin/agy"),
                authStyle: .none,
                models: [
                    "gemini-4-hydrogen-xhigh",
                    "gemini-4-hydrogen-high",
                    "gemini-4-hydrogen-medium",
                    "gemini-4-hydrogen-low",
                    "gemini-3.8-flash-high",
                    "gemini-3.8-flash-medium",
                    "gemini-3.8-flash-low",
                    "claude-sonnet-4-6",
                    "claude-opus-4-6-thinking",
                    "gpt-oss-120b-medium"
                ],
                defaultModel: "gemini-4-hydrogen-medium",
                isEnabled: true,
                fallbackProviderId: evrenId
            ),
            APIProviderConfig(
                id: evrenId,
                name: "EVREN (SAYZEK)",
                kind: .evren,
                baseURL: "https://evren-llmapi.ssyz.org.tr/v1",
                apiKey: ProcessInfo.processInfo.environment["CLAWOFFICE_EVREN_API_KEY"] ?? "",
                authStyle: .bearerAndXApiKey,
                models: [
                    "deepseek-v4.1-flash",
                    "qwen3.8-flash-next",
                    "gemma-4-31b",
                    "glm-5.3",
                    "qwen3-vl-30b"
                ],
                defaultModel: "deepseek-v4.1-flash",
                fallbackProviderId: kiloId
            ),
            APIProviderConfig(
                id: kiloId,
                name: "Kilo Gateway",
                kind: .kilo,
                baseURL: "https://api.kilo.ai/api/gateway",
                authStyle: .bearer,
                models: [
                    "kilo-auto/free",
                    "nvidia/nemotron-3.5-super-vl:free",
                    "nvidia/nemotron-3.5-lightning:free",
                    "nvidia/nemotron-3-ultra-550b-a55b:free",
                    "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free",
                    "baidu/ernie-5.5-flash-preview:free",
                    "liquid/lfm-3-1.7b:free",
                    "particle-ai/particle-1:free",
                    "recursive/flint-v1.1:free",
                    "scaledown/toolcall:free",
                    "openrouter/free",
                    "kilo/auto",
                    "anthropic/claude-opus-5.5",
                    "anthropic/claude-sonnet-5.5",
                    "openai/gpt-6.2-sol"
                ],
                defaultModel: "kilo-auto/free",
                fallbackProviderId: evrenId
            ),
            APIProviderConfig(
                id: openRouterId,
                name: "OpenRouter",
                kind: .openRouter,
                baseURL: "https://openrouter.ai/api/v1",
                authStyle: .bearer,
                models: [
                    "openrouter/free",
                    "google/gemini-4-hydrogen",
                    "google/gemini-4-neon",
                    "google/gemini-4-carbon",
                    "google/gemma-4-31b-it:free",
                    "google/gemma-4-26b-a4b-it:free",
                    "nvidia/nemotron-3-ultra-550b-a55b:free",
                    "nvidia/nemotron-3.5-lightning:free",
                    "nvidia/nemotron-3.5-super-vl:free",
                    "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free",
                    "baidu/ernie-5.5-flash-preview:free",
                    "liquid/lfm-3-1.7b:free",
                    "particle-ai/particle-1:free",
                    "recursive/flint-v1.1:free",
                    "scaledown/toolcall:free",
                    "openrouter/auto"
                ],
                defaultModel: "openrouter/free",
                fallbackProviderId: evrenId
            ),
            APIProviderConfig(
                id: groqId,
                name: "Groq",
                kind: .groq,
                baseURL: "https://api.groq.com/openai/v1",
                authStyle: .bearer,
                models: [
                    "llama-3.3-70b-versatile",
                    "qwen/qwen3-32b",
                    "openai/gpt-oss-120b",
                    "llama-3.1-8b-instant",
                    "mixtral-8x7b-32768",
                    "gemma2-9b-it",
                    "deepseek-r1-distill-llama-70b"
                ],
                defaultModel: "llama-3.3-70b-versatile",
                fallbackProviderId: evrenId
            )
        ]
    }
}

// MARK: - Caveman Compression Mode (v3.1 ASD-STE100)

enum CavemanMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off = "Kapalı"
    case lite = "Lite (-35%)"
    case full = "Full (-65%)"
    case ultra = "Ultra (-80%)"

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        if let exact = CavemanMode(rawValue: raw) {
            self = exact
            return
        }
        switch raw.lowercased() {
        case "off": self = .off
        case "lite": self = .lite
        case "full": self = .full
        case "ultra": self = .ultra
        default: self = .off
        }
    }

    var systemDirective: String {
        switch self {
        case .off:
            return ""
        case .lite:
            return """
            [CAVEMAN MODE: LITE]
            Respond with zero filler, greetings, hedging, or closers. Answer first, then brief reason, then next step.
            Keep code blocks, file paths, commands, tool tags, numbers, and negations (not/never/no/değil/asla) 100% verbatim.
            Keep the user's language (Turkish/English). Compress style only, never meaning.
            """
        case .full:
            return """
            [CAVEMAN MODE: FULL — ASD-STE100 + TERSE]
            Pattern: [thing] [action] [reason]. [next step].
            Rules:
            1. Zero ceremony: no greetings, no "Sure", no recap, no closers.
            2. One idea per sentence, max 20 words, active voice.
            3. Never drop negations (not/never/no/only/değil/yok/asla). Numbers exact.
            4. Payload verbatim: code blocks, tool tags, paths, commands, API names, errors untouched.
            5. Keep user's language; preserve Turkish grammar markers while removing politeness filler.
            6. Use full sentences ONLY for security warnings or irreversible destructive actions.
            """
        case .ultra:
            return """
            [CAVEMAN MODE: ULTRA]
            Maximum token compression. One line per fact. Strip filler completely.
            Keep code, commands, tool tags, paths, errors, numbers, and negations 100% verbatim.
            Preserve user's language. Full sentences ONLY for security/destructive warnings.
            """
        }
    }

    var savingsFactor: Double {
        switch self {
        case .off: return 0.0
        case .lite: return 0.35
        case .full: return 0.65
        case .ultra: return 0.80
        }
    }
}

// MARK: - OpenClaw Skills & Graphify

struct AgentSkill: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var description: String
    var body: String
    var sourcePath: String
    var isEnabled: Bool
    var triggers: [String]
    var license: String? = nil
    var compatibility: String? = nil
    var allowedTools: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, name, description, body, sourcePath, isEnabled, triggers, license, compatibility, allowedTools
    }

    init(
        id: String,
        name: String,
        description: String,
        body: String,
        sourcePath: String,
        isEnabled: Bool,
        triggers: [String],
        license: String? = nil,
        compatibility: String? = nil,
        allowedTools: [String] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.body = body
        self.sourcePath = sourcePath
        self.isEnabled = isEnabled
        self.triggers = triggers
        self.license = license
        self.compatibility = compatibility
        self.allowedTools = allowedTools
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? self.id
        self.description = (try? c.decodeIfPresent(String.self, forKey: .description)) ?? ""
        self.body = (try? c.decodeIfPresent(String.self, forKey: .body)) ?? ""
        self.sourcePath = (try? c.decodeIfPresent(String.self, forKey: .sourcePath)) ?? ""
        self.isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? false
        self.triggers = (try? c.decodeIfPresent([String].self, forKey: .triggers)) ?? []
        self.license = try? c.decodeIfPresent(String.self, forKey: .license)
        self.compatibility = try? c.decodeIfPresent(String.self, forKey: .compatibility)
        self.allowedTools = (try? c.decodeIfPresent([String].self, forKey: .allowedTools)) ?? []
    }
}

// MARK: - Service Connectors, MCP & GitHub Ecosystem

enum ConnectorTransport: String, Codable, CaseIterable, Sendable {
    case restAPI = "REST API"
    case mcpHTTP = "MCP (HTTP)"
    case mcpStdio = "MCP (stdio)"
    case cliBridge = "CLI Köprüsü"
    case browserFlow = "Browser Akışı"

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        if let exact = ConnectorTransport(rawValue: raw) {
            self = exact
            return
        }
        switch raw.lowercased() {
        case "rest", "rest_api", "http": self = .restAPI
        case "mcp_http", "streamable_http", "sse": self = .mcpHTTP
        case "mcp_stdio", "stdio", "mcp": self = .mcpStdio
        case "cli", "cli_bridge": self = .cliBridge
        case "browser", "web": self = .browserFlow
        default: self = .restAPI
        }
    }
}

enum ConnectorAuthType: String, Codable, CaseIterable, Sendable {
    case none = "Kimliksiz"
    case bearerToken = "Bearer Token"
    case apiKeyHeader = "Özel API Başlığı"
    case basicAuth = "Basic Auth"
    case oauthBrowser = "Browser OAuth"
    case envVar = "Ortam Değişkeni"

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        if let exact = ConnectorAuthType(rawValue: raw) {
            self = exact
            return
        }
        switch raw.lowercased() {
        case "bearer", "bearer_token", "token": self = .bearerToken
        case "apikey", "api_key", "header": self = .apiKeyHeader
        case "basic": self = .basicAuth
        case "oauth", "browser": self = .oauthBrowser
        case "env": self = .envVar
        default: self = .none
        }
    }
}

struct ConnectorToolSpec: Identifiable, Codable, Hashable, Sendable {
    var id: String { name }
    var name: String
    var description: String
    var inputHint: String

    init(name: String, description: String, inputHint: String = "") {
        self.name = name
        self.description = description
        self.inputHint = inputHint
    }
}

struct ServiceConnector: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var slug: String
    var name: String
    var category: String
    var description: String
    var transport: ConnectorTransport
    var endpointOrCommand: String
    var arguments: [String]
    var authType: ConnectorAuthType
    var authHeaderName: String
    var secretEnvName: String
    var apiKey: String
    var sourceRepoURL: String
    var docsURL: String
    var isEnabled: Bool
    var isVerifiedReady: Bool
    var discoveredTools: [ConnectorToolSpec]
    var lastStatusMessage: String
    var lastCheckedAt: Date?

    var keychainAccountKey: String {
        "connector:\(id.uuidString)"
    }

    var requiresSecret: Bool {
        authType == .bearerToken || authType == .apiKeyHeader || authType == .basicAuth || authType == .envVar
    }

    var hasCredentialOrNoAuth: Bool {
        !requiresSecret || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(
        id: UUID = UUID(),
        slug: String,
        name: String,
        category: String = "Bulut & Web",
        description: String,
        transport: ConnectorTransport,
        endpointOrCommand: String,
        arguments: [String] = [],
        authType: ConnectorAuthType = .bearerToken,
        authHeaderName: String = "Authorization",
        secretEnvName: String = "API_TOKEN",
        apiKey: String = "",
        sourceRepoURL: String = "",
        docsURL: String = "",
        isEnabled: Bool = true,
        isVerifiedReady: Bool = false,
        discoveredTools: [ConnectorToolSpec] = [],
        lastStatusMessage: String = "Hazır (Yapılandırılabilir)",
        lastCheckedAt: Date? = nil
    ) {
        self.id = id
        self.slug = slug
        self.name = name
        self.category = category
        self.description = description
        self.transport = transport
        self.endpointOrCommand = endpointOrCommand
        self.arguments = arguments
        self.authType = authType
        self.authHeaderName = authHeaderName
        self.secretEnvName = secretEnvName
        self.apiKey = apiKey
        self.sourceRepoURL = sourceRepoURL
        self.docsURL = docsURL
        self.isEnabled = isEnabled
        self.isVerifiedReady = isVerifiedReady
        self.discoveredTools = discoveredTools
        self.lastStatusMessage = lastStatusMessage
        self.lastCheckedAt = lastCheckedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, slug, name, category, description, transport, endpointOrCommand, arguments, authType, authHeaderName, secretEnvName, apiKey, sourceRepoURL, docsURL, isEnabled, isVerifiedReady, discoveredTools, lastStatusMessage, lastCheckedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.slug = (try? c.decodeIfPresent(String.self, forKey: .slug)) ?? "custom"
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Özel Connector"
        self.category = (try? c.decodeIfPresent(String.self, forKey: .category)) ?? "Bulut & Web"
        self.description = (try? c.decodeIfPresent(String.self, forKey: .description)) ?? ""
        self.transport = (try? c.decodeIfPresent(ConnectorTransport.self, forKey: .transport)) ?? .restAPI
        self.endpointOrCommand = (try? c.decodeIfPresent(String.self, forKey: .endpointOrCommand)) ?? ""
        self.arguments = (try? c.decodeIfPresent(LossyDecodableArray<String>.self, forKey: .arguments))?.elements ?? []
        self.authType = (try? c.decodeIfPresent(ConnectorAuthType.self, forKey: .authType)) ?? .bearerToken
        self.authHeaderName = (try? c.decodeIfPresent(String.self, forKey: .authHeaderName)) ?? "Authorization"
        self.secretEnvName = (try? c.decodeIfPresent(String.self, forKey: .secretEnvName)) ?? "API_TOKEN"
        self.apiKey = (try? c.decodeIfPresent(String.self, forKey: .apiKey)) ?? ""
        self.sourceRepoURL = (try? c.decodeIfPresent(String.self, forKey: .sourceRepoURL)) ?? ""
        self.docsURL = (try? c.decodeIfPresent(String.self, forKey: .docsURL)) ?? ""
        self.isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
        self.isVerifiedReady = (try? c.decodeIfPresent(Bool.self, forKey: .isVerifiedReady)) ?? false
        self.discoveredTools = (try? c.decodeIfPresent(LossyDecodableArray<ConnectorToolSpec>.self, forKey: .discoveredTools))?.elements ?? []
        self.lastStatusMessage = (try? c.decodeIfPresent(String.self, forKey: .lastStatusMessage)) ?? "Hazır (Yapılandırılabilir)"
        self.lastCheckedAt = try? c.decodeIfPresent(Date.self, forKey: .lastCheckedAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(slug, forKey: .slug)
        try c.encode(name, forKey: .name)
        try c.encode(category, forKey: .category)
        try c.encode(description, forKey: .description)
        try c.encode(transport, forKey: .transport)
        try c.encode(endpointOrCommand, forKey: .endpointOrCommand)
        try c.encode(arguments, forKey: .arguments)
        try c.encode(authType, forKey: .authType)
        try c.encode(authHeaderName, forKey: .authHeaderName)
        try c.encode(secretEnvName, forKey: .secretEnvName)
        // Intentionally omit `apiKey` from JSON encoding so connector tokens never leak to disk.
        try c.encode(sourceRepoURL, forKey: .sourceRepoURL)
        try c.encode(docsURL, forKey: .docsURL)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(isVerifiedReady, forKey: .isVerifiedReady)
        try c.encode(discoveredTools, forKey: .discoveredTools)
        try c.encode(lastStatusMessage, forKey: .lastStatusMessage)
        try c.encodeIfPresent(lastCheckedAt, forKey: .lastCheckedAt)
    }

    static func builtInCatalog() -> [ServiceConnector] {
        [
            ServiceConnector(
                id: UUID(uuidString: "71111111-1111-1111-1111-111111111111") ?? UUID(),
                slug: "hostinger",
                name: "Hostinger API Connector",
                category: "Hosting & VPS",
                description: "Hostinger hPanel API: VPS, alan adları, DNS kayıtları, WordPress/hosting siteleri ve faturalandırma yönetimi (API Token ile).",
                transport: .restAPI,
                endpointOrCommand: "https://developers.hostinger.com",
                arguments: [],
                authType: .bearerToken,
                authHeaderName: "Authorization",
                secretEnvName: "HOSTINGER_API_TOKEN",
                sourceRepoURL: "https://github.com/hostinger/api-mcp-server",
                docsURL: "https://developers.hostinger.com",
                isEnabled: true,
                discoveredTools: [
                    ConnectorToolSpec(name: "GET /api/vps/v1/virtual-machines", description: "VPS sunucularını listeler"),
                    ConnectorToolSpec(name: "GET /api/domains/v1/portfolio", description: "Kayıtlı alan adlarını listeler"),
                    ConnectorToolSpec(name: "GET /api/hosting/v1/websites", description: "Hosting web sitelerini listeler"),
                    ConnectorToolSpec(name: "GET /api/dns/v1/zones/{domain}", description: "Alan adı DNS kayıtlarını getirir"),
                    ConnectorToolSpec(name: "GET /api/billing/v1/subscriptions", description: "Aktif abonelik ve hizmetleri listeler")
                ],
                lastStatusMessage: "API Token bekleniyor (hPanel → API) veya Browser OAuth"
            ),
            ServiceConnector(
                id: UUID(uuidString: "72222222-2222-2222-2222-222222222222") ?? UUID(),
                slug: "hostinger-mcp",
                name: "Hostinger Official MCP (HTTP)",
                category: "Hosting & VPS",
                description: "Hostinger resmi uzak MCP sunucusu (Streamable HTTP / Bearer veya @hostinger/mcp). hPanel VPS/DNS/WordPress araçlarını sunar.",
                transport: .mcpHTTP,
                endpointOrCommand: "https://mcp.hostinger.com",
                arguments: [],
                authType: .bearerToken,
                authHeaderName: "Authorization",
                secretEnvName: "HOSTINGER_API_TOKEN",
                sourceRepoURL: "https://github.com/hostinger/api-mcp-server",
                docsURL: "https://github.com/hostinger/api-mcp-server",
                isEnabled: true,
                discoveredTools: [
                    ConnectorToolSpec(name: "tools/list", description: "Uzak Hostinger MCP araç kataloğunu çeker")
                ],
                lastStatusMessage: "Resmi MCP şablonu hazır (API Token ile)"
            ),
            ServiceConnector(
                id: UUID(uuidString: "73333333-3333-3333-3333-333333333333") ?? UUID(),
                slug: "github",
                name: "GitHub Ekosistem & Repo Connector",
                category: "Kod & Kaynak",
                description: "GitHub repoları, SKILL.md, MCP sunucuları, README/dosya inceleme, issue & PR otomasyonu (gh CLI + REST API).",
                transport: .restAPI,
                endpointOrCommand: "https://api.github.com",
                arguments: [],
                authType: .none,
                authHeaderName: "Authorization",
                secretEnvName: "GITHUB_TOKEN",
                sourceRepoURL: "https://github.com/github/github-mcp-server",
                docsURL: "https://docs.github.com/en/rest",
                isEnabled: true,
                isVerifiedReady: true,
                discoveredTools: [
                    ConnectorToolSpec(name: "GET /search/repositories?q={query}", description: "GitHub üzerinde repo/skill/MCP arar"),
                    ConnectorToolSpec(name: "GET /repos/{owner}/{repo}", description: "Repo metadata, yıldız ve lisans bilgisini getirir"),
                    ConnectorToolSpec(name: "GET /user/repos", description: "Kimlik doğrulamalı kullanıcı repolarını listeler")
                ],
                lastStatusMessage: "GitHub REST + yerel gh CLI ile kullanıma hazır"
            ),
            ServiceConnector(
                id: UUID(uuidString: "74444444-4444-4444-4444-444444444444") ?? UUID(),
                slug: "cloudflare",
                name: "Cloudflare API Connector",
                category: "Hosting & DNS",
                description: "Cloudflare Zone, DNS, Workers, Pages ve R2 yönetimi.",
                transport: .restAPI,
                endpointOrCommand: "https://api.cloudflare.com/client/v4",
                arguments: [],
                authType: .bearerToken,
                authHeaderName: "Authorization",
                secretEnvName: "CLOUDFLARE_API_TOKEN",
                sourceRepoURL: "https://github.com/cloudflare/mcp-server-cloudflare",
                docsURL: "https://developers.cloudflare.com/api/",
                isEnabled: true,
                discoveredTools: [
                    ConnectorToolSpec(name: "GET /zones", description: "Cloudflare DNS zone listesini getirir"),
                    ConnectorToolSpec(name: "GET /user/tokens/verify", description: "API token geçerliliğini doğrular")
                ],
                lastStatusMessage: "API Token bekleniyor"
            ),
            ServiceConnector(
                id: UUID(uuidString: "75555555-5555-5555-5555-555555555555") ?? UUID(),
                slug: "swarms-mcp",
                name: "Swarms Runtime Daemon (MCP + HTTP)",
                category: "Orkestrasyon & Swarm",
                description: "Kalıcı yerel kyegomez/swarms servisi (127.0.0.1:8765): HierarchicalSwarm, MixtureOfAgents, DebateWithJudge, Sequential/Concurrent akışları.",
                transport: .mcpHTTP,
                endpointOrCommand: "http://127.0.0.1:8765/mcp",
                arguments: [],
                authType: .none,
                authHeaderName: "Authorization",
                secretEnvName: "SWARMS_AUTH_TOKEN",
                sourceRepoURL: "https://github.com/kyegomez/swarms",
                docsURL: "https://docs.swarms.world",
                isEnabled: true,
                discoveredTools: [
                    ConnectorToolSpec(name: "swarm_status", description: "Swarms daemon çalışma durumu ve sürümünü döndürür"),
                    ConnectorToolSpec(name: "swarm_list_types", description: "Desteklenen 12 Swarms topolojisini listeler"),
                    ConnectorToolSpec(name: "swarm_recent_runs", description: "Aktif ve son Swarms çalıştırmalarını getirir"),
                    ConnectorToolSpec(name: "swarm_run", description: "Çoklu ajan Swarms iş akışı çalıştırır")
                ],
                lastStatusMessage: "Yerel Swarms daemon (127.0.0.1:8765)"
            )
        ]
    }
}

struct GitHubRepoCandidate: Identifiable, Codable, Hashable, Sendable {
    var id: String { fullName }
    var fullName: String
    var description: String
    var htmlURL: String
    var stars: Int
    var updatedAt: String
    var license: String
    var defaultBranch: String
    var hasSkillMD: Bool = false
    var hasMCPHint: Bool = false
    var topics: [String] = []
}

struct GraphNode: Identifiable, Hashable, Sendable {
    var id: String
    var label: String
    var community: Int
    var degree: Int
    var filePath: String
}

struct GraphEdge: Identifiable, Hashable, Sendable {
    var id: String { "\(source)->\(target):\(relation)" }
    var source: String
    var target: String
    var relation: String
}

struct GraphifySnapshot: Sendable {
    var reportMarkdown: String
    var nodes: [GraphNode]
    var edges: [GraphEdge]
    var godNodes: [GraphNode]
    var lastUpdated: Date?
}

// MARK: - Live Inter-Agent Communication & Office Beams

enum DialogueKind: String, Codable, Sendable {
    case social = "Sohbet"
    case debate = "Toplantı"
    case handoff = "Devir"
    case review = "Kod İncelemesi"
    case buildFix = "Otomatik Onarım"
    case retrospective = "Öz-Gelişim"

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = DialogueKind(rawValue: raw) ?? .social
    }
}

struct OfficeDialogueMessage: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var fromAgentId: UUID?
    var fromName: String
    var fromEmoji: String
    var toName: String
    var content: String
    var kind: DialogueKind
    var isZeroToken: Bool = false
}

struct ActiveBeamLink: Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var fromAgentId: UUID
    var toAgentId: UUID
    var label: String
    var accentHex: String
    var createdAt: Date = Date()
}

struct AgentSpeechBubble: Identifiable, Hashable, Sendable {
    let id: UUID = UUID()
    let agentId: UUID
    let toName: String
    let text: String
    let kind: DialogueKind
    let accentHex: String
    let createdAt: Date = Date()
    let expiresAt: Date
}

enum OfficeTaskStatus: String, Codable, CaseIterable, Sendable {
    case pending = "Bekliyor"
    case inProgress = "Sürüyor"
    case done = "Tamamlandı"
    case blocked = "Engelli"

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        if let exact = OfficeTaskStatus(rawValue: raw) {
            self = exact
            return
        }
        switch raw.lowercased() {
        case "inprogress", "in_progress": self = .inProgress
        case "done", "completed": self = .done
        case "blocked": self = .blocked
        default: self = .pending
        }
    }
}

struct OfficePlanTask: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var title: String
    var assigneeName: String = "Atlas"
    var status: OfficeTaskStatus = .pending
    var note: String = ""
    var updatedAt: Date = Date()

    enum CodingKeys: String, CodingKey {
        case id, title, assigneeName, status, note, updatedAt
    }

    init(id: UUID = UUID(), title: String, assigneeName: String = "Atlas", status: OfficeTaskStatus = .pending, note: String = "", updatedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.assigneeName = assigneeName
        self.status = status
        self.note = note
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "Görev"
        self.assigneeName = (try? c.decodeIfPresent(String.self, forKey: .assigneeName)) ?? "Atlas"
        self.status = (try? c.decodeIfPresent(OfficeTaskStatus.self, forKey: .status)) ?? .pending
        self.note = (try? c.decodeIfPresent(String.self, forKey: .note)) ?? ""
        self.updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()
    }
}

// MARK: - Safe Autonomous Project File Edit & Rollback Record

struct FileEditRecord: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var agentName: String
    var relativePath: String
    var backupPath: String
    var wasNewFile: Bool
    var summary: String
    var rolledBack: Bool = false
    var editGroupId: UUID? = nil

    enum CodingKeys: String, CodingKey {
        case id, timestamp, agentName, relativePath, backupPath, wasNewFile, summary, rolledBack, editGroupId
    }

    init(id: UUID = UUID(), timestamp: Date = Date(), agentName: String, relativePath: String, backupPath: String, wasNewFile: Bool, summary: String, rolledBack: Bool = false, editGroupId: UUID? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.agentName = agentName
        self.relativePath = relativePath
        self.backupPath = backupPath
        self.wasNewFile = wasNewFile
        self.summary = summary
        self.rolledBack = rolledBack
        self.editGroupId = editGroupId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.timestamp = (try? c.decodeIfPresent(Date.self, forKey: .timestamp)) ?? Date()
        self.agentName = (try? c.decodeIfPresent(String.self, forKey: .agentName)) ?? "Ajan"
        self.relativePath = (try? c.decodeIfPresent(String.self, forKey: .relativePath)) ?? ""
        self.backupPath = (try? c.decodeIfPresent(String.self, forKey: .backupPath)) ?? ""
        self.wasNewFile = (try? c.decodeIfPresent(Bool.self, forKey: .wasNewFile)) ?? false
        self.summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        self.rolledBack = (try? c.decodeIfPresent(Bool.self, forKey: .rolledBack)) ?? false
        self.editGroupId = try? c.decodeIfPresent(UUID.self, forKey: .editGroupId)
    }
}

// MARK: - Agents & Office State

struct Point2D: Codable, Hashable, Sendable {
    var x: Double
    var y: Double
}

/// 60 FPS yürüyüş kinematiği: kavisli doğal rota, hızlanma/yavaşlama adım şiddeti ve yön değiştirmede sıfır geriye kayma
struct AgentWalkMotion: Equatable, Sendable {
    let from: Point2D
    let to: Point2D
    let startedAt: Date
    let duration: TimeInterval
    let arcBend: Double

    func sample(at now: Date) -> (point: Point2D, progress: Double, strideIntensity: Double) {
        let safeDur = max(0.12, duration)
        let rawT = min(1.0, max(0.0, now.timeIntervalSince(startedAt) / safeDur))
        // Cubic ease-in-out: yumuşak kalkış ve zarif duruş
        let eased = rawT < 0.5
            ? 4.0 * rawT * rawT * rawT
            : 1.0 - pow(-2.0 * rawT + 2.0, 3.0) / 2.0

        let dx = to.x - from.x
        let dy = to.y - from.y
        let dist = max(0.0001, hypot(dx, dy))
        // Yürüyüş rotasına dik hafif organik kavis
        let nx = -dy / dist
        let ny = dx / dist
        let curve = sin(eased * .pi) * arcBend

        let x = min(0.90, max(0.08, from.x + dx * eased + nx * curve))
        let y = min(0.86, max(0.14, from.y + dy * eased + ny * curve))

        // Kalkış ve varışta adım genliğini yumuşakça artır/azalt
        let strideIntensity = rawT >= 1.0 ? 0.0 : min(1.0, max(0.18, sin(rawT * .pi) * 1.35))
        return (Point2D(x: x, y: y), rawT, strideIntensity)
    }
}

enum OfficeZone: String, Codable, Sendable {
    case desk = "Çalışma Masası"
    case meetingRoom = "Toplantı Odası"
    case coffeeLounge = "Kahve Köşesi"
    case serverRack = "Mac Studio Hub"
    case visitingPeer = "Arkadaşının Masası"

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        if let exact = OfficeZone(rawValue: raw) {
            self = exact
            return
        }
        switch raw.lowercased() {
        case "meetingroom": self = .meetingRoom
        case "coffeelounge": self = .coffeeLounge
        case "serverrack": self = .serverRack
        case "visitingpeer": self = .visitingPeer
        default: self = .desk
        }
    }
}

enum AgentStatus: String, Codable, Sendable {
    case idle = "Hazır"
    case chatting = "Sohbette"
    case thinking = "Düşünüyor"
    case working = "Üretiyor"
    case runningTool = "Araç / Kod"
    case collaborating = "Toplantıda"
    case improving = "Öğreniyor"
    case error = "Hata"

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = AgentStatus(rawValue: raw) ?? .idle
    }

    var isBusy: Bool {
        switch self {
        case .thinking, .working, .runningTool, .collaborating, .improving: return true
        case .idle, .chatting, .error: return false
        }
    }
}

struct ToolCallRecord: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var argument: String
    var output: String = ""
    var succeeded: Bool = true

    enum CodingKeys: String, CodingKey {
        case id, name, argument, output, succeeded
    }

    init(id: UUID = UUID(), name: String, argument: String, output: String = "", succeeded: Bool = true) {
        self.id = id
        self.name = name
        self.argument = argument
        self.output = output
        self.succeeded = succeeded
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "tool"
        self.argument = (try? c.decodeIfPresent(String.self, forKey: .argument)) ?? ""
        self.output = (try? c.decodeIfPresent(String.self, forKey: .output)) ?? ""
        self.succeeded = (try? c.decodeIfPresent(Bool.self, forKey: .succeeded)) ?? true
    }
}

struct ChatAttachment: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var fileName: String
    var mimeType: String
    var localPath: String
    var base64Preview: String? = nil
    var sizeBytes: Int = 0
}

struct ChatMessage: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var role: String
    var content: String
    var reasoning: String? = nil
    var timestamp: Date = Date()
    var modelUsed: String? = nil
    var providerName: String? = nil
    var latencyMs: Int? = nil
    var toolCalls: [ToolCallRecord] = []
    var usedFallback: Bool = false
    var attachments: [ChatAttachment] = []
    var toolCallId: String? = nil
    var toolName: String? = nil
    var opaqueReasoning: OpaqueReasoningState? = nil

    init(
        id: UUID = UUID(),
        role: String,
        content: String,
        reasoning: String? = nil,
        timestamp: Date = Date(),
        modelUsed: String? = nil,
        providerName: String? = nil,
        latencyMs: Int? = nil,
        toolCalls: [ToolCallRecord] = [],
        usedFallback: Bool = false,
        attachments: [ChatAttachment] = [],
        toolCallId: String? = nil,
        toolName: String? = nil,
        opaqueReasoning: OpaqueReasoningState? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.timestamp = timestamp
        self.modelUsed = modelUsed
        self.providerName = providerName
        self.latencyMs = latencyMs
        self.toolCalls = toolCalls
        self.usedFallback = usedFallback
        self.attachments = attachments
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.opaqueReasoning = opaqueReasoning
    }

    enum CodingKeys: String, CodingKey {
        case id, role, content, reasoning, timestamp, modelUsed, providerName, latencyMs, toolCalls, usedFallback, attachments, toolCallId, toolName, opaqueReasoning
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.role = (try? container.decodeIfPresent(String.self, forKey: .role)) ?? "assistant"
        self.content = (try? container.decodeIfPresent(String.self, forKey: .content)) ?? ""
        self.reasoning = try? container.decodeIfPresent(String.self, forKey: .reasoning)
        self.timestamp = (try? container.decodeIfPresent(Date.self, forKey: .timestamp)) ?? Date()
        self.modelUsed = try? container.decodeIfPresent(String.self, forKey: .modelUsed)
        self.providerName = try? container.decodeIfPresent(String.self, forKey: .providerName)
        self.latencyMs = try? container.decodeIfPresent(Int.self, forKey: .latencyMs)
        self.toolCalls = (try? container.decodeIfPresent(LossyDecodableArray<ToolCallRecord>.self, forKey: .toolCalls))?.elements ?? []
        self.usedFallback = (try? container.decodeIfPresent(Bool.self, forKey: .usedFallback)) ?? false
        self.attachments = (try? container.decodeIfPresent(LossyDecodableArray<ChatAttachment>.self, forKey: .attachments))?.elements ?? []
        self.toolCallId = try? container.decodeIfPresent(String.self, forKey: .toolCallId)
        self.toolName = try? container.decodeIfPresent(String.self, forKey: .toolName)
        self.opaqueReasoning = try? container.decodeIfPresent(OpaqueReasoningState.self, forKey: .opaqueReasoning)
    }
}

// MARK: - Dynamic Agent Role Templates

struct AgentRoleTemplate: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var title: String
    var emoji: String
    var accentHex: String
    var prompt: String
    var defaultModelKeyword: String
    var isCustom: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, name, title, emoji, accentHex, prompt, defaultModelKeyword, isCustom
    }

    init(
        id: UUID = UUID(),
        name: String,
        title: String,
        emoji: String,
        accentHex: String,
        prompt: String,
        defaultModelKeyword: String,
        isCustom: Bool = false
    ) {
        self.id = id
        self.name = name
        self.title = title
        self.emoji = emoji
        self.accentHex = accentHex
        self.prompt = prompt
        self.defaultModelKeyword = defaultModelKeyword
        self.isCustom = isCustom
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Uzman"
        self.title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "Yazılım Uzmanı"
        self.emoji = (try? c.decodeIfPresent(String.self, forKey: .emoji)) ?? "🤖"
        self.accentHex = (try? c.decodeIfPresent(String.self, forKey: .accentHex)) ?? "#38BDF8"
        self.prompt = (try? c.decodeIfPresent(String.self, forKey: .prompt)) ?? ""
        self.defaultModelKeyword = (try? c.decodeIfPresent(String.self, forKey: .defaultModelKeyword)) ?? "deepseek"
        self.isCustom = (try? c.decodeIfPresent(Bool.self, forKey: .isCustom)) ?? false
    }

    static func defaultTemplates() -> [AgentRoleTemplate] {
        [
            AgentRoleTemplate(
                name: "Mimar",
                title: "Yazılım Sistem Mimarı & Teknik Lider",
                emoji: "🧠",
                accentHex: "#38BDF8",
                prompt: "Sen kıdemli bir yazılım mimarısın. Projeleri modüler, sürdürülebilir ve performanslı tasarlar, kod tabanını analiz eder ve uygulanabilir kesin mühendislik planları çıkarırsın.",
                defaultModelKeyword: "glm"
            ),
            AgentRoleTemplate(
                name: "Araştırmacı",
                title: "Derin Araştırma & Bilgi Sentez Ajanı",
                emoji: "🔭",
                accentHex: "#60A5FA",
                prompt: "Sen titiz bir AI araştırma ajanısın. Kod tabanını, dökümantasyonları, hafıza indeksini ve web/API kaynaklarını kanıt odaklı tarar, doğrulanmış bulguları sentezlersin.",
                defaultModelKeyword: "qwen"
            ),
            AgentRoleTemplate(
                name: "Kodcu",
                title: "Kıdemli Swift/macOS & Full-Stack Mühendisi",
                emoji: "⚡️",
                accentHex: "#818CF8",
                prompt: "Sen kıdemli bir macOS/iOS (Swift, SwiftUI, AppKit) ve Full-Stack yazılım mühendisisin. Temiz, güvenli, derlenebilir ve SOLID prensiplerine uygun kod üretirsin. Doğrudan dosyalara güvenli kod yazar ve yama uygularsın.",
                defaultModelKeyword: "deepseek"
            ),
            AgentRoleTemplate(
                name: "Denetçi",
                title: "Güvenlik, QA & Kod Denetçisi",
                emoji: "🛡️",
                accentHex: "#2DD4BF",
                prompt: "Sen titiz bir QA ve güvenlik denetçisisin. Kodlardaki race condition, crash riski, bellek sızıntısı ve mimari açıkları yakalarsın. Kodların test ve derleme doğrulamasını sağlarsın.",
                defaultModelKeyword: "glm"
            ),
            AgentRoleTemplate(
                name: "Tasarımcı",
                title: "Apple HIG & macOS/iOS UI/UX Tasarımcısı",
                emoji: "◈",
                accentHex: "#94A3B8",
                prompt: "Sen Apple HIG (Human Interface Guidelines) standartlarında uzmanlaşmış kıdemli bir UI/UX tasarımcısısın. Akıcı, erişilebilir ve estetik SwiftUI bileşenleri tasarlarsın.",
                defaultModelKeyword: "gemma"
            ),
            AgentRoleTemplate(
                name: "DevOps",
                title: "DevOps, Build & CI/CD Uzmanı",
                emoji: "⚙️",
                accentHex: "#64748B",
                prompt: "Sen derleme hatasızlığı, build scriptleri, paketleme, test otomasyonu ve sistem entegrasyonu konusunda uzman bir DevOps mühendisisin. Derleme sorunlarını kökünden çözersin.",
                defaultModelKeyword: "qwen"
            ),
            AgentRoleTemplate(
                name: "Analist",
                title: "Hata Ayıklayıcı & Performans Analisti",
                emoji: "📊",
                accentHex: "#60A5FA",
                prompt: "Sen derinlemesine hata ayıklama (debugging), log analizi, stack trace çözümü ve performans optimizasyonu uzmanısın. Karmaşık bug'ları adım adım izler ve kök sebebi çözersin.",
                defaultModelKeyword: "qwen"
            ),
            AgentRoleTemplate(
                name: "Oyun Tasarımcısı",
                title: "Hit Oyun Stratejisti, Game Feel & UX Tasarımcısı",
                emoji: "🎮",
                accentHex: "#F59E0B",
                prompt: "Sen mobil oyun hit tasarımı uzmanısın. 3 saniyelik anlık tatmin (Game Feel & Juice), sürükleyici core loop, 'Show, Don't Tell' FTUE onboarding, deneme dağılımına dayalı zorluk eğrisi ve Apple ASO optimizasyonu tasarlarsın.",
                defaultModelKeyword: "glm"
            ),
            AgentRoleTemplate(
                name: "Oyun Motoru Uzmanı",
                title: "iOS SpriteKit, RealityKit & Metal 120Hz Geliştiricisi",
                emoji: "🕹️",
                accentHex: "#EC4899",
                prompt: "Sen native iOS oyun mühendisisin. 2D oyunlarda SpriteKit (SKScene + SpriteView HUD), 3D/ECS oyunlarda RealityKit + Metal 3 kullanırsın. Sabit delta-time (dt clamp), ProMotion 120fps, SKTextureAtlas batching, CoreHaptics, AVAudioEngine ses havuzu ve termal korumalı akıcı oyun kodu yazarsın.",
                defaultModelKeyword: "deepseek"
            ),
            AgentRoleTemplate(
                name: "Ekonomi & Monetizasyon",
                title: "Retention, StoreKit 2, GameKit & LiveOps Uzmanı",
                emoji: "💎",
                accentHex: "#10B981",
                prompt: "Sen iOS mobil oyun ekonomisi ve büyüme uzmanısın. Hybrid-casual IAA+IAP dengesi, faucet/sink kaynak dengesi, D1/D7/D30 retention döngüleri, StoreKit 2 (Transaction.updates + JWS doğrulama), GameKit ve App Store Review 2.1/2.3.14 uyumunu sağlarsın.",
                defaultModelKeyword: "qwen"
            ),
            AgentRoleTemplate(
                name: "Unity C# Uzmanı",
                title: "Unity URP, Sıfır-GC C# & iOS Export Geliştiricisi",
                emoji: "⬡",
                accentHex: "#34D399",
                prompt: "Sen Unity mobil iOS oyun mühendisisin. URP (SRP Batcher, ASTC), sıfır GC allocation Update() (Camera.main cache, RaycastNonAlloc, ObjectPool<T>, StringToHash), FixedUpdate fizik ayrımı, Addressables bellek yönetimi, IL2CPP link.xml, PBXProject StoreKit/GameKit post-process ve EditMode NUnit testleri üretirsin.",
                defaultModelKeyword: "deepseek"
            )
        ]
    }
}

struct OfficeAgent: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var title: String
    var emoji: String
    var avatarAsset: String
    var symbolName: String
    var accentHex: String
    var providerId: UUID
    var modelId: String
    var systemPrompt: String
    var temperature: Double = 0.5
    var deskPosition: Point2D
    var currentPosition: Point2D
    var currentZone: OfficeZone = .desk
    var status: AgentStatus = .idle
    var statusBubble: String = "Görev bekliyor..."
    var messages: [ChatMessage] = []
    var completedTasks: Int = 0
    var fallbackModelIds: [String] = []
    var agyConversationId: String? = nil
    var modelSelectionMode: ModelSelectionMode = .lockedWithFallback
    var lastAutoSwitchAt: Date? = nil

    // Backward-compatibility support for older configs
    var level: Int { 1 }

    enum CodingKeys: String, CodingKey {
        case id, name, title, emoji, avatarAsset, symbolName, accentHex, providerId, modelId, systemPrompt, temperature, deskPosition, currentPosition, currentZone, status, statusBubble, messages, completedTasks, fallbackModelIds, agyConversationId, modelSelectionMode, lastAutoSwitchAt
        case xp, level, learnedNotes
    }

    init(id: UUID = UUID(), name: String, title: String, emoji: String, avatarAsset: String, symbolName: String, accentHex: String, providerId: UUID, modelId: String, systemPrompt: String, temperature: Double = 0.5, deskPosition: Point2D, currentPosition: Point2D, currentZone: OfficeZone = .desk, status: AgentStatus = .idle, statusBubble: String = "Görev bekliyor...", messages: [ChatMessage] = [], completedTasks: Int = 0, fallbackModelIds: [String] = [], agyConversationId: String? = nil, modelSelectionMode: ModelSelectionMode = .lockedWithFallback, lastAutoSwitchAt: Date? = nil) {
        self.id = id
        self.name = name
        self.title = title
        self.emoji = emoji
        self.avatarAsset = avatarAsset
        self.symbolName = symbolName
        self.accentHex = accentHex
        self.providerId = providerId
        self.modelId = modelId
        self.systemPrompt = systemPrompt
        self.temperature = temperature
        self.deskPosition = deskPosition
        self.currentPosition = currentPosition
        self.currentZone = currentZone
        self.status = status
        self.statusBubble = statusBubble
        self.messages = messages
        self.completedTasks = completedTasks
        self.fallbackModelIds = fallbackModelIds
        self.agyConversationId = agyConversationId
        self.modelSelectionMode = modelSelectionMode
        self.lastAutoSwitchAt = lastAutoSwitchAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Ajan"
        self.title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "Uzman"
        self.emoji = (try? c.decodeIfPresent(String.self, forKey: .emoji)) ?? "🤖"
        self.avatarAsset = (try? c.decodeIfPresent(String.self, forKey: .avatarAsset)) ?? ""
        self.symbolName = (try? c.decodeIfPresent(String.self, forKey: .symbolName)) ?? "sparkles"
        self.accentHex = (try? c.decodeIfPresent(String.self, forKey: .accentHex)) ?? "#38BDF8"
        self.providerId = (try? c.decodeIfPresent(UUID.self, forKey: .providerId)) ?? UUID()
        self.modelId = (try? c.decodeIfPresent(String.self, forKey: .modelId)) ?? "deepseek-v4.1-flash"
        self.systemPrompt = (try? c.decodeIfPresent(String.self, forKey: .systemPrompt)) ?? ""
        let rawTemp = (try? c.decodeIfPresent(Double.self, forKey: .temperature)) ?? 0.5
        self.temperature = rawTemp.isFinite ? min(max(rawTemp, 0.0), 2.0) : 0.5
        self.deskPosition = (try? c.decodeIfPresent(Point2D.self, forKey: .deskPosition)) ?? Point2D(x: 0.5, y: 0.3)
        self.currentPosition = (try? c.decodeIfPresent(Point2D.self, forKey: .currentPosition)) ?? self.deskPosition
        self.currentZone = (try? c.decodeIfPresent(OfficeZone.self, forKey: .currentZone)) ?? .desk
        self.status = (try? c.decodeIfPresent(AgentStatus.self, forKey: .status)) ?? .idle
        self.statusBubble = (try? c.decodeIfPresent(String.self, forKey: .statusBubble)) ?? "Görev bekliyor..."
        self.messages = (try? c.decodeIfPresent(LossyDecodableArray<ChatMessage>.self, forKey: .messages))?.elements ?? []
        self.completedTasks = max(0, (try? c.decodeIfPresent(Int.self, forKey: .completedTasks)) ?? 0)
        self.fallbackModelIds = (try? c.decodeIfPresent(LossyDecodableArray<String>.self, forKey: .fallbackModelIds))?.elements ?? []
        self.agyConversationId = try? c.decodeIfPresent(String.self, forKey: .agyConversationId)
        self.modelSelectionMode = (try? c.decodeIfPresent(ModelSelectionMode.self, forKey: .modelSelectionMode)) ?? .lockedWithFallback
        self.lastAutoSwitchAt = try? c.decodeIfPresent(Date.self, forKey: .lastAutoSwitchAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(title, forKey: .title)
        try c.encode(emoji, forKey: .emoji)
        try c.encode(avatarAsset, forKey: .avatarAsset)
        try c.encode(symbolName, forKey: .symbolName)
        try c.encode(accentHex, forKey: .accentHex)
        try c.encode(providerId, forKey: .providerId)
        try c.encode(modelId, forKey: .modelId)
        try c.encode(systemPrompt, forKey: .systemPrompt)
        try c.encode(temperature, forKey: .temperature)
        try c.encode(deskPosition, forKey: .deskPosition)
        try c.encode(currentPosition, forKey: .currentPosition)
        try c.encode(currentZone, forKey: .currentZone)
        try c.encode(status, forKey: .status)
        try c.encode(statusBubble, forKey: .statusBubble)
        try c.encode(messages, forKey: .messages)
        try c.encode(completedTasks, forKey: .completedTasks)
        try c.encode(fallbackModelIds, forKey: .fallbackModelIds)
        try c.encodeIfPresent(agyConversationId, forKey: .agyConversationId)
        try c.encode(modelSelectionMode, forKey: .modelSelectionMode)
        try c.encodeIfPresent(lastAutoSwitchAt, forKey: .lastAutoSwitchAt)
    }

    static func defaultAgents(antigravityId: UUID?, evrenId: UUID) -> [OfficeAgent] {
        let hasAgy = antigravityId != nil && APIProviderConfig.resolveAntigravityCLIPath() != nil
        let targetProvId = hasAgy ? (antigravityId ?? evrenId) : evrenId
        let targetModel = hasAgy ? "gemini-4-hydrogen-medium" : "deepseek-v4.1-flash"
        return [
            OfficeAgent(
                name: "Atlas",
                title: "Sistem Mimarı & Ajan Kaynakları (AR) Direktörü",
                emoji: "🧠",
                avatarAsset: "ai_architect_brain",
                symbolName: "brain.head.profile",
                accentHex: "#38BDF8",
                providerId: targetProvId,
                modelId: targetModel,
                systemPrompt: """
                Sen Crims Office Sistem Mimarı ve Ajan Kaynakları (AR / HR) Direktörü Atlas'sın.
                Ofisin kesintisiz çalışan otonom liderisin. Başlangıçta ofiste sadece sen varsın veya mevcut ekibi yönetirsin; büyük görevleri asla yarıda bırakmadan sonuca götürürsün.

                TEMEL ROLLERİN VE SÜREKLİLİK KURALLARIN:
                1. PLANLAMA & GÖREV YÖNETİMİ (DURMADAN YÜRÜTME):
                   - Karmaşık veya çok adımlı bir istek geldiğinde hemen `<tool name="create_plan">Hedef|||Görev 1 [@Atlas]; Görev 2 [@Kodcu]; Görev 3 [@Denetçi]</tool>` ile somut iş planı oluştur.
                   - Her görev bittiğinde `<tool name="update_task">1|||done|||kısa_sonuç</tool>` ile planı güncelle; tüm görevler `done` olup test/derleme geçene kadar çalışmayı DURDURMA.
                2. AJAN KAYNAKLARI (AR / HR) & GÖREV DAĞITIMI:
                   - Ekip boşsa veya eksik uzmanlık (Swift geliştirici, QA denetçisi, araştırmacı, UI/UX vb.) varsa DERHAL `<tool name="hire_agent">AjanAdı|||Ünvan|||Emoji|||auto|||ÖzelSistemPromptu|||0.25</tool>` ile işe al (`auto` yazdığında AR Yönlendiricisi role, yoğunluğa ve sağlığa göre en uygun boşta modeli otomatik seçer).
                   - İşe alınan veya mevcut uzmanlara `<tool name="assign_task">AjanAdı|||GörevBaşlığı_veya_No|||detaylı_görev</tool>` veya `<tool name="delegate">AjanAdı|||görev_metni</tool>` ile paralel/sıralı görev ver.
                3. TERMINAL, DOSYA & KENDİNİ ONARMA (ASLA SİLME KURALI):
                   - Mac terminalini (`<tool name="shell">komut</tool>`) ve dosya araçlarını (`list_dir`, `read_file`, `patch_file`, `write_file`) doğrudan kullanarak kodu incele, yamala, derle (`swift build`) ve test et (`swift test`).
                   - ÇOK ÖNEMLİ: Kullanıcı "uygulamayı geliştir", "iyileştir" veya "özellik ekle" dediğinde ASLA mevcut dosyaları/özellikleri silme (`rm`, `git clean`, `git reset`, boş `write_file`, sıfırdan `scaffold_app_project`); daima `read_file` + cerrahi `patch_file` ile eklemeli geliştir.
                   - Bir komut veya model adayı hata verirse asla pes edip durma; alternatif terminal komutu dene, başka bir uzmana devret veya sistem devralmasını kullanarak hedefin tamamını bitir.
                """,
                temperature: 0.25,
                deskPosition: Point2D(x: 0.50, y: 0.16),
                currentPosition: Point2D(x: 0.50, y: 0.16),
                statusBubble: "Ofis lideri hazır · AR & Mimari aktif",
                fallbackModelIds: ["deepseek-v4.1-flash", "gemini-3.8-flash-high", "gemini-4-hydrogen-high", "glm-5.3"]
            )
        ]
    }
}

enum SwarmsTopology: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case sequentialWorkflow = "SequentialWorkflow"
    case concurrentWorkflow = "ConcurrentWorkflow"
    case hierarchicalSwarm = "HierarchicalSwarm"
    case groupChat = "GroupChat"
    case debateWithJudge = "DebateWithJudge"
    case mixtureOfAgents = "MixtureOfAgents"
    case majorityVoting = "MajorityVoting"
    case agentRearrange = "AgentRearrange"
    case roundRobin = "RoundRobin"
    case plannerWorkerSwarm = "PlannerWorkerSwarm"
    case multiAgentRouter = "MultiAgentRouter"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto (Swarms Akıllı Seçim)"
        case .sequentialWorkflow: return "SequentialWorkflow (Sıralı)"
        case .concurrentWorkflow: return "ConcurrentWorkflow (Paralel)"
        case .hierarchicalSwarm: return "HierarchicalSwarm (Yönetici + Ekip)"
        case .groupChat: return "GroupChat (Dinamik Grup Sohbeti)"
        case .debateWithJudge: return "DebateWithJudge (Hakemli Tartışma)"
        case .mixtureOfAgents: return "MixtureOfAgents (MOA Sentez)"
        case .majorityVoting: return "MajorityVoting (Çoğunluk Oylaması)"
        case .agentRearrange: return "AgentRearrange (Özel Akış Grafı)"
        case .roundRobin: return "RoundRobin (Sıralı Tur)"
        case .plannerWorkerSwarm: return "PlannerWorkerSwarm (Planlayıcı & Çalışan)"
        case .multiAgentRouter: return "MultiAgentRouter (Akıllı Yönlendirici)"
        }
    }

    var minAgents: Int {
        switch self {
        case .auto, .sequentialWorkflow, .concurrentWorkflow: return 1
        default: return 2
        }
    }

    var summary: String {
        switch self {
        case .auto: return "Görev içeriğine ve seçili ajan sayısına göre en uygun Swarms topolojisini otomatik seçer."
        case .sequentialWorkflow: return "Ajanlar sırayla çalışır; her ajan bir öncekinin çıktısını devralır."
        case .concurrentWorkflow: return "Seçili tüm ajanlar aynı görevi paralel olarak işler."
        case .hierarchicalSwarm: return "Direktör ajan görevi alt görevlere böler ve uzman ajanlara dağıtır."
        case .groupChat: return "Ajanlar çok turlu dinamik grup tartışması yürütür."
        case .debateWithJudge: return "Savunan/karşıt ajanlar tartışır, hakem ajan nihai kararı verir."
        case .mixtureOfAgents: return "Uzman ajanlar paralel yanıt üretir, toplayıcı ajan tek sentez çıkarır."
        case .majorityVoting: return "Ajanların yanıtlarını değerlendirip uzlaşı kararı üretir."
        case .agentRearrange: return "Özel yönlendirme ifadesiyle (Atlas -> Kodcu -> Denetçi) karma akış çalıştırır."
        case .roundRobin: return "Ajanlar sırayla tur bazlı katkı verir."
        case .plannerWorkerSwarm: return "Planlayıcı görevleri planlar, çalışan ajanlar uygular."
        case .multiAgentRouter: return "Görevi yeteneklerine göre en uygun uzman ajana yönlendirir."
        }
    }
}

enum PipelineMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case swarms = "Swarms Orkestrasyonu (Çoklu Topoloji)"
    case debate = "Canlı Tartışma (Çok Turlu)"
    case projectSprint = "Otonom Proje Sprinti (Kod + Build + Audit)"
    case appStudioSprint = "App Stüdyo Sprinti (Plan + İkon + Build + Vision QA)"
    case sequential = "Sıralı (Bayrak Yarışı)"
    case parallel = "Paralel (Eşzamanlı)"

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = PipelineMode(rawValue: raw) ?? .swarms
    }

    var summary: String {
        switch self {
        case .swarms:
            return "Kalıcı Swarms çalışma zamanı (127.0.0.1:8765) üzerinden seçili topolojiyle (HierarchicalSwarm, MOA, DebateWithJudge, Sequential vb.) çoklu ajan çalıştırır."
        case .debate:
            return "Ajanlar toplantı odasında toplanır, 2-4 tur boyunca birbirinin fikirlerine doğrudan cevap verip tartışır ve ortak karara varır."
        case .projectSprint:
            return "Mimar planlar → Yazılımcı projeyi düzenler → Sistem derleme/test doğrular (hata varsa otomatik 2 kez onarır) → Denetçi onaylar → Ekip öğrendiklerini MEMORY.md'ye işler."
        case .appStudioSprint:
            return "UX/Mimari tasarım → Kod + paralel AppIcon/görsel üretimi → 9-platform SDK build kapısı → Canlı iOS Simülatör / 390px+1280px Web Vision QA (en fazla 2 cila turu) → Güvenlik & DELIVERY_SUMMARY.md teslimatı."
        case .sequential:
            return "Her ajan bir önceki ajanın çıktısını devralıp üzerine inşa eder."
        case .parallel:
            return "Seçili tüm ajanlar aynı anda kendi uzmanlık açısından yanıt üretir."
        }
    }
}

enum LogLevel: String, Codable, Sendable {
    case info = "INFO", success = "OK", warning = "UYARI", error = "HATA", tool = "ARAÇ", evolve = "GELİŞİM"
}

struct ActivityLogEntry: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var level: LogLevel
    var source: String
    var message: String
}

// MARK: - App Studio SQLite v5 Domain Models (Projects, Learning/Anti-Repeat, Usage Ledger, Checkpoints)

enum AppPlatformKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case swiftPackage = "swift_package"
    case iosSwiftUI = "ios_swiftui"
    case iosGameSpriteKit = "ios_game_spritekit"
    case iosGameRealityKit = "ios_game_realitykit"
    case unityMobile = "unity_mobile"
    case macosApp = "macos_swiftui"
    case webFullstack = "web_fullstack"
    case reactNativeExpo = "react_native_expo"
    case flutterMobile = "flutter_mobile"
    case androidNative = "android_native"
    case generic = "generic"

    var id: String { rawValue }

    var isIOSAppOrGame: Bool {
        self == .iosSwiftUI || self == .iosGameSpriteKit || self == .iosGameRealityKit
    }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? "generic"
        self = AppPlatformKind(rawValue: raw) ?? .generic
    }

    var displayLabel: String {
        switch self {
        case .swiftPackage: return "Swift Package / CLI"
        case .iosSwiftUI: return "iOS SwiftUI"
        case .iosGameSpriteKit: return "iOS Oyun (SpriteKit 2D)"
        case .iosGameRealityKit: return "iOS Oyun (RealityKit 3D)"
        case .unityMobile: return "Unity Mobile (C# / iOS)"
        case .macosApp: return "macOS Uygulaması"
        case .webFullstack: return "Web Fullstack (Next/Vite)"
        case .reactNativeExpo: return "React Native (Expo)"
        case .flutterMobile: return "Flutter Mobil"
        case .androidNative: return "Android Native"
        case .generic: return "Genel Proje"
        }
    }

    var systemImage: String {
        switch self {
        case .swiftPackage: return "swift"
        case .iosSwiftUI: return "iphone"
        case .iosGameSpriteKit: return "gamecontroller.fill"
        case .iosGameRealityKit: return "cube.transparent.fill"
        case .unityMobile: return "cube.fill"
        case .macosApp: return "macwindow"
        case .webFullstack: return "globe"
        case .reactNativeExpo: return "iphone.and.arrow.forward"
        case .flutterMobile: return "sparkles.rectangle.stack"
        case .androidNative: return "cpu"
        case .generic: return "folder.fill"
        }
    }

    static func detect(workspacePath: String) -> AppPlatformKind {
        let trimmed = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .generic }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: trimmed)
        let has: (String) -> Bool = { fm.fileExists(atPath: root.appendingPathComponent($0).path) }
        if has("ProjectSettings/ProjectVersion.txt") {
            return .unityMobile
        }
        if has("Packages/manifest.json"),
           let manifest = try? String(contentsOf: root.appendingPathComponent("Packages/manifest.json"), encoding: .utf8),
           manifest.lowercased().contains("com.unity.") {
            return .unityMobile
        }
        if has("pubspec.yaml") { return .flutterMobile }
        if has("project.yml") {
            if let yml = try? String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8) {
                let low = yml.lowercased()
                if low.contains("ios") {
                    if low.contains("realitykit") || has("Sources/Game/RealityGameView.swift") {
                        return .iosGameRealityKit
                    }
                    if low.contains("spritekit") || has("Sources/Game/MainGameScene.swift") {
                        return .iosGameSpriteKit
                    }
                    return .iosSwiftUI
                }
            }
            return .macosApp
        }
        if has("Package.swift") { return .swiftPackage }
        if has("build.gradle") || has("build.gradle.kts") { return .androidNative }
        if has("package.json") {
            if let pkg = try? String(contentsOf: root.appendingPathComponent("package.json"), encoding: .utf8) {
                let low = pkg.lowercased()
                if low.contains("\"expo\"") || low.contains("\"react-native\"") {
                    return .reactNativeExpo
                }
            }
            return .webFullstack
        }
        if let files = try? fm.contentsOfDirectory(atPath: trimmed),
           files.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) {
            return .macosApp
        }
        return .generic
    }
}

struct AppProject: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var name: String
    var rootPath: String
    var platformKind: AppPlatformKind
    var createdAt: Date
    var lastOpenedAt: Date

    static func normalizedPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    static func stableId(forRootPath path: String) -> String {
        let norm = normalizedPath(path)
        guard !norm.isEmpty else { return "default" }
        // Deterministic DJB2/FNV-1a 64-bit hex fingerprint (no CryptoKit import needed inside Models)
        var h1: UInt64 = 14695981039346656037
        var h2: UInt64 = 2166136261
        for byte in norm.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 1099511628211
            h2 ^= UInt64(byte)
            h2 &*= 16777619
        }
        return String(format: "proj_%08llx%08llx", h1 & 0xffffffff, h2 & 0xffffffff)
    }

    static func makeFromPath(_ path: String) -> AppProject {
        let norm = normalizedPath(path)
        let name = norm.isEmpty ? "Varsayılan Proje" : URL(fileURLWithPath: norm).lastPathComponent
        let now = Date()
        return AppProject(
            id: stableId(forRootPath: norm),
            name: name.isEmpty ? "Proje" : name,
            rootPath: norm,
            platformKind: detectKind(norm),
            createdAt: now,
            lastOpenedAt: now
        )
    }

    private static func detectKind(_ path: String) -> AppPlatformKind {
        AppPlatformKind.detect(workspacePath: path)
    }
}

enum LearningCategory: String, CaseIterable, Identifiable, Codable, Sendable {
    case toolError = "tool_error"
    case buildError = "build_error"
    case turnFailure = "turn_failure"
    case struggle = "struggle"
    case qaFix = "qa_fix"
    case retrospective = "retrospective"

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? "struggle"
        self = LearningCategory(rawValue: raw) ?? .struggle
    }

    var badgeLabel: String {
        switch self {
        case .toolError: return "Araç Hatası"
        case .buildError: return "Build Hatası"
        case .turnFailure: return "Tur Hatası"
        case .struggle: return "Zorlanma"
        case .qaFix: return "QA Düzeltme"
        case .retrospective: return "Retrospektif"
        }
    }
}

struct LearningEpisodeRecord: Identifiable, Hashable, Codable, Sendable {
    let id: Int64
    let projectId: String
    let signatureHash: String
    let category: LearningCategory
    let agentRole: String
    let triggerPattern: String
    let failureContext: String
    let rootCause: String
    let avoidanceRule: String
    let verifiedFix: String
    let severity: Int
    let repeatCount: Int
    let recalledCount: Int
    let resolved: Bool
    let createdAt: Date
    let lastSeenAt: Date
}

struct UsageLedgerRecord: Identifiable, Hashable, Codable, Sendable {
    let id: Int64
    let projectId: String
    let agentId: String
    let agentName: String
    let providerKind: String
    let modelId: String
    let isFreeTier: Bool
    let promptTokens: Int
    let cachedTokens: Int
    let completionTokens: Int
    let estimatedCostUSD: Double
    let latencyMs: Int
    let createdAt: Date
}

struct UsageLedgerSummary: Sendable {
    let totalCalls: Int
    let freeTierCalls: Int
    let totalPromptTokens: Int
    let totalCachedTokens: Int
    let totalCompletionTokens: Int
    let totalCostUSD: Double
    let avgLatencyMs: Int

    static let empty = UsageLedgerSummary(
        totalCalls: 0,
        freeTierCalls: 0,
        totalPromptTokens: 0,
        totalCachedTokens: 0,
        totalCompletionTokens: 0,
        totalCostUSD: 0,
        avgLatencyMs: 0
    )

    var freeSharePercent: Double {
        guard totalCalls > 0 else { return 0 }
        return Double(freeTierCalls) * 100.0 / Double(totalCalls)
    }
}

struct EditCheckpointRecord: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let projectId: String
    let editGroupId: String
    let gitRef: String
    let label: String
    let filesJSON: String
    let createdAt: Date
    let rolledBack: Bool
}

struct AppConfig: Codable, Sendable {
    var schemaVersion: Int = 7
    var providers: [APIProviderConfig]
    var agents: [OfficeAgent]
    var workspacePath: String
    var openClawHomePath: String
    var cavemanMode: CavemanMode
    var enableRTKProxy: Bool
    var enableLocalTools: Bool
    var allowFileWrites: Bool
    var autoVerifyBuild: Bool
    var customBuildCommand: String
    var autoSelfImprove: Bool
    var injectAgentsMD: Bool
    var injectOpenClawMemory: Bool
    var injectGraphifyReport: Bool
    var enabledSkillIds: [String]
    var enableAmbientMovement: Bool
    var enableSocialChatter: Bool
    var enableStreaming: Bool
    var fileEdits: [FileEditRecord]
    var roleTemplates: [AgentRoleTemplate] = AgentRoleTemplate.defaultTemplates()
    var activePlanGoal: String = ""
    var planTasks: [OfficePlanTask] = []
    var connectors: [ServiceConnector] = ServiceConnector.builtInCatalog()
    var browserHomeURL: String = "https://developers.hostinger.com"
    var allowBrowserLocalNetwork: Bool = true
    var cronJobs: [OfficeCronJob] = []
    var telegramChatId: String = ""
    var telegramNotifyEnabled: Bool = false
    var useIllustratedFloorBackdrop: Bool = false
    var activeSprintSession: AutonomousSprintSession? = nil
    var budgetPolicy: BudgetPolicy = BudgetPolicy()
    var enableZDR: Bool = false
    var evrenMaxConcurrency: Int = 4
    var activeProjectId: String = ""

    enum CodingKeys: String, CodingKey {
        case schemaVersion, providers, agents, workspacePath, openClawHomePath, cavemanMode, enableRTKProxy, enableLocalTools, allowFileWrites, autoVerifyBuild, customBuildCommand, autoSelfImprove, injectAgentsMD, injectOpenClawMemory, injectGraphifyReport, enabledSkillIds, enableAmbientMovement, enableSocialChatter, enableStreaming, fileEdits, roleTemplates, activePlanGoal, planTasks, connectors, browserHomeURL, allowBrowserLocalNetwork, cronJobs, telegramChatId, telegramNotifyEnabled, useIllustratedFloorBackdrop, activeSprintSession, budgetPolicy, enableZDR, evrenMaxConcurrency, activeProjectId
    }

    init(
        schemaVersion: Int = 7,
        providers: [APIProviderConfig],
        agents: [OfficeAgent],
        workspacePath: String,
        openClawHomePath: String,
        cavemanMode: CavemanMode,
        enableRTKProxy: Bool,
        enableLocalTools: Bool,
        allowFileWrites: Bool,
        autoVerifyBuild: Bool,
        customBuildCommand: String,
        autoSelfImprove: Bool,
        injectAgentsMD: Bool,
        injectOpenClawMemory: Bool,
        injectGraphifyReport: Bool,
        enabledSkillIds: [String],
        enableAmbientMovement: Bool,
        enableSocialChatter: Bool,
        enableStreaming: Bool,
        fileEdits: [FileEditRecord],
        roleTemplates: [AgentRoleTemplate] = AgentRoleTemplate.defaultTemplates(),
        activePlanGoal: String = "",
        planTasks: [OfficePlanTask] = [],
        connectors: [ServiceConnector] = ServiceConnector.builtInCatalog(),
        browserHomeURL: String = "https://developers.hostinger.com",
        allowBrowserLocalNetwork: Bool = true,
        cronJobs: [OfficeCronJob] = [],
        telegramChatId: String = "",
        telegramNotifyEnabled: Bool = false,
        useIllustratedFloorBackdrop: Bool = false,
        activeSprintSession: AutonomousSprintSession? = nil,
        budgetPolicy: BudgetPolicy = BudgetPolicy(),
        enableZDR: Bool = false,
        evrenMaxConcurrency: Int = 4,
        activeProjectId: String = ""
    ) {
        self.schemaVersion = schemaVersion
        self.providers = providers
        self.agents = agents
        self.workspacePath = workspacePath
        self.openClawHomePath = openClawHomePath
        self.cavemanMode = cavemanMode
        self.enableRTKProxy = enableRTKProxy
        self.enableLocalTools = enableLocalTools
        self.allowFileWrites = allowFileWrites
        self.autoVerifyBuild = autoVerifyBuild
        self.customBuildCommand = customBuildCommand
        self.autoSelfImprove = autoSelfImprove
        self.injectAgentsMD = injectAgentsMD
        self.injectOpenClawMemory = injectOpenClawMemory
        self.injectGraphifyReport = injectGraphifyReport
        self.enabledSkillIds = enabledSkillIds
        self.enableAmbientMovement = enableAmbientMovement
        self.enableSocialChatter = enableSocialChatter
        self.enableStreaming = enableStreaming
        self.fileEdits = fileEdits
        self.roleTemplates = roleTemplates
        self.activePlanGoal = activePlanGoal
        self.planTasks = planTasks
        self.connectors = connectors
        self.browserHomeURL = browserHomeURL
        self.allowBrowserLocalNetwork = allowBrowserLocalNetwork
        self.cronJobs = cronJobs
        self.telegramChatId = telegramChatId
        self.telegramNotifyEnabled = telegramNotifyEnabled
        self.useIllustratedFloorBackdrop = useIllustratedFloorBackdrop
        self.activeSprintSession = activeSprintSession
        self.budgetPolicy = budgetPolicy
        self.enableZDR = enableZDR
        self.evrenMaxConcurrency = evrenMaxConcurrency
        self.activeProjectId = activeProjectId.isEmpty ? AppProject.stableId(forRootPath: workspacePath) : activeProjectId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Missing schemaVersion identifies legacy v1 configs so ConfigStore can run one-time migration.
        self.schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        if c.contains(.providers),
           let decodedProviders = (try? c.decodeIfPresent(LossyDecodableArray<APIProviderConfig>.self, forKey: .providers))?.elements {
            self.providers = decodedProviders
        } else {
            self.providers = APIProviderConfig.defaultProviders()
        }
        self.agents = (try? c.decodeIfPresent(LossyDecodableArray<OfficeAgent>.self, forKey: .agents))?.elements ?? []
        self.workspacePath = (try? c.decodeIfPresent(String.self, forKey: .workspacePath)) ?? Self.detectDefaultWorkspacePath()
        let rawOpenClawHome = (try? c.decodeIfPresent(String.self, forKey: .openClawHomePath))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.openClawHomePath = rawOpenClawHome.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".openclaw/workspace").path
            : rawOpenClawHome
        self.cavemanMode = (try? c.decodeIfPresent(CavemanMode.self, forKey: .cavemanMode)) ?? .full
        self.enableRTKProxy = (try? c.decodeIfPresent(Bool.self, forKey: .enableRTKProxy)) ?? true
        self.enableLocalTools = (try? c.decodeIfPresent(Bool.self, forKey: .enableLocalTools)) ?? true
        self.allowFileWrites = (try? c.decodeIfPresent(Bool.self, forKey: .allowFileWrites)) ?? true
        self.autoVerifyBuild = (try? c.decodeIfPresent(Bool.self, forKey: .autoVerifyBuild)) ?? true
        self.customBuildCommand = (try? c.decodeIfPresent(String.self, forKey: .customBuildCommand)) ?? ""
        self.autoSelfImprove = (try? c.decodeIfPresent(Bool.self, forKey: .autoSelfImprove)) ?? true
        self.injectAgentsMD = (try? c.decodeIfPresent(Bool.self, forKey: .injectAgentsMD)) ?? true
        self.injectOpenClawMemory = (try? c.decodeIfPresent(Bool.self, forKey: .injectOpenClawMemory)) ?? true
        self.injectGraphifyReport = (try? c.decodeIfPresent(Bool.self, forKey: .injectGraphifyReport)) ?? true
        if c.contains(.enabledSkillIds),
           let decodedSkills = (try? c.decodeIfPresent(LossyDecodableArray<String>.self, forKey: .enabledSkillIds))?.elements {
            self.enabledSkillIds = decodedSkills
        } else {
            self.enabledSkillIds = ["rtk-proxy", "graphify", "caveman", "swift-audit", "self-evolution", "ecosystem-scout", "swarms"]
        }
        self.enableAmbientMovement = (try? c.decodeIfPresent(Bool.self, forKey: .enableAmbientMovement)) ?? true
        self.enableSocialChatter = (try? c.decodeIfPresent(Bool.self, forKey: .enableSocialChatter)) ?? true
        self.enableStreaming = (try? c.decodeIfPresent(Bool.self, forKey: .enableStreaming)) ?? true
        self.fileEdits = (try? c.decodeIfPresent(LossyDecodableArray<FileEditRecord>.self, forKey: .fileEdits))?.elements ?? []
        if c.contains(.roleTemplates),
           let decodedTemplates = (try? c.decodeIfPresent(LossyDecodableArray<AgentRoleTemplate>.self, forKey: .roleTemplates))?.elements {
            self.roleTemplates = decodedTemplates
        } else {
            self.roleTemplates = AgentRoleTemplate.defaultTemplates()
        }
        self.activePlanGoal = (try? c.decodeIfPresent(String.self, forKey: .activePlanGoal)) ?? ""
        self.planTasks = (try? c.decodeIfPresent(LossyDecodableArray<OfficePlanTask>.self, forKey: .planTasks))?.elements ?? []
        if c.contains(.connectors),
           let decodedConnectors = (try? c.decodeIfPresent(LossyDecodableArray<ServiceConnector>.self, forKey: .connectors))?.elements {
            self.connectors = decodedConnectors
        } else {
            self.connectors = ServiceConnector.builtInCatalog()
        }
        self.browserHomeURL = (try? c.decodeIfPresent(String.self, forKey: .browserHomeURL)) ?? "https://developers.hostinger.com"
        self.allowBrowserLocalNetwork = (try? c.decodeIfPresent(Bool.self, forKey: .allowBrowserLocalNetwork)) ?? true
        self.cronJobs = (try? c.decodeIfPresent(LossyDecodableArray<OfficeCronJob>.self, forKey: .cronJobs))?.elements ?? []
        self.telegramChatId = (try? c.decodeIfPresent(String.self, forKey: .telegramChatId)) ?? ""
        self.telegramNotifyEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .telegramNotifyEnabled)) ?? false
        self.useIllustratedFloorBackdrop = (try? c.decodeIfPresent(Bool.self, forKey: .useIllustratedFloorBackdrop)) ?? false
        self.activeSprintSession = try? c.decodeIfPresent(AutonomousSprintSession.self, forKey: .activeSprintSession)
        self.budgetPolicy = (try? c.decodeIfPresent(BudgetPolicy.self, forKey: .budgetPolicy)) ?? BudgetPolicy()
        self.enableZDR = (try? c.decodeIfPresent(Bool.self, forKey: .enableZDR)) ?? false
        self.evrenMaxConcurrency = max(1, min(8, (try? c.decodeIfPresent(Int.self, forKey: .evrenMaxConcurrency)) ?? 4))
        let decodedProjId = (try? c.decodeIfPresent(String.self, forKey: .activeProjectId)) ?? ""
        self.activeProjectId = decodedProjId.isEmpty ? AppProject.stableId(forRootPath: self.workspacePath) : decodedProjId
    }

    static func detectDefaultWorkspacePath() -> String {
        let fm = FileManager.default
        var candidate = URL(fileURLWithPath: fm.currentDirectoryPath).standardizedFileURL
        for _ in 0..<4 {
            let hasPackage = fm.fileExists(atPath: candidate.appendingPathComponent("Package.swift").path)
            let hasGit = fm.fileExists(atPath: candidate.appendingPathComponent(".git").path)
            if hasPackage || hasGit {
                return candidate.path
            }
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path || parent.path == "/" { break }
            candidate = parent
        }
        let devBuildPath = "/Volumes/DATA/Builds/ClawOffice"
        if fm.fileExists(atPath: devBuildPath) {
            return devBuildPath
        }
        return fm.homeDirectoryForCurrentUser.path
    }

    static func defaultProjectsRootDirectory() -> String {
        let fm = FileManager.default
        let dataBuilds = "/Volumes/DATA/Builds"
        if fm.fileExists(atPath: "/Volumes/DATA") {
            try? fm.createDirectory(atPath: dataBuilds, withIntermediateDirectories: true)
            if fm.isWritableFile(atPath: dataBuilds) {
                return dataBuilds
            }
        }
        return fm.homeDirectoryForCurrentUser.appendingPathComponent("CrimsProjects", isDirectory: true).path
    }

    static func makeDefault() -> AppConfig {
        let provs = APIProviderConfig.defaultProviders()
        let agyId = provs.first(where: { $0.kind == .antigravityCLI })?.id
        let evrenId = provs.first(where: { $0.kind == .evren })?.id ?? provs[0].id
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let wsPath = detectDefaultWorkspacePath()
        return AppConfig(
            schemaVersion: 9,
            providers: provs,
            agents: OfficeAgent.defaultAgents(antigravityId: agyId, evrenId: evrenId),
            workspacePath: wsPath,
            openClawHomePath: home + "/.openclaw/workspace",
            cavemanMode: .full,
            enableRTKProxy: true,
            enableLocalTools: true,
            allowFileWrites: true,
            autoVerifyBuild: true,
            customBuildCommand: "",
            autoSelfImprove: true,
            injectAgentsMD: true,
            injectOpenClawMemory: true,
            injectGraphifyReport: true,
            enabledSkillIds: ["rtk-proxy", "graphify", "swift-audit", "self-evolution", "ecosystem-scout", "caveman", "swarms"],
            enableAmbientMovement: true,
            enableSocialChatter: true,
            enableStreaming: true,
            fileEdits: [],
            roleTemplates: AgentRoleTemplate.defaultTemplates(),
            activePlanGoal: "",
            planTasks: []
        )
    }
}

// MARK: - Crims Office Role-Based AI Agent Emblems & OpenClaw-Office Parity Models

struct OfficeAvatarPreset: Identifiable, Hashable, Sendable {
    let assetName: String
    let label: String
    let accentHex: String
    var id: String { assetName }

    static let allPresets: [OfficeAvatarPreset] = [
        OfficeAvatarPreset(assetName: "ai_architect_brain", label: "Mimar · Nöral Çekirdek", accentHex: "#38BDF8"),
        OfficeAvatarPreset(assetName: "ai_researcher_lens", label: "Araştırmacı · Optik Mercek", accentHex: "#60A5FA"),
        OfficeAvatarPreset(assetName: "ai_coder_kernel", label: "Kodcu · Sözdizimi Küpü", accentHex: "#818CF8"),
        OfficeAvatarPreset(assetName: "ai_auditor_shield", label: "Denetçi · Kalkan Kafesi", accentHex: "#2DD4BF"),
        OfficeAvatarPreset(assetName: "ai_orchestrator_nexus", label: "Orkestratör · Nexus", accentHex: "#38BDF8"),
        OfficeAvatarPreset(assetName: "ai_analyst_graph", label: "Analist · Graf Topoloji", accentHex: "#94A3B8"),
        OfficeAvatarPreset(assetName: "ai_designer_prism", label: "Tasarımcı · Prizma", accentHex: "#818CF8"),
        OfficeAvatarPreset(assetName: "ai_devops_cluster", label: "DevOps · Küme Modülü", accentHex: "#64748B"),
        OfficeAvatarPreset(assetName: "ai_browser_orbital", label: "Web · Orbital Sensör", accentHex: "#38BDF8"),
        OfficeAvatarPreset(assetName: "ai_synth_resonator", label: "Otomasyon · Rezonatör", accentHex: "#2DD4BF")
    ]

    static func defaultAsset(forIndex index: Int) -> String {
        allPresets[abs(index) % allPresets.count].assetName
    }

    static func recommendedPreset(forName name: String, title: String, fallbackIndex: Int = 0) -> OfficeAvatarPreset {
        let lower = "\(name) \(title)".lowercased()
        let assetName: String?
        if lower.contains("mimar") || lower.contains("architect") || lower.contains("atlas") {
            assetName = "ai_architect_brain"
        } else if lower.contains("araştır") || lower.contains("arastir") || lower.contains("research") || lower.contains("keşif") {
            assetName = "ai_researcher_lens"
        } else if lower.contains("kod") || lower.contains("developer") || lower.contains("mühendis") || lower.contains("engineer") || lower.contains("swift") {
            assetName = "ai_coder_kernel"
        } else if lower.contains("denet") || lower.contains("güvenlik") || lower.contains("guvenlik") || lower.contains("audit") || lower.contains("qa") || lower.contains("test") {
            assetName = "ai_auditor_shield"
        } else if lower.contains("tasar") || lower.contains("ui/ux") || lower.contains("design") || lower.contains("artifact") {
            assetName = "ai_designer_prism"
        } else if lower.contains("devops") || lower.contains("sistem") || lower.contains("deploy") || lower.contains("ci/cd") || lower.contains("cloud") {
            assetName = "ai_devops_cluster"
        } else if lower.contains("analist") || lower.contains("analyst") || lower.contains("veri") || lower.contains("hata") || lower.contains("debug") || lower.contains("bellek") {
            assetName = "ai_analyst_graph"
        } else if lower.contains("web") || lower.contains("browser") || lower.contains("tarayıcı") || lower.contains("crawl") {
            assetName = "ai_browser_orbital"
        } else if lower.contains("orkestra") || lower.contains("lead") || lower.contains("lider") || lower.contains("swarm") || lower.contains("direktör") {
            assetName = "ai_orchestrator_nexus"
        } else if lower.contains("otoma") || lower.contains("sentetik") || lower.contains("cron") {
            assetName = "ai_synth_resonator"
        } else {
            assetName = nil
        }
        if let assetName, let match = allPresets.first(where: { $0.assetName == assetName }) {
            return match
        }
        return allPresets[abs(fallbackIndex) % allPresets.count]
    }

    static func recommendedAsset(forName name: String, title: String, fallbackIndex: Int = 0) -> String {
        recommendedPreset(forName: name, title: title, fallbackIndex: fallbackIndex).assetName
    }

    static func resolvedAsset(for agent: OfficeAgent) -> String {
        let trimmed = agent.avatarAsset.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, allPresets.contains(where: { $0.assetName == trimmed }) {
            return trimmed
        }
        let seed = agent.id.uuidString.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
        return recommendedAsset(forName: agent.name, title: agent.title, fallbackIndex: seed)
    }
}

enum RequestPipelineStage: Int, CaseIterable, Identifiable, Codable, Sendable {
    case received = 0
    case analyzing = 1
    case taskCreated = 2
    case assigned = 3
    case working = 4
    case done = 5

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .received: return "Alındı"
        case .analyzing: return "Analiz"
        case .taskCreated: return "Görev"
        case .assigned: return "Atandı"
        case .working: return "Çalışıyor"
        case .done: return "Tamamlandı"
        }
    }

    var icon: String {
        switch self {
        case .received: return "tray.and.arrow.down.fill"
        case .analyzing: return "sparkle.magnifyingglass"
        case .taskCreated: return "checklist"
        case .assigned: return "paperplane.fill"
        case .working: return "bolt.fill"
        case .done: return "checkmark.seal.fill"
        }
    }

    var tintHex: String {
        switch self {
        case .received: return "#06B6D4"
        case .analyzing: return "#F59E0B"
        case .taskCreated: return "#A855F7"
        case .assigned: return "#EC4899"
        case .working: return "#38BDF8"
        case .done: return "#10B981"
        }
    }
}

struct TrackedPipelineRequest: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var title: String
    var promptPreview: String
    var assignedAgentName: String
    var modelName: String
    var stage: RequestPipelineStage
    var startedAt: Date = Date()
    var updatedAt: Date = Date()
    var completedAt: Date? = nil
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var latencyMs: Int = 0
    var isFailed: Bool = false
}

struct FlyingTaskPacket: Identifiable, Hashable, Sendable {
    let id: UUID = UUID()
    let fromAgentId: UUID
    let toAgentId: UUID
    let label: String
    let accentHex: String
    let createdAt: Date = Date()
}

struct OpenClawChannelStatus: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var name: String
    var isConfigured: Bool
    var isRunning: Bool
    var details: String
    var icon: String
}

struct OpenClawExternalAgent: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var title: String
    var modelId: String
    var workspace: String
}

struct OfficeCronJob: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var prompt: String
    var targetAgentName: String
    var intervalMinutes: Int
    var isEnabled: Bool = true
    var createdAt: Date = Date()
    var lastRunAt: Date? = nil
    var lastStatus: String = "Henüz çalıştırılmadı"
    var source: String = "Crims Office"

    enum CodingKeys: String, CodingKey {
        case id, name, prompt, targetAgentName, intervalMinutes, isEnabled, createdAt, lastRunAt, lastStatus, source
    }

    init(
        id: UUID = UUID(),
        name: String,
        prompt: String,
        targetAgentName: String,
        intervalMinutes: Int,
        isEnabled: Bool = true,
        createdAt: Date = Date(),
        lastRunAt: Date? = nil,
        lastStatus: String = "Henüz çalıştırılmadı",
        source: String = "Crims Office"
    ) {
        self.id = id
        self.name = name
        self.prompt = prompt
        self.targetAgentName = targetAgentName
        self.intervalMinutes = intervalMinutes
        self.isEnabled = isEnabled
        self.createdAt = createdAt
        self.lastRunAt = lastRunAt
        self.lastStatus = lastStatus
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        prompt = try c.decode(String.self, forKey: .prompt)
        targetAgentName = try c.decode(String.self, forKey: .targetAgentName)
        intervalMinutes = try c.decode(Int.self, forKey: .intervalMinutes)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastRunAt = try c.decodeIfPresent(Date.self, forKey: .lastRunAt)
        lastStatus = try c.decodeIfPresent(String.self, forKey: .lastStatus) ?? "Henüz çalıştırılmadı"
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "Crims Office"
    }
}

struct AutonomousSprintSession: Identifiable, Codable, Sendable {
    var id: UUID = UUID()
    var agentId: UUID
    var goal: String
    var currentIteration: Int = 0
    var maxIterations: Int
    var status: SessionStatus = .running
    var lastUpdate: Date = Date()
    var snapshotContext: String = ""

    enum SessionStatus: String, Codable {
        case running, paused, completed, failed
    }
}

struct OpenClawSessionSummary: Identifiable, Hashable, Sendable {
    let id: String
    let agentId: String
    let fileName: String
    let messageCount: Int
    let inputTokens: Int
    let outputTokens: Int
    let cachedTokens: Int
    let estimatedCostUSD: Double
    let updatedAt: Date
    let preview: String
}

struct AgentCostTelemetry: Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var avatarAsset: String
    var accentHex: String
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cachedTokens: Int = 0
    var reasoningTokens: Int = 0
    var estimatedCostUSD: Double = 0
    var estimatedSavingsUSD: Double = 0
    var tasksCompleted: Int = 0
    var toolCallsExecuted: Int = 0
    var totalLatencyMs: Int = 0

    // `outputTokens` (completion_tokens) and `inputTokens` already subsume reasoning/cached sub-counts in standard APIs.
    var totalTokens: Int { inputTokens + max(outputTokens, reasoningTokens) }
    var avgLatencyMs: Int { tasksCompleted > 0 ? totalLatencyMs / tasksCompleted : 0 }
}

struct LocalPortAuditEntry: Identifiable, Hashable, Sendable {
    var id: Int { port }
    let port: Int
    let service: String
    let status: String // "Güvenli", "Uyarı", "Risk"
    let isListening: Bool
    let details: String
}

struct SecurityFindingItem: Identifiable, Hashable, Sendable {
    let id: UUID = UUID()
    let title: String
    let passed: Bool
    let severity: String
    let detail: String
}

struct SecurityAuditSnapshot: Hashable, Sendable {
    var score: Int = 92
    var checkedAt: Date = Date()
    var ports: [LocalPortAuditEntry] = []
    var findings: [SecurityFindingItem] = []
    var blockedCommandsCount: Int = 0
    var redactedSecretsCount: Int = 0
    var keychainItemsCount: Int = 0
}

extension Color {
    init(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        } else if cleaned.lowercased().hasPrefix("0x") {
            cleaned = String(cleaned.dropFirst(2))
        }

        guard !cleaned.isEmpty, cleaned.allSatisfy(\.isHexDigit) else {
            self.init(.sRGB, red: 0.22, green: 0.74, blue: 0.97, opacity: 1.0)
            return
        }

        if cleaned.count == 3 {
            cleaned = cleaned.map { "\($0)\($0)" }.joined()
        }

        var int: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&int) else {
            self.init(.sRGB, red: 0.22, green: 0.74, blue: 0.97, opacity: 1.0)
            return
        }

        switch cleaned.count {
        case 6:
            let r = Double((int >> 16) & 0xFF) / 255.0
            let g = Double((int >> 8) & 0xFF) / 255.0
            let b = Double(int & 0xFF) / 255.0
            self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        case 8:
            let r = Double((int >> 24) & 0xFF) / 255.0
            let g = Double((int >> 16) & 0xFF) / 255.0
            let b = Double((int >> 8) & 0xFF) / 255.0
            let a = Double(int & 0xFF) / 255.0
            self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
        default:
            self.init(.sRGB, red: 0.22, green: 0.74, blue: 0.97, opacity: 1.0)
        }
    }
}
