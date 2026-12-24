import Foundation
import Observation
import AppKit

struct ProfileStatusBadges: Equatable {
    var hasApproval = false
    var isBusy = false
    var hasUnread = false
}

enum ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected
    case failed
    case waitingReconnect
    case reconnecting
    case disconnectedWaitingReconnect
    case custom(String)

    var localizedTitle: String {
        switch self {
        case .disconnected:
            return L10n.tr("未连接", "Disconnected")
        case .connecting:
            return L10n.tr("连接中…", "Connecting…")
        case .connected:
            return L10n.tr("已连接", "Connected")
        case .failed:
            return L10n.tr("连接失败", "Connection Failed")
        case .waitingReconnect:
            return L10n.tr("等待自动重连…", "Waiting to reconnect…")
        case .reconnecting:
            return L10n.tr("正在自动重连…", "Reconnecting…")
        case .disconnectedWaitingReconnect:
            return L10n.tr("已断开 · 等待重连", "Disconnected · Waiting to reconnect")
        case .custom(let raw):
            return raw
        }
    }
}

@MainActor @Observable final class AppStore {
    enum Destination { case chat, inbox }
    var destination: Destination = .chat
    let inbox = InboxStore()
    var inboxSelection: String?
    private var inboxNavigation = UUID()
    private var gatewayChangeEvents = false
    let botScreen = BotScreenStore()
    /// Restored at init so the first frame already matches the saved pane state.
    let restoreBotScreenOpen = LocalPrefs.botScreenOpen
    let local: LocalState
    var address: String
    var profiles: [Profile] = []
    var selectedProfile = ""
    var selectedSession: String?
    var sessions: [String: [SessionSummary]] = [:]
    var conversations: [ConversationKey: Conversation] = [:]
    private(set) var connectionStatus: ConnectionStatus = .disconnected
    var connection: String { connectionStatus.localizedTitle }
    var connected = false
    var connecting = false
    var error: String?
    var search = ""
    var listLoading = false
    var listHasMore: [String: Bool] = [:]
    var draft = "" { didSet { persistDraft() } }
    private var attachmentDrafts: [ModelPickerContext: [ComposerAttachment]] = [:]
    private var uploadingAttachments: Set<ModelPickerContext> = []
    var draftAttachments: [ComposerAttachment] { attachmentDrafts[modelContext] ?? [] }
    var sendingAttachments: Bool { uploadingAttachments.contains(modelContext) }

    func addAttachments(_ attachments: [ComposerAttachment]) {
        guard connected, current?.readOnlyReason == nil, !sendingAttachments else { return }
        let combined = draftAttachments + attachments
        guard combined.count <= ComposerAttachment.maxCount,
              combined.reduce(0, { $0 + $1.data.count }) <= ComposerAttachment.maxTotalBytes else {
            error = L10n.tr("最多添加 8 个附件，总大小不能超过 32 MB", "Up to 8 attachments allowed (32 MB total max)")
            return
        }
        attachmentDrafts[modelContext] = combined
    }

    func removeAttachment(_ id: UUID) {
        guard !sendingAttachments else { return }
        attachmentDrafts[modelContext]?.removeAll { $0.id == id }
    }

    private func moveAttachments(from source: ModelPickerContext, to target: ModelPickerContext) {
        guard source != target, let attachments = attachmentDrafts.removeValue(forKey: source) else { return }
        attachmentDrafts[target, default: []].append(contentsOf: attachments)
    }

    let models = ModelCatalogStore()
    var modelCatalogs: [ModelPickerContext: ModelCatalog] { models.catalogs }
    var modelErrors: [ModelPickerContext: String] { models.errors }
    var modelLoading: Set<ModelPickerContext> { models.loading }
    var modelSwitching: Set<String> = []
    var modelConfirmation: ModelSwitchConfirmation?
    var modelSettingsCatalog: ModelCatalog?
    var modelSettingsLoading = false
    var modelSettingsError: String?
    var fallbackChain: [ModelChoice] = []
    var mainModelSaving = false
    var fallbackSaving = false
    private var client: HermesClient?
    @ObservationIgnored private let imageCache = RemoteImageCache()
    @ObservationIgnored private let makeClient: (String) throws -> HermesClient
    @ObservationIgnored private let isAppActive: @MainActor () -> Bool
    @ObservationIgnored private let onClarifyRequested: @MainActor (String) -> Void
    @ObservationIgnored private let onApprovalRequested: @MainActor (ConversationKey, String, String) -> Void
    @ObservationIgnored private let onReplyCompleted: @MainActor (ConversationKey, String, String) -> Void
    private var generation = UUID()
    private var navigation = UUID()
    private var connectionAttempt = UUID()
    private var routes: [String: ConversationKey] = [:]
    private var earlyFrames: [String: [JSON]] = [:]
    private var buffered: [JSON] = []
    private var flushTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var titleRefreshTasks: [ConversationKey: Task<Void, Never>] = [:]
    private var sessionChangeTask: Task<Void, Never>?
    private var sessionChangeInFlight = false
    private var sessionChangeFollowup = false
    private var listRevision: [String: UUID] = [:]
    private var sendingSessions: Set<ConversationKey> = []
    // A draft has no stored ID until creation returns. Navigation identifies each
    // new-session composer so a later composer can create independently.
    private var creatingSessions: [UUID: String] = [:]
    private var sessionMutations: Set<ConversationKey> = []
    @ObservationIgnored private var conversationAccessOrder: [ConversationKey] = []
    private let maxCachedConversations = 20
    private let historyPageSize = 20

    private func touchConversation(_ key: ConversationKey) {
        conversationAccessOrder.removeAll { $0 == key }
        conversationAccessOrder.append(key)
    }

    // A soft limit: local state that still needs attention must survive eviction.
    func pruneConversationCache() {
        conversationAccessOrder.removeAll { conversations[$0] == nil }
        for key in conversations.keys where !conversationAccessOrder.contains(key) {
            conversationAccessOrder.insert(key, at: 0)
        }
        for key in conversationAccessOrder {
            guard conversations.count > maxCachedConversations else { break }
            guard let c = conversations[key], key != currentKey, key != visibleConversationKey,
                  !c.generating, !c.uncertain, !c.loading, !c.queryingStatus, !c.unread,
                  c.recoverableMessageID == nil, c.approvals.isEmpty, c.submittingApprovals.isEmpty,
                  c.clarifyRequests.isEmpty, c.submittingClarify.isEmpty,
                  c.secretRequests.isEmpty, c.submittingSecrets.isEmpty,
                  c.sudoRequests.isEmpty, c.submittingSudo.isEmpty,
                  !sendingSessions.contains(key), !modelSwitching.contains(key.profile),
                  !sessionMutations.contains(key), modelConfirmation?.key != key,
                  !modelLoading.contains(ModelPickerContext(service: key.service, profile: key.profile, sessionID: key.storedID)) else { continue }
            c.commitPendingStream()
            conversations.removeValue(forKey: key)
            let runtimeIDs = routes.filter { $0.value == key }.map(\.key)
            for id in runtimeIDs { routes.removeValue(forKey: id); earlyFrames.removeValue(forKey: id) }
            let context = ModelPickerContext(service: key.service, profile: key.profile, sessionID: key.storedID)
            models.remove(context)
        }
        conversationAccessOrder.removeAll { conversations[$0] == nil }
    }
    init(local: LocalState? = nil, makeClient: ((String) throws -> HermesClient)? = nil,
         isAppActive: @escaping @MainActor () -> Bool = { NSApp?.isActive ?? true },
         onReplyCompleted: @escaping @MainActor (ConversationKey, String, String) -> Void = { _, _, _ in },
         onClarifyRequested: @escaping @MainActor (String) -> Void = { _ in },
         onApprovalRequested: @escaping @MainActor (ConversationKey, String, String) -> Void = { _, _, _ in }) {
        let state = local ?? LocalState()
        self.local = state; address = state.address
        self.makeClient = makeClient ?? { try HermesClient(address: $0) }
        self.isAppActive = isAppActive
        self.onReplyCompleted = onReplyCompleted
        self.onClarifyRequested = onClarifyRequested
        self.onApprovalRequested = onApprovalRequested
    }
    var service: String { client?.service ?? address }
    var currentKey: ConversationKey? { selectedSession.map { ConversationKey(service: service, profile: selectedProfile, storedID: $0) } }
    var visibleConversationKey: ConversationKey? {
        destination == .chat ? currentKey : inboxSelection.map { ConversationKey(service: service, profile: selectedProfile, storedID: $0) }
    }
    var current: Conversation? { visibleConversationKey.flatMap { conversations[$0] } }
    var selectedInboxItem: InboxItem? { inbox.items.first { $0.id == inboxSelection } }

    func showInbox() async {
        guard !selectedProfile.isEmpty else { return }
        current?.commitPendingStream()
        navigation = UUID(); inboxNavigation = UUID(); destination = .inbox; modelConfirmation = nil
        let origin = inboxNavigation
        await botScreen.close()
        guard origin == inboxNavigation, destination == .inbox else { return }
        await inbox.refresh()
    }

    func openInboxItem(_ id: String) async {
        guard destination == .inbox, let client, inbox.items.contains(where: { $0.id == id }) else { return }
        inboxNavigation = UUID(); inboxSelection = id
        let origin = inboxNavigation; let epoch = generation
        let key = ConversationKey(service: service, profile: selectedProfile, storedID: id)
        let c = conversations[key] ?? Conversation(key: key)
        c.inboxResult = true
        conversations[key] = c; touchConversation(key)
        defer { pruneConversationCache() }
        await inbox.markRead(id)
        guard origin == inboxNavigation, epoch == generation, destination == .inbox else { return }
        await resume(c, client: client, epoch: epoch)
    }

    func continueInboxItem() async {
        guard destination == .inbox, let item = selectedInboxItem, !item.running,
              current?.generating != true, connected else { return }
        // Admission and policy conversion happen on the gateway at prompt.submit.
        current?.inboxContinued = true
        current?.inboxResult = false
        destination = .chat
        await openSession(item.id)
        guard destination == .chat, selectedSession == item.id else { return }
        await botScreen.configure(client: client, profile: selectedProfile, connected: connected)
    }
    func image(for request: RemoteImageRequest) async throws -> RemoteImageFile {
        guard let client, client.service == request.conversation.service else {
            throw ClientError(message: L10n.tr("请先连接图片所属的 Hermes 服务", "Please connect to the Hermes Server that owns this image first"))
        }
        return try await imageCache.image(for: request) { try await client.imageData(for: request) }
    }
    func file(for request: RemoteFileRequest) async throws -> Data {
        guard let client, client.service == request.conversation.service else {
            throw ClientError(message: L10n.tr("请先连接文件所属的 Hermes 服务", "Please connect to the Hermes Server that owns this file first"))
        }
        return try await client.fileData(for: request)
    }
    var profileTitle: String { profiles.first(where: { $0.name == selectedProfile })?.displayName ?? "Hermes" }
    var canSend: Bool {
        destination == .chat && connected && !selectedProfile.isEmpty && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draftAttachments.isEmpty)
        && !sendingAttachments && (draftAttachments.isEmpty || current?.generating != true)
        && !(currentKey.map { sendingSessions.contains($0) } ?? (creatingSessions[navigation] != nil))
        && !modelSwitching.contains(selectedProfile) && current?.readOnlyReason == nil && current?.inboxResult != true && current?.loading != true
        && (selectedSession == nil || current != nil)
        && (currentKey.map { !sessionMutations.contains($0) } ?? true)
        && current?.uncertain != true
    }
    var modelContext: ModelPickerContext {
        ModelPickerContext(service: service, profile: selectedProfile, sessionID: selectedSession)
    }
    var modelCatalog: ModelCatalog? { modelCatalogs[modelContext] }
    var canSwitchModel: Bool {
        destination == .chat && connected && !selectedProfile.isEmpty
        && !(currentKey.map { sendingSessions.contains($0) } ?? (creatingSessions[navigation] != nil))
        && current?.generating != true && current?.uncertain != true
        && !modelSwitching.contains(selectedProfile) && current?.loading != true
        && current?.readOnlyReason == nil && current?.inboxResult != true && (selectedSession == nil || current?.runtimeID != nil)
        && (currentKey.map { !sessionMutations.contains($0) } ?? true)
    }
    func loadModels(refresh: Bool = false) async {
        guard connected, !selectedProfile.isEmpty, let client else { return }
        let epoch = generation
        await models.load(modelContext, runtimeID: current?.runtimeID, refresh: refresh, using: client)
        if epoch == generation { pruneConversationCache() }
    }
    func loadModelSettings() async {
        guard connected, !selectedProfile.isEmpty, let client else { return }
        let epoch = generation
        modelSettingsLoading = true; modelSettingsError = nil
        defer { if epoch == generation { modelSettingsLoading = false } }
        do {
            let json = try await client.execute(.modelOptions(profile: selectedProfile, runtimeID: nil, refresh: false))
            guard epoch == generation else { return }
            modelSettingsCatalog = try ModelCatalog(json)
        } catch {
            guard epoch == generation else { return }
            modelSettingsError = error.localizedDescription
        }
        do {
            let json = try await client.rest("/api/config", query: [URLQueryItem(name: "profile", value: selectedProfile)])
            guard epoch == generation else { return }
            fallbackChain = ModelChoice.parseFallbackList(json)
        } catch {
            guard epoch == generation else { return }
            fallbackChain = []
        }
    }
    func setMainModel(_ choice: ModelChoice) async {
        guard connected, !selectedProfile.isEmpty, let client else { return }
        guard modelSettingsCatalog?.providers.contains(where: {
            $0.choices.contains(choice) && !$0.unavailable.contains(choice.model)
        }) == true else { return }
        let epoch = generation
        mainModelSaving = true; modelSettingsError = nil
        defer { if epoch == generation { mainModelSaving = false } }
        do {
            let body = JSON.object([
                "scope": .string("main"),
                "provider": .string(choice.provider),
                "model": .string(choice.model),
                "profile": .string(selectedProfile)
            ])
            let result = try await client.rest("/api/model/set", method: "POST", body: body)
            guard epoch == generation else { return }
            let returnedModel = result["model"].string
            modelSettingsCatalog?.model = returnedModel.isEmpty ? choice.model : returnedModel
            modelSettingsCatalog?.provider = choice.provider
        } catch {
            guard epoch == generation else { return }
            modelSettingsError = error.localizedDescription
        }
    }
    func setFallbackChain(_ chain: [ModelChoice]) async {
        guard connected, !selectedProfile.isEmpty, let client else { return }
        let epoch = generation
        fallbackSaving = true; modelSettingsError = nil
        defer { if epoch == generation { fallbackSaving = false } }
        do {
            let fallbacks: [JSON] = chain.map { .object(["provider": .string($0.provider), "model": .string($0.model)]) }
            let body = JSON.object([
                "profile": .string(selectedProfile),
                "config": .object([
                    "fallback_providers": .array(fallbacks)
                ])
            ])
            _ = try await client.rest("/api/config", method: "PUT", body: body)
            guard epoch == generation else { return }
            fallbackChain = chain
        } catch {
            guard epoch == generation else { return }
            modelSettingsError = error.localizedDescription
        }
    }
    func addFallback(_ choice: ModelChoice) async {
        guard !fallbackChain.contains(choice) else { return }
        await setFallbackChain(fallbackChain + [choice])
    }
    func removeFallback(at index: Int) async {
        guard fallbackChain.indices.contains(index) else { return }
        var chain = fallbackChain; chain.remove(at: index)
        await setFallbackChain(chain)
    }
    func moveFallback(from source: Int, to destination: Int) async {
        guard fallbackChain.indices.contains(source), fallbackChain.indices.contains(destination) else { return }
        var chain = fallbackChain
        let item = chain.remove(at: source)
        chain.insert(item, at: destination)
        await setFallbackChain(chain)
    }
    func switchModel(_ choice: ModelChoice, confirmation: ModelSwitchConfirmation? = nil) async {
        guard canSwitchModel, let client else { return }
        if let confirmation {
            guard confirmation.key == currentKey, confirmation.key.service == service else { return }
        } else {
            guard modelCatalog?.providers.contains(where: {
                $0.choices.contains(choice) && !$0.unavailable.contains(choice.model)
            }) == true else { return }
        }
        let profile = selectedProfile; let epoch = generation; let origin = navigation
        let startingContext = modelContext
        modelSwitching.insert(profile)
        defer { if epoch == generation { modelSwitching.remove(profile); pruneConversationCache() } }
        do {
            let c: Conversation
            if let current { c = current }
            else {
                let snapshot = try await client.execute(.createSession(profile: profile, source: client.createSource, closeOnDisconnect: client.createCloseOnDisconnect))
                guard epoch == generation else { return }
                let id = snapshot["stored_session_id"].string
                guard !id.isEmpty else { throw ClientError(message: L10n.tr("服务未返回持久会话 ID，请升级 Hermes", "Server did not return a persistent session ID. Please upgrade Hermes.")) }
                let key = ConversationKey(service: service, profile: profile, storedID: id)
                c = Conversation(key: key); c.snapshot(snapshot); conversations[key] = c; touchConversation(key); bind(c)
                sessions[profile, default: []].insert(SessionSummary(id: id, title: L10n.tr("新会话", "New Session")), at: 0)
                // Keep the user's draft while moving it into the newly created session.
                if navigation == origin {
                    local.setLastSession(id, for: profile, service: service)
                    local.update(service) {
                        $0.drafts[LocalState.draftKey(profile: profile, session: id)] = draft
                        $0.drafts.removeValue(forKey: LocalState.draftKey(profile: profile, session: nil))
                    }
                    selectedSession = id
                    moveAttachments(from: startingContext, to: modelContext)
                    models.copyCatalog(from: startingContext, to: modelContext)
                }
            }
            guard epoch == generation, navigation == origin, currentKey == c.key else { return }
            guard let runtime = c.runtimeID, !runtime.isEmpty else { throw ClientError(message: L10n.tr("会话未恢复，请重连后再切换模型", "Session is not restored yet. Please reconnect before switching models.")) }
            let result = try await client.execute(.setModel(profile: profile, runtimeID: runtime,
                                                           choice: choice, confirmed: confirmation != nil))
            guard epoch == generation else { return }
            if result["confirm_required"].bool {
                if currentKey == c.key {
                    modelConfirmation = ModelSwitchConfirmation(key: c.key, choice: choice,
                        message: result["confirm_message"].string.isEmpty ? result["warning"].string : result["confirm_message"].string)
                }
                return
            }
            guard result["key"].string == "model", !result["value"].string.isEmpty else {
                throw ClientError(message: L10n.tr("服务未确认模型切换，请刷新模型列表检查当前状态", "Server did not confirm the model switch. Refresh the model list to check the current state."))
            }
            let context = ModelPickerContext(service: c.key.service, profile: profile, sessionID: c.key.storedID)
            // Invalidate reads started before the mutation's response.
            models.didSwitch(context, model: result["value"].string, provider: choice.provider)
            if currentKey == c.key { await loadModels() }
        } catch {
            guard epoch == generation else { return }
            models.setError(error.localizedDescription, for: ModelPickerContext(service: startingContext.service, profile: profile,
                sessionID: selectedProfile == profile && navigation == origin ? selectedSession : startingContext.sessionID))
        }
    }
    func profileBusy(_ profile: String) -> Bool {
        creatingSessions.values.contains(profile) || sendingSessions.contains { $0.profile == profile }
        || conversations.values.contains { $0.key.profile == profile && ($0.generating || $0.uncertain) }
    }
    func profileApproval(_ profile: String) -> Bool { conversations.values.contains { $0.key.profile == profile && (!$0.approvals.isEmpty || !$0.clarifyRequests.isEmpty || !$0.secretRequests.isEmpty || !$0.sudoRequests.isEmpty) } }
    func profileUnread(_ profile: String) -> Bool { conversations.values.contains { $0.key.profile == profile && $0.unread } }

    func profileStatusBadges() -> [String: ProfileStatusBadges] {
        var result: [String: ProfileStatusBadges] = [:]
        for profile in creatingSessions.values {
            result[profile, default: ProfileStatusBadges()].isBusy = true
        }
        for key in sendingSessions {
            result[key.profile, default: ProfileStatusBadges()].isBusy = true
        }
        for conversation in conversations.values {
            let hasApproval = !conversation.approvals.isEmpty || !conversation.clarifyRequests.isEmpty || !conversation.secretRequests.isEmpty || !conversation.sudoRequests.isEmpty
            let isBusy = conversation.generating || conversation.uncertain
            let hasUnread = conversation.unread
            guard hasApproval || isBusy || hasUnread else { continue }
            var badges = result[conversation.key.profile, default: ProfileStatusBadges()]
            if hasApproval { badges.hasApproval = true }
            if isBusy { badges.isBusy = true }
            if hasUnread { badges.hasUnread = true }
            result[conversation.key.profile] = badges
        }
        return result
    }
    private func persistDraft() {
        guard !selectedProfile.isEmpty else { return }
        let key = LocalState.draftKey(profile: selectedProfile, session: selectedSession)
        local.setDraft(draft, for: key, service: service)
    }
    func connect(address newAddress: String? = nil) async {
        reconnectTask?.cancel(); reconnectTask = nil
        let attempt = UUID(); connectionAttempt = attempt; var activated = false
        do {
            let next = try makeClient(newAddress ?? address)
            guard connectionAttempt == attempt else { return }
            let changed = next.service != service
            if changed {
                await botScreen.close()
                guard connectionAttempt == attempt else { return }
            }
            inbox.configure(service: next.service, profile: changed ? "" : selectedProfile, client: nil, connected: false)
            if changed { destination = .chat; inboxSelection = nil; inboxNavigation = UUID(); navigation = UUID() }
            generation = attempt; activated = true
            let epoch = attempt
            botScreen.disconnected()
            client?.disconnect(); client = next; connected = false; connecting = true; connectionStatus = .connecting; error = nil
            models.reset(); modelSwitching = []; modelConfirmation = nil
            modelSettingsCatalog = nil; fallbackChain = []; modelSettingsError = nil; modelSettingsLoading = false; mainModelSaving = false; fallbackSaving = false
            sendingSessions = []; creatingSessions = [:]; routes = [:]; earlyFrames = [:]; buffered = []; flushTask?.cancel(); flushTask = nil
            sessionChangeTask?.cancel(); sessionChangeTask = nil; sessionChangeInFlight = false; sessionChangeFollowup = false
            titleRefreshTasks.values.forEach { $0.cancel() }; titleRefreshTasks = [:]
            if changed { conversationAccessOrder = []; conversations = [:]; sessions = [:]; profiles = []; sendingSessions = []; creatingSessions = [:]; selectedProfile = ""; selectedSession = nil; draft = ""; search = "" }
            address = next.service; local.address = address
            gatewayChangeEvents = false
            installCallbacks(next, epoch: epoch)
            try await next.connect(); guard epoch == generation else { return }
            try await restoreConnection(next, epoch: epoch)
        } catch {
            guard connectionAttempt == attempt else { return }
            if !activated { self.error = error.localizedDescription; return }
            guard attempt == generation else { return }
            connecting = false; connected = false; connectionStatus = .failed; self.error = error.localizedDescription
            if HermesClient.isTransientConnectionError(error), let client {
                scheduleReconnect(client, epoch: attempt)
            }
        }
    }
    private func restoreConnection(_ client: HermesClient, epoch: UUID) async throws {
        routes = [:]; earlyFrames = [:]
        try await loadProfiles(client, epoch: epoch)
        guard epoch == generation, !Task.isCancelled else { return }
        connected = true; connecting = false; connectionStatus = .connected; error = nil
        for conversation in Array(conversations.values) where profiles.contains(where: { $0.name == conversation.key.profile }) {
            guard epoch == generation, !Task.isCancelled else { return }
            guard conversations[conversation.key] === conversation else { continue }
            await resume(conversation, client: client, epoch: epoch)
        }
        let saved = local.state(service)
        let profile = profiles.contains(where: { $0.name == selectedProfile }) ? selectedProfile : (profiles.contains(where: { $0.name == saved.selectedProfile }) ? saved.selectedProfile : profiles.first?.name ?? "")
        await selectProfile(profile, preservingDestination: true)
    }
    private func scheduleReconnect(_ client: HermesClient, epoch: UUID) {
        guard reconnectTask == nil else { return }
        connecting = true; connectionStatus = .waitingReconnect
        reconnectTask = Task { [weak self] in
            let delays = [2, 4, 8, 16, 30]
            var attempt = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delays[min(attempt, delays.count - 1)])) }
                catch { return }
                guard let self, epoch == self.generation, !Task.isCancelled else { return }
                self.connectionStatus = .reconnecting
                do {
                    self.gatewayChangeEvents = false
                    try await client.connect()
                    guard epoch == self.generation, !Task.isCancelled else { return }
                    try await self.restoreConnection(client, epoch: epoch)
                    guard epoch == self.generation, !Task.isCancelled else { return }
                    self.reconnectTask = nil
                    return
                } catch {
                    guard epoch == self.generation, !Task.isCancelled else { return }
                    self.connected = false; self.error = error.localizedDescription
                    if !HermesClient.isTransientConnectionError(error) {
                        self.connecting = false; self.connectionStatus = .failed; self.reconnectTask = nil
                        return
                    }
                    self.connectionStatus = .waitingReconnect
                    attempt += 1
                }
            }
        }
    }
    private func loadProfiles(_ client: HermesClient, epoch: UUID) async throws {
        let json = try await client.rest("/api/profiles"); guard epoch == generation else { return }
        let values = json["profiles"].array.map(Profile.init).filter { !$0.name.isEmpty }
        let order = local.state(service).profileOrder
        profiles = values.sorted { (order.firstIndex(of: $0.name) ?? Int.max, $0.name) < (order.firstIndex(of: $1.name) ?? Int.max, $1.name) }
        local.update(service) { $0.profileOrder = profiles.map(\.name) }
        let names = Set(profiles.map(\.name))
        for c in conversations.values where !names.contains(c.key.profile) { c.generating = false; c.uncertain = false; c.readOnlyState = .profileDeleted; c.approvals = []; c.clarifyRequests = []; c.secretRequests = []; c.sudoRequests = [] }
    }
    private func installCallbacks(_ client: HermesClient, epoch: UUID) {
        client.onFrame = { [weak self] frame in
            guard let self, self.generation == epoch else { return }
            if self.botScreen.receive(frame) { return }
            self.buffered.append(frame)
            if self.flushTask == nil {
                self.flushTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(40)); guard let self, !Task.isCancelled else { return }
                    let frames = self.buffered; self.buffered = []; self.flushTask = nil
                    for frame in frames { self.route(frame) }
                    self.pruneConversationCache()
                }
            }
        }
        client.onDisconnect = { [weak self, weak client] error in
            guard let self, let client, self.generation == epoch else { return }
            // Flush received frames before declaring the stream uncertain.
            self.flushTask?.cancel(); self.flushTask = nil
            self.sessionChangeTask?.cancel(); self.sessionChangeTask = nil; self.sessionChangeInFlight = false; self.sessionChangeFollowup = false
            self.titleRefreshTasks.values.forEach { $0.cancel() }; self.titleRefreshTasks = [:]
            let frames = self.buffered; self.buffered = []; frames.forEach { self.route($0) }
            self.botScreen.disconnected()
            self.inbox.configure(service: self.service, profile: self.selectedProfile, client: nil, connected: false)
            self.connected = false; self.connectionStatus = .disconnectedWaitingReconnect; self.error = error.localizedDescription
            for c in self.conversations.values { if c.generating { c.uncertain = true }; c.runtimeID = nil }
            self.scheduleReconnect(client, epoch: epoch)
        }
    }
    func selectProfile(_ profile: String, preservingDestination: Bool = false) async {
        guard profiles.contains(where: { $0.name == profile }) else { return }
        current?.commitPendingStream()
        if !preservingDestination { destination = .chat; inboxSelection = nil; inboxNavigation = UUID() }
        modelConfirmation = nil
        current?.commitPendingStream()
        navigation = UUID(); selectedProfile = profile; selectedSession = local.lastSession(for: profile, service: service); search = ""
        sessionChangeTask?.cancel(); sessionChangeTask = nil; sessionChangeInFlight = false; sessionChangeFollowup = false
        draft = local.draft(for: LocalState.draftKey(profile: profile, session: selectedSession), service: service)
        local.update(service) { $0.selectedProfile = profile }
        if !preservingDestination, let pending = conversations.values.first(where: { $0.key.profile == profile && (!$0.approvals.isEmpty || !$0.clarifyRequests.isEmpty || !$0.secretRequests.isEmpty || !$0.sudoRequests.isEmpty) }) { selectedSession = pending.key.storedID; restoreDraft() }
        let origin = navigation
        inbox.configure(service: service, profile: profile, client: client, connected: connected, changeEvents: gatewayChangeEvents)
        // Inbox latency must not delay restoring the ordinary chat workspace.
        async let inboxRefresh: Void = inbox.refresh()
        guard origin == navigation else { return }
        await botScreen.configure(client: client, profile: profile, connected: connected && destination == .chat)
        await loadSessions(profile: profile)
        guard origin == navigation else { return }
        if destination == .chat, let selectedSession {
            await openSession(selectedSession, profile: profile)
        }
        await inboxRefresh
    }
    func cycleProfile(_ direction: Int) {
        guard !profiles.isEmpty else { return }
        let index = profiles.firstIndex(where: { $0.name == selectedProfile }) ?? 0
        let target = profiles[(index + direction + profiles.count) % profiles.count].name
        Task { await selectProfile(target) }
    }
    func moveProfile(_ name: String, by delta: Int) {
        guard let i = profiles.firstIndex(where: { $0.name == name }), profiles.indices.contains(i + delta) else { return }
        profiles.swapAt(i, i + delta); local.update(service) { $0.profileOrder = profiles.map(\.name) }
    }
    /// Emoji icons are a client-side preference: the service has no icon field,
    /// so they live in local metadata keyed by profile name.
    func profileIcon(_ name: String) -> String? {
        guard !name.isEmpty, let icon = local.state(service).profileIcons?[name] else { return nil }
        let trimmed = icon.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    var selectedProfileIcon: String? { profileIcon(selectedProfile) }
    func setProfileIcon(_ icon: String?, for name: String) {
        guard !name.isEmpty else { return }
        let trimmed = icon?.first(where: { !$0.isWhitespace }).map(String.init) ?? ""
        local.update(service) { state in
            var icons = state.profileIcons ?? [:]
            if trimmed.isEmpty { icons.removeValue(forKey: name) } else { icons[name] = trimmed }
            state.profileIcons = icons
        }
    }
    private func restoreDraft() { draft = local.draft(for: LocalState.draftKey(profile: selectedProfile, session: selectedSession), service: service) }
    func newSession() { current?.commitPendingStream(); destination = .chat; inboxSelection = nil; inboxNavigation = UUID(); defer { pruneConversationCache() }; modelConfirmation = nil; navigation = UUID(); selectedSession = nil; local.setLastSession(nil, for: selectedProfile, service: service); restoreDraft() }
    func searchChanged() {
        searchTask?.cancel(); let profile = selectedProfile; let query = search
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300)); guard let self, !Task.isCancelled else { return }
            await self.loadSessions(profile: profile, query: query)
        }
    }
    func pinnedSessionIDs(profile: String) -> Set<String> {
        Set((local.state(service).pinnedSessions?[profile] ?? []).map(\.id))
    }

    func isSessionPinned(_ id: String, profile: String) -> Bool {
        (local.state(service).pinnedSessions?[profile] ?? []).contains { $0.id == id }
    }

    func toggleSessionPin(_ row: SessionSummary, profile: String) {
        local.update(service) { state in
            var pins = state.pinnedSessions ?? [:]
            if pins[profile, default: []].contains(where: { $0.id == row.id }) {
                pins[profile]?.removeAll { $0.id == row.id }
            } else {
                pins[profile, default: []].insert(row, at: 0)
            }
            state.pinnedSessions = pins
        }
    }

    /// Compose the display without changing the server's pagination order/count.
    func displayedSessions(profile: String) -> [SessionSummary] {
        let rows = sessions[profile] ?? []
        let pins = local.state(service).pinnedSessions?[profile] ?? []
        guard !pins.isEmpty else { return rows }
        let rowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var pinnedIDs = Set<String>(minimumCapacity: pins.count)
        var visiblePins: [SessionSummary] = []
        visiblePins.reserveCapacity(pins.count)
        for pin in pins {
            pinnedIDs.insert(pin.id)
            if let fresh = rowsByID[pin.id] {
                visiblePins.append(fresh)
            } else if search.isEmpty {
                visiblePins.append(pin)
            }
        }
        return visiblePins + rows.filter { !pinnedIDs.contains($0.id) }
    }

    private static func isPlaceholderTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || trimmed == "未命名会话"
            || trimmed == "Untitled Session"
            || trimmed == "新会话"
            || trimmed == "New Session"
    }

    private static func sessionSummaries(from rawRows: [JSON], preserving existing: [SessionSummary]) -> [SessionSummary] {
        let existingByID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return rawRows.filter { !$0["archived"].bool }.map { raw in
            var summary = SessionSummary(raw)
            if raw["title"].string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let local = existingByID[summary.id], !Self.isPlaceholderTitle(local.title) {
                summary.title = local.title
            }
            return summary
        }
    }

    private func updatePinnedSessions(profile: String, rawRows: [JSON], rows: [SessionSummary]) {
        local.update(service) { state in
            guard let pins = state.pinnedSessions?[profile] else { return }
            let rawByID = Dictionary(rawRows.map { ($0["id"].string, $0) }, uniquingKeysWith: { first, _ in first })
            let rowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            state.pinnedSessions?[profile] = pins.compactMap { pin in
                if rawByID[pin.id]?["archived"].bool == true { return nil }
                guard var fresh = rowsByID[pin.id] else { return pin }
                if rawByID[pin.id]?["title"].string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true,
                   !Self.isPlaceholderTitle(pin.title) {
                    fresh.title = pin.title
                }
                return fresh
            }
        }
    }

    func loadSessions(profile: String, query: String = "", more: Bool = false) async {
        guard let client, connected, !profile.isEmpty else { return }
        let epoch = generation; let revision = UUID(); listRevision[profile] = revision; listLoading = true
        defer { if listRevision[profile] == revision { listLoading = false } }
        let offset = more ? (sessions[profile]?.count ?? 0) : 0
        do {
            let path = query.isEmpty ? "/api/sessions" : "/api/sessions/search"
            // Filter at the source so cron runs do not consume list/search page slots.
            let result = try await client.rest(path, query: [URLQueryItem(name: "profile", value: profile), URLQueryItem(name: "limit", value: "40"), URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "order", value: "recent"), URLQueryItem(name: "q", value: query), URLQueryItem(name: "exclude_sources", value: "cron")])
            guard epoch == generation, listRevision[profile] == revision else { return }
            let rawRows = result[query.isEmpty ? "sessions" : "results"].array
            let existing = sessions[profile] ?? []
            let rows = Self.sessionSummaries(from: rawRows, preserving: existing)
            if more { sessions[profile, default: []].append(contentsOf: rows.filter { row in !existing.contains(where: { $0.id == row.id }) }) }
            else {
                let open = existing.filter { row in conversations.values.contains { $0.key.profile == profile && $0.key.storedID == row.id && ($0.generating || $0.messages.isEmpty) } && !rows.contains(where: { $0.id == row.id }) }
                sessions[profile] = query.isEmpty ? open + rows : rows
            }
            updatePinnedSessions(profile: profile, rawRows: rawRows, rows: rows)
            listHasMore[profile] = rawRows.count == 40 && query.isEmpty
        } catch { guard epoch == generation else { return }; self.error = error.localizedDescription }
    }
    func openSession(_ id: String, profile: String? = nil) async {
        let owner = profile ?? selectedProfile
        guard owner == selectedProfile, let client else { return }
        guard !sessionMutations.contains(ConversationKey(service: service, profile: owner, storedID: id)) else { return }
        // Leaving a session commits any buffered delta so its tail survives the switch.
        current?.commitPendingStream()
        destination = .chat; inboxNavigation = UUID()
        navigation = UUID(); selectedSession = id; restoreDraft(); local.setLastSession(id, for: owner, service: service)
        let key = ConversationKey(service: service, profile: owner, storedID: id)
        touchConversation(key)
        defer { pruneConversationCache() }
        if let c = conversations[key] {
            if c.inboxContinued || (!c.generating && inbox.items.first(where: { $0.id == id })?.running != true) { c.inboxResult = false }
            c.unread = false
            if c.runtimeID != nil || c.loading { return }
        }
        let c = conversations[key] ?? Conversation(key: key); conversations[key] = c
        await resume(c, client: client, epoch: generation)
    }
    private func resume(_ c: Conversation, client: HermesClient, epoch: UUID) async {
        guard !(c.loading && c.loadingEpoch == epoch), c.readOnlyState != .profileDeleted else { return }
        c.loading = true; c.loadingEpoch = epoch
        defer { if c.loadingEpoch == epoch { c.loading = false; c.loadingEpoch = nil; pruneConversationCache() } }
        // Fetch a bounded display page over HTTP, never the full model/tool history
        // over WebSocket. Read it before resume so the newer inflight snapshot wins.
        var history: [Message]?
        var historyError: String?
        c.historyReadAfter = client.receivedOrdinal
        do {
            let result = try await historyPage(c, client: client)
            guard epoch == generation else { return }
            var rows = result["messages"].array
            // Tool records consume history page slots. When a send is uncertain,
            // look beyond the latest page before concluding its user text is absent.
            if c.uncertain, let sent = c.messages.last(where: { $0.role == "user" }) {
                var pageCount = rows.count
                while pageCount == historyPageSize, rows.count < historyPageSize * 10,
                      !Message.visibleHistory(rows).contains(where: { $0.role == "user" && $0.text == sent.text }) {
                    let older = try await historyPage(c, client: client, offset: rows.count)["messages"].array
                    guard epoch == generation else { return }
                    pageCount = older.count
                    rows.insert(contentsOf: older, at: 0)
                }
            }
            history = Message.visibleHistory(rows)
            c.historyOffset = rows.count
            c.hasOlder = rows.count >= historyPageSize && rows.count % historyPageSize == 0
            c.historyBacklog = []
        } catch {
            guard epoch == generation else { return }
            historyError = L10n.tr("历史消息加载失败：\(error.localizedDescription)", "Failed to load message history: \(error.localizedDescription)")
        }
        do {
            let wasGenerating = c.generating
            let snapshot = try await client.execute(.resumeSession(profile: c.key.profile, sessionID: c.key.storedID))
            guard epoch == generation else { return }
            c.snapshot(snapshot, history: history)
            if !snapshot["title"].string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                applySessionTitle(snapshot["title"].string, for: c.key.storedID, profile: c.key.profile)
            }
            if wasGenerating && !c.generating {
                refreshSessionTitle(for: c.key)
            }
            if let historyError, c.error == nil { c.error = historyError }
            bind(c)
            for request in snapshot["open_requests"].array where !c.inboxResult && request["method"].string != "clarify" && request["method"].string != "secret" && request["method"].string != "sudo" {
                try? await client.respond(id: request["id"].string)
            }
        } catch {
            guard epoch == generation else { return }
            c.runtimeID = nil; c.generating = false; c.uncertain = false; c.approvals = []; c.clarifyRequests = []; c.secretRequests = []; c.sudoRequests = []
            c.readOnlyState = .historyUnavailable(error.localizedDescription)
            if c.messages.isEmpty, let history { c.messages = history }
            if let historyError { c.error = historyError }
        }
    }
    private func historyPage(_ c: Conversation, client: HermesClient, offset: Int = 0) async throws -> JSON {
        try await client.rest("/api/sessions/\(c.key.storedID)/messages", query: [
            URLQueryItem(name: "profile", value: c.key.profile),
            URLQueryItem(name: "limit", value: String(historyPageSize)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "order", value: "latest"),
            URLQueryItem(name: "inline_images", value: "false")
        ])
    }
    func loadOlder(_ c: Conversation) async {
        guard let client, c.key.service == client.service, conversations[c.key] === c, !c.loading else { return }
        if !c.historyBacklog.isEmpty {
            let page = Array(c.historyBacklog.suffix(100)); c.historyBacklog.removeLast(page.count)
            c.messages.insert(contentsOf: page, at: 0); c.hasOlder = !c.historyBacklog.isEmpty; return
        }
        c.loading = true; defer { c.loading = false; pruneConversationCache() }; let epoch = generation
        do {
            let result = try await historyPage(c, client: client, offset: c.historyOffset)
            guard epoch == generation else { return }
            let rows = result["messages"].array; c.historyOffset += rows.count; c.hasOlder = rows.count == historyPageSize
            let existing = Set(c.messages.map(\.id))
            c.messages.insert(contentsOf: Message.visibleHistory(rows).filter { !existing.contains($0.id) }, at: 0)
        } catch { c.error = error.localizedDescription }
    }
    func retryResume() async {
        guard let c = current, let client, connected, !c.loading, !c.queryingStatus else { return }
        let epoch = generation
        c.queryingStatus = true; c.statusQueryResult = nil
        defer { c.queryingStatus = false; pruneConversationCache() }
        c.readOnlyState = nil
        await resume(c, client: client, epoch: epoch)
        guard epoch == generation else { return }
        if c.uncertain {
            c.statusQueryResult = L10n.tr("已查询，仍无法确认。", "Checked, still unable to confirm.") + (c.error ?? L10n.tr("请稍后重试或检查服务端历史。", "Please try again later or check server history."))
        }
    }
    func recoverUnconfirmedMessage() {
        guard connected, let c = current, let text = c.recoverUnconfirmedMessage() else { return }
        draft = draft.isEmpty ? text : draft + "\n\n" + text
    }
    private func bind(_ c: Conversation) {
        notifyPendingApprovals(in: c)
        notifyPendingClarifications(in: c)
        guard let id = c.runtimeID, !id.isEmpty else { return }; routes[id] = c.key
        for frame in earlyFrames.removeValue(forKey: id) ?? [] { route(frame) }
    }
    func submitDraft(queue: Bool = false) {
        let origin = navigation
        Task { guard origin == navigation else { return }; await send(queue: queue) }
    }
    func stopCurrent() {
        guard let c = current else { return }
        Task { await interrupt(conversation: c) }
    }
    func send(queue: Bool = false) async {
        guard canSend, let client else { return }
        // Seal already received text before inserting a correction in the transcript.
        flushFrames()
        guard canSend else { return }
        let originalDraft = draft
        let messageText = originalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let c = current, c.generating {
            await sendFollowUp(c, client: client, text: messageText, queue: queue)
            return
        }
        let profile = selectedProfile; let epoch = generation; let startingSession = selectedSession; let originNavigation = navigation
        let sourceContext = modelContext
        let attachments = draftAttachments
        var attachmentContext = sourceContext
        var attachedImagePaths: [String] = []
        var imageInputs: [HermesRPCRequest.ImageInput] = []
        var attachmentConversation: Conversation?
        var submitted = false
        if !attachments.isEmpty { uploadingAttachments.insert(sourceContext) }
        var sendingKey = currentKey
        if let sendingKey { sendingSessions.insert(sendingKey) }
        else { creatingSessions[originNavigation] = profile }
        defer {
            uploadingAttachments.remove(attachmentContext)
            if epoch == generation {
                if let sendingKey { sendingSessions.remove(sendingKey) }
                creatingSessions.removeValue(forKey: originNavigation)
                pruneConversationCache()
            }
        }
        do {
            var c: Conversation
            let isInitialTurn = (current == nil) || (current?.messages.isEmpty == true)
            if let current {
                c = current
                if isInitialTurn, !messageText.isEmpty,
                   let index = sessions[profile]?.firstIndex(where: { $0.id == c.key.storedID }),
                   Self.isPlaceholderTitle(sessions[profile]?[index].title ?? "") {
                    sessions[profile]?[index].title = String(messageText.prefix(40))
                }
            }
            else {
                let snapshot = try await client.execute(.createSession(profile: profile, source: client.createSource, closeOnDisconnect: client.createCloseOnDisconnect))
                guard epoch == generation else { return }
                let id = snapshot["stored_session_id"].string
                guard !id.isEmpty else { throw ClientError(message: L10n.tr("服务未返回持久会话 ID，请升级 Hermes", "Server did not return a persistent session ID. Please upgrade Hermes.")) }
                let key = ConversationKey(service: service, profile: profile, storedID: id)
                c = Conversation(key: key); c.snapshot(snapshot); conversations[key] = c; touchConversation(key); bind(c)
                sessions[profile, default: []].insert(SessionSummary(id: id, title: String(messageText.prefix(40))), at: 0)
                sendingKey = key; sendingSessions.insert(key)
                creatingSessions.removeValue(forKey: originNavigation)
                if navigation == originNavigation || selectedProfile != profile {
                    local.setLastSession(id, for: profile, service: service)
                }
                let draftKey = LocalState.draftKey(profile: profile, session: startingSession)
                let pendingDraft = local.state(service).drafts[draftKey] ?? ""
                if navigation == originNavigation {
                    local.update(service) { $0.drafts[LocalState.draftKey(profile: profile, session: id)] = attachments.isEmpty && pendingDraft == originalDraft ? "" : pendingDraft }
                    if selectedProfile == profile && selectedSession == startingSession { selectedSession = id }
                }
            }
            attachmentConversation = c
            let targetContext = ModelPickerContext(service: c.key.service, profile: profile, sessionID: c.key.storedID)
            if targetContext != sourceContext { uploadingAttachments.remove(sourceContext) }
            attachmentContext = targetContext
            if navigation == originNavigation {
                moveAttachments(from: sourceContext, to: attachmentContext)
            }
            if !attachments.isEmpty { uploadingAttachments.insert(attachmentContext) }
            guard let runtime = c.runtimeID, !runtime.isEmpty else { throw ClientError(message: L10n.tr("会话未恢复，请重连后再发送", "Session is not restored yet. Please reconnect before sending.")) }
            var promptParts = messageText.isEmpty ? [] : [messageText]
            for attachment in attachments {
                let response: JSON
                do {
                    response = try await client.execute(.attach(profile: profile, runtimeID: runtime, attachment: attachment))
                } catch {
                    // A transport failure may have staged an image without returning its path.
                    if attachment.isImage && (error as? ClientError)?.rpcCode == nil && epoch == generation {
                        c.uncertain = true
                        c.error = L10n.tr("附件上传结果未知，请重新查询会话状态后再发送。", "Attachment upload outcome unknown. Please check session status before sending.")
                    }
                    throw error
                }
                // Legacy uploads mutate the session; Gateway uploads with a MIME only stage bytes.
                if attachment.isImage, response["mime"].string.isEmpty, !response["path"].string.isEmpty {
                    attachedImagePaths.append(response["path"].string)
                }
                guard epoch == generation else { throw CancellationError() }
                guard response["attached"].bool else { throw ClientError(message: L10n.tr("服务未确认附件上传：\(attachment.name)", "Server did not confirm attachment upload: \(attachment.name)")) }
                if attachment.isImage {
                    guard !response["path"].string.isEmpty else {
                        c.uncertain = true
                        throw ClientError(message: L10n.tr("服务未返回图片附件路径，请重新查询会话状态", "Server did not return an image attachment path. Please check session status."))
                    }
                    let mime = response["mime"].string
                    if !mime.isEmpty {
                        guard ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime) else {
                            throw ClientError(message: L10n.tr("服务返回不支持的图片类型：\(mime)", "Server returned an unsupported image type: \(mime)"))
                        }
                        imageInputs.append(.init(path: response["path"].string, mimeType: mime))
                    }
                    promptParts.append("[User attached image: \(attachment.name)]")
                } else {
                    guard !response["ref_text"].string.isEmpty else { throw ClientError(message: L10n.tr("服务未返回文件引用：\(attachment.name)", "Server did not return a file reference: \(attachment.name)")) }
                    promptParts.append(response["ref_text"].string)
                }
            }
            let prompt = attachments.isEmpty ? messageText : promptParts.joined(separator: "\n\n")
            let sentContent = attachments.isEmpty ? nil : SentMessageContent(
                text: messageText, attachments: attachments.map(SentAttachment.init)
            )
            c.begin(prompt, sentContent: sentContent)
            submitted = true
            let sentIDs = Set(attachments.map(\.id))
            attachmentDrafts[attachmentContext]?.removeAll { sentIDs.contains($0.id) }
            if attachmentContext != sourceContext && navigation != originNavigation {
                // If the user navigated away to create a new session draft while uploading,
                // do not purge the newly added attachments in sourceContext.
            } else {
                attachmentDrafts[sourceContext]?.removeAll { sentIDs.contains($0.id) }
            }
            local.update(service) {
                let targetKey = LocalState.draftKey(profile: profile, session: c.key.storedID)
                if $0.drafts[targetKey] == originalDraft { $0.drafts[targetKey] = "" }
                let key = LocalState.draftKey(profile: profile, session: startingSession)
                if (startingSession != nil || navigation == originNavigation || selectedProfile != profile),
                   $0.drafts[key] == originalDraft { $0.drafts[key] = "" }
            }
            if navigation == originNavigation && selectedProfile == profile && selectedSession == c.key.storedID {
                if draft == originalDraft { draft = "" } else { persistDraft() }
            }
            let submissionID = client.usesDurableAdmission ? UUID().uuidString : nil
            do {
                let result = try await client.execute(.submitPrompt(profile: profile, runtimeID: runtime, text: prompt, images: imageInputs, submissionID: submissionID))
                if epoch == generation {
                    c.noteExecutionGeneration(result["execution_generation"].int)
                    if isInitialTurn {
                        refreshSessionTitle(for: c.key, delays: [2, 5, 10, 15])
                    }
                }
            }
            catch { guard epoch == generation else { return }; c.uncertain = true; c.error = L10n.tr("发送结果未知：\(error.localizedDescription)。请重新查询状态，不会自动重发。", "Send outcome unknown: \(error.localizedDescription). Please check status; it will not resend automatically.") }
        } catch {
            // Roll back staged images if no prompt was attempted. Files are inert until referenced.
            if !submitted, let c = attachmentConversation, !attachedImagePaths.isEmpty {
                if let runtime = c.runtimeID {
                    for path in attachedImagePaths {
                        do { _ = try await client.execute(.detachImage(profile: profile, runtimeID: runtime, path: path)) }
                        catch {
                            if epoch == generation {
                                c.uncertain = true
                                c.error = L10n.tr("图片附件清理结果未知，请重新查询会话状态。", "Image attachment cleanup outcome unknown. Please check session status.")
                            }
                        }
                    }
                } else if epoch == generation {
                    c.uncertain = true
                    c.error = L10n.tr("连接已中断，图片附件清理结果未知，请重新查询会话状态。", "Connection interrupted; image attachment cleanup outcome unknown. Please check session status.")
                }
            }
            guard epoch == generation else { return }
            self.error = error.localizedDescription
        }
    }
    private func flushFrames() {
        flushTask?.cancel(); flushTask = nil
        let frames = buffered; buffered = []; frames.forEach { route($0) }; pruneConversationCache()
    }
    private func sendFollowUp(_ c: Conversation, client: HermesClient, text: String, queue: Bool) async {
        guard let runtime = c.runtimeID else { return }
        let originalDraft = draft
        let epoch = generation; let origin = navigation
        let profile = c.key.profile
        sendingSessions.insert(c.key)
        defer { if epoch == generation { sendingSessions.remove(c.key); pruneConversationCache() } }
        // Supplemental input must not cancel or split the active model response.
        let messageID = c.appendFollowUp(text, splitReply: false)
        draft = ""
        do {
            var status: DeliveryStatus?
            var preserveReply = true
            if !queue, !(client.usesDurableAdmission && c.executionGeneration == nil) {
                do {
                    let result = try await client.execute(.followUp(.steer, profile: profile, runtimeID: runtime, text: text, executionGeneration: c.executionGeneration))
                    guard epoch == generation else { return }
                    c.noteExecutionGeneration(result["execution_generation"].int)
                    flushFrames()
                    switch result["status"].string {
                    case "queued": status = .steerSubmitted
                    case "rejected": break
                    default: throw ClientError(message: L10n.tr("服务返回了未知提交状态", "Server returned an unknown submission status"))
                    }
                } catch let error as ClientError where error.rpcCode == -32601 || error.rpcCode == 4010 || (error.rpcCode == 4001 && (error.rpcReason == "stale_generation" || error.message == "stale_generation")) {
                    // A definite refusal permits queueing a separate turn.
                }
            }
            guard epoch == generation else { return }
            if status == nil {
                let submissionID = client.usesDurableAdmission ? UUID().uuidString : nil
                let result = try await client.execute(.submitPrompt(profile: profile, runtimeID: runtime, text: text, queued: true, submissionID: submissionID))
                guard epoch == generation else { return }
                c.noteExecutionGeneration(result["execution_generation"].int)
                flushFrames()
                switch result["status"].string {
                case "queued": status = .queuedNextTurn
                case "streaming", "started": status = .submittedNextTurn
                default: throw ClientError(message: L10n.tr("服务返回了未知排队状态", "Server returned an unknown queue status"))
                }
                preserveReply = result["status"].string == "queued"
                c.moveFollowUpToEnd(messageID)
            }
            if preserveReply { c.moveFollowUpToEnd(messageID) }
            c.setDelivery(messageID, status, preserveReply: preserveReply)
        } catch {
            guard epoch == generation else { return }
            if let failure = error as? ClientError, failure.rpcCode != nil {
                flushFrames()
                c.setDelivery(messageID, .failed, preserveReply: true)
                c.error = L10n.tr("补充消息未提交：\(failure.localizedDescription)", "Follow-up not submitted: \(failure.localizedDescription)")
                let key = LocalState.draftKey(profile: profile, session: c.key.storedID)
                if (local.state(service).drafts[key] ?? "").isEmpty {
                    local.update(service) { $0.drafts[key] = originalDraft }
                    if navigation == origin && current === c && draft.isEmpty { draft = originalDraft }
                }
            } else {
                c.setDelivery(messageID, .unknown)
                c.uncertain = true
                c.error = L10n.tr("补充消息发送结果未知：\(error.localizedDescription)。请重新查询状态，不会自动重发。", "Follow-up send outcome unknown: \(error.localizedDescription). Please check status; it will not resend automatically.")
            }
        }
    }
    func interrupt(conversation: Conversation? = nil) async {
        guard let c = conversation ?? current, !c.inboxResult, let runtime = c.runtimeID, let client, c.key.service == client.service, conversations[c.key] === c else { return }
        do { _ = try await client.execute(.interrupt(profile: c.key.profile, runtimeID: runtime, executionGeneration: c.executionGeneration)) }
        catch { c.error = error.localizedDescription }
    }
    func approve(_ approval: Approval, conversation c: Conversation, choice: String) async {
        guard !c.inboxResult, let client, c.key.service == client.service, conversations[c.key] === c,
              c.approvals.contains(where: { $0.id == approval.id }), c.runtimeID != nil,
              approval.params["choices"].array.contains(.string(choice)), !c.uncertain, connected,
              !c.submittingApprovals.contains(approval.id) else { return }
        let epoch = generation
        c.submittingApprovals.insert(approval.id)
        c.approvalErrors.removeValue(forKey: approval.id)
        defer { c.submittingApprovals.remove(approval.id); pruneConversationCache() }
        do {
            let promptID = approval.promptID.isEmpty ? approval.id : approval.promptID
            guard let runtime = c.runtimeID, !promptID.isEmpty,
                  let executionGeneration = approval.executionGeneration ?? c.executionGeneration else {
                throw ClientError(message: L10n.tr("审批上下文不完整，请查询会话状态后重试", "Approval context is incomplete. Please check session status and try again."))
            }
            let result = try await client.execute(.approve(
                profile: c.key.profile,
                runtimeID: runtime,
                executionGeneration: executionGeneration,
                promptID: promptID,
                choice: choice
            ))
            guard epoch == generation else { return }
            let status = result["status"].string
            guard status == "resolved" || status == "already_resolved" else {
                throw ClientError(message: L10n.tr("服务端未确认此审批，请查询会话状态后重试", "Server did not confirm this approval. Please check session status and try again."))
            }
            c.approvals.removeAll { $0.id == approval.id }
        } catch {
            guard epoch == generation else { return }
            c.approvalErrors[approval.id] = L10n.tr("审批提交失败：\(error.localizedDescription)", "Failed to submit approval: \(error.localizedDescription)")
        }
    }

    func pendingClarify(preferring key: ConversationKey? = nil) -> (conversation: Conversation, request: ClarifyRequest)? {
        guard connected else { return nil }
        func pending(in c: Conversation) -> ClarifyRequest? {
            guard c.key.service == service, !c.inboxResult, !c.uncertain else { return nil }
            return c.clarifyRequests.first { !$0.deferred }
        }
        if let key, let c = conversations[key], let request = pending(in: c) { return (c, request) }
        if let current, let request = pending(in: current) { return (current, request) }
        for c in conversations.values {
            if let request = pending(in: c) { return (c, request) }
        }
        return nil
    }

    private func notifyPendingClarifications(in c: Conversation) {
        guard !c.inboxResult else { return }
        c.notifiedClarifyIDs.formIntersection(c.clarifyRequests.map(\.id))
        for request in c.clarifyRequests where c.notifiedClarifyIDs.insert(request.id).inserted {
            if !isAppActive() {
                onClarifyRequested(profiles.first { $0.name == c.key.profile }?.displayName ?? c.key.profile)
            }
        }
    }

    /// Stage a picked choice for one question. Multi-select questions accumulate; single-select
    /// questions replace the previous pick. Picking a choice clears the "Other" text draft.
    func selectClarifyChoice(_ request: ClarifyRequest, conversation c: Conversation, qid: String, choice: String) {
        guard let index = c.clarifyRequests.firstIndex(where: { $0.id == request.id }),
              !c.submittingClarify.contains(request.id), c.clarifyRequests[index].isLocked(qid) == false else { return }
        var updated = c.clarifyRequests[index]
        updated.select(choice, for: qid)
        c.clarifyErrors.removeValue(forKey: request.id)
        c.clarifyRequests[index] = updated
    }
    /// Switch a question into free-text capture (an open-ended question, or the "Other" row).
    func clarifyTyping(_ request: ClarifyRequest, conversation c: Conversation, qid: String, typing: Bool) {
        guard let index = c.clarifyRequests.firstIndex(where: { $0.id == request.id }), !c.clarifyRequests[index].isLocked(qid) else { return }
        var updated = c.clarifyRequests[index]
        if typing {
            updated.typingQID = qid
            updated.selectedChoices[qid] = nil
        } else if updated.questions.first(where: { $0.qid == qid })?.isOpenEnded != true {
            updated.typingQID = nil
        }
        c.clarifyRequests[index] = updated
    }
    func editClarifyDraft(_ request: ClarifyRequest, conversation c: Conversation, qid: String, text: String) {
        guard let index = c.clarifyRequests.firstIndex(where: { $0.id == request.id }), !c.clarifyRequests[index].isLocked(qid) else { return }
        var updated = c.clarifyRequests[index]
        updated.drafts[qid] = text
        c.clarifyRequests[index] = updated
    }
    func submitClarify(_ request: ClarifyRequest, conversation c: Conversation) async {
        await respondToClarify(request, conversation: c, skip: false)
    }

    func cancelClarify(_ request: ClarifyRequest, conversation c: Conversation) async {
        await respondToClarify(request, conversation: c, skip: true)
    }

    private func respondToClarify(_ original: ClarifyRequest, conversation c: Conversation, skip: Bool) async {
        guard !c.inboxResult, let client, c.key.service == client.service, conversations[c.key] === c,
              connected, !c.uncertain, !c.submittingClarify.contains(original.id),
              let request = c.clarifyRequests.first(where: { $0.id == original.id && $0.promptGeneration == original.promptGeneration }) else { return }
        guard skip || request.isComplete else {
            c.clarifyErrors[request.id] = L10n.tr("还有问题没有回答", "Some questions are still unanswered")
            return
        }
        let epoch = generation
        c.submittingClarify.insert(request.id)
        c.clarifyErrors.removeValue(forKey: request.id)
        defer { c.submittingClarify.remove(request.id); pruneConversationCache() }
        do {
            if let generation = request.promptGeneration {
                guard let runtime = c.runtimeID, !runtime.isEmpty,
                      let answer = skip ? "" : request.pendingAnswer(request.id) else {
                    throw ClientError(message: L10n.tr("请刷新会话后重试", "Refresh the session and try again."))
                }
                let result = try await client.execute(.clarifyRespond(
                    profile: c.key.profile, runtimeID: runtime, executionGeneration: generation,
                    promptID: request.id, answer: answer
                ))
                guard ["resolved", "already_resolved"].contains(result["status"].string) else {
                    throw ClientError(message: L10n.tr("服务端未确认此回答", "Server did not confirm this answer."))
                }
            } else {
                let result: JSON = skip ? .object([:]) : .object(["answers": .object(request.result()), "outcome": .string("submitted")])
                try await client.respond(id: request.id, result: result)
            }
            guard epoch == generation else { return }
            c.clarifyRequests.removeAll { $0.id == request.id && $0.promptGeneration == request.promptGeneration }
        } catch {
            guard epoch == generation, c.clarifyRequests.contains(where: { $0.id == request.id }) else { return }
            c.clarifyErrors[request.id] = L10n.tr("澄清回答提交失败：\(error.localizedDescription)", "Failed to submit clarification answers: \(error.localizedDescription)")
        }
    }
    /// Send a captured secret value back to the server (`{value: "<secret>"}`).
    /// The value is never stored on the conversation or logged.
    @discardableResult
    func submitSecret(_ request: SecretRequest, value: String, conversation c: Conversation) async -> Bool {
        guard !c.inboxResult, let client, c.key.service == client.service, conversations[c.key] === c,
              c.secretRequests.contains(where: { $0.id == request.id }), !c.uncertain, connected,
              !c.submittingSecrets.contains(request.id) else { return false }
        guard !value.isEmpty else {
            c.secretErrors[request.id] = L10n.tr("请输入密钥值", "Please enter a secret value")
            return false
        }
        let epoch = generation
        c.submittingSecrets.insert(request.id)
        c.secretErrors.removeValue(forKey: request.id)
        defer { c.submittingSecrets.remove(request.id); pruneConversationCache() }
        do {
            try await client.respond(id: request.id, result: .object(["value": .string(value)]))
            guard epoch == generation else { return false }
            c.secretRequests.removeAll { $0.id == request.id }
            c.secretErrors.removeValue(forKey: request.id)
            return true
        } catch {
            guard epoch == generation else { return false }
            c.secretErrors[request.id] = L10n.tr("密钥提交失败：\(error.localizedDescription)", "Failed to submit secret: \(error.localizedDescription)")
            return false
        }
    }
    /// Skip/cancel a pending secret request (`{value: ""}` tells the server to skip saving).
    func cancelSecret(_ request: SecretRequest, conversation c: Conversation) async {
        guard !c.inboxResult, let client, c.key.service == client.service, conversations[c.key] === c,
              c.secretRequests.contains(where: { $0.id == request.id }),
              !c.submittingSecrets.contains(request.id) else { return }
        let epoch = generation
        c.submittingSecrets.insert(request.id)
        c.secretErrors.removeValue(forKey: request.id)
        defer { c.submittingSecrets.remove(request.id); pruneConversationCache() }
        do {
            try await client.respond(id: request.id, result: .object(["value": .string("")]))
            guard epoch == generation else { return }
            c.secretRequests.removeAll { $0.id == request.id }
            c.secretErrors.removeValue(forKey: request.id)
        } catch {
            guard epoch == generation else { return }
            c.secretErrors[request.id] = L10n.tr("无法取消密钥请求：\(error.localizedDescription)", "Could not cancel secret request: \(error.localizedDescription)")
        }
    }
    /// Send a sudo password back to the server (`{value: "<password>"}`).
    /// The password is never stored on the conversation or logged.
    @discardableResult
    func submitSudo(_ request: SudoRequest, password: String, conversation c: Conversation) async -> Bool {
        guard !c.inboxResult, let client, c.key.service == client.service, conversations[c.key] === c,
              c.sudoRequests.contains(where: { $0.id == request.id }), !c.uncertain, connected,
              !c.submittingSudo.contains(request.id) else { return false }
        guard !password.isEmpty else {
            c.sudoErrors[request.id] = L10n.tr("请输入 sudo 密码", "Please enter the sudo password")
            return false
        }
        let epoch = generation
        c.submittingSudo.insert(request.id)
        c.sudoErrors.removeValue(forKey: request.id)
        defer { c.submittingSudo.remove(request.id); pruneConversationCache() }
        do {
            try await client.respond(id: request.id, result: .object(["value": .string(password)]))
            guard epoch == generation else { return false }
            c.sudoRequests.removeAll { $0.id == request.id }
            c.sudoErrors.removeValue(forKey: request.id)
            return true
        } catch {
            guard epoch == generation else { return false }
            c.sudoErrors[request.id] = L10n.tr("sudo 密码提交失败：\(error.localizedDescription)", "Failed to submit sudo password: \(error.localizedDescription)")
            return false
        }
    }
    /// Refuse/cancel a pending sudo request (`{value: ""}` causes sudo to fail without running).
    func cancelSudo(_ request: SudoRequest, conversation c: Conversation) async {
        guard !c.inboxResult, let client, c.key.service == client.service, conversations[c.key] === c,
              c.sudoRequests.contains(where: { $0.id == request.id }),
              !c.submittingSudo.contains(request.id) else { return }
        let epoch = generation
        c.submittingSudo.insert(request.id)
        c.sudoErrors.removeValue(forKey: request.id)
        defer { c.submittingSudo.remove(request.id); pruneConversationCache() }
        do {
            try await client.respond(id: request.id, result: .object(["value": .string("")]))
            guard epoch == generation else { return }
            c.sudoRequests.removeAll { $0.id == request.id }
            c.sudoErrors.removeValue(forKey: request.id)
        } catch {
            guard epoch == generation else { return }
            c.sudoErrors[request.id] = L10n.tr("无法取消 sudo 请求：\(error.localizedDescription)", "Could not cancel sudo request: \(error.localizedDescription)")
        }
    }
    func rename(_ row: SessionSummary, to title: String, profile owner: String? = nil, service expectedService: String? = nil) async {
        guard expectedService == nil || expectedService == service else { return }
        guard let client, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let profile = owner ?? selectedProfile; let epoch = generation
        let key = ConversationKey(service: service, profile: profile, storedID: row.id)
        titleRefreshTasks.removeValue(forKey: key)?.cancel()
        do {
            try await client.mutateSession(row.id, profile: profile, changes: ["title": .string(title)])
            guard epoch == generation else { return }
            if let index = sessions[profile]?.firstIndex(where: { $0.id == row.id }) { sessions[profile]?[index].title = title }
            local.update(service) { state in
                if let index = state.pinnedSessions?[profile]?.firstIndex(where: { $0.id == row.id }) {
                    state.pinnedSessions?[profile]?[index].title = title
                }
            }
        } catch { guard epoch == generation else { return }; self.error = error.localizedDescription }
    }
    func canRemoveSession(_ id: String, profile: String) -> Bool {
        let key = ConversationKey(service: service, profile: profile, storedID: id)
        let conversation = conversations[key]
        return connected && !sendingSessions.contains(key) && !sessionMutations.contains(key)
            && conversation?.generating != true && conversation?.uncertain != true && conversation?.loading != true
    }
    func removeSession(_ row: SessionSummary, archive: Bool, profile: String, service expectedService: String) async {
        guard expectedService == service, let client, canRemoveSession(row.id, profile: profile) else { return }
        error = nil
        let epoch = generation
        let key = ConversationKey(service: expectedService, profile: profile, storedID: row.id)
        sessionMutations.insert(key)
        defer { sessionMutations.remove(key); pruneConversationCache() }
        do {
            if archive {
                try await client.mutateSession(row.id, profile: profile, changes: ["archived": .bool(true)])
            } else {
                try await client.mutateSession(row.id, profile: profile)
            }
            guard epoch == generation else { return }
            titleRefreshTasks.removeValue(forKey: key)?.cancel()
            sessions[profile]?.removeAll { $0.id == row.id }
            conversations.removeValue(forKey: key)
            routes = routes.filter { $0.value != key }
            if selectedProfile == profile && selectedSession == row.id { newSession() }
            if local.lastSession(for: profile, service: expectedService) == row.id {
                local.setLastSession(nil, for: profile, service: expectedService)
            }
            local.update(expectedService) {
                $0.pinnedSessions?[profile]?.removeAll { $0.id == row.id }
                if !archive { $0.drafts.removeValue(forKey: LocalState.draftKey(profile: profile, session: row.id)) }
            }
            await loadSessions(profile: profile, query: selectedProfile == profile ? search : "")
        } catch {
            guard epoch == generation else { return }
            self.error = archive
                ? L10n.tr("归档会话失败：\(error.localizedDescription)", "Failed to archive session: \(error.localizedDescription)")
                : L10n.tr("删除会话失败：\(error.localizedDescription)", "Failed to delete session: \(error.localizedDescription)")
        }
    }
    private func route(_ frame: JSON) {
        let params = frame["params"]; let id = params["session_id"].string
        if frame["method"].string == "event", params["type"].string == "gateway.ready" {
            gatewayChangeEvents = params["payload"]["change_events"].bool
            inbox.setChangeEvents(gatewayChangeEvents)
            return
        }
        if (frame["method"].string == "event" && params["type"].string == "session.title") || frame["method"].string == "session.title" {
            handleSessionTitleEvent(params)
            return
        }
        if (frame["method"].string == "event" && params["type"].string == "sessions.changed") || frame["method"].string == "sessions.changed" {
            let profile = params["profile"].string.isEmpty ? params["payload"]["profile"].string : params["profile"].string
            inbox.sessionsChanged(profile: profile)
            sessionsChanged(profile: profile)
            return
        }
        if id.isEmpty {
            if !frame["id"].string.isEmpty { let client = client; Task { try? await client?.respond(id: frame["id"].string) } }
            return
        }
        guard let key = routes[id], let c = conversations[key] else {
            if earlyFrames.count < 100 && (earlyFrames[id]?.count ?? 0) < 1000 { earlyFrames[id, default: []].append(frame) }; return
        }
        if frame["_receivedOrdinal"].number <= c.receivedAfter {
            // Tool identities and terminal full text are idempotent. A snapshot is authoritative
            // for stream text/requests, but a tool event emitted during snapshot construction
            // can arrive before its response; retain these independent tool records.
            let type = params["type"].string
            if type == "tool.start" || type == "tool.complete" || (type == "message.complete" && (c.generating || frame["_receivedOrdinal"].number > c.historyReadAfter)) {
                applyEvent(type: type, payload: params["payload"], to: c)
            }
            return
        }
        if frame["method"].string == "event" {
            c.noteExecutionGeneration(params["execution_generation"].int ?? params["payload"]["execution_generation"].int)
            applyEvent(type: params["type"].string, payload: params["payload"], to: c)
        } else if frame["method"].string == "clarify" {
            guard let request = ClarifyRequest(frame) else {
                guard !c.inboxResult else { return }
                let requestID = frame["id"].string; let client = client
                Task { try? await client?.respond(id: requestID) }
                return
            }
            // A replayed frame for a request already on screen keeps the staged answer.
            if let index = c.clarifyRequests.firstIndex(where: { $0.id == request.id }) {
                guard c.clarifyRequests[index].questions != request.questions else { return }
                c.clarifyRequests[index] = request
            } else { c.clarifyRequests.append(request) }
            notifyPendingClarifications(in: c)
        } else if frame["method"].string == "secret" {
            guard let request = SecretRequest(frame) else {
                guard !c.inboxResult else { return }
                let requestID = frame["id"].string; let client = client
                Task { try? await client?.respond(id: requestID) }
                return
            }
            if let index = c.secretRequests.firstIndex(where: { $0.id == request.id }) {
                guard c.secretRequests[index] != request else { return }
                c.secretRequests[index] = request
            } else { c.secretRequests.append(request) }
        } else if frame["method"].string == "sudo" {
            guard let request = SudoRequest(frame) else {
                guard !c.inboxResult else { return }
                let requestID = frame["id"].string; let client = client
                Task { try? await client?.respond(id: requestID) }
                return
            }
            if let index = c.sudoRequests.firstIndex(where: { $0.id == request.id }) {
                guard c.sudoRequests[index] != request else { return }
                c.sudoRequests[index] = request
            } else { c.sudoRequests.append(request) }
        } else if !frame["id"].string.isEmpty, !c.inboxResult {
            let requestID = frame["id"].string; let client = client
            Task { try? await client?.respond(id: requestID) }
            c.error = L10n.tr("此客户端尚不支持服务请求：\(frame["method"].string)", "This client does not yet support server request: \(frame["method"].string)")
        }
    }
    func notifyPendingApprovals(in conversation: Conversation) {
        let profile = profiles.first { $0.name == conversation.key.profile }?.displayName ?? conversation.key.profile
        for approval in conversation.approvals {
            guard conversation.notifiedApprovalIDs.insert(approval.id).inserted else { continue }
            onApprovalRequested(conversation.key, profile, approval.params["description"].string)
        }
    }

    func applyEvent(type: String, payload: JSON, to conversation: Conversation) {
        let wasGenerating = conversation.generating
        let active = isAppActive()
        conversation.apply(type: type, payload: payload, visible: active && visibleConversationKey == conversation.key)
        if type == "clarify.request" { notifyPendingClarifications(in: conversation) }
        if type == "approval.request" {
            notifyPendingApprovals(in: conversation)
        }
        if type == "message.complete" {
            refreshSessionTitle(for: conversation.key)
        }
        guard type == "message.complete", wasGenerating, conversation.error == nil, !active else { return }
        let profile = profiles.first { $0.name == conversation.key.profile }?.displayName ?? conversation.key.profile
        onReplyCompleted(conversation.key, profile, payload["text"].string)
    }

    private func handleSessionTitleEvent(_ params: JSON) {
        let payload = params["payload"]
        let rawTitle = payload["title"].string.isEmpty ? params["title"].string : payload["title"].string
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }

        let envelopeID = params["session_id"].string
        let payloadID = payload["session_id"].string.isEmpty ? payload["stored_session_id"].string : payload["session_id"].string
        let explicitProfile = params["profile"].string.isEmpty ? payload["profile"].string : params["profile"].string

        if !envelopeID.isEmpty, let routed = routes[envelopeID] {
            let targetProfile = explicitProfile.isEmpty ? routed.profile : explicitProfile
            let targetStoredID = payloadID.isEmpty ? routed.storedID : payloadID
            applySessionTitle(title, for: targetStoredID, profile: targetProfile)
            return
        }

        let storedID = payloadID.isEmpty ? envelopeID : payloadID
        guard !storedID.isEmpty else { return }

        if !explicitProfile.isEmpty {
            applySessionTitle(title, for: storedID, profile: explicitProfile)
            return
        }

        var matchingProfiles: Set<String> = []
        for (profile, rows) in sessions where rows.contains(where: { $0.id == storedID }) {
            matchingProfiles.insert(profile)
        }
        if let pinnedByProfile = local.state(service).pinnedSessions {
            for (profile, rows) in pinnedByProfile where rows.contains(where: { $0.id == storedID }) {
                matchingProfiles.insert(profile)
            }
        }
        for key in conversations.keys where key.service == service && key.storedID == storedID {
            matchingProfiles.insert(key.profile)
        }
        for profile in matchingProfiles {
            applySessionTitle(title, for: storedID, profile: profile)
        }
    }

    private func applySessionTitle(_ title: String, for storedID: String, profile: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let index = sessions[profile]?.firstIndex(where: { $0.id == storedID }),
           sessions[profile]?[index].title != trimmed {
            sessions[profile]?[index].title = trimmed
        }
        if let index = local.state(service).pinnedSessions?[profile]?.firstIndex(where: { $0.id == storedID }),
           local.state(service).pinnedSessions?[profile]?[index].title != trimmed {
            local.update(service) {
                guard let idx = $0.pinnedSessions?[profile]?.firstIndex(where: { $0.id == storedID }),
                      $0.pinnedSessions?[profile]?[idx].title != trimmed else { return }
                $0.pinnedSessions?[profile]?[idx].title = trimmed
            }
        }
    }

    private func sessionsChanged(profile owner: String = "") {
        guard connected, !selectedProfile.isEmpty, owner.isEmpty || owner == selectedProfile else { return }
        if sessionChangeInFlight {
            sessionChangeFollowup = true
            return
        }
        guard sessionChangeTask == nil else { return }
        let epoch = generation
        let profile = selectedProfile
        sessionChangeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1000)) } catch { return }
            guard let self, !Task.isCancelled, self.generation == epoch, self.connected, self.selectedProfile == profile else { return }
            self.sessionChangeTask = nil
            await self.refreshSessionsSilently(profile: profile, epoch: epoch)
        }
    }

    private func refreshSessionsSilently(profile: String, epoch: UUID) async {
        guard let client, connected, generation == epoch, selectedProfile == profile else { return }
        if sessionChangeInFlight {
            sessionChangeFollowup = true
            return
        }
        sessionChangeInFlight = true
        defer { if generation == epoch { sessionChangeInFlight = false } }
        repeat {
            sessionChangeFollowup = false
            guard searchTask == nil else { return }
            let query = search
            let startingRevision = listRevision[profile]
            let path = query.isEmpty ? "/api/sessions" : "/api/sessions/search"
            guard let result = try? await client.rest(path, query: [
                URLQueryItem(name: "profile", value: profile),
                URLQueryItem(name: "limit", value: "40"),
                URLQueryItem(name: "offset", value: "0"),
                URLQueryItem(name: "order", value: "recent"),
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "exclude_sources", value: "cron")
            ]) else {
                guard generation == epoch, connected, selectedProfile == profile, !Task.isCancelled else { return }
                continue
            }
            guard !Task.isCancelled, generation == epoch, connected, selectedProfile == profile else { return }
            guard search == query, listRevision[profile] == startingRevision else { continue }
            let rawRows = result[query.isEmpty ? "sessions" : "results"].array
            let existing = sessions[profile] ?? []
            let rows = Self.sessionSummaries(from: rawRows, preserving: existing)
            let merged: [SessionSummary]
            if query.isEmpty {
                let mutatingIDs = Set(sessionMutations.filter { $0.profile == profile && $0.service == service }.map(\.storedID))
                let filteredRows = rows.filter { !mutatingIDs.contains($0.id) }
                let open = existing.filter { row in
                    !mutatingIDs.contains(row.id)
                    && conversations.values.contains { $0.key.profile == profile && $0.key.storedID == row.id && ($0.generating || $0.messages.isEmpty) }
                    && !filteredRows.contains(where: { $0.id == row.id })
                }
                let head = open + filteredRows
                let headIDs = Set(head.map(\.id))
                let archivedIDs = Set(rawRows.filter { $0["archived"].bool }.map { $0["id"].string })
                let preservedTail = existing.count > 40
                    ? Array(existing.dropFirst(40)).filter { !headIDs.contains($0.id) && !archivedIDs.contains($0.id) && !mutatingIDs.contains($0.id) }
                    : []
                merged = head + preservedTail
                if preservedTail.isEmpty {
                    listHasMore[profile] = rawRows.count == 40
                }
            } else {
                merged = rows
            }
            if sessions[profile] != merged {
                sessions[profile] = merged
            }
            updatePinnedSessions(profile: profile, rawRows: rawRows, rows: rows)
        } while sessionChangeFollowup && generation == epoch && connected && selectedProfile == profile && !Task.isCancelled
    }

    private func refreshSessionTitle(for key: ConversationKey, delays: [Int] = [1, 4, 10, 15]) {
        titleRefreshTasks[key]?.cancel()
        let epoch = generation
        titleRefreshTasks[key] = Task { [weak self] in
            // The service may generate the title asynchronously during or after the reply.
            for delay in delays {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, self.generation == epoch, self.connected, let client = self.client else { return }
                guard let result = try? await client.rest("/api/sessions", query: [
                    URLQueryItem(name: "profile", value: key.profile),
                    URLQueryItem(name: "limit", value: "40"),
                    URLQueryItem(name: "offset", value: "0"),
                    URLQueryItem(name: "order", value: "recent"),
                    URLQueryItem(name: "exclude_sources", value: "cron")
                ]), !Task.isCancelled, self.generation == epoch,
                      let row = result["sessions"].array.first(where: { $0["id"].string == key.storedID && !$0["archived"].bool }),
                      !row["title"].string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                self.applySessionTitle(row["title"].string, for: key.storedID, profile: key.profile)
            }
            self?.titleRefreshTasks[key] = nil
        }
    }
}
