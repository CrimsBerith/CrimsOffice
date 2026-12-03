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
    let projectCount: Int
    let learningEpisodeCount: Int
    let usageLedgerCount: Int
    let checkpointCount: Int

    init(
        messageCount: Int,
        bugRecipeCount: Int,
        corpusChunkCount: Int,
        corpusRecipeCount: Int,
        dbSizeBytes: Int64,
        projectCount: Int = 0,
        learningEpisodeCount: Int = 0,
        usageLedgerCount: Int = 0,
        checkpointCount: Int = 0
    ) {
        self.messageCount = messageCount
        self.bugRecipeCount = bugRecipeCount
        self.corpusChunkCount = corpusChunkCount
        self.corpusRecipeCount = corpusRecipeCount
        self.dbSizeBytes = dbSizeBytes
        self.projectCount = projectCount
        self.learningEpisodeCount = learningEpisodeCount
        self.usageLedgerCount = usageLedgerCount
        self.checkpointCount = checkpointCount
    }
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

    /// Flushes WAL pages cleanly into the main database file before app exit.
    func checkpointWAL() {
        queue.sync {
            guard let handle = db else { return }
            sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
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
        isCompacted: Bool = false,
        projectId: String = "default"
    ) {
        let cleanContent = SecretRedactor.redact(content, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanReasoning = SecretRedactor.redact(reasoning, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanContent.isEmpty || !cleanReasoning.isEmpty else { return }
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : projectId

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
            INSERT INTO messages(id, agent_id, agent_name, role, content, reasoning, model_used, created_at, tool_calls_json, is_compacted, project_id)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                content = excluded.content,
                reasoning = excluded.reasoning,
                model_used = excluded.model_used,
                tool_calls_json = excluded.tool_calls_json,
                is_compacted = excluded.is_compacted,
                project_id = excluded.project_id;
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
                sqlite3_bind_text(stmt, 11, normalizedProjectId, -1, Self.sqliteTransient)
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
        knownSecrets: [String] = [],
        projectId: String = "default"
    ) {
        let cleanPat = SecretRedactor.redact(pattern, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRoot = SecretRedactor.redact(rootCause, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFix = SecretRedactor.redact(fixRecipe, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPat.isEmpty, !cleanFix.isEmpty else { return }
        let normalizedProjectId = projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : projectId

        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO bug_recipes(pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count, created_at, project_id)
            VALUES(?, ?, ?, ?, ?, ?, 0, ?, ?)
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
                sqlite3_bind_text(stmt, 8, normalizedProjectId, -1, Self.sqliteTransient)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func fetchBugRecipes(verifiedOnly: Bool = true, projectId: String? = nil, limit: Int = 25) -> [BugRecipeRecord] {
        queue.sync {
            guard let db else { return [] }
            let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasProjectFilter = (pid != nil && !pid!.isEmpty)
            let sql: String
            switch (verifiedOnly, hasProjectFilter) {
            case (true, true):
                sql = "SELECT id, pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count FROM bug_recipes WHERE verified = 1 AND project_id = ? ORDER BY id DESC LIMIT ?"
            case (false, true):
                sql = "SELECT id, pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count FROM bug_recipes WHERE project_id = ? ORDER BY id DESC LIMIT ?"
            case (true, false):
                sql = "SELECT id, pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count FROM bug_recipes WHERE verified = 1 ORDER BY id DESC LIMIT ?"
            case (false, false):
                sql = "SELECT id, pattern, root_cause, fix_recipe, language, verification_cmd, verified, hit_count FROM bug_recipes ORDER BY id DESC LIMIT ?"
            }
            var stmt: OpaquePointer?
            var out: [BugRecipeRecord] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                var idx: Int32 = 1
                if hasProjectFilter, let pid {
                    sqlite3_bind_text(stmt, idx, pid, -1, Self.sqliteTransient)
                    idx += 1
                }
                sqlite3_bind_int(stmt, idx, Int32(limit))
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

    func searchMemory(query: String, agentId: UUID? = nil, workspacePath: String? = nil, projectId: String? = nil, limit: Int = 8) -> [MemorySearchHit] {
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else { return [] }
        let pidFilter = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasProjectFilter = (pidFilter != nil && !pidFilter!.isEmpty)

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

            // 1. FTS5 BM25 rank over persistent messages (strictly isolated when projectId is specified)
            if !ftsExpr.isEmpty {
                var conditions = ["messages_fts MATCH ?"]
                if agentId != nil { conditions.append("m.agent_id = ?") }
                if hasProjectFilter { conditions.append("m.project_id = ?") }
                let sql = "SELECT m.id, m.agent_name, m.role, m.content, m.created_at FROM messages_fts f JOIN messages m ON m.rowid = f.rowid WHERE \(conditions.joined(separator: " AND ")) ORDER BY bm25(messages_fts) LIMIT 20"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    var bIdx: Int32 = 1
                    sqlite3_bind_text(stmt, bIdx, ftsExpr, -1, Self.sqliteTransient); bIdx += 1
                    if let agentId {
                        sqlite3_bind_text(stmt, bIdx, agentId.uuidString, -1, Self.sqliteTransient); bIdx += 1
                    }
                    if hasProjectFilter, let pidFilter {
                        sqlite3_bind_text(stmt, bIdx, pidFilter, -1, Self.sqliteTransient)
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
            var vecConds: [String] = []
            if agentId != nil { vecConds.append("m.agent_id = ?") }
            if hasProjectFilter { vecConds.append("m.project_id = ?") }
            let vecWhere = vecConds.isEmpty ? "" : (" WHERE " + vecConds.joined(separator: " AND "))
            let vecSQL = "SELECT m.id, m.agent_name, m.role, m.content, m.created_at, v.trigram_vec, v.en_vec FROM messages m JOIN msg_vectors v ON m.id = v.msg_id\(vecWhere) ORDER BY m.created_at DESC LIMIT 400"
            var triScored: [(hit: MemorySearchHit, sim: Float)] = []
            var enScored: [(hit: MemorySearchHit, sim: Float)] = []
            var vStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, vecSQL, -1, &vStmt, nil) == SQLITE_OK {
                var bIdx: Int32 = 1
                if let agentId {
                    sqlite3_bind_text(vStmt, bIdx, agentId.uuidString, -1, Self.sqliteTransient); bIdx += 1
                }
                if hasProjectFilter, let pidFilter {
                    sqlite3_bind_text(vStmt, bIdx, pidFilter, -1, Self.sqliteTransient)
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

            // 4. Verified Bug Recipes matching pattern/root cause/fix (scoped to project when filtered)
            let rSql = hasProjectFilter
                ? "SELECT id, pattern, fix_recipe, language, created_at FROM bug_recipes WHERE verified = 1 AND project_id = ? ORDER BY id DESC LIMIT 60"
                : "SELECT id, pattern, fix_recipe, language, created_at FROM bug_recipes WHERE verified = 1 ORDER BY id DESC LIMIT 60"
            var rStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, rSql, -1, &rStmt, nil) == SQLITE_OK {
                if hasProjectFilter, let pidFilter {
                    sqlite3_bind_text(rStmt, 1, pidFilter, -1, Self.sqliteTransient)
                }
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

            // 5. Learning / Anti-Repeat Episodes ("Gelişim") matching failure pattern/rule
            let lSql = hasProjectFilter
                ? "SELECT id, agent_role, category, trigger_pattern, avoidance_rule, verified_fix, repeat_count, severity, last_seen_at FROM learning_episodes WHERE project_id = ? ORDER BY severity DESC, repeat_count DESC, last_seen_at DESC LIMIT 60"
                : "SELECT id, agent_role, category, trigger_pattern, avoidance_rule, verified_fix, repeat_count, severity, last_seen_at FROM learning_episodes ORDER BY severity DESC, repeat_count DESC, last_seen_at DESC LIMIT 60"
            var lStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, lSql, -1, &lStmt, nil) == SQLITE_OK {
                if hasProjectFilter, let pidFilter {
                    sqlite3_bind_text(lStmt, 1, pidFilter, -1, Self.sqliteTransient)
                }
                var lList: [(hit: MemorySearchHit, sim: Float)] = []
                while sqlite3_step(lStmt) == SQLITE_ROW {
                    let eid = "lesson:\(sqlite3_column_int64(lStmt, 0))"
                    let role = columnText(lStmt, 1)
                    let cat = columnText(lStmt, 2)
                    let trig = columnText(lStmt, 3)
                    let rule = columnText(lStmt, 4)
                    let fix = columnText(lStmt, 5)
                    let repeats = Int(sqlite3_column_int(lStmt, 6))
                    let ts = Date(timeIntervalSince1970: sqlite3_column_double(lStmt, 8))
                    let sim = Self.cosineSimilarity(qTri, Self.computeTrigramVector("\(trig) \(rule) \(fix)"))
                    if sim >= 0.10 {
                        let summary = fix.isEmpty
                            ? "[\(repeats)x tekrar] \(trig) → Kural: \(rule)"
                            : "[\(repeats)x tekrar] \(trig) → Kural: \(rule) | Çözüm: \(fix)"
                        lList.append((MemorySearchHit(
                            id: eid, source: "lesson", agentName: "Gelişim(\(role.isEmpty ? cat : role))", role: cat,
                            snippet: summary, score: 0, timestamp: ts
                        ), sim + Float(min(4, repeats)) * 0.03))
                    }
                }
                for (rank, item) in lList.sorted(by: { $0.sim > $1.sim }).prefix(5).enumerated() {
                    addRank(id: item.hit.id, rank: rank, hit: item.hit)
                }
            }
            sqlite3_finalize(lStmt)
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

    func assembleHybridPromptContext(query: String, agentId: UUID, workspacePath: String?, projectId: String? = nil, maxChars: Int = 2000) -> String {
        let hits = searchMemory(query: query, agentId: nil, workspacePath: workspacePath, projectId: projectId, limit: 6)
        return formatHybridHits(hits, maxChars: maxChars)
    }

    /// Runs local SQLite (<10ms) first, then optionally applies local `retrieval_bridge.py` Qwen3-Reranker when warm.
    func assembleHybridPromptContextAsync(
        query: String,
        agentId: UUID,
        workspacePath: String?,
        projectId: String? = nil,
        maxChars: Int = 2000
    ) async -> String {
        let hits = await searchMemoryNeuralReranked(
            query: query,
            agentId: nil,
            workspacePath: workspacePath,
            projectId: projectId,
            limit: 6,
            authToken: SwarmsRuntimeService.loadOrCreateAuthToken()
        )
        return formatHybridHits(hits, maxChars: maxChars)
    }

    func searchMemoryNeuralReranked(
        query: String,
        agentId: UUID? = nil,
        workspacePath: String? = nil,
        projectId: String? = nil,
        limit: Int = 8,
        endpoint: String = "http://127.0.0.1:8766",
        authToken: String? = nil
    ) async -> [MemorySearchHit] {
        let poolLimit = max(14, limit * 3)
        let localHits = searchMemory(query: query, agentId: agentId, workspacePath: workspacePath, projectId: projectId, limit: poolLimit)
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
        let docs = localHits.map { String($0.snippet.prefix(650)) }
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
            case "lesson": tag = "[Gelişim / Tekrarlama]"
            case "corpus": tag = "[Küratörlü Bilgi Corpus]"
            default: tag = "[\(h.agentName) Geçmiş Hafıza]"
            }
            let snippet = String(h.snippet.replacingOccurrences(of: "\n", with: " ").prefix(420))
            let row = "- \(tag) \(snippet)"
            let separatorCost = lines.isEmpty ? 0 : 1
            if used + separatorCost + row.count > maxChars { break }
            lines.append(row)
            used += separatorCost + row.count
        }
        return lines.joined(separator: "\n")
    }

    func stats(workspacePath: String? = nil, projectId: String? = nil) -> MemoryDatabaseStats {
        let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = (pid != nil && !pid!.isEmpty)
        let localCounts: (msgs: Int, recipes: Int, projects: Int, episodes: Int, usage: Int, checkpoints: Int, size: Int64) = queue.sync {
            guard let db else { return (0, 0, 0, 0, 0, 0, 0) }
            let mc: Int
            let rc: Int
            let ec: Int
            let uc: Int
            let cc: Int
            if scoped, let pid {
                mc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM messages WHERE project_id = ?", bindText: pid)
                rc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM bug_recipes WHERE verified = 1 AND project_id = ?", bindText: pid)
                ec = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM learning_episodes WHERE project_id = ?", bindText: pid)
                uc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM usage_ledger WHERE project_id = ?", bindText: pid)
                cc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM edit_checkpoints WHERE project_id = ?", bindText: pid)
            } else {
                mc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM messages")
                rc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM bug_recipes WHERE verified = 1")
                ec = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM learning_episodes")
                uc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM usage_ledger")
                cc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM edit_checkpoints")
            }
            let pc = singleIntQuery(db: db, sql: "SELECT COUNT(*) FROM projects")
            let attrs = try? FileManager.default.attributesOfItem(atPath: dbURL.path)
            let sz = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            return (mc, rc, pc, ec, uc, cc, sz)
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
            dbSizeBytes: localCounts.size,
            projectCount: localCounts.projects,
            learningEpisodeCount: localCounts.episodes,
            usageLedgerCount: localCounts.usage,
            checkpointCount: localCounts.checkpoints
        )
    }

    // MARK: - v5 Projects Isolation, Anti-Repeat Learning Engine, Usage Ledger & Edit Checkpoints

    func upsertProject(_ project: AppProject) {
        let normRoot = AppProject.normalizedPath(project.rootPath)
        guard !normRoot.isEmpty else { return }
        let cleanId = project.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AppProject.stableId(forRootPath: normRoot)
            : project.id
        let cleanName = project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? URL(fileURLWithPath: normRoot).lastPathComponent
            : project.name
        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO projects(id, name, root_path, platform_kind, created_at, last_opened_at)
            VALUES(?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                root_path = excluded.root_path,
                platform_kind = excluded.platform_kind,
                last_opened_at = excluded.last_opened_at;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, cleanId, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, cleanName, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, normRoot, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, project.platformKind.rawValue, -1, Self.sqliteTransient)
                sqlite3_bind_double(stmt, 5, project.createdAt.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 6, project.lastOpenedAt.timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func fetchProjects(limit: Int = 40) -> [AppProject] {
        queue.sync {
            guard let db else { return [] }
            let sql = "SELECT id, name, root_path, platform_kind, created_at, last_opened_at FROM projects ORDER BY last_opened_at DESC LIMIT ?;"
            var stmt: OpaquePointer?
            var out: [AppProject] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let kind = AppPlatformKind(rawValue: columnText(stmt, 3)) ?? .generic
                    out.append(AppProject(
                        id: columnText(stmt, 0),
                        name: columnText(stmt, 1),
                        rootPath: columnText(stmt, 2),
                        platformKind: kind,
                        createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
                        lastOpenedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
                    ))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    static func computeLearningSignature(category: LearningCategory, triggerPattern: String, rootCause: String = "") -> String {
        var basis = normalizeTurkish("\(category.rawValue)|\(triggerPattern)|\(rootCause)")
        // Collapse volatile line numbers, hex addresses, UUIDs & pure numbers so identical failure causes deduplicate cleanly.
        basis = basis.replacingOccurrences(of: #"[0-9a-f]{8,}"#, with: "#", options: .regularExpression)
        basis = basis.replacingOccurrences(of: #"\b\d+\b"#, with: "N", options: .regularExpression)
        basis = basis.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(basis.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    func recordLearningEpisode(
        projectId: String = "default",
        category: LearningCategory,
        agentRole: String,
        triggerPattern: String,
        failureContext: String,
        rootCause: String,
        avoidanceRule: String,
        verifiedFix: String = "",
        severity: Int = 2,
        resolved: Bool = false,
        knownSecrets: [String] = []
    ) {
        let cleanTrigger = SecretRedactor.redact(triggerPattern, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanContext = SecretRedactor.redact(failureContext, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRoot = SecretRedactor.redact(rootCause, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRule = SecretRedactor.redact(avoidanceRule, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFix = SecretRedactor.redact(verifiedFix, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTrigger.isEmpty, !cleanRule.isEmpty else { return }

        let pid = projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : projectId
        let roleClean = agentRole.trimmingCharacters(in: .whitespacesAndNewlines)
        let sig = Self.computeLearningSignature(category: category, triggerPattern: cleanTrigger, rootCause: cleanRoot)
        let now = Date().timeIntervalSince1970
        let boundedSeverity = max(1, min(3, severity))

        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO learning_episodes(
                project_id, signature_hash, category, agent_role, trigger_pattern,
                failure_context, root_cause, avoidance_rule, verified_fix,
                severity, repeat_count, recalled_count, resolved, created_at, last_seen_at
            )
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 0, ?, ?, ?)
            ON CONFLICT(project_id, signature_hash) DO UPDATE SET
                repeat_count = learning_episodes.repeat_count + 1,
                severity = MIN(3, MAX(learning_episodes.severity, excluded.severity) + CASE WHEN learning_episodes.repeat_count >= 1 THEN 1 ELSE 0 END),
                failure_context = CASE WHEN length(excluded.failure_context) > 0 THEN excluded.failure_context ELSE learning_episodes.failure_context END,
                root_cause = CASE WHEN length(excluded.root_cause) > 0 THEN excluded.root_cause ELSE learning_episodes.root_cause END,
                avoidance_rule = CASE WHEN length(excluded.avoidance_rule) > 0 THEN excluded.avoidance_rule ELSE learning_episodes.avoidance_rule END,
                verified_fix = CASE WHEN length(excluded.verified_fix) > 0 THEN excluded.verified_fix ELSE learning_episodes.verified_fix END,
                resolved = CASE WHEN excluded.resolved = 1 THEN 1 ELSE 0 END,
                last_seen_at = excluded.last_seen_at;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, pid, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, sig, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, category.rawValue, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, String(roleClean.prefix(80)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 5, String(cleanTrigger.prefix(240)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 6, String(cleanContext.prefix(800)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 7, String(cleanRoot.prefix(500)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 8, String(cleanRule.prefix(500)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 9, String(cleanFix.prefix(800)), -1, Self.sqliteTransient)
                sqlite3_bind_int(stmt, 10, Int32(boundedSeverity))
                sqlite3_bind_int(stmt, 11, resolved ? 1 : 0)
                sqlite3_bind_double(stmt, 12, now)
                sqlite3_bind_double(stmt, 13, now)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func markLearningEpisodeResolved(
        projectId: String = "default",
        category: LearningCategory,
        triggerPattern: String,
        rootCause: String = "",
        verifiedFix: String,
        knownSecrets: [String] = []
    ) {
        let cleanFix = SecretRedactor.redact(verifiedFix, knownSecrets: knownSecrets).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanFix.isEmpty else { return }
        let pid = projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : projectId
        let sig = Self.computeLearningSignature(category: category, triggerPattern: triggerPattern, rootCause: rootCause)
        queue.sync {
            guard let db else { return }
            let sql = "UPDATE learning_episodes SET resolved = 1, verified_fix = ?, last_seen_at = ? WHERE project_id = ? AND signature_hash = ?;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, String(cleanFix.prefix(800)), -1, Self.sqliteTransient)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_text(stmt, 3, pid, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, sig, -1, Self.sqliteTransient)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func fetchLearningEpisodes(projectId: String? = nil, unresolvedOnly: Bool = false, limit: Int = 40) -> [LearningEpisodeRecord] {
        queue.sync {
            guard let db else { return [] }
            let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasPid = (pid != nil && !pid!.isEmpty)
            var conds: [String] = []
            if hasPid { conds.append("project_id = ?") }
            if unresolvedOnly { conds.append("resolved = 0") }
            let whereClause = conds.isEmpty ? "" : (" WHERE " + conds.joined(separator: " AND "))
            let sql = """
            SELECT id, project_id, signature_hash, category, agent_role, trigger_pattern,
                   failure_context, root_cause, avoidance_rule, verified_fix,
                   severity, repeat_count, recalled_count, resolved, created_at, last_seen_at
            FROM learning_episodes\(whereClause)
            ORDER BY severity DESC, repeat_count DESC, last_seen_at DESC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            var out: [LearningEpisodeRecord] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                var bIdx: Int32 = 1
                if hasPid, let pid {
                    sqlite3_bind_text(stmt, bIdx, pid, -1, Self.sqliteTransient)
                    bIdx += 1
                }
                sqlite3_bind_int(stmt, bIdx, Int32(max(1, limit)))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(readLearningRow(stmt))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    func recallPreventiveLessons(
        query: String,
        projectId: String? = nil,
        limit: Int = 5,
        incrementRecallCount: Bool = true
    ) -> [LearningEpisodeRecord] {
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPid = (pid != nil && !pid!.isEmpty)
        let qTri = cleanQuery.isEmpty ? [] : Self.computeTrigramVector(cleanQuery)
        let ftsExpr = cleanQuery.isEmpty ? "" : Self.safeFTSQueryExpression(from: cleanQuery)

        return queue.sync {
            guard let db else { return [] }
            var candidates: [Int64: (rec: LearningEpisodeRecord, score: Double)] = [:]

            // 1. FTS5 match on learning_episodes
            if !ftsExpr.isEmpty {
                let sql = hasPid
                    ? """
                      SELECT e.id, e.project_id, e.signature_hash, e.category, e.agent_role, e.trigger_pattern,
                             e.failure_context, e.root_cause, e.avoidance_rule, e.verified_fix,
                             e.severity, e.repeat_count, e.recalled_count, e.resolved, e.created_at, e.last_seen_at
                      FROM learning_episodes_fts f
                      JOIN learning_episodes e ON e.id = f.rowid
                      WHERE learning_episodes_fts MATCH ? AND e.project_id = ?
                      ORDER BY bm25(learning_episodes_fts) LIMIT 16;
                      """
                    : """
                      SELECT e.id, e.project_id, e.signature_hash, e.category, e.agent_role, e.trigger_pattern,
                             e.failure_context, e.root_cause, e.avoidance_rule, e.verified_fix,
                             e.severity, e.repeat_count, e.recalled_count, e.resolved, e.created_at, e.last_seen_at
                      FROM learning_episodes_fts f
                      JOIN learning_episodes e ON e.id = f.rowid
                      WHERE learning_episodes_fts MATCH ?
                      ORDER BY bm25(learning_episodes_fts) LIMIT 16;
                      """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, ftsExpr, -1, Self.sqliteTransient)
                    if hasPid, let pid { sqlite3_bind_text(stmt, 2, pid, -1, Self.sqliteTransient) }
                    var rank = 0
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let rec = readLearningRow(stmt)
                        let s = 1.0 / Double(20 + rank) + Double(rec.repeatCount) * 0.12 + Double(rec.severity) * 0.08
                        candidates[rec.id] = (rec, s)
                        rank += 1
                    }
                }
                sqlite3_finalize(stmt)
            }

            // 2. Active project + critical unresolved/repeated episodes (weighted by Trigram similarity + repeat_count)
            let scanSQL = hasPid
                ? """
                  SELECT id, project_id, signature_hash, category, agent_role, trigger_pattern,
                         failure_context, root_cause, avoidance_rule, verified_fix,
                         severity, repeat_count, recalled_count, resolved, created_at, last_seen_at
                  FROM learning_episodes
                  WHERE project_id = ?
                  ORDER BY severity DESC, repeat_count DESC, last_seen_at DESC LIMIT 50;
                  """
                : """
                  SELECT id, project_id, signature_hash, category, agent_role, trigger_pattern,
                         failure_context, root_cause, avoidance_rule, verified_fix,
                         severity, repeat_count, recalled_count, resolved, created_at, last_seen_at
                  FROM learning_episodes
                  ORDER BY severity DESC, repeat_count DESC, last_seen_at DESC LIMIT 50;
                  """
            var sStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, scanSQL, -1, &sStmt, nil) == SQLITE_OK {
                if hasPid, let pid { sqlite3_bind_text(sStmt, 1, pid, -1, Self.sqliteTransient) }
                while sqlite3_step(sStmt) == SQLITE_ROW {
                    let rec = readLearningRow(sStmt)
                    let sim: Double = qTri.isEmpty
                        ? 0.20
                        : Double(Self.cosineSimilarity(qTri, Self.computeTrigramVector("\(rec.triggerPattern) \(rec.avoidanceRule) \(rec.rootCause)")))
                    let criticalBonus: Double = (!rec.resolved || rec.repeatCount >= 2 || rec.severity >= 3) ? 0.14 : 0.0
                    let total = sim + criticalBonus + Double(min(6, rec.repeatCount)) * 0.06 + Double(rec.severity) * 0.05
                    if sim >= 0.09 || rec.repeatCount >= 2 || rec.severity >= 3 {
                        if let existing = candidates[rec.id] {
                            candidates[rec.id] = (rec, existing.score + total)
                        } else {
                            candidates[rec.id] = (rec, total)
                        }
                    }
                }
            }
            sqlite3_finalize(sStmt)

            let picked = candidates.values
                .sorted { $0.score > $1.score }
                .prefix(max(1, limit))
                .map(\.rec)

            if incrementRecallCount && !picked.isEmpty {
                for rec in picked {
                    var uStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, "UPDATE learning_episodes SET recalled_count = recalled_count + 1 WHERE id = ?;", -1, &uStmt, nil) == SQLITE_OK {
                        sqlite3_bind_int64(uStmt, 1, rec.id)
                        sqlite3_step(uStmt)
                    }
                    sqlite3_finalize(uStmt)
                }
            }
            return Array(picked)
        }
    }

    func formatPreventiveLessonsBlock(query: String, projectId: String?, maxChars: Int = 1100) -> String {
        let items = recallPreventiveLessons(query: query, projectId: projectId, limit: 5, incrementRecallCount: true)
        guard !items.isEmpty else { return "" }
        var lines: [String] = []
        var used = 0
        for item in items {
            let sevBadge = item.severity >= 3 ? "KRİTİK" : (item.severity == 2 ? "UYARI" : "NOT")
            let repTag = item.repeatCount > 1 ? " · \(item.repeatCount)x görüldü" : ""
            let fixPart = item.verifiedFix.isEmpty ? "" : " | Doğrulanan çözüm: \(String(item.verifiedFix.prefix(140)))"
            let row = "- [\(sevBadge) · \(item.category.badgeLabel)\(repTag)] \(String(item.triggerPattern.prefix(90))) → Kural: \(String(item.avoidanceRule.prefix(170)))\(fixPart)"
            let separatorCost = lines.isEmpty ? 0 : 1
            if used + separatorCost + row.count > maxChars { break }
            lines.append(row)
            used += separatorCost + row.count
        }
        return lines.joined(separator: "\n")
    }

    func recordUsageEntry(
        projectId: String = "default",
        agentId: UUID,
        agentName: String,
        providerKind: String,
        modelId: String,
        isFreeTier: Bool,
        promptTokens: Int,
        cachedTokens: Int,
        completionTokens: Int,
        estimatedCostUSD: Double,
        latencyMs: Int,
        createdAt: Date = Date()
    ) {
        let pid = projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : projectId
        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO usage_ledger(
                project_id, agent_id, agent_name, provider_kind, model_id,
                is_free_tier, prompt_tokens, cached_tokens, completion_tokens,
                estimated_cost_usd, latency_ms, created_at
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, pid, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, agentId.uuidString, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, agentName, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, providerKind, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 5, modelId, -1, Self.sqliteTransient)
                sqlite3_bind_int(stmt, 6, isFreeTier ? 1 : 0)
                sqlite3_bind_int(stmt, 7, Int32(max(0, promptTokens)))
                sqlite3_bind_int(stmt, 8, Int32(max(0, cachedTokens)))
                sqlite3_bind_int(stmt, 9, Int32(max(0, completionTokens)))
                sqlite3_bind_double(stmt, 10, max(0.0, estimatedCostUSD))
                sqlite3_bind_int(stmt, 11, Int32(max(0, latencyMs)))
                sqlite3_bind_double(stmt, 12, createdAt.timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func usageSummary(projectId: String? = nil) -> UsageLedgerSummary {
        let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPid = (pid != nil && !pid!.isEmpty)
        return queue.sync {
            guard let db else { return .empty }
            let whereSQL = hasPid ? " WHERE project_id = ?" : ""
            let sql = """
            SELECT COUNT(*),
                   COALESCE(SUM(is_free_tier), 0),
                   COALESCE(SUM(prompt_tokens), 0),
                   COALESCE(SUM(cached_tokens), 0),
                   COALESCE(SUM(completion_tokens), 0),
                   COALESCE(SUM(estimated_cost_usd), 0),
                   COALESCE(AVG(latency_ms), 0)
            FROM usage_ledger\(whereSQL);
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .empty }
            if hasPid, let pid { sqlite3_bind_text(stmt, 1, pid, -1, Self.sqliteTransient) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return .empty }
            return UsageLedgerSummary(
                totalCalls: Int(sqlite3_column_int64(stmt, 0)),
                freeTierCalls: Int(sqlite3_column_int64(stmt, 1)),
                totalPromptTokens: Int(sqlite3_column_int64(stmt, 2)),
                totalCachedTokens: Int(sqlite3_column_int64(stmt, 3)),
                totalCompletionTokens: Int(sqlite3_column_int64(stmt, 4)),
                totalCostUSD: sqlite3_column_double(stmt, 5),
                avgLatencyMs: Int(sqlite3_column_double(stmt, 6))
            )
        }
    }

    func fetchRecentUsage(projectId: String? = nil, limit: Int = 25) -> [UsageLedgerRecord] {
        let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPid = (pid != nil && !pid!.isEmpty)
        return queue.sync {
            guard let db else { return [] }
            let whereSQL = hasPid ? " WHERE project_id = ?" : ""
            let sql = """
            SELECT id, project_id, agent_id, agent_name, provider_kind, model_id,
                   is_free_tier, prompt_tokens, cached_tokens, completion_tokens,
                   estimated_cost_usd, latency_ms, created_at
            FROM usage_ledger\(whereSQL)
            ORDER BY id DESC LIMIT ?;
            """
            var stmt: OpaquePointer?
            var out: [UsageLedgerRecord] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                var bIdx: Int32 = 1
                if hasPid, let pid { sqlite3_bind_text(stmt, bIdx, pid, -1, Self.sqliteTransient); bIdx += 1 }
                sqlite3_bind_int(stmt, bIdx, Int32(max(1, limit)))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(UsageLedgerRecord(
                        id: sqlite3_column_int64(stmt, 0),
                        projectId: columnText(stmt, 1),
                        agentId: columnText(stmt, 2),
                        agentName: columnText(stmt, 3),
                        providerKind: columnText(stmt, 4),
                        modelId: columnText(stmt, 5),
                        isFreeTier: sqlite3_column_int(stmt, 6) == 1,
                        promptTokens: Int(sqlite3_column_int(stmt, 7)),
                        cachedTokens: Int(sqlite3_column_int(stmt, 8)),
                        completionTokens: Int(sqlite3_column_int(stmt, 9)),
                        estimatedCostUSD: sqlite3_column_double(stmt, 10),
                        latencyMs: Int(sqlite3_column_int(stmt, 11)),
                        createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
                    ))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    func recordEditCheckpoint(
        id: String = UUID().uuidString,
        projectId: String = "default",
        editGroupId: String,
        gitRef: String = "",
        label: String,
        files: [String]
    ) {
        let pid = projectId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : projectId
        let filesData = (try? JSONEncoder().encode(files)) ?? Data("[]".utf8)
        let filesJSON = String(data: filesData, encoding: .utf8) ?? "[]"
        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO edit_checkpoints(id, project_id, edit_group_id, git_ref, label, files_json, created_at, rolled_back)
            VALUES(?, ?, ?, ?, ?, ?, ?, 0)
            ON CONFLICT(id) DO UPDATE SET
                label = excluded.label,
                files_json = excluded.files_json,
                git_ref = excluded.git_ref;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, id, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, pid, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, editGroupId, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, gitRef, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 5, String(label.prefix(200)), -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 6, filesJSON, -1, Self.sqliteTransient)
                sqlite3_bind_double(stmt, 7, Date().timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func markCheckpointRolledBack(editGroupId: String) {
        let gid = editGroupId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !gid.isEmpty else { return }
        queue.sync {
            guard let db else { return }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "UPDATE edit_checkpoints SET rolled_back = 1 WHERE edit_group_id = ? OR id = ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, gid, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, gid, -1, Self.sqliteTransient)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func fetchEditCheckpoints(projectId: String? = nil, limit: Int = 30) -> [EditCheckpointRecord] {
        let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPid = (pid != nil && !pid!.isEmpty)
        return queue.sync {
            guard let db else { return [] }
            let whereSQL = hasPid ? " WHERE project_id = ?" : ""
            let sql = "SELECT id, project_id, edit_group_id, git_ref, label, files_json, created_at, rolled_back FROM edit_checkpoints\(whereSQL) ORDER BY created_at DESC LIMIT ?;"
            var stmt: OpaquePointer?
            var out: [EditCheckpointRecord] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                var bIdx: Int32 = 1
                if hasPid, let pid { sqlite3_bind_text(stmt, bIdx, pid, -1, Self.sqliteTransient); bIdx += 1 }
                sqlite3_bind_int(stmt, bIdx, Int32(max(1, limit)))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(EditCheckpointRecord(
                        id: columnText(stmt, 0),
                        projectId: columnText(stmt, 1),
                        editGroupId: columnText(stmt, 2),
                        gitRef: columnText(stmt, 3),
                        label: columnText(stmt, 4),
                        filesJSON: columnText(stmt, 5),
                        createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                        rolledBack: sqlite3_column_int(stmt, 7) == 1
                    ))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    private func readLearningRow(_ stmt: OpaquePointer?) -> LearningEpisodeRecord {
        let cat = LearningCategory(rawValue: columnText(stmt, 3)) ?? .struggle
        return LearningEpisodeRecord(
            id: sqlite3_column_int64(stmt, 0),
            projectId: columnText(stmt, 1),
            signatureHash: columnText(stmt, 2),
            category: cat,
            agentRole: columnText(stmt, 4),
            triggerPattern: columnText(stmt, 5),
            failureContext: columnText(stmt, 6),
            rootCause: columnText(stmt, 7),
            avoidanceRule: columnText(stmt, 8),
            verifiedFix: columnText(stmt, 9),
            severity: Int(sqlite3_column_int(stmt, 10)),
            repeatCount: Int(sqlite3_column_int(stmt, 11)),
            recalledCount: Int(sqlite3_column_int(stmt, 12)),
            resolved: sqlite3_column_int(stmt, 13) == 1,
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 14)),
            lastSeenAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 15))
        )
    }

    // MARK: - Private SQLite Helpers

    private func ensureColumnExists(handle: OpaquePointer, table: String, column: String, definition: String) {
        var stmt: OpaquePointer?
        var exists = false
        if sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if columnText(stmt, 1).caseInsensitiveCompare(column) == .orderedSame {
                    exists = true
                    break
                }
            }
        }
        sqlite3_finalize(stmt)
        if !exists {
            sqlite3_exec(handle, "ALTER TABLE \(table) ADD COLUMN \(column) \(definition);", nil, nil, nil)
        }
    }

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
        CREATE TABLE IF NOT EXISTS projects (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            root_path TEXT UNIQUE NOT NULL,
            platform_kind TEXT NOT NULL,
            created_at REAL NOT NULL,
            last_opened_at REAL NOT NULL
        );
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
            is_compacted INTEGER NOT NULL DEFAULT 0,
            project_id TEXT NOT NULL DEFAULT 'default'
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
            created_at REAL NOT NULL,
            project_id TEXT NOT NULL DEFAULT 'default'
        );
        CREATE TABLE IF NOT EXISTS learning_episodes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            project_id TEXT NOT NULL DEFAULT 'default',
            signature_hash TEXT NOT NULL,
            category TEXT NOT NULL,
            agent_role TEXT NOT NULL,
            trigger_pattern TEXT NOT NULL,
            failure_context TEXT NOT NULL,
            root_cause TEXT NOT NULL,
            avoidance_rule TEXT NOT NULL,
            verified_fix TEXT NOT NULL DEFAULT '',
            severity INTEGER NOT NULL DEFAULT 2,
            repeat_count INTEGER NOT NULL DEFAULT 1,
            recalled_count INTEGER NOT NULL DEFAULT 0,
            resolved INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL,
            last_seen_at REAL NOT NULL,
            UNIQUE(project_id, signature_hash)
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS learning_episodes_fts USING fts5(
            trigger_pattern, root_cause, avoidance_rule, verified_fix,
            content='learning_episodes',
            content_rowid='id',
            tokenize='unicode61 remove_diacritics 0'
        );
        CREATE TRIGGER IF NOT EXISTS learning_ai AFTER INSERT ON learning_episodes BEGIN
            INSERT INTO learning_episodes_fts(rowid, trigger_pattern, root_cause, avoidance_rule, verified_fix)
            VALUES (new.id, new.trigger_pattern, new.root_cause, new.avoidance_rule, new.verified_fix);
        END;
        CREATE TRIGGER IF NOT EXISTS learning_ad AFTER DELETE ON learning_episodes BEGIN
            INSERT INTO learning_episodes_fts(learning_episodes_fts, rowid, trigger_pattern, root_cause, avoidance_rule, verified_fix)
            VALUES('delete', old.id, old.trigger_pattern, old.root_cause, old.avoidance_rule, old.verified_fix);
        END;
        CREATE TRIGGER IF NOT EXISTS learning_au AFTER UPDATE ON learning_episodes BEGIN
            INSERT INTO learning_episodes_fts(learning_episodes_fts, rowid, trigger_pattern, root_cause, avoidance_rule, verified_fix)
            VALUES('delete', old.id, old.trigger_pattern, old.root_cause, old.avoidance_rule, old.verified_fix);
            INSERT INTO learning_episodes_fts(rowid, trigger_pattern, root_cause, avoidance_rule, verified_fix)
            VALUES (new.id, new.trigger_pattern, new.root_cause, new.avoidance_rule, new.verified_fix);
        END;
        CREATE TABLE IF NOT EXISTS usage_ledger (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            project_id TEXT NOT NULL DEFAULT 'default',
            agent_id TEXT NOT NULL,
            agent_name TEXT NOT NULL,
            provider_kind TEXT NOT NULL,
            model_id TEXT NOT NULL,
            is_free_tier INTEGER NOT NULL DEFAULT 0,
            prompt_tokens INTEGER NOT NULL DEFAULT 0,
            cached_tokens INTEGER NOT NULL DEFAULT 0,
            completion_tokens INTEGER NOT NULL DEFAULT 0,
            estimated_cost_usd REAL NOT NULL DEFAULT 0,
            latency_ms INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS edit_checkpoints (
            id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL DEFAULT 'default',
            edit_group_id TEXT NOT NULL,
            git_ref TEXT NOT NULL DEFAULT '',
            label TEXT NOT NULL,
            files_json TEXT NOT NULL,
            created_at REAL NOT NULL,
            rolled_back INTEGER NOT NULL DEFAULT 0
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

        // Safe upgrade for existing v4 databases: add `project_id` before creating scoped indexes.
        ensureColumnExists(handle: handle, table: "messages", column: "project_id", definition: "TEXT NOT NULL DEFAULT 'default'")
        ensureColumnExists(handle: handle, table: "bug_recipes", column: "project_id", definition: "TEXT NOT NULL DEFAULT 'default'")

        let postMigrateIndexes = """
        CREATE INDEX IF NOT EXISTS idx_messages_project_time ON messages(project_id, created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_recipes_project ON bug_recipes(project_id, verified, id DESC);
        CREATE INDEX IF NOT EXISTS idx_learning_project_seen ON learning_episodes(project_id, resolved, severity DESC, last_seen_at DESC);
        CREATE INDEX IF NOT EXISTS idx_usage_project_time ON usage_ledger(project_id, created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_checkpoints_project_time ON edit_checkpoints(project_id, created_at DESC);
        """
        sqlite3_exec(handle, postMigrateIndexes, nil, nil, nil)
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
        env["PYTHONWARNINGS"] = "ignore::UserWarning:multiprocessing.resource_tracker"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ClawOffice", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("retrieval-bridge.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let logHandle = try? FileHandle(forWritingTo: logURL) {
            _ = try? logHandle.seekToEnd()
            p.standardOutput = logHandle
            p.standardError = logHandle
        } else {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        guard (try? p.run()) != nil else { return false }
        ProcessSupervisor.shared.register(
            pid: p.processIdentifier,
            label: "retrieval_bridge",
            expectedExecutableSubstring: "python"
        )
        for _ in 0..<18 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if await fetchRetrievalSidecarStatus() != nil {
                return true
            }
        }
        return false
    }

    /// Non-blocking neural reranker call (`127.0.0.1:8766`); uses 1.8s budget so MPS Qwen3-0.6B inference completes reliably.
    static func queryRetrievalSidecarIfReachable(
        endpoint: String = "http://127.0.0.1:8766",
        query: String,
        documents: [String],
        authToken: String? = nil
    ) async -> [Int]? {
        guard !documents.isEmpty, let url = URL(string: "\(endpoint)/rerank") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.8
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

    static func detectQueryDomainHints(_ rawQuery: String) -> (domains: Set<String>, expandedTerms: [String]) {
        let low = normalizeTurkish(rawQuery)
        var domains = Set<String>()
        var expanded: [String] = []
        if low.contains("swiftui") || low.contains("ios") || low.contains("xcode") || low.contains("simctl") || low.contains("iphone")
            || low.contains("macos") || low.contains("appkit") || low.contains("wkwebview") || low.contains("navigationsplitview") {
            domains.formUnion(["app_studio_ios", "swift_synthesis"])
            expanded.append(contentsOf: ["swiftui", "ios", "macos", "navigationstack", "observable"])
        } else if low.contains("swift") || low.contains("actor") || low.contains("concurrency") || low.contains("sendable")
            || low.contains("gelistir") || low.contains("uygulama") || low.contains("patch") {
            domains.formUnion(["swift_synthesis", "app_studio_ios"])
            expanded.append(contentsOf: ["patch_file", "swift", "sendable"])
        }
        if low.contains("swarm") || low.contains("ajan") || low.contains("ekip") || low.contains("hire")
            || low.contains("delegate") || low.contains("mcp") || low.contains("tool") || low.contains("arac") {
            domains.formUnion(["mcp_tool", "tool_calling"])
            expanded.append(contentsOf: ["hire_agent", "run_swarm", "delegate"])
        }
        if low.contains("next") || low.contains("react") || low.contains("vite") || low.contains("tailwind") || low.contains("web") || low.contains("html") || low.contains("css") || low.contains("arayuz") || low.contains("arayüz") || low.contains("ekran") || low.contains("tasar") {
            domains.formUnion(["app_studio_web", "app_studio_ui", "ui_svg_artifacts"])
            expanded.append(contentsOf: ["ui", "layout", "responsive", "wcag", "svg"])
        }
        if low.contains("hig") || low.contains("ux") || low.contains("ui") || low.contains("appicon") || low.contains("ikon") || low.contains("icon") || low.contains("glass") {
            domains.formUnion(["app_studio_ui", "ui_svg_artifacts", "app_studio_ios"])
            expanded.append(contentsOf: ["hig", "spacing", "contrast", "svg"])
        }
        if low.contains("hata") || low.contains("bug") || low.contains("crash") || low.contains("fix") || low.contains("onar") || low.contains("build") || low.contains("test") {
            domains.insert("bug_repair")
        }
        if low.contains("sqlite") || low.contains("veritaban") || low.contains("fts5") || low.contains("rag") || low.contains("corpus") || low.contains("rerank") || low.contains("expo") || low.contains("backend") {
            domains.formUnion(["app_studio_backend", "mcp_tool"])
            expanded.append(contentsOf: ["sqlite", "wal", "fts5"])
        }
        if low.contains("guvenlik") || low.contains("güvenlik") || low.contains("secret") || low.contains("keychain") || low.contains("ssrf") || low.contains("pii") || low.contains("sil") || low.contains("rm") {
            domains.insert("security_pii")
            expanded.append(contentsOf: ["security", "keychain", "redaction"])
        }
        if low.contains("oyun") || low.contains("game") || low.contains("spritekit") || low.contains("realitykit")
            || low.contains("metal") || low.contains("skscene") || low.contains("arcade") || low.contains("puzzle")
            || low.contains("roguelike") || low.contains("retention") || low.contains("monetiz") || low.contains("tutar")
            || low.contains("hybrid") || low.contains("hypercasual") || low.contains("ftue") || low.contains("juice")
            || low.contains("ekonomi") || low.contains("storekit") || low.contains("gamekit") || low.contains("gamecenter")
            || low.contains("haptic") || low.contains("iap") || low.contains("aso") || low.contains("fps") || low.contains("promotion")
            || low.contains("unity") || low.contains("csharp") || low.contains("urp") || low.contains("il2cpp")
            || low.contains("monobehaviour") || low.contains("addressables") || low.contains("scriptableobject") {
            domains.formUnion(["ios_game_market", "ios_game_design", "ios_game_engineering", "ios_game_services"])
            if low.contains("unity") || low.contains("csharp") || low.contains("urp") || low.contains("il2cpp")
                || low.contains("monobehaviour") || low.contains("addressables") || low.contains("scriptableobject") {
                domains.insert("ios_game_unity")
                expanded.append(contentsOf: ["unity", "urp", "il2cpp", "objectpool", "nonalloc"])
            }
            expanded.append(contentsOf: ["spritekit", "realitykit", "retention", "monetization", "storekit", "gamekit", "haptics"])
        }
        return (domains, expanded)
    }

    static func focusedFTSQueryExpression(from query: String) -> String {
        let cleaned = normalizeTurkish(query)
        let tokens = cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 }
        var unique: [String] = []
        for t in tokens where !unique.contains(t) {
            unique.append(t)
            if unique.count >= 4 { break }
        }
        guard unique.count >= 2 else { return "" }
        return unique.prefix(3).map { "\"\($0)\"*" }.joined(separator: " AND ")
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
            let domain: String
            let title: String
            let ftsRank: Int
            let vdspSim: Float
            let denseSim: Float?
            let qualityScore: Double
        }

        let domainHints = Self.detectQueryDomainHints(ftsQuery.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "*", with: ""))
        var candidates: [CorpusCandidate] = []
        var seenRowIds = Set<Int64>()

        func appendCorpusRows(sql: String, matchExpr: String, startRank: Int) -> Int {
            var stmt: OpaquePointer?
            var rank = startRank
            if sqlite3_prepare_v2(cdb, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, matchExpr, -1, Self.sqliteTransient)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let rowId = sqlite3_column_int64(stmt, 0)
                    guard seenRowIds.insert(rowId).inserted else { continue }
                    let cid = "corpus:\(rowId)"
                    let domain = columnText(stmt, 1)
                    let title = columnText(stmt, 2)
                    let body = columnText(stmt, 3)
                    let quality = supportsV4Vectors ? max(0.2, sqlite3_column_double(stmt, 6)) : 1.0
                    let storedTri = supportsV4Vectors ? Self.readFloat16Blob(stmt, column: 4) : nil
                    let docTri = storedTri ?? Self.computeTrigramVector("\(title) \(String(body.prefix(500)))")
                    let vdspSim = Self.cosineSimilarity(trigramQuery, docTri)
                    let denseSim: Float? = supportsV4Vectors
                        ? Self.readFloat16Blob(stmt, column: 5).map { Self.cosineSimilarity(denseQuery, $0) }
                        : nil
                    let hit = MemorySearchHit(
                        id: cid, source: "corpus", agentName: domain, role: title,
                        snippet: "[\(title)] " + String(body.prefix(520)), score: Double(vdspSim), timestamp: Date()
                    )
                    candidates.append(CorpusCandidate(
                        hit: hit, domain: domain, title: title, ftsRank: rank,
                        vdspSim: vdspSim, denseSim: denseSim, qualityScore: quality
                    ))
                    rank += 1
                }
            }
            sqlite3_finalize(stmt)
            return rank
        }

        // Stage A: High-precision AND phrase pass so multi-concept queries find exact intersections first
        let focusedExpr = Self.focusedFTSQueryExpression(from: ftsQuery.replacingOccurrences(of: " OR ", with: " ").replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "*", with: ""))
        if !focusedExpr.isEmpty {
            let focusedSQL = supportsV4Vectors
                ? "SELECT c.id, c.domain, c.title, c.body, c.trigram_vec, c.dense_vec, c.quality_score FROM (SELECT rowid, bm25(chunks_fts) AS f_rank FROM chunks_fts WHERE chunks_fts MATCH ? LIMIT 250) f JOIN chunks c ON c.id = f.rowid ORDER BY f.f_rank LIMIT 32"
                : "SELECT c.id, c.domain, c.title, c.body FROM (SELECT rowid, bm25(chunks_fts) AS f_rank FROM chunks_fts WHERE chunks_fts MATCH ? LIMIT 200) f JOIN chunks c ON c.id = f.rowid ORDER BY f.f_rank LIMIT 20"
            _ = appendCorpusRows(sql: focusedSQL, matchExpr: focusedExpr, startRank: 0)
        }

        // Stage B: Broad OR FTS5 recall pass including bilingual domain expansion terms (bounded inner FTS scan so common tokens never scan 260K+ rows on main thread)
        let expandedSuffix = domainHints.expandedTerms.prefix(3).map { "\"\($0)\"*" }.joined(separator: " OR ")
        let broadExpr = [ftsQuery, expandedSuffix].filter { !$0.isEmpty }.joined(separator: " OR ")
        if !broadExpr.isEmpty && candidates.count < 48 {
            let broadSQL = supportsV4Vectors
                ? "SELECT c.id, c.domain, c.title, c.body, c.trigram_vec, c.dense_vec, c.quality_score FROM (SELECT rowid, bm25(chunks_fts) AS f_rank FROM chunks_fts WHERE chunks_fts MATCH ? LIMIT 300) f JOIN chunks c ON c.id = f.rowid ORDER BY f.f_rank LIMIT 48"
                : "SELECT c.id, c.domain, c.title, c.body FROM (SELECT rowid, bm25(chunks_fts) AS f_rank FROM chunks_fts WHERE chunks_fts MATCH ? LIMIT 200) f JOIN chunks c ON c.id = f.rowid ORDER BY f.f_rank LIMIT 24"
            _ = appendCorpusRows(sql: broadSQL, matchExpr: broadExpr, startRank: candidates.count)
        }

        // Blend high-quality domain-curated chunks via index (or stratify fallback when FTS5 recall is sparse)
        let shouldScanDomains = supportsV4Vectors && (candidates.count < 3 || !domainHints.domains.isEmpty)
        if shouldScanDomains {
            let hasDomainIndex = singleIntQuery(
                db: cdb,
                sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND tbl_name='chunks' AND lower(coalesce(sql,'')) LIKE '%domain%';"
            ) > 0
            let targetDomains = domainHints.domains.isEmpty
                ? ["app_studio_ios", "ios_game_unity", "ios_game_design", "ios_game_engineering", "ios_game_market", "ios_game_services", "app_studio_web", "app_studio_ui", "app_studio_backend", "swift_synthesis"]
                : Array(domainHints.domains)
            let perDomainLimit = candidates.count < 3 ? 45 : 16
            var rank = candidates.count
            let scanSql = hasDomainIndex
                ? "SELECT id, domain, title, body, trigram_vec, dense_vec, quality_score FROM chunks WHERE domain = ? ORDER BY quality_score DESC, id DESC LIMIT \(perDomainLimit)"
                : "SELECT id, domain, title, body, trigram_vec, dense_vec, quality_score FROM chunks WHERE domain = ? ORDER BY id DESC LIMIT \(perDomainLimit)"
            for dom in targetDomains.prefix(6) {
                var sStmt: OpaquePointer?
                if sqlite3_prepare_v2(cdb, scanSql, -1, &sStmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(sStmt, 1, dom, -1, Self.sqliteTransient)
                    while sqlite3_step(sStmt) == SQLITE_ROW {
                        let rowId = sqlite3_column_int64(sStmt, 0)
                        guard seenRowIds.insert(rowId).inserted else { continue }
                        let cid = "corpus:\(rowId)"
                        let domain = columnText(sStmt, 1)
                        let title = columnText(sStmt, 2)
                        let body = columnText(sStmt, 3)
                        let quality = max(0.2, sqlite3_column_double(sStmt, 6))
                        let docTri = Self.readFloat16Blob(sStmt, column: 4) ?? Self.computeTrigramVector("\(title) \(String(body.prefix(500)))")
                        let vdspSim = Self.cosineSimilarity(trigramQuery, docTri)
                        let denseSim = Self.readFloat16Blob(sStmt, column: 5).map { Self.cosineSimilarity(denseQuery, $0) }
                        if vdspSim >= 0.08 || (denseSim ?? 0) >= 0.11 {
                            let hit = MemorySearchHit(
                                id: cid, source: "corpus", agentName: domain, role: title,
                                snippet: "[\(title)] " + String(body.prefix(520)), score: Double(max(vdspSim, denseSim ?? 0)), timestamp: Date()
                            )
                            candidates.append(CorpusCandidate(
                                hit: hit, domain: domain, title: title, ftsRank: rank,
                                vdspSim: vdspSim, denseSim: denseSim, qualityScore: quality
                            ))
                            rank += 1
                        }
                    }
                }
                sqlite3_finalize(sStmt)
            }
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

        var scored: [(hit: MemorySearchHit, score: Float, titleKey: String)] = candidates.enumerated().map { idx, cand in
            let ftsRRF = 1.0 / Double(60 + cand.ftsRank)
            let vdspRRF = 1.0 / Double(60 + (vdspRankByIdx[idx] ?? idx))
            var combined: Double
            if hasDenseSignal, let denseRank = denseRankByIdx[idx] {
                let denseRRF = 1.0 / Double(60 + denseRank)
                combined = 0.35 * ftsRRF + 0.25 * vdspRRF + 0.40 * denseRRF
            } else {
                combined = 0.55 * ftsRRF + 0.45 * vdspRRF
            }
            if cand.qualityScore > 1.0 {
                combined += min(0.004, (cand.qualityScore - 1.0) * 0.008)
            }
            if domainHints.domains.contains(cand.domain) {
                combined += 0.004
            }
            let boostedHit = MemorySearchHit(
                id: cand.hit.id, source: cand.hit.source, agentName: cand.hit.agentName,
                role: cand.hit.role, snippet: cand.hit.snippet, score: combined, timestamp: cand.hit.timestamp
            )
            return (boostedHit, Float(combined), cand.title.lowercased())
        }

        // Merge verified corpus bug_recipes via bug_recipes_fts (when present) + recent verified rows
        var seenRecipeIds = Set<Int64>()
        let hasRecipesFTS = singleIntQuery(
            db: cdb,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='bug_recipes_fts';"
        ) > 0
        func evaluateRecipeRow(_ stmt: OpaquePointer?, ftsBoost: Double) {
            let idVal = sqlite3_column_int64(stmt, 0)
            guard seenRecipeIds.insert(idVal).inserted else { return }
            let rid = "corpus-recipe:\(idVal)"
            let pat = columnText(stmt, 1)
            let fix = columnText(stmt, 2)
            let lang = columnText(stmt, 3)
            let triSim = Self.cosineSimilarity(trigramQuery, Self.computeTrigramVector("\(pat) \(fix)"))
            let denseSim = Self.cosineSimilarity(denseQuery, Self.computeDenseQueryVector("\(pat) \(fix)", domainHint: lang))
            let combinedSim = 0.5 * triSim + 0.5 * denseSim
            if combinedSim >= 0.12 || ftsBoost > 0 {
                let finalScore = 0.02 + ftsBoost + Double(combinedSim) * 0.03
                scored.append((MemorySearchHit(
                    id: rid, source: "recipe", agentName: "CorpusRecipe(\(lang))", role: "recipe",
                    snippet: "Hata: \(pat) → Çözüm: \(fix)", score: finalScore, timestamp: Date()
                ), Float(finalScore), "recipe:\(rid)"))
            }
        }
        if hasRecipesFTS && !ftsQuery.isEmpty {
            let ftsRSql = "SELECT b.id, b.pattern, b.fix_recipe, b.language FROM (SELECT rowid, bm25(bug_recipes_fts) AS r FROM bug_recipes_fts WHERE bug_recipes_fts MATCH ? LIMIT 24) f JOIN bug_recipes b ON b.id = f.rowid WHERE b.verified = 1 ORDER BY f.r LIMIT 16"
            var rfStmt: OpaquePointer?
            if sqlite3_prepare_v2(cdb, ftsRSql, -1, &rfStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(rfStmt, 1, ftsQuery, -1, Self.sqliteTransient)
                while sqlite3_step(rfStmt) == SQLITE_ROW {
                    evaluateRecipeRow(rfStmt, ftsBoost: 0.008)
                }
            }
            sqlite3_finalize(rfStmt)
        }
        let rSql = "SELECT id, pattern, fix_recipe, language FROM bug_recipes WHERE verified = 1 ORDER BY id DESC LIMIT 120"
        var rStmt: OpaquePointer?
        if sqlite3_prepare_v2(cdb, rSql, -1, &rStmt, nil) == SQLITE_OK {
            while sqlite3_step(rStmt) == SQLITE_ROW {
                evaluateRecipeRow(rStmt, ftsBoost: 0.0)
            }
        }
        sqlite3_finalize(rStmt)

        // Diversity deduplication so duplicate titles don't crowd out complementary context
        var seenTitleKeys = Set<String>()
        var diverseOut: [MemorySearchHit] = []
        for item in scored.sorted(by: { $0.score > $1.score }) {
            let prefixKey = String(item.titleKey.prefix(36))
            if seenTitleKeys.insert(prefixKey).inserted {
                diverseOut.append(item.hit)
                if diverseOut.count >= limit { break }
            }
        }
        return diverseOut
    }

    static func safeFTSQueryExpression(from query: String) -> String {
        let stopWords: Set<String> = [
            "ve", "de", "da", "ki", "mi", "mu", "et", "bu", "su", "şu", "ne", "bir", "ile", "gibi", "icin", "için",
            "ama", "fakat", "veya", "yada", "olan", "olarak", "icinde", "icindeki", "coz", "çöz", "var", "yok",
            "the", "and", "for", "with", "from", "this", "that", "into", "are", "was", "not", "all", "can", "how"
        ]
        let cleaned = normalizeTurkish(query)
        let asciiTokens = cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stopWords.contains($0) }
        // Preserve dotless Turkish `ı` variant alongside ASCII `i` so FTS5 unicode61 matches both forms
        let dotlessFolded = query
            .replacingOccurrences(of: "İ", with: "i")
            .lowercased()
            .replacingOccurrences(of: "ç", with: "c")
            .replacingOccurrences(of: "ğ", with: "g")
            .replacingOccurrences(of: "ö", with: "o")
            .replacingOccurrences(of: "ş", with: "s")
            .replacingOccurrences(of: "ü", with: "u")
        let trTokens = dotlessFolded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stopWords.contains($0) }

        var unique: [String] = []
        var seenRaw: Set<String> = []
        for t in asciiTokens + trTokens {
            if seenRaw.insert(t).inserted {
                unique.append(t.count >= 4 ? "\"\(t)\"*" : "\"\(t)\"")
                if unique.count >= 12 { break }
            }
        }
        return unique.joined(separator: " OR ")
    }

    private func singleIntQuery(db: OpaquePointer, sql: String, bindText: String? = nil) -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if let bindText {
                sqlite3_bind_text(stmt, 1, bindText, -1, Self.sqliteTransient)
            }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int64(stmt, 0))
            }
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

    /// Clears conversational chat history (`messages` and `msg_vectors`) for a fresh UI session
    /// while preserving `projects`, `learning_episodes`, `bug_recipes`, `usage_ledger`, and `corpus_knowledge.sqlite`.
    func clearSessionMessages(projectId: String? = nil) {
        queue.sync {
            guard let db else { return }
            let cleanPid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if cleanPid.isEmpty {
                sqlite3_exec(db, "DELETE FROM msg_vectors;", nil, nil, nil)
                sqlite3_exec(db, "DELETE FROM messages;", nil, nil, nil)
            } else {
                var vStmt: OpaquePointer?
                let vSql = "DELETE FROM msg_vectors WHERE msg_id IN (SELECT id FROM messages WHERE project_id = ?);"
                if sqlite3_prepare_v2(db, vSql, -1, &vStmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(vStmt, 1, cleanPid, -1, Self.sqliteTransient)
                    sqlite3_step(vStmt)
                }
                sqlite3_finalize(vStmt)

                var mStmt: OpaquePointer?
                let mSql = "DELETE FROM messages WHERE project_id = ?;"
                if sqlite3_prepare_v2(db, mSql, -1, &mStmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(mStmt, 1, cleanPid, -1, Self.sqliteTransient)
                    sqlite3_step(mStmt)
                }
                sqlite3_finalize(mStmt)
            }
        }
    }
}
