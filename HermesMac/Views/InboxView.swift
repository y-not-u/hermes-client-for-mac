import SwiftUI

struct InboxView: View {
    var store: AppStore

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.tr("任务收件箱", "Task Inbox")).font(.headline)
                        Text(store.profileTitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await store.inbox.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help(L10n.tr("刷新", "Refresh"))
                    .disabled(!store.connected || store.inbox.loading)
                }
                .padding(16)
                Divider()
                if !store.connected {
                    Text(L10n.tr("连接 Hermes 服务后可刷新收件箱。", "Connect to Hermes to refresh the inbox."))
                        .font(.caption).foregroundStyle(.secondary).padding(12)
                }
                if let error = store.inbox.error {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).font(.caption).textSelection(.enabled)
                        Button(L10n.tr("重试", "Retry")) { Task { await store.inbox.refresh() } }
                            .disabled(!store.connected || store.inbox.loading)
                    }.padding(12)
                }
                if store.inbox.loading && !store.inbox.loaded {
                    ProgressView(L10n.tr("正在加载收件箱…", "Loading inbox…")).padding()
                } else if !store.inbox.available && store.inbox.loaded {
                    Text(L10n.tr("当前连接未提供收件箱接口，请检查是否连接到 Gateway 服务地址。", "This connection does not expose the inbox API. Check that the address belongs to a Gateway listener."))
                        .foregroundStyle(.secondary).padding()
                } else if store.inbox.items.isEmpty && store.inbox.error == nil {
                    ContentUnavailableView(L10n.tr("暂无结果", "No results yet"), systemImage: "tray",
                                           description: Text(L10n.tr("定时任务完成后，结果会出现在这里。", "Results appear here when scheduled tasks finish.")))
                }
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(store.inbox.items) { item in
                            Button {
                                Task { await store.openInboxItem(item.id) }
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        if item.unread { Circle().fill(Color.accentColor).frame(width: 7, height: 7) }
                                        Text(item.jobName.isEmpty ? item.jobID : item.jobName).fontWeight(item.unread ? .semibold : .regular)
                                        Spacer()
                                        if item.running { Image(systemName: "clock").help(L10n.tr("运行中", "Running")) }
                                    }
                                    Text(item.preview.isEmpty ? L10n.tr("已完成，但没有回复。", "Finished with no reply.") : item.preview)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                    Text(item.deliveredAt, style: .date).font(.caption2).foregroundStyle(.tertiary)
                                }
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .background(store.inboxSelection == item.id ? Color.accentColor.opacity(0.12) : Color.clear)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(item.unread ? L10n.tr("标为已读", "Mark Read") : L10n.tr("标为未读", "Mark Unread")) {
                                    Task { await store.inbox.markRead(item.id, read: item.unread) }
                                }.disabled(store.inbox.writing.contains(item.id) || !store.connected)
                            }
                        }
                    }
                }
                .cleanScrollBars()
            }
            .frame(minWidth: 240, idealWidth: 300, maxWidth: 380)

            VStack(spacing: 0) {
                if let item = store.selectedInboxItem {
                    HStack {
                        Text(item.running ? L10n.tr("任务运行中 · 只读", "Task running · Read only") : L10n.tr("定时任务结果", "Scheduled task result"))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if !item.running {
                            Button(L10n.tr("继续对话", "Continue Conversation")) {
                                Task { await store.continueInboxItem() }
                            }
                            .disabled(!store.connected || store.current?.loading == true || store.current?.generating == true || store.current?.runtimeID == nil)
                        }
                    }.padding(12)
                    ChatView(store: store)
                        .id(store.visibleConversationKey)
                } else {
                    ContentUnavailableView(L10n.tr("选择任务结果", "Select a task result"), systemImage: "tray.full")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 380)
        }
    }
}
