import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Compact, height-bounded multi-line composer backed by NSTextView for reliable click focus, IME safety, pixel-exact auto-height, and Shift+Return newlines.
struct GlassChatInputBar: View {
    @Binding var text: String
    let placeholder: String
    let isBusy: Bool
    var accent: Color = .accentColor
    var compact: Bool = false
    var enableCmdReturnShortcut: Bool = true
    var attachments: Binding<[ChatAttachment]>? = nil
    var workspacePath: String = ""
    let onSend: (String) -> Void
    let onStop: (() -> Void)?

    @State private var isDropTargeted = false
    @State private var measuredTextHeight: CGFloat = 22
    @State private var focusRequestNonce: Int = 0

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var minTextHeight: CGFloat { compact ? 22 : 24 }
    private var maxTextHeight: CGFloat { compact ? 84 : 118 }
    private var boundedHeight: CGFloat {
        min(maxTextHeight, max(minTextHeight, measuredTextHeight))
    }

    private var attachedItems: [ChatAttachment] {
        attachments?.wrappedValue ?? []
    }

    private var canSubmit: Bool {
        (!trimmedText.isEmpty || !attachedItems.isEmpty) && !isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !attachedItems.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(attachedItems) { att in
                            HStack(spacing: 5) {
                                if att.mimeType.hasPrefix("image/"),
                                   let b64 = att.base64Preview,
                                   let data = Data(base64Encoded: b64),
                                   let nsImg = NSImage(data: data) {
                                    Image(nsImage: nsImg)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 20, height: 20)
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                } else {
                                    Image(systemName: "doc.fill")
                                        .font(.caption2)
                                        .foregroundStyle(accent)
                                }
                                Text(att.fileName)
                                    .font(.system(size: 10, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button {
                                    attachments?.wrappedValue.removeAll { $0.id == att.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .liquidGlassCapsule(tint: accent, interactive: false)
                        }
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                if attachments != nil {
                    Menu {
                        Button {
                            pickAttachmentFiles()
                        } label: {
                            Label("Dosya veya Görsel Seç...", systemImage: "folder.badge.plus")
                        }
                        Button {
                            pasteClipboardImageOrFiles()
                        } label: {
                            Label("Panodan Görsel / Dosya Yapıştır", systemImage: "doc.on.clipboard")
                        }
                    } label: {
                        Image(systemName: "paperclip.circle.fill")
                            .font(.system(size: compact ? 18 : 20))
                            .foregroundStyle(isDropTargeted ? accent : .secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Dosya veya görsel ekle (sürükle-bırak desteklenir)")
                }

                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(placeholder)
                            .font(.system(size: compact ? 11.5 : 12.5))
                            .foregroundStyle(.secondary.opacity(0.75))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2.5)
                            .allowsHitTesting(false)
                    }

                    MacChatComposerTextView(
                        text: $text,
                        font: NSFont.systemFont(ofSize: compact ? 11.5 : 12.5),
                        accent: NSColor(accent),
                        minHeight: minTextHeight,
                        maxHeight: maxTextHeight,
                        focusRequestNonce: focusRequestNonce,
                        measuredHeight: $measuredTextHeight,
                        onSubmit: {
                            guard !isBusy else { return }
                            _ = submitNow()
                        },
                        onPasteNonText: attachments != nil ? { pasteClipboardImageOrFilesIfAvailable() } : nil
                    )
                    .frame(height: boundedHeight)
                    .padding(.trailing, 18)
                }
                .overlay(alignment: .topTrailing) {
                    if !text.isEmpty {
                        Button {
                            text = ""
                            focusRequestNonce += 1
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: compact ? 12.5 : 13.5))
                                .foregroundStyle(.secondary.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                        .help("Giriş kutusunu temizle")
                        .accessibilityLabel("Giriş kutusunu temizle")
                    }
                }
                .padding(.horizontal, compact ? 8 : 10)
                .padding(.vertical, compact ? 6 : 7)
                .contentShape(RoundedRectangle(cornerRadius: compact ? 12 : 14, style: .continuous))
                .onTapGesture {
                    focusRequestNonce += 1
                }
                .liquidGlassCard(cornerRadius: compact ? 12 : 14, interactive: false)

                HStack(spacing: 6) {
                    if enableCmdReturnShortcut {
                        Button {
                            _ = submitNow()
                        } label: {
                            Text("GÖNDER")
                                .font(.system(size: compact ? 10.5 : 11, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, compact ? 11 : 13)
                                .padding(.vertical, compact ? 7 : 8)
                                .background(
                                    LinearGradient(
                                        colors: !canSubmit
                                            ? [Color.green.opacity(0.32), Color.teal.opacity(0.28)]
                                            : [Color(hex: "#16A34A"), Color(hex: "#15803D")],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    in: RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous)
                                        .stroke(Color.white.opacity(!canSubmit ? 0.14 : 0.35), lineWidth: 1)
                                        .allowsHitTesting(false)
                                )
                                .shadow(color: !canSubmit ? .clear : Color.green.opacity(0.35), radius: 5, y: 1.5)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSubmit)
                        .help("Gönder (↵ veya ⌘↵ · Yeni satır: ⇧↵)")
                        .accessibilityLabel("Mesajı gönder")
                        .accessibilityHint("Yazdığınız mesajı sisteme iletir")
                        .keyboardShortcut(.return, modifiers: [.command])
                    } else {
                        Button {
                            _ = submitNow()
                        } label: {
                            Text("GÖNDER")
                                .font(.system(size: compact ? 10.5 : 11, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, compact ? 11 : 13)
                                .padding(.vertical, compact ? 7 : 8)
                                .background(
                                    LinearGradient(
                                        colors: !canSubmit
                                            ? [Color.green.opacity(0.32), Color.teal.opacity(0.28)]
                                            : [Color(hex: "#16A34A"), Color(hex: "#15803D")],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    in: RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous)
                                        .stroke(Color.white.opacity(!canSubmit ? 0.14 : 0.35), lineWidth: 1)
                                        .allowsHitTesting(false)
                                )
                                .shadow(color: !canSubmit ? .clear : Color.green.opacity(0.35), radius: 5, y: 1.5)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSubmit)
                        .help("Gönder (↵ · Yeni satır: ⇧↵)")
                        .accessibilityLabel("Mesajı gönder")
                        .accessibilityHint("Yazdığınız mesajı sisteme iletir")
                    }

                    if let onStop {
                        Button(action: onStop) {
                            Text("DURDUR")
                                .font(.system(size: compact ? 10.5 : 11, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, compact ? 10 : 12)
                                .padding(.vertical, compact ? 7 : 8)
                                .background(
                                    LinearGradient(
                                        colors: isBusy
                                            ? [Color(hex: "#EF4444"), Color(hex: "#B91C1C")]
                                            : [Color.red.opacity(0.32), Color.red.opacity(0.22)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    in: RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous)
                                        .stroke(Color.white.opacity(isBusy ? 0.38 : 0.14), lineWidth: 1)
                                )
                                .shadow(color: isBusy ? Color.red.opacity(0.42) : .clear, radius: 5, y: 1.5)
                        }
                        .buttonStyle(.plain)
                        .disabled(!isBusy)
                        .help("Aktif görevi durdur")
                    }
                }
                .fixedSize()
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            guard attachments != nil else { return false }
            handleDroppedProviders(providers)
            return true
        }
    }

    @discardableResult
    private func submitNow() -> Bool {
        let payload = trimmedText
        guard !payload.isEmpty || !attachedItems.isEmpty else {
            text = ""
            return false
        }
        if isBusy {
            onStop?()
        }
        // Clear synchronously before invoking handler so no text ever lingers in the input box
        text = ""
        onSend(payload)
        return true
    }

    private func pickAttachmentFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            let added = ArtifactStudioService.prepareAttachments(from: panel.urls, workspacePath: workspacePath)
            attachments?.wrappedValue.append(contentsOf: added)
        }
    }

    @discardableResult
    private func pasteClipboardImageOrFilesIfAvailable() -> Bool {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            let added = ArtifactStudioService.prepareAttachments(from: urls, workspacePath: workspacePath)
            attachments?.wrappedValue.append(contentsOf: added)
            return !added.isEmpty
        }
        if let imgs = pb.readObjects(forClasses: [NSImage.self]) as? [NSImage], let first = imgs.first,
           let att = ArtifactStudioService.prepareImageAttachment(from: first, workspacePath: workspacePath) {
            attachments?.wrappedValue.append(att)
            return true
        }
        return false
    }

    private func pasteClipboardImageOrFiles() {
        _ = pasteClipboardImageOrFilesIfAvailable()
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL? = {
                        if let data = item as? Data { return URL(dataRepresentation: data, relativeTo: nil) }
                        if let u = item as? URL { return u }
                        return nil
                    }()
                    guard let url else { return }
                    let ws = workspacePath
                    let prepared = ArtifactStudioService.prepareAttachments(from: [url], workspacePath: ws)
                    Task { @MainActor in
                        attachments?.wrappedValue.append(contentsOf: prepared)
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data, let img = NSImage(data: data) else { return }
                    let ws = workspacePath
                    let att = ArtifactStudioService.prepareImageAttachment(from: img, fileName: "dropped-image.png", workspacePath: ws)
                    Task { @MainActor in
                        if let att {
                            attachments?.wrappedValue.append(att)
                        }
                    }
                }
            }
        }
    }
}

/// Native macOS AppKit composer backing GlassChatInputBar: handles IME safely, pixel-accurate wrapped height, Shift+Return newlines, and Cmd+V image/file attachments.
struct MacChatComposerTextView: NSViewRepresentable {
    @Binding var text: String
    let font: NSFont
    let accent: NSColor
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let focusRequestNonce: Int
    @Binding var measuredHeight: CGFloat
    let onSubmit: () -> Void
    let onPasteNonText: (() -> Bool)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.hasHorizontalScroller = false

        let tv = ComposerNSTextView()
        tv.drawsBackground = false
        tv.isRichText = false
        tv.importsGraphics = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.font = font
        tv.textColor = .labelColor
        tv.insertionPointColor = accent
        tv.textContainerInset = NSSize(width: 0, height: 2)
        tv.textContainer?.lineFragmentPadding = 4
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: minHeight)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.delegate = context.coordinator

        let coordinator = context.coordinator
        tv.onSubmitHandler = { coordinator.parent.onSubmit() }
        tv.onPasteHandler = { coordinator.parent.onPasteNonText?() ?? false }
        tv.onFrameWidthChange = { [weak coordinator] in
            coordinator?.recomputeHeight(for: tv)
        }

        scroll.documentView = tv
        tv.string = text
        context.coordinator.lastSyncedText = text
        DispatchQueue.main.async {
            coordinator.recomputeHeight(for: tv)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? ComposerNSTextView else { return }
        tv.font = font
        tv.insertionPointColor = accent
        tv.onSubmitHandler = { context.coordinator.parent.onSubmit() }
        tv.onPasteHandler = { context.coordinator.parent.onPasteNonText?() ?? false }

        // Only push external model changes into NSTextView; never overwrite active typing with stale Binding snapshots.
        if text != context.coordinator.lastSyncedText && !tv.hasMarkedText() {
            context.coordinator.lastSyncedText = text
            if tv.string != text {
                tv.string = text
                context.coordinator.recomputeHeight(for: tv)
            }
        }

        if context.coordinator.lastFocusNonce != focusRequestNonce {
            context.coordinator.lastFocusNonce = focusRequestNonce
            DispatchQueue.main.async {
                tv.window?.makeFirstResponder(tv)
            }
        }
    }

    static func computeContentHeight(for textView: NSTextView, minHeight: CGFloat, maxHeight: CGFloat) -> CGFloat {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return minHeight }
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        let h = ceil(used.height + textView.textContainerInset.height * 2)
        return min(maxHeight, max(minHeight, h))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MacChatComposerTextView
        var lastFocusNonce: Int
        var lastSyncedText: String

        init(parent: MacChatComposerTextView) {
            self.parent = parent
            self.lastFocusNonce = parent.focusRequestNonce
            self.lastSyncedText = parent.text
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            let current = tv.string
            lastSyncedText = current
            if !tv.hasMarkedText(), parent.text != current {
                parent.text = current
            }
            recomputeHeight(for: tv)
        }

        func textDidEndEditing(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            let current = tv.string
            lastSyncedText = current
            if !tv.hasMarkedText(), parent.text != current {
                parent.text = current
            }
        }

        func recomputeHeight(for tv: NSTextView) {
            let newH = MacChatComposerTextView.computeContentHeight(
                for: tv,
                minHeight: parent.minHeight,
                maxHeight: parent.maxHeight
            )
            if abs(parent.measuredHeight - newH) > 0.5 {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = newH
                }
            }
        }
    }

    final class ComposerNSTextView: NSTextView {
        var onSubmitHandler: (() -> Void)?
        var onPasteHandler: (() -> Bool)?
        var onFrameWidthChange: (() -> Void)?
        private var lastWidth: CGFloat = 0

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if abs(newSize.width - lastWidth) > 1 {
                lastWidth = newSize.width
                onFrameWidthChange?()
            }
        }

        override func doCommand(by selector: Selector) {
            if selector == #selector(insertNewline(_:)) || selector == #selector(insertNewlineIgnoringFieldEditor(_:)) {
                if hasMarkedText() {
                    super.doCommand(by: selector)
                    return
                }
                let mods = (NSApp.currentEvent?.modifierFlags ?? []).union(NSEvent.modifierFlags)
                if mods.contains(.shift) || mods.contains(.option) {
                    insertText("\n", replacementRange: selectedRange())
                    return
                }
                onSubmitHandler?()
                return
            }
            super.doCommand(by: selector)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self,
               event.type == .keyDown,
               event.keyCode == 36 || event.keyCode == 76,
               event.modifierFlags.contains(.command) {
                if hasMarkedText() { return false }
                onSubmitHandler?()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        override func paste(_ sender: Any?) {
            if onPasteHandler?() == true {
                return
            }
            super.paste(sender)
        }
    }
}
