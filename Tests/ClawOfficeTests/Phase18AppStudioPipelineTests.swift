import XCTest
@testable import ClawOffice

@MainActor
final class Phase18AppStudioPipelineTests: XCTestCase {

    func testPipelineModeIncludesAppStudioSprintAndCodableRoundtrip() throws {
        XCTAssertTrue(PipelineMode.allCases.contains(.appStudioSprint))
        let encoded = try JSONEncoder().encode(PipelineMode.appStudioSprint)
        let decoded = try JSONDecoder().decode(PipelineMode.self, from: encoded)
        XCTAssertEqual(decoded, .appStudioSprint)
        XCTAssertTrue(PipelineMode.appStudioSprint.summary.contains("Vision QA"))
    }

    func testBuiltInSkillsIncludeFourAppStudioSpecialists() {
        let skills = OpenClawWorkspaceService.builtInSkills()
        let ids = Set(skills.map(\.id))
        XCTAssertGreaterThanOrEqual(skills.count, 11)
        XCTAssertTrue(ids.contains("app-design-system"))
        XCTAssertTrue(ids.contains("ios-sim-qa"))
        XCTAssertTrue(ids.contains("web-a11y-perf"))
        XCTAssertTrue(ids.contains("store-release-kit"))
    }

    func testRAGTwoStageFTSDomainHintsAndAppStudioCorpusRetrieval() throws {
        let ws = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path

        let focused = MemoryIndexService.focusedFTSQueryExpression(from: "SwiftUI NavigationStack Observable iOS")
        XCTAssertTrue(focused.contains("AND"))

        let hints = MemoryIndexService.detectQueryDomainHints("Tailwind arayüz kontrast tasarımı iOS simctl")
        XCTAssertTrue(hints.domains.contains("app_studio_ui"))
        XCTAssertTrue(hints.domains.contains("app_studio_ios"))

        _ = try TestWorkspace.requireCorpus(workspacePath: ws)
        let memURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase18-rag-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: memURL) }
        let mem = MemoryIndexService(databaseURL: memURL)

        let hits = mem.searchMemory(
            query: "XcodeGen project.yml simctl simulator NavigationStack",
            workspacePath: ws,
            limit: 6
        )
        XCTAssertFalse(hits.isEmpty, "Upgraded RAG must retrieve enriched App Studio corpus guidance")
        let titlesJoined = hits.map(\.snippet).joined(separator: "\n")
        XCTAssertTrue(titlesJoined.contains("XcodeGen") || titlesJoined.contains("simctl") || titlesJoined.contains("NavigationStack"))
    }
}
