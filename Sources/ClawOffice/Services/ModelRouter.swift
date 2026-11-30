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
            if lower.contains("gemini-2.5-pro") || lower.contains("glm-5") { return (15.0, 2400) }
        case .coding:
            if lower.contains("codex") || lower.contains("claude-sonnet") || lower.contains("coder") { return (17.0, 1900) }
            if lower.contains("deepseek") || lower.contains("gpt-5") { return (14.0, 2100) }
        case .securityAuditQA:
            if lower.contains("claude") || lower.contains("o3") || lower.contains("glm-5") { return (16.0, 2500) }
        case .researchDocs:
            if lower.contains("gemini-2.5-flash") || lower.contains("flash") || lower.contains("qwen") { return (14.0, 1100) }
        case .uiuxDesign:
            if lower.contains("claude-sonnet") || lower.contains("gemini-2.5") || lower.contains("gemma") || lower.contains("-vl") { return (14.0, 1800) }
        case .devOpsDebug:
            if lower.contains("flash") || lower.contains("coder") || lower.contains("gpt-4.1") { return (13.0, 1300) }
        case .general:
            if providerKind == .claude || providerKind == .openai || providerKind == .gemini { return (8.0, 1800) }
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

    /// Ordered preference patterns from strongest fit to solid backup across active HTTP providers.
    var preferredModelPatterns: [String] {
        switch self {
        case .architectureLead:
            return [
                "gemini-4-hydrogen-xhigh",
                "glm-5.3",
                "claude-opus-4-6-thinking",
                "gemini-4-hydrogen-high",
                "nvidia/nemotron-3-ultra-550b-a55b:free",
                "deepseek/deepseek-r1:free",
                "deepseek-v4.1-flash",
                "google/gemma-4-31b-it:free",
                "llama-3.3-70b-versatile",
                "qwen3.8-flash-next"
            ]
        case .coding:
            return [
                "deepseek-v4.1-flash",
                "claude-sonnet-4-6",
                "gemini-4-hydrogen-high",
                "qwen/qwen-2.5-coder-32b-instruct:free",
                "qwen3.8-flash-next",
                "google/gemma-4-26b-a4b-it:free",
                "glm-5.3",
                "deepseek/deepseek-r1:free",
                "llama-3.3-70b-versatile",
                "kilo-auto/free"
            ]
        case .securityAuditQA:
            return [
                "deepseek/deepseek-r1:free",
                "glm-5.3",
                "claude-sonnet-4-6",
                "gemini-4-hydrogen-high",
                "nvidia/nemotron-3-ultra-550b-a55b:free",
                "qwen3.8-flash-next",
                "deepseek-v4.1-flash",
                "llama-3.3-70b-versatile",
                "openrouter/free"
            ]
        case .researchDocs:
            return [
                "qwen3.8-flash-next",
                "gemini-3.8-flash-high",
                "inclusionai/ling-3.2-flash:free",
                "baidu/ernie-5.5-flash-preview:free",
                "nvidia/nemotron-3.5-lightning:free",
                "google/gemini-4-neon",
                "llama-3.3-70b-versatile",
                "glm-5.3",
                "deepseek-v4.1-flash"
            ]
        case .uiuxDesign:
            return [
                "gemma-4-31b",
                "google/gemma-4-31b-it:free",
                "gemini-4-hydrogen-medium",
                "qwen3-vl-30b",
                "nvidia/nemotron-3.5-super-vl:free",
                "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free",
                "google/gemma-4-26b-a4b-it:free",
                "glm-5.3",
                "qwen3.8-flash-next"
            ]
        case .devOpsDebug:
            return [
                "google/gemma-4-26b-a4b-it:free",
                "qwen3.8-flash-next",
                "gemini-4-hydrogen-medium",
                "llama-3.3-70b-versatile",
                "qwen/qwen-2.5-coder-32b-instruct:free",
                "deepseek-v4.1-flash",
                "nvidia/nemotron-3.5-lightning:free",
                "glm-5.3"
            ]
        case .general:
            return [
                "glm-5.3",
                "qwen3.8-flash-next",
                "gemini-4-hydrogen-high",
                "google/gemma-4-31b-it:free",
                "deepseek-v4.1-flash",
                "gemma-4-31b",
                "llama-3.3-70b-versatile",
                "kilo-auto/free"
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
        "ocr", "embedding", "reranker", "asr", "guard", "voxcpm", "clef", "laya",
        "lyria", "whisper", "tts", "dall-e", "imagen", "moderation", "audio-preview",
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
            || lower.contains("pixtral") || lower.contains("glm-4v") || lower.contains("multimodal") {
            return true
        }

        // Aggregator gateways host mixed text + vision catalogs; unknown non-vision IDs default safe
        switch provider.kind {
        case .evren, .openRouter, .kilo:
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
                now: now
            )
        }

        // Check if caller requested a specific exact model that is healthy, idle, and not oversaturated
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
            let evrenSaturated = exactMatch.provider.kind == .evren && provInFlight >= 3
            let assigned = agentsPerModel[exactMatch.model.lowercased(), default: 0]
            let hasIdleHealthyAlternative = scoringPool.contains { alt in
                alt.model.lowercased() != exactMatch.model.lowercased()
                && (!evrenSaturated || alt.provider.id != exactMatch.provider.id)
                && !isProviderCooled(alt.provider.id)
                && providerStatuses[alt.provider.id]?.isOnline != false
                && (modelMetrics[ModelRouteKey(providerId: alt.provider.id, modelId: alt.model)]?.isInCooldown(now: now) != true)
                && (modelMetrics[ModelRouteKey(providerId: alt.provider.id, modelId: alt.model)]?.inFlightCount ?? 0) == 0
            }

            // If a non-coding specialist was given a generic deepseek request while a stronger idle specialist exists,
            // let the full role+load scorer choose instead of blindly locking onto deepseek.
            let isGenericDeepseekForSpecialist = lowerReq.contains("deepseek")
                && specialty != .coding
                && specialty != .general
                && hasIdleHealthyAlternative

            if isHealthy && inFlight == 0 && !(evrenSaturated && hasIdleHealthyAlternative) && (assigned == 0 || !hasIdleHealthyAlternative) && !isGenericDeepseekForSpecialist {
                let fallbacks = buildDiverseFallbacks(
                    selected: exactMatch,
                    pool: pool,
                    scoreCandidate: scoreCandidate
                )
                return ModelSelectionDecision(
                    provider: exactMatch.provider,
                    modelId: exactMatch.model,
                    fallbackModelIds: fallbacks,
                    reason: "İstenen model hazır ve boşta",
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
        now: Date
    ) -> (score: Double, note: String) {
        let lowerM = m.lowercased()
        let key = ModelRouteKey(providerId: p.id, modelId: m)
        let metrics = modelMetrics[key]
        var score = 0.0
        var reasons: [String] = []

        if let exactIdx = lowerPatterns.firstIndex(of: lowerM) {
            score += Double(124 - exactIdx * 11)
            reasons.append("rol #\(exactIdx + 1)")
        } else if let partialIdx = lowerPatterns.firstIndex(where: { lowerM.contains($0) || $0.contains(lowerM) }) {
            score += Double(94 - partialIdx * 9)
            reasons.append("rol ailesi")
        } else {
            switch specialty {
            case .coding:
                if lowerM.contains("coder") || lowerM.contains("deepseek") || lowerM.contains("sonnet") || lowerM.contains("codestral") { score += 55 }
            case .securityAuditQA, .architectureLead:
                if lowerM.contains("opus") || lowerM.contains("glm") || lowerM.contains("ultra") || lowerM.contains("hydrogen") || lowerM.contains("-r1") || lowerM.contains("reasoning") { score += 55 }
            case .researchDocs:
                if lowerM.contains("flash") || lowerM.contains("ling") || lowerM.contains("ernie") || lowerM.contains("lightning") || lowerM.contains("neon") { score += 52 }
            case .uiuxDesign:
                if lowerM.contains("gemma") || lowerM.contains("-vl") || lowerM.contains("omni") || lowerM.contains("vision") { score += 52 }
            case .devOpsDebug:
                if lowerM.contains("flash") || lowerM.contains("gemma-4-26b") || lowerM.contains("coder") || lowerM.contains("70b") { score += 50 }
            case .general:
                if lowerM.contains("glm") || lowerM.contains("hydrogen") || lowerM.contains("qwen") { score += 45 }
            }
        }

        if p.kind == .claude || p.kind == .openai || p.kind == .gemini { score += 10 }
        else if p.kind == .evren || p.kind == .antigravityCLI { score += 8 }
        else if p.kind == .groq { score += 6 }
        else if lowerM.contains(":free") || lowerM.contains("/free") { score += 8 }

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
        if lowerM == "auto" || lowerM.hasSuffix("/auto") || lowerM == "openrouter/free" || lowerM == "kilo-auto/free" { score -= 10 }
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
        if p.kind == .evren && provInFlight >= 3 { score -= 220.0; reasons.append("EVREN eşzamanlı sınır(\(provInFlight)/4)") }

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
