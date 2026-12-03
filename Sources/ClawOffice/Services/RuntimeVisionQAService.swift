import AppKit
import Darwin
import Foundation
import ImageIO

struct VisualEntropyAssessment: Sendable {
    let isBlankOrFlat: Bool
    let uniqueColorBuckets: Int
    let lumaStdDev: Double
    let width: Int
    let height: Int
}

struct RuntimeQAChecklistReport: Sendable {
    let platform: AppPlatformKind
    let passed: Bool
    let scoreOutOfTen: Double
    let screenshotPaths: [String]
    let telemetryErrors: [String]
    let layoutOverflowDetected: Bool
    let blankScreenDetected: Bool
    let visionFeedback: String
    let summary: String
}

enum RuntimeVisionQAService {
    static let maxVisualPolishCycles = 2

    /// Evaluates whether a PNG screenshot actually rendered visual content vs solid white/black blank screen.
    static func assessRenderVisualEntropy(imageData: Data) -> VisualEntropyAssessment {
        guard let src = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return VisualEntropyAssessment(isBlankOrFlat: true, uniqueColorBuckets: 0, lumaStdDev: 0, width: 0, height: 0)
        }

        let sampleDim = 48
        var rgba = [UInt8](repeating: 0, count: sampleDim * sampleDim * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: sampleDim,
            height: sampleDim,
            bitsPerComponent: 8,
            bytesPerRow: sampleDim * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return VisualEntropyAssessment(isBlankOrFlat: true, uniqueColorBuckets: 0, lumaStdDev: 0, width: cg.width, height: cg.height)
        }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sampleDim, height: sampleDim))

        var lumas: [Double] = []
        lumas.reserveCapacity(sampleDim * sampleDim)
        var buckets = Set<Int>()
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let r = Int(rgba[i])
            let g = Int(rgba[i + 1])
            let b = Int(rgba[i + 2])
            let luma = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
            lumas.append(luma)
            let bucket = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
            buckets.insert(bucket)
        }
        let n = Double(max(1, lumas.count))
        let mean = lumas.reduce(0, +) / n
        let variance = lumas.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / n
        let stdDev = sqrt(variance)
        let isFlat = stdDev < 2.2 || buckets.count <= 3
        return VisualEntropyAssessment(
            isBlankOrFlat: isFlat,
            uniqueColorBuckets: buckets.count,
            lumaStdDev: stdDev,
            width: cg.width,
            height: cg.height
        )
    }

    /// Parses explicit `SCORE: 8.5/10` or `PUAN: 8.5` style numeric verdict from Vision QA critiques.
    static func parseVisionScore(_ text: String, defaultFallback: Double = 7.5) -> Double {
        let patterns = [
            #"(?:SCORE|PUAN|TOTAL|GENEL)\s*[:=]\s*([0-9]+(?:[.,][0-9]+)?)\s*/\s*10"#,
            #"([0-9]+(?:[.,][0-9]+)?)\s*/\s*10"#
        ]
        for pat in patterns {
            if let rx = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let match = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: text) {
                let raw = text[range].replacingOccurrences(of: ",", with: ".")
                if let val = Double(raw), val >= 0, val <= 10.0 {
                    return val
                }
            }
        }
        return defaultFallback
    }

    static func needsVisualPolish(
        score: Double,
        telemetryErrors: [String],
        blankScreenDetected: Bool,
        layoutOverflowDetected: Bool
    ) -> Bool {
        blankScreenDetected || layoutOverflowDetected || !telemetryErrors.isEmpty || score < 8.0
    }

    static func allocateEphemeralLocalPort() -> Int? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }
        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else { return nil }
        return Int(UInt16(bigEndian: assigned.sin_port))
    }

    @MainActor
    static func runRuntimeQA(
        workspacePath: String,
        browser: BrowserAutomationService,
        providers: [APIProviderConfig],
        knownSecrets: [String] = [],
        agentName: String = "QA Denetçisi"
    ) async -> RuntimeQAChecklistReport {
        let plan = ProjectBuildProfile.resolvePlan(workspacePath: workspacePath)
        switch plan.platform {
        case .webFullstack, .reactNativeExpo:
            return await runWebRuntimeQA(
                workspacePath: workspacePath,
                plan: plan,
                browser: browser,
                providers: providers,
                knownSecrets: knownSecrets,
                agentName: agentName
            )
        case .iosSwiftUI, .iosGameSpriteKit, .iosGameRealityKit:
            return await runIOSSimulatorQA(
                workspacePath: workspacePath,
                plan: plan,
                providers: providers,
                knownSecrets: knownSecrets
            )
        case .macosApp, .swiftPackage, .flutterMobile, .androidNative, .unityMobile, .generic:
            if let cmd = plan.testCommand ?? plan.buildCommand {
                let isUnity = plan.platform == .unityMobile
                let res = await PowerShellTools.runCommand(
                    cmd,
                    workspacePath: workspacePath,
                    wrapWithRTK: !isUnity,
                    timeoutSeconds: isUnity ? 180 : 90
                )
                let score = res.succeeded ? 8.8 : 4.0
                return RuntimeQAChecklistReport(
                    platform: plan.platform,
                    passed: res.succeeded,
                    scoreOutOfTen: score,
                    screenshotPaths: [],
                    telemetryErrors: res.succeeded ? [] : [String(res.output.prefix(300))],
                    layoutOverflowDetected: false,
                    blankScreenDetected: false,
                    visionFeedback: res.output,
                    summary: res.succeeded
                        ? "✅ Runtime QA (\(plan.platform.displayLabel)): `\(cmd)` geçti (\(String(format: "%.1f", score))/10)."
                        : "❌ Runtime QA başarısız (`\(cmd)`): \(String(res.output.prefix(240)))"
                )
            }
            return RuntimeQAChecklistReport(
                platform: plan.platform,
                passed: false,
                scoreOutOfTen: 5.0,
                screenshotPaths: [],
                telemetryErrors: [plan.missingSDKGuidance ?? "Doğrulama komutu tespit edilemedi."],
                layoutOverflowDetected: false,
                blankScreenDetected: false,
                visionFeedback: plan.missingSDKGuidance ?? "",
                summary: "⚠️ Runtime QA atlandı: \(plan.missingSDKGuidance ?? "SDK/komut eksik")"
            )
        }
    }

    @MainActor
    private static func runWebRuntimeQA(
        workspacePath: String,
        plan: ResolvedBuildPlan,
        browser: BrowserAutomationService,
        providers: [APIProviderConfig],
        knownSecrets: [String],
        agentName: String
    ) async -> RuntimeQAChecklistReport {
        guard let port = allocateEphemeralLocalPort(),
              let rawCmd = plan.previewCommand else {
            return RuntimeQAChecklistReport(
                platform: plan.platform,
                passed: false,
                scoreOutOfTen: 5.0,
                screenshotPaths: [],
                telemetryErrors: ["Önizleme sunucu komutu veya boş port bulunamadı."],
                layoutOverflowDetected: false,
                blankScreenDetected: false,
                visionFeedback: "",
                summary: "⚠️ Web Runtime QA önizleme komutu tanımlı değil."
            )
        }

        let cmdLine: String
        if rawCmd.contains("{PORT}") {
            cmdLine = rawCmd.replacingOccurrences(of: "{PORT}", with: "\(port)")
        } else {
            cmdLine = "\(rawCmd) \(port)"
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-c", cmdLine]
        proc.currentDirectoryURL = URL(fileURLWithPath: workspacePath)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = PowerShellTools.extendedEnvPath()
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        var startedPID: pid_t = 0
        defer {
            if startedPID > 0 {
                PowerShellTools.killProcessTree(pid: startedPID)
                ProcessSupervisor.shared.unregister(pid: startedPID)
            }
            browser.setViewportSize(width: 1280, height: 820)
        }

        do {
            try proc.run()
            startedPID = proc.processIdentifier
            ProcessSupervisor.shared.register(
                pid: startedPID,
                label: "runtime_qa_preview",
                expectedExecutableSubstring: "zsh"
            )
        } catch {
            return RuntimeQAChecklistReport(
                platform: plan.platform,
                passed: false,
                scoreOutOfTen: 3.0,
                screenshotPaths: [],
                telemetryErrors: [error.localizedDescription],
                layoutOverflowDetected: false,
                blankScreenDetected: true,
                visionFeedback: "",
                summary: "❌ Önizleme sunucusu başlatılamadı: \(error.localizedDescription)"
            )
        }

        let targetURL = "http://127.0.0.1:\(port)/"
        var serverReady = false
        if let probeURL = URL(string: targetURL) {
            for _ in 0..<24 {
                if Task.isCancelled { break }
                var req = URLRequest(url: probeURL)
                req.timeoutInterval = 0.4
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...499).contains(http.statusCode) {
                    serverReady = true
                    break
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        guard serverReady else {
            return RuntimeQAChecklistReport(
                platform: plan.platform,
                passed: false,
                scoreOutOfTen: 2.0,
                screenshotPaths: [],
                telemetryErrors: ["Dev sunucusu 6 sn içinde 127.0.0.1:\(port) üzerinde yanıt vermedi (`\(cmdLine)`)."],
                layoutOverflowDetected: false,
                blankScreenDetected: true,
                visionFeedback: "",
                summary: "❌ Önizleme sunucusu yanıt vermedi (:\(port))."
            )
        }

        _ = browser.drainTelemetryErrors()
        let prevLocalNet = browser.allowLocalNetwork
        browser.allowLocalNetwork = true
        defer { browser.allowLocalNetwork = prevLocalNet }

        var capturedShots: [String] = []
        var blankDetected = false
        var overflowDetected = false

        let viewports: [(String, Int, Int)] = [
            ("desktop-1280", 1280, 800),
            ("mobile-390", 390, 844)
        ]
        for (label, w, h) in viewports {
            browser.setViewportSize(width: w, height: h)
            let nav = await browser.agentNavigate(to: targetURL, agentName: agentName)
            guard nav.succeeded else { continue }
            try? await Task.sleep(nanoseconds: 400_000_000)
            let layoutCheck = await browser.agentEvalJS(
                script: "return JSON.stringify({ overflowX: document.documentElement.scrollWidth > window.innerWidth + 2, bodyLen: (document.body.innerText || '').trim().length });",
                agentName: agentName
            )
            if layoutCheck.output.contains("\"overflowX\":true") {
                overflowDetected = true
            }
            let shot = await browser.agentScreenshot(label: "qa-\(label)", workspacePath: workspacePath, agentName: agentName)
            if shot.succeeded, !browser.lastScreenshotPath.isEmpty {
                capturedShots.append(browser.lastScreenshotPath)
                if let pngData = try? Data(contentsOf: URL(fileURLWithPath: browser.lastScreenshotPath)) {
                    let entropy = assessRenderVisualEntropy(imageData: pngData)
                    if entropy.isBlankOrFlat { blankDetected = true }
                }
            }
        }

        let errors = browser.drainTelemetryErrors()
        var visionCritique = ""
        var score: Double = (blankDetected ? 2.0 : 8.5) - Double(min(3, errors.count)) * 1.2 - (overflowDetected ? 1.5 : 0.0)
        if let firstShot = capturedShots.first {
            let rubricPrompt = """
            Bu uygulama ekran görüntüsünü 5 kritere göre değerlendir ve son satıra mutlaka `SCORE: X.X/10` yaz:
            1) Düzen & taşma/kesilme (overflow yok)
            2) Kontrast & okunabilirlik (WCAG AA)
            3) Tipografi & 8pt boşluk hiyerarşisi
            4) Kırık görsel / sahte yer tutucu yokluğu
            5) İlk ekran netliği & etkileşim hiyerarşisi
            """
            let mediaRes = await CapabilityBridgeService.analyzeMedia(
                filePath: firstShot,
                question: rubricPrompt,
                workspacePath: workspacePath,
                providers: providers,
                knownSecrets: knownSecrets
            )
            if mediaRes.succeeded {
                visionCritique = mediaRes.output
                let parsed = parseVisionScore(mediaRes.output, defaultFallback: max(1.0, score))
                score = blankDetected ? min(parsed, 3.0) : parsed
            }
        }

        let passed = !needsVisualPolish(
            score: score,
            telemetryErrors: errors,
            blankScreenDetected: blankDetected,
            layoutOverflowDetected: overflowDetected
        )
        let summary = "\(passed ? "✅" : "⚠️") Web Runtime QA: \(String(format: "%.1f", score))/10 · Hata: \(errors.count) · Taşma: \(overflowDetected ? "VAR" : "yok") · Boş ekran: \(blankDetected ? "EVET" : "yok")"
        return RuntimeQAChecklistReport(
            platform: plan.platform,
            passed: passed,
            scoreOutOfTen: score,
            screenshotPaths: capturedShots,
            telemetryErrors: errors,
            layoutOverflowDetected: overflowDetected,
            blankScreenDetected: blankDetected,
            visionFeedback: visionCritique,
            summary: summary
        )
    }

    private static func runIOSSimulatorQA(
        workspacePath: String,
        plan: ResolvedBuildPlan,
        providers: [APIProviderConfig],
        knownSecrets: [String]
    ) async -> RuntimeQAChecklistReport {
        guard let udid = plan.simulatorUDID, !udid.isEmpty else {
            return RuntimeQAChecklistReport(
                platform: plan.platform,
                passed: false,
                scoreOutOfTen: 5.0,
                screenshotPaths: [],
                telemetryErrors: ["Kullanılabilir iOS Simülatör bulunamadı."],
                layoutOverflowDetected: false,
                blankScreenDetected: false,
                visionFeedback: "",
                summary: "⚠️ iOS Simülatör QA atlandı: cihaz yok."
            )
        }

        let productsURL = URL(fileURLWithPath: workspacePath).appendingPathComponent(".build/DerivedData/Build/Products/Debug-iphonesimulator")
        let appURL = (try? FileManager.default.contentsOfDirectory(at: productsURL, includingPropertiesForKeys: nil))?
            .first(where: { $0.pathExtension == "app" })
        guard let appURL else {
            return RuntimeQAChecklistReport(
                platform: plan.platform,
                passed: false,
                scoreOutOfTen: 4.5,
                screenshotPaths: [],
                telemetryErrors: ["Simulator .app paketi bulunamadı (\(productsURL.path)). Önce build çalıştır."],
                layoutOverflowDetected: false,
                blankScreenDetected: false,
                visionFeedback: "",
                summary: "⚠️ iOS Simulator .app paketi yok."
            )
        }

        let infoPlistURL = appURL.appendingPathComponent("Info.plist")
        let plistDict = (try? Data(contentsOf: infoPlistURL)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let bundleId = (plistDict?["CFBundleIdentifier"] as? String) ?? "com.crimsstudio.app"

        let qUDID = PowerShellTools.shellSingleQuoted(udid)
        let qApp = PowerShellTools.shellSingleQuoted(appURL.path)
        let qBundle = PowerShellTools.shellSingleQuoted(bundleId)

        let shotDir = URL(fileURLWithPath: workspacePath).appendingPathComponent(".clawoffice-backups/ios-shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
        let shotPath = shotDir.appendingPathComponent("ios-\(Int(Date().timeIntervalSince1970)).png").path
        let qShot = PowerShellTools.shellSingleQuoted(shotPath)

        let launchCmd = "xcrun simctl boot \(qUDID) 2>/dev/null || true; xcrun simctl install \(qUDID) \(qApp) && xcrun simctl launch \(qUDID) \(qBundle) && sleep 2 && xcrun simctl io \(qUDID) screenshot \(qShot)"
        let launchRes = await PowerShellTools.runCommand(launchCmd, workspacePath: workspacePath, wrapWithRTK: false, timeoutSeconds: 45)

        var simErrors: [String] = []
        if !launchRes.succeeded {
            simErrors.append(String(launchRes.output.prefix(240)))
        }
        let logRes = await PowerShellTools.runCommand(
            "xcrun simctl spawn \(qUDID) log show --last 20s --style compact --predicate 'messageType == 17' 2>/dev/null | head -n 12",
            workspacePath: workspacePath,
            wrapWithRTK: false,
            timeoutSeconds: 15
        )
        let faultLines = logRes.output
            .components(separatedBy: .newlines)
            .filter { $0.contains("Fatal") || $0.contains("EXC_CRASH") || $0.contains(bundleId) }
        simErrors.append(contentsOf: faultLines)

        var blank = true
        var visionCritique = ""
        var score = launchRes.succeeded ? 8.2 : 3.5
        var paths: [String] = []
        if FileManager.default.fileExists(atPath: shotPath), let pngData = try? Data(contentsOf: URL(fileURLWithPath: shotPath)) {
            paths.append(shotPath)
            let entropy = assessRenderVisualEntropy(imageData: pngData)
            blank = entropy.isBlankOrFlat
            if blank { score = 2.5 }

            let isGamePlatform = (plan.platform == .iosGameSpriteKit || plan.platform == .iosGameRealityKit)
            let visionPrompt = isGamePlatform
                ? "iOS oyun ekran görüntüsünü sahne doluluğu (siyah/boş canvas olmaması), dokunmatik HUD okunabilirliği, renk kontrastı ve safe-area uyumu açısından 0-10 puanla; son satıra `SCORE: X.X/10` yaz."
                : "iOS ekran görüntüsünü HIG, boşluk, kontrast ve kırpılma açısından 0-10 puanla; son satıra `SCORE: X.X/10` yaz."
            let mediaRes = await CapabilityBridgeService.analyzeMedia(
                filePath: shotPath,
                question: visionPrompt,
                workspacePath: workspacePath,
                providers: providers,
                knownSecrets: knownSecrets
            )
            if mediaRes.succeeded {
                visionCritique = mediaRes.output
                score = blank ? min(score, 3.0) : parseVisionScore(mediaRes.output, defaultFallback: score)
            }
        }

        let passed = !needsVisualPolish(score: score, telemetryErrors: simErrors, blankScreenDetected: blank, layoutOverflowDetected: false)
        return RuntimeQAChecklistReport(
            platform: plan.platform,
            passed: passed,
            scoreOutOfTen: score,
            screenshotPaths: paths,
            telemetryErrors: simErrors,
            layoutOverflowDetected: false,
            blankScreenDetected: blank,
            visionFeedback: visionCritique,
            summary: "\(passed ? "✅" : "⚠️") iOS Simulator QA (\(plan.platform.displayLabel) · \(plan.simulatorName ?? udid)): \(String(format: "%.1f", score))/10 · Çökme/Hata: \(simErrors.count)"
        )
    }
}
