import Foundation

/// Cost and token evaluation result returned before/after each turn chunk.
enum BudgetEvaluation: Equatable, Sendable {
    case ok(taskUSD: Double, dailyUSD: Double)
    case warning(message: String, taskUSD: Double, dailyUSD: Double)
    case exceeded(reason: String, taskUSD: Double, dailyUSD: Double)

    var isExceeded: Bool {
        if case .exceeded = self { return true }
        return false
    }
}

struct ModelPriceRate: Codable, Hashable, Sendable {
    /// USD per 1M tokens
    var inputPerMillion: Double
    var outputPerMillion: Double
    /// Cache read multiplier relative to inputPerMillion (e.g. 0.10 for Claude/OpenRouter, 0.25 for Gemini/OpenAI)
    var cacheReadMultiplier: Double

    static let zero = ModelPriceRate(inputPerMillion: 0.0, outputPerMillion: 0.0, cacheReadMultiplier: 1.0)
}

/// Thread-safe dynamic pricing registry and per-task / daily USD + token circuit breaker.
final class BudgetGuardService: @unchecked Sendable {
    static let shared = BudgetGuardService()

    private let lock = NSLock()
    private var dynamicRates: [String: ModelPriceRate] = [:]
    private var dailyDayKey: String = ""
    private var dailySpendUSD: Double = 0.0
    private var taskSpendUSD: [UUID: Double] = [:]
    private var taskTokens: [UUID: Int] = [:]
    private var taskTurns: [UUID: Int] = [:]
    private var warningEmittedForTask: Set<UUID> = []

    private static let builtInRates: [(pattern: String, rate: ModelPriceRate)] = [
        (":free", .zero),
        ("-free", .zero),
        ("big-pickle", .zero),
        ("openai-fast", .zero),
        ("kilo-auto/free", .zero),
        ("openrouter/free", .zero),
        ("claude-opus", ModelPriceRate(inputPerMillion: 15.0, outputPerMillion: 75.0, cacheReadMultiplier: 0.10)),
        ("claude-sonnet", ModelPriceRate(inputPerMillion: 3.0, outputPerMillion: 15.0, cacheReadMultiplier: 0.10)),
        ("claude-haiku", ModelPriceRate(inputPerMillion: 0.80, outputPerMillion: 4.0, cacheReadMultiplier: 0.10)),
        ("gpt-6", ModelPriceRate(inputPerMillion: 2.50, outputPerMillion: 10.0, cacheReadMultiplier: 0.25)),
        ("gpt-5", ModelPriceRate(inputPerMillion: 1.75, outputPerMillion: 7.0, cacheReadMultiplier: 0.25)),
        ("gpt-4o-mini", ModelPriceRate(inputPerMillion: 0.15, outputPerMillion: 0.60, cacheReadMultiplier: 0.50)),
        ("gpt-4o", ModelPriceRate(inputPerMillion: 2.50, outputPerMillion: 10.0, cacheReadMultiplier: 0.50)),
        ("gemini-4-hydrogen", ModelPriceRate(inputPerMillion: 1.25, outputPerMillion: 5.0, cacheReadMultiplier: 0.25)),
        ("gemini-2.5-pro", ModelPriceRate(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadMultiplier: 0.25)),
        ("gemini-2.5-flash", ModelPriceRate(inputPerMillion: 0.15, outputPerMillion: 0.60, cacheReadMultiplier: 0.25)),
        ("deepseek-v4", ModelPriceRate(inputPerMillion: 0.27, outputPerMillion: 1.10, cacheReadMultiplier: 0.25)),
        ("deepseek-r1", ModelPriceRate(inputPerMillion: 0.55, outputPerMillion: 2.19, cacheReadMultiplier: 0.25)),
        ("qwen3", ModelPriceRate(inputPerMillion: 0.20, outputPerMillion: 0.80, cacheReadMultiplier: 0.50)),
        ("glm-5", ModelPriceRate(inputPerMillion: 0.35, outputPerMillion: 1.40, cacheReadMultiplier: 0.50)),
        ("llama-3.3-70b", ModelPriceRate(inputPerMillion: 0.59, outputPerMillion: 0.79, cacheReadMultiplier: 1.0))
    ]

    init(pricingTableURL: URL? = nil) {
        loadPricingTableIfPresent(from: pricingTableURL)
    }

    func loadPricingTableIfPresent(from customURL: URL? = nil) {
        let candidates: [URL] = [
            customURL,
            URL(fileURLWithPath: AppConfig.detectDefaultWorkspacePath()).appendingPathComponent("Data/pricing_table.json"),
            URL(fileURLWithPath: "/Volumes/DATA/CrimsOfficeData/pricing_table.json"),
            Bundle.main.resourceURL?.appendingPathComponent("Data/pricing_table.json")
        ].compactMap { $0 }

        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let dict = try? JSONDecoder().decode([String: ModelPriceRate].self, from: data) else {
                continue
            }
            lock.lock()
            for (k, v) in dict {
                dynamicRates[k.lowercased()] = v
            }
            lock.unlock()
            break
        }
    }

    func registerOpenRouterModelRates(_ entries: [(modelId: String, promptUSDPerToken: Double, completionUSDPerToken: Double)]) {
        lock.lock()
        for e in entries {
            let cleanId = e.modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleanId.isEmpty else { continue }
            dynamicRates[cleanId] = ModelPriceRate(
                inputPerMillion: max(0.0, e.promptUSDPerToken * 1_000_000.0),
                outputPerMillion: max(0.0, e.completionUSDPerToken * 1_000_000.0),
                cacheReadMultiplier: 0.25
            )
        }
        lock.unlock()
    }

    func rate(for providerKind: ProviderKind, modelId: String) -> (rate: ModelPriceRate, isKnown: Bool) {
        switch providerKind {
        case .antigravityCLI, .evren, .nvidia, .cloudflare, .zai, .cerebras, .sambanova, .huggingface, .cohere, .pollinations, .ovhcloud:
            return (.zero, true)
        default:
            break
        }
        let lower = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        let dyn = dynamicRates[lower]
        lock.unlock()
        if let dyn {
            return (dyn, true)
        }
        for item in Self.builtInRates where lower.contains(item.pattern) {
            return (item.rate, true)
        }
        return (ModelPriceRate(inputPerMillion: 1.0, outputPerMillion: 4.0, cacheReadMultiplier: 0.50), false)
    }

    func estimateCostUSD(
        providerKind: ProviderKind,
        modelId: String,
        inputTokens: Int,
        outputTokens: Int,
        cachedTokens: Int
    ) -> Double {
        let (r, _) = rate(for: providerKind, modelId: modelId)
        let clampedCached = min(max(0, cachedTokens), max(0, inputTokens))
        let uncachedInput = max(0, inputTokens - clampedCached)
        let inCost = (Double(uncachedInput) / 1_000_000.0) * r.inputPerMillion
        let cacheCost = (Double(clampedCached) / 1_000_000.0) * r.inputPerMillion * r.cacheReadMultiplier
        let outCost = (Double(max(0, outputTokens)) / 1_000_000.0) * r.outputPerMillion
        return max(0.0, inCost + cacheCost + outCost)
    }

    @discardableResult
    func recordUsageAndEvaluate(
        taskId: UUID,
        providerKind: ProviderKind,
        modelId: String,
        inputTokens: Int,
        outputTokens: Int,
        cachedTokens: Int,
        turnsIncrement: Int = 1,
        policy: BudgetPolicy,
        now: Date = Date()
    ) -> BudgetEvaluation {
        let deltaUSD = estimateCostUSD(
            providerKind: providerKind,
            modelId: modelId,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cachedTokens: cachedTokens
        )
        let deltaToks = max(0, inputTokens) + max(0, outputTokens)
        let dayKey = Self.dayKey(for: now)

        lock.lock()
        defer { lock.unlock() }

        if dailyDayKey != dayKey {
            dailyDayKey = dayKey
            dailySpendUSD = 0.0
        }
        dailySpendUSD += deltaUSD
        taskSpendUSD[taskId, default: 0.0] += deltaUSD
        taskTokens[taskId, default: 0] += deltaToks
        taskTurns[taskId, default: 0] += max(0, turnsIncrement)

        let tUSD = taskSpendUSD[taskId, default: 0.0]
        let tTok = taskTokens[taskId, default: 0]
        let tTurn = taskTurns[taskId, default: 0]
        let dUSD = dailySpendUSD

        if policy.maxTaskUSD > 0 && tUSD >= policy.maxTaskUSD {
            return .exceeded(
                reason: String(format: "Görev maliyet tavanı ($%.2f) aşıldı ($%.3f).", policy.maxTaskUSD, tUSD),
                taskUSD: tUSD,
                dailyUSD: dUSD
            )
        }
        if policy.maxDailyUSD > 0 && dUSD >= policy.maxDailyUSD {
            return .exceeded(
                reason: String(format: "Günlük maliyet tavanı ($%.2f) aşıldı ($%.3f).", policy.maxDailyUSD, dUSD),
                taskUSD: tUSD,
                dailyUSD: dUSD
            )
        }
        if policy.maxTokensPerTask > 0 && tTok >= policy.maxTokensPerTask {
            return .exceeded(
                reason: "Görev token tavanı (\(policy.maxTokensPerTask)) aşıldı (\(tTok)).",
                taskUSD: tUSD,
                dailyUSD: dUSD
            )
        }
        if policy.maxTurnsPerTask > 0 && tTurn > policy.maxTurnsPerTask {
            return .exceeded(
                reason: "Görev tur limiti (\(policy.maxTurnsPerTask)) aşıldı (\(tTurn)).",
                taskUSD: tUSD,
                dailyUSD: dUSD
            )
        }

        let nearTaskCost = policy.maxTaskUSD > 0 && tUSD >= policy.maxTaskUSD * 0.80
        let nearDailyCost = policy.maxDailyUSD > 0 && dUSD >= policy.maxDailyUSD * 0.80
        let nearTokens = policy.maxTokensPerTask > 0 && Double(tTok) >= Double(policy.maxTokensPerTask) * 0.80
        if (nearTaskCost || nearDailyCost || nearTokens) && !warningEmittedForTask.contains(taskId) {
            warningEmittedForTask.insert(taskId)
            return .warning(
                message: String(format: "Bütçe %%80 sınırına yaklaştı: görev $%.3f ($%.2f max), %d tok.", tUSD, policy.maxTaskUSD, tTok),
                taskUSD: tUSD,
                dailyUSD: dUSD
            )
        }
        return .ok(taskUSD: tUSD, dailyUSD: dUSD)
    }

    func resetTask(_ taskId: UUID) {
        lock.lock()
        taskSpendUSD.removeValue(forKey: taskId)
        taskTokens.removeValue(forKey: taskId)
        taskTurns.removeValue(forKey: taskId)
        warningEmittedForTask.remove(taskId)
        lock.unlock()
    }

    func snapshotTotals(now: Date = Date()) -> (dailyUSD: Double, activeTaskCount: Int) {
        let dayKey = Self.dayKey(for: now)
        lock.lock()
        defer { lock.unlock() }
        if dailyDayKey != dayKey {
            return (0.0, taskSpendUSD.count)
        }
        return (dailySpendUSD, taskSpendUSD.count)
    }

    private static func dayKey(for date: Date) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }
}
