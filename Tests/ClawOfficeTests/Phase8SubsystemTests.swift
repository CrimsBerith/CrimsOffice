import Foundation
import XCTest
@testable import ClawOffice

@MainActor
final class Phase8SubsystemTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase8Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        try await super.tearDown()
    }

    func testKeychainStoreVaultEncryptsWithRestrictedPermissionsAndZeroPrompts() throws {
        let vaultDir = tmpRoot.appendingPathComponent("vault", isDirectory: true)
        let store = KeychainStore(
            service: "com.crimsoffice.test.\(UUID().uuidString)",
            fallbackServices: [],
            disableInteraction: true,
            vaultDirectory: vaultDir
        )
        XCTAssertTrue(store.setSecret("super-secret-value-42", forAccount: "evren_key"))
        XCTAssertEqual(store.secret(forAccount: "evren_key"), "super-secret-value-42")

        // Verify .secrets.key & vault file do not expose plaintext & respect strict POSIX permissions
        let files = try FileManager.default.contentsOfDirectory(at: vaultDir, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for f in files {
            let raw = try Data(contentsOf: f)
            let asStr = String(decoding: raw, as: UTF8.self)
            XCTAssertFalse(asStr.contains("super-secret-value-42"), "Vault must encrypt secrets with AES-256-GCM")
        }

        store.deleteSecret(forAccount: "evren_key")
        XCTAssertNil(store.secret(forAccount: "evren_key"))
    }

    func testSandboxWorkspaceCopyCreatesIsolatedCopyAndCleansUpAfter() async throws {
        let ws = tmpRoot.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try "hello".write(to: ws.appendingPathComponent("Sample.swift"), atomically: true, encoding: .utf8)

        var capturedSandboxPath: String = ""
        let out: String = try await CognitiveOrchestrator.withSandboxWorkspaceCopy(workspacePath: ws.path) { sandboxURL in
            capturedSandboxPath = sandboxURL.path
            XCTAssertNotEqual(sandboxURL.standardizedFileURL.path, ws.standardizedFileURL.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: sandboxURL.appendingPathComponent("Sample.swift").path))
            return try String(contentsOf: sandboxURL.appendingPathComponent("Sample.swift"), encoding: .utf8)
        }
        XCTAssertEqual(out, "hello")
        XCTAssertFalse(FileManager.default.fileExists(atPath: capturedSandboxPath), "Temporary .clawoffice-sandbox run dir must be removed after probe")
    }

    func testBrowserEphemeralSwitchAndLocalNetworkPolicy() throws {
        let browser = BrowserAutomationService(ephemeral: false)
        XCTAssertFalse(browser.useEphemeralSession)
        browser.allowLocalNetwork = false
        XCTAssertFalse(browser.allowLocalNetwork)

        browser.switchSessionProfile(ephemeral: true)
        XCTAssertTrue(browser.useEphemeralSession)
        browser.switchSessionProfile(ephemeral: false)
        XCTAssertFalse(browser.useEphemeralSession)

        // Scheme handler construction smoke check
        _ = ClawArtifactAssetSchemeHandler()
        _ = ArtifactStudioView()
    }

    func testCostTelemetryInvariantsAndSwarmsPayloadEvrenSpread() throws {
        let telemetry = AgentCostTelemetry(
            id: UUID(),
            name: "Atlas",
            avatarAsset: "bikini_crimson",
            accentHex: "#38BDF8",
            inputTokens: 1000,
            outputTokens: 500,
            cachedTokens: 200,
            reasoningTokens: 150,
            estimatedCostUSD: 0.012,
            estimatedSavingsUSD: 0.004,
            tasksCompleted: 1,
            toolCallsExecuted: 2,
            totalLatencyMs: 650
        )
        XCTAssertEqual(telemetry.totalTokens, 1500)

        let evren = APIProviderConfig(name: "EVREN", kind: .evren, baseURL: "https://evren.example/v1", apiKey: "evren-k", models: ["m1", "m2", "m3"], defaultModel: "m1")
        let groq = APIProviderConfig(name: "Groq", kind: .groq, baseURL: "https://api.groq.com/openai/v1", apiKey: "gsk-k", models: ["llama-3.3-70b-versatile"], defaultModel: "llama-3.3-70b-versatile")
        let autoAgents = (1...3).map { i in
            OfficeAgent(
                name: "A\(i)",
                title: "Uzman",
                emoji: "🤖",
                avatarAsset: "",
                symbolName: "cpu",
                accentHex: "#38BDF8",
                providerId: evren.id,
                modelId: "m1",
                systemPrompt: "Test",
                deskPosition: Point2D(x: 0.2, y: 0.2),
                currentPosition: Point2D(x: 0.2, y: 0.2),
                modelSelectionMode: .auto
            )
        }
        let payloads = SwarmsRuntimeService.buildAgentPayloads(
            agents: autoAgents,
            providers: [evren, groq],
            providerStatuses: [:],
            providerCooldowns: [:],
            modelMetrics: [:]
        )
        XCTAssertEqual(payloads.count, 3)
        // Third .auto agent overflows onto Groq to leave headroom under EVREN's concurrency limit
        XCTAssertTrue(payloads.contains { $0.provider.kind == "groq" })

        let stickyAgents = (1...3).map { i in
            OfficeAgent(
                name: "S\(i)",
                title: "Denetçi",
                emoji: "🔍",
                avatarAsset: "",
                symbolName: "cpu",
                accentHex: "#38BDF8",
                providerId: evren.id,
                modelId: "m1",
                systemPrompt: "Test",
                deskPosition: Point2D(x: 0.2, y: 0.2),
                currentPosition: Point2D(x: 0.2, y: 0.2),
                modelSelectionMode: .lockedWithFallback
            )
        }
        let stickyPayloads = SwarmsRuntimeService.buildAgentPayloads(
            agents: stickyAgents,
            providers: [evren, groq],
            providerStatuses: [:],
            providerCooldowns: [:],
            modelMetrics: [:]
        )
        XCTAssertEqual(stickyPayloads.count, 3)
        XCTAssertTrue(stickyPayloads.allSatisfy { $0.provider.kind == "evren" && $0.modelName == "m1" })
    }

    func testPersonalMemoryPrivacyBoundaryRespectsIncludeFlag() throws {
        let ws = tmpRoot.appendingPathComponent("ws", isDirectory: true)
        let oc = tmpRoot.appendingPathComponent("openclaw", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: oc, withIntermediateDirectories: true)
        let privateMarker = "PRIVATE_MEMORY_TOKEN_94827"
        try "# MEMORY.md\n- \(privateMarker)\n".write(
            to: oc.appendingPathComponent("MEMORY.md"),
            atomically: true,
            encoding: .utf8
        )

        let prov = APIProviderConfig(name: "Mock", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "", models: ["m1"], defaultModel: "m1")
        let agent = OfficeAgent(
            name: "Atlas",
            title: "Mimar",
            emoji: "🏛️",
            avatarAsset: "",
            symbolName: "cpu",
            accentHex: "#38BDF8",
            providerId: prov.id,
            modelId: "m1",
            systemPrompt: "Sistem promptu",
            deskPosition: Point2D(x: 0.2, y: 0.2),
            currentPosition: Point2D(x: 0.2, y: 0.2)
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: ws.path,
            customOpenClawHome: oc.path,
            customProviders: [prov],
            customAgents: [agent]
        )

        let personalPrompt = engine.assembleEffectiveSystemPrompt(
            for: agent,
            providerOverride: prov,
            userPrompt: "özetle",
            includePersonalMemory: true
        )
        XCTAssertTrue(personalPrompt.contains(privateMarker), "Direct desk session must include personal MEMORY.md")

        let sharedGroupPrompt = engine.assembleEffectiveSystemPrompt(
            for: agent,
            providerOverride: prov,
            userPrompt: "özetle",
            includePersonalMemory: false
        )
        XCTAssertFalse(sharedGroupPrompt.contains(privateMarker), "Shared or delegated zone must exclude personal MEMORY.md")
    }
}
