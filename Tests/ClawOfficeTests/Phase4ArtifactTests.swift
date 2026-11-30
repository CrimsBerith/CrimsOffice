import AppKit
import Foundation
import XCTest
@testable import ClawOffice

@MainActor
final class Phase4ArtifactTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase4Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        try await super.tearDown()
    }

    func testOfflineMermaidBundleCSPSanitizationAndExtraction() throws {
        // 1. Offline bundled mermaid.min.js exists without network CDN
        let bundleURL = ArtifactStudioService.mermaidBundleURL()
        XCTAssertNotNil(bundleURL, "Offline Resources/artifacts/mermaid.min.js must be bundled")
        if let bundleURL {
            let size = try Data(contentsOf: bundleURL).count
            XCTAssertGreaterThan(size, 500_000)
        }

        // 2. Artifact extraction + A2UI form extraction
        let markdown = """
        İşte mimari diyagram ve onay formu:

        ```mermaid
        flowchart LR
            A[Kullanıcı] --> B[OfficeEngine]
            B --> C[MemoryIndex]
        ```

        ```html
        <title>Test Widget</title>
        <script src="https://evil.invalid/cdn.js"></script>
        <iframe src="https://evil.invalid/frame"></iframe>
        <div id="ok">Merhaba Artifact</div>
        ```

        ```a2ui
        {
          "formId": "deploy-confirm",
          "title": "Yayın Onayı",
          "submitLabel": "Onayla",
          "fields": [
            { "id": "env", "label": "Ortam", "type": "select", "options": ["staging", "prod"], "defaultValue": "staging" },
            { "id": "notes", "label": "Not", "type": "text", "defaultValue": "hazır" }
          ]
        }
        ```
        """

        let artifacts = ArtifactStudioService.extractArtifacts(from: markdown, agentName: "Atlas")
        XCTAssertEqual(artifacts.count, 2)
        XCTAssertEqual(artifacts.map(\.kind), [.mermaid, .html])

        let mmdHTML = ArtifactStudioService.buildSandboxedHTML(for: artifacts[0], isDarkMode: true, inlineMermaidForExport: false)
        XCTAssertTrue(mmdHTML.contains("claw-asset://artifacts/mermaid.min.js"))
        XCTAssertTrue(mmdHTML.contains("Content-Security-Policy"))
        XCTAssertTrue(mmdHTML.contains("connect-src 'none'"))
        XCTAssertFalse(mmdHTML.contains("cdn.jsdelivr"))

        let sanitizedHTML = ArtifactStudioService.buildSandboxedHTML(for: artifacts[1], isDarkMode: true, inlineMermaidForExport: false)
        XCTAssertFalse(sanitizedHTML.contains("evil.invalid"))
        XCTAssertTrue(sanitizedHTML.contains("Merhaba Artifact"))

        // Export standalone offline HTML embeds mermaid.min.js inline
        let exportedURL = tmpRoot.appendingPathComponent("diagram.html")
        try ArtifactStudioService.exportArtifact(artifacts[0], to: exportedURL)
        let exportedContent = try String(contentsOf: exportedURL, encoding: .utf8)
        XCTAssertGreaterThan(exportedContent.count, 500_000)
        XCTAssertFalse(exportedContent.contains("claw-asset://artifacts/mermaid.min.js"))

        // A2UI extraction
        let forms = ArtifactStudioService.extractA2UIForms(from: markdown)
        XCTAssertEqual(forms.count, 1)
        XCTAssertEqual(forms[0].formId, "deploy-confirm")
        XCTAssertEqual(forms[0].fields.count, 2)
        XCTAssertEqual(forms[0].fields[0].options, ["staging", "prod"])
    }

    func testMultimodalAttachmentsAndEngineArtifactRegistration() throws {
        let ws = tmpRoot.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)

        // Create a valid 16x16 PNG image attachment
        let img = NSImage(size: NSSize(width: 16, height: 16))
        img.lockFocus()
        NSColor.systemCyan.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        img.unlockFocus()

        let imgAtt = ArtifactStudioService.prepareImageAttachment(from: img, fileName: "screen.png", workspacePath: ws.path)
        XCTAssertNotNil(imgAtt)
        XCTAssertEqual(imgAtt?.mimeType, "image/png")
        XCTAssertFalse(imgAtt?.base64Preview?.isEmpty ?? true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imgAtt?.localPath ?? ""))

        // Create a Swift source attachment and verify bounded prompt formatting
        let srcURL = tmpRoot.appendingPathComponent("Sample.swift")
        try "let answer = 42\nprint(answer)".write(to: srcURL, atomically: true, encoding: .utf8)
        let preparedFiles = ArtifactStudioService.prepareAttachments(from: [srcURL], workspacePath: ws.path)
        XCTAssertEqual(preparedFiles.count, 1)

        let ctx = ArtifactStudioService.formatAttachmentPromptContext([imgAtt, preparedFiles.first].compactMap { $0 })
        XCTAssertTrue(ctx.contains("screen.png"))
        XCTAssertTrue(ctx.contains("Sample.swift"))
        XCTAssertTrue(ctx.contains("let answer = 42"))

        // Engine artifact deduplication
        let prov = APIProviderConfig(name: "MockProv", kind: .custom, baseURL: "https://example.invalid/v1", apiKey: "", models: ["gpt-mock"], defaultModel: "gpt-mock")
        let engine = OfficeEngine(
            persistConfig: false,
            customWorkspacePath: ws.path,
            customOpenClawHome: ws.path,
            customProviders: [prov],
            customAgents: []
        )
        let svgBlock = """
        ```svg
        <svg viewBox="0 0 100 100" xmlns="http://www.w3.org/2000/svg"><circle cx="50" cy="50" r="40" fill="cyan"/></svg>
        ```
        """
        let first = engine.registerArtifacts(from: svgBlock, agentName: "Atlas")
        let second = engine.registerArtifacts(from: svgBlock, agentName: "Atlas")
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(engine.artifacts.count, 1, "Identical artifact should deduplicate")
        XCTAssertEqual(engine.selectedArtifactId, engine.artifacts.first?.id)

        // XML <artifact> tag + A2UI radio/checkbox/multiselect parsing
        let xmlAndA2UI = """
        <artifact title="Vektör Rozet" kind="svg">
        <svg viewBox="0 0 64 64" xmlns="http://www.w3.org/2000/svg"><rect width="64" height="64" rx="12" fill="#0ea5e9"/></svg>
        </artifact>

        ```a2ui
        {
          "formId": "mode-select",
          "title": "Seçenekler",
          "submitLabel": "Uygula",
          "fields": [
            { "id": "mode", "label": "Mod", "type": "radio", "options": ["fast", "deep"], "defaultValue": "deep" },
            { "id": "tags", "label": "Etiketler", "type": "multiselect", "options": ["ui", "db", "test"], "defaultValue": "ui,test" },
            { "id": "agree", "label": "Onay", "type": "checkbox", "defaultValue": "true" }
          ]
        }
        ```
        """
        let xmlArtifacts = engine.registerArtifacts(from: xmlAndA2UI, agentName: "Atlas")
        XCTAssertEqual(xmlArtifacts.count, 1)
        XCTAssertEqual(xmlArtifacts.first?.title, "Vektör Rozet")
        XCTAssertEqual(xmlArtifacts.first?.kind, .svg)

        let multiForms = ArtifactStudioService.extractA2UIForms(from: xmlAndA2UI)
        XCTAssertEqual(multiForms.count, 1)
        XCTAssertEqual(multiForms[0].fields.map(\.type), ["radio", "multiselect", "toggle"])

        let toolRes = engine.applyArtifactTool(
            name: "create_artifact",
            argument: "Mimari Akış|||mermaid|||flowchart LR\nA-->B",
            agentName: "Atlas",
            replyId: nil
        )
        XCTAssertTrue(toolRes.succeeded)
        XCTAssertTrue(engine.artifacts.contains { $0.title == "Mimari Akış" && $0.kind == .mermaid })

        let updRes = engine.applyArtifactTool(
            name: "update_artifact",
            argument: "Mimari Akış|||mermaid|||flowchart TD\nA-->C",
            agentName: "Atlas",
            replyId: nil
        )
        XCTAssertTrue(updRes.succeeded)
        XCTAssertTrue(engine.artifacts.first { $0.title == "Mimari Akış" }?.sourceCode.contains("A-->C") ?? false)
    }
}
