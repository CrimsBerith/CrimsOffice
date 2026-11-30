import Accelerate
import CryptoKit
import Foundation
import NaturalLanguage
import SQLite3

struct MemorySearchHit: Identifiable, Hashable, Sendable {
    let id: String
    let source: String // "memory", "corpus", "recipe"
    let agentName: String
    let role: String
    let snippet: String
    let score: Double
    let timestamp: Date
}

struct BugRecipeRecord: Identifiable, Hashable, Sendable {
    let id: Int64
    let pattern: String
    let rootCause: String
    let fixRecipe: String
    let language: String
    let verificationCmd: String
    let verified: Bool
    let hitCount: Int
}

struct MemoryDatabaseStats: Sendable {
    let messageCount: Int
    let bugRecipeCount: Int
    let corpusChunkCount: Int
    let corpusRecipeCount: Int
    let dbSizeBytes: Int64
}

struct EvalCalibrationRecord: Codable, Hashable, Sendable {
    let providerKind: String
    let modelId: String
    let roleSpecialty: String
    var passAt1: Double
    var toolValidity: Double
    var cacheHitRate: Double
    var ewmaLatencyMs: Double
    var sampleCount: Int
    var updatedAt: String
}

/// Persistent SQLite WAL + FTS5 + Accelerate vDSP (Turkish 384-dim trigram TF-IDF) + NLEmbedding(.english) + RRF hybrid memory engine.
final class MemoryIndexService: @unchecked Sendable {
    static let shared: MemoryIndexService = {
        if NSClassFromString("XCTestCase") != nil {
            let isoURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("CrimsOfficeXCTestShared-\(ProcessInfo.processInfo.processIdentifier).sqlite")
            return MemoryIndexService(databaseURL: isoURL)
        }
        return MemoryIndexService()
    }()

    private final class WarmupThrottle: @unchecked Sendable {
        let lock = NSLock()
        var lastTriggeredAt: Date = .distantPast
    }

    static let trigramDim = 384
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let englishEmbedder: NLEmbedding? = NLEmbedding.sentenceEmbedding(for: .english)
    private static let warmupThrottle = WarmupThrottle()

    private let dbURL: URL
    private let queue = DispatchQueue(label: "com.clawoffice.memoryindex.sqlite", qos: .utility)
    private var db: OpaquePointer?

    static func resolveDataRuntimeDirectory() -> URL? {
        let fm = FileManager.default
        let dataCandidates = [
            ProcessInfo.processInfo.environment["CORPUS_DATA_DIR"],
            URL(fileURLWithPath: AppConfig.detectDefaultWorkspacePath()).appendingPathComponent("Data").path,
            "/Volumes/DATA/Builds/ClawOffice/Data"
        ].compactMap { $0 }

        for dir in dataCandidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue, fm.isWritableFile(atPath: dir) {
                let runtimeDir = URL(fileURLWithPath: dir).appendingPathComponent("runtime", isDirectory: true)
                try? fm.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
                return runtimeDir
            }
        }
        return nil
    }

    static func defaultMemoryDatabaseURL() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let legacyURL = appSupport.appendingPathComponent("CrimsOffice/memory.sqlite")

        if let runtimeDir = resolveDataRuntimeDirectory() {
            let target = runtimeDir.appendingPathComponent("memory.sqlite")
            if !fm.fileExists(atPath: target.path), fm.fileExists(atPath: legacyURL.path) {
                try? fm.copyItem(at: legacyURL, to: target)
                for ext in ["-wal", "-shm"] {
                    let legacySide = URL(fileURLWithPath: legacyURL.path + ext)
                    let targetSide = URL(fileURLWithPath: target.path + ext)
                    if fm.fileExists(atPath: legacySide.path) && !fm.fileExists(atPath: targetSide.path) {
                        try? fm.copyItem(at: legacySide, to: targetSide)
                    }
                }
            }
            return target
        }
        return legacyURL
    }

    init(databaseURL: URL? = nil) {
        self.dbURL = databaseURL ?? Self.defaultMemoryDatabaseURL()
        queue.sync {
            openAndMigrateLocked()
        }
    }

    deinit {
        if let handle = db {
            sqlite3_close_v2(handle)
        }
    }

    // MARK: - Normalization & Vectorization

    static func normalizeTurkish(_ raw: String) -> String {
        raw.replacingOccurrences(of: "I", with: "ı")
            .replacingOccurrences(of: "İ", with: "i")
            .lowercased(with: Locale(identifier: "tr_TR"))
    }

    static func computeTrigramVector(_ raw: String) -> [Float] {
        var vec = [Float](repeating: 0, count: trigramDim)
        let norm = normalizeTurkish(raw)
        let tokens = norm.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        var counts: [UInt64: Float] = [:]
        counts.reserveCapacity(min(256, tokens.count * 4))

        func fnv1a64(_ s: Substring) -> UInt64 {
            var h: UInt64 = 14695981039346656037
            for b in s.utf8 {
                h ^= UInt64(b)
                h &*= 1099511628211
            }
            return h
        }

        for tok in tokens {
            let padded = "^\(tok)$"
            let chars = Array(padded)
            if chars.count <= 3 {
                let h = fnv1a64(padded[padded.startIndex..<padded.endIndex])
                counts[h, default: 0] += 1
            } else {
                for i in 0...(chars.count - 3) {
                    let gram = String(chars[i..<(i + 3)])
                    let h = fnv1a64(gram[gram.startIndex..<gram.endIndex])
                    counts[h, default: 0] += 1
                }
            }
        }

        for (h, tf) in counts {
            let bucket = Int(h % UInt64(trigramDim))
            let sign: Float = ((h >> 8) & 1) == 0 ? 1.0 : -1.0
            vec[bucket] += sign * (1.0 + log1pf(tf))
        }
        return l2Normalize(vec)
    }

    static func computeEnglishVector(_ raw: String) -> [Float]? {
        guard let embedder = englishEmbedder else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let rawVec = embedder.vector(for: String(clean.prefix(400))) else {
            return nil
        }
        return l2Normalize(rawVec.map { Float($0) })
    }

    static func l2Normalize(_ input: [Float]) -> [Float] {
        guard !input.isEmpty else { return input }
        var sumSq: Float = 0
        vDSP_svesq(input, 1, &sumSq, vDSP_Length(input.count))
        let norm = sqrtf(sumSq)
        guard norm > 1e-6 else { return input }
        var divisor = norm
        var out = [Float](repeating: 0, count: input.count)
        vDSP_vsdiv(input, 1, &divisor, &out, 1, vDSP_Length(input.count))
        return out
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(n))
        return dot
    }

    // MARK: - Indexing API (Always Redacted via SecretRedactor)

    func indexMessage(
        id: UUID,
        agentId: UUID,
        agentName: String,
        role: String,
        content: String,
        reasoning: String = "",
        modelUsed: String? = nil,
        createdAt: Date = Date(),
        toolCalls: [ToolCallRecord] = [],
        knownSecrets: [String] = [],
        isCompacted: Bool = false
    ) {
        let cleanContent = SecretRedactor.redact(content, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanReasoning = SecretRedactor.redact(reasoning, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanContent.isEmpty || !cleanReasoning.isEmpty else { return }

        let redactedTools = toolCalls.map { tc in
            ToolCallRecord(
                id: tc.id,
                name: tc.name,
                argument: SecretRedactor.redact(tc.argument, knownSecrets: knownSecrets),
                output: SecretRedactor.redact(tc.output, knownSecrets: knownSecrets),
                succeeded: tc.succeeded
            )
        }
        let toolsJSON: String
        if let d = try? JSONEncoder().encode(redactedTools), let s = String(data: d, encoding: .utf8) {
            toolsJSON = s
        } else {
            toolsJSON = "[]"
        }

        let searchable = [cleanContent, cleanReasoning, redactedTools.map { "\($0.name) \($0.argument)" }.joined(separator: " ")]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let triVec = Self.computeTrigramVector(searchable)
        let enVec = Self.computeEnglishVector(cleanContent)

        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO messages(id, agent_id, agent_name, role, content, reasoning, model_used, created_at, tool_calls_json, is_compacted)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                content = excluded.content,
                reasoning = excluded.reasoning,
                model_used = excluded.model_used,
                tool_calls_json = excluded.tool_calls_json,
                is_compacted = excluded.is_compacted;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, agentId.uuidString, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, agentName, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, role, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 5, cleanContent, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 6, cleanReasoning, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 7, modelUsed ?? "", -1, Self.sqliteTransient)
                sqlite3_bind_double(stmt, 8, createdAt.timeIntervalSince1970)
                sqlite3_bind_text(stmt, 9, toolsJSON, -1, Self.sqliteTransient)
                sqlite3_bind_int(stmt, 10, isCompacted ? 1 : 0)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)

            let vSql = """
            INSERT INTO msg_vectors(msg_id, trigram_vec, en_vec)
            VALUES(?, ?, ?)
            ON CONFLICT(msg_id) DO UPDATE SET
                trigram_vec = excluded.trigram_vec,
                en_vec = excluded.en_vec;
            """
            var vStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, vSql, -1, &vStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(vStmt, 1, id.uuidString, -1, Self.sqliteTransient)
                let triData = Self.encodeFloatArray(triVec)
                _ = triData.withUnsafeBytes { ptr in
                    sqlite3_bind_blob(vStmt, 2, ptr.baseAddress, Int32(triData.count), Self.sqliteTransient)
                }
                if let enVec {
                    let enData = Self.encodeFloatArray(enVec)
                    _ = enData.withUnsafeBytes { ptr in
                        sqlite3_bind_blob(vStmt, 3, ptr.baseAddress, Int32(enData.count), Self.sqliteTransient)
                    }
                } else {
                    sqlite3_bind_null(vStmt, 3)
                }
                sqlite3_step(vStmt)
            }
            sqlite3_finalize(vStmt)
        }
    }

    /// Loads archived/compacted messages older than in-memory chat history (`+25` pagination for AgentInspectorView).
    func loadArchivedMessagesPage(
        forAgentId agentId: UUID,
        excludingIds: Set<UUID>,
        limit: Int = 25
    ) -> (messages: [ChatMessage], remainingCount: Int) {
        let cap = max(1, min(100, limit))
        let excludedLower = Set(excludingIds.map { $0.uuidString.lowercased() })
        return queue.sync {
            guard let db else { return ([], 0) }
            let sql = """
            SELECT id, role, content, reasoning, model_used, created_at, tool_calls_json
            FROM messages
            WHERE LOWER(agent_id) = ?
            ORDER BY created_at DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                return ([], 0)
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, agentId.uuidString.lowercased(), -1, Self.sqliteTransient)

            let dec = JSONDecoder()
            var pageDescending: [ChatMessage] = []
            var totalExcludedMisses = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                let idStr = columnText(stmt, 0)
                guard !excludedLower.contains(idStr.lowercased()) else { continue }
                totalExcludedMisses += 1
                guard pageDescending.count < cap else { continue }

                let msgId = UUID(uuidString: idStr) ?? UUID()
                let role = columnText(stmt, 1)
                let content = columnText(stmt, 2)
                let reasoningRaw = columnText(stmt, 3)
                let modelRaw = columnText(stmt, 4)
                let ts = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
                let toolsRaw = columnText(stmt, 6)
                let decodedTools: [ToolCallRecord] = {
                    guard let data = toolsRaw.data(using: .utf8),
                          let parsed = try? dec.decode([ToolCallRecord].self, from: data) else {
                        return []
                    }
                    return parsed
                }()
                pageDescending.append(ChatMessage(
                    id: msgId,
                    role: role,
                    content: content,
                    reasoning: reasoningRaw.isEmpty ? nil : reasoningRaw,
                    timestamp: ts,
                    modelUsed: modelRaw.isEmpty ? nil : modelRaw,
                    toolCalls: decodedTools
                ))
            }
            let remaining = max(0, totalExcludedMisses - pageDescending.count)
            return (pageDescending.reversed(), remaining)
        }
    }

    func countArchivedMessages(forAgentId agentId: UUID, excludingIds: Set<UUID>) -> Int {
        let excludedLower = Set(excludingIds.map { $0.uuidString.lowercased() })
        return queue.sync {
            guard let db else { return 0 }
            let sql = "SELECT id FROM messages WHERE LOWER(agent_id) = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, agentId.uuidString.lowercased(), -1, Self.sqliteTransient)
            var count = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                let idStr = columnText(stmt, 0).lowercased()
                if !excludedLower.contains(idStr) {
                    count += 1
                }
            }
            return count
        }
    }

    func saveVerifiedBugRecipe(
        pattern: String,
        rootCause: String,
        fixRecipe: String,
        language: String = "swift",
        verificationCmd: String = "swift test",
        verified: Bool = true,
        knownSecrets: [String] = []
    ) {
        let cleanPat = SecretRedactor.redact(pattern, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRoot = SecretRedactor.redact(rootCause, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFix = SecretRedactor.redact(fixRecipe, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPat.isEmpty, !cleanFix.isEmpty else { return }

        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO bug_recipes(pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count, created_at)
            VALUES(?, ?, ?, ?, ?, ?, 0, ?)
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, String(cleanPat.prefix(240)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, String(cleanRoot.prefix(600)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, String(cleanFix.prefix(1000)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, language, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 5, verificationCmd, -1, Self.sqliteTransient)
                sqlite3_bind_int(stmt, 6, verified ? 1 : 0)
                sqlite3_bind_double(stmt, 7, Date().timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func fetchBugRecipes(verifiedOnly: Bool = true, limit: Int = 25) -> [BugRecipeRecord] {
        queue.sync {
            guard let db else { return [] }
            let sql = verifiedOnly
                ? "SELECT id, pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count FROM bug_recipes WHERE verified = 1 ORDER BY id DESC LIMIT ?"
                : "SELECT id, pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count FROM bug_recipes ORDER BY id DESC LIMIT ?"
            var stmt: OpaquePointer?
            var out: [BugRecipeRecord] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(BugRecipeRecord(
                        id: sqlite3_column_int64(stmt, 0),
                        pattern: columnText(stmt, 1),
                        rootCause: columnText(stmt, 2),
                        fixRecipe: columnText(stmt, 3),
                        language: columnText(stmt, 4),
                        verificationCmd: columnText(stmt, 5),
                        verified: sqlite3_column_int(stmt, 6) == 1,
                        hitCount: Int(sqlite3_column_int(stmt, 7))
                    ))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    // MARK: - Hybrid RRF Search (FTS5 + Accelerate Trigram vDSP + NLEmbedding.english + External Corpus)

    func searchMemory(query: String, agentId: UUID? = nil, workspacePath: String? = nil, limit: Int = 8) -> [MemorySearchHit] {
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else { return [] }

        let qTri = Self.computeTrigramVector(cleanQuery)
        let qDense = Self.computeDenseQueryVector(cleanQuery)
        let qEn = Self.computeEnglishVector(cleanQuery)
        let ftsExpr = Self.safeFTSQueryExpression(from: cleanQuery)

        var rrfScores: [String: Double] = [:]
        var hitMeta: [String: MemorySearchHit] = [:]

        func addRank(id: String, rank: Int, hit: MemorySearchHit) {
            let delta = 1.0 / Double(60 + rank)
            rrfScores[id, default: 0] += delta
            if hitMeta[id] == nil {
                hitMeta[id] = hit
            }
        }

        queue.sync {
            guard let db else { return }

            // 1. FTS5 BM25 rank over persistent messages
            if !ftsExpr.isEmpty {
                let sql = agentId != nil
                    ? "SELECT m.id, m.agent_name, m.role, m.content, m.created_at FROM messages_fts f JOIN messages m ON m.rowid = f.rowid WHERE messages_fts MATCH ? AND m.agent_id = ? ORDER BY bm25(messages_fts) LIMIT 20"
                    : "SELECT m.id, m.agent_name, m.role, m.content, m.created_at FROM messages_fts f JOIN messages m ON m.rowid = f.rowid WHERE messages_fts MATCH ? ORDER BY bm25(messages_fts) LIMIT 20"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, ftsExpr, -1, Self.sqliteTransient)
                    if let agentId {
                        sqlite3_bind_text(stmt, 2, agentId.uuidString, -1, Self.sqliteTransient)
                    }
                    var rank = 0
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let id = "mem:" + columnText(stmt, 0)
                        let aName = columnText(stmt, 1)
                        let role = columnText(stmt, 2)
                        let body = columnText(stmt, 3)
                        let ts = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                        addRank(id: id, rank: rank, hit: MemorySearchHit(
                            id: id, source: "memory", agentName: aName, role: role,
                            snippet: String(body.prefix(360)), score: 0, timestamp: ts
                        ))
                        rank += 1
                    }
                }
                sqlite3_finalize(stmt)
            }

            // 2 & 3. vDSP 384-dim Turkish trigram & NLEmbedding(.english) cosine scoring over recent 400 rows
            let vecSQL = agentId != nil
                ? "SELECT m.id, m.agent_name, m.role, m.content, m.created_at, v.trigram_vec, v.en_vec FROM messages m JOIN msg_vectors v ON m.id = v.msg_id WHERE m.agent_id = ? ORDER BY m.created_at DESC LIMIT 400"
                : "SELECT m.id, m.agent_name, m.role, m.content, m.created_at, v.trigram_vec, v.en_vec FROM messages m JOIN msg_vectors v ON m.id = v.msg_id ORDER BY m.created_at DESC LIMIT 400"
            var triScored: [(hit: MemorySearchHit, sim: Float)] = []
            var enScored: [(hit: MemorySearchHit, sim: Float)] = []
            var vStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, vecSQL, -1, &vStmt, nil) == SQLITE_OK {
                if let agentId {
                    sqlite3_bind_text(vStmt, 1, agentId.uuidString, -1, Self.sqliteTransient)
                }
                while sqlite3_step(vStmt) == SQLITE_ROW {
                    let msgId = "mem:" + columnText(vStmt, 0)
                    let aName = columnText(vStmt, 1)
                    let role = columnText(vStmt, 2)
                    let body = columnText(vStmt, 3)
                    let ts = Date(timeIntervalSince1970: sqlite3_column_double(vStmt, 4))
                    let hit = MemorySearchHit(
                        id: msgId, source: "memory", agentName: aName, role: role,
                        snippet: String(body.prefix(360)), score: 0, timestamp: ts
                    )
                    if let triArr = Self.readFloatBlob(vStmt, column: 5) {
                        let sim = Self.cosineSimilarity(qTri, triArr)
                        if sim >= 0.08 { triScored.append((hit, sim)) }
                    }
                    if let qEn, let enArr = Self.readFloatBlob(vStmt, column: 6) {
                        let sim = Self.cosineSimilarity(qEn, enArr)
                        if sim >= 0.25 { enScored.append((hit, sim)) }
                    }
                }
            }
            sqlite3_finalize(vStmt)

            for (rank, entry) in triScored.sorted(by: { $0.sim > $1.sim }).prefix(20).enumerated() {
                addRank(id: entry.hit.id, rank: rank, hit: entry.hit)
            }
            for (rank, entry) in enScored.sorted(by: { $0.sim > $1.sim }).prefix(20).enumerated() {
                addRank(id: entry.hit.id, rank: rank, hit: entry.hit)
            }

            // 4. Verified Bug Recipes matching pattern/root cause/fix
            let rSql = "SELECT id, pattern, fix_recipe, language, created_at FROM bug_recipes WHERE verified = 1 ORDER BY id DESC LIMIT 60"
            var rStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, rSql, -1, &rStmt, nil) == SQLITE_OK {
                var rList: [(hit: MemorySearchHit, sim: Float)] = []
                while sqlite3_step(rStmt) == SQLITE_ROW {
                    let rid = "recipe:\(sqlite3_column_int64(rStmt, 0))"
                    let pat = columnText(rStmt, 1)
                    let fix = columnText(rStmt, 2)
                    let lang = columnText(rStmt, 3)
                    let ts = Date(timeIntervalSince1970: sqlite3_column_double(rStmt, 4))
                    let sim = Self.cosineSimilarity(qTri, Self.computeTrigramVector("\(pat) \(fix)"))
                    if sim >= 0.12 {
                        rList.append((MemorySearchHit(
                            id: rid, source: "recipe", agentName: "BugRecipe(\(lang))", role: "recipe",
                            snippet: "Hata: \(pat) → Çözüm: \(fix)", score: 0, timestamp: ts
                        ), sim))
                    }
                }
                for (rank, item) in rList.sorted(by: { $0.sim > $1.sim }).prefix(5).enumerated() {
                    addRank(id: item.hit.id, rank: rank, hit: item.hit)
                }
            }
            sqlite3_finalize(rStmt)
        }

        // 5. External curated corpus_knowledge.sqlite 3-signal RRF (FTS5 + vDSP Trigram + Dense Float16) + recipes
        if let corpusPath = Self.resolveCorpusDatabasePath(workspacePath: workspacePath) {
            for (rank, cHit) in queryExternalCorpus(at: corpusPath, ftsQuery: ftsExpr, trigramQuery: qTri, denseQuery: qDense, limit: 6).enumerated() {
                addRank(id: cHit.id, rank: rank, hit: cHit)
            }
        }

        let sorted = rrfScores
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .compactMap { id, score -> MemorySearchHit? in
                guard let m = hitMeta[id] else { return nil }
                return MemorySearchHit(
                    id: m.id, source: m.source, agentName: m.agentName, role: m.role,
                    snippet: m.snippet, score: score, timestamp: m.timestamp
                )
            }
        return Array(sorted)
    }

    func assembleHybridPromptContext(query: String, agentId: UUID, workspacePath: String?, maxChars: Int = 1500) -> String {
        let hits = searchMemory(query: query, agentId: nil, workspacePath: workspacePath, limit: 5)
        return formatHybridHits(hits, maxChars: maxChars)
    }

    /// Runs local SQLite (<10ms) first, then optionally applies local `retrieval_bridge.py` Qwen3-Reranker when warm (non-blocking 220ms budget).
    func assembleHybridPromptContextAsync(
        query: String,
        agentId: UUID,
        workspacePath: String?,
        maxChars: Int = 1500
    ) async -> String {
        let hits = await searchMemoryNeuralReranked(
            query: query,
            agentId: nil,
            workspacePath: workspacePath,
            limit: 5,
            authToken: SwarmsRuntimeService.loadOrCreateAuthToken()
        )
        return formatHybridHits(hits, maxChars: maxChars)
    }

    func searchMemoryNeuralReranked(
        query: String,
        agentId: UUID? = nil,
        workspacePath: String? = nil,
        limit: Int = 8,
        endpoint: String = "http://127.0.0.1:8766",
        authToken: String? = nil
    ) async -> [MemorySearchHit] {
        let poolLimit = max(12, limit * 3)
        let localHits = searchMemory(query: query, agentId: agentId, workspacePath: workspacePath, limit: poolLimit)
        guard localHits.count > 1 else { return Array(localHits.prefix(limit)) }
        // Only invoke neural reranker if weights are already hot in MPS VRAM (`status == "ready"`);
        // if `warming`, fire a single non-blocking background `/warmup` so Turn 2+ uses Qwen3 neural reranking with 0ms Turn-1 stall.
        guard let st = await Self.fetchRetrievalSidecarStatus(endpoint: endpoint) else {
            return Array(localHits.prefix(limit))
        }
        guard st.status == "ready" else {
            Self.triggerRetrievalWarmupAsync(
                endpoint: endpoint,
                authToken: authToken ?? SwarmsRuntimeService.loadOrCreateAuthToken()
            )
            return Array(localHits.prefix(limit))
        }
        let docs = localHits.map { String($0.snippet.prefix(500)) }
        guard let rerankedIndices = await Self.queryRetrievalSidecarIfReachable(
            endpoint: endpoint,
            query: query,
            documents: docs,
            authToken: authToken
        ), !rerankedIndices.isEmpty else {
            return Array(localHits.prefix(limit))
        }
        var seen: Set<Int> = []
        var reordered: [MemorySearchHit] = []
        for idx in rerankedIndices where idx >= 0 && idx < localHits.count && seen.insert(idx).inserted {
            reordered.append(localHits[idx])
        }
        for (idx, h) in localHits.enumerated() where seen.insert(idx).inserted {
            reordered.append(h)
        }
        return Array(reordered.prefix(limit))
    }

    private func formatHybridHits(_ hits: [MemorySearchHit], maxChars: Int) -> String {
        guard !hits.isEmpty else { return "" }
        var lines: [String] = []
        var used = 0
        for h in hits {
            let tag: String
            switch h.source {
            case "recipe": tag = "[Doğrulanmış Hata Reçetesi]"
            case "corpus": tag = "[Küratörlü Bilgi Corpus]"
            default: tag = "[\(h.agentName) Geçmiş Hafıza]"
            }
            let snippet = String(h.snippet.replacingOccurrences(of: "\n", with: " ").prefix(280))
            let row = "- \(tag) \(snippet)"
            if used + row.count > maxChars { break }
            lines.append(row)
            used += row.count
        }
        return lines.joined(separator: "\n")
    }

    func stats(workspacePath: String? = nil) -> MemoryDatabaseStats {
        let localCounts: (msgs: Int, recipes: Int, size: Int64) = queue.sync {
            guard let db else { return (0, 0, 0) }
            let mc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM messages")
            let rc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM bug_recipes WHERE verified = 1")
            let attrs = try? FileManager.default.attributesOfItem(atPath: dbURL.path)
            let sz = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            return (mc, rc, sz)
        }
        var corpusChunks = 0
        var corpusRecipes = 0
        if let corpusPath = Self.resolveCorpusDatabasePath(workspacePath: workspacePath),
           let cdb = Self.openReadOnlyDatabase(at: corpusPath) {
            corpusChunks = singleIntQuery(db: cdb, sql: "SELECT COUNT(*) FROM chunks")
            corpusRecipes = singleIntQuery(db: cdb, sql: "SELECT COUNT(*) FROM bug_recipes WHERE verified = 1")
            sqlite3_close_v2(cdb)
        }
        return MemoryDatabaseStats(
            messageCount: localCounts.msgs,
            bugRecipeCount: localCounts.recipes,
            corpusChunkCount: corpusChunks,
            corpusRecipeCount: corpusRecipes,
            dbSizeBytes: localCounts.size
        )
    }

    // MARK: - Private SQLite Helpers

    private func openAndMigrateLocked() {
        let fm = FileManager.default
        let dir = dbURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let handle else {
            return
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbURL.path)
        self.db = handle
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=4000;", nil, nil, nil)

        let schema = """
        CREATE TABLE IF NOT EXISTS messages (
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
        CREATE INDEX IF NOT EXISTS idx_messages_agent_time ON messages(agent_id, created_at DESC);
        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
            content, reasoning,
            content='messages',
            content_rowid='rowid',
            tokenize='unicode61 remove_diacritics 0'
        );
        CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
            INSERT INTO messages_fts(rowid, content, reasoning) VALUES (new.rowid, new.content, new.reasoning);
        END;
        CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
            INSERT INTO messages_fts(messages_fts, rowid, content, reasoning) VALUES('delete', old.rowid, old.content, old.reasoning);
        END;
        CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE ON messages BEGIN
            INSERT INTO messages_fts(messages_fts, rowid, content, reasoning) VALUES('delete', old.rowid, old.content, old.reasoning);
            INSERT INTO messages_fts(rowid, content, reasoning) VALUES (new.rowid, new.content, new.reasoning);
        END;
        CREATE TABLE IF NOT EXISTS msg_vectors (
            msg_id TEXT PRIMARY KEY,
            trigram_vec BLOB NOT NULL,
            en_vec BLOB
        );
        CREATE TABLE IF NOT EXISTS bug_recipes (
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
        CREATE TABLE IF NOT EXISTS archived_observations (
            id TEXT PRIMARY KEY,
            tool_name TEXT NOT NULL,
            char_count INTEGER NOT NULL,
            content TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS eval_calibrations (
            provider_kind TEXT NOT NULL,
            model_id TEXT NOT NULL,
            role_specialty TEXT NOT NULL,
            pass_at_1 REAL NOT NULL,
            tool_validity REAL NOT NULL,
            cache_hit_rate REAL NOT NULL,
            ewma_latency_ms REAL NOT NULL,
            sample_count INTEGER NOT NULL DEFAULT 1,
            updated_at TEXT NOT NULL,
            PRIMARY KEY (provider_kind, model_id, role_specialty)
        );
        """
        sqlite3_exec(handle, schema, nil, nil, nil)
    }

    func recordCalibrationObservation(
        providerKind: String,
        modelId: String,
        roleSpecialty: String,
        passed: Bool,
        toolValid: Bool,
        cacheHitRate: Double,
        latencyMs: Double
    ) {
        let pk = providerKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mid = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let role = roleSpecialty.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pk.isEmpty, !mid.isEmpty, !role.isEmpty else { return }

        queue.sync {
            guard let db else { return }
            let fetchSQL = "SELECT pass_at_1, tool_validity, cache_hit_rate, ewma_latency_ms, sample_count FROM eval_calibrations WHERE provider_kind = ? AND model_id = ? AND role_specialty = ? LIMIT 1;"
            var fStmt: OpaquePointer?
            var prevPass = passed ? 1.0 : 0.0
            var prevTool = toolValid ? 1.0 : 0.0
            var prevCache = cacheHitRate
            var prevLat = max(1.0, latencyMs)
            var count = 0
            if sqlite3_prepare_v2(db, fetchSQL, -1, &fStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(fStmt, 1, pk, -1, Self.sqliteTransient)
                sqlite3_bind_text(fStmt, 2, mid, -1, Self.sqliteTransient)
                sqlite3_bind_text(fStmt, 3, role, -1, Self.sqliteTransient)
                if sqlite3_step(fStmt) == SQLITE_ROW {
                    prevPass = sqlite3_column_double(fStmt, 0)
                    prevTool = sqlite3_column_double(fStmt, 1)
                    prevCache = sqlite3_column_double(fStmt, 2)
                    prevLat = sqlite3_column_double(fStmt, 3)
                    count = Int(sqlite3_column_int(fStmt, 4))
                }
            }
            sqlite3_finalize(fStmt)

            let nextPass = count == 0 ? (passed ? 1.0 : 0.0) : (0.25 * (passed ? 1.0 : 0.0) + 0.75 * prevPass)
            let nextTool = count == 0 ? (toolValid ? 1.0 : 0.0) : (0.25 * (toolValid ? 1.0 : 0.0) + 0.75 * prevTool)
            let nextCache = count == 0 ? max(0.0, min(1.0, cacheHitRate)) : (0.25 * max(0.0, min(1.0, cacheHitRate)) + 0.75 * prevCache)
            let nextLat = count == 0 ? max(1.0, latencyMs) : (0.25 * max(1.0, latencyMs) + 0.75 * prevLat)
            let isoNow = ISO8601DateFormatter().string(from: Date())

            let upSQL = """
            INSERT INTO eval_calibrations(provider_kind, model_id, role_specialty, pass_at_1, tool_validity, cache_hit_rate, ewma_latency_ms, sample_count, updated_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(provider_kind, model_id, role_specialty) DO UPDATE SET
                pass_at_1 = excluded.pass_at_1,
                tool_validity = excluded.tool_validity,
                cache_hit_rate = excluded.cache_hit_rate,
                ewma_latency_ms = excluded.ewma_latency_ms,
                sample_count = excluded.sample_count,
                updated_at = excluded.updated_at;
            """
            var uStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, upSQL, -1, &uStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(uStmt, 1, pk, -1, Self.sqliteTransient)
                sqlite3_bind_text(uStmt, 2, mid, -1, Self.sqliteTransient)
                sqlite3_bind_text(uStmt, 3, role, -1, Self.sqliteTransient)
                sqlite3_bind_double(uStmt, 4, nextPass)
                sqlite3_bind_double(uStmt, 5, nextTool)
                sqlite3_bind_double(uStmt, 6, nextCache)
                sqlite3_bind_double(uStmt, 7, nextLat)
                sqlite3_bind_int(uStmt, 8, Int32(count + 1))
                sqlite3_bind_text(uStmt, 9, isoNow, -1, Self.sqliteTransient)
                sqlite3_step(uStmt)
            }
            sqlite3_finalize(uStmt)
        }
    }

    func fetchCalibrationRecords(limit: Int = 200, workspacePath: String? = nil) -> [EvalCalibrationRecord] {
        var out: [EvalCalibrationRecord] = queue.sync {
            guard let db else { return [] }
            let sql = "SELECT provider_kind, model_id, role_specialty, pass_at_1, tool_validity, cache_hit_rate, ewma_latency_ms, sample_count, updated_at FROM eval_calibrations ORDER BY sample_count DESC LIMIT ?;"
            var stmt: OpaquePointer?
            var localRows: [EvalCalibrationRecord] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    localRows.append(EvalCalibrationRecord(
                        providerKind: columnText(stmt, 0),
                        modelId: columnText(stmt, 1),
                        roleSpecialty: columnText(stmt, 2),
                        passAt1: sqlite3_column_double(stmt, 3),
                        toolValidity: sqlite3_column_double(stmt, 4),
                        cacheHitRate: sqlite3_column_double(stmt, 5),
                        ewmaLatencyMs: sqlite3_column_double(stmt, 6),
                        sampleCount: Int(sqlite3_column_int(stmt, 7)),
                        updatedAt: columnText(stmt, 8)
                    ))
                }
            }
            sqlite3_finalize(stmt)
            return localRows
        }
        var seen = Set(out.map { "\($0.providerKind.lowercased())|\($0.modelId.lowercased())|\($0.roleSpecialty)" })
        if out.count < limit,
           let workspacePath, !workspacePath.isEmpty,
           let corpusPath = Self.resolveCorpusDatabasePath(workspacePath: workspacePath),
           let cdb = Self.openReadOnlyDatabase(at: corpusPath) {
            defer { sqlite3_close_v2(cdb) }
            let cSql = "SELECT provider_kind, model_id, role_specialty, pass_at_1, tool_validity, cache_hit_rate, ewma_latency_ms, sample_count, updated_at FROM eval_calibrations ORDER BY sample_count DESC LIMIT ?;"
            var cStmt: OpaquePointer?
            if sqlite3_prepare_v2(cdb, cSql, -1, &cStmt, nil) == SQLITE_OK {
                sqlite3_bind_int(cStmt, 1, Int32(limit))
                while sqlite3_step(cStmt) == SQLITE_ROW && out.count < limit {
                    let pk = columnText(cStmt, 0)
                    let mid = columnText(cStmt, 1)
                    let role = columnText(cStmt, 2)
                    let key = "\(pk.lowercased())|\(mid.lowercased())|\(role)"
                    if seen.insert(key).inserted {
                        out.append(EvalCalibrationRecord(
                            providerKind: pk,
                            modelId: mid,
                            roleSpecialty: role,
                            passAt1: sqlite3_column_double(cStmt, 3),
                            toolValidity: sqlite3_column_double(cStmt, 4),
                            cacheHitRate: sqlite3_column_double(cStmt, 5),
                            ewmaLatencyMs: sqlite3_column_double(cStmt, 6),
                            sampleCount: Int(sqlite3_column_int(cStmt, 7)),
                            updatedAt: columnText(cStmt, 8)
                        ))
                    }
                }
            }
            sqlite3_finalize(cStmt)
        }
        return out
    }

    @discardableResult
    func archiveObservation(
        id: String = UUID().uuidString,
        toolName: String,
        content: String,
        knownSecrets: [String] = []
    ) -> String {
        let clean = SecretRedactor.redact(content, knownSecrets: knownSecrets)
        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO archived_observations(id, tool_name, char_count, content, created_at)
            VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                tool_name = excluded.tool_name,
                char_count = excluded.char_count,
                content = excluded.content,
                created_at = excluded.created_at;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, id, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, toolName, -1, Self.sqliteTransient)
                sqlite3_bind_int(stmt, 3, Int32(clean.count))
                sqlite3_bind_text(stmt, 4, clean, -1, Self.sqliteTransient)
                sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        return id
    }

    func fetchObservation(id: String) -> (toolName: String, content: String)? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return queue.sync {
            guard let db else { return nil }
            let sql = "SELECT tool_name, content FROM archived_observations WHERE id = ? LIMIT 1;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, trimmed, -1, Self.sqliteTransient)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    let toolName = columnText(stmt, 0)
                    let content = columnText(stmt, 1)
                    return (toolName, content)
                }
            }
            return nil
        }
    }

    static func resolveCorpusDatabasePath(workspacePath: String?) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let envDir = ProcessInfo.processInfo.environment["CORPUS_DATA_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir).appendingPathComponent("corpus_knowledge.sqlite").path)
        }
        if let ws = workspacePath, !ws.isEmpty {
            candidates.append(URL(fileURLWithPath: ws).appendingPathComponent("Data/corpus_knowledge.sqlite").path)
        }
        candidates.append("/Volumes/DATA/CrimsOfficeData/corpus_knowledge.sqlite")
        let detected = AppConfig.detectDefaultWorkspacePath()
        candidates.append(URL(fileURLWithPath: detected).appendingPathComponent("Data/corpus_knowledge.sqlite").path)
        candidates.append("/Volumes/DATA/Builds/ClawOffice/Data/corpus_knowledge.sqlite")
        if let bundlePath = Bundle.main.resourceURL?.appendingPathComponent("Data/corpus_knowledge.sqlite").path {
            candidates.append(bundlePath)
        }
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    private static func openReadOnlyDatabase(at path: String) -> OpaquePointer? {
        var cdb: OpaquePointer?
        if sqlite3_open_v2(path, &cdb, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let cdb {
            var probe: OpaquePointer?
            let rc = sqlite3_prepare_v2(cdb, "SELECT 1 FROM sqlite_master LIMIT 1;", -1, &probe, nil)
            sqlite3_finalize(probe)
            if rc == SQLITE_OK {
                return cdb
            }
            sqlite3_close_v2(cdb)
        }
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let uri = "file://\(encoded)?immutable=1"
        var uriDb: OpaquePointer?
        if sqlite3_open_v2(uri, &uriDb, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK {
            return uriDb
        }
        if let uriDb { sqlite3_close_v2(uriDb) }
        return nil
    }

    /// IEEE-754 little-endian binary16 (Float16) BLOB decoder aligned with `struct.pack("<384e", ...)` in curate_and_chunk.py.
    static func decodeFloat16Blob(_ data: Data) -> [Float]? {
        guard data.count >= 2, data.count % 2 == 0 else { return nil }
        let count = data.count / 2
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<count {
                let bits = UInt16(ptr[i * 2]) | (UInt16(ptr[i * 2 + 1]) << 8)
                out[i] = floatFromHalfBits(bits)
            }
        }
        return out
    }

    private static func floatFromHalfBits(_ bits: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: bits))
        #else
        let sign: Float = (bits & 0x8000) != 0 ? -1.0 : 1.0
        let exp = Int((bits >> 10) & 0x1F)
        let frac = Int(bits & 0x03FF)
        if exp == 0 {
            return sign * Float(frac) * powf(2.0, -24.0)
        }
        if exp == 31 {
            return frac == 0 ? sign * Float.infinity : Float.nan
        }
        return sign * (1.0 + Float(frac) / 1024.0) * powf(2.0, Float(exp - 15))
        #endif
    }

    /// SHA-256 salted 384-dim projection matching `compute_dense_float16_blob` in Data/curate_and_chunk.py.
    static func computeDenseQueryVector(_ query: String, domainHint: String = "") -> [Float] {
        let combined = domainHint.isEmpty ? query : "\(domainHint) :: \(query)"
        let norm = normalizeTurkish(String(combined.prefix(740)))
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "_-.")
        let tokens = norm.components(separatedBy: allowed.inverted).filter { !$0.isEmpty }
        var vec = [Float](repeating: 0, count: trigramDim)
        let d1Prefix = Data("d1:".utf8)
        let d2Prefix = Data("d2:".utf8)
        for (pos, tok) in tokens.prefix(140).enumerated() {
            let weight: Float = pos < 8 ? 1.4 : 1.0
            let tokData = Data(tok.utf8)
            for prefix in [d1Prefix, d2Prefix] {
                var input = prefix
                input.append(tokData)
                let digest = Array(SHA256.hash(data: input))
                let bucketRaw = UInt32(digest[0]) | (UInt32(digest[1]) << 8) | (UInt32(digest[2]) << 16) | (UInt32(digest[3]) << 24)
                let bucket = Int(bucketRaw) % trigramDim
                let sign: Float = (digest[4] & 1) == 0 ? 1.0 : -1.0
                vec[bucket] += sign * weight
            }
        }
        return l2Normalize(vec)
    }

    private static func readFloat16Blob(_ stmt: OpaquePointer?, column: Int32) -> [Float]? {
        guard let bytes = sqlite3_column_blob(stmt, column) else { return nil }
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        guard byteCount >= 2, byteCount % 2 == 0 else { return nil }
        return decodeFloat16Blob(Data(bytes: bytes, count: byteCount))
    }

    static func resolveRetrievalBridgeScriptPath(workspacePath: String?) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let envDir = ProcessInfo.processInfo.environment["CORPUS_DATA_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir).appendingPathComponent("retrieval_bridge.py").path)
        }
        if let ws = workspacePath, !ws.isEmpty {
            candidates.append(URL(fileURLWithPath: ws).appendingPathComponent("Data/retrieval_bridge.py").path)
        }
        let detected = AppConfig.detectDefaultWorkspacePath()
        candidates.append(URL(fileURLWithPath: detected).appendingPathComponent("Data/retrieval_bridge.py").path)
        candidates.append("/Volumes/DATA/Builds/ClawOffice/Data/retrieval_bridge.py")
        if let bundlePath = Bundle.main.resourceURL?.appendingPathComponent("Data/retrieval_bridge.py").path {
            candidates.append(bundlePath)
        }
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    static func triggerRetrievalWarmupAsync(
        endpoint: String = "http://127.0.0.1:8766",
        authToken: String? = nil
    ) {
        if NSClassFromString("XCTestCase") != nil { return }
        let shouldFire: Bool = warmupThrottle.lock.withLock {
            let now = Date()
            guard now.timeIntervalSince(warmupThrottle.lastTriggeredAt) >= 90 else { return false }
            warmupThrottle.lastTriggeredAt = now
            return true
        }
        guard shouldFire, let url = URL(string: "\(endpoint)/warmup") else { return }
        Task.detached(priority: .utility) {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 35
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let tok = authToken, !tok.isEmpty {
                req.setValue(tok, forHTTPHeaderField: "X-Swarms-Auth")
            }
            req.httpBody = Data("{}".utf8)
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    static func fetchRetrievalSidecarStatus(endpoint: String = "http://127.0.0.1:8766") async -> (status: String, backend: String, ramMB: Double)? {
        guard let url = URL(string: "\(endpoint)/health") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.25
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let st = obj["status"] as? String else {
            return nil
        }
        let backend = (obj["backend"] as? String) ?? "unknown"
        let ram = (obj["ram_mb"] as? NSNumber)?.doubleValue ?? 0
        return (st, backend, ram)
    }

    /// Starts `Data/retrieval_bridge.py` (`127.0.0.1:8766`) under `ProcessSupervisor` when runtime deps exist (non-blocking, skipped under XCTest).
    @discardableResult
    static func ensureRetrievalSidecarRunning(workspacePath: String) async -> Bool {
        if NSClassFromString("XCTestCase") != nil {
            return false
        }
        if await fetchRetrievalSidecarStatus() != nil {
            return true
        }
        guard let scriptPath = resolveRetrievalBridgeScriptPath(workspacePath: workspacePath),
              let runtime = SwarmsRuntimeService.resolveRuntimePaths(workspacePath: workspacePath) else {
            return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: runtime.pythonBin)
        p.arguments = [scriptPath, "--watch-ppid"]
        p.currentDirectoryURL = URL(fileURLWithPath: scriptPath).deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("CLAWOFFICE_") { env.removeValue(forKey: k) }
        env["RETRIEVAL_WATCH_PPID"] = "1"
        env["RETRIEVAL_AUTH_TOKEN"] = SwarmsRuntimeService.loadOrCreateAuthToken()
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        ProcessSupervisor.shared.register(
            pid: p.processIdentifier,
            label: "retrieval_bridge",
            expectedExecutableSubstring: "python"
        )
        for _ in 0..<8 {
            try? await Task.sleep(nanoseconds: 180_000_000)
            if await fetchRetrievalSidecarStatus() != nil {
                return true
            }
        }
        return false
    }

    /// Optional non-blocking sidecar probe (`127.0.0.1:8766`); returns `nil` silently if offline or still warming.
    static func queryRetrievalSidecarIfReachable(
        endpoint: String = "http://127.0.0.1:8766",
        query: String,
        documents: [String],
        authToken: String? = nil
    ) async -> [Int]? {
        guard !documents.isEmpty, let url = URL(string: "\(endpoint)/rerank") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 0.25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let tok = authToken, !tok.isEmpty {
            req.setValue(tok, forHTTPHeaderField: "X-Swarms-Auth")
        }
        guard let body = try? JSONSerialization.data(withJSONObject: ["query": query, "documents": documents, "top_k": documents.count]) else {
            return nil
        }
        req.httpBody = body
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            return nil
        }
        return results.compactMap { $0["index"] as? Int }
    }

    private func queryExternalCorpus(at path: String, ftsQuery: String, trigramQuery: [Float], denseQuery: [Float], limit: Int) -> [MemorySearchHit] {
        guard let cdb = Self.openReadOnlyDatabase(at: path) else {
            return []
        }
        defer { sqlite3_close_v2(cdb) }
        sqlite3_exec(cdb, "PRAGMA busy_timeout=1500;", nil, nil, nil)

        let userVersion = singleIntQuery(db: cdb, sql: "PRAGMA user_version;")
        let supportsV4Vectors = userVersion >= 4

        struct CorpusCandidate {
            let hit: MemorySearchHit
            let ftsRank: Int
            let vdspSim: Float
            let denseSim: Float?
        }

        var candidates: [CorpusCandidate] = []
        if !ftsQuery.isEmpty {
            let sql = supportsV4Vectors
                ? "SELECT c.id, c.domain, c.title, c.body, c.trigram_vec, c.dense_vec FROM chunks_fts f JOIN chunks c ON c.id = f.rowid WHERE chunks_fts MATCH ? ORDER BY bm25(chunks_fts) LIMIT 48"
                : "SELECT c.id, c.domain, c.title, c.body FROM chunks_fts f JOIN chunks c ON c.id = f.rowid WHERE chunks_fts MATCH ? ORDER BY bm25(chunks_fts) LIMIT 24"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(cdb, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, ftsQuery, -1, Self.sqliteTransient)
                var ftsRank = 0
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let cid = "corpus:\(sqlite3_column_int64(stmt, 0))"
                    let domain = columnText(stmt, 1)
                    let title = columnText(stmt, 2)
                    let body = columnText(stmt, 3)
                    let storedTri = supportsV4Vectors ? Self.readFloat16Blob(stmt, column: 4) : nil
                    let docTri = storedTri ?? Self.computeTrigramVector("\(title) \(String(body.prefix(500)))")
                    let vdspSim = Self.cosineSimilarity(trigramQuery, docTri)
                    let denseSim: Float? = supportsV4Vectors
                        ? Self.readFloat16Blob(stmt, column: 5).map { Self.cosineSimilarity(denseQuery, $0) }
                        : nil
                    let hit = MemorySearchHit(
                        id: cid, source: "corpus", agentName: domain, role: title,
                        snippet: "[\(title)] " + String(body.prefix(320)), score: Double(vdspSim), timestamp: Date()
                    )
                    candidates.append(CorpusCandidate(hit: hit, ftsRank: ftsRank, vdspSim: vdspSim, denseSim: denseSim))
                    ftsRank += 1
                }
            }
            sqlite3_finalize(stmt)
        }

        // Vector fallback when FTS5 yields 0 rows on Turkish-inflected or semantic queries
        if candidates.isEmpty, supportsV4Vectors {
            let scanSql = "SELECT id, domain, title, body, trigram_vec, dense_vec FROM chunks LIMIT 250"
            var sStmt: OpaquePointer?
            if sqlite3_prepare_v2(cdb, scanSql, -1, &sStmt, nil) == SQLITE_OK {
                var rank = 0
                while sqlite3_step(sStmt) == SQLITE_ROW {
                    let cid = "corpus:\(sqlite3_column_int64(sStmt, 0))"
                    let domain = columnText(sStmt, 1)
                    let title = columnText(sStmt, 2)
                    let body = columnText(sStmt, 3)
                    let docTri = Self.readFloat16Blob(sStmt, column: 4) ?? Self.computeTrigramVector("\(title) \(String(body.prefix(500)))")
                    let vdspSim = Self.cosineSimilarity(trigramQuery, docTri)
                    let denseSim = Self.readFloat16Blob(sStmt, column: 5).map { Self.cosineSimilarity(denseQuery, $0) }
                    if vdspSim >= 0.08 || (denseSim ?? 0) >= 0.10 {
                        let hit = MemorySearchHit(
                            id: cid, source: "corpus", agentName: domain, role: title,
                            snippet: "[\(title)] " + String(body.prefix(320)), score: Double(max(vdspSim, denseSim ?? 0)), timestamp: Date()
                        )
                        candidates.append(CorpusCandidate(hit: hit, ftsRank: rank, vdspSim: vdspSim, denseSim: denseSim))
                        rank += 1
                    }
                }
            }
            sqlite3_finalize(sStmt)
        }

        let hasDenseSignal = supportsV4Vectors && candidates.contains { $0.denseSim != nil }
        let vdspSorted = candidates.indices.sorted { candidates[$0].vdspSim > candidates[$1].vdspSim }
        var vdspRankByIdx: [Int: Int] = [:]
        for (rank, idx) in vdspSorted.enumerated() { vdspRankByIdx[idx] = rank }

        var denseRankByIdx: [Int: Int] = [:]
        if hasDenseSignal {
            let denseSorted = candidates.indices.sorted { (candidates[$0].denseSim ?? -1) > (candidates[$1].denseSim ?? -1) }
            for (rank, idx) in denseSorted.enumerated() { denseRankByIdx[idx] = rank }
        }

        var scored: [(hit: MemorySearchHit, score: Float)] = candidates.enumerated().map { idx, cand in
            let ftsRRF = 1.0 / Double(60 + cand.ftsRank)
            let vdspRRF = 1.0 / Double(60 + (vdspRankByIdx[idx] ?? idx))
            let combined: Double
            if hasDenseSignal, let denseRank = denseRankByIdx[idx] {
                let denseRRF = 1.0 / Double(60 + denseRank)
                combined = 0.35 * ftsRRF + 0.25 * vdspRRF + 0.40 * denseRRF
            } else {
                combined = 0.55 * ftsRRF + 0.45 * vdspRRF
            }
            let boostedHit = MemorySearchHit(
                id: cand.hit.id, source: cand.hit.source, agentName: cand.hit.agentName,
                role: cand.hit.role, snippet: cand.hit.snippet, score: combined, timestamp: cand.hit.timestamp
            )
            return (boostedHit, Float(combined))
        }

        // Merge verified corpus bug_recipes
        let rSql = "SELECT id, pattern, fix_recipe, language FROM bug_recipes WHERE verified = 1 LIMIT 30"
        var rStmt: OpaquePointer?
        if sqlite3_prepare_v2(cdb, rSql, -1, &rStmt, nil) == SQLITE_OK {
            while sqlite3_step(rStmt) == SQLITE_ROW {
                let rid = "corpus-recipe:\(sqlite3_column_int64(rStmt, 0))"
                let pat = columnText(rStmt, 1)
                let fix = columnText(rStmt, 2)
                let lang = columnText(rStmt, 3)
                let triSim = Self.cosineSimilarity(trigramQuery, Self.computeTrigramVector("\(pat) \(fix)"))
                let denseSim = Self.cosineSimilarity(denseQuery, Self.computeDenseQueryVector("\(pat) \(fix)", domainHint: lang))
                let combinedSim = 0.5 * triSim + 0.5 * denseSim
                if combinedSim >= 0.12 {
                    let finalScore = 0.02 + Double(combinedSim) * 0.03
                    scored.append((MemorySearchHit(
                        id: rid, source: "recipe", agentName: "CorpusRecipe(\(lang))", role: "recipe",
                        snippet: "Hata: \(pat) → Çözüm: \(fix)", score: finalScore, timestamp: Date()
                    ), Float(finalScore)))
                }
            }
        }
        sqlite3_finalize(rStmt)

        return scored.sorted { $0.score > $1.score }.prefix(limit).map(\.hit)
    }

    static func safeFTSQueryExpression(from query: String) -> String {
        let cleaned = normalizeTurkish(query)
        let tokens = cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        var unique: [String] = []
        for t in tokens where !unique.contains(t) {
            unique.append("\"\(t)\"*")
            if unique.count >= 8 { break }
        }
        return unique.joined(separator: " OR ")
    }

    private func singleIntQuery(db: OpaquePointer, sql: String) -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int64(stmt, 0))
        }
        return 0
    }

    private func columnText(_ stmt: OpaquePointer?, _ col: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: cStr)
    }

    private static func encodeFloatArray(_ arr: [Float]) -> Data {
        arr.withUnsafeBufferPointer { buf in
            Data(buffer: buf)
        }
    }

    private static func readFloatBlob(_ stmt: OpaquePointer?, column: Int32) -> [Float]? {
        guard let bytes = sqlite3_column_blob(stmt, column) else { return nil }
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        guard byteCount >= MemoryLayout<Float>.size, byteCount % MemoryLayout<Float>.size == 0 else { return nil }
        let count = byteCount / MemoryLayout<Float>.size
        var arr = [Float](repeating: 0, count: count)
        _ = arr.withUnsafeMutableBytes { dst in
            memcpy(dst.baseAddress!, bytes, byteCount)
        }
        return arr
    }
}
