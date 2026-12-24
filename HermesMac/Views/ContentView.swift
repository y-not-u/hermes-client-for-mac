import SwiftUI
import AppKit

struct ContentView: View {
    var store: AppStore
    @State private var computerExpanded = false
    @State private var initialSessionListWidth = SessionListSplit.clampedWidth(
        LocalPrefs.sessionListWidth ?? SessionListSplit.defaultWidth
    )

    var body: some View {
        HStack(spacing: 0) {
            ProfileRail(store: store)
                .frame(width: 68)

            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.5))
                .frame(width: 1)

            if store.destination == .inbox {
                InboxView(store: store)
            } else {
                HSplitView {
                    SessionListView(store: store)
                        .frame(minWidth: SessionListSplit.minWidth,
                               idealWidth: initialSessionListWidth,
                               maxWidth: SessionListSplit.maxWidth)
                        .background(SessionListSplitController())

                    ChatComputerSplit(isOpen: store.botScreen.isOpen, expanded: computerExpanded) {
                        ChatView(store: store, onOpenComputer: {
                            Task { await store.botScreen.open() }
                        })
                    } computer: {
                        BotScreenPane(store: store.botScreen, profileTitle: store.profileTitle,
                                      expanded: $computerExpanded)
                    }
                    .onChange(of: store.botScreen.isOpen) { _, isOpen in
                        if !isOpen { computerExpanded = false }
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { store.pendingClarify() != nil }, set: { _ in })) {
            ClarifyPanel(store: store)
                .interactiveDismissDisabled()
        }
        .background(WindowAccessor { window in
            window.identifier = AppDelegate.mainWindowIdentifier
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            window.isMovableByWindowBackground = true
            // AppKit persists the frame in UserDefaults under this name.
            if window.frameAutosaveName.isEmpty {
                window.setFrameAutosaveName("mainWindow")
            }
        })
    }
}

/// Explicit widths keep the viewer mounted while the chat collapses. SwiftUI's
/// HSplitView otherwise retains its previous divider position despite a zero-width chat.
struct ChatComputerSplit<Chat: View, Computer: View>: View {
    let isOpen: Bool
    let expanded: Bool
    let defaults: UserDefaults
    @ViewBuilder var chat: () -> Chat
    @ViewBuilder var computer: () -> Computer
    @State private var fraction: CGFloat
    @State private var dragOrigin: CGFloat?

    private static var coordinateSpaceName: String { "ChatComputerSplitSpace" }

    init(isOpen: Bool,
         expanded: Bool,
         defaults: UserDefaults = .standard,
         @ViewBuilder chat: @escaping () -> Chat,
         @ViewBuilder computer: @escaping () -> Computer) {
        self.isOpen = isOpen
        self.expanded = expanded
        self.defaults = defaults
        self.chat = chat
        self.computer = computer
        _fraction = State(initialValue: LocalPrefs.chatSplitFraction(in: defaults) ?? 0.5)
    }

    var body: some View {
        ChatComputerLayout(isOpen: isOpen, expanded: expanded, fraction: fraction) {
            chat()
                .clipped()
                .opacity(isOpen && expanded ? 0 : 1)
                .allowsHitTesting(!(isOpen && expanded))
                .accessibilityHidden(isOpen && expanded)
            if isOpen {
                Divider()
                computer()
                    .clipped()
            }
        }
        .coordinateSpace(name: Self.coordinateSpaceName)
        .overlay {
            // Only the divider's hit region reads geometry. Window resizing now
            // places existing panels without rebuilding the chat/viewer trees.
            GeometryReader { geometry in
                if isOpen && !expanded {
                    let widths = ChatComputerLayout.widths(total: geometry.size.width,
                                                          isOpen: isOpen, expanded: expanded, fraction: fraction)
                    Color.clear
                        .frame(width: 9, height: geometry.size.height)
                        .contentShape(Rectangle())
                        .position(x: widths.chat + 0.5, y: geometry.size.height / 2)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpaceName))
                            .onChanged { value in
                                let available = max(0, geometry.size.width - 1)
                                guard available > 0 else { return }
                                let minimum = min(250, available / 2)
                                let minFraction = minimum / available
                                let maxFraction = 1 - minFraction
                                if dragOrigin == nil { dragOrigin = widths.chat / available }
                                let next = (dragOrigin ?? fraction) + value.translation.width / available
                                fraction = min(maxFraction, max(minFraction, next))
                            }
                            .onEnded { _ in
                                dragOrigin = nil
                                // Persist the divider position once the drag settles.
                                LocalPrefs.setChatSplitFraction(fraction, in: defaults)
                            })
                        .accessibilityLabel(L10n.tr("调整聊天与电脑宽度", "Adjust chat and computer width"))
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: fraction = min(1, fraction + 0.05)
                            case .decrement: fraction = max(0, fraction - 0.05)
                            @unknown default: break
                            }
                            LocalPrefs.setChatSplitFraction(fraction, in: defaults)
                        }
                }
            }
        }
    }
}

/// Size proposals belong in Layout, so changing the window frame does not
/// reevaluate the view builders for the entire eager transcript on every step.
struct ChatComputerLayout: Layout {
    let isOpen: Bool
    let expanded: Bool
    let fraction: CGFloat

    static func widths(total: CGFloat, isOpen: Bool, expanded: Bool, fraction: CGFloat)
        -> (chat: CGFloat, divider: CGFloat, computer: CGFloat) {
        let total = max(0, total)
        guard isOpen else { return (total, 0, 0) }
        guard !expanded else { return (0, 0, total) }
        let divider = min(1, total)
        let available = total - divider
        let minimum = min(250, available / 2)
        let chat = min(max(available * fraction, minimum), available - minimum)
        return (chat, divider, available - chat)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 800, height: 600))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = Self.widths(total: bounds.width, isOpen: isOpen, expanded: expanded, fraction: fraction)
        let sizes = [widths.chat, widths.divider, widths.computer]
        var x = bounds.minX
        for (index, view) in subviews.enumerated() {
            let width = sizes[index]
            view.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

struct ProfileRail: View {
    var store: AppStore

    var body: some View {
        VStack(spacing: 12) {
            // Spacing for macOS window control traffic lights
            Color.clear
                .frame(height: 38)

            // Profiles list
            ScrollView(showsIndicators: false) {
                let badges = store.profileStatusBadges()
                let language = L10n.language
                VStack(spacing: 12) {
                    ForEach(store.profiles) { profile in
                        let status = badges[profile.name]
                        ProfileRailItem(
                            profile: profile,
                            icon: store.profileIcon(profile.name),
                            isSelected: store.destination == .chat && store.selectedProfile == profile.name,
                            hasApproval: status?.hasApproval ?? false,
                            isBusy: status?.isBusy ?? false,
                            hasUnread: status?.hasUnread ?? false,
                            language: language,
                            onSelect: {
                                Task { await store.selectProfile(profile.name) }
                            },
                            onMove: { delta in
                                store.moveProfile(profile.name, by: delta)
                            },
                            onSetIcon: { emoji in
                                store.setProfileIcon(emoji, for: profile.name)
                            }
                        )
                        .equatable()
                    }
                }
                .padding(.vertical, 4)
            }
            // Fit short lists while letting long lists scroll above the fixed inbox entry.
            .frame(maxHeight: CGFloat(max(0, store.profiles.count * 56 - 4)))

            Rectangle()
                .fill(Color.secondary.opacity(0.3))
                .frame(width: 30, height: 1)
                .padding(.vertical, 3)
            Button {
                Task { await store.showInbox() }
            } label: {
                Image(systemName: "tray.full")
                    .font(.system(size: 20))
                    .frame(width: 40, height: 40)
                    .background(store.destination == .inbox ? Color.accentColor.opacity(0.16) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 12))
                    .overlay(alignment: .topTrailing) {
                        if store.inbox.unreadCount > 0 {
                            Text(store.inbox.unreadCount > 99 ? "99+" : String(store.inbox.unreadCount))
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4).padding(.vertical, 2)
                                .background(Color.accentColor, in: Capsule())
                                .offset(x: 7, y: -3)
                        }
                    }
            }
            .buttonStyle(.plain)
            .disabled(store.selectedProfile.isEmpty)
            .help(L10n.tr("任务收件箱", "Task Inbox"))
            .accessibilityLabel(L10n.tr("任务收件箱", "Task Inbox"))
            .accessibilityValue(L10n.tr("\(store.inbox.unreadCount) 条未读", "\(store.inbox.unreadCount) unread"))
            .accessibilityIdentifier("inbox.open")

            Spacer(minLength: 0)

            // Bottom Settings Link
            ProfileRailSettingsButton()
        }
        .padding(.bottom, 12)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }
}

private struct ProfileRailItem: View, Equatable {
    let profile: Profile
    let icon: String?
    let isSelected: Bool
    let hasApproval: Bool
    let isBusy: Bool
    let hasUnread: Bool
    let language: ResolvedLanguage
    let onSelect: () -> Void
    let onMove: (Int) -> Void
    let onSetIcon: (String?) -> Void

    @State private var isHovered = false
    @State private var showingIconPicker = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.profile == rhs.profile &&
        lhs.icon == rhs.icon &&
        lhs.isSelected == rhs.isSelected &&
        lhs.hasApproval == rhs.hasApproval &&
        lhs.isBusy == rhs.isBusy &&
        lhs.hasUnread == rhs.hasUnread &&
        lhs.language == rhs.language
    }

    var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .leading) {
                // Leading selection indicator bar
                HStack(spacing: 0) {
                    if isSelected {
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: 3.5, height: 24)
                    } else if isHovered {
                        Capsule()
                            .fill(Color.secondary.opacity(0.45))
                            .frame(width: 3.5, height: 12)
                    }
                    Spacer()
                }

                // Avatar and status badges
                HStack {
                    Spacer()
                    ZStack(alignment: .bottomTrailing) {
                        ProfileAvatar(
                            name: profile.name,
                            displayName: profile.displayName,
                            emoji: icon,
                            size: 40,
                            cornerRadius: isSelected ? 12 : (isHovered ? 13 : 14),
                            isSelected: isSelected
                        )
                        .scaleEffect(isHovered && !isSelected ? 1.05 : 1.0)
                        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isHovered)
                        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isSelected)
                        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: icon)
                        .popover(isPresented: $showingIconPicker, arrowEdge: .trailing) {
                            ProfileIconPicker(title: profile.displayName, current: icon, onApply: onSetIcon)
                        }

                        // Status badges
                        if hasApproval {
                            ZStack {
                                Circle()
                                    .fill(.orange)
                                    .frame(width: 14, height: 14)
                                Image(systemName: "exclamationmark")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                            .offset(x: 2, y: 2)
                        } else if isBusy {
                            ZStack {
                                Circle()
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .frame(width: 14, height: 14)
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .offset(x: 2, y: 2)
                        } else if hasUnread {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                                .offset(x: 1, y: 1)
                        }
                    }
                    Spacer()
                }
            }
            .frame(width: 68, height: 44)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(profile.displayName + (profile.description.isEmpty ? "" : " · " + profile.description))
        .accessibilityLabel(profile.displayName)
        .accessibilityValue(
            hasApproval ? L10n.tr("待审批", "Awaiting Approval")
                : isBusy ? L10n.tr("生成中", "Generating")
                : hasUnread ? L10n.tr("未读完成", "Unread Reply")
                : ""
        )
        .contextMenu {
            Button(L10n.tr("设置图标…", "Set Icon…")) { openIconPicker() }
            if icon != nil {
                Button(L10n.tr("恢复默认图标", "Reset to Default Icon")) { onSetIcon(nil) }
            }
            Divider()
            Button(L10n.tr("向上移动", "Move Up")) { onMove(-1) }
            Button(L10n.tr("向下移动", "Move Down")) { onMove(1) }
        }
    }

    /// A popover cannot open in the same runloop pass that dismisses the menu.
    private func openIconPicker() {
        showingIconPicker = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            showingIconPicker = true
        }
    }
}

private struct ProfileRailSettingsButton: View {
    @State private var isHovered = false

    var body: some View {
        SettingsLink {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovered ? Color.secondary.opacity(0.12) : Color.clear)

                Image(systemName: "gearshape")
                    .font(.system(size: 16))
                    .foregroundStyle(isHovered ? .primary : .secondary)
            }
            .frame(width: 40, height: 40)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(L10n.tr("连接设置", "Connection Settings"))
    }
}

struct WindowAccessor: NSViewRepresentable {
    let configure: (NSWindow) -> Void

    @MainActor final class Coordinator {
        weak var configuredWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        DispatchQueue.main.async { [weak view, weak coordinator] in
            if let view, let coordinator, let window = view.window {
                configureIfNeeded(window, coordinator: coordinator)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            configureIfNeeded(window, coordinator: context.coordinator)
        }
    }

    private func configureIfNeeded(_ window: NSWindow, coordinator: Coordinator) {
        guard window !== coordinator.configuredWindow else { return }
        coordinator.configuredWindow = window
        configure(window)
    }
}

enum SessionListSplit {
    static let minWidth: CGFloat = 220
    static let defaultWidth: CGFloat = 260
    static let maxWidth: CGFloat = 380

    static func clampedWidth(_ width: CGFloat) -> CGFloat {
        min(maxWidth, max(minWidth, width))
    }
}

/// Restores and persists the HSplitView's session-list divider position directly
/// through AppKit's NSSplitView. SwiftUI's HSplitView does not reliably reapply
/// idealWidth across launches, and naive layout observers can overwrite the saved
/// width with the split view's initial default layout.
struct SessionListSplitController: NSViewRepresentable {
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func makeNSView(context: Context) -> NSView {
        ControllerView(defaults: defaults)
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ControllerView: NSView {
        private let defaults: UserDefaults
        private weak var observedSplitView: NSSplitView?
        private var hasRestored = false
        private var isRestoring = false
        private var pendingWidth: CGFloat?
        private var lastSavedWidth: CGFloat?
        private var saveWorkItem: DispatchWorkItem?

        init(defaults: UserDefaults) {
            self.defaults = defaults
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                flushPendingSave()
                detachObservers()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowWillClose(_:)),
                name: NSWindow.willCloseNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(applicationWillTerminate(_:)),
                name: NSApplication.willTerminateNotification,
                object: nil
            )
            attachAndRestoreIfPossible()
            DispatchQueue.main.async { [weak self] in
                self?.attachAndRestoreIfPossible()
            }
        }

        override func layout() {
            super.layout()
            if !hasRestored {
                attachAndRestoreIfPossible()
            } else if !isRestoring {
                recordCurrentWidthIfChanged()
            }
        }

        private func enclosingSplitView() -> NSSplitView? {
            var current = superview
            while let view = current {
                if let splitView = view as? NSSplitView { return splitView }
                current = view.superview
            }
            return nil
        }

        private func attach(to splitView: NSSplitView) {
            guard observedSplitView !== splitView else { return }
            if let previous = observedSplitView {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSSplitView.didResizeSubviewsNotification,
                    object: previous
                )
            }
            observedSplitView = splitView
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(splitViewDidResizeSubviews(_:)),
                name: NSSplitView.didResizeSubviewsNotification,
                object: splitView
            )
        }

        private func detachObservers() {
            NotificationCenter.default.removeObserver(self)
            observedSplitView = nil
        }

        private func attachAndRestoreIfPossible() {
            guard !hasRestored, window != nil,
                  let splitView = observedSplitView ?? enclosingSplitView(),
                  splitView.arrangedSubviews.count >= 2,
                  splitView.bounds.width > 0 else { return }

            attach(to: splitView)
            hasRestored = true

            let saved = LocalPrefs.sessionListWidth(in: defaults)
            let target = SessionListSplit.clampedWidth(saved ?? SessionListSplit.defaultWidth)
            lastSavedWidth = saved.map(SessionListSplit.clampedWidth)

            let current = splitView.arrangedSubviews[0].frame.width
            if abs(current - target) >= 0.5 {
                isRestoring = true
                splitView.setPosition(target, ofDividerAt: 0)
                DispatchQueue.main.async { [weak self, weak splitView] in
                    guard let self else { return }
                    if let splitView,
                       splitView.arrangedSubviews.count >= 2,
                       abs(splitView.arrangedSubviews[0].frame.width - target) >= 0.5 {
                        splitView.setPosition(target, ofDividerAt: 0)
                    }
                    self.isRestoring = false
                }
            }
        }

        @objc private func splitViewDidResizeSubviews(_ notification: Notification) {
            recordCurrentWidthIfChanged()
        }

        private func recordCurrentWidthIfChanged() {
            guard hasRestored, !isRestoring,
                  let splitView = observedSplitView,
                  splitView.arrangedSubviews.count >= 2,
                  splitView.bounds.width > 0 else { return }

            let width = SessionListSplit.clampedWidth(splitView.arrangedSubviews[0].frame.width)
            let baseline = pendingWidth ?? lastSavedWidth ?? SessionListSplit.defaultWidth
            if abs(width - baseline) < 0.5 { return }
            scheduleSave(width)
        }

        private func scheduleSave(_ width: CGFloat) {
            pendingWidth = width
            saveWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.flushPendingSave()
            }
            saveWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
        }

        private func flushPendingSave() {
            saveWorkItem?.cancel()
            saveWorkItem = nil
            guard let width = pendingWidth else { return }
            pendingWidth = nil
            lastSavedWidth = width
            LocalPrefs.setSessionListWidth(width, in: defaults)
        }

        @objc private func windowWillClose(_ notification: Notification) {
            flushPendingSave()
        }

        @objc private func applicationWillTerminate(_ notification: Notification) {
            flushPendingSave()
        }
    }
}
