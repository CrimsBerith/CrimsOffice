import Foundation
import SwiftUI

final class ConfigStore {
    static let shared = ConfigStore()
    private let fileURL: URL
    private let keychain: KeychainStore?
    private let saveQueue = DispatchQueue(label: "com.clawoffice.configstore", qos: .utility)
    private(set) var lastLoadWarning: String? = nil

    convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let fm = FileManager.default
        let appSupportDir = base.appendingPathComponent("CrimsOffice", isDirectory: true)
        let appSupportURL = appSupportDir.appendingPathComponent("config-v4.json")
        let legacyURL = base.appendingPathComponent("ClawOffice", isDirectory: true).appendingPathComponent("config-v4.json")
        try? fm.createDirectory(
            at: appSupportDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupportDir.path)

        let targetURL: URL
        if let runtimeDir = MemoryIndexService.resolveDataRuntimeDirectory() {
            let dataCfgURL = runtimeDir.appendingPathComponent("config-v4.json")
            if !fm.fileExists(atPath: dataCfgURL.path) {
                if fm.fileExists(atPath: appSupportURL.path) {
                    try? fm.copyItem(at: appSupportURL, to: dataCfgURL)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dataCfgURL.path)
                } else if fm.fileExists(atPath: legacyURL.path) {
                    try? fm.copyItem(at: legacyURL, to: dataCfgURL)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dataCfgURL.path)
                }
            }
            targetURL = dataCfgURL
        } else {
            if !fm.fileExists(atPath: appSupportURL.path), fm.fileExists(atPath: legacyURL.path) {
                try? fm.copyItem(at: legacyURL, to: appSupportURL)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: appSupportURL.path)
            }
            targetURL = appSupportURL
        }
        let kc: KeychainStore? = KeychainStore.isNonInteractiveProcess ? nil : .shared
        self.init(fileURL: targetURL, keychain: kc)
    }

    init(fileURL: URL, keychain: KeychainStore? = nil) {
        self.fileURL = fileURL
        self.keychain = keychain
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    var configPath: String { fileURL.path }

    func load() -> AppConfig {
        saveQueue.sync {
            loadUnlocked()
        }
    }

    func flush() {
        saveQueue.sync {}
    }

    private func loadUnlocked() -> AppConfig {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            var def = AppConfig.makeDefault()
            hydrateAPIKeys(&def)
            return def
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            lastLoadWarning = "config-v4.json okunamadı; varsayılan ayarlar yüklendi."
            return AppConfig.makeDefault()
        }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard var cfg = try? dec.decode(AppConfig.self, from: data) else {
            // Preserve unreadable config before falling back to defaults
            let ts = Int(Date().timeIntervalSince1970)
            let backupURL = fileURL.deletingLastPathComponent().appendingPathComponent("config-v4.corrupt-\(ts).json")
            try? data.write(to: backupURL, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            lastLoadWarning = "config-v4.json çözümlenemedi; yedeği alındı (\(backupURL.lastPathComponent))."
            NSLog("[ClawOffice] ⚠️ %@", lastLoadWarning ?? "")
            var def = AppConfig.makeDefault()
            hydrateAPIKeys(&def)
            return def
        }

        lastLoadWarning = nil
        var didNormalize = migrateAPIKeysToKeychainIfNeeded(&cfg)

        // Run one-time schema v2 migrations without clobbering intentional user overrides on every launch
        if cfg.schemaVersion < 2 {
            for i in cfg.providers.indices {
                if cfg.providers[i].kind == .evren {
                    if cfg.providers[i].defaultModel == "auto" || cfg.providers[i].defaultModel.isEmpty {
                        cfg.providers[i].defaultModel = "deepseek-v4.1-flash"
                    }
                    let defaults = ["deepseek-v4.1-flash", "qwen3.8-flash-next", "gemma-4-31b", "glm-5.3", "qwen3-vl-30b"]
                    for m in defaults where !cfg.providers[i].models.contains(m) {
                        cfg.providers[i].models.append(m)
                    }
                } else if cfg.providers[i].kind == .openRouter {
                    let flagship = ["google/gemini-4-hydrogen", "google/gemini-4-neon", "google/gemini-4-carbon"]
                    for m in flagship.reversed() {
                        if let idx = cfg.providers[i].models.firstIndex(of: m) {
                            cfg.providers[i].models.remove(at: idx)
                        }
                        let pos = min(1, cfg.providers[i].models.count)
                        cfg.providers[i].models.insert(m, at: pos)
                    }
                }
            }
            cfg.schemaVersion = 2
            didNormalize = true
        }

        // One-time schema v3 migration: re-enable Antigravity CLI when local `agy` binary is present
        if cfg.schemaVersion < 3 {
            for i in cfg.providers.indices where cfg.providers[i].kind == .antigravityCLI {
                if APIProviderConfig.resolveAntigravityCLIPath(hint: cfg.providers[i].normalizedBaseURL) != nil {
                    cfg.providers[i].isEnabled = true
                }
            }
            cfg.schemaVersion = 3
            didNormalize = true
        }

        // One-time schema v4 migration: populate ProviderCapabilities & cloud-ready defaults while keeping ModelSelectionMode intact
        if cfg.schemaVersion < 4 {
            for i in cfg.providers.indices {
                cfg.providers[i].capabilities = ProviderCapabilities.defaults(
                    for: cfg.providers[i].kind,
                    baseURL: cfg.providers[i].normalizedBaseURL
                )
            }
            cfg.schemaVersion = 4
            didNormalize = true
        }
        if cfg.schemaVersion < 6 {
            cfg.schemaVersion = 6
            didNormalize = true
        }
        if cfg.schemaVersion < 7 {
            for pIdx in cfg.providers.indices {
                let filtered = cfg.providers[pIdx].models.filter { ModelRouter.isChatCapableModel($0) }
                if filtered.count != cfg.providers[pIdx].models.count, !filtered.isEmpty {
                    cfg.providers[pIdx].models = filtered
                }
                if !ModelRouter.isChatCapableModel(cfg.providers[pIdx].defaultModel),
                   let firstChat = cfg.providers[pIdx].models.first {
                    cfg.providers[pIdx].defaultModel = firstChat
                }
                if cfg.providers[pIdx].kind == .kilo {
                    cfg.providers[pIdx].capabilities.supportsParallelToolCalls = false
                }
            }
            cfg.schemaVersion = 7
            didNormalize = true
        }
        if cfg.schemaVersion < 8 {
            for pIdx in cfg.providers.indices where cfg.providers[pIdx].kind == .antigravityCLI {
                if cfg.providers[pIdx].defaultModel == "gemini-4-hydrogen-xhigh" {
                    cfg.providers[pIdx].defaultModel = "gemini-4-hydrogen-medium"
                }
            }
            for aIdx in cfg.agents.indices {
                if cfg.agents[aIdx].modelSelectionMode != .locked,
                   cfg.agents[aIdx].modelId == "gemini-4-hydrogen-xhigh" {
                    cfg.agents[aIdx].modelId = "gemini-4-hydrogen-medium"
                }
            }
            cfg.schemaVersion = 8
            didNormalize = true
        }
        if cfg.schemaVersion < 9
            || cfg.budgetPolicy.maxTaskUSD != 0.0
            || cfg.budgetPolicy.maxDailyUSD != 0.0
            || cfg.budgetPolicy.maxTokensPerTask != 0
            || cfg.budgetPolicy.maxTurnsPerTask != 0 {
            // BudgetGuard removed: clear legacy USD/token/turn circuit-breaker caps while preserving ZDR.
            cfg.budgetPolicy.maxTaskUSD = 0.0
            cfg.budgetPolicy.maxDailyUSD = 0.0
            cfg.budgetPolicy.maxTokensPerTask = 0
            cfg.budgetPolicy.maxTurnsPerTask = 0
            if cfg.schemaVersion < 9 { cfg.schemaVersion = 9 }
            didNormalize = true
        }

        // Merge any missing built-in connector templates (e.g. Hostinger, GitHub, Cloudflare)
        let existingSlugs = Set(cfg.connectors.map { $0.slug.lowercased() })
        for builtInConn in ServiceConnector.builtInCatalog() where !existingSlugs.contains(builtInConn.slug.lowercased()) {
            cfg.connectors.append(builtInConn)
            didNormalize = true
        }

        // Merge any missing built-in role templates (including Game Studio roles)
        let existingRoleNames = Set(cfg.roleTemplates.map { $0.name.lowercased() })
        for builtInRole in AgentRoleTemplate.defaultTemplates() where !existingRoleNames.contains(builtInRole.name.lowercased()) {
            cfg.roleTemplates.append(builtInRole)
            didNormalize = true
        }

        hydrateAPIKeys(&cfg)

        let configuredProv = cfg.providers.first(where: { $0.isEnabled && $0.isConfigured })
        let stalePrefixes = [
            "retrospektif", "öğreniyor", "bağlanıyor", "inceliyor",
            "akıl yürütüyor", "değerlendiriliyor", "sonuç özetleniyor",
            "bekleniyor", "tamamlandı (", "durduruldu",
            "runtime hub", "bellek havuzu", "mesh senkronu", "bağlam paylaşımı", "önbellek indeksi", "telemetry tarama",
            "⚡️", "⚡", "🤝", "🧠", "💬", "🛡️", "🖥️", "🕸️", "📡"
        ]

        for i in cfg.agents.indices {
            cfg.agents[i].status = .idle
            cfg.agents[i].currentZone = .desk
            cfg.agents[i].agyConversationId = nil
            let rawAvatar = cfg.agents[i].avatarAsset.trimmingCharacters(in: .whitespacesAndNewlines)
            if rawAvatar.isEmpty || !OfficeAvatarPreset.allPresets.contains(where: { $0.assetName == rawAvatar }) {
                let rec = OfficeAvatarPreset.recommendedPreset(
                    forName: cfg.agents[i].name,
                    title: cfg.agents[i].title,
                    fallbackIndex: i
                )
                cfg.agents[i].avatarAsset = rec.assetName
                if ["#E11D48", "#EC4899", "#FB7185", "#DC2626"].contains(cfg.agents[i].accentHex.uppercased()) {
                    cfg.agents[i].accentHex = rec.accentHex
                }
                if rawAvatar.hasPrefix("bikini_") {
                    cfg.useIllustratedFloorBackdrop = false
                }
                didNormalize = true
            }

            let lowerBubble = cfg.agents[i].statusBubble.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowerBubble.isEmpty || stalePrefixes.contains(where: { lowerBubble.contains($0) }) {
                cfg.agents[i].statusBubble = "Hazır"
                didNormalize = true
            }

            let currentP = cfg.providers.first(where: { $0.id == cfg.agents[i].providerId })
            let canAutoRepair = cfg.agents[i].modelSelectionMode != .locked || currentP == nil
            if canAutoRepair, let cp = configuredProv {
                if currentP == nil || (cfg.agents[i].modelSelectionMode == .auto && currentP?.isConfigured != true) {
                    cfg.agents[i].providerId = cp.id
                    didNormalize = true
                }
            }
            let currentProv = cfg.providers.first(where: { $0.id == cfg.agents[i].providerId })
            let currentModel = cfg.agents[i].modelId.trimmingCharacters(in: .whitespacesAndNewlines)
            let primarySupported = currentProv.map {
                $0.isConfigured && !currentModel.isEmpty && currentModel != "auto" && SwarmsRuntimeService.providerSupportsModel($0, modelId: currentModel)
            } ?? false

            if canAutoRepair && !primarySupported {
                if !currentModel.isEmpty,
                   currentModel != "auto",
                   let owningProv = cfg.providers.first(where: { $0.isConfigured && SwarmsRuntimeService.providerSupportsModel($0, modelId: currentModel) }) {
                    cfg.agents[i].providerId = owningProv.id
                    didNormalize = true
                } else if currentProv == nil || cfg.agents[i].modelSelectionMode == .auto || currentModel.isEmpty || currentModel == "auto" {
                    let decision = ModelRouter.selectModelForHire(
                        name: cfg.agents[i].name,
                        title: cfg.agents[i].title,
                        systemPrompt: cfg.agents[i].systemPrompt,
                        requestedModel: "auto",
                        providers: cfg.providers,
                        existingAgents: cfg.agents,
                        providerStatuses: [:],
                        providerCooldowns: [:],
                        modelMetrics: [:]
                    )
                    cfg.agents[i].providerId = decision.provider.id
                    cfg.agents[i].modelId = decision.modelId
                    if cfg.agents[i].fallbackModelIds.isEmpty {
                        cfg.agents[i].fallbackModelIds = decision.fallbackModelIds
                    }
                    didNormalize = true
                }
            }

            let repairedModel = cfg.agents[i].modelId
            var seenFallback: Set<String> = [repairedModel]
            let cleanedFallbacks = cfg.agents[i].fallbackModelIds.compactMap { raw -> String? in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seenFallback.insert(trimmed).inserted else { return nil }
                let supportedAnywhere = cfg.providers.contains {
                    $0.isConfigured && SwarmsRuntimeService.providerSupportsModel($0, modelId: trimmed)
                }
                return supportedAnywhere ? trimmed : nil
            }
            if cleanedFallbacks != cfg.agents[i].fallbackModelIds {
                cfg.agents[i].fallbackModelIds = cleanedFallbacks
                didNormalize = true
            }
            if cfg.agents[i].fallbackModelIds.isEmpty {
                let finalProv = cfg.providers.first(where: { $0.id == cfg.agents[i].providerId })
                let decision = ModelRouter.selectModelForHire(
                    name: cfg.agents[i].name,
                    title: cfg.agents[i].title,
                    systemPrompt: cfg.agents[i].systemPrompt,
                    requestedModel: "auto",
                    providers: cfg.providers,
                    existingAgents: cfg.agents,
                    providerStatuses: [:],
                    providerCooldowns: [:],
                    modelMetrics: [:]
                )
                var defaults = decision.fallbackModelIds.filter { $0 != repairedModel }
                if defaults.isEmpty {
                    if finalProv?.kind == .evren {
                        defaults = ["qwen3.8-flash-next", "gemma-4-31b", "glm-5.3"].filter { $0 != repairedModel }
                    } else if let firstM = finalProv?.defaultModel, !firstM.isEmpty, firstM != repairedModel {
                        defaults = [firstM]
                    }
                }
                if !defaults.isEmpty {
                    cfg.agents[i].fallbackModelIds = defaults
                    didNormalize = true
                }
            }
        }

        var seen = Set<String>()
        let beforeCount = cfg.agents.count
        cfg.agents.removeAll { a in
            let k = a.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if seen.contains(k) { return true }
            seen.insert(k)
            return false
        }
        if cfg.agents.count != beforeCount {
            didNormalize = true
        }

        if OfficeEngine.normalizeCollidingDeskPositions(&cfg.agents) {
            didNormalize = true
        }

        for i in cfg.agents.indices {
            cfg.agents[i].currentPosition = cfg.agents[i].deskPosition
            if cfg.agents[i].messages.count > 30
                || cfg.agents[i].messages.contains(where: { m in
                    m.toolCalls.count > 16 || m.toolCalls.contains { $0.output.count > 1200 || $0.argument.count > 600 }
                }) {
                didNormalize = true
            }
        }

        if didNormalize {
            cfg = trimForPersistence(cfg)
            writeConfigAtomically(cfg)
        }
        return cfg
    }

    private func migrateAPIKeysToKeychainIfNeeded(_ cfg: inout AppConfig) -> Bool {
        guard let keychain else { return false }
        var migrated = false
        for i in cfg.providers.indices {
            let rawKey = cfg.providers[i].apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawKey.isEmpty else { continue }
            if keychain.setSecret(rawKey, forAccount: cfg.providers[i].id.uuidString) {
                migrated = true
            }
        }
        for i in cfg.connectors.indices {
            let rawKey = cfg.connectors[i].apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawKey.isEmpty else { continue }
            if keychain.setSecret(rawKey, forAccount: cfg.connectors[i].keychainAccountKey) {
                migrated = true
            }
        }
        return migrated
    }

    private func hydrateAPIKeys(_ cfg: inout AppConfig) {
        guard let keychain else { return }
        for i in cfg.providers.indices {
            if let stored = keychain.secret(forAccount: cfg.providers[i].id.uuidString), !stored.isEmpty {
                cfg.providers[i].apiKey = stored
            }
        }
        for i in cfg.connectors.indices {
            if let stored = keychain.secret(forAccount: cfg.connectors[i].keychainAccountKey), !stored.isEmpty {
                cfg.connectors[i].apiKey = stored
            }
        }
    }

    func save(_ config: AppConfig) {
        let trimmed = trimForPersistence(config)
        saveQueue.async { [weak self] in
            guard let self else { return }
            self.writeConfigAtomically(trimmed)
        }
    }

    private func writeConfigAtomically(_ config: AppConfig) {
        var sanitized = config
        if let keychain {
            for i in sanitized.providers.indices {
                let rawKey = sanitized.providers[i].apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if rawKey.isEmpty {
                    keychain.deleteSecret(forAccount: sanitized.providers[i].id.uuidString)
                } else if keychain.setSecret(rawKey, forAccount: sanitized.providers[i].id.uuidString) {
                    // Scrub secret from plaintext JSON only when Keychain persistence succeeds
                    sanitized.providers[i].apiKey = ""
                }
            }
            for i in sanitized.connectors.indices {
                let rawKey = sanitized.connectors[i].apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if rawKey.isEmpty {
                    keychain.deleteSecret(forAccount: sanitized.connectors[i].keychainAccountKey)
                } else if keychain.setSecret(rawKey, forAccount: sanitized.connectors[i].keychainAccountKey) {
                    sanitized.connectors[i].apiKey = ""
                }
            }
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(sanitized) else {
            NSLog("[ClawOffice] ⚠️ Config JSON encode failed.")
            return
        }

        let dir = fileURL.deletingLastPathComponent()
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmpURL = dir.appendingPathComponent(".config-v4-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmpURL.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            NSLog("[ClawOffice] ⚠️ Config temp file create failed: %@", tmpURL.path)
            return
        }
        do {
            _ = try fm.replaceItemAt(fileURL, withItemAt: tmpURL, backupItemName: nil, options: [.usingNewMetadataOnly])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            try? fm.removeItem(at: tmpURL)
            NSLog("[ClawOffice] ⚠️ Config save failed: %@", error.localizedDescription)
        }
    }

    func trimForPersistence(_ config: AppConfig) -> AppConfig {
        var copy = config
        for i in copy.agents.indices {
            if copy.agents[i].messages.count > 30 {
                copy.agents[i].messages = Array(copy.agents[i].messages.suffix(30))
            }
            for mi in copy.agents[i].messages.indices {
                if copy.agents[i].messages[mi].toolCalls.count > 16 {
                    copy.agents[i].messages[mi].toolCalls = Array(copy.agents[i].messages[mi].toolCalls.suffix(16))
                }
                for ti in copy.agents[i].messages[mi].toolCalls.indices {
                    let arg = copy.agents[i].messages[mi].toolCalls[ti].argument
                    if arg.count > 600 {
                        copy.agents[i].messages[mi].toolCalls[ti].argument = String(arg.prefix(600)) + "..."
                    }
                    let out = copy.agents[i].messages[mi].toolCalls[ti].output
                    if out.count > 1200 {
                        copy.agents[i].messages[mi].toolCalls[ti].output = String(out.prefix(1200)) + "\n... [kısaltıldı]"
                    }
                }
            }
        }
        return copy
    }
}

@MainActor
final class OfficeEngine: ObservableObject {
    @Published var providers: [APIProviderConfig]
    @Published var agents: [OfficeAgent]
    @Published var selectedAgentId: UUID?
    @Published var logs: [ActivityLogEntry] = []

    // Live Inter-Agent Communication & Beams
    @Published var officeDialogues: [OfficeDialogueMessage] = []
    @Published var activeBeams: [ActiveBeamLink] = []

    // OpenClaw + Power Stack + Project Evolution State
    @Published var workspacePath: String
    @Published var openClawHomePath: String
    @Published var cavemanMode: CavemanMode
    @Published var enableRTKProxy: Bool
    @Published var enableLocalTools: Bool
    @Published var allowFileWrites: Bool
    @Published var autoVerifyBuild: Bool
    @Published var customBuildCommand: String
    @Published var autoSelfImprove: Bool
    @Published var injectAgentsMD: Bool
    @Published var injectOpenClawMemory: Bool
    @Published var injectGraphifyReport: Bool
    @Published var enableAmbientMovement: Bool
    @Published var enableSocialChatter: Bool
    @Published var enableStreaming: Bool

    @Published var roleTemplates: [AgentRoleTemplate] = AgentRoleTemplate.defaultTemplates()
    @Published var fileEdits: [FileEditRecord]
    @Published var skills: [AgentSkill] = []
    @Published var cliStatus: CLIToolStatus = CLIToolStatus()
    @Published var rtkGainSummary: String = ""
    @Published var graphSnapshot: GraphifySnapshot? = nil
    @Published var discoveredAgentsMD: [(relativePath: String, content: String)] = []
    @Published var providerStatuses: [UUID: ProviderHealthStatus] = [:]
    @Published var failoverEventCount: Int = 0
    @Published var lastFailoverNotice: String = ""
    @Published var totalToolCallsExecuted: Int = 0
    @Published var gitBranchSummary: (branch: String, dirtyCount: Int)? = nil
    @Published var activePlanGoal: String = ""
    @Published var planTasks: [OfficePlanTask] = []

    @Published var isRunningPipeline = false
    @Published var pipelineStatusText = ""
    @Published var lastPipelineOutputs: [(agentName: String, title: String, model: String, output: String)] = []
    @Published var lastBuildVerification: (passed: Bool, summary: String)? = nil
    @Published var workspaceRefreshNonce: Int = 0
    @Published var connectors: [ServiceConnector]
    @Published var browserHomeURL: String
    @Published var allowBrowserLocalNetwork: Bool
    @Published var lastGitHubCandidates: [GitHubRepoCandidate] = []
    @Published var requestedSectionRawValue: String? = nil
    @Published var swarmsHealth: SwarmsDaemonHealth? = nil
    @Published var swarmsRecentRuns: [SwarmsRunSummary] = []
    @Published var lastSwarmsTelemetry: SwarmsRunTelemetry? = nil
    @Published var isCheckingSwarms: Bool = false
    @Published var cronJobs: [OfficeCronJob] = []
    @Published var telegramChatId: String = ""
    @Published var telegramNotifyEnabled: Bool = false
    @Published var useIllustratedFloorBackdrop: Bool = false
    @Published var budgetPolicy: BudgetPolicy = BudgetPolicy()
    @Published var enableZDR: Bool = false
    @Published var evrenMaxConcurrency: Int = 4
    @Published var budgetWarningMessage: String = ""
    @Published var trackedRequests: [TrackedPipelineRequest] = []
    @Published var flyingPackets: [FlyingTaskPacket] = []
    @Published var activeSprintSession: AutonomousSprintSession? = nil
    @Published var activeProjectId: String = "default"
    @Published var projects: [AppProject] = []
    @Published var artifacts: [GeneratedArtifact] = []
    @Published var selectedArtifactId: UUID? = nil
    @Published var cognitiveMode: CognitiveReasoningMode = .adaptive
    @Published var lastCognitiveSummary: CognitiveExecutionSummary? = nil
    let blackboard = OfficeBlackboard()
    let fileLocks = FileLockRegistry()

    private let memoryIndexOverride: MemoryIndexService?
    var memoryService: MemoryIndexService { memoryIndexOverride ?? .shared }
    var shouldPersistMemory: Bool { persistConfig || memoryIndexOverride != nil }
    @Published var agentCostTelemetry: [AgentCostTelemetry] = []
    @Published var openClawGatewaySnap: OpenClawGatewayService.GatewaySnapshot = .init()
    @Published var openClawSessions: [OpenClawSessionSummary] = []
    @Published var isCheckingOpenClaw: Bool = false
    @Published var securityAudit: SecurityAuditSnapshot = SecurityAuditSnapshot()

    let browser = BrowserAutomationService()
    var searchedTopicsByAgent: [UUID: Set<String>] = [:]

    private var ambientTimer: Timer?
    var cronTimer: Timer?
    var activeTasks: [UUID: Task<Void, Never>] = [:]
    var activeTaskTokens: [UUID: UUID] = [:]
    var activeChildTasks: [UUID: [UUID: Task<Void, Never>]] = [:]
    var activePipelineTasks: [UUID: Task<Void, Never>] = [:]
    /// Number of in-progress `executeTurn` calls per agent (top-level turns wait for each other so one agent's
    /// chat history is never interleaved by a desk message + pipeline step running at the same time).
    var agentActiveTurnCounts: [UUID: Int] = [:]
    var pipelineTask: Task<Void, Never>? = nil
    var pipelineToken: UUID? = nil
    var providerCooldowns: [UUID: Date] = [:]
    private var providerConsecutiveErrors: [UUID: Int] = [:]
    @Published var walkingAgentIds: Set<UUID> = []
    @Published var agentFacingLeft: [UUID: Bool] = [:]
    @Published var activeWalkMotions: [UUID: AgentWalkMotion] = [:]
    private var walkTokens: [UUID: UUID] = [:]
    private var ambientStepIndex: Int = 0
    private var graphifyIndexingPaths: Set<String> = []
    private var lastGraphifyIndexedAt: [String: Date] = [:]
    @Published var modelMetrics: [ModelRouteKey: ModelRuntimeMetrics] = [:]
    @Published var providerQuotaUsage: [UUID: ProviderQuotaUsage] = [:]
    @Published var compactionEventCount: Int = 0
    @Published var isSelfRebuilding: Bool = false
    var deferredCronLogTimes: [UUID: Date] = [:]
    var lastOpenClawSessionScanAt: Date? = nil
    var openClawSessionScanTask: Task<Void, Never>? = nil
    private var modelSuggestionCache: [String: (signature: Int, expiresAt: Date, items: [ModelCandidateSuggestion])] = [:]
    let persistConfig: Bool

    func hasActiveTask(for agentId: UUID) -> Bool {
        activeTasks[agentId] != nil || !(activeChildTasks[agentId]?.isEmpty ?? true)
    }

    private struct UncheckedTimerBox: @unchecked Sendable {
        let timer: Timer
    }

    deinit {
        let aBox = ambientTimer.map(UncheckedTimerBox.init)
        let cBox = cronTimer.map(UncheckedTimerBox.init)
        if Thread.isMainThread {
            aBox?.timer.invalidate()
            cBox?.timer.invalidate()
        } else if aBox != nil || cBox != nil {
            DispatchQueue.main.async {
                aBox?.timer.invalidate()
                cBox?.timer.invalidate()
            }
        }
        pipelineTask?.cancel()
        for pt in activePipelineTasks.values {
            pt.cancel()
        }
        openClawSessionScanTask?.cancel()
        for t in activeTasks.values {
            t.cancel()
        }
        for childMap in activeChildTasks.values {
            for ct in childMap.values {
                ct.cancel()
            }
        }
    }

    init(
        persistConfig: Bool = true,
        customWorkspacePath: String? = nil,
        customOpenClawHome: String? = nil,
        customProviders: [APIProviderConfig]? = nil,
        customAgents: [OfficeAgent]? = nil,
        memoryIndex: MemoryIndexService? = nil
    ) {
        self.persistConfig = persistConfig
        if let memoryIndex {
            self.memoryIndexOverride = memoryIndex
        } else if !persistConfig {
            let isoMemURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("CrimsOfficeTestMem-\(UUID().uuidString).sqlite")
            self.memoryIndexOverride = MemoryIndexService(databaseURL: isoMemURL)
        } else {
            self.memoryIndexOverride = nil
        }
        let cfg = persistConfig ? ConfigStore.shared.load() : AppConfig.makeDefault()
        self.providers = customProviders ?? cfg.providers
        self.agents = customAgents ?? cfg.agents
        let initialWS = customWorkspacePath ?? cfg.workspacePath
        self.workspacePath = initialWS
        self.activeProjectId = AppProject.stableId(forRootPath: initialWS)
        self.openClawHomePath = customOpenClawHome ?? cfg.openClawHomePath
        self.cavemanMode = cfg.cavemanMode
        self.enableRTKProxy = cfg.enableRTKProxy
        self.enableLocalTools = cfg.enableLocalTools
        self.allowFileWrites = cfg.allowFileWrites
        self.autoVerifyBuild = cfg.autoVerifyBuild
        self.customBuildCommand = cfg.customBuildCommand
        self.autoSelfImprove = cfg.autoSelfImprove
        self.injectAgentsMD = cfg.injectAgentsMD
        self.injectOpenClawMemory = cfg.injectOpenClawMemory
        self.injectGraphifyReport = cfg.injectGraphifyReport
        self.enableAmbientMovement = cfg.enableAmbientMovement
        self.enableSocialChatter = cfg.enableSocialChatter
        self.enableStreaming = cfg.enableStreaming
        self.fileEdits = cfg.fileEdits
        self.roleTemplates = cfg.roleTemplates.isEmpty ? AgentRoleTemplate.defaultTemplates() : cfg.roleTemplates
        self.activePlanGoal = cfg.activePlanGoal
        self.planTasks = cfg.planTasks
        self.connectors = cfg.connectors
        self.browserHomeURL = cfg.browserHomeURL
        self.allowBrowserLocalNetwork = cfg.allowBrowserLocalNetwork
        self.cronJobs = cfg.cronJobs
        self.telegramChatId = cfg.telegramChatId
        self.telegramNotifyEnabled = cfg.telegramNotifyEnabled
        self.useIllustratedFloorBackdrop = cfg.useIllustratedFloorBackdrop
        self.budgetPolicy = cfg.budgetPolicy
        self.enableZDR = cfg.enableZDR
        self.evrenMaxConcurrency = cfg.evrenMaxConcurrency
        var loadedSprint = cfg.activeSprintSession
        if loadedSprint?.status == .running {
            loadedSprint?.status = .paused
            loadedSprint?.lastUpdate = Date()
        }
        self.activeSprintSession = loadedSprint
        self.browser.allowLocalNetwork = cfg.allowBrowserLocalNetwork
        if !cfg.browserHomeURL.isEmpty {
            self.browser.currentURLString = cfg.browserHomeURL
        }
        for i in self.agents.indices {
            if self.agents[i].status.isBusy || self.agents[i].status == .chatting {
                self.agents[i].status = .idle
                if self.agents[i].currentZone == .desk {
                    self.agents[i].statusBubble = "Hazır"
                }
            }
        }
        self.selectedAgentId = self.agents.first?.id

        // Auto-link/migrate ONLY when agent is missing its provider or in `.auto` / non-chat failure mode; preserve explicit user locks.
        let hasHealthyProvider = self.providers.contains { $0.isEnabled && $0.isConfigured }
        if hasHealthyProvider {
            var didReassign = false
            for idx in self.agents.indices {
                let currentP = self.provider(for: self.agents[idx].providerId)
                let existingModel = self.agents[idx].modelId.trimmingCharacters(in: .whitespacesAndNewlines)
                let modelNonChat = !existingModel.isEmpty
                    && existingModel.lowercased() != "auto"
                    && !ModelRouter.isChatCapableModel(existingModel)
                let providerUnavailable = currentP == nil || !currentP!.isEnabled || !currentP!.isConfigured
                let shouldRepair = (self.agents[idx].modelSelectionMode != .locked || currentP == nil)
                    && (providerUnavailable || modelNonChat)
                    && Self.canMutateAgentModel(
                        agent: self.agents[idx],
                        trigger: .initialConfigRepair,
                        consecutiveFailures: providerUnavailable ? 2 : 0
                    )
                if shouldRepair {
                    let modelSupportedOnActive = !existingModel.isEmpty
                        && existingModel.lowercased() != "auto"
                        && ModelRouter.isChatCapableModel(existingModel)
                        && self.providers.contains { $0.isEnabled && $0.isConfigured && SwarmsRuntimeService.providerSupportsModel($0, modelId: existingModel) }
                    let decision = ModelRouter.selectModelForHire(
                        name: self.agents[idx].name,
                        title: self.agents[idx].title,
                        systemPrompt: self.agents[idx].systemPrompt,
                        requestedModel: modelSupportedOnActive ? existingModel : "auto",
                        providers: self.providers,
                        existingAgents: self.agents.enumerated().filter { $0.offset != idx }.map(\.element),
                        providerStatuses: self.providerStatuses,
                        providerCooldowns: self.providerCooldowns,
                        modelMetrics: self.modelMetrics
                    )
                    self.agents[idx].providerId = decision.provider.id
                    self.agents[idx].modelId = decision.modelId
                    self.agents[idx].fallbackModelIds = decision.fallbackModelIds
                    self.agents[idx].agyConversationId = nil
                    didReassign = true
                }
            }
            if didReassign && persistConfig {
                saveConfig()
            }
        }

        OpenClawWorkspaceService.ensureOpenClawWorkspaceExists(at: self.openClawHomePath)
        syncActiveProjectToSQLite(forPath: self.workspacePath)
        refreshWorkspaceAndSkills(enabledIds: Set(cfg.enabledSkillIds))
        ensureProjectPowerStackActive(for: self.workspacePath, scheduleAutoIndex: false, reason: "Başlangıç")
        if persistConfig && CommandLine.arguments.contains("--fresh") {
            resetToSingleAgentOffice()
            startFreshSession(clearSQLiteMessages: true, saveAfter: true)
        }
        if persistConfig, let warn = ConfigStore.shared.lastLoadWarning {
            log(.warning, source: "Sistem", warn)
        }
        log(.info, source: "Sistem", "Crims Office (Canlı Ekip · OpenClaw · Swarms) başlatıldı.")
        if persistConfig {
            let reapedOrphans = ProcessSupervisor.shared.reapStaleProcessesOnStartup()
            if reapedOrphans > 0 {
                log(.warning, source: "ProcessSupervisor", "\(reapedOrphans) sahipsiz alt süreç temizlendi.")
            }
            startAmbientLoop()
            startCronSchedulerLoop()
            checkProvidersHealth()
            Task { [weak self] in
                guard let self else { return }
                await refreshCLITools()
                await scheduleGraphifyAutoIndexIfNeeded(for: self.workspacePath, incremental: false)
                await ensureSwarmsRuntimeReady()
                _ = await MemoryIndexService.ensureRetrievalSidecarRunning(workspacePath: self.workspacePath)
                await refreshOpenClawEcosystem()
                await runSecurityAudit()
            }
        }
    }

    var selectedAgent: OfficeAgent? {
        agents.first(where: { $0.id == selectedAgentId }) ?? agents.first
    }

    var activeBusyCount: Int { agents.filter { $0.status.isBusy }.count }
    var configuredProviderCount: Int { providers.filter { $0.isConfigured }.count }
    func provider(for id: UUID) -> APIProviderConfig? { providers.first(where: { $0.id == id }) }

    var currentProjectId: String {
        let trimmed = activeProjectId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AppProject.stableId(forRootPath: workspacePath) : trimmed
    }

    func saveConfig() {
        guard persistConfig else { return }
        ConfigStore.shared.save(AppConfig(
            schemaVersion: 9,
            providers: providers,
            agents: agents,
            workspacePath: workspacePath,
            openClawHomePath: openClawHomePath,
            cavemanMode: cavemanMode,
            enableRTKProxy: enableRTKProxy,
            enableLocalTools: enableLocalTools,
            allowFileWrites: allowFileWrites,
            autoVerifyBuild: autoVerifyBuild,
            customBuildCommand: customBuildCommand,
            autoSelfImprove: autoSelfImprove,
            injectAgentsMD: injectAgentsMD,
            injectOpenClawMemory: injectOpenClawMemory,
            injectGraphifyReport: injectGraphifyReport,
            enabledSkillIds: skills.filter { $0.isEnabled }.map { $0.id },
            enableAmbientMovement: enableAmbientMovement,
            enableSocialChatter: enableSocialChatter,
            enableStreaming: enableStreaming,
            fileEdits: Array(fileEdits.prefix(80)),
            roleTemplates: roleTemplates,
            activePlanGoal: activePlanGoal,
            planTasks: Array(planTasks.prefix(50)),
            connectors: connectors,
            browserHomeURL: browserHomeURL,
            allowBrowserLocalNetwork: allowBrowserLocalNetwork,
            cronJobs: cronJobs,
            telegramChatId: telegramChatId,
            telegramNotifyEnabled: telegramNotifyEnabled,
            useIllustratedFloorBackdrop: useIllustratedFloorBackdrop,
            activeSprintSession: activeSprintSession,
            budgetPolicy: budgetPolicy,
            enableZDR: enableZDR,
            evrenMaxConcurrency: evrenMaxConcurrency,
            activeProjectId: currentProjectId
        ))
    }

    func knownSecretLiterals() -> [String] {
        var secrets = providers.map { $0.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        for (k, v) in ProcessInfo.processInfo.environment {
            let lk = k.lowercased()
            if (lk.contains("key") || lk.contains("token") || lk.contains("secret")) && v.count >= 12 {
                secrets.append(v)
            }
        }
        return Array(Set(secrets))
    }

    func addRoleTemplate(_ template: AgentRoleTemplate) {
        if let idx = roleTemplates.firstIndex(where: { $0.id == template.id || $0.name.lowercased() == template.name.lowercased() }) {
            roleTemplates[idx] = template
        } else {
            roleTemplates.append(template)
        }
        saveConfig()
    }

    func deleteRoleTemplate(id: UUID) {
        roleTemplates.removeAll { $0.id == id && $0.isCustom }
        saveConfig()
    }

    func log(_ level: LogLevel, source: String, _ message: String) {
        logs.insert(ActivityLogEntry(level: level, source: source, message: message), at: 0)
        if logs.count > 250 { logs.removeLast(logs.count - 250) }
    }

    func recordDialogue(from agent: OfficeAgent?, toName: String, content: String, kind: DialogueKind, zeroToken: Bool = false) {
        let msg = OfficeDialogueMessage(
            fromAgentId: agent?.id,
            fromName: agent?.name ?? "Sistem",
            fromEmoji: agent?.emoji ?? "🏢",
            toName: toName,
            content: content,
            kind: kind,
            isZeroToken: zeroToken
        )
        officeDialogues.insert(msg, at: 0)
        if officeDialogues.count > 120 {
            officeDialogues.removeLast(officeDialogues.count - 120)
        }
    }

    func clearDialogues() {
        officeDialogues.removeAll()
    }

    func showBeam(from: UUID, to: UUID, label: String, accentHex: String, duration: Double = 4.5) {
        let beam = ActiveBeamLink(fromAgentId: from, toAgentId: to, label: label, accentHex: accentHex)
        withAnimation(.easeInOut(duration: 0.3)) {
            activeBeams.append(beam)
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            withAnimation(.easeOut(duration: 0.4)) {
                self?.activeBeams.removeAll { $0.id == beam.id }
            }
        }
    }

    func incrementCompletedTasks(for agentId: UUID) {
        guard let i = agents.firstIndex(where: { $0.id == agentId }) else { return }
        agents[i].completedTasks += 1
    }

    // MARK: - Refresh Workspace, Skills, Graphify & CLI Tools

    func syncActiveProjectToSQLite(forPath path: String, explicitPlatform: AppPlatformKind? = nil) {
        let norm = AppProject.normalizedPath(path)
        guard !norm.isEmpty else { return }
        var proj = AppProject.makeFromPath(norm)
        if let explicitPlatform {
            proj.platformKind = explicitPlatform
        }
        activeProjectId = proj.id
        if shouldPersistMemory {
            memoryService.upsertProject(proj)
            projects = memoryService.fetchProjects(limit: 40)
        } else if !projects.contains(where: { $0.id == proj.id }) {
            projects.insert(proj, at: 0)
        }
    }

    func setWorkspacePath(_ newPath: String) {
        let trimmed = newPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != workspacePath else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue else {
            log(.warning, source: "Sistem", "Çalışma klasörü bulunamadı veya geçersiz: \(trimmed)")
            return
        }
        workspacePath = trimmed
        for i in agents.indices {
            agents[i].agyConversationId = nil
        }
        syncActiveProjectToSQLite(forPath: trimmed)
        workspaceRefreshNonce += 1
        refreshWorkspaceAndSkills()
        ensureProjectPowerStackActive(for: trimmed, scheduleAutoIndex: persistConfig, reason: "Proje değişimi")
        saveConfig()
    }

    func switchProject(_ project: AppProject) {
        setWorkspacePath(project.rootPath)
    }

    @discardableResult
    func createAndSwitchProject(name: String, platform: AppPlatformKind, baseDirectory: String? = nil) -> (Bool, String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            return (false, "Proje adı boş olamaz.")
        }
        let slug = trimmedName.lowercased()
            .replacingOccurrences(of: "ı", with: "i").replacingOccurrences(of: "İ", with: "i")
            .replacingOccurrences(of: "ş", with: "s").replacingOccurrences(of: "ğ", with: "g")
            .replacingOccurrences(of: "ü", with: "u").replacingOccurrences(of: "ö", with: "o").replacingOccurrences(of: "ç", with: "c")
            .replacingOccurrences(of: #"[^a-z0-9_-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let safeSlug = slug.isEmpty ? "app-\(Int(Date().timeIntervalSince1970))" : slug
        let parentPath = baseDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? baseDirectory!
            : AppConfig.defaultProjectsRootDirectory()
        let rootURL = URL(fileURLWithPath: parentPath, isDirectory: true).appendingPathComponent(safeSlug, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            let readmeURL = rootURL.appendingPathComponent("README.md")
            if !FileManager.default.fileExists(atPath: readmeURL.path) {
                let readme = "# \(trimmedName)\n\nPlatform: \(platform.displayLabel)\nOluşturuldu: Crims Office App Stüdyo\n"
                try readme.write(to: readmeURL, atomically: true, encoding: .utf8)
            }
            _ = AppProjectScaffold.scaffold(appName: trimmedName, platform: platform, at: rootURL)
            let gitDir = rootURL.appendingPathComponent(".git")
            if !FileManager.default.fileExists(atPath: gitDir.path) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                proc.arguments = ["init", "-q"]
                proc.currentDirectoryURL = rootURL
                // waitUntilExit on a process that failed to launch raises an ObjC exception (crash)
                if (try? proc.run()) != nil {
                    proc.waitUntilExit()
                }
            }
        } catch {
            return (false, "Proje klasörü oluşturulamadı: \(error.localizedDescription)")
        }
        syncActiveProjectToSQLite(forPath: rootURL.path, explicitPlatform: platform)
        setWorkspacePath(rootURL.path)
        syncActiveProjectToSQLite(forPath: rootURL.path, explicitPlatform: platform)
        log(.success, source: "App Stüdyo", "Yeni proje başlatıldı: \(trimmedName) [\(platform.displayLabel)] → \(rootURL.path)")
        return (true, rootURL.path)
    }

    /// Her projede Graphify AI, Caveman ve RTK AI katmanlarının aktif olmasını ve bilgi grafının otomatik oluşmasını sağlar.
    func ensureProjectPowerStackActive(for targetPath: String, scheduleAutoIndex: Bool = true, reason: String = "Proje") {
        var changed = false
        if cavemanMode == .off {
            cavemanMode = .full
            changed = true
        }
        if !enableRTKProxy {
            enableRTKProxy = true
            changed = true
        }
        if !injectGraphifyReport {
            injectGraphifyReport = true
            changed = true
        }
        let requiredPowerSkills: Set<String> = ["rtk-proxy", "graphify", "caveman"]
        for i in skills.indices where requiredPowerSkills.contains(skills[i].id) && !skills[i].isEnabled {
            skills[i].isEnabled = true
            changed = true
        }
        if changed && persistConfig {
            saveConfig()
        }
        if scheduleAutoIndex && persistConfig {
            Task { @MainActor [weak self] in
                await self?.scheduleGraphifyAutoIndexIfNeeded(for: targetPath, incremental: false)
            }
        }
    }

    func scheduleGraphifyAutoIndexIfNeeded(for targetPath: String, incremental: Bool) async {
        guard persistConfig, injectGraphifyReport else { return }
        let fm = FileManager.default
        let standardized = URL(fileURLWithPath: targetPath).standardizedFileURL.path
        let home = fm.homeDirectoryForCurrentUser.standardizedFileURL.path
        guard !standardized.isEmpty, standardized != "/", standardized != home else { return }
        guard !graphifyIndexingPaths.contains(standardized) else { return }
        guard !PowerShellTools.which("graphify").isEmpty else { return }

        let graphJsonPath = URL(fileURLWithPath: standardized).appendingPathComponent("graphify-out/graph.json").path
        let reportPath = URL(fileURLWithPath: standardized).appendingPathComponent("graphify-out/GRAPH_REPORT.md").path
        let hasGraph = fm.fileExists(atPath: graphJsonPath) && fm.fileExists(atPath: reportPath)

        if hasGraph && !incremental {
            if URL(fileURLWithPath: workspacePath).standardizedFileURL.path == standardized && graphSnapshot == nil {
                graphSnapshot = OpenClawWorkspaceService.loadGraphifySnapshot(workspacePath: standardized)
            }
            return
        }
        if hasGraph, let lastAt = lastGraphifyIndexedAt[standardized], Date().timeIntervalSince(lastAt) < 15 {
            return
        }

        graphifyIndexingPaths.insert(standardized)
        defer {
            graphifyIndexingPaths.remove(standardized)
            lastGraphifyIndexedAt[standardized] = Date()
        }

        let projName = URL(fileURLWithPath: standardized).lastPathComponent
        if !hasGraph {
            log(.info, source: "Graphify", "📊 '\(projName)' için Graphify bilgi grafı otomatik oluşturuluyor...")
        }
        let res = await OpenClawWorkspaceService.runGraphifyUpdate(workspacePath: standardized, force: !hasGraph)
        if res.succeeded {
            let loadedSnap = OpenClawWorkspaceService.loadGraphifySnapshot(workspacePath: standardized)
            if URL(fileURLWithPath: workspacePath).standardizedFileURL.path == standardized {
                graphSnapshot = loadedSnap
            }
            let nodeCount = loadedSnap?.nodes.count ?? 0
            log(.success, source: "Graphify", "📊 '\(projName)' bilgi grafı aktif (\(nodeCount > 0 ? "\(nodeCount) çekirdek düğüm" : "GRAPH_REPORT.md hazır")).")
        } else {
            log(.warning, source: "Graphify", "⚠️ '\(projName)' graf güncellemesi atlandı: \(res.output.prefix(120))")
        }
    }

    func refreshWorkspaceAndSkills(enabledIds: Set<String>? = nil) {
        let hasExplicitSelection = (enabledIds != nil) || !skills.isEmpty
        let keep = enabledIds ?? Set(skills.filter { $0.isEnabled }.map { $0.id })
        var scanned = OpenClawWorkspaceService.discoverSkills(openClawHome: openClawHomePath, workspacePath: workspacePath)
        if hasExplicitSelection {
            for i in scanned.indices {
                scanned[i].isEnabled = keep.contains(scanned[i].id)
            }
        }
        skills = scanned
        discoveredAgentsMD = OpenClawWorkspaceService.discoverProjectAgentsMD(workspacePath: workspacePath)
        graphSnapshot = OpenClawWorkspaceService.loadGraphifySnapshot(workspacePath: workspacePath)
        if persistConfig {
            Task { @MainActor [weak self] in
                await self?.refreshGitSummary()
            }
        }
    }

    func refreshGitSummary() async {
        gitBranchSummary = await PowerShellTools.gitStatusSummary(workspacePath: workspacePath)
    }

    func refreshCLITools() async {
        cliStatus = await PowerShellTools.detectInstalledTools()
        if cliStatus.rtkInstalled {
            let gain = await PowerShellTools.runCommand("rtk gain", workspacePath: workspacePath, wrapWithRTK: false)
            if gain.succeeded {
                rtkGainSummary = gain.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        await refreshGitSummary()
    }

    func checkProvidersHealth() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshot = self.providers
            await withTaskGroup(of: (UUID, ProviderHealthStatus).self) { [weak self] group in
                for p in snapshot {
                    group.addTask {
                        let r = await LLMClient.shared.ping(provider: p)
                        return (p.id, ProviderHealthStatus(
                            providerId: p.id,
                            isOnline: r.isOnline,
                            latencyMs: r.latencyMs,
                            lastChecked: Date(),
                            statusMessage: r.message
                        ))
                    }
                }
                for await (id, st) in group {
                    if Task.isCancelled { break }
                    self?.providerStatuses[id] = st
                    if !st.isOnline && (st.statusMessage.contains("needsAuth") || st.statusMessage.contains("401")) {
                        self?.markProviderCooldown(id, seconds: 300)
                    }
                }
            }
        }
    }

    // MARK: - Self-Evolution & Mac System Control

    @discardableResult
    func selfRebuildAndRestart(reason: String = "") async -> (Bool, String) {
        guard !isSelfRebuilding else {
            return (false, "Kendini derleme işlemi zaten devam ediyor.")
        }
        isSelfRebuilding = true
        defer { isSelfRebuilding = false }
        log(.info, source: "Öz-Gelişim", "Crims Office kendini derliyor ve yeniden başlatıyor: \(reason)")
        saveConfig()
        ConfigStore.shared.flush()
        let res = await PowerShellTools.performSelfRebuild(workspacePath: workspacePath, timeoutSeconds: 240)
        if res.0 {
            log(.success, source: "Öz-Gelişim", res.1)
        } else {
            log(.error, source: "Öz-Gelişim", String(res.1.prefix(300)))
        }
        saveConfig()
        ConfigStore.shared.flush()
        return res
    }

    func restartApp(reason: String = "") {
        log(.info, source: "Sistem", "Uygulama yeniden başlatılıyor... \(reason)")
        saveConfig()
        ConfigStore.shared.flush()
        PowerShellTools.triggerAppRelaunch()
    }

    func toggleSkill(id: String) {
        if let i = skills.firstIndex(where: { $0.id == id }) {
            skills[i].isEnabled.toggle()
            saveConfig()
        }
    }

    // MARK: - 1-Click Magic API Key Auto-Setup

    func quickConnectAPIKey(_ rawKey: String) async -> (Bool, String) {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return (false, "API anahtarı boş.") }

        let targetKind: ProviderKind
        if key.hasPrefix("sk-ant-") {
            targetKind = .claude
        } else if key.hasPrefix("AIza") {
            targetKind = .gemini
        } else if key.hasPrefix("evren_llm_") || key.lowercased().hasPrefix("evren_") {
            targetKind = .evren
        } else if key.hasPrefix("sk-or-") {
            targetKind = .openRouter
        } else if key.hasPrefix("sk_") || key.hasPrefix("pk_") {
            targetKind = .pollinations
        } else if key.hasPrefix("sk-proj-") || key.hasPrefix("sk-") {
            targetKind = .openai
        } else if key.hasPrefix("gsk_") {
            targetKind = .groq
        } else if key.hasPrefix("nvapi-") {
            targetKind = .nvidia
        } else if key.hasPrefix("hf_") {
            targetKind = .huggingface
        } else if key.hasPrefix("csk-") {
            targetKind = .cerebras
        } else {
            targetKind = .kilo
        }

        let targetId: UUID
        if let idx = providers.firstIndex(where: { $0.kind == targetKind }) {
            providers[idx].apiKey = key
            providers[idx].isEnabled = true
            if targetKind == .pollinations {
                providers[idx].baseURL = "https://gen.pollinations.ai/v1"
                providers[idx].authStyle = .bearer
            }
            providers[idx].capabilities = ProviderCapabilities.defaults(for: targetKind, baseURL: providers[idx].normalizedBaseURL)
            targetId = providers[idx].id
        } else {
            let newProv = APIProviderConfig.presetProvider(for: targetKind, apiKey: key)
            providers.append(newProv)
            targetId = newProv.id
        }
        saveConfig()

        if targetKind == .evren {
            _ = await acceptEvrenTerms(for: targetId)
        }
        let modelRes = await fetchModels(for: targetId)
        let testRes = await testConnection(for: targetId)
        if testRes.0 {
            return (true, "\(targetKind.displayName) otomatik kuruldu! \(modelRes.1) · \(testRes.1)")
        } else {
            return (false, "\(targetKind.displayName) kaydedildi ancak test yanıtı: \(testRes.1)")
        }
    }

    // MARK: - Ambient Movement & Inter-Agent Social Chatter (0 Token!)

    private func startAmbientLoop() {
        ambientTimer?.invalidate()
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tickAmbientOffice() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ambientTimer = timer
        // Açılışta ekibin hemen canlanması için kısa bir başlangıç yürüyüşü tetikle
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(0.6))
            self?.tickAmbientOffice(forceStroll: true)
        }
    }

    static func classifyFloorZone(for point: Point2D, deskPosition: Point2D) -> (zone: OfficeZone, bubble: String) {
        if hypot(point.x - deskPosition.x, point.y - deskPosition.y) < 0.09 {
            return (.desk, "Podunda bekliyor")
        }
        if point.x < 0.36 && point.y > 0.66 {
            return (.coffeeLounge, "Senkronizasyon merkezine geçiyor")
        }
        if point.x > 0.64 && point.y > 0.66 {
            return (.serverRack, "Bellek & İndeks Havuzuna geçiyor")
        }
        if point.x > 0.34 && point.x < 0.66 && point.y > 0.36 && point.y < 0.64 {
            return (.meetingRoom, "Konsensüs odasına geçiyor")
        }
        return (.visitingPeer, "Ağ içinde geçiş yapıyor")
    }

    func resolveNonOverlappingTarget(_ raw: Point2D, for agentId: UUID) -> Point2D {
        var candidate = Point2D(
            x: min(0.88, max(0.10, raw.x)),
            y: min(0.84, max(0.15, raw.y))
        )
        for other in agents where other.id != agentId {
            let dx = candidate.x - other.currentPosition.x
            let dy = candidate.y - other.currentPosition.y
            let dist = hypot(dx, dy)
            if dist < 0.055 {
                let angle = dist > 0.001 ? atan2(dy, dx) : Double(abs(agentId.hashValue) % 628) / 100.0
                candidate.x = min(0.88, max(0.10, other.currentPosition.x + cos(angle) * 0.068))
                candidate.y = min(0.84, max(0.15, other.currentPosition.y + sin(angle) * 0.068))
            }
        }
        return candidate
    }

    /// Ajanın o anki gerçek 30 FPS ekrandaki konumunu döndürür (struct kopyalamadan)
    func visualPosition(for agentId: UUID, at now: Date = Date()) -> Point2D {
        if let motion = activeWalkMotions[agentId] {
            return motion.sample(at: now).point
        }
        if let idx = agents.firstIndex(where: { $0.id == agentId }) {
            return agents[idx].currentPosition
        }
        return Point2D(x: 0.5, y: 0.5)
    }

    /// Yürüyüş kalkış/varış yumuşatma faktörü (0.0...1.0)
    func strideIntensity(for agentId: UUID, at now: Date = Date()) -> Double {
        if let motion = activeWalkMotions[agentId] {
            return motion.sample(at: now).strideIntensity
        }
        return walkingAgentIds.contains(agentId) ? 1.0 : 0.0
    }

    @MainActor
    func moveAgent(
        _ agentId: UUID,
        to rawTarget: Point2D,
        zone: OfficeZone,
        status: AgentStatus? = nil,
        bubble: String? = nil
    ) {
        guard let idx = agents.firstIndex(where: { $0.id == agentId }) else { return }
        let now = Date()
        let target = zone == .desk ? rawTarget : resolveNonOverlappingTarget(rawTarget, for: agentId)
        // Yürüyüş ortasında yön değiştirilirse ekrandaki GERÇEK konumdan başla (geriye kayma/moonwalk sıfır)
        let start = visualPosition(for: agentId, at: now)
        let dx = target.x - start.x
        let dy = target.y - start.y
        let distance = hypot(dx, dy)

        if abs(dx) > 0.012 {
            agentFacingLeft[agentId] = dx < 0
        }

        if let status {
            agents[idx].status = status
        }
        if let bubble {
            agents[idx].statusBubble = bubble
        }

        guard distance > 0.02 else {
            agents[idx].currentPosition = target
            agents[idx].currentZone = zone
            walkTokens[agentId] = nil
            walkingAgentIds.remove(agentId)
            activeWalkMotions[agentId] = nil
            return
        }

        let token = UUID()
        walkTokens[agentId] = token
        let duration = min(3.8, max(1.3, distance * 4.8))
        let bendSign: Double = (abs(agentId.hashValue) % 2 == 0) ? 1.0 : -1.0
        let arcBend = min(0.032, distance * 0.12) * bendSign

        activeWalkMotions[agentId] = AgentWalkMotion(
            from: start,
            to: target,
            startedAt: now,
            duration: duration,
            arcBend: arcBend
        )
        walkingAgentIds.insert(agentId)
        agents[idx].currentPosition = target
        agents[idx].currentZone = zone

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, self.walkTokens[agentId] == token else { return }
            self.walkingAgentIds.remove(agentId)
            self.activeWalkMotions.removeValue(forKey: agentId)
            self.walkTokens[agentId] = nil
            guard let arrivedIdx = self.agents.firstIndex(where: { $0.id == agentId }),
                  !self.agents[arrivedIdx].status.isBusy else { return }
            if self.agents[arrivedIdx].currentZone == .desk {
                self.agents[arrivedIdx].status = .idle
                self.agents[arrivedIdx].statusBubble = "Hazır"
            } else if self.agents[arrivedIdx].status == .chatting {
                let quietToken = UUID()
                self.walkTokens[agentId] = quietToken
                try? await Task.sleep(for: .seconds(4.0))
                guard self.walkTokens[agentId] == quietToken,
                      !self.walkingAgentIds.contains(agentId),
                      let settleIdx = self.agents.firstIndex(where: { $0.id == agentId }),
                      self.agents[settleIdx].status == .chatting else { return }
                self.walkTokens[agentId] = nil
                self.agents[settleIdx].status = .idle
            }
        }
    }

    private static let ambientDialoguePairs: [(String, String)] = [
        ("Yeni görev veya kuyruk var mı?", "Compute pod hazır, bekliyorum"),
        ("Ekip senkronu güncel mi?", "Tüm düğümler senkronize"),
        ("Mimari bağlamı tarıyorum", "Özet paylaşıma hazır"),
        ("Bellek indeksi doğrulansın mı?", "SQLite FTS5 + vektör indeks güncel"),
        ("API gecikmeleri dengede mi?", "Sağlık kontrolü nominal"),
        ("Son derleme kapısı nasıl?", "Test ve build sinyalleri temiz"),
        ("Grafik ve bulgular hazır mı?", "Artefakt katmanına işlendi"),
        ("Sonraki aşamaya hazır mısın?", "Hazır, görev dağıtımı aktif")
    ]

    func tickAmbientOffice(forceStroll: Bool = false) {
        guard enableAmbientMovement else { return }
        let idleAgents = agents.filter { ($0.status == .idle || $0.status == .chatting) && !walkingAgentIds.contains($0.id) }
        guard !idleAgents.isEmpty else { return }

        if !forceStroll,
           let awayAgent = idleAgents.first(where: { $0.currentZone != .desk }),
           Int.random(in: 0..<3) == 0 {
            moveAgent(
                awayAgent.id,
                to: awayAgent.deskPosition,
                zone: .desk,
                status: .idle,
                bubble: "Hazır"
            )
        }

        // Aynı anda en fazla 3 ajan bölgeler arasında senkronize geçiş yapsın
        let activeStrollers = agents.filter { $0.currentZone != .desk && ($0.status == .idle || $0.status == .chatting || walkingAgentIds.contains($0.id)) }.count
        guard activeStrollers < 3 else { return }

        let deskCandidates = idleAgents.filter { $0.currentZone == .desk }
        guard !deskCandidates.isEmpty else { return }
        let chosen = deskCandidates[ambientStepIndex % deskCandidates.count]
        ambientStepIndex += 1

        // Sosyal sohbet açıksa ekip arkadaşının yanına uğrayıp UI'da canlı iki yönlü sohbet başlat (0 token)
        if enableSocialChatter,
           (forceStroll || ambientStepIndex.isMultiple(of: 2)),
           let peer = idleAgents.first(where: { $0.id != chosen.id && $0.currentZone == .desk }) {
            triggerAmbientPeerDialogue(from: chosen, to: peer)
            return
        }

        let scenicSpots: [(Point2D, OfficeZone, String)] = [
            (Point2D(x: 0.24, y: 0.78), .coffeeLounge, "🧠 Bellek havuzu"),
            (Point2D(x: 0.76, y: 0.78), .serverRack, "🖥️ Runtime Hub"),
            (Point2D(x: 0.59, y: 0.51), .meetingRoom, "🕸️ Mesh senkronu"),
            (Point2D(x: 0.41, y: 0.49), .meetingRoom, "📡 Bağlam paylaşımı"),
            (Point2D(x: 0.28, y: 0.72), .coffeeLounge, "⚡ Önbellek indeksi"),
            (Point2D(x: 0.72, y: 0.72), .serverRack, "🛡️ Telemetry tarama")
        ]
        let pick = scenicSpots[ambientStepIndex % scenicSpots.count]
        moveAgent(chosen.id, to: pick.0, zone: pick.1, status: .chatting, bubble: pick.2)
    }

    /// Computes a collision-free visiting coordinate next to `peerDesk` so peer nameplates never stack under top-row pods like Atlas.
    static func ambientVisitSpot(forPeerDesk peerDesk: Point2D) -> Point2D {
        let offsetX = peerDesk.x >= 0.5 ? -0.115 : 0.115
        let clampedX = min(0.86, max(0.14, peerDesk.x + offsetX))
        let safeY = peerDesk.y < 0.26 ? 0.27 : min(0.80, max(0.22, peerDesk.y + 0.035))
        return Point2D(x: clampedX, y: safeY)
    }

    /// İki ajanı sohbet/toplantı sırasında birbirine doğru döndürür
    func updateMutualFacing(between firstId: UUID, and secondId: UUID) {
        guard let a = agents.first(where: { $0.id == firstId }),
              let b = agents.first(where: { $0.id == secondId }) else { return }
        let dx = b.currentPosition.x - a.currentPosition.x
        if abs(dx) > 0.005 {
            agentFacingLeft[firstId] = dx < 0
            agentFacingLeft[secondId] = dx > 0
        }
    }

    private func triggerAmbientPeerDialogue(from chosen: OfficeAgent, to peer: OfficeAgent) {
        let pair = Self.ambientDialoguePairs[ambientStepIndex % Self.ambientDialoguePairs.count]
        let spot = Self.ambientVisitSpot(forPeerDesk: peer.deskPosition)
        moveAgent(chosen.id, to: spot, zone: .visitingPeer, status: .chatting, bubble: "💬 \(pair.0)")
        showBeam(from: chosen.id, to: peer.id, label: "💬 Sohbet", accentHex: chosen.accentHex, duration: 4.5)
        recordDialogue(from: chosen, toName: peer.name, content: pair.0, kind: .social, zeroToken: true)

        let peerId = peer.id
        let chosenId = chosen.id
        let chosenName = chosen.name
        let peerAccent = peer.accentHex
        let replyLine = pair.1

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard let self,
                  let peerIdx = self.agents.firstIndex(where: { $0.id == peerId }),
                  !self.agents[peerIdx].status.isBusy else { return }
            self.updateMutualFacing(between: chosenId, and: peerId)
            self.agents[peerIdx].status = .chatting
            self.agents[peerIdx].statusBubble = "💬 \(replyLine)"
            let livePeer = self.agents[peerIdx]
            self.showBeam(from: peerId, to: chosenId, label: "💬 Yanıt", accentHex: peerAccent, duration: 3.4)
            self.recordDialogue(from: livePeer, toName: chosenName, content: replyLine, kind: .social, zeroToken: true)

            try? await Task.sleep(for: .seconds(3.8))
            guard let restoreIdx = self.agents.firstIndex(where: { $0.id == peerId }),
                  self.agents[restoreIdx].status == .chatting else { return }
            self.agents[restoreIdx].status = .idle
            self.agents[restoreIdx].statusBubble = "Hazır"
        }
    }

    func recallAllAgentsToDesks() {
        for agent in agents {
            let statusOverride: AgentStatus? = agent.status.isBusy ? nil : .idle
            let bubbleOverride: String? = agent.status.isBusy ? nil : "Hazır"
            moveAgent(
                agent.id,
                to: agent.deskPosition,
                zone: .desk,
                status: statusOverride,
                bubble: bubbleOverride
            )
        }
    }

    // MARK: - Provider & Agent CRUD

    func updateProvider(_ p: APIProviderConfig) {
        if let idx = providers.firstIndex(where: { $0.id == p.id }) {
            providers[idx] = p
            providerCooldowns.removeValue(forKey: p.id)
            providerConsecutiveErrors[p.id] = 0
            providerStatuses.removeValue(forKey: p.id)
            saveConfig()
        }
    }

    func addCustomProvider(name: String, baseURL: String, apiKey: String, authStyle: AuthHeaderStyle, defaultModel: String, kind: ProviderKind = .custom) {
        let preset = APIProviderConfig.presetProvider(for: kind, apiKey: apiKey)
        let m = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModels = m.isEmpty ? preset.models : ([m] + preset.models.filter { $0 != m })
        let prov = APIProviderConfig(
            name: name.isEmpty ? preset.name : name,
            kind: kind,
            baseURL: baseURL.isEmpty ? preset.baseURL : baseURL,
            apiKey: apiKey,
            authStyle: authStyle,
            models: resolvedModels.isEmpty ? ["gpt-5.4-mini"] : resolvedModels,
            defaultModel: m.isEmpty ? preset.defaultModel : m
        )
        providers.append(prov)
        saveConfig()
    }

    func addPresetProvider(kind: ProviderKind) -> APIProviderConfig {
        if let existing = providers.first(where: { $0.kind == kind }) {
            return existing
        }
        let prov = APIProviderConfig.presetProvider(for: kind)
        providers.append(prov)
        saveConfig()
        return prov
    }

    func deleteProvider(id: UUID) {
        guard providers.count > 1 else { return }
        providers.removeAll { $0.id == id }
        providerStatuses.removeValue(forKey: id)
        providerCooldowns.removeValue(forKey: id)
        if let replacement = providers.first(where: { $0.isEnabled && $0.isConfigured }) ?? providers.first {
            for i in agents.indices where agents[i].providerId == id {
                agents[i].providerId = replacement.id
                agents[i].modelId = replacement.defaultModel
                agents[i].agyConversationId = nil
            }
        }
        saveConfig()
    }

    func fetchModels(for id: UUID) async -> (Bool, String) {
        guard let initialProv = provider(for: id) else { return (false, "Sağlayıcı yok.") }
        do {
            let list = try await LLMClient.shared.fetchModels(provider: initialProv)
            guard let i = providers.firstIndex(where: { $0.id == id }) else {
                return (false, "Sağlayıcı artık mevcut değil.")
            }
            providers[i].models = list
            if !list.contains(providers[i].defaultModel), let first = list.first {
                providers[i].defaultModel = first
            }
            saveConfig()
            log(.success, source: providers[i].name, "\(list.count) model çekildi.")
            return (true, "\(list.count) model senkronize edildi.")
        } catch {
            log(.error, source: initialProv.name, error.localizedDescription)
            return (false, error.localizedDescription)
        }
    }

    func testConnection(for id: UUID) async -> (Bool, String) {
        guard let prov = provider(for: id) else { return (false, "Sağlayıcı yok.") }
        let model = prov.defaultModel.isEmpty ? (prov.models.first ?? "auto") : prov.defaultModel
        do {
            let res = try await LLMClient.shared.streamChat(
                provider: prov, model: model, systemPrompt: "Kısa cevap ver.",
                messages: [ChatMessage(role: "user", content: "Sadece 'Aktif' yaz.")],
                temperature: 0.1, stream: false, allowLocalEdits: false, onDelta: { _ in }
            )
            recordModelSuccess(providerId: prov.id, modelId: res.resolvedModel, latencyMs: res.latencyMs)
            providerStatuses[prov.id] = ProviderHealthStatus(
                providerId: prov.id,
                isOnline: true,
                latencyMs: res.latencyMs,
                lastChecked: Date(),
                statusMessage: "Aktif (\(res.resolvedModel))"
            )
            let msg = "Bağlandı (\(res.resolvedModel) · \(res.latencyMs) ms)"
            log(.success, source: prov.name, msg)
            return (true, msg)
        } catch {
            recordModelFailure(provider: prov, modelId: model, error: error)
            providerStatuses[prov.id] = ProviderHealthStatus(
                providerId: prov.id,
                isOnline: false,
                latencyMs: 0,
                lastChecked: Date(),
                statusMessage: String(error.localizedDescription.prefix(64))
            )
            log(.error, source: prov.name, error.localizedDescription)
            return (false, error.localizedDescription)
        }
    }

    func acceptEvrenTerms(for id: UUID) async -> (Bool, String) {
        guard let initialProv = provider(for: id) else { return (false, "Bulunamadı.") }
        do {
            let res = try await LLMClient.shared.acceptEvrenTerms(provider: initialProv)
            guard let i = providers.firstIndex(where: { $0.id == id }) else {
                return (false, "Sağlayıcı artık mevcut değil.")
            }
            providers[i].evrenTermsAcceptedVersion = res.version
            saveConfig()
            log(.success, source: providers[i].name, res.summary)
            return (true, res.summary)
        } catch {
            log(.error, source: initialProv.name, error.localizedDescription)
            return (false, error.localizedDescription)
        }
    }

    func checkEvrenQuota(for id: UUID) async -> (Bool, String) {
        guard let initialProv = provider(for: id) else { return (false, "Bulunamadı.") }
        do {
            let q = try await LLMClient.shared.fetchEvrenQuota(provider: initialProv)
            guard let i = providers.firstIndex(where: { $0.id == id }) else {
                return (false, "Sağlayıcı artık mevcut değil.")
            }
            providers[i].lastQuotaSummary = q
            saveConfig()
            log(.info, source: providers[i].name, q)
            return (true, q)
        } catch {
            log(.error, source: initialProv.name, error.localizedDescription)
            return (false, error.localizedDescription)
        }
    }

    func updateAgent(_ updated: OfficeAgent) {
        if let i = agents.firstIndex(where: { $0.id == updated.id }) {
            var next = updated
            let trimmedName = next.name.trimmingCharacters(in: .whitespacesAndNewlines)
            next.name = trimmedName.isEmpty ? agents[i].name : trimmedName
            next.temperature = next.temperature.isFinite ? min(max(next.temperature, 0.0), 2.0) : 0.5
            if agents[i].providerId != next.providerId || agents[i].modelId != next.modelId || agents[i].systemPrompt != next.systemPrompt {
                next.agyConversationId = nil
            }
            agents[i] = next
            saveConfig()
        }
    }

    nonisolated static let standardDeskPositions: [Point2D] = [
        Point2D(x: 0.50, y: 0.16), // Desk 0 (Top Center Lead - Atlas)
        Point2D(x: 0.17, y: 0.22), // Desk 1 (Left Upper Wing)
        Point2D(x: 0.83, y: 0.22), // Desk 2 (Right Upper Wing)
        Point2D(x: 0.17, y: 0.56), // Desk 3 (Left Wing)
        Point2D(x: 0.83, y: 0.56), // Desk 4 (Right Wing)
        Point2D(x: 0.50, y: 0.82), // Desk 5 (Bottom Center Command)
        Point2D(x: 0.33, y: 0.34), // Desk 6 (Left Inner)
        Point2D(x: 0.67, y: 0.34), // Desk 7 (Right Inner)
        Point2D(x: 0.33, y: 0.68), // Desk 8 (Left Lower Inner)
        Point2D(x: 0.67, y: 0.68)  // Desk 9 (Right Lower Inner)
    ]

    /// Reassigns desk positions cleanly when loaded configs contain colliding legacy coordinates or overlapping desks.
    @discardableResult
    nonisolated static func normalizeCollidingDeskPositions(_ agents: inout [OfficeAgent]) -> Bool {
        guard !agents.isEmpty else { return false }

        let legacyTopRow = agents.contains { abs($0.deskPosition.y - 0.30) < 0.02 || abs($0.deskPosition.y - 0.65) < 0.02 || abs($0.deskPosition.y - 0.48) < 0.02 }
        var hasClosePair = false
        for i in 0..<agents.count {
            for j in (i + 1)..<agents.count {
                let dx = agents[i].deskPosition.x - agents[j].deskPosition.x
                let dy = agents[i].deskPosition.y - agents[j].deskPosition.y
                if abs(dx) < 0.26 && abs(dy) < 0.16 {
                    hasClosePair = true
                    break
                }
            }
            if hasClosePair { break }
        }
        guard legacyTopRow || hasClosePair else { return false }

        // Keep Atlas pinned to the lead top-center seat (Slot 0)
        if let atlasIdx = agents.firstIndex(where: { $0.name.lowercased() == "atlas" }), atlasIdx != 0 {
            agents.swapAt(0, atlasIdx)
        }
        for i in agents.indices {
            let slot = Self.standardDeskPositions[i % Self.standardDeskPositions.count]
            agents[i].deskPosition = slot
            agents[i].currentPosition = slot
        }
        return true
    }

    func nextAvailableDeskPosition() -> Point2D {
        for pos in Self.standardDeskPositions {
            let occupied = agents.contains { a in
                let dx = a.deskPosition.x - pos.x
                let dy = a.deskPosition.y - pos.y
                return abs(dx) < 0.18 && abs(dy) < 0.14
            }
            if !occupied { return pos }
        }
        let c = agents.count
        return Point2D(x: 0.18 + Double(c % 3) * 0.32, y: 0.20 + Double((c / 3) % 3) * 0.28)
    }

    private func evalCalibrationsMap() -> [String: EvalCalibrationRecord] {
        let rows = memoryService.fetchCalibrationRecords(limit: 200, workspacePath: workspacePath)
        var out: [String: EvalCalibrationRecord] = [:]
        out.reserveCapacity(rows.count)
        for r in rows {
            out["\(r.providerKind.lowercased())|\(r.modelId.lowercased())|\(r.roleSpecialty)"] = r
        }
        return out
    }

    func recommendedHireRoute(
        name: String,
        title: String,
        prompt: String,
        requestedModel: String = "auto"
    ) -> ModelSelectionDecision {
        ModelRouter.selectModelForHire(
            name: name,
            title: title,
            systemPrompt: prompt,
            requestedModel: requestedModel,
            providers: providers,
            existingAgents: agents,
            providerStatuses: providerStatuses,
            providerCooldowns: providerCooldowns,
            modelMetrics: modelMetrics,
            evalCalibrations: evalCalibrationsMap(),
            providerQuotaUsage: providerQuotaUsage,
            preferZDR: enableZDR
        )
    }

    private func suggestionTopologySignature(excludeAgentId: UUID?) -> Int {
        var h = Hasher()
        h.combine(excludeAgentId)
        h.combine(enableZDR)
        h.combine(providers.count)
        for p in providers where p.isEnabled && p.isConfigured {
            h.combine(p.id)
            h.combine(p.defaultModel)
            h.combine(p.models.count)
            h.combine(providerStatuses[p.id]?.isOnline)
        }
        h.combine(agents.count)
        for a in agents where a.id != excludeAgentId {
            h.combine(a.id)
            h.combine(a.providerId)
            h.combine(a.modelId)
            h.combine(a.status.isBusy)
        }
        h.combine(providerCooldowns.count)
        h.combine(modelMetrics.count)
        var totalInFlight = 0
        var totalErrors = 0
        for v in modelMetrics.values {
            totalInFlight += v.inFlightCount
            totalErrors += v.consecutiveErrors
        }
        h.combine(totalInFlight)
        h.combine(totalErrors)
        for (pid, q) in providerQuotaUsage {
            h.combine(pid)
            h.combine(q.recentRequestTimestamps.count)
            h.combine(q.rateLimitHits)
            h.combine(q.serverRemainingRequestsMinute)
            h.combine(q.serverRemainingRequestsDay)
        }
        return h.finalize()
    }

    func suggestedModelCandidates(
        name: String,
        title: String,
        prompt: String,
        excludeAgentId: UUID? = nil,
        limit: Int = 6
    ) -> [ModelCandidateSuggestion] {
        let now = Date()
        let sig = suggestionTopologySignature(excludeAgentId: excludeAgentId)
        let key = "\(name)|\(title)|\(prompt.prefix(96))|\(excludeAgentId?.uuidString ?? "all")|\(limit)"
        if let cached = modelSuggestionCache[key], cached.signature == sig, now < cached.expiresAt {
            return cached.items
        }
        let existing = excludeAgentId.map { exId in agents.filter { $0.id != exId } } ?? agents
        let items = ModelRouter.suggestTopCandidates(
            name: name,
            title: title,
            systemPrompt: prompt,
            providers: providers,
            existingAgents: existing,
            providerStatuses: providerStatuses,
            providerCooldowns: providerCooldowns,
            modelMetrics: modelMetrics,
            limit: limit,
            evalCalibrations: evalCalibrationsMap(),
            providerQuotaUsage: providerQuotaUsage,
            preferZDR: enableZDR,
            now: now
        )
        if modelSuggestionCache.count > 48 {
            modelSuggestionCache.removeAll(keepingCapacity: true)
        }
        modelSuggestionCache[key] = (signature: sig, expiresAt: now.addingTimeInterval(2.5), items: items)
        return items
    }

    @discardableResult
    func hireAgent(
        name: String,
        title: String,
        emoji: String,
        modelId: String,
        systemPrompt: String,
        temperature: Double = 0.25,
        avatarAsset: String? = nil,
        hiredBy: OfficeAgent? = nil
    ) -> (success: Bool, message: String, agent: OfficeAgent?) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            return (false, "Ajan adı boş olamaz.", nil)
        }
        if let existing = agents.first(where: { $0.name.lowercased() == cleanName.lowercased() }) {
            return (true, "'\(existing.name)' (\(existing.title)) zaten ofiste çalışıyor (Model: \(existing.modelId)). Doğrudan <tool name=\"delegate\">\(existing.name)|||görev</tool> ile görev devredebilirsin.", existing)
        }

        let pos = nextAvailableDeskPosition()
        let colorPalette = ["#A855F7", "#10B981", "#F59E0B", "#EC4899", "#6366F1", "#14B8A6", "#E11D48", "#8B5CF6"]
        let accentHex = colorPalette[agents.count % colorPalette.count]
        let symbols = ["chevron.left.forwardslash.chevron.right", "magnifyingglass.circle.fill", "checkmark.shield.fill", "paintbrush.pointed.fill", "wrench.and.screwdriver.fill", "bolt.fill", "terminal.fill"]
        let symbolName = symbols[agents.count % symbols.count]

        let resolvedTitle = title.isEmpty ? "Uzman Mühendis" : title
        let resolvedPrompt = systemPrompt.isEmpty
            ? "Sen \(cleanName), \(resolvedTitle) görevindeki uzmansın. Verilen görevleri en yüksek mühendislik kalitesiyle yerine getirirsin."
            : systemPrompt
        let decision = recommendedHireRoute(
            name: cleanName,
            title: resolvedTitle,
            prompt: resolvedPrompt,
            requestedModel: modelId
        )
        let matchedProv = decision.provider
        let cleanModel = decision.modelId
        let fallbacks = decision.fallbackModelIds
        let clampedTemp = temperature.isFinite ? min(max(temperature, 0.0), 2.0) : 0.25

        let resolvedAvatar = (avatarAsset?.isEmpty == false)
            ? avatarAsset!
            : OfficeAvatarPreset.recommendedAsset(forName: cleanName, title: resolvedTitle, fallbackIndex: agents.count)

        let newAgent = OfficeAgent(
            name: cleanName,
            title: resolvedTitle,
            emoji: emoji.isEmpty ? "⚡️" : emoji,
            avatarAsset: resolvedAvatar,
            symbolName: symbolName,
            accentHex: accentHex,
            providerId: matchedProv.id,
            modelId: cleanModel,
            systemPrompt: resolvedPrompt,
            temperature: clampedTemp,
            deskPosition: pos,
            currentPosition: pos,
            currentZone: .desk,
            status: .idle,
            statusBubble: "İşe alındı, görev bekliyor",
            messages: [],
            completedTasks: 0,
            fallbackModelIds: fallbacks
        )

        agents.append(newAgent)
        if hiredBy == nil || selectedAgentId == nil {
            selectedAgentId = newAgent.id
        }
        saveConfig()

        if let lead = hiredBy {
            showBeam(from: lead.id, to: newAgent.id, label: "🎉 İşe Alındı", accentHex: accentHex, duration: 6.0)
            recordDialogue(
                from: lead,
                toName: "Tüm Ofis",
                content: "🎉 Ajan Kaynakları (AR): '\(cleanName)' (\(newAgent.title)) işe alındı. Model: \(cleanModel) (\(matchedProv.name)) · \(decision.reason)",
                kind: .social
            )
        }
        log(.success, source: "Ajan Kaynakları", "\(cleanName) (\(newAgent.title)) işe alındı → \(cleanModel) (\(matchedProv.name)) [\(decision.reason)]")

        return (true, "✅ '\(cleanName)' (\(newAgent.title)) başarıyla işe alındı ve masasına oturdu. Model: \(cleanModel) (\(matchedProv.name)) — Seçim gerekçesi: \(decision.reason). Artık <tool name=\"delegate\">\(cleanName)|||görev detayı</tool> ile görev devredebilirsin.", newAgent)
    }

    @discardableResult
    func addAgent(
        name: String,
        title: String,
        emoji: String,
        accentHex: String,
        providerId: UUID,
        modelId: String,
        systemPrompt: String,
        temperature: Double = 0.25,
        avatarAsset: String? = nil
    ) -> (Bool, String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            return (false, "Ajan adı boş olamaz.")
        }
        if let existing = agents.first(where: { $0.name.lowercased() == cleanName.lowercased() }) {
            selectedAgentId = existing.id
            log(.warning, source: "Ajan Kaynakları", "'\(existing.name)' zaten ofiste mevcut; yeni kopya eklenmedi.")
            return (false, "'\(existing.name)' adlı ajan zaten ofiste var.")
        }
        let pos = nextAvailableDeskPosition()
        let trimmedModelReq = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAutoModel = trimmedModelReq.isEmpty || trimmedModelReq.lowercased() == "auto"
        let requestedProv = provider(for: providerId)
        let decision = recommendedHireRoute(
            name: cleanName,
            title: title.isEmpty ? "Uzman Ajan" : title,
            prompt: systemPrompt,
            requestedModel: isAutoModel ? "auto" : trimmedModelReq
        )
        let finalProviderId: UUID
        let finalModelId: String
        if !isAutoModel,
           let rp = requestedProv,
           rp.isEnabled,
           rp.isConfigured {
            finalProviderId = rp.id
            finalModelId = trimmedModelReq
        } else {
            finalProviderId = decision.provider.id
            finalModelId = decision.modelId
        }
        let fallbacks = decision.fallbackModelIds.filter { $0.caseInsensitiveCompare(finalModelId) != .orderedSame }
        let resolvedAvatar = (avatarAsset?.isEmpty == false)
            ? avatarAsset!
            : OfficeAvatarPreset.recommendedAsset(forName: cleanName, title: title, fallbackIndex: agents.count)
        let a = OfficeAgent(
            name: cleanName, title: title.isEmpty ? "Uzman Ajan" : title,
            emoji: emoji.isEmpty ? "🤖" : emoji, avatarAsset: resolvedAvatar, symbolName: "sparkles",
            accentHex: accentHex.isEmpty ? "#38BDF8" : accentHex, providerId: finalProviderId, modelId: finalModelId,
            systemPrompt: systemPrompt, temperature: temperature, deskPosition: pos, currentPosition: pos,
            fallbackModelIds: fallbacks
        )
        agents.append(a)
        selectedAgentId = a.id
        saveConfig()
        let provLabel = provider(for: finalProviderId)?.name ?? "API"
        log(.success, source: "Ajan Kaynakları", "\(cleanName) (\(a.title)) ofise eklendi → \(provLabel) / \(finalModelId).")
        return (true, "\(cleanName) eklendi (\(finalModelId)).")
    }

    private func clearWalkState(for id: UUID) {
        walkTokens.removeValue(forKey: id)
        walkingAgentIds.remove(id)
        activeWalkMotions.removeValue(forKey: id)
    }

    func cleanupRemovedAgentUI(id: UUID) {
        clearWalkState(for: id)
        agentFacingLeft.removeValue(forKey: id)
        activeBeams.removeAll { $0.fromAgentId == id || $0.toAgentId == id }
        flyingPackets.removeAll { $0.fromAgentId == id || $0.toAgentId == id }
        searchedTopicsByAgent.removeValue(forKey: id)
    }

    func appendFileEditRecord(_ record: FileEditRecord) {
        fileEdits.insert(record, at: 0)
        if fileEdits.count > 200 {
            fileEdits.removeLast(fileEdits.count - 200)
        }
        workspaceRefreshNonce += 1
    }

    func resetToSingleAgentOffice() {
        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()
        activeTaskTokens.removeAll()
        walkTokens.removeAll()
        walkingAgentIds.removeAll()
        activeWalkMotions.removeAll()
        agentFacingLeft.removeAll()
        flyingPackets.removeAll()
        searchedTopicsByAgent.removeAll()
        let agyId = providers.first(where: { $0.kind == .antigravityCLI && $0.isEnabled && $0.isConfigured })?.id
        let evrenId = providers.first(where: { $0.kind == .evren })?.id ?? (providers.first?.id ?? UUID())
        agents = OfficeAgent.defaultAgents(antigravityId: agyId, evrenId: evrenId)
        selectedAgentId = agents.first?.id
        officeDialogues.removeAll()
        activeBeams.removeAll()
        saveConfig()
        log(.info, source: "Ajan Kaynakları", "Ofis 1 kişilik başlangıç ekibine (Atlas AR Direktörü) sıfırlandı.")
    }

    func deleteAgent(id: UUID) {
        cancelIndividualTask(for: id)
        cleanupRemovedAgentUI(id: id)
        agents.removeAll { $0.id == id }
        if selectedAgentId == id { selectedAgentId = agents.first?.id }
        saveConfig()
    }

    func clearHistory(for id: UUID) {
        cancelIndividualTask(for: id)
        if let i = agents.firstIndex(where: { $0.id == id }) {
            agents[i].messages.removeAll()
            agents[i].agyConversationId = nil
            saveConfig()
        }
    }

    func cancelIndividualTask(for id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        activeTaskTokens.removeValue(forKey: id)
        if let children = activeChildTasks.removeValue(forKey: id) {
            for ct in children.values {
                ct.cancel()
            }
        }
        clearWalkState(for: id)
        if let i = agents.firstIndex(where: { $0.id == id }) {
            agents[i].status = .idle
            agents[i].statusBubble = "Durduruldu"
            agents[i].currentPosition = agents[i].deskPosition
            agents[i].currentZone = .desk
        }
    }

    func cancelTask(for id: UUID) {
        let hadIndividual = hasActiveTask(for: id)
        cancelIndividualTask(for: id)
        if isRunningPipeline, !hadIndividual {
            cancelPipeline()
        }
    }

    func rollbackEdit(id: UUID) -> (Bool, String) {
        guard let idx = fileEdits.firstIndex(where: { $0.id == id }) else {
            return (false, "Kayıt bulunamadı.")
        }
        guard !fileEdits[idx].rolledBack else {
            return (false, "Bu değişiklik daha önce geri alındı.")
        }
        let res = PowerShellTools.rollbackFileEdit(fileEdits[idx], workspacePath: workspacePath)
        if res.0 {
            fileEdits[idx].rolledBack = true
            workspaceRefreshNonce += 1
            saveConfig()
            log(.warning, source: "Geri Alma", res.1)
        }
        return res
    }

    func rollbackEditGroup(groupId: UUID) -> (Bool, String) {
        let targetIds = fileEdits.filter { $0.editGroupId == groupId && !$0.rolledBack }.map(\.id)
        guard !targetIds.isEmpty else {
            return (false, "Geri alınacak aktif grup değişikliği bulunamadı.")
        }
        var reverted = 0
        var errors: [String] = []
        for id in targetIds {
            let res = rollbackEdit(id: id)
            if res.0 {
                reverted += 1
            } else {
                errors.append(res.1)
            }
        }
        if errors.isEmpty {
            if shouldPersistMemory {
                memoryService.markCheckpointRolledBack(editGroupId: groupId.uuidString)
            }
            return (true, "Turdaki \(reverted) dosya değişikliği topluca geri alındı.")
        }
        return (reverted > 0, "\(reverted)/\(targetIds.count) dosya geri alındı; hatalar: \(errors.joined(separator: "; "))")
    }

    func knownSecretsForRedaction() -> [String] {
        var secrets: [String] = []
        for p in providers where p.apiKey.count >= 6 { secrets.append(p.apiKey) }
        for c in connectors where c.apiKey.count >= 6 { secrets.append(c.apiKey) }
        return secrets
    }

    @discardableResult
    func registerArtifacts(from markdown: String, agentName: String, messageId: UUID? = nil) -> [GeneratedArtifact] {
        let extracted = ArtifactStudioService.extractArtifacts(from: markdown, agentName: agentName, messageId: messageId)
        guard !extracted.isEmpty else { return [] }
        var added: [GeneratedArtifact] = []
        for art in extracted {
            if let existing = artifacts.first(where: { $0.kind == art.kind && $0.sourceCode == art.sourceCode }) {
                added.append(existing)
                continue
            }
            artifacts.insert(art, at: 0)
            added.append(art)
        }
        if artifacts.count > 40 {
            artifacts.removeLast(artifacts.count - 40)
        }
        if let first = added.first {
            selectedArtifactId = first.id
        }
        return added
    }

    func captureBrowserSnapshotAsArtifact() async {
        let snapRes = await browser.agentSnapshot(filter: "", agentName: "Kullanıcı")
        let shotRes = await browser.agentScreenshot(label: "artifact", workspacePath: workspacePath, agentName: "Kullanıcı")
        let pageTitle = browser.pageTitle.isEmpty ? "Browser Anlık Görüntü" : browser.pageTitle
        let urlStr = browser.currentURLString
        var imgHTML = ""
        if shotRes.succeeded, !browser.lastScreenshotPath.isEmpty,
           let imgData = try? Data(contentsOf: URL(fileURLWithPath: browser.lastScreenshotPath)) {
            let b64 = imgData.base64EncodedString()
            imgHTML = "<img src=\"data:image/png;base64,\(b64)\" alt=\"Snapshot\" style=\"max-width:100%;border-radius:10px;border:1px solid rgba(148,163,184,0.25);margin-bottom:14px;\" />"
        }
        let escapedURL = urlStr.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        let escapedSnap = snapRes.output.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        let html = """
        <div style="font-family:-apple-system,sans-serif;">
          <h2 style="margin:0 0 6px 0;">\(pageTitle.replacingOccurrences(of: "<", with: "&lt;"))</h2>
          <p style="opacity:0.7;font-size:12px;margin:0 0 12px 0;">\(escapedURL)</p>
          \(imgHTML)
          <pre style="white-space:pre-wrap;font-size:11.5px;background:rgba(15,23,42,0.55);padding:12px;border-radius:10px;">\(escapedSnap)</pre>
        </div>
        """
        let art = GeneratedArtifact(
            title: "🌐 \(String(pageTitle.prefix(44)))",
            kind: .html,
            sourceCode: html,
            agentName: "Canlı Browser",
            metadataSummary: "Browser Snapshot · HTML + PNG"
        )
        artifacts.insert(art, at: 0)
        selectedArtifactId = art.id
        requestedSectionRawValue = "Artifact Studio"
        log(.success, source: "Artifact Studio", "Browser görüntüsü Artifact Studio'ya aktarıldı.")
    }

    // MARK: - OpenClaw Context Assembly

    func assembleEffectiveSystemPrompt(
        for agent: OfficeAgent,
        providerOverride: APIProviderConfig? = nil,
        userPrompt: String,
        includePersonalMemory: Bool = true,
        hybridMemoryOverride: String? = nil
    ) -> String {
        let effectiveProvider = providerOverride ?? provider(for: agent.providerId)
        let cleanWS = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLightweightTurn = CognitiveOrchestrator.isLightweightConversationalPrompt(userPrompt)
        let isTeamControl = CognitiveOrchestrator.isTeamOrOfficeControlPrompt(userPrompt)
        let skipHeavyCodeContext = isLightweightTurn || isTeamControl

        // BLOK 1 (Statik — Byte-birebir sabit ön ek, prompt önbelleği için saatler boyu değişmez)
        var staticBlocks: [String] = [agent.systemPrompt]
        if cavemanMode != .off && !isTeamControl {
            staticBlocks.append(cavemanMode.systemDirective)
        }
        if enableLocalTools {
            let usesNativeAgy = effectiveProvider?.kind == .antigravityCLI
            let usesNativeJSON = (effectiveProvider?.capabilities.supportsNativeTools == true) && !usesNativeAgy
            staticBlocks.append(PowerShellTools.buildToolPromptAddendum(
                allowWrites: allowFileWrites,
                agentNames: [],
                usesNativeAntigravityTools: usesNativeAgy,
                connectorSummary: "",
                usesNativeJSONTools: usesNativeJSON,
                teamControlOnly: isTeamControl
            ))
        }
        var staticPowerRules: [String] = []
        if cavemanMode != .off && !isTeamControl { staticPowerRules.append("Caveman: \(cavemanMode.rawValue)") }
        if !skipHeavyCodeContext {
            if enableRTKProxy { staticPowerRules.append("RTK AI: Aktif (git/swift/npm/pytest/ls/rg/go otomatik filtrelenir)") }
            if injectGraphifyReport { staticPowerRules.append("Graphify AI: Kod grafı destekli arama öncelikli") }
        }
        if !staticPowerRules.isEmpty {
            staticBlocks.append("[PROJE POWER STACK AKTİF]\n- " + staticPowerRules.joined(separator: "\n- ") + "\n- Önce `graphify_query` / `GRAPH_REPORT.md` ile grafı sorgula, shell/test komutlarını RTK ile kısa tut.")
        }
        if !skipHeavyCodeContext, injectGraphifyReport, let g = graphSnapshot, !g.reportMarkdown.isEmpty {
            staticBlocks.append("[GRAPHIFY BİLGİ GRAFI ÖZETİ]\n" + String(g.reportMarkdown.prefix(3500)))
        }

        // BLOK 2 (Oturum Sabiti — proje kökü, iş planı, blackboard, AGENTS.md, MEMORY.md)
        var sessionBlocks: [String] = []
        if !cleanWS.isEmpty {
            var wsLines = [
                "- Dizin: \(cleanWS)",
                "- Yetkiler: Dosya Yazma \(allowFileWrites ? "AÇIK" : "KAPALI (salt-okunur)") · Otomatik Build Gate \(autoVerifyBuild ? "AÇIK" : "KAPALI")"
            ]
            if !skipHeavyCodeContext, let buildCmd = PowerShellTools.detectBuildCommand(workspacePath: cleanWS, customOverride: customBuildCommand) {
                let testCmd = PowerShellTools.detectTestCommand(workspacePath: cleanWS, customOverride: "")
                wsLines.append("- Algılanan Derleme/Test: `\(buildCmd)`" + (testCmd.map { " · test: `\($0)`" } ?? ""))
            }
            if !skipHeavyCodeContext, let git = gitBranchSummary {
                wsLines.append("- Git Dalı: \(git.branch)")
            }
            sessionBlocks.append("[AKTİF PROJE ÇALIŞMA ALANI]\n" + wsLines.joined(separator: "\n"))
        }
        if !planTasks.isEmpty {
            sessionBlocks.append(planStatusBoardSummary())
        }
        let blackboardSummary = blackboard.snapshotSummary()
        if !blackboardSummary.isEmpty && !isLightweightTurn {
            sessionBlocks.append("[ORTAK BLACKBOARD BELLEĞİ]\n" + blackboardSummary)
        }
        if !skipHeavyCodeContext, injectAgentsMD && !discoveredAgentsMD.isEmpty {
            let merged = discoveredAgentsMD.map { "### \($0.relativePath)\n\($0.content)" }.joined(separator: "\n\n")
            sessionBlocks.append("[PROJE AGENTS.MD KURALLARI]\n" + String(merged.prefix(3200)))
        }
        if !skipHeavyCodeContext, injectOpenClawMemory && includePersonalMemory {
            let combined = OpenClawWorkspaceService.assembleMemoryContext(openClawHome: openClawHomePath)
            if !combined.isEmpty {
                sessionBlocks.append("[OPENCLAW WORKSPACE BELLEĞİ & ÖĞRENİLEN DERSLER]\n" + combined)
            }
        }

        // BLOK 3 (Dinamik Uçucu — görev başına değişen bağlam, RAG, skill ve canlı dosya ağacı)
        var dynamicBlocks: [String] = []
        if !cleanWS.isEmpty && !isLightweightTurn {
            var runtimeNotes: [String] = []
            if !isTeamControl {
                if let git = gitBranchSummary, git.dirtyCount > 0 {
                    runtimeNotes.append("- Değişiklik Durumu: \(git.dirtyCount) kirli dosya")
                }
                if let items = try? FileManager.default.contentsOfDirectory(atPath: cleanWS) {
                    let visible = items.filter { !$0.hasPrefix(".") }.sorted().prefix(28).map { name -> String in
                        var subDir: ObjCBool = false
                        let full = URL(fileURLWithPath: cleanWS).appendingPathComponent(name).path
                        _ = FileManager.default.fileExists(atPath: full, isDirectory: &subDir)
                        return subDir.boolValue ? "\(name)/" : name
                    }
                    if !visible.isEmpty {
                        runtimeNotes.append("- Kök İçerik: \(visible.joined(separator: ", "))")
                    }
                }
            }
            let peers = agents.filter { $0.id != agent.id }.map { peer -> String in
                let spec = RoleSpecialty.classify(name: peer.name, title: peer.title, prompt: peer.systemPrompt, hint: peer.modelId)
                return "\(peer.name) [\(peer.title) · \(spec.rawValue)]"
            }
            if !peers.isEmpty {
                runtimeNotes.append("- Mevcut Ekip (\(peers.count) uzman): \(peers.joined(separator: "; "))")
            } else {
                runtimeNotes.append("- Mevcut Ekip: Ofiste şu an yalnızca sen (\(agent.name)) varsın. Ekip/ajan/swarm/paralel çalışma istendiğinde veya birden fazla uzmanlık gerektiğinde vakit kaybetmeden `hire_agent` ile uzman işe al, ardından `assign_task`/`delegate` veya `run_swarm` çalıştır.")
            }
            let lowerPrompt = userPrompt.lowercased()
            if lowerPrompt.contains("geliştir") || lowerPrompt.contains("iyileştir") || lowerPrompt.contains("özellik") || lowerPrompt.contains("improve") || lowerPrompt.contains("enhance") {
                runtimeNotes.append("- [KORUMA KURALI] Kullanıcı mevcut uygulamayı geliştirmeni istedi: ASLA mevcut dosyaları, `Sources/` klasörünü veya `Package.swift` dosyasını silme, `rm -rf` veya `git reset --hard` çalıştırma ya da büyük kaynak dosyaları baştan boşaltma; önce mevcut dosyayı oku ve hedefli `patch_file` / artımlı ekleme uygula.")
            }
            if !isTeamControl {
                let connSummary = connectors
                    .filter { $0.isEnabled }
                    .map { "\($0.slug)(\($0.transport.rawValue), \($0.hasCredentialOrNoAuth ? "hazır" : "token bekliyor"))" }
                    .joined(separator: ", ")
                if !connSummary.isEmpty {
                    runtimeNotes.append("- Kayıtlı Connectorlar: \(connSummary)")
                }
            }
            if !runtimeNotes.isEmpty {
                dynamicBlocks.append("[CANLI ÇALIŞMA BAĞLAMI]\n" + runtimeNotes.joined(separator: "\n"))
            }
        }

        if !skipHeavyCodeContext {
            let specialty = RoleSpecialty.classify(name: agent.name, title: agent.title, prompt: agent.systemPrompt, hint: agent.modelId)
            dynamicBlocks.append(CognitiveOrchestrator.cognitiveScaffold(
                agentName: agent.name,
                title: agent.title,
                specialty: specialty,
                modelId: agent.modelId,
                userPrompt: userPrompt
            ))

            let trimmedPromptForMemory = userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPromptForMemory.isEmpty {
                let preventiveBlock = memoryService.formatPreventiveLessonsBlock(
                    query: trimmedPromptForMemory,
                    projectId: currentProjectId,
                    maxChars: 1100
                )
                if !preventiveBlock.isEmpty {
                    dynamicBlocks.append("[TEKRARLANMAYACAK DERSLER & ZORLANMA ÖNLEME (SQLite Gelişim)]\n" + preventiveBlock)
                }
                let hybridCtx = hybridMemoryOverride ?? memoryService.assembleHybridPromptContext(
                    query: trimmedPromptForMemory,
                    agentId: includePersonalMemory ? agent.id : UUID(uuidString: "00000000-0000-0000-0000-000000000000") ?? agent.id,
                    workspacePath: cleanWS.isEmpty ? nil : cleanWS,
                    projectId: currentProjectId,
                    maxChars: 1500
                )
                if !hybridCtx.isEmpty {
                    dynamicBlocks.append("[SQLİTE HİBRİT HAFIZA & DOĞRULANMIŞ HATA REÇETELERİ]\n" + hybridCtx)
                }
            }
        }

        let activeSkills = skills.filter { $0.isEnabled }
        if !activeSkills.isEmpty && !isLightweightTurn {
            let lowerPrompt = userPrompt.lowercased()
            let tokenDelimiters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/_-")).inverted
            let promptTokens = Set(
                lowerPrompt
                    .components(separatedBy: tokenDelimiters)
                    .filter { !$0.isEmpty }
            )
            var indexCandidates: [(priority: Int, line: String)] = []
            var loadedBodies: [String] = []
            var remainingBudget = 6000
            let coreSkillIds: Set<String> = ["rtk-proxy", "graphify", "caveman", "swift-audit", "ecosystem-scout", "swarms", "self-evolution"]

            for sk in activeSkills {
                let explicitSlash = lowerPrompt.contains("/\(sk.id.lowercased())")
                let triggerMatched = sk.triggers.contains { trig in
                    let clean = trig.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !clean.isEmpty else { return false }
                    if clean.contains(" ") || clean.hasPrefix("/") {
                        return lowerPrompt.contains(clean)
                    }
                    return promptTokens.contains(clean)
                }
                let shortDesc = sk.description.count > 85 ? String(sk.description.prefix(82)) + "…" : sk.description
                let prio = (explicitSlash || triggerMatched) ? 0 : (coreSkillIds.contains(sk.id) ? 1 : 2)
                indexCandidates.append((prio, "- \(sk.name) (/\(sk.id)): \(shortDesc)"))
                if (explicitSlash || triggerMatched), remainingBudget > 220 {
                    let perSkillCap = min(2400, remainingBudget)
                    let clipped = sk.body.count > perSkillCap
                        ? String(sk.body.prefix(perSkillCap)) + "\n… [bağlam bütçesi için kısaltıldı]"
                        : sk.body
                    loadedBodies.append("### Skill: \(sk.name)\n\(clipped)")
                    remainingBudget -= clipped.count
                }
            }
            if !isTeamControl || !loadedBodies.isEmpty {
                let cappedIndex = indexCandidates
                    .sorted { $0.priority < $1.priority }
                    .prefix(12)
                    .map(\.line)
                dynamicBlocks.append("[AKTİF YETENEKLER (PROGRESSIVE DISCLOSURE)]\n" + cappedIndex.joined(separator: "\n"))
                if !loadedBodies.isEmpty {
                    dynamicBlocks.append("[YÜKLENEN SKILL TALİMATLARI]\n" + loadedBodies.joined(separator: "\n\n"))
                }
            }
        }

        let blok1 = staticBlocks.joined(separator: "\n\n")
        let blok2 = sessionBlocks.joined(separator: "\n\n")
        let blok3 = dynamicBlocks.joined(separator: "\n\n")
        var result = blok1
        if !blok2.isEmpty {
            result += "\n<!-- CACHE_BOUNDARY -->\n" + blok2
        }
        if !blok3.isEmpty {
            result += "\n<!-- CACHE_BOUNDARY_DYNAMIC -->\n" + blok3
        }
        return result
    }

    // MARK: - Autonomous Plan Board, Cooldown & Shared Delegation Helpers

    func clearPlan() {
        activePlanGoal = ""
        planTasks = []
        saveConfig()
    }

    func applyCreatePlan(goal: String, rawTasks: String, by callerName: String) -> String {
        let cleanGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let separators = CharacterSet(charactersIn: ";\n")
        let items = rawTasks
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        activePlanGoal = cleanGoal.isEmpty ? "Otonom Görev Planı" : cleanGoal
        let knownNames = Set(agents.map { $0.name.lowercased() } + roleTemplates.map { $0.name.lowercased() })
        planTasks = items.enumerated().map { idx, item in
            var title = item
            var assignee = callerName
            if let atRange = item.range(of: "[@"), let closeRange = item.range(of: "]", range: atRange.upperBound..<item.endIndex) {
                let candidate = String(item[atRange.upperBound..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    assignee = candidate
                }
                title.removeSubrange(atRange.lowerBound..<closeRange.upperBound)
                title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let matchRange = item.range(of: #"(?:^|\s)@([\p{L}\p{N}_-]+)(?=$|\s|[,.;:])"#, options: .regularExpression) {
                let matched = String(item[matchRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                let candidate = matched.hasPrefix("@") ? String(matched.dropFirst()) : matched
                if knownNames.contains(candidate.lowercased()) || !item[matchRange.upperBound...].hasPrefix(".") {
                    assignee = candidate
                    title.removeSubrange(matchRange)
                    title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if title.isEmpty { title = "Görev \(idx + 1)" }
            return OfficePlanTask(title: title, assigneeName: assignee.isEmpty ? callerName : assignee, status: .pending)
        }
        if planTasks.isEmpty {
            planTasks = [OfficePlanTask(title: activePlanGoal, assigneeName: callerName, status: .inProgress)]
        }
        log(.info, source: callerName, "📋 Plan oluşturuldu (\(planTasks.count) görev): \(activePlanGoal.prefix(80))")
        saveConfig()
        return planStatusBoardSummary()
    }

    func findPlanTaskIndex(matching identifier: String) -> Int? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let numericToken = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        if let oneBased = Int(numericToken), oneBased >= 1, oneBased <= planTasks.count {
            return oneBased - 1
        }
        let lower = trimmed.lowercased()
        if let exact = planTasks.firstIndex(where: { $0.title.lowercased() == lower }) {
            return exact
        }
        if let prefixMatch = planTasks.firstIndex(where: { $0.title.lowercased().hasPrefix(lower) }) {
            return prefixMatch
        }
        return planTasks.firstIndex(where: { $0.title.lowercased().contains(lower) || lower.contains($0.title.lowercased()) })
    }

    func applyUpdateTask(identifier: String, rawStatus: String, note: String = "", assignee: String? = nil) -> String {
        guard let idx = findPlanTaskIndex(matching: identifier) else {
            return "Görev bulunamadı: '\(identifier)'. Mevcut görevler:\n\(planStatusBoardSummary())"
        }
        let s = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch s {
        case "in_progress", "inprogress", "sürüyor", "active", "working":
            planTasks[idx].status = .inProgress
        case "done", "completed", "tamamlandı", "ok", "finished":
            planTasks[idx].status = .done
        case "blocked", "engelli", "failed", "error":
            planTasks[idx].status = .blocked
        default:
            planTasks[idx].status = .pending
        }
        if let a = assignee?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
            planTasks[idx].assigneeName = a
        }
        let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanNote.isEmpty {
            planTasks[idx].note = cleanNote
        }
        planTasks[idx].updatedAt = Date()
        saveConfig()
        return "Görev #\(idx + 1) güncellendi → \(planTasks[idx].status.rawValue)\n\(planStatusBoardSummary())"
    }

    func planStatusBoardSummary() -> String {
        guard !planTasks.isEmpty else { return "" }
        let doneCount = planTasks.filter { $0.status == .done }.count
        var lines = ["[AKTİF GÖREV PLANI: \(activePlanGoal) (\(doneCount)/\(planTasks.count) tamam)]"]
        for (i, t) in planTasks.enumerated() {
            let icon: String
            switch t.status {
            case .done: icon = "✅"
            case .inProgress: icon = "🔄"
            case .blocked: icon = "⚠️"
            case .pending: icon = "⏳"
            }
            let notePart = t.note.isEmpty ? "" : " — \(t.note)"
            lines.append("\(i + 1). \(icon) [\(t.status.rawValue)] \(t.title) (@\(t.assigneeName))\(notePart)")
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static func autoContinuationDirective(
        userPrompt: String,
        currentProse: String,
        planTasks: [OfficePlanTask],
        hiredInTurn: Int,
        delegatedInTurn: Int,
        swarmInTurn: Int = 0,
        executedToolNames: [String] = [],
        autoContinueCount: Int,
        maxAutoContinues: Int,
        handoffDepth: Int
    ) -> String? {
        guard handoffDepth == 0, autoContinueCount < maxAutoContinues else { return nil }

        let trimmed = currentProse.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let lowerPrompt = userPrompt.lowercased()

        if trimmed.hasSuffix("?") && (lower.contains("lütfen") || lower.contains("onay") || lower.contains("tercih")) {
            return nil
        }

        let remainingTasks = planTasks.enumerated().filter { $0.element.status == .pending || $0.element.status == .inProgress }
        if !remainingTasks.isEmpty {
            let pendingList = remainingTasks.map { "#\($0.offset + 1) \($0.element.title) (@\($0.element.assigneeName))" }.joined(separator: ", ")
            return """
            [OTONOM SÜREKLİLİK KONTROLÜ (\(autoContinueCount + 1)/\(maxAutoContinues))]:
            Aktif planda hâlâ tamamlanmamış görevler var: \(pendingList).
            Durmadan devam et! Sıradaki görevi ilgili araçla (`assign_task`, `delegate`, `shell`, `patch_file`, `write_file`) hemen yürüt ve biten görevleri `<tool name="update_task">no|||done|||özet</tool>` ile kapat.
            """
        }

        let promptAsksHiring = lowerPrompt.contains("işe al")
            || lowerPrompt.contains("ekip kur")
            || lowerPrompt.contains("takım kur")
            || lowerPrompt.contains("ajanlar")
            || lowerPrompt.contains("uzman al")
            || lowerPrompt.contains("hire")
        if promptAsksHiring && hiredInTurn == 0 {
            return """
            [OTONOM EKİP KURMA TELAFİSİ (\(autoContinueCount + 1)/\(maxAutoContinues))]:
            Kullanıcı yeni ajan/ekip işe almanı istedi ancak henüz hiçbir `hire_agent` aracı çalıştırmadın (açıklama metni yazıp durdun).
            Tekrar cümle kurmadan DOĞRUDAN gereken uzmanlar için `hire_agent` çağrılarını hemen gönder (örn. `<tool name="hire_agent">Kodcu|||Kıdemli Geliştirici|||⚡️|||auto|||Swift/Kod uzmanı.|||0.25</tool>` veya native `hire_agent` JSON aracı).
            """
        }

        let promptAsksSwarm = lowerPrompt.contains("swarm")
            || lowerPrompt.contains("ortak çalış")
            || lowerPrompt.contains("beraber çalış")
            || lowerPrompt.contains("çoklu ajan")
        if promptAsksSwarm && swarmInTurn == 0 && !executedToolNames.contains("run_swarm") {
            return """
            [OTONOM SWARM YÜRÜTME TELAFİSİ (\(autoContinueCount + 1)/\(maxAutoContinues))]:
            Kullanıcı çoklu ajan / Swarm çalışması istedi ancak henüz `run_swarm` çağrılmadı.
            Gerekli uzmanları işe aldıysan HEMEN `run_swarm` (`swarm_type`: `Auto` veya `HierarchicalSwarm`, `task`: hedef) aracını çağır!
            """
        }

        let promptExpectsExecutionAfterHire = lowerPrompt.contains("geliştir")
            || lowerPrompt.contains("çöz")
            || lowerPrompt.contains("düzelt")
            || lowerPrompt.contains("plan")
            || lowerPrompt.contains("task")
            || lowerPrompt.contains("görev ver")
            || lowerPrompt.contains("devret")
            || lowerPrompt.contains("build")
            || lowerPrompt.contains("test")
            || lowerPrompt.contains("ortak")
        if hiredInTurn > 0 && delegatedInTurn == 0 && swarmInTurn == 0 && promptExpectsExecutionAfterHire && !lowerPrompt.contains("hire_agent") {
            return """
            [OTONOM SÜREKLİLİK KONTROLÜ (\(autoContinueCount + 1)/\(maxAutoContinues))]:
            Bu turda yeni ekip arkadaşı işe aldın ancak henüz hiçbirine görev atamadın!
            Durmadan devam et: işe aldığın ajana `assign_task`, `delegate` veya ekipçe `run_swarm` ile somut iş başlat.
            """
        }

        let looksLikeIncompleteAction = !lower.contains("### ✅")
            && !trimmed.isEmpty
            && (trimmed.hasSuffix(":")
                || lower.contains("ekip kuruluyor")
                || lower.contains("işe alınıyor")
                || lower.contains("başlatılıyor")
                || lower.contains("görevlendiriliyor")
                || lower.contains("sonraki adım")
                || lower.contains("devam ed")
                || lower.contains("yapacağım")
                || lower.contains("inceleyeceğim")
                || lower.contains("çalıştıracağım")
                || lower.contains("kontrol edeceğim")
                || lower.contains("düzelteceğim"))
        if looksLikeIncompleteAction {
            return """
            [OTONOM SÜREKLİLİK KONTROLÜ (\(autoContinueCount + 1)/\(maxAutoContinues))]:
            Yanıtında aksiyon başlatacağını belirttin fakat ilgili araç çağrısını henüz göndermedin.
            Yarıda durma! Sıradaki aksiyonu hemen `hire_agent` / `run_swarm` / `assign_task` / `delegate` / `shell` aracıyla gerçekten yürüt; tüm iş bittiğinde `### ✅ Sonuç & Doğrulama` ile nihai raporu ver.
            """
        }
        return nil
    }

    func isProviderInCooldown(_ id: UUID) -> Bool {
        guard let until = providerCooldowns[id] else { return false }
        if Date() >= until {
            providerCooldowns.removeValue(forKey: id)
            return false
        }
        return true
    }

    func markProviderCooldown(_ id: UUID, seconds: TimeInterval = 60) {
        providerCooldowns[id] = Date().addingTimeInterval(seconds)
    }

    func isModelInCooldown(providerId: UUID, modelId: String, now: Date = Date()) -> Bool {
        let key = ModelRouteKey(providerId: providerId, modelId: modelId)
        guard let metrics = modelMetrics[key] else { return false }
        if metrics.isInCooldown(now: now) { return true }
        if metrics.cooldownUntil != nil {
            modelMetrics[key]?.cooldownUntil = nil
        }
        return false
    }

    func markModelCooldown(providerId: UUID, modelId: String, seconds: TimeInterval, isRateLimit: Bool = false) {
        let key = ModelRouteKey(providerId: providerId, modelId: modelId)
        var m = modelMetrics[key, default: ModelRuntimeMetrics()]
        m.consecutiveErrors += 1
        if isRateLimit { m.rateLimitCount += 1 }
        m.cooldownUntil = Date().addingTimeInterval(seconds)
        modelMetrics[key] = m
    }

    func beginModelInFlight(providerId: UUID, modelId: String) {
        let now = Date()
        let key = ModelRouteKey(providerId: providerId, modelId: modelId)
        var m = modelMetrics[key, default: ModelRuntimeMetrics()]
        m.inFlightCount += 1
        m.lastUsedAt = now
        modelMetrics[key] = m

        var usage = providerQuotaUsage[providerId, default: ProviderQuotaUsage()]
        usage.prune(now: now)
        usage.recentRequestTimestamps.append(now)
        if usage.recentRequestTimestamps.count > 2000 {
            usage.recentRequestTimestamps.removeFirst(usage.recentRequestTimestamps.count - 2000)
        }
        providerQuotaUsage[providerId] = usage
    }

    func recordProviderRateLimitSnapshot(providerId: UUID, snapshot: ProviderRateLimitSnapshot?) {
        guard let snapshot else { return }
        let now = Date()
        var usage = providerQuotaUsage[providerId, default: ProviderQuotaUsage()]
        usage.prune(now: now)
        if let minLeft = snapshot.remainingRequestsMinute {
            usage.serverRemainingRequestsMinute = max(0, minLeft)
        }
        if let dayLeft = snapshot.remainingRequestsDay {
            usage.serverRemainingRequestsDay = max(0, dayLeft)
        }
        usage.serverUpdatedAt = now
        providerQuotaUsage[providerId] = usage
        if let dayLeft = snapshot.remainingRequestsDay,
           let idx = providers.firstIndex(where: { $0.id == providerId }) {
            let minPart = snapshot.remainingRequestsMinute.map { "\($0)/dk · " } ?? ""
            providers[idx].lastQuotaSummary = "Kalan: \(minPart)\(dayLeft)/gün"
        }
    }

    func endModelInFlight(providerId: UUID, modelId: String) {
        let key = ModelRouteKey(providerId: providerId, modelId: modelId)
        guard var m = modelMetrics[key] else { return }
        m.inFlightCount = max(0, m.inFlightCount - 1)
        modelMetrics[key] = m
    }

    func providerInFlightCount(_ providerId: UUID) -> Int {
        modelMetrics
            .filter { $0.key.providerId == providerId }
            .reduce(0) { $0 + $1.value.inFlightCount }
    }

    static func isRateLimitErrorMessage(_ rawError: String) -> Bool {
        let lower = rawError.lowercased()
        let markers = [
            "429", "rate limit", "ratelimiterror", "too many requests",
            "quota", "capacity", "overloaded", "busy", "unavailable",
            "eşzamanlı", "yoğun", "akışı durdu", "yanıt vermeyi durdurdu"
        ]
        return markers.contains { lower.contains($0) }
    }

    static func isFatalAuthOrNetworkMessage(_ rawError: String) -> Bool {
        let lower = rawError.lowercased()
        let markers = [
            "http 401", "http 403", "unauthorized", "authentication",
            "invalid token", "sign in again", "invalid url",
            "geçersiz api", "api anahtarı", "could not connect",
            "cannot connect", "cannot find host", "connection refused",
            // Only a missing CLI binary is provider-fatal; generic "bulunamadı" (e.g. "JSON choices alanı bulunamadı")
            // used to mark the whole provider offline for 5 minutes after one malformed response.
            "agy) bulunamadı", "agy cli bulunamadı"
        ]
        return markers.contains { lower.contains($0) }
    }

    func recordModelSuccess(providerId: UUID, modelId: String, latencyMs: Int, cacheHitRate: Double = 0.0, toolValid: Bool = true, roleSpecialty: RoleSpecialty = .general) {
        let key = ModelRouteKey(providerId: providerId, modelId: modelId)
        var m = modelMetrics[key, default: ModelRuntimeMetrics()]
        m.consecutiveErrors = 0
        m.cooldownUntil = nil
        m.successCount += 1
        let ms = Double(max(1, latencyMs))
        m.ewmaLatencyMs = ModelRouter.computeEWMA(previous: m.ewmaLatencyMs, sample: ms)
        m.lastUsedAt = Date()
        modelMetrics[key] = m
        providerCooldowns.removeValue(forKey: providerId)
        providerConsecutiveErrors[providerId] = 0
        if let provKind = provider(for: providerId)?.kind.rawValue {
            memoryService.recordCalibrationObservation(
                providerKind: provKind,
                modelId: modelId,
                roleSpecialty: roleSpecialty.rawValue,
                passed: true,
                toolValid: toolValid,
                cacheHitRate: cacheHitRate,
                latencyMs: ms
            )
        }
        if providerStatuses[providerId]?.isOnline == false {
            providerStatuses[providerId] = ProviderHealthStatus(
                providerId: providerId,
                isOnline: true,
                latencyMs: latencyMs,
                lastChecked: Date(),
                statusMessage: "Aktif"
            )
        }
    }

    func recordModelFailure(provider: APIProviderConfig, modelId: String, error: Error) {
        let rawDesc = error.localizedDescription
        let isRateLimit = Self.isRateLimitErrorMessage(rawDesc)
        let isAuthOrOffline = Self.isFatalAuthOrNetworkMessage(rawDesc)

        let key = ModelRouteKey(providerId: provider.id, modelId: modelId)
        let prevErrs = modelMetrics[key]?.consecutiveErrors ?? 0
        let modelCooldownSecs: TimeInterval
        if isRateLimit {
            let exp = min(3, prevErrs)
            modelCooldownSecs = min(240, 35.0 * pow(2.0, Double(exp)))
        } else {
            modelCooldownSecs = min(150, Double(max(1, prevErrs + 1)) * 30.0)
        }
        markModelCooldown(providerId: provider.id, modelId: modelId, seconds: modelCooldownSecs, isRateLimit: isRateLimit)
        if isRateLimit {
            let now = Date()
            var usage = providerQuotaUsage[provider.id, default: ProviderQuotaUsage()]
            usage.prune(now: now)
            usage.rateLimitHits += 1
            usage.lastRateLimitAt = now
            usage.serverRemainingRequestsMinute = 0
            usage.serverUpdatedAt = now
            providerQuotaUsage[provider.id] = usage
        }
        memoryService.recordCalibrationObservation(
            providerKind: provider.kind.rawValue,
            modelId: modelId,
            roleSpecialty: RoleSpecialty.general.rawValue,
            passed: false,
            toolValid: false,
            cacheHitRate: 0.0,
            latencyMs: 5000.0
        )

        let provStreak = (providerConsecutiveErrors[provider.id] ?? 0) + 1
        providerConsecutiveErrors[provider.id] = provStreak

        if isAuthOrOffline {
            markProviderCooldown(provider.id, seconds: 300)
            let isAuthCode = rawDesc.lowercased().contains("needsauth") || rawDesc.contains("401") || rawDesc.contains("403")
            providerStatuses[provider.id] = ProviderHealthStatus(
                providerId: provider.id,
                isOnline: false,
                latencyMs: 0,
                lastChecked: Date(),
                statusMessage: isAuthCode ? "Yetki Gerekli (needsAuth)" : String(rawDesc.prefix(64))
            )
        } else if provStreak >= 2 {
            // Back-to-back timeouts/stalls/5xx on the same gateway immediately yield to healthy providers
            markProviderCooldown(provider.id, seconds: 45)
        } else {
            let now = Date()
            let cooledModelsOnProv = modelMetrics.filter {
                $0.key.providerId == provider.id && $0.value.isInCooldown(now: now)
            }.count
            let provModelCount = max(1, provider.uniqueModels.count)
            if cooledModelsOnProv >= min(3, provModelCount) {
                markProviderCooldown(provider.id, seconds: 60)
            }
        }
    }

    // MARK: - Turn Delegation & Failover -> OfficeEngine+TurnLoop.swift

    @discardableResult
    func compactAgentHistory(
        for agentId: UUID,
        charBudget: Int = 24_000,
        keepRecentCount: Int = 10,
        force: Bool = true
    ) -> ContextCompactor.CompactionResult {
        guard let idx = agents.firstIndex(where: { $0.id == agentId }) else {
            return ContextCompactor.CompactionResult(messages: [], summaryText: "", compactedMessageCount: 0, originalCharCount: 0, finalCharCount: 0)
        }
        let originalMessages = agents[idx].messages
        let agentName = agents[idx].name
        let result = ContextCompactor.compactHistory(
            originalMessages,
            charBudget: charBudget,
            keepRecentCount: keepRecentCount,
            force: force
        )
        if result.didCompact && !result.messages.isEmpty {
            if shouldPersistMemory {
                let keptIds = Set(result.messages.map(\.id))
                let secrets = knownSecretsForRedaction()
                for msg in originalMessages where !keptIds.contains(msg.id) && !ContextCompactor.isSummaryMessage(msg) {
                    memoryService.indexMessage(
                        id: msg.id,
                        agentId: agentId,
                        agentName: agentName,
                        role: msg.role,
                        content: msg.content,
                        reasoning: msg.reasoning ?? "",
                        modelUsed: msg.modelUsed,
                        createdAt: msg.timestamp,
                        toolCalls: msg.toolCalls,
                        knownSecrets: secrets,
                        isCompacted: true,
                        projectId: currentProjectId
                    )
                }
            }
            agents[idx].messages = result.messages
            agents[idx].agyConversationId = nil
            compactionEventCount += 1
            saveConfig()
            log(.info, source: agents[idx].name, "🗜️ Oto-Compact: \(result.compactedMessageCount) mesaj özetlendi (\(result.originalCharCount) → \(result.finalCharCount) kr).")
        }
        return result
    }

    func archivedMessageRemainingCount(for agentId: UUID) -> Int {
        guard let agent = agents.first(where: { $0.id == agentId }) else { return 0 }
        let existingIds = Set(agent.messages.map(\.id))
        return memoryService.countArchivedMessages(forAgentId: agentId, excludingIds: existingIds)
    }

    @discardableResult
    func loadOlderArchivedMessages(for agentId: UUID, limit: Int = 25) -> Int {
        guard let idx = agents.firstIndex(where: { $0.id == agentId }) else { return 0 }
        let existingIds = Set(agents[idx].messages.map(\.id))
        let page = memoryService.loadArchivedMessagesPage(forAgentId: agentId, excludingIds: existingIds, limit: limit)
        guard !page.messages.isEmpty else { return 0 }
        let existingSet = Set(agents[idx].messages.map(\.id))
        let freshOlder = page.messages.filter { !existingSet.contains($0.id) }
        guard !freshOlder.isEmpty else { return 0 }
        agents[idx].messages.insert(contentsOf: freshOlder, at: 0)
        log(.info, source: agents[idx].name, "🗂️ Arşivden +\(freshOlder.count) eski mesaj yüklendi (kalan arşiv: \(page.remainingCount)).")
        return freshOlder.count
    }

    // MARK: - Direct Execution + Multi-Step Tools + ReAct Loop -> OfficeEngine+TurnLoop.swift

    // MARK: - Multi-Agent Orchestrator (Live Debate, Autonomous Project Sprint + Build Self-Heal, Sequential, Parallel)

    // MARK: - Swarms Persistent Runtime Lifecycle

    func ensureSwarmsRuntimeReady() async {
        guard !isCheckingSwarms else { return }
        isCheckingSwarms = true
        defer { isCheckingSwarms = false }

        let result = await SwarmsRuntimeService.ensureDaemonRunning(workspacePath: workspacePath)
        swarmsHealth = result.health
        if result.online, let runs = await SwarmsRuntimeService.fetchRecentRuns() {
            swarmsRecentRuns = runs.recent
        }
        syncSwarmsConnectorState(online: result.online, health: result.health, message: result.message)
        if result.online {
            log(.success, source: "Swarms", result.message)
        } else {
            log(.warning, source: "Swarms", result.message)
        }
    }

    func refreshSwarmsStatus() async {
        isCheckingSwarms = true
        defer { isCheckingSwarms = false }
        let health = await SwarmsRuntimeService.checkHealth()
        swarmsHealth = health
        if let runs = await SwarmsRuntimeService.fetchRecentRuns() {
            swarmsRecentRuns = runs.recent
        }
        let online = health?.isHealthy == true
        let msg = online
            ? "Swarms v\(health?.swarmsVersion ?? "?") aktif · \(health?.totalRuns ?? 0) çalışma"
            : "Swarms daemon çevrimdışı (127.0.0.1:8765)"
        syncSwarmsConnectorState(online: online, health: health, message: msg)
    }

    func restartSwarmsDaemon() async -> (Bool, String) {
        isCheckingSwarms = true
        defer { isCheckingSwarms = false }
        let res = await SwarmsRuntimeService.restartDaemon(workspacePath: workspacePath)
        swarmsHealth = res.health
        if res.online, let runs = await SwarmsRuntimeService.fetchRecentRuns() {
            swarmsRecentRuns = runs.recent
        }
        syncSwarmsConnectorState(online: res.online, health: res.health, message: res.message)
        log(res.online ? .success : .warning, source: "Swarms", res.message)
        return (res.online, res.message)
    }

    func syncSwarmsConnectorState(online: Bool, health: SwarmsDaemonHealth?, message: String) {
        guard let idx = connectors.firstIndex(where: { $0.slug.lowercased() == "swarms-mcp" }) else { return }
        connectors[idx].isVerifiedReady = online
        connectors[idx].lastCheckedAt = Date()
        if let h = health, online {
            connectors[idx].lastStatusMessage = "Aktif v\(h.swarmsVersion) · \(h.totalRuns) çalışma · uptime \(Int(h.uptimeSeconds))s"
        } else {
            connectors[idx].lastStatusMessage = String(message.prefix(160))
        }
    }

    func cancelPipeline() {
        for pt in activePipelineTasks.values {
            pt.cancel()
        }
        activePipelineTasks.removeAll()
        isRunningPipeline = false
        pipelineToken = nil
        pipelineTask?.cancel()
        pipelineTask = nil
        if activeSprintSession?.status == .running {
            activeSprintSession?.status = .paused
            activeSprintSession?.lastUpdate = Date()
            saveConfig()
        }
        for a in agents {
            cancelIndividualTask(for: a.id)
        }
        Task {
            await SwarmsRuntimeService.cancelAllActiveRuns()
        }
        pipelineStatusText = "Oturum durduruldu."
        recallAllAgentsToDesks()
        log(.warning, source: "Ofis Görevi", "Çoklu ajan oturumu kullanıcı tarafından durduruldu.")
    }

    // MARK: - Multi-Agent Orchestrator -> OfficeEngine+Pipelines.swift

    // MARK: - Self-Improvement Engine (Distill Lessons into MEMORY.md + Generate New OpenClaw SKILL.md)

    enum AgentModelMutationTrigger: Sendable {
        case userAction
        case initialConfigRepair
        case rebalance
        case autoHealthSwitch
        case turnFailover
    }

    /// Centralized state-machine gate eliminating automatic model thrashing on locked agents.
    nonisolated static func canMutateAgentModel(
        agent: OfficeAgent,
        trigger: AgentModelMutationTrigger,
        consecutiveFailures: Int = 0,
        scoreGain: Double = 0,
        now: Date = Date()
    ) -> Bool {
        switch trigger {
        case .userAction, .initialConfigRepair:
            return true
        case .rebalance:
            switch agent.modelSelectionMode {
            case .locked, .lockedWithFallback:
                return false
            case .auto:
                let cooldownPassed = agent.lastAutoSwitchAt.map { now.timeIntervalSince($0) >= 300 } ?? true
                return consecutiveFailures >= 2 || (scoreGain >= 30.0 && cooldownPassed)
            }
        case .autoHealthSwitch, .turnFailover:
            guard agent.modelSelectionMode == .auto else { return false }
            let cooldownPassed = agent.lastAutoSwitchAt.map { now.timeIntervalSince($0) >= 300 } ?? true
            return consecutiveFailures >= 2 && cooldownPassed
        }
    }

    func failoverCandidates(
        primaryProvider prov: APIProviderConfig,
        primaryModel model: String,
        agentFallbackModelIds: [String],
        preferIdleOverBusy: Bool = false,
        modelSelectionMode: ModelSelectionMode = .lockedWithFallback
    ) -> [(provider: APIProviderConfig, model: String, isFallback: Bool)] {
        if modelSelectionMode == .locked {
            if prov.isEnabled && prov.isConfigured {
                return [(provider: prov, model: model, isFallback: false)]
            }
            return [(provider: prov, model: model, isFallback: false)]
        }
        var candidates: [(provider: APIProviderConfig, model: String, isFallback: Bool)] = []
        if prov.isEnabled && prov.isConfigured {
            if SwarmsRuntimeService.providerSupportsModel(prov, modelId: model) {
                candidates.append((provider: prov, model: model, isFallback: false))
            } else if let owningProv = providers.first(where: { $0.id != prov.id && $0.isEnabled && $0.isConfigured && SwarmsRuntimeService.providerSupportsModel($0, modelId: model) }) {
                candidates.append((provider: owningProv, model: model, isFallback: true))
            } else {
                candidates.append((provider: prov, model: model, isFallback: false))
            }
            for fb in agentFallbackModelIds where fb != model && SwarmsRuntimeService.providerSupportsModel(prov, modelId: fb) {
                if candidates.count < 4 {
                    candidates.append((provider: prov, model: fb, isFallback: true))
                }
            }
            for extra in prov.uniqueModels where SwarmsRuntimeService.providerSupportsModel(prov, modelId: extra)
                && !candidates.contains(where: { $0.provider.id == prov.id && $0.model == extra }) {
                if candidates.count < 4 {
                    candidates.append((provider: prov, model: extra, isFallback: true))
                }
            }
        }

        // Cross-provider matching for explicitly listed fallback models
        for fb in agentFallbackModelIds where fb != model {
            if let matchingProv = providers.first(where: { $0.id != prov.id && $0.isEnabled && $0.isConfigured && SwarmsRuntimeService.providerSupportsModel($0, modelId: fb) }),
               !candidates.contains(where: { $0.provider.id == matchingProv.id && $0.model == fb }) {
                candidates.append((provider: matchingProv, model: fb, isFallback: true))
            }
        }

        func appendFallbackProvider(_ altProv: APIProviderConfig) {
            guard altProv.isEnabled, altProv.isConfigured else { return }
            let primaryM = altProv.defaultModel.isEmpty ? (altProv.models.first ?? "") : altProv.defaultModel
            if !primaryM.isEmpty
                && ModelRouter.isChatCapableModel(primaryM)
                && !candidates.contains(where: { $0.provider.id == altProv.id && $0.model == primaryM }) {
                candidates.append((provider: altProv, model: primaryM, isFallback: true))
            }
            for backupM in altProv.uniqueModels where backupM != primaryM
                && ModelRouter.isChatCapableModel(backupM)
                && !candidates.contains(where: { $0.provider.id == altProv.id && $0.model == backupM }) {
                candidates.append((provider: altProv, model: backupM, isFallback: true))
                break
            }
        }

        if let fProvId = prov.fallbackProviderId, let altProv = provider(for: fProvId) {
            appendFallbackProvider(altProv)
        }
        for otherProv in providers where otherProv.id != prov.id {
            appendFallbackProvider(otherProv)
        }

        if candidates.isEmpty, let anyConfigured = providers.first(where: { $0.isEnabled && $0.isConfigured }) ?? providers.first(where: { $0.isConfigured }) {
            let altM = anyConfigured.defaultModel.isEmpty ? (anyConfigured.models.first ?? "deepseek-v4.1-flash") : anyConfigured.defaultModel
            candidates.append((provider: anyConfigured, model: altM, isFallback: true))
        }

        // Prioritize non-cooled, online, and (when requested) idle models while keeping cooled backups as last resort.
        let now = Date()
        func isCandCooled(_ c: (provider: APIProviderConfig, model: String, isFallback: Bool)) -> Bool {
            isProviderInCooldown(c.provider.id) || isModelInCooldown(providerId: c.provider.id, modelId: c.model, now: now)
        }
        func isCandOnline(_ c: (provider: APIProviderConfig, model: String, isFallback: Bool)) -> Bool {
            return providerStatuses[c.provider.id]?.isOnline != false
        }
        func inFlight(_ c: (provider: APIProviderConfig, model: String, isFallback: Bool)) -> Int {
            modelMetrics[ModelRouteKey(providerId: c.provider.id, modelId: c.model)]?.inFlightCount ?? 0
        }
        func isProvSaturated(_ c: (provider: APIProviderConfig, model: String, isFallback: Bool)) -> Bool {
            let cap = c.provider.kind == .evren
                ? min(3, evrenMaxConcurrency)
                : c.provider.kind.quotaProfile.recommendedMaxConcurrency
            if providerInFlightCount(c.provider.id) >= cap {
                return true
            }
            if let usage = providerQuotaUsage[c.provider.id] {
                if let rpm = c.provider.kind.quotaProfile.requestsPerMinute,
                   usage.requestsLastMinute(now: now) >= rpm {
                    return true
                }
                if let rpd = c.provider.kind.quotaProfile.requestsPerDay,
                   usage.requestsToday(now: now) >= rpd {
                    return true
                }
            }
            return false
        }

        let healthy = candidates.filter { !isCandCooled($0) }
        let onlineHealthy = healthy.filter { isCandOnline($0) }
        let offlineHealthy = healthy.filter { !isCandOnline($0) }
        let cooled = candidates.filter { isCandCooled($0) }

        let orderedOnlineHealthy: [(provider: APIProviderConfig, model: String, isFallback: Bool)]
        if preferIdleOverBusy {
            let underCapIdle = onlineHealthy.filter { inFlight($0) == 0 && !isProvSaturated($0) }
            let busyOrSaturated = onlineHealthy
                .filter { inFlight($0) > 0 || isProvSaturated($0) }
                .sorted { lhs, rhs in
                    let lSat = isProvSaturated(lhs) ? 1 : 0
                    let rSat = isProvSaturated(rhs) ? 1 : 0
                    if lSat != rSat { return lSat < rSat }
                    let lIn = inFlight(lhs)
                    let rIn = inFlight(rhs)
                    if lIn != rIn { return lIn < rIn }
                    return providerInFlightCount(lhs.provider.id) < providerInFlightCount(rhs.provider.id)
                }
            orderedOnlineHealthy = underCapIdle + busyOrSaturated
        } else {
            orderedOnlineHealthy = onlineHealthy
        }
        return Array((orderedOnlineHealthy + offlineHealthy + cooled).prefix(12))
    }

    func recordSwarmsTelemetry(_ telemetry: SwarmsRunTelemetry?) {
        guard let telemetry else { return }
        func resolveProvider(kind: String, name: String) -> APIProviderConfig? {
            providers.first(where: { !$0.name.isEmpty && $0.name == name && $0.kind.rawValue == kind })
                ?? providers.first(where: { !$0.name.isEmpty && $0.name == name })
                ?? providers.first(where: { $0.kind.rawValue == kind })
        }
        var fatalProviderIds: Set<UUID> = []
        for used in telemetry.usedRoutes {
            guard let prov = resolveProvider(kind: used.providerKind, name: used.providerName) else { continue }
            recordModelSuccess(providerId: prov.id, modelId: used.modelName, latencyMs: 1200)
        }
        for fail in telemetry.failedCandidates {
            guard let prov = resolveProvider(kind: fail.providerKind, name: fail.providerName) else { continue }
            if fail.isProviderFatal || Self.isFatalAuthOrNetworkMessage(fail.error) {
                fatalProviderIds.insert(prov.id)
                markProviderCooldown(prov.id, seconds: 300)
            } else if !fatalProviderIds.contains(prov.id) {
                markModelCooldown(
                    providerId: prov.id,
                    modelId: fail.modelName,
                    seconds: 45,
                    isRateLimit: Self.isRateLimitErrorMessage(fail.error)
                )
            }
        }
    }

    @discardableResult
    func rebalanceAgentsToHealthyProviders(diversifyDuplicates: Bool = true) -> String {
        var updatedCount = 0
        var workingRoster = agents
        var claimedModels: Set<String> = []
        let totalHealthyChatModels = providers
            .filter { $0.isEnabled && $0.isConfigured && !isProviderInCooldown($0.id) && (providerStatuses[$0.id]?.isOnline != false) }
            .flatMap { $0.uniqueModels }
            .filter { ModelRouter.isChatCapableModel($0) }
            .reduce(into: Set<String>()) { $0.insert($1.lowercased()) }
            .count

        for idx in workingRoster.indices {
            let a = workingRoster[idx]
            let lowerModel = a.modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if a.status.isBusy {
                claimedModels.insert(lowerModel)
                continue
            }
            let currentProv = provider(for: a.providerId)
            let provHealthy = (currentProv?.isEnabled == true)
                && (currentProv?.isConfigured == true)
                && !isProviderInCooldown(a.providerId)
                && (providerStatuses[a.providerId]?.isOnline != false)
            let modelHealthy = !isModelInCooldown(providerId: a.providerId, modelId: a.modelId)
                && (currentProv.map { SwarmsRuntimeService.providerSupportsModel($0, modelId: a.modelId) } ?? false)
            let isDuplicateModel = diversifyDuplicates
                && claimedModels.contains(lowerModel)
                && claimedModels.count < totalHealthyChatModels
            let failureStreak = modelMetrics[ModelRouteKey(providerId: a.providerId, modelId: a.modelId)]?.consecutiveErrors ?? 0
            let decisionPreview = (!provHealthy || !modelHealthy || isDuplicateModel)
                ? ModelRouter.selectModelForHire(
                    name: a.name,
                    title: a.title,
                    systemPrompt: a.systemPrompt,
                    requestedModel: "auto",
                    providers: providers,
                    existingAgents: workingRoster.enumerated().filter { $0.offset != idx }.map(\.element),
                    providerStatuses: providerStatuses,
                    providerCooldowns: providerCooldowns,
                    modelMetrics: modelMetrics,
                    evalCalibrations: evalCalibrationsMap(),
                    providerQuotaUsage: providerQuotaUsage,
                    preferZDR: enableZDR
                )
                : nil

            guard let decision = decisionPreview,
                  Self.canMutateAgentModel(
                      agent: a,
                      trigger: .rebalance,
                      consecutiveFailures: max(failureStreak, (!provHealthy || !modelHealthy) ? 2 : 0),
                      scoreGain: isDuplicateModel ? 35.0 : 40.0
                  ) else {
                claimedModels.insert(lowerModel)
                continue
            }

            workingRoster[idx].providerId = decision.provider.id
            workingRoster[idx].modelId = decision.modelId
            workingRoster[idx].fallbackModelIds = decision.fallbackModelIds
            workingRoster[idx].agyConversationId = nil
            workingRoster[idx].lastAutoSwitchAt = Date()
            claimedModels.insert(decision.modelId.lowercased())
            updatedCount += 1
            log(.info, source: a.name, "⚖️ Akıllı Dengeleme → \(decision.provider.name) / \(decision.modelId)")
        }
        if updatedCount > 0 {
            agents = workingRoster
            saveConfig()
            return "\(updatedCount) ajan sağlıklı ve çeşitli modellere dengelendi ✓"
        }
        return "Tüm ajanlar zaten sağlıklı ve çeşitlendirilmiş modeller üzerinde çalışıyor."
    }

    private func runOneShotWithFailover(
        lead: OfficeAgent,
        prov: APIProviderConfig,
        systemPrompt: String,
        userPrompt: String,
        temperature: Double
    ) async throws -> LLMFinalResponse {
        let primaryModel = lead.modelId.isEmpty ? prov.defaultModel : lead.modelId
        let candidates = failoverCandidates(
            primaryProvider: prov,
            primaryModel: primaryModel,
            agentFallbackModelIds: lead.fallbackModelIds,
            preferIdleOverBusy: lead.modelSelectionMode == .auto,
            modelSelectionMode: lead.modelSelectionMode
        )
        var lastError: Error = LLMClientError.emptyResponse
        for (idx, c) in candidates.enumerated() {
            try Task.checkCancellation()
            beginModelInFlight(providerId: c.provider.id, modelId: c.model)
            do {
                let res = try await LLMClient.shared.streamChat(
                    provider: c.provider,
                    model: c.model,
                    systemPrompt: systemPrompt,
                    messages: [ChatMessage(role: "user", content: userPrompt)],
                    temperature: temperature,
                    stream: enableStreaming,
                    workspacePath: workspacePath,
                    allowLocalEdits: false,
                    onDelta: { _ in }
                )
                endModelInFlight(providerId: c.provider.id, modelId: c.model)
                recordModelSuccess(providerId: c.provider.id, modelId: c.model, latencyMs: res.latencyMs)
                if idx > 0 {
                    log(.warning, source: "Öz-Gelişim", "🔄 Devralma: \(c.provider.name) / \(res.resolvedModel)")
                }
                return res
            } catch {
                endModelInFlight(providerId: c.provider.id, modelId: c.model)
                if Task.isCancelled { throw error }
                recordModelFailure(provider: c.provider, modelId: c.model, error: error)
                lastError = error
                log(.warning, source: "Öz-Gelişim", "\(c.provider.name) / \(c.model) hata: \(error.localizedDescription)")
            }
        }
        throw lastError
    }

    func distillLessonFromRecentWork(topic: String, outputs: [(agentName: String, title: String, model: String, output: String)]) async {
        guard let lead = agents.first(where: { provider(for: $0.providerId)?.isConfigured == true }),
              let prov = provider(for: lead.providerId) else { return }

        pipelineStatusText = "Öz-Gelişim: Ekip öğrendiklerini MEMORY.md'ye işliyor..."
        let digest = outputs.map { "\($0.agentName): \($0.output.prefix(350))" }.joined(separator: "\n")
        let prompt = "Son tamamlanan görev ('\(topic)') ve ekip çıktılarından gelecekte hataları önleyecek EN DEĞERLİ 1-2 somut teknik kuralı tek paragrafta (maksimum 220 karakter) özetle:\n\(digest)"

        do {
            let res = try await runOneShotWithFailover(
                lead: lead,
                prov: prov,
                systemPrompt: "Kısa, somut, tekrar kullanılabilir tek mühendislik dersi yaz.",
                userPrompt: prompt,
                temperature: 0.2
            )
            let lesson = res.content.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            OpenClawWorkspaceService.appendLearnedLesson(lesson, source: "Sprint Öz-Gelişim", openClawHome: openClawHomePath)
            if shouldPersistMemory && !lesson.isEmpty {
                memoryService.recordLearningEpisode(
                    projectId: currentProjectId,
                    category: .retrospective,
                    agentRole: lead.title,
                    triggerPattern: String(topic.prefix(200)),
                    failureContext: String(digest.prefix(450)),
                    rootCause: "Sprint sonrası öz-gelişim çıkarımı",
                    avoidanceRule: String(lesson.prefix(480)),
                    verifiedFix: String(lesson.prefix(480)),
                    severity: 2,
                    resolved: true,
                    knownSecrets: knownSecretsForRedaction()
                )
            }
            recordDialogue(from: lead, toName: "MEMORY.md", content: "🧠 Öğrenildi: \(lesson)", kind: .retrospective)
            log(.evolve, source: "Öz-Gelişim", "MEMORY.md & SQLite Gelişim güncellendi: \(lesson.prefix(120))")
            saveConfig()
        } catch {
            log(.warning, source: "Öz-Gelişim", "Öğrenilen ders işlenemedi: \(error.localizedDescription)")
        }
    }

    func runTeamRetrospective(createNewSkill: Bool) {
        guard !isRunningPipeline else { return }
        guard let lead = agents.first(where: { provider(for: $0.providerId)?.isConfigured == true }) else {
            log(.warning, source: "Öz-Gelişim", "Retrospektif için en az bir yapılandırılmış API sağlayıcısı gerekir.")
            return
        }
        let pToken = UUID()
        pipelineToken = pToken
        isRunningPipeline = true
        pipelineStatusText = "Ekip retrospektifi & öz-gelişim oturumu başlıyor..."

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.activePipelineTasks.removeValue(forKey: pToken)
                if self.pipelineToken == pToken {
                    self.pipelineTask = nil
                    self.pipelineToken = nil
                }
                self.isRunningPipeline = !self.activePipelineTasks.isEmpty
                if !self.isRunningPipeline {
                    self.recallAllAgentsToDesks()
                }
            }
            guard let prov = self.provider(for: lead.providerId) else {
                self.pipelineStatusText = "Retrospektif için geçerli API sağlayıcısı bulunamadı."
                return
            }
            for i in self.agents.indices {
                withAnimation(.spring(response: 0.9, dampingFraction: 0.8)) {
                    let angle = Double(i) * (2.0 * Double.pi / Double(max(1, self.agents.count)))
                    self.agents[i].currentPosition = Point2D(x: 0.50 + cos(angle) * 0.125, y: 0.50 + sin(angle) * 0.082)
                    self.agents[i].currentZone = .meetingRoom
                    self.agents[i].status = .improving
                    self.agents[i].statusBubble = "Retrospektif · Öğreniyor..."
                }
            }

            let recentErrors = self.logs.filter { $0.level == .error || $0.level == .warning }.prefix(8).map { "\($0.source): \($0.message)" }.joined(separator: "\n")
            let recentEdits = self.fileEdits.prefix(8).map { "\($0.agentName) → \($0.relativePath): \($0.summary)" }.joined(separator: "\n")
            let currentMem = OpenClawWorkspaceService.readFile(named: "MEMORY.md", in: self.openClawHomePath)

            let retroPrompt = """
            EKİP RETROSPEKTİFİ & ÖZ-GELİŞİM OTURUMU
            Son Uyarı/Hatalar:
            \(recentErrors.isEmpty ? "(Hata yok)" : recentErrors)

            Son Dosya Değişiklikleri:
            \(recentEdits.isEmpty ? "(Henüz yok)" : recentEdits)

            Mevcut MEMORY.md Özeti:
            \(String(currentMem.suffix(1200)))

            GÖREV:
            1) Ekibin bir sonraki projede daha az hata yapması ve daha hızlı teslim etmesi için 3 somut iyileştirme kuralı çıkar.
            \(createNewSkill ? "2) En alta tam şu formatta yeni bir OpenClaw yeteneği ekle: <new_skill slug=\"kisa-ad\" name=\"Skill Adı\" desc=\"Kısa açıklama\" triggers=\"anahtar1, anahtar2\">Skill talimat gövdesi</new_skill>" : "")
            """

            do {
                let res = try await self.runOneShotWithFailover(
                    lead: lead,
                    prov: prov,
                    systemPrompt: "Sen kendini sürekli geliştiren kıdemli bir mühendislik liderisin.",
                    userPrompt: retroPrompt,
                    temperature: 0.35
                )
                try Task.checkCancellation()
                let text = res.content
                let cleanLessonText = text
                    .replacingOccurrences(of: #"<new_skill[\s\S]*?</new_skill>"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                OpenClawWorkspaceService.appendLearnedLesson(
                    cleanLessonText.isEmpty ? text : cleanLessonText,
                    source: "Ekip Retrospektifi",
                    openClawHome: self.openClawHomePath
                )
                if self.shouldPersistMemory {
                    let storedRule = cleanLessonText.isEmpty ? text : cleanLessonText
                    self.memoryService.recordLearningEpisode(
                        projectId: self.currentProjectId,
                        category: .retrospective,
                        agentRole: lead.title,
                        triggerPattern: recentErrors.isEmpty ? "Ekip Retrospektifi" : String(recentErrors.prefix(200)),
                        failureContext: String(recentErrors.prefix(500)),
                        rootCause: "Ekip retrospektifi kök neden analizi",
                        avoidanceRule: String(storedRule.replacingOccurrences(of: "\n", with: " ").prefix(480)),
                        verifiedFix: String(storedRule.prefix(600)),
                        severity: recentErrors.isEmpty ? 1 : 2,
                        resolved: true,
                        knownSecrets: self.knownSecretsForRedaction()
                    )
                }
                self.recordDialogue(from: lead, toName: "Tüm Ekip", content: "🧠 Retrospektif tamamlandı ve MEMORY.md + SQLite Gelişim veritabanına kaydedildi.", kind: .retrospective)
                self.lastPipelineOutputs.insert((lead.name, "Ekip Retrospektifi (Öz-Gelişim)", res.resolvedModel, text), at: 0)

                // Parse optional <new_skill ...>...</new_skill>
                if createNewSkill,
                   let sTag = text.range(of: "<new_skill "),
                   let closeOpen = text.range(of: ">", range: sTag.upperBound..<text.endIndex),
                   let endTag = text.range(of: "</new_skill>", range: closeOpen.upperBound..<text.endIndex) {
                    let attrs = String(text[sTag.upperBound..<closeOpen.lowerBound])
                    let body = String(text[closeOpen.upperBound..<endTag.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let slug = Self.extractAttr("slug", from: attrs) ?? "evolved-skill-\(Int(Date().timeIntervalSince1970) % 1000)"
                    let name = Self.extractAttr("name", from: attrs) ?? "Geliştirilmiş Yetenek"
                    let desc = Self.extractAttr("desc", from: attrs) ?? "Ekip retrospektifinde otomatik oluşturuldu."
                    let parsedTriggers = Self.resolveSkillTriggers(rawAttr: Self.extractAttr("triggers", from: attrs), slug: slug, name: name, description: desc)
                    if let savedPath = try? OpenClawWorkspaceService.saveEvolvedSkill(
                        slug: slug,
                        name: name,
                        description: desc,
                        body: body,
                        openClawHome: self.openClawHomePath,
                        triggers: parsedTriggers
                    ) {
                        self.log(.evolve, source: "Yeni Skill", "Otomatik SKILL.md üretildi: \(savedPath)")
                        self.refreshWorkspaceAndSkills(enabledIds: Set(self.skills.filter { $0.isEnabled }.map { $0.id } + [slug]))
                    }
                }

                self.incrementCompletedTasks(for: lead.id)
                self.log(.evolve, source: "Öz-Gelişim", "Ekip retrospektifi tamamlandı, MEMORY.md ve kurallar güncellendi.")
                self.saveConfig()
                self.pipelineStatusText = "Retrospektif başarıyla tamamlandı."
            } catch {
                self.log(.error, source: "Öz-Gelişim", "Retrospektif hatası: \(error.localizedDescription)")
                self.pipelineStatusText = "Retrospektif başarısız: \(error.localizedDescription)"
            }
        }
        pipelineTask = task
        activePipelineTasks[pToken] = task
    }

    static func isBuildOrTestCommand(_ text: String) -> Bool {
        let lower = text.lowercased()
        let markers = [
            "swift build", "swift test", "swift package test", "xcodebuild", "build_app.sh",
            "npm run build", "npm test", "pnpm build", "pnpm test", "bun test",
            "vitest", "jest", "cargo build", "cargo check", "cargo test",
            "pytest", "py_compile", "unittest", "go test", "tsc ", "make test"
        ]
        return markers.contains(where: { lower.contains($0) })
    }

    nonisolated static func resolveSkillTriggers(rawAttr: String?, slug: String, name: String, description: String) -> [String] {
        if let rawAttr, !rawAttr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let explicit = rawAttr
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { $0.count >= 2 }
            if !explicit.isEmpty { return Array(explicit.prefix(6)) }
        }
        let stopWords: Set<String> = [
            "icin", "için", "veya", "ile", "gibi", "daha", "olarak", "skill", "evolved",
            "otomatik", "olusturuldu", "oluşturuldu", "yetenek", "ekip", "gorev", "görev", "this", "that", "with", "from"
        ]
        var seen: [String] = []
        let tokens = "\(slug) \(name) \(description)"
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 4 && !stopWords.contains($0) }
        for tok in tokens where !seen.contains(tok) {
            seen.append(tok)
            if seen.count >= 5 { break }
        }
        return seen
    }

    nonisolated static func extractAttr(_ key: String, from raw: String) -> String? {
        for q in ["\"", "'"] {
            if let kRange = raw.range(of: "\(key)=\(q)"),
               let endQuote = raw.range(of: q, range: kRange.upperBound..<raw.endIndex) {
                return String(raw[kRange.upperBound..<endQuote.lowerBound])
            }
        }
        return nil
    }

    /// Evaluates whether a single read-only / shell tool family is being called one-by-one across consecutive turns
    /// without batching or workspace mutations, and returns a speed-brake warning at streak 4 or hard stop at streak 5.
    nonisolated static func evaluateSingleToolFamilyBrake(
        iterationTools: [String],
        didMutateWorkspace: Bool,
        previousFamily: String,
        previousStreak: Int
    ) -> (family: String, streak: Int, warningDirective: String?, forceStop: Bool, recordStrugglePattern: String?) {
        let normalized = iterationTools.map { PowerShellTools.canonicalToolName($0).lowercased() }
        let brakeEligible: Set<String> = ["shell", "read_file", "search_code", "find_files", "list_dir", "grep_search", "fetch_web"]
        guard normalized.count == 1,
              !didMutateWorkspace,
              let fam = normalized.first,
              brakeEligible.contains(fam)
        else {
            return ("", 0, nil, false, nil)
        }

        let newStreak = (fam == previousFamily) ? (previousStreak + 1) : 1
        if newStreak == 4 {
            let warning = "[HIZ FRENİ: TOPLU PARALEL VEYA NİHAİ RAPOR] Arka arkaya \(newStreak) turdur yalnızca tek bir `\(fam)` çağrısı yapıyorsun. Bağımsız keşiflerini TEK turda paralel `<tool>` bloğu veya `cmd1 && cmd2` tek `shell` komutu olarak birleştir; mevcut çıktı yeterliyse başka araç çağırmadan hemen 4 bölümlü nihai raporunu yaz."
            return (fam, newStreak, warning, false, "serial_\(fam)_loop")
        }
        if newStreak >= 5 {
            let warning = "[HIZ FRENİ: ZORUNLU ÖZET] Arka arkaya \(newStreak) tekil `\(fam)` turu sınırına ulaşıldı; eldeki gerçek çıktılarla hemen nihai raporu sun."
            return (fam, newStreak, warning, true, nil)
        }
        return (fam, newStreak, nil, false, nil)
    }

    /// Catches BOTH repeated single-tool loops AND alternating/batched read-only exploration spirals (e.g. `search_code` -> `shell` -> `read_file` -> `shell`)
    /// when no edits or team/plan actions occurred. Warns at streak 4 and hard-stops at streak 5.
    nonisolated static func evaluateExplorationLoopBrake(
        iterationTools: [String],
        didProgressInStep: Bool,
        previousFamily: String,
        previousSingleStreak: Int,
        previousExplorationStreak: Int
    ) -> (family: String, singleStreak: Int, explorationStreak: Int, warningDirective: String?, forceStop: Bool, recordStrugglePattern: String?) {
        let single = evaluateSingleToolFamilyBrake(
            iterationTools: iterationTools,
            didMutateWorkspace: didProgressInStep,
            previousFamily: previousFamily,
            previousStreak: previousSingleStreak
        )
        let readOnlyExplorationTools: Set<String> = [
            "shell", "read_file", "search_code", "find_files", "list_dir",
            "grep_search", "fetch_web", "git_status", "git_diff", "graphify_query", "memory_fetch"
        ]
        let normalized = iterationTools.map { PowerShellTools.canonicalToolName($0).lowercased() }
        let isPureExplorationStep = !didProgressInStep
            && !normalized.isEmpty
            && normalized.allSatisfy { readOnlyExplorationTools.contains($0) }
        let expStreak = isPureExplorationStep ? (previousExplorationStreak + 1) : 0

        let forceStop = single.forceStop || expStreak >= 5
        let warning: String?
        if let w = single.warningDirective {
            warning = w
        } else if expStreak >= 5 {
            warning = "[HIZ FRENİ: ZORUNLU ÖZET] Arka arkaya \(expStreak) keşif/terminal turu sınırı doldu; başka araç çağırmadan mevcut gerçek bulgularla hemen nihai raporu sun."
        } else if expStreak == 4 {
            warning = "[HIZ FRENİ: YETERLİ KEŞİF] Arka arkaya \(expStreak) turdur yalnızca okuma/arama yapılıyor. Ek arama açmadan elindeki bulgularla ya doğrudan eyleme (`patch_file`/`write_file`/`dismiss_agent`) geç ya da hemen nihai yanıtı ver."
        } else {
            warning = nil
        }

        let struggle = single.recordStrugglePattern ?? (expStreak == 4 ? "serial_exploration_loop" : nil)
        return (single.family, single.streak, expStreak, warning, forceStop, struggle)
    }

    /// Dismisses one agent, a comma/newline separated list of agents, or all non-caller agents (`all`/`hepsi`/`*`) in one atomic step.
    func applyDismissAgentTool(
        argument: String,
        callerId: UUID,
        callerName: String,
        handoffChain: Set<UUID>
    ) -> (output: String, recordArg: String, succeeded: Bool) {
        var raw = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerRaw = raw.lowercased()
        for actionPrefix in ["fire|||", "dismiss|||", "remove|||", "delete|||", "kick|||", "archive|||"] {
            if lowerRaw.hasPrefix(actionPrefix) {
                raw = String(raw.dropFirst(actionPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        let parts = raw.components(separatedBy: "|||")
        let targetSpec = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = parts.count > 1 ? parts.dropFirst().joined(separator: "|||").trimmingCharacters(in: .whitespacesAndNewlines) : "Görev tamamlandı"
        let cleanReason = reason.isEmpty ? "Görev tamamlandı" : reason

        let wildcards: Set<String> = ["all", "hepsi", "tümü", "tumu", "bütün", "butun", "*"]
        let specLower = targetSpec.lowercased()
        let isWildcard = wildcards.contains(specLower) || specLower.contains("tüm ajan") || specLower.contains("bütün ajan")

        var targetsToProcess: [OfficeAgent] = []
        var notFound: [String] = []

        if isWildcard {
            targetsToProcess = agents.filter { $0.id != callerId }
        } else {
            let tokens = targetSpec
                .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            var seenIds = Set<UUID>()
            for tok in tokens {
                let lowTok = tok.lowercased()
                if wildcards.contains(lowTok) {
                    for a in agents where a.id != callerId && seenIds.insert(a.id).inserted {
                        targetsToProcess.append(a)
                    }
                    continue
                }
                if let match = agents.first(where: { $0.name.lowercased() == lowTok || $0.name.lowercased().hasPrefix(lowTok) }) {
                    if seenIds.insert(match.id).inserted {
                        targetsToProcess.append(match)
                    }
                } else {
                    notFound.append(tok)
                }
            }
        }

        if targetsToProcess.isEmpty {
            let msg = notFound.isEmpty
                ? "Ekipten çıkarılacak başka ajan bulunamadı (yalnızca çağıran ajan aktif)."
                : "Eşleşen ajan bulunamadı: \(notFound.joined(separator: ", "))."
            return ("[Dismiss Hatası]: \(msg)", targetSpec, false)
        }

        var dismissedDescriptions: [String] = []
        var skippedReasons: [String] = []
        var removedIds = Set<UUID>()

        for candidate in targetsToProcess {
            if candidate.id == callerId {
                skippedReasons.append("\(candidate.name) (kendi kendini çıkaramaz)")
                continue
            }
            if handoffChain.contains(candidate.id) {
                skippedReasons.append("\(candidate.name) (aktif devir zincirinde bekliyor)")
                continue
            }
            cancelIndividualTask(for: candidate.id)
            cleanupRemovedAgentUI(id: candidate.id)
            if browser.pendingHandoffAgentId == candidate.id {
                browser.pendingHandoffAgentId = nil
                browser.pendingHumanHandoffReason = nil
            }
            removedIds.insert(candidate.id)
            dismissedDescriptions.append("\(candidate.name) (\(candidate.title))")
        }

        if !removedIds.isEmpty {
            agents.removeAll { removedIds.contains($0.id) }
            if let sel = selectedAgentId, removedIds.contains(sel) {
                selectedAgentId = agents.first(where: { $0.id == callerId })?.id ?? agents.first?.id
            }
            saveConfig()
            let logMsg = "\(dismissedDescriptions.count) ajan ekipten çıkarıldı: \(dismissedDescriptions.joined(separator: ", ")). Sebep: \(cleanReason)"
            log(.info, source: callerName, logMsg)
        }

        var lines: [String] = []
        if !dismissedDescriptions.isEmpty {
            lines.append("✅ \(dismissedDescriptions.count) ajan ekipten çıkarıldı ve arşivlendi: \(dismissedDescriptions.joined(separator: ", ")). (Sebep: \(cleanReason))")
        }
        if !skippedReasons.isEmpty {
            lines.append("⏭️ Atlananlar: \(skippedReasons.joined(separator: ", ")).")
        }
        if !notFound.isEmpty {
            lines.append("❓ Bulunamayanlar: \(notFound.joined(separator: ", ")).")
        }
        lines.append("Kalan aktif ekip sayısı: \(agents.count).")
        let out = lines.joined(separator: " ")
        let succeeded = !removedIds.isEmpty
        return (succeeded ? "[Ekip Yönetimi]: \(out)" : "[Dismiss Hatası]: \(out)", isWildcard ? "all" : targetSpec, succeeded)
    }

    /// Builds a concise, informative live reasoning bubble label reflecting the tools just executed in an iteration.
    nonisolated static func compactIterationToolsLabel(_ rawToolNames: [String]) -> String {
        guard !rawToolNames.isEmpty else { return "🧠 Akıl" }
        var counts: [String: Int] = [:]
        var order: [String] = []
        for raw in rawToolNames {
            let clean = PowerShellTools.canonicalToolName(raw)
            if counts[clean] == nil { order.append(clean) }
            counts[clean, default: 0] += 1
        }
        let parts = order.prefix(3).map { name -> String in
            let n = counts[name] ?? 1
            return n > 1 ? "\(name) ×\(n)" : name
        }
        let extra = order.count > 3 ? " +\(order.count - 3)" : ""
        return parts.joined(separator: ", ") + extra
    }

    /// Clears conversational histories, plan tasks, file edit logs, and ephemeral floor state for a clean fresh session
    /// while preserving all configured AI providers, Keychain secrets, projects, SQLite corpus/knowledge, and installed skills.
    func startFreshSession(clearSQLiteMessages: Bool = true, saveAfter: Bool = true) {
        if isRunningPipeline || pipelineTask != nil || !activePipelineTasks.isEmpty {
            cancelPipeline()
        }
        for id in Array(activeTasks.keys) {
            cancelIndividualTask(for: id)
        }
        for childMap in activeChildTasks.values {
            for ct in childMap.values {
                ct.cancel()
            }
        }
        activeChildTasks.removeAll()

        logs.removeAll()
        officeDialogues.removeAll()
        activeBeams.removeAll()
        flyingPackets.removeAll()
        fileEdits.removeAll()
        activePlanGoal = ""
        planTasks.removeAll()
        lastPipelineOutputs.removeAll()
        lastBuildVerification = nil
        trackedRequests.removeAll()
        activeSprintSession = nil
        artifacts.removeAll()
        selectedArtifactId = nil
        lastCognitiveSummary = nil
        budgetWarningMessage = ""
        lastFailoverNotice = ""
        failoverEventCount = 0
        totalToolCallsExecuted = 0
        searchedTopicsByAgent.removeAll()
        walkingAgentIds.removeAll()
        activeWalkMotions.removeAll()
        agentFacingLeft.removeAll()
        walkTokens.removeAll()
        blackboard.clear()

        for i in agents.indices {
            agents[i].messages.removeAll()
            agents[i].agyConversationId = nil
            agents[i].status = .idle
            agents[i].statusBubble = "Hazır"
            agents[i].currentZone = .desk
            agents[i].currentPosition = agents[i].deskPosition
        }
        selectedAgentId = agents.first?.id

        if clearSQLiteMessages && shouldPersistMemory {
            memoryService.clearSessionMessages()
        }
        log(.info, source: "Sistem", "Yeni temiz oturum başlatıldı (sağlayıcılar, Keychain anahtarları ve SQLite bilgi tabanı korundu).")
        if saveAfter {
            saveConfig()
        }
    }
}
