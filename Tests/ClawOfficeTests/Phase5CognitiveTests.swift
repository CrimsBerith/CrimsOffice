import Foundation
import XCTest
@testable import ClawOffice

@MainActor
final class Phase5CognitiveTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase5Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        try await super.tearDown()
    }

    func testModelAgnosticCognitiveScaffoldNeverDowngradesFlashModels() throws {
        let prov = APIProviderConfig(name: "MockProv", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "", models: ["deepseek-v4.1-flash"], defaultModel: "deepseek-v4.1-flash")
        let fastAgent = OfficeAgent(
            name: "Kod",
            title: "Swift Geliştirici",
            emoji: "⚡️",
            avatarAsset: "",
            symbolName: "bolt",
            accentHex: "#10B981",
            providerId: prov.id,
            modelId: "deepseek-v4.1-flash",
            systemPrompt: "Kısa sistem",
            deskPosition: Point2D(x: 0.3, y: 0.3),
            currentPosition: Point2D(x: 0.3, y: 0.3)
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpRoot.path,
            customOpenClawHome: tmpRoot.path,
            customProviders: [prov],
            customAgents: [fastAgent]
        )
        let prompt = engine.assembleEffectiveSystemPrompt(for: fastAgent, providerOverride: prov, userPrompt: "Race condition çöz")
        XCTAssertTrue(prompt.contains("QUANTUM S* AKIL YÜRÜTME PROTOKOLÜ"))
        XCTAssertTrue(prompt.contains("DOĞRULANMIŞ 2-SHOT ARAÇ ÖRNEKLERİ"))
        XCTAssertTrue(prompt.contains("deepseek-v4.1-flash"))
        XCTAssertFalse(prompt.contains("kısa-net sonuca ulaş"))
    }

    func testDeterministicSandboxProbeAndJudgeShortCircuit() async throws {
        // 1. Broken Swift & broken Mermaid v12 fail deterministically
        let badSwift = "```swift\nfunc broken( -> { {\n```"
        let badSwiftProbe = CognitiveOrchestrator.verifyCandidateInSandbox(candidateText: badSwift)
        XCTAssertTrue(badSwiftProbe.didRunCompilerOrParser)
        XCTAssertFalse(badSwiftProbe.passed)

        let badMermaid = "```mermaid\nflowchart LR\nA[Func(arg)] --> B\n```"
        let badMermaidProbe = CognitiveOrchestrator.verifyCandidateInSandbox(candidateText: badMermaid)
        XCTAssertFalse(badMermaidProbe.passed)

        // 2. Valid Swift & valid Mermaid pass deterministically
        let goodSwift = "```swift\nstruct SafeMath { static func add(_ a: Int, _ b: Int) -> Int { a + b } }\n```"
        let goodSwiftProbe = CognitiveOrchestrator.verifyCandidateInSandbox(candidateText: goodSwift)
        XCTAssertTrue(goodSwiftProbe.passed)

        // 2b. A snippet that makes swiftc print far more than one pipe buffer of diagnostics must still finish (no stderr deadlock)
        let noisySwift = "```swift\n" + String(repeating: "let = ( { [ ;\n", count: 4_000) + "```"
        let started = Date()
        let noisyProbe = CognitiveOrchestrator.verifyCandidateInSandbox(candidateText: noisySwift)
        XCTAssertFalse(noisyProbe.passed && noisyProbe.didRunCompilerOrParser)
        XCTAssertLessThan(Date().timeIntervalSince(started), CognitiveOrchestrator.syntaxCheckTimeoutSeconds + 5)

        // 2c. Python snippets are syntax-checked in isolated mode
        let badPython = "```python\ndef broken(:\n    pass\n```"
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") {
            XCTAssertFalse(CognitiveOrchestrator.verifyCandidateInSandbox(candidateText: badPython).passed)
        }
        let goodPython = "```python\ndef ok(a, b):\n    return a + b\n```"
        XCTAssertTrue(CognitiveOrchestrator.verifyCandidateInSandbox(candidateText: goodPython).passed)

        // 3. Superposition picks verified winner with deterministic short-circuit
        let mockProv = APIProviderConfig(name: "Mock", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "k", models: ["m"], defaultModel: "m")
        let sup = await CognitiveOrchestrator.runSuperposition { spec in
            let text: String
            let latency: Int
            if spec.index == 0 {
                text = badSwift
                latency = 80
            } else if spec.index == 1 {
                text = goodSwift
                latency = 140
            } else {
                text = "Yüzeysel kısa metin"
                latency = 90
            }
            let probe = CognitiveOrchestrator.verifyCandidateInSandbox(candidateText: text)
            let score = CognitiveOrchestrator.scoreBranchCandidate(content: text, verification: probe, toolCallCount: spec.index == 1 ? 1 : 0, latencyMs: latency)
            return CognitiveBranchResult(
                branchName: spec.name,
                temperature: spec.temperature,
                response: LLMFinalResponse(content: text, reasoning: "", resolvedModel: "m", latencyMs: latency),
                provider: mockProv,
                verification: probe,
                score: score
            )
        }

        XCTAssertEqual(sup.allCandidates.count, 3)
        XCTAssertEqual(sup.winner?.branchName, "Minimal Cerrahi Yama")
        XCTAssertTrue(sup.summary.usedDeterministicShortCircuit)
        XCTAssertTrue(CognitiveOrchestrator.shouldEngageQuantumSuperposition(
            mode: .adaptive,
            prompt: "Bu race condition ve güvenlik audit açığını kök neden seviyesinde optimize ederek refactoring yap.",
            handoffDepth: 0
        ))
    }

    func testEmpiricalModelRouterCalibrationRewardsReliableFastModels() throws {
        let prov = APIProviderConfig(
            id: UUID(),
            name: "Balanced",
            kind: .custom,
            baseURL: "https://example.invalid/v1",
            apiKey: "test-key",
            models: ["model-alpha", "model-beta"],
            defaultModel: "model-alpha"
        )
        let kAlpha = ModelRouteKey(providerId: prov.id, modelId: "model-alpha")
        let kBeta = ModelRouteKey(providerId: prov.id, modelId: "model-beta")
        let metrics: [ModelRouteKey: ModelRuntimeMetrics] = [
            kAlpha: ModelRuntimeMetrics(inFlightCount: 0, cooldownUntil: nil, consecutiveErrors: 0, rateLimitCount: 0, successCount: 8, ewmaLatencyMs: 950, lastUsedAt: Date()),
            kBeta: ModelRuntimeMetrics(inFlightCount: 0, cooldownUntil: nil, consecutiveErrors: 2, rateLimitCount: 1, successCount: 1, ewmaLatencyMs: 14500, lastUsedAt: Date())
        ]
        let ranked = ModelRouter.suggestTopCandidates(
            name: "Yardımcı",
            title: "Araştırmacı",
            systemPrompt: "Genel görev",
            providers: [prov],
            existingAgents: [],
            providerStatuses: [prov.id: ProviderHealthStatus(providerId: prov.id, isOnline: true, latencyMs: 120, lastChecked: Date(), statusMessage: "ok")],
            providerCooldowns: [:],
            modelMetrics: metrics
        )
        XCTAssertEqual(ranked.first?.modelId, "model-alpha")
        XCTAssertGreaterThan(ranked.first?.score ?? 0, ranked.last?.score ?? 0)
    }
}
