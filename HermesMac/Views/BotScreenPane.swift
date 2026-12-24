import SwiftUI
import AppKit

/// One native pane and one viewer per open desktop. Expanding keeps the same viewer alive.
struct BotScreenPane: View {
    var store: BotScreenStore
    let profileTitle: String
    @Binding var expanded: Bool
    @State private var confirmReplaceController = false
    @State private var confirmStop = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            controls
            Divider()

            if let notice = store.notice {
                HStack(alignment: .top, spacing: 8) {
                    Label(notice, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button { store.dismissNotice() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel(L10n.tr("关闭控制权提醒", "Dismiss control notice"))
                }.padding(12)
            }
            if let error = store.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }

            desktop
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footer
        }
        .alert(L10n.tr("接管另一位用户的电脑？", "Take Over Another User's Computer?"), isPresented: $confirmReplaceController) {
            Button(L10n.tr("取消", "Cancel"), role: .cancel) {}
            Button(L10n.tr("确认接管", "Take Over"), role: .destructive) { Task { await store.takeOver() } }
        } message: {
            Text(L10n.tr("当前桌面由另一位用户控制。接管会结束对方的控制权，并暂停 Agent 对电脑的操作。", "Another user currently controls this desktop. Taking over ends their control and pauses Agent actions on the computer."))
        }
        .alert(L10n.tr("停止这台电脑？", "Stop This Computer?"), isPresented: $confirmStop) {
            Button(L10n.tr("取消", "Cancel"), role: .cancel) {}
            Button(L10n.tr("停止电脑", "Stop Computer"), role: .destructive) { Task { await store.stop() } }
        } message: {
            Text(L10n.tr("桌面中的应用会被关闭，未保存的工作可能丢失。关闭面板可以保留电脑运行。", "Apps on the desktop will close and unsaved work may be lost. Closing the panel keeps the computer running."))
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("\(profileTitle) 的电脑", "\(profileTitle)'s Computer")).font(.headline).lineLimit(1)
                Text("Linux · \(store.profile)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            let toggleExpandLabel = expanded
                ? L10n.tr("返回聊天与电脑", "Back to Chat and Computer")
                : L10n.tr("放大电脑", "Expand Computer")
            Button { expanded.toggle() } label: {
                Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .help(toggleExpandLabel)
            .accessibilityLabel(toggleExpandLabel)
            Button { Task { await store.close() } } label: {
                Image(systemName: "xmark")
            }
            .help(L10n.tr("关闭面板并交还本人的控制权，保留电脑运行", "Close panel and hand back your control while keeping the computer running"))
            .accessibilityLabel(L10n.tr("关闭电脑面板", "Close computer panel"))
            .accessibilityIdentifier("botScreen.close")
        }
        .buttonStyle(.borderless)
        .padding(12)
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { powerControl; leaseControl; Spacer(minLength: 0); refreshControl }
            VStack(alignment: .leading, spacing: 8) {
                HStack { powerControl; Spacer(minLength: 0); refreshControl }
                leaseControl
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(12)
    }

    @ViewBuilder private var powerControl: some View {
        if store.status?.running == true {
            Button(L10n.tr("停止", "Stop"), systemImage: "stop.fill") { confirmStop = true }
                .disabled(store.busy || !store.connected || (store.humanHasControl && !store.hasControl))
        } else {
            Button(L10n.tr("启动电脑", "Start Computer"), systemImage: "play.fill") { Task { await store.start() } }
                .disabled(store.busy || !store.connected || store.unsupported || store.status?.installed != true || store.status?.supported != true || store.status?.blocker != nil)
                .accessibilityIdentifier("botScreen.start")
        }
    }

    @ViewBuilder private var leaseControl: some View {
        if store.hasControl {
            Button(L10n.tr("交还 Agent", "Hand Back to Agent"), systemImage: "arrow.uturn.backward") { Task { await store.handBack() } }
                .disabled(store.busy || !store.connected)
                .accessibilityIdentifier("botScreen.handBack")
                .help(L10n.tr("交还后在聊天中让 Agent 继续", "After handing back, ask the Agent to continue in chat"))
        } else {
            Button(L10n.tr("接管", "Take Over"), systemImage: "hand.point.up.left") {
                if store.humanHasControl { confirmReplaceController = true }
                else { Task { await store.takeOver() } }
            }
            .disabled(store.busy || !store.viewerConnected || !store.connected)
            .accessibilityIdentifier("botScreen.takeOver")
        }
    }

    private var refreshControl: some View {
        Button { Task { await store.refresh() } } label: { Image(systemName: "arrow.clockwise") }
            .disabled(store.busy || !store.connected)
            .help(L10n.tr("重新检查电脑状态", "Recheck computer status"))
            .accessibilityLabel(L10n.tr("刷新电脑状态", "Refresh computer status"))
    }

    @ViewBuilder private var desktop: some View {
        if !store.connected {
            emptyState(L10n.tr("未连接服务", "Not Connected to Server"), icon: "network.slash", detail: L10n.tr("连接 Hermes 服务后，即可查看这台电脑。", "Connect to the Hermes server to view this computer."))
        } else if store.unsupported || store.status?.supported == false {
            emptyState(L10n.tr("服务不支持电脑", "Computer Not Supported by Server"), icon: "desktopcomputer.trianglebadge.exclamationmark",
                       detail: L10n.tr("当前服务没有提供 Bot Screen 接口。请在 Linux 主机上更新到支持此功能的 Hermes 服务。", "The current server does not provide the Bot Screen API. Update the Hermes server on the Linux host to a version that supports this feature."))
        } else if let status = store.status, !status.installed {
            ScrollView {
                VStack(spacing: 16) {
                    emptyState(L10n.tr("缺少桌面组件", "Desktop Components Missing"), icon: "shippingbox",
                               detail: status.blocker ?? L10n.tr("请在运行 Hermes 的 Linux 主机上安装桌面组件，然后重新检查状态。", "Install the desktop components on the Linux host running Hermes, then check status again."))
                    if !status.missing.isEmpty {
                        Text(L10n.tr("缺少：" + status.missing.joined(separator: "、"), "Missing: " + status.missing.joined(separator: ", ")))
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let command = status.installCommand, !command.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(L10n.tr("在 Linux 主机的终端运行", "Run in a terminal on the Linux host")).font(.caption).foregroundStyle(.secondary)
                            Text(command).font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            Button(L10n.tr("复制安装命令", "Copy Install Command"), systemImage: "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(command, forType: .string)
                            }
                        }
                        .padding(16).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    }
                }.padding(20)
            }
            .cleanScrollBars()
        } else if let blocker = store.status?.blocker {
            emptyState(L10n.tr("电脑暂时无法启动", "Computer Cannot Start Right Now"), icon: "desktopcomputer.trianglebadge.exclamationmark", detail: blocker)
        } else if store.status?.running == false {
            emptyState(L10n.tr("电脑已停止", "Computer Stopped"), icon: "power", detail: L10n.tr("启动电脑后，可以观看 Agent 操作，也可以随时接管。", "Start the computer to watch Agent actions or take over anytime."))
        } else if let viewer = store.viewer {
            ZStack {
                BotScreenWebView(connectionID: viewer.id, websocketURL: viewer.websocketURL,
                                 hasControl: store.hasControl, onEvent: store.handleViewerEvent)
                if !store.viewerConnected {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(L10n.tr("正在连接桌面…", "Connecting to desktop…")).foregroundStyle(.secondary)
                        Button(L10n.tr("重试连接", "Retry Connection")) { Task { await store.reconnectViewer() } }
                            .disabled(store.busy)
                    }
                    .padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        } else if store.status == nil && store.error != nil {
            VStack(spacing: 12) {
                emptyState(L10n.tr("无法检查电脑状态", "Unable to Check Computer Status"), icon: "exclamationmark.triangle", detail: L10n.tr("请检查服务连接，然后重试。", "Check the server connection and try again."))
                Button(L10n.tr("重新检查", "Check Again")) { Task { await store.refresh() } }
                    .disabled(store.busy)
            }
        } else if store.busy || store.status == nil {
            VStack(spacing: 12) {
                ProgressView()
                Text(L10n.tr("正在检查电脑…", "Checking computer…")).foregroundStyle(.secondary)
            }
        } else {
            VStack(spacing: 12) {
                emptyState(L10n.tr("桌面连接已断开", "Desktop Connection Disconnected"), icon: "wifi.exclamationmark", detail: L10n.tr("重新连接以获取最新桌面画面。", "Reconnect to get the latest desktop view."))
                Button(L10n.tr("重试连接", "Retry Connection")) { Task { await store.reconnectViewer() } }
                    .disabled(store.busy)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(store.viewerConnected ? Color.green : Color.secondary).frame(width: 6, height: 6)
                Text(stateLabel).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if store.busy { ProgressView().controlSize(.mini) }
            }
            if store.hasControl {
                Text(L10n.tr("交还后在聊天中让 Agent 继续", "After handing back, ask the Agent to continue in chat"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .accessibilityIdentifier("botScreen.status")
    }

    private var stateLabel: String {
        if !store.connected { return L10n.tr("未连接", "Disconnected") }
        if store.unsupported || store.status?.supported == false { return L10n.tr("服务不支持", "Unsupported by Server") }
        if store.status?.installed == false { return L10n.tr("缺少桌面组件", "Desktop Components Missing") }
        if store.status?.running == false { return L10n.tr("电脑已停止", "Computer Stopped") }
        if store.hasControl { return L10n.tr("你正在控制 · Agent 已暂停电脑操作", "You are in control · Agent paused") }
        if store.humanHasControl { return L10n.tr("另一位用户正在控制 · 只读观看", "Another user is in control · View-only") }
        if store.viewerConnected { return L10n.tr("实时桌面 · 只读观看", "Live desktop · View-only") }
        return store.busy ? L10n.tr("正在加载", "Loading") : L10n.tr("桌面未连接", "Desktop disconnected")
    }

    private func emptyState(_ title: String, icon: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 32)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .textSelection(.enabled)
        }
        .padding(24).frame(maxWidth: 440)
    }
}
