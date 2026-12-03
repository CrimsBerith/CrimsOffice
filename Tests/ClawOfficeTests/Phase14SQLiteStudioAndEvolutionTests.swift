import Foundation
import SQLite3
import XCTest
@testable import ClawOffice

@MainActor
final class Phase14SQLiteStudioAndEvolutionTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase14Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        try await super.tearDown()
    }

    func testLegacyV4DatabaseMigratesSafelyToV5WithProjectIdAndLearningTables() throws {
        let dbURL = tmpRoot.appendingPathComponent("legacy_v4.sqlite")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let v4SQL = """
        CREATE TABLE messages (
            id TEXT PRIMARY KEY,
            agent_id TEXT NOT NULL,
            agent_name TEXT NOT NULL,
            role TEXT NOT NULL,
            content TEXT NOT NULL,
            reasoning TEXT NOT NULL,
            model_used TEXT,
            created_at REAL NOT NULL,
            tool_calls_json TEXT NOT NULL,
            is_compacted INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE bug_recipes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            pattern TEXT NOT NULL,
            root_cause TEXT NOT NULL,
            fix_recipe TEXT NOT NULL,
            language TEXT NOT NULL,
            verification_cmd TEXT NOT NULL,
            verified INTEGER NOT NULL DEFAULT 1,
            hit_count INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL
        );
        INSERT INTO messages VALUES('m1', 'a1', 'Atlas', 'assistant', 'Eski v4 mesajı', '', 'claude', 1000.0, '[]', 0);
        INSERT INTO bug_recipes(pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count, created_at)
        VALUES('eski hata', 'neden', 'çözüm', 'swift', 'swift test', 1, 0, 1000.0);
        """
        XCTAssertEqual(sqlite3_exec(handle, v4SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(handle)

        let svc = MemoryIndexService(databaseURL: dbURL)
        let stats = svc.stats()
        XCTAssertEqual(stats.messageCount, 1)
        XCTAssertEqual(stats.bugRecipeCount, 1)

        var checkDb: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &checkDb, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { if let checkDb { sqlite3_close_v2(checkDb) } }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(checkDb, "SELECT project_id FROM messages WHERE id = 'm1';", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 0)), "default")
        sqlite3_finalize(stmt)
    }

    func testMultiProjectIsolationAcrossMessagesRecipesUsageAndCheckpoints() {
        let dbURL = tmpRoot.appendingPathComponent("isolated.sqlite")
        let svc = MemoryIndexService(databaseURL: dbURL)
        let projA = AppProject.makeFromPath(tmpRoot.appendingPathComponent("AlphaApp").path)
        let projB = AppProject.makeFromPath(tmpRoot.appendingPathComponent("BetaWeb").path)
        svc.upsertProject(projA)
        svc.upsertProject(projB)

        let agentId = UUID()
        svc.indexMessage(
            id: UUID(), agentId: agentId, agentName: "Kod", role: "assistant",
            content: "AlphaTokenSecretXYZ SwiftUI NavigationStack düzeltildi",
            projectId: projA.id
        )
        svc.indexMessage(
            id: UUID(), agentId: agentId, agentName: "Kod", role: "assistant",
            content: "BetaViteToken991 Vite SSR rotası bağlandı",
            projectId: projB.id
        )

        let hitsA = svc.searchMemory(query: "NavigationStack AlphaTokenSecretXYZ", projectId: projA.id, limit: 10)
        XCTAssertFalse(hitsA.isEmpty)
        XCTAssertFalse(hitsA.contains { $0.snippet.contains("BetaViteToken991") })

        let hitsBOnA = svc.searchMemory(query: "BetaViteToken991", projectId: projA.id, limit: 10)
        XCTAssertFalse(hitsBOnA.contains { $0.snippet.contains("BetaViteToken991") })

        svc.recordUsageEntry(
            projectId: projA.id, agentId: agentId, agentName: "Kod",
            providerKind: "cerebras", modelId: "qwen-3-coder", isFreeTier: true,
            promptTokens: 1200, cachedTokens: 600, completionTokens: 300,
            estimatedCostUSD: 0, latencyMs: 420
        )
        svc.recordUsageEntry(
            projectId: projB.id, agentId: agentId, agentName: "Atlas",
            providerKind: "claude", modelId: "claude-sonnet-4", isFreeTier: false,
            promptTokens: 2000, cachedTokens: 0, completionTokens: 500,
            estimatedCostUSD: 0.04, latencyMs: 1400
        )

        let sumA = svc.usageSummary(projectId: projA.id)
        let sumB = svc.usageSummary(projectId: projB.id)
        XCTAssertEqual(sumA.totalCalls, 1)
        XCTAssertEqual(sumA.freeTierCalls, 1)
        XCTAssertEqual(sumA.totalCostUSD, 0.0, accuracy: 0.0001)
        XCTAssertEqual(sumB.totalCalls, 1)
        XCTAssertEqual(sumB.freeTierCalls, 0)
        XCTAssertEqual(sumB.totalCostUSD, 0.04, accuracy: 0.0001)

        svc.recordEditCheckpoint(projectId: projA.id, editGroupId: "grp-1", gitRef: "main", label: "Login ekranı", files: ["ContentView.swift"])
        XCTAssertEqual(svc.fetchEditCheckpoints(projectId: projA.id).count, 1)
        XCTAssertEqual(svc.fetchEditCheckpoints(projectId: projB.id).count, 0)
        svc.markCheckpointRolledBack(editGroupId: "grp-1")
        XCTAssertTrue(svc.fetchEditCheckpoints(projectId: projA.id).first?.rolledBack == true)
    }

    func testAntiRepeatLearningDeduplicationRecallAndSystemPromptInjection() throws {
        let dbURL = tmpRoot.appendingPathComponent("learning.sqlite")
        let svc = MemoryIndexService(databaseURL: dbURL)
        let wsURL = tmpRoot.appendingPathComponent("DemoSwiftApp", isDirectory: true)
        try FileManager.default.createDirectory(at: wsURL, withIntermediateDirectories: true)

        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: wsURL.path,
            customOpenClawHome: tmpRoot.appendingPathComponent("openclaw").path,
            memoryIndex: svc
        )
        let pid = engine.currentProjectId

        // Trigger identical struggle twice with different volatile line numbers & check secret redaction
        svc.recordLearningEpisode(
            projectId: pid,
            category: .toolError,
            agentRole: "Kod Yazarı",
            triggerPattern: "patch_file line 42 başarısız · key=sk-ant-api03-supersecretkey999",
            failureContext: "Hedef blok dosyada bulunamadı (satır 42)",
            rootCause: "Dosya güncel değilken tahmini blok yamandı",
            avoidanceRule: "patch_file öncesi mutlaka read_file ile hedef satırları oku.",
            severity: 2,
            resolved: false
        )
        svc.recordLearningEpisode(
            projectId: pid,
            category: .toolError,
            agentRole: "Kod Yazarı",
            triggerPattern: "patch_file line 88 başarısız · key=sk-ant-api03-supersecretkey999",
            failureContext: "Hedef blok dosyada bulunamadı (satır 88)",
            rootCause: "Dosya güncel değilken tahmini blok yamandı",
            avoidanceRule: "patch_file öncesi mutlaka read_file ile hedef satırları oku.",
            severity: 2,
            resolved: false
        )

        let episodes = svc.fetchLearningEpisodes(projectId: pid, limit: 10)
        XCTAssertEqual(episodes.count, 1, "Volatile line numbers must collapse to one deduplicated episode")
        XCTAssertEqual(episodes[0].repeatCount, 2)
        XCTAssertEqual(episodes[0].severity, 3, "Repeated struggle should escalate severity")
        XCTAssertFalse(episodes[0].triggerPattern.contains("sk-ant-api03-supersecretkey999"))

        guard let agent = engine.agents.first else {
            return XCTFail("Expected default agent")
        }
        let sysPrompt = engine.assembleEffectiveSystemPrompt(for: agent, userPrompt: "patch_file ile ContentView.swift dosyasını güncelle")
        XCTAssertTrue(sysPrompt.contains("[TEKRARLANMAYACAK DERSLER & ZORLANMA ÖNLEME"))
        XCTAssertTrue(sysPrompt.contains("read_file ile hedef satırları oku"))

        let afterRecall = svc.fetchLearningEpisodes(projectId: pid, limit: 10)
        XCTAssertEqual(afterRecall.first?.recalledCount, 1)
    }

    func testCreateAndSwitchProjectRegistersInSQLiteAndInitializesGit() {
        let dbURL = tmpRoot.appendingPathComponent("proj_switch.sqlite")
        let svc = MemoryIndexService(databaseURL: dbURL)
        let wsBase = tmpRoot.appendingPathComponent("BaseWS", isDirectory: true)
        try? FileManager.default.createDirectory(at: wsBase, withIntermediateDirectories: true)

        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: wsBase.path,
            customOpenClawHome: tmpRoot.appendingPathComponent("openclaw2").path,
            memoryIndex: svc
        )

        let projectsRoot = tmpRoot.appendingPathComponent("CrimsProjects", isDirectory: true)
        let created = engine.createAndSwitchProject(name: "FitPulse Tracker", platform: .iosSwiftUI, baseDirectory: projectsRoot.path)
        XCTAssertTrue(created.0, created.1)
        XCTAssertEqual(engine.workspacePath, created.1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.1 + "/.git"))

        let registered = svc.fetchProjects(limit: 10)
        XCTAssertTrue(registered.contains(where: { $0.id == engine.currentProjectId && $0.platformKind == .iosSwiftUI }))
    }
}
