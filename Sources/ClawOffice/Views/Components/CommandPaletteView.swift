import SwiftUI

struct CommandPaletteItem: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let systemImage: String
    let badge: String
    let tintHex: String
}

struct CommandPaletteView: View {
    @EnvironmentObject var engine: OfficeEngine
    @Environment(\.dismiss) private var dismiss
    @Binding var selectedSection: AppSection

    @State private var query: String = ""
    @State private var memoryHits: [MemorySearchHit] = []
    @FocusState private var searchFocused: Bool

    private var staticItems: [CommandPaletteItem] {
        var items: [CommandPaletteItem] = []

        for sec in AppSection.allCases {
            items.append(CommandPaletteItem(
                id: "sec:\(sec.rawValue)",
                title: sec.rawValue,
                subtitle: "Bölüme git",
                systemImage: sec.icon,
                badge: "BÖLÜM",
                tintHex: "#38BDF8"
            ))
        }

        for agent in engine.agents {
            items.append(CommandPaletteItem(
                id: "agent:\(agent.id.uuidString)",
                title: "\(agent.emoji) \(agent.name)",
                subtitle: "\(agent.title) · \(agent.modelId)",
                systemImage: "person.crop.circle.fill",
                badge: "AJAN",
                tintHex: agent.accentHex
            ))
        }

        items.append(CommandPaletteItem(
            id: "act:quantum",
            title: "Quantum S* Modunu Aç/Kapat (\(engine.cognitiveMode.rawValue))",
            subtitle: "3-dal paralel hipotez + deterministik doğrulama yargıcı",
            systemImage: "atom",
            badge: "ZİHİN",
            tintHex: "#A855F7"
        ))
        items.append(CommandPaletteItem(
            id: "act:caveman",
            title: "Caveman Modu Döngüsü (\(engine.cavemanMode.rawValue))",
            subtitle: "Yanıt token yoğunluğunu değiştir (Kapalı/Lite/Full/Ultra)",
            systemImage: "bolt.shield.fill",
            badge: "TOKEN",
            tintHex: "#F59E0B"
        ))
        items.append(CommandPaletteItem(
            id: "act:ping",
            title: "Tüm API Sağlayıcılarını Test Et",
            subtitle: "EVREN, OpenRouter, Kilo Gateway, Antigravity CLI sağlık kontrolü",
            systemImage: "waveform.path.ecg",
            badge: "EYLEM",
            tintHex: "#10B981"
        ))
        items.append(CommandPaletteItem(
            id: "act:graphify",
            title: "Graphify Bilgi Grafını Güncelle",
            subtitle: "Mevcut kod tabanını AST bilgi grafına indeksle",
            systemImage: "point.3.connected.trianglepath.dotted",
            badge: "EYLEM",
            tintHex: "#06B6D4"
        ))
        items.append(CommandPaletteItem(
            id: "act:fresh",
            title: "Yeni Temiz Oturum Başlat (Fresh)",
            subtitle: "Sohbet, görev ve yama geçmişini sıfırla (API anahtarları ve SQLite bilgi tabanı korunur)",
            systemImage: "arrow.counterclockwise",
            badge: "TEMİZLE",
            tintHex: "#F43F5E"
        ))
        if let sprint = engine.activeSprintSession, sprint.status == .paused || sprint.status == .failed {
            items.append(CommandPaletteItem(
                id: "act:resume-sprint",
                title: "Duraklatılmış Sprinti Sürdür (Faz \(sprint.currentIteration)/\(sprint.maxIterations))",
                subtitle: sprint.goal,
                systemImage: "play.circle.fill",
                badge: "KURTAR",
                tintHex: "#F97316"
            ))
        }
        return items
    }

    private var filteredItems: [CommandPaletteItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return staticItems }
        let normQ = MemoryIndexService.normalizeTurkish(q)
        return staticItems.filter { item in
            let hay = MemoryIndexService.normalizeTurkish("\(item.title) \(item.subtitle) \(item.badge)")
            return hay.contains(normQ)
        }
    }

    var body: some View {
        ZStack {
            AmbientGlassBackdrop()
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    TextField("Komut, bölüm, ajan veya geçmiş hafıza ara... (⌘K)", text: $query)
                        .textFieldStyle(.plain)
                        .font(.title3.weight(.medium))
                        .focused($searchFocused)
                        .onSubmit {
                            if let first = filteredItems.first {
                                execute(first)
                            }
                        }
                    if !query.isEmpty {
                        Button {
                            query = ""
                            memoryHits = []
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Button("ESC") { dismiss() }
                        .font(.caption.monospaced())
                        .liquidGlassButton(prominent: false)
                        .controlSize(.small)
                        .keyboardShortcut(.escape, modifiers: [])
                }
                .padding(12)
                .liquidGlassCard(cornerRadius: 14, interactive: false)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredItems) { item in
                            Button {
                                execute(item)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: item.systemImage)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title)
                                            .font(.callout.weight(.semibold))
                                            .lineLimit(1)
                                        Text(item.subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(item.badge)
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .liquidGlassCapsule(interactive: false)
                                }
                                .padding(9)
                                .liquidGlassCard(cornerRadius: 11, tint: nil, interactive: true)
                            }
                            .buttonStyle(.plain)
                        }

                        if !memoryHits.isEmpty {
                            Text("SQLite Hibrit Hafıza Sonuçları")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                                .padding(.top, 6)
                            ForEach(memoryHits) { hit in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text("\(hit.source.uppercased()) · \(hit.agentName)")
                                            .font(.caption2.bold())
                                            .foregroundStyle(.primary.opacity(0.85))
                                        Spacer()
                                        Text(String(format: "%.3f", hit.score))
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Text(hit.snippet)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                .padding(8)
                                .liquidGlassCard(cornerRadius: 10, interactive: false)
                            }
                        }
                    }
                }
                .softScrollEdgeEffect()
            }
            .padding(18)
        }
        .frame(minWidth: 580, minHeight: 440, idealHeight: 520)
        .onAppear { searchFocused = true }
        .task(id: query) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3 else {
                memoryHits = []
                return
            }
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard !Task.isCancelled else { return }
            let svc = engine.memoryService
            let ws = engine.workspacePath
            let found = await Task.detached(priority: .utility) {
                svc.searchMemory(query: trimmed, agentId: nil, workspacePath: ws, limit: 5)
            }.value
            if !Task.isCancelled {
                memoryHits = found
            }
        }
    }

    private func execute(_ item: CommandPaletteItem) {
        if item.id.hasPrefix("sec:") {
            let raw = String(item.id.dropFirst(4))
            if let sec = AppSection(rawValue: raw) {
                selectedSection = sec
            }
        } else if item.id.hasPrefix("agent:"),
                  let uid = UUID(uuidString: String(item.id.dropFirst(6))) {
            engine.selectedAgentId = uid
            selectedSection = .office
        } else if item.id == "act:quantum" {
            let all = CognitiveReasoningMode.allCases
            if let cur = all.firstIndex(of: engine.cognitiveMode) {
                engine.cognitiveMode = all[(cur + 1) % all.count]
            }
        } else if item.id == "act:caveman" {
            let all = CavemanMode.allCases
            if let cur = all.firstIndex(of: engine.cavemanMode) {
                engine.cavemanMode = all[(cur + 1) % all.count]
                engine.saveConfig()
            }
        } else if item.id == "act:ping" {
            engine.checkProvidersHealth()
            selectedSection = .providers
        } else if item.id == "act:graphify" {
            let ws = engine.workspacePath
            Task { @MainActor in
                await engine.scheduleGraphifyAutoIndexIfNeeded(for: ws, incremental: true)
            }
            selectedSection = .powerTools
        } else if item.id == "act:fresh" {
            engine.startFreshSession()
            selectedSection = .office
        } else if item.id == "act:resume-sprint" {
            engine.resumeAutonomousSprint()
            selectedSection = .evolution
        }
        dismiss()
    }
}
