import XCTest
@testable import ClawOffice

@MainActor
final class Phase20TurnSpeedAndFreshStartTests: XCTestCase {
    private var tmpRoot: URL!
    private var tmpWorkspace: URL!

    override func setUp() async throws {
        try await super.setUp()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrimsPhase20-\(UUID().uuidString)", isDirectory: true)
        tmpRoot = base
        tmpWorkspace = base.appendingPathComponent("Workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpWorkspace, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmpRoot)
        try await super.tearDown()
    }

    func testDefaultBudgetPolicyTightenedAndSchemaV6MigratesDefault25() throws {
        XCTAssertEqual(BudgetPolicy().maxTaskUSD, 0.0, accuracy: 1e-6)
        XCTAssertEqual(BudgetPolicy().maxDailyUSD, 0.0, accuracy: 1e-6)
        XCTAssertEqual(BudgetPolicy().maxTurnsPerTask, 0)
        XCTAssertGreaterThanOrEqual(AppConfig.makeDefault().schemaVersion, 9)

        // Legacy schemaVersion 5 config migrates cleanly and clears old BudgetGuard limits.
        let cfgURL = tmpRoot.appendingPathComponent("config-v5-default.json")
        let store = ConfigStore(fileURL: cfgURL, keychain: nil)
        var legacyDefault = AppConfig.makeDefault()
        legacyDefault.schemaVersion = 5
        legacyDefault.budgetPolicy.maxTaskUSD = 0.50
        legacyDefault.budgetPolicy.maxTurnsPerTask = 25
        store.save(legacyDefault)
        store.flush()

        let migrated = store.load()
        XCTAssertGreaterThanOrEqual(migrated.schemaVersion, 9)
        XCTAssertEqual(migrated.budgetPolicy.maxTaskUSD, 0.0, accuracy: 1e-6)
        XCTAssertEqual(migrated.budgetPolicy.maxTurnsPerTask, 0)

        // Explicit ZDR setting must survive schema v9 migration cleanly.
        let customURL = tmpRoot.appendingPathComponent("config-v5-custom.json")
        let customStore = ConfigStore(fileURL: customURL, keychain: nil)
        var customLegacy = AppConfig.makeDefault()
        customLegacy.schemaVersion = 5
        customLegacy.enableZDR = true
        customLegacy.budgetPolicy.enableZDR = true
        customStore.save(customLegacy)
        customStore.flush()

        let preserved = customStore.load()
        XCTAssertGreaterThanOrEqual(preserved.schemaVersion, 9)
        XCTAssertTrue(preserved.enableZDR)
    }

    func testSingleToolFamilyBrakeWarnsAtStreak4StopsAtStreak5AndResetsOnBatch() {
        var fam = ""
        var streak = 0

        for step in 1...3 {
            let out = OfficeEngine.evaluateSingleToolFamilyBrake(
                iterationTools: ["shell"],
                didMutateWorkspace: false,
                previousFamily: fam,
                previousStreak: streak
            )
            fam = out.family
            streak = out.streak
            XCTAssertEqual(streak, step)
            XCTAssertNil(out.warningDirective)
            XCTAssertFalse(out.forceStop)
            XCTAssertNil(out.recordStrugglePattern)
        }

        let warnOut = OfficeEngine.evaluateSingleToolFamilyBrake(
            iterationTools: ["shell"],
            didMutateWorkspace: false,
            previousFamily: fam,
            previousStreak: streak
        )
        XCTAssertEqual(warnOut.streak, 4)
        XCTAssertNotNil(warnOut.warningDirective)
        XCTAssertFalse(warnOut.forceStop)
        XCTAssertEqual(warnOut.recordStrugglePattern, "serial_shell_loop")

        let stopOut = OfficeEngine.evaluateSingleToolFamilyBrake(
            iterationTools: ["shell"],
            didMutateWorkspace: false,
            previousFamily: warnOut.family,
            previousStreak: warnOut.streak
        )
        XCTAssertEqual(stopOut.streak, 5)
        XCTAssertTrue(stopOut.forceStop)

        // Batched parallel calls reset the serial streak immediately.
        let batchOut = OfficeEngine.evaluateSingleToolFamilyBrake(
            iterationTools: ["read_file", "search_code"],
            didMutateWorkspace: false,
            previousFamily: warnOut.family,
            previousStreak: warnOut.streak
        )
        XCTAssertEqual(batchOut.streak, 0)
        XCTAssertFalse(batchOut.forceStop)
        XCTAssertNil(batchOut.warningDirective)
    }

    func testCompactIterationToolsLabelFormatsReadableCounts() {
        XCTAssertEqual(OfficeEngine.compactIterationToolsLabel(["shell"]), "shell")
        XCTAssertEqual(
            OfficeEngine.compactIterationToolsLabel(["read_file", "read_file", "search_code"]),
            "read_file ×2, search_code"
        )
    }

    func testStartFreshSessionClearsChatsAndPlansWhilePreservingProvidersAndLearning() {
        let dbURL = tmpRoot.appendingPathComponent("mem.sqlite")
        let mem = MemoryIndexService(databaseURL: dbURL)
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpWorkspace.path,
            memoryIndex: mem
        )

        let initialProviderCount = engine.providers.count
        XCTAssertGreaterThan(initialProviderCount, 0)
        guard let firstAgent = engine.agents.first else {
            return XCTFail("Expected default agents")
        }

        // Seed dirty session state + SQLite message + SQLite learning episode
        engine.agents[0].messages = [
            ChatMessage(role: "user", content: "Eski mesaj"),
            ChatMessage(role: "assistant", content: "Eski yanıt")
        ]
        engine.agents[0].status = .thinking
        engine.agents[0].statusBubble = "🧠 Akıl yürütüyor (Adım 24/25)..."
        engine.agents[0].agyConversationId = "stale-conv"
        engine.activePlanGoal = "Eski plan"
        engine.planTasks = [OfficePlanTask(title: "Tamamlanmış eski görev", status: .done)]
        engine.fileEdits = [
            FileEditRecord(agentName: firstAgent.name, relativePath: "foo.swift", backupPath: "/tmp/b", wasNewFile: false, summary: "Test edit")
        ]
        engine.blackboard.write(key: "temp_key", value: "temp_val", authorAgent: firstAgent.name)
        engine.officeDialogues = [
            OfficeDialogueMessage(fromAgentId: firstAgent.id, fromName: firstAgent.name, fromEmoji: firstAgent.emoji, toName: "Ekip", content: "Test", kind: .social)
        ]

        mem.indexMessage(
            id: UUID(),
            agentId: firstAgent.id,
            agentName: firstAgent.name,
            role: "user",
            content: "Geçmiş SQLite mesajı",
            projectId: engine.currentProjectId
        )
        mem.recordLearningEpisode(
            projectId: engine.currentProjectId,
            category: .struggle,
            agentRole: firstAgent.name,
            triggerPattern: "preserve_this_lesson",
            failureContext: "Test failure",
            rootCause: "Test root",
            avoidanceRule: "Always keep learned rules across fresh starts"
        )

        engine.startFreshSession(clearSQLiteMessages: true, saveAfter: false)

        XCTAssertEqual(engine.providers.count, initialProviderCount)
        XCTAssertTrue(engine.agents.allSatisfy { $0.messages.isEmpty && $0.status == .idle && $0.statusBubble == "Hazır" && $0.agyConversationId == nil })
        XCTAssertTrue(engine.planTasks.isEmpty)
        XCTAssertTrue(engine.activePlanGoal.isEmpty)
        XCTAssertTrue(engine.fileEdits.isEmpty)
        XCTAssertTrue(engine.officeDialogues.isEmpty)
        XCTAssertTrue(engine.blackboard.isEmpty)
        XCTAssertEqual(mem.countArchivedMessages(forAgentId: firstAgent.id, excludingIds: []), 0)
        XCTAssertEqual(mem.fetchLearningEpisodes(projectId: engine.currentProjectId, limit: 10).count, 1)
    }
}
