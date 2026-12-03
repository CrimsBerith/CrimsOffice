import Darwin
import Foundation

/// Tracks spawned helper processes/subgroups in `pids.json` (0600) and cleanly reaps orphans.
final class ProcessSupervisor: @unchecked Sendable {
    static let shared = ProcessSupervisor()

    struct TrackedProcessRecord: Codable, Hashable, Sendable {
        var pid: Int32
        var pgid: Int32
        var label: String
        var expectedExecutableSubstring: String
        var startedAt: Date
    }

    private let lock = NSLock()
    private let registryURL: URL
    private let usesCustomRegistryURL: Bool

    init(registryURL: URL? = nil) {
        self.usesCustomRegistryURL = registryURL != nil
        if let registryURL {
            self.registryURL = registryURL
        } else if let dataRuntime = MemoryIndexService.resolveDataRuntimeDirectory() {
            self.registryURL = dataRuntime.appendingPathComponent("pids.json")
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
            let dir = base.appendingPathComponent("CrimsOffice", isDirectory: true)
            self.registryURL = dir.appendingPathComponent("pids.json")
        }
    }

    private var shouldSkipSharedMutationInTests: Bool {
        !usesCustomRegistryURL && NSClassFromString("XCTestCase") != nil
    }

    func register(pid: Int32, pgid: Int32? = nil, label: String, expectedExecutableSubstring: String) {
        guard pid > 1, !shouldSkipSharedMutationInTests else { return }
        let resolvedPGID = pgid ?? getpgid(pid)
        lock.lock()
        var list = loadUnlocked()
        list.removeAll { $0.pid == pid || kill($0.pid, 0) != 0 }
        list.append(TrackedProcessRecord(
            pid: pid,
            pgid: resolvedPGID > 0 ? resolvedPGID : pid,
            label: label,
            expectedExecutableSubstring: expectedExecutableSubstring,
            startedAt: Date()
        ))
        saveUnlocked(list)
        lock.unlock()
    }

    func unregister(pid: Int32) {
        guard !shouldSkipSharedMutationInTests else { return }
        lock.lock()
        var list = loadUnlocked()
        list.removeAll { $0.pid == pid }
        saveUnlocked(list)
        lock.unlock()
    }

    func trackedRecords() -> [TrackedProcessRecord] {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()
    }

    /// Terminates a child process group cleanly (SIGTERM -> brief grace -> SIGKILL).
    func terminateProcessGroup(pid: Int32, pgid: Int32? = nil) {
        guard pid > 1 else { return }
        let targetPGID = pgid ?? getpgid(pid)
        if targetPGID > 1 && targetPGID != getpgrp() {
            kill(-targetPGID, SIGTERM)
        } else {
            kill(pid, SIGTERM)
        }
        usleep(120_000)
        if kill(pid, 0) == 0 {
            if targetPGID > 1 && targetPGID != getpgrp() {
                kill(-targetPGID, SIGKILL)
            } else {
                kill(pid, SIGKILL)
            }
        }
        unregister(pid: pid)
    }

    /// Reaps any surviving subprocesses from a previous crash whose command matches its recorded label.
    @discardableResult
    func reapStaleProcessesOnStartup() -> Int {
        guard !shouldSkipSharedMutationInTests else { return 0 }
        lock.lock()
        let current = loadUnlocked()
        lock.unlock()
        guard !current.isEmpty else { return 0 }

        var reaped = 0
        for rec in current {
            guard rec.pid > 1 else { continue }
            guard kill(rec.pid, 0) == 0 else {
                unregister(pid: rec.pid)
                continue
            }
            if let procPath = executablePath(for: rec.pid),
               !rec.expectedExecutableSubstring.isEmpty,
               procPath.lowercased().contains(rec.expectedExecutableSubstring.lowercased()) {
                terminateProcessGroup(pid: rec.pid, pgid: rec.pgid)
                reaped += 1
            } else {
                unregister(pid: rec.pid)
            }
        }
        return reaped
    }

    private func executablePath(for pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let rc = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard rc > 0 else { return nil }
        return String(cString: buf)
    }

    private func loadUnlocked() -> [TrackedProcessRecord] {
        guard let data = try? Data(contentsOf: registryURL),
              let decoded = try? JSONDecoder().decode([TrackedProcessRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private func saveUnlocked(_ list: [TrackedProcessRecord]) {
        let fm = FileManager.default
        let dir = registryURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: registryURL, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: registryURL.path)
        }
    }
}
