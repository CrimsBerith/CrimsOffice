import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Thread-safe secret store using an owner-only AES-256-GCM vault (zero macOS Keychain password prompts)
/// with silent non-interactive legacy macOS Keychain migration.
final class KeychainStore: @unchecked Sendable {
    static let defaultVaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("CrimsOffice", isDirectory: true)
    }()

    static let shared = KeychainStore(
        service: "com.crimsoffice.apikeys",
        fallbackServices: ["com.clawoffice.apikeys"],
        disableInteraction: true,
        vaultDirectory: KeychainStore.defaultVaultDirectory
    )

    private let service: String
    private let fallbackServices: [String]
    private let lock = NSLock()
    private let disableInteraction: Bool
    private let vaultDirectory: URL?
    private var vaultCache: [String: String]? = nil
    private var legacyMissAccounts: Set<String> = []

    init(
        service: String,
        fallbackServices: [String] = [],
        disableInteraction: Bool = true,
        vaultDirectory: URL? = nil
    ) {
        self.service = service
        self.fallbackServices = fallbackServices
        self.disableInteraction = disableInteraction
        self.vaultDirectory = vaultDirectory
    }

    static var isNonInteractiveProcess: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
    }

    private func baseQuery(account: String, serviceName: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName ?? service,
            kSecAttrAccount as String: account
        ]
        if disableInteraction {
            let ctx = LAContext()
            ctx.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = ctx
        }
        return query
    }

    // MARK: - Prompt-Free AES-GCM Local Vault

    private func ensureVaultKeyUnlocked(in dir: URL) -> SymmetricKey? {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let keyURL = dir.appendingPathComponent(".secrets.key")
        if let existing = try? Data(contentsOf: keyURL), existing.count == 32 {
            return SymmetricKey(data: existing)
        }
        var raw = Data(count: 32)
        let rc = raw.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, 32, buf.baseAddress!)
        }
        let keyData: Data
        if rc == errSecSuccess {
            keyData = raw
        } else {
            keyData = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
        }
        guard (try? keyData.write(to: keyURL, options: [.atomic])) != nil else { return nil }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        return SymmetricKey(data: keyData)
    }

    private func loadVaultUnlocked() -> [String: String] {
        if let cached = vaultCache { return cached }
        guard let dir = vaultDirectory else { return [:] }
        let vaultURL = dir.appendingPathComponent(".secrets.vault")
        guard let sealedData = try? Data(contentsOf: vaultURL),
              let key = ensureVaultKeyUnlocked(in: dir),
              let box = try? AES.GCM.SealedBox(combined: sealedData),
              let plain = try? AES.GCM.open(box, using: key),
              let dict = try? JSONDecoder().decode([String: String].self, from: plain) else {
            vaultCache = [:]
            return [:]
        }
        vaultCache = dict
        return dict
    }

    @discardableResult
    private func saveVaultUnlocked(_ dict: [String: String]) -> Bool {
        vaultCache = dict
        guard let dir = vaultDirectory,
              let key = ensureVaultKeyUnlocked(in: dir),
              let jsonData = try? JSONEncoder().encode(dict),
              let box = try? AES.GCM.seal(jsonData, using: key),
              let combined = box.combined else {
            return false
        }
        let vaultURL = dir.appendingPathComponent(".secrets.vault")
        do {
            try combined.write(to: vaultURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultURL.path)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func setSecret(_ secret: String, forAccount account: String) -> Bool {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else { return false }
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSecret.isEmpty {
            deleteSecret(forAccount: trimmedAccount)
            return true
        }

        lock.lock()
        defer { lock.unlock() }

        if vaultDirectory != nil {
            var vault = loadVaultUnlocked()
            vault[trimmedAccount] = trimmedSecret
            legacyMissAccounts.remove(trimmedAccount)
            return saveVaultUnlocked(vault)
        }

        let data = Data(trimmedSecret.utf8)
        let matchQuery = baseQuery(account: trimmedAccount)
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(matchQuery as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecSuccess {
            return true
        }
        if status == errSecItemNotFound {
            var addQuery = baseQuery(account: trimmedAccount)
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    func secret(forAccount account: String) -> String? {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else { return nil }

        lock.lock()
        defer { lock.unlock() }

        if vaultDirectory != nil {
            var vault = loadVaultUnlocked()
            if let cachedSecret = vault[trimmedAccount], !cachedSecret.isEmpty {
                return cachedSecret
            }
            if legacyMissAccounts.contains(trimmedAccount) {
                return nil
            }
            for svc in [service] + fallbackServices {
                var query = baseQuery(account: trimmedAccount, serviceName: svc)
                query[kSecReturnData as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                if status == errSecSuccess,
                   let data = result as? Data,
                   let val = String(data: data, encoding: .utf8),
                   !val.isEmpty {
                    vault[trimmedAccount] = val
                    _ = saveVaultUnlocked(vault)
                    return val
                }
            }
            legacyMissAccounts.insert(trimmedAccount)
            return nil
        }

        for svc in [service] + fallbackServices {
            var query = baseQuery(account: trimmedAccount, serviceName: svc)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data, let val = String(data: data, encoding: .utf8), !val.isEmpty {
                if svc != service {
                    var addQuery = baseQuery(account: trimmedAccount, serviceName: service)
                    addQuery[kSecValueData as String] = data
                    addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                    _ = SecItemAdd(addQuery as CFDictionary, nil)
                }
                return val
            }
        }
        return nil
    }

    func deleteSecret(forAccount account: String) {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }

        if vaultDirectory != nil {
            var vault = loadVaultUnlocked()
            vault.removeValue(forKey: trimmedAccount)
            _ = saveVaultUnlocked(vault)
            legacyMissAccounts.insert(trimmedAccount)
        }

        for svc in [service] + fallbackServices {
            SecItemDelete(baseQuery(account: trimmedAccount, serviceName: svc) as CFDictionary)
        }
    }
}
