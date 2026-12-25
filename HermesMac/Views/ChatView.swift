import SwiftUI
import AppKit

struct ConversationViewPool: Equatable {
    let capacity: Int
    private(set) var accessOrder: [ConversationKey] = []
    private(set) var mountedKeys: [ConversationKey] = []

    init(capacity: Int = 4) {
        self.capacity = max(1, capacity)
    }

    mutating func update(activeKey: ConversationKey?, validKeys: Set<ConversationKey>) {
        update(activeKey: activeKey) { validKeys.contains($0) }
    }

    mutating func update(activeKey: ConversationKey?, isValid: (ConversationKey) -> Bool) {
        accessOrder.removeAll { !isValid($0) }
        mountedKeys.removeAll { !isValid($0) }

        guard let activeKey, isValid(activeKey) else { return }
        accessOrder.removeAll { $0 == activeKey }
        accessOrder.append(activeKey)
        if !mountedKeys.contains(activeKey) {
            mountedKeys.append(activeKey)
        }

        if accessOrder.count > capacity {
            let evicted = Set(accessOrder.prefix(accessOrder.count - capacity))
            accessOrder.removeFirst(accessOrder.count - capacity)
            mountedKeys.removeAll { evicted.contains($0) }
        }
    }

    func resolvedMountedKeys(activeKey: ConversationKey?, isValid: (ConversationKey) -> Bool) -> [ConversationKey] {
        var copy = self
        copy.update(activeKey: activeKey, isValid: isValid)
        return copy.mountedKeys
    }
}

struct ChatView: View {
    var store: AppStore
    var onOpenComputer: (() -> Void)? = nil
    @State private var imagePreview: ImagePreview?
    @State private var conversationPool = ConversationViewPool()
    @State private var showingIconPicker = false

    private static func shouldDisplayConversation(_ conversation: Conversation) -> Bool {
        conversation.hasMessages
            || conversation.toolCount > 0
            || conversation.generating
            || conversation.loading
            || conversation.hasOlder
            || conversation.readOnlyReason != nil
            || conversation.error != nil
    }

    private var currentSessionTitle: String {
        if store.destination == .inbox { return store.selectedInboxItem?.jobName ?? L10n.tr("任务结果", "Task Result") }
        if let selected = store.selectedSession,
           let match = store.sessions[store.selectedProfile]?.first(where: { $0.id == selected })
               ?? store.displayedSessions(profile: store.selectedProfile).first(where: { $0.id == selected }) {
            return match.title
        }
        return store.selectedProfile.isEmpty ? "Hermes" : L10n.tr("新会话", "New Session")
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
                    Button(L10n.tr("设置图标…", "Set Icon…")) { openIconPicker() }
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
                    Text(L10n.tr("· 正在生成", "· Generating"))
                        .lineLimit(1)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let onOpenComputer, !store.botScreen.isOpen {
                    Button(action: onOpenComputer) {
                        Label(L10n.tr("打开电脑", "Open Computer"), systemImage: "desktopcomputer")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L10n.tr("查看当前角色的 Linux 桌面", "View the Linux desktop for the current profile"))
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
            let activeConversation: Conversation? = {
                guard let c = store.current, Self.shouldDisplayConversation(c) else { return nil }
                return c
            }()
            let activeKey = activeConversation?.key
            let keptKeys = conversationPool.resolvedMountedKeys(activeKey: activeKey) { key in
                if key == activeKey { return true }
                guard let conversation = store.conversations[key] else { return false }
                return Self.shouldDisplayConversation(conversation)
            }

            ZStack {
                ConversationPaneStack(
                    keptKeys: keptKeys,
                    activeKey: activeKey,
                    conversations: store.conversations,
                    store: store,
                    imagePreview: $imagePreview
                )

                if activeConversation == nil {
                    if store.destination == .inbox {
                        ContentUnavailableView(L10n.tr("没有回复", "No reply"), systemImage: "text.bubble",
                                               description: Text(L10n.tr("此任务没有可显示的回复。", "This task has no reply to display.")))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .zIndex(1)
                    } else {
                        emptyStateView
                            .zIndex(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: activeKey, initial: true) { oldKey, newKey in
                if oldKey != newKey,
                   let textView = NSApp?.keyWindow?.firstResponder as? NSTextView,
                   !textView.isEditable {
                    textView.window?.makeFirstResponder(nil)
                }
                syncConversationPool(activeKey: newKey)
            }
            .onChange(of: keptKeys) { _, _ in
                syncConversationPool(activeKey: activeKey)
            }

            // Bottom Input
            if store.destination == .chat { ComposerView(store: store) }
        }
        .sheet(item: $imagePreview) { preview in
            ImagePreviewView(file: preview.file, filename: preview.filename)
        }
    }

    private func syncConversationPool(activeKey: ConversationKey?) {
        conversationPool.update(activeKey: activeKey) { key in
            if key == activeKey { return activeKey != nil }
            guard let conversation = store.conversations[key] else { return false }
            return Self.shouldDisplayConversation(conversation)
        }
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

                Text(store.selectedProfile.isEmpty ? L10n.tr("连接你的 Hermes 服务", "Connect Your Hermes Server") : L10n.tr("与 \(store.profileTitle) 开始对话", "Chat with \(store.profileTitle)"))
                    .font(.system(size: 20, weight: .bold))

                Text(store.selectedProfile.isEmpty ? L10n.tr("在设置中填写服务地址与认证信息以开启体验", "Enter the server address and credentials in Settings to get started") : L10n.tr("配置和记忆由服务端角色统一管理 · 随时发起提问或运行任务", "Settings and memory are managed by the server-side profile · Ask a question or run a task anytime"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)

                if !store.connected {
                    SettingsLink {
                        HStack(spacing: 6) {
                            Image(systemName: "link")
                            Text(L10n.tr("打开连接设置", "Open Connection Settings"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .padding(.top, 4)
                }
            }

            if store.connected && !store.selectedProfile.isEmpty {
                VStack(spacing: 8) {
                    Text(L10n.tr("快捷指令建议", "Quick Commands"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)

                    HStack(spacing: 10) {
                        SuggestionCard(
                            icon: "bubble.left.and.exclamationmark.bubble.right",
                            title: "/status",
                            subtitle: L10n.tr("查看当前会话状态", "Check current session status")
                        ) {
                            store.draft = "/status"
                            store.submitDraft()
                        }

                        SuggestionCard(
                            icon: "cpu",
                            title: "/model",
                            subtitle: L10n.tr("查看当前可用模型", "View available models")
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
                            subtitle: L10n.tr("查看当前角色配置", "View current profile settings")
                        ) {
                            store.draft = "/profile"
                            store.submitDraft()
                        }

                        SuggestionCard(
                            icon: "network",
                            title: L10n.tr("网关状态", "Gateway Status"),
                            subtitle: L10n.tr("查看服务连接信息", "View server connection info")
                        ) {
                            store.draft = L10n.tr("如何查看当前 hermes 的连接信息", "How do I check the current Hermes connection info?")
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
}

/// Keeps up to `ConversationViewPool.capacity` mounted conversation transcripts in
/// isolated `NSHostingView` subtrees so switching between pooled sessions only toggles
/// AppKit `isHidden` instead of re-diffing and re-laying out full transcript trees.
private struct ConversationPaneStack: NSViewRepresentable {
    let keptKeys: [ConversationKey]
    let activeKey: ConversationKey?
    let conversations: [ConversationKey: Conversation]
    let store: AppStore
    @Binding var imagePreview: ImagePreview?

    @MainActor final class Coordinator {
        struct Entry {
            weak var conversation: Conversation?
            let host: NSHostingView<ConversationPaneView>
        }

        var entries: [ConversationKey: Entry] = [:]
    }

    final class ContainerView: NSView {
        override func layout() {
            super.layout()
            for subview in subviews where subview.frame != bounds {
                subview.frame = bounds
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ContainerView {
        let view = ContainerView()
        view.autoresizesSubviews = true
        return view
    }

    func updateNSView(_ container: ContainerView, context: Context) {
        let coordinator = context.coordinator
        let keptSet = Set(keptKeys)

        for key in Array(coordinator.entries.keys) where !keptSet.contains(key) || conversations[key] == nil {
            if let entry = coordinator.entries.removeValue(forKey: key) {
                entry.host.removeFromSuperview()
            }
        }

        for key in keptKeys {
            guard let conversation = conversations[key] else { continue }
            let isActive = key == activeKey
            if let existing = coordinator.entries[key], existing.conversation === conversation {
                if existing.host.isHidden != !isActive {
                    existing.host.isHidden = !isActive
                }
                if isActive, existing.host.frame != container.bounds {
                    existing.host.frame = container.bounds
                }
            } else {
                if let stale = coordinator.entries.removeValue(forKey: key) {
                    stale.host.removeFromSuperview()
                }
                let root = ConversationPaneView(
                    conversation: conversation,
                    store: store,
                    imagePreview: $imagePreview
                )
                let host = NSHostingView(rootView: root)
                host.translatesAutoresizingMaskIntoConstraints = true
                host.autoresizingMask = [.width, .height]
                host.frame = container.bounds
                host.isHidden = !isActive
                container.addSubview(host)
                coordinator.entries[key] = Coordinator.Entry(conversation: conversation, host: host)
            }
        }
    }

    static func dismantleNSView(_ container: ContainerView, coordinator: Coordinator) {
        for entry in coordinator.entries.values {
            entry.host.removeFromSuperview()
        }
        coordinator.entries.removeAll()
    }
}

private struct ConversationPaneView: View, Equatable {
    let conversation: Conversation
    let store: AppStore
    @Binding var imagePreview: ImagePreview?
    var language: ResolvedLanguage = L10n.language

    @State private var pendingInitialScroll: ConversationKey?
    @State private var isAtBottom = true
    @State private var isBottomButtonHovered = false
    @State private var scrollToBottomToken = 0
    @State private var animatedScrollToBottomToken = 0
    @AppStorage(ChatTypography.key) private var fontSize = ChatTypography.defaultSize
    @AppStorage(CodeBlockDisplay.wrapKey) private var wrapLines = CodeBlockDisplay.defaultWrap

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.conversation === rhs.conversation
            && lhs.store === rhs.store
            && lhs.imagePreview?.id == rhs.imagePreview?.id
            && lhs.language == rhs.language
    }

    private var profileName: String { conversation.key.profile }

    private var profileTitle: String {
        store.profiles.first(where: { $0.name == profileName })?.displayName ?? "Hermes"
    }

    private var profileEmoji: String? {
        store.profileIcon(profileName)
    }

    private func clearBottomButtonHover() {
        if isBottomButtonHovered {
            NSCursor.pop()
            isBottomButtonHovered = false
        }
    }

    private func transcriptRows() -> [TranscriptRow] {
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

    private func estimatedMessageHeight(for row: TranscriptRow) -> CGFloat {
        var height: CGFloat = 58
        if !row.tools.isEmpty {
            height += 48
        }
        let text = row.message.text
        guard !text.isEmpty else { return height }
        let segments = MarkdownSegmentCache().segments(for: text, renderMedia: row.message.role == "assistant")
        let bodyLineHeight = ChatTypography.scaled(13.5, for: fontSize) * 1.45
        for segment in segments {
            switch segment {
            case .code(let code, _):
                height += 44 + CodeContentView.viewportHeight(for: code, fontSize: ChatTypography.scaled(12.5, for: fontSize))
            case .text(let chunk):
                let summary = CodeMetricsCache.summary(for: chunk)
                height += max(bodyLineHeight, CGFloat(summary.lineCount) * (bodyLineHeight + 4))
            case .image:
                height += 220
            case .file:
                height += 64
            }
        }
        return max(64, ceil(height))
    }

    private func buildTranscriptSpecs(for c: Conversation) -> [TranscriptRowSpec] {
        var specs: [TranscriptRowSpec] = []
        let rows = transcriptRows()
        specs.reserveCapacity(rows.count + 4)

        if c.hasOlder {
            let isLoading = c.loading
            var hasher = Hasher()
            hasher.combine("loadOlder")
            hasher.combine(isLoading)
            hasher.combine(language)
            specs.append(TranscriptRowSpec(
                id: "__load_older__",
                contentHash: hasher.finalize(),
                estimatedHeight: 40,
                makeView: { [store] in
                    AnyView(
                        HStack {
                            Spacer()
                            Button(L10n.tr("加载更早消息", "Load Earlier Messages")) {
                                Task { await store.loadOlder(c) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isLoading)
                            Spacer()
                        }
                        .padding(.top, 8)
                    )
                }
            ))
        }

        let lastRowID = rows.last?.id
        for row in rows {
            let isRunning = c.generating && row.id == lastRowID
            var hasher = Hasher()
            hasher.combine(row.id)
            hasher.combine(row.message.role)
            hasher.combine(row.message.text)
            hasher.combine(row.message.deliveryStatus)
            hasher.combine(row.tools.count)
            for tool in row.tools {
                hasher.combine(tool.id)
                hasher.combine(tool.name)
                hasher.combine(tool.details)
                hasher.combine(tool.complete)
            }
            hasher.combine(isRunning)
            hasher.combine(profileName)
            hasher.combine(profileTitle)
            hasher.combine(profileEmoji)
            hasher.combine(language)
            hasher.combine(fontSize)
            hasher.combine(wrapLines)

            let currentProfileName = profileName
            let currentProfileTitle = profileTitle
            let currentProfileEmoji = profileEmoji
            let currentLanguage = language
            let currentFontSize = fontSize
            let currentWrapLines = wrapLines
            let key = c.key
            let previewBinding = $imagePreview
            let wrapBinding = $wrapLines
            if row.message.role == "tool" {
                specs.append(TranscriptRowSpec(
                    id: "msg-\(row.id)",
                    contentHash: hasher.finalize(),
                    estimatedHeight: estimatedMessageHeight(for: row),
                    makeView: { [store] in
                        AnyView(
                            MessageRowView(
                                message: row.message,
                                profileName: currentProfileName,
                                profileTitle: currentProfileTitle,
                                profileEmoji: currentProfileEmoji,
                                tools: row.tools,
                                isRunning: isRunning,
                                conversation: key,
                                store: store,
                                previewImage: { file, filename in previewBinding.wrappedValue = ImagePreview(file: file, filename: filename) },
                                language: currentLanguage
                            )
                            .equatable()
                            .frame(maxWidth: .infinity, alignment: .leading)
                        )
                    }
                ))
            } else {
                let nativeConfig = AppKitMessageRowView.Configuration(
                    message: row.message,
                    profileName: currentProfileName,
                    profileTitle: currentProfileTitle,
                    profileEmoji: currentProfileEmoji,
                    tools: row.tools,
                    isRunning: isRunning,
                    conversation: key,
                    store: store,
                    previewImage: { file, filename in previewBinding.wrappedValue = ImagePreview(file: file, filename: filename) },
                    fontSize: currentFontSize,
                    wrapLines: currentWrapLines,
                    onToggleWrap: { wrapBinding.wrappedValue.toggle() },
                    language: currentLanguage
                )
                specs.append(TranscriptRowSpec(
                    id: "msg-\(row.id)",
                    contentHash: hasher.finalize(),
                    estimatedHeight: estimatedMessageHeight(for: row),
                    nativeMessage: nativeConfig
                ))
            }
        }

        if store.destination == .chat {
            for approval in c.approvals {
                var hasher = Hasher()
                hasher.combine("approval")
                hasher.combine(approval.id)
                hasher.combine(c.submittingApprovals.contains(approval.id))
                hasher.combine(c.approvalErrors[approval.id])
                hasher.combine(store.connected)
                hasher.combine(c.uncertain)
                hasher.combine(language)
                specs.append(TranscriptRowSpec(
                    id: "approval-\(approval.id)",
                    contentHash: hasher.finalize(),
                    estimatedHeight: 160,
                    makeView: { [store] in
                        AnyView(ApprovalCard(approval: approval, conversation: c, store: store))
                    }
                ))
            }

            for request in c.clarifyRequests {
                var hasher = Hasher()
                hasher.combine("clarify")
                hasher.combine(request.id)
                hasher.combine(request.questions.count)
                hasher.combine(request.typingQID)
                hasher.combine(request.lockedAnswers)
                hasher.combine(request.drafts)
                hasher.combine(request.selectedChoices)
                hasher.combine(c.submittingClarify.contains(request.id))
                hasher.combine(c.clarifyErrors[request.id])
                hasher.combine(store.connected)
                hasher.combine(c.uncertain)
                hasher.combine(language)
                specs.append(TranscriptRowSpec(
                    id: "clarify-\(request.id)",
                    contentHash: hasher.finalize(),
                    estimatedHeight: 180,
                    makeView: { [store] in
                        AnyView(ClarifyCard(request: request, conversation: c, store: store))
                    }
                ))
            }

            for request in c.secretRequests {
                var hasher = Hasher()
                hasher.combine("secret")
                hasher.combine(request.id)
                hasher.combine(c.submittingSecrets.contains(request.id))
                hasher.combine(c.secretErrors[request.id])
                hasher.combine(store.connected)
                hasher.combine(c.uncertain)
                hasher.combine(language)
                specs.append(TranscriptRowSpec(
                    id: "secret-\(request.id)",
                    contentHash: hasher.finalize(),
                    estimatedHeight: 150,
                    makeView: { [store] in
                        AnyView(SecretCard(request: request, conversation: c, store: store))
                    }
                ))
            }

            for request in c.sudoRequests {
                var hasher = Hasher()
                hasher.combine("sudo")
                hasher.combine(request.id)
                hasher.combine(c.submittingSudo.contains(request.id))
                hasher.combine(c.sudoErrors[request.id])
                hasher.combine(store.connected)
                hasher.combine(c.uncertain)
                hasher.combine(language)
                specs.append(TranscriptRowSpec(
                    id: "sudo-\(request.id)",
                    contentHash: hasher.finalize(),
                    estimatedHeight: 150,
                    makeView: { [store] in
                        AnyView(SudoCard(request: request, conversation: c, store: store))
                    }
                ))
            }
        }

        if let error = c.error, !c.uncertain {
            var hasher = Hasher()
            hasher.combine("error")
            hasher.combine(error)
            specs.append(TranscriptRowSpec(
                id: "__error_banner__",
                contentHash: hasher.finalize(),
                estimatedHeight: 48,
                makeView: {
                    AnyView(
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
                    )
                }
            ))
        }

        if c.generating, rows.last?.message.role != "assistant" {
            var hasher = Hasher()
            hasher.combine("generating")
            hasher.combine(profileName)
            hasher.combine(profileTitle)
            hasher.combine(profileEmoji)
            hasher.combine(language)
            let currentProfileName = profileName
            let currentProfileTitle = profileTitle
            let currentProfileEmoji = profileEmoji
            specs.append(TranscriptRowSpec(
                id: "__generating_placeholder__",
                contentHash: hasher.finalize(),
                estimatedHeight: 68,
                makeView: {
                    AnyView(
                        HStack(alignment: .top, spacing: 10) {
                            ProfileAvatar(
                                name: currentProfileName,
                                displayName: currentProfileTitle,
                                emoji: currentProfileEmoji,
                                size: 28,
                                cornerRadius: 8
                            )
                            .padding(.top, 2)

                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(currentProfileTitle)
                                        .font(.system(size: 13, weight: .semibold))

                                    Text(L10n.tr("AI 助手", "AI Assistant"))
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.secondary.opacity(0.08), in: Capsule())
                                }

                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.mini)
                                    Text(L10n.tr("正在生成回复…", "Generating reply…"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.secondary.opacity(0.06), in: Capsule())
                            }
                            Spacer(minLength: 0)
                        }
                    )
                }
            ))
        }

        return specs
    }

    var body: some View {
        let c = conversation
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

                    Button(c.queryingStatus ? L10n.tr("恢复中…", "Resuming…") : L10n.tr("重试恢复", "Retry Resume")) {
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

                    Text(c.queryingStatus ? L10n.tr("正在查询服务端状态…", "Checking server status…") : (c.statusQueryResult ?? c.error ?? L10n.tr("状态待确认，请查询服务端后再发送。", "Status unconfirmed. Check server status before sending.")))
                        .font(.system(size: 12))
                        .textSelection(.enabled)

                    Spacer()

                    if c.queryingStatus {
                        ProgressView()
                            .controlSize(.small)
                    }

                    if c.recoverableMessageID != nil {
                        Button(L10n.tr("取回到输入框", "Restore to Input")) {
                            store.recoverUnconfirmedMessage()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!store.connected || c.loading || c.queryingStatus)
                    }

                    Button(c.queryingStatus ? L10n.tr("查询中…", "Checking…") : L10n.tr("查询状态", "Check Status")) {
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

            VirtualizedTranscriptView(
                items: buildTranscriptSpecs(for: c),
                conversationKey: c.key,
                scrollToBottomToken: scrollToBottomToken,
                animatedScrollToBottomToken: animatedScrollToBottomToken,
                isAtBottom: $isAtBottom
            )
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
                        animatedScrollToBottomToken &+= 1
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 32, height: 32)
                            .background(Color(nsColor: .windowBackgroundColor).opacity(0.94), in: Circle())
                            .overlay(Circle().strokeBorder(Color.secondary.opacity(0.25)))
                            .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("滚动到底部", "Scroll to bottom"))
                    .help(L10n.tr("滚动到底部", "Scroll to bottom"))
                    .onHover { hovered in
                        guard hovered != isBottomButtonHovered else { return }
                        isBottomButtonHovered = hovered
                        if hovered { NSCursor.pointingHand.push() }
                        else { NSCursor.pop() }
                    }
                    .onDisappear {
                        clearBottomButtonHover()
                    }
                    .padding(16)
                }
            }
            .onChange(of: c.key, initial: true) { _, key in
                isAtBottom = true
                pendingInitialScroll = c.loading ? key : nil
                scrollToBottomToken &+= 1
            }
            .onChange(of: c.loading) { _, loading in
                // Only finish the opening scroll; paging older history must
                // leave the reader at their current position.
                if !loading && pendingInitialScroll == c.key {
                    pendingInitialScroll = nil
                    scrollToBottomToken &+= 1
                }
            }
            .onChange(of: c.lastSubmittedMessageID) { _, _ in
                // Sending resumes following the conversation even when
                // the reader has scrolled up into earlier messages.
                isAtBottom = true
                scrollToBottomToken &+= 1
            }
            .onChange(of: c.messages.count) { _, _ in
                if isAtBottom && c.generating && !c.loading && imagePreview == nil {
                    scrollToBottomToken &+= 1
                }
            }
            .onChange(of: c.toolCount) { _, _ in
                if isAtBottom && !c.loading && imagePreview == nil {
                    animatedScrollToBottomToken &+= 1
                }
            }
            .onChange(of: c.messages.last?.text) { _, _ in
                if isAtBottom && c.generating && !c.loading && imagePreview == nil { scrollToBottomToken &+= 1 }
            }
            .onChange(of: c.generating) { _, running in
                if isAtBottom && !running && !c.loading && imagePreview == nil { scrollToBottomToken &+= 1 }
            }
            .onChange(of: c.approvals.count) { _, _ in
                if isAtBottom && !c.loading && imagePreview == nil { scrollToBottomToken &+= 1 }
            }
            .onChange(of: c.clarifyRequests.count) { _, _ in
                if isAtBottom && !c.loading && imagePreview == nil { scrollToBottomToken &+= 1 }
            }
            .onChange(of: c.secretRequests.count) { _, _ in
                if isAtBottom && !c.loading && imagePreview == nil { scrollToBottomToken &+= 1 }
            }
            .onChange(of: c.sudoRequests.count) { _, _ in
                if isAtBottom && !c.loading && imagePreview == nil { scrollToBottomToken &+= 1 }
            }
        }
        .onDisappear {
            clearBottomButtonHover()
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
    var language: ResolvedLanguage = L10n.language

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
            && lhs.language == rhs.language
            && toolsEqual(lhs.tools, rhs.tools)
    }

    var body: some View {
        if message.role == "tool" {
            ToolCallGroup(tools: [ToolCall(id: message.id, name: L10n.tr("工具返回", "Tool Output"), details: message.text, complete: true)])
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

                        Text(L10n.tr("AI 助手", "AI Assistant"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.secondary.opacity(0.08), in: Capsule())

                        Spacer()

                        if !message.text.isEmpty {
                            CopyButton(text: message.text, labelText: L10n.tr("复制回答", "Copy Reply"))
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
                        CopyButton(text: text, labelText: L10n.tr("复制", "Copy"))
                            .opacity(isHovered ? 1 : 0)
                            .allowsHitTesting(isHovered)
                            .accessibilityHidden(!isHovered)
                    }
                    Text(L10n.tr("你", "You"))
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
    var language: ResolvedLanguage = L10n.language

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !text.isEmpty { MarkdownView(text: text).equatable() }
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
    var language: ResolvedLanguage = L10n.language

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.messageID == rhs.messageID
            && lhs.text == rhs.text
            && lhs.isRunning == rhs.isRunning
            && lhs.conversation == rhs.conversation
            && lhs.language == rhs.language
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
                    .equatable()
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
                        Text(L10n.tr("正在生成回复…", "Generating reply…"))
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
    var language: ResolvedLanguage = L10n.language
    @State private var thumbnailImage: NSImage?

    init(attachment: SentAttachment, language: ResolvedLanguage = L10n.language) {
        self.attachment = attachment
        self.language = language
        _thumbnailImage = State(initialValue: attachment.thumbnail.flatMap(NSImage.init(data:)))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.attachment == rhs.attachment && lhs.language == rhs.language
    }

    private var kind: String {
        if attachment.isImage { return L10n.tr("图片", "Image") }
        let fileExtension = (attachment.name as NSString).pathExtension
        return fileExtension.isEmpty ? L10n.tr("文件", "File") : fileExtension.uppercased()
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
                        Text(latest.complete ? L10n.tr("执行完成", "Completed") : L10n.tr("执行中…", "Running…"))
                            .font(.system(size: 10))
                            .foregroundStyle(latest.complete ? Color.accentColor : Color.orange)
                        Spacer(minLength: 8)
                        Text(L10n.tr("\(tools.count) 次工具调用", tools.count == 1 ? "1 tool call" : "\(tools.count) tool calls"))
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
                .help(isExpanded ? L10n.tr("收起工具调用列表", "Collapse tool calls") : L10n.tr("展开工具调用列表", "Expand tool calls"))
                .accessibilityValue(isExpanded ? L10n.tr("已展开", "Expanded") : L10n.tr("已收起", "Collapsed"))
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

                    Text(isComplete ? L10n.tr("执行完成", "Completed") : L10n.tr("执行中…", "Running…"))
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
            .help(isExpanded ? L10n.tr("收起工具详情", "Collapse tool details") : L10n.tr("展开工具详情", "Expand tool details"))
            .accessibilityValue(isExpanded ? L10n.tr("已展开", "Expanded") : L10n.tr("已收起", "Collapsed"))
            .onHover { isHovered = $0 }

            if isExpanded {
                let details = detailsSource.value
                VStack(alignment: .leading, spacing: 6) {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(0.3))
                        .frame(height: 1)

                    HStack {
                        Spacer()
                        CopyButton(text: details, labelText: L10n.tr("复制日志", "Copy Log"), isDark: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 4)

                    let log = CodeContentView(code: details, fontSize: 11.5)
                    log
                        .frame(height: log.viewportHeight)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(L10n.tr("工具日志，可选择和滚动", "Tool log, selectable and scrollable"))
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

    private var headerIcon: String {
        switch approval.kind {
        case .command: return "shield.lefthalf.filled"
        case .access: return "folder.badge.questionmark"
        case .network: return "globe"
        }
    }

    private var headerTitle: String {
        switch approval.kind {
        case .command: return L10n.tr("等待你的安全审批", "Awaiting Security Approval")
        case .access: return L10n.tr("等待文件访问审批", "Awaiting File Access Approval")
        case .network: return L10n.tr("等待网络访问审批", "Awaiting Network Access Approval")
        }
    }

    private var accessLabel: String? {
        switch approval.accessLevel {
        case "read": return L10n.tr("只读", "Read")
        case "read_write": return L10n.tr("读写", "Read & Write")
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: headerIcon)
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)

                Text(headerTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
            }

            if !approval.descriptionText.isEmpty {
                Text(approval.descriptionText)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !approval.riskText.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    Text(approval.riskText)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !approval.commandText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("待执行命令：", "Command to run:"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Text(approval.commandText)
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

            if !approval.pathText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(L10n.tr("目标路径：", "Target path:"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        if let accessLabel {
                            Text(accessLabel)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                    }

                    Text(approval.pathText)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(8)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            if !approval.hostText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(L10n.tr("目标站点：", "Target host:"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        if !approval.labelText.isEmpty && approval.labelText != approval.hostText {
                            Text(approval.labelText)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                    }

                    Text(approval.hostText)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(8)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            if let error = conversation.approvalErrors[approval.id] {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack(spacing: 10) {
                Button(L10n.tr("拒绝", "Deny"), role: .destructive) {
                    answer("deny")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if conversation.submittingApprovals.contains(approval.id) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("正在提交…", "Submitting…")).font(.system(size: 11)).foregroundStyle(.secondary)
                }

                if approval.choices.contains("always") {
                    Button(L10n.tr("始终允许", "Always Allow")) {
                        answer("always")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if approval.choices.contains("session") {
                    Button(L10n.tr("此会话允许", "Allow for Session")) {
                        answer("session")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if approval.choices.contains("once") {
                    Button(L10n.tr("允许一次", "Allow Once")) {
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
