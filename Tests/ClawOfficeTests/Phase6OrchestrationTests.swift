import Foundation
import XCTest
@testable import ClawOffice

@MainActor
final class Phase6OrchestrationTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase6Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        try await super.tearDown()
    }

    func testBlackboardVersioningSnapshotAndPromptInjection() throws {
        let prov = APIProviderConfig(name: "Mock", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "", models: ["m"], defaultModel: "m")
        let agent = OfficeAgent(
            name: "Atlas",
            title: "Mimar",
            emoji: "🧠",
            avatarAsset: "",
            symbolName: "brain",
            accentHex: "#38BDF8",
            providerId: prov.id,
            modelId: "m",
            systemPrompt: "Sistem",
            deskPosition: Point2D(x: 0.2, y: 0.2),
            currentPosition: Point2D(x: 0.2, y: 0.2)
        )
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: tmpRoot.path,
            customOpenClawHome: tmpRoot.path,
            customProviders: [prov],
            customAgents: [agent]
        )

        XCTAssertTrue(engine.blackboard.isEmpty)
        engine.blackboard.write(key: "goal", value: "Mimariyi güçlendir", authorAgent: "Kullanıcı")
        engine.blackboard.write(key: "goal", value: "Mimariyi güçlendir v2", authorAgent: "Atlas")
        XCTAssertEqual(engine.blackboard.read(key: "goal")?.version, 2)
        XCTAssertTrue(engine.blackboard.snapshotSummary().contains("v2"))

        let effectivePrompt = engine.assembleEffectiveSystemPrompt(for: agent, providerOverride: prov, userPrompt: "Devam")
        XCTAssertTrue(effectivePrompt.contains("[ORTAK BLACKBOARD BELLEĞİ]"))
        XCTAssertTrue(effectivePrompt.contains("Mimariyi güçlendir v2"))

        engine.blackboard.clear()
        XCTAssertTrue(engine.blackboard.isEmpty)
    }

    func testFileLockRegistryCanonicalExclusionAndCandidateExtraction() throws {
        let ws = tmpRoot.appendingPathComponent("repo", isDirectory: true)
        let srcDir = ws.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let registry = FileLockRegistry()
        let ownerA = UUID()
        let ownerB = UUID()

        let candidates = FileLockRegistry.extractCandidatePaths(
            from: "Fix race inside Sources/Engine.swift and Tests/EngineTests.swift",
            workspacePath: ws.path
        )
        XCTAssertEqual(candidates.count, 2)

        XCTAssertTrue(registry.tryAcquire(paths: ["Sources/Engine.swift"], ownerId: ownerA, workspacePath: ws.path))
        // Aliased dotted path referencing exact same canonical file must conflict for ownerB
        XCTAssertFalse(registry.tryAcquire(paths: ["Sources/../Sources/Engine.swift"], ownerId: ownerB, workspacePath: ws.path))
        // Disjoint file succeeds for ownerB
        XCTAssertTrue(registry.tryAcquire(paths: ["Tests/EngineTests.swift"], ownerId: ownerB, workspacePath: ws.path))

        registry.release(ownerId: ownerA)
        XCTAssertTrue(registry.tryAcquire(paths: ["Sources/Engine.swift"], ownerId: ownerB, workspacePath: ws.path))
        registry.release(ownerId: ownerB)
        XCTAssertTrue(registry.activeLockedPaths().isEmpty)
    }

    func testSwarmsRunResultBackwardCompatibilityAndEditedArtifactsDecode() throws {
        let legacyJSON = """
        {
          "run_id": "abc123",
          "swarm_type": "SequentialWorkflow",
          "status": "completed",
          "duration_ms": 120,
          "final_output": "done",
          "steps": []
        }
        """
        let legacy = try JSONDecoder().decode(SwarmsRunResult.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.editedFiles, [])
        XCTAssertEqual(legacy.artifacts, [])

        let extendedJSON = """
        {
          "run_id": "xyz789",
          "swarm_type": "HierarchicalSwarm",
          "status": "completed",
          "duration_ms": 450,
          "final_output": "updated",
          "steps": [],
          "edited_files": ["Sources/App.swift"],
          "artifacts": [{"kind": "mermaid", "source": "flowchart LR\\nA-->B", "agent_name": "Atlas"}]
        }
        """
        let extended = try JSONDecoder().decode(SwarmsRunResult.self, from: Data(extendedJSON.utf8))
        XCTAssertEqual(extended.editedFiles, ["Sources/App.swift"])
        XCTAssertEqual(extended.artifacts.count, 1)
        XCTAssertEqual(extended.artifacts.first?.kind, "mermaid")
    }
}
