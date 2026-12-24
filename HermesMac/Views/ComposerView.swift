import SwiftUI
import AppKit

struct ComposerView: View {
    @Bindable var store: AppStore
    @AppStorage(ChatTypography.key) private var fontSize = ChatTypography.defaultSize

    private var isEnabled: Bool {
        store.connected && store.current?.readOnlyReason == nil
    }

    private var isRunning: Bool { store.current?.generating == true }

    var body: some View {
        VStack(spacing: 8) {
            // Quick Command Chips
            if isEnabled && !isRunning {
                QuickCommandChipsRow(store: store)
            }

            // Input Card
            VStack(spacing: 6) {
                AttachmentStripView(store: store, isRunning: isRunning)
                ComposerEditorView(
                    store: store,
                    isEnabled: isEnabled,
                    isRunning: isRunning,
                    fontSize: ChatTypography.size(fontSize)
                )

                // Keyboard hints never wrap letter by letter when the desktop narrows chat.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        keyboardHints
                        Spacer(minLength: 8)
                        actionControls
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        compactKeyboardHints
                        HStack { Spacer(minLength: 0); actionControls }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack { Spacer(minLength: 0); ModelPickerView(store: store) }
                        HStack(spacing: 8) {
                            compactKeyboardHints
                            Spacer(minLength: 0)
                            submitControl
                        }
                    }
                }

            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay {
                ComposerBorderOverlay(store: store)
            }
            .shadow(color: Color.black.opacity(0.04), radius: 6, y: 2)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .padding(.top, 4)
    }

    private var keyboardHints: some View {
        HStack(spacing: 5) {
            KeyCap("Enter")
            Text(isRunning ? L10n.tr("引导", "to Steer") : L10n.tr("发送", "to Send"))
            Text("·")
            HStack(spacing: 2) { KeyCap("Shift"); Text("+"); KeyCap("Enter") }
            Text(L10n.tr("换行", "for New Line"))
        }
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var compactKeyboardHints: some View {
        Text(isRunning ? L10n.tr("Enter 引导 · ⇧Enter 换行", "Enter to Steer · ⇧Enter for New Line") : L10n.tr("Enter 发送 · ⇧Enter 换行", "Enter to Send · ⇧Enter for New Line"))
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var actionControls: some View {
        HStack(spacing: 8) {
            ModelPickerView(store: store)
            submitControl
        }
    }

    private var submitControl: some View {
        SubmitButton(store: store, isRunning: isRunning)
    }

}

private struct QuickCommandChipsRow: View {
    let store: AppStore

    var body: some View {
        let isEmptyState = store.draft.isEmpty && store.draftAttachments.isEmpty
        HStack(spacing: 8) {
            QuickChip(title: "/status", description: L10n.tr("状态", "Status")) {
                store.draft = "/status"
                store.submitDraft()
            }
            QuickChip(title: "/model", description: L10n.tr("模型", "Model")) {
                store.draft = "/model"
                store.submitDraft()
            }
            QuickChip(title: "/profile", description: L10n.tr("角色", "Profile")) {
                store.draft = "/profile"
                store.submitDraft()
            }
            Spacer()
        }
        .padding(.horizontal, 2)
        // Keep the row's height stable while the user edits their draft.
        .opacity(isEmptyState ? 1 : 0)
        .allowsHitTesting(isEmptyState)
        .accessibilityHidden(!isEmptyState)
    }
}

private struct AttachmentStripView: View {
    let store: AppStore
    let isRunning: Bool

    var body: some View {
        if !store.draftAttachments.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(store.draftAttachments) { attachment in
                        AttachmentCardView(
                            attachment: attachment,
                            disabled: store.sendingAttachments
                        ) {
                            store.removeAttachment(attachment.id)
                        }
                        .equatable()
                    }
                }
            }
            .cleanScrollBars()
            .frame(height: 48)
            if store.sendingAttachments || isRunning {
                Text(store.sendingAttachments ? L10n.tr("正在上传附件…", "Uploading attachments…") : L10n.tr("附件将在当前回复结束后可发送", "Attachments can be sent after the current reply finishes"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct AttachmentCardView: View, Equatable {
    let attachment: ComposerAttachment
    let disabled: Bool
    var language: ResolvedLanguage = L10n.language
    let onRemove: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.attachment.id == rhs.attachment.id
            && lhs.attachment.name == rhs.attachment.name
            && lhs.attachment.data.count == rhs.attachment.data.count
            && lhs.disabled == rhs.disabled
            && lhs.language == rhs.language
    }

    var body: some View {
        HStack(spacing: 6) {
            if attachment.isImage, let image = attachment.thumbnailImage {
                Image(nsImage: image).resizable().scaledToFit().frame(width: 36, height: 36)
            } else {
                Image(systemName: "doc").frame(width: 28, height: 36)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.name).lineLimit(1)
                Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.data.count), countStyle: .file))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11))
            .frame(maxWidth: 180, alignment: .leading)
            Button(action: onRemove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .help(L10n.tr("移除附件 \(attachment.name)", "Remove attachment \(attachment.name)"))
                .disabled(disabled)
        }
        .padding(6)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct ComposerEditorView: View {
    @Bindable var store: AppStore
    let isEnabled: Bool
    let isRunning: Bool
    let fontSize: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            ComposerPlaceholderView(store: store, isEnabled: isEnabled, isRunning: isRunning, fontSize: fontSize)

            ComposerTextView(
                text: $store.draft,
                enabled: isEnabled,
                fontSize: fontSize,
                onPasteAttachments: store.addAttachments,
                onPasteError: { store.error = $0 }
            ) {
                store.submitDraft()
            }
            .frame(minHeight: max(38, fontSize + 18), maxHeight: 120)
        }
    }
}

private struct ComposerPlaceholderView: View {
    let store: AppStore
    let isEnabled: Bool
    let isRunning: Bool
    let fontSize: CGFloat

    var body: some View {
        if store.draft.isEmpty {
            Text(isEnabled ? (isRunning ? L10n.tr("补充要求或修改方向… (Enter 引导)", "Add instructions or steer… (Enter to Steer)") : L10n.tr("向 \(store.profileTitle) 发送消息… (Enter 发送)", "Message \(store.profileTitle)… (Enter to Send)")) : L10n.tr("当前连接不可用或处于只读状态", "Connection unavailable or session is read-only"))
                .font(.system(size: fontSize))
                .foregroundStyle(Color(nsColor: .placeholderTextColor))
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
                .allowsHitTesting(false)
        }
    }
}

private struct ComposerBorderOverlay: View {
    let store: AppStore

    var body: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .strokeBorder(
                !store.draft.isEmpty ? Color.accentColor.opacity(0.4) : Color(nsColor: .separatorColor).opacity(0.55),
                lineWidth: 1
            )
    }
}

private struct SubmitButton: View {
    let store: AppStore
    let isRunning: Bool

    var body: some View {
        if isRunning {
            Button {
                store.stopCurrent()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color(red: 0.88, green: 0.51, blue: 0.28))
                        .frame(width: 28, height: 28)
                        .shadow(color: Color(red: 0.88, green: 0.51, blue: 0.28).opacity(0.32), radius: 2.5, y: 1.2)

                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 9, height: 9)
                }
            }
            .buttonStyle(.plain)
            .disabled(!store.connected)
            .help(L10n.tr("停止当前生成", "Stop generating"))
        } else {
            Button {
                store.submitDraft()
            } label: {
                ZStack {
                    Circle()
                        .fill(store.canSend ? Color.accentColor : Color.secondary.opacity(0.15))
                        .frame(width: 28, height: 28)
                        .shadow(color: store.canSend ? Color.accentColor.opacity(0.35) : Color.clear, radius: 3, y: 1.5)

                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(store.canSend ? Color.white : Color.secondary.opacity(0.6))
                }
            }
            .buttonStyle(.plain)
            .disabled(!store.canSend)
            .help(store.canSend ? L10n.tr("发送消息 (Enter)", "Send message (Enter)") : L10n.tr("无法发送", "Cannot send"))
        }
    }
}

private struct QuickChip: View {
    let title: String
    let description: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.accentColor)

                Text(description)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                isHovered ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(isHovered ? Color.accentColor.opacity(0.3) : Color.clear, lineWidth: 0.8)
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    let enabled: Bool
    var fontSize: CGFloat = CGFloat(ChatTypography.defaultSize)
    var onPasteAttachments: ([ComposerAttachment]) -> Void = { _ in }
    var onPasteError: (String) -> Void = { _ in }
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = OverlayScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScroller = TransparentOverlayScroller()
        scroll.drawsBackground = false

        let view = SubmitTextView()
        view.isRichText = false
        view.drawsBackground = false
        view.font = .systemFont(ofSize: fontSize)
        view.textContainerInset = NSSize(width: 4, height: 6)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator
        view.onSubmit = onSubmit
        view.onPasteAttachments = onPasteAttachments
        view.onPasteError = onPasteError
        view.isEditable = enabled
        view.updateDragTypeRegistration()
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = view.documentView as? SubmitTextView else { return }
        view.autohidesScrollers = true
        view.scrollerStyle = .overlay
        view.drawsBackground = false
        // Never replace marked text while an IME owns the composition.
        if editor.string != text && !editor.hasMarkedText() {
            editor.string = text
        }
        if editor.font?.pointSize != fontSize {
            editor.font = .systemFont(ofSize: fontSize)
        }
        editor.isEditable = enabled
        editor.onSubmit = onSubmit
        editor.onPasteAttachments = onPasteAttachments
        editor.onPasteError = onPasteError
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        init(_ parent: ComposerTextView) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView {
                parent.text = editor.string
            }
        }
    }
}

final class SubmitTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onPasteAttachments: (([ComposerAttachment]) -> Void)?
    var onPasteError: ((String) -> Void)?

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.fileURL, .png, .tiff] + super.readablePasteboardTypes
    }

    override func updateDragTypeRegistration() {
        super.updateDragTypeRegistration()
        if isEditable && !registeredDraggedTypes.contains(.fileURL) {
            registerForDraggedTypes(registeredDraggedTypes + [.fileURL])
        }
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if [.fileURL, .png, .tiff].contains(type) {
            guard isEditable else { return false }
            do {
                let attachments = try ComposerAttachment.read(from: pasteboard)
                if !attachments.isEmpty, let onPasteAttachments {
                    onPasteAttachments(attachments)
                    return true
                }
            } catch {
                onPasteError?(error.localizedDescription)
                return false
            }
        }
        return super.readSelection(from: pasteboard, type: type)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isFileDrag(sender) else { return super.draggingEntered(sender) }
        return fileDropOperation(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isFileDrag(sender) else { return super.draggingUpdated(sender) }
        return fileDropOperation(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isFileDrag(sender) else { return super.prepareForDragOperation(sender) }
        return fileDropOperation(sender) == .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isFileDrag(sender) else { return super.performDragOperation(sender) }
        guard fileDropOperation(sender) == .copy, let onPasteAttachments else { return false }
        do {
            let attachments = try ComposerAttachment.readFiles(from: sender.draggingPasteboard)
            guard !attachments.isEmpty else { return false }
            onPasteAttachments(attachments)
            return true
        } catch {
            onPasteError?(error.localizedDescription)
            return false
        }
    }

    private func isFileDrag(_ sender: NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.types?.contains(.fileURL) == true
    }

    private func fileDropOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        isEditable && onPasteAttachments != nil && sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }

    override func paste(_ sender: Any?) {
        paste(from: .general, sender: sender)
    }

    func paste(from pasteboard: NSPasteboard, sender: Any? = nil) {
        guard isEditable else { return }
        do {
            let attachments = try ComposerAttachment.read(from: pasteboard)
            if !attachments.isEmpty, let onPasteAttachments {
                onPasteAttachments(attachments)
                return
            }
        } catch {
            onPasteError?(error.localizedDescription)
            return
        }
        super.paste(sender)
    }

    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 36 || event.keyCode == 76) && !event.modifierFlags.contains(.shift) && !hasMarkedText() {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }
}
