import SwiftUI

struct ModelPickerView: View {
    @Bindable var store: AppStore
    @State private var isHovered = false

    private var isInteractive: Bool {
        store.connected && store.canSwitchModel
    }

    private var title: String {
        if store.modelSwitching.contains(store.selectedProfile) { return L10n.tr("切换中…", "Switching…") }
        if let model = store.modelCatalog?.model, !model.isEmpty { return model }
        return store.modelLoading.contains(store.modelContext)
            ? L10n.tr("加载模型…", "Loading Models…")
            : L10n.tr("选择模型", "Select Model")
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Menu {
                if let catalog = store.modelCatalog {
                    ForEach(catalog.providers) { provider in
                        Menu(provider.name) {
                            ForEach(provider.choices) { choice in
                                Button {
                                    Task { await store.switchModel(choice) }
                                } label: {
                                    if choice.model == catalog.model && choice.provider == catalog.provider {
                                        Label(choice.model, systemImage: "checkmark")
                                    } else { Text(choice.model) }
                                }
                                .disabled(!store.canSwitchModel || provider.unavailable.contains(choice.model))
                            }
                        }
                    }
                    if catalog.providers.isEmpty {
                        Text(L10n.tr("暂无可用模型，请先在 Hermes 配置提供商", "No models available. Configure a provider in Hermes first."))
                    }
                }
                if store.modelLoading.contains(store.modelContext) {
                    Text(L10n.tr("正在加载模型…", "Loading models…"))
                }
                if let error = store.modelErrors[store.modelContext] { Text(error) }
                Divider()
                Button(L10n.tr("刷新模型列表", "Refresh Model List")) { Task { await store.loadModels(refresh: true) } }
                    .disabled(!store.connected || store.modelLoading.contains(store.modelContext))
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: store.modelErrors[store.modelContext] == nil ? "cpu" : "exclamationmark.triangle")
                    Text(title).lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 11))
                .foregroundStyle(isHovered && isInteractive ? Color.primary : Color.secondary)
                .frame(maxWidth: 170)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                (isHovered && isInteractive) ? Color.accentColor.opacity(0.12) : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
            .animation(.easeInOut(duration: 0.15), value: isHovered)
            .disabled(!store.connected || !store.canSwitchModel)
            .help(store.modelErrors[store.modelContext] ?? (store.canSwitchModel ? L10n.tr("切换当前会话的模型", "Switch model for the current session") : L10n.tr("任务完成后可切换模型", "Model can be switched after the task finishes")))
            .accessibilityLabel(L10n.tr("模型：\(title)", "Model: \(title)"))
        }
        .task(id: "\(store.connected)-\(store.modelContext)-\(store.current?.runtimeID ?? "")-\(store.current?.generating == true)") {
            await store.loadModels()
        }
        .alert(L10n.tr("确认切换模型", "Confirm Model Switch"), isPresented: Binding(
            get: { store.modelConfirmation != nil },
            set: { if !$0 { store.modelConfirmation = nil } }
        ), presenting: store.modelConfirmation) { confirmation in
            Button(L10n.tr("切换", "Switch")) { Task { await store.switchModel(confirmation.choice, confirmation: confirmation) } }
            Button(L10n.tr("取消", "Cancel"), role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
    }
}
