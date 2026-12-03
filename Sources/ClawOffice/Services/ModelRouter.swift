import Foundation

struct ModelRouteKey: Hashable, Sendable {
    let providerId: UUID
    let modelId: String
}

struct ModelRuntimeMetrics: Sendable {
    var inFlightCount: Int = 0
    var cooldownUntil: Date? = nil
    var consecutiveErrors: Int = 0
    var rateLimitCount: Int = 0
    var successCount: Int = 0
    var ewmaLatencyMs: Double = 0
    var lastUsedAt: Date? = nil

    func isInCooldown(now: Date = Date()) -> Bool {
        guard let until = cooldownUntil else { return false }
        return now < until
    }
}

extension ModelRouter {
    /// Day-1 benchmark prior table per role specialty (additive quality score before empirical EWMA takes over).
    static func day1PriorBonus(specialty: RoleSpecialty, modelId: String, providerKind: ProviderKind) -> (bonus: Double, expectedLatencyMs: Double) {
        let lower = modelId.lowercased()
        switch specialty {
        case .architectureLead:
            if lower.contains("claude") && (lower.contains("opus") || lower.contains("sonnet")) { return (18.0, 2600) }
            if lower.contains("o3") || lower.contains("gpt-5") { return (16.0, 2800) }
            if lower.contains("gemini-2.5-pro") || lower.contains("glm-5") || lower.contains("mistral-large") { return (15.0, 2400) }
            if lower.contains("deepseek-r1") || lower.contains("nemotron-super") || lower.contains("command-a") || lower.contains("glm-4.7") { return (13.0, 2100) }
        case .coding:
            if lower.contains("codex") || lower.contains("claude-sonnet") || lower.contains("coder") || lower.contains("codestral") || lower.contains("devstral") { return (17.0, 1900) }
            if lower.contains("deepseek") || lower.contains("gpt-5") || lower.contains("gpt-oss-120b") || lower.contains("qwen3-32b") || lower.contains("qwen-3-32b") { return (14.0, 2000) }
        case .securityAuditQA:
            if lower.contains("claude") || lower.contains("o3") || lower.contains("glm-5") || lower.contains("deepseek-r1") || lower.contains("nemotron-super") { return (16.0, 2400) }
            if lower.contains("gemini-2.5-pro") || lower.contains("mistral-large") || lower.contains("command-a") { return (13.0, 2200) }
        case .researchDocs:
            if lower.contains("gemini-2.5-flash") || lower.contains("flash") || lower.contains("qwen") || lower.contains("aya-expanse") { return (14.0, 1100) }
            if lower.contains("glm-4.7") || lower.contains("command-r") { return (12.0, 1500) }
        case .uiuxDesign:
            if lower.contains("claude-sonnet") || lower.contains("gemini-2.5") || lower.contains("gemma") || lower.contains("-vl") || lower.contains("pixtral") || lower.contains("glm-4.6v") { return (14.0, 1800) }
        case .devOpsDebug:
            if providerKind == .cerebras || providerKind == .groq || lower.contains("flash") || lower.contains("coder") || lower.contains("gpt-4.1") || lower.contains("8b-instant") { return (14.0, 900) }
        case .general:
            if providerKind == .claude || providerKind == .openai || providerKind == .gemini || providerKind == .nvidia || providerKind == .groq || providerKind == .cerebras { return (8.0, 1600) }
        }
        return (0.0, 2500)
    }

    static func computeEWMA(previous: Double, sample: Double, alpha: Double = 0.25) -> Double {
        guard previous > 0 else { return max(0, sample) }
        return alpha * max(0, sample) + (1.0 - alpha) * previous
    }

    static func calibrationKey(providerKind: ProviderKind, modelId: String, specialty: RoleSpecialty) -> String {
        "\(providerKind.rawValue.lowercased())|\(modelId.lowercased())|\(specialty.rawValue)"
    }

    /// Implements v8.0 empirical router score: 0.45*Pass@1 + 0.25*ToolValidity + 0.15*CacheHitRate + 0.15*LatencyScore (0...40 bonus scale).
    static func empiricalCalibrationScore(_ rec: EvalCalibrationRecord) -> Double {
        let clampedPass = max(0.0, min(1.0, rec.passAt1))
        let clampedTool = max(0.0, min(1.0, rec.toolValidity))
        let clampedCache = max(0.0, min(1.0, rec.cacheHitRate))
        let latencyScore = max(0.0, min(1.0, (6000.0 - rec.ewmaLatencyMs) / 5500.0))
        let normalized = 0.45 * clampedPass + 0.25 * clampedTool + 0.15 * clampedCache + 0.15 * latencyScore
        return normalized * 40.0
    }
}

enum RoleSpecialty: String, Sendable {
    case architectureLead
    case coding
    case securityAuditQA
    case researchDocs
    case uiuxDesign
    case devOpsDebug
    case general

    static func classify(name: String, title: String, prompt: String, hint: String = "") -> RoleSpecialty {
        func match(_ corpus: String) -> RoleSpecialty? {
            if corpus.contains("tasar") || corpus.contains("ui/ux") || corpus.contains("ui ") || corpus.contains(" ux") || corpus.contains("hig") || corpus.contains("görsel") || corpus.contains("design") {
                return .uiuxDesign
            }
            if corpus.contains("denet") || corpus.contains("güvenlik") || corpus.contains("security") || corpus.contains("audit") || corpus.contains("qa") || corpus.contains("kalite") || corpus.contains("test") {
                return .securityAuditQA
            }
            if corpus.contains("devops") || corpus.contains("ci/cd") || corpus.contains("deploy") || corpus.contains("hata ayık") || corpus.contains("debug") || corpus.contains("performans") || corpus.contains("build") {
                return .devOpsDebug
            }
            if corpus.contains("araştır") || corpus.contains("research") || corpus.contains("bilgi graf") || corpus.contains("graphify") || corpus.contains("doküman") || corpus.contains("analist") || corpus.contains("scout") {
                return .researchDocs
            }
            if corpus.contains("mimar") || corpus.contains("architect") || corpus.contains("lider") || corpus.contains("direktör") || corpus.contains("lead") || corpus.contains("stratej") {
                return .architectureLead
            }
            if corpus.contains("kod") || corpus.contains("swift") || corpus.contains("macos") || corpus.contains("ios") || corpus.contains("geliştir") || corpus.contains("yazılım") || corpus.contains("developer") || corpus.contains("engineer") || corpus.contains("full-stack") {
                return .coding
            }
            return nil
        }

        // Prioritize explicit agent identity/title before falling back to generic multi-role systemPrompt text
        if let fromIdentity = match("\(name) \(title) \(hint)".lowercased()) {
            return fromIdentity
        }
        return match(prompt.lowercased()) ?? .general
    }

    /// Ordered preference patterns from strongest fit to solid backup across active HTTP providers (including all 12 cardless free platforms).
    var preferredModelPatterns: [String] {
        switch self {
        case .architectureLead:
            return [
                "gemini-4-hydrogen-xhigh",
                "glm-5.3",
                "claude-opus-4-6-thinking",
                "gemini-2.5-pro",
                "gemini-4-hydrogen-high",
                "deepseek-ai/deepseek-r1",
                "nvidia/llama-3.3-nemotron-super-49b-v1.5",
                "mistral-large-latest",
                "nvidia/nemotron-3-ultra-550b-a55b:free",
                "deepseek/deepseek-r1:free",
                "glm-4.7-flash",
                "deepseek-ai/deepseek-v3.2",
                "command-a-03-2025",
                "deepseek-v4.1-flash",
                "llama-3.3-70b-versatile",
                "qwen3.8-flash-next"
            ]
        case .coding:
            return [
                "deepseek-v4.1-flash",
                "claude-sonnet-4-6",
                "gemini-4-hydrogen-high",
                "qwen/qwen3-coder-480b-a35b-instruct",
                "codestral-latest",
                "devstral-small-latest",
                "deepseek-ai/deepseek-v3.2",
                "@cf/qwen/qwen2.5-coder-32b-instruct",
                "Qwen/Qwen2.5-Coder-32B-Instruct",
                "DeepSeek-V3-0324",
                "qwen/qwen-2.5-coder-32b-instruct:free",
                "qwen3.8-flash-next",
                "qwen-3-32b",
                "qwen/qwen3-32b",
                "openai/gpt-oss-120b",
                "glm-4.7-flash",
                "gemini-2.5-flash",
                "llama-3.3-70b-versatile"
            ]
        case .securityAuditQA:
            return [
                "deepseek-ai/deepseek-r1",
                "deepseek/deepseek-r1:free",
                "DeepSeek-R1-0528",
                "glm-5.3",
                "gemini-2.5-pro",
                "claude-sonnet-4-6",
                "@cf/deepseek-ai/deepseek-r1-distill-qwen-32b",
                "nvidia/llama-3.3-nemotron-super-49b-v1.5",
                "mistral-large-latest",
                "command-a-03-2025",
                "nvidia/nemotron-3-ultra-550b-a55b:free",
                "deepseek-ai/deepseek-v3.2",
                "qwen3.8-flash-next",
                "llama-3.3-70b-versatile",
                "glm-4.7-flash"
            ]
        case .researchDocs:
            return [
                "gemini-2.5-flash",
                "qwen3.8-flash-next",
                "gemini-2.5-flash-lite",
                "gemini-3.8-flash-high",
                "glm-4.7-flash",
                "c4ai-aya-expanse-32b",
                "qwen-3-32b",
                "mistral-small-latest",
                "command-r-plus-08-2024",
                "inclusionai/ling-3.2-flash:free",
                "baidu/ernie-5.5-flash-preview:free",
                "nvidia/nemotron-3.5-lightning:free",
                "llama-3.3-70b-versatile",
                "glm-5.3"
            ]
        case .uiuxDesign:
            return [
                "gemma-4-31b",
                "google/gemma-4-31b-it:free",
                "pixtral-large-latest",
                "glm-4.6v-flash",
                "gemini-2.5-flash",
                "gemma-3-27b-it",
                "@cf/mistralai/mistral-small-3.1-24b-instruct",
                "gemini-4-hydrogen-medium",
                "qwen3-vl-30b",
                "nvidia/nemotron-3.5-super-vl:free",
                "glm-5.3",
                "qwen3.8-flash-next"
            ]
        case .devOpsDebug:
            return [
                "qwen-3-32b",
                "llama-3.3-70b-versatile",
                "llama-3.3-70b",
                "gemini-2.5-flash-lite",
                "@cf/meta/llama-3.1-8b-instruct-fast",
                "llama-3.1-8b-instant",
                "google/gemma-4-26b-a4b-it:free",
                "qwen3.8-flash-next",
                "gemini-4-hydrogen-medium",
                "glm-4.7-flash",
                "mistral-small-latest",
                "deepseek-v4.1-flash"
            ]
        case .general:
            return [
                "gemini-2.5-flash",
                "glm-5.3",
                "qwen3.8-flash-next",
                "deepseek-ai/deepseek-v3.2",
                "llama-3.3-70b-versatile",
                "qwen-3-32b",
                "glm-4.7-flash",
                "mistral-small-latest",
                "google/gemma-4-31b-it:free",
                "deepseek-v4.1-flash"
            ]
        }
    }

    var lowerPreferredPatterns: [String] {
        preferredModelPatterns.map { $0.lowercased() }
    }

    var recommendedTemplateKeyword: String {
        switch self {
        case .architectureLead: return "glm"
        case .coding: return "deepseek"
        case .securityAuditQA: return "glm"
        case .researchDocs: return "qwen"
        case .uiuxDesign: return "gemma"
        case .devOpsDebug: return "qwen"
        case .general: return "glm"
        }
    }
}

struct ModelSelectionDecision: Sendable {
    let provider: APIProviderConfig
    let modelId: String
    let fallbackModelIds: [String]
    let reason: String
    let specialty: RoleSpecialty
}

struct ModelCandidateSuggestion: Identifiable, Sendable {
    var id: String { "\(provider.id.uuidString):\(modelId)" }
    let provider: APIProviderConfig
    let modelId: String
    let score: Double
    let note: String
}

/// Role-optimal, load-aware, and availability-aware model router for agent hiring & template resolution.
enum ModelRouter: Sendable {
    private static let nonChatMarkers = [
        "ocr", "embedding", "embed-", "bge-", "reranker", "asr", "guard", "voxcpm", "clef", "laya",
        "lyria", "whisper", "tts", "dall-e", "imagen", "moderation", "audio-preview",
        "dots-3-note", "music", "video", "veo", "sora", "seedance", "kling",
        "wan-", "midjourney", "flux", "sdxl", "stable-diffusion", "image-gen", "speech",
        ":batch", "-batch"
    ]

    static func isChatCapableModel(_ modelId: String) -> Bool {
        let lower = modelId.lowercased()
        guard !lower.isEmpty else { return false }
        return !nonChatMarkers.contains { lower.contains($0) }
    }

    static func inferTemplateKeyword(name: String, title: String, prompt: String) -> String {
        RoleSpecialty.classify(name: name, title: title, prompt: prompt).recommendedTemplateKeyword
    }

    static func isVisionCapable(provider: APIProviderConfig, modelId: String) -> Bool {
        let lower = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return provider.capabilities.supportsVision }

        // Known text-only / code-only families must never receive binary image_url payloads
        let textOnlyMarkers = ["deepseek", "qwen3-coder", "qwen-coder", "codestral", "devstral", "glm-5", "minimax", "gpt-oss", ":free", "/free"]
        if textOnlyMarkers.contains(where: { lower.contains($0) }) {
            return false
        }

        if lower.contains("-vl") || lower.contains("vl-") || lower.contains("vision")
            || lower.contains("claude") || lower.contains("gemini")
            || lower.contains("gpt-5") || lower.contains("gpt-4o") || lower.contains("gpt-4.1")
            || lower.contains("gemma-4") || lower.contains("gemma-3")
            || lower.contains("pixtral") || lower.contains("glm-4v") || lower.contains("glm-4.6v")
            || lower.contains("mistral-small-3.1") || lower.contains("multimodal") {
            return true
        }

        // Aggregator gateways host mixed text + vision catalogs; unknown non-vision IDs default safe
        switch provider.kind {
        case .evren, .openRouter, .kilo, .opencodeZen, .routeway, .pollinations, .ovhcloud, .nvidia, .cloudflare, .zai, .mistral, .huggingface:
            return false
        default:
            return provider.capabilities.supportsVision
        }
    }

    static func selectModelForHire(
        name: String,
        title: String,
        systemPrompt: String,
        requestedModel: String,
        providers: [APIProviderConfig],
        existingAgents: [OfficeAgent],
        providerStatuses: [UUID: ProviderHealthStatus],
        providerCooldowns: [UUID: Date],
        modelMetrics: [ModelRouteKey: ModelRuntimeMetrics],
        requiresVision: Bool = false,
        evalCalibrations: [String: EvalCalibrationRecord] = [:],
        providerQuotaUsage: [UUID: ProviderQuotaUsage] = [:],
        preferZDR: Bool = false,
        now: Date = Date()
    ) -> ModelSelectionDecision {
        let specialty = RoleSpecialty.classify(name: name, title: title, prompt: systemPrompt, hint: requestedModel)
        let trimmedRequest = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerReq = trimmedRequest.lowercased()
        let isAutoRequest = isAutoToken(lowerReq)

        let eval = evaluateCandidatePool(
            specialty: specialty,
            requestedModel: trimmedRequest,
            isAutoRequest: isAutoRequest,
            providers: providers,
            existingAgents: existingAgents,
            providerStatuses: providerStatuses,
            providerCooldowns: providerCooldowns,
            modelMetrics: modelMetrics,
            now: now
        )
        let pool = eval.pool
        let scoringPool = eval.scoringPool
        let agentsPerModel = eval.agentsPerModel

        let lowerPatterns = specialty.lowerPreferredPatterns

        func isProviderCooled(_ id: UUID) -> Bool {
            guard let until = providerCooldowns[id] else { return false }
            return now < until
        }

        func scoreCandidate(provider p: APIProviderConfig, model m: String) -> (score: Double, note: String) {
            evaluateSingleCandidate(
                provider: p,
                model: m,
                specialty: specialty,
                lowerPatterns: lowerPatterns,
                lowerReq: lowerReq,
                isAutoRequest: isAutoRequest,
                requiresVision: requiresVision,
                agentsPerModel: agentsPerModel,
                busyAgentsPerModel: eval.busyAgentsPerModel,
                agentsPerProvider: eval.agentsPerProvider,
                inFlightByProvider: eval.inFlightByProvider,
                providerStatuses: providerStatuses,
                providerCooldowns: providerCooldowns,
                modelMetrics: modelMetrics,
                evalCalibrations: evalCalibrations,
                providerQuotaUsage: providerQuotaUsage,
                preferZDR: preferZDR,
                now: now
            )
        }

        // Check if caller requested a specific exact model that is healthy, idle, and has quota/concurrency headroom
        if !isAutoRequest,
           let exactMatch = scoringPool.first(where: { $0.model.lowercased() == lowerReq }) {
            let key = ModelRouteKey(providerId: exactMatch.provider.id, modelId: exactMatch.model)
            let metrics = modelMetrics[key]
            let isHealthy = exactMatch.provider.isEnabled
                && exactMatch.provider.isConfigured
                && !isProviderCooled(exactMatch.provider.id)
                && providerStatuses[exactMatch.provider.id]?.isOnline != false
                && (metrics?.isInCooldown(now: now) != true)
                && (metrics?.consecutiveErrors ?? 0) == 0
            let inFlight = metrics?.inFlightCount ?? 0
            let provInFlight = eval.inFlightByProvider[exactMatch.provider.id, default: 0]
            let cap = exactMatch.provider.kind.quotaProfile.recommendedMaxConcurrency
            let providerSaturated = provInFlight >= cap
            let quotaExhausted = isQuotaExhausted(provider: exactMatch.provider, usage: providerQuotaUsage[exactMatch.provider.id], now: now)
            let assigned = agentsPerModel[exactMatch.model.lowercased(), default: 0]
            let hasIdleHealthyAlternative = scoringPool.contains { alt in
                alt.model.lowercased() != exactMatch.model.lowercased()
                && (!(providerSaturated || quotaExhausted) || alt.provider.id != exactMatch.provider.id)
                && !isProviderCooled(alt.provider.id)
                && providerStatuses[alt.provider.id]?.isOnline != false
                && !isQuotaExhausted(provider: alt.provider, usage: providerQuotaUsage[alt.provider.id], now: now)
                && (modelMetrics[ModelRouteKey(providerId: alt.provider.id, modelId: alt.model)]?.isInCooldown(now: now) != true)
                && (modelMetrics[ModelRouteKey(providerId: alt.provider.id, modelId: alt.model)]?.inFlightCount ?? 0) == 0
            }

            // If a non-coding specialist was given a generic deepseek request while a stronger idle specialist exists,
            // let the full role+load scorer choose instead of blindly locking onto deepseek.
            let isGenericDeepseekForSpecialist = lowerReq.contains("deepseek")
                && specialty != .coding
                && specialty != .general
                && hasIdleHealthyAlternative

            if isHealthy && inFlight == 0 && !( (providerSaturated || quotaExhausted) && hasIdleHealthyAlternative ) && (assigned == 0 || !hasIdleHealthyAlternative) && !isGenericDeepseekForSpecialist {
                let fallbacks = buildDiverseFallbacks(
                    selected: exactMatch,
                    pool: pool,
                    scoreCandidate: scoreCandidate
                )
                return ModelSelectionDecision(
                    provider: exactMatch.provider,
                    modelId: exactMatch.model,
                    fallbackModelIds: fallbacks,
                    reason: "İstenen model hazır ve kotası uygun (\(exactMatch.provider.kind.quotaProfile.quotaBadge))",
                    specialty: specialty
                )
            }
        }

        // Score uncooled pool (or full pool if every candidate is cooled) and pick optimal role+load-balanced model
        let scored = scoringPool.map { item -> (provider: APIProviderConfig, model: String, score: Double, note: String) in
            let s = scoreCandidate(provider: item.provider, model: item.model)
            return (item.provider, item.model, s.score, s.note)
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.model < rhs.model
        }

        let chosen = scored.first ?? (
            provider: providers.first ?? APIProviderConfig.defaultProviders()[0],
            model: trimmedRequest.isEmpty ? "gemini-4-hydrogen-xhigh" : trimmedRequest,
            score: 0,
            note: "varsayılan"
        )

        let fallbacks = buildDiverseFallbacks(
            selected: (chosen.provider, chosen.model),
            pool: pool,
            scoreCandidate: scoreCandidate
        )

        let reasonPrefix: String
        if !isAutoRequest && chosen.model.lowercased() != lowerReq {
            reasonPrefix = "'\(trimmedRequest)' yoğun/beklemede veya role göre daha uygun aday seçildi"
        } else {
            reasonPrefix = "Rol (\(specialty.rawValue)) + yük dengesi seçimi"
        }
        let reasonText = chosen.note.isEmpty ? reasonPrefix : "\(reasonPrefix) [\(chosen.note)]"

        return ModelSelectionDecision(
            provider: chosen.provider,
            modelId: chosen.model,
            fallbackModelIds: fallbacks,
            reason: reasonText,
            specialty: specialty
        )
    }

    private static func isAutoToken(_ lower: String) -> Bool {
        ["", "auto", "best", "recommended", "otomatik", "smart"].contains(lower)
    }

    private static func evaluateCandidatePool(
        specialty: RoleSpecialty,
        requestedModel: String,
        isAutoRequest: Bool,
        providers: [APIProviderConfig],
        existingAgents: [OfficeAgent],
        providerStatuses: [UUID: ProviderHealthStatus],
        providerCooldowns: [UUID: Date],
        modelMetrics: [ModelRouteKey: ModelRuntimeMetrics],
        now: Date
    ) -> (
        pool: [(provider: APIProviderConfig, model: String)],
        scoringPool: [(provider: APIProviderConfig, model: String)],
        agentsPerModel: [String: Int],
        busyAgentsPerModel: [String: Int],
        agentsPerProvider: [UUID: Int],
        inFlightByProvider: [UUID: Int]
    ) {
        let enabledConfigured = providers.filter { $0.isEnabled && $0.isConfigured }
        let onlineConfigured = enabledConfigured.filter { providerStatuses[$0.id]?.isOnline != false }
        let usableProviders = !onlineConfigured.isEmpty
            ? onlineConfigured
            : (!enabledConfigured.isEmpty ? enabledConfigured : providers.filter { $0.isConfigured })
        let fallbackBaseProviders = usableProviders.isEmpty ? providers : usableProviders

        var pool: [(provider: APIProviderConfig, model: String)] = []
        for p in fallbackBaseProviders {
            let candidates = p.uniqueModels.filter { isChatCapableModel($0) }
            let list = candidates.isEmpty ? [p.defaultModel].filter { !$0.isEmpty } : candidates
            for m in list { pool.append((p, m)) }
        }
        if pool.isEmpty, let firstP = providers.first {
            let m = firstP.defaultModel.isEmpty ? "gemini-4-hydrogen-xhigh" : firstP.defaultModel
            pool.append((firstP, m))
        }

        var agentsPerModel: [String: Int] = [:]
        var busyAgentsPerModel: [String: Int] = [:]
        var agentsPerProvider: [UUID: Int] = [:]
        for a in existingAgents {
            let mk = a.modelId.lowercased()
            agentsPerModel[mk, default: 0] += 1
            if a.status.isBusy { busyAgentsPerModel[mk, default: 0] += 1 }
            agentsPerProvider[a.providerId, default: 0] += 1
        }

        var inFlightByProvider: [UUID: Int] = [:]
        for (k, v) in modelMetrics where v.inFlightCount > 0 {
            inFlightByProvider[k.providerId, default: 0] += v.inFlightCount
        }

        let uncooledPool = pool.filter { item in
            let cooledProv = providerCooldowns[item.provider.id].map { now < $0 } ?? false
            let key = ModelRouteKey(providerId: item.provider.id, modelId: item.model)
            return !cooledProv && (modelMetrics[key]?.isInCooldown(now: now) != true)
        }
        let scoringPool = uncooledPool.isEmpty ? pool : uncooledPool
        return (pool, scoringPool, agentsPerModel, busyAgentsPerModel, agentsPerProvider, inFlightByProvider)
    }

    private static func isQuotaExhausted(
        provider p: APIProviderConfig,
        usage: ProviderQuotaUsage?,
        now: Date
    ) -> Bool {
        guard let usage else { return false }
        let prof = p.kind.quotaProfile
        if let remMin = usage.serverRemainingRequestsMinute,
           let updated = usage.serverUpdatedAt,
           now.timeIntervalSince(updated) < 60,
           remMin <= 0 {
            return true
        }
        if let remDay = usage.serverRemainingRequestsDay,
           let updated = usage.serverUpdatedAt,
           now.timeIntervalSince(updated) < 3600,
           remDay <= 0 {
            return true
        }
        if let rpm = prof.requestsPerMinute, usage.requestsLastMinute(now: now) >= rpm {
            return true
        }
        if let rpd = prof.requestsPerDay, usage.requestsToday(now: now) >= rpd {
            return true
        }
        return false
    }

    private static func quotaHeadroomAdjustment(
        provider p: APIProviderConfig,
        modelLower lowerM: String,
        provInFlight: Int,
        usage: ProviderQuotaUsage?,
        preferZDR: Bool,
        now: Date
    ) -> (delta: Double, notes: [String]) {
        let profile = p.kind.quotaProfile
        var delta = 0.0
        var notes: [String] = []

        // 1. Concurrency cap enforcement (critical for Z.ai=1, Cohere=2, EVREN=3, Mistral=3)
        let concCap = profile.recommendedMaxConcurrency
        if provInFlight >= concCap {
            delta -= 220.0
            notes.append("eşzamanlı sınır(\(provInFlight)/\(concCap))")
        } else if concCap >= 2 && provInFlight == concCap - 1 {
            delta -= 24.0
        }

        // 2. RPM / Daily / Monthly request quota awareness
        let rpmUsed = usage?.requestsLastMinute(now: now) ?? 0
        let rpdUsed = usage?.requestsToday(now: now) ?? 0
        if let remMin = usage?.serverRemainingRequestsMinute,
           let updated = usage?.serverUpdatedAt,
           now.timeIntervalSince(updated) < 60 {
            if remMin <= 0 {
                delta -= 185.0
                notes.append("sunucu dk kotası bitti")
            } else if remMin <= 3 {
                delta -= 45.0
                notes.append("kalan \(remMin)/dk")
            }
        } else if let rpmLimit = profile.requestsPerMinute {
            if rpmUsed >= rpmLimit {
                delta -= 185.0
                notes.append("dk kotası dolu(\(rpmUsed)/\(rpmLimit))")
            } else if rpmUsed >= max(1, Int(Double(rpmLimit) * 0.75)) {
                delta -= 45.0
                notes.append("dk kotası azaldı(\(rpmLimit - rpmUsed) kaldı)")
            }
        }

        if let remDay = usage?.serverRemainingRequestsDay,
           let updated = usage?.serverUpdatedAt,
           now.timeIntervalSince(updated) < 3600 {
            if remDay <= 0 {
                delta -= 160.0
                notes.append("günlük sunucu kotası bitti")
            } else if remDay <= 10 {
                delta -= 55.0
                notes.append("kalan \(remDay)/gün")
            }
        } else if let rpdBudget = profile.requestsPerDay, rpdBudget > 0 {
            let frac = Double(rpdUsed) / Double(rpdBudget)
            if frac >= 0.95 {
                delta -= 145.0
                notes.append("günlük kota tükendi(\(rpdUsed)/\(rpdBudget))")
            } else if frac >= 0.75 {
                delta -= 55.0
                notes.append("günlük kota %\(Int(frac * 100))(\(rpdUsed)/\(rpdBudget))")
            } else if rpdBudget <= 60 {
                // Conserve scarce daily/monthly free pools (OpenRouter 50/day, Cohere 1000/mo) when higher-quota providers exist
                delta -= 12.0
                notes.append("tasarruflu kota(\(rpdBudget)/gün)")
            } else if rpdBudget >= 1000 && frac < 0.50 {
                delta += 12.0
                notes.append("geniş günlük kota")
            }
        } else if p.kind == .nvidia {
            delta += 14.0
            notes.append("40/dk limitsiz gün")
        } else if p.kind == .mistral {
            delta += 8.0
            notes.append("yüksek aylık token")
        }

        if let hits = usage?.rateLimitHits, hits > 0 {
            delta -= Double(min(4, hits)) * 22.0
        }

        if p.kind == .cloudflare {
            if lowerM.contains("70b") {
                delta -= 8.0
            } else if lowerM.contains("8b") || lowerM.contains("32b") || lowerM.contains("24b") {
                delta += 6.0
                notes.append("neuron verimli")
            }
        }
        if p.kind == .cerebras || p.kind == .groq {
            delta += 7.0
            notes.append("yüksek tok/sn")
        }
        if preferZDR && profile.allowsTrainingOnFreeTier {
            delta -= 65.0
            notes.append("ZDR uyumsuz")
        }
        return (delta, notes)
    }

    private static func evaluateSingleCandidate(
        provider p: APIProviderConfig,
        model m: String,
        specialty: RoleSpecialty,
        lowerPatterns: [String],
        lowerReq: String,
        isAutoRequest: Bool,
        requiresVision: Bool = false,
        agentsPerModel: [String: Int],
        busyAgentsPerModel: [String: Int],
        agentsPerProvider: [UUID: Int],
        inFlightByProvider: [UUID: Int],
        providerStatuses: [UUID: ProviderHealthStatus],
        providerCooldowns: [UUID: Date],
        modelMetrics: [ModelRouteKey: ModelRuntimeMetrics],
        evalCalibrations: [String: EvalCalibrationRecord] = [:],
        providerQuotaUsage: [UUID: ProviderQuotaUsage] = [:],
        preferZDR: Bool = false,
        now: Date
    ) -> (score: Double, note: String) {
        let lowerM = m.lowercased()
        let key = ModelRouteKey(providerId: p.id, modelId: m)
        let metrics = modelMetrics[key]
        var score = 0.0
        var reasons: [String] = []

        if let exactIdx = lowerPatterns.firstIndex(of: lowerM) {
            score += Double(124 - exactIdx * 8)
            reasons.append("rol #\(exactIdx + 1)")
        } else if let partialIdx = lowerPatterns.firstIndex(where: { lowerM.contains($0) || $0.contains(lowerM) }) {
            score += Double(94 - partialIdx * 7)
            reasons.append("rol ailesi")
        } else {
            switch specialty {
            case .coding:
                if lowerM.contains("coder") || lowerM.contains("deepseek") || lowerM.contains("sonnet") || lowerM.contains("codestral") || lowerM.contains("devstral") { score += 55 }
            case .securityAuditQA, .architectureLead:
                if lowerM.contains("opus") || lowerM.contains("glm") || lowerM.contains("ultra") || lowerM.contains("hydrogen") || lowerM.contains("-r1") || lowerM.contains("reasoning") || lowerM.contains("mistral-large") || lowerM.contains("command-a") { score += 55 }
            case .researchDocs:
                if lowerM.contains("flash") || lowerM.contains("ling") || lowerM.contains("ernie") || lowerM.contains("lightning") || lowerM.contains("neon") || lowerM.contains("aya") { score += 52 }
            case .uiuxDesign:
                if lowerM.contains("gemma") || lowerM.contains("-vl") || lowerM.contains("omni") || lowerM.contains("vision") || lowerM.contains("pixtral") || lowerM.contains("4.6v") { score += 52 }
            case .devOpsDebug:
                if lowerM.contains("flash") || lowerM.contains("gemma-4-26b") || lowerM.contains("coder") || lowerM.contains("70b") || lowerM.contains("32b") { score += 50 }
            case .general:
                if lowerM.contains("glm") || lowerM.contains("hydrogen") || lowerM.contains("qwen") { score += 45 }
            }
        }

        if p.kind == .claude || p.kind == .openai || p.kind == .gemini { score += 10 }
        else if p.kind == .evren || p.kind == .antigravityCLI { score += 8 }
        else if p.kind == .groq || p.kind == .nvidia || p.kind == .cerebras { score += 8 }
        else if p.kind == .kilo || p.kind == .opencodeZen || p.kind == .routeway || p.kind == .pollinations || p.kind == .ovhcloud || p.kind == .sambanova || p.kind == .mistral || p.kind == .zai { score += 6 }
        else if lowerM.contains(":free") || lowerM.contains("/free") || lowerM.hasSuffix("-free") || lowerM == "big-pickle" { score += 8 }

        // Day-1 prior decays smoothly as empirical turn outcomes accumulate
        let empiricalAttempts = (metrics?.successCount ?? 0) + (metrics?.consecutiveErrors ?? 0)
        let priorWeight = max(0.25, 1.0 - Double(empiricalAttempts) * 0.15)
        let day1 = day1PriorBonus(specialty: specialty, modelId: m, providerKind: p.kind)
        if day1.bonus > 0 {
            score += day1.bonus * priorWeight
        }
        if let cal = evalCalibrations[calibrationKey(providerKind: p.kind, modelId: m, specialty: specialty)] {
            let calWeight = min(1.0, Double(max(1, cal.sampleCount)) / 5.0)
            score += empiricalCalibrationScore(cal) * calWeight
            if cal.passAt1 >= 0.85 { reasons.append("empirik kalibre") }
        }
        if lowerM == "auto" || lowerM.hasSuffix("/auto") || lowerM == "openrouter/free" || lowerM == "kilo-auto/free" { score -= 28 }
        if requiresVision {
            if isVisionCapable(provider: p, modelId: m) {
                score += 120
                reasons.append("görüntü (vision)")
            } else {
                score -= 180
                reasons.append("görüntü uyumsuz")
            }
        }

        if !isAutoRequest {
            if lowerM == lowerReq { score += 85; reasons.append("istenen model") }
            else if lowerM.contains(lowerReq) { score += 55; reasons.append("istenen anahtar") }
        }

        let onlineStatus = providerStatuses[p.id]
        if onlineStatus?.isOnline == false { score -= 500; reasons.append("çevrimdışı") }
        if let until = providerCooldowns[p.id], now < until { score -= 320; reasons.append("sağlayıcı beklemede") }
        if metrics?.isInCooldown(now: now) == true { score -= 280; reasons.append("model beklemede") }

        let inFlight = metrics?.inFlightCount ?? 0
        if inFlight > 0 { score -= Double(inFlight) * 145.0; reasons.append("aktif yoğunluk(\(inFlight))") }
        let provInFlight = inFlightByProvider[p.id, default: 0]
        if provInFlight > 0 { score -= Double(provInFlight) * 30.0 }

        let quotaAdj = quotaHeadroomAdjustment(
            provider: p,
            modelLower: lowerM,
            provInFlight: provInFlight,
            usage: providerQuotaUsage[p.id],
            preferZDR: preferZDR,
            now: now
        )
        score += quotaAdj.delta
        reasons.append(contentsOf: quotaAdj.notes)

        let assignedCount = agentsPerModel[lowerM, default: 0]
        let busyCount = busyAgentsPerModel[lowerM, default: 0]
        if assignedCount == 0 {
            score += 42.0
            reasons.append("yeni çeşitlilik")
        } else {
            score -= Double(assignedCount) * 68.0
            reasons.append("ekip dağılımı(\(assignedCount))")
        }
        if busyCount > 0 { score -= Double(busyCount) * 65.0 }
        let provAgents = agentsPerProvider[p.id, default: 0]
        if provAgents >= 2 { score -= Double(provAgents - 1) * 10.0 }

        if let mStat = metrics {
            if mStat.consecutiveErrors > 0 { score -= Double(mStat.consecutiveErrors) * 60.0 }
            if mStat.rateLimitCount > 0 { score -= Double(min(4, mStat.rateLimitCount)) * 25.0 }
            let attempts = mStat.successCount + mStat.consecutiveErrors
            if attempts > 0 {
                let successRatio = Double(mStat.successCount) / Double(attempts)
                score += (successRatio - 0.5) * 28.0
                if mStat.successCount >= 3 && mStat.consecutiveErrors == 0 {
                    score += 8.0
                    reasons.append("yüksek güvenilirlik")
                }
            }
            if mStat.ewmaLatencyMs > 0 {
                let latencyDelta = max(-22.0, min(14.0, (7000.0 - mStat.ewmaLatencyMs) / 500.0))
                score += latencyDelta
            }
        }
        if let lat = onlineStatus?.latencyMs, onlineStatus?.isOnline == true, lat > 0 {
            if lat < 400 { score += 6 }
            else if lat > 2500 { score -= 12 }
        }
        return (score, reasons.joined(separator: ", "))
    }

    /// Returns top diverse healthy candidates across active HTTP providers using the shared router scorer.
    static func suggestTopCandidates(
        name: String,
        title: String,
        systemPrompt: String,
        providers: [APIProviderConfig],
        existingAgents: [OfficeAgent],
        providerStatuses: [UUID: ProviderHealthStatus],
        providerCooldowns: [UUID: Date],
        modelMetrics: [ModelRouteKey: ModelRuntimeMetrics],
        limit: Int = 6,
        evalCalibrations: [String: EvalCalibrationRecord] = [:],
        providerQuotaUsage: [UUID: ProviderQuotaUsage] = [:],
        preferZDR: Bool = false,
        now: Date = Date()
    ) -> [ModelCandidateSuggestion] {
        let specialty = RoleSpecialty.classify(name: name, title: title, prompt: systemPrompt)
        let eval = evaluateCandidatePool(
            specialty: specialty,
            requestedModel: "auto",
            isAutoRequest: true,
            providers: providers,
            existingAgents: existingAgents,
            providerStatuses: providerStatuses,
            providerCooldowns: providerCooldowns,
            modelMetrics: modelMetrics,
            now: now
        )
        let lowerPatterns = specialty.lowerPreferredPatterns
        let raw = eval.scoringPool.map { item -> ModelCandidateSuggestion in
            let res = evaluateSingleCandidate(
                provider: item.provider,
                model: item.model,
                specialty: specialty,
                lowerPatterns: lowerPatterns,
                lowerReq: "auto",
                isAutoRequest: true,
                agentsPerModel: eval.agentsPerModel,
                busyAgentsPerModel: eval.busyAgentsPerModel,
                agentsPerProvider: eval.agentsPerProvider,
                inFlightByProvider: eval.inFlightByProvider,
                providerStatuses: providerStatuses,
                providerCooldowns: providerCooldowns,
                modelMetrics: modelMetrics,
                evalCalibrations: evalCalibrations,
                providerQuotaUsage: providerQuotaUsage,
                preferZDR: preferZDR,
                now: now
            )
            return ModelCandidateSuggestion(provider: item.provider, modelId: item.model, score: res.score, note: res.note)
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.modelId < rhs.modelId
        }

        var selected: [ModelCandidateSuggestion] = []
        var countPerProv: [UUID: Int] = [:]
        var seenModels: Set<String> = []
        for item in raw where countPerProv[item.provider.id, default: 0] < 2 {
            if seenModels.insert(item.modelId.lowercased()).inserted {
                selected.append(item)
                countPerProv[item.provider.id, default: 0] += 1
                if selected.count >= limit { return selected }
            }
        }
        for item in raw where seenModels.insert(item.modelId.lowercased()).inserted {
            selected.append(item)
            if selected.count >= limit { break }
        }
        return selected
    }

    private static func buildDiverseFallbacks(
        selected: (provider: APIProviderConfig, model: String),
        pool: [(provider: APIProviderConfig, model: String)],
        scoreCandidate: (APIProviderConfig, String) -> (score: Double, note: String)
    ) -> [String] {
        let ranked = pool
            .filter { !($0.provider.id == selected.provider.id && $0.model == selected.model) }
            .map { item -> (provider: APIProviderConfig, model: String, score: Double) in
                (item.provider, item.model, scoreCandidate(item.provider, item.model).score)
            }
            .sorted { $0.score > $1.score }

        var out: [String] = []
        // First pick up to 3 top candidates from DIFFERENT providers for resilient cross-provider failover
        var seenProviders: Set<UUID> = [selected.provider.id]
        for item in ranked where !seenProviders.contains(item.provider.id) {
            if !out.contains(item.model) {
                out.append(item.model)
                seenProviders.insert(item.provider.id)
            }
            if out.count >= 3 { break }
        }
        // Then add top same-provider or remaining models up to 6 total fallbacks
        for item in ranked {
            if !out.contains(item.model) {
                out.append(item.model)
            }
            if out.count >= 6 { break }
        }
        return out
    }
}
