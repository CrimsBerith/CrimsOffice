import Foundation

struct BlackboardEntry: Identifiable, Hashable, Codable, Sendable {
    var id: String { key }
    let key: String
    var value: String
    var authorAgent: String
    var version: Int
    var updatedAt: Date
}

/// Thread-safe shared key-value blackboard for multi-agent coordination across Swarms, Debates, Sprints, and Delegate waves.
final class OfficeBlackboard: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: BlackboardEntry] = [:]

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.isEmpty
    }

    func write(key: String, value: String, authorAgent: String) {
        let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVal = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(6000))
        guard !cleanKey.isEmpty, !cleanVal.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        let nextVer = (entries[cleanKey]?.version ?? 0) + 1
        entries[cleanKey] = BlackboardEntry(
            key: cleanKey,
            value: cleanVal,
            authorAgent: authorAgent,
            version: nextVer,
            updatedAt: Date()
        )
    }

    func read(key: String) -> BlackboardEntry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func allEntries() -> [BlackboardEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }

    func snapshotSummary(maxChars: Int = 1800) -> String {
        lock.lock()
        let snapshot = entries.values.sorted { $0.updatedAt > $1.updatedAt }
        lock.unlock()
        guard !snapshot.isEmpty else { return "" }

        var lines: [String] = []
        var used = 0
        for item in snapshot {
            let preview = String(item.value.replacingOccurrences(of: "\n", with: " ").prefix(260))
            let row = "- `\(item.key)` (v\(item.version) · \(item.authorAgent)): \(preview)"
            if used + row.count > maxChars { break }
            lines.append(row)
            used += row.count
        }
        return lines.joined(separator: "\n")
    }
}

/// Lock owners held by ancestor delegations; child delegates inherit them so a nested handoff on the same file
/// does not deadlock waiting for its own parent.
enum DelegationLockContext {
    @TaskLocal static var inheritedOwners: Set<UUID> = []
}

/// Canonical path lock registry preventing overlapping concurrent edits across parallel delegate / pipeline workers.
final class FileLockRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var ownersByPath: [String: UUID] = [:]

    static func canonicalKey(for rawPath: String, workspacePath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let url: URL = trimmed.hasPrefix("/")
            ? URL(fileURLWithPath: trimmed)
            : URL(fileURLWithPath: workspacePath).appendingPathComponent(trimmed)
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func extractCandidatePaths(from instruction: String, workspacePath: String) -> [String] {
        let pattern = #"(?:[A-Za-z0-9_.\-]+/)*[A-Za-z0-9_.\-]+\.(?:swift|py|ts|tsx|js|jsx|json|md|sh|yml|yaml|html|css|sql)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = instruction as NSString
        let matches = regex.matches(in: instruction, range: NSRange(location: 0, length: ns.length))
        var seen: Set<String> = []
        var out: [String] = []
        for m in matches {
            let raw = ns.substring(with: m.range)
            let canon = canonicalKey(for: raw, workspacePath: workspacePath)
            if !canon.isEmpty, seen.insert(canon).inserted {
                out.append(canon)
            }
        }
        return out
    }

    func tryAcquire(paths: [String], ownerId: UUID, workspacePath: String, allowingOwners: Set<UUID> = []) -> Bool {
        let normalized = paths.map { Self.canonicalKey(for: $0, workspacePath: workspacePath) }.filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return true }

        lock.lock()
        defer { lock.unlock() }
        for p in normalized {
            if let existingOwner = ownersByPath[p], existingOwner != ownerId, !allowingOwners.contains(existingOwner) {
                return false
            }
        }
        for p in normalized {
            // Paths already held by an ancestor stay owned by it; claiming them would drop the ancestor's lock on release.
            if let existingOwner = ownersByPath[p], allowingOwners.contains(existingOwner) { continue }
            ownersByPath[p] = ownerId
        }
        return true
    }

    func release(ownerId: UUID) {
        lock.lock()
        defer { lock.unlock() }
        ownersByPath = ownersByPath.filter { $0.value != ownerId }
    }

    func activeLockedPaths() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(ownersByPath.keys)
    }
}
