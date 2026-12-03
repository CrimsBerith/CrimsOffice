import AppKit
import XCTest
@testable import ClawOffice

@MainActor
final class Phase19LiveEndToEndSmokeTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase19E2E-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        try await super.tearDown()
    }

    func testLiveWebPreviewServerWKWebViewDesktopAndMobileRuntimeVisionQA() async throws {
        let webDir = tmpRoot.appendingPathComponent("SmokeWebApp", isDirectory: true)
        let sc = AppProjectScaffold.scaffold(appName: "SmokeWebApp", platform: .generic, at: webDir)
        XCTAssertTrue(sc.succeeded)

        // Generate real web icon assets via CoreGraphics AppIconFactory
        let brandPNG = try XCTUnwrap(AppIconFactory.renderDeterministicBrandPNG(appName: "Smoke Web", pixels: 512))
        let webIcons = AppIconFactory.generateWebIconBundle(fromSourceData: brandPNG, publicDirURL: webDir.appendingPathComponent("public", isDirectory: true))
        XCTAssertTrue(webIcons.succeeded)

        // Write a real styled responsive page (fits 390px and 1280px cleanly, rich visual contrast, zero console errors)
        let richHTML = """
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <title>Smoke Web Studio</title>
          <link rel="icon" href="/public/favicon-32.png" />
          <style>
            * { box-sizing: border-box; }
            body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #0f172a; color: #f8fafc; padding: 24px; }
            .card { max-width: 720px; margin: 0 auto; background: linear-gradient(135deg, #1e293b, #0ea5e9); border-radius: 16px; padding: 24px; box-shadow: 0 12px 28px rgba(0,0,0,0.35); }
            .badge { display: inline-block; padding: 6px 12px; border-radius: 999px; background: rgba(255,255,255,0.2); font-size: 12px; font-weight: 700; }
            h1 { margin: 12px 0 8px; font-size: 28px; }
            p { margin: 0 0 16px; line-height: 1.5; color: #e2e8f0; }
            .btn { display: inline-block; background: #38bdf8; color: #0f172a; padding: 10px 18px; border-radius: 10px; font-weight: 700; text-decoration: none; }
          </style>
        </head>
        <body>
          <main class="card">
            <span class="badge">LIVE VISION QA</span>
            <h1>Crims App Stüdyo</h1>
            <p>Gerçek önizleme sunucusu, WKWebView 1280x800 &amp; 390x844 ekran görüntüsü ve telemetri testi.</p>
            <img src="/public/apple-touch-icon.png" width="56" height="56" alt="Brand" style="border-radius:12px;vertical-align:middle;margin-right:12px;" />
            <a class="btn" href="#ok">Hazır</a>
          </main>
        </body>
        </html>
        """
        try richHTML.write(to: webDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let browser = BrowserAutomationService(ephemeral: true)
        let report = await RuntimeVisionQAService.runRuntimeQA(
            workspacePath: webDir.path,
            browser: browser,
            providers: [],
            knownSecrets: [],
            agentName: "E2E QA"
        )

        XCTAssertTrue(report.passed, "Live Web QA should pass: \(report.summary) errors=\(report.telemetryErrors)")
        XCTAssertFalse(report.blankScreenDetected, "Rendered web HTML should never flag blank")
        XCTAssertFalse(report.layoutOverflowDetected, "Responsive layout must not overflow horizontally at 390px or 1280px")
        XCTAssertEqual(report.telemetryErrors.count, 0)
        XCTAssertEqual(report.screenshotPaths.count, 2, "Expected both 1280x800 desktop and 390x844 mobile PNG captures")
        for shotPath in report.screenshotPaths {
            XCTAssertTrue(FileManager.default.fileExists(atPath: shotPath), "Missing screenshot: \(shotPath)")
        }
    }

    func testRealIOSScaffoldGeneratesAndBuildsSimulatorBinaryWithXcodeGen() async throws {
        let sdk = EnvironmentSDKProbe.current(forceRefresh: true)
        guard sdk.hasXcodeGen, sdk.hasXcodeBuild, sdk.preferredSimulator != nil else {
            throw XCTSkip("XcodeGen, XcodeBuild, or iOS Simulator runtime unavailable on host.")
        }

        let iosDir = tmpRoot.appendingPathComponent("FitPulseSmokeIOS", isDirectory: true)
        let sc = AppProjectScaffold.scaffold(appName: "FitPulseSmoke", platform: .iosSwiftUI, at: iosDir)
        XCTAssertTrue(sc.succeeded, sc.message)

        // Generate real opaque AppIcon asset catalog inside Sources so XcodeGen bundles it cleanly
        let png = try XCTUnwrap(AppIconFactory.renderDeterministicBrandPNG(appName: "FitPulseSmoke", pixels: 1024))
        let iconRes = AppIconFactory.generateAppIconSet(
            fromSourceData: png,
            appIconSetURL: iosDir.appendingPathComponent("Sources/Assets.xcassets/AppIcon.appiconset", isDirectory: true),
            includeIOS: true,
            includeMacOS: false
        )
        XCTAssertTrue(iconRes.succeeded, iconRes.message)

        let plan = ProjectBuildProfile.resolvePlan(workspacePath: iosDir.path, sdk: sdk)
        XCTAssertEqual(plan.platform, .iosSwiftUI)
        let buildCmd = try XCTUnwrap(plan.buildCommand)

        let res = await PowerShellTools.runCommand(buildCmd, workspacePath: iosDir.path, wrapWithRTK: false, timeoutSeconds: 120)
        XCTAssertTrue(res.succeeded, "Real iOS simulator build failed:\n\(res.output)")

        let productsDir = iosDir.appendingPathComponent(".build/DerivedData/Build/Products/Debug-iphonesimulator")
        let builtItems = (try? FileManager.default.contentsOfDirectory(atPath: productsDir.path)) ?? []
        XCTAssertTrue(builtItems.contains { $0.hasSuffix(".app") }, "Expected .app bundle in \(productsDir.path); got: \(builtItems)")
    }

    func testFullGelisimAntiRepeatAndSQLiteUsageLedgerEndToEnd() async throws {
        let dbURL = tmpRoot.appendingPathComponent("e2e_mem.sqlite")
        let svc = MemoryIndexService(databaseURL: dbURL)
        let projDir = tmpRoot.appendingPathComponent("StudioProj", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: projDir.path,
            customOpenClawHome: tmpRoot.appendingPathComponent("openclaw").path,
            memoryIndex: svc
        )

        // 1. Record unresolved build error episode -> verify repeated hit increments count & prevents amnesia in prompt
        svc.recordLearningEpisode(
            projectId: engine.currentProjectId,
            category: .buildError,
            agentRole: "Yazılımcı",
            triggerPattern: "swift build error: missing Sendable conformance",
            failureContext: "TaskGroup boundary failure",
            rootCause: "Struct crossed TaskGroup without Sendable",
            avoidanceRule: "Paylaşılan DTO tiplerini mutlaka Sendable işaretle.",
            severity: 2,
            resolved: false
        )
        svc.recordLearningEpisode(
            projectId: engine.currentProjectId,
            category: .buildError,
            agentRole: "Yazılımcı",
            triggerPattern: "swift build error: missing Sendable conformance",
            failureContext: "TaskGroup boundary failure",
            rootCause: "Struct crossed TaskGroup without Sendable",
            avoidanceRule: "Paylaşılan DTO tiplerini mutlaka Sendable işaretle.",
            severity: 2,
            resolved: false
        )
        let beforeFix = svc.fetchLearningEpisodes(projectId: engine.currentProjectId)
        XCTAssertEqual(beforeFix.count, 1)
        XCTAssertEqual(beforeFix.first?.repeatCount, 2)

        if let a = engine.agents.first {
            let prompt = engine.assembleEffectiveSystemPrompt(for: a, userPrompt: "Sendable conformance düzeltmesi uygula")
            XCTAssertTrue(prompt.contains("Paylaşılan DTO tiplerini mutlaka Sendable işaretle"))
        }

        // 2. Mark resolved with verified fix
        svc.markLearningEpisodeResolved(
            projectId: engine.currentProjectId,
            category: .buildError,
            triggerPattern: "swift build error: missing Sendable conformance",
            rootCause: "Struct crossed TaskGroup without Sendable",
            verifiedFix: "Added : Sendable conformance and passed swift build"
        )
        let afterFix = svc.fetchLearningEpisodes(projectId: engine.currentProjectId)
        XCTAssertTrue(afterFix.first?.resolved == true)

        // 3. Verify cost ledger + free-tier accounting in SQLite3
        if let firstProv = engine.providers.first(where: { $0.kind == .cerebras }) ?? engine.providers.first,
           let firstAgent = engine.agents.first {
            engine.recordTurnCostTelemetry(
                agentId: firstAgent.id,
                provider: firstProv,
                modelId: "qwen-3-coder:free",
                response: LLMFinalResponse(content: "ok", reasoning: "", resolvedModel: "qwen-3-coder:free", latencyMs: 310, inputTokens: 800, outputTokens: 200, cachedTokens: 400),
                promptChars: 3200,
                toolCallsCount: 2
            )
            let sum = svc.usageSummary(projectId: engine.currentProjectId)
            XCTAssertEqual(sum.totalCalls, 1)
            XCTAssertEqual(sum.freeTierCalls, 1)
            XCTAssertEqual(sum.totalCostUSD, 0.0, accuracy: 1e-6)
        }
    }
}
