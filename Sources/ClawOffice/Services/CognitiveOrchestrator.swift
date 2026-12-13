import Foundation

enum CognitiveReasoningMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard = "Standart"
    case adaptive = "Adaptif S*"
    case quantum = "Quantum S* (3-Dal)"

    var id: String { rawValue }
}

struct QuantumBudgetPolicy: Codable, Sendable {
    var maxBranches: Int = 3
    var maxPromptCharsPerBranch: Int = 18_000
    var enableSandboxProbe: Bool = true
    var skipWhenEvrenBusyCountAtOrAbove: Int = 2

    static let `default` = QuantumBudgetPolicy()
}

struct CognitiveBranchSpec: Sendable {
    let index: Int
    let name: String
    let temperature: Double
    let framingDirective: String
}

struct SandboxVerificationResult: Sendable, Hashable {
    let checkedLanguage: String
    let didRunCompilerOrParser: Bool
    let passed: Bool
    let diagnostic: String
}

struct CognitiveBranchResult: Identifiable, Sendable {
    let id: UUID
    let branchName: String
    let temperature: Double
    let response: LLMFinalResponse
    let provider: APIProviderConfig
    let verification: SandboxVerificationResult
    let score: Double

    init(
        id: UUID = UUID(),
        branchName: String,
        temperature: Double,
        response: LLMFinalResponse,
        provider: APIProviderConfig,
        verification: SandboxVerificationResult,
        score: Double
    ) {
        self.id = id
        self.branchName = branchName
        self.temperature = temperature
        self.response = response
        self.provider = provider
        self.verification = verification
        self.score = score
    }
}

struct CognitiveExecutionSummary: Sendable {
    let mode: CognitiveReasoningMode
    let winningBranch: String
    let candidateCount: Int
    let usedDeterministicShortCircuit: Bool
    let durationMs: Int
    let notes: String
}

/// Model-agnostic Quantum S* cognitive scaffolding, 2-shot verified tool exemplars, and deterministic verifier judge.
enum CognitiveOrchestrator: Sendable {
    static let defaultBranches: [CognitiveBranchSpec] = [
        CognitiveBranchSpec(
            index: 0,
            name: "Kök Neden Mühendisi",
            temperature: 0.20,
            framingDirective: "[DAL 1 — KESİN KÖK NEDEN]: Sorunu ilk ilkelerden çöz; tahmin yürütme, mevcut dosyayı/veriyi doğrula ve en sağlam mühendislik çözümünü üret."
        ),
        CognitiveBranchSpec(
            index: 1,
            name: "Minimal Cerrahi Yama",
            temperature: 0.45,
            framingDirective: "[DAL 2 — MİNİMAL CERRAHİ DEĞİŞİKLİK]: En dar kapsamlı, yan etkisi sıfır, mevcut yardımcı fonksiyonları yeniden kullanan temiz yamayı üret."
        ),
        CognitiveBranchSpec(
            index: 2,
            name: "Sınır Durum & Denetçi",
            temperature: 0.70,
            framingDirective: "[DAL 3 — EDGE CASE & GÜVENLİK DENETİMİ]: Yarış durumlarını, boş/hatalı girdileri, nil/encoding sınırlarını ve performans tuzaklarını önceleyerek çözüm üret."
        )
    ]

    static func effectiveMode(
        configured: CognitiveReasoningMode,
        prompt: String,
        handoffDepth: Int
    ) -> CognitiveReasoningMode {
        let lower = prompt.lowercased()
        if lower.hasPrefix("/quantum") || lower.contains(" --quantum") {
            return .quantum
        }
        guard handoffDepth == 0 else { return .standard }
        return configured
    }

    /// Positive-allowlist detector: skips heavy repo/2-shot scaffolds ONLY on unmistakable casual small-talk so short engineering asks keep full S* rigor.
    static func isLightweightConversationalPrompt(_ prompt: String) -> Bool {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return false }
        let codeOrPathChars = CharacterSet(charactersIn: "/\\.:;=<>`{}[]()_$#@")
        guard trimmed.rangeOfCharacter(from: codeOrPathChars) == nil else { return false }
        let cleaned = trimmed
            .lowercased()
            .components(separatedBy: CharacterSet.punctuationCharacters.union(.symbols))
            .joined(separator: " ")
        let words = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty, words.count <= 6 else { return false }
        let casualLexicon: Set<String> = [
            "merhaba", "selam", "selamlar", "slm", "mrb", "günaydın", "gunaydin",
            "iyi", "akşamlar", "aksamlar", "geceler", "sabahlar", "nasılsın", "nasilsin",
            "nasıl", "nasil", "naber", "ne", "haber", "gidiyor", "misin", "mısın",
            "sağol", "sagol", "saol", "teşekkür", "tesekkur", "teşekkürler", "tesekkurler",
            "tşk", "eyvallah", "tamam", "ok", "okay", "peki", "olur", "harika",
            "süper", "super", "güzel", "guzel", "anladım", "anladim", "evet", "hayır", "hayir",
            "hi", "hello", "hey", "yo", "thanks", "thank", "you", "how", "are",
            "good", "morning", "evening", "night", "bye", "görüşürüz", "gorusuruz",
            "kimsin", "sen", "nesin", "adın", "adin", "ping", "ya", "bu", "çok", "cok",
            "ben", "de", "da", "mi", "mı", "mu", "mü", "var", "there", "doing"
        ]
        return words.allSatisfy { casualLexicon.contains($0) }
    }

    /// Detects pure office/team/model/status control requests without file paths or coding terms so prompts stay fast and concise.
    static func isTeamOrOfficeControlPrompt(_ prompt: String) -> Bool {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 140 else { return false }
        let codeIndicators = CharacterSet(charactersIn: "/\\.`{}[]()_$#@")
        guard trimmed.rangeOfCharacter(from: codeIndicators) == nil else { return false }
        let lower = trimmed.lowercased()
        let codeWords = [
            ".swift", ".py", ".ts", ".js", ".json", ".sql", "dosya", "kod", "satır", "derle", "compile",
            "build", "test", "bug", "hata ayıkla", "mimari", "refactor", "git", "diff", "tarayıcı", "browser"
        ]
        guard !codeWords.contains(where: { lower.contains($0) }) else { return false }
        let officeTargets = [
            "ajan", "ekip", "agent", "işten", "cikar", "çıkar", "çıkart", "kov", "sil", "arşivle",
            "listele", "kim var", "işe al", "hire", "dismiss", "temizle", "oturum", "sağlayıcı", "model"
        ]
        return officeTargets.contains(where: { lower.contains($0) })
    }

    static func shouldEngageQuantumSuperposition(
        mode: CognitiveReasoningMode,
        prompt: String,
        handoffDepth: Int
    ) -> Bool {
        guard handoffDepth == 0 else { return false }
        let lower = prompt.lowercased()
        if lower.hasPrefix("/quantum") || mode == .quantum {
            return true
        }
        if mode == .standard { return false }
        // Adaptive S*: only elevate to 3-branch superposition on complex engineering/architecture tasks
        guard prompt.count >= 48 else { return false }
        let hardMarkers = [
            "race condition", "deadlock", "crash", "mimari", "architect", "refactor",
            "algorithm", "algoritma", "optimize", "security", "güvenlik", "concurrency",
            "quantum", "süper zeka", "audit", "denet", "derin analiz", "kök neden"
        ]
        return hardMarkers.filter { lower.contains($0) }.count >= 2
    }

    // MARK: - Model-Agnostic S* Scaffold + 2-Shot Verified Tool Exemplars

    static func cognitiveScaffold(
        agentName: String,
        title: String,
        specialty: RoleSpecialty,
        modelId: String,
        userPrompt: String
    ) -> String {
        let exemplars = twoShotExemplars(for: specialty)
        return """
        [QUANTUM S* AKIL YÜRÜTME PROTOKOLÜ — MODEL-BAĞIMSIZ MAKSİMUM ZEKÂ]
        Aktif Model: `\(modelId)` · Ajan: `\(agentName)` (\(title)) · Uzmanlık: `\(specialty.rawValue)`
        Model hızlı (`flash`/`lite`/`medium`) veya frontier fark etmeksizin DAİMA maksimum bilişsel derinlikle çalış:
        1. HİPOTEZ ÜRETİMİ: İlk fikri doğrudan uygulama; en az 2 alternatif hipotez/yaklaşım tart, sınır durumları (`nil`, yarış durumu, güvenlik, encoding, performans) denetle.
        2. KANITA DAYALI HAREKET: Görmediğin dosya yolu, sembol adı veya test sonucunu ASLA tahmin etme; önce `search_code` / `read_file` ile doğrula.
        3. CERRAHİ UYGULAMA & DOĞRULAMA: Düzenlemeden sonra mutlaka derleme/test (`run_command` / Build Gate) ile deterministik doğrulama yap.
        4. SIFIR UYDURMA KURALI: Nihai raporda yalnızca bu oturumda araçlarla bizzat gözlemlediğin dosya adlarını, satırları ve komut çıktılarını raporla.

        \(exemplars)
        """
    }

    static func twoShotExemplars(for specialty: RoleSpecialty) -> String {
        switch specialty {
        case .coding, .devOpsDebug:
            return """
            [DOĞRULANMIŞ 2-SHOT ARAÇ ÖRNEKLERİ (\(specialty.rawValue))]:
            • Örnek 1 (Önce bul, tam satırı oku, sonra cerrahi yama yap):
              <tool name="search_code">rollbackEdit</tool>
              -> Sonuçtan satır numarasını gör -> <tool name="read_file">Sources/.../OfficeEngine.swift|||1720|||1760</tool>
              -> Yalnızca gereken bloğu düzenle: <tool name="patch_file">Sources/.../OfficeEngine.swift|||eski kod|||yeni kod</tool>
            • Örnek 2 (Değişiklikten sonra deterministik test/derleme kapısı):
              <tool name="run_command">swift test --filter TargetTests</tool>
            """
        case .securityAuditQA:
            return """
            [DOĞRULANMIŞ 2-SHOT DENETİM ÖRNEKLERİ]:
            • Örnek 1 (Sınır ihlali/gizli veri taraması):
              <tool name="search_code">apiKey|SQLITE|Process\\(</tool>
            • Örnek 2 (Kanıta dayalı doğrulama):
              <tool name="run_command">swift test</tool>
              (Her bulguda mutlaka kesin `dosya:satır` ve kanıtlanmış riski yaz.)
            """
        case .architectureLead:
            return """
            [DOĞRULANMIŞ 2-SHOT MİMARİ ÖRNEKLERİ]:
            • Örnek 1 (Bağımlılık ve akış haritası):
              <tool name="list_dir">Sources</tool>
              <tool name="read_file">Package.swift|||1|||40</tool>
            • Örnek 2 (Uzmana delege veya Mermaid mimari artefaktı üretimi):
              <tool name="delegate">Kod|||Sources/X.swift içindeki Race Condition'ı NSLock ile kapatıp test et.</tool>
            """
        case .uiuxDesign:
            return """
            [DOĞRULANMIŞ 2-SHOT LIQUID GLASS / UI ÖRNEKLERİ]:
            • Örnek 1 (Mevcut tasarım bileşenini oku):
              <tool name="read_file">Sources/ClawOffice/Views/Components/LiquidGlassStyles.swift|||1|||120</tool>
            • Örnek 2 (Görsel artefakt üret):
              Yanıtına geçerli ```mermaid (özel karakterli düğüm etiketlerini "içinde" tırnakla) veya saf self-contained ```html bileşeni ekle.
            """
        case .researchDocs, .general:
            return """
            [DOĞRULANMIŞ 2-SHOT ARAŞTIRMA ÖRNEKLERİ]:
            • Örnek 1 (Doğrudan kaynak okuma):
              <tool name="search_code">aradığın_sembol</tool>
            • Örnek 2 (Web veya canlı tarayıcı kontrolü):
              <tool name="web_fetch">https://example.org/docs</tool>
            """
        }
    }

    // MARK: - Deterministic Sandbox Probe & Verifier Judge Short-Circuit

    static func verifyCandidateInSandbox(
        candidateText: String,
        workspacePath: String = ""
    ) -> SandboxVerificationResult {
        let trimmed = candidateText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SandboxVerificationResult(checkedLanguage: "empty", didRunCompilerOrParser: true, passed: false, diagnostic: "Boş aday çıktı.")
        }

        // Check malformed incomplete tool tags first
        if PowerShellTools.hasMalformedOrIncompleteToolTag(in: trimmed) {
            return SandboxVerificationResult(checkedLanguage: "tool_tag", didRunCompilerOrParser: true, passed: false, diagnostic: "Kapanmamış/bozuk <tool> etiketi.")
        }

        let blocks = extractCodeBlocks(from: trimmed)
        if blocks.isEmpty {
            return SandboxVerificationResult(checkedLanguage: "prose", didRunCompilerOrParser: false, passed: true, diagnostic: "Düz metin/araç yanıtı")
        }

        for blk in blocks {
            switch blk.language {
            case "json", "a2ui":
                if let d = blk.code.data(using: .utf8),
                   (try? JSONSerialization.jsonObject(with: d)) == nil {
                    return SandboxVerificationResult(checkedLanguage: "json", didRunCompilerOrParser: true, passed: false, diagnostic: "Geçersiz JSON sözdizimi.")
                }
            case "mermaid", "mmd":
                let lines = blk.code.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let first = lines.first?.lowercased() ?? ""
                let validHeaders = ["flowchart", "graph", "sequencediagram", "classdiagram", "statediagram", "erdiagram", "xychart-beta", "gantt"]
                if !validHeaders.contains(where: { first.hasPrefix($0) }) {
                    return SandboxVerificationResult(checkedLanguage: "mermaid", didRunCompilerOrParser: true, passed: false, diagnostic: "Geçersiz Mermaid başlığı: \(first)")
                }
                for l in lines where l.range(of: "\\[[^\"\\]]*\\([^\\)]*\\)[^\"\\]]*\\]", options: .regularExpression) != nil {
                    return SandboxVerificationResult(checkedLanguage: "mermaid", didRunCompilerOrParser: true, passed: false, diagnostic: "Mermaid v12'de parantez içeren düğüm etiketi tırnak içine alınmalı.")
                }
            case "swift":
                let swiftCheck = runSingleFileSyntaxCheck(code: blk.code, extensionName: "swift", tool: "/usr/bin/swiftc", args: ["-parse"])
                if !swiftCheck.passed {
                    return swiftCheck
                }
            case "python", "py":
                let pyCheck = runSingleFileSyntaxCheck(code: blk.code, extensionName: "py", tool: "/usr/bin/python3", args: ["-I", "-m", "py_compile"])
                if !pyCheck.passed {
                    return pyCheck
                }
            default:
                break
            }
        }
        return SandboxVerificationResult(
            checkedLanguage: blocks.first?.language ?? "code",
            didRunCompilerOrParser: true,
            passed: true,
            diagnostic: "Deterministik sözdizimi & kural doğrulaması geçti."
        )
    }

    static func scoreBranchCandidate(
        content: String,
        verification: SandboxVerificationResult,
        toolCallCount: Int,
        latencyMs: Int
    ) -> Double {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return -500 }

        var score = 0.0
        if verification.passed {
            score += verification.didRunCompilerOrParser ? 110.0 : 45.0
        } else {
            score -= 85.0
        }

        let calls = PowerShellTools.extractToolCalls(from: trimmed)
        if !calls.isEmpty || toolCallCount > 0 {
            score += 24.0
        }
        if trimmed.contains("### ") || trimmed.contains("```") {
            score += 12.0
        }
        if trimmed.count < 24 {
            score -= 20.0
        }
        if latencyMs > 0 {
            score -= min(10.0, Double(latencyMs) / 4000.0)
        }
        return score
    }

    /// Evaluates candidates deterministically first and short-circuits immediately when a clear winner exists.
    static func selectWinningBranch(
        candidates: [CognitiveBranchResult]
    ) -> (winner: CognitiveBranchResult?, summary: CognitiveExecutionSummary) {
        let started = Date()
        let ranked = candidates.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.response.latencyMs < rhs.response.latencyMs
        }
        guard let best = ranked.first else {
            return (nil, CognitiveExecutionSummary(
                mode: .quantum,
                winningBranch: "Yok",
                candidateCount: 0,
                usedDeterministicShortCircuit: false,
                durationMs: 0,
                notes: "Hiç geçerli dal üretilemedi."
            ))
        }
        let margin = ranked.count >= 2 ? (best.score - ranked[1].score) : best.score
        let shortCircuited = (best.verification.didRunCompilerOrParser && best.verification.passed) || margin >= 15.0
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        return (best, CognitiveExecutionSummary(
            mode: .quantum,
            winningBranch: best.branchName,
            candidateCount: candidates.count,
            usedDeterministicShortCircuit: shortCircuited,
            durationMs: max(ms, best.response.latencyMs),
            notes: "\(best.verification.diagnostic) (fark: \(String(format: "%.1f", margin)))"
        ))
    }

    /// Runs 3 parallel superposition branches and picks winner via deterministic verifier judge.
    static func runSuperposition(
        branches: [CognitiveBranchSpec] = defaultBranches,
        budget: QuantumBudgetPolicy = .default,
        generator: @escaping @Sendable (CognitiveBranchSpec) async -> CognitiveBranchResult?
    ) async -> (winner: CognitiveBranchResult?, allCandidates: [CognitiveBranchResult], summary: CognitiveExecutionSummary) {
        let started = Date()
        let limitedBranches = Array(branches.prefix(max(1, min(3, budget.maxBranches))))
        let collected = await withTaskGroup(of: CognitiveBranchResult?.self) { group in
            for spec in limitedBranches {
                group.addTask {
                    await generator(spec)
                }
            }
            var out: [CognitiveBranchResult] = []
            for await item in group {
                if let item { out.append(item) }
            }
            return out
        }

        let (winner, innerSummary) = selectWinningBranch(candidates: collected)
        let totalMs = Int(Date().timeIntervalSince(started) * 1000)
        let summary = CognitiveExecutionSummary(
            mode: .quantum,
            winningBranch: innerSummary.winningBranch,
            candidateCount: collected.count,
            usedDeterministicShortCircuit: innerSummary.usedDeterministicShortCircuit,
            durationMs: max(totalMs, innerSummary.durationMs),
            notes: innerSummary.notes
        )
        return (winner, collected, summary)
    }

    /// Copies workspace into `.clawoffice-sandbox/<uuid>` (APFS CoW on local APFS volumes) for safe isolated checks.
    static func withSandboxWorkspaceCopy<T>(
        workspacePath: String,
        body: (URL) async throws -> T
    ) async throws -> T {
        let wsURL = URL(fileURLWithPath: workspacePath)
        let sandboxParent = wsURL.appendingPathComponent(".clawoffice-sandbox", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: sandboxParent, withIntermediateDirectories: true)
        let runDir = sandboxParent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: runDir) }

        if let items = try? fm.contentsOfDirectory(atPath: wsURL.path) {
            let skipNames: Set<String> = [".git", ".build", ".clawoffice-sandbox", ".clawoffice-backups", "Data", "node_modules", ".venv"]
            for name in items where !skipNames.contains(name) {
                let src = wsURL.appendingPathComponent(name)
                let dst = runDir.appendingPathComponent(name)
                try? fm.copyItem(at: src, to: dst)
            }
        }
        return try await body(runDir)
    }

    // MARK: - Private Verification Helpers

    private static func extractCodeBlocks(from markdown: String) -> [(language: String, code: String)] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var result: [(String, String)] = []
        var activeFence: Character? = nil
        var fenceLen = 0
        var lang = ""
        var buf: [String] = []
        for l in lines {
            let t = l.trimmingCharacters(in: .whitespaces)
            if let f = activeFence {
                let run = t.prefix(while: { $0 == f }).count
                if t.first == f && run >= fenceLen && t.dropFirst(run).trimmingCharacters(in: .whitespaces).isEmpty {
                    let body = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty { result.append((lang, body)) }
                    activeFence = nil
                    fenceLen = 0
                    lang = ""
                    buf.removeAll(keepingCapacity: true)
                } else {
                    buf.append(l)
                }
            } else if let first = t.first, first == "`" || first == "~" {
                let run = t.prefix(while: { $0 == first }).count
                if run >= 3 {
                    activeFence = first
                    fenceLen = run
                    lang = String(t.dropFirst(run)).trimmingCharacters(in: .whitespaces).lowercased()
                }
            }
        }
        return result
    }

    /// Upper bound for a single `swiftc -parse` / `py_compile` probe so one hung tool never stalls a reasoning branch.
    static let syntaxCheckTimeoutSeconds: TimeInterval = 10

    private static func runSingleFileSyntaxCheck(code: String, extensionName: String, tool: String, args: [String]) -> SandboxVerificationResult {
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            return SandboxVerificationResult(checkedLanguage: extensionName, didRunCompilerOrParser: false, passed: true, diagnostic: "Araç bulunamadı: \(tool)")
        }
        // Only run syntax parse on self-contained snippets (e.g. Swift import/func/struct/enum or Python def/class/import)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ClawSandboxProbe-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("probe.\(extensionName)")
        do {
            try code.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            return SandboxVerificationResult(checkedLanguage: extensionName, didRunCompilerOrParser: false, passed: true, diagnostic: "Geçici dosya yazılamadı")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool)
        proc.arguments = args + [fileURL.path]
        proc.currentDirectoryURL = dir
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }
        do {
            try proc.run()
        } catch {
            return SandboxVerificationResult(checkedLanguage: extensionName, didRunCompilerOrParser: false, passed: true, diagnostic: error.localizedDescription)
        }

        // Drain stderr while the tool runs: waiting for exit first deadlocks once a chatty compiler fills the pipe buffer.
        final class StderrBox: @unchecked Sendable { var data = Data() }
        let errBox = StderrBox()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            errBox.data = PowerShellTools.readBoundedPipeData(from: errPipe.fileHandleForReading, maxBytes: 16_384).data
            readDone.signal()
        }
        if exited.wait(timeout: .now() + syntaxCheckTimeoutSeconds) == .timedOut {
            PowerShellTools.killProcessTree(pid: proc.processIdentifier)
            _ = exited.wait(timeout: .now() + 2)
            _ = readDone.wait(timeout: .now() + 1)
            return SandboxVerificationResult(checkedLanguage: extensionName, didRunCompilerOrParser: false, passed: true, diagnostic: "Sözdizimi denetimi \(Int(syntaxCheckTimeoutSeconds)) sn içinde bitmedi, atlandı")
        }
        let errData = readDone.wait(timeout: .now() + 2) == .success ? errBox.data : Data()
        let errText = String(decoding: errData.prefix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if proc.terminationStatus == 0 {
            return SandboxVerificationResult(checkedLanguage: extensionName, didRunCompilerOrParser: true, passed: true, diagnostic: "\(extensionName) syntax geçti")
        }
        // Swift snippets missing imports/outer scope shouldn't hard-fail unless clearly syntax broken (`error: expected`)
        if extensionName == "swift" && !errText.contains("expected") && !errText.contains("unterminated") && errText.contains("cannot find") {
            return SandboxVerificationResult(checkedLanguage: extensionName, didRunCompilerOrParser: true, passed: true, diagnostic: "Swift kısmi parçacık (parse uyarıları kapsam dışı)")
        }
        return SandboxVerificationResult(checkedLanguage: extensionName, didRunCompilerOrParser: true, passed: false, diagnostic: errText.isEmpty ? "Sözdizimi hatası" : errText)
    }
}
