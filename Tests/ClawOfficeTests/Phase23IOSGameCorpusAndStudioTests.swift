import Foundation
import XCTest
@testable import ClawOffice

@MainActor
final class Phase23IOSGameCorpusAndStudioTests: XCTestCase {
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Phase23IOSGame-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    func testIOSGamePlatformsRolesAndBuiltInSkillsRegistered() {
        XCTAssertTrue(AppPlatformKind.allCases.contains(.iosGameSpriteKit))
        XCTAssertTrue(AppPlatformKind.allCases.contains(.iosGameRealityKit))
        XCTAssertTrue(AppPlatformKind.iosGameSpriteKit.isIOSAppOrGame)
        XCTAssertTrue(AppPlatformKind.iosGameRealityKit.isIOSAppOrGame)

        let roles = AgentRoleTemplate.defaultTemplates()
        let roleNames = Set(roles.map(\.name))
        XCTAssertTrue(roleNames.contains("Oyun Tasarımcısı"))
        XCTAssertTrue(roleNames.contains("Oyun Motoru Uzmanı"))
        XCTAssertTrue(roleNames.contains("Ekonomi & Monetizasyon"))

        let skillIds = Set(OpenClawWorkspaceService.builtInSkills().map(\.id))
        XCTAssertTrue(skillIds.contains("ios-game-kit"))
        XCTAssertTrue(skillIds.contains("mobile-game-hit"))
    }

    func testIOSGameDomainHintsRouteTurkishAndEnglishQueries() {
        let hints = MemoryIndexService.detectQueryDomainHints(
            "iosta mobil oyun nasıl tutar hybrid casual spritekit 120fps retention storekit gamekit"
        )
        XCTAssertTrue(hints.domains.contains("ios_game_market"))
        XCTAssertTrue(hints.domains.contains("ios_game_design"))
        XCTAssertTrue(hints.domains.contains("ios_game_engineering"))
        XCTAssertTrue(hints.domains.contains("ios_game_services"))
    }

    func testIOSGameRAGCorpusRetrievesMarketDesignAndEngineeringHits() throws {
        let ws = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        let dbPath = URL(fileURLWithPath: ws).appendingPathComponent("Data/corpus_knowledge.sqlite").path
        try XCTSkipUnless(FileManager.default.fileExists(atPath: dbPath), "corpus_knowledge.sqlite missing")

        let queries = [
            "iosta mobil oyun nasıl tutar hybrid casual d1 d7 retention",
            "spritekit 120fps delta time physics bug",
            "storekit 2 gamekit corehaptics faucet sink"
        ]
        for q in queries {
            let t0 = Date()
            let hits = MemoryIndexService.shared.searchMemory(query: q, agentId: nil, workspacePath: ws, limit: 6)
            let dt = Date().timeIntervalSince(t0)
            XCTAssertFalse(hits.isEmpty, "Expected RAG hits for game query: \(q)")
            XCTAssertTrue(hits.contains(where: { $0.source == "corpus" || $0.source == "recipe" }))
            XCTAssertLessThan(dt, 2.5, "Game RAG query took \(dt)s")
        }
    }

    func testIOSGameScaffoldsDetectAndCompileOnSimulatorWhenXcodeAvailable() async throws {
        let spriteDir = tmpDir.appendingPathComponent("NeonPulse2D", isDirectory: true)
        let sc2D = AppProjectScaffold.scaffold(appName: "NeonPulse2D", platform: .iosGameSpriteKit, at: spriteDir)
        XCTAssertTrue(sc2D.succeeded, sc2D.message)
        XCTAssertEqual(AppPlatformKind.detect(workspacePath: spriteDir.path), .iosGameSpriteKit)

        let realityDir = tmpDir.appendingPathComponent("OrbitCube3D", isDirectory: true)
        let sc3D = AppProjectScaffold.scaffold(appName: "OrbitCube3D", platform: .iosGameRealityKit, at: realityDir)
        XCTAssertTrue(sc3D.succeeded, sc3D.message)
        XCTAssertEqual(AppPlatformKind.detect(workspacePath: realityDir.path), .iosGameRealityKit)

        let env = EnvironmentSDKProbe.current(forceRefresh: true)
        try XCTSkipUnless(env.hasXcodeGen && env.hasXcodeBuild && env.preferredSimulator != nil, "XcodeGen/Xcode/iOS Simulator unavailable")

        let plan = ProjectBuildProfile.resolvePlan(workspacePath: spriteDir.path, sdk: env)
        XCTAssertEqual(plan.platform, .iosGameSpriteKit)
        let testOrBuildCmd = try XCTUnwrap(plan.testCommand ?? plan.buildCommand)
        let buildRes = await PowerShellTools.runCommand(testOrBuildCmd, workspacePath: spriteDir.path, wrapWithRTK: false, timeoutSeconds: 180)
        XCTAssertTrue(buildRes.succeeded, "SpriteKit game scaffold failed xcodebuild: \(buildRes.output)")

        let plan3D = ProjectBuildProfile.resolvePlan(workspacePath: realityDir.path, sdk: env)
        XCTAssertEqual(plan3D.platform, .iosGameRealityKit)
        let build3DCmd = try XCTUnwrap(plan3D.buildCommand)
        let build3DRes = await PowerShellTools.runCommand(build3DCmd, workspacePath: realityDir.path, wrapWithRTK: false, timeoutSeconds: 180)
        XCTAssertTrue(build3DRes.succeeded, "RealityKit game scaffold failed xcodebuild: \(build3DRes.output)")
    }

    func testUnityMobilePlatformScaffoldRAGRoutingBuildPlanAndCSWriteGuard() async throws {
        XCTAssertTrue(AppPlatformKind.allCases.contains(.unityMobile))
        XCTAssertTrue(AgentRoleTemplate.defaultTemplates().contains(where: { $0.name == "Unity C# Uzmanı" }))
        XCTAssertTrue(OpenClawWorkspaceService.builtInSkills().contains(where: { $0.id == "unity-mobile-kit" }))

        let unityHints = MemoryIndexService.detectQueryDomainHints("unity urp il2cpp raycastnonalloc objectpool csharp ios")
        XCTAssertTrue(unityHints.domains.contains("ios_game_unity"))

        let ws = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        let dbPath = URL(fileURLWithPath: ws).appendingPathComponent("Data/corpus_knowledge.sqlite").path
        if FileManager.default.fileExists(atPath: dbPath) {
            let hits = MemoryIndexService.shared.searchMemory(
                query: "unity urp il2cpp raycastnonalloc pbxproject addressables",
                agentId: nil,
                workspacePath: ws,
                limit: 6
            )
            XCTAssertFalse(hits.isEmpty)
            XCTAssertTrue(hits.contains(where: { $0.source == "corpus" || $0.source == "recipe" }))
        }

        let unityDir = tmpDir.appendingPathComponent("CrimsonUnityGame", isDirectory: true)
        let sc = AppProjectScaffold.scaffold(appName: "CrimsonUnityGame", platform: .unityMobile, at: unityDir)
        XCTAssertTrue(sc.succeeded, sc.message)
        XCTAssertEqual(AppPlatformKind.detect(workspacePath: unityDir.path), .unityMobile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unityDir.appendingPathComponent("Assets/Scripts/Core/GameConfig.cs").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unityDir.appendingPathComponent("Assets/Editor/CrimsBuild.cs").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unityDir.appendingPathComponent("Assets/Tests/EditMode/CrimsGame.Tests.EditMode.asmdef").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unityDir.appendingPathComponent(".gitignore").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unityDir.appendingPathComponent(".graphifyignore").path))

        let kiloProv = APIProviderConfig(name: "Kilo", kind: .kilo, baseURL: "https://api.kilo.ai/api/gateway", apiKey: "k-test")
        let kiloPing = try LLMClient.resolvePingURLRequest(for: kiloProv) { prov, path in
            var r = URLRequest(url: URL(string: prov.normalizedBaseURL + path)!)
            r.setValue("Bearer \(prov.apiKey)", forHTTPHeaderField: "Authorization")
            return r
        }
        XCTAssertEqual(kiloPing.url?.absoluteString, "https://api.kilo.ai/api/profile")

        let orProv = APIProviderConfig(name: "OR", kind: .openRouter, baseURL: "https://openrouter.ai/api/v1", apiKey: "sk-or-test")
        let orPing = try LLMClient.resolvePingURLRequest(for: orProv) { prov, path in
            URLRequest(url: URL(string: prov.normalizedBaseURL + path)!)
        }
        XCTAssertEqual(orPing.url?.absoluteString, "https://openrouter.ai/api/v1/auth/key")
        XCTAssertFalse(AppConfig.defaultProjectsRootDirectory().isEmpty)

        XCTAssertTrue(EnvironmentSDKProbe.isStandaloneUnityCLIBinary("/Users/tester/.unity/bin/unity"))
        XCTAssertFalse(EnvironmentSDKProbe.isStandaloneUnityCLIBinary("/Applications/Unity/Hub/Editor/6000.6.11f1/Unity.app/Contents/MacOS/Unity"))
        let probedUnity = EnvironmentSDKProbe.probeUnityEditorExecutable()
        if !probedUnity.isEmpty {
            XCTAssertFalse(EnvironmentSDKProbe.isStandaloneUnityCLIBinary(probedUnity), "Must never select Unity CLI wrapper instead of Unity Editor")
        }

        let withUnitySDK = SDKEnvironmentSnapshot(
            hasUnityEditor: true,
            unityEditorPath: "/Applications/Unity/Hub/Editor/2022.3.50f1/Unity.app/Contents/MacOS/Unity"
        )
        let unityPlan = ProjectBuildProfile.resolvePlan(workspacePath: unityDir.path, sdk: withUnitySDK)
        XCTAssertEqual(unityPlan.platform, .unityMobile)
        XCTAssertTrue(unityPlan.buildCommand?.contains("-batchmode") == true)
        XCTAssertTrue(unityPlan.buildCommand?.contains("CrimsBuild.ValidateCompile") == true)
        XCTAssertTrue(unityPlan.testCommand?.contains("-testPlatform EditMode") == true)
        XCTAssertFalse(unityPlan.testCommand?.contains("-quit ") == true, "Unity -runTests must not pass -quit")

        let externalUnityDir = tmpDir.appendingPathComponent("ExternalUnityProject", isDirectory: true)
        try FileManager.default.createDirectory(at: externalUnityDir.appendingPathComponent("ProjectSettings"), withIntermediateDirectories: true)
        try "m_EditorVersion: 6000.6.11f1\n".write(to: externalUnityDir.appendingPathComponent("ProjectSettings/ProjectVersion.txt"), atomically: true, encoding: .utf8)
        let externalPlan = ProjectBuildProfile.resolvePlan(workspacePath: externalUnityDir.path, sdk: withUnitySDK)
        XCTAssertEqual(externalPlan.platform, .unityMobile)
        XCTAssertTrue(externalPlan.buildCommand?.contains("-batchmode") == true)
        XCTAssertFalse(externalPlan.buildCommand?.contains("CrimsBuild.ValidateCompile") == true, "External projects without CrimsBuild.cs should validate compile cleanly without -executeMethod")

        let noUnitySDK = SDKEnvironmentSnapshot()
        let missingPlan = ProjectBuildProfile.resolvePlan(workspacePath: unityDir.path, sdk: noUnitySDK)
        XCTAssertNil(missingPlan.buildCommand)
        XCTAssertTrue(missingPlan.missingSDKGuidance?.contains("unity-hub") == true)

        let playerCS = unityDir.appendingPathComponent("Assets/Scripts/Gameplay/PlayerController.cs")
        let originalCS = try String(contentsOf: playerCS, encoding: .utf8)
        let wipeAttempt = await PowerShellTools.executeAgentTool(
            name: "write_file",
            argument: "Assets/Scripts/Gameplay/PlayerController.cs|||// wiped\n",
            agentName: "Unity C# Uzmanı",
            workspacePath: unityDir.path,
            useRTK: false,
            allowWrites: true
        )
        XCTAssertFalse(wipeAttempt.succeeded, "write_file shrink guard must protect .cs Unity files")
        let preservedCS = try String(contentsOf: playerCS, encoding: .utf8)
        XCTAssertEqual(preservedCS, originalCS)
    }
}
