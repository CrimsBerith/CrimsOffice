import Foundation

/// Centralized secret redactor applied before writing logs, errors, Swarms output, or SQLite memory records.
enum SecretRedactor: Sendable {
    private static let compiledPatterns: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            // Authorization / Header secrets
            (#"(?i)(authorization\s*:\s*(?:bearer|basic)\s+)[A-Za-z0-9._+/=-]{8,}"#, "$1***REDACTED***"),
            (#"(?i)((?:x-api-key|api[-_]?key|x-auth-token)\s*[:=]\s*['\"]?)[A-Za-z0-9._+/=-]{8,}"#, "$1***REDACTED***"),
            // Bearer prefix standalone
            (#"(Bearer\s+)[A-Za-z0-9._\-+/=]{10,}"#, "$1***REDACTED***"),
            // Well-known provider token prefixes
            (#"\bevren_llm_[A-Za-z0-9._\-]{8,}\b"#, "evren_llm_***REDACTED***"),
            (#"\b(?:sk-ant-|sk-proj-|sk-or-v1-|sk-)[A-Za-z0-9._\-]{12,}\b"#, "sk-***REDACTED***"),
            (#"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{16,}\b"#, "ghp_***REDACTED***"),
            (#"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#, "github_pat_***REDACTED***"),
            (#"\bgsk_[A-Za-z0-9]{16,}\b"#, "gsk_***REDACTED***"),
            (#"\bnvapi-[A-Za-z0-9_-]{16,}\b"#, "nvapi-***REDACTED***"),
            (#"\bAIza[A-Za-z0-9_-]{20,}\b"#, "AIza***REDACTED***"),
            (#"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"#, "xox-***REDACTED***"),
            // Telegram Bot Token in URLs (`bot123456:ABC...`)
            (#"\bbot[0-9]{6,14}:[A-Za-z0-9_-]{20,}\b"#, "bot***REDACTED***"),
            // Sensitive URL query params
            (#"(?i)([?&](?:api_key|apikey|token|access_token|secret|key)=)[^&\s'\"]{6,}"#, "$1***REDACTED***")
        ]
        return specs.compactMap { pattern, template in
            guard let rx = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return (rx, template)
        }
    }()

    private static let testTokenMarkers = [
        "sk-test-", "sk-ant-test", "dummy", "mock-key", "example-key", "your-api-key", "test_secret"
    ]

    private static let outboundPlaceholderRegex = try? NSRegularExpression(
        pattern: #"\[SECRET_ENV_\d+\]"#,
        options: []
    )

    static func containsRedactedPlaceholder(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if text.contains("***REDACTED***") { return true }
        if let rx = outboundPlaceholderRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if rx.firstMatch(in: text, options: [], range: range) != nil { return true }
        }
        return false
    }

    private static func isExemptTestSecret(_ secret: String) -> Bool {
        let lower = secret.lowercased()
        return testTokenMarkers.contains { lower.contains($0) }
    }

    /// Outbound HTTP redaction replacing configured Keychain/.env secrets with numbered `[SECRET_ENV_N]` tokens
    /// while preserving test fixtures and source code safety.
    static func redactOutbound(
        _ raw: String,
        knownSecrets: [String] = [],
        targetPathHint: String? = nil
    ) -> (redacted: String, placeholderCount: Int) {
        guard !raw.isEmpty else { return (raw, 0) }
        if let hint = targetPathHint?.lowercased(), hint.contains("/tests/") || hint.hasPrefix("tests/") {
            return (raw, 0)
        }
        var output = raw
        var count = 0

        let filteredSecrets = Array(
            Set(
                knownSecrets
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.count >= 8 && !isExemptTestSecret($0) }
            )
        ).sorted { $0.count > $1.count }

        for secret in filteredSecrets {
            if output.contains(secret) {
                count += 1
                output = output.replacingOccurrences(of: secret, with: "[SECRET_ENV_\(count)]")
            }
        }

        // Mask non-test inline API keys matching provider formats
        for (idx, entry) in compiledPatterns.enumerated() {
            let ns = output as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            let matches = entry.regex.matches(in: output, options: [], range: fullRange)
            for m in matches.reversed() {
                let matchedStr = ns.substring(with: m.range)
                if isExemptTestSecret(matchedStr) { continue }
                count += 1
                let placeholder = "[SECRET_ENV_\(idx + 1)_\(count)]"
                if let r = Range(m.range, in: output) {
                    output.replaceSubrange(r, with: placeholder)
                }
            }
        }
        return (output, count)
    }

    /// Redacts known secret values (longest-first) plus common token/header patterns.
    static func redact(_ raw: String, knownSecrets: [String] = []) -> String {
        guard !raw.isEmpty else { return raw }
        var output = raw

        let sortedSecrets = knownSecrets
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 6 }
            .sorted { $0.count > $1.count }

        for secret in sortedSecrets {
            if output.contains(secret) {
                output = output.replacingOccurrences(of: secret, with: "***REDACTED***")
            }
        }

        for entry in compiledPatterns {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = entry.regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: entry.template)
        }
        return output
    }
}
