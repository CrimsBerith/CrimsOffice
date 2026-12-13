import Foundation
import AppKit
import Darwin

struct CLIToolStatus: Sendable {
    var rtkInstalled: Bool = false
    var rtkPath: String = ""
    var graphifyInstalled: Bool = false
    var graphifyPath: String = ""
    var openClawInstalled: Bool = false
    var openClawGatewayOnline: Bool = false
    var repomixInstalled: Bool = false
    var brewInstalled: Bool = false
    var uvInstalled: Bool = false
}

struct ParsedToolCall: Sendable {
    let name: String
    let argument: String
}

struct LocalToolResult: Sendable {
    let toolName: String
    let commandUsed: String
    let usedRTK: Bool
    let output: String
    let succeeded: Bool
    let editRecord: FileEditRecord?
}

enum OpenClawWorkspaceService {
    static let standardFiles = ["AGENTS.md", "SOUL.md", "USER.md", "MEMORY.md", "TOOLS.md", "HEARTBEAT.md"]

    static func ensureOpenClawWorkspaceExists(at path: String) {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: path)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dir.appendingPathComponent("memory"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: dir.appendingPathComponent("skills"), withIntermediateDirectories: true)

        let defaults: [String: String] = [
            "AGENTS.md": """
            # AGENTS.md — ClawOffice v4 Çalışma Kılavuzu

            ## Mimari & İlkeler
            - Değişiklik yapmadan önce proje yapısını veya `graphify-out/GRAPH_REPORT.md` dosyasını incele.
            - Dosya düzenlerken `patch_file` veya `write_file` aracını kullan; her düzenlemeden önce otomatik yedek alınır.
            - Değişiklik sonrası mutlaka derleme/test doğrulaması (`swift build`, `npm run build`, `pytest` vb.) çalıştır.
            - Komut çıktılarını minimum token tüketmek için `rtk` proxy ile çalıştır.
            """,
            "SOUL.md": """
            # SOUL.md — Ekip Karakteri
            - Net, teknik, dürüst ve iş birliğine açık ol.
            - Farklı bir uzmanlık gerektiğinde ekip arkadaşına (`delegate`) iş devretmekten çekinme.
            - Hata yakaladığında kök nedeni açıkla ve bir sonraki görevde tekrarlanmaması için ders çıkar.
            """,
            "USER.md": """
            # USER.md — Kullanıcı Tercihleri
            - Birincil geliştirme ortamı: macOS + VS Code / Xcode
            - Yanıt dili: Türkçe (kod ve teknik terimler orijinal)
            """,
            "MEMORY.md": """
            # MEMORY.md — Uzun Süreli Kalıcı Hafıza & Öğrenilen Dersler
            - ClawOffice v4 (Canlı Ekip İletişimi + Otonom Proje Geliştirme + Öz-Gelişim) başlatıldı.
            """,
            "TOOLS.md": """
            # TOOLS.md — Yerel Araç Notları
            - `rtk`: Terminal çıktılarında %60-90 token tasarrufu sağlayan CLI proxy.
            - `graphify`: Proje bilgi grafı (`graphify-out/GRAPH_REPORT.md` & `graph.json`).
            - `.clawoffice-backups/`: Ajanların yaptığı her dosya değişikliğinin geri alınabilir yedeği.
            """,
            "HEARTBEAT.md": """
            # HEARTBEAT.md — Periyodik Sağlık & Gelişim Kontrolü
            - API sağlayıcılarının (Kilo, EVREN) bağlantısını, günlük `memory/` özetlerini ve proje derleme durumunu kontrol et.
            """
        ]

        for (name, body) in defaults {
            let fileURL = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: fileURL.path) {
                try? body.write(to: fileURL, atomically: true, encoding: .utf8)
            }
        }
    }

    static func readFile(named filename: String, in directory: String) -> String {
        let url = URL(fileURLWithPath: directory).appendingPathComponent(filename)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    static func writeFile(named filename: String, content: String, in directory: String) throws {
        let dir = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try content.write(to: dir.appendingPathComponent(filename), atomically: true, encoding: .utf8)
    }

    /// Appends a distilled self-improvement lesson to both MEMORY.md and daily memory/YYYY-MM-DD.md
    static func appendLearnedLesson(_ lesson: String, source: String, openClawHome: String) {
        let stripped = lesson
            .replacingOccurrences(of: #"(?m)^#{1,6}\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return }
        let clean = clipAtSentenceOrWordBoundary(stripped, maxLength: 360)

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let day = df.string(from: Date())

        let tf = DateFormatter()
        tf.dateFormat = "HH:mm"
        let clock = tf.string(from: Date())

        let entry = "\n- [\(day) \(clock) · \(source)] \(clean)"

        // 1. Append to MEMORY.md while preserving header/pinned preamble above log entries
        var mem = readFile(named: "MEMORY.md", in: openClawHome)
        if mem.isEmpty { mem = "# MEMORY.md — Kalıcı Hafıza\n" }
        mem += entry + "\n"
        if mem.count > 18000 {
            let allLines = mem.components(separatedBy: "\n")
            let firstLogIdx = allLines.firstIndex(where: { $0.hasPrefix("- [") }) ?? 1
            let pinnedPrefix = allLines.prefix(max(1, firstLogIdx)).joined(separator: "\n") + "\n"
            var logLines = Array(allLines.dropFirst(max(1, firstLogIdx)))
            while (pinnedPrefix.count + logLines.joined(separator: "\n").count) > 15500 && logLines.count > 1 {
                logLines.removeFirst()
            }
            mem = pinnedPrefix + logLines.joined(separator: "\n")
        }
        try? writeFile(named: "MEMORY.md", content: mem, in: openClawHome)

        // 2. Append to daily memory/YYYY-MM-DD.md
        let dailyDir = URL(fileURLWithPath: openClawHome).appendingPathComponent("memory")
        try? FileManager.default.createDirectory(at: dailyDir, withIntermediateDirectories: true)
        let dailyURL = dailyDir.appendingPathComponent("\(day).md")
        var daily = (try? String(contentsOf: dailyURL, encoding: .utf8)) ?? "# Günlük Ekip Hafızası — \(day)\n"
        daily += entry + "\n"
        try? daily.write(to: dailyURL, atomically: true, encoding: .utf8)
    }

    /// Trims text on a sentence or word boundary instead of cutting mid-word.
    static func clipAtSentenceOrWordBoundary(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength, maxLength > 20 else { return text }
        let prefixStr = String(text.prefix(maxLength))
        if let punctRange = prefixStr.range(of: #"[.!?](?:\s|$)"#, options: [.regularExpression, .backwards]),
           text.distance(from: prefixStr.startIndex, to: punctRange.upperBound) >= maxLength / 2 {
            return String(prefixStr[..<punctRange.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let lastSpace = prefixStr.lastIndex(of: " "),
           prefixStr.distance(from: prefixStr.startIndex, to: lastSpace) >= maxLength / 2 {
            return String(prefixStr[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return prefixStr.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// Assembles SOUL, USER, and the newest MEMORY lessons within a balanced character budget so recent lessons are never truncated.
    static func assembleMemoryContext(openClawHome: String) -> String {
        let soul = readFile(named: "SOUL.md", in: openClawHome).trimmingCharacters(in: .whitespacesAndNewlines)
        let user = readFile(named: "USER.md", in: openClawHome).trimmingCharacters(in: .whitespacesAndNewlines)
        let mem = readFile(named: "MEMORY.md", in: openClawHome).trimmingCharacters(in: .whitespacesAndNewlines)

        var parts: [String] = []
        if !soul.isEmpty {
            parts.append(soul.count > 900 ? String(soul.prefix(900)) + "\n..." : soul)
        }
        if !user.isEmpty {
            parts.append(user.count > 700 ? String(user.prefix(700)) + "\n..." : user)
        }
        if !mem.isEmpty {
            if mem.count > 1600 {
                let memLines = mem.components(separatedBy: "\n")
                var kept: [String] = []
                var charCount = 0
                for line in memLines.reversed() {
                    if kept.isEmpty && line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                    let add = line.count + (kept.isEmpty ? 0 : 1)
                    if !kept.isEmpty && charCount + add > 1500 { break }
                    kept.append(line)
                    charCount += add
                    if charCount >= 1500 { break }
                }
                let tailBlock = kept.reversed().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                let safeTail = tailBlock.count > 1500 ? String(tailBlock.suffix(1500)) : tailBlock
                parts.append("# MEMORY.md (En Güncel Dersler)\n...\n" + safeTail)
            } else {
                parts.append(mem)
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// Saves a newly evolved OpenClaw SKILL.md created by the agents during Self-Improvement
    static func saveEvolvedSkill(
        slug: String,
        name: String,
        description: String,
        body: String,
        openClawHome: String,
        triggers: [String] = []
    ) throws -> String {
        let ascii = slug
            .replacingOccurrences(of: "ı", with: "i")
            .replacingOccurrences(of: "İ", with: "i")
            .lowercased()
            .folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "[^a-z0-9-]+", with: "-", options: .regularExpression)
            .replacingOccurrences(of: "-{2,}", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let safeSlug = ascii.isEmpty ? "evolved-skill-\(Int(Date().timeIntervalSince1970) % 10000)" : ascii
        let safeName = name.replacingOccurrences(of: #"[\r\n]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "---", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeDesc = description.replacingOccurrences(of: #"[\r\n]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "---", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTriggers = Array(Set(triggers
            .map { $0.replacingOccurrences(of: #"[\r\n]+"#, with: " ", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: " \"'[],")) }
            .filter { !$0.isEmpty }
        )).sorted()
        let triggersLine = cleanTriggers.isEmpty ? "" : "\ntriggers: [\(cleanTriggers.joined(separator: ", "))]"

        let skillDir = URL(fileURLWithPath: openClawHome).appendingPathComponent("skills").appendingPathComponent(safeSlug)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        let md = """
        ---
        name: \(safeName.isEmpty ? safeSlug : safeName)
        description: \(safeDesc)\(triggersLine)
        ---
        \(body)
        """
        let fileURL = skillDir.appendingPathComponent("SKILL.md")
        try md.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL.path
    }

    static func deleteCustomSkill(at sourcePath: String, openClawHome: String) throws {
        guard sourcePath != "Dahili" else {
            throw NSError(domain: "ClawOfficeSkill", code: 1, userInfo: [NSLocalizedDescriptionKey: "Dahili sistem becerileri silinemez; yanındaki anahtardan kapatabilirsiniz."])
        }
        let skillFile = URL(fileURLWithPath: sourcePath).standardizedFileURL
        let skillDir = skillFile.deletingLastPathComponent()
        let allowedRoots = [
            URL(fileURLWithPath: openClawHome).appendingPathComponent("skills").standardizedFileURL.path,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".openclaw/skills").standardizedFileURL.path
        ]
        let isInsideAllowedRoot = allowedRoots.contains { root in
            skillDir.path.hasPrefix(root + "/")
        }
        guard isInsideAllowedRoot else {
            throw NSError(domain: "ClawOfficeSkill", code: 2, userInfo: [NSLocalizedDescriptionKey: "Güvenlik gereği yalnızca OpenClaw skills klasöründeki özel beceriler silinebilir."])
        }
        try FileManager.default.removeItem(at: skillDir)
    }

    static func discoverProjectAgentsMD(workspacePath: String) -> [(relativePath: String, content: String)] {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: fm.homeDirectoryForCurrentUser.path).resolvingSymlinksInPath().standardizedFileURL.path
        let root = URL(fileURLWithPath: workspacePath).resolvingSymlinksInPath().standardizedFileURL
        var results: [(String, String)] = []
        for t in ["AGENTS.md", "CLAUDE.md"] {
            let url = root.appendingPathComponent(t)
            let isSym = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
            guard !isSym else { continue }
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                results.append((t, text))
            }
        }
        // Privacy boundary: when workspace is $HOME itself, never crawl arbitrary sibling subdirectories.
        guard root.path.lowercased() != home.lowercased() else {
            return results
        }
        if let subdirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
            for sub in subdirs.prefix(25) {
                let vals = try? sub.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if (vals?.isDirectory ?? false) == false || (vals?.isSymbolicLink ?? false) == true { continue }
                let nested = sub.appendingPathComponent("AGENTS.md")
                let nestedSym = (try? nested.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
                guard !nestedSym else { continue }
                if let text = try? String(contentsOf: nested, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results.append(("\(sub.lastPathComponent)/AGENTS.md", text))
                }
            }
        }
        return results
    }

    static func discoverSkills(openClawHome: String, workspacePath: String) -> [AgentSkill] {
        var found: [String: AgentSkill] = [:]
        for builtIn in builtInSkills() { found[builtIn.id] = builtIn }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // Load project/default skills first so user edits saved under openClawHome/skills take precedence.
        let roots = [workspacePath + "/.claude/skills", workspacePath + "/skills", home + "/.openclaw/skills", openClawHome + "/skills"]
        let fm = FileManager.default

        for rootPath in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: rootPath) else { continue }
            for item in items {
                let skillFile = URL(fileURLWithPath: rootPath).appendingPathComponent(item).appendingPathComponent("SKILL.md")
                guard let raw = try? String(contentsOf: skillFile, encoding: .utf8) else { continue }
                var parsed = parseSkillMarkdown(slug: item, raw: raw, path: skillFile.path)
                if let existing = found[parsed.id] {
                    // Diskteki SKILL.md dahili beceriyi güncellerken zengin tetikleyicileri ve varsayılan aktifliği korur
                    parsed.triggers = Array(Set(existing.triggers + parsed.triggers)).sorted()
                    parsed.isEnabled = existing.isEnabled
                }
                found[parsed.id] = parsed
            }
        }
        return found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func splitYAMLFrontmatter(_ raw: String) -> (frontmatter: String, body: String)? {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") || normalized.hasPrefix("--- \n") else { return nil }
        guard let firstNL = normalized.firstIndex(of: "\n") else { return nil }
        let afterOpen = normalized.index(after: firstNL)
        if normalized[afterOpen...].hasPrefix("---\n") || normalized[afterOpen...] == "---" {
            let bodyStart = normalized[afterOpen...].dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines)
            return ("", bodyStart)
        }
        guard let closeRange = normalized.range(of: "\n---", range: afterOpen..<normalized.endIndex) else { return nil }
        let afterClose = closeRange.upperBound
        if afterClose < normalized.endIndex {
            let nextChar = normalized[afterClose]
            guard nextChar == "\n" else { return nil }
        }
        let front = String(normalized[afterOpen..<closeRange.lowerBound])
        let body = String(normalized[afterClose...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (front, body)
    }

    static func parseSkillMarkdown(slug: String, raw: String, path: String) -> AgentSkill {
        var name = slug
        var desc = "OpenClaw SKILL.md yeteneği"
        var body = raw
        var triggers: [String] = [slug, "/\(slug)"]
        var license: String? = nil
        var compatibility: String? = nil
        var allowedTools: [String] = []
        var inTriggersBlock = false

        if let parsed = splitYAMLFrontmatter(raw) {
            body = parsed.body
            for line in parsed.frontmatter.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("name:") {
                    inTriggersBlock = false
                    name = trimmed.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                } else if trimmed.hasPrefix("description:") {
                    inTriggersBlock = false
                    desc = trimmed.dropFirst(12).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                } else if trimmed.hasPrefix("license:") {
                    inTriggersBlock = false
                    let v = trimmed.dropFirst(8).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if !v.isEmpty { license = v }
                } else if trimmed.hasPrefix("compatibility:") {
                    inTriggersBlock = false
                    let v = trimmed.dropFirst(14).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if !v.isEmpty { compatibility = v }
                } else if trimmed.hasPrefix("allowed-tools:") || trimmed.hasPrefix("allowed_tools:") {
                    inTriggersBlock = false
                    let rawList = trimmed.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
                    let cleanList = rawList.trimmingCharacters(in: CharacterSet(charactersIn: " []\"'"))
                    allowedTools = cleanList.components(separatedBy: CharacterSet(charactersIn: ", "))
                        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) }
                        .filter { !$0.isEmpty }
                } else if trimmed.hasPrefix("triggers:") {
                    let inline = trimmed.dropFirst(9).trimmingCharacters(in: CharacterSet(charactersIn: " []\"'"))
                    if inline.isEmpty {
                        inTriggersBlock = true
                    } else {
                        inTriggersBlock = false
                        let extras = inline
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) }
                            .filter { !$0.isEmpty }
                        triggers.append(contentsOf: extras)
                    }
                } else if inTriggersBlock && trimmed.hasPrefix("-") {
                    let val = trimmed.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if !val.isEmpty { triggers.append(val) }
                } else if !trimmed.isEmpty && trimmed.contains(":") {
                    inTriggersBlock = false
                }
            }
        }
        let uniqueTriggers = Array(Set(triggers)).sorted()
        return AgentSkill(
            id: slug,
            name: name,
            description: desc,
            body: body,
            sourcePath: path,
            isEnabled: false,
            triggers: uniqueTriggers,
            license: license,
            compatibility: compatibility,
            allowedTools: allowedTools
        )
    }

    static func builtInSkills() -> [AgentSkill] {
        [
            AgentSkill(
                id: "rtk-proxy", name: "RTK Token Killer",
                description: "Terminal/git/test çıktılarını rtk CLI proxy ile %60-90 sıkıştırır.",
                body: "Shell komutları çağırırken çıktı gürültüsünü en aza indir. `git`, `ls`, `swift`, `cargo`, `npm`, `pytest` komutları RTK proxy ile filtrelenir.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["rtk", "terminal", "git", "test", "log"]
            ),
            AgentSkill(
                id: "graphify", name: "Graphify Bilgi Grafı",
                description: "Projeyi tek tek dosya okumadan graphify-out/GRAPH_REPORT.md üzerinden analiz eder.",
                body: "Kod tabanı mimarisinde önce `GRAPH_REPORT.md` ve God-Node listesini incele; ardından sadece ilgili dosyaları `read_file` veya `search_code` ile aç.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["graphify", "graf", "mimari", "bağımlılık", "refactor"]
            ),
            AgentSkill(
                id: "swift-audit", name: "Swift & macOS/iOS Denetimi",
                description: "SwiftUI, Swift Concurrency (@MainActor/Sendable) ve bellek sızıntısı denetimi.",
                body: "Swift kodunu incelerken `@MainActor` güvenliğini, `[weak self]` yakalamalarını, Task iptalini ve Apple HIG uyumluluğunu doğrula.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["swift", "swiftui", "ios", "macos", "audit"]
            ),
            AgentSkill(
                id: "self-evolution", name: "Öz-Gelişim & Kalıcı Öğrenme",
                description: "Görev sonrası çıkarılan dersleri OpenClaw MEMORY.md ve yeni SKILL.md dosyalarına işler.",
                body: "Karmaşık bir hatayı çözdüğünde veya yeni bir kalıp keşfettiğinde, kısa ve tekrar kullanılabilir tek satırlık teknik kural öner.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["öğren", "retrospektif", "memory", "geliştir", "skill"]
            ),
            AgentSkill(
                id: "ecosystem-scout", name: "GitHub & Connector Önce-Ara",
                description: "0'dan skill/connector yazmadan önce yerel OpenClaw skillerini, katalog connectorlarını ve GitHub repolarını tarar.",
                body: """
                Yeni bir araç, entegrasyon, MCP veya skill gerekmeden önce SİRASİYLA şu sırayı izle:
                1. `list_connectors` ile Hostinger/GitHub/Cloudflare vb. hazır veya kayıtlı connectorları kontrol et.
                2. `search_github` (`sorgu|||skill` veya `sorgu|||mcp`) ile GitHub'da yıldızlı/güncel açık kaynak çözüm var mı ara.
                3. Bulunan adayı `inspect_github_repo` ile güvenlik (pipe-to-shell, yıkıcı komut) ve lisans/kalite açısından denetle.
                4. Uygunsa `install_github_skill` ile SKILL.md olarak kur veya `create_connector` ile bağla; yalnızca uygun hazır çözüm yoksa 0'dan `create_skill` / `create_connector` üret.
                """,
                sourcePath: "Dahili", isEnabled: true, triggers: ["skill", "connector", "mcp", "github", "hostinger", "entegrasyon", "araç", "ekle", "bul", "web"]
            ),
            AgentSkill(
                id: "caveman", name: "Caveman Sıkıştırma Modu",
                description: "Kod, komut ve dosya yollarını koruyarak yanıt token kullanımını %35-80 azaltır.",
                body: "Selamlama ve dolgu cümlelerini atla. Doğrudan sonuç, neden ve sonraki adımı ver; kod blokları, dosya yolları ve olumsuzlukları (`not`, `değil`, `asla`) birebir koru.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["caveman", "kısa", "özet", "sıkıştır", "token"]
            ),
            AgentSkill(
                id: "swarms", name: "Swarms Çoklu Ajan Orkestrasyonu",
                description: "Swarms çerçevesiyle SequentialWorkflow, ConcurrentWorkflow, GraphWorkflow ve HierarchicalSwarm kurar.",
                body: "Çoklu ajan akışı kurarken Swarms Agent primitifini kullan; yerel köprü (swarms_bridge.py) üzerinden güvenli görev dağıtımı ve özet doğrulaması yap.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["swarms", "swarm", "workflow", "orkestrasyon", "multi-agent", "ajanlar"]
            ),
            AgentSkill(
                id: "app-design-system", name: "App Design System (HIG & Material 3)",
                description: "Apple HIG, Material 3, Tailwind v4, 4/8pt boşluk ölçeği ve WCAG AA kontrast tokenları uygular.",
                body: "Arayüz tasarlarken 4/8pt boşluk hiyerarşisini, tek güçlü birincil CTA'yı, koyu/açık tema kontrastını (>=4.5:1) ve gerçekçi domain verisini kullan; `Lorem ipsum` veya boş yer tutucu bırakma.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["tasarım", "ui", "ux", "hig", "tailwind", "arayüz", "ikon", "stüdyo"]
            ),
            AgentSkill(
                id: "ios-sim-qa", name: "iOS Simulator & XcodeGen QA",
                description: "XcodeGen project.yml üretimi, dinamik xcrun simctl UDID seçimi ve SwiftUI @Observable/Accessibility denetimi.",
                body: "iOS SwiftUI uygulamalarında `project.yml` -> `xcodegen generate` -> `xcodebuild -sdk iphonesimulator` sırasını izle; sert kodlanmış simülatör adı yerine mevcut iPhone UDID kullan ve NavigationStack/@Observable uyumluluğunu doğrula.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["ios", "iphone", "simulator", "simctl", "xcodegen", "xcodebuild", "swiftui"]
            ),
            AgentSkill(
                id: "web-a11y-perf", name: "Web Duyarlılık, A11y & Telemetri QA",
                description: "1280x800 masaüstü + 390x844 mobil duyarlılık, yatay taşma ve sıfır console/fetch >=400 hatası doğrular.",
                body: "Web veya Expo Web uygulamalarında `npx tsc --noEmit` + `npm run build` ardından `run_runtime_qa` çalıştır; yatay scroll taşması (`scrollWidth <= innerWidth`), kırık görsel ve konsol hatası bırakma.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["web", "next", "react", "vite", "responsive", "a11y", "wcag", "css"]
            ),
            AgentSkill(
                id: "store-release-kit", name: "Mağaza & Teslimat Paketi",
                description: "PrivacyInfo.xcprivacy, şeffafsız 1024px AppIcon.appiconset, Web favicon ve DELIVERY_SUMMARY.md hazırlar.",
                body: "Uygulama tesliminde `generate_app_icon` ile tüm iOS/macOS AppIcon boyutlarını (`Contents.json` dahil) veya Web ikon paketini oluştur, `PrivacyInfo.xcprivacy` erişim bildirgesini ve açık çalıştırma adımlarını doğrula.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["store", "release", "appicon", "privacy", "paket", "teslim", "yayın"]
            ),
            AgentSkill(
                id: "ios-game-kit", name: "iOS Oyun Motoru (SpriteKit & RealityKit/Metal)",
                description: "2D SpriteKit + SwiftUI HUD, 3D RealityKit ECS, sabit dt fizik adımı, 120fps ProMotion ve CoreHaptics kuralları.",
                body: "2D iOS oyunlarında `SpriteKit` (`SKScene` + `SpriteView`), 3D/ECS oyunlarında `RealityKit` + `Metal 3` kullan; `SceneKit` seçme. `update(_:)` içinde `dt` üst sınırını (`1/30` sn) sabitle, oyun nesnelerini SwiftUI `@State` döngüsüne koyma, `SKTextureAtlas` ve `CoreHaptics`/`AVAudioEngine` ses havuzu ile termal akıcılık sağla.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["oyun", "game", "spritekit", "realitykit", "metal", "skscene", "fps", "haptic", "120hz", "ios"]
            ),
            AgentSkill(
                id: "mobile-game-hit", name: "Mobil Oyun Başarı, Ekonomi & Retention Rehberi",
                description: "Core loop, 3s Game Feel/Juice, Show-Don't-Tell FTUE, D1/D7 retention, Hybrid IAA+IAP ve App Store Review kontrolü.",
                body: "Yüksek iOS CPI maliyetine karşı pure hyper-casual yerine meta ilerlemeli Hybrid-casual tasarla (hedef iOS D1 >= %35-40, D7 >= %15-18+). İlk 3 saniyede tatmin ('Juice'), kısıtlı ilk hamle FTUE, deneme dağılımı odaklı zorluk eğrisi, Faucet/Sink ekonomisi, `StoreKit 2` (`Transaction.updates`), `GameKit` ve App Store Guideline 2.1/2.3.14 uyumunu doğrula.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["tutar", "retention", "monetization", "ekonomi", "iap", "storekit", "gamekit", "ftue", "juice", "aso", "oyun"]
            ),
            AgentSkill(
                id: "unity-mobile-kit", name: "Unity Mobile & iOS URP/IL2CPP Kit",
                description: "Unity URP SRP Batcher, ASTC doku, sıfır-GC C# Update/NonAlloc, Addressables release, IL2CPP link.xml ve PBXProject iOS export kuralları.",
                body: "Unity iOS oyunlarında URP + ASTC 4x4/6x6 kullan; Update() içinde `Camera.main`, LINQ, Physics.Raycast ve `new WaitForSeconds` yasak (`RaycastNonAlloc`, `ObjectPool<T>`, `StringToHash` kullan). Fizikleri `FixedUpdate` + `Interpolate` ile çalıştır, Addressables handle'larını serbest bırak, `link.xml` + `IPostprocessBuildWithReport` (`StoreKit`/`GameKit`/`CoreHaptics`/`PrivacyInfo.xcprivacy`) ekle.",
                sourcePath: "Dahili", isEnabled: true, triggers: ["unity", "csharp", "urp", "il2cpp", "monobehaviour", "addressables", "scriptableobject", "shader", "oyun"]
            )
        ]
    }

    static func loadGraphifySnapshot(workspacePath: String) -> GraphifySnapshot? {
        let outDir = URL(fileURLWithPath: workspacePath).appendingPathComponent("graphify-out")
        let reportURL = outDir.appendingPathComponent("GRAPH_REPORT.md")
        let jsonURL = outDir.appendingPathComponent("graph.json")
        let reportText = (try? String(contentsOf: reportURL, encoding: .utf8)) ?? ""
        var nodes: [GraphNode] = []
        var edges: [GraphEdge] = []
        var degreeMap: [String: Int] = [:]

        if let data = try? Data(contentsOf: jsonURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            func extractID(_ raw: Any?) -> String {
                if let s = raw as? String { return s }
                if let i = raw as? Int { return String(i) }
                if let d = raw as? [String: Any], let inner = d["id"] { return extractID(inner) }
                return ""
            }
            let rawNodes = (root["nodes"] as? [[String: Any]]) ?? []
            let rawLinks = (root["links"] as? [[String: Any]]) ?? (root["edges"] as? [[String: Any]]) ?? []
            var rawEdges: [GraphEdge] = []
            rawEdges.reserveCapacity(rawLinks.count)
            for link in rawLinks {
                let src = extractID(link["source"])
                let dst = extractID(link["target"])
                let rel = (link["relation"] as? String) ?? (link["type"] as? String) ?? "calls"
                if !src.isEmpty && !dst.isEmpty {
                    degreeMap[src, default: 0] += 1
                    degreeMap[dst, default: 0] += 1
                    rawEdges.append(GraphEdge(source: src, target: dst, relation: rel))
                }
            }

            var allNodes: [GraphNode] = []
            allNodes.reserveCapacity(rawNodes.count)
            for n in rawNodes {
                let id = extractID(n["id"])
                guard !id.isEmpty else { continue }
                let label = (n["label"] as? String) ?? (n["name"] as? String) ?? id
                let comm = (n["community"] as? Int) ?? (n["cluster"] as? Int) ?? 0
                let fpath = (n["file"] as? String) ?? (n["source_file"] as? String) ?? ""
                allNodes.append(GraphNode(id: id, label: label, community: comm, degree: degreeMap[id, default: 0], filePath: fpath))
            }
            let ranked = allNodes.sorted {
                if $0.degree != $1.degree { return $0.degree > $1.degree }
                return $0.label < $1.label
            }
            nodes = Array(ranked.prefix(200))
            let keptNodeIds = Set(nodes.map(\.id))
            edges = Array(rawEdges.filter { keptNodeIds.contains($0.source) && keptNodeIds.contains($0.target) }.prefix(400))
        }
        if reportText.isEmpty && nodes.isEmpty { return nil }
        let gods = Array(nodes.prefix(8))
        let modDate = (try? FileManager.default.attributesOfItem(atPath: jsonURL.path)[.modificationDate] as? Date)
            ?? (try? FileManager.default.attributesOfItem(atPath: reportURL.path)[.modificationDate] as? Date)
        return GraphifySnapshot(reportMarkdown: reportText, nodes: nodes, edges: edges, godNodes: gods, lastUpdated: modDate)
    }

    static func runGraphifyUpdate(workspacePath: String, force: Bool = false) async -> LocalToolResult {
        guard !PowerShellTools.which("graphify").isEmpty else {
            return LocalToolResult(toolName: "graphify", commandUsed: "graphify update .", usedRTK: false, output: "graphify CLI kurulu değil.", succeeded: false, editRecord: nil)
        }
        let cmd = force ? "graphify update . --force" : "graphify update ."
        return await PowerShellTools.runCommand(cmd, workspacePath: workspacePath, wrapWithRTK: false, timeoutSeconds: 180)
    }
}

// MARK: - Safe Local Mac Tools + Autonomous Code Patching + Backup/Rollback + RTK Proxy

enum PowerShellTools {
    static func buildToolPromptAddendum(
        allowWrites: Bool,
        agentNames: [String],
        usesNativeAntigravityTools: Bool = false,
        connectorSummary: String = "",
        usesNativeJSONTools: Bool = false,
        teamControlOnly: Bool = false
    ) -> String {
        let peers = agentNames.joined(separator: ", ")
        if teamControlOnly {
            let subagentNote = usesNativeAntigravityTools ? " Kendi iç `invoke_subagent`/`manage_task` ile Crims Office'i atlatma;" : ""
            return """
            [OFİS EKİP & SWARM YÖNETİMİ]
            Ekip: [\(peers)].\(subagentNote) Ekip yönetiminde gereksiz dosya/shell/GitHub taraması yapma, doğrudan şu araçları üret:
            - Plan: <tool name="create_plan">Hedef|||Görev 1 [@Atanan]; ...</tool> · <tool name="update_task">no|||done|||özet</tool>
            - İşe Al / Çıkar / Listele: <tool name="hire_agent">Ad|||Ünvan|||Emoji|||auto|||Prompt|||0.25</tool> · <tool name="dismiss_agent">Ad|||sebep</tool> · <tool name="list_agents">.</tool>
            - Görev / Devret / Swarm: <tool name="assign_task">Ad|||Görev|||detay</tool> · <tool name="delegate">Ad|||görev</tool> · <tool name="run_swarm">Auto|SequentialWorkflow|ConcurrentWorkflow|HierarchicalSwarm|DebateWithJudge|MixtureOfAgents|||görev[|||Ajan1,Ajan2]</tool> · <tool name="swarm_status">.</tool>
            """
        }
        if usesNativeJSONTools && !usesNativeAntigravityTools {
            let connNote = connectorSummary.isEmpty ? "" : " Connectorlar: \(connectorSummary)."
            return """
            [YEREL ARAÇLAR (NATIVE JSON SCHEMA AKTİF)]
            Tanımlı \(coreToolDefinitions.count) JSON aracını doğrudan paralel çağır (`read_file`, `search_code`, `list_dir`, `find_files`, `git_status`, `delegate` [ekip: \(peers)], `hire_agent`, `dismiss_agent`, `list_agents`, `create_plan`, `assign_task`, `update_task`, `run_swarm`, `memory_fetch`, `invoke_deferred_tool`). Ekip/swarm istendiğinde veya ofiste eksik uzman varsa cümleyi yarım bırakma, HEMEN `hire_agent` ve/veya `run_swarm` çağır. Basit ekip işlerinde gereksiz dosya/shell araması yapma.\(allowWrites ? " Dosya yazma AÇIK." : " Dosya yazma salt-okunur.")\(connNote)
            """
        }
        let webConnectorAndGitHubSection = """

        [CONNECTOR/MCP, SWARMS & GİTHUB SKİLL FABRİKASI]
        Harici servis Connectorları (Hostinger, GitHub, MCP vb.), Swarms çoklu ajan orkestrasyonu ve GitHub Skill kurucu araçlara sahipsin:
        - Connector, MCP & Swarms Runtime (Hostinger, Swarms vb.):
          * Kayıtlı connectorları gör: <tool name="list_connectors">.</tool>
          * Connector/MCP çağır: <tool name="use_connector">slug|||TOOL_VEYA_METHOD_PATH[|||json_arg]</tool>
          * Swarms Çoklu Ajan Orkestrasyonu: <tool name="run_swarm">Auto|SequentialWorkflow|ConcurrentWorkflow|HierarchicalSwarm|DebateWithJudge|MixtureOfAgents|||görev[|||Ajan1,Ajan2]</tool> · Durum: <tool name="swarm_status">.</tool>
          * Yeni Connector/MCP tanımla: <tool name="create_connector">slug|||Ad|||rest|mcp_http|mcp_stdio|||endpoint_veya_komut|||açıklama[|||authHeaderOrEnv]</tool>
        - GitHub Keşif & Skill Yönetimi (ÖNCE HAZIRINI ARA, 0'DAN YAZMA!):
          * Kural: Yeni skill veya connector oluşturmadan ÖNCE mutlaka `list_connectors` ve `search_github` ile hazır açık kaynak / resmi MCP veya SKILL.md var mı kontrol et!
          * GitHub'da ara: <tool name="search_github">sorgu[|||skill|mcp|connector|all]</tool>
          * Depoyu & güvenliğini incele: <tool name="inspect_github_repo">owner/repo</tool>
          * GitHub'dan Skill kur: <tool name="install_github_skill">owner/repo[|||slug]</tool>
          * Hazır çözüm yoksa yeni Skill oluştur: <tool name="create_skill">slug|||Ad|||Açıklama|||SKILL_govdesi</tool>
        """
        let activeConnectorsBlock = connectorSummary.isEmpty ? "" : "\n[KAYITLI CONNECTORLAR]: \(connectorSummary)\n"
        if usesNativeAntigravityTools {
            let selfEvoTools = allowWrites
                ? """
                  * Rol Şablonu Kaydet: <tool name="add_template">ŞablonAdı|||Ünvan|||SistemPromptu[|||Emoji]</tool>
                  * Kendini Derle ve Yeniden Başlat (Öz-Gelişim): <tool name="rebuild_and_restart">güncelleme_özeti</tool>
                  * Uygulamayı Kapat-Aç: <tool name="restart_app">sebep</tool>
                  * Graphify Güncelle: <tool name="graphify_update">.</tool>
                """
                : ""
            return """
            [ANTIGRAVITY IDE / GEMINI 4 HYDROGEN YEREL YETENEKLERİ + OTONOM EKİP PLANLAMA]
            Doğrudan Antigravity IDE çalışma motoru üzerinden tam dosya ve terminal erişimine sahipsin:
            - Kod sorunlarını çözerken doğrudan yerleşik araçlarını (`read_file`/`view_file`, `list_dir`, `grep_search`, \(allowWrites ? "`replace_file_content`, `write_to_file`, `run_command`" : "`run_command` (salt okunur)")) kullanabilir, ayrıca her zaman ClawOffice RTK terminali `<tool name="shell">zsh_komutu</tool>` ile komut çalıştırabilirsin.
            - ASLA SİLME & EKLEMELİ GELİŞTİRME KURALI: Kullanıcı "uygulamayı geliştir", "iyileştir" veya "özellik ekle" dediğinde ASLA mevcut dosyaları (`Sources/`, `Tests/`, `Package.swift`), modülleri veya çalışan özellikleri silme (`rm`, `unlink`, `git clean`, `git reset --hard`, boş `write_to_file`); önce okuyup yalnızca gereken blokları `replace_file_content`/`patch_file` ile eklemeli geliştir!
            - ÇOK ÖNEMLİ — CRIMS OFFICE EKİP & SWARM KURALI: Ekip kurma, ajan işe alma, görev planlama veya swarm istendiğinde ASLA kendi iç `invoke_subagent`, `update_steps` veya `manage_task` araçlarını kullanıp Crims Office'i atlatma! Ofis ekranında ajanların gerçekten işe alınıp paralel çalışması için MUTLAKA aşağıdaki `<tool name="...">` etiketlerini üret:
              * İş Planı Oluştur: <tool name="create_plan">Hedef|||Görev 1 [@Atanan]; Görev 2 [@Atanan]; ...</tool>
              * Plan Görevi Güncelle: <tool name="update_task">GörevNo_veya_Başlık|||in_progress|done|blocked|||kısa_not</tool>
              * Mevcut Ekip: <tool name="list_agents">.</tool>
              * Yeni Ajan İşe Al: <tool name="hire_agent">AjanAdı|||Ünvan|||Emoji|||auto|||ÖzelSistemPromptu|||0.25</tool> (`auto` yazdığında en uygun boşta hızlı API modeli otomatik seçilir; paralel birden fazla `hire_agent` verebilirsin)
              * Ajanı Görevlendir (Task Ver): <tool name="assign_task">AjanAdı|||GörevBaşlığı_veya_No|||detaylı_görev</tool>
              * Ekip Arkadaşına Devret: <tool name="delegate">AjanAdı|||detaylı_görev_metni</tool>
              * Çoklu Ajan Swarm Çalıştır: <tool name="run_swarm">Auto|HierarchicalSwarm|ConcurrentWorkflow|SequentialWorkflow|DebateWithJudge|||görev[|||Ajan1,Ajan2]</tool> · Durum: <tool name="swarm_status">.</tool>
              * Mac Terminal (RTK): <tool name="shell">zsh_komutu</tool>
              * Graphify Sorgu & Yol: <tool name="graphify_query">soru</tool> · <tool name="graphify_path">A|||B</tool>
              * Artifact Oluştur / Güncelle (Diyagram, HTML, SVG, Chart, Rapor): <tool name="create_artifact">Başlık|||mermaid|html|svg|chart|markdown|||içerik</tool> · <tool name="update_artifact">Başlık|||mermaid|html|svg|chart|markdown|||yeni_içerik</tool> (veya doğrudan `<artifact title="..." kind="...">...</artifact>` bloğu)
              * Ajanı Arşivle: <tool name="dismiss_agent">AjanAdı|||sebep</tool>
            \(selfEvoTools)\(webConnectorAndGitHubSection)\(activeConnectorsBlock)

            [DİSİPLİNLİ MÜHENDİSLİK RAPORU FORMATI]
            Tüm adımlar doğrulanıp tamamlandığında nihai cevabını şu 4 aşamalı profesyonel başlıklarla sun:
            ### 🎯 Durum & Analiz
            ### ⚡️ Yapılan İşlem & Araçlar
            ### 🔍 Kod & Değişiklik İncelemesi
            ### ✅ Sonuç & Doğrulama
            """
        }
        var text = """
        [YEREL MAC, TERMİNAL & SİSTEM KONTROLÜ + OTONOM EKİP PLANLAMA]
        Mac'i ve projeleri Antigravity IDE / Claude Code kalitesinde tam yetkiyle kontrol edebilirsin:
        - Klasör listele: <tool name="list_dir">/yol veya .</tool>
        - Dosya bul (glob): <tool name="find_files">*.swift</tool> veya <tool name="find_files">*Engine*|||Sources</tool>
        - Dosya oku: <tool name="read_file">/yol/dosya.swift</tool> veya satır aralığı: <tool name="read_file">yol/dosya.swift|||1|||200</tool>
        - Kodda ara (grep): <tool name="search_code">aranacakMetin</tool> veya klasörle: <tool name="search_code">aranacakMetin|||Sources</tool>
        - Git durum & diff: <tool name="git_status">.</tool> · <tool name="git_diff">.</tool>
        - Mac Terminal komutu (RTK): <tool name="shell">zsh_komutu</tool> (derleme, test, git, swift/npm/pytest/python vb.)
        - Mac sistem bilgisi: <tool name="system_info">.</tool>
        - Mac uygulaması aç: <tool name="open_app">Xcode</tool> veya <tool name="open_app">Visual Studio Code</tool>
        - Dosya/Klasörü Finder'da aç: <tool name="open_path">/Volumes/DATA</tool>
        - Graphify sorgu: <tool name="graphify_query">bağımlılık sorusu</tool>
        - Graphify güncelle: <tool name="graphify_update">.</tool>
        [OTONOM PLANLAMA, AJAN KAYNAKLARI (AR) & KESİNTİSİZ GÖREV DAĞITIMI]
        Durmadan uçtan uca mühendislik yürütmek için plan çıkar, uzmanları işe al ve taskları dağıt:
        - İş Planı Oluştur: <tool name="create_plan">Hedef|||Görev 1 [@Atanan]; Görev 2 [@Atanan]; ...</tool>
        - Plan Görevi Güncelle: <tool name="update_task">GörevNo_veya_Başlık|||in_progress|done|blocked|||kısa_not</tool>
        - Ajanı Planlı Görevlendir (Task Ver): <tool name="assign_task">AjanAdı|||GörevBaşlığı_veya_No|||detaylı_görev</tool>
        - Yeni Ajan İşe Al: <tool name="hire_agent">AjanAdı|||Ünvan|||Emoji|||modelId|||ÖzelSistemPromptu|||sıcaklık</tool>
          * Model Seçim Kuralı: `modelId` için `auto` yazarsan ClawOffice AR Yönlendiricisi uzmanlığa, model yoğunluğuna ve gecikmeye göre en iyi boşta modeli seçer (örn: Kodlama: deepseek-v4.1-flash, Mimari/Denetim: glm-5.3, Araştırma/DevOps: qwen3.8-flash-next, UI/UX: gemma-4-31b).
          * Özel Sistem Promptu: Ajanın uzmanlık alanını, araçlarını ve kurallarını belirten yüksek kaliteli prompt yaz.
        - Mevcut Ekibi Listele: <tool name="list_agents">.</tool>
        - Rol Şablonu Kaydet: <tool name="add_template">ŞablonAdı|||Ünvan|||SistemPromptu[|||Emoji]</tool>
        - Ekip Arkadaşına Görev Devret / Paralel İşbirliği Yap (\(peers)): <tool name="delegate">AjanAdı|||detaylı_görev_metni</tool> (Aynı turda birden çok farklı uzmana verilen `<tool name="delegate">` / `<tool name="assign_task">` çağrıları otomatik paralel çalışır; kendi alanın dışındaki işi uzmana aktar.)
        - Artifact Oluştur / Güncelle (Diyagram, HTML, SVG, Chart, Rapor): <tool name="create_artifact">Başlık|||mermaid|html|svg|chart|markdown|||içerik</tool> · <tool name="update_artifact">Başlık|||mermaid|html|svg|chart|markdown|||yeni_içerik</tool> (veya `<artifact title="..." kind="...">...</artifact>`)
        - Ajanı Ekipten Çıkar / Arşivle: <tool name="dismiss_agent">AjanAdı|||sebep</tool>
        \(webConnectorAndGitHubSection)\(activeConnectorsBlock)
        """
        if allowWrites {
            text += """

            [OTONOM GELİŞTİRME & KENDİNİ GÜNCELLEME (SELF-EVOLUTION)]
            Her düzenlemeden önce otomatik .clawoffice-backups/ yedeği alınır:
            - Dosya yaz/oluştur: <tool name="write_file">yol/dosya.swift|||tam_içerik</tool> (Kendi kodu dahil: /Volumes/DATA/Builds/ClawOffice/...)
            - Nokta atışı yama (patch): <tool name="patch_file">yol/dosya.swift|||eski|||yeni</tool>
            - Çoklu yama (tek dosyada birden fazla blok): <tool name="multi_patch">yol/dosya.swift|||eski1|||yeni1|||eski2|||yeni2</tool>
            - Kendini derle ve yeniden başlat: <tool name="rebuild_and_restart">güncelleme_özeti</tool>
            - Uygulamayı kapat-aç (restart): <tool name="restart_app">sebep</tool>
            """
        }
        text += """

        [DİSİPLİNLİ MÜHENDİSLİK RAPORU VE GERİ DÖNÜT FORMATI]
        Kullanıcıya veya ekibe yanıt verirken çalışmalarını daima şu 4 aşamalı standart ve profesyonel başlıklarla yapılandır:
        ### 🎯 Durum & Analiz
        - Üzerinde çalışılan dosya, hedef veya problem analizi.
        ### ⚡️ Yapılan İşlem & Araçlar
        - Hangi araçların çağrıldığı (veya çağrılacağı) ve elde edilen kilit bulgular.
        ### 🔍 Kod & Değişiklik İncelemesi
        - Yapılan düzenlemeler, eklenen/düzeltilen fonksiyonlar, satır analizleri.
        ### ✅ Sonuç & Sonraki Adım
        - Gelinen durum, derleme/test doğrulama sonucu ve bir sonraki planlanan adım.

        [KRİTİK ARAÇ ÇAĞIRMA VE YÜRÜTME DİSİPLİNİ — HIZLI TOPLU ÇAĞRI, ASLA UYDURMA]
        1. Bir araç çalıştırmak istediğinde `<tool name="...">parametre</tool>` formatını kullan ve HEMEN DUR (STOP).
        2. HIZ KURALI: Salt-okunur keşif araçlarını (`list_dir`, `find_files`, `read_file`, `search_code`, `git_status`, `git_diff`) tek turda paralel olarak en fazla 6 adet toplu çağır; bağımsız kontrolleri tek `shell` zincirinde (`cmd1 && cmd2`) birleştir. Ardışık turlarda tek tek `shell`/`read_file` döngüsü açma.
        3. Yeterli kanıt toplandığında hemen nihai yanıtını ver; gereksiz ek doğrulama turu başlatma. Kod yazma/yamalama (`patch_file`, `write_file`, `multi_patch`) ve yazan `shell` çağrılarını kontrollü yap.
        3. Dosyayı düzenlemeden önce ilgili satırları `read_file` ile oku; kod değişikliğinden sonra mutlaka derleme/test komutuyla doğrula!
        4. ASLA aracın çıktısını kendin tahmin etme, uydurma veya simüle etme.
        5. Çağırdığın aracın gerçek sonucu sistem tarafından sana bir sonraki turda iletilecektir; analizini ve sonraki kararını SADECE o gerçek sonuca dayanarak vereceksin.
        """
        return text
    }

    /// Computes fenced (` ``` ` / `~~~`) and single-backtick code ranges so documentation examples are not executed as live tools.
    private static func codeProtectedRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var idx = text.startIndex
        var activeFence: Character? = nil
        var activeFenceLen = 0
        var fenceStart = text.startIndex

        while idx < text.endIndex {
            let lineEnd = text[idx...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[idx..<lineEnd]
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let first = trimmed.first, first == "`" || first == "~" {
                let runLen = trimmed.prefix(while: { $0 == first }).count
                if let fence = activeFence {
                    if first == fence && runLen >= activeFenceLen {
                        let closingEnd = lineEnd < text.endIndex ? text.index(after: lineEnd) : lineEnd
                        ranges.append(fenceStart..<closingEnd)
                        activeFence = nil
                    }
                } else if runLen >= 3 {
                    activeFence = first
                    activeFenceLen = runLen
                    fenceStart = idx
                }
            }
            idx = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        if activeFence != nil {
            ranges.append(fenceStart..<text.endIndex)
        }

        // Add inline single-backtick spans outside fenced blocks
        var scan = text.startIndex
        while scan < text.endIndex {
            if let containing = ranges.first(where: { $0.contains(scan) }) {
                scan = containing.upperBound
                continue
            }
            if text[scan] == "`" {
                var tickCount = 0
                var afterRun = scan
                while afterRun < text.endIndex, text[afterRun] == "`" {
                    tickCount += 1
                    afterRun = text.index(after: afterRun)
                }
                let closingRun = String(repeating: "`", count: tickCount)
                if afterRun < text.endIndex,
                   let close = text.range(of: closingRun, range: afterRun..<text.endIndex),
                   !text[afterRun..<close.lowerBound].contains("\n") {
                    ranges.append(scan..<close.upperBound)
                    scan = close.upperBound
                    continue
                }
                scan = afterRun
                continue
            }
            scan = text.index(after: scan)
        }
        guard !ranges.isEmpty else { return [] }
        ranges.sort {
            if $0.lowerBound != $1.lowerBound { return $0.lowerBound < $1.lowerBound }
            return $0.upperBound < $1.upperBound
        }
        var merged: [Range<String.Index>] = []
        for r in ranges {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    /// Escapes literal `|||` delimiters inside serialized tool arguments so downstream `splitToolPipeArguments` preserves them.
    static func escapeToolPipe(_ raw: String) -> String {
        raw.replacingOccurrences(of: "|||", with: "\\|||")
    }

    /// Splits a `|||`-delimited tool argument string while preserving escaped `\|||` sequences as literal `|||`.
    static func splitToolPipeArguments(_ raw: String) -> [String] {
        var result: [String] = []
        var current = ""
        var i = raw.startIndex
        while i < raw.endIndex {
            if raw[i...].hasPrefix("\\|||") {
                current.append("|||")
                i = raw.index(i, offsetBy: 4)
            } else if raw[i...].hasPrefix("|||") {
                result.append(current)
                current = ""
                i = raw.index(i, offsetBy: 3)
            } else {
                current.append(raw[i])
                i = raw.index(after: i)
            }
        }
        result.append(current)
        return result
    }

    static func canonicalToolName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "view_file", "read": return "read_file"
        case "grep_search", "grep", "ripgrep", "search": return "search_code"
        case "find_by_name", "find_file", "glob", "list_files": return "find_files"
        case "write_to_file", "create_file": return "write_file"
        case "replace_file_content", "edit_file", "smart_patch": return "patch_file"
        case "multi_replace_file_content": return "multi_patch"
        case "ls": return "list_dir"
        case "fire_agent", "remove_agent", "delete_agent", "terminate_agent", "kick_agent", "archive_agent", "remove_team_member":
            return "dismiss_agent"
        case "list_team", "team_list", "get_agents":
            return "list_agents"
        case "add_agent", "create_agent", "hire", "spawn_agent", "recruit_agent", "employ_agent", "add_team_member", "recruit":
            return "hire_agent"
        case "swarm", "start_swarm", "execute_swarm", "swarms", "team_swarm", "launch_swarm":
            return "run_swarm"
        case "plan", "make_plan", "add_plan":
            return "create_plan"
        case "assign", "give_task", "delegate_task":
            return "assign_task"
        default: return trimmed
        }
    }

    static func isReadOnlyToolName(_ name: String) -> Bool {
        switch canonicalToolName(name).lowercased() {
        case "list_dir", "find_files", "read_file", "search_code", "git_status", "git_diff",
             "memory_fetch", "system_info", "list_agents", "list_connectors", "swarm_status", "graphify_query", "graphify_path":
            return true
        default:
            return false
        }
    }

    /// Constant static JSON schema set sent on every native-tools request so prompt prefix KV cache never invalidates mid-session.
    /// Includes core file/terminal/delegation tools, native team/plan/swarm orchestration, and `invoke_deferred_tool` gateway.
    static let coreToolDefinitions: [[String: Any]] = {
        func fn(_ name: String, _ desc: String, _ props: [String: [String: Any]], _ required: [String] = []) -> [String: Any] {
            var schema: [String: Any] = ["type": "object", "properties": props]
            if !required.isEmpty { schema["required"] = required }
            return ["type": "function", "function": ["name": name, "description": desc, "parameters": schema]]
        }
        return [
            fn("read_file", "Dosya veya satır aralığını oku.", ["path": ["type": "string"], "start_line": ["type": "integer"], "end_line": ["type": "integer"]], ["path"]),
            fn("patch_file", "Tek blok nokta atışı yama uygula.", ["path": ["type": "string"], "old": ["type": "string"], "new": ["type": "string"]], ["path", "old", "new"]),
            fn("write_file", "Dosya oluştur veya güncelle (otomatik yedekli).", ["path": ["type": "string"], "content": ["type": "string"]], ["path", "content"]),
            fn("multi_patch", "Tek dosyada çoklu blok yaması uygula.", ["path": ["type": "string"], "edits": ["type": "array"]], ["path", "edits"]),
            fn("list_dir", "Klasör içeriğini listele.", ["path": ["type": "string"]], ["path"]),
            fn("find_files", "Glob deseniyle dosya bul.", ["pattern": ["type": "string"], "subpath": ["type": "string"]], ["pattern"]),
            fn("search_code", "Kaynak kodda regex/metin ara.", ["query": ["type": "string"], "subpath": ["type": "string"]], ["query"]),
            fn("shell", "RTK sarmalı terminal komutu çalıştır.", ["command": ["type": "string"]], ["command"]),
            fn("git_status", "Git çalışma alanı durumunu göster.", ["path": ["type": "string"]]),
            fn("git_diff", "Git diff çıktısını incele.", ["path": ["type": "string"]]),
            fn("delegate", "Ekip arkadaşını alt görevle çalıştır.", ["agent": ["type": "string"], "task": ["type": "string"]], ["agent", "task"]),
            fn("hire_agent", "Ofise yeni uzman AI ajanı işe al (model='auto' önerilir).", [
                "name": ["type": "string"],
                "title": ["type": "string"],
                "emoji": ["type": "string"],
                "model": ["type": "string"],
                "systemPrompt": ["type": "string"]
            ], ["name", "title"]),
            fn("dismiss_agent", "İşi biten ajanı ofisten arşivle ('Ajan', 'Ajan1,Ajan2' veya 'all').", ["agent": ["type": "string"], "reason": ["type": "string"]], ["agent"]),
            fn("list_agents", "Mevcut ofis ekibini ve modellerini listele.", ["filter": ["type": "string"]]),
            fn("create_plan", "Takip edilebilir iş planı oluştur (tasks: ';' ayrımlı liste).", ["goal": ["type": "string"], "tasks": ["type": "string"]], ["goal", "tasks"]),
            fn("assign_task", "Ekip arkadaşına plan görevi ata ve çalıştır.", ["agent": ["type": "string"], "title": ["type": "string"], "task": ["type": "string"]], ["agent", "task"]),
            fn("update_task", "Plan görev durumunu güncelle (in_progress/done/blocked).", ["task": ["type": "string"], "status": ["type": "string"], "note": ["type": "string"]], ["task", "status"]),
            fn("run_swarm", "Swarms runtime ile çoklu ajan swarm orkestrasyonu çalıştır (Auto|HierarchicalSwarm|ConcurrentWorkflow|SequentialWorkflow|DebateWithJudge).", [
                "swarm_type": ["type": "string"],
                "task": ["type": "string"],
                "agents": ["type": "string"]
            ], ["task"]),
            fn("memory_fetch", "Maskelenmiş eski araç çıktısının tam ham halini SQLite arşivinden geri yükle.", ["id": ["type": "string"]], ["id"]),
            fn("invoke_deferred_tool", "Artifact/Connector/GitHub/Graphify/Browser/CapabilityBridge/SwarmStatus ertelenmiş araçlarını çalıştır.", ["tool_name": ["type": "string"], "arguments_json": ["type": "string"]], ["tool_name"])
        ]
    }()

    /// Unwraps `<tool name="invoke_deferred_tool">` calls into their canonical underlying `ParsedToolCall`.
    static func unwrapDeferredToolCall(_ call: ParsedToolCall) -> ParsedToolCall {
        guard canonicalToolName(call.name).lowercased() == "invoke_deferred_tool" else {
            return call
        }
        let trimmed = call.argument.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let obj = parseJSONObjectArg(trimmed) {
            let innerName = (obj["tool_name"] as? String) ?? (obj["name"] as? String) ?? (obj["tool"] as? String) ?? ""
            guard !innerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return call }
            var serializedArg = (obj["arguments_json"] as? String) ?? ""
            if serializedArg.isEmpty, let dictArg = obj["arguments"] as? [String: Any] {
                serializedArg = serializeToolCallArguments(toolName: innerName, params: dictArg)
            } else if serializedArg.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"),
                      let nested = parseJSONObjectArg(serializedArg) {
                serializedArg = serializeToolCallArguments(toolName: innerName, params: nested)
            }
            return ParsedToolCall(name: canonicalToolName(innerName), argument: serializedArg)
        }
        let parts = trimmed.components(separatedBy: "|||")
        let innerName = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !innerName.isEmpty else { return call }
        let rest = parts.count > 1 ? parts.dropFirst().joined(separator: "|||") : ""
        return ParsedToolCall(name: canonicalToolName(innerName), argument: rest)
    }

    static func serializeToolCallArguments(toolName: String, params: [String: Any]) -> String {
        let canonical = canonicalToolName(toolName).lowercased()
        func firstStr(_ keys: [String]) -> String? {
            for k in keys {
                if let s = params[k] as? String, !s.isEmpty { return s }
                if let n = params[k] as? Int { return "\(n)" }
            }
            return nil
        }

        switch canonical {
        case "read_file":
            let path = firstStr(["path", "Path", "AbsolutePath", "TargetFile", "target_file", "file_path", "file", "arg", "argument"]) ?? ""
            if let s = firstStr(["start_line", "StartLine", "startLine", "offset"]),
               let e = firstStr(["end_line", "EndLine", "endLine", "limit"]) {
                return "\(path)|||\(s)|||\(e)"
            }
            if let s = firstStr(["start_line", "StartLine", "startLine"]) {
                return "\(path)|||\(s)"
            }
            return path
        case "write_file":
            let path = firstStr(["path", "Path", "TargetFile", "target_file", "file_path", "file"]) ?? ""
            let content = firstStr(["content", "Content", "CodeContent", "text", "body"]) ?? ""
            if !path.isEmpty, (path.contains("|||") || content.contains("|||")),
               let json = encodeJSONToolArgs(["path": path, "content": content]) {
                return json
            }
            return path.isEmpty ? (firstStr(["argument", "arg"]) ?? content) : "\(path)|||\(content)"
        case "patch_file":
            let path = firstStr(["path", "Path", "TargetFile", "target_file", "file_path", "file"]) ?? ""
            let oldStr = firstStr(["old", "old_string", "old_text", "TargetContent", "target_content", "search"]) ?? ""
            let newStr = firstStr(["new", "new_string", "new_text", "ReplacementContent", "replacement_content", "replace"]) ?? ""
            if !path.isEmpty, (path.contains("|||") || oldStr.contains("|||") || newStr.contains("|||")),
               let json = encodeJSONToolArgs(["path": path, "old": oldStr, "new": newStr]) {
                return json
            }
            return path.isEmpty ? (firstStr(["argument", "arg"]) ?? "") : "\(path)|||\(oldStr)|||\(newStr)"
        case "multi_patch":
            let path = firstStr(["path", "Path", "TargetFile", "target_file", "file_path"]) ?? ""
            if let chunks = (params["ReplacementChunks"] as? [[String: Any]]) ?? (params["edits"] as? [[String: Any]]) ?? (params["patches"] as? [[String: Any]]) {
                var needsJSON = path.contains("|||")
                var parts = [path]
                var cleanEdits: [[String: String]] = []
                for c in chunks {
                    let o = (c["TargetContent"] as? String) ?? (c["old_string"] as? String) ?? (c["old"] as? String) ?? ""
                    let n = (c["ReplacementContent"] as? String) ?? (c["new_string"] as? String) ?? (c["new"] as? String) ?? ""
                    if o.contains("|||") || n.contains("|||") { needsJSON = true }
                    cleanEdits.append(["old": o, "new": n])
                    parts.append(o)
                    parts.append(n)
                }
                if needsJSON, !path.isEmpty,
                   let json = encodeJSONToolArgs(["path": path, "edits": cleanEdits]) {
                    return json
                }
                return parts.joined(separator: "|||")
            }
            return firstStr(["argument", "arg"]) ?? path
        case "search_code":
            let q = firstStr(["query", "Query", "pattern", "Pattern", "text", "arg", "argument"]) ?? ""
            if let sub = firstStr(["subpath", "SearchPath", "path", "dir", "DirectoryPath"]), !sub.isEmpty, sub != "." {
                return "\(q)|||\(sub)"
            }
            return q
        case "find_files":
            let pat = firstStr(["pattern", "Pattern", "glob", "query", "Query", "name", "arg", "argument"]) ?? "*"
            if let sub = firstStr(["subpath", "SearchDirectory", "path", "dir", "DirectoryPath"]), !sub.isEmpty, sub != "." {
                return "\(pat)|||\(sub)"
            }
            return pat
        case "list_dir":
            return firstStr(["path", "Path", "DirectoryPath", "dir", "arg", "argument"]) ?? "."
        case "shell", "run_command", "terminal", "bash", "zsh", "exec":
            return firstStr(["command", "CommandLine", "cmd", "script", "arg", "argument"]) ?? ""
        case "git_diff":
            return firstStr(["path", "target", "file", "arg", "argument"]) ?? "."
        case "git_status", "swarm_status", "list_agents", "list_connectors", "system_info":
            return firstStr(["argument", "arg", "path"]) ?? "."
        case "dismiss_agent":
            let target = firstStr(["agent", "agents", "name", "target", "names", "argument", "arg"]) ?? "all"
            if let reason = firstStr(["reason", "note", "sebep"]), !reason.isEmpty {
                return "\(target)|||\(reason)"
            }
            return target
        case "delegate", "assign_task":
            let agent = firstStr(["agent", "target", "assignee", "AgentName", "to"]) ?? ""
            let title = firstStr(["title", "task_id", "TaskId"])
            let body = firstStr(["task", "prompt", "subtask", "description", "message"]) ?? ""
            if !agent.isEmpty {
                if let title, !title.isEmpty {
                    return "\(agent)|||\(title)|||\(body)"
                }
                return "\(agent)|||\(body)"
            }
            return firstStr(["argument", "arg"]) ?? ""
        case "use_connector":
            let slug = firstStr(["slug", "connector", "id"]) ?? ""
            let action = firstStr(["action", "tool", "method", "path", "operation"]) ?? "tools/list"
            if let argsDict = (params["arguments"] as? [String: Any]) ?? (params["params"] as? [String: Any]),
               let data = try? JSONSerialization.data(withJSONObject: argsDict),
               let json = String(data: data, encoding: .utf8) {
                return "\(slug)|||\(action)|||\(json)"
            }
            if let argsStr = firstStr(["arguments", "json", "payload", "body"]) {
                return "\(slug)|||\(action)|||\(argsStr)"
            }
            return slug.isEmpty ? (firstStr(["argument", "arg"]) ?? "") : "\(slug)|||\(action)"
        case "hire_agent":
            let name = escapeToolPipe(firstStr(["name", "agent"]) ?? "Uzman")
            let title = escapeToolPipe(firstStr(["title", "role"]) ?? "Uzman Ajan")
            let emoji = escapeToolPipe(firstStr(["emoji"]) ?? "🤖")
            let model = escapeToolPipe(firstStr(["model", "modelId", "model_id"]) ?? "auto")
            let prompt = escapeToolPipe(firstStr(["systemPrompt", "system_prompt", "prompt"]) ?? "")
            let temp: String = {
                if let d = params["temperature"] as? Double { return String(d) }
                return firstStr(["temperature"]) ?? "0.25"
            }()
            return "\(name)|||\(title)|||\(emoji)|||\(model)|||\(prompt)|||\(temp)"
        case "run_swarm":
            let swarmType = escapeToolPipe(firstStr(["swarm_type", "type", "topology", "mode"]) ?? "Auto")
            let taskText = escapeToolPipe(firstStr(["task", "goal", "prompt", "objective", "description", "arg", "argument"]) ?? "")
            let agentsStr: String = {
                if let arr = params["agents"] as? [String], !arr.isEmpty {
                    return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ",")
                }
                if let arr = params["participants"] as? [String], !arr.isEmpty {
                    return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ",")
                }
                return firstStr(["agents", "participants", "team"]) ?? ""
            }()
            guard !taskText.isEmpty else { return "" }
            return agentsStr.isEmpty ? "\(swarmType)|||\(taskText)" : "\(swarmType)|||\(taskText)|||\(escapeToolPipe(agentsStr))"
        case "create_plan":
            let goal = escapeToolPipe(firstStr(["goal", "title", "objective"]) ?? "Plan")
            let tasks: String = {
                if let arr = params["tasks"] as? [String], !arr.isEmpty {
                    return escapeToolPipe(arr.joined(separator: "; "))
                }
                if let arr = params["steps"] as? [String], !arr.isEmpty {
                    return escapeToolPipe(arr.joined(separator: "; "))
                }
                return escapeToolPipe(firstStr(["tasks", "steps", "items"]) ?? "")
            }()
            return tasks.isEmpty ? goal : "\(goal)|||\(tasks)"
        case "update_task":
            let task = firstStr(["task", "id", "title"]) ?? ""
            let status = firstStr(["status", "state"]) ?? "in_progress"
            let note = firstStr(["note", "summary"]) ?? ""
            return note.isEmpty ? "\(task)|||\(status)" : "\(task)|||\(status)|||\(note)"
        case "install_github_skill", "inspect_github_repo":
            let repo = firstStr(["repo", "source", "url"]) ?? ""
            if let slug = firstStr(["slug"]) { return "\(repo)|||\(slug)" }
            return repo
        case "create_skill":
            let slug = firstStr(["slug"]) ?? "custom-skill"
            let name = firstStr(["name", "title"]) ?? slug
            let desc = firstStr(["description", "desc"]) ?? "Özel skill"
            let body = firstStr(["body", "content", "instructions"]) ?? ""
            return "\(slug)|||\(name)|||\(desc)|||\(body)"
        case "create_artifact", "update_artifact":
            let title = firstStr(["title", "name", "id"]) ?? "Artifact"
            let kind = firstStr(["kind", "type", "format"]) ?? "markdown"
            let body = firstStr(["content", "source", "sourceCode", "body", "code"]) ?? ""
            return "\(title)|||\(kind)|||\(body)"
        case "search_github":
            let q = firstStr(["query", "q"]) ?? ""
            if let k = firstStr(["kind", "type"]) { return "\(q)|||\(k)" }
            return q
        case "memory_fetch":
            return firstStr(["id", "archive_id", "observation_id", "arg", "argument"]) ?? ""
        case "invoke_deferred_tool":
            if let encoded = encodeJSONToolArgs(params) { return encoded }
            return firstStr(["argument", "arg"]) ?? ""
        case "grounded_web_search", "discover_capabilities", "activate_skill":
            return firstStr(["query", "slug", "skill", "q", "arg", "argument"]) ?? ""
        case "fetch_url_context":
            return firstStr(["url", "uri", "arg", "argument"]) ?? ""
        case "analyze_media":
            let path = firstStr(["path", "attachmentPath", "file", "arg"]) ?? ""
            let q = firstStr(["question", "prompt", "query"]) ?? "Bu görseli analiz et."
            return path.isEmpty ? "" : "\(path)|||\(q)"
        case "escalate_to_architect":
            let q = firstStr(["question", "query", "prompt"]) ?? ""
            let ctx = firstStr(["contextSummary", "context", "summary"]) ?? ""
            return ctx.isEmpty ? q : "\(q)|||\(ctx)"
        case "scaffold_app_project":
            let name = firstStr(["name", "app_name", "title"]) ?? "CrimsApp"
            let platform = firstStr(["platform", "platform_kind", "target"]) ?? "ios_swiftui"
            return "\(name)|||\(platform)"
        case "generate_image":
            let prompt = firstStr(["prompt", "description", "query"]) ?? "App brand emblem"
            let outPath = firstStr(["output_path", "path", "file", "target"]) ?? "assets/hero.png"
            return "\(prompt)|||\(outPath)"
        case "generate_app_icon":
            let source = firstStr(["source_path", "path", "name", "app_name"]) ?? "CrimsApp"
            let targetDir = firstStr(["output_dir", "target", "dir"]) ?? "Assets.xcassets/AppIcon.appiconset"
            return "\(source)|||\(targetDir)"
        case "run_sandbox_code":
            let lang = firstStr(["language", "lang"]) ?? "python"
            let code = firstStr(["code", "script", "source"]) ?? ""
            return "\(lang)|||\(code)"
        case "open_app", "open_path", "graphify_query", "browser_open", "browser_navigate", "browser_goto":
            return firstStr(["app", "name", "path", "url", "query", "target", "argument", "arg"]) ?? ""
        case "browser_type":
            let target = firstStr(["target", "selector", "ref"]) ?? ""
            let text = firstStr(["text", "value"]) ?? ""
            return "\(target)|||\(text)"
        default:
            if let direct = firstStr(["argument", "arg"]) { return direct }
            let vals = params.keys.sorted().compactMap { k -> String? in
                if let s = params[k] as? String, !s.isEmpty { return s }
                if let i = params[k] as? Int { return "\(i)" }
                if let b = params[k] as? Bool { return b ? "true" : "false" }
                return nil
            }
            return vals.isEmpty ? "." : vals.joined(separator: "|||")
        }
    }

    static func serializeToolTag(name: String, argumentsDict: [String: Any]?, rawArguments: String = "") -> String {
        let normName = canonicalToolName(name)
        let arg: String
        if let argumentsDict, !argumentsDict.isEmpty {
            arg = serializeToolCallArguments(toolName: normName, params: argumentsDict)
        } else if !rawArguments.isEmpty,
                  let data = rawArguments.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            arg = serializeToolCallArguments(toolName: normName, params: parsed)
        } else {
            let trimmed = rawArguments.trimmingCharacters(in: .whitespacesAndNewlines)
            arg = trimmed.isEmpty ? "." : trimmed
        }
        return "<tool name=\"\(normName)\">\(arg)</tool>"
    }

    static func extractToolCalls(from text: String) -> [ParsedToolCall] {
        var found: [(offset: String.Index, call: ParsedToolCall)] = []
        let protected = codeProtectedRanges(in: text)
        let placeholders: Set<String> = [
            "parametre", "detaylı_görev_metni", "AjanAdı|||detaylı_görev_metni", "görev",
            "AjanAdı|||Ünvan|||Emoji|||modelId|||ÖzelSistemPromptu|||sıcaklık",
            "AjanAdı|||Ünvan|||Emoji|||modelId|||ÖzelSistemPromptu|||0.25",
            "ŞablonAdı|||Ünvan|||SistemPromptu[|||Emoji]",
            "Hedef|||Görev 1 [@Atanan]; Görev 2 [@Atanan]; ...",
            "GörevNo_veya_Başlık|||in_progress|done|blocked|||kısa_not",
            "AjanAdı|||GörevBaşlığı_veya_No|||detaylı_görev",
            "AjanAdı|||sebep", "yol/dosya.swift|||tam_içerik", "yol/dosya.swift|||eski|||yeni",
            "yol/dosya.swift|||eski1|||yeni1|||eski2|||yeni2",
            "aranacakMetin", "aranacakMetin|||Sources", "zsh_komutu", "bağımlılık sorusu",
            "güncelleme_özeti", "sebep", "dosya/yol", "/yol/dosya.swift", "/yol veya .",
            "yol/dosya.swift", "*.swift", "*Engine*|||Sources",
            "https://...", "@e1_veya_seçici", "@e1_veya_seçici|||metin[|||submit]",
            "@e1_veya_seçici|||seçenek", "down|up|top|bottom", "saniye_veya_seçici",
            "etiket", "js_kodu", "Kullanıcı girişi veya onay sebebi",
            "slug|||TOOL_VEYA_METHOD_PATH[|||json_arg]",
            "slug|||Ad|||rest|mcp_http|mcp_stdio|||endpoint_veya_komut|||açıklama[|||authHeaderOrEnv]",
            "sorgu[|||skill|mcp|connector|all]", "owner/repo", "owner/repo[|||slug]",
            "slug|||Ad|||Açıklama|||SKILL_govdesi"
        ]

        func isProtected(_ index: String.Index) -> Range<String.Index>? {
            protected.first(where: { $0.contains(index) })
        }

        // 1. Canonical <tool name="...">arg</tool> (including DSML-closed variant)
        var searchStart = text.startIndex
        while searchStart < text.endIndex {
            let dbl = text.range(of: "<tool name=\"", range: searchStart..<text.endIndex)
            let sgl = text.range(of: "<tool name='", range: searchStart..<text.endIndex)
            let s: Range<String.Index>
            let quoteChar: String
            switch (dbl, sgl) {
            case let (d?, sg?):
                if d.lowerBound <= sg.lowerBound { s = d; quoteChar = "\">" } else { s = sg; quoteChar = "'>" }
            case let (d?, nil): s = d; quoteChar = "\">"
            case let (nil, sg?): s = sg; quoteChar = "'>"
            case (nil, nil): searchStart = text.endIndex; continue
            }

            if let fence = isProtected(s.lowerBound) {
                searchStart = fence.upperBound
                continue
            }
            guard let q = text.range(of: quoteChar, range: s.upperBound..<text.endIndex) else {
                searchStart = s.upperBound
                continue
            }
            let rawAttrName = String(text[s.upperBound..<q.lowerBound])
            let quoteSymbol = String(quoteChar.prefix(1))
            if rawAttrName.contains("\n") || rawAttrName.contains("<") || rawAttrName.contains(quoteSymbol) {
                searchStart = s.upperBound
                continue
            }
            let endTool = text.range(of: "</tool>", range: q.upperBound..<text.endIndex)
            let endDSML = text.range(of: "</｜DSML｜", range: q.upperBound..<text.endIndex)
            let closeRange: Range<String.Index>? = {
                if let et = endTool, let ed = endDSML { return et.lowerBound <= ed.lowerBound ? et : ed }
                return endTool ?? endDSML
            }()
            guard let e = closeRange else {
                searchStart = q.upperBound
                continue
            }

            var nextPos = e.upperBound
            if text[e.lowerBound...].hasPrefix("</｜DSML｜"),
               let gt = text.range(of: ">", range: e.upperBound..<text.endIndex) {
                nextPos = gt.upperBound
            }
            let name = canonicalToolName(String(text[s.upperBound..<q.lowerBound]))
            let arg = String(text[q.upperBound..<e.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            searchStart = nextPos
            if !placeholders.contains(arg) && !name.isEmpty {
                found.append((s.lowerBound, ParsedToolCall(name: name, argument: arg)))
            }
        }

        // 2. Model pipe tokens: <|tool|>name<|/tool|> or <|tool|>name|||arg<|/tool|>
        searchStart = text.startIndex
        while searchStart < text.endIndex, let openPipe = text.range(of: "<|tool|>", range: searchStart..<text.endIndex) {
            if let fence = isProtected(openPipe.lowerBound) {
                searchStart = fence.upperBound
                continue
            }
            guard let closePipe = text.range(of: "<|/tool|>", range: openPipe.upperBound..<text.endIndex) else {
                searchStart = openPipe.upperBound
                continue
            }
            let body = String(text[openPipe.upperBound..<closePipe.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            searchStart = closePipe.upperBound
            if !body.isEmpty {
                let parts = body.components(separatedBy: "|||")
                let name = canonicalToolName(parts[0])
                let arg = parts.count > 1 ? parts.dropFirst().joined(separator: "|||").trimmingCharacters(in: .whitespacesAndNewlines) : "."
                if !name.isEmpty && !placeholders.contains(arg) {
                    found.append((openPipe.lowerBound, ParsedToolCall(name: name, argument: arg)))
                }
            }
        }

        // 3. DeepSeek DSML / XML invoke blocks: <｜DSML｜invoke name="...">...</｜DSML｜invoke> or <invoke name="...">...</invoke>
        for (openPrefix, closeTag, paramOpenPrefix, paramCloseTag) in [
            ("<｜DSML｜invoke ", "</｜DSML｜invoke>", "<｜DSML｜parameter ", "</｜DSML｜parameter>"),
            ("<invoke ", "</invoke>", "<parameter ", "</parameter>")
        ] {
            searchStart = text.startIndex
            while searchStart < text.endIndex, let openInv = text.range(of: openPrefix, range: searchStart..<text.endIndex) {
                if let fence = isProtected(openInv.lowerBound) {
                    searchStart = fence.upperBound
                    continue
                }
                guard let gt = text.range(of: ">", range: openInv.upperBound..<text.endIndex),
                      let closeInv = text.range(of: closeTag, range: gt.upperBound..<text.endIndex) else {
                    searchStart = openInv.upperBound
                    continue
                }
                let attrs = String(text[openInv.upperBound..<gt.lowerBound])
                let inner = String(text[gt.upperBound..<closeInv.lowerBound])
                searchStart = closeInv.upperBound

                guard let rawName = OfficeEngine.extractAttr("name", from: attrs), !rawName.isEmpty else { continue }
                let normName = canonicalToolName(rawName)
                var paramDict: [String: Any] = [:]
                var pCursor = inner.startIndex
                while pCursor < inner.endIndex, let po = inner.range(of: paramOpenPrefix, range: pCursor..<inner.endIndex) {
                    guard let pgt = inner.range(of: ">", range: po.upperBound..<inner.endIndex),
                          let pc = inner.range(of: paramCloseTag, range: pgt.upperBound..<inner.endIndex) else { break }
                    let pAttrs = String(inner[po.upperBound..<pgt.lowerBound])
                    let pVal = String(inner[pgt.upperBound..<pc.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let pName = OfficeEngine.extractAttr("name", from: pAttrs) {
                        paramDict[pName] = pVal
                    }
                    pCursor = pc.upperBound
                }
                let arg = paramDict.isEmpty
                    ? inner.trimmingCharacters(in: .whitespacesAndNewlines)
                    : serializeToolCallArguments(toolName: normName, params: paramDict)
                let cleanArg = arg.isEmpty ? "." : arg
                if !placeholders.contains(cleanArg) {
                    found.append((openInv.lowerBound, ParsedToolCall(name: normName, argument: cleanArg)))
                }
            }
        }

        // 4. Hermes / Qwen JSON wrapper: <tool_call>{"name": "...", "arguments": {...}}</tool_call>
        searchStart = text.startIndex
        while searchStart < text.endIndex, let openTC = text.range(of: "<tool_call>", range: searchStart..<text.endIndex) {
            if let fence = isProtected(openTC.lowerBound) {
                searchStart = fence.upperBound
                continue
            }
            guard let closeTC = text.range(of: "</tool_call>", range: openTC.upperBound..<text.endIndex) else {
                searchStart = openTC.upperBound
                continue
            }
            let rawJSON = String(text[openTC.upperBound..<closeTC.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            searchStart = closeTC.upperBound
            if let data = rawJSON.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rawName = obj["name"] as? String {
                let normName = canonicalToolName(rawName)
                let argsObj = (obj["arguments"] as? [String: Any]) ?? (obj["parameters"] as? [String: Any]) ?? [:]
                let rawArgStr = (obj["arguments"] as? String) ?? ""
                let arg: String
                if !argsObj.isEmpty {
                    arg = serializeToolCallArguments(toolName: normName, params: argsObj)
                } else if !rawArgStr.isEmpty {
                    if let d2 = rawArgStr.data(using: .utf8), let p2 = try? JSONSerialization.jsonObject(with: d2) as? [String: Any] {
                        arg = serializeToolCallArguments(toolName: normName, params: p2)
                    } else {
                        arg = rawArgStr
                    }
                } else {
                    arg = "."
                }
                if !normName.isEmpty && !placeholders.contains(arg) {
                    found.append((openTC.lowerBound, ParsedToolCall(name: normName, argument: arg)))
                }
            }
        }

        // 5. XML <patch path="..."><old>...</old><new>...</new></patch>
        searchStart = text.startIndex
        while searchStart < text.endIndex, let openPatch = text.range(of: "<patch ", range: searchStart..<text.endIndex) {
            if let fence = isProtected(openPatch.lowerBound) {
                searchStart = fence.upperBound
                continue
            }
            guard let gt = text.range(of: ">", range: openPatch.upperBound..<text.endIndex),
                  let closePatch = text.range(of: "</patch>", range: gt.upperBound..<text.endIndex) else {
                searchStart = openPatch.upperBound
                continue
            }
            let attrs = String(text[openPatch.upperBound..<gt.lowerBound])
            let body = String(text[gt.upperBound..<closePatch.lowerBound])
            searchStart = closePatch.upperBound
            if let pPath = OfficeEngine.extractAttr("path", from: attrs),
               !pPath.isEmpty,
               let oldOpen = body.range(of: "<old>"),
               let oldClose = body.range(of: "</old>", range: oldOpen.upperBound..<body.endIndex),
               let newOpen = body.range(of: "<new>", range: oldClose.upperBound..<body.endIndex),
               let newClose = body.range(of: "</new>", range: newOpen.upperBound..<body.endIndex) {
                let oldText = String(body[oldOpen.upperBound..<oldClose.lowerBound])
                let newText = String(body[newOpen.upperBound..<newClose.lowerBound])
                let combinedArg = "\(pPath)|||\(oldText)|||\(newText)"
                if !placeholders.contains(combinedArg) {
                    found.append((openPatch.lowerBound, ParsedToolCall(name: "patch_file", argument: combinedArg)))
                }
            }
        }

        found.sort { $0.offset < $1.offset }
        return Array(found.prefix(12).map(\.call))
    }

    /// Removes completed `<tool ...>`, `<|tool|>`, `<tool_call>`, `<｜DSML｜...>`, and `<invoke ...>` blocks outside protected code spans.
    static func stripToolTags(from raw: String, stripTrailingIncomplete: Bool = false) -> String {
        let protected = codeProtectedRanges(in: raw)
        var placeholders: [(token: String, original: String)] = []
        var working = raw
        if !protected.isEmpty {
            var rebuilt = ""
            var cursor = raw.startIndex
            for (idx, r) in protected.enumerated() {
                if r.lowerBound > cursor {
                    rebuilt += String(raw[cursor..<r.lowerBound])
                }
                let spanStart = max(cursor, r.lowerBound)
                guard spanStart <= r.upperBound else { continue }
                let token = "__CLAW_CODE_SPAN_\(idx)__"
                placeholders.append((token, String(raw[spanStart..<r.upperBound])))
                rebuilt += token
                cursor = r.upperBound
            }
            if cursor < raw.endIndex {
                rebuilt += String(raw[cursor..<raw.endIndex])
            }
            working = rebuilt
        }

        var cleaned = working

        // 1. <tool name="...">...</tool> or </｜DSML｜...>
        while let s = cleaned.range(of: "<tool name=\"") ?? cleaned.range(of: "<tool name='") {
            let endTool = cleaned.range(of: "</tool>", range: s.upperBound..<cleaned.endIndex)
            let endDSML = cleaned.range(of: "</｜DSML｜", range: s.upperBound..<cleaned.endIndex)
            if let et = endTool, let ed = endDSML {
                let firstEnd = et.lowerBound <= ed.lowerBound
                    ? et.upperBound
                    : (cleaned.range(of: ">", range: ed.upperBound..<cleaned.endIndex)?.upperBound ?? ed.upperBound)
                cleaned.removeSubrange(s.lowerBound..<firstEnd)
            } else if let et = endTool {
                cleaned.removeSubrange(s.lowerBound..<et.upperBound)
            } else if let ed = endDSML {
                let endLine = cleaned.range(of: ">", range: ed.upperBound..<cleaned.endIndex)?.upperBound ?? ed.upperBound
                cleaned.removeSubrange(s.lowerBound..<endLine)
            } else {
                break
            }
        }

        // 2. <|tool|>...<|/tool|>
        while let s = cleaned.range(of: "<|tool|>"),
              let e = cleaned.range(of: "<|/tool|>", range: s.upperBound..<cleaned.endIndex) {
            cleaned.removeSubrange(s.lowerBound..<e.upperBound)
        }

        // 3. <tool_call>...</tool_call>
        while let s = cleaned.range(of: "<tool_call>"),
              let e = cleaned.range(of: "</tool_call>", range: s.upperBound..<cleaned.endIndex) {
            cleaned.removeSubrange(s.lowerBound..<e.upperBound)
        }

        // 4. <｜DSML｜function_calls>...</｜DSML｜function_calls>, <｜DSML｜invoke ...>...</｜DSML｜invoke>, <invoke ...>...</invoke>
        for (openTag, closeTag) in [
            ("<｜DSML｜function_calls", "</｜DSML｜function_calls>"),
            ("<｜DSML｜invoke ", "</｜DSML｜invoke>"),
            ("<invoke ", "</invoke>"),
            ("<patch ", "</patch>")
        ] {
            while let s = cleaned.range(of: openTag),
                  let e = cleaned.range(of: closeTag, range: s.upperBound..<cleaned.endIndex) {
                cleaned.removeSubrange(s.lowerBound..<e.upperBound)
            }
        }

        // 5. Stray/orphan DSML or closing tool tags outside protected code spans
        cleaned = cleaned.replacingOccurrences(
            of: #"</?｜DSML｜[^>]*>"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"</(?:tool|tool_call|invoke|patch)>|<\|/tool\|>"#,
            with: "",
            options: .regularExpression
        )

        if stripTrailingIncomplete {
            for pattern in [
                #"<tool(?:\s|>|$)"#,
                #"<\|tool\|"#,
                #"<tool_call(?:\s|>|$)"#,
                #"<｜DSML｜"#,
                #"<invoke\s"#,
                #"<patch\s"#
            ] {
                if let openPartial = cleaned.range(of: pattern, options: [.regularExpression, .backwards]) {
                    cleaned.removeSubrange(openPartial.lowerBound..<cleaned.endIndex)
                }
            }
        }
        for pair in placeholders {
            cleaned = cleaned.replacingOccurrences(of: pair.token, with: pair.original)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects unclosed opening tool tags or stray closing tool tags outside markdown code spans.
    static func hasMalformedOrIncompleteToolTag(in text: String) -> Bool {
        let protected = codeProtectedRanges(in: text)
        var working = ""
        var cursor = text.startIndex
        for r in protected {
            if r.lowerBound > cursor {
                working += String(text[cursor..<r.lowerBound])
            }
            cursor = max(cursor, r.upperBound)
        }
        if cursor < text.endIndex {
            working += String(text[cursor..<text.endIndex])
        }
        let patterns = [
            #"</(?:tool|tool_call|invoke|patch)>|<\|/tool\|>"#,
            #"<tool(?:\s|>|$)"#,
            #"<\|tool\|"#,
            #"<tool_call(?:\s|>|$)"#,
            #"<｜DSML｜"#,
            #"<invoke\s"#,
            #"<patch\s"#
        ]
        return patterns.contains { working.range(of: $0, options: .regularExpression) != nil }
    }

    static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func gitStatusSummary(workspacePath: String) async -> (branch: String, dirtyCount: Int)? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard !workspacePath.isEmpty,
              fm.fileExists(atPath: workspacePath, isDirectory: &isDir),
              isDir.boolValue,
              fm.fileExists(atPath: URL(fileURLWithPath: workspacePath).appendingPathComponent(".git").path) else {
            return nil
        }
        let res = await runCommand("git status --porcelain --branch", workspacePath: workspacePath, wrapWithRTK: false, timeoutSeconds: 4.0)
        guard res.succeeded else { return nil }
        let lines = res.output.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let first = lines.first else { return nil }
        var branch = "HEAD"
        if first.hasPrefix("## ") {
            let body = String(first.dropFirst(3))
            branch = body.components(separatedBy: "...").first?.trimmingCharacters(in: .whitespaces) ?? "HEAD"
        }
        let dirty = max(0, lines.count - 1)
        return (branch, dirty)
    }

    static func detectBuildCommand(workspacePath: String, customOverride: String) -> String? {
        ProjectBuildProfile.resolvePlan(workspacePath: workspacePath, customOverride: customOverride).buildCommand
    }

    static func detectTestCommand(workspacePath: String, customOverride: String) -> String? {
        let trimmed = customOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return ProjectBuildProfile.resolvePlan(workspacePath: workspacePath, customOverride: "").testCommand
    }

    /// Combines the project build command with targeted Python checks when `.py` files were edited.
    static func combinedVerifyCommand(baseCommand: String?, editedPaths: [String], workspacePath: String) -> String? {
        let pyEdits = editedPaths.filter { $0.lowercased().hasSuffix(".py") }
        let fm = FileManager.default
        let venvPy = URL(fileURLWithPath: workspacePath).appendingPathComponent("swarms-runtime/.venv/bin/python").path
        let swarmTests = URL(fileURLWithPath: workspacePath).appendingPathComponent("swarms-runtime/test_swarms_bridge.py").path

        var pyVerifyCmd: String? = nil
        if !pyEdits.isEmpty {
            let touchesSwarms = pyEdits.contains { $0.contains("swarms") }
            if touchesSwarms && fm.isExecutableFile(atPath: venvPy) && fm.fileExists(atPath: swarmTests) {
                pyVerifyCmd = "\(shellSingleQuoted(venvPy)) -m unittest discover -s swarms-runtime -p \"test_*.py\" -v"
            } else {
                let existingPy = pyEdits.compactMap { rel -> String? in
                    guard let url = resolveSafeURL(rel, workspacePath: workspacePath),
                          fm.fileExists(atPath: url.path) else { return nil }
                    return shellSingleQuoted(url.path)
                }
                if !existingPy.isEmpty {
                    let pyBin = fm.isExecutableFile(atPath: venvPy) ? shellSingleQuoted(venvPy) : "python3"
                    pyVerifyCmd = "\(pyBin) -m py_compile \(existingPy.joined(separator: " "))"
                }
            }
        }

        switch (baseCommand, pyVerifyCmd) {
        case (.some(let base), .some(let py)):
            let low = base.lowercased()
            if low.contains("pytest") || low.contains("unittest") || low.contains("py_compile") {
                return base
            }
            return "\(base) && \(py)"
        case (.some(let base), .none):
            return base
        case (.none, .some(let py)):
            return py
        case (.none, .none):
            return nil
        }
    }

    static func extendedEnvPath() -> String {
        let base = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return (["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.cargo/bin", home + "/.openclaw/bin", base]).joined(separator: ":")
    }

    static func detectInstalledTools() async -> CLIToolStatus {
        await Task.detached(priority: .utility) {
            var st = CLIToolStatus()
            st.rtkPath = which("rtk")
            st.rtkInstalled = !st.rtkPath.isEmpty
            st.graphifyPath = which("graphify")
            st.graphifyInstalled = !st.graphifyPath.isEmpty
            st.openClawInstalled = !which("openclaw").isEmpty
            st.repomixInstalled = !which("repomix").isEmpty
            st.brewInstalled = !which("brew").isEmpty
            st.uvInstalled = !which("uv").isEmpty

            if let url = URL(string: "http://127.0.0.1:18789/health") {
                var req = URLRequest(url: url)
                req.timeoutInterval = 1.0
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...499).contains(http.statusCode) {
                    st.openClawGatewayOnline = true
                }
            }
            return st
        }.value
    }

    static func which(_ binary: String) -> String {
        let fm = FileManager.default
        if binary.hasPrefix("/") {
            return fm.isExecutableFile(atPath: binary) ? binary : ""
        }
        for dir in extendedEnvPath().split(separator: ":") {
            let candidate = String(dir) + "/" + binary
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return ""
    }

    static func killProcessTree(pid: pid_t) {
        guard pid > 1 else { return }
        let ownPgid = getpgrp()
        let childPgid = getpgid(pid)
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-TERM", "-P", "\(pid)"]
        pkill.standardInput = FileHandle.nullDevice
        pkill.standardOutput = FileHandle.nullDevice
        pkill.standardError = FileHandle.nullDevice
        try? pkill.run()
        pkill.waitUntilExit()
        if childPgid > 1 && childPgid == pid && childPgid != ownPgid {
            kill(-childPgid, SIGTERM)
        }
        kill(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
            // Only send SIGKILL if the process is still alive (prevents signaling a reused PID)
            guard kill(pid, 0) == 0 else { return }
            let pkillForce = Process()
            pkillForce.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            pkillForce.arguments = ["-KILL", "-P", "\(pid)"]
            pkillForce.standardInput = FileHandle.nullDevice
            pkillForce.standardOutput = FileHandle.nullDevice
            pkillForce.standardError = FileHandle.nullDevice
            try? pkillForce.run()
            pkillForce.waitUntilExit()
            if childPgid > 1 && childPgid == pid && childPgid != ownPgid {
                kill(-childPgid, SIGKILL)
            }
            kill(pid, SIGKILL)
        }
    }

    /// Files that hold credentials or local app secrets. `read_file` already refuses them;
    /// `search_code` must skip them too, or a broad pattern would print their contents.
    static let searchProtectedFileNames: [String] = [
        ".secrets.key", ".secrets.vault", ".auth-token",
        "mac-control.token", "config-journal-fingerprint.key",
        "config-v4.json", "openclaw.json", "device.json", "device-auth.json",
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
        ".netrc", ".git-credentials"
    ]
    static let searchProtectedDirNames: [String] = [".ssh", ".gnupg", ".aws", ".kube"]

    /// Removes `path:line:` hits whose path is a protected file or lies in a protected folder.
    static func dropProtectedSearchHits(_ output: String) -> String {
        let fileNames = Set(searchProtectedFileNames)
        let dirNames = Set(searchProtectedDirNames)
        let hitPattern = try? NSRegularExpression(pattern: #"^(.+?):\d+:"#)
        let kept = output.components(separatedBy: "\n").filter { line in
            let range = NSRange(line.startIndex..., in: line)
            guard let match = hitPattern?.firstMatch(in: line, range: range),
                  let pathRange = Range(match.range(at: 1), in: line) else {
                return true
            }
            let components = line[pathRange].split(separator: "/").map { String($0).lowercased() }
            guard let last = components.last else { return true }
            if fileNames.contains(last) { return false }
            return !components.dropLast().contains(where: { dirNames.contains($0) })
        }
        return kept.joined(separator: "\n")
    }

    static func isBlockedShellCommand(_ command: String) -> Bool {
        let collapsed = command
            .lowercased()
            .replacingOccurrences(of: #"\\([a-z0-9/_.-])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "/usr/bin/env ", with: "env ")
            .replacingOccurrences(of: "/bin/rm", with: "rm")
            .replacingOccurrences(of: "/bin/unlink", with: "unlink")
            .replacingOccurrences(of: "/bin/rmdir", with: "rmdir")
            .replacingOccurrences(of: "/usr/bin/sudo", with: "sudo")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let blocked = [
            "rm -rf /", "rm -fr /", "rm -rf ~", "rm -fr ~",
            "rm -rf /*", "rm -fr /*", ":(){", "sudo ", "pkexec ", "doas ",
            "env sudo", "command sudo", "chmod 777", "chmod -r 777",
            "with administrator privileges",
            "security dump-keychain", "security find-generic-password",
            "security find-internet-password", "security unlock-keychain",
            "security export",
            ".secrets.key", ".secrets.vault", ".auth-token",
            "mac-control.token", "config-journal-fingerprint.key",
            "openclaw.json", "device-auth.json", "device.json",
            "spctl --master-disable", "csrutil ", "nvram ",
            "mkfs", "dd if=", "shutdown", "reboot", "diskutil erase"
        ]
        if blocked.contains(where: { collapsed.contains($0) }) {
            return true
        }
        let regexBlocked = [
            #"(?:curl|wget)\s+[^|\n]+\|\s*(?:ba|z)?sh\b"#,
            #"(?:ba|z)?sh\s+<\(\s*(?:curl|wget)"#,
            #"base64\s+(?:-d|--decode)[^\n]*\|\s*(?:ba|z)?sh\b"#,
            // Workspace-destructive deletion / wipe protection (never erase project sources or data via shell)
            #"(?:^|[;&|\n]\s*)(?:command\s+|env\s+)?rm\s+(?:-[a-z]*[rf][a-z]*\s+)+(?:\.{1,2}/?\*?(?:\s|$)|\*|\.?/?"?(?:sources|tests|data|assets|templates|swarms-runtime|package\.swift|project\.yml)\b|[^\n]*\.(?:swift|py|sqlite|db)\b)"#,
            #"(?:^|[;&|\n]\s*)(?:command\s+|env\s+)?(?:rm|unlink|rmdir)\s+[^\n]*(?:\b(?:sources|tests|data|package\.swift|project\.yml)\b|\.(?:swift|py|sqlite)\b)"#,
            // Recursive wipe of filesystem root or home, regardless of flag order/spelling (`rm -r -f /`, `rm --recursive --force ~`, `rm -rf "$HOME"`)
            #"(?:^|[;&|\n(]\s*)(?:command\s+|env\s+)?rm\s+(?:[^;&|\n]*\s)?["']?(?:/\*?|~/?|\$\{?home\}?/?)["']?(?=\s|$|[;&|)])"#,
            #"\bfind\b[^\n]*\s-(?:delete|exec|execdir|ok|okdir)\b"#,
            #"\bxargs\s+(?:/bin/|command\s+)?(?:rm|unlink)\b"#,
            #"\bgit\s+(?:reset\s+--hard|clean\s+-[a-z]*[fd]|checkout\s+--\s+\.|restore\s+(?:--staged\s+)?\.)"#,
            #"\btruncate\s+-s\s*0\b"#
        ]
        return regexBlocked.contains { collapsed.range(of: $0, options: .regularExpression) != nil }
    }

    private static func trimIncompleteUTF8Tail(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var end = data.count
        var contCount = 0
        while end > 0 && (data[end - 1] & 0xC0) == 0x80 && contCount < 3 {
            end -= 1
            contCount += 1
        }
        guard end > 0 else { return data }
        let lead = data[end - 1]
        let expectedLen: Int
        if lead < 0x80 {
            expectedLen = 1
        } else if (lead & 0xE0) == 0xC0 {
            expectedLen = 2
        } else if (lead & 0xF0) == 0xE0 {
            expectedLen = 3
        } else if (lead & 0xF8) == 0xF0 {
            expectedLen = 4
        } else {
            return Data(data.prefix(end - 1))
        }
        let haveLen = data.count - (end - 1)
        if haveLen < expectedLen {
            return Data(data.prefix(end - 1))
        }
        return data
    }

    static func readBoundedPipeData(from handle: FileHandle, maxBytes: Int = 262_144) -> (data: Data, truncated: Bool) {
        var collected = Data()
        var truncated = false
        while true {
            let chunk = (try? handle.read(upToCount: 32_768)) ?? Data()
            if chunk.isEmpty { break }
            if collected.count < maxBytes {
                let remaining = maxBytes - collected.count
                if chunk.count <= remaining {
                    collected.append(chunk)
                } else {
                    collected.append(chunk.prefix(remaining))
                    truncated = true
                }
            } else {
                truncated = true
            }
        }
        if truncated {
            collected = trimIncompleteUTF8Tail(collected)
        }
        return (collected, truncated)
    }

    static func runCommand(_ command: String, workspacePath: String, wrapWithRTK: Bool = false, timeoutSeconds: TimeInterval? = nil) async -> LocalToolResult {
        let lower = command.lowercased()
        if isBlockedShellCommand(command) {
            return LocalToolResult(toolName: "shell", commandUsed: command, usedRTK: false, output: "Güvenlik politikası gereği engellendi: \(command)", succeeded: false, editRecord: nil)
        }

        let isLongRunning = lower.contains("swift build")
            || lower.contains("swift test")
            || lower.contains("xcodebuild")
            || lower.contains("build_app.sh")
            || lower.contains("graphify")
            || lower.contains("npm run")
            || lower.contains("npm test")
            || lower.contains("pnpm test")
            || lower.contains("pytest")
            || lower.contains("unittest")
            || lower.contains("cargo ")
            || lower.contains("-batchmode")
            || lower.contains("unity.app/contents/macos/unity")
        let isUnityCommand = lower.contains("-batchmode") || lower.contains("unity.app/contents/macos/unity")
        let effectiveTimeout = timeoutSeconds ?? (isLongRunning ? 180.0 : 45.0)

        let rtkBin = which("rtk")
        let rtkCommands: Set<String> = ["git", "ls", "cat", "grep", "rg", "find", "cargo", "npm", "pnpm", "pytest", "swift", "docker", "gh", "go", "ruff", "mypy", "tsc", "eslint", "vitest", "playwright", "diff", "wc", "tree", "xcodebuild"]
        let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstToken = trimmedCmd.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let isSimpleCommand = !trimmedCmd.isEmpty && !trimmedCmd.contains(where: { ";|&><$\n`".contains($0) })
        let shouldWrap = wrapWithRTK && !isUnityCommand && !rtkBin.isEmpty && firstToken != "rtk" && rtkCommands.contains(firstToken) && isSimpleCommand
        let finalCmd = shouldWrap ? "rtk \(trimmedCmd)" : command

        let fm = FileManager.default
        let trimmedWS = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        var isDir: ObjCBool = false
        let cwd: String
        if trimmedWS.isEmpty {
            cwd = fm.homeDirectoryForCurrentUser.path
        } else if fm.fileExists(atPath: trimmedWS, isDirectory: &isDir), isDir.boolValue {
            cwd = trimmedWS
        } else {
            return LocalToolResult(toolName: "shell", commandUsed: finalCmd, usedRTK: shouldWrap, output: "Çalışma klasörü bulunamadı: \(trimmedWS)", succeeded: false, editRecord: nil)
        }

        final class ProcBox: @unchecked Sendable {
            private let lock = NSLock()
            private var proc: Process?
            func set(_ p: Process) { lock.lock(); proc = p; lock.unlock() }
            func terminateTree() {
                lock.lock()
                let p = proc
                lock.unlock()
                guard let p, p.isRunning else { return }
                PowerShellTools.killProcessTree(pid: p.processIdentifier)
            }
        }

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = false
            var value: Bool {
                get { lock.lock(); defer { lock.unlock() }; return _value }
                set { lock.lock(); _value = newValue; lock.unlock() }
            }
            func compareAndSetTrue() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if _value { return false }
                _value = true
                return true
            }
        }

        let procBox = ProcBox()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", finalCmd]
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        p.standardInput = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("CLAWOFFICE_") {
            env.removeValue(forKey: k)
        }
        env["PATH"] = extendedEnvPath()
        // Unity 6 Bee/Stevedore requires XDG_CACHE_HOME when launched from non-login GUI/sandbox environments.
        if (env["XDG_CACHE_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            let xdgCache = fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache").path
            try? fm.createDirectory(atPath: xdgCache, withIntermediateDirectories: true)
            env["XDG_CACHE_HOME"] = xdgCache
        }
        p.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        let timedOutBox = FlagBox()
        let exitOnce = FlagBox()

        do {
            let (exitCode, outResult, errResult) = try await withTaskCancellationHandler { () async throws -> (Int32, (data: Data, truncated: Bool), (data: Data, truncated: Bool)) in
                try Task.checkCancellation()
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                let timerResumed = FlagBox()
                timer.schedule(deadline: .now() + effectiveTimeout)
                timer.setEventHandler {
                    timedOutBox.value = true
                    procBox.terminateTree()
                }
                defer {
                    if !timerResumed.value {
                        timer.resume()
                    }
                    timer.cancel()
                }

                let outTask = Task.detached(priority: .userInitiated) {
                    readBoundedPipeData(from: outPipe.fileHandleForReading)
                }
                let errTask = Task.detached(priority: .userInitiated) {
                    readBoundedPipeData(from: errPipe.fileHandleForReading, maxBytes: 65_536)
                }

                let status: Int32 = try await withCheckedThrowingContinuation { cont in
                    p.terminationHandler = { finished in
                        if exitOnce.compareAndSetTrue() {
                            cont.resume(returning: finished.terminationStatus)
                        }
                    }
                    do {
                        try p.run()
                        procBox.set(p)
                        if timerResumed.compareAndSetTrue() {
                            timer.resume()
                        }
                        if Task.isCancelled {
                            procBox.terminateTree()
                        }
                    } catch {
                        p.terminationHandler = nil
                        try? outPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForWriting.close()
                        if exitOnce.compareAndSetTrue() {
                            cont.resume(throwing: error)
                        }
                    }
                }

                let outRes = await outTask.value
                let errRes = await errTask.value
                try? outPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForReading.close()
                return (status, outRes, errRes)
            } onCancel: {
                procBox.terminateTree()
            }

            if Task.isCancelled {
                return LocalToolResult(toolName: "shell", commandUsed: finalCmd, usedRTK: shouldWrap, output: "⏹️ Komut iptal edildi.", succeeded: false, editRecord: nil)
            }

            let stdout = String(decoding: outResult.data, as: UTF8.self) + (outResult.truncated ? "\n... [stdout 256KB sınırına ulaştı]" : "")
            let stderr = String(decoding: errResult.data, as: UTF8.self) + (errResult.truncated ? "\n... [stderr 64KB sınırına ulaştı]" : "")
            let joined = [stdout, stderr.isEmpty ? "" : "[stderr]\n\(stderr)"].filter { !$0.isEmpty }.joined(separator: "\n")
            let clipped = joined.count > 10000 ? String(joined.prefix(10000)) + "\n... [kısaltıldı]" : joined

            if timedOutBox.value {
                let msg = "⏱️ Komut \(Int(effectiveTimeout)) sn zaman aşımına uğradı.\n\(clipped)"
                return LocalToolResult(toolName: "shell", commandUsed: finalCmd, usedRTK: shouldWrap, output: msg, succeeded: false, editRecord: nil)
            }
            return LocalToolResult(
                toolName: "shell",
                commandUsed: finalCmd,
                usedRTK: shouldWrap,
                output: clipped.isEmpty ? "(Çıktı yok · exit \(exitCode))" : clipped,
                succeeded: exitCode == 0,
                editRecord: nil
            )
        } catch is CancellationError {
            return LocalToolResult(toolName: "shell", commandUsed: finalCmd, usedRTK: shouldWrap, output: "⏹️ Komut iptal edildi.", succeeded: false, editRecord: nil)
        } catch {
            return LocalToolResult(toolName: "shell", commandUsed: finalCmd, usedRTK: shouldWrap, output: "Başlatılamadı: \(error.localizedDescription)", succeeded: false, editRecord: nil)
        }
    }

    private static func canonicalURL(for rawURL: URL) -> URL {
        let fm = FileManager.default
        // Walk components resolving symlinks BEFORE collapsing `..` so symlink/../escape cannot mask traversal.
        var current = URL(fileURLWithPath: "/")
        for comp in rawURL.pathComponents {
            if comp == "/" || comp == "." || comp.isEmpty { continue }
            if comp == ".." {
                if current.path != "/" {
                    current = current.deletingLastPathComponent()
                }
            } else {
                current = current.appendingPathComponent(comp, isDirectory: false)
                if fm.fileExists(atPath: current.path) {
                    current = current.resolvingSymlinksInPath()
                }
            }
        }
        return current.standardizedFileURL
    }

    private static func isPath(_ candidate: String, insideRoot root: String) -> Bool {
        let normCandidate = candidate.lowercased()
        let normRoot = root.lowercased()
        return normCandidate == normRoot || normCandidate.hasPrefix(normRoot.hasSuffix("/") ? normRoot : normRoot + "/")
    }

    static func resolveSafeURL(_ pathString: String, workspacePath: String, additionalAllowedRoots: [String] = [], forWrite: Bool = false) -> URL? {
        let cleanWS = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanWS.isEmpty else { return nil }

        var clean = pathString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.contains("\0") else { return nil }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if clean == "~" {
            clean = home
        } else if clean.hasPrefix("~/") {
            clean = home + String(clean.dropFirst())
        } else if clean.hasPrefix("~") {
            // Reject `~otheruser` style paths
            return nil
        }

        let wsURL = canonicalURL(for: URL(fileURLWithPath: cleanWS))
        let isExplicitAbsoluteOrHome = clean.hasPrefix("/") || clean.hasPrefix("~")
        let rawTarget: URL
        if clean.hasPrefix("/") {
            rawTarget = URL(fileURLWithPath: clean)
        } else {
            rawTarget = (clean.isEmpty || clean == ".") ? wsURL : wsURL.appendingPathComponent(clean)
        }
        let target = canonicalURL(for: rawTarget)

        // Relative paths must never escape the workspace root via `..` traversal or outward symlinks.
        if !isExplicitAbsoluteOrHome && !isPath(target.path, insideRoot: wsURL.path) {
            return nil
        }

        // Block case-insensitive `.git` segments and critical macOS system directories
        if target.pathComponents.contains(where: { $0.lowercased() == ".git" }) {
            return nil
        }
        let lowerPath = target.path.lowercased()
        let lowerFileName = target.lastPathComponent.lowercased()
        let blockedFileNames: Set<String> = [
            ".secrets.key", ".secrets.vault", ".auth-token",
            "mac-control.token", "config-journal-fingerprint.key",
            "config-v4.json", "openclaw.json", "device.json", "device-auth.json",
            "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
            ".netrc", ".git-credentials"
        ]
        if blockedFileNames.contains(lowerFileName) {
            return nil
        }
        let lowerComponents = target.pathComponents.map { $0.lowercased() }
        let blockedDirs: Set<String> = [".ssh", ".gnupg", ".aws", ".kube"]
        if lowerComponents.contains(where: { blockedDirs.contains($0) }) {
            return nil
        }
        let openClawIdentity = canonicalURL(for: URL(fileURLWithPath: home).appendingPathComponent(".openclaw/identity")).path
        if isPath(target.path, insideRoot: openClawIdentity) {
            return nil
        }
        let blockedPrefixes = [
            "/system", "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/lib",
            "/library/launchdaemons", "/library/launchagents",
            "/private/var/db", "/private/etc", "/etc", "/dev", "/cores"
        ]
        for b in blockedPrefixes where lowerPath == b || lowerPath.hasPrefix(b + "/") {
            return nil
        }

        let openClawWorkspace = canonicalURL(for: URL(fileURLWithPath: home).appendingPathComponent(".openclaw/workspace")).path
        let openClawSkills = canonicalURL(for: URL(fileURLWithPath: home).appendingPathComponent(".openclaw/skills")).path
        let openClawAgents = canonicalURL(for: URL(fileURLWithPath: home).appendingPathComponent(".openclaw/agents")).path
        var allowedRoots: [String] = [wsURL.path, openClawWorkspace]
        if !forWrite {
            allowedRoots.append(openClawSkills)
            allowedRoots.append(openClawAgents)
            allowedRoots.append(canonicalURL(for: URL(fileURLWithPath: NSTemporaryDirectory())).path)
        }
        for extra in additionalAllowedRoots {
            let trimmed = extra.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                allowedRoots.append(canonicalURL(for: URL(fileURLWithPath: trimmed)).path)
            }
        }

        guard allowedRoots.contains(where: { isPath(target.path, insideRoot: $0) }) else {
            return nil
        }
        return target
    }

    static func rollbackFileEdit(_ record: FileEditRecord, workspacePath: String) -> (Bool, String) {
        guard let targetURL = resolveSafeURL(record.relativePath, workspacePath: workspacePath, forWrite: true) else {
            return (false, "Geçersiz dosya yolu.")
        }
        let wsCanon = canonicalURL(for: URL(fileURLWithPath: workspacePath))
        guard targetURL.path != wsCanon.path else {
            return (false, "Çalışma klasörünün kökü silinemez.")
        }
        let fm = FileManager.default
        if record.wasNewFile {
            do {
                if fm.fileExists(atPath: targetURL.path) {
                    try fm.removeItem(at: targetURL)
                }
                return (true, "Yeni oluşturulan dosya geri alındı (silindi): \(record.relativePath)")
            } catch {
                return (false, "Silme hatası: \(error.localizedDescription)")
            }
        } else {
            let backupCanon = canonicalURL(for: URL(fileURLWithPath: record.backupPath))
            let allowedBackupRoots = [
                wsCanon.appendingPathComponent(".clawoffice-backups").path,
                canonicalURL(for: URL(fileURLWithPath: fm.homeDirectoryForCurrentUser.path).appendingPathComponent(".clawoffice-backups")).path,
                canonicalURL(for: URL(fileURLWithPath: NSTemporaryDirectory())).path
            ]
            guard allowedBackupRoots.contains(where: { isPath(backupCanon.path, insideRoot: $0) }),
                  fm.fileExists(atPath: backupCanon.path) else {
                return (false, "Geçerli yedek dosyası bulunamadı: \(record.backupPath)")
            }
            do {
                let preservedPerms = ((try? fm.attributesOfItem(atPath: targetURL.path))?[.posixPermissions]
                    ?? (try? fm.attributesOfItem(atPath: backupCanon.path))?[.posixPermissions])
                let oldData = try Data(contentsOf: backupCanon)
                try oldData.write(to: targetURL, options: [.atomic])
                if let preservedPerms {
                    try? fm.setAttributes([.posixPermissions: preservedPerms], ofItemAtPath: targetURL.path)
                }
                return (true, "Eski sürüm geri yüklendi: \(record.relativePath)")
            } catch {
                return (false, "Geri yükleme hatası: \(error.localizedDescription)")
            }
        }
    }

    static func isReadOnlySafeShellCommand(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let forbiddenMeta = [";", "&&", "||", "|", ">", "<", "$", "`", "\n", "\r", "&"]
        if forbiddenMeta.contains(where: { trimmed.contains($0) }) {
            return false
        }
        let lower = trimmed.lowercased()
        let sensitiveMarkers = [
            "~/.ssh", "/.ssh/", "~/.gnupg", "/.gnupg/", "~/.aws", "/.aws/",
            "~/.kube", "/.kube/", "~/.netrc", "/.netrc", ".git-credentials",
            ".config/gh", "hosts.yml", "~/.openclaw/identity", "/.openclaw/identity",
            ".auth-token", ".secrets.key", ".secrets.vault",
            "mac-control.token", "config-journal-fingerprint.key",
            "config-v4.json", "openclaw.json", "device.json", "device-auth.json",
            "keychain", "/etc/shadow", "/etc/passwd", "--output", "--pre=", "--pre ",
            "-o/", "-o ", "-exec", "-execdir", "-ok", "-okdir", "-delete",
            "--upload-pack", "--receive-pack"
        ]
        if sensitiveMarkers.contains(where: { lower.contains($0) }) {
            return false
        }
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let head = parts.first else { return false }
        let idx = head == "rtk" ? 1 : 0
        guard idx < parts.count else { return false }
        let exe = parts[idx].lowercased()
        let second = (idx + 1 < parts.count) ? parts[idx + 1].lowercased() : ""
        let readOnlyCommands: Set<String> = ["ls", "pwd", "cat", "head", "tail", "wc", "grep", "rg", "which", "echo", "stat", "file", "uname", "sw_vers", "df", "date"]
        if readOnlyCommands.contains(exe) {
            if exe == "tail" && parts.dropFirst(idx + 1).contains(where: { $0 == "-f" || $0 == "--follow" || $0 == "-F" }) {
                return false
            }
            return true
        }
        if exe == "git" {
            let unsafeGitArgs = parts.dropFirst(idx + 1).map { $0.lowercased() }
            if unsafeGitArgs.contains(where: { $0 == "-c" || $0.hasPrefix("--exec") }) {
                return false
            }
            let safeGitSubcommands: Set<String> = ["status", "diff", "log", "branch", "show", "rev-parse", "ls-files"]
            return safeGitSubcommands.contains(second)
        }
        if exe == "swift" && (second == "--version" || second == "-version") {
            return true
        }
        return false
    }

    static func executeAgentTool(
        name: String,
        argument: String,
        agentName: String,
        workspacePath: String,
        useRTK: Bool,
        allowWrites: Bool
    ) async -> LocalToolResult {
        let resolvedName = canonicalToolName(name)
        switch resolvedName {
        case "list_dir":
            guard let target = resolveSafeURL(argument, workspacePath: workspacePath) else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Güvenlik politikası: Bu sistem veya kapsam dışı dizin listelenemez.", succeeded: false, editRecord: nil)
            }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: target.path, isDirectory: &isDir) else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Klasör bulunamadı: \(target.path)", succeeded: false, editRecord: nil)
            }
            guard isDir.boolValue else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Bu yol bir klasör değil (dosya): \(target.path). İçeriği görmek için read_file kullanın.", succeeded: false, editRecord: nil)
            }
            do {
                let rawItems = try fm.contentsOfDirectory(atPath: target.path).sorted()
                let formatted = rawItems.prefix(120).map { item -> String in
                    var subDir: ObjCBool = false
                    let full = target.appendingPathComponent(item).path
                    _ = fm.fileExists(atPath: full, isDirectory: &subDir)
                    return subDir.boolValue ? "\(item)/" : item
                }
                return LocalToolResult(toolName: name, commandUsed: target.path, usedRTK: false, output: formatted.isEmpty ? "(Boş klasör)" : formatted.joined(separator: "\n"), succeeded: true, editRecord: nil)
            } catch {
                return LocalToolResult(toolName: name, commandUsed: target.path, usedRTK: false, output: "Klasör okunamadı: \(error.localizedDescription)", succeeded: false, editRecord: nil)
            }

        case "find_files":
            let parts = argument.components(separatedBy: "|||")
            let rawPattern = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = rawPattern.isEmpty || rawPattern == "." ? "*" : rawPattern
            let subDirArg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "."
            guard let searchRoot = resolveSafeURL(subDirArg.isEmpty ? "." : subDirArg, workspacePath: workspacePath) else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Güvenlik politikası: Arama dizinine erişilemez.", succeeded: false, editRecord: nil)
            }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: searchRoot.path, isDirectory: &isDir), isDir.boolValue else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Arama klasörü bulunamadı: \(searchRoot.path)", succeeded: false, editRecord: nil)
            }
            let ignoredDirs: Set<String> = [".git", ".build", "deriveddata", "node_modules", ".venv", "venv", ".clawoffice-backups", "build"]
            let rootPrefix = searchRoot.path.hasSuffix("/") ? searchRoot.path : searchRoot.path + "/"
            var matches: [String] = []
            let hasGlobChars = pattern.contains("*") || pattern.contains("?") || pattern.contains("[")
            let lowerPat = pattern.lowercased()
            if let enumerator = fm.enumerator(at: searchRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                while let item = enumerator.nextObject() as? URL {
                    let fname = item.lastPathComponent
                    if let vals = try? item.resourceValues(forKeys: [.isDirectoryKey]), vals.isDirectory == true {
                        if ignoredDirs.contains(fname.lowercased()) {
                            enumerator.skipDescendants()
                        }
                        continue
                    }
                    let rel = item.path.hasPrefix(rootPrefix) ? String(item.path.dropFirst(rootPrefix.count)) : fname
                    let isMatch: Bool
                    if hasGlobChars {
                        isMatch = fnmatch(pattern, fname, FNM_CASEFOLD) == 0 || fnmatch(pattern, rel, FNM_CASEFOLD) == 0
                    } else {
                        isMatch = rel.lowercased().contains(lowerPat) || fname.lowercased().contains(lowerPat)
                    }
                    if isMatch {
                        matches.append(rel)
                        if matches.count >= 120 { break }
                    }
                }
            }
            matches.sort()
            let limited = matches.prefix(80)
            let out = limited.isEmpty
                ? "Eşleşen dosya bulunamadı (\(pattern))."
                : "Bulunan dosyalar (\(matches.count)\(matches.count > 80 ? ", ilk 80" : "")):\n" + limited.joined(separator: "\n")
            return LocalToolResult(toolName: name, commandUsed: "\(pattern) in \(subDirArg)", usedRTK: false, output: out, succeeded: true, editRecord: nil)

        case "read_file":
            let readParts = argument.components(separatedBy: "|||")
            let fileArg = readParts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let target = resolveSafeURL(fileArg, workspacePath: workspacePath),
                  let content = try? String(contentsOf: target, encoding: .utf8) else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Dosya okunamadı: \(argument)", succeeded: false, editRecord: nil)
            }
            let lines = content.components(separatedBy: "\n")
            if readParts.count >= 2, let rawStart = Int(readParts[1].trimmingCharacters(in: .whitespaces)) {
                let startLine = max(1, min(rawStart, max(1, lines.count)))
                let rawEnd = readParts.count >= 3 ? (Int(readParts[2].trimmingCharacters(in: .whitespaces)) ?? (startLine + 249)) : (startLine + 249)
                let endLine = max(startLine, min(rawEnd, lines.count))
                var sliceLines: [String] = []
                var charTotal = 0
                var actualEnd = startLine - 1
                var wasClipped = false
                for idx in startLine...endLine {
                    let formatted = "\(idx): \(lines[idx - 1])"
                    if !sliceLines.isEmpty && charTotal + formatted.count + 1 > 13500 {
                        wasClipped = true
                        break
                    }
                    sliceLines.append(formatted)
                    charTotal += formatted.count + 1
                    actualEnd = idx
                }
                let shownText = sliceLines.joined(separator: "\n")
                let bodyText: String
                if wasClipped && actualEnd < lines.count {
                    bodyText = shownText + "\n... [kısaltıldı · Satır \(startLine)-\(actualEnd) gösterildi; devamı: <tool name=\"read_file\">\(fileArg)|||\(actualEnd + 1)|||\(min(lines.count, actualEnd + 250))</tool>]"
                } else {
                    bodyText = shownText.count > 14000 ? String(shownText.prefix(14000)) + "\n... [kısaltıldı]" : shownText
                }
                let header = "[\(fileArg) · Satır \(startLine)-\(actualEnd) / \(lines.count)]\n"
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: header + bodyText, succeeded: true, editRecord: nil)
            }
            if content.count > 14000 {
                var headLines: [String] = []
                var charTotal = 0
                for (idx, ln) in lines.enumerated() {
                    let formatted = "\(idx + 1): \(ln)"
                    if charTotal + formatted.count > 13500 { break }
                    headLines.append(formatted)
                    charTotal += formatted.count + 1
                }
                let shown = headLines.count
                let note = "\n... [Toplam \(lines.count) satır, 1-\(shown) gösterildi. Devamı için `<tool name=\"read_file\">\(fileArg)|||\(shown + 1)|||\(min(lines.count, shown + 250))</tool>` kullan]"
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: headLines.joined(separator: "\n") + note, succeeded: true, editRecord: nil)
            }
            return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: content, succeeded: true, editRecord: nil)

        case "search_code":
            let searchParts = argument.components(separatedBy: "|||")
            let query = searchParts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Aranacak metin boş olamaz.", succeeded: false, editRecord: nil)
            }
            let subTarget = searchParts.count > 1 ? searchParts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "."
            var searchRootPath = workspacePath
            if !subTarget.isEmpty && subTarget != "." {
                guard let resolvedSub = resolveSafeURL(subTarget, workspacePath: workspacePath) else {
                    return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Güvenlik politikası: Bu dizinde arama yapılamaz.", succeeded: false, editRecord: nil)
                }
                searchRootPath = resolvedSub.path
            }
            let posixEscaped = shellSingleQuoted(query)
            let useRg = !which("rg").isEmpty
            let baseCmd: String
            let fixedCmd: String
            if useRg {
                let ignores = "--glob '!.git' --glob '!.build' --glob '!build' --glob '!.venv' --glob '!venv' --glob '!*/.venv/**' --glob '!.clawoffice-backups' --glob '!node_modules' --glob '!DerivedData' --glob '!graphify-out' --glob '!graphify-out/**' --glob '!*.png' --glob '!*.icns'"
                baseCmd = "rg -n --no-heading \(ignores) -- \(posixEscaped) . | head -n 60; ec=${pipestatus[1]}; [ $ec -eq 1 ] && exit 0 || exit $ec"
                fixedCmd = "rg -n --no-heading --fixed-strings \(ignores) -- \(posixEscaped) . | head -n 60; ec=${pipestatus[1]}; [ $ec -eq 1 ] && exit 0 || exit $ec"
            } else {
                let excludes = "--exclude-dir=.git --exclude-dir=.build --exclude-dir=build --exclude-dir=.venv --exclude-dir=venv --exclude-dir=node_modules --exclude-dir=.clawoffice-backups --exclude-dir=DerivedData --exclude-dir=graphify-out"
                baseCmd = "grep -rnIE \(excludes) -- \(posixEscaped) . | head -n 60; ec=${pipestatus[1]}; [ $ec -eq 1 ] && exit 0 || exit $ec"
                fixedCmd = "grep -rnI \(excludes) -F -- \(posixEscaped) . | head -n 60; ec=${pipestatus[1]}; [ $ec -eq 1 ] && exit 0 || exit $ec"
            }
            var res = await runCommand(baseCmd, workspacePath: searchRootPath, wrapWithRTK: false)
            if !res.succeeded {
                res = await runCommand(fixedCmd, workspacePath: searchRootPath, wrapWithRTK: false)
            }
            // The shell guard refuses any command that names these files, so they can't be
            // excluded on the rg/grep command line; drop their hits from the output instead.
            let visibleOutput = dropProtectedSearchHits(res.output)
            if res.succeeded && (visibleOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || visibleOutput.contains("(Çıktı yok · exit 0)")) {
                return LocalToolResult(toolName: name, commandUsed: query, usedRTK: false, output: "Eşleşme bulunamadı.", succeeded: true, editRecord: nil)
            }
            return LocalToolResult(toolName: name, commandUsed: res.commandUsed, usedRTK: false, output: visibleOutput, succeeded: res.succeeded, editRecord: nil)

        case "git_status":
            return await runCommand("git status --short --branch", workspacePath: workspacePath, wrapWithRTK: false, timeoutSeconds: 8.0)

        case "git_diff":
            let cleanArg = argument.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanArg.isEmpty || cleanArg == "." {
                return await runCommand("git diff --stat && git diff", workspacePath: workspacePath, wrapWithRTK: false, timeoutSeconds: 10.0)
            }
            guard let target = resolveSafeURL(cleanArg, workspacePath: workspacePath) else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Güvenlik politikası: Bu yolun diff'i okunamaz.", succeeded: false, editRecord: nil)
            }
            return await runCommand("git diff -- \(shellSingleQuoted(target.path))", workspacePath: workspacePath, wrapWithRTK: false, timeoutSeconds: 10.0)

        case "shell", "terminal", "bash", "zsh", "run_command", "exec":
            if !allowWrites && !isReadOnlySafeShellCommand(argument) {
                return LocalToolResult(
                    toolName: name,
                    commandUsed: argument,
                    usedRTK: false,
                    output: "Güvenlik engeli: Yazma izni kapalıyken yalnızca zincirsiz salt-okunur komutlara (ls, cat, rg, git status/diff/log vb.) izin verilir.",
                    succeeded: false,
                    editRecord: nil
                )
            }
            return await runCommand(argument, workspacePath: workspacePath, wrapWithRTK: useRTK)

        case "write_file":
            guard allowWrites else {
                return LocalToolResult(toolName: name, commandUsed: "write_file", usedRTK: false, output: "Güvenlik ayarı: Dosya yazma kapalı. Sanal Ofis üst çubuğundan etkinleştirin.", succeeded: false, editRecord: nil)
            }
            let relPath: String
            let newContent: String
            if let jsonObj = parseJSONObjectArg(argument),
               let p = jsonStringValue(jsonObj, keys: ["path", "Path", "TargetFile", "target_file", "file_path", "file"]),
               !p.isEmpty,
               let c = jsonStringValue(jsonObj, keys: ["content", "Content", "CodeContent", "text", "body"]) {
                relPath = p
                newContent = c
            } else {
                let parts = argument.components(separatedBy: "|||")
                guard parts.count >= 2 else {
                    return LocalToolResult(toolName: name, commandUsed: "write_file", usedRTK: false, output: "Format hatası. Beklenen: yol/dosya|||içerik (veya JSON)", succeeded: false, editRecord: nil)
                }
                relPath = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                newContent = parts.dropFirst().joined(separator: "|||")
            }
            let writeRes = performSafeWrite(relPath: relPath, newContent: newContent, agentName: agentName, workspacePath: workspacePath, summary: "Dosya yazıldı")
            return await appendInstantSyntaxDiagnosticsIfApplicable(writeRes, relPath: relPath, workspacePath: workspacePath)

        case "patch_file":
            guard allowWrites else {
                return LocalToolResult(toolName: name, commandUsed: "patch_file", usedRTK: false, output: "Güvenlik ayarı: Dosya yazma kapalı.", succeeded: false, editRecord: nil)
            }
            let relPath: String
            let oldSnippet: String
            let newSnippet: String
            if let jsonObj = parseJSONObjectArg(argument),
               let p = jsonStringValue(jsonObj, keys: ["path", "Path", "TargetFile", "target_file", "file_path", "file"]),
               !p.isEmpty,
               let o = jsonStringValue(jsonObj, keys: ["old", "old_string", "old_text", "TargetContent", "target_content", "search"]),
               let n = jsonStringValue(jsonObj, keys: ["new", "new_string", "new_text", "ReplacementContent", "replacement_content", "replace"]) {
                relPath = p
                oldSnippet = o
                newSnippet = n
            } else {
                let parts = argument.components(separatedBy: "|||")
                guard parts.count >= 3 else {
                    return LocalToolResult(toolName: name, commandUsed: "patch_file", usedRTK: false, output: "Format hatası. Beklenen: yol/dosya|||eski|||yeni (veya JSON)", succeeded: false, editRecord: nil)
                }
                relPath = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                oldSnippet = parts[1]
                newSnippet = parts.dropFirst(2).joined(separator: "|||")
            }
            guard let target = resolveSafeURL(relPath, workspacePath: workspacePath, forWrite: true),
                  let current = try? String(contentsOf: target, encoding: .utf8) else {
                return LocalToolResult(toolName: name, commandUsed: relPath, usedRTK: false, output: "Yamalanacak dosya okunamadı: \(relPath)", succeeded: false, editRecord: nil)
            }
            if oldSnippet == newSnippet {
                return LocalToolResult(toolName: name, commandUsed: relPath, usedRTK: false, output: "Yama atlandı: Eski ve yeni kod parçaları birebir aynı.", succeeded: false, editRecord: nil)
            }

            switch smartPatchDetailed(current: current, oldSnippet: oldSnippet, newSnippet: newSnippet) {
            case .applied(let updated):
                let patchRes = performSafeWrite(relPath: relPath, newContent: updated, agentName: agentName, workspacePath: workspacePath, summary: "Akıllı yama (patch) uygulandı")
                return await appendInstantSyntaxDiagnosticsIfApplicable(patchRes, relPath: relPath, workspacePath: workspacePath)
            case .ambiguous(let count):
                return LocalToolResult(toolName: name, commandUsed: relPath, usedRTK: false, output: "Belirsiz yama: Eski kod parçası dosyada \(count) kez geçiyor; daha fazla çevre bağlamı ekleyin: \(relPath)", succeeded: false, editRecord: nil)
            case .notFound:
                return LocalToolResult(toolName: name, commandUsed: relPath, usedRTK: false, output: "Eski kod parçası dosyada bulunamadı (whitespace ve satır sonu toleransı denendi): \(relPath)", succeeded: false, editRecord: nil)
            }

        case "multi_patch":
            guard allowWrites else {
                return LocalToolResult(toolName: name, commandUsed: "multi_patch", usedRTK: false, output: "Güvenlik ayarı: Dosya yazma kapalı.", succeeded: false, editRecord: nil)
            }
            let relPath: String
            var patchPairs: [(old: String, new: String)] = []
            if let jsonObj = parseJSONObjectArg(argument),
               let p = jsonStringValue(jsonObj, keys: ["path", "Path", "TargetFile", "target_file", "file_path", "file"]),
               !p.isEmpty,
               let chunks = (jsonObj["edits"] as? [[String: Any]]) ?? (jsonObj["patches"] as? [[String: Any]]) ?? (jsonObj["ReplacementChunks"] as? [[String: Any]]),
               !chunks.isEmpty {
                relPath = p
                for chunk in chunks {
                    let o = jsonStringValue(chunk, keys: ["old", "old_string", "old_text", "TargetContent", "target_content", "search"]) ?? ""
                    let n = jsonStringValue(chunk, keys: ["new", "new_string", "new_text", "ReplacementContent", "replacement_content", "replace"]) ?? ""
                    patchPairs.append((o, n))
                }
            } else {
                let parts = argument.components(separatedBy: "|||")
                guard parts.count >= 3 && (parts.count - 1).isMultiple(of: 2) else {
                    return LocalToolResult(toolName: name, commandUsed: "multi_patch", usedRTK: false, output: "Format hatası. Beklenen: yol/dosya|||eski1|||yeni1|||eski2|||yeni2... (veya JSON)", succeeded: false, editRecord: nil)
                }
                relPath = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let pairCount = (parts.count - 1) / 2
                for idx in 0..<pairCount {
                    patchPairs.append((parts[1 + idx * 2], parts[2 + idx * 2]))
                }
            }
            guard let target = resolveSafeURL(relPath, workspacePath: workspacePath, forWrite: true),
                  var workingContent = try? String(contentsOf: target, encoding: .utf8) else {
                return LocalToolResult(toolName: name, commandUsed: relPath, usedRTK: false, output: "Çoklu yama dosyası okunamadı: \(relPath)", succeeded: false, editRecord: nil)
            }
            var appliedCount = 0
            for (idx, pair) in patchPairs.enumerated() {
                if pair.old == pair.new { continue }
                switch smartPatchDetailed(current: workingContent, oldSnippet: pair.old, newSnippet: pair.new) {
                case .applied(let updated):
                    workingContent = updated
                    appliedCount += 1
                case .ambiguous(let count):
                    return LocalToolResult(toolName: name, commandUsed: relPath, usedRTK: false, output: "Çoklu yama blok #\(idx + 1) belirsiz (\(count) eşleşme): \(relPath)", succeeded: false, editRecord: nil)
                case .notFound:
                    return LocalToolResult(toolName: name, commandUsed: relPath, usedRTK: false, output: "Çoklu yama blok #\(idx + 1) bulunamadı: \(relPath)", succeeded: false, editRecord: nil)
                }
            }
            guard appliedCount > 0 else {
                return LocalToolResult(toolName: name, commandUsed: relPath, usedRTK: false, output: "Çoklu yama atlandı: Net değişiklik yok.", succeeded: false, editRecord: nil)
            }
            let multiRes = performSafeWrite(relPath: relPath, newContent: workingContent, agentName: agentName, workspacePath: workspacePath, summary: "Çoklu akıllı yama (\(appliedCount) blok)")
            return await appendInstantSyntaxDiagnosticsIfApplicable(multiRes, relPath: relPath, workspacePath: workspacePath)

        case "graphify_query":
            let escaped = shellSingleQuoted(argument.trimmingCharacters(in: .whitespacesAndNewlines))
            return await runCommand("graphify query \(escaped)", workspacePath: workspacePath, wrapWithRTK: false)

        case "graphify_update":
            guard allowWrites else {
                return LocalToolResult(toolName: name, commandUsed: "graphify_update", usedRTK: false, output: "Güvenlik ayarı: Dosya yazma kapalı.", succeeded: false, editRecord: nil)
            }
            return await runCommand("graphify update .", workspacePath: workspacePath, wrapWithRTK: false)

        case "graphify_path":
            let parts = argument.components(separatedBy: "|||")
            if parts.count >= 2 {
                let a = shellSingleQuoted(parts[0].trimmingCharacters(in: .whitespacesAndNewlines))
                let b = shellSingleQuoted(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
                return await runCommand("graphify path \(a) \(b)", workspacePath: workspacePath, wrapWithRTK: false)
            }
            let single = shellSingleQuoted(argument.trimmingCharacters(in: .whitespacesAndNewlines))
            return await runCommand("graphify path \(single)", workspacePath: workspacePath, wrapWithRTK: false)

        case "open_app":
            guard allowWrites else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Güvenlik ayarı: Uygulama başlatma salt-okunur modda kapalı.", succeeded: false, editRecord: nil)
            }
            let rawApp = argument.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawApp.isEmpty, !rawApp.hasPrefix("-") else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Geçersiz uygulama adı: \(argument)", succeeded: false, editRecord: nil)
            }
            let cleanApp = shellSingleQuoted(rawApp)
            return await runCommand("open -a \(cleanApp)", workspacePath: workspacePath, wrapWithRTK: false)

        case "open_path":
            guard allowWrites else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Güvenlik ayarı: Dosya/uygulama açma salt-okunur modda kapalı.", succeeded: false, editRecord: nil)
            }
            let rawPath = argument.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawPath.isEmpty, !rawPath.hasPrefix("-"),
                  let safeTarget = resolveSafeURL(rawPath, workspacePath: workspacePath) else {
                return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Güvenlik engeli: Bu yol açılamaz (\(argument)).", succeeded: false, editRecord: nil)
            }
            return await runCommand("open -- \(shellSingleQuoted(safeTarget.path))", workspacePath: workspacePath, wrapWithRTK: false)

        case "system_info":
            let cmd = "echo '=== macOS SİSTEM BİLGİSİ ===' && sw_vers && echo '--- Disk Durumu ---' && (df -h / /Volumes/DATA 2>/dev/null || df -h /) && echo '--- Geliştirici Ortamı ---' && (which swift xcodebuild code brew rtk graphify 2>/dev/null || true)"
            return await runCommand(cmd, workspacePath: workspacePath, wrapWithRTK: false)

        case "memory_fetch":
            let obsId = argument.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !obsId.isEmpty, let archived = MemoryIndexService.shared.fetchObservation(id: obsId) else {
                return LocalToolResult(toolName: name, commandUsed: obsId, usedRTK: false, output: "Arşivlenmiş gözlem bulunamadı (\(obsId)).", succeeded: false, editRecord: nil)
            }
            return LocalToolResult(toolName: name, commandUsed: obsId, usedRTK: false, output: "[\(archived.toolName) tam arşiv]\n\(archived.content)", succeeded: true, editRecord: nil)

        case "run_sandbox_code":
            let parts = argument.components(separatedBy: "|||")
            let lang = parts.count > 1 ? parts[0] : "python"
            let code = parts.count > 1 ? parts.dropFirst().joined(separator: "|||") : argument
            let res = await CapabilityBridgeService.runSandboxCode(language: lang, code: code)
            return LocalToolResult(toolName: name, commandUsed: "sandbox:\(lang)", usedRTK: false, output: res.output, succeeded: res.succeeded, editRecord: nil)

        case "rebuild_and_restart", "self_rebuild":
            guard allowWrites else {
                return LocalToolResult(toolName: name, commandUsed: name, usedRTK: false, output: "Güvenlik ayarı: Dosya yazma/derleme kapalı.", succeeded: false, editRecord: nil)
            }
            let buildRes = await performSelfRebuild(workspacePath: workspacePath, timeoutSeconds: 240)
            if buildRes.0 {
                return LocalToolResult(toolName: name, commandUsed: "build_app.sh", usedRTK: false, output: "✅ Crims Office release derlemesi tamamlandı, paketlenip yeniden başlatılıyor!", succeeded: true, editRecord: nil)
            } else {
                return LocalToolResult(toolName: name, commandUsed: "swift build -c release", usedRTK: false, output: "❌ \(buildRes.1)", succeeded: false, editRecord: nil)
            }

        case "restart_app":
            guard allowWrites else {
                return LocalToolResult(toolName: name, commandUsed: name, usedRTK: false, output: "Güvenlik ayarı: Yeniden başlatma salt-okunur modda kapalı.", succeeded: false, editRecord: nil)
            }
            triggerAppRelaunch()
            return LocalToolResult(toolName: name, commandUsed: "restart_app", usedRTK: false, output: "Crims Office yeniden başlatılıyor...", succeeded: true, editRecord: nil)

        default:
            let validHint = "Geçerli araçlar: `read_file`, `patch_file`, `write_file`, `multi_patch`, `list_dir`, `find_files`, `search_code`, `shell`, `git_status`, `git_diff`, `delegate`, `list_agents`, `hire_agent`, `dismiss_agent` (`AjanAdı` / `Ajan1,Ajan2` / `all`), `assign_task`, `create_plan`, `update_task`, `create_artifact`, `run_swarm`, `use_connector`, `browser_action`, `web_search`."
            return LocalToolResult(toolName: name, commandUsed: argument, usedRTK: false, output: "Bilinmeyen veya izin verilmeyen araç: '\(name)'. \(validHint)", succeeded: false, editRecord: nil)
        }
    }

    private static func resolveSelfProjectDirectory(preferred: String?) -> String? {
        let fm = FileManager.default
        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().path
        let candidates = [
            preferred,
            AppConfig.detectDefaultWorkspacePath(),
            fm.currentDirectoryPath,
            bundleParent,
            "/Volumes/DATA/Builds/ClawOffice"
        ].compactMap { $0 }
        for cand in candidates where !cand.isEmpty {
            let pkg = URL(fileURLWithPath: cand).appendingPathComponent("Package.swift").path
            let script = URL(fileURLWithPath: cand).appendingPathComponent("build_app.sh").path
            if fm.fileExists(atPath: pkg) && fm.fileExists(atPath: script) {
                return cand
            }
        }
        return nil
    }

    private static func isRunningUnderTests() -> Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
    }

    private static func encodeJSONToolArgs(_ dict: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return str
    }

    private static func parseJSONObjectArg(_ raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    private static func jsonStringValue(_ dict: [String: Any], keys: [String]) -> String? {
        for k in keys {
            if let s = dict[k] as? String { return s }
        }
        return nil
    }

    static func performSelfRebuild(
        workspacePath: String = AppConfig.detectDefaultWorkspacePath(),
        timeoutSeconds: TimeInterval = 240,
        allowTerminateAndRelaunch: Bool = true
    ) async -> (Bool, String) {
        guard let projectDir = resolveSelfProjectDirectory(preferred: workspacePath) else {
            return (false, "Crims Office kaynak proje klasörü (Package.swift + build_app.sh) bulunamadı.")
        }
        let buildRes = await runCommand("swift build -c release", workspacePath: projectDir, wrapWithRTK: false, timeoutSeconds: timeoutSeconds)
        guard buildRes.succeeded else {
            return (false, "Derleme başarısız:\n\(buildRes.output)")
        }
        let stageRes = await runCommand("/bin/bash ./build_app.sh --skip-build --stage-only", workspacePath: projectDir, wrapWithRTK: false, timeoutSeconds: 90)
        guard stageRes.succeeded else {
            return (false, "Paketleme / imzalama hazırlığı başarısız:\n\(stageRes.output)")
        }
        ConfigStore.shared.flush()
        if !allowTerminateAndRelaunch || isRunningUnderTests() {
            return (true, "Başarıyla derlendi ve build/Crims Office.app içine paketlendi (test/aşama modu).")
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let quotedDir = shellSingleQuoted(projectDir)
        let stagedApp = shellSingleQuoted(projectDir + "/build/Crims Office.app")
        let script = "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; cd \(quotedDir) && (/bin/bash ./build_app.sh --skip-build > /tmp/clawoffice-rebuild.log 2>&1 || open \(stagedApp))"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", script]
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return (false, "Paketleme betiği başlatılamadı: \(error.localizedDescription)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            NSApp?.terminate(nil)
        }
        return (true, "Başarıyla derlendi, paketleniyor ve yeniden başlatılıyor.")
    }

    static func triggerAppRelaunch() {
        ConfigStore.shared.flush()
        if isRunningUnderTests() { return }
        let fm = FileManager.default
        let detectedBuildApp = resolveSelfProjectDirectory(preferred: nil).map { $0 + "/build/Crims Office.app" }
        let userAppsApp = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Crims Office.app").path
        let targetApp: String
        if Bundle.main.bundlePath.hasSuffix(".app") {
            targetApp = Bundle.main.bundlePath
        } else if fm.fileExists(atPath: "/Applications/Crims Office.app") {
            targetApp = "/Applications/Crims Office.app"
        } else if fm.fileExists(atPath: userAppsApp) {
            targetApp = userAppsApp
        } else if let detectedBuildApp, fm.fileExists(atPath: detectedBuildApp) {
            targetApp = detectedBuildApp
        } else {
            return
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; open \(shellSingleQuoted(targetApp)) >> /tmp/clawoffice-rebuild.log 2>&1"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", script]
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            NSApp?.terminate(nil)
        }
    }

    private static func appendInstantSyntaxDiagnosticsIfApplicable(_ res: LocalToolResult, relPath: String, workspacePath: String) async -> LocalToolResult {
        guard res.succeeded,
              let url = resolveSafeURL(relPath, workspacePath: workspacePath, forWrite: true) else {
            return res
        }
        let ext = url.pathExtension.lowercased()
        let cmd: String?
        if ext == "swift" {
            cmd = "swiftc -parse \(shellSingleQuoted(url.path))"
        } else if ext == "py" {
            let pyBin = which("python3")
            cmd = pyBin.isEmpty ? nil : "\(shellSingleQuoted(pyBin)) -m py_compile \(shellSingleQuoted(url.path))"
        } else {
            cmd = nil
        }
        guard let cmd else { return res }
        let check = await runCommand(cmd, workspacePath: workspacePath, wrapWithRTK: false, timeoutSeconds: 8)
        guard !check.succeeded else { return res }
        let diag = check.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalToolResult(
            toolName: res.toolName,
            commandUsed: res.commandUsed,
            usedRTK: res.usedRTK,
            output: res.output + "\n\n⚠️ [ANLIK ACI SÖZDİZİMİ KONTROLÜ (`\(ext)`)]:\n\(String(diag.prefix(1200)))\nHemen `patch_file` ile bu sözdizimi hatasını düzelt.",
            succeeded: res.succeeded,
            editRecord: res.editRecord
        )
    }

    private static func performSafeWrite(relPath: String, newContent: String, agentName: String, workspacePath: String, summary: String) -> LocalToolResult {
        guard let targetURL = resolveSafeURL(relPath, workspacePath: workspacePath, forWrite: true) else {
            return LocalToolResult(toolName: "write_file", commandUsed: relPath, usedRTK: false, output: "Güvenlik engeli: Bu dizine yazılamaz.", succeeded: false, editRecord: nil)
        }
        let lowerRel = relPath.lowercased()
        let isExemptTestOrDoc = lowerRel.contains("tests/") || lowerRel.hasSuffix(".md")
        if !isExemptTestOrDoc && SecretRedactor.containsRedactedPlaceholder(newContent) {
            return LocalToolResult(
                toolName: "write_file",
                commandUsed: relPath,
                usedRTK: false,
                output: "Güvenlik engeli (SecretRedactor Writeback Block): Maskelenmiş [SECRET_ENV_*] yer tutucusu kaynak dosyaya geri yazılamaz.",
                succeeded: false,
                editRecord: nil
            )
        }
        let fm = FileManager.default
        var targetIsDir: ObjCBool = false
        if fm.fileExists(atPath: targetURL.path, isDirectory: &targetIsDir), targetIsDir.boolValue {
            return LocalToolResult(toolName: "write_file", commandUsed: relPath, usedRTK: false, output: "Yazma hatası: Hedef bir klasör (\(targetURL.path)).", succeeded: false, editRecord: nil)
        }

        let existed = fm.fileExists(atPath: targetURL.path)
        var originalPosixPerms: Any? = nil
        var backupPath = ""
        let wsURL = canonicalURL(for: URL(fileURLWithPath: workspacePath))
        let wsPrefix = wsURL.path.hasSuffix("/") ? wsURL.path : wsURL.path + "/"

        if existed {
            let ext = targetURL.pathExtension.lowercased()
            let protectedCodeExts: Set<String> = ["swift", "py", "ts", "tsx", "js", "jsx", "cs", "shader", "hlsl", "asmdef", "csproj", "yml", "yaml", "toml", "html"]
            if protectedCodeExts.contains(ext),
               let existingBytes = (try? fm.attributesOfItem(atPath: targetURL.path))?[.size] as? NSNumber {
                let origSize = existingBytes.intValue
                let newTrimmed = newContent.trimmingCharacters(in: .whitespacesAndNewlines)
                let newBytes = newContent.utf8.count
                if origSize >= 500 && (newTrimmed.isEmpty || newBytes * 5 < origSize) {
                    return LocalToolResult(
                        toolName: "write_file",
                        commandUsed: relPath,
                        usedRTK: false,
                        output: "Koruma engeli: Mevcut kaynak dosya (\(relPath), \(origSize) B) write_file ile %80+ küçültülemez veya boşaltılamaz. Mevcut kodu silmeden geliştirmek için `patch_file` kullanın.",
                        succeeded: false,
                        editRecord: nil
                    )
                }
            }
            originalPosixPerms = (try? fm.attributesOfItem(atPath: targetURL.path))?[.posixPermissions]
            let home = fm.homeDirectoryForCurrentUser.path
            let backupDir: URL
            if targetURL.path == wsURL.path || targetURL.path.hasPrefix(wsPrefix) {
                backupDir = wsURL.appendingPathComponent(".clawoffice-backups")
            } else {
                backupDir = URL(fileURLWithPath: home).appendingPathComponent(".clawoffice-backups")
            }
            do {
                try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
                let stampMs = Int(Date().timeIntervalSince1970 * 1000)
                let uniqueTag = String(UUID().uuidString.prefix(4))
                let safeName = targetURL.lastPathComponent.replacingOccurrences(of: "/", with: "__")
                let backupURL = backupDir.appendingPathComponent("\(stampMs)_\(uniqueTag)_\(safeName)")
                try fm.copyItem(at: targetURL, to: backupURL)
                backupPath = backupURL.path
            } catch {
                return LocalToolResult(toolName: "write_file", commandUsed: relPath, usedRTK: false, output: "Yedek alınamadığı için yazma iptal edildi: \(error.localizedDescription)", succeeded: false, editRecord: nil)
            }
        }

        let displayRelPath: String
        if targetURL.path.hasPrefix(wsPrefix) {
            displayRelPath = String(targetURL.path.dropFirst(wsPrefix.count))
        } else {
            displayRelPath = relPath
        }

        do {
            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try newContent.write(to: targetURL, atomically: true, encoding: .utf8)
            if let perms = originalPosixPerms {
                try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: targetURL.path)
            }
            let rec = FileEditRecord(
                agentName: agentName,
                relativePath: displayRelPath,
                backupPath: backupPath,
                wasNewFile: !existed,
                summary: "\(summary) (\(newContent.count) karakter)"
            )
            return LocalToolResult(
                toolName: "write_file",
                commandUsed: relPath,
                usedRTK: false,
                output: "Başarıyla kaydedildi: \(relPath) (\(existed ? "Otomatik yedek alındı" : "Yeni dosya")).",
                succeeded: true,
                editRecord: rec
            )
        } catch {
            return LocalToolResult(toolName: "write_file", commandUsed: relPath, usedRTK: false, output: "Yazma hatası: \(error.localizedDescription)", succeeded: false, editRecord: nil)
        }
    }

    enum SmartPatchOutcome {
        case applied(String)
        case notFound
        case ambiguous(Int)
    }

    static func smartPatchDetailed(current: String, oldSnippet: String, newSnippet: String) -> SmartPatchOutcome {
        guard !oldSnippet.isEmpty else { return .notFound }
        let usesCRLF = current.contains("\r\n")
        let styledNew = usesCRLF
            ? newSnippet.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            : newSnippet.replacingOccurrences(of: "\r\n", with: "\n")

        func matchRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
            var out: [Range<String.Index>] = []
            var pos = haystack.startIndex
            while let r = haystack.range(of: needle, range: pos..<haystack.endIndex) {
                out.append(r)
                pos = r.upperBound
                if out.count > 4 { break }
            }
            return out
        }

        let exactMatches = matchRanges(of: oldSnippet, in: current)
        if exactMatches.count == 1 {
            return .applied(current.replacingCharacters(in: exactMatches[0], with: styledNew))
        } else if exactMatches.count > 1 {
            return .ambiguous(exactMatches.count)
        }

        let normCurrent = current.replacingOccurrences(of: "\r\n", with: "\n")
        let normOld = oldSnippet.replacingOccurrences(of: "\r\n", with: "\n")
        let normNew = newSnippet.replacingOccurrences(of: "\r\n", with: "\n")
        let normMatches = matchRanges(of: normOld, in: normCurrent)
        if normMatches.count == 1 {
            let result = normCurrent.replacingCharacters(in: normMatches[0], with: normNew)
            return .applied(usesCRLF ? result.replacingOccurrences(of: "\n", with: "\r\n") : result)
        } else if normMatches.count > 1 {
            return .ambiguous(normMatches.count)
        }

        let currentLines = normCurrent.components(separatedBy: "\n")
        var rawOldLines = normOld.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        while rawOldLines.first?.isEmpty == true { rawOldLines.removeFirst() }
        while rawOldLines.last?.isEmpty == true { rawOldLines.removeLast() }
        guard !rawOldLines.isEmpty, currentLines.count >= rawOldLines.count else { return .notFound }

        var lineMatches: [Int] = []
        for i in 0...(currentLines.count - rawOldLines.count) {
            var match = true
            for j in 0..<rawOldLines.count {
                if currentLines[i + j].trimmingCharacters(in: .whitespaces) != rawOldLines[j] {
                    match = false
                    break
                }
            }
            if match {
                lineMatches.append(i)
                if lineMatches.count > 4 { break }
            }
        }
        if lineMatches.count == 1, let startIdx = lineMatches.first {
            var newLines = currentLines
            var replacementLines = normNew.components(separatedBy: "\n")
            let targetIndent = String(currentLines[startIdx].prefix(while: { $0 == " " || $0 == "\t" }))
            if !targetIndent.isEmpty,
               let firstNonEmptyNew = replacementLines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
               firstNonEmptyNew.prefix(while: { $0 == " " || $0 == "\t" }).isEmpty {
                replacementLines = replacementLines.map { line in
                    line.trimmingCharacters(in: .whitespaces).isEmpty ? "" : (targetIndent + line)
                }
            }
            newLines.replaceSubrange(startIdx..<(startIdx + rawOldLines.count), with: replacementLines)
            let joined = newLines.joined(separator: "\n")
            return .applied(usesCRLF ? joined.replacingOccurrences(of: "\n", with: "\r\n") : joined)
        } else if lineMatches.count > 1 {
            return .ambiguous(lineMatches.count)
        }
        return .notFound
    }

    static func smartPatch(current: String, oldSnippet: String, newSnippet: String) -> String? {
        if case .applied(let updated) = smartPatchDetailed(current: current, oldSnippet: oldSnippet, newSnippet: newSnippet) {
            return updated
        }
        return nil
    }
}

enum LineDiffUtility {
    static func unifiedDiff(oldText: String, newText: String, maxLines: Int = 80) -> [String] {
        let oldLines = oldText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let newLines = newText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let diff = newLines.difference(from: oldLines)
        if diff.isEmpty { return ["(Değişiklik yok)"] }

        var changedOldIndices = Set<Int>()
        var changedNewIndices = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): changedOldIndices.insert(offset)
            case .insert(let offset, _, _): changedNewIndices.insert(offset)
            }
        }

        let startOld = max(0, (changedOldIndices.min() ?? 0) - 2)
        let endOld = min(oldLines.count, (changedOldIndices.max() ?? 0) + 3)
        let startNew = max(0, (changedNewIndices.min() ?? 0) - 2)
        let endNew = min(newLines.count, (changedNewIndices.max() ?? 0) + 3)

        var output: [String] = [
            "@@ -\(startOld + 1),\(max(0, endOld - startOld)) +\(startNew + 1),\(max(0, endNew - startNew)) @@"
        ]

        var oi = startOld
        var ni = startNew
        while oi < endOld || ni < endNew {
            if oi < endOld && changedOldIndices.contains(oi) {
                output.append("- \(oi + 1): \(oldLines[oi])")
                oi += 1
            } else if ni < endNew && changedNewIndices.contains(ni) {
                output.append("+ \(ni + 1): \(newLines[ni])")
                ni += 1
            } else if oi < endOld && ni < endNew {
                output.append("  \(oi + 1): \(oldLines[oi])")
                oi += 1
                ni += 1
            } else if oi < endOld {
                output.append("  \(oi + 1): \(oldLines[oi])")
                oi += 1
            } else {
                output.append("  \(ni + 1): \(newLines[ni])")
                ni += 1
            }
        }

        if output.count > maxLines {
            let remaining = output.count - maxLines
            output = Array(output.prefix(maxLines)) + ["... [\(remaining) satır daha]"]
        }
        return output
    }
}
