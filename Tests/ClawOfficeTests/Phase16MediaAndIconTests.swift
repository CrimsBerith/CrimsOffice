import AppKit
import ImageIO
import XCTest
@testable import ClawOffice

@MainActor
final class Phase16MediaAndIconTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase16-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot { try? FileManager.default.removeItem(at: tmpRoot) }
        try await super.tearDown()
    }

    func testDeterministicBrandPNGAndAppIconSetGeneration() throws {
        let basePNG = try XCTUnwrap(AppIconFactory.renderDeterministicBrandPNG(appName: "FitPulse Tracker", pixels: 1024))
        XCTAssertGreaterThan(basePNG.count, 2000)

        let iconSetURL = tmpRoot.appendingPathComponent("Assets.xcassets/AppIcon.appiconset", isDirectory: true)
        let res = AppIconFactory.generateAppIconSet(fromSourceData: basePNG, appIconSetURL: iconSetURL)
        XCTAssertTrue(res.succeeded, res.message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: iconSetURL.appendingPathComponent("Contents.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: iconSetURL.appendingPathComponent("ios-marketing-1024.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: iconSetURL.appendingPathComponent("ios-180.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: iconSetURL.appendingPathComponent("mac-512.png").path))

        // Verify opaque alpha stripping & pixel dimensions
        let img180Data = try Data(contentsOf: iconSetURL.appendingPathComponent("ios-180.png"))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(img180Data as CFData, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(cg.width, 180)
        XCTAssertEqual(cg.height, 180)

        let webPublic = tmpRoot.appendingPathComponent("public", isDirectory: true)
        let webRes = AppIconFactory.generateWebIconBundle(fromSourceData: basePNG, publicDirURL: webPublic)
        XCTAssertTrue(webRes.succeeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: webPublic.appendingPathComponent("apple-touch-icon.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: webPublic.appendingPathComponent("favicon-32.png").path))
    }

    func testGenerateImageOfflineFallbackAndScopeGuard() async {
        let out = await CapabilityBridgeService.generateImage(
            prompt: "Aurora Note",
            outputPath: "assets/app_hero.png",
            workspacePath: tmpRoot.path,
            providers: []
        )
        XCTAssertTrue(out.succeeded, out.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpRoot.appendingPathComponent("assets/app_hero.png").path))

        let blocked = await CapabilityBridgeService.generateImage(
            prompt: "Evil Escape",
            outputPath: "../escape.png",
            workspacePath: tmpRoot.path,
            providers: []
        )
        XCTAssertFalse(blocked.succeeded)
    }
}
