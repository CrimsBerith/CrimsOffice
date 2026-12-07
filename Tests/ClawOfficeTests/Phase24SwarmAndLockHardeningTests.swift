import XCTest
@testable import ClawOffice

final class Phase24SwarmAndLockHardeningTests: XCTestCase {
    func testNestedDelegationInheritsAncestorFileLocksWithoutStealingThem() throws {
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }
        let registry = FileLockRegistry()
        let parent = UUID(), child = UUID(), stranger = UUID()

        XCTAssertTrue(registry.tryAcquire(paths: ["Sources/A.swift"], ownerId: parent, workspacePath: ws.path))
        XCTAssertFalse(registry.tryAcquire(paths: ["Sources/A.swift"], ownerId: stranger, workspacePath: ws.path))
        XCTAssertTrue(registry.tryAcquire(paths: ["Sources/A.swift", "Sources/B.swift"], ownerId: child, workspacePath: ws.path, allowingOwners: [parent]))
        registry.release(ownerId: child)
        XCTAssertEqual(registry.activeLockedPaths().count, 1, "Child release must keep the ancestor's lock")
        XCTAssertFalse(registry.tryAcquire(paths: ["Sources/A.swift"], ownerId: stranger, workspacePath: ws.path))
    }

    @MainActor
    func testDelegationLockContextPropagatesIntoChildTasks() async {
        let owner = UUID()
        let task = DelegationLockContext.$inheritedOwners.withValue([owner]) {
            Task { @MainActor () -> Set<UUID> in DelegationLockContext.inheritedOwners }
        }
        let inherited = await task.value
        XCTAssertEqual(inherited, [owner])
        XCTAssertTrue(DelegationLockContext.inheritedOwners.isEmpty)
    }

    func testSwarmsPayloadCarriesClientRunIdAndBridgeVersionMatchesDaemon() throws {
        var payload = SwarmsRunRequestPayload(task: "t", swarmType: "Auto", maxLoops: 1, rearrangeFlow: nil, workspacePath: nil, allowLocalEdits: false, agents: [], director: nil, retryPolicy: nil)
        payload.runId = "co-test-run-1"
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        XCTAssertEqual(obj?["run_id"] as? String, "co-test-run-1")
        XCTAssertEqual(SwarmsRuntimeService.expectedBridgeVersion, "2026.12.07.1")
        XCTAssertNil(SwarmsRuntimeService.preferredDirector(from: []))
    }

    @MainActor
    func testOnlyMissingCLIBinaryIsProviderFatalNotGenericNotFound() {
        XCTAssertFalse(OfficeEngine.isFatalAuthOrNetworkMessage("JSON choices alanı bulunamadı."))
        XCTAssertTrue(OfficeEngine.isFatalAuthOrNetworkMessage("Antigravity CLI (agy) bulunamadı."))
        XCTAssertTrue(OfficeEngine.isFatalAuthOrNetworkMessage("HTTP 401 Unauthorized"))
    }
}
