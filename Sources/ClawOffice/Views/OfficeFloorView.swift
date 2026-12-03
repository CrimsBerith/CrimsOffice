import SwiftUI

struct OfficeFloorView: View {
    @EnvironmentObject var engine: OfficeEngine
    @Environment(\.colorScheme) private var colorScheme
    @State private var quickPrompt = ""
    @State private var showInspector = true
    @State private var planExpanded = true
    @State private var showDialogueFeed = true
    @State private var dialogueExpanded = true
    @State private var pendingSystemAction: PendingSystemAction? = nil
    @State private var showWorkspacePopover = false
    @State private var showEditsPopover = false
    @State private var selectedEditForDiffId: UUID? = nil
    @State private var cachedDiffPreview: (id: UUID, lines: [String])? = nil
    @State private var showProvidersPopover = false
    @State private var workspaceVerifyStatus: String = ""
    @State private var isRunningQuickVerify = false
    @State private var walkDestinationMarker: (point: CGPoint, accentHex: String, id: UUID)? = nil
    @State private var newProjectNameDraft: String = ""
    @State private var newProjectPlatform: AppPlatformKind = .iosSwiftUI

    private enum PendingSystemAction: Identifiable {
        case selfRebuild
        case restartApp

        var id: String {
            switch self {
            case .selfRebuild: return "selfRebuild"
            case .restartApp: return "restartApp"
            }
        }
    }

    private var selfRepoPath: String {
        let fm = FileManager.default
        let candidates = [
            engine.workspacePath,
            AppConfig.detectDefaultWorkspacePath(),
            fm.currentDirectoryPath,
            Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().path,
            "/Volumes/DATA/Builds/ClawOffice"
        ]
        for path in candidates where !path.isEmpty {
            if fm.fileExists(atPath: path + "/build_app.sh") {
                return path
            }
        }
        return AppConfig.detectDefaultWorkspacePath()
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                topHUD
                Divider()
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        backgroundLayer(size: geo.size)
                            .contentShape(Rectangle())
                            .onTapGesture { location in
                                walkSelectedAgent(toScreenPoint: location, in: geo.size)
                            }
                        zonesLayer(size: geo.size)
                        desksLayer(size: geo.size)
                        walkTrailsLayer(size: geo.size)
                        if let marker = walkDestinationMarker {
                            FloorWalkMarkerView(accent: Color(hex: marker.accentHex))
                                .id(marker.id)
                                .position(marker.point)
                                .allowsHitTesting(false)
                        }
                        beamsLayer(size: geo.size)
                        flyingPacketsLayer(size: geo.size)
                        agentsLayer(size: geo.size)

                        // Sağ üstte yüzen cam Aktif Görev Planı kartı (saf Liquid Glass, ekstra opak dolgusuz)
                        if !engine.planTasks.isEmpty {
                            VStack {
                                HStack {
                                    Spacer()
                                    planBoardOverlay
                                        .frame(width: min(258, max(200, geo.size.width * 0.34)))
                                        .liquidGlassCard(cornerRadius: 16, interactive: false)
                                }
                                Spacer()
                            }
                            .padding(12)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .zIndex(20_000)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                }
                if showDialogueFeed {
                    Divider()
                    dialogueFeedOverlay
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .liquidGlassBar()
                }
                Divider()
                quickBar
            }
            .frame(minWidth: 520, idealWidth: 680)

            if showInspector {
                AgentInspectorView()
                    .frame(minWidth: 320, idealWidth: 400, maxWidth: 520)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Menu {
                    ForEach(CavemanMode.allCases) { m in
                        Button {
                            engine.cavemanMode = m
                            engine.saveConfig()
                        } label: {
                            HStack {
                                Text(m.rawValue)
                                if engine.cavemanMode == m { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    Label("Caveman: \(engine.cavemanMode.rawValue)", systemImage: "bolt.shield.fill")
                            .accessibilityLabel("Caveman Modu Ayarları")
                            .accessibilityHint("\(engine.cavemanMode.rawValue) modu aktif. Tıklandığında mod değiştirilir.")
                }

                Menu {
                    Button {
                        pendingSystemAction = .selfRebuild
                    } label: {
                        Label("Kendini Derle ve Yeniden Başlat (Self-Rebuild)", systemImage: "hammer.circle")
                    }
                    .disabled(engine.isSelfRebuilding || engine.isRunningPipeline)

                    Button {
                        pendingSystemAction = .restartApp
                    } label: {
                        Label("Yeniden Başlat (Restart)", systemImage: "arrow.clockwise")
                    }
                    .disabled(engine.isSelfRebuilding || engine.isRunningPipeline)

                    Divider()
                    Button {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: engine.workspacePath)
                    } label: {
                        Label("Çalışma Klasörünü Finder'da Aç", systemImage: "folder")
                    }
                } label: {
                    Label("Mac & Sistem", systemImage: "macbook.and.iphone")
                            .accessibilityLabel("Sistem Kontrolleri")
                            .accessibilityHint("Uygulamayı yeniden başlatma ve klasör açma seçeneklerini gösterir")
                }

                Button { engine.recallAllAgentsToDesks() } label: {
                    Label("Düğümleri Hizala", systemImage: "rectangle.3.group")
                            .accessibilityLabel("Tüm AI Ajan Düğümlerini Hizala")
                            .accessibilityHint("Tüm ajan düğümlerini kendi compute pod konumlarına döndürür")
                }

                Button { withAnimation { showInspector.toggle() } } label: {
                    Label("Panel", systemImage: "sidebar.right")
                            .accessibilityLabel("Denetçi Paneli")
                            .accessibilityHint("Sağ taraftaki detay panelini gizler veya gösterir")
                }
            }
        }
        .confirmationDialog(
            pendingSystemAction == .selfRebuild
                ? "Crims Office Kendini Derlesin ve Yeniden Başlatsın mı?"
                : "Crims Office Yeniden Başlatılsın mı?",
            isPresented: Binding(
                get: { pendingSystemAction != nil },
                set: { if !$0 { pendingSystemAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if pendingSystemAction == .selfRebuild {
                Button("Derle ve Yeniden Başlat", role: .destructive) {
                    guard !engine.isSelfRebuilding else { return }
                    Task { @MainActor in
                        _ = await engine.selfRebuildAndRestart(reason: "Araç çubuğundan onaylandı")
                    }
                }
            } else if pendingSystemAction == .restartApp {
                Button("Yeniden Başlat", role: .destructive) {
                    engine.restartApp(reason: "Araç çubuğundan onaylandı")
                }
            }
            Button("İptal", role: .cancel) {
                pendingSystemAction = nil
            }
        }
    }

    private var topHUD: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LiquidGlassContainer(spacing: 5) {
                HStack(spacing: 5) {
                    HStack(spacing: 5) {
                        CrimsBrandLogoView(size: 13)
                        Circle()
                            .fill(engine.activeBusyCount > 0 ? Color.green : Color(hex: "#64748B"))
                            .frame(width: 6, height: 6)
                        Text(engine.isRunningPipeline ? engine.pipelineStatusText : (engine.activeBusyCount > 0 ? "\(engine.activeBusyCount) Aktif" : "Crims Studio"))
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .liquidGlassCapsule(interactive: false)

                    Button {
                        showWorkspacePopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                            Text("/\(URL(fileURLWithPath: engine.workspacePath).lastPathComponent)")
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                            if let git = engine.gitBranchSummary {
                                Text("· \(git.branch)\(git.dirtyCount > 0 ? " (\(git.dirtyCount))" : "")")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(git.dirtyCount > 0 ? .orange : .secondary)
                            }
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .liquidGlassCapsule(interactive: false)
                    }
                    .buttonStyle(.plain)
                    .help("Çalışma alanı: \(engine.workspacePath)")
                    .popover(isPresented: $showWorkspacePopover, arrowEdge: .bottom) {
                        workspacePopoverContent
                    }

                    Button {
                        engine.allowFileWrites.toggle()
                        engine.saveConfig()
                    } label: {
                        statusPill("Yazma", active: engine.allowFileWrites, color: .green)
                    }
                    .buttonStyle(.plain)

                    Button {
                        engine.autoVerifyBuild.toggle()
                        engine.saveConfig()
                    } label: {
                        statusPill("Build", active: engine.autoVerifyBuild, color: .green)
                    }
                    .buttonStyle(.plain)

                    if !engine.fileEdits.isEmpty {
                        let activeEditCount = engine.fileEdits.filter { !$0.rolledBack }.count
                        Button {
                            if selectedEditForDiffId == nil { selectedEditForDiffId = engine.fileEdits.first?.id }
                            showEditsPopover.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Circle().fill(Color.orange).frame(width: 5.5, height: 5.5)
                                Text("Yama \(activeEditCount)")
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .liquidGlassCapsule(interactive: false)
                        }
                        .buttonStyle(.plain)
                        .help("\(activeEditCount) dosya düzenlemesi ve geri alma geçmişi")
                        .popover(isPresented: $showEditsPopover, arrowEdge: .bottom) {
                            editsRollbackPopoverContent
                        }
                    }

                    let enabledProviders = engine.providers.filter { $0.isEnabled }
                    let onlineCount = enabledProviders.filter { engine.providerStatuses[$0.id]?.isOnline == true }.count
                    Button {
                        showProvidersPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(onlineCount > 0 ? Color.green : Color.secondary.opacity(0.5))
                                .frame(width: 6, height: 6)
                            Text("API \(onlineCount)/\(enabledProviders.count)")
                                .font(.system(size: 10, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 7.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .liquidGlassCapsule(interactive: false)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showProvidersPopover, arrowEdge: .bottom) {
                        providersHealthPopoverContent
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showDialogueFeed.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform")
                                .font(.system(size: 9))
                                .foregroundStyle(showDialogueFeed ? Color.primary : .secondary)
                            Text("Akış (\(engine.officeDialogues.count))")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .liquidGlassCapsule(tint: showDialogueFeed ? Color(hex: "#64748B") : nil, interactive: false)
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            engine.useIllustratedFloorBackdrop.toggle()
                            engine.saveConfig()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: engine.useIllustratedFloorBackdrop ? "circle.grid.cross" : "square.grid.2x2")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                            Text(engine.useIllustratedFloorBackdrop ? "Topoloji" : "Izgara")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .liquidGlassCapsule(interactive: false)
                    }
                    .buttonStyle(.plain)

                    Button {
                        engine.tickAmbientOffice(forceStroll: true)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                            Text("Dağıt")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .liquidGlassCapsule(interactive: false)
                    }
                    .buttonStyle(.plain)
                    .help("Ajan düğümlerini AI çalışma bölgeleri arasında yönlendir")

                    Button {
                        engine.startFreshSession()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                            Text("Temizle")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .liquidGlassCapsule(interactive: false)
                    }
                    .buttonStyle(.plain)
                    .help("Temiz oturum başlat (sohbet ve görev geçmişi temizlenir; sağlayıcılar, Keychain anahtarları ve SQLite bilgi tabanı korunur)")

                    if !engine.lastFailoverNotice.isEmpty || engine.failoverEventCount > 0 {
                        statusPill(
                            engine.lastFailoverNotice.isEmpty ? "Devralma (\(engine.failoverEventCount))" : engine.lastFailoverNotice,
                            active: true,
                            color: .orange
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .liquidGlassBar()
    }

    private var providersHealthPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("API Sağlayıcıları & Model Yönlendirme", systemImage: "cpu")
                    .font(.headline)
                Spacer()
                Button("Sağlık Kontrolü") { engine.checkProvidersHealth() }
                    .liquidGlassButton(prominent: false).controlSize(.mini)
                Button("Modelleri Dengele") { _ = engine.rebalanceAgentsToHealthyProviders() }
                    .liquidGlassButton(prominent: false).controlSize(.mini)
            }
            ForEach(engine.providers.filter { $0.isEnabled }) { p in
                let health = engine.providerStatuses[p.id]
                let dotCol: Color = health != nil ? (health!.isOnline ? .green : .red) : (p.isConfigured ? .secondary : .gray)
                HStack(spacing: 8) {
                    Circle().fill(dotCol).frame(width: 6.5, height: 6.5)
                    Text(p.name).font(.system(size: 11, weight: .medium))
                    Spacer()
                    if let h = health, h.isOnline && h.latencyMs > 0 {
                        Text("\(h.latencyMs) ms").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    } else if let status = health?.statusMessage, !status.isEmpty {
                        Text(status).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .frame(width: 420)
    }

    private var workspacePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Aktif Proje Çalışma Alanı", systemImage: "folder.badge.gearshape")
                    .font(.headline)
                Spacer()
                if let git = engine.gitBranchSummary {
                    Text("\(git.branch) · \(git.dirtyCount) değişiklik")
                        .font(.system(size: 10, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .liquidGlassCapsule(tint: git.dirtyCount > 0 ? .orange : .mint, interactive: false)
                }
            }
            Text(engine.workspacePath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            let detectedBuild = PowerShellTools.detectBuildCommand(workspacePath: engine.workspacePath, customOverride: engine.customBuildCommand)
            let detectedTest = PowerShellTools.detectTestCommand(workspacePath: engine.workspacePath, customOverride: "")
            if detectedBuild != nil || detectedTest != nil {
                Text("Algılanan komutlar: \(detectedBuild ?? "-")\(detectedTest.map { " · \($0)" } ?? "")")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button("Klasör Seç...") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    panel.directoryURL = URL(fileURLWithPath: engine.workspacePath)
                    if panel.runModal() == .OK, let url = panel.url {
                        engine.setWorkspacePath(url.path)
                        workspaceVerifyStatus = "Yeni çalışma alanı: \(url.lastPathComponent)"
                    }
                }
                .liquidGlassButton(prominent: true, tint: .blue)
                .controlSize(.small)

                if let runCmd = detectedBuild ?? detectedTest {
                    Button {
                        guard !isRunningQuickVerify else { return }
                        isRunningQuickVerify = true
                        workspaceVerifyStatus = "⏳ `\(runCmd)` çalışıyor..."
                        let ws = engine.workspacePath
                        let useRTK = engine.enableRTKProxy
                        Task { @MainActor in
                            let res = await PowerShellTools.runCommand(runCmd, workspacePath: ws, wrapWithRTK: useRTK)
                            isRunningQuickVerify = false
                            workspaceVerifyStatus = (res.succeeded ? "✅ Başarılı: " : "⚠️ Hata: ") + String(res.output.prefix(240))
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isRunningQuickVerify { ProgressView().controlSize(.mini) }
                            Text("Derle / Doğrula")
                        }
                    }
                    .liquidGlassButton(prominent: false)
                    .controlSize(.small)
                    .disabled(isRunningQuickVerify)
                }

                Button("Finder'da Aç") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: engine.workspacePath)
                }
                .liquidGlassButton(prominent: false)
                .controlSize(.small)
            }

                if !workspaceVerifyStatus.isEmpty {
                ScrollView {
                    Text(workspaceVerifyStatus)
                        .font(.system(size: 10, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 90)
                .padding(6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            // SQLite3 Kayıtlı Projeler Değiştirici
            if !engine.projects.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Kayıtlı Projeler (SQLite İzolasyonu · \(engine.projects.count))")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(engine.projects.prefix(8)) { proj in
                                let isCurrent = proj.id == engine.currentProjectId
                                Button {
                                    engine.switchProject(proj)
                                    workspaceVerifyStatus = "Proje aktif: \(proj.name) [\(proj.platformKind.displayLabel)]"
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: proj.platformKind.systemImage)
                                            .font(.caption)
                                            .foregroundStyle(isCurrent ? .cyan : .secondary)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(proj.name)
                                                .font(.caption.bold())
                                                .lineLimit(1)
                                            Text("\(proj.platformKind.displayLabel) · \(proj.rootPath)")
                                                .font(.system(size: 9, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if isCurrent {
                                            Text("AKTİF")
                                                .font(.system(size: 8.5, weight: .bold))
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .background(Color.cyan.opacity(0.22), in: Capsule())
                                                .foregroundStyle(.cyan)
                                        }
                                    }
                                    .padding(6)
                                    .background(isCurrent ? Color.cyan.opacity(0.10) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 130)
                }
            }

            Divider()

            // Yeni Uygulama Projesi Başlat (/Volumes/DATA/Builds/<ad>)
            VStack(alignment: .leading, spacing: 6) {
                Text("Yeni Uygulama Projesi Oluştur")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("Uygulama adı (ör. FitPulse)...", text: $newProjectNameDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    Picker("Platform", selection: $newProjectPlatform) {
                        ForEach(AppPlatformKind.allCases.filter { $0 != .generic }) { kind in
                            Text(kind.displayLabel).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    Button("Oluştur") {
                        let res = engine.createAndSwitchProject(name: newProjectNameDraft, platform: newProjectPlatform)
                        workspaceVerifyStatus = res.0 ? "✅ Proje başlatıldı: \(res.1)" : "⚠️ \(res.1)"
                        if res.0 { newProjectNameDraft = "" }
                    }
                    .liquidGlassButton(prominent: true, tint: .mint)
                    .controlSize(.small)
                    .disabled(newProjectNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(14)
        .frame(width: 470)
    }

    private var editsRollbackPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Ajan Kod Düzenlemeleri & Geri Alma", systemImage: "arrow.uturn.backward.square.fill")
                    .font(.headline)
                Spacer()
                Text("\(engine.fileEdits.count) kayıt")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(engine.fileEdits.prefix(25)) { rec in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.relativePath)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                Text("\(rec.agentName) · \(rec.summary)")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if rec.rolledBack {
                                Text("Geri Alındı")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.orange)
                            } else if !rec.backupPath.isEmpty || rec.wasNewFile {
                                if !rec.backupPath.isEmpty {
                                    Button("Diff") {
                                        selectedEditForDiffId = rec.id
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.system(size: 10, weight: .semibold))
                                }
                                Button("Geri Al") {
                                    _ = engine.rollbackEdit(id: rec.id)
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                                .font(.system(size: 10, weight: .semibold))
                            } else {
                                Text("Harici")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(
                            (selectedEditForDiffId == rec.id ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                    }
                }
            }
            .frame(maxHeight: 165)

            if let diffId = selectedEditForDiffId,
               let diffRec = engine.fileEdits.first(where: { $0.id == diffId && !$0.rolledBack && !$0.backupPath.isEmpty }) {
                let diffLines = (cachedDiffPreview?.id == diffId) ? (cachedDiffPreview?.lines ?? ["Yükleniyor..."]) : ["Diff hesaplanıyor..."]
                VStack(alignment: .leading, spacing: 4) {
                    Text("Diff Önizleme: \(diffRec.relativePath)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(diffLines.joined(separator: "\n"))
                            .font(.system(size: 9.5, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)
                    .padding(6)
                    .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                }
                .task(id: "\(diffId.uuidString)-\(engine.workspaceRefreshNonce)") {
                    let ws = engine.workspacePath
                    let rel = diffRec.relativePath
                    let bkp = diffRec.backupPath
                    let computed = await Task.detached(priority: .userInitiated) { () -> [String] in
                        let currentURL = PowerShellTools.resolveSafeURL(rel, workspacePath: ws)
                        let newText = currentURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
                        let oldText = (try? String(contentsOfFile: bkp, encoding: .utf8)) ?? ""
                        return LineDiffUtility.unifiedDiff(oldText: oldText, newText: newText, maxLines: 32)
                    }.value
                    cachedDiffPreview = (diffId, computed)
                }
            }
        }
        .padding(14)
        .frame(width: 480)
    }

    private func statusPill(_ title: String, active: Bool, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(active ? color : Color.secondary.opacity(0.35)).frame(width: 5.5, height: 5.5)
            Text(title).font(.system(size: 10, weight: .medium))
        }
        .padding(.horizontal, 8).padding(.vertical, 4.5)
        .liquidGlassCapsule(interactive: false)
    }

    private func backgroundLayer(size: CGSize) -> some View {
        ZStack {
            AmbientGlassBackdrop(accent: Color(hex: "#64748B"))
            Canvas { ctx, canvasSize in
                let step: CGFloat = 28
                let dotColor = colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.065)
                var x: CGFloat = step * 0.5
                while x < canvasSize.width {
                    var y: CGFloat = step * 0.5
                    while y < canvasSize.height {
                        ctx.fill(Path(ellipseIn: CGRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5)), with: .color(dotColor))
                        y += step
                    }
                    x += step
                }

                if engine.useIllustratedFloorBackdrop {
                    let center = CGPoint(x: canvasSize.width * 0.50, y: canvasSize.height * 0.52)
                    let ringColor = colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.045)
                    for scale in [0.22, 0.38, 0.54] {
                        let rw = min(canvasSize.width, canvasSize.height) * scale * 2.0
                        let rect = CGRect(x: center.x - rw * 0.5, y: center.y - rw * 0.34, width: rw, height: rw * 0.68)
                        ctx.stroke(Path(ellipseIn: rect), with: .color(ringColor), lineWidth: 0.9)
                    }
                }
            }
            .drawingGroup()
            .allowsHitTesting(false)
        }
        .frame(width: size.width, height: size.height)
    }

    private func zonesLayer(size: CGSize) -> some View {
        ZStack {
            meetingRoomZone(size: size)
            coffeeZone(size: size)
            macStudioZone(size: size)
        }
    }

    private func meetingRoomZone(size: CGSize) -> some View {
        let isMeetingActive = engine.isRunningPipeline || engine.agents.contains(where: { $0.currentZone == .meetingRoom })
        let w = min(192, size.width * 0.25)
        let h = min(82, size.height * 0.14)
        let activeColor = Color(hex: "#38BDF8")

        return ZStack {
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [
                            (isMeetingActive ? activeColor : Color.primary).opacity(isMeetingActive ? 0.11 : 0.03),
                            Color.clear
                        ],
                        center: .center,
                        startRadius: 6,
                        endRadius: w * 0.52
                    )
                )
            Ellipse()
                .stroke(
                    (isMeetingActive ? activeColor : Color.primary).opacity(isMeetingActive ? 0.36 : 0.11),
                    style: StrokeStyle(lineWidth: 1.0, dash: [4, 5])
                )

            VStack(spacing: 3) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isMeetingActive ? activeColor : .secondary)
                Text("SENKRONİZASYON MERKEZİ")
                    .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isMeetingActive ? activeColor : .secondary)
                    .tracking(0.6)

                if engine.isRunningPipeline {
                    Text("AKTİF AKIŞ")
                        .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(activeColor.opacity(0.85), in: Capsule())
                }
            }
        }
        .frame(width: w, height: h)
        .contentShape(Ellipse())
        .position(x: size.width * 0.50, y: size.height * 0.52)
        .onTapGesture {
            walkSelectedAgent(toNormalized: Point2D(x: 0.50, y: 0.52), in: size, zoneOverride: .meetingRoom, bubbleOverride: "🕸️ Senkronizasyon merkezine bağlanıyor")
        }
    }

    private func coffeeZone(size: CGSize) -> some View {
        let w = min(200, max(168, size.width * 0.30))
        return HStack(spacing: 8) {
            ZStack {
                Circle().fill(Color.primary.opacity(0.07)).frame(width: 28, height: 28)
                Image(systemName: "brain.fill").foregroundStyle(.secondary).font(.system(size: 12.5))
            }
            VStack(alignment: .leading, spacing: 1.5) {
                Text("Bellek & İndeks Havuzu").font(.system(size: 10, weight: .semibold, design: .rounded)).lineLimit(1)
                Text("SQLite FTS5 · Vektör Bellek")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: w, height: 50)
        .liquidGlassCard(cornerRadius: 14, interactive: false)
        .position(x: size.width * 0.20, y: max(40, size.height - 38))
        .onTapGesture {
            walkSelectedAgent(toNormalized: Point2D(x: 0.24, y: 0.78), in: size, zoneOverride: .coffeeLounge, bubbleOverride: "🧠 Bellek havuzunu tarıyor")
        }
    }

    private func macStudioZone(size: CGSize) -> some View {
        let w = min(204, max(168, size.width * 0.31))
        return HStack(spacing: 8) {
            ZStack {
                Circle().fill(Color.primary.opacity(0.07)).frame(width: 28, height: 28)
                Image(systemName: "cpu.fill").foregroundStyle(.secondary).font(.system(size: 12.5))
            }
            VStack(alignment: .leading, spacing: 1.5) {
                Text("Runtime & Build Hub").font(.system(size: 10, weight: .semibold, design: .rounded)).lineLimit(1)
                Text("\(engine.configuredProviderCount) API · \(engine.fileEdits.count) Patch")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: w, height: 50)
        .liquidGlassCard(cornerRadius: 14, interactive: false)
        .position(x: size.width * 0.80, y: max(40, size.height - 38))
        .onTapGesture {
            walkSelectedAgent(toNormalized: Point2D(x: 0.76, y: 0.78), in: size, zoneOverride: .serverRack, bubbleOverride: "🖥️ Runtime Hub doğrulaması")
        }
    }

    private func walkSelectedAgent(toScreenPoint location: CGPoint, in size: CGSize) {
        guard size.width > 20, size.height > 20 else { return }
        let norm = Point2D(
            x: min(0.88, max(0.10, Double(location.x / size.width))),
            y: min(0.84, max(0.15, Double(location.y / size.height)))
        )
        walkSelectedAgent(toNormalized: norm, in: size)
    }

    private func walkSelectedAgent(
        toNormalized norm: Point2D,
        in size: CGSize,
        zoneOverride: OfficeZone? = nil,
        bubbleOverride: String? = nil
    ) {
        guard let targetAgent = engine.selectedAgent ?? engine.agents.first else { return }
        let classified = OfficeEngine.classifyFloorZone(for: norm, deskPosition: targetAgent.deskPosition)
        let zone = zoneOverride ?? classified.zone
        let bubble = bubbleOverride ?? classified.bubble

        let markerId = UUID()
        let screenPt = floorPoint(for: norm, in: size)
        walkDestinationMarker = (point: screenPt, accentHex: targetAgent.accentHex, id: markerId)

        engine.moveAgent(
            targetAgent.id,
            to: norm,
            zone: zone,
            status: targetAgent.status.isBusy ? nil : (zone == .desk ? .idle : .chatting),
            bubble: bubble
        )

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.1))
            if walkDestinationMarker?.id == markerId {
                walkDestinationMarker = nil
            }
        }
    }

    private func floorPoint(for pos: Point2D, in size: CGSize) -> CGPoint {
        let padX = min(size.width * 0.45, 92)
        let padTop = min(size.height * 0.45, 72)
        let padBottom = min(size.height * 0.45, 68)
        let rawX = size.width * pos.x
        let rawY = size.height * pos.y
        return CGPoint(
            x: min(max(rawX, padX), max(padX, size.width - padX)),
            y: min(max(rawY, padTop), max(padTop, size.height - padBottom))
        )
    }

    private func desksLayer(size: CGSize) -> some View {
        ForEach(engine.agents) { agent in
            let pt = floorPoint(for: agent.deskPosition, in: size)
            let working = agent.status.isBusy && agent.currentZone == .desk
            let isSelected = engine.selectedAgentId == agent.id
            let accent = Color(hex: agent.accentHex)
            let isAtOwnDesk = agent.currentZone == .desk

            ZStack {
                IsometricGlassDeskView(
                    accent: accent,
                    working: working,
                    isSelected: isSelected,
                    isDark: colorScheme == .dark
                )

                // Empty-pod nameplate shown ONLY when the agent node moves elsewhere
                if !isAtOwnDesk {
                    Text("\(agent.name) Podu")
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .liquidGlassCapsule(interactive: false)
                        .offset(x: 0, y: 18)
                }
            }
            .position(x: pt.x, y: pt.y + 4)
            .onTapGesture {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    engine.selectedAgentId = agent.id
                }
            }
        }
    }

    // Minimalist vector routing signal lines when agent nodes move between compute zones
    private func walkTrailsLayer(size: CGSize) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: engine.activeWalkMotions.isEmpty)) { timeline in
            let now = timeline.date
            Canvas { ctx, canvasSize in
                for (agentId, motion) in engine.activeWalkMotions {
                    guard let agent = engine.agents.first(where: { $0.id == agentId }) else { continue }
                    let currentSample = motion.sample(at: now)
                    guard currentSample.progress < 0.98 else { continue }

                    var path = Path()
                    let steps = 16
                    for s in 0...steps {
                        let frac = currentSample.progress + (1.0 - currentSample.progress) * (Double(s) / Double(steps))
                        let probeDate = motion.startedAt.addingTimeInterval(motion.duration * frac)
                        let pt = floorPoint(for: motion.sample(at: probeDate).point, in: canvasSize)
                        let groundPt = CGPoint(x: pt.x, y: pt.y + 24)
                        if s == 0 {
                            path.move(to: groundPt)
                        } else {
                            path.addLine(to: groundPt)
                        }
                    }

                    let col = Color(hex: agent.accentHex)
                    ctx.stroke(
                        path,
                        with: .color(col.opacity(0.32)),
                        style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [3, 5])
                    )

                    let endPt = floorPoint(for: motion.to, in: canvasSize)
                    let haloRect = CGRect(x: endPt.x - 8, y: endPt.y + 20, width: 16, height: 8)
                    ctx.stroke(Path(ellipseIn: haloRect), with: .color(col.opacity(0.45)), lineWidth: 1.0)
                }
            }
        }
        .allowsHitTesting(false)
    }

    // Minimalist Inter-Agent Signal Streams
    private func beamsLayer(size: CGSize) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: engine.activeBeams.isEmpty)) { timeline in
            let dashPhase = CGFloat(timeline.date.timeIntervalSinceReferenceDate * -22.0)
                .truncatingRemainder(dividingBy: 20.0)
            ZStack {
                Canvas { ctx, canvasSize in
                    for beam in engine.activeBeams {
                        guard engine.agents.contains(where: { $0.id == beam.fromAgentId }),
                              engine.agents.contains(where: { $0.id == beam.toAgentId }) else { continue }
                        let p1 = floorPoint(for: engine.visualPosition(for: beam.fromAgentId, at: timeline.date), in: canvasSize)
                        let p2 = floorPoint(for: engine.visualPosition(for: beam.toAgentId, at: timeline.date), in: canvasSize)
                        let a1 = CGPoint(x: p1.x, y: p1.y - 4)
                        let a2 = CGPoint(x: p2.x, y: p2.y - 4)
                        let mid = CGPoint(x: (a1.x + a2.x) / 2, y: min(a1.y, a2.y) - 32)

                        var path = Path()
                        path.move(to: a1)
                        path.addQuadCurve(to: a2, control: mid)

                        let col = Color(hex: beam.accentHex)
                        ctx.stroke(path, with: .color(col.opacity(0.14)), lineWidth: 4.5)
                        ctx.stroke(
                            path,
                            with: .color(col.opacity(0.68)),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [5, 5], dashPhase: dashPhase)
                        )
                    }
                }

                ForEach(engine.activeBeams) { beam in
                    if engine.agents.contains(where: { $0.id == beam.fromAgentId }),
                       engine.agents.contains(where: { $0.id == beam.toAgentId }) {
                        let p1 = floorPoint(for: engine.visualPosition(for: beam.fromAgentId, at: timeline.date), in: size)
                        let p2 = floorPoint(for: engine.visualPosition(for: beam.toAgentId, at: timeline.date), in: size)
                        let labelPt = CGPoint(x: (p1.x + p2.x) / 2, y: min(p1.y - 4, p2.y - 4) - 22)

                        Text(beam.label)
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 7).padding(.vertical, 2.5)
                            .liquidGlassCapsule(interactive: false)
                            .position(labelPt)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func flyingPacketsLayer(size: CGSize) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: engine.flyingPackets.isEmpty)) { timeline in
            ZStack {
                ForEach(engine.flyingPackets) { pkt in
                    if engine.agents.contains(where: { $0.id == pkt.fromAgentId }),
                       engine.agents.contains(where: { $0.id == pkt.toAgentId }) {
                        let elapsed = max(0, timeline.date.timeIntervalSince(pkt.createdAt))
                        let t = CGFloat(min(1.0, elapsed / 2.2))
                        let raw0 = floorPoint(for: engine.visualPosition(for: pkt.fromAgentId, at: timeline.date), in: size)
                        let raw1 = floorPoint(for: engine.visualPosition(for: pkt.toAgentId, at: timeline.date), in: size)
                        let p0 = CGPoint(x: raw0.x, y: raw0.y - 12)
                        let p1 = CGPoint(x: raw1.x, y: raw1.y - 12)
                        let ctrl = CGPoint(x: (p0.x + p1.x) / 2, y: min(p0.y, p1.y) - 42)
                        let mt = 1.0 - t
                        let curX = mt * mt * p0.x + 2 * mt * t * ctrl.x + t * t * p1.x
                        let curY = mt * mt * p0.y + 2 * mt * t * ctrl.y + t * t * p1.y
                        let opacity = t < 0.85 ? 1.0 : max(0.0, (1.0 - t) / 0.15)

                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color(hex: pkt.accentHex))
                                .frame(width: 5.5, height: 5.5)
                            Text(String(pkt.label.prefix(16)))
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        }
                        .padding(.horizontal, 7).padding(.vertical, 3.5)
                        .liquidGlassCapsule(interactive: false)
                        .opacity(opacity)
                        .position(x: curX, y: curY)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func agentsLayer(size: CGSize) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: engine.activeWalkMotions.isEmpty)) { timeline in
            let now = timeline.date
            ZStack(alignment: .topLeading) {
                ForEach(engine.agents) { agent in
                    let livePos = engine.visualPosition(for: agent.id, at: now)
                    let pt = floorPoint(for: livePos, in: size)
                    let isSelected = engine.selectedAgentId == agent.id
                    let isWalking = engine.walkingAgentIds.contains(agent.id)
                    let strideAmp = engine.strideIntensity(for: agent.id, at: now)
                    let facingLeft = engine.agentFacingLeft[agent.id] ?? false
                    let provName = engine.provider(for: agent.providerId)?.name ?? "API"
                    let cleanBubble = agent.statusBubble.trimmingCharacters(in: .whitespacesAndNewlines)
                    let depthScale = CGFloat(0.92 + min(max(livePos.y, 0.0), 1.0) * 0.14)
                    let spriteHeight = (isSelected ? 70.0 : 62.0) * depthScale

                    let isActiveState = isSelected || isWalking || agent.status.isBusy || agent.status == .chatting
                    let isQuietIdleText = cleanBubble.isEmpty
                        || cleanBubble == "Hazır"
                        || cleanBubble == "Masasında · Hazır"
                        || cleanBubble == "İşe alındı, görev bekliyor"
                        || cleanBubble.hasPrefix("Ofis lideri hazır")
                        || cleanBubble.hasPrefix("Hazır")

                    VStack(spacing: 3) {
                        if isActiveState && !isQuietIdleText {
                            Text(cleanBubble)
                                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 172)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .liquidGlassCard(cornerRadius: 10, interactive: false)
                        }

                        AgentAvatarView(
                            agent: agent,
                            size: spriteHeight,
                            showStatusDot: true,
                            isSelected: isSelected,
                            isWalking: isWalking,
                            strideIntensity: strideAmp,
                            facingLeft: facingLeft,
                            mode: .floorSprite
                        )

                        VStack(spacing: 1) {
                            Text(agent.name)
                                .font(.system(size: 10, weight: isSelected ? .bold : .semibold, design: .rounded))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if isActiveState {
                                Text("\(agent.modelSelectionMode.shortIcon) \(provName) · \(agent.modelId.components(separatedBy: "/").last ?? agent.modelId)")
                                    .font(.system(size: 8, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 132)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .liquidGlassCard(cornerRadius: 8, tint: isSelected ? Color(hex: agent.accentHex) : nil, interactive: false)
                    }
                    .position(x: pt.x, y: pt.y - 6)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(agent.name), \(agent.title)")
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                    .onTapGesture(count: 2) {
                        engine.selectedAgentId = agent.id
                        engine.moveAgent(
                            agent.id,
                            to: agent.deskPosition,
                            zone: .desk,
                            status: agent.status.isBusy ? nil : .idle,
                            bubble: "Hazır"
                        )
                    }
                    .onTapGesture(count: 1) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            engine.selectedAgentId = agent.id
                        }
                    }
                    .contextMenu {
                        Button("Compute Pod'a Dön") {
                            engine.selectedAgentId = agent.id
                            engine.moveAgent(agent.id, to: agent.deskPosition, zone: .desk, status: agent.status.isBusy ? nil : .idle, bubble: "Hazır")
                        }
                        Button("Bellek & İndeks Havuzuna Al") {
                            engine.selectedAgentId = agent.id
                            engine.moveAgent(agent.id, to: Point2D(x: 0.24, y: 0.78), zone: .coffeeLounge, status: agent.status.isBusy ? nil : .chatting, bubble: "🧠 Bellek havuzunu tarıyor")
                        }
                        Button("Senkronizasyon Merkezine Al") {
                            engine.selectedAgentId = agent.id
                            engine.moveAgent(agent.id, to: Point2D(x: 0.50, y: 0.50), zone: .meetingRoom, status: agent.status.isBusy ? nil : .chatting, bubble: "🕸️ Senkronizasyon merkezine bağlanıyor")
                        }
                        Button("Runtime & Build Hub'a Al") {
                            engine.selectedAgentId = agent.id
                            engine.moveAgent(agent.id, to: Point2D(x: 0.76, y: 0.78), zone: .serverRack, status: agent.status.isBusy ? nil : .chatting, bubble: "🖥️ Runtime Hub kontrolü")
                        }
                        Divider()
                        Menu("AI Çekirdek İkonunu Değiştir") {
                            ForEach(OfficeAvatarPreset.allPresets) { preset in
                                Button {
                                    var updated = agent
                                    updated.avatarAsset = preset.assetName
                                    updated.accentHex = preset.accentHex
                                    engine.updateAgent(updated)
                                } label: {
                                    HStack {
                                        Text(preset.label)
                                        if OfficeAvatarPreset.resolvedAsset(for: agent) == preset.assetName {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                        Divider()
                        Button("Sohbet Geçmişini Temizle") {
                            engine.clearHistory(for: agent.id)
                        }
                    }
                    .zIndex(isSelected ? 10_000 : Double(pt.y))
                }
            }
        }
    }

    private var quickBar: some View {
        HStack(spacing: 10) {
                    if let a = engine.selectedAgent {
                        Menu {
                            Section("Aktif Ajanı Seç") {
                                ForEach(engine.agents) { ag in
                                    Button {
                                        engine.selectedAgentId = ag.id
                                    } label: {
                                        HStack {
                                            Text("\(ag.modelSelectionMode.shortIcon) \(ag.name) · \(ag.modelId)")
                                            if ag.id == a.id { Image(systemName: "checkmark") }
                                        }
                                    }
                                }
                            }
                            Divider()
                            Button("✨ Bu Ajan İçin Akıllı Model Seç (ModelRouter)") {
                                let route = engine.recommendedHireRoute(name: a.name, title: a.title, prompt: a.systemPrompt, requestedModel: "auto")
                                var u = a
                                u.providerId = route.provider.id
                                u.modelId = route.modelId
                                u.fallbackModelIds = route.fallbackModelIds
                                u.agyConversationId = nil
                                engine.updateAgent(u)
                            }
                            Button("⚖️ Ekip Modellerini Çeşitlendir") {
                                _ = engine.rebalanceAgentsToHealthyProviders()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                AgentAvatarView(agent: a, size: 22, showStatusDot: true, isSelected: false, mode: .compactBadge)
                                Text(a.name)
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .fixedSize()
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .liquidGlassCapsule(interactive: false)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .layoutPriority(2)

                        Menu {
                            let suggestions = engine.suggestedModelCandidates(name: a.name, title: a.title, prompt: a.systemPrompt, limit: 6)
                            if !suggestions.isEmpty {
                                Section("✨ Önerilen (Tüm Sağlayıcılar)") {
                                    ForEach(suggestions) { s in
                                        Button {
                                            var u = a
                                            u.providerId = s.provider.id
                                            u.modelId = s.modelId
                                            u.agyConversationId = nil
                                            engine.updateAgent(u)
                                        } label: {
                                            HStack {
                                                Text("\(s.provider.name) · \(s.modelId)")
                                                if a.providerId == s.provider.id && a.modelId == s.modelId {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            ForEach(engine.providers.filter { $0.isEnabled && $0.isConfigured && !$0.uniqueModels.isEmpty }) { p in
                                Menu(p.name) {
                                    ForEach(p.uniqueModels.prefix(20), id: \.self) { m in
                                        Button {
                                            var u = a
                                            u.providerId = p.id
                                            u.modelId = m
                                            u.agyConversationId = nil
                                            engine.updateAgent(u)
                                        } label: {
                                            HStack {
                                                Text(m)
                                                if a.providerId == p.id && a.modelId == m { Image(systemName: "checkmark") }
                                            }
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "cpu.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                                Text(a.modelId.components(separatedBy: "/").last ?? a.modelId)
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                    .frame(maxWidth: 96)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 7.5, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .liquidGlassCapsule(interactive: false)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Sağlayıcı ve modeli tek tıkla değiştir (\(engine.provider(for: a.providerId)?.name ?? "API") · \(a.modelId))")
                    }

            let activeAgent = engine.selectedAgent
            GlassChatInputBar(
                text: $quickPrompt,
                placeholder: "Ajana hızlı görev yaz... (↵ Gönder)",
                isBusy: activeAgent?.status.isBusy ?? false,
                accent: activeAgent.map { Color(hex: $0.accentHex) } ?? .accentColor,
                compact: true,
                enableCmdReturnShortcut: !showInspector,
                onSend: { prompt in
                    guard let target = engine.selectedAgent, !target.status.isBusy else { return }
                    engine.sendMessage(to: target.id, text: prompt)
                },
                onStop: {
                    if let activeId = engine.selectedAgent?.id {
                        engine.cancelTask(for: activeId)
                    }
                }
            )
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .liquidGlassBar()
    }

    private var planBoardOverlay: some View {
        let doneCount = engine.planTasks.filter { $0.status == .done }.count
        let total = engine.planTasks.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checklist")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.blue)
                Text(engine.activePlanGoal.isEmpty ? "Aktif Görev Planı" : engine.activePlanGoal)
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(doneCount)/\(total)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(.blue.opacity(0.20), in: Capsule())
                Button {
                    withAnimation(.spring(response: 0.25)) { planExpanded.toggle() }
                } label: {
                    Image(systemName: planExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(planExpanded ? "Planı daralt" : "Planı genişlet")
                if engine.activeBusyCount == 0 {
                    Button {
                        withAnimation { engine.clearPlan() }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Plan panosunu temizle")
                    .help("Plan panosunu temizle")
                }
            }

            if planExpanded {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible(minimum: 140), spacing: 6)], spacing: 5) {
                        ForEach(Array(engine.planTasks.enumerated()), id: \.element.id) { idx, t in
                            HStack(spacing: 6) {
                                Image(systemName: taskIconName(for: t.status))
                                    .font(.system(size: 10))
                                    .foregroundStyle(taskColor(for: t.status))
                                Text("\(idx + 1). \(t.title)")
                                    .font(.system(size: 10))
                                    .lineLimit(1)
                                    .foregroundStyle(t.status == .done ? .secondary : .primary)
                                Spacer(minLength: 4)
                                Text(t.assigneeName)
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.08), in: Capsule())
                            }
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 96)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func taskIconName(for status: OfficeTaskStatus) -> String {
        switch status {
        case .pending: return "circle"
        case .inProgress: return "arrow.trianglehead.2.clockwise"
        case .done: return "checkmark.circle.fill"
        case .blocked: return "exclamationmark.triangle.fill"
        }
    }

    private func taskColor(for status: OfficeTaskStatus) -> Color {
        switch status {
        case .pending: return .secondary
        case .inProgress: return .blue
        case .done: return .green
        case .blocked: return .red
        }
    }

    private var dialogueFeedOverlay: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.teal)
                Text("Canlı Ekip Konuşmaları")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                Text("\(engine.officeDialogues.count)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(.teal.opacity(0.20), in: Capsule())
                Spacer(minLength: 4)
                if !engine.officeDialogues.isEmpty {
                    Button("Temizle") {
                        withAnimation { engine.clearDialogues() }
                    }
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
                Button {
                    withAnimation(.spring(response: 0.25)) { dialogueExpanded.toggle() }
                } label: {
                    Image(systemName: dialogueExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if dialogueExpanded {
                if engine.officeDialogues.isEmpty {
                    Text("Ajanlar ofiste birbirleriyle sohbet ettiğinde veya görev devrettiğinde konuşmalar burada canlı akar.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(engine.officeDialogues.prefix(25)) { msg in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("\(msg.fromEmoji) \(msg.fromName)")
                                        .font(.system(size: 10, weight: .bold))
                                    Text("→ \(msg.toName):")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Text(msg.content.replacingOccurrences(of: "\n", with: " "))
                                        .font(.system(size: 10))
                                        .lineLimit(2)
                                    Spacer(minLength: 4)
                                    Text(msg.kind.rawValue)
                                        .font(.system(size: 8.5, weight: .bold))
                                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                                        .background(dialogueKindColor(msg.kind).opacity(0.18), in: Capsule())
                                        .foregroundStyle(dialogueKindColor(msg.kind))
                                    Text(msg.timestamp, format: .dateTime.hour().minute())
                                        .font(.system(size: 8.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                    .frame(maxHeight: 112)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassCard(cornerRadius: 14, interactive: false)
    }

    private func dialogueKindColor(_ kind: DialogueKind) -> Color {
        switch kind {
        case .social: return .secondary
        case .debate: return Color(hex: "#818CF8")
        case .handoff: return Color(hex: "#38BDF8")
        case .review: return .green
        case .buildFix: return .orange
        case .retrospective: return Color(hex: "#2DD4BF")
        }
    }
}


private struct IsometricGlassDeskView: View {
    let accent: Color
    let working: Bool
    let isSelected: Bool
    let isDark: Bool

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let cx = w * 0.5
            let cy = h * 0.56

            // 1) Subtle ambient shadow under compute pod
            ctx.fill(
                Path(ellipseIn: CGRect(x: cx - 48, y: cy + 6, width: 96, height: 28)),
                with: .radialGradient(
                    Gradient(colors: [Color.black.opacity(isDark ? 0.40 : 0.16), .clear]),
                    center: CGPoint(x: cx, y: cy + 20),
                    startRadius: 2,
                    endRadius: 48
                )
            )

            // 2) Precision anodized aluminum / slate pod plinth
            let topFront = CGPoint(x: cx, y: cy + 16)
            let topLeft = CGPoint(x: cx - 46, y: cy - 2)
            let topBack = CGPoint(x: cx, y: cy - 20)
            let topRight = CGPoint(x: cx + 46, y: cy - 2)

            var podBase = Path()
            podBase.move(to: topLeft)
            podBase.addLine(to: topFront)
            podBase.addLine(to: topRight)
            podBase.addLine(to: CGPoint(x: topRight.x, y: topRight.y + 5))
            podBase.addLine(to: CGPoint(x: topFront.x, y: topFront.y + 5))
            podBase.addLine(to: CGPoint(x: topLeft.x, y: topLeft.y + 5))
            podBase.closeSubpath()
            ctx.fill(podBase, with: .color(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)))

            // 3) Isometric Liquid Glass compute platform
            var podTop = Path()
            podTop.move(to: topBack)
            podTop.addLine(to: topRight)
            podTop.addLine(to: topFront)
            podTop.addLine(to: topLeft)
            podTop.closeSubpath()

            ctx.fill(
                podTop,
                with: .linearGradient(
                    Gradient(colors: [
                        (isDark ? Color.white : Color(red: 0.72, green: 0.80, blue: 0.90)).opacity(isSelected ? 0.18 : 0.11),
                        (isDark ? Color(red: 0.20, green: 0.25, blue: 0.34) : Color(red: 0.56, green: 0.64, blue: 0.75)).opacity(0.16)
                    ]),
                    startPoint: topBack,
                    endPoint: topFront
                )
            )
            let rimColor = (working || isSelected)
                ? accent.opacity(isSelected ? 0.75 : 0.55)
                : (isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.14))
            ctx.stroke(podTop, with: .color(rimColor), lineWidth: isSelected ? 1.3 : 0.9)

            // 4) Minimalist floating frosted telemetry display plane (replaces chair/mug/plant/keyboard)
            var screen = Path()
            let sBL = CGPoint(x: cx - 22, y: cy - 10)
            let sBR = CGPoint(x: cx + 10, y: cy - 22)
            let sTR = CGPoint(x: cx + 10, y: cy - 40)
            let sTL = CGPoint(x: cx - 22, y: cy - 28)
            screen.move(to: sBL)
            screen.addLine(to: sBR)
            screen.addLine(to: sTR)
            screen.addLine(to: sTL)
            screen.closeSubpath()

            ctx.fill(
                screen,
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.09, green: 0.13, blue: 0.19).opacity(isDark ? 0.82 : 0.72),
                        Color(red: 0.16, green: 0.22, blue: 0.32).opacity(working ? 0.78 : 0.55)
                    ]),
                    startPoint: sBL,
                    endPoint: sTR
                )
            )
            ctx.stroke(
                screen,
                with: .color(working ? accent.opacity(0.70) : Color.white.opacity(0.24)),
                lineWidth: 0.9
            )

            // Telemetry compute waveform lines inside frosted viewport
            for row in 0..<3 {
                let yOff = CGFloat(row) * 4.2
                var bar = Path()
                bar.move(to: CGPoint(x: cx - 17, y: cy - 24 + yOff))
                bar.addLine(to: CGPoint(x: cx - (row == 1 ? 4 : -2), y: cy - 31 + yOff))
                let barColor = working ? accent.opacity(0.85 - Double(row) * 0.15) : Color.white.opacity(0.28)
                ctx.stroke(bar, with: .color(barColor), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
            }
            // Tiny single node status LED on viewport corner
            ctx.fill(
                Path(ellipseIn: CGRect(x: cx + 4, y: cy - 35.5, width: 3.0, height: 3.0)),
                with: .color(working ? Color.green : Color.white.opacity(0.45))
            )
        }
        .frame(width: 124, height: 80)
    }
}

private struct FloorWalkMarkerView: View {
    let accent: Color
    @State private var expanded = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(accent.opacity(expanded ? 0.0 : 0.85), lineWidth: 2.0)
                .frame(width: expanded ? 44 : 12, height: expanded ? 22 : 6)
            Circle()
                .fill(accent.opacity(expanded ? 0.0 : 0.7))
                .frame(width: 6, height: 4)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.95)) {
                expanded = true
            }
        }
    }
}
