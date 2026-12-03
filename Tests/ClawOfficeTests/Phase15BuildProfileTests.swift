import Foundation
import XCTest
@testable import ClawOffice

@MainActor
final class Phase15BuildProfileTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase15-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot { try? FileManager.default.removeItem(at: tmpRoot) }
        try await super.tearDown()
    }

    func testSimctlJSONParserAndPreferredSimulatorSelection() {
        let json = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
              {"udid": "U-AIR", "name": "iPhone Air", "state": "Shutdown", "isAvailable": true},
              {"udid": "U-PRO", "name": "iPhone 17 Pro", "state": "Shutdown", "isAvailable": true},
              {"udid": "U-UNAVAIL", "name": "iPhone 17", "state": "Shutdown", "isAvailable": false}
            ],
            "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
              {"udid": "U-BOOTED", "name": "iPhone 18 Pro", "state": "Booted", "isAvailable": true}
            ]
          }
        }
        """.data(using: .utf8)!

        let parsed = EnvironmentSDKProbe.parseSimctlJSON(json)
        XCTAssertEqual(parsed.count, 3, "Unavailable devices must be ignored")
        XCTAssertEqual(parsed.first?.udid, "U-BOOTED", "Booted simulator should rank first")
        XCTAssertEqual(EnvironmentSDKProbe.preferredIOSSimulator(from: parsed)?.udid, "U-BOOTED")
    }

    func testSixPlatformBuildProfilesResolveWithSDKGuards() throws {
        let baseSDK = SDKEnvironmentSnapshot(
            hasXcodeGen: true, xcodeGenPath: "/opt/homebrew/bin/xcodegen",
            hasXcodeBuild: true, xcodeBuildPath: "/usr/bin/xcodebuild",
            hasSwift: true, swiftPath: "/usr/bin/swift",
            hasNode: true, nodePath: "/opt/homebrew/bin/node", npxPath: "/opt/homebrew/bin/npx",
            hasFlutter: false, flutterPath: "",
            hasADB: false, adbPath: "",
            availableIOSSimulators: [SimDeviceInfo(udid: "SIM-17-PRO", name: "iPhone 17 Pro", runtime: "iOS 26 5", state: "Shutdown")]
        )

        // 1. iOS SwiftUI (XcodeGen + dynamic UDID)
        let iosDir = tmpRoot.appendingPathComponent("FitPulseIOS", isDirectory: true)
        XCTAssertTrue(AppProjectScaffold.scaffold(appName: "FitPulse", platform: .iosSwiftUI, at: iosDir).succeeded)
        let iosPlan = ProjectBuildProfile.resolvePlan(workspacePath: iosDir.path, sdk: baseSDK)
        XCTAssertEqual(iosPlan.platform, .iosSwiftUI)
        XCTAssertTrue(iosPlan.buildCommand?.contains("xcodegen generate") == true)
        XCTAssertTrue(iosPlan.buildCommand?.contains("id=SIM-17-PRO") == true)
        XCTAssertTrue(iosPlan.buildCommand?.contains("-scheme 'FitPulse'") == true)

        // 2. macOS / Swift Package
        let macDir = tmpRoot.appendingPathComponent("StudioTool", isDirectory: true)
        XCTAssertTrue(AppProjectScaffold.scaffold(appName: "StudioTool", platform: .macosApp, at: macDir).succeeded)
        let macPlan = ProjectBuildProfile.resolvePlan(workspacePath: macDir.path, sdk: baseSDK)
        XCTAssertEqual(macPlan.buildCommand, "swift build")
        XCTAssertEqual(macPlan.testCommand, "swift test")

        // 3. Web Fullstack + tsconfig -> tsc check + dev preview
        let webDir = tmpRoot.appendingPathComponent("DashWeb", isDirectory: true)
        XCTAssertTrue(AppProjectScaffold.scaffold(appName: "DashWeb", platform: .webFullstack, at: webDir).succeeded)
        try "{}".write(to: webDir.appendingPathComponent("tsconfig.json"), atomically: true, encoding: .utf8)
        let webPlan = ProjectBuildProfile.resolvePlan(workspacePath: webDir.path, sdk: baseSDK)
        XCTAssertEqual(webPlan.platform, .webFullstack)
        XCTAssertEqual(webPlan.buildCommand, "npx tsc --noEmit && npm run build")
        XCTAssertNotNil(webPlan.previewCommand)

        // 4. React Native Expo
        let expoDir = tmpRoot.appendingPathComponent("PocketExpo", isDirectory: true)
        XCTAssertTrue(AppProjectScaffold.scaffold(appName: "PocketExpo", platform: .reactNativeExpo, at: expoDir).succeeded)
        let expoPlan = ProjectBuildProfile.resolvePlan(workspacePath: expoDir.path, sdk: baseSDK)
        XCTAssertEqual(expoPlan.platform, .reactNativeExpo)
        XCTAssertTrue(expoPlan.buildCommand?.contains("expo export --platform web") == true)

        // 5. Flutter missing SDK yields clear guidance instead of crashing command
        let fltDir = tmpRoot.appendingPathComponent("FlutterShop", isDirectory: true)
        XCTAssertTrue(AppProjectScaffold.scaffold(appName: "FlutterShop", platform: .flutterMobile, at: fltDir).succeeded)
        let fltMissingPlan = ProjectBuildProfile.resolvePlan(workspacePath: fltDir.path, sdk: baseSDK)
        XCTAssertNil(fltMissingPlan.buildCommand)
        XCTAssertTrue(fltMissingPlan.missingSDKGuidance?.contains("brew install") == true)

        var withFlutter = baseSDK
        withFlutter.hasFlutter = true
        let fltReadyPlan = ProjectBuildProfile.resolvePlan(workspacePath: fltDir.path, sdk: withFlutter)
        XCTAssertEqual(fltReadyPlan.buildCommand, "flutter analyze && flutter test")

        // 6. Android Native guidance when ADB missing
        let andDir = tmpRoot.appendingPathComponent("AndroidApp", isDirectory: true)
        try FileManager.default.createDirectory(at: andDir, withIntermediateDirectories: true)
        try "plugins {}".write(to: andDir.appendingPathComponent("build.gradle.kts"), atomically: true, encoding: .utf8)
        let andPlan = ProjectBuildProfile.resolvePlan(workspacePath: andDir.path, sdk: baseSDK)
        XCTAssertEqual(andPlan.platform, .androidNative)
        XCTAssertTrue(andPlan.missingSDKGuidance?.contains("adb") == true)
    }
}
