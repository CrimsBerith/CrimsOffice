import Foundation

struct SimDeviceInfo: Identifiable, Hashable, Codable, Sendable {
    let udid: String
    let name: String
    let runtime: String
    let state: String
    var isBooted: Bool { state.lowercased() == "booted" }
    var id: String { udid }
}

struct SDKEnvironmentSnapshot: Sendable {
    var hasXcodeGen: Bool = false
    var xcodeGenPath: String = ""
    var hasXcodeBuild: Bool = false
    var xcodeBuildPath: String = ""
    var hasSwift: Bool = false
    var swiftPath: String = ""
    var hasNode: Bool = false
    var nodePath: String = ""
    var npxPath: String = ""
    var hasFlutter: Bool = false
    var flutterPath: String = ""
    var hasADB: Bool = false
    var adbPath: String = ""
    var hasUnityEditor: Bool = false
    var unityEditorPath: String = ""
    var hasUnityIOSSupport: Bool = false
    var hasDotnet: Bool = false
    var dotnetPath: String = ""
    var availableIOSSimulators: [SimDeviceInfo] = []
    var probedAt: Date = Date()

    var preferredSimulator: SimDeviceInfo? {
        EnvironmentSDKProbe.preferredIOSSimulator(from: availableIOSSimulators)
    }

    var summaryLines: [String] {
        var parts: [String] = []
        parts.append("XcodeBuild: \(hasXcodeBuild ? "✅" : "❌")")
        parts.append("XcodeGen: \(hasXcodeGen ? "✅" : "❌")")
        parts.append("Node/npx: \(hasNode && !npxPath.isEmpty ? "✅" : "❌")")
        if let sim = preferredSimulator {
            parts.append("iOS Simülatör: ✅ \(sim.name) (\(sim.runtime))")
        } else {
            parts.append("iOS Simülatör: ❌")
        }
        parts.append("Flutter: \(hasFlutter ? "✅" : "⚠️ Kurulu değil")")
        parts.append("Android ADB: \(hasADB ? "✅" : "⚠️ Kurulu değil")")
        let unityLabel = hasUnityEditor ? (hasUnityIOSSupport ? "✅ (iOS)" : "✅") : "⚠️ Kurulu değil"
        parts.append("Unity Editor: \(unityLabel)")
        return parts
    }
}

enum EnvironmentSDKProbe {
    private final class CacheBox: @unchecked Sendable {
        let lock = NSLock()
        var snapshot: SDKEnvironmentSnapshot? = nil
    }

    private static let cache = CacheBox()

    static func current(forceRefresh: Bool = false) -> SDKEnvironmentSnapshot {
        cache.lock.lock()
        if !forceRefresh, let cached = cache.snapshot, Date().timeIntervalSince(cached.probedAt) < 30 {
            cache.lock.unlock()
            return cached
        }
        cache.lock.unlock()

        let snap = probeLiveEnvironment()
        cache.lock.lock()
        cache.snapshot = snap
        cache.lock.unlock()
        return snap
    }

    /// Returns true when the binary path points to the standalone `unity` CLI wrapper rather than the Unity Editor executable.
    static func isStandaloneUnityCLIBinary(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("/.unity/bin/") {
            return true
        }
        return URL(fileURLWithPath: trimmed).lastPathComponent == "unity" && !trimmed.contains(".app/Contents/MacOS/")
    }

    /// Reads `m_EditorVersion` from `ProjectSettings/ProjectVersion.txt` when present.
    static func readUnityProjectVersion(workspacePath: String) -> String? {
        let versionURL = URL(fileURLWithPath: workspacePath).appendingPathComponent("ProjectSettings/ProjectVersion.txt")
        guard let raw = try? String(contentsOf: versionURL, encoding: .utf8) else { return nil }
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("m_EditorVersion:") {
                let ver = trimmed.dropFirst("m_EditorVersion:".count).trimmingCharacters(in: .whitespaces)
                if !ver.isEmpty { return ver }
            }
        }
        return nil
    }

    /// Extracts the Unity Editor version from a Hub install path such as `.../Hub/Editor/6000.6.11f1/Unity.app/Contents/MacOS/Unity`.
    static func detectedUnityEditorVersion(from editorPath: String) -> String? {
        let parts = URL(fileURLWithPath: editorPath).pathComponents
        guard let editorIdx = parts.firstIndex(of: "Editor"), editorIdx + 1 < parts.count else { return nil }
        let candidate = parts[editorIdx + 1]
        return candidate.first?.isNumber == true ? candidate : nil
    }

    /// Checks whether the `iOSSupport` PlaybackEngine module is installed next to the resolved Unity Editor.
    static func hasUnityIOSSupport(editorPath: String) -> Bool {
        let trimmed = editorPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("Unity.app/Contents/MacOS/Unity") else { return false }
        let versionDir = URL(fileURLWithPath: trimmed)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let iosSupport = versionDir.appendingPathComponent("PlaybackEngines/iOSSupport").path
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: iosSupport, isDirectory: &isDir) && isDir.boolValue
    }

    static func probeUnityEditorExecutable(preferredVersion: String? = nil) -> String {
        let fm = FileManager.default
        if let envEditor = ProcessInfo.processInfo.environment["UNITY_EDITOR_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envEditor.isEmpty,
           !isStandaloneUnityCLIBinary(envEditor),
           fm.isExecutableFile(atPath: envEditor) {
            return envEditor
        }
        let home = fm.homeDirectoryForCurrentUser.path
        let hubRoots = [
            "/Applications/Unity/Hub/Editor",
            home + "/Applications/Unity/Hub/Editor",
            "/Volumes/DATA/Unity/Hub/Editor"
        ]
        if let preferred = preferredVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
            for hubRoot in hubRoots {
                let exact = URL(fileURLWithPath: hubRoot)
                    .appendingPathComponent(preferred)
                    .appendingPathComponent("Unity.app/Contents/MacOS/Unity")
                    .path
                if fm.isExecutableFile(atPath: exact) {
                    return exact
                }
            }
        }
        for hubRoot in hubRoots {
            if let versions = try? fm.contentsOfDirectory(atPath: hubRoot) {
                for ver in versions.sorted(by: >) {
                    let candidate = URL(fileURLWithPath: hubRoot)
                        .appendingPathComponent(ver)
                        .appendingPathComponent("Unity.app/Contents/MacOS/Unity")
                        .path
                    if fm.isExecutableFile(atPath: candidate) {
                        return candidate
                    }
                }
            }
        }
        for fixed in ["/Applications/Unity/Unity.app/Contents/MacOS/Unity", home + "/Applications/Unity/Unity.app/Contents/MacOS/Unity"] {
            if fm.isExecutableFile(atPath: fixed) {
                return fixed
            }
        }
        for binName in ["unity-editor", "unity"] {
            let candidate = PowerShellTools.which(binName).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty && !isStandaloneUnityCLIBinary(candidate) && fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return ""
    }

    private static func probeLiveEnvironment() -> SDKEnvironmentSnapshot {
        var snap = SDKEnvironmentSnapshot()
        snap.xcodeGenPath = PowerShellTools.which("xcodegen")
        snap.hasXcodeGen = !snap.xcodeGenPath.isEmpty
        snap.xcodeBuildPath = PowerShellTools.which("xcodebuild")
        snap.hasXcodeBuild = !snap.xcodeBuildPath.isEmpty
        snap.swiftPath = PowerShellTools.which("swift")
        snap.hasSwift = !snap.swiftPath.isEmpty
        snap.nodePath = PowerShellTools.which("node")
        snap.npxPath = PowerShellTools.which("npx")
        snap.hasNode = !snap.nodePath.isEmpty
        snap.flutterPath = PowerShellTools.which("flutter")
        snap.hasFlutter = !snap.flutterPath.isEmpty
        snap.adbPath = PowerShellTools.which("adb").trimmingCharacters(in: .whitespacesAndNewlines)
        snap.hasADB = !snap.adbPath.isEmpty
        snap.unityEditorPath = probeUnityEditorExecutable()
        snap.hasUnityEditor = !snap.unityEditorPath.isEmpty
        snap.hasUnityIOSSupport = hasUnityIOSSupport(editorPath: snap.unityEditorPath)
        snap.dotnetPath = PowerShellTools.which("dotnet").trimmingCharacters(in: .whitespacesAndNewlines)
        snap.hasDotnet = !snap.dotnetPath.isEmpty

        let xcrunPath = PowerShellTools.which("xcrun")
        if !xcrunPath.isEmpty {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: xcrunPath)
            proc.arguments = ["simctl", "list", "devices", "available", "-j"]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            proc.standardInput = FileHandle.nullDevice
            let exited = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in exited.signal() }
            if (try? proc.run()) != nil {
                // simctl can hang when CoreSimulatorService is wedged: read in the background and give up after 15 s
                final class OutBox: @unchecked Sendable { var data = Data() }
                let outBox = OutBox()
                let readDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .utility).async {
                    outBox.data = PowerShellTools.readBoundedPipeData(from: outPipe.fileHandleForReading, maxBytes: 4_194_304).data
                    readDone.signal()
                }
                if exited.wait(timeout: .now() + 15) == .timedOut {
                    PowerShellTools.killProcessTree(pid: proc.processIdentifier)
                    _ = readDone.wait(timeout: .now() + 1)
                } else if readDone.wait(timeout: .now() + 2) == .success, proc.terminationStatus == 0 {
                    snap.availableIOSSimulators = parseSimctlJSON(outBox.data)
                }
            }
        }
        snap.probedAt = Date()
        return snap
    }

    static func parseSimctlJSON(_ data: Data) -> [SimDeviceInfo] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devicesByRuntime = root["devices"] as? [String: [[String: Any]]] else {
            return []
        }
        var results: [SimDeviceInfo] = []
        for (rawRuntime, list) in devicesByRuntime {
            let cleanRuntime = rawRuntime
                .replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "")
                .replacingOccurrences(of: "-", with: " ")
            guard cleanRuntime.lowercased().contains("ios") else { continue }
            for item in list {
                let isAvailable = (item["isAvailable"] as? Bool) ?? true
                guard isAvailable,
                      let udid = item["udid"] as? String, !udid.isEmpty,
                      let name = item["name"] as? String, !name.isEmpty else {
                    continue
                }
                let state = (item["state"] as? String) ?? "Shutdown"
                results.append(SimDeviceInfo(udid: udid, name: name, runtime: cleanRuntime, state: state))
            }
        }
        return results.sorted { lhs, rhs in
            if lhs.isBooted != rhs.isBooted { return lhs.isBooted && !rhs.isBooted }
            if lhs.runtime != rhs.runtime { return lhs.runtime > rhs.runtime }
            return lhs.name < rhs.name
        }
    }

    static func preferredIOSSimulator(from devices: [SimDeviceInfo]) -> SimDeviceInfo? {
        if let booted = devices.first(where: { $0.isBooted && $0.name.lowercased().contains("iphone") }) {
            return booted
        }
        if let iphonePro = devices.first(where: { $0.name.lowercased().contains("iphone") && $0.name.lowercased().contains("pro") }) {
            return iphonePro
        }
        return devices.first(where: { $0.name.lowercased().contains("iphone") }) ?? devices.first
    }
}

struct ResolvedBuildPlan: Sendable {
    let platform: AppPlatformKind
    let buildCommand: String?
    let testCommand: String?
    let previewCommand: String?
    let missingSDKGuidance: String?
    let simulatorUDID: String?
    let simulatorName: String?
}

enum ProjectBuildProfile {
    static func detectSchemeName(workspacePath: String) -> String? {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: workspacePath)

        // 1. Parse `project.yml` (XcodeGen) `targets:` / `name:` cleanly
        let ymlURL = root.appendingPathComponent("project.yml")
        if let yml = try? String(contentsOf: ymlURL, encoding: .utf8) {
            var inTargets = false
            for rawLine in yml.components(separatedBy: .newlines) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed == "targets:" {
                    inTargets = true
                    continue
                }
                if inTargets {
                    if !rawLine.hasPrefix(" ") && !rawLine.hasPrefix("\t") && !trimmed.isEmpty {
                        inTargets = false
                    } else if rawLine.hasPrefix("  ") && !rawLine.hasPrefix("    ") && trimmed.hasSuffix(":") {
                        let cand = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                        if !cand.isEmpty && !cand.lowercased().contains("test") {
                            return cand
                        }
                    }
                }
            }
            for rawLine in yml.components(separatedBy: .newlines) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("name:") {
                    let cand = trimmed.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if !cand.isEmpty { return cand }
                }
            }
        }

        // 2. Inspect existing `.xcodeproj/xcshareddata/xcschemes/*.xcscheme`
        if let entries = try? fm.contentsOfDirectory(atPath: workspacePath),
           let projName = entries.first(where: { $0.hasSuffix(".xcodeproj") }) {
            let schemesDir = root.appendingPathComponent(projName).appendingPathComponent("xcshareddata/xcschemes")
            if let schemes = try? fm.contentsOfDirectory(atPath: schemesDir.path),
               let first = schemes.first(where: { $0.hasSuffix(".xcscheme") }) {
                return String(first.dropLast(".xcscheme".count))
            }
            return String(projName.dropLast(".xcodeproj".count))
        }
        return nil
    }

    static func resolvePlan(
        workspacePath: String,
        customOverride: String = "",
        sdk: SDKEnvironmentSnapshot? = nil
    ) -> ResolvedBuildPlan {
        let trimmedOverride = customOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let platform = AppPlatformKind.detect(workspacePath: workspacePath)
        let envSDK = sdk ?? EnvironmentSDKProbe.current()
        let fm = FileManager.default
        let root = URL(fileURLWithPath: workspacePath)
        let has: (String) -> Bool = { fm.fileExists(atPath: root.appendingPathComponent($0).path) }

        if !trimmedOverride.isEmpty {
            return ResolvedBuildPlan(
                platform: platform,
                buildCommand: trimmedOverride,
                testCommand: nil,
                previewCommand: nil,
                missingSDKGuidance: nil,
                simulatorUDID: envSDK.preferredSimulator?.udid,
                simulatorName: envSDK.preferredSimulator?.name
            )
        }

        switch platform {
        case .iosSwiftUI, .iosGameSpriteKit, .iosGameRealityKit:
            let scheme = detectSchemeName(workspacePath: workspacePath) ?? root.lastPathComponent
            let genPrefix = has("project.yml") ? (envSDK.hasXcodeGen ? "xcodegen generate && " : "") : ""
            if has("project.yml") && !envSDK.hasXcodeGen {
                return ResolvedBuildPlan(
                    platform: platform,
                    buildCommand: nil,
                    testCommand: nil,
                    previewCommand: nil,
                    missingSDKGuidance: "project.yml algılandı ancak `xcodegen` bulunamadı. Kurmak için: brew install xcodegen",
                    simulatorUDID: envSDK.preferredSimulator?.udid,
                    simulatorName: envSDK.preferredSimulator?.name
                )
            }
            guard envSDK.hasXcodeBuild else {
                return ResolvedBuildPlan(
                    platform: platform, buildCommand: nil, testCommand: nil, previewCommand: nil,
                    missingSDKGuidance: "`xcodebuild` bulunamadı. Xcode ve Command Line Tools kurulumu gerekli.",
                    simulatorUDID: nil, simulatorName: nil
                )
            }
            let sim = envSDK.preferredSimulator
            let dest = sim.map { "platform=iOS Simulator,id=\($0.udid)" } ?? "generic/platform=iOS Simulator"
            let quotedScheme = PowerShellTools.shellSingleQuoted(scheme)
            let buildCmd = "\(genPrefix)xcodebuild -scheme \(quotedScheme) -sdk iphonesimulator -destination '\(dest)' -derivedDataPath .build/DerivedData -quiet build"
            let testCmd = sim != nil
                ? "\(genPrefix)xcodebuild -scheme \(quotedScheme) -sdk iphonesimulator -destination '\(dest)' -derivedDataPath .build/DerivedData -quiet test"
                : nil
            return ResolvedBuildPlan(
                platform: platform,
                buildCommand: buildCmd,
                testCommand: testCmd,
                previewCommand: nil,
                missingSDKGuidance: nil,
                simulatorUDID: sim?.udid,
                simulatorName: sim?.name
            )

        case .swiftPackage:
            return ResolvedBuildPlan(
                platform: .swiftPackage,
                buildCommand: "swift build",
                testCommand: "swift test",
                previewCommand: nil,
                missingSDKGuidance: envSDK.hasSwift ? nil : "`swift` CLI bulunamadı.",
                simulatorUDID: nil,
                simulatorName: nil
            )

        case .macosApp:
            if has("Package.swift") {
                return ResolvedBuildPlan(
                    platform: .macosApp,
                    buildCommand: "swift build",
                    testCommand: "swift test",
                    previewCommand: nil,
                    missingSDKGuidance: nil,
                    simulatorUDID: nil,
                    simulatorName: nil
                )
            }
            let genPrefix = has("project.yml") && envSDK.hasXcodeGen ? "xcodegen generate && " : ""
            if has("project.yml") && !envSDK.hasXcodeGen {
                return ResolvedBuildPlan(
                    platform: .macosApp, buildCommand: nil, testCommand: nil, previewCommand: nil,
                    missingSDKGuidance: "`xcodegen` bulunamadı. Kurmak için: brew install xcodegen",
                    simulatorUDID: nil, simulatorName: nil
                )
            }
            let schemeArg = detectSchemeName(workspacePath: workspacePath).map { "-scheme \(PowerShellTools.shellSingleQuoted($0)) " } ?? ""
            return ResolvedBuildPlan(
                platform: .macosApp,
                buildCommand: "\(genPrefix)xcodebuild \(schemeArg)-quiet",
                testCommand: "\(genPrefix)xcodebuild \(schemeArg)test -quiet",
                previewCommand: nil,
                missingSDKGuidance: envSDK.hasXcodeBuild ? nil : "`xcodebuild` bulunamadı.",
                simulatorUDID: nil,
                simulatorName: nil
            )

        case .webFullstack, .reactNativeExpo:
            let pkgObj: [String: Any] = {
                guard let data = try? Data(contentsOf: root.appendingPathComponent("package.json")),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
                return obj
            }()
            let scripts = (pkgObj["scripts"] as? [String: Any]) ?? [:]
            let hasTS = has("tsconfig.json")
            let rawBuild = scripts["build"] as? String
            let tsCheckPrefix = (hasTS && !(rawBuild ?? "").contains("tsc")) ? "npx tsc --noEmit && " : ""
            let buildCmd: String
            if platform == .reactNativeExpo {
                buildCmd = rawBuild != nil ? "\(tsCheckPrefix)npm run build" : "\(tsCheckPrefix)npx expo export --platform web"
            } else {
                buildCmd = rawBuild != nil ? "\(tsCheckPrefix)npm run build" : (hasTS ? "npx tsc --noEmit" : "npm run build")
            }
            let testCmd: String? = (scripts["test"] as? String).map { s in
                s.contains("no test specified") ? nil : "npm test -- --watchAll=false"
            } ?? nil
            let previewCmd: String?
            if platform == .reactNativeExpo {
                previewCmd = "npx expo start --web --port"
            } else if scripts["dev"] != nil {
                previewCmd = "npm run dev -- --port"
            } else if scripts["preview"] != nil {
                previewCmd = "npm run preview -- --port"
            } else if scripts["start"] != nil {
                previewCmd = "PORT={PORT} npm run start"
            } else {
                previewCmd = nil
            }
            return ResolvedBuildPlan(
                platform: platform,
                buildCommand: envSDK.hasNode ? buildCmd : nil,
                testCommand: envSDK.hasNode ? testCmd : nil,
                previewCommand: envSDK.hasNode ? previewCmd : nil,
                missingSDKGuidance: envSDK.hasNode ? nil : "`node` / `npm` bulunamadı. Kurmak için: brew install node",
                simulatorUDID: envSDK.preferredSimulator?.udid,
                simulatorName: envSDK.preferredSimulator?.name
            )

        case .flutterMobile:
            guard envSDK.hasFlutter else {
                return ResolvedBuildPlan(
                    platform: .flutterMobile,
                    buildCommand: nil,
                    testCommand: nil,
                    previewCommand: nil,
                    missingSDKGuidance: "Flutter SDK bu Mac'te kurulu değil. Kurmak için: `brew install --cask flutter && flutter doctor` veya iOS SwiftUI / Expo Web profilini seçin.",
                    simulatorUDID: envSDK.preferredSimulator?.udid,
                    simulatorName: envSDK.preferredSimulator?.name
                )
            }
            return ResolvedBuildPlan(
                platform: .flutterMobile,
                buildCommand: "flutter analyze && flutter test",
                testCommand: "flutter test",
                previewCommand: nil,
                missingSDKGuidance: nil,
                simulatorUDID: envSDK.preferredSimulator?.udid,
                simulatorName: envSDK.preferredSimulator?.name
            )

        case .androidNative:
            let hasWrapper = fm.isExecutableFile(atPath: root.appendingPathComponent("gradlew").path)
            let gradleBin = hasWrapper ? "./gradlew" : "gradle"
            let guidance = envSDK.hasADB ? nil : "Android SDK / `adb` bulunamadı (Kurulum: `brew install --cask android-platform-tools`)."
            return ResolvedBuildPlan(
                platform: .androidNative,
                buildCommand: "\(gradleBin) testDebugUnitTest assembleDebug",
                testCommand: "\(gradleBin) testDebugUnitTest",
                previewCommand: nil,
                missingSDKGuidance: guidance,
                simulatorUDID: nil,
                simulatorName: nil
            )

        case .unityMobile:
            let resolvedUnityPath: String = {
                if sdk == nil,
                   let projVer = EnvironmentSDKProbe.readUnityProjectVersion(workspacePath: workspacePath) {
                    let matched = EnvironmentSDKProbe.probeUnityEditorExecutable(preferredVersion: projVer)
                    if !matched.isEmpty { return matched }
                }
                return envSDK.unityEditorPath
            }()
            if (envSDK.hasUnityEditor || !resolvedUnityPath.isEmpty), !resolvedUnityPath.isEmpty {
                let qUnity = PowerShellTools.shellSingleQuoted(resolvedUnityPath)
                let hasCrimsBuild = has("Assets/Editor/CrimsBuild.cs") || {
                    let assetsDir = root.appendingPathComponent("Assets")
                    guard let e = fm.enumerator(at: assetsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return false }
                    for case let item as URL in e where item.lastPathComponent == "CrimsBuild.cs" {
                        return true
                    }
                    return false
                }()
                let compileCmd = hasCrimsBuild
                    ? "\(qUnity) -batchmode -nographics -quit -projectPath . -executeMethod CrimsBuild.ValidateCompile -logFile -"
                    : "\(qUnity) -batchmode -nographics -quit -projectPath . -logFile -"
                let testCmd = "mkdir -p .build && \(qUnity) -batchmode -nographics -projectPath . -runTests -testPlatform EditMode -testResults .build/unity-test-results.xml -logFile -"
                return ResolvedBuildPlan(
                    platform: .unityMobile,
                    buildCommand: compileCmd,
                    testCommand: testCmd,
                    previewCommand: nil,
                    missingSDKGuidance: nil,
                    simulatorUDID: envSDK.preferredSimulator?.udid,
                    simulatorName: envSDK.preferredSimulator?.name
                )
            }
            if envSDK.hasDotnet,
               let csproj = (try? fm.contentsOfDirectory(atPath: workspacePath))?.first(where: { $0.hasSuffix(".csproj") || $0.hasSuffix(".sln") }) {
                return ResolvedBuildPlan(
                    platform: .unityMobile,
                    buildCommand: "dotnet build \(PowerShellTools.shellSingleQuoted(csproj)) --nologo",
                    testCommand: nil,
                    previewCommand: nil,
                    missingSDKGuidance: "Unity Editor bulunamadı; yalnız C# doğrulaması `dotnet` ile yapılabilir. Tam iOS IL2CPP build için Unity Hub + Unity Editor (iOS Build Support) kurun.",
                    simulatorUDID: nil,
                    simulatorName: nil
                )
            }
            return ResolvedBuildPlan(
                platform: .unityMobile,
                buildCommand: nil,
                testCommand: nil,
                previewCommand: nil,
                missingSDKGuidance: "Unity Editor veya `dotnet` CLI bulunamadı. Kurmak için: `brew install --cask unity-hub` ardından Unity Hub içinden LTS Editor + iOS Build Support (IL2CPP) ekleyin.",
                simulatorUDID: nil,
                simulatorName: nil
            )

        case .generic:
            if has("Cargo.toml") {
                return ResolvedBuildPlan(platform: .generic, buildCommand: "cargo check", testCommand: "cargo test", previewCommand: nil, missingSDKGuidance: nil, simulatorUDID: nil, simulatorName: nil)
            }
            if has("pyproject.toml") {
                return ResolvedBuildPlan(platform: .generic, buildCommand: "pytest -q", testCommand: "pytest -q", previewCommand: nil, missingSDKGuidance: nil, simulatorUDID: nil, simulatorName: nil)
            }
            if has("Makefile") {
                return ResolvedBuildPlan(platform: .generic, buildCommand: "make", testCommand: "make test", previewCommand: nil, missingSDKGuidance: nil, simulatorUDID: nil, simulatorName: nil)
            }
            if has("build_app.sh") {
                return ResolvedBuildPlan(platform: .generic, buildCommand: "./build_app.sh", testCommand: nil, previewCommand: nil, missingSDKGuidance: nil, simulatorUDID: nil, simulatorName: nil)
            }
            if has("index.html") {
                return ResolvedBuildPlan(platform: .webFullstack, buildCommand: nil, testCommand: nil, previewCommand: "python3 -m http.server", missingSDKGuidance: nil, simulatorUDID: nil, simulatorName: nil)
            }
            return ResolvedBuildPlan(platform: .generic, buildCommand: nil, testCommand: nil, previewCommand: nil, missingSDKGuidance: nil, simulatorUDID: nil, simulatorName: nil)
        }
    }
}

enum AppProjectScaffold {
    static func scaffold(
        appName: String,
        platform: AppPlatformKind,
        at directoryURL: URL
    ) -> (succeeded: Bool, createdFiles: [String], message: String) {
        let fm = FileManager.default
        let cleanName = appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "CrimsApp" : appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let typeSafeName = cleanName
            .replacingOccurrences(of: #"[^A-Za-z0-9]"#, with: "", options: .regularExpression)
        let identifier = typeSafeName.isEmpty ? "CrimsApp" : typeSafeName
        let bundleSuffix = identifier.lowercased()

        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var created: [String] = []

            func write(_ relPath: String, _ content: String) throws {
                let target = directoryURL.appendingPathComponent(relPath)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !fm.fileExists(atPath: target.path) {
                    try content.write(to: target, atomically: true, encoding: .utf8)
                    created.append(relPath)
                }
            }

            try write(".gitignore", ".build/\nnode_modules/\nDerivedData/\ndist/\n.expo/\n.DS_Store\n*.xcuserstate\n")
            try write("AGENTS.md", """
            # \(cleanName) — Mühendislik Kuralları

            - Hedef Platform: `\(platform.displayLabel)` (`\(platform.rawValue)`)
            - Her önemli kod değişikliğinden sonra derleme, birim testi ve arayüz önizleme doğrulamasını çalıştır.
            - Tasarımda 4/8pt boşluk ölçeği, yüksek kontrast (WCAG AA) ve boş/yükleniyor/hata durumlarını eksiksiz uygula.
            """)

            switch platform {
            case .iosSwiftUI:
                try write("project.yml", """
                name: \(identifier)
                options:
                  bundleIdPrefix: com.crimsstudio
                targets:
                  \(identifier):
                    type: application
                    platform: iOS
                    deploymentTarget: "18.0"
                    sources:
                      - Sources
                    settings:
                      base:
                        PRODUCT_BUNDLE_IDENTIFIER: com.crimsstudio.\(bundleSuffix)
                        GENERATE_INFOPLIST_FILE: YES
                        INFOPLIST_KEY_UIApplicationSceneManifest_Generation: YES
                        INFOPLIST_KEY_UILaunchScreen_Generation: YES
                        SWIFT_VERSION: 5.9
                """)
                try write("Sources/AppMain.swift", """
                import SwiftUI

                @main
                struct \(identifier)App: App {
                    var body: some Scene {
                        WindowGroup {
                            ContentView()
                        }
                    }
                }
                """)
                try write("Sources/ContentView.swift", """
                import SwiftUI

                struct ContentView: View {
                    var body: some View {
                        NavigationStack {
                            VStack(spacing: 16) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 44))
                                    .foregroundStyle(.tint)
                                Text("\(cleanName)")
                                    .font(.largeTitle.bold())
                                Text("Crims Office App Stüdyo tarafından başlatıldı.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(24)
                            .navigationTitle("\(cleanName)")
                        }
                    }
                }
                """)
                try write("Sources/PrivacyInfo.xcprivacy", """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict>
                    <key>NSPrivacyAccessedAPITypes</key><array/>
                </dict></plist>
                """)

            case .iosGameSpriteKit, .iosGameRealityKit:
                let engineKind = platform == .iosGameSpriteKit ? "SpriteKit" : "RealityKit"
                try write("project.yml", """
                name: \(identifier)
                options:
                  bundleIdPrefix: com.crimsstudio
                targets:
                  \(identifier):
                    type: application
                    platform: iOS
                    deploymentTarget: "18.0"
                    sources:
                      - Sources
                    settings:
                      base:
                        PRODUCT_BUNDLE_IDENTIFIER: com.crimsstudio.\(bundleSuffix)
                        GENERATE_INFOPLIST_FILE: YES
                        INFOPLIST_KEY_UIApplicationSceneManifest_Generation: YES
                        INFOPLIST_KEY_UILaunchScreen_Generation: YES
                        INFOPLIST_KEY_UIStatusBarHidden: YES
                        SWIFT_VERSION: 5.9
                        # iOS Game Engine: \(engineKind)
                  \(identifier)Tests:
                    type: bundle.unit-test
                    platform: iOS
                    deploymentTarget: "18.0"
                    sources:
                      - Tests
                    dependencies:
                      - target: \(identifier)
                    settings:
                      base:
                        GENERATE_INFOPLIST_FILE: YES
                        SWIFT_VERSION: 5.9
                schemes:
                  \(identifier):
                    build:
                      targets:
                        \(identifier): all
                        \(identifier)Tests: [test]
                    test:
                      targets:
                        - \(identifier)Tests
                """)
                try write("Sources/AppMain.swift", """
                import SwiftUI

                @main
                struct \(identifier)App: App {
                    @State private var session = GameSessionModel()
                    @State private var services = GameServicesCoordinator()

                    var body: some Scene {
                        WindowGroup {
                            ContentView(session: session, services: services)
                                .task {
                                    await services.startLifecycle()
                                }
                        }
                    }
                }
                """)
                try write("Sources/Core/GameConfig.swift", """
                import Foundation
                import Observation

                enum GameLoopTuning {
                    static let maxDeltaTime: TimeInterval = 1.0 / 30.0
                    static let baseHitPoints: Int = 10
                    static let maxComboMultiplier: Int = 8

                    static func clampedDeltaTime(_ rawDelta: TimeInterval) -> TimeInterval {
                        guard rawDelta.isFinite, rawDelta > 0 else { return 0 }
                        return min(rawDelta, maxDeltaTime)
                    }

                    static func scoreDelta(combo: Int) -> Int {
                        baseHitPoints * min(max(1, combo), maxComboMultiplier)
                    }
                }

                @Observable
                @MainActor
                final class GameSessionModel {
                    var score: Int = 0
                    var bestScore: Int = 0
                    var combo: Int = 1
                    var softCurrency: Int = 0
                    var isPaused: Bool = false
                    var isGameOver: Bool = false
                    var hapticsEnabled: Bool = true
                    var roundTimeRemaining: TimeInterval = 45.0

                    func recordHit() {
                        guard !isPaused, !isGameOver else { return }
                        let gained = GameLoopTuning.scoreDelta(combo: combo)
                        score += gained
                        softCurrency += max(1, gained / 10)
                        combo = min(GameLoopTuning.maxComboMultiplier, combo + 1)
                        if score > bestScore { bestScore = score }
                    }

                    func resetCombo() {
                        combo = 1
                    }

                    func restart() {
                        score = 0
                        combo = 1
                        roundTimeRemaining = 45.0
                        isPaused = false
                        isGameOver = false
                    }
                }
                """)
                try write("Sources/Core/HapticAudioJuice.swift", """
                import AudioToolbox
                import CoreHaptics
                import Foundation
                #if canImport(UIKit)
                import UIKit
                #endif

                @MainActor
                final class HapticAudioJuice {
                    static let shared = HapticAudioJuice()
                    private var engine: CHHapticEngine?
                    private var lastSoundAt: TimeInterval = 0

                    private init() {
                        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
                        engine = try? CHHapticEngine()
                        try? engine?.start()
                    }

                    func playHitFeedback(enabled: Bool, combo: Int) {
                        guard enabled else { return }
                        #if canImport(UIKit)
                        let style: UIImpactFeedbackGenerator.FeedbackStyle = combo >= 4 ? .heavy : .medium
                        UIImpactFeedbackGenerator(style: style).impactOccurred()
                        #endif
                        let now = Date().timeIntervalSince1970
                        if now - lastSoundAt >= 0.06 {
                            lastSoundAt = now
                            AudioServicesPlaySystemSound(1104)
                        }
                    }
                }
                """)
                try write("Sources/Services/GameServices.swift", """
                import Foundation
                import GameKit
                import Observation
                import StoreKit

                @Observable
                @MainActor
                final class GameServicesCoordinator {
                    var isGameCenterAuthenticated = false
                    var adsRemoved = false
                    var storeStatusNote = "StoreKit 2 hazır"
                    private var updatesTask: Task<Void, Never>?

                    func startLifecycle() async {
                        if updatesTask == nil {
                            updatesTask = Task.detached(priority: .background) {
                                for await result in Transaction.updates {
                                    if case .verified(let tx) = result {
                                        await tx.finish()
                                    }
                                }
                            }
                        }
                        await refreshEntitlements()
                        authenticateGameCenter()
                    }

                    func refreshEntitlements() async {
                        for await result in Transaction.currentEntitlements {
                            if case .verified(let tx) = result, tx.productID.contains("remove_ads") {
                                adsRemoved = true
                            }
                        }
                    }

                    private func authenticateGameCenter() {
                        GKLocalPlayer.local.authenticateHandler = { _, error in
                            Task { @MainActor [weak self] in
                                self?.isGameCenterAuthenticated = (error == nil && GKLocalPlayer.local.isAuthenticated)
                            }
                        }
                    }
                }
                """)
                if platform == .iosGameSpriteKit {
                    try write("Sources/Game/MainGameScene.swift", """
                    import SpriteKit
                    import UIKit

                    final class MainGameScene: SKScene {
                        var onHitTarget: (() -> Void)?
                        var onMissTarget: (() -> Void)?
                        var isGameplayPaused: Bool = false

                        private var lastUpdateTime: TimeInterval = 0
                        private var spawnAccumulator: TimeInterval = 0
                        private var targetPool: [SKShapeNode] = []

                        override func didMove(to view: SKView) {
                            backgroundColor = UIColor(red: 0.05, green: 0.08, blue: 0.16, alpha: 1.0)
                            scaleMode = .resizeFill
                            spawnInitialOrbs()
                        }

                        private func spawnInitialOrbs() {
                            guard targetPool.isEmpty else { return }
                            for _ in 0..<5 {
                                let node = SKShapeNode(circleOfRadius: 28)
                                node.fillColor = UIColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
                                node.strokeColor = .white
                                node.lineWidth = 2.5
                                node.name = "target_orb"
                                addChild(node)
                                reposition(node)
                                targetPool.append(node)
                            }
                        }

                        private func reposition(_ node: SKShapeNode) {
                            let margin: CGFloat = 52
                            let maxX = max(margin + 1, size.width - margin)
                            let maxY = max(margin + 80, size.height - 130)
                            node.position = CGPoint(
                                x: CGFloat.random(in: margin...maxX),
                                y: CGFloat.random(in: margin...maxY)
                            )
                            node.setScale(0.6)
                            node.run(.scale(to: 1.0, duration: 0.16))
                        }

                        override func update(_ currentTime: TimeInterval) {
                            if isGameplayPaused {
                                lastUpdateTime = currentTime
                                return
                            }
                            if lastUpdateTime == 0 {
                                lastUpdateTime = currentTime
                                return
                            }
                            let dt = GameLoopTuning.clampedDeltaTime(currentTime - lastUpdateTime)
                            lastUpdateTime = currentTime
                            spawnAccumulator += dt
                            for (idx, orb) in targetPool.enumerated() {
                                let drift = CGFloat(sin(currentTime * 2.0 + Double(idx)) * 34.0 * dt)
                                orb.position.x = min(max(36, orb.position.x + drift), max(40, size.width - 36))
                            }
                        }

                        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
                            guard !isGameplayPaused, let touch = touches.first else { return }
                            let location = touch.location(in: self)
                            if let hit = nodes(at: location).first(where: { $0.name == "target_orb" }) as? SKShapeNode {
                                emitBurst(at: hit.position)
                                reposition(hit)
                                onHitTarget?()
                            } else {
                                onMissTarget?()
                            }
                        }

                        private func emitBurst(at point: CGPoint) {
                            let ring = SKShapeNode(circleOfRadius: 16)
                            ring.position = point
                            ring.strokeColor = UIColor(red: 0.98, green: 0.75, blue: 0.14, alpha: 1.0)
                            ring.lineWidth = 3.0
                            addChild(ring)
                            ring.run(.sequence([
                                .group([.scale(to: 2.6, duration: 0.22), .fadeOut(withDuration: 0.22)]),
                                .removeFromParent()
                            ]))
                        }
                    }
                    """)
                    try write("Sources/HUD/ContentView.swift", """
                    import SpriteKit
                    import SwiftUI

                    struct ContentView: View {
                        @Bindable var session: GameSessionModel
                        @Bindable var services: GameServicesCoordinator
                        @State private var scene: MainGameScene = {
                            let s = MainGameScene()
                            s.size = CGSize(width: 400, height: 800)
                            s.scaleMode = .resizeFill
                            return s
                        }()

                        var body: some View {
                            ZStack {
                                SpriteView(scene: scene, preferredFramesPerSecond: 120)
                                    .ignoresSafeArea()
                                GameHUDOverlay(
                                    title: "\(cleanName)",
                                    session: session,
                                    services: services
                                )
                            }
                            .onAppear {
                                scene.onHitTarget = {
                                    session.recordHit()
                                    HapticAudioJuice.shared.playHitFeedback(enabled: session.hapticsEnabled, combo: session.combo)
                                }
                                scene.onMissTarget = { session.resetCombo() }
                            }
                            .onChange(of: session.isPaused) { _, paused in
                                scene.isGameplayPaused = paused
                            }
                        }
                    }
                    """)
                } else {
                    try write("Sources/Game/RealityGameView.swift", """
                    import RealityKit
                    import SwiftUI

                    struct RealityGameView: View {
                        var onTapTarget: () -> Void
                        @State private var targetCube = ModelEntity(
                            mesh: .generateBox(size: 0.28, cornerRadius: 0.04),
                            materials: [SimpleMaterial(color: .systemCyan, isMetallic: true)]
                        )

                        var body: some View {
                            RealityView { content in
                                let anchor = AnchorEntity(world: [0, 0, -1.2])
                                targetCube.components.set(InputTargetComponent())
                                targetCube.generateCollisionShapes(recursive: false)
                                anchor.addChild(targetCube)

                                let light = DirectionalLight()
                                light.light.intensity = 2200
                                anchor.addChild(light)
                                content.add(anchor)
                            }
                            .gesture(
                                SpatialTapGesture()
                                    .targetedToEntity(targetCube)
                                    .onEnded { _ in
                                        let nextX = Float.random(in: -0.35...0.35)
                                        let nextY = Float.random(in: -0.35...0.35)
                                        var transform = targetCube.transform
                                        transform.translation = [nextX, nextY, 0]
                                        targetCube.move(to: transform, relativeTo: targetCube.parent, duration: 0.18)
                                        onTapTarget()
                                    }
                            )
                        }
                    }
                    """)
                    try write("Sources/HUD/ContentView.swift", """
                    import SwiftUI

                    struct ContentView: View {
                        @Bindable var session: GameSessionModel
                        @Bindable var services: GameServicesCoordinator

                        var body: some View {
                            ZStack {
                                Color(red: 0.04, green: 0.07, blue: 0.14).ignoresSafeArea()
                                RealityGameView {
                                    session.recordHit()
                                    HapticAudioJuice.shared.playHitFeedback(enabled: session.hapticsEnabled, combo: session.combo)
                                }
                                GameHUDOverlay(
                                    title: "\(cleanName)",
                                    session: session,
                                    services: services
                                )
                            }
                        }
                    }
                    """)
                }
                try write("Sources/HUD/GameHUDOverlay.swift", """
                import SwiftUI

                struct GameHUDOverlay: View {
                    let title: String
                    @Bindable var session: GameSessionModel
                    @Bindable var services: GameServicesCoordinator

                    var body: some View {
                        VStack {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.75))
                                    Text("\\(session.score)")
                                        .font(.system(size: 30, weight: .black, design: .rounded))
                                        .foregroundStyle(.white)
                                }
                                Spacer()
                                Text("x\\(session.combo)")
                                    .font(.headline.bold())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(.orange.opacity(0.85), in: Capsule())
                                    .foregroundStyle(.white)
                                Button {
                                    session.isPaused.toggle()
                                } label: {
                                    Image(systemName: session.isPaused ? "play.fill" : "pause.fill")
                                        .frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("Oyunu Duraklat")
                                .foregroundStyle(.white)
                                .background(.ultraThinMaterial, in: Circle())
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 12)

                            Spacer()

                            HStack {
                                Label("En İyi: \\(session.bestScore)", systemImage: "trophy.fill")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.yellow)
                                Spacer()
                                Toggle(isOn: $session.hapticsEnabled) {
                                    Image(systemName: "iphone.radiowaves.left.and.right")
                                }
                                .toggleStyle(.button)
                                .accessibilityLabel("Titreşim")
                                .tint(.cyan)
                            }
                            .padding(.horizontal, 20)
                            .padding(.bottom, 16)
                        }
                    }
                }
                """)
                try write("Sources/PrivacyInfo.xcprivacy", """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict>
                    <key>NSPrivacyAccessedAPITypes</key>
                    <array>
                        <dict>
                            <key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategorySystemBootTime</string>
                            <key>NSPrivacyAccessedAPITypeReasons</key><array><string>35F9.1</string></array>
                        </dict>
                    </array>
                </dict></plist>
                """)
                try write("Tests/GameLogicTests.swift", """
                import XCTest
                @testable import \(identifier)

                @MainActor
                final class GameLogicTests: XCTestCase {
                    func testDeltaTimeClampedPreventsBackgroundJump() {
                        XCTAssertEqual(GameLoopTuning.clampedDeltaTime(4.5), GameLoopTuning.maxDeltaTime, accuracy: 0.0001)
                        XCTAssertEqual(GameLoopTuning.clampedDeltaTime(-1.0), 0.0, accuracy: 0.0001)
                        XCTAssertEqual(GameLoopTuning.clampedDeltaTime(0.008), 0.008, accuracy: 0.0001)
                    }

                    func testComboScoringAndReset() {
                        let model = GameSessionModel()
                        model.recordHit()
                        XCTAssertEqual(model.score, 10)
                        XCTAssertEqual(model.combo, 2)
                        model.recordHit()
                        XCTAssertEqual(model.score, 30)
                        model.resetCombo()
                        XCTAssertEqual(model.combo, 1)
                    }
                }
                """)

            case .swiftPackage, .macosApp:
                try write("Package.swift", """
                // swift-tools-version: 5.9
                import PackageDescription

                let package = Package(
                    name: "\(identifier)",
                    platforms: [.macOS(.v14)],
                    targets: [
                        .executableTarget(name: "\(identifier)"),
                        .testTarget(name: "\(identifier)Tests", dependencies: ["\(identifier)"])
                    ]
                )
                """)
                try write("Sources/\(identifier)/Main.swift", """
                import Foundation

                @main
                struct \(identifier)Main {
                    static func main() {
                        print("\(cleanName) hazır.")
                    }
                }
                """)
                try write("Tests/\(identifier)Tests/SmokeTests.swift", """
                import XCTest

                final class SmokeTests: XCTestCase {
                    func testExample() {
                        XCTAssertTrue(true)
                    }
                }
                """)

            case .unityMobile:
                let installedVer = EnvironmentSDKProbe.detectedUnityEditorVersion(from: EnvironmentSDKProbe.probeUnityEditorExecutable()) ?? "6000.6.11f1"
                let isLegacyUnity2022 = installedVer.hasPrefix("2022.")
                try write("ProjectSettings/ProjectVersion.txt", """
                m_EditorVersion: \(installedVer)
                m_EditorVersionWithRevision: \(installedVer) (000000000000)
                """)
                if isLegacyUnity2022 {
                    try write("Packages/manifest.json", """
                    {
                      "dependencies": {
                        "com.unity.render-pipelines.universal": "14.0.11",
                        "com.unity.inputsystem": "1.7.0",
                        "com.unity.test-framework": "1.1.33",
                        "com.unity.purchasing": "4.12.2"
                      }
                    }
                    """)
                } else {
                    try write("Packages/manifest.json", """
                    {
                      "dependencies": {
                        "com.unity.2d.sprite": "1.0.0",
                        "com.unity.inputsystem": "1.19.0",
                        "com.unity.render-pipelines.universal": "17.6.0",
                        "com.unity.test-framework": "1.8.0",
                        "com.unity.ugui": "2.6.0"
                      }
                    }
                    """)
                }
                try write("Assets/link.xml", """
                <linker>
                  <assembly fullname="CrimsGame.Core" preserve="all"/>
                </linker>
                """)
                try write("Assets/Scripts/Core/CrimsGame.Core.asmdef", """
                {
                  "name": "CrimsGame.Core",
                  "rootNamespace": "CrimsGame",
                  "autoReferenced": true
                }
                """)
                try write("Assets/Scripts/Core/GameConfig.cs", """
                using System;

                namespace CrimsGame
                {
                    public static class GameLoopConfig
                    {
                        public const float MaxDeltaTime = 1f / 30f;
                        public const int MaxComboMultiplier = 8;

                        public static float ClampedDeltaTime(float rawDelta)
                        {
                            if (float.IsNaN(rawDelta) || float.IsInfinity(rawDelta) || rawDelta <= 0f) return 0f;
                            return Math.Min(rawDelta, MaxDeltaTime);
                        }

                        public static int ScoreDelta(int basePoints, int combo)
                        {
                            int clampedCombo = Math.Max(1, Math.Min(combo, MaxComboMultiplier));
                            return Math.Max(1, basePoints) * clampedCombo;
                        }
                    }

                    public sealed class GameSessionState
                    {
                        public int Score { get; private set; }
                        public int BestScore { get; private set; }
                        public int Combo { get; private set; } = 1;
                        public int SoftCurrency { get; private set; }
                        public bool IsPaused { get; set; }

                        public void RecordHit(int basePoints = 10)
                        {
                            if (IsPaused) return;
                            int gained = GameLoopConfig.ScoreDelta(basePoints, Combo);
                            Score += gained;
                            SoftCurrency += Math.Max(1, gained / 10);
                            Combo = Math.Min(GameLoopConfig.MaxComboMultiplier, Combo + 1);
                            if (Score > BestScore) BestScore = Score;
                        }

                        public void ResetCombo() => Combo = 1;
                    }
                }
                """)
                try write("Assets/Scripts/Core/ObjectPool.cs", """
                using System;
                using System.Collections.Generic;

                namespace CrimsGame
                {
                    public sealed class ZeroGCPool<T> where T : class
                    {
                        private readonly Stack<T> _idle;
                        private readonly Func<T> _factory;

                        public ZeroGCPool(Func<T> factory, int prewarm = 16)
                        {
                            _factory = factory ?? throw new ArgumentNullException(nameof(factory));
                            _idle = new Stack<T>(Math.Max(4, prewarm));
                            for (int i = 0; i < prewarm; i++) _idle.Push(_factory());
                        }

                        public T Rent() => _idle.Count > 0 ? _idle.Pop() : _factory();
                        public void Return(T item) { if (item != null) _idle.Push(item); }
                    }
                }
                """)
                try write("Assets/Scripts/Gameplay/PlayerController.cs", """
                using UnityEngine;
                using CrimsGame;

                namespace CrimsGame.Gameplay
                {
                    [RequireComponent(typeof(Rigidbody2D))]
                    public sealed class PlayerController : MonoBehaviour
                    {
                        [SerializeField] private float moveSpeed = 7.5f;
                        private Rigidbody2D _rb;
                        private Camera _cachedCamera;
                        private Vector2 _moveInput;

                        private void Awake()
                        {
                            Application.targetFrameRate = 60;
                            _rb = GetComponent<Rigidbody2D>();
                            _rb.interpolation = RigidbodyInterpolation2D.Interpolate;
                            _cachedCamera = Camera.main;
                        }

                        public void SetMoveInput(Vector2 input) => _moveInput = input.sqrMagnitude > 1f ? input.normalized : input;

                        private void FixedUpdate()
                        {
                        #if UNITY_6000_0_OR_NEWER
                            _rb.linearVelocity = _moveInput * moveSpeed;
                        #else
                            _rb.velocity = _moveInput * moveSpeed;
                        #endif
                        }
                    }
                }
                """)
                try write("Assets/Plugins/iOS/PrivacyInfo.xcprivacy", """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict>
                    <key>NSPrivacyAccessedAPITypes</key>
                    <array>
                        <dict>
                            <key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategorySystemBootTime</string>
                            <key>NSPrivacyAccessedAPITypeReasons</key><array><string>35F9.1</string></array>
                        </dict>
                        <dict>
                            <key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategoryUserDefaults</string>
                            <key>NSPrivacyAccessedAPITypeReasons</key><array><string>CA92.1</string></array>
                        </dict>
                    </array>
                </dict></plist>
                """)
                try write("Assets/Editor/CrimsBuild.cs", """
                #if UNITY_EDITOR
                using System.IO;
                using UnityEditor;
                using UnityEditor.Build;
                using UnityEditor.Build.Reporting;
                #if UNITY_IOS
                using UnityEditor.iOS.Xcode;
                #endif

                public sealed class CrimsBuild : IPostprocessBuildWithReport
                {
                    public int callbackOrder => 100;

                    public static void ValidateCompile()
                    {
                        UnityEngine.Debug.Log("Crims Office Unity compile OK.");
                    }

                    public static void BuildIOSXcode()
                    {
                        Directory.CreateDirectory("Builds/iOS");
                        var opts = new BuildPlayerOptions
                        {
                            scenes = EditorBuildSettings.scenes.Length > 0 ? new[] { EditorBuildSettings.scenes[0].path } : new string[0],
                            locationPathName = "Builds/iOS",
                            target = BuildTarget.iOS,
                            options = BuildOptions.None
                        };
                        BuildPipeline.BuildPlayer(opts);
                    }

                    public void OnPostprocessBuild(BuildReport report)
                    {
                #if UNITY_IOS
                        string projPath = PBXProject.GetPBXProjectPath(report.summary.outputPath);
                        var proj = new PBXProject();
                        proj.ReadFromFile(projPath);
                        string mainTarget = proj.GetUnityMainTargetGuid();
                        string frameworkTarget = proj.GetUnityFrameworkTargetGuid();
                        proj.AddFrameworkToProject(frameworkTarget, "StoreKit.framework", false);
                        proj.AddFrameworkToProject(frameworkTarget, "GameKit.framework", false);
                        proj.AddFrameworkToProject(frameworkTarget, "CoreHaptics.framework", false);
                        proj.SetBuildProperty(mainTarget, "ENABLE_BITCODE", "NO");
                        proj.WriteToFile(projPath);
                #endif
                    }
                }
                #endif
                """)
                try write("Assets/Tests/EditMode/CrimsGame.Tests.EditMode.asmdef", """
                {
                  "name": "CrimsGame.Tests.EditMode",
                  "rootNamespace": "CrimsGame.Tests",
                  "references": [
                    "CrimsGame.Core",
                    "UnityEngine.TestRunner",
                    "UnityEditor.TestRunner"
                  ],
                  "includePlatforms": [
                    "Editor"
                  ],
                  "excludePlatforms": [],
                  "allowUnsafeCode": false,
                  "overrideReferences": true,
                  "precompiledReferences": [
                    "nunit.framework.dll"
                  ],
                  "autoReferenced": false,
                  "defineConstraints": [
                    "UNITY_INCLUDE_TESTS"
                  ],
                  "versionDefines": [],
                  "noEngineReferences": false
                }
                """)
                try write("Assets/Tests/EditMode/GameLogicTests.cs", """
                using NUnit.Framework;
                using CrimsGame;

                namespace CrimsGame.Tests
                {
                    public sealed class GameLogicTests
                    {
                        [Test]
                        public void DeltaTimeIsClamped()
                        {
                            Assert.AreEqual(GameLoopConfig.MaxDeltaTime, GameLoopConfig.ClampedDeltaTime(3.0f), 0.0001f);
                            Assert.AreEqual(0f, GameLoopConfig.ClampedDeltaTime(-1f), 0.0001f);
                        }

                        [Test]
                        public void ComboScoringIncrementsCleanly()
                        {
                            var state = new GameSessionState();
                            state.RecordHit(10);
                            Assert.AreEqual(10, state.Score);
                            Assert.AreEqual(2, state.Combo);
                            state.RecordHit(10);
                            Assert.AreEqual(30, state.Score);
                        }
                    }
                }
                """)
                let unityIgnore = """
                Library/
                Temp/
                Logs/
                obj/
                Build/
                Builds/
                UserSettings/
                .stevedore_cache/
                .build/
                *.csproj
                *.sln
                """
                try write(".gitignore", unityIgnore)
                try write(".graphifyignore", unityIgnore)

            case .webFullstack:
                try write("package.json", """
                {
                  "name": "\(bundleSuffix)",
                  "version": "0.1.0",
                  "private": true,
                  "type": "module",
                  "scripts": {
                    "dev": "vite",
                    "build": "vite build",
                    "preview": "vite preview"
                  }
                }
                """)
                try write("index.html", """
                <!doctype html>
                <html lang="tr">
                <head>
                  <meta charset="utf-8" />
                  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
                  <title>\(cleanName)</title>
                </head>
                <body>
                  <main id="app" style="max-width:960px;margin:48px auto;padding:24px;font-family:system-ui,sans-serif;">
                    <h1>\(cleanName)</h1>
                    <p>Crims Office App Stüdyo web başlangıcı.</p>
                  </main>
                </body>
                </html>
                """)

            case .reactNativeExpo:
                try write("package.json", """
                {
                  "name": "\(bundleSuffix)",
                  "version": "0.1.0",
                  "private": true,
                  "main": "index.js",
                  "scripts": {
                    "start": "expo start",
                    "web": "expo start --web"
                  },
                  "dependencies": {
                    "expo": "~52.0.0",
                    "react": "18.3.1",
                    "react-native": "0.76.5"
                  }
                }
                """)
                try write("app.json", """
                {
                  "expo": {
                    "name": "\(cleanName)",
                    "slug": "\(bundleSuffix)",
                    "scheme": "\(bundleSuffix)",
                    "ios": { "bundleIdentifier": "com.crimsstudio.\(bundleSuffix)" }
                  }
                }
                """)
                try write("App.tsx", """
                import React from 'react';
                import { SafeAreaView, Text, View } from 'react-native';

                export default function App() {
                  return (
                    <SafeAreaView style={{ flex: 1, justifyContent: 'center', alignItems: 'center' }}>
                      <View>
                        <Text style={{ fontSize: 24, fontWeight: '700' }}>\(cleanName)</Text>
                      </View>
                    </SafeAreaView>
                  );
                }
                """)

            case .flutterMobile:
                try write("pubspec.yaml", """
                name: \(bundleSuffix)
                description: \(cleanName)
                publish_to: 'none'
                version: 1.0.0+1
                environment:
                  sdk: '>=3.4.0 <4.0.0'
                dependencies:
                  flutter:
                    sdk: flutter
                """)
                try write("lib/main.dart", """
                import 'package:flutter/material.dart';

                void main() => runApp(const MaterialApp(home: Scaffold(body: Center(child: Text('\(cleanName)')))));
                """)

            case .androidNative, .generic:
                try write("README.md", "# \(cleanName)\n\nPlatform: \(platform.displayLabel)\n")
            }

            return (true, created, "İskelet oluşturuldu (\(created.count) dosya): \(created.joined(separator: ", "))")
        } catch {
            return (false, [], "İskelet oluşturulamadı: \(error.localizedDescription)")
        }
    }
}
