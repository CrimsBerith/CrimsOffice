import XCTest
@testable import ClawOffice

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _requestCount: Int = 0
    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }
    static func reset() {
        lock.lock()
        _requestCount = 0
        lock.unlock()
        handler = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._requestCount += 1
        Self.lock.unlock()
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class Phase10CloudAndLockTests: XCTestCase {
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Phase10Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        StubURLProtocol.reset()
    }

    override func tearDown() async throws {
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    private func makeStubClient() -> LLMClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        return LLMClient(session: URLSession(configuration: cfg))
    }

    // 1. schemaVersion v3 -> v4 Migration + LockedWithFallback + Keychain Strip
    func testSchemaV3ToV4Migration() throws {
        let provId = UUID()
        let v3JSON: [String: Any] = [
            "schemaVersion": 3,
            "providers": [[
                "id": provId.uuidString,
                "name": "Claude Direct",
                "kind": "claude",
                "baseURL": "https://api.anthropic.com/v1",
                "apiKey": "sk-ant-legacy-secret-123456",
                "authStyle": "xApiKey",
                "models": ["claude-sonnet-4-6"],
                "defaultModel": "claude-sonnet-4-6",
                "isEnabled": true
            ]],
            "agents": [[
                "id": UUID().uuidString,
                "name": "Atlas",
                "title": "Mimar",
                "emoji": "🧠",
                "avatarAsset": "ai_architect_brain",
                "symbolName": "brain",
                "accentHex": "#38BDF8",
                "providerId": provId.uuidString,
                "modelId": "claude-sonnet-4-6",
                "systemPrompt": "Test",
                "deskPosition": ["x": 0.5, "y": 0.2],
                "currentPosition": ["x": 0.5, "y": 0.2]
            ]],
            "workspacePath": tmpDir.path,
            "openClawHomePath": tmpDir.path,
            "cavemanMode": "full",
            "enableRTKProxy": true,
            "enableLocalTools": true,
            "allowFileWrites": true,
            "autoVerifyBuild": true,
            "customBuildCommand": "",
            "autoSelfImprove": true,
            "injectAgentsMD": true,
            "injectOpenClawMemory": true,
            "injectGraphifyReport": true,
            "enabledSkillIds": ["rtk-proxy"],
            "enableAmbientMovement": false,
            "enableSocialChatter": false,
            "enableStreaming": true,
            "fileEdits": []
        ]
        let configURL = tmpDir.appendingPathComponent("config-v4.json")
        let rawData = try JSONSerialization.data(withJSONObject: v3JSON)
        try rawData.write(to: configURL)

        let vault = KeychainStore(service: "com.crimsoffice.test.\(UUID().uuidString)", disableInteraction: true, vaultDirectory: tmpDir)
        let store = ConfigStore(fileURL: configURL, keychain: vault)
        let migrated = store.load()

        XCTAssertGreaterThanOrEqual(migrated.schemaVersion, 4)
        XCTAssertEqual(migrated.schemaVersion, AppConfig.makeDefault().schemaVersion)
        XCTAssertEqual(migrated.providers.first?.capabilities.supportsExplicitCacheControl, true)
        XCTAssertEqual(migrated.agents.first?.modelSelectionMode, .lockedWithFallback)
        XCTAssertEqual(migrated.budgetPolicy.maxTaskUSD, 0.0, accuracy: 0.001)
        XCTAssertEqual(migrated.providers.first?.apiKey, "sk-ant-legacy-secret-123456")

        // Verify ConfigStore scrubbed plaintext apiKey from disk config-v4.json after vault migration
        let diskStr = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(diskStr.contains("sk-ant-legacy-secret-123456"))
    }

    // 2. Locked & LockedWithFallback survive rebalanceAgentsToHealthyProviders
    func testLockedAgentSurvivesRebalance() {
        let pClaude = APIProviderConfig.presetProvider(for: .claude, apiKey: "sk-ant-valid-12345678")
        let pOpenAI = APIProviderConfig.presetProvider(for: .openai, apiKey: "sk-proj-valid-12345678")

        let lockedAgent = OfficeAgent(
            name: "Atlas",
            title: "Sistem Mimarı",
            emoji: "🧠",
            avatarAsset: "ai_architect_brain",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: pClaude.id,
            modelId: "claude-sonnet-4-6",
            systemPrompt: "Mimar",
            deskPosition: Point2D(x: 0.3, y: 0.3),
            currentPosition: Point2D(x: 0.3, y: 0.3),
            modelSelectionMode: .locked
        )
        let fallbackAgent = OfficeAgent(
            name: "Orion",
            title: "Kod Geliştirici",
            emoji: "⚙️",
            avatarAsset: "ai_coder_kernel",
            symbolName: "chevron.left.forwardslash.chevron.right",
            accentHex: "#64748B",
            providerId: pClaude.id,
            modelId: "claude-sonnet-4-6",
            systemPrompt: "Geliştirici",
            deskPosition: Point2D(x: 0.6, y: 0.3),
            currentPosition: Point2D(x: 0.6, y: 0.3),
            modelSelectionMode: .lockedWithFallback
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpDir.path,
            customOpenClawHome: tmpDir.path,
            customProviders: [pClaude, pOpenAI],
            customAgents: [lockedAgent, fallbackAgent]
        )

        // Simulate Claude cooldown + duplicate model across agents
        engine.markModelCooldown(providerId: pClaude.id, modelId: "claude-sonnet-4-6", seconds: 120)
        _ = engine.rebalanceAgentsToHealthyProviders(diversifyDuplicates: true)

        XCTAssertEqual(engine.agents[0].providerId, pClaude.id)
        XCTAssertEqual(engine.agents[0].modelId, "claude-sonnet-4-6")
        XCTAssertEqual(engine.agents[1].providerId, pClaude.id)
        XCTAssertEqual(engine.agents[1].modelId, "claude-sonnet-4-6")
    }

    // 3. Ephemeral Fallback preserves primary modelId
    func testEphemeralFallbackPreservesPrimaryModel() {
        let pPrimary = APIProviderConfig.presetProvider(for: .claude, apiKey: "sk-ant-valid-12345678")
        let pBackup = APIProviderConfig.presetProvider(for: .openai, apiKey: "sk-proj-valid-12345678")
        let lockedOnlyAgent = OfficeAgent(
            name: "Atlas",
            title: "Mimar",
            emoji: "🧠",
            avatarAsset: "ai_architect_brain",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: pPrimary.id,
            modelId: "claude-sonnet-4-6",
            systemPrompt: "Mimar",
            deskPosition: Point2D(x: 0.4, y: 0.4),
            currentPosition: Point2D(x: 0.4, y: 0.4),
            modelSelectionMode: .locked
        )
        let lockedFallbackAgent = OfficeAgent(
            name: "Aria",
            title: "Araştırmacı",
            emoji: "🛰️",
            avatarAsset: "ai_researcher_lens",
            symbolName: "dot.scope",
            accentHex: "#64748B",
            providerId: pPrimary.id,
            modelId: "claude-sonnet-4-6",
            systemPrompt: "Araştırmacı",
            deskPosition: Point2D(x: 0.6, y: 0.4),
            currentPosition: Point2D(x: 0.6, y: 0.4),
            modelSelectionMode: .lockedWithFallback
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpDir.path,
            customOpenClawHome: tmpDir.path,
            customProviders: [pPrimary, pBackup],
            customAgents: [lockedOnlyAgent, lockedFallbackAgent]
        )

        // `.locked` restricts failoverCandidates strictly to primary
        let lockedCands = engine.failoverCandidates(
            primaryProvider: pPrimary,
            primaryModel: "claude-sonnet-4-6",
            agentFallbackModelIds: ["gpt-5.4"],
            modelSelectionMode: .locked
        )
        XCTAssertEqual(lockedCands.count, 1)
        XCTAssertEqual(lockedCands.first?.model, "claude-sonnet-4-6")

        // `.lockedWithFallback` allows ephemeral candidates for a turn while forbidding permanent mutation
        let fallbackCands = engine.failoverCandidates(
            primaryProvider: pPrimary,
            primaryModel: "claude-sonnet-4-6",
            agentFallbackModelIds: ["gpt-5.4"],
            modelSelectionMode: .lockedWithFallback
        )
        XCTAssertGreaterThan(fallbackCands.count, 1)
        XCTAssertFalse(OfficeEngine.canMutateAgentModel(
            agent: engine.agents[1],
            trigger: .turnFailover,
            consecutiveFailures: 5,
            scoreGain: 99
        ))
        XCTAssertEqual(engine.agents[1].modelId, "claude-sonnet-4-6")
    }

    // 4. Auto mode hysteresis & cooldown blocks model thrashing
    func testAutoHysteresisBlocksThrashing() {
        let now = Date()
        var autoAgent = OfficeAgent(
            name: "Kael",
            title: "Kodlama",
            emoji: "⚙️",
            avatarAsset: "ai_coder_kernel",
            symbolName: "cpu",
            accentHex: "#64748B",
            providerId: UUID(),
            modelId: "gpt-5.4",
            systemPrompt: "Coder",
            deskPosition: Point2D(x: 0.2, y: 0.2),
            currentPosition: Point2D(x: 0.2, y: 0.2),
            modelSelectionMode: .auto,
            lastAutoSwitchAt: now.addingTimeInterval(-60) // 1 min ago (< 5 min cooldown)
        )

        // 1 failure or active cooldown must NOT trigger permanent auto switch
        XCTAssertFalse(OfficeEngine.canMutateAgentModel(
            agent: autoAgent,
            trigger: .autoHealthSwitch,
            consecutiveFailures: 1,
            scoreGain: 50,
            now: now
        ))
        XCTAssertFalse(OfficeEngine.canMutateAgentModel(
            agent: autoAgent,
            trigger: .autoHealthSwitch,
            consecutiveFailures: 3,
            scoreGain: 50,
            now: now
        ))

        // After 5m cooldown + 2 consecutive failures -> allowed
        autoAgent.lastAutoSwitchAt = now.addingTimeInterval(-305)
        XCTAssertTrue(OfficeEngine.canMutateAgentModel(
            agent: autoAgent,
            trigger: .autoHealthSwitch,
            consecutiveFailures: 2,
            scoreGain: 35,
            now: now
        ))
    }

    // 5. Canonical IR strips foreign thinking signatures on provider switch
    func testCanonicalIRStripsForeignSignatures() {
        let claudeProv = APIProviderConfig.presetProvider(for: .claude, apiKey: "sk-ant-test-1234")
        let openaiProv = APIProviderConfig.presetProvider(for: .openai, apiKey: "sk-proj-test-1234")

        let msgWithClaudeSig = ChatMessage(
            role: "assistant",
            content: "Mimari analiz tamamlandı.",
            reasoning: "İç düşünce",
            opaqueReasoning: OpaqueReasoningState(
                providerKind: .claude,
                anthropicSignature: "sig_anthropic_secret_xyz"
            )
        )

        let keptForClaude = LLMClient.sanitizeMessagesForProvider([msgWithClaudeSig], targetProvider: claudeProv)
        XCTAssertEqual(keptForClaude.first?.opaqueReasoning?.anthropicSignature, "sig_anthropic_secret_xyz")

        let strippedForOpenAI = LLMClient.sanitizeMessagesForProvider([msgWithClaudeSig], targetProvider: openaiProv)
        XCTAssertNil(strippedForOpenAI.first?.opaqueReasoning)
    }

    // 6. Outbound Redaction + Writeback Block for [SECRET_ENV_N]
    func testOutboundRedactionBlocksWriteback() async throws {
        let secret = "sk-ant-api03-REALKEY9876543210ABCDEF"
        let out = SecretRedactor.redactOutbound("Authorization: Bearer \(secret) ve EVREN", knownSecrets: [secret])
        XCTAssertEqual(out.placeholderCount, 1)
        XCTAssertFalse(out.redacted.contains(secret))
        XCTAssertTrue(out.redacted.contains("[SECRET_ENV_1]"))

        // Writeback into non-test source file must be blocked
        let writeArgs = #"{"path": "Sources/Sample.swift", "content": "let apiKey = \"[SECRET_ENV_1]\""}"#
        let blockedRes = await PowerShellTools.executeAgentTool(
            name: "write_file",
            argument: writeArgs,
            agentName: "Atlas",
            workspacePath: tmpDir.path,
            useRTK: false,
            allowWrites: true
        )
        XCTAssertFalse(blockedRes.succeeded)
        XCTAssertTrue(blockedRes.output.contains("Writeback Block"))

        // Test dummy prefixes are exempt from redaction
        let testSample = SecretRedactor.redactOutbound(#"let fake = "sk-test-1234567890abcdef""#, targetPathHint: "Sources/Foo.swift")
        XCTAssertEqual(testSample.placeholderCount, 0)
    }

    // 7. BudgetGuardService enforces 80% warn + 100% hard circuit breaker
    func testBudgetGuardCancelsRunawayStream() {
        let guardSvc = BudgetGuardService()
        let taskId = UUID()
        let policy = BudgetPolicy(maxTaskUSD: 0.10, maxDailyUSD: 5.0, maxTokensPerTask: 100_000, maxTurnsPerTask: 10, enableZDR: false)

        // Sonnet: $3/1M input, $15/1M output -> 10k in ($0.03) + 4k out ($0.06) = $0.09 (>= 80% of $0.10)
        let warnEval = guardSvc.recordUsageAndEvaluate(
            taskId: taskId,
            providerKind: .claude,
            modelId: "claude-sonnet-4-6",
            inputTokens: 10_000,
            outputTokens: 4_000,
            cachedTokens: 0,
            turnsIncrement: 1,
            policy: policy
        )
        if case .warning = warnEval {} else {
            XCTFail("Expected 80% budget warning, got \(warnEval)")
        }

        // Next chunk crosses $0.10 -> .exceeded
        let exceedEval = guardSvc.recordUsageAndEvaluate(
            taskId: taskId,
            providerKind: .claude,
            modelId: "claude-sonnet-4-6",
            inputTokens: 5_000,
            outputTokens: 2_000,
            cachedTokens: 0,
            turnsIncrement: 1,
            policy: policy
        )
        XCTAssertTrue(exceedEval.isExceeded)
        guardSvc.resetTask(taskId)
    }

    // 8. HTTP 401 makes strictly 1 attempt (0 retries) and tags needsAuth
    func testHTTP401SkipsRetry() async {
        let client = makeStubClient()
        let openaiProv = APIProviderConfig.presetProvider(for: .openai, apiKey: "sk-bad-key-12345")
        StubURLProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 401,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            let body = Data(#"{"error":{"message":"Incorrect API key provided"}}"#.utf8)
            return (resp, body)
        }

        do {
            _ = try await client.streamChat(
                provider: openaiProv,
                model: "gpt-5.4",
                systemPrompt: "Test",
                messages: [ChatMessage(role: "user", content: "hi")],
                temperature: 0.2,
                stream: false,
                onDelta: { _ in }
            )
            XCTFail("Expected HTTP 401 error")
        } catch let LLMClientError.httpError(code, msg) {
            XCTAssertEqual(code, 401)
            XCTAssertTrue(msg.lowercased().contains("needsauth"))
            XCTAssertEqual(StubURLProtocol.requestCount, 1)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // 9. OpenAI Responses + Gemini wire schema verification
    func testCloudWirePayloadBuilders() {
        let sysBlocks = LLMClient.buildAnthropicSystemBlocks("Static\n<!-- CACHE_BOUNDARY -->\nDynamic") as? [[String: Any]]
        XCTAssertEqual(sysBlocks?.count, 2)
        XCTAssertNotNil(sysBlocks?.first?["cache_control"])

        let oaiPayload = LLMClient.buildOpenAIResponsesPayload(
            model: "o4-mini",
            systemPrompt: "System",
            messages: [
                ChatMessage(role: "assistant", content: "Done", opaqueReasoning: OpaqueReasoningState(providerKind: .openai, openAIEncryptedItem: "enc_blob_1")),
                ChatMessage(role: "user", content: "Next")
            ],
            temperature: 0.7,
            stream: true,
            includeReasoningParams: true,
            toolsJSON: nil
        )
        XCTAssertEqual(oaiPayload["store"] as? Bool, false)
        XCTAssertEqual(oaiPayload["prompt_cache_key"] as? String, "clawoffice:o4-mini")
        XCTAssertNil(oaiPayload["temperature"], "o-series must omit temperature on OpenAI Responses")
        let inputItems = oaiPayload["input"] as? [[String: Any]]
        XCTAssertEqual(inputItems?.first?["type"] as? String, "reasoning")

        let pdfAtt = ChatAttachment(fileName: "spec.pdf", mimeType: "application/pdf", localPath: "", base64Preview: "JVBERi0xLjQK", sizeBytes: 12)
        let pdfMsg = ChatMessage(role: "user", content: "PDF oku", attachments: [pdfAtt])
        let geminiProv = APIProviderConfig.presetProvider(for: .gemini, apiKey: "AIzaValidTestKey")
        let openRouterProv = APIProviderConfig.presetProvider(for: .openRouter, apiKey: "sk-or-valid-key")
        XCTAssertEqual(LLMClient.sanitizeMessagesForProvider([pdfMsg], targetProvider: geminiProv, targetModel: "gemini-2.5-flash")[0].attachments.count, 1)
        XCTAssertTrue(LLMClient.sanitizeMessagesForProvider([pdfMsg], targetProvider: openRouterProv, targetModel: "qwen/qwen3-coder")[0].attachments.isEmpty)

        let geminiPayload = LLMClient.buildGeminiPayload(
            model: "gemini-2.5-flash",
            systemPrompt: "Sys",
            messages: [pdfMsg],
            temperature: 0.3,
            includeReasoningParams: true,
            toolsJSON: [["googleSearch": [:]]]
        )
        let gContents = geminiPayload["contents"] as? [[String: Any]]
        let gParts = gContents?.first?["parts"] as? [[String: Any]]
        let inlinePDF = gParts?.first?["inlineData"] as? [String: Any]
        XCTAssertEqual(inlinePDF?["mimeType"] as? String, "application/pdf")
        XCTAssertEqual(inlinePDF?["data"] as? String, "JVBERi0xLjQK")
        let genCfg = geminiPayload["generationConfig"] as? [String: Any]
        XCTAssertNotNil(genCfg?["thinkingConfig"])
        let gTools = geminiPayload["tools"] as? [[String: Any]]
        XCTAssertNotNil(gTools?.first?["googleSearch"])
    }

    // 10. ConfigStore trims bloated legacy message histories & toolCalls on load/save + ModelSelectionMode short badges
    func testConfigTrimForPersistenceAndModelLockShortBadges() throws {
        XCTAssertEqual(ModelSelectionMode.locked.shortIcon, "🔒")
        XCTAssertEqual(ModelSelectionMode.lockedWithFallback.shortIcon, "🔒+")
        XCTAssertEqual(ModelSelectionMode.auto.shortIcon, "⚡")

        let provId = UUID()
        let bloatedTools = (0..<25).map { idx in
            ToolCallRecord(
                name: "read_file",
                argument: String(repeating: "a", count: 800),
                output: "call-\(idx):" + String(repeating: "x", count: 2000),
                succeeded: true
            )
        }
        let msgs = (0..<36).map { i in
            ChatMessage(role: i.isMultiple(of: 2) ? "user" : "assistant", content: "msg \(i)", toolCalls: i == 35 ? bloatedTools : [])
        }
        let agent = OfficeAgent(
            name: "KodAnalist",
            title: "Dev",
            emoji: "⚙️",
            avatarAsset: "ai_coder_kernel",
            symbolName: "cpu",
            accentHex: "#38BDF8",
            providerId: provId,
            modelId: "deepseek-v4.1-flash",
            systemPrompt: "Test",
            deskPosition: Point2D(x: 0.5, y: 0.5),
            currentPosition: Point2D(x: 0.5, y: 0.5),
            messages: msgs
        )
        let cfg = AppConfig(
            schemaVersion: 4,
            providers: [],
            agents: [agent],
            workspacePath: tmpDir.path,
            openClawHomePath: tmpDir.path,
            cavemanMode: .full,
            enableRTKProxy: true,
            enableLocalTools: true,
            allowFileWrites: true,
            autoVerifyBuild: true,
            customBuildCommand: "",
            autoSelfImprove: true,
            injectAgentsMD: true,
            injectOpenClawMemory: true,
            injectGraphifyReport: true,
            enabledSkillIds: [],
            enableAmbientMovement: false,
            enableSocialChatter: false,
            enableStreaming: true,
            fileEdits: []
        )

        let configURL = tmpDir.appendingPathComponent("trim-test-\(UUID().uuidString).json")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(cfg).write(to: configURL)

        let store = ConfigStore(fileURL: configURL, keychain: nil)
        let loaded = store.load()
        XCTAssertEqual(loaded.agents[0].messages.count, 30)
        let lastToolCalls = loaded.agents[0].messages.last?.toolCalls ?? []
        XCTAssertEqual(lastToolCalls.count, 16)
        XCTAssertLessThanOrEqual(lastToolCalls[0].argument.count, 603)
        XCTAssertLessThan(lastToolCalls[0].output.count, 1230)

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let reloadedDisk = try dec.decode(AppConfig.self, from: Data(contentsOf: configURL))
        XCTAssertEqual(reloadedDisk.agents[0].messages.count, 30)
        XCTAssertEqual(reloadedDisk.agents[0].messages.last?.toolCalls.count, 16)
    }

    // 11. `.lockedWithFallback` preserves primary model at index 0 unless cooled/offline (no preemptive hijacking on busy load)
    func testLockedWithFallbackTriesPrimaryBeforeIdleFallbackEvenWhenBusy() {
        let evren = APIProviderConfig.presetProvider(for: .evren, apiKey: "evren-valid-key-123")
        let openRouter = APIProviderConfig.presetProvider(for: .openRouter, apiKey: "sk-or-valid-key-123")
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpDir.path,
            customOpenClawHome: tmpDir.path,
            customProviders: [evren, openRouter],
            customAgents: []
        )

        engine.beginModelInFlight(providerId: evren.id, modelId: "deepseek-v4.1-flash")
        engine.beginModelInFlight(providerId: evren.id, modelId: "deepseek-v4.1-flash")

        let stickyCandidates = engine.failoverCandidates(
            primaryProvider: evren,
            primaryModel: "deepseek-v4.1-flash",
            agentFallbackModelIds: ["glm-5.3", "qwen/qwen3-coder"],
            preferIdleOverBusy: false,
            modelSelectionMode: .lockedWithFallback
        )
        XCTAssertEqual(stickyCandidates.first?.model, "deepseek-v4.1-flash")
        XCTAssertEqual(stickyCandidates.first?.isFallback, false)
        XCTAssertGreaterThan(stickyCandidates.count, 1)

        // When primary ACTUALLY enters error/429 cooldown, backup takes over cleanly
        engine.markModelCooldown(providerId: evren.id, modelId: "deepseek-v4.1-flash", seconds: 60, isRateLimit: true)
        let cooledCandidates = engine.failoverCandidates(
            primaryProvider: evren,
            primaryModel: "deepseek-v4.1-flash",
            agentFallbackModelIds: ["glm-5.3", "qwen/qwen3-coder"],
            preferIdleOverBusy: false,
            modelSelectionMode: .lockedWithFallback
        )
        XCTAssertNotEqual(cooledCandidates.first?.model, "deepseek-v4.1-flash")
        XCTAssertEqual(cooledCandidates.first?.isFallback, true)
    }

    // 12. Multiple Swarms/parallel pipelines launch simultaneously without blocking behind a single isRunningPipeline lock
    @MainActor
    func testConcurrentPipelinesRunSimultaneouslyAndCancelCleanly() async {
        let dummyProv = APIProviderConfig(
            name: "Stub",
            kind: .custom,
            baseURL: "http://127.0.0.1:9/v1",
            apiKey: "",
            models: ["stub-m"],
            defaultModel: "stub-m"
        )
        let a1 = OfficeAgent(name: "A1", title: "Mimar", emoji: "🏛️", avatarAsset: "", symbolName: "cpu", accentHex: "#38BDF8", providerId: dummyProv.id, modelId: "stub-m", systemPrompt: "A1", deskPosition: Point2D(x: 0.2, y: 0.2), currentPosition: Point2D(x: 0.2, y: 0.2))
        let a2 = OfficeAgent(name: "A2", title: "Denetçi", emoji: "🔍", avatarAsset: "", symbolName: "cpu", accentHex: "#10B981", providerId: dummyProv.id, modelId: "stub-m", systemPrompt: "A2", deskPosition: Point2D(x: 0.4, y: 0.2), currentPosition: Point2D(x: 0.4, y: 0.2))

        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpDir.path,
            customOpenClawHome: tmpDir.path,
            customProviders: [dummyProv],
            customAgents: [a1, a2]
        )
        engine.autoVerifyBuild = false
        engine.autoSelfImprove = false

        engine.runOfficePipeline(goal: "İlk paralel görev", participantIds: [a1.id], mode: .parallel)
        engine.runOfficePipeline(goal: "İkinci paralel görev", participantIds: [a2.id], mode: .parallel)

        XCTAssertTrue(engine.isRunningPipeline)
        XCTAssertEqual(engine.activePipelineTasks.count, 2)

        engine.cancelPipeline()
        XCTAssertFalse(engine.isRunningPipeline)
        XCTAssertTrue(engine.activePipelineTasks.isEmpty)
    }

    // 13. Concurrent child delegations track independently in activeChildTasks and cancel completely per agent
    @MainActor
    func testConcurrentChildTasksTrackWithoutCollisionAndCancelAll() {
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpDir.path,
            customOpenClawHome: tmpDir.path,
            customProviders: [],
            customAgents: []
        )
        let peerId = UUID()
        let tok1 = UUID()
        let tok2 = UUID()

        engine.activeChildTasks[peerId, default: [:]][tok1] = Task { try? await Task.sleep(nanoseconds: 5_000_000_000) }
        engine.activeChildTasks[peerId, default: [:]][tok2] = Task { try? await Task.sleep(nanoseconds: 5_000_000_000) }

        XCTAssertTrue(engine.hasActiveTask(for: peerId))
        XCTAssertEqual(engine.activeChildTasks[peerId]?.count, 2)

        engine.cancelIndividualTask(for: peerId)
        XCTAssertFalse(engine.hasActiveTask(for: peerId))
        XCTAssertNil(engine.activeChildTasks[peerId])
    }

    // 14. All 16 cardless forever-free providers expose valid presets, quota profiles, and Cloudflare placeholder guard
    func testCardlessFreeProvidersPresetsQuotaProfilesAndCloudflareGuard() {
        XCTAssertEqual(ProviderKind.cardlessFreeKinds.count, 16)
        for kind in ProviderKind.cardlessFreeKinds {
            let p = APIProviderConfig.presetProvider(for: kind, apiKey: "test-key-123")
            XCTAssertFalse(p.models.isEmpty, "\(kind.rawValue) must include starter models")
            XCTAssertFalse(p.quotaProfileQuotaMissing(kind: kind), "\(kind.rawValue) quota badge missing")
            if kind == .cloudflare {
                XCTAssertFalse(p.isConfigured, "Unreplaced {ACCOUNT_ID} must not report configured")
                let validCF = APIProviderConfig(
                    name: p.name,
                    kind: .cloudflare,
                    baseURL: "https://api.cloudflare.com/client/v4/accounts/abc123account/ai/v1",
                    apiKey: "cf-key-123",
                    models: p.models,
                    defaultModel: p.defaultModel
                )
                XCTAssertTrue(validCF.isConfigured)
            } else {
                XCTAssertTrue(p.isConfigured, "\(kind.rawValue) should be configured with valid key")
            }
        }
        // Keyless cardless providers work even with empty API key
        let pollAnon = APIProviderConfig.presetProvider(for: .pollinations)
        XCTAssertEqual(pollAnon.authStyle, .none)
        XCTAssertEqual(pollAnon.baseURL, "https://text.pollinations.ai/openai")
        XCTAssertTrue(pollAnon.isConfigured)
        let pollKeyed = APIProviderConfig.presetProvider(for: .pollinations, apiKey: "pk_test_123")
        XCTAssertEqual(pollKeyed.authStyle, .bearer)
        XCTAssertEqual(pollKeyed.baseURL, "https://gen.pollinations.ai/v1")
        let ovhAnon = APIProviderConfig.presetProvider(for: .ovhcloud)
        XCTAssertEqual(ovhAnon.authStyle, .none)
        XCTAssertTrue(ovhAnon.isConfigured)
        let zen = APIProviderConfig.presetProvider(for: .opencodeZen, apiKey: "public")
        XCTAssertEqual(zen.baseURL, "https://opencode.ai/zen/v1")
        XCTAssertTrue(zen.models.contains("deepseek-v4.1-flash-free"))
        let routeway = APIProviderConfig.presetProvider(for: .routeway, apiKey: "rw-key")
        XCTAssertEqual(routeway.baseURL, "https://api.routeway.ai/v1")
        XCTAssertEqual(BudgetGuardService.shared.rate(for: .pollinations, modelId: "openai-fast").rate.inputPerMillion, 0.0)
        XCTAssertEqual(BudgetGuardService.shared.rate(for: .opencodeZen, modelId: "deepseek-v4.1-flash-free").rate.inputPerMillion, 0.0)
        XCTAssertEqual(ProviderKind.zai.quotaProfile.recommendedMaxConcurrency, 1)
        XCTAssertEqual(ProviderKind.nvidia.quotaProfile.recommendedMaxConcurrency, 12)
        XCTAssertEqual(ProviderKind.openRouter.quotaProfile.requestsPerDay, 50)
    }

    // 15. ModelRouter respects scarce daily/minute quota, live headers, Z.ai=1 cap, and Gemini OpenAI vs native URL
    func testModelRouterConservesScarceDailyQuotaAndRespectsRPM() {
        let openRouter = APIProviderConfig.presetProvider(for: .openRouter, apiKey: "sk-or-123")
        let nvidia = APIProviderConfig.presetProvider(for: .nvidia, apiKey: "nvapi-123")
        let zai = APIProviderConfig.presetProvider(for: .zai, apiKey: "z-123")

        // OpenRouter almost out of 50 RPD + Z.ai busy at its 1-concurrency limit -> NVIDIA NIM wins
        let now = Date()
        var orUsage = ProviderQuotaUsage(recentRequestTimestamps: Array(repeating: now.addingTimeInterval(-300), count: 48))
        orUsage.prune(now: now)
        let zKey = ModelRouteKey(providerId: zai.id, modelId: "glm-4.7-flash")

        let decision = ModelRouter.selectModelForHire(
            name: "KodAnalist",
            title: "Swift Yazılım Geliştirici",
            systemPrompt: "Kod geliştir",
            requestedModel: "auto",
            providers: [openRouter, zai, nvidia],
            existingAgents: [],
            providerStatuses: [:],
            providerCooldowns: [:],
            modelMetrics: [zKey: ModelRuntimeMetrics(inFlightCount: 1)],
            providerQuotaUsage: [openRouter.id: orUsage],
            now: now
        )
        XCTAssertEqual(decision.provider.id, nvidia.id)
        XCTAssertFalse(decision.reason.isEmpty)

        // Gemini OpenAI compat URL vs native URL endpoint resolution
        let geminiNative = APIProviderConfig.presetProvider(for: .gemini, apiKey: "AIza-123")
        let geminiCompat = APIProviderConfig(
            name: "Gemini OpenAI",
            kind: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai/",
            apiKey: "AIza-123",
            models: ["gemini-2.5-flash"],
            defaultModel: "gemini-2.5-flash"
        )
        XCTAssertEqual(LLMClient.resolvedEndpointKind(for: geminiNative), .gemini)
        XCTAssertNotEqual(LLMClient.resolvedEndpointKind(for: geminiCompat), .gemini)
    }
}

private extension APIProviderConfig {
    func quotaProfileQuotaMissing(kind: ProviderKind) -> Bool {
        kind.quotaProfile.quotaBadge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
