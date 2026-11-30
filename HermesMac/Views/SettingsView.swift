import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case connection
    case model
    case appearance

    var id: String { rawValue }

    var title: String {
        switch self {
        case .connection: return L10n.tr("服务连接", "Connection")
        case .model: return L10n.tr("模型设置", "Models")
        case .appearance: return L10n.tr("偏好与显示", "Preferences")
        }
    }

    var icon: String {
        switch self {
        case .connection: return "network"
        case .model: return "cpu"
        case .appearance: return "textformat"
        }
    }
}

struct SettingsView: View {
    var store: AppStore
    @Bindable private var languageStore = AppLanguageStore.shared
    @AppStorage(ChatTypography.key) private var fontSize = ChatTypography.defaultSize
    @AppStorage(CodeBlockDisplay.wrapKey) private var wrapCodeBlocks = CodeBlockDisplay.defaultWrap
    @State private var selectedTab: SettingsTab = .connection
    @State private var address = ""
    @State private var busy = false
    @State private var hasSavedCredentials = false
    @State private var testResult: ConnectionTestResult?
    @State private var login: NativeLogin?
    @State private var loginTask: Task<Void, Never>?

    struct ConnectionTestResult: Equatable {
        let success: Bool
        let message: String
        let latencyMs: Int?
        let version: String?
        let authRequired: Bool?
        let suggestion: String?
    }

    private var statusColor: Color {
        if store.connecting { return Color.accentColor }
        if store.connected { return Color.green }
        return Color.orange
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tab Selector
            HStack {
                Picker("", selection: $selectedTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        Label(tab.title, systemImage: tab.icon)
                            .tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 290)

                Spacer()

                // Quick Status Indicator
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(store.connecting ? L10n.tr("连接中", "Connecting") : (store.connected ? L10n.tr("已连接", "Connected") : L10n.tr("未连接", "Disconnected")))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.08), in: Capsule())
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider()

            // Scrollable Content
            ScrollView(.vertical, showsIndicators: false) {
                Group {
                    switch selectedTab {
                    case .connection:
                        connectionTab
                    case .model:
                        modelTab
                    case .appearance:
                        appearanceTab
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 560, height: 600)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            address = store.address
            refreshCredentialsState()
        }
        .onChange(of: address) { _, _ in
            refreshCredentialsState()
        }
        .onDisappear {
            loginTask?.cancel()
            login?.cancel()
        }
    }

    // MARK: - Connection Tab
    private var connectionTab: some View {
        VStack(spacing: 16) {
            // 1. Connection Status Card
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.15))
                        .frame(width: 38, height: 38)

                    if store.connecting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: store.connected ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(statusColor)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(store.connecting ? L10n.tr("正在连接服务…", "Connecting to server…") : (store.connected ? L10n.tr("已连接到 Hermes 服务", "Connected to Hermes Server") : L10n.tr("服务未连接", "Server Disconnected")))
                            .font(.system(size: 13, weight: .semibold))

                        Text(store.connection)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(statusColor.opacity(0.12), in: Capsule())
                    }

                    if store.connected {
                        Text(L10n.tr("\(store.address) · 角色: \(store.profileTitle)", "\(store.address) · Profile: \(store.profileTitle)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let error = store.error {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(L10n.tr("尚未建立实时通信会话，请确认配置后连接。", "No live session yet. Verify your configuration and connect."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer()
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(statusColor.opacity(store.connected ? 0.25 : 0.12), lineWidth: 1)
            }

            // 2. Server Address Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(L10n.tr("服务地址", "Server Address"), systemImage: "network")
                        .font(.system(size: 13, weight: .semibold))

                    Spacer()

                    if address != "http://127.0.0.1:9119" {
                        Button(L10n.tr("设为本机默认", "Use Local Default")) {
                            address = "http://127.0.0.1:9119"
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }

                HStack(spacing: 8) {
                    TextField("http://127.0.0.1:9119", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))

                    if address != store.address {
                        Button(L10n.tr("还原", "Reset")) {
                            address = store.address
                        }
                        .controlSize(.small)
                    }
                }

                Text(L10n.tr("本机或局域网 Linux 服务，例如 http://127.0.0.1:9119。服务需在目标机器手动启动。", "Local or LAN Linux server, e.g. http://127.0.0.1:9119. Start the server manually on the host."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            }

            // 3. Authentication Credentials Card
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.tr("身份认证凭据", "Authentication"), systemImage: "lock.shield")
                    .font(.system(size: 13, weight: .semibold))

                // 官方网页授权 (OAuth PKCE)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "safari")
                            .font(.system(size: 17))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 22, height: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(L10n.tr("官方账号登录", "Official Account Sign-In"))
                                    .font(.system(size: 12.5, weight: .medium))

                                if hasSavedCredentials {
                                    HStack(spacing: 3) {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 9, weight: .bold))
                                        Text(L10n.tr("钥匙串已有凭据", "Saved in Keychain"))
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.12), in: Capsule())
                                }
                            }

                            Text(L10n.tr("适用于团队或远程多用户服务。在浏览器授权后自动保存凭证。", "For team or remote multi-user servers. Credentials are saved after browser sign-in."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)

                        if login != nil {
                            Button(L10n.tr("取消", "Cancel")) {
                                loginTask?.cancel()
                                login?.cancel()
                            }
                            .controlSize(.regular)
                        } else {
                            HStack(spacing: 6) {
                                Button(hasSavedCredentials ? L10n.tr("重新登录", "Sign In Again") : L10n.tr("在浏览器中登录", "Sign In via Browser")) {
                                    signIn()
                                }
                                .controlSize(.regular)
                                .disabled(busy)

                                if hasSavedCredentials {
                                    Button(L10n.tr("注销", "Sign Out"), role: .destructive) {
                                        clearCredentials()
                                    }
                                    .controlSize(.regular)
                                    .foregroundStyle(.red)
                                    .disabled(busy)
                                    .help(L10n.tr("移除该服务在钥匙串中保存的登录凭据", "Remove saved credentials for this server from Keychain"))
                                }
                            }
                        }
                    }

                    if login != nil {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.mini)
                            Text(L10n.tr("已打开系统浏览器，请在网页中完成授权并允许回调…", "Browser opened. Complete authorization in the webpage and allow the callback…"))
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            }

            // 4. Action Buttons & Diagnostics
            HStack(spacing: 12) {
                Button {
                    test()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform.path.ecg")
                        Text(L10n.tr("测试连接", "Test Connection"))
                    }
                }
                .disabled(busy)

                Button {
                    reconnect()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text(store.connected && store.address == address ? L10n.tr("保存并重新连接", "Save & Reconnect") : L10n.tr("保存并连接", "Save & Connect"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)

                if busy {
                    ProgressView().controlSize(.small)
                        .padding(.leading, 4)
                }

                Spacer()
            }

            // 5. Diagnostics Result Card
            if let result = testResult {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: result.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(result.success ? Color.green : Color.orange)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(result.message)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(result.success ? .primary : Color.orange)

                            if let latency = result.latencyMs {
                                Text("\(latency) ms")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.green.opacity(0.12), in: Capsule())
                                    .foregroundStyle(.green)
                            }

                            if let version = result.version {
                                Text("Hermes \(version)")
                                    .font(.system(size: 11, weight: .medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.secondary.opacity(0.12), in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let suggestion = result.suggestion {
                            Text(suggestion)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if result.success {
                            Text(result.authRequired == true
                                ? L10n.tr("服务通信正常（需官方认证登录）。点击「保存并连接」即可接入此服务。", "Server reachable (account sign-in required). Click \"Save & Connect\" to connect.")
                                : L10n.tr("服务通信正常（免密访问模式）。点击「保存并连接」即可接入此服务。", "Server reachable (no authentication required). Click \"Save & Connect\" to connect."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Spacer(minLength: 4)

                    Button {
                        testResult = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
                .background(
                    (result.success ? Color.green : Color.orange).opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder((result.success ? Color.green : Color.orange).opacity(0.2), lineWidth: 1)
                }
            }
        }
    }

    // MARK: - Model Tab
    private var modelTab: some View {
        VStack(spacing: 16) {
            modelConfigCard
        }
        .task(id: "\(store.connected)-\(store.selectedProfile)") {
            await store.loadModelSettings()
        }
    }

    private var mainModelChoice: ModelChoice? {
        guard let catalog = store.modelSettingsCatalog, !catalog.model.isEmpty else { return nil }
        return ModelChoice(provider: catalog.provider, model: catalog.model)
    }

    private var modelConfigCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L10n.tr("模型配置", "Model Configuration"), systemImage: "cpu")
                .font(.system(size: 13, weight: .semibold))

            Text(L10n.tr("主模型是服务端全局默认；fallback 链按顺序在主模型失败时自动接管。", "The primary model is the global server default; the fallback chain takes over in order if the primary model fails."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            modelRow(value: mainModelChoice)
            Divider()
            fallbackSection

            if let error = store.modelSettingsError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(error)
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        }
    }

    private func modelRow(value: ModelChoice?) -> some View {
        let providers = store.modelSettingsCatalog?.providers ?? []
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("主模型", "Primary Model"))
                    .font(.system(size: 12.5, weight: .medium))
                Text(value.map { "\($0.model) · \($0.provider)" } ?? (store.modelSettingsLoading ? L10n.tr("加载中…", "Loading…") : L10n.tr("未知", "Unknown")))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Menu {
                ForEach(providers) { provider in
                    Menu(provider.name) {
                        ForEach(provider.choices) { choice in
                            Button {
                                Task { await store.setMainModel(choice) }
                            } label: {
                                if choice == value { Label(choice.model, systemImage: "checkmark") }
                                else { Text(choice.model) }
                            }
                            .disabled(provider.unavailable.contains(choice.model))
                        }
                    }
                }
                if providers.isEmpty { Text(L10n.tr("暂无可用模型", "No models available")) }
            } label: {
                HStack(spacing: 5) {
                    if store.mainModelSaving {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    Text(value.map(\.model) ?? L10n.tr("选择…", "Select…")).lineLimit(1)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.1), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!store.connected || store.modelSettingsLoading || store.mainModelSaving)
            .help(L10n.tr("设置主模型", "Set primary model"))
        }
    }

    private var fallbackSection: some View {
        let providers = store.modelSettingsCatalog?.providers ?? []
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.tr("Fallback 链", "Fallback Chain"))
                    .font(.system(size: 12.5, weight: .medium))
                Text(store.fallbackChain.isEmpty
                    ? L10n.tr("未设置（主模型失败时不切换）", "Not configured (no fallback if primary fails)")
                    : L10n.tr("按顺序尝试，共 \(store.fallbackChain.count) 个", "\(store.fallbackChain.count) in order"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    ForEach(providers) { provider in
                        Menu(provider.name) {
                            ForEach(provider.choices) { choice in
                                Button {
                                    Task { await store.addFallback(choice) }
                                } label: {
                                    Text(choice.model)
                                }
                                .disabled(provider.unavailable.contains(choice.model) || store.fallbackChain.contains(choice))
                            }
                        }
                    }
                    if providers.isEmpty { Text(L10n.tr("暂无可用模型", "No models available")) }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                        Text(L10n.tr("添加", "Add"))
                    }
                    .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!store.connected || store.modelSettingsLoading || store.fallbackSaving)
                .help(L10n.tr("添加一个 fallback 模型", "Add a fallback model"))
            }

            ForEach(Array(store.fallbackChain.enumerated()), id: \.element.id) { index, choice in
                HStack(spacing: 6) {
                    Text("\(index + 1).")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text("\(choice.model) · \(choice.provider)")
                        .font(.system(size: 12))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button {
                        Task { await store.moveFallback(from: index, to: index - 1) }
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .buttonStyle(.borderless)
                    .disabled(index == 0 || store.fallbackSaving)
                    .help(L10n.tr("上移", "Move Up"))
                    Button {
                        Task { await store.moveFallback(from: index, to: index + 1) }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .disabled(index == store.fallbackChain.count - 1 || store.fallbackSaving)
                    .help(L10n.tr("下移", "Move Down"))
                    Button {
                        Task { await store.removeFallback(at: index) }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(store.fallbackSaving)
                    .help(L10n.tr("移除", "Remove"))
                }
            }

            if store.fallbackSaving { ProgressView().controlSize(.mini) }
        }
    }

    // MARK: - Appearance Tab
    private var appearanceTab: some View {
        VStack(spacing: 16) {
            UpdateSettingsView(updater: AppUpdater.shared)

            // 界面语言
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Label(L10n.tr("界面语言", "Language"), systemImage: "globe")
                        .font(.system(size: 13, weight: .semibold))

                    Spacer()

                    Picker("", selection: $languageStore.selection) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 170)
                    .accessibilityLabel(L10n.tr("界面语言", "Language"))
                }

                Text(L10n.tr("切换后立即生效，默认跟随 macOS 系统语言。", "Applies immediately. Follows your macOS system language by default."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            }

            // 文字显示
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.tr("文字显示", "Text Display"), systemImage: "textformat.size")
                    .font(.system(size: 13, weight: .semibold))

                HStack(spacing: 12) {
                    Text(L10n.tr("聊天字号", "Chat Font Size"))
                        .font(.system(size: 13))

                    Slider(value: $fontSize, in: ChatTypography.range, step: 0.5)
                        .accessibilityLabel(L10n.tr("聊天字号", "Chat Font Size"))

                    Text("\(ChatTypography.size(fontSize), specifier: "%.1f") pt")
                        .monospacedDigit()
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 58, alignment: .trailing)
                }

                // 预览效果
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("排版预览：", "Preview:"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text(L10n.tr("你好，Hermes！这是一段消息字号预览效果。", "Hello, Hermes! This is a preview of your chat font size."))
                        .font(.system(size: ChatTypography.size(fontSize)))
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                        }
                }

                HStack {
                    Text(L10n.tr("即时应用于会话列表、消息、代码块和输入框，并自动保存。", "Applies immediately to sessions, messages, code blocks, and input, and saves automatically."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer()

                    Button(L10n.tr("恢复默认字号", "Reset Default")) {
                        fontSize = ChatTypography.defaultSize
                    }
                    .disabled(fontSize == ChatTypography.defaultSize)
                }

                Divider().opacity(0.4)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Text(L10n.tr("代码块自动换行", "Wrap Code Blocks"))
                            .font(.system(size: 13))

                        Spacer()

                        Toggle("", isOn: $wrapCodeBlocks)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .accessibilityLabel(L10n.tr("代码块自动换行", "Wrap Code Blocks"))
                    }

                    Text(L10n.tr("自动折行显示长代码行，避免横向滚动；也可在任意代码块顶部随时切换。", "Wrap long code lines instead of scrolling horizontally. You can also toggle this from any code block header."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            }

            // 快捷键指南
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.tr("快捷键指南", "Keyboard Shortcuts"), systemImage: "command")
                    .font(.system(size: 13, weight: .semibold))

                VStack(spacing: 8) {
                    shortcutRow(keys: ["⌘N"], title: L10n.tr("新建会话", "New Session"), desc: L10n.tr("在当前角色下开启全新对话", "Start a new conversation in the current profile"))
                    shortcutRow(keys: ["⌘[", "⌘]"], title: L10n.tr("切换角色", "Switch Profile"), desc: L10n.tr("快速在上一个 / 下一个角色间切换", "Cycle between previous and next profiles"))
                    shortcutRow(keys: ["⇧⌘R"], title: L10n.tr("重新连接", "Reconnect"), desc: L10n.tr("强制重连当前配置的 Hermes 服务", "Force reconnect to the configured Hermes server"))
                    shortcutRow(keys: ["⌘+", "⌘-", "⌘0"], title: L10n.tr("缩放字号", "Font Size"), desc: L10n.tr("快捷放大、缩小或重置字号", "Increase, decrease, or reset chat font size"))
                }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            }

            // 说明提示
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)

                Text(L10n.tr("更换服务会断开旧连接并清空运行状态，按服务独立保存草稿。服务端任务在客户端退出后会继续运行。", "Switching servers disconnects the current session and clears runtime state; drafts are saved per server. Server tasks keep running after you quit."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func shortcutRow(keys: [String], title: String, desc: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            HStack(spacing: 4) {
                ForEach(keys, id: \.self) { key in
                    KeyCap(key)
                }
            }
            .frame(width: 80, alignment: .leading)

            Text(title)
                .font(.system(size: 12, weight: .medium))
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 8)

            Text(desc)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Actions
    private func refreshCredentialsState() {
        let target = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            hasSavedCredentials = false
            return
        }
        Task {
            let creds = try? Keychain.load(service: target)
            let exists = (creds.map { !$0.sessionToken.isEmpty || !$0.accessToken.isEmpty }) ?? false
            await MainActor.run {
                self.hasSavedCredentials = exists
            }
        }
    }

    private func clearCredentials() {
        let target = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        Task {
            try? Keychain.save(Credentials(), service: target)
            refreshCredentialsState()
            testResult = ConnectionTestResult(
                success: true,
                message: L10n.tr("已移除登录凭据", "Credentials Removed"),
                latencyMs: nil,
                version: nil,
                authRequired: nil,
                suggestion: L10n.tr("已移除该服务保存在钥匙串中的 Token 与登录信息。", "Removed saved tokens and sign-in info for this server from Keychain.")
            )
        }
    }

    private func test() {
        busy = true
        testResult = nil
        let targetAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            do {
                let start = Date()
                let client = try HermesClient(address: targetAddress)
                let status = try await client.testConnection()
                let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                let version = status["version"].string
                let authRequired = status["auth_required"].bool
                testResult = ConnectionTestResult(
                    success: true,
                    message: L10n.tr("服务正常响应", "Server Responded"),
                    latencyMs: elapsed,
                    version: version.isEmpty ? nil : version,
                    authRequired: authRequired,
                    suggestion: nil
                )
            } catch {
                let desc = error.localizedDescription
                var suggestion = L10n.tr("请检查服务地址、端口以及网络连通性。", "Check the server address, port, and network connectivity.")
                if desc.contains("cannotConnectToHost") || desc.contains("refused") {
                    suggestion = L10n.tr("目标服务未运行或端口未开放（默认 9119）。请在目标机器运行 hermes start 或确认端口无误。", "Target server is not running or the port (default 9119) is closed. Run `hermes start` on the host or verify the port.")
                } else if desc.contains("timedOut") {
                    suggestion = L10n.tr("网络连接超时。请检查目标 IP 地址是否正确，以及局域网防火墙是否放行该端口。", "Connection timed out. Check the target IP address and ensure your firewall allows this port.")
                } else if desc.contains("401") || desc.contains("403") {
                    suggestion = L10n.tr("服务需要认证（401/403）。请使用官方网页登录。", "Authentication required (401/403). Sign in via browser.")
                }
                testResult = ConnectionTestResult(
                    success: false,
                    message: L10n.tr("连接失败", "Connection Failed"),
                    latencyMs: nil,
                    version: nil,
                    authRequired: nil,
                    suggestion: suggestion + " (\(desc))"
                )
            }
        }
    }

    private func reconnect() {
        busy = true
        testResult = nil
        let targetAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await store.connect(address: targetAddress)
            if store.connected {
                refreshCredentialsState()
            }
            busy = false
            if let err = store.error {
                testResult = ConnectionTestResult(
                    success: false,
                    message: L10n.tr("连接失败", "Connection Failed"),
                    latencyMs: nil,
                    version: nil,
                    authRequired: nil,
                    suggestion: err
                )
            } else {
                testResult = ConnectionTestResult(
                    success: true,
                    message: L10n.tr("已成功接入服务", "Connected to Server"),
                    latencyMs: nil,
                    version: nil,
                    authRequired: nil,
                    suggestion: L10n.tr("WebSocket 实时会话与数据同步已建立。", "WebSocket live session and data sync established.")
                )
            }
        }
    }

    private func signIn() {
        busy = true
        testResult = nil
        let targetAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let flow = NativeLogin()
        login = flow
        loginTask = Task {
            defer {
                busy = false
                login = nil
                loginTask = nil
            }
            do {
                let client = try HermesClient(address: targetAddress)
                try await flow.signIn(client: client)
                guard !Task.isCancelled else { return }
                await store.connect(address: targetAddress)
                refreshCredentialsState()
                if store.connected {
                    testResult = ConnectionTestResult(
                        success: true,
                        message: L10n.tr("登录成功，已连接", "Signed In & Connected"),
                        latencyMs: nil,
                        version: nil,
                        authRequired: nil,
                        suggestion: L10n.tr("认证凭据已安全保存至 Keychain。", "Credentials securely saved to Keychain.")
                    )
                } else if let err = store.error {
                    testResult = ConnectionTestResult(
                        success: false,
                        message: L10n.tr("登录成功但连接异常", "Signed In, Connection Error"),
                        latencyMs: nil,
                        version: nil,
                        authRequired: nil,
                        suggestion: err
                    )
                }
            } catch is CancellationError {
                testResult = ConnectionTestResult(
                    success: false,
                    message: L10n.tr("登录已取消", "Sign-In Cancelled"),
                    latencyMs: nil,
                    version: nil,
                    authRequired: nil,
                    suggestion: L10n.tr("已中止浏览器授权流程。", "Browser authorization flow was cancelled.")
                )
            } catch {
                testResult = ConnectionTestResult(
                    success: false,
                    message: L10n.tr("登录失败", "Sign-In Failed"),
                    latencyMs: nil,
                    version: nil,
                    authRequired: nil,
                    suggestion: error.localizedDescription
                )
            }
        }
    }
}
