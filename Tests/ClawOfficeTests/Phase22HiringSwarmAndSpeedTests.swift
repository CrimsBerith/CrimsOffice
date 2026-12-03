import Foundation
import XCTest
@testable import ClawOffice

@MainActor
final class Phase22HiringSwarmAndSpeedTests: XCTestCase {
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Phase22Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    func testCoreToolsPromoteTeamAndSwarmWhileKeepingSlimNativePrompt() {
        let names = Set(PowerShellTools.coreToolDefinitions.compactMap {
            ($0["function"] as? [String: Any])?["name"] as? String
        })
        for required in ["hire_agent", "dismiss_agent", "list_agents", "create_plan", "assign_task", "update_task", "run_swarm", "delegate", "invoke_deferred_tool"] {
            XCTAssertTrue(names.contains(required), "Missing promoted core tool: \(required)")
        }

        let slimNative = PowerShellTools.buildToolPromptAddendum(
            allowWrites: true,
            agentNames: ["Atlas"],
            usesNativeAntigravityTools: false,
            connectorSummary: "",
            usesNativeJSONTools: true
        )
        XCTAssertLessThan(slimNative.count, 850)
        XCTAssertTrue(slimNative.contains("hire_agent"))
        XCTAssertTrue(slimNative.contains("run_swarm"))

        let agyAddendum = PowerShellTools.buildToolPromptAddendum(
            allowWrites: true,
            agentNames: ["Atlas"],
            usesNativeAntigravityTools: true,
            connectorSummary: "",
            usesNativeJSONTools: false
        )
        XCTAssertTrue(agyAddendum.contains("run_swarm"))
        XCTAssertTrue(agyAddendum.contains("invoke_subagent"))
        XCTAssertTrue(agyAddendum.contains("hire_agent"))
    }

    func testCanonicalAliasesAndRunSwarmJSONSerialization() {
        XCTAssertEqual(PowerShellTools.canonicalToolName("add_agent"), "hire_agent")
        XCTAssertEqual(PowerShellTools.canonicalToolName("spawn_agent"), "hire_agent")
        XCTAssertEqual(PowerShellTools.canonicalToolName("hire"), "hire_agent")
        XCTAssertEqual(PowerShellTools.canonicalToolName("swarm"), "run_swarm")
        XCTAssertEqual(PowerShellTools.canonicalToolName("launch_swarm"), "run_swarm")

        let serializedWithArray = PowerShellTools.serializeToolCallArguments(
            toolName: "run_swarm",
            params: [
                "swarm_type": "HierarchicalSwarm",
                "task": "Swift mimari analizi yap",
                "agents": ["Atlas", "Kodcu"]
            ]
        )
        XCTAssertEqual(serializedWithArray, "HierarchicalSwarm|||Swift mimari analizi yap|||Atlas,Kodcu")

        let serializedMinimal = PowerShellTools.serializeToolCallArguments(
            toolName: "swarm",
            params: ["task": "Paralel denetim"]
        )
        XCTAssertEqual(serializedMinimal, "Auto|||Paralel denetim")
    }

    func testAutoContinuationRecoversEmptyHireSwarmAndColonStalls() {
        let hireNudge = OfficeEngine.autoContinuationDirective(
            userPrompt: "ajanlar işe al bunun için, ortak çalışın",
            currentProse: "Ekip kuruluyor — 3 dal için uzman ajanlar işe alınıyor:",
            planTasks: [],
            hiredInTurn: 0,
            delegatedInTurn: 0,
            swarmInTurn: 0,
            executedToolNames: [],
            autoContinueCount: 0,
            maxAutoContinues: 3,
            handoffDepth: 0
        )
        XCTAssertNotNil(hireNudge)
        XCTAssertTrue(hireNudge?.contains("hire_agent") == true)

        let swarmNudge = OfficeEngine.autoContinuationDirective(
            userPrompt: "ekipçe swarm çalışması başlat",
            currentProse: "Uzmanları hazırladım.",
            planTasks: [],
            hiredInTurn: 2,
            delegatedInTurn: 0,
            swarmInTurn: 0,
            executedToolNames: ["hire_agent"],
            autoContinueCount: 0,
            maxAutoContinues: 3,
            handoffDepth: 0
        )
        XCTAssertNotNil(swarmNudge)
        XCTAssertTrue(swarmNudge?.contains("run_swarm") == true)

        let doneNudge = OfficeEngine.autoContinuationDirective(
            userPrompt: "ekipçe swarm çalışması başlat",
            currentProse: "### ✅ Sonuç & Doğrulama\nTamamlandı.",
            planTasks: [],
            hiredInTurn: 2,
            delegatedInTurn: 0,
            swarmInTurn: 1,
            executedToolNames: ["hire_agent", "run_swarm"],
            autoContinueCount: 0,
            maxAutoContinues: 3,
            handoffDepth: 0
        )
        XCTAssertNil(doneNudge)
    }

    func testReasoningOverheadRemovedForStandardChatModelsAndFasterDefaultAgent() {
        let evren = APIProviderConfig.presetProvider(for: .evren, apiKey: "evren_test")
        XCTAssertFalse(LLMClient.usesEvrenReasoningParams(provider: evren, model: "glm-5.3"))
        XCTAssertFalse(LLMClient.usesEvrenReasoningParams(provider: evren, model: "deepseek-v4.1-flash"))
        XCTAssertFalse(LLMClient.usesEvrenReasoningParams(provider: evren, model: "qwen3.5-plus"))
        XCTAssertTrue(LLMClient.usesEvrenReasoningParams(provider: evren, model: "deepseek-r1"))
        XCTAssertTrue(LLMClient.usesEvrenReasoningParams(provider: evren, model: "claude-opus-4-6-thinking"))

        let agyId = UUID()
        let defaultAgents = OfficeAgent.defaultAgents(antigravityId: agyId, evrenId: evren.id)
        XCTAssertNotEqual(defaultAgents.first?.modelId, "gemini-4-hydrogen-xhigh")
    }

    func testSwarmWorkerSelectionDeprioritizesCLIOverFastHTTPAPI() {
        let agy = APIProviderConfig(
            name: "Antigravity CLI",
            kind: .antigravityCLI,
            baseURL: "/usr/bin/true",
            models: ["gemini-4-hydrogen-medium"],
            defaultModel: "gemini-4-hydrogen-medium",
            isEnabled: true
        )
        let evren = APIProviderConfig(
            name: "EVREN",
            kind: .evren,
            baseURL: "https://evren.example/v1",
            apiKey: "evren_key",
            models: ["deepseek-v4.1-flash", "glm-5.3"],
            defaultModel: "deepseek-v4.1-flash",
            isEnabled: true
        )
        let worker = OfficeAgent(
            name: "Kodcu",
            title: "Geliştirici",
            emoji: "⚡️",
            avatarAsset: "",
            symbolName: "bolt",
            accentHex: "#38BDF8",
            providerId: agy.id,
            modelId: "gemini-4-hydrogen-medium",
            systemPrompt: "Kod yaz",
            deskPosition: Point2D(x: 0.4, y: 0.4),
            currentPosition: Point2D(x: 0.4, y: 0.4)
        )
        let workerWithMissingProv = OfficeAgent(
            name: "Denetçi",
            title: "QA",
            emoji: "🛡️",
            avatarAsset: "",
            symbolName: "shield",
            accentHex: "#22C55E",
            providerId: UUID(),
            modelId: "auto",
            systemPrompt: "Denetle",
            deskPosition: Point2D(x: 0.6, y: 0.4),
            currentPosition: Point2D(x: 0.6, y: 0.4)
        )
        let payloads = SwarmsRuntimeService.buildAgentPayloads(
            agents: [workerWithMissingProv, worker],
            providers: [agy, evren],
            providerStatuses: [
                agy.id: ProviderHealthStatus(providerId: agy.id, isOnline: true, latencyMs: 10, statusMessage: "ok"),
                evren.id: ProviderHealthStatus(providerId: evren.id, isOnline: true, latencyMs: 250, statusMessage: "ok")
            ],
            providerCooldowns: [:],
            modelMetrics: [:]
        )
        XCTAssertEqual(payloads.first?.provider.kind, "evren")
    }

    func testProcessSupervisorPrunesDeadPIDsOnRegister() throws {
        let pidFile = tmpDir.appendingPathComponent("pids.json")
        let sup = ProcessSupervisor(registryURL: pidFile)
        sup.register(pid: 999_998, pgid: 999_998, label: "dead_worker", expectedExecutableSubstring: "python")
        let selfPid = ProcessInfo.processInfo.processIdentifier
        sup.register(pid: selfPid, pgid: getpgrp(), label: "live_test", expectedExecutableSubstring: "swift")
        let records = sup.trackedRecords()
        XCTAssertFalse(records.contains(where: { $0.pid == 999_998 }))
        XCTAssertTrue(records.contains(where: { $0.pid == selfPid }))
    }

    func testEnsureComplementaryTeamPromotesSoloOfficeForSwarmsAndDebate() {
        let evren = APIProviderConfig.presetProvider(for: .evren, apiKey: "evren_key")
        let atlas = OfficeAgent(
            name: "Atlas",
            title: "Sistem Mimarı",
            emoji: "🧠",
            avatarAsset: "",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: evren.id,
            modelId: "deepseek-v4.1-flash",
            systemPrompt: "Mimar",
            deskPosition: Point2D(x: 0.5, y: 0.2),
            currentPosition: Point2D(x: 0.5, y: 0.2)
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpDir.path,
            customOpenClawHome: tmpDir.path,
            customProviders: [evren],
            customAgents: [atlas]
        )

        let expanded = engine.ensureComplementaryTeam(for: [atlas], minimumCount: 2, targetCount: 3)
        XCTAssertEqual(expanded.count, 3)
        XCTAssertEqual(engine.agents.count, 3)
        XCTAssertTrue(expanded.contains(where: { $0.name == "Kodcu" }))
        XCTAssertTrue(expanded.contains(where: { $0.name == "Denetçi" }))

        // Calling again must reuse existing team without duplicating agents
        let secondPass = engine.ensureComplementaryTeam(for: [atlas], minimumCount: 2, targetCount: 3)
        XCTAssertEqual(secondPass.count, 3)
        XCTAssertEqual(engine.agents.count, 3)
    }

    func testSchemaV8UpgradesUntouchedXhighDefaultWhilePreservingLockedAgents() throws {
        XCTAssertEqual(APIProviderConfig.presetProvider(for: .antigravityCLI).defaultModel, "gemini-4-hydrogen-medium")

        let cfgURL = tmpDir.appendingPathComponent("config-v7-upgrade.json")
        let store = ConfigStore(fileURL: cfgURL, keychain: nil)
        let agyProv = APIProviderConfig(
            name: "Agy",
            kind: .antigravityCLI,
            baseURL: "/usr/bin/true",
            models: ["gemini-4-hydrogen-xhigh", "gemini-4-hydrogen-medium"],
            defaultModel: "gemini-4-hydrogen-xhigh",
            isEnabled: true
        )
        var autoAgent = OfficeAgent(
            name: "AutoAtlas",
            title: "Mimar",
            emoji: "🧠",
            avatarAsset: "",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: agyProv.id,
            modelId: "gemini-4-hydrogen-xhigh",
            systemPrompt: "Test",
            deskPosition: Point2D(x: 0.2, y: 0.2),
            currentPosition: Point2D(x: 0.2, y: 0.2)
        )
        autoAgent.modelSelectionMode = .lockedWithFallback

        var lockedAgent = OfficeAgent(
            name: "LockedLead",
            title: "Lead",
            emoji: "🔒",
            avatarAsset: "",
            symbolName: "lock",
            accentHex: "#6366F1",
            providerId: agyProv.id,
            modelId: "gemini-4-hydrogen-xhigh",
            systemPrompt: "Test",
            deskPosition: Point2D(x: 0.7, y: 0.2),
            currentPosition: Point2D(x: 0.7, y: 0.2)
        )
        lockedAgent.modelSelectionMode = .locked

        var legacy = AppConfig.makeDefault()
        legacy.schemaVersion = 7
        legacy.providers = [agyProv]
        legacy.agents = [autoAgent, lockedAgent]
        store.save(legacy)
        store.flush()

        let loaded = store.load()
        XCTAssertGreaterThanOrEqual(loaded.schemaVersion, 8)
        XCTAssertEqual(loaded.providers.first?.defaultModel, "gemini-4-hydrogen-medium")
        XCTAssertEqual(loaded.agents.first(where: { $0.name == "AutoAtlas" })?.modelId, "gemini-4-hydrogen-medium")
        XCTAssertEqual(loaded.agents.first(where: { $0.name == "LockedLead" })?.modelId, "gemini-4-hydrogen-xhigh")
    }

    func testToolPipeEscapingPreservesLiteralPipesInRunSwarm() {
        let serialized = PowerShellTools.serializeToolCallArguments(
            toolName: "run_swarm",
            params: [
                "swarm_type": "ConcurrentWorkflow",
                "task": "Örnek ||| ayırıcı içeren görev",
                "agents": ["Atlas", "Kodcu"]
            ]
        )
        let parts = PowerShellTools.splitToolPipeArguments(serialized)
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0], "ConcurrentWorkflow")
        XCTAssertEqual(parts[1], "Örnek ||| ayırıcı içeren görev")
        XCTAssertEqual(parts[2], "Atlas,Kodcu")
    }

    func testBudgetGuardRemovedAllowsZeroCapsAndClearsLegacySchema() throws {
        let defaults = BudgetPolicy()
        XCTAssertEqual(defaults.maxTaskUSD, 0.0)
        XCTAssertEqual(defaults.maxDailyUSD, 0.0)
        XCTAssertEqual(defaults.maxTokensPerTask, 0)
        XCTAssertEqual(defaults.maxTurnsPerTask, 0)

        let cfgURL = tmpDir.appendingPathComponent("config-legacy-budget.json")
        let store = ConfigStore(fileURL: cfgURL, keychain: nil)
        var legacy = AppConfig.makeDefault()
        legacy.schemaVersion = 7
        legacy.budgetPolicy = BudgetPolicy(
            maxTaskUSD: 0.50,
            maxDailyUSD: 5.0,
            maxTokensPerTask: 1_500_000,
            maxTurnsPerTask: 12,
            enableZDR: true
        )
        store.save(legacy)
        store.flush()

        let loaded = store.load()
        XCTAssertGreaterThanOrEqual(loaded.schemaVersion, 9)
        XCTAssertEqual(loaded.budgetPolicy.maxTaskUSD, 0.0)
        XCTAssertEqual(loaded.budgetPolicy.maxDailyUSD, 0.0)
        XCTAssertEqual(loaded.budgetPolicy.maxTokensPerTask, 0)
        XCTAssertEqual(loaded.budgetPolicy.maxTurnsPerTask, 0)
        XCTAssertTrue(loaded.budgetPolicy.enableZDR)

        let zeroDecoded = try JSONDecoder().decode(BudgetPolicy.self, from: Data("{}".utf8))
        XCTAssertEqual(zeroDecoded.maxTaskUSD, 0.0)
        XCTAssertEqual(zeroDecoded.maxDailyUSD, 0.0)
        XCTAssertEqual(zeroDecoded.maxTokensPerTask, 0)
        XCTAssertEqual(zeroDecoded.maxTurnsPerTask, 0)
    }

    func testAntiDeleteGuardsBlockDestructiveShellShrinkWritesAndPromptRule() async throws {
        for blocked in [
            "rm -rf .",
            "rm -rf Sources",
            "rm -f Package.swift",
            "find . -name '*.swift' -delete",
            "git reset --hard",
            "git clean -fdx",
            "truncate -s 0 Sources/App.swift"
        ] {
            XCTAssertTrue(PowerShellTools.isBlockedShellCommand(blocked), "Should block destructive command: \(blocked)")
        }
        for allowed in ["swift build", "ls -la Sources", "git status -s"] {
            XCTAssertFalse(PowerShellTools.isBlockedShellCommand(allowed), "Should allow safe command: \(allowed)")
        }

        let srcDir = tmpDir.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let targetFile = srcDir.appendingPathComponent("AppView.swift")
        let originalBody = "// HEADER_KEEP\n" + String(repeating: "import SwiftUI\nstruct AppView: View { var body: some View { Text(\"Ok\") } }\n", count: 12)
        XCTAssertGreaterThan(originalBody.utf8.count, 500)
        try originalBody.write(to: targetFile, atomically: true, encoding: .utf8)

        let shrinkAttempt = await PowerShellTools.executeAgentTool(
            name: "write_file",
            argument: "Sources/AppView.swift|||// wiped\n",
            agentName: "Kodcu",
            workspacePath: tmpDir.path,
            useRTK: false,
            allowWrites: true
        )
        XCTAssertFalse(shrinkAttempt.succeeded, "write_file must block >80% shrink overwrites on populated source files")
        let preserved = try String(contentsOf: targetFile, encoding: .utf8)
        XCTAssertEqual(preserved, originalBody)

        let safeSmallEdit = await PowerShellTools.executeAgentTool(
            name: "patch_file",
            argument: "Sources/AppView.swift|||// HEADER_KEEP|||// HEADER_ENHANCED",
            agentName: "Kodcu",
            workspacePath: tmpDir.path,
            useRTK: false,
            allowWrites: true
        )
        XCTAssertTrue(safeSmallEdit.succeeded, "Incremental patch_file must succeed: \(safeSmallEdit.output)")

        let agyAddendum = PowerShellTools.buildToolPromptAddendum(
            allowWrites: true,
            agentNames: ["Atlas"],
            usesNativeAntigravityTools: true,
            connectorSummary: "",
            usesNativeJSONTools: false
        )
        XCTAssertTrue(agyAddendum.contains("ASLA SİLME"))

        let evren = APIProviderConfig.presetProvider(for: .evren, apiKey: "evren_key")
        let atlas = OfficeAgent(
            name: "Atlas",
            title: "Mimar",
            emoji: "🧠",
            avatarAsset: "",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: evren.id,
            modelId: "deepseek-v4.1-flash",
            systemPrompt: "Test",
            deskPosition: Point2D(x: 0.5, y: 0.2),
            currentPosition: Point2D(x: 0.5, y: 0.2)
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpDir.path,
            customOpenClawHome: tmpDir.path,
            customProviders: [evren],
            customAgents: [atlas]
        )
        let prompt = engine.assembleEffectiveSystemPrompt(for: atlas, userPrompt: "Mevcut uygulamayı geliştir")
        XCTAssertTrue(prompt.contains("[KORUMA KURALI]"))
    }

    func testUpgradedCorpusDatabaseFtsDiacriticsDomainBlendAndSpeed() throws {
        let corpusFile = "/Volumes/DATA/Builds/ClawOffice/Data/corpus_knowledge.sqlite"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: corpusFile), "corpus_knowledge.sqlite missing")

        let memory = MemoryIndexService.shared
        let workspace = "/Volumes/DATA/Builds/ClawOffice"

        for query in ["guvenlik", "güvenlik", "gelistirme", "geliştirme", "sqlite fts5", "uygulamayı geliştir swarm"] {
            let start = Date()
            let hits = memory.searchMemory(query: query, agentId: nil, workspacePath: workspace, projectId: nil, limit: 6)
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertFalse(hits.isEmpty, "Expected corpus/recipe hits for query '\(query)'")
            XCTAssertTrue(hits.contains(where: { $0.source == "corpus" || $0.source == "recipe" }), "Expected external RAG source for '\(query)'")
            XCTAssertLessThan(elapsed, 2.0, "RAG search for '\(query)' took too long: \(elapsed)s")
        }
    }
}
