import Foundation
import XCTest
@testable import ClawOffice

/// Paths that tests derive from the checkout instead of a fixed machine path,
/// so the suite runs the same on any Mac and in CI.
enum TestWorkspace {
    /// Repository root, derived from this file's location.
    static var root: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
    }

    /// The Data folder the app resolves at runtime: CORPUS_DATA_DIR when set,
    /// otherwise `<repo>/Data`.
    static var dataDirectory: String {
        if let env = ProcessInfo.processInfo.environment["CORPUS_DATA_DIR"], !env.isEmpty {
            return normalized(env)
        }
        return normalized(URL(fileURLWithPath: root).appendingPathComponent("Data").path)
    }

    static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// The local corpus database is built from downloaded datasets and is not
    /// committed (`Data/*.sqlite*` is gitignored). Tests that read it skip when
    /// it is absent instead of failing on a fresh checkout.
    static func requireCorpus(
        workspacePath: String = root,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        guard let path = MemoryIndexService.resolveCorpusDatabasePath(workspacePath: workspacePath) else {
            throw XCTSkip("corpus_knowledge.sqlite missing; build it with the Data/ scripts to run this test", file: file, line: line)
        }
        return path
    }
}
