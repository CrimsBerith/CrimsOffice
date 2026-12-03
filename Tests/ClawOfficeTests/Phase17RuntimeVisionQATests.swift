import AppKit
import XCTest
@testable import ClawOffice

final class Phase17RuntimeVisionQATests: XCTestCase {

    func testBlankVsRichImageEntropyDetection() throws {
        // Pure solid white PNG via CoreGraphics -> blankScreenDetected = true
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 128 * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        let whiteCG = try XCTUnwrap(ctx.makeImage())
        let blankPNG = try XCTUnwrap(AppIconFactory.resizeOpaquePNG(from: whiteCG, pixels: 128, stripAlpha: true))
        let flatAssessment = RuntimeVisionQAService.assessRenderVisualEntropy(imageData: blankPNG)
        XCTAssertTrue(flatAssessment.isBlankOrFlat, "Solid single-color canvas must be flagged as blank/flat")

        // Brand emblem PNG with gradient + specular glow + monogram -> rich entropy = false
        let richPNG = try XCTUnwrap(AppIconFactory.renderDeterministicBrandPNG(appName: "Crims Pulse", pixels: 256))
        let richAssessment = RuntimeVisionQAService.assessRenderVisualEntropy(imageData: richPNG)
        XCTAssertFalse(richAssessment.isBlankOrFlat, "Rendered UI asset with gradient & text must not flag blank")
        XCTAssertGreaterThan(richAssessment.uniqueColorBuckets, 10)
        XCTAssertGreaterThan(richAssessment.lumaStdDev, 5.0)
    }

    @MainActor
    func testBrowserViewportResizeAndTelemetryErrorDrain() async {
        let browser = BrowserAutomationService(ephemeral: true)
        browser.setViewportSize(width: 390, height: 844)
        XCTAssertEqual(Int(browser.webView.frame.width), 390)
        XCTAssertEqual(Int(browser.webView.frame.height), 844)

        let html = """
        <!doctype html><html><body>
        <h1>Test Studio</h1>
        <script>console.error("synthetic-qa-error-404");</script>
        </body></html>
        """
        await browser.loadHTMLForTesting(html)
        try? await Task.sleep(nanoseconds: 250_000_000)
        let errs = browser.drainTelemetryErrors()
        XCTAssertTrue(errs.contains { $0.contains("synthetic-qa-error-404") })
        XCTAssertTrue(browser.drainTelemetryErrors().isEmpty)
    }

    func testVisionScoreParserAndPolishGateThreshold() {
        XCTAssertEqual(RuntimeVisionQAService.parseVisionScore("Düzen iyi, kontrast güçlü.\nSCORE: 8.7/10"), 8.7, accuracy: 0.001)
        XCTAssertEqual(RuntimeVisionQAService.parseVisionScore("PUAN: 6,4 / 10"), 6.4, accuracy: 0.001)

        XCTAssertFalse(RuntimeVisionQAService.needsVisualPolish(
            score: 8.5, telemetryErrors: [], blankScreenDetected: false, layoutOverflowDetected: false
        ))
        XCTAssertTrue(RuntimeVisionQAService.needsVisualPolish(
            score: 7.9, telemetryErrors: [], blankScreenDetected: false, layoutOverflowDetected: false
        ))
        XCTAssertTrue(RuntimeVisionQAService.needsVisualPolish(
            score: 9.2, telemetryErrors: ["[console.error] TypeError"], blankScreenDetected: false, layoutOverflowDetected: false
        ))
        XCTAssertTrue(RuntimeVisionQAService.needsVisualPolish(
            score: 9.0, telemetryErrors: [], blankScreenDetected: false, layoutOverflowDetected: true
        ))
    }

    func testEphemeralPortAllocationReturnsValidLocalPort() {
        let port = RuntimeVisionQAService.allocateEphemeralLocalPort()
        XCTAssertNotNil(port)
        XCTAssertGreaterThan(port ?? 0, 1024)
    }
}
