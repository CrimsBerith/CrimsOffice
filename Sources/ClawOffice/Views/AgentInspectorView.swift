import SwiftUI
import AppKit

/// Pure helpers for keeping chat message previews and tool-call summaries compact in the inspector.
enum ChatDisplayCompactor {
    static func isLong(_ rawDisplay: String) -> Bool {
        let normalized = rawDisplay
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if normalized.count > 220 { return true }
        let newlines = normalized.reduce(into: 0) { if $1 == "\n" { $0 += 1 } }
        if newlines >= 4 { return true }
        let lines = normalized.components(separatedBy: "\n")
        for (idx, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") || t.hasPrefix("~~~") { return true }
            if t.hasPrefix("|"), idx + 1 < lines.count {
                let nextT = lines[idx + 1].trimmingCharacters(in: .whitespaces)
                let sep = nextT.replacingOccurrences(of: "|", with: "").trimmingCharacters(in: .whitespaces)
                if nextT.hasPrefix("|"), !sep.isEmpty, sep.allSatisfy({ $0 == "-" || $0 == ":" || $0 == " " }) {
                    return true
                }
            }
        }
        return false
    }

    static func compactMetaLabel(for rawDisplay: String) -> String {
        let normalized = rawDisplay
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let count = normalized.count
        let lines = max(1, normalized.components(separatedBy: "\n").count)
        let charStr = count >= 1000
            ? String(format: "%.1fK kr", Double(count) / 1000.0)
            : "\(count) kr"
        return "\(charStr) · \(lines) satır"
    }

    static func toolCallsSummary(_ calls: [ToolCallRecord]) -> String {
        guard !calls.isEmpty else { return "" }
        if calls.count == 1 {
            let call = calls[0]
            let arg = call.argument
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if arg.isEmpty || arg == "." {
                return "1 araç: \(call.name)"
            }
            let shortArg = arg.count > 26 ? String(arg.prefix(26)) + "…" : arg
            return "\(call.name) · \(shortArg)"
        }
        let last = calls.last?.name ?? ""
        return "\(calls.count) araç çalıştırıldı · son: \(last)"
    }

    static func collapsedPreview(for rawDisplay: String, maxLines: Int = 3, maxChars: Int = 180) -> String {
        let normalized = rawDisplay
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return rawDisplay }

        var lines = normalized.components(separatedBy: "\n")

        // Skip redundant failover banner lines when actual prose follows (footer badge already shows model switch)
        var nonBannerStart = 0
        while nonBannerStart < lines.count {
            let t = lines[nonBannerStart].trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("> ⚡️ **Otomatik Devralma:**") || t.isEmpty {
                nonBannerStart += 1
            } else {
                break
            }
        }
        if nonBannerStart > 0 && nonBannerStart < lines.count {
            lines = Array(lines.dropFirst(nonBannerStart))
        }

        // Fold fenced code blocks and markdown tables into single-line inline badges
        var folded: [String] = []
        var idx = 0
        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if let fence = trimmed.first, fence == "`" || fence == "~" {
                let runLen = trimmed.prefix(while: { $0 == fence }).count
                if runLen >= 3 {
                    let lang = String(trimmed.dropFirst(runLen)).trimmingCharacters(in: .whitespaces)
                    idx += 1
                    var codeLineCount = 0
                    while idx < lines.count {
                        let inner = lines[idx].trimmingCharacters(in: .whitespaces)
                        if inner.first == fence,
                           inner.prefix(while: { $0 == fence }).count >= runLen,
                           inner.dropFirst(inner.prefix(while: { $0 == fence }).count).trimmingCharacters(in: .whitespaces).isEmpty {
                            idx += 1
                            break
                        }
                        codeLineCount += 1
                        idx += 1
                    }
                    let label = lang.isEmpty ? "kod" : lang
                    folded.append("`[\(label) · \(max(1, codeLineCount)) satır]`")
                    continue
                }
            }

            if trimmed.hasPrefix("|"), idx + 1 < lines.count {
                let nextTrimmed = lines[idx + 1].trimmingCharacters(in: .whitespaces)
                let strippedSep = nextTrimmed.replacingOccurrences(of: "|", with: "").trimmingCharacters(in: .whitespaces)
                if nextTrimmed.hasPrefix("|"), !strippedSep.isEmpty, strippedSep.allSatisfy({ $0 == "-" || $0 == ":" || $0 == " " }) {
                    idx += 2
                    var rowCount = 0
                    while idx < lines.count && lines[idx].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                        rowCount += 1
                        idx += 1
                    }
                    folded.append("`[tablo · \(max(1, rowCount)) satır]`")
                    continue
                }
            }

            if !trimmed.isEmpty {
                folded.append(lines[idx])
            }
            idx += 1
        }

        let sourceLines = folded.isEmpty ? lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty } : folded
        let head = Array(sourceLines.prefix(maxLines)).joined(separator: "\n")
        let droppedLines = sourceLines.count > maxLines

        if head.count > maxChars {
            var prefix = String(head.prefix(maxChars))
            if let lastSpace = prefix.lastIndex(where: { $0 == " " || $0 == "\n" }),
               prefix.distance(from: prefix.startIndex, to: lastSpace) > maxChars / 2 {
                prefix = String(prefix[..<lastSpace])
            }
            // Avoid slicing inside an inline `[...]` badge leaving an unclosed backtick
            if prefix.filter({ $0 == "`" }).count % 2 == 1,
               let lastTick = prefix.lastIndex(of: "`") {
                let beforeTick = String(prefix[..<lastTick]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !beforeTick.isEmpty {
                    prefix = beforeTick
                }
            }
            return prefix.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return head + (droppedLines ? "\n…" : "")
    }
}

struct ToolCallBadgeView: View {
    let call: ToolCallRecord
    var collapseEpoch: Int = 0
    @State private var isExpanded = false

    var toolIcon: String {
        switch call.name {
        case "list_dir", "find_by_name", "find_files", "glob": return "folder.fill"
        case "read_file", "view_file": return "doc.text.fill"
        case "grep_search", "search_code": return "magnifyingglass"
        case "write_file", "patch_file", "multi_patch", "write_to_file", "replace_file_content", "multi_replace_file_content": return "pencil.and.outline"
        case "git_status", "git_diff": return "arrow.triangle.branch"
        case "build_gate": return "hammer.fill"
        case "shell", "run_command": return "terminal.fill"
        case "hire_agent": return "person.badge.plus.fill"
        case "delegate", "assign_task": return "arrow.right.circle.fill"
        case "dismiss_agent": return "person.badge.minus"
        case "graphify_query", "graphify_update", "graphify_path": return "point.3.connected.trianglepath.dotted"
        case "system_info": return "cpu.fill"
        case "open_app": return "macwindow"
        case "open_path": return "folder.badge.gearshape"
        case "browser_open", "browser_navigate", "browser_goto", "browser_snapshot", "browser_click", "browser_type", "browser_select", "browser_scroll", "browser_wait", "browser_eval", "browser_screenshot", "browser_handoff":
            return "safari.fill"
        case "run_swarm", "swarm_status": return "hexagon.fill"
        case "list_connectors", "use_connector", "create_connector": return "cable.connector"
        case "search_github", "inspect_github_repo", "install_github_skill": return "chevron.left.forwardslash.chevron.right"
        case "create_skill": return "sparkles.square.filled.on.square"
        default: return "wrench.and.screwdriver.fill"
        }
    }

    var accentColor: Color {
        switch call.name {
        case "hire_agent", "delegate", "assign_task", "run_swarm", "swarm_status": return .purple
        case "write_file", "patch_file", "multi_patch", "write_to_file", "replace_file_content", "multi_replace_file_content", "create_skill", "install_github_skill": return .green
        case "shell", "run_command", "system_info", "build_gate": return .orange
        case "read_file", "view_file", "list_dir", "grep_search", "search_code", "find_by_name", "find_files", "glob", "git_status", "git_diff", "search_github", "inspect_github_repo": return .blue
        case "graphify_query", "graphify_update", "graphify_path", "browser_open", "browser_navigate", "browser_goto", "browser_snapshot", "browser_click", "browser_type", "browser_select", "browser_scroll", "browser_wait", "browser_eval", "browser_screenshot", "browser_handoff": return .cyan
        case "list_connectors", "use_connector", "create_connector": return .teal
        default: return .secondary
        }
    }

    var body: some View {
        let effectiveColor = call.succeeded ? accentColor : Color.red
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if !call.output.isEmpty {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: call.succeeded ? toolIcon : "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(effectiveColor)
                    Text(call.name)
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if !call.argument.isEmpty && call.argument != "." {
                        Text(call.argument)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Image(systemName: call.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(call.succeeded ? Color.green.opacity(0.85) : Color.red)
                    if !call.output.isEmpty {
                        HStack(spacing: 3) {
                            Text(isExpanded ? "Gizle" : "Çıktı")
                                .font(.system(size: 9, weight: .medium))
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .liquidGlassCard(cornerRadius: 8, tint: effectiveColor, interactive: false)
            }
            .buttonStyle(.plain)

            if isExpanded && !call.output.isEmpty {
                let outLines = max(1, call.output.components(separatedBy: "\n").count)
                let previewOut = call.output.count > 6_000
                    ? String(call.output.prefix(6_000)) + "\n… (+\(call.output.count - 6_000) kr; tamamı için Kopyala)"
                    : call.output
                SmokedGlassSurface(cornerRadius: 8) {
                    VStack(spacing: 0) {
                        HStack(spacing: 5) {
                            Circle().fill(Color.red.opacity(0.85)).frame(width: 6, height: 6)
                            Circle().fill(Color.yellow.opacity(0.85)).frame(width: 6, height: 6)
                            Circle().fill(Color.green.opacity(0.85)).frame(width: 6, height: 6)
                            Text("Çıktı · \(call.name) · \(outLines) satır")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.70))
                                .padding(.leading, 4)
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(call.output, forType: .string)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "doc.on.doc").font(.system(size: 8))
                                    Text("Kopyala").font(.system(size: 8))
                                }
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.white.opacity(0.08), in: Capsule())
                                .foregroundStyle(.white.opacity(0.75))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(Color.white.opacity(0.05))

                        Divider().background(Color.white.opacity(0.1))

                        ScrollView {
                            Text(previewOut)
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(7)
                        }
                        .frame(maxHeight: 150)
                        .foregroundStyle(Color(red: 0.48, green: 0.94, blue: 0.60))
                    }
                }
            }
        }
        .onChange(of: collapseEpoch) { _, _ in
            isExpanded = false
        }
    }
}

struct ChatMessageBubbleView: View {
    let msg: ChatMessage
    let agent: OfficeAgent
    var collapseEpoch: Int = 0
    var onOpenArtifact: ((GeneratedArtifact) -> Void)? = nil
    var onSubmitA2UI: ((String) -> Void)? = nil
    @State private var isExpanded = false
    @State private var showToolCalls = false
    @State private var showReasoning = false
    @State private var copiedJustNow = false

    private var isSummary: Bool {
        ContextCompactor.isSummaryMessage(msg)
    }

    var body: some View {
        let isStreamingLast = agent.status.isBusy && msg.id == agent.messages.last?.id
        let clean = PowerShellTools.stripToolTags(from: msg.content, stripTrailingIncomplete: isStreamingLast)
        let rawDisplay: String = {
            if !clean.isEmpty { return clean }
            if msg.content.isEmpty { return "Yanıt üretiliyor..." }
            if isStreamingLast { return "⚡️ *Araç adımı hazırlanıyor...*" }
            return msg.toolCalls.isEmpty ? msg.content : "⚡️ *Araç adımları tamamlandı.*"
        }()
        let isLongMessage = !isStreamingLast && ChatDisplayCompactor.isLong(rawDisplay)
        let displayText = (isLongMessage && !isExpanded)
            ? ChatDisplayCompactor.collapsedPreview(for: rawDisplay)
            : rawDisplay

        VStack(alignment: msg.role == "user" ? .trailing : .leading, spacing: 4) {
            if isSummary {
                summaryCollapsibleCard
            } else {
                // Deep Reasoning Box (if available)
                if let r = msg.reasoning, !r.isEmpty {
                    DisclosureGroup(isExpanded: $showReasoning) {
                        ScrollView {
                            Text(r)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(7)
                        }
                        .frame(maxHeight: 180)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    } label: {
                        Label("Akıl Yürütme (\(r.count) kr)", systemImage: "brain.head.profile")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.purple)
                    }
                    .padding(.vertical, 1)
                }

                // Grouped Collapsible Tool Execution Summary
                if !msg.toolCalls.isEmpty {
                    toolCallsGroupSection
                }

                // Main Message Content
                if !msg.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(msg.attachments) { att in
                                HStack(spacing: 5) {
                                    if att.mimeType.hasPrefix("image/"),
                                       let b64 = att.base64Preview,
                                       let data = Data(base64Encoded: b64),
                                       let nsImg = NSImage(data: data) {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 28, height: 28)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                    } else {
                                        Image(systemName: "doc.fill").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(att.fileName).font(.caption2.weight(.semibold)).lineLimit(1)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .liquidGlassCapsule(interactive: false)
                            }
                        }
                    }
                }

                messageBubbleContent(
                    displayText: displayText,
                    isLongMessage: isLongMessage,
                    metaLabel: ChatDisplayCompactor.compactMetaLabel(for: rawDisplay)
                )

                if msg.role != "user" && !isStreamingLast {
                    let inlineArtifacts = ArtifactStudioService.extractArtifacts(from: clean, agentName: agent.name, messageId: msg.id)
                    if !inlineArtifacts.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(inlineArtifacts) { art in
                                    Button {
                                        onOpenArtifact?(art)
                                    } label: {
                                        Label("\(art.kind.displayLabel) · Studio'da Aç", systemImage: art.kind.systemImage)
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .liquidGlassButton(prominent: false)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    let a2uiForms = ArtifactStudioService.extractA2UIForms(from: clean)
                    ForEach(a2uiForms) { spec in
                        A2UIFormCardView(spec: spec) { answerText in
                            onSubmitA2UI?(answerText)
                        }
                    }
                }

                // Assistant Footer Metadata
                if msg.role != "user", let m = msg.modelUsed {
                    HStack(spacing: 5) {
                        if msg.usedFallback {
                            Text("⚡️ \(m)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 5).padding(.vertical, 1.5)
                                .liquidGlassCapsule(tint: .orange, interactive: false)
                        } else {
                            Text("\(msg.providerName ?? "") · \(m)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if let ms = msg.latencyMs {
                            Text("· \(ms) ms").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.secondary)
                        }
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(clean.isEmpty ? rawDisplay : clean, forType: .string)
                            copiedJustNow = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedJustNow = false }
                        } label: {
                            HStack(spacing: 2) {
                                Image(systemName: copiedJustNow ? "checkmark" : "doc.on.doc").font(.system(size: 8.5))
                                Text(copiedJustNow ? "Kopyalandı" : "Kopyala").font(.system(size: 9))
                            }
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(copiedJustNow ? .green : .secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: (msg.role == "user" && !isSummary) ? .trailing : .leading)
        .onChange(of: collapseEpoch) { _, _ in
            isExpanded = false
            showToolCalls = false
            showReasoning = false
        }
    }

    @ViewBuilder
    private var toolCallsGroupSection: some View {
        let failCount = msg.toolCalls.filter { !$0.succeeded }.count
        let okCount = msg.toolCalls.count - failCount
        let groupTint: Color = failCount > 0 ? .orange : .secondary

        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showToolCalls.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: failCount > 0 ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(failCount > 0 ? .orange : .accentColor)
                    Text(ChatDisplayCompactor.toolCallsSummary(msg.toolCalls))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if okCount > 0 {
                        Text("\(okCount) ✓")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.green)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if failCount > 0 {
                        Text("\(failCount) ✕")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    HStack(spacing: 2) {
                        Text(showToolCalls ? "Gizle" : "Detay")
                            .font(.system(size: 9, weight: .medium))
                        Image(systemName: showToolCalls ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 9).padding(.vertical, 5)
                .liquidGlassCard(cornerRadius: 9, tint: groupTint, interactive: false)
            }
            .buttonStyle(.plain)

            if showToolCalls {
                let toolList = VStack(alignment: .leading, spacing: 3) {
                    ForEach(msg.toolCalls) { call in
                        ToolCallBadgeView(call: call, collapseEpoch: collapseEpoch)
                    }
                }
                if msg.toolCalls.count > 3 {
                    ScrollView {
                        toolList
                    }
                    .frame(maxHeight: 220)
                } else {
                    toolList
                }
            }
        }
    }

    private var summaryCollapsibleCard: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ScrollView {
                Text(msg.content)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: msg.role == "user" ? nil : .infinity, alignment: msg.role == "user" ? .trailing : .leading)
                    .padding(7)
            }
            .frame(maxHeight: 180)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.compress.vertical").foregroundStyle(.teal)
                Text("Otomatik Bağlam Özeti (\(msg.content.count) kr)")
                    .font(.caption.bold())
                    .foregroundStyle(.teal)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .liquidGlassCard(cornerRadius: 11, tint: .teal, interactive: false)
    }

    @ViewBuilder
    private func messageBubbleContent(displayText: String, isLongMessage: Bool, metaLabel: String) -> some View {
        let isUser = msg.role == "user"
        let bodyContent = VStack(alignment: .leading, spacing: 5) {
            MarkdownMessageView(
                text: displayText,
                baseFontSize: 12.5,
                compact: true,
                textColor: isUser ? Color.white : Color.primary
            )
            .equatable()
            .tint(isUser ? Color.white : Color.accentColor)
            .textSelection(.enabled)
            .frame(maxWidth: isUser ? nil : .infinity, alignment: .leading)

            if isLongMessage {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.up.circle.fill" : "chevron.down.circle.fill")
                            .font(.system(size: 10))
                        Text(isExpanded ? "Mesajı Daralt" : "Tamamını Göster (\(metaLabel))")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(msg.role == "user" ? Color.white.opacity(0.92) : Color.accentColor)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 7)

        if msg.role == "user" {
            bodyContent
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(hex: agent.accentHex), Color(hex: agent.accentHex).opacity(0.76)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
                        )
                        .shadow(color: Color(hex: agent.accentHex).opacity(0.28), radius: 6, y: 2)
                )
        } else {
            bodyContent.liquidGlassCard(cornerRadius: 14, tint: nil, interactive: false)
        }
    }
}

struct AgentInspectorView: View {
    @EnvironmentObject var engine: OfficeEngine
    @State private var text = ""
    @State private var editingAgent: OfficeAgent? = nil
    @State private var clearConfirmAgentId: UUID? = nil
    @State private var autoFollowBottom = true
    @State private var collapseEpoch = 0
    @State private var showMemorySearch = false
    @State private var memoryQuery = ""
    @State private var memoryHits: [MemorySearchHit] = []
    @State private var pendingAttachments: [ChatAttachment] = []
    @State private var hoveringChatScroll = false
    @State private var scrollWheelMonitor: Any? = nil

    var body: some View {
        directChatBody
            .background(Color.clear)
            .onAppear {
                if scrollWheelMonitor == nil {
                    scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                        if hoveringChatScroll, event.scrollingDeltaY > 2.0, autoFollowBottom {
                            Task { @MainActor in
                                autoFollowBottom = false
                            }
                        }
                        return event
                    }
                }
            }
            .onDisappear {
                if let mon = scrollWheelMonitor {
                    NSEvent.removeMonitor(mon)
                    scrollWheelMonitor = nil
                }
            }
            .sheet(item: $editingAgent) { target in
                AgentEditSheet(agent: target).environmentObject(engine)
            }
            .confirmationDialog(
                "Sohbet Geçmişini Temizle?",
                isPresented: Binding(
                    get: { clearConfirmAgentId != nil },
                    set: { if !$0 { clearConfirmAgentId = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Geçmişi Temizle", role: .destructive) {
                    if let id = clearConfirmAgentId {
                        engine.clearHistory(for: id)
                    }
                    clearConfirmAgentId = nil
                }
                Button("İptal", role: .cancel) { clearConfirmAgentId = nil }
            } message: {
                Text("Bu ajanın tüm mesaj geçmişi ve aktif oturum belleği sıfırlanacaktır.")
            }
    }

    @ViewBuilder
    private var directChatBody: some View {
        if let agent = engine.selectedAgent {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    AgentAvatarView(agent: agent, size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(agent.emoji) \(agent.name)").font(.headline)
                        Text("\(agent.title) · \(agent.status.rawValue)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu {
                        ForEach(CognitiveReasoningMode.allCases) { mode in
                            Button {
                                engine.cognitiveMode = mode
                            } label: {
                                Label(mode.rawValue, systemImage: engine.cognitiveMode == mode ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "atom")
                                .font(.system(size: 10, weight: .bold))
                            Text(engine.cognitiveMode == .quantum ? "S* 3x" : (engine.cognitiveMode == .adaptive ? "S*" : "Std"))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        }
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .liquidGlassCapsule(tint: engine.cognitiveMode == .quantum ? .purple : (engine.cognitiveMode == .adaptive ? .cyan : .secondary), interactive: true)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Bilişsel Derinlik Modu: \(engine.cognitiveMode.rawValue)")

                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { showMemorySearch.toggle() }
                        if !showMemorySearch {
                            memoryQuery = ""
                            memoryHits = []
                        }
                    } label: {
                        Image(systemName: showMemorySearch ? "magnifyingglass.circle.fill" : "magnifyingglass")
                            .foregroundStyle(showMemorySearch ? .cyan : .secondary)
                    }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Hafıza ve sohbet geçmişinde ara")
                        .help("Hibrit SQLite hafızada ara (sıkıştırılmış mesajlar dahil)")
                    Button {
                        collapseEpoch += 1
                    } label: { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                        .buttonStyle(.borderless)
                        .disabled(agent.messages.isEmpty)
                        .accessibilityLabel("Tüm mesajları daralt")
                        .help("Tüm açık mesaj ve araç çıktılarını daralt")
                    Button {
                        _ = engine.compactAgentHistory(for: agent.id, force: true)
                    } label: { Image(systemName: "rectangle.compress.vertical") }
                        .buttonStyle(.borderless)
                        .disabled(agent.messages.count < 4 || agent.status.isBusy)
                        .accessibilityLabel("Sohbet geçmişini özetle")
                        .help("Sohbet geçmişini akıllıca özetle (Auto-Compact)")
                    Button { editingAgent = agent } label: { Image(systemName: "slider.horizontal.3") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Ajan ayarlarını düzenle")
                        .help("Ajan ayarlarını ve sistem promptunu düzenle")
                    Button { clearConfirmAgentId = agent.id } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .disabled(agent.messages.isEmpty && !agent.status.isBusy)
                        .accessibilityLabel("Sohbet geçmişini temizle")
                        .help("Sohbet geçmişini temizle")
                }
                .padding(12).background(.bar)

                Divider()

                HStack(spacing: 8) {
                    let activeProvs = engine.providers.filter { $0.isEnabled }
                    let displayProvs = activeProvs.isEmpty ? engine.providers : activeProvs
                    let validProviderId = displayProvs.contains(where: { $0.id == agent.providerId })
                        ? agent.providerId
                        : (displayProvs.first?.id ?? agent.providerId)
                    Picker("API", selection: Binding(
                        get: { validProviderId },
                        set: { newId in
                            let newModel = engine.provider(for: newId).map {
                                $0.defaultModel.isEmpty ? ($0.models.first ?? "") : $0.defaultModel
                            }
                            engine.updateAgent(manualModelUpdate(on: agent, providerId: newId, modelId: newModel))
                        }
                    )) {
                        ForEach(displayProvs) { p in Text(p.name).tag(p.id) }
                    }.labelsHidden().frame(minWidth: 108, idealWidth: 132, maxWidth: 158)

                    let models = engine.provider(for: validProviderId)?.uniqueModels ?? []
                    let freeModels = models.filter { $0.contains(":free") || $0.contains("/free") || $0.lowercased().contains("free") }
                    let regularModels = models.filter { !freeModels.contains($0) }

                    Menu {
                        let recs = engine.suggestedModelCandidates(
                            name: agent.name,
                            title: agent.title,
                            prompt: agent.systemPrompt,
                            excludeAgentId: agent.id,
                            limit: 5
                        )
                        if !recs.isEmpty {
                            Section("✨ Rol, Kota & Ekip Dengesine Göre Önerilen") {
                                ForEach(recs) { r in
                                    Button("\(r.provider.name) · \(r.modelId)  [\(r.note)]") {
                                        var updated = manualModelUpdate(on: agent, providerId: r.provider.id, modelId: r.modelId)
                                        updated.statusBubble = "🎯 Seçim: \(r.note)"
                                        engine.updateAgent(updated)
                                    }
                                }
                            }
                        }
                        if freeModels.isEmpty && regularModels.isEmpty {
                            Text("Kayıtlı model listesi yok (Düzenle'den ekleyin)")
                        }
                        if !freeModels.isEmpty {
                            Section("🎁 Ücretsiz Modeller") {
                                ForEach(freeModels, id: \.self) { m in
                                    Button("🎁 " + m) {
                                        engine.updateAgent(manualModelUpdate(on: agent, modelId: m))
                                    }
                                }
                            }
                        }
                        if !regularModels.isEmpty {
                            Section("Standart & Diğer Modeller") {
                                ForEach(regularModels, id: \.self) { m in
                                    Button(m) {
                                        engine.updateAgent(manualModelUpdate(on: agent, modelId: m))
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Text(agent.modelId).font(.system(.caption, design: .monospaced)).lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down").font(.caption2)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }.menuStyle(.borderlessButton)

                    Button {
                        let decision = ModelRouter.selectModelForHire(
                            name: agent.name,
                            title: agent.title,
                            systemPrompt: agent.systemPrompt,
                            requestedModel: "auto",
                            providers: engine.providers,
                            existingAgents: engine.agents.filter { $0.id != agent.id },
                            providerStatuses: engine.providerStatuses,
                            providerCooldowns: engine.providerCooldowns,
                            modelMetrics: engine.modelMetrics,
                            providerQuotaUsage: engine.providerQuotaUsage,
                            preferZDR: engine.enableZDR
                        )
                        var u = manualModelUpdate(
                            on: agent,
                            providerId: decision.provider.id,
                            modelId: decision.modelId
                        )
                        u.fallbackModelIds = decision.fallbackModelIds
                        u.statusBubble = "🎯 \(decision.reason)"
                        engine.updateAgent(u)
                    } label: {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Bu ajan için role ve ekip yüküne göre en uygun farklı modeli otomatik ata")
                    .accessibilityLabel("Akıllı model öner ve ata")

                    Menu {
                        ForEach(ModelSelectionMode.allCases) { mode in
                            Button {
                                var u = agent
                                u.modelSelectionMode = mode
                                engine.updateAgent(u)
                            } label: {
                                HStack {
                                    Text(mode.displayBadge + " · " + mode.label)
                                    if agent.modelSelectionMode == mode { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    } label: {
                        Text(agent.modelSelectionMode.displayBadge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .menuStyle(.borderlessButton)
                    .help("Model kilidi: Tam Kilit (🔒) / Geçici Yedekli (🔒+) / Akıllı Otomatik (⚡)")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)

                Divider()

                if showMemorySearch {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "brain.head.profile").font(.caption).foregroundStyle(.cyan)
                            TextField("Geçmiş hafıza ve sıkıştırılmış mesajlarda ara...", text: $memoryQuery)
                                .textFieldStyle(.plain)
                                .font(.caption)
                                .onSubmit { runInspectorMemorySearch(agentId: agent.id) }
                            if !memoryQuery.isEmpty {
                                Button {
                                    memoryQuery = ""
                                    memoryHits = []
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                            }
                            Button("Ara") { runInspectorMemorySearch(agentId: agent.id) }
                                .liquidGlassButton(prominent: false, tint: .cyan)
                                .controlSize(.mini)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

                        if !memoryHits.isEmpty {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 5) {
                                    ForEach(memoryHits) { hit in
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(hit.source.uppercased())
                                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(hit.source == "recipe" ? .green : .cyan)
                                                Text("\(hit.agentName) · \(hit.role)")
                                                    .font(.system(size: 10, weight: .medium))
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
                                        .padding(6)
                                        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                                    }
                                }
                            }
                            .frame(maxHeight: 130)
                        } else if !memoryQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Eşleşen arşiv veya canlı hafıza kaydı bulunamadı.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.ultraThinMaterial)
                    Divider()
                }

                ScrollViewReader { proxy in
                    ZStack(alignment: .bottomTrailing) {
                        let archivedRemaining = engine.archivedMessageRemainingCount(for: agent.id)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                if archivedRemaining > 0 {
                                    HStack {
                                        Spacer()
                                        Button {
                                            autoFollowBottom = false
                                            _ = engine.loadOlderArchivedMessages(for: agent.id, limit: 25)
                                        } label: {
                                            Label("Arşivden +\(min(25, archivedRemaining)) Eski Mesaj Yükle (\(archivedRemaining) arşivli)", systemImage: "clock.arrow.circlepath")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 11).padding(.vertical, 5)
                                                .liquidGlassCapsule(tint: .teal, interactive: false)
                                        }
                                        .buttonStyle(.plain)
                                        Spacer()
                                    }
                                    .padding(.bottom, 4)
                                }
                                ForEach(agent.messages) { msg in
                                    ChatMessageBubbleView(
                                        msg: msg,
                                        agent: agent,
                                        collapseEpoch: collapseEpoch,
                                        onOpenArtifact: { art in
                                            let saved = engine.registerArtifacts(from: msg.content, agentName: agent.name, messageId: msg.id)
                                            if let match = saved.first(where: { $0.sourceCode == art.sourceCode }) {
                                                engine.selectedArtifactId = match.id
                                            }
                                            engine.requestedSectionRawValue = AppSection.artifacts.rawValue
                                        },
                                        onSubmitA2UI: { answer in
                                            autoFollowBottom = true
                                            engine.sendMessage(to: agent.id, text: answer)
                                        }
                                    )
                                    .id(msg.id)
                                }
                            }.padding(10)
                        }
                        .onHover { hoveringChatScroll = $0 }
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 2)
                                .onChanged { value in
                                    if value.translation.height > 6 {
                                        autoFollowBottom = false
                                    }
                                }
                        )
                        .softScrollEdgeEffect()
                        if !autoFollowBottom && !agent.messages.isEmpty {
                            Button {
                                autoFollowBottom = true
                                if let last = agent.messages.last?.id {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        proxy.scrollTo(last, anchor: .bottom)
                                    }
                                }
                            } label: {
                                Label("Sona Git", systemImage: "arrow.down.circle.fill")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .liquidGlassCapsule(tint: .accentColor, interactive: false)
                            }
                            .buttonStyle(.plain)
                            .padding(10)
                        }
                    }
                    .onChange(of: agent.id) { _, _ in
                        autoFollowBottom = true
                        if let last = agent.messages.last?.id {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                    .onChange(of: agent.messages.count) { _, _ in
                        if autoFollowBottom, let last = agent.messages.last?.id {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                    .task(id: "\(agent.id.uuidString)-\(agent.messages.last?.content.count ?? 0)") {
                        guard autoFollowBottom, agent.status.isBusy else { return }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        guard !Task.isCancelled, autoFollowBottom else { return }
                        if let last = agent.messages.last?.id {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                }

                if let cog = engine.lastCognitiveSummary, engine.cognitiveMode == .quantum {
                    HStack(spacing: 6) {
                        Image(systemName: "atom").font(.caption2).foregroundStyle(.purple)
                        Text("S* Kazanan: \(cog.winningBranch)\(cog.usedDeterministicShortCircuit ? " · Doğrulamalı" : "") · \(cog.durationMs) ms")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 3)
                }

                if agent.status == .error,
                   agent.modelSelectionMode == .locked,
                   agent.messages.contains(where: { $0.role == "user" }) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("Kilitli model (\(agent.modelId.components(separatedBy: "/").last ?? agent.modelId)) yanıt vermedi.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button("Bu tur için yedeğe geç") {
                            autoFollowBottom = true
                            engine.retryLastTurnWithOneTurnFallback(agentId: agent.id)
                        }
                        .font(.caption2.weight(.semibold))
                        .liquidGlassButton(prominent: false, tint: .orange)
                        .controlSize(.small)
                        .help("Birincil modeli ve kilit ayarını değiştirmeden sadece bu turu yedek modelle tekrar dener")
                    }
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 12).padding(.bottom, 4)
                }

                if agent.status.isBusy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(agent.statusBubble.isEmpty ? "Çalışıyor..." : agent.statusBubble)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.horizontal, 12).padding(.bottom, 4)
                }

                Divider()

                GlassChatInputBar(
                    text: $text,
                    placeholder: "Buraya yaz, \(agent.name) ve ekibi gerekeni yapsın... (↵ Gönder)",
                    isBusy: agent.status.isBusy,
                    accent: Color(hex: agent.accentHex),
                    compact: false,
                    attachments: $pendingAttachments,
                    workspacePath: engine.workspacePath,
                    onSend: { prompt in
                        autoFollowBottom = true
                        let atts = pendingAttachments
                        pendingAttachments.removeAll()
                        engine.sendMessage(to: agent.id, text: prompt, attachments: atts)
                    },
                    onStop: {
                        engine.cancelTask(for: agent.id)
                    }
                )
                .padding(10)
                .liquidGlassBar()
            }
        } else {
            ContentUnavailableView(
                "Ajan Seçilmedi",
                systemImage: "person.crop.circle.badge.questionmark",
                description: Text("Sanal ofisten bir ajana tıklayın ve doğrudan görev verin.")
            )
        }
    }

    /// Upgrades `.auto` to `.lockedWithFallback` on explicit manual UI model picks so ModelRouter never overrides user choice.
    private func manualModelUpdate(on agent: OfficeAgent, providerId: UUID? = nil, modelId: String? = nil) -> OfficeAgent {
        var next = agent
        if let providerId { next.providerId = providerId }
        if let modelId { next.modelId = modelId }
        next.agyConversationId = nil
        if next.modelSelectionMode == .auto {
            next.modelSelectionMode = .lockedWithFallback
        }
        return next
    }

    private func runInspectorMemorySearch(agentId: UUID) {
        let q = memoryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            memoryHits = []
            return
        }
        let svc = engine.memoryService
        let ws = engine.workspacePath
        Task.detached(priority: .utility) {
            let hits = svc.searchMemory(query: q, agentId: agentId, workspacePath: ws, limit: 8)
            await MainActor.run {
                memoryHits = hits
            }
        }
    }
}

struct AgentEditSheet: View {
    @EnvironmentObject var engine: OfficeEngine
    @Environment(\.dismiss) private var dismiss
    @State var draft: OfficeAgent
    @State private var fallbackText: String
    @State private var showDeleteConfirm = false

    private let palette = ["#38BDF8", "#60A5FA", "#818CF8", "#2DD4BF", "#64748B", "#94A3B8", "#475569", "#0EA5E9"]

    init(agent: OfficeAgent) {
        _draft = State(initialValue: agent)
        _fallbackText = State(initialValue: agent.fallbackModelIds.joined(separator: ", "))
    }

    private var currentProvider: APIProviderConfig? {
        engine.provider(for: draft.providerId) ?? engine.providers.first
    }

    var body: some View {
        ZStack {
            AmbientGlassBackdrop(accent: Color(hex: draft.accentHex))
            VStack(alignment: .leading, spacing: 14) {
                GlassSectionHeader(
                    title: "Ajanı Düzenle — \(draft.emoji) \(draft.name)",
                    subtitle: currentProvider?.name ?? "API Sağlayıcı",
                    systemImage: "slider.horizontal.3",
                    tint: Color(hex: draft.accentHex)
                )

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            TextField("Emoji", text: $draft.emoji).frame(width: 48).textFieldStyle(.roundedBorder)
                            TextField("Ad", text: $draft.name).textFieldStyle(.roundedBorder)
                            TextField("Rol", text: $draft.title).textFieldStyle(.roundedBorder)
                        }

                        HStack(spacing: 10) {
                            let activeProvs = engine.providers.filter { $0.isEnabled || $0.id == draft.providerId }
                            let validProvId = activeProvs.contains(where: { $0.id == draft.providerId })
                                ? draft.providerId
                                : (activeProvs.first?.id ?? draft.providerId)
                            Picker("API Sağlayıcı", selection: Binding(
                                get: { validProvId },
                                set: { newId in
                                    draft.providerId = newId
                                    draft.agyConversationId = nil
                                    if let p = engine.provider(for: newId) {
                                        draft.modelId = p.defaultModel.isEmpty ? (p.models.first ?? "") : p.defaultModel
                                    }
                                }
                            )) {
                                ForEach(activeProvs) { p in
                                    Text("\(p.name)\(p.isConfigured ? " (Aktif)" : "")").tag(p.id)
                                }
                            }

                            HStack(spacing: 5) {
                                ForEach(palette, id: \.self) { cHex in
                                    Circle()
                                        .fill(Color(hex: cHex))
                                        .frame(width: 15, height: 15)
                                        .overlay(Circle().stroke(Color.white, lineWidth: draft.accentHex == cHex ? 2 : 0))
                                        .scaleEffect(draft.accentHex == cHex ? 1.15 : 1.0)
                                        .accessibilityLabel("Tema rengi \(cHex)")
                                        .accessibilityAddTraits(draft.accentHex == cHex ? [.isButton, .isSelected] : [.isButton])
                                        .onTapGesture { draft.accentHex = cHex }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Model ID").font(.caption.weight(.medium))
                                Button {
                                    let decision = ModelRouter.selectModelForHire(
                                        name: draft.name,
                                        title: draft.title,
                                        systemPrompt: draft.systemPrompt,
                                        requestedModel: "auto",
                                        providers: engine.providers,
                                        existingAgents: engine.agents.filter { $0.id != draft.id },
                                        providerStatuses: engine.providerStatuses,
                                        providerCooldowns: engine.providerCooldowns,
                                        modelMetrics: engine.modelMetrics
                                    )
                                    draft.providerId = decision.provider.id
                                    draft.modelId = decision.modelId
                                    fallbackText = decision.fallbackModelIds.joined(separator: ", ")
                                } label: {
                                    Label("Akıllı Seç", systemImage: "sparkles")
                                        .font(.system(size: 10, weight: .semibold))
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .liquidGlassCapsule(tint: .mint, interactive: false)
                                }
                                .buttonStyle(.plain)
                                Spacer()
                                Text("Sıcaklık: \(String(format: "%.2f", draft.temperature))")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Slider(value: $draft.temperature, in: 0.0...1.0, step: 0.05)
                                    .frame(width: 90)
                                if let prov = currentProvider, !prov.uniqueModels.isEmpty {
                                    let allModels = prov.uniqueModels
                                    let freeModels = allModels.filter { $0.contains(":free") || $0.contains("/free") || $0.lowercased().contains("free") }
                                    let regularModels = allModels.filter { !freeModels.contains($0) }

                                    Menu {
                                        if !freeModels.isEmpty {
                                            Section("🎁 Ücretsiz Modeller") {
                                                ForEach(freeModels, id: \.self) { m in Button("🎁 " + m) { draft.modelId = m } }
                                            }
                                        }
                                        if !regularModels.isEmpty {
                                            Section("Standart & Diğer Modeller") {
                                                ForEach(regularModels, id: \.self) { m in Button(m) { draft.modelId = m } }
                                            }
                                        }
                                    } label: {
                                        Label("Listeden Seç", systemImage: "list.bullet.rectangle.portrait.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .menuStyle(.borderlessButton)
                                }
                            }

                            TextField("Model ID", text: $draft.modelId)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))

                            if let prov = currentProvider, !prov.uniqueModels.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 5) {
                                        ForEach(prov.uniqueModels.prefix(16), id: \.self) { m in
                                            let isSelected = draft.modelId == m
                                            let isFree = m.contains(":free") || m.contains("/free")
                                            Button { draft.modelId = m } label: {
                                                HStack(spacing: 3) {
                                                    if isFree { Text("🎁").font(.system(size: 8)) }
                                                    Text(m.components(separatedBy: "/").last ?? m)
                                                        .font(.system(size: 10, weight: isSelected ? .bold : .regular, design: .monospaced))
                                                }
                                                .padding(.horizontal, 8).padding(.vertical, 3.5)
                                                .liquidGlassCapsule(tint: isSelected ? .accentColor : nil, interactive: false)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Yedek Modeller (virgülle ayırın)")
                                .font(.caption2).foregroundStyle(.secondary)
                            TextField("ör: gemini-4-hydrogen-high, deepseek-v4.1-flash", text: $fallbackText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                        }

                        TextEditor(text: $draft.systemPrompt)
                            .font(.system(size: 12))
                            .frame(minHeight: 95)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        CircularAvatarPickerStrip(
                            selectedAsset: Binding(
                                get: { draft.avatarAsset.isEmpty ? OfficeAvatarPreset.resolvedAsset(for: draft) : draft.avatarAsset },
                                set: { draft.avatarAsset = $0 }
                            ),
                            accentHex: draft.accentHex
                        )
                    }
                    .padding(14)
                    .liquidGlassCard(cornerRadius: 16)
                }

                HStack {
                    if engine.agents.count > 1 {
                        Button("Sil", role: .destructive) { showDeleteConfirm = true }
                            .liquidGlassButton(prominent: false, tint: .red)
                    }
                    Spacer()
                    Button("İptal") { dismiss() }
                        .liquidGlassButton(prominent: false)
                    Button("Kaydet") {
                        // Merge only edited config fields onto live agent so concurrent messages/status aren't clobbered.
                        var merged = engine.agents.first(where: { $0.id == draft.id }) ?? draft
                        merged.emoji = draft.emoji
                        merged.avatarAsset = draft.avatarAsset
                        merged.name = draft.name
                        merged.title = draft.title
                        merged.accentHex = draft.accentHex
                        let resolvedProvId = engine.providers.contains(where: { $0.id == draft.providerId })
                            ? draft.providerId
                            : (engine.providers.first(where: { $0.isConfigured })?.id ?? engine.providers.first?.id ?? draft.providerId)
                        if merged.providerId != resolvedProvId || merged.modelId != draft.modelId {
                            merged.agyConversationId = nil
                            if merged.modelSelectionMode == .auto {
                                merged.modelSelectionMode = .lockedWithFallback
                            }
                        }
                        merged.providerId = resolvedProvId
                        merged.modelId = draft.modelId
                        merged.temperature = draft.temperature
                        merged.systemPrompt = draft.systemPrompt
                        merged.fallbackModelIds = fallbackText
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        engine.updateAgent(merged)
                        dismiss()
                    }
                    .liquidGlassButton(prominent: true, tint: Color(hex: draft.accentHex))
                    .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(22)
        }
        .onAppear {
            if !engine.providers.contains(where: { $0.id == draft.providerId }),
               let firstValid = engine.providers.first(where: { $0.isConfigured }) ?? engine.providers.first {
                draft.providerId = firstValid.id
            }
        }
        .frame(minWidth: 530, minHeight: 500, idealHeight: 580)
        .confirmationDialog("'\(draft.name)' Ekipten Silinsin mi?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Ajanı Sil", role: .destructive) {
                engine.deleteAgent(id: draft.id)
                dismiss()
            }
            Button("İptal", role: .cancel) {}
        } message: {
            Text("Ajanın tüm konuşma geçmişi kalıcı olarak silinecektir.")
        }
    }
}
