import SwiftUI
import AppKit

struct SessionListView: View {
    @Bindable var store: AppStore
    @AppStorage(ChatTypography.key) private var fontSize = ChatTypography.defaultSize
    @State private var renaming: SessionSummary?
    @State private var title = ""
    @State private var renameProfile = ""
    @State private var renameService = ""
    @State private var deleting: SessionSummary?
    @State private var deleteProfile = ""
    @State private var deleteService = ""
    @FocusState private var isSearchFocused: Bool

    private var currentSessions: [SessionSummary] {
        store.displayedSessions(profile: store.selectedProfile)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Bar: Search & Actions (aligned with traffic lights)
            HStack(spacing: 8) {
                // Modern Search Bar
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    TextField(L10n.tr("搜索会话…", "Search sessions…"), text: $store.search)
                        .textFieldStyle(.plain)
                        .font(.system(size: ChatTypography.scaled(12, for: fontSize)))
                        .focused($isSearchFocused)
                        .onChange(of: store.search) { _, _ in store.searchChanged() }

                    if !store.search.isEmpty {
                        Button {
                            store.search = ""
                            store.searchChanged()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5.5)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isSearchFocused ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 1)
                }

                Button {
                    store.newSession()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(L10n.tr("新会话 · ⌘N", "New Session · ⌘N"))

                Button {
                    Task { await store.loadSessions(profile: store.selectedProfile, query: store.search) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(store.listLoading ? 360 : 0))
                        .animation(store.listLoading ? .linear(duration: 1).repeatForever(autoreverses: false) : .default, value: store.listLoading)
                        .frame(width: 26, height: 26)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(L10n.tr("刷新会话", "Refresh Sessions"))
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 8)

            // Sessions List in Clean ScrollView
            if currentSessions.isEmpty && !store.listLoading {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: store.search.isEmpty ? "bubble.left.and.bubble.right" : "magnifyingglass")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)

                    Text(store.search.isEmpty ? L10n.tr("暂无会话", "No Sessions") : L10n.tr("未找到匹配会话", "No Matching Sessions"))
                        .font(.system(size: ChatTypography.scaled(13, for: fontSize), weight: .medium))
                        .foregroundStyle(.secondary)

                    if store.search.isEmpty {
                        Button(L10n.tr("新建会话", "New Session")) {
                            store.newSession()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button(L10n.tr("清除搜索", "Clear Search")) {
                            store.search = ""
                            store.searchChanged()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                let pinnedIDs = store.pinnedSessionIDs(profile: store.selectedProfile)
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(currentSessions) { session in
                            SessionRowContainer(
                                session: session,
                                store: store,
                                fontSize: fontSize,
                                isSelected: store.selectedSession == session.id,
                                isPinned: pinnedIDs.contains(session.id),
                                onTogglePin: { store.toggleSessionPin(session, profile: store.selectedProfile) },
                                onSelect: {
                                    Task { await store.openSession(session.id) }
                                },
                                onRename: {
                                    renaming = session
                                    title = session.title
                                    renameProfile = store.selectedProfile
                                    renameService = store.service
                                },
                                onArchive: {
                                    let profile = store.selectedProfile
                                    let service = store.service
                                    Task { await store.removeSession(session, archive: true, profile: profile, service: service) }
                                },
                                onDelete: {
                                    deleting = session
                                    deleteProfile = store.selectedProfile
                                    deleteService = store.service
                                }
                            )
                        }

                        if store.listHasMore[store.selectedProfile] == true {
                            HStack {
                                Spacer()
                                Button {
                                    Task { await store.loadSessions(profile: store.selectedProfile, more: true) }
                                } label: {
                                    Text(L10n.tr("加载更多", "Load More"))
                                        .font(.system(size: ChatTypography.scaled(11, for: fontSize)))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(store.listLoading)
                                Spacer()
                            }
                            .padding(.vertical, 8)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .cleanScrollBars()
            }

            if store.listLoading && !currentSessions.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(L10n.tr("加载中…", "Loading…")).font(.system(size: ChatTypography.scaled(11, for: fontSize))).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
        .font(.system(size: ChatTypography.scaled(13, for: fontSize)))
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.35))
        .alert(L10n.tr("删除会话？", "Delete Session?"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button(L10n.tr("取消", "Cancel"), role: .cancel) { deleting = nil }
            Button(L10n.tr("删除", "Delete"), role: .destructive) {
                if let row = deleting {
                    let profile = deleteProfile
                    let service = deleteService
                    Task { await store.removeSession(row, archive: false, profile: profile, service: service) }
                }
                deleting = nil
            }
        } message: {
            let sessionTitle = deleting?.title ?? ""
            Text(L10n.tr("将永久删除“\(sessionTitle)”及其历史消息，此操作无法撤销。", "This will permanently delete “\(sessionTitle)” and its message history. This action cannot be undone."))
        }
        .alert(L10n.tr("重命名会话", "Rename Session"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L10n.tr("标题", "Title"), text: $title)
            Button(L10n.tr("取消", "Cancel"), role: .cancel) { renaming = nil }
            Button(L10n.tr("保存", "Save")) {
                if let row = renaming, renameService == store.service {
                    let name = title
                    let owner = renameProfile
                    let service = renameService
                    Task { await store.rename(row, to: name, profile: owner, service: service) }
                }
                renaming = nil
            }
        }
    }
}

// MARK: - Modern Session Card Item

private struct SessionRowContainer: View {
    let session: SessionSummary
    let store: AppStore
    let fontSize: Double
    let isSelected: Bool
    let isPinned: Bool
    let onTogglePin: () -> Void
    let onSelect: () -> Void
    let onRename: () -> Void
    let onArchive: () -> Void
    let onDelete: () -> Void

    var body: some View {
        SessionCardItem(
            session: session,
            replyStatus: SessionReplyStatus.status(for: session.id, in: store),
            fontSize: fontSize,
            isSelected: isSelected,
            isPinned: isPinned,
            language: L10n.language,
            onTogglePin: onTogglePin,
            onSelect: onSelect,
            onRename: onRename,
            canRemove: store.canRemoveSession(session.id, profile: store.selectedProfile),
            onArchive: onArchive,
            onDelete: onDelete
        )
        .equatable()
    }
}

private struct SessionCardItem: View, Equatable {
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    private static let timeColonRegex = try! NSRegularExpression(pattern: #"\d+:\d+"#)
    private static let dateSlashOrDashRegex = try! NSRegularExpression(pattern: #"\d{1,4}[-/]\d{1,2}"#)

    let session: SessionSummary
    let replyStatus: SessionReplyStatus
    let fontSize: Double
    let isSelected: Bool
    let isPinned: Bool
    let language: ResolvedLanguage
    let onTogglePin: () -> Void
    let onSelect: () -> Void
    let onRename: () -> Void
    let canRemove: Bool
    let onArchive: () -> Void
    let onDelete: () -> Void

    private let parsedTitle: String
    private let parsedDate: String?
    private let displayPreview: String

    @State private var isHovered = false

    init(
        session: SessionSummary,
        replyStatus: SessionReplyStatus,
        fontSize: Double,
        isSelected: Bool,
        isPinned: Bool,
        language: ResolvedLanguage,
        onTogglePin: @escaping () -> Void,
        onSelect: @escaping () -> Void,
        onRename: @escaping () -> Void,
        canRemove: Bool,
        onArchive: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.session = session
        self.replyStatus = replyStatus
        self.fontSize = fontSize
        self.isSelected = isSelected
        self.isPinned = isPinned
        self.language = language
        self.onTogglePin = onTogglePin
        self.onSelect = onSelect
        self.onRename = onRename
        self.canRemove = canRemove
        self.onArchive = onArchive
        self.onDelete = onDelete
        let parsed = Self.parseTitleAndDate(session.title)
        self.parsedTitle = parsed.title
        self.parsedDate = parsed.date
        self.displayPreview = Self.cleanPreviewText(session.preview)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session == rhs.session &&
        lhs.replyStatus == rhs.replyStatus &&
        lhs.fontSize == rhs.fontSize &&
        lhs.isSelected == rhs.isSelected &&
        lhs.isPinned == rhs.isPinned &&
        lhs.language == rhs.language &&
        lhs.canRemove == rhs.canRemove
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                // Leading accent indicator bar
                if isSelected {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 3, height: 16)
                } else {
                    Spacer().frame(width: 3)
                }

                VStack(alignment: .leading, spacing: 3) {
                    // Title row + optional extracted time badge
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: ChatTypography.scaled(10, for: fontSize)))
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(L10n.tr("已置顶", "Pinned"))
                                .help(L10n.tr("已置顶", "Pinned"))
                        }
                        Text(parsedTitle)
                            .font(.system(size: ChatTypography.scaled(12.5, for: fontSize), weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        if replyStatus == .uncertain {
                            Label(L10n.tr("待确认", "Unconfirmed"), systemImage: "questionmark.circle")
                                .font(.system(size: ChatTypography.scaled(10, for: fontSize), weight: .medium))
                                .foregroundStyle(.orange)
                                .fixedSize()
                                .help(L10n.tr("此会话的发送或生成状态待确认，请打开会话查询状态", "This session has an unconfirmed send or generation status. Open the session to check status."))
                        } else if replyStatus == .answering {
                            SessionReplyDot()
                                .accessibilityLabel(L10n.tr("正在生成回答", "Generating reply"))
                                .help(L10n.tr("此会话正在生成回答", "Generating reply in this session"))
                        } else if let date = parsedDate {
                            Text(date)
                                .font(.system(size: ChatTypography.scaled(10, for: fontSize), weight: .regular))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.8))
                                .lineLimit(1)
                        }
                    }

                    // Preview row
                    if !displayPreview.isEmpty {
                        Text(displayPreview)
                            .font(.system(size: ChatTypography.scaled(11, for: fontSize)))
                            .foregroundStyle(isSelected ? Color.secondary : Color.secondary.opacity(0.75))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .padding(.vertical, 7)
            .padding(.trailing, 8)
            .padding(.leading, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected
                    ? Color.accentColor.opacity(0.12)
                    : (isHovered ? Color.secondary.opacity(0.06) : Color.clear),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                if replyStatus == .awaitingApproval || replyStatus == .unread {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder((replyStatus == .awaitingApproval ? Color.orange : Color.blue).opacity(0.85), lineWidth: 1.5)
                } else if isSelected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityValue(replyStatus.accessibilityValue)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(action: onTogglePin) {
                Label(isPinned ? L10n.tr("取消置顶", "Unpin") : L10n.tr("置顶", "Pin"), systemImage: isPinned ? "pin.slash" : "pin")
            }
            Divider()
            Button(L10n.tr("重命名…", "Rename…")) { onRename() }
            Button(L10n.tr("复制标题", "Copy Title")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.title, forType: .string)
            }
            Button(L10n.tr("复制会话 ID", "Copy Session ID")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.id, forType: .string)
            }
            Divider()
            Button(action: onArchive) { Label(L10n.tr("归档", "Archive"), systemImage: "archivebox") }
                .disabled(!canRemove)
            Button(role: .destructive, action: onDelete) { Label(L10n.tr("删除", "Delete"), systemImage: "trash") }
                .disabled(!canRemove)
        }
    }

    private static func hasMatch(_ regex: NSRegularExpression, in string: String) -> Bool {
        let range = NSRange(string.startIndex..<string.endIndex, in: string)
        return regex.firstMatch(in: string, range: range) != nil
    }

    private static func parseTitleAndDate(_ title: String) -> (title: String, date: String?) {
        let parts = title.components(separatedBy: " · ")
        if parts.count >= 2, let last = parts.last {
            let hasMonth = months.contains { last.contains($0) }
            let hasTimeColon = last.contains(":") && hasMatch(timeColonRegex, in: last)
            let hasDateSlashOrDash = hasMatch(dateSlashOrDashRegex, in: last)
            let hasRelative = last.contains("今天")
                || last.contains("昨天")
                || last.contains("前天")
                || last.localizedCaseInsensitiveContains("today")
                || last.localizedCaseInsensitiveContains("yesterday")

            if hasMonth || hasTimeColon || hasDateSlashOrDash || hasRelative {
                let mainTitle = parts.dropLast().joined(separator: " · ")
                return (mainTitle.isEmpty ? title : mainTitle, last)
            }
        }
        return (title, nil)
    }

    private static func cleanPreviewText(_ preview: String) -> String {
        let text = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("[IMPORTANT:") {
            if let closingIndex = text.firstIndex(of: "]") {
                let after = text[text.index(after: closingIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !after.isEmpty {
                    return after
                }
            }
            return L10n.tr("定时任务 · 计划自动执行", "Scheduled task · Automatic run")
        }
        return text
    }
}

private struct SessionReplyDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(Color.blue)
            .frame(width: 6, height: 6)
            .phaseAnimator(reduceMotion ? [true] : [false, true]) { dot, bright in
                dot
                    .opacity(bright ? 1 : 0.3)
                    .scaleEffect(bright ? 1 : 0.8)
            } animation: { _ in
                .easeInOut(duration: 1.1)
            }
            .frame(width: 10, height: 10)
    }
}

/// Shared by the visible and background rows; selection never owns reply status.
enum SessionReplyStatus: Equatable {
    case idle, answering, uncertain, unread, awaitingApproval

    var accessibilityValue: String {
        switch self {
        case .idle: return ""
        case .answering: return L10n.tr("回答中", "Replying")
        case .uncertain: return L10n.tr("待确认", "Unconfirmed")
        case .unread: return L10n.tr("回答已完成，未读", "Reply completed, unread")
        case .awaitingApproval: return L10n.tr("等待审批", "Awaiting Approval")
        }
    }

    @MainActor static func status(for sessionID: String, in store: AppStore) -> SessionReplyStatus {
        let key = ConversationKey(service: store.service, profile: store.selectedProfile, storedID: sessionID)
        guard let conversation = store.conversations[key] else { return .idle }
        if !conversation.approvals.isEmpty { return .awaitingApproval }
        if conversation.uncertain { return .uncertain }
        if conversation.generating { return .answering }
        return conversation.unread ? .unread : .idle
    }
}
