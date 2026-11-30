import Foundation
import SQLite3
import XCTest
@testable import ClawOffice

@MainActor
final class Phase3MemoryTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase3Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        try await super.tearDown()
    }

    func testMemoryIndexWALSecretRedactionTurkishTrigramRRFAndCorpus() throws {
        let dbURL = tmpRoot.appendingPathComponent("memory.sqlite")
        let mem = MemoryIndexService(databaseURL: dbURL)
        let agentId = UUID()

        mem.indexMessage(
            id: UUID(),
            agentId: agentId,
            agentName: "Atlas",
            role: "assistant",
            content: "İSTANBUL IŞIK GÜNCELLEMESİ tamamlandı. Anahtar: sk-ant-api03-secretvalue123456 ve token-xyz-987654",
            reasoning: "SQLite WAL ve Accelerate vDSP kontrolü",
            modelUsed: "claude-sonnet",
            knownSecrets: ["token-xyz-987654"]
        )
        mem.indexMessage(
            id: UUID(),
            agentId: agentId,
            agentName: "Kod",
            role: "user",
            content: "Swift Concurrency actor isolation ve Sendable hatalarını incele",
            knownSecrets: []
        )

        mem.saveVerifiedBugRecipe(
            pattern: "Non-sendable type passed across actor boundary",
            rootCause: "Struct missing Sendable conformance in async TaskGroup",
            fixRecipe: "Mark immutable payload structs as Sendable and capture local snapshots before TaskGroup",
            language: "swift",
            verificationCmd: "swift test",
            verified: true,
            knownSecrets: ["token-xyz-987654"]
        )

        // Verify secrets are not stored unredacted on disk in SQLite
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { if let handle { sqlite3_close_v2(handle) } }

        var walStmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "PRAGMA journal_mode;", -1, &walStmt, nil) == SQLITE_OK,
           sqlite3_step(walStmt) == SQLITE_ROW,
           let cStr = sqlite3_column_text(walStmt, 0) {
            XCTAssertEqual(String(cString: cStr).lowercased(), "wal")
        }
        sqlite3_finalize(walStmt)

        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT content FROM messages;", -1, &checkStmt, nil) == SQLITE_OK {
            while sqlite3_step(checkStmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(checkStmt, 0) {
                    let stored = String(cString: cStr)
                    XCTAssertFalse(stored.contains("sk-ant-api03-secretvalue123456"), "Bearer/sk secret must be redacted before SQLite insert")
                    XCTAssertFalse(stored.contains("token-xyz-987654"), "Known secret must be redacted before SQLite insert")
                }
            }
        }
        sqlite3_finalize(checkStmt)

        // Turkish I/İ case-insensitive hybrid search
        let trHits = mem.searchMemory(query: "istanbul ışık güncellemesi", agentId: agentId, workspacePath: nil, limit: 5)
        XCTAssertFalse(trHits.isEmpty, "Turkish I/İ trigram + FTS5 query should hit İSTANBUL IŞIK GÜNCELLEMESİ")
        XCTAssertTrue(trHits.first?.snippet.contains("GÜNCELLEMESİ") == true)

        // Verified bug recipe retrieval + prompt cap
        let recipes = mem.fetchBugRecipes(verifiedOnly: true, limit: 10)
        XCTAssertEqual(recipes.count, 1)
        let promptCtx = mem.assembleHybridPromptContext(
            query: "actor boundary Sendable TaskGroup",
            agentId: agentId,
            workspacePath: "/Volumes/DATA/Builds/ClawOffice",
            maxChars: 900
        )
        XCTAssertFalse(promptCtx.isEmpty)
        XCTAssertLessThanOrEqual(promptCtx.count, 900)

        // External Data/corpus_knowledge.sqlite integration check when workspace Data DB exists
        let corpusPath = "/Volumes/DATA/Builds/ClawOffice/Data/corpus_knowledge.sqlite"
        if FileManager.default.fileExists(atPath: corpusPath) {
            let dbStats = mem.stats(workspacePath: "/Volumes/DATA/Builds/ClawOffice")
            XCTAssertGreaterThan(dbStats.corpusChunkCount, 100)
            let corpusHits = mem.searchMemory(query: "SwiftSyntax Package swift build", agentId: nil, workspacePath: "/Volumes/DATA/Builds/ClawOffice", limit: 8)
            XCTAssertFalse(corpusHits.isEmpty)
        }
    }

    func testCompactionIndexesDroppedMessagesIntoSQLite() throws {
        let dbURL = tmpRoot.appendingPathComponent("compact-mem.sqlite")
        let mem = MemoryIndexService(databaseURL: dbURL)
        let prov = APIProviderConfig(name: "MockProv", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "", models: ["gpt-mock"], defaultModel: "gpt-mock")
        var msgs: [ChatMessage] = [
            ChatMessage(role: "user", content: "EskiOturumMimariKarari_9911 SQLite şemasını WAL modunda başlat."),
            ChatMessage(role: "assistant", content: "EskiOturumMimariKarari_9911 uygulandı: PRAGMA journal_mode=WAL aktif.")
        ]
        for idx in 0..<14 {
            msgs.append(ChatMessage(
                role: idx.isMultiple(of: 2) ? "user" : "assistant",
                content: "Ara adım #\(idx) " + String(repeating: "uzun içerik metni ", count: 40)
            ))
        }
        let agent = OfficeAgent(
            name: "Atlas",
            title: "Mimar",
            emoji: "🧠",
            avatarAsset: "",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: prov.id,
            modelId: "gpt-mock",
            systemPrompt: "Test",
            deskPosition: Point2D(x: 0.2, y: 0.2),
            currentPosition: Point2D(x: 0.2, y: 0.2),
            messages: msgs
        )

        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpRoot.path,
            customOpenClawHome: tmpRoot.path,
            customProviders: [prov],
            customAgents: [agent],
            memoryIndex: mem
        )

        let compactRes = engine.compactAgentHistory(for: agent.id, charBudget: 1200, keepRecentCount: 4, force: true)
        XCTAssertTrue(compactRes.didCompact)

        let recoveredHits = mem.searchMemory(query: "EskiOturumMimariKarari_9911", agentId: agent.id, workspacePath: nil, limit: 5)
        XCTAssertFalse(recoveredHits.isEmpty, "Compacted-out message must remain searchable in SQLite hybrid memory")
    }

    func testRollbackEditGroupAndSprintSessionSerialization() throws {
        let ws = tmpRoot.appendingPathComponent("ws", isDirectory: true)
        let backupDir = ws.appendingPathComponent(".clawoffice-backups/pre-agy", isDirectory: true)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

        let f1 = ws.appendingPathComponent("A.txt")
        let f2 = ws.appendingPathComponent("B.txt")
        try "orig A".write(to: f1, atomically: true, encoding: .utf8)
        try "orig B".write(to: f2, atomically: true, encoding: .utf8)

        let b1 = backupDir.appendingPathComponent("b1_A.txt")
        let b2 = backupDir.appendingPathComponent("b2_B.txt")
        try "orig A".write(to: b1, atomically: true, encoding: .utf8)
        try "orig B".write(to: b2, atomically: true, encoding: .utf8)

        try "mutated A".write(to: f1, atomically: true, encoding: .utf8)
        try "mutated B".write(to: f2, atomically: true, encoding: .utf8)

        let groupId = UUID()
        let prov = APIProviderConfig(name: "MockProv", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "", models: ["gpt-mock"], defaultModel: "gpt-mock")
        let agent = OfficeAgent(
            name: "Kod",
            title: "Geliştirici",
            emoji: "⚡️",
            avatarAsset: "",
            symbolName: "bolt",
            accentHex: "#10B981",
            providerId: prov.id,
            modelId: "gpt-mock",
            systemPrompt: "Test",
            deskPosition: Point2D(x: 0.5, y: 0.5),
            currentPosition: Point2D(x: 0.5, y: 0.5)
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: ws.path,
            customOpenClawHome: tmpRoot.path,
            customProviders: [prov],
            customAgents: [agent]
        )

        engine.appendFileEditRecord(FileEditRecord(agentName: "Kod", relativePath: "A.txt", backupPath: b1.path, wasNewFile: false, summary: "Edit A", editGroupId: groupId))
        engine.appendFileEditRecord(FileEditRecord(agentName: "Kod", relativePath: "B.txt", backupPath: b2.path, wasNewFile: false, summary: "Edit B", editGroupId: groupId))

        let groupRes = engine.rollbackEditGroup(groupId: groupId)
        XCTAssertTrue(groupRes.0, groupRes.1)
        XCTAssertEqual(try String(contentsOf: f1, encoding: .utf8), "orig A")
        XCTAssertEqual(try String(contentsOf: f2, encoding: .utf8), "orig B")
        XCTAssertTrue(engine.fileEdits.allSatisfy { $0.rolledBack })

        let session = AutonomousSprintSession(agentId: agent.id, goal: "Fix Bug", currentIteration: 2, maxIterations: 4, status: .paused, snapshotContext: "ctx")
        var cfg = AppConfig.makeDefault()
        cfg.activeSprintSession = session
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        XCTAssertEqual(decoded.activeSprintSession?.currentIteration, 2)
        XCTAssertEqual(decoded.activeSprintSession?.status, .paused)
    }

    func testArchivedMessagePagingLoads25OlderChronologically() throws {
        let dbURL = tmpRoot.appendingPathComponent("paging.sqlite")
        let mem = MemoryIndexService(databaseURL: dbURL)
        let prov = APIProviderConfig(name: "MockProv", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "", models: ["gpt-mock"], defaultModel: "gpt-mock")

        var liveMessages: [ChatMessage] = []
        let agentId = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        for i in 0..<32 {
            let msgId = UUID()
            let ts = baseDate.addingTimeInterval(Double(i * 10))
            let tools = i == 3 ? [ToolCallRecord(name: "read_file", argument: "Package.swift", output: "ok", succeeded: true)] : []
            let m = ChatMessage(id: msgId, role: i.isMultiple(of: 2) ? "user" : "assistant", content: "Mesaj-\(i)", timestamp: ts, modelUsed: "gpt-mock", toolCalls: tools)
            mem.indexMessage(
                id: m.id,
                agentId: agentId,
                agentName: "Atlas",
                role: m.role,
                content: m.content,
                modelUsed: m.modelUsed,
                createdAt: m.timestamp,
                toolCalls: m.toolCalls,
                isCompacted: i < 27
            )
            if i >= 27 {
                liveMessages.append(m)
            }
        }

        let agent = OfficeAgent(
            id: agentId,
            name: "Atlas",
            title: "Mimar",
            emoji: "🧠",
            avatarAsset: "ai_architect_brain",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: prov.id,
            modelId: "gpt-mock",
            systemPrompt: "Test",
            deskPosition: Point2D(x: 0.5, y: 0.5),
            currentPosition: Point2D(x: 0.5, y: 0.5),
            messages: liveMessages
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpRoot.path,
            customOpenClawHome: tmpRoot.path,
            customProviders: [prov],
            customAgents: [agent],
            memoryIndex: mem
        )

        XCTAssertEqual(engine.archivedMessageRemainingCount(for: agentId), 27)
        let firstBatch = engine.loadOlderArchivedMessages(for: agentId, limit: 25)
        XCTAssertEqual(firstBatch, 25)
        XCTAssertEqual(engine.agents[0].messages.count, 30)
        XCTAssertEqual(engine.agents[0].messages.first?.content, "Mesaj-2")
        XCTAssertEqual(engine.agents[0].messages[1].toolCalls.first?.name, "read_file")
        XCTAssertEqual(engine.archivedMessageRemainingCount(for: agentId), 2)

        let secondBatch = engine.loadOlderArchivedMessages(for: agentId, limit: 25)
        XCTAssertEqual(secondBatch, 2)
        XCTAssertEqual(engine.agents[0].messages.count, 32)
        XCTAssertEqual(engine.agents[0].messages.first?.content, "Mesaj-0")
        XCTAssertEqual(engine.archivedMessageRemainingCount(for: agentId), 0)
    }
}
