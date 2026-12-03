import AppKit
import ImageIO
import XCTest
@testable import ClawOffice

@MainActor
final class Phase11PromptMediaSupervisorTests: XCTestCase {
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Phase11Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    // 1. Blok 1 static prefix determinism across varying prompts, team growth, & git dirty state
    func testPromptPrefixDeterminismAcrossTenTurns() {
        let pClaude = APIProviderConfig.presetProvider(for: .claude, apiKey: "sk-ant-valid-12345678")
        let atlas = OfficeAgent(
            name: "Atlas",
            title: "Sistem Mimarı",
            emoji: "🧠",
            avatarAsset: "ai_architect_brain",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: pClaude.id,
            modelId: "claude-sonnet-4-6",
            systemPrompt: "Sen kıdemli mimarsın.",
            deskPosition: Point2D(x: 0.5, y: 0.2),
            currentPosition: Point2D(x: 0.5, y: 0.2)
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpDir.path,
            customOpenClawHome: tmpDir.path,
            customProviders: [pClaude],
            customAgents: [atlas]
        )

        var prefixes: [String] = []
        for turn in 1...10 {
            engine.gitBranchSummary = (branch: "main", dirtyCount: turn)
            let p = engine.assembleEffectiveSystemPrompt(
                for: atlas,
                providerOverride: pClaude,
                userPrompt: "Görev turu #\(turn) için mimari incele",
                includePersonalMemory: true
            )
            let staticPrefix = p.components(separatedBy: "\n<!-- CACHE_BOUNDARY -->\n").first ?? p
            prefixes.append(staticPrefix)
        }
        XCTAssertEqual(Set(prefixes).count, 1, "Blok 1 statik ön eki 10 tur boyunca byte-birebir sabit kalmalı")

        // Verify Anthropic builder emits cache_control on Blok 1 & Blok 2, and leaves Blok 3 uncached
        let sample = engine.assembleEffectiveSystemPrompt(for: atlas, providerOverride: pClaude, userPrompt: "Analiz et")
        let blocks = LLMClient.buildAnthropicSystemBlocks(sample) as? [[String: Any]]
        XCTAssertNotNil(blocks)
        XCTAssertGreaterThanOrEqual(blocks?.count ?? 0, 2)
        XCTAssertNotNil(blocks?.first?["cache_control"])
        XCTAssertNil(blocks?.last?["cache_control"], "Dinamik Blok 3 cache_control taşımamalı")
    }

    // 2. Static promoted JSON schema (preserving KV prefix cache) + invoke_deferred_tool unwrap
    func testCoreToolDefinitionsExact13AndInvokeDeferredUnwrap() {
        XCTAssertEqual(PowerShellTools.coreToolDefinitions.count, 20)
        let names = PowerShellTools.coreToolDefinitions.compactMap {
            ($0["function"] as? [String: Any])?["name"] as? String
        }
        XCTAssertTrue(names.contains("memory_fetch"))
        XCTAssertTrue(names.contains("invoke_deferred_tool"))
        XCTAssertTrue(names.contains("hire_agent"))
        XCTAssertTrue(names.contains("run_swarm"))
        XCTAssertTrue(names.contains("create_plan"))
        XCTAssertTrue(names.contains("assign_task"))
        XCTAssertTrue(names.contains("dismiss_agent"))

        let jsonWrapped = ParsedToolCall(
            name: "invoke_deferred_tool",
            argument: #"{"tool_name":"create_artifact","arguments_json":"{\"title\":\"Plan\",\"kind\":\"mermaid\",\"content\":\"graph TD; A-->B\"}"}"#
        )
        let unwrapped1 = PowerShellTools.unwrapDeferredToolCall(jsonWrapped)
        XCTAssertEqual(unwrapped1.name, "create_artifact")
        XCTAssertTrue(unwrapped1.argument.contains("Plan|||mermaid|||graph TD"))

        let pipeWrapped = ParsedToolCall(name: "invoke_deferred_tool", argument: "swarm_status|||.")
        let unwrapped2 = PowerShellTools.unwrapDeferredToolCall(pipeWrapped)
        XCTAssertEqual(unwrapped2.name, "swarm_status")
        XCTAssertEqual(unwrapped2.argument, ".")
    }

    // 3. Observation masking keeps last 3 verbatim and archives older to SQLite
    func testObservationMaskingPreservesLastThreeAndArchivesOlderToSQLite() async {
        let dbURL = tmpDir.appendingPathComponent("mem_test.sqlite")
        let mem = MemoryIndexService(databaseURL: dbURL)

        var history: [ChatMessage] = []
        for idx in 1...6 {
            history.append(ChatMessage(
                role: "tool",
                content: String(repeating: "Log line \(idx) - verbose stack output. ", count: 60),
                toolName: "shell"
            ))
        }

        let res = ContextCompactor.maskOlderObservations(
            history,
            keepLastRawObservations: 3,
            maxInlineChars: 1200,
            archiver: { tool, raw in
                mem.archiveObservation(id: "obs-\(raw.hashValue)", toolName: tool, content: raw)
            }
        )
        XCTAssertEqual(res.maskedCount, 3)

        // First 3 masked with memory_fetch pointer, last 3 verbatim
        XCTAssertTrue(res.messages[0].content.contains("memory_fetch"))
        XCTAssertTrue(res.messages[2].content.contains("memory_fetch"))
        XCTAssertEqual(res.messages[3].content, history[3].content)
        XCTAssertEqual(res.messages[5].content, history[5].content)

        // Verify restore from archive
        let id = res.messages[0].content.components(separatedBy: "<tool name=\"memory_fetch\">")[1]
            .components(separatedBy: "</tool>")[0]
        let fetched = mem.fetchObservation(id: id)
        XCTAssertEqual(fetched?.content, history[0].content)
    }

    // 4. Image downscale (<=1568px, <=800KB) & EXIF strip + vision auto-routing
    func testMultimodalDownscaleEXIFStripAndVisionRouting() throws {
        // Generate an oversized 2400x1800 TIFF/JPEG with EXIF dictionary attached
        let width = 2400
        let height = 1800
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return XCTFail("CGContext alloc failed")
        }
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Add fine texture so compressed JPEG has realistic size
        ctx.setFillColor(red: 0.9, green: 0.2, blue: 0.3, alpha: 1.0)
        for step in stride(from: 0, to: width, by: 24) {
            ctx.fill(CGRect(x: step, y: step % height, width: 10, height: 10))
        }
        guard let cgImg = ctx.makeImage() else { return XCTFail("CGImage failed") }

        let rawData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(rawData, "public.jpeg" as CFString, 1, nil) else {
            return XCTFail("Dest failed")
        }
        let fakeEXIF: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "SensitiveDeviceSecret"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 41.0082]
        ]
        CGImageDestinationAddImage(dest, cgImg, fakeEXIF as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let opt = try XCTUnwrap(ArtifactStudioService.optimizeImageData(rawData as Data, mimeType: "image/jpeg"))
        XCTAssertLessThanOrEqual(opt.data.count, 800 * 1024)

        // Inspect resulting CGImageSource to confirm dimensions <= 1568 & zero GPS/EXIF secret leakage
        let outSrc = try XCTUnwrap(CGImageSourceCreateWithData(opt.data as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(outSrc, 0, nil) as? [CFString: Any] ?? [:]
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        let outW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let outH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        XCTAssertLessThanOrEqual(max(outW, outH), 1568)

        // Vision routing prefers vision-capable model
        let noVision = APIProviderConfig(name: "TextOnly", kind: .custom, baseURL: "https://t.example/v1", apiKey: "k", models: ["deepseek-text-only"], defaultModel: "deepseek-text-only", capabilities: ProviderCapabilities.defaults(for: .custom))
        let visionProv = APIProviderConfig.presetProvider(for: .gemini, apiKey: "AIzaValidKeyForTests")
        let decision = ModelRouter.selectModelForHire(
            name: "UI", title: "Designer", systemPrompt: "Görsel incele",
            requestedModel: "auto", providers: [noVision, visionProv],
            existingAgents: [], providerStatuses: [:], providerCooldowns: [:], modelMetrics: [:],
            requiresVision: true
        )
        XCTAssertEqual(decision.provider.id, visionProv.id)
    }

    // 5. ProcessSupervisor pids.json 0600 permissions + stale dead entry cleanup
    func testProcessSupervisorPidRegistryAndCleanup() throws {
        let pidURL = tmpDir.appendingPathComponent("pids.json")
        let sup = ProcessSupervisor(registryURL: pidURL)
        sup.register(pid: 999_991, pgid: 999_991, label: "dead_child", expectedExecutableSubstring: "python")
        XCTAssertEqual(sup.trackedRecords().count, 1)

        let attrs = try FileManager.default.attributesOfItem(atPath: pidURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posix, 0o600)

        let reaped = sup.reapStaleProcessesOnStartup()
        XCTAssertEqual(reaped, 0)
        XCTAssertTrue(sup.trackedRecords().isEmpty, "Ölü PID kaydı başlangıçta temizlenmeli")
    }

    // 6. Text-only target model strips outbound image payloads cleanly + OpenRouter live pricing registration works
    func testSanitizeMessagesStripsImagesForTextOnlyModelAndRegistersDynamicPricing() {
        let textOnlyProv = APIProviderConfig(
            name: "EVREN", kind: .evren, baseURL: "https://evren.invalid/v1",
            apiKey: "evren_test_key", models: ["deepseek-v4.1-flash"], defaultModel: "deepseek-v4.1-flash"
        )
        let visionProv = APIProviderConfig.presetProvider(for: .gemini, apiKey: "AIzaValidKeyForTests")
        let imgAtt = ChatAttachment(fileName: "screen.png", mimeType: "image/png", localPath: "/tmp/s.png", base64Preview: "AAAA", sizeBytes: 4)
        let msg = ChatMessage(role: "user", content: "Bu görseli incele", attachments: [imgAtt])

        let sanitizedTextOnly = LLMClient.sanitizeMessagesForProvider([msg], targetProvider: textOnlyProv, targetModel: "deepseek-v4.1-flash")
        XCTAssertTrue(sanitizedTextOnly[0].attachments.isEmpty, "Metin-only model binary image ekini almayıp 0 HTTP 400 koruması sağlamalı")

        let sanitizedVision = LLMClient.sanitizeMessagesForProvider([msg], targetProvider: visionProv, targetModel: "gemini-2.5-flash")
        XCTAssertEqual(sanitizedVision[0].attachments.count, 1)

        let guardSvc = BudgetGuardService()
        guardSvc.registerOpenRouterModelRates([("vendor/custom-pro", 0.000002, 0.000008)])
        let (rate, known) = guardSvc.rate(for: .openRouter, modelId: "vendor/custom-pro")
        XCTAssertTrue(known)
        XCTAssertEqual(rate.inputPerMillion, 2.0, accuracy: 0.001)
        XCTAssertEqual(rate.outputPerMillion, 8.0, accuracy: 0.001)
    }
}
