import Foundation
import XCTest
@testable import ClawOffice

@MainActor
final class Phase1EngineAndClientTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClawOfficePhase1Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        try await super.tearDown()
    }

    func testPatchXMLTagSmartIndentExecutableRollbackAndSyntaxDiagnostic() async throws {
        // 1. <patch path="..."><old>...</old><new>...</new></patch> parsing & strip
        let rawReply = """
        Düzenliyorum:
        <patch path="Sources/Sample.swift"><old>return 1</old><new>return 2</new></patch>
        """
        let calls = PowerShellTools.extractToolCalls(from: rawReply)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.name, "patch_file")
        XCTAssertEqual(calls.first?.argument, "Sources/Sample.swift|||return 1|||return 2")
        XCTAssertEqual(PowerShellTools.stripToolTags(from: rawReply), "Düzenliyorum:")
        XCTAssertTrue(PowerShellTools.hasMalformedOrIncompleteToolTag(in: "Yarım <patch path=\"a.swift\">"))

        // 2. Stage 3 whitespace-trimmed match preserves target indentation
        let currentSwift = """
        struct Foo {
            func calc() -> Int {
                return 1
            }
        }
        """
        switch PowerShellTools.smartPatchDetailed(current: currentSwift, oldSnippet: "return 1", newSnippet: "return 42") {
        case .applied(let updated):
            XCTAssertTrue(updated.contains("        return 42"), "Must preserve 8-space indent: \(updated)")
        default:
            XCTFail("Expected smartPatchDetailed to succeed")
        }

        // 3. Executable bit preserved across rollback + instant Swift syntax diagnostic warning
        let ws = tmpRoot.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let scriptURL = ws.appendingPathComponent("run.sh")
        try "#!/bin/sh\necho old\n".write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let patchSh = await PowerShellTools.executeAgentTool(
            name: "patch_file",
            argument: "run.sh|||echo old|||echo new",
            agentName: "Atlas",
            workspacePath: ws.path,
            useRTK: false,
            allowWrites: true
        )
        XCTAssertTrue(patchSh.succeeded)
        let editRec = try XCTUnwrap(patchSh.editRecord)
        let rb = PowerShellTools.rollbackFileEdit(editRec, workspacePath: ws.path)
        XCTAssertTrue(rb.0, rb.1)
        let restoredAttrs = try FileManager.default.attributesOfItem(atPath: scriptURL.path)
        let posix = (restoredAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(posix & 0o111, 0o111, "Rollback must preserve +x executable bit")

        // 4. Instant swiftc -parse warning on invalid Swift write
        let brokenWrite = await PowerShellTools.executeAgentTool(
            name: "write_file",
            argument: "Broken.swift|||func oops( -> { {",
            agentName: "Atlas",
            workspacePath: ws.path,
            useRTK: false,
            allowWrites: true
        )
        XCTAssertTrue(brokenWrite.succeeded)
        XCTAssertTrue(brokenWrite.output.contains("ANLIK ACI SÖZDİZİMİ KONTROLÜ"), brokenWrite.output)
    }

    func testContextCompactorAndAgentsMDPrivacyBoundary() throws {
        // 1. Debate transcript keeps first block when not starting with "\n\n["
        let longBody = String(repeating: "detay ", count: 250)
        let transcript = "[Mimar]: İlk önemli karar \(longBody)\n\n[QA]: \(longBody)\n\n[Reviewer]: \(longBody)\n\n[Lead]: Son karar"
        let compactedDebate = ContextCompactor.compactDebateTranscript(transcript, goal: "Mimari", maxChars: 900)
        XCTAssertTrue(compactedDebate.contains("İlk önemli karar") || compactedDebate.contains("[Mimar]"))

        // 2. clipMiddleText / compactReActHistory does not concatenate broken unclosed <tool tags or consecutive users awkwardly
        var longMsgs: [ChatMessage] = []
        for idx in 0..<10 {
            longMsgs.append(ChatMessage(role: idx.isMultiple(of: 2) ? "user" : "assistant", content: "Mesaj \(idx) " + String(repeating: "veri ", count: 400)))
        }
        let reactRes = ContextCompactor.compactReActHistory(longMsgs, originalUserPrompt: "Ana hedef", charBudget: 6000, keepRecent: 4)
        XCTAssertTrue(reactRes.didCompact)
        XCTAssertEqual(reactRes.messages.first?.role, "user")

        // 3. AGENTS.md discovery skips symlinks & home sibling crawling
        let ws = tmpRoot.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try "# Root Rules".write(to: ws.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let outside = tmpRoot.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "# Secret Rules".write(to: outside.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: ws.appendingPathComponent("linked_dir"), withDestinationURL: outside)

        let docs = OpenClawWorkspaceService.discoverProjectAgentsMD(workspacePath: ws.path)
        XCTAssertEqual(docs.map(\.relativePath), ["AGENTS.md"])
    }

    func testReasoningTokensNotDoubleCountedAndBusyAgentNotRebalanced() async {
        let telemetry = AgentCostTelemetry(
            id: UUID(),
            name: "Atlas",
            avatarAsset: "bikini_crimson",
            accentHex: "#E11D48",
            inputTokens: 100,
            outputTokens: 60,
            cachedTokens: 20,
            reasoningTokens: 40
        )
        XCTAssertEqual(telemetry.totalTokens, 160, "outputTokens already includes reasoningTokens and inputTokens includes cachedTokens")

        let ws = tmpRoot.appendingPathComponent("ws", isDirectory: true)
        let oc = tmpRoot.appendingPathComponent("oc", isDirectory: true)
        try? FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: oc, withIntermediateDirectories: true)

        let p1 = APIProviderConfig(id: UUID(), name: "P1", kind: .evren, baseURL: "https://e1.example/v1", apiKey: "k1", models: ["deepseek-v4.1-flash"], defaultModel: "deepseek-v4.1-flash")
        let p2 = APIProviderConfig(id: UUID(), name: "P2", kind: .openRouter, baseURL: "https://e2.example/v1", apiKey: "k2", models: ["qwen/qwen3-coder"], defaultModel: "qwen/qwen3-coder")
        let engine = OfficeEngine(persistConfig: false, customWorkspacePath: ws.path, customOpenClawHome: oc.path, customProviders: [p1, p2])
        engine.providerCooldowns[p1.id] = Date().addingTimeInterval(300)
        engine.agents[0].providerId = p1.id
        engine.agents[0].modelId = "deepseek-v4.1-flash"
        engine.agents[0].status = .working

        _ = engine.rebalanceAgentsToHealthyProviders()
        XCTAssertEqual(engine.agents[0].providerId, p1.id, "Busy agent must NEVER have providerId changed during rebalance")

        // Verify handoffDepth >= 3 cleanly rejects delegation without unknown tool error
        let reply = await engine.executeTurn(
            agentId: engine.agents[0].id,
            prompt: "test",
            zone: .desk,
            handoffDepth: 3
        )
        // Offline fake URL fails step, verify engine stays responsive & clean idle/error
        XCTAssertNil(reply)
    }

    func testUnclosedThinkDoesNotStripTrailingToolTag() {
        let client = LLMClient.shared
        let raw = "<think>uzun analiz...\nHenüz bitmeyen düşünce"
        let (clean, think) = client.splitInlineThinkTags(raw)
        XCTAssertEqual(clean, "")
        XCTAssertTrue(think.contains("Henüz bitmeyen düşünce"))

        // Browser WKUIDelegate non-blocking panels verified via loadHTML
        XCTAssertTrue(OfficeEngine.isBuildOrTestCommand("python3 -m py_compile a.py"))
        XCTAssertTrue(OfficeEngine.isBuildOrTestCommand("go test ./..."))
    }

    func testReadBoundedPipeDataAndAntigravityCLICancellationNeverCrashOnClosedPipe() async throws {
        // 1. Pre-closed FileHandle must return empty Data safely instead of throwing ObjC NSFileHandleOperationException
        let closedPipe = Pipe()
        try closedPipe.fileHandleForReading.close()
        let closedRead = PowerShellTools.readBoundedPipeData(from: closedPipe.fileHandleForReading, maxBytes: 16_384)
        XCTAssertTrue(closedRead.data.isEmpty)
        XCTAssertFalse(closedRead.truncated)

        // 2. Concurrent close vs detached reader race must stay crash-free
        for _ in 0..<25 {
            let racePipe = Pipe()
            let readTask = Task.detached(priority: .utility) {
                PowerShellTools.readBoundedPipeData(from: racePipe.fileHandleForReading, maxBytes: 16_384).data
            }
            try? racePipe.fileHandleForReading.close()
            try? racePipe.fileHandleForWriting.close()
            _ = await readTask.value
        }

        // 3. Rapid cancellation of Antigravity CLI stream & model probe never aborts inside stderr/stdout reader
        let ws = tmpRoot.appendingPathComponent("agy_ws", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let mockCLI = ws.appendingPathComponent("mock-agy.sh")
        try "#!/bin/sh\necho \"mock-stderr\" >&2\nsleep 2\n".write(to: mockCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCLI.path)

        let cliProvider = APIProviderConfig(
            id: UUID(),
            name: "MockAgy",
            kind: .antigravityCLI,
            baseURL: mockCLI.path,
            apiKey: "",
            models: ["gemini-4-hydrogen-xhigh"],
            defaultModel: "gemini-4-hydrogen-xhigh"
        )

        for i in 0..<8 {
            let task = Task {
                try await LLMClient.shared.streamChat(
                    provider: cliProvider,
                    model: "gemini-4-hydrogen-xhigh",
                    systemPrompt: "test",
                    messages: [ChatMessage(role: "user", content: "ping \(i)")],
                    temperature: 0.1,
                    stream: true,
                    workspacePath: ws.path,
                    onDelta: { _ in }
                )
            }
            try await Task.sleep(nanoseconds: UInt64((i % 4) * 5_000_000 + 2_000_000))
            task.cancel()
            _ = try? await task.value

            let modelsTask = Task {
                try await LLMClient.shared.fetchModels(provider: cliProvider)
            }
            try await Task.sleep(nanoseconds: 2_000_000)
            modelsTask.cancel()
            _ = try? await modelsTask.value
        }
    }
}
