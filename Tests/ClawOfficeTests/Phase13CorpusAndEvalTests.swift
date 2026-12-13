import AppKit
import XCTest
import SQLite3
@testable import ClawOffice

final class Phase13CorpusAndEvalTests: XCTestCase {

    private func workspaceRoot() -> String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
    }

    func testCorpusSQLiteV4SchemaDenseFloat16AndBugRecipes() throws {
        let ws = workspaceRoot()
        let path = try TestWorkspace.requireCorpus(workspacePath: ws)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close_v2(db) }

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 4)
        sqlite3_finalize(stmt)

        var cStmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT (SELECT COUNT(*) FROM chunks), (SELECT COUNT(*) FROM chunks WHERE dense_vec IS NULL OR trigram_vec IS NULL), LENGTH(dense_vec), LENGTH(trigram_vec) FROM chunks LIMIT 1;", -1, &cStmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(cStmt), SQLITE_ROW)
        XCTAssertGreaterThanOrEqual(sqlite3_column_int(cStmt, 0), 200_000)
        XCTAssertEqual(sqlite3_column_int(cStmt, 1), 0)
        XCTAssertEqual(sqlite3_column_int(cStmt, 2), 768)
        XCTAssertEqual(sqlite3_column_int(cStmt, 3), 768)
        sqlite3_finalize(cStmt)

        var rStmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM bug_recipes WHERE verified = 1;", -1, &rStmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(rStmt), SQLITE_ROW)
        XCTAssertGreaterThanOrEqual(sqlite3_column_int(rStmt, 0), 20)
        sqlite3_finalize(rStmt)

        var dStmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT DISTINCT domain FROM chunks;", -1, &dStmt, nil), SQLITE_OK)
        var domains = Set<String>()
        while sqlite3_step(dStmt) == SQLITE_ROW {
            if let txt = sqlite3_column_text(dStmt, 0) {
                domains.insert(String(cString: txt))
            }
        }
        sqlite3_finalize(dStmt)
        XCTAssertTrue(domains.contains("turkish_reasoning"))
        XCTAssertTrue(domains.contains("mcp_tool"))
        XCTAssertTrue(domains.contains("security_pii"))
        XCTAssertTrue(domains.contains("ui_svg_artifacts"))
    }

    func testDecodeFloat16BlobAndDenseQueryDeterminism() throws {
        var sampleBytes = Data()
        for bits: UInt16 in [0x3C00, 0xC000, 0x3800] { // 1.0, -2.0, 0.5
            sampleBytes.append(UInt8(bits & 0xFF))
            sampleBytes.append(UInt8((bits >> 8) & 0xFF))
        }
        let decoded = MemoryIndexService.decodeFloat16Blob(sampleBytes)
        XCTAssertEqual(decoded?.count, 3)
        XCTAssertEqual(decoded?[0] ?? 0, 1.0, accuracy: 1e-4)
        XCTAssertEqual(decoded?[1] ?? 0, -2.0, accuracy: 1e-4)
        XCTAssertEqual(decoded?[2] ?? 0, 0.5, accuracy: 1e-4)
        XCTAssertNil(MemoryIndexService.decodeFloat16Blob(Data([0x01])))

        let q1 = MemoryIndexService.computeDenseQueryVector("İSTANBUL IŞIK Swift Actor")
        let q2 = MemoryIndexService.computeDenseQueryVector("istanbul ışık Swift Actor")
        XCTAssertEqual(q1.count, 384)
        XCTAssertEqual(MemoryIndexService.cosineSimilarity(q1, q2), 1.0, accuracy: 1e-4)

        _ = try TestWorkspace.requireCorpus(workspacePath: workspaceRoot())
        let memURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase13-mem-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: memURL) }
        let service = MemoryIndexService(databaseURL: memURL)
        let hits = service.searchMemory(query: "Swift concurrency actor", workspacePath: workspaceRoot(), limit: 5)
        XCTAssertFalse(hits.isEmpty, "v4 3-signal hybrid search should return ranked corpus hits")
        XCTAssertTrue(hits.allSatisfy { $0.score > 0 })
    }

    func testGracefulDegradationOnLegacyV3CorpusSchema() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("phase13-v3-\(UUID().uuidString)")
        let dataDir = tmpDir.appendingPathComponent("Data")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let legacyDBPath = dataDir.appendingPathComponent("corpus_knowledge.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(legacyDBPath, &db), SQLITE_OK)
        let ddl = """
        PRAGMA user_version = 3;
        CREATE TABLE chunks (id INTEGER PRIMARY KEY, domain TEXT, source_dataset TEXT, source_id TEXT, title TEXT, body TEXT, tokens_est INTEGER, quality_score REAL, sha256 TEXT UNIQUE);
        CREATE VIRTUAL TABLE chunks_fts USING fts5(title, body, domain, content='chunks', content_rowid='id');
        CREATE TABLE bug_recipes (id INTEGER PRIMARY KEY, pattern TEXT, root_cause TEXT, fix_recipe TEXT, language TEXT, verification_cmd TEXT, verified INTEGER);
        INSERT INTO chunks VALUES (1, 'swift_synthesis', 'test', '1', 'Swift Sendable Legacy', 'Ensure Sendable conformance on shared value types.', 10, 1.0, 'sha1');
        INSERT INTO chunks_fts(rowid, title, body, domain) VALUES (1, 'Swift Sendable Legacy', 'Ensure Sendable conformance on shared value types.', 'swift_synthesis');
        """
        XCTAssertEqual(sqlite3_exec(db, ddl, nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(db)

        let memURL = tmpDir.appendingPathComponent("mem.sqlite")
        let service = MemoryIndexService(databaseURL: memURL)
        let hits = service.searchMemory(query: "Sendable conformance", workspacePath: tmpDir.path, limit: 4)
        XCTAssertFalse(hits.isEmpty, "Legacy v3 DB without dense_vec must still degrade cleanly to FTS5+vDSP")
        XCTAssertEqual(hits.first?.role, "Swift Sendable Legacy")
    }

    func testBudgetGuardLoadsPricingTableJSON() {
        let tableURL = URL(fileURLWithPath: workspaceRoot()).appendingPathComponent("Data/pricing_table.json")
        let guardSvc = BudgetGuardService(pricingTableURL: tableURL)

        let (sonnetRate, known) = guardSvc.rate(for: .claude, modelId: "claude-sonnet-4-5")
        XCTAssertTrue(known)
        XCTAssertEqual(sonnetRate.inputPerMillion, 3.0, accuracy: 0.001)
        XCTAssertEqual(sonnetRate.outputPerMillion, 15.0, accuracy: 0.001)

        // 1,000,000 input (800,000 cached @ 0.1x) + 100,000 output -> $0.60 + $0.24 + $1.50 = $2.34
        let usd = guardSvc.estimateCostUSD(
            providerKind: .claude,
            modelId: "claude-sonnet-4-5",
            inputTokens: 1_000_000,
            outputTokens: 100_000,
            cachedTokens: 800_000
        )
        XCTAssertEqual(usd, 2.34, accuracy: 0.001)
    }

    func testModelRouterDay1PriorsEWMAAndEvrenConcurrencyCap() throws {
        let archClaude = ModelRouter.day1PriorBonus(specialty: .architectureLead, modelId: "claude-opus-4-1", providerKind: .claude)
        let archFlash = ModelRouter.day1PriorBonus(specialty: .architectureLead, modelId: "llama-3.1-8b", providerKind: .groq)
        XCTAssertGreaterThan(archClaude.bonus, archFlash.bonus)

        XCTAssertEqual(ModelRouter.computeEWMA(previous: 0, sample: 600), 600, accuracy: 1e-6)
        XCTAssertEqual(ModelRouter.computeEWMA(previous: 800, sample: 400, alpha: 0.25), 700, accuracy: 1e-6)

        let evren = APIProviderConfig(
            id: UUID(),
            name: "EVREN",
            kind: .evren,
            baseURL: "http://127.0.0.1:4141/v1",
            apiKey: "",
            models: ["qwen3.8-flash-next", "glm-5.3"],
            defaultModel: "qwen3.8-flash-next",
            isEnabled: true
        )
        let fallbackCloud = APIProviderConfig(
            id: UUID(),
            name: "OpenRouter",
            kind: .openRouter,
            baseURL: "https://openrouter.ai/api/v1",
            apiKey: "sk-or-test",
            models: ["anthropic/claude-sonnet-4.5"],
            defaultModel: "anthropic/claude-sonnet-4.5",
            isEnabled: true
        )
        var busyMetrics: [ModelRouteKey: ModelRuntimeMetrics] = [:]
        busyMetrics[ModelRouteKey(providerId: evren.id, modelId: "qwen3.8-flash-next")] = ModelRuntimeMetrics(inFlightCount: 2)
        busyMetrics[ModelRouteKey(providerId: evren.id, modelId: "glm-5.3")] = ModelRuntimeMetrics(inFlightCount: 2)

        let decision = try XCTUnwrap(ModelRouter.selectModelForHire(
            name: "Atlas",
            title: "Mimar",
            systemPrompt: "Sistem mimarisi ve güvenlik analizi yap",
            requestedModel: "auto",
            providers: [evren, fallbackCloud],
            existingAgents: [],
            providerStatuses: [evren.id: ProviderHealthStatus(providerId: evren.id, isOnline: true, latencyMs: 120, lastChecked: Date(), statusMessage: "OK"),
                               fallbackCloud.id: ProviderHealthStatus(providerId: fallbackCloud.id, isOnline: true, latencyMs: 250, lastChecked: Date(), statusMessage: "OK")],
            providerCooldowns: [:],
            modelMetrics: busyMetrics
        ))
        XCTAssertEqual(decision.provider.id, fallbackCloud.id, "EVREN saturated at 4 in-flight (>3 cap) should yield to healthy cloud provider")
    }

    func testHeldoutAntiContaminationZeroOverlap() throws {
        let ws = workspaceRoot()
        let fpURL = URL(fileURLWithPath: ws).appendingPathComponent("Data/evals/heldout_fingerprints.json")
        let fpData = try Data(contentsOf: fpURL)
        let items = try JSONSerialization.jsonObject(with: fpData) as? [[String: Any]] ?? []
        XCTAssertEqual(items.count, 150)

        var heldSHAs = Set<String>()
        for it in items {
            if let p = it["prompt_sha"] as? String { heldSHAs.insert(p) }
            if let s = it["sol_sha"] as? String { heldSHAs.insert(s) }
        }

        let corpusPath = try TestWorkspace.requireCorpus(workspacePath: ws)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(corpusPath, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close_v2(db) }

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT sha256 FROM chunks;", -1, &stmt, nil), SQLITE_OK)
        var corpusSHAs = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                corpusSHAs.insert(String(cString: c))
            }
        }
        sqlite3_finalize(stmt)

        XCTAssertTrue(heldSHAs.intersection(corpusSHAs).isEmpty, "Zero held-out eval fingerprint SHAs may leak into corpus_knowledge.sqlite")
    }

    func testEvalCalibrationPersistenceAndModelRouterFormula() throws {
        let memURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase13-cal-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: memURL) }
        let mem = MemoryIndexService(databaseURL: memURL)

        for _ in 0..<5 {
            mem.recordCalibrationObservation(
                providerKind: "claude",
                modelId: "claude-sonnet-4-5",
                roleSpecialty: RoleSpecialty.coding.rawValue,
                passed: true,
                toolValid: true,
                cacheHitRate: 0.90,
                latencyMs: 900.0
            )
            mem.recordCalibrationObservation(
                providerKind: "groq",
                modelId: "llama-3.1-8b",
                roleSpecialty: RoleSpecialty.coding.rawValue,
                passed: false,
                toolValid: false,
                cacheHitRate: 0.0,
                latencyMs: 5500.0
            )
        }

        let rows = mem.fetchCalibrationRecords()
        XCTAssertEqual(rows.count, 2)
        let calMap = Dictionary(uniqueKeysWithValues: rows.map {
            ("\($0.providerKind)|\($0.modelId)|\($0.roleSpecialty)", $0)
        })
        let sonScore = calMap["claude|claude-sonnet-4-5|coding"].map { ModelRouter.empiricalCalibrationScore($0) } ?? 0
        let groqScore = calMap["groq|llama-3.1-8b|coding"].map { ModelRouter.empiricalCalibrationScore($0) } ?? 0
        XCTAssertGreaterThan(sonScore, 30.0)
        XCTAssertLessThan(groqScore, 5.0)
    }

    func testZeroCacheBustSplitsDynamicTailOutOfSystemPrefix() {
        let sysA = """
        Statik Kimlik ve Ajan Rolü
        <!-- CACHE_BOUNDARY -->
        Oturum Blackboard ve AGENTS.md
        <!-- CACHE_BOUNDARY_DYNAMIC -->
        [SQLİTE HİBRİT HAFIZA] Tur 1 RAG parçası
        """
        let sysB = """
        Statik Kimlik ve Ajan Rolü
        <!-- CACHE_BOUNDARY -->
        Oturum Blackboard ve AGENTS.md
        <!-- CACHE_BOUNDARY_DYNAMIC -->
        [SQLİTE HİBRİT HAFIZA] Tur 2 tamamen farklı RAG ve kirli dosya sayısı
        """
        let oaiA = LLMClient.buildOpenAIResponsesPayload(
            model: "gpt-5",
            systemPrompt: sysA,
            messages: [ChatMessage(role: "user", content: "Düzenle")],
            temperature: 0.2,
            stream: true,
            includeReasoningParams: true,
            toolsJSON: nil
        )
        let oaiB = LLMClient.buildOpenAIResponsesPayload(
            model: "gpt-5",
            systemPrompt: sysB,
            messages: [ChatMessage(role: "user", content: "Düzenle")],
            temperature: 0.2,
            stream: true,
            includeReasoningParams: true,
            toolsJSON: nil
        )
        XCTAssertEqual(oaiA["instructions"] as? String, oaiB["instructions"] as? String)
        XCTAssertFalse((oaiA["instructions"] as? String ?? "").contains("Tur 1 RAG"))

        let gemA = LLMClient.buildGeminiPayload(
            model: "gemini-2.5-pro",
            systemPrompt: sysA,
            messages: [ChatMessage(role: "user", content: "Düzenle")],
            temperature: 0.2,
            includeReasoningParams: true,
            toolsJSON: nil
        )
        let gemB = LLMClient.buildGeminiPayload(
            model: "gemini-2.5-pro",
            systemPrompt: sysB,
            messages: [ChatMessage(role: "user", content: "Düzenle")],
            temperature: 0.2,
            includeReasoningParams: true,
            toolsJSON: nil
        )
        let sysInstA = ((gemA["systemInstruction"] as? [String: Any])?["parts"] as? [[String: Any]])?.first?["text"] as? String
        let sysInstB = ((gemB["systemInstruction"] as? [String: Any])?["parts"] as? [[String: Any]])?.first?["text"] as? String
        XCTAssertEqual(sysInstA, sysInstB)
        XCTAssertFalse((sysInstA ?? "").contains("Tur 1 RAG"))
    }

    func testAllHeavyDataAndRuntimeStoragePinnedToDATAFolder() {
        let dataDir = TestWorkspace.dataDirectory
        let dataURL = URL(fileURLWithPath: dataDir, isDirectory: true)
        let memPath = TestWorkspace.normalized(MemoryIndexService.defaultMemoryDatabaseURL().path)
        XCTAssertTrue(memPath.hasPrefix(dataURL.path + "/"), "memory.sqlite must default inside the workspace Data/ folder (\(dataDir)): \(memPath)")
        let expectedCorpus = dataURL.appendingPathComponent("corpus_knowledge.sqlite").path
        if FileManager.default.fileExists(atPath: expectedCorpus) {
            let corpusPath = MemoryIndexService.resolveCorpusDatabasePath(workspacePath: workspaceRoot())
            XCTAssertEqual(corpusPath.map(TestWorkspace.normalized), expectedCorpus)
        }
        let bridgePath = MemoryIndexService.resolveRetrievalBridgeScriptPath(workspacePath: workspaceRoot())
        XCTAssertEqual(bridgePath.map(TestWorkspace.normalized), dataURL.appendingPathComponent("retrieval_bridge.py").path)
    }

    func testRetrievalSidecarGracefulFallbackWithNeuralRerankedHelper() async throws {
        _ = try TestWorkspace.requireCorpus(workspacePath: workspaceRoot())
        let memURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase13-neural-fb-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: memURL) }
        let service = MemoryIndexService(databaseURL: memURL)
        let started = Date()
        let hits = await service.searchMemoryNeuralReranked(
            query: "Swift concurrency actor isolation",
            workspacePath: workspaceRoot(),
            limit: 4,
            endpoint: "http://127.0.0.1:59999",
            authToken: "unused"
        )
        XCTAssertFalse(hits.isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    func testFastModelsSkipHighReasoningEffortAndSlimNativePrompts() {
        let evren = APIProviderConfig(
            id: UUID(),
            name: "EVREN",
            kind: .evren,
            baseURL: "https://evren-llmapi.ssyz.org.tr/v1",
            apiKey: "evren_test",
            models: ["deepseek-v4.1-flash", "qwen3.8-flash-next", "glm-5.3"],
            defaultModel: "deepseek-v4.1-flash",
            isEnabled: true
        )
        XCTAssertFalse(LLMClient.usesEvrenReasoningParams(provider: evren, model: "deepseek-v4.1-flash"))
        XCTAssertFalse(LLMClient.usesEvrenReasoningParams(provider: evren, model: "qwen3.8-flash-next"))
        XCTAssertFalse(LLMClient.usesEvrenReasoningParams(provider: evren, model: "glm-5.3-fast"))
        XCTAssertTrue(LLMClient.usesEvrenReasoningParams(provider: evren, model: "deepseek-r1"))

        XCTAssertTrue(CognitiveOrchestrator.isLightweightConversationalPrompt("merhaba nasılsın"))
        XCTAssertFalse(CognitiveOrchestrator.isLightweightConversationalPrompt("Race condition çöz"))
        XCTAssertFalse(CognitiveOrchestrator.isLightweightConversationalPrompt("Sources/ClawOffice/Services/LLMClient.swift hatasını düzelt"))

        let slimAddendum = PowerShellTools.buildToolPromptAddendum(
            allowWrites: true,
            agentNames: ["Atlas"],
            usesNativeAntigravityTools: false,
            connectorSummary: "",
            usesNativeJSONTools: true
        )
        let fullAddendum = PowerShellTools.buildToolPromptAddendum(
            allowWrites: true,
            agentNames: ["Atlas"],
            usesNativeAntigravityTools: false,
            connectorSummary: "",
            usesNativeJSONTools: false
        )
        XCTAssertLessThan(slimAddendum.count, 850)
        XCTAssertGreaterThan(fullAddendum.count, 2500)
        let configPath = TestWorkspace.normalized(ConfigStore.shared.configPath)
        let runtimeDir = URL(fileURLWithPath: TestWorkspace.dataDirectory, isDirectory: true).appendingPathComponent("runtime", isDirectory: true).path
        XCTAssertTrue(configPath.hasPrefix(runtimeDir + "/"), "config must live in the workspace Data/runtime folder: \(configPath)")
    }

    @MainActor
    func testNativeComposerHeightAndAmbientPeerNonOverlap() {
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
        tv.font = NSFont.systemFont(ofSize: 12.5)
        tv.textContainerInset = NSSize(width: 0, height: 2)
        tv.textContainer?.lineFragmentPadding = 4
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: 250, height: CGFloat.greatestFiniteMagnitude)

        tv.string = "Merhaba"
        let shortH = MacChatComposerTextView.computeContentHeight(for: tv, minHeight: 24, maxHeight: 118)
        XCTAssertGreaterThanOrEqual(shortH, 24)
        XCTAssertLessThanOrEqual(shortH, 32)

        tv.string = "Türkçe ğüşiöç İı sarmalama kontrolü: dar sağ panelde otomatik satır yüksekliği artmalı\nİkinci satır"
        let multiH = MacChatComposerTextView.computeContentHeight(for: tv, minHeight: 24, maxHeight: 118)
        XCTAssertGreaterThan(multiH, shortH + 20)
        XCTAssertLessThanOrEqual(multiH, 118)

        let atlasDesk = Point2D(x: 0.50, y: 0.16)
        let visitSpot = OfficeEngine.ambientVisitSpot(forPeerDesk: atlasDesk)
        let dx = visitSpot.x - atlasDesk.x
        let dy = visitSpot.y - atlasDesk.y
        let dist = sqrt(dx * dx + dy * dy)
        XCTAssertGreaterThanOrEqual(dist, 0.12)
        XCTAssertGreaterThanOrEqual(visitSpot.y, 0.27)
    }

    func testCorpusEvalCalibrationsSeedAndLocalOverride() throws {
        let ws = workspaceRoot()
        _ = try TestWorkspace.requireCorpus(workspacePath: ws)
        let memURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase13-cal-merge-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: memURL) }
        let mem = MemoryIndexService(databaseURL: memURL)

        let seeded = mem.fetchCalibrationRecords(limit: 50, workspacePath: ws)
        XCTAssertGreaterThanOrEqual(seeded.count, 8, "run_eval.py sonrası corpus eval_calibrations en az 8 önsel kayıt içermeli")

        mem.recordCalibrationObservation(
            providerKind: "claude",
            modelId: "claude-sonnet-4-5",
            roleSpecialty: "coding",
            passed: false,
            toolValid: false,
            cacheHitRate: 0.10,
            latencyMs: 9999
        )
        let merged = mem.fetchCalibrationRecords(limit: 50, workspacePath: ws)
        let overridden = merged.first {
            $0.providerKind == "claude" && $0.modelId == "claude-sonnet-4-5" && $0.roleSpecialty == "coding"
        }
        XCTAssertEqual(overridden?.sampleCount, 1)
        XCTAssertLessThan(overridden?.passAt1 ?? 1.0, 0.1)
    }
}
