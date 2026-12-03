import XCTest
@testable import ClawOffice

@MainActor
final class Phase21MultiBugFixesTests: XCTestCase {
    private var tmpRoot: URL!
    private var tmpWorkspace: URL!

    override func setUp() async throws {
        try await super.setUp()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrimsPhase21-\(UUID().uuidString)", isDirectory: true)
        tmpRoot = base
        tmpWorkspace = base.appendingPathComponent("Workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpWorkspace, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmpRoot)
        try await super.tearDown()
    }

    func testCanonicalTeamToolAliasesDeferredUnwrapAndUnknownToolHint() async {
        for raw in ["fire_agent", "remove_agent", "delete_agent", "terminate_agent", "kick_agent", "archive_agent", "remove_team_member"] {
            XCTAssertEqual(PowerShellTools.canonicalToolName(raw), "dismiss_agent")
        }
        for raw in ["list_team", "team_list", "get_agents"] {
            XCTAssertEqual(PowerShellTools.canonicalToolName(raw), "list_agents")
        }

        let wrapped = ParsedToolCall(
            name: "invoke_deferred_tool",
            argument: #"{"tool_name":"dismiss_agent","arguments":{"agent":"Mimar,Denetci","reason":"Sıfırlandı"}}"#
        )
        let unwrapped = PowerShellTools.unwrapDeferredToolCall(wrapped)
        XCTAssertEqual(unwrapped.name, "dismiss_agent")
        XCTAssertEqual(unwrapped.argument, "Mimar,Denetci|||Sıfırlandı")

        let unknownRes = await PowerShellTools.executeAgentTool(
            name: "totally_nonexistent_tool",
            argument: ".",
            agentName: "Atlas",
            workspacePath: tmpWorkspace.path,
            useRTK: false,
            allowWrites: true
        )
        XCTAssertFalse(unknownRes.succeeded)
        XCTAssertTrue(unknownRes.output.contains("dismiss_agent"))
        XCTAssertTrue(unknownRes.output.contains("list_agents"))
    }

    func testApplyDismissAgentSupportsBatchWildcardAndPreservesCallerAndHandoffChain() {
        let mem = MemoryIndexService(databaseURL: tmpRoot.appendingPathComponent("mem.sqlite"))
        let engine = OfficeEngine(persistConfig: false, customWorkspacePath: tmpWorkspace.path, memoryIndex: mem)
        guard let atlas = engine.agents.first else {
            return XCTFail("Expected default agents")
        }
        let provId = atlas.providerId
        let extra = [
            OfficeAgent(name: "Mimar", title: "Architect", emoji: "🏛️", avatarAsset: "avatar_mimar", symbolName: "cpu", accentHex: "#38BDF8", providerId: provId, modelId: atlas.modelId, systemPrompt: "mimar", deskPosition: Point2D(x: 0.2, y: 0.3), currentPosition: Point2D(x: 0.2, y: 0.3)),
            OfficeAgent(name: "Denetci", title: "QA", emoji: "🛡️", avatarAsset: "avatar_denetci", symbolName: "shield", accentHex: "#10B981", providerId: provId, modelId: atlas.modelId, systemPrompt: "qa", deskPosition: Point2D(x: 0.4, y: 0.3), currentPosition: Point2D(x: 0.4, y: 0.3)),
            OfficeAgent(name: "KodAnalist", title: "Coder", emoji: "⚡", avatarAsset: "avatar_kod", symbolName: "chevron.left.forwardslash.chevron.right", accentHex: "#F59E0B", providerId: provId, modelId: atlas.modelId, systemPrompt: "kod", deskPosition: Point2D(x: 0.6, y: 0.3), currentPosition: Point2D(x: 0.6, y: 0.3)),
            OfficeAgent(name: "Tasarimci", title: "UI", emoji: "🎨", avatarAsset: "avatar_ui", symbolName: "paintbrush", accentHex: "#EC4899", providerId: provId, modelId: atlas.modelId, systemPrompt: "ui", deskPosition: Point2D(x: 0.8, y: 0.3), currentPosition: Point2D(x: 0.8, y: 0.3))
        ]
        engine.agents.append(contentsOf: extra)

        let batchRes = engine.applyDismissAgentTool(
            argument: "Mimar, Denetci|||Bakım bitti",
            callerId: atlas.id,
            callerName: atlas.name,
            handoffChain: [atlas.id]
        )
        XCTAssertTrue(batchRes.succeeded)
        XCTAssertFalse(engine.agents.contains(where: { $0.name == "Mimar" || $0.name == "Denetci" }))
        XCTAssertTrue(engine.agents.contains(where: { $0.name == "KodAnalist" }))

        let ekipRes = engine.applyDismissAgentTool(
            argument: "fire|||KodAnalist|||Tek ekip",
            callerId: atlas.id,
            callerName: atlas.name,
            handoffChain: [atlas.id]
        )
        XCTAssertTrue(ekipRes.succeeded)
        XCTAssertFalse(engine.agents.contains(where: { $0.name == "KodAnalist" }))

        let tasId = engine.agents.first(where: { $0.name == "Tasarimci" })?.id
        XCTAssertNotNil(tasId)

        let lockedAllRes = engine.applyDismissAgentTool(
            argument: "all",
            callerId: atlas.id,
            callerName: atlas.name,
            handoffChain: [atlas.id, tasId!]
        )
        XCTAssertFalse(lockedAllRes.succeeded)
        XCTAssertTrue(lockedAllRes.output.contains("Atlananlar"))
        XCTAssertTrue(engine.agents.contains(where: { $0.name == "Tasarimci" }))

        let wildRes = engine.applyDismissAgentTool(
            argument: "all",
            callerId: atlas.id,
            callerName: atlas.name,
            handoffChain: [atlas.id]
        )
        XCTAssertTrue(wildRes.succeeded)
        XCTAssertEqual(engine.agents.map(\.id), [atlas.id])
    }

    func testSearchCodeSupportsRegexAlternationAndLiteralSyntaxFallback() async throws {
        let sample = tmpWorkspace.appendingPathComponent("Sample.swift")
        let code = """
        func list_agents() -> Int { 1 }
        func foo(bar: Int) -> Int { bar }
        """
        try code.write(to: sample, atomically: true, encoding: .utf8)

        let regexRes = await PowerShellTools.executeAgentTool(
            name: "search_code",
            argument: "list_agents|dismiss_agent",
            agentName: "Atlas",
            workspacePath: tmpWorkspace.path,
            useRTK: false,
            allowWrites: false
        )
        XCTAssertTrue(regexRes.succeeded)
        XCTAssertTrue(regexRes.output.contains("Sample.swift"))
        XCTAssertTrue(regexRes.output.contains("list_agents"))

        let literalFallbackRes = await PowerShellTools.executeAgentTool(
            name: "search_code",
            argument: "foo(bar:",
            agentName: "Atlas",
            workspacePath: tmpWorkspace.path,
            useRTK: false,
            allowWrites: false
        )
        XCTAssertTrue(literalFallbackRes.succeeded)
        XCTAssertTrue(literalFallbackRes.output.contains("Sample.swift"))
    }

    func testModelRouterRejectsMusicAndNoteModelsAndSchemaV7ScrubsConfig() throws {
        XCTAssertFalse(ModelRouter.isChatCapableModel("google/lyria-3-clip-preview"))
        XCTAssertFalse(ModelRouter.isChatCapableModel("google/lyria-3-pro-preview"))
        XCTAssertFalse(ModelRouter.isChatCapableModel("dots-studio/dots-3-note-preview:free"))
        XCTAssertTrue(ModelRouter.isChatCapableModel("kilo-auto/free"))
        XCTAssertTrue(ModelRouter.isChatCapableModel("nvidia/nemotron-3-ultra-550b-a55b:free"))
        XCTAssertTrue(ModelRouter.isChatCapableModel("deepseek-v4.1-flash"))

        var legacy = AppConfig.makeDefault()
        legacy.schemaVersion = 6
        if let kIdx = legacy.providers.firstIndex(where: { $0.kind == .kilo }) {
            legacy.providers[kIdx].models = ["google/lyria-3-clip-preview", "dots-studio/dots-3-note-preview:free", "kilo-auto/free"]
            legacy.providers[kIdx].defaultModel = "google/lyria-3-clip-preview"
            legacy.providers[kIdx].capabilities.supportsParallelToolCalls = true
        }
        if !legacy.agents.isEmpty {
            legacy.agents[0].status = .chatting
            legacy.agents[0].statusBubble = "💬 Grafik ve bulgular hazır mı?"
        }

        let cfgURL = tmpRoot.appendingPathComponent("config-v6.json")
        let store = ConfigStore(fileURL: cfgURL, keychain: nil)
        store.save(legacy)
        store.flush()

        let migrated = store.load()
        XCTAssertGreaterThanOrEqual(migrated.schemaVersion, 7)
        let migratedKilo = migrated.providers.first(where: { $0.kind == .kilo })
        XCTAssertEqual(migratedKilo?.models, ["kilo-auto/free"])
        XCTAssertEqual(migratedKilo?.defaultModel, "kilo-auto/free")
        XCTAssertEqual(migratedKilo?.capabilities.supportsParallelToolCalls, false)
        XCTAssertEqual(migrated.agents.first?.status, .idle)
        XCTAssertEqual(migrated.agents.first?.statusBubble, "Hazır")
    }

    func testTeamControlPromptClassificationAndSlimSystemPrompt() {
        XCTAssertTrue(CognitiveOrchestrator.isTeamOrOfficeControlPrompt("işten çıkart bütün ajanları"))
        XCTAssertTrue(CognitiveOrchestrator.isTeamOrOfficeControlPrompt("mevcut ekibi listele"))
        XCTAssertFalse(CognitiveOrchestrator.isTeamOrOfficeControlPrompt("OfficeEngine.swift içindeki race condition çöz"))
        XCTAssertFalse(CognitiveOrchestrator.isTeamOrOfficeControlPrompt("tüm swift dosyalarında test çalıştır"))

        let mem = MemoryIndexService(databaseURL: tmpRoot.appendingPathComponent("mem2.sqlite"))
        let engine = OfficeEngine(persistConfig: false, customWorkspacePath: tmpWorkspace.path, memoryIndex: mem)
        engine.graphSnapshot = GraphifySnapshot(
            reportMarkdown: String(repeating: "GRAPH_NODE ", count: 400),
            nodes: [],
            edges: [],
            godNodes: [],
            lastUpdated: Date()
        )
        guard let atlas = engine.agents.first else {
            return XCTFail("Expected Atlas")
        }
        let full = engine.assembleEffectiveSystemPrompt(for: atlas, userPrompt: "OfficeEngine.swift içindeki bugı analiz et ve çöz")
        let slim = engine.assembleEffectiveSystemPrompt(for: atlas, userPrompt: "işten çıkart bütün ajanları")
        XCTAssertFalse(slim.contains("[GRAPHIFY BİLGİ GRAFI ÖZETİ]"))
        XCTAssertFalse(slim.contains("[QUANTUM S* AKIL YÜRÜTME PROTOKOLÜ"))
        XCTAssertLessThan(slim.count, 6500)
        XCTAssertLessThan(slim.count, full.count)
    }

    func testExplorationLoopBrakeCatchesAlternatingReadOnlyCallsAndResetsOnDismiss() {
        let sequences: [[String]] = [
            ["search_code"],
            ["read_file", "read_file"],
            ["shell"],
            ["list_dir"],
            ["shell", "search_code"]
        ]
        var fam = ""
        var single = 0
        var exp = 0

        for (i, tools) in sequences.enumerated() {
            let out = OfficeEngine.evaluateExplorationLoopBrake(
                iterationTools: tools,
                didProgressInStep: false,
                previousFamily: fam,
                previousSingleStreak: single,
                previousExplorationStreak: exp
            )
            fam = out.family
            single = out.singleStreak
            exp = out.explorationStreak
            XCTAssertEqual(exp, i + 1)
            if i < 3 {
                XCTAssertNil(out.warningDirective)
                XCTAssertFalse(out.forceStop)
            } else if i == 3 {
                XCTAssertNotNil(out.warningDirective)
                XCTAssertFalse(out.forceStop)
                XCTAssertEqual(out.recordStrugglePattern, "serial_exploration_loop")
            } else {
                XCTAssertTrue(out.forceStop)
            }
        }

        let resetOut = OfficeEngine.evaluateExplorationLoopBrake(
            iterationTools: ["dismiss_agent"],
            didProgressInStep: true,
            previousFamily: fam,
            previousSingleStreak: single,
            previousExplorationStreak: exp
        )
        XCTAssertEqual(resetOut.explorationStreak, 0)
        XCTAssertEqual(resetOut.singleStreak, 0)
        XCTAssertFalse(resetOut.forceStop)
    }

    func testSafeFTSQueryExpressionFiltersStopwordsAndShortWildcards() {
        let expr = MemoryIndexService.safeFTSQueryExpression(from: "OfficeEngine.swift içindeki bugı ve et çöz api")
        XCTAssertFalse(expr.contains("\"et\""))
        XCTAssertFalse(expr.contains("\"ve\""))
        XCTAssertFalse(expr.contains("\"icindeki\""))
        XCTAssertTrue(expr.contains("\"officeengine\"*"))
        XCTAssertTrue(expr.contains("\"swift\"*"))
        XCTAssertTrue(expr.contains("\"api\"") && !expr.contains("\"api\"*"))
    }
}
