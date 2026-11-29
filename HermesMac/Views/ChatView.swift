import SwiftUI
import AppKit

struct ChatView: View {
    var store: AppStore
    var onOpenComputer: (() -> Void)? = nil
    @State private var imagePreview: ImagePreview?
    @State private var pendingInitialScroll: ConversationKey?
    @State private var isAtBottom = true
    @State private var isBottomButtonHovered = false
    @State private var showingIconPicker = false

    private var currentSessionTitle: String {
        if let selected = store.selectedSession,
           let match = store.sessions[store.selectedProfile]?.first(where: { $0.id == selected }) {
            return match.title
        }
        return store.selectedProfile.isEmpty ? "Hermes" : "新会话"
    }

    var body: some View {
        VStack(spacing: 0) {
            // Detail Page Header with Session Title (Status Bar removed)
            HStack(spacing: 10) {
                ProfileAvatar(
                    name: store.selectedProfile,
                    displayName: store.profileTitle,
                    emoji: store.selectedProfileIcon,
                    size: 26,
                    cornerRadius: 8
                )
                .animation(.spring(response: 0.25, dampingFraction: 0.7), value: store.selectedProfileIcon)
                .popover(isPresented: $showingIconPicker, arrowEdge: .bottom) {
                    ProfileIconPicker(title: store.profileTitle, current: store.selectedProfileIcon) { emoji in
                        store.setProfileIcon(emoji, for: store.selectedProfile)
                    }
                }
                .contextMenu {
                    Button("设置图标…") { openIconPicker() }
                        .disabled(store.selectedProfile.isEmpty)
                }

                Text(currentSessionTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)

                Text(store.profileTitle)
                    .lineLimit(1)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.secondary.opacity(0.08), in: Capsule())

                if let c = store.current, c.generating {
                    Text("· 正在生成")
                        .lineLimit(1)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let onOpenComputer, !store.botScreen.isOpen {
                    Button(action: onOpenComputer) {
                        Label("打开电脑", systemImage: "desktopcomputer")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("查看当前角色的 Linux 桌面")
                    .accessibilityIdentifier("botScreen.open")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 10)

            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.35))
                .frame(height: 1)

            // Alert Banners
            if let error = store.error {
                BannerCallout(icon: "exclamationmark.triangle.fill", text: error, color: .orange)
            }

            // Main Conversation or Empty State
            if let c = store.current, (!c.messages.isEmpty || c.toolCount > 0 || c.generating || c.loading || c.hasOlder || c.readOnlyReason != nil || c.error != nil) {
                conversationView(c)
            } else {
                emptyStateView
            }

            // Bottom Input
            ComposerView(store: store)
        }
        .sheet(item: $imagePreview) { preview in
            ImagePreviewView(file: preview.file, filename: preview.filename)
        }
    }

    private func transcriptRows(_ conversation: Conversation) -> [TranscriptRow] {
        let entries = conversation.entries
        var rows: [TranscriptRow] = []
        var index = 0
        while index < entries.count {
            let entry = entries[index]
            switch entry {
            case .message(let message):
                rows.append(TranscriptRow(id: entry.id, message: message, tools: []))
            case .tools(let activity):
                var reply = Message(id: activity.id, role: "assistant", text: "")
                if index + 1 < entries.count,
                   case .message(let message) = entries[index + 1], message.role == "assistant" {
                    reply = message
                    index += 1
                }
                rows.append(TranscriptRow(id: entry.id, message: reply, tools: activity.tools))
            }
            index += 1
        }
        return rows
    }

    // MARK: - Empty State / Hero Welcome
    /// A popover cannot open in the same runloop pass that dismisses the menu.
    private func openIconPicker() {
        showingIconPicker = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            showingIconPicker = true
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 20) {
            Spacer()

            VStack(spacing: 12) {
                ProfileAvatar(
                    name: store.selectedProfile,
                    displayName: store.profileTitle,
                    emoji: store.selectedProfileIcon,
                    size: 54,
                    cornerRadius: 15
                )

                Text(store.selectedProfile.isEmpty ? "连接你的 Hermes 服务" : "与 \(store.profileTitle) 开始对话")
                    .font(.system(size: 20, weight: .bold))

                Text(store.selectedProfile.isEmpty ? "在设置中填写服务地址与认证信息以开启体验" : "配置和记忆由服务端 profile 统一管理 · 随时发起提问或运行任务")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)

                if !store.connected {
                    SettingsLink {
                        HStack(spacing: 6) {
                            Image(systemName: "link")
                            Text("打开连接设置")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .padding(.top, 4)
                }
            }

            if store.connected && !store.selectedProfile.isEmpty {
                VStack(spacing: 8) {
                    Text("快捷指令建议")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)

                    HStack(spacing: 10) {
                        SuggestionCard(
                            icon: "bubble.left.and.exclamationmark.bubble.right",
                            title: "/status",
                            subtitle: "查看当前会话状态"
                        ) {
                            store.draft = "/status"
                            store.submitDraft()
                        }

                        SuggestionCard(
                            icon: "cpu",
                            title: "/model",
                            subtitle: "查看当前可用模型"
                        ) {
                            store.draft = "/model"
                            store.submitDraft()
                        }
                    }
                    .frame(maxWidth: 500)

                    HStack(spacing: 10) {
                        SuggestionCard(
                            icon: "person.crop.circle",
                            title: "/profile",
                            subtitle: "查看当前角色配置"
                        ) {
                            store.draft = "/profile"
                            store.submitDraft()
                        }

                        SuggestionCard(
                            icon: "network",
                            title: "网关状态",
                            subtitle: "查看服务连接信息"
                        ) {
                            store.draft = "如何查看当前 hermes 的连接信息"
                            store.submitDraft()
                        }
                    }
                    .frame(maxWidth: 500)
                }
                .padding(.top, 8)
            }

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Conversation View
    @ViewBuilder
    private func conversationView(_ c: Conversation) -> some View {
        VStack(spacing: 0) {
            if let reason = c.readOnlyReason {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.orange)

                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)

                    Spacer()

                    Button(c.queryingStatus ? "恢复中…" : "重试恢复") {
                        Task { await store.retryResume() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(.orange)
                    .disabled(!store.connected || c.loading || c.queryingStatus)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
                .padding(.horizontal, 20)
                .padding(.top, 10)
            }

            if c.uncertain {
                HStack(spacing: 10) {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.orange)

                    Text(c.queryingStatus ? "正在查询服务端状态…" : (c.statusQueryResult ?? c.error ?? "状态待确认，请查询服务端后再发送。"))
                        .font(.system(size: 12))
                        .textSelection(.enabled)

                    Spacer()

                    if c.queryingStatus {
                        ProgressView()
                            .controlSize(.small)
                    }

                    if c.recoverableMessageID != nil {
                        Button("取回到输入框") {
                            store.recoverUnconfirmedMessage()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!store.connected || c.loading || c.queryingStatus)
                    }

                    Button(c.queryingStatus ? "查询中…" : "查询状态") {
                        Task { await store.retryResume() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!store.connected || c.loading || c.queryingStatus)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.top, 10)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    // Rows change height when media loads. A lazy stack combined
                    // with bottom anchoring can repeatedly revise its estimated
                    // heights on macOS 15 and starve the main actor (including
                    // the image-loading tasks). History is paged, so measure the
                    // loaded rows directly instead.
                    VStack(alignment: .leading, spacing: 20) {
                        if c.hasOlder {
                            HStack {
                                Spacer()
                                Button("加载更早消息") {
                                    Task { await store.loadOlder(c) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(c.loading)
                                Spacer()
                            }
                            .padding(.top, 8)
                        }

                        let rows = transcriptRows(c)
                        ForEach(rows) { row in
                            MessageRowView(
                                message: row.message,
                                profileName: store.selectedProfile,
                                profileTitle: store.profileTitle,
                                profileEmoji: store.selectedProfileIcon,
                                tools: row.tools,
                                isRunning: c.generating && row.id == rows.last?.id,
                                conversation: c.key,
                                store: store,
                                previewImage: { file, filename in imagePreview = ImagePreview(file: file, filename: filename) }
                            )
                            .equatable()
                        }

                        ForEach(c.approvals) { approval in
                            ApprovalCard(approval: approval, conversation: c, store: store)
                        }

                        ForEach(c.clarifyRequests) { request in
                            ClarifyCard(request: request, conversation: c, store: store)
                        }

                        if let error = c.error, !c.uncertain {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .foregroundStyle(.orange)
                                Text(error)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.orange)
                                    .textSelection(.enabled)
                            }
                            .padding(10)
                            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        if c.generating, rows.last?.message.role != "assistant" {
                            HStack(alignment: .top, spacing: 10) {
                                ProfileAvatar(
                                    name: store.selectedProfile,
                                    displayName: store.profileTitle,
                                    emoji: store.selectedProfileIcon,
                                    size: 28,
                                    cornerRadius: 8
                                )
                                .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Text(store.profileTitle)
                                            .font(.system(size: 13, weight: .semibold))

                                        Text("AI 助手")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(Color.secondary.opacity(0.08), in: Capsule())
                                    }

                                    HStack(spacing: 6) {
                                        ProgressView()
                                            .controlSize(.mini)
                                        Text("正在生成回复…")
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.secondary.opacity(0.06), in: Capsule())
                                }
                            }
                        }

                        Color.clear.frame(height: 21)
                            .id("bottom")
                            .conversationBottomAnchor()
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                }
                .conversationBottomObserver(isAtBottom: $isAtBottom)
                .defaultScrollAnchor(.bottom)
                .cleanScrollBars()
                .overlay(alignment: .top) {
                    if c.loading {
                        ProgressView()
                            .controlSize(.small)
                            .padding(8)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottom) {
                    if !isAtBottom {
                        Button {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 32, height: 32)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Color.secondary.opacity(0.2)))
                                .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("滚动到底部")
                        .help("滚动到底部")
                        .onHover { hovered in
                            guard hovered != isBottomButtonHovered else { return }
                            isBottomButtonHovered = hovered
                            if hovered { NSCursor.pointingHand.push() }
                            else { NSCursor.pop() }
                        }
                        .onDisappear {
                            if isBottomButtonHovered {
                                NSCursor.pop()
                                isBottomButtonHovered = false
                            }
                        }
                        .padding(16)
                    }
                }
                .onChange(of: c.key, initial: true) { _, key in
                    isAtBottom = true
                    pendingInitialScroll = c.loading ? key : nil
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .onChange(of: c.loading) { _, loading in
                    // Only finish the opening scroll; paging older history must
                    // leave the reader at their current position.
                    if !loading && pendingInitialScroll == c.key {
                        pendingInitialScroll = nil
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .onChange(of: c.lastSubmittedMessageID) { _, _ in
                    // Sending resumes following the conversation even when
                    // the reader has scrolled up into earlier messages.
                    isAtBottom = true
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .onChange(of: c.messages.count) { _, _ in
                    if isAtBottom && c.generating && !c.loading && imagePreview == nil {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .onChange(of: c.toolCount) { _, _ in
                    if isAtBottom && !c.loading && imagePreview == nil {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: c.messages.last?.text) { _, _ in
                    if isAtBottom && c.generating && !c.loading && imagePreview == nil { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: c.generating) { _, running in
                    if isAtBottom && !running && !c.loading && imagePreview == nil { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: c.approvals.count) { _, _ in
                    if isAtBottom && !c.loading && imagePreview == nil { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: c.clarifyRequests.count) { _, _ in
                    if isAtBottom && !c.loading && imagePreview == nil { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            .id(c.key)
        }
    }
}

private struct ConversationBottomPreferenceKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue()
    }
}

private extension View {
    @ViewBuilder
    func conversationBottomAnchor() -> some View {
        if #available(macOS 15.0, *) {
            self
        } else {
            self.anchorPreference(key: ConversationBottomPreferenceKey.self, value: .bounds) { $0 }
        }
    }

    @ViewBuilder
    func conversationBottomObserver(isAtBottom: Binding<Bool>) -> some View {
        if #available(macOS 15.0, *) {
            self.onScrollGeometryChange(for: Bool.self) { geometry in
                guard geometry.containerSize.height > 0 else { return true }
                return geometry.visibleRect.maxY >= geometry.contentSize.height - 4
            } action: { _, newValue in
                if isAtBottom.wrappedValue != newValue {
                    isAtBottom.wrappedValue = newValue
                }
            }
        } else {
            self.overlayPreferenceValue(ConversationBottomPreferenceKey.self) { anchor in
                // Resolve geometry in this small overlay, not around the
                // transcript. Only a change in bottom visibility updates state.
                GeometryReader { geometry in
                    let atBottom = anchor.map { geometry[$0].maxY <= geometry.size.height + 4 } ?? true
                    Color.clear
                        .onChange(of: atBottom, initial: true) { _, value in
                            if isAtBottom.wrappedValue != value { isAtBottom.wrappedValue = value }
                        }
                }
                .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Banner Callout

private struct BannerCallout: View {
    let icon: String
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(color)

            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(color)
                .textSelection(.enabled)

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }
}

// MARK: - Message Row View

private struct TranscriptRow: Identifiable {
    let id: String
    let message: Message
    let tools: [ToolCall]
}

private func toolsEqual(_ lhs: [ToolCall], _ rhs: [ToolCall]) -> Bool {
    lhs == rhs
}

private struct MessageRowView: View, Equatable {
    let message: Message
    let profileName: String
    let profileTitle: String
    var profileEmoji: String? = nil
    var tools: [ToolCall] = []
    var isRunning = false
    let conversation: ConversationKey
    let store: AppStore
    let previewImage: (RemoteImageFile, String) -> Void

    @State private var isHovered = false

    /// Every delta rebuilds the transcript. Comparing the row's own data lets
    /// SwiftUI skip the rows that did not change; `store` and `previewImage` are
    /// stable references and are deliberately excluded from the comparison.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message
            && lhs.profileName == rhs.profileName
            && lhs.profileTitle == rhs.profileTitle
            && lhs.profileEmoji == rhs.profileEmoji
            && lhs.isRunning == rhs.isRunning
            && lhs.conversation == rhs.conversation
            && toolsEqual(lhs.tools, rhs.tools)
    }

    var body: some View {
        if message.role == "tool" {
            ToolCallGroup(tools: [ToolCall(id: message.id, name: "工具返回", details: message.text, complete: true)])
        } else if message.role == "user" {
            UserMessageRow(message: message)
        } else {
            // Assistant Message: Left Aligned with Avatar
            HStack(alignment: .top, spacing: 10) {
                ProfileAvatar(
                    name: profileName,
                    displayName: profileTitle,
                    emoji: profileEmoji,
                    size: 28,
                    cornerRadius: 8
                )
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(profileTitle)
                            .font(.system(size: 13, weight: .semibold))

                        Text("AI 助手")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.secondary.opacity(0.08), in: Capsule())

                        Spacer()

                        if !message.text.isEmpty {
                            CopyButton(text: message.text, labelText: "复制回答")
                                .opacity(isHovered ? 1 : 0)
                                .allowsHitTesting(isHovered)
                                .accessibilityHidden(!isHovered)
                        }
                    }

                    AssistantMessageContent(
                        messageID: message.id,
                        text: message.text,
                        tools: tools,
                        isRunning: isRunning,
                        conversation: conversation,
                        store: store,
                        previewImage: previewImage
                    )
                    .equatable()
                }
            }
            .onHover { isHovered = $0 }
        }
    }
}

private struct UserMessageRow: View {
    let message: Message
    private let content: SentMessageContent?
    @State private var isHovered = false

    init(message: Message) {
        self.message = message
        self.content = message.attachmentContent
    }

    var body: some View {
        let text = content?.text ?? message.text
        HStack {
            Spacer(minLength: 60)

            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    if !text.isEmpty {
                        CopyButton(text: text, labelText: "复制")
                            .opacity(isHovered ? 1 : 0)
                            .allowsHitTesting(isHovered)
                            .accessibilityHidden(!isHovered)
                    }
                    Text("你")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                if let status = message.deliveryStatus {
                    Text(status)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                UserMessageBubbleContent(
                    text: text,
                    attachments: content?.attachments ?? []
                )
                .equatable()
            }
        }
        .onHover { isHovered = $0 }
    }
}

private struct UserMessageBubbleContent: View, Equatable {
    let text: String
    let attachments: [SentAttachment]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !text.isEmpty { MarkdownView(text: text) }
            ForEach(Array(attachments.enumerated()), id: \.offset) { _, attachment in
                SentAttachmentView(attachment: attachment)
                    .equatable()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            Color.accentColor.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.2), lineWidth: 0.8)
        }
    }
}

private struct AssistantMessageContent: View, Equatable {
    let messageID: String
    let text: String
    let tools: [ToolCall]
    let isRunning: Bool
    let conversation: ConversationKey
    let store: AppStore
    let previewImage: (RemoteImageFile, String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.messageID == rhs.messageID
            && lhs.text == rhs.text
            && lhs.isRunning == rhs.isRunning
            && lhs.conversation == rhs.conversation
            && toolsEqual(lhs.tools, rhs.tools)
    }

    private var showGeneratingIndicator: Bool {
        text.isEmpty && isRunning && (tools.isEmpty || tools.allSatisfy(\.complete))
    }

    var body: some View {
        if !tools.isEmpty || !text.isEmpty || showGeneratingIndicator {
            VStack(alignment: .leading, spacing: 6) {
                if !tools.isEmpty {
                    ToolCallGroup(tools: tools, isRunning: isRunning)
                        .padding(.vertical, 4)
                }

                if !text.isEmpty {
                    MarkdownView(text: text, media: MediaPresentation(
                        conversation: conversation, messageID: messageID, store: store, preview: previewImage
                    ))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 0.8)
                    }
                } else if showGeneratingIndicator {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在生成回复…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.secondary.opacity(0.06), in: Capsule())
                }
            }
        }
    }
}

private struct SentAttachmentView: View, Equatable {
    let attachment: SentAttachment
    @State private var thumbnailImage: NSImage?

    init(attachment: SentAttachment) {
        self.attachment = attachment
        _thumbnailImage = State(initialValue: attachment.thumbnail.flatMap(NSImage.init(data:)))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.attachment == rhs.attachment
    }

    private var kind: String {
        if attachment.isImage { return "图片" }
        let fileExtension = (attachment.name as NSString).pathExtension
        return fileExtension.isEmpty ? "文件" : fileExtension.uppercased()
    }

    var body: some View {
        HStack(spacing: 8) {
            if let image = thumbnailImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 96, height: 64)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: attachment.isImage ? "photo" : "doc")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: attachment.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(kind)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: 140, alignment: .leading)
        }
        .padding(6)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
        }
        .help(attachment.name)
        .accessibilityElement(children: .combine)
        .onChange(of: attachment.thumbnail) { _, newData in
            thumbnailImage = newData.flatMap(NSImage.init(data:))
        }
    }
}

// MARK: - Tool Calls

private struct ToolCallGroup: View {
    let tools: [ToolCall]
    var isRunning = false

    @State private var isExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            if let latest = tools.last {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: latest.complete ? "checkmark.circle.fill" : "gearshape.2.fill")
                            .foregroundStyle(latest.complete ? Color.accentColor : Color.orange)
                        Text(latest.name)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                        Text(latest.complete ? "执行完成" : "执行中…")
                            .font(.system(size: 10))
                            .foregroundStyle(latest.complete ? Color.accentColor : Color.orange)
                        Spacer(minLength: 8)
                        Text("\(tools.count) 次工具调用")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "收起工具调用列表" : "展开工具调用列表")
                .accessibilityValue(isExpanded ? "已展开" : "已收起")
            }

            if isExpanded {
                Divider().opacity(0.4)
                ScrollViewReader { proxy in
                    ScrollView {
                        // Measure the bounded list directly; nested lazy stacks can
                        // repeatedly invalidate layout when a log is expanded.
                        VStack(spacing: 0) {
                            ForEach(tools) { tool in
                                ToolCallRow(tool: tool)
                                    .id(tool.id)
                                if tool.id != tools.last?.id {
                                    Divider().opacity(0.4).padding(.horizontal, 12)
                                }
                            }
                        }
                    }
                    .cleanScrollBars()
                    .frame(height: 240)
                    .onAppear { scrollToLatest(proxy) }
                    .onChange(of: tools.last?.id) { _, _ in
                        withAnimation(.easeOut(duration: 0.2)) { scrollToLatest(proxy) }
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 0.8)
        }
        .onChange(of: isRunning) { _, running in
            if !running {
                isExpanded = false
            }
        }
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy) {
        if let latest = tools.last { proxy.scrollTo(latest.id, anchor: .bottom) }
    }
}

struct ToolCallRow: View {
    private enum DetailsSource {
        case text(String)
        case tool(ToolCall)

        var value: String {
            switch self {
            case .text(let details): return details
            case .tool(let tool): return tool.details
            }
        }
    }

    let title: String
    let isComplete: Bool
    private let detailsSource: DetailsSource

    @State private var isExpanded: Bool
    @State private var isHovered = false

    init(tool: ToolCall, isExpanded: Bool = false) {
        self.title = tool.name
        self.isComplete = tool.complete
        self.detailsSource = .tool(tool)
        _isExpanded = State(initialValue: isExpanded)
    }

    init(title: String, isComplete: Bool, details: String, isExpanded: Bool = false) {
        self.title = title
        self.isComplete = isComplete
        self.detailsSource = .text(details)
        _isExpanded = State(initialValue: isExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isComplete ? "checkmark.circle.fill" : "gearshape.2.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(isComplete ? Color.accentColor : Color.orange)

                    Text(title)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)

                    Text(isComplete ? "执行完成" : "执行中…")
                        .font(.system(size: 10))
                        .foregroundStyle(isComplete ? Color.accentColor : Color.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background((isComplete ? Color.accentColor : Color.orange).opacity(0.1), in: Capsule())

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(isHovered ? Color.secondary.opacity(0.06) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "收起工具详情" : "展开工具详情")
            .accessibilityValue(isExpanded ? "已展开" : "已收起")
            .onHover { isHovered = $0 }

            if isExpanded {
                let details = detailsSource.value
                VStack(alignment: .leading, spacing: 6) {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(0.3))
                        .frame(height: 1)

                    HStack {
                        Spacer()
                        CopyButton(text: details, labelText: "复制日志", isDark: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 4)

                    let log = CodeContentView(code: details, fontSize: 11.5)
                    log
                        .frame(height: log.viewportHeight)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("工具日志，可选择和滚动")
                        .background(Color(red: 0.12, green: 0.13, blue: 0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(8)
                }
            }
        }
    }
}

// MARK: - Approval Card

struct ApprovalCard: View {
    let approval: Approval
    let conversation: Conversation
    var store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)

                Text("等待你的安全审批")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
            }

            Text(approval.params["description"].string)
                .font(.system(size: 13))
                .textSelection(.enabled)

            if !approval.params["command"].string.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("待执行命令：")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Text(approval.params["command"].string)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Color(red: 0.92, green: 0.94, blue: 0.96))
                        .padding(8)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.colorScheme, .dark)
                        .background(Color(red: 0.12, green: 0.13, blue: 0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            if let error = conversation.approvalErrors[approval.id] {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack(spacing: 10) {
                Button("拒绝", role: .destructive) {
                    answer("deny")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if conversation.submittingApprovals.contains(approval.id) {
                    ProgressView().controlSize(.small)
                    Text("正在提交…").font(.system(size: 11)).foregroundStyle(.secondary)
                }

                if approval.params["choices"].array.contains(.string("session")) {
                    Button("此会话允许") {
                        answer("session")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if approval.params["choices"].array.contains(.string("once")) {
                    Button("允许一次") {
                        answer("once")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(.orange)
                }
            }
            .disabled(!store.connected || conversation.uncertain || conversation.submittingApprovals.contains(approval.id))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
        }
    }

    private func answer(_ choice: String) {
        Task { await store.approve(approval, conversation: conversation, choice: choice) }
    }
}
