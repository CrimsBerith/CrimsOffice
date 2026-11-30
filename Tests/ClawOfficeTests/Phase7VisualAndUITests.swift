import SwiftUI
import XCTest
@testable import ClawOffice

@MainActor
final class Phase7VisualAndUITests: XCTestCase {
    func testLiquidGlassAndCommandPaletteSmokeConstruction() throws {
        // Verify all AppSection tabs including Artifact Studio enumerate cleanly
        XCTAssertTrue(AppSection.allCases.contains(.artifacts))
        XCTAssertFalse(AppSection.artifacts.icon.isEmpty)

        // Verify LiquidGlassStyles + AmbientGlassBackdrop + CommandPaletteView instantiate cleanly on SwiftUI side
        let prov = APIProviderConfig(name: "Mock", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "", models: ["m"], defaultModel: "m")
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: NSTemporaryDirectory(),
            customOpenClawHome: NSTemporaryDirectory(),
            customProviders: [prov],
            customAgents: []
        )
        var section: AppSection = .office
        let binding = Binding(get: { section }, set: { section = $0 })
        _ = CommandPaletteView(selectedSection: binding).environmentObject(engine)
        _ = AmbientGlassBackdrop(accent: .cyan)
        _ = Text("Test").liquidGlassCard(cornerRadius: 12, tint: .blue, interactive: true).softScrollEdgeEffect()

        // Verify MarkdownMessageView parses complex code + table blocks safely without crashing on Turkish UTF-8
        _ = MarkdownMessageView(
            text: """
            ### Türkçe Başlık — ŞĞÜİÇÖ
            | Sütun A | Sütun B |
            | --- | --- |
            | `swift` | `if let x = foo() { return x }` |

            ```swift
            struct TestSample {
                let message = "Merhaba 👋"
                func run() -> Int { 42 }
            }
            ```
            """,
            compact: true
        )
    }
}
