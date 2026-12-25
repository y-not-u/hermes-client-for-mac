import AppKit
import SwiftUI
import XCTest
import Security
@testable import HermesMac

private final class StartupOfflineProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var remainingFailures = 0
    static func failNextRequest() {
        lock.lock(); defer { lock.unlock() }
        remainingFailures = 1
    }
    override class func canInit(with request: URLRequest) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return remainingFailures > 0 && request.url?.path == "/api/status"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.remainingFailures -= 1; Self.lock.unlock()
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

@MainActor final class IntegrationTests: XCTestCase {
    private var address: String { ProcessInfo.processInfo.environment["HERMES_TEST_SERVER"] ?? "" }
    private func fixture(_ body: [String: JSON]) async throws -> JSON {
        var request = URLRequest(url: try XCTUnwrap(URL(string: address + "/__test")))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(JSON.object(body))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(JSON.self, from: data)
    }
    private func prepare(isAppActive: @escaping @MainActor () -> Bool = { NSApp?.isActive ?? true },
                         onClarifyRequested: @escaping @MainActor (String) -> Void = { _ in },
                         onApprovalRequested: @escaping @MainActor (ConversationKey, String, String) -> Void = { _, _, _ in }) async throws -> (AppStore, HermesClient, UserDefaults, String) {
        guard !address.isEmpty else { throw XCTSkip("Run script/test.sh to enable real URLSession protocol integration tests") }
        _ = try await fixture(["action": .string("reset")])
        let name = "HermesMacTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let local = LocalState(defaults: defaults)
        local.address = address
        let client = try HermesClient(address: address, credentials: Credentials(sessionToken: "fixture-token"))
        let store = AppStore(local: local, makeClient: { requested in
            if requested == client.service { return client }
            return try HermesClient(address: requested, credentials: Credentials(sessionToken: "fixture-token"))
        }, isAppActive: isAppActive, onClarifyRequested: onClarifyRequested, onApprovalRequested: onApprovalRequested)
        await store.connect()
        XCTAssertTrue(store.connected, store.error ?? "failed connection")
        return (store, client, defaults, name)
    }
    private func eventually(timeout: Double = 6, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(predicate(), "Timed out waiting for protocol state")
    }
    private func emit(_ stored: String, type: String, text: String = "") async throws {
        _ = try await fixture(["action": .string("emit"), "stored_id": .string(stored), "frame": .object([
            "method": .string("event"), "params": .object(["type": .string(type), "payload": .object(["text": .string(text)])])
        ])])
    }

    private func inboxItem(_ id: String, running: Bool = false) -> JSON {
        .object(["session_id": .string(id), "job_id": .string("job"), "job_name": .string("Scheduled research"),
                 "preview": .string("**Result**"), "delivered_at": .number(123), "unread": .bool(true), "running": .bool(running)])
    }

    func testInboxNavigationPreservesDraftHiddenUnreadAndReconnectDestination() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "chat"; await store.send()
        let chat = try XCTUnwrap(store.current)
        store.draft = "preserved draft"
        _ = try await fixture(["action": .string("configure"), "inbox_items": .object(["a": .array([inboxItem("cron-finished")])])])
        await store.inbox.refresh(); await store.showInbox()
        await store.openInboxItem("cron-finished")
        XCTAssertEqual(store.selectedSession, chat.key.storedID)
        XCTAssertEqual(store.current?.messages.last?.text, "**Result**")
        XCTAssertFalse(store.canSend)
        try await emit(chat.key.storedID, type: "message.complete", text: "hidden reply")
        try await eventually { chat.unread }
        await store.connect()
        XCTAssertTrue(store.destination == .inbox)
        XCTAssertEqual(store.inboxSelection, "cron-finished")
        XCTAssertNotNil(store.current?.runtimeID, "reconnection must restore the selected inbox viewer")
        let report = try await fixture(["action": .string("stats")])
        XCTAssertFalse(report["responses"].array.contains { $0["id"].string == "inbox-unknown" })
        let resumes = report["requests"].array.filter { $0["method"].string == "session.resume" && $0["params"]["session_id"].string == "cron-finished" }
        XCTAssertEqual(resumes.count, 2, "the inbox detail must resume again after reconnecting")
        XCTAssertTrue(resumes.allSatisfy { $0["params"]["omit_messages"].bool })
        await store.selectProfile("a")
        XCTAssertTrue(store.destination == .chat)
        XCTAssertEqual(store.selectedSession, chat.key.storedID)
        XCTAssertEqual(store.draft, "preserved draft")
        await store.showInbox(); await store.openInboxItem("cron-finished"); await store.continueInboxItem()
        XCTAssertTrue(store.destination == .chat)
        XCTAssertEqual(store.selectedSession, "cron-finished")
        XCTAssertFalse(store.current?.inboxResult == true)
        let continued = try XCTUnwrap(store.current)
        try await emit(continued.key.storedID, type: "message.start")
        try await eventually { continued.generating }
        await store.showInbox(); await store.openInboxItem(continued.key.storedID)
        XCTAssertTrue(continued.inboxResult)
        // The mock resume snapshot is idle; model another streaming event after attachment.
        try await emit(continued.key.storedID, type: "message.start")
        try await eventually { continued.generating }
        await store.selectProfile("a")
        XCTAssertTrue(continued.generating)
        XCTAssertFalse(continued.inboxResult, "returning a continued session to chat must restore its controls even during generation")
        store.draft = "follow up"
        XCTAssertTrue(store.canSend)
    }

    func testOpeningInboxRefreshesWithoutWaitingForChangeEvents() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(store.inbox.items.isEmpty)
        _ = try await fixture(["action": .string("configure"), "inbox_items": .object(["a": .array([inboxItem("new-unread")])])])
        // No global event or separate list request: entry navigation must fetch itself.
        await store.showInbox()
        XCTAssertTrue(store.destination == .inbox)
        XCTAssertEqual(store.inbox.items.first?.id, "new-unread")
        XCTAssertEqual(store.inbox.unreadCount, 1)
    }

    func testInboxRunningIsReadOnlyAndGlobalEventRefreshes() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "inbox_items": .object(["a": .array([inboxItem("cron-running", running: true)])])])
        _ = try await fixture(["action": .string("global_event")])
        try await eventually { store.inbox.items.first?.id == "cron-running" }
        await store.showInbox(); await store.openInboxItem("cron-running")
        let c = try XCTUnwrap(store.current)
        await store.continueInboxItem(); await store.interrupt(conversation: c)
        store.draft = "must not submit"; await store.send()
        XCTAssertTrue(store.destination == .inbox); XCTAssertFalse(store.canSwitchModel)
        let report = try await fixture(["action": .string("stats")])
        XCTAssertFalse(report["requests"].array.contains { ["prompt.submit", "session.interrupt", "config.set"].contains($0["method"].string) })
        await store.connect(address: "http://localhost:" + String(try XCTUnwrap(URL(string: address)?.port)))
        XCTAssertTrue(store.destination == .chat)
        XCTAssertNil(store.inboxSelection)
    }

    func testInboxEntryClosesComputerAndReleasesControlWithoutStoppingDesktop() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.botScreen.open(); await store.botScreen.start(); await store.botScreen.takeOver()
        XCTAssertTrue(store.botScreen.hasControl)
        await store.showInbox()
        XCTAssertFalse(store.botScreen.isOpen); XCTAssertNil(store.botScreen.viewer)
        XCTAssertFalse(store.botScreen.hasControl)
        let report = try await fixture(["action": .string("inspect")])
        XCTAssertEqual(report["display_states"]["a"]["lease"]["holder"].string, "agent")
        XCTAssertTrue(report["display_states"]["a"]["running"].bool)
    }

    func testInboxEntryInvalidatesPendingCreateAndNegotiatesGUISource() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "create_sources": .array([.string("gui"), .string("cli")]), "create_delay": .number(0.3)])
        await store.connect()
        XCTAssertEqual(client.createSource, "gui")
        store.draft = "pending create"
        let sending = Task { await store.send() }
        try await Task.sleep(for: .milliseconds(100))
        await store.showInbox(); await sending.value
        XCTAssertTrue(store.destination == .inbox); XCTAssertNil(store.selectedSession)
        let report = try await fixture(["action": .string("stats")])
        XCTAssertEqual(report["requests"].array.first { $0["method"].string == "session.create" }?["params"]["source"], .string("gui"))
    }

    func testCompletedReplyRefreshesSessionTitle() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "temporary title"; await store.send()
        let conversation = try XCTUnwrap(store.current)
        let id = conversation.key.storedID
        XCTAssertEqual(store.sessions[conversation.key.profile]?.first(where: { $0.id == id })?.title, "temporary title")
        try await emit(id, type: "message.complete", text: "done")
        // The fixture returns the session ID as the server title.
        try await eventually { store.sessions[conversation.key.profile]?.first(where: { $0.id == id })?.title == id }
    }

    func testSessionTitleEventUpdatesVisibleAndPinnedTitleImmediately() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "temporary prompt title"; await store.send()
        let conversation = try XCTUnwrap(store.current)
        let id = conversation.key.storedID
        let profile = conversation.key.profile
        let row = try XCTUnwrap(store.sessions[profile]?.first(where: { $0.id == id }))
        store.toggleSessionPin(row, profile: profile)
        XCTAssertTrue(conversation.generating)

        // Stage 1 / stored-ID push (`session.title` with stored key in payload).
        _ = try await fixture([
            "action": .string("global_event"),
            "type": .string("session.title"),
            "session_id": .string(""),
            "payload": .object(["session_id": .string(id), "title": .string("阶段一标题")])
        ])
        try await eventually(timeout: 1.5) {
            store.sessions[profile]?.first(where: { $0.id == id })?.title == "阶段一标题"
                && store.local.state(store.service).pinnedSessions?[profile]?.first(where: { $0.id == id })?.title == "阶段一标题"
        }

        // Stage 2 / runtime-routed push (`session.title` with runtime session_id).
        _ = try await fixture([
            "action": .string("emit"),
            "stored_id": .string(id),
            "frame": .object([
                "method": .string("event"),
                "params": .object([
                    "type": .string("session.title"),
                    "payload": .object(["session_id": .string(id), "title": .string("总结后的标题")])
                ])
            ])
        ])
        try await eventually(timeout: 1.5) {
            store.sessions[profile]?.first(where: { $0.id == id })?.title == "总结后的标题"
                && store.displayedSessions(profile: profile).first(where: { $0.id == id })?.title == "总结后的标题"
        }
    }

    func testSessionsChangedSilentlyRefreshesChatTitlesAndPreservesEmptyServerTitle() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "代理平台 fs.vatery.com 后台是什么"; await store.send()
        let conversation = try XCTUnwrap(store.current)
        let id = conversation.key.storedID
        let profile = conversation.key.profile

        // While the server DB still has an empty title, sessions.changed must not regress to "Untitled Session".
        _ = try await fixture(["action": .string("set_title"), "stored_id": .string(id), "title": .string("")])
        let beforeReads = try await fixture(["action": .string("stats")])["session_reads"].array.count
        _ = try await fixture(["action": .string("global_event"), "type": .string("sessions.changed")])
        let deadline = Date().addingTimeInterval(3)
        var readCompleted = false
        while !readCompleted, Date() < deadline {
            let stats = try await fixture(["action": .string("stats")])
            readCompleted = stats["session_reads"].array.count > beforeReads
            if !readCompleted { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertTrue(readCompleted)
        XCTAssertEqual(store.sessions[profile]?.first(where: { $0.id == id })?.title, "代理平台 fs.vatery.com 后台是什么")
        XCTAssertFalse(store.listLoading)

        // Once auto-title writes the summarized title, sessions.changed refreshes it while still generating.
        _ = try await fixture(["action": .string("set_title"), "stored_id": .string(id), "title": .string("查询代理平台后台")])
        for _ in 0..<5 {
            _ = try await fixture(["action": .string("global_event"), "type": .string("sessions.changed")])
        }
        try await eventually(timeout: 3) {
            store.sessions[profile]?.first(where: { $0.id == id })?.title == "查询代理平台后台"
        }
        XCTAssertTrue(conversation.generating)
    }

    func testInitialTurnRefreshesSummarizedTitleWhileGeneratingAndAfterModelSwitch() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.loadModels()
        await store.switchModel(ModelChoice(provider: "fixture", model: "new-model"))
        let createdID = try XCTUnwrap(store.selectedSession)
        let profile = store.selectedProfile
        XCTAssertEqual(store.sessions[profile]?.first(where: { $0.id == createdID })?.title, L10n.tr("新会话", "New Session"))

        _ = try await fixture(["action": .string("set_title"), "stored_id": .string(createdID), "title": .string("检查代理后台")])
        store.draft = "check proxy panel"; await store.send()
        XCTAssertEqual(store.sessions[profile]?.first(where: { $0.id == createdID })?.title, "check proxy panel")
        // Even without message.complete or sessions.changed, initial-turn polling fetches the summarized title.
        try await eventually(timeout: 4) {
            store.sessions[profile]?.first(where: { $0.id == createdID })?.title == "检查代理后台"
        }
    }

    func testResumeAppliesSnapshotTitle() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "first message"; await store.send()
        let conversation = try XCTUnwrap(store.current)
        let id = conversation.key.storedID
        let profile = conversation.key.profile
        try await emit(id, type: "message.complete", text: "done")
        _ = try await fixture(["action": .string("set_title"), "stored_id": .string(id), "title": .string("恢复快照总结标题")])
        await store.retryResume()
        XCTAssertEqual(store.sessions[profile]?.first(where: { $0.id == id })?.title, "恢复快照总结标题")
    }

    func testConnectedClientAndStoreReleaseWithoutExplicitDisconnect() async throws {
        guard !address.isEmpty else { throw XCTSkip("Run script/test.sh") }
        _ = try await fixture(["action": .string("reset")])
        let name = "HermesRelease-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let local = LocalState(defaults: defaults); local.address = address
        weak var weakClient: HermesClient?
        var store: AppStore? = AppStore(local: local, makeClient: { address in
            let client = try HermesClient(address: address, credentials: Credentials(sessionToken: "fixture-token"))
            weakClient = client
            return client
        })
        weak var weakStore = store
        await store?.connect()
        XCTAssertTrue(store?.connected == true)
        XCTAssertNotNil(weakClient)
        store = nil
        try await eventually { weakStore == nil && weakClient == nil }
    }

    func testCancelledRequestFinishesBeforeServerRespondsAndConnectionRemainsUsable() async throws {
        let (_, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "create_delay": .number(1)])
        let request = Task { try await client.request("session.create", ["profile": .string("a")]) }
        // Wait for registration and sending, then cancel while its response is delayed.
        let deadline = Date().addingTimeInterval(3)
        var sent = false
        while !sent, Date() < deadline {
            let report = try await fixture(["action": .string("inspect")])
            sent = report["requests"].array.contains { $0["method"].string == "session.create" }
            if !sent { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(sent)
        let cancelledAt = Date()
        request.cancel()
        do { _ = try await request.value; XCTFail("Cancelled RPC should throw") }
        catch is CancellationError {}
        catch { XCTFail("Unexpected cancellation error: \(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 0.5)
        // Allow the late response through; it must not resume the continuation twice.
        try await Task.sleep(for: .milliseconds(1100))
        _ = try await client.request("client.capabilities")
        XCTAssertTrue(client.isConnected)
    }

    func testConversationCacheEvictsLeastRecentAndReloadsHistory() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        var ids: [String] = []
        for _ in 0..<20 {
            let snapshot = try await client.request("session.create", ["profile": .string("a")])
            let id = snapshot["stored_session_id"].string
            ids.append(id); await store.openSession(id)
        }
        await store.openSession(ids[0])
        let first = try XCTUnwrap(store.current)
        weak var evicted = store.conversations[ConversationKey(service: store.service, profile: "a", storedID: ids[1])]
        let extra = try await client.request("session.create", ["profile": .string("a")])["stored_session_id"].string
        await store.openSession(extra)
        XCTAssertEqual(store.conversations.count, 20)
        XCTAssertTrue(store.conversations[first.key] === first)
        XCTAssertNil(evicted)
        await store.openSession(ids[1])
        XCTAssertEqual(store.current?.key.storedID, ids[1])
        XCTAssertNotNil(store.current?.runtimeID)
        XCTAssertEqual(store.conversations.count, 20)
    }

    func testModelSwitchRejectsLiteralShellQuotesLikeHermes() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.loadModels()
        await store.switchModel(ModelChoice(provider: "fixture", model: "new-model"))
        let runtime = try XCTUnwrap(store.current?.runtimeID)
        do {
            _ = try await client.request("config.set", ["profile": .string("a"), "session_id": .string(runtime),
                "key": .string("model"), "value": .string("'new-model' --provider 'other' --session")])
            XCTFail("Hermes must treat quotes as part of the provider name")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Unknown provider"))
        }
        await store.loadModels()
        XCTAssertEqual(store.modelCatalog?.provider, "fixture")
        await store.switchModel(ModelChoice(provider: "other", model: "new-model"))
        XCTAssertEqual(store.modelCatalog?.provider, "other")
    }

    func testModelPickerCreatesSessionPreservingDraftAndSwitchesBeforeSending() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.loadModels()
        XCTAssertEqual(store.modelCatalog?.model, "default-a")
        store.draft = "keep my draft"
        await store.switchModel(ModelChoice(provider: "other", model: "new-model"))
        let c = try XCTUnwrap(store.current)
        XCTAssertTrue(c.messages.isEmpty)
        XCTAssertEqual(store.draft, "keep my draft")
        XCTAssertEqual(store.modelCatalog?.model, "new-model")
        XCTAssertEqual(store.modelCatalog?.provider, "other")
        let report = try await fixture(["action": .string("inspect")])
        let requests = report["requests"].array
        XCTAssertEqual(requests.filter { $0["method"].string == "session.create" }.count, 1)
        XCTAssertFalse(requests.contains { $0["method"].string == "prompt.submit" })
        let mutation = try XCTUnwrap(requests.first { $0["method"].string == "config.set" })
        XCTAssertEqual(mutation["params"]["session_id"].string, c.runtimeID)
        XCTAssertEqual(mutation["params"]["value"].string, "new-model --provider other --session")
        await store.send()
        XCTAssertTrue(c.generating)
        XCTAssertFalse(store.canSwitchModel)
        store.newSession()
        XCTAssertTrue(store.canSwitchModel)
        await store.loadModels()
        await store.switchModel(ModelChoice(provider: "other", model: "new-model"))
        let second = try XCTUnwrap(store.current)
        XCTAssertNotEqual(second.key, c.key)
        XCTAssertEqual(store.modelCatalog?.model, "new-model")
        await store.selectProfile("b"); await store.loadModels()
        XCTAssertEqual(store.modelCatalog?.model, "default-b")
        await store.selectProfile("a"); await store.loadModels()
        XCTAssertEqual(store.modelCatalog?.model, "new-model")
    }

    func testModelSwitchConfirmationAndFailureKeepCurrentSelection() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.loadModels()
        _ = try await fixture(["action": .string("configure"), "model_confirm": .bool(true)])
        let choice = ModelChoice(provider: "fixture", model: "new-model")
        store.draft = "draft survives"
        await store.switchModel(choice)
        XCTAssertEqual(store.modelCatalog?.model, "default-a")
        let confirmation = try XCTUnwrap(store.modelConfirmation)
        store.modelConfirmation = nil
        await store.switchModel(choice, confirmation: confirmation)
        XCTAssertEqual(store.modelCatalog?.model, "new-model")
        _ = try await fixture(["action": .string("configure"), "model_error": .bool(true)])
        await store.switchModel(ModelChoice(provider: "fixture", model: "default-a"))
        XCTAssertEqual(store.modelCatalog?.model, "new-model")
        XCTAssertEqual(store.draft, "draft survives")
        XCTAssertNotNil(store.modelErrors[store.modelContext])
    }

    func testModelSwitchDoesNotPublishIntoAnotherProfileOrAllowConcurrentSend() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.loadModels()
        store.draft = "draft"
        await store.switchModel(ModelChoice(provider: "fixture", model: "new-model"))
        _ = try await fixture(["action": .string("configure"), "model_delay": .number(0.3)])
        let switching = Task { await store.switchModel(ModelChoice(provider: "fixture", model: "default-a")) }
        try await eventually { store.modelSwitching.contains("a") }
        XCTAssertFalse(store.canSend)
        await store.selectProfile("b"); await store.loadModels()
        await switching.value
        XCTAssertEqual(store.selectedProfile, "b")
        XCTAssertEqual(store.modelCatalog?.model, "default-b")
        await store.selectProfile("a"); await store.loadModels()
        XCTAssertEqual(store.modelCatalog?.model, "default-a")
    }

    func testArchiveRemovesCurrentSessionAndPreservesDraft() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "archive me"; await store.send()
        let c = try XCTUnwrap(store.current)
        let row = try XCTUnwrap(store.sessions["a"]?.first { $0.id == c.key.storedID })
        XCTAssertFalse(store.canRemoveSession(row.id, profile: "a"))
        try await emit(row.id, type: "message.complete", text: "done")
        try await eventually { !c.generating }
        store.draft = "saved draft"
        await store.removeSession(row, archive: true, profile: "a", service: client.service)
        XCTAssertNil(store.selectedSession)
        XCTAssertNil(store.conversations[c.key])
        XCTAssertNil(store.local.state(client.service).lastSession["a"])
        XCTAssertEqual(store.local.state(client.service).drafts[LocalState.draftKey(profile: "a", session: row.id)], "saved draft")
        await store.loadSessions(profile: "a", query: row.id)
        XCTAssertFalse(store.sessions["a", default: []].contains { $0.id == row.id })
        let stats = try await fixture(["action": .string("stats")])
        let write = try XCTUnwrap(stats["session_writes"].array.last)
        XCTAssertEqual(write["method"].string, "PATCH")
        XCTAssertEqual(write["profile"].string, "a")
        XCTAssertTrue(write["body"]["archived"].bool)
        XCTAssertNotNil(UUID(uuidString: write["body"]["request_id"].string))
        XCTAssertEqual(write["body"]["expected_revision"].number, 7)
        XCTAssertEqual(write["body"]["expected_generation"].number, 3)
    }

    func testDeleteUsesOriginalProfileAndClearsOnlyItsDraft() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        let row = SessionSummary(id: "same-id", title: "delete me")
        _ = try await fixture(["action": .string("configure"), "session_rows": .array([
            .object(["id": .string(row.id), "title": .string(row.title), "profile": .string("a")]),
            .object(["id": .string(row.id), "title": .string(row.title), "profile": .string("b")])
        ])])
        await store.loadSessions(profile: "a")
        store.local.update(client.service) {
            $0.lastSession["a"] = row.id
            $0.drafts[LocalState.draftKey(profile: "a", session: row.id)] = "remove"
            $0.drafts[LocalState.draftKey(profile: "b", session: row.id)] = "keep"
        }
        await store.selectProfile("b")
        store.draft = "current draft"
        await store.removeSession(row, archive: false, profile: "a", service: client.service)
        XCTAssertEqual(store.selectedProfile, "b")
        XCTAssertEqual(store.draft, "current draft")
        XCTAssertFalse(store.sessions["a", default: []].contains { $0.id == row.id })
        XCTAssertTrue(store.sessions["b", default: []].contains { $0.id == row.id })
        XCTAssertNil(store.local.state(client.service).drafts[LocalState.draftKey(profile: "a", session: row.id)])
        XCTAssertEqual(store.local.state(client.service).drafts[LocalState.draftKey(profile: "b", session: row.id)], "keep")
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["session_writes"].array.last?["method"].string, "DELETE")
        XCTAssertEqual(stats["session_writes"].array.last?["profile"].string, "a")
        let query = try XCTUnwrap(stats["session_writes"].array.last)["query"]
        XCTAssertEqual(query["expected_revision"].string, "7")
        XCTAssertEqual(query["expected_generation"].string, "3")
        XCTAssertNotNil(UUID(uuidString: query["request_id"].string))
    }

    func testSessionEditsSupportLegacySnapshotRoute() async throws {
        let (_, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        for status in [404, 405] {
            _ = try await fixture(["action": .string("configure"), "snapshot_status": .number(Double(status))])
            try await client.mutateSession("cli-readonly", profile: "a", changes: ["title": .string("renamed")])
            try await client.mutateSession("cli-readonly", profile: "a")
        }
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["session_writes"].array.count, 4)
        XCTAssertTrue(stats["session_writes"].array.allSatisfy { $0["body"]["request_id"] == .null && $0["query"]["request_id"] == .null })
    }

    func testSnapshotFailureNeverSendsSessionEdit() async throws {
        let (_, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        for status in [403, 409, 503, 200] {
            _ = try await fixture(["action": .string("configure"), "snapshot_status": .number(Double(status)), "snapshot_invalid": .bool(true)])
            do {
                try await client.mutateSession("cli-readonly", profile: "a", changes: ["archived": .bool(true)])
                XCTFail("Invalid or failed snapshots must stop the write")
            } catch {}
        }
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertTrue(stats["session_writes"].array.isEmpty)
    }

    func testRevisionConflictPreservesSessionAndDoesNotRetry() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.openSession("cli-readonly")
        let row = try XCTUnwrap(store.sessions["a"]?.first { $0.id == "cli-readonly" })
        _ = try await fixture(["action": .string("configure"), "mutation_conflict": .bool(true)])
        await store.removeSession(row, archive: true, profile: "a", service: client.service)
        XCTAssertEqual(store.selectedSession, row.id)
        XCTAssertTrue(store.sessions["a", default: []].contains { $0.id == row.id })
        XCTAssertTrue(store.error?.contains(L10n.tr("刷新后重试", "Refresh and try again")) == true)
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["session_writes"].array.count, 1)
    }

    func testRenameSendsMutationIdentity() async throws {
        let (_, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        try await client.mutateSession("cli-readonly", profile: "b", changes: ["title": .string("new title")])
        let stats = try await fixture(["action": .string("stats")])
        let body = try XCTUnwrap(stats["session_writes"].array.last)["body"]
        XCTAssertEqual(body["title"].string, "new title")
        XCTAssertEqual(body["profile"].string, "b")
        XCTAssertEqual(body["expected_revision"].number, 7)
        XCTAssertEqual(body["expected_generation"].number, 3)
        XCTAssertNotNil(UUID(uuidString: body["request_id"].string))
    }

    func testFailedSessionRemovalPreservesListAndSelection() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.openSession("cli-readonly")
        store.draft = "keep draft"
        let row = try XCTUnwrap(store.sessions["a"]?.first { $0.id == "cli-readonly" })
        await store.removeSession(row, archive: false, profile: "a", service: "http://other-service")
        var stats = try await fixture(["action": .string("stats")])
        XCTAssertTrue(stats["session_writes"].array.isEmpty)
        _ = try await fixture(["action": .string("configure"), "session_write_error": .bool(true)])
        for archive in [true, false] {
            await store.removeSession(row, archive: archive, profile: "a", service: client.service)
            XCTAssertEqual(store.selectedSession, row.id)
            XCTAssertEqual(store.draft, "keep draft")
            XCTAssertTrue(store.sessions["a", default: []].contains { $0.id == row.id })
            XCTAssertNotNil(store.error)
            XCTAssertTrue(store.canRemoveSession(row.id, profile: "a"))
        }
        stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["session_writes"].array.count, 2)
        _ = try await fixture(["action": .string("configure"), "session_write_error": .bool(false)])
        await store.removeSession(row, archive: true, profile: "a", service: client.service)
        XCTAssertNil(store.error)
        stats = try await fixture(["action": .string("stats")])
        XCTAssertTrue(stats["session_writes"].array.last?["body"]["archived"].bool == true)
    }

    func testSupplementKeepsStreamingWithoutRedirectingActiveRequest() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        let original = "original\n\nsecond paragraph"
        store.draft = " \n\(original)\n\t"; await store.send()
        XCTAssertEqual(store.draft, "")
        let c = try XCTUnwrap(store.current)
        try await emit(c.key.storedID, type: "message.delta", text: "partial before")
        try await eventually { c.messages.last?.text == "partial before" }
        store.draft = "\nchange direction\n\n"
        XCTAssertTrue(store.canSend)
        await store.send()
        XCTAssertTrue(c.generating)
        XCTAssertEqual(store.draft, "")
        XCTAssertEqual(c.messages.last?.deliveryStatus, DeliveryStatus.steerSubmitted.localizedTitle)
        try await emit(c.key.storedID, type: "message.delta", text: " continued")
        try await eventually { c.messages.first { $0.role == "assistant" }?.text == "partial before continued" }
        XCTAssertTrue(c.generating)
        try await emit(c.key.storedID, type: "message.complete", text: "corrected answer")
        try await eventually { !c.generating }
        XCTAssertEqual(c.messages.map(\.text), [original, "corrected answer", "change direction"])
        let stats = try await fixture(["action": .string("stats")])
        let prompts = stats["requests"].array.filter { $0["method"].string == "prompt.submit" }
        XCTAssertEqual(prompts.map { $0["params"]["text"].string }, [original])
        XCTAssertEqual(stats["requests"].array.last?["method"].string, "session.steer")
        XCTAssertEqual(stats["requests"].array.last?["params"]["text"].string, "change direction")
        XCTAssertFalse(stats["requests"].array.contains { ["session.redirect", "session.interrupt"].contains($0["method"].string) })
    }

    func testSupplementPreservesDeltasWhileAcknowledgementIsPending() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "original"; await store.send()
        let c = try XCTUnwrap(store.current)
        try await emit(c.key.storedID, type: "message.delta", text: "partial")
        try await eventually { c.messages.last?.text == "partial" }
        _ = try await fixture(["action": .string("configure"), "correction_delay": .number(0.3)])
        store.draft = "first supplement"
        let sending = Task { await store.send() }
        try await eventually { c.messages.last?.deliveryStatus == DeliveryStatus.submitting.localizedTitle }
        try await emit(c.key.storedID, type: "message.delta", text: " while submitting")
        try await eventually { c.messages.first { $0.role == "assistant" }?.text == "partial while submitting" }
        await sending.value
        store.draft = "second supplement"; await store.send()
        try await emit(c.key.storedID, type: "message.delta", text: " after supplements")
        try await eventually { c.messages.first { $0.role == "assistant" }?.text == "partial while submitting after supplements" }
        XCTAssertEqual(c.messages.filter { $0.role == "assistant" }.count, 1)
        XCTAssertTrue(c.generating)
        try await emit(c.key.storedID, type: "message.complete", text: "completed answer")
        try await eventually { !c.generating }
        XCTAssertEqual(c.messages.map(\.text), ["original", "completed answer", "first supplement", "second supplement"])
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "session.steer" }.count, 2)
        XCTAssertFalse(stats["requests"].array.contains { $0["method"].string == "session.redirect" })
    }

    func testUnsupportedSteerFallsBackToQueuedPrompt() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "original"; await store.send()
        _ = try await fixture(["action": .string("configure"), "correction_error": .number(4010)])
        store.draft = "guidance"; await store.send()
        XCTAssertEqual(store.current?.messages.last?.deliveryStatus, DeliveryStatus.queuedNextTurn.localizedTitle)
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.suffix(2).map { $0["method"].string }, ["session.steer", "prompt.submit"])
        XCTAssertFalse(store.current?.uncertain == true)
    }

    func testQueueKeepsActiveReplyAndForcesBackendQueue() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "original"; await store.send()
        let c = try XCTUnwrap(store.current)
        try await emit(c.key.storedID, type: "message.delta", text: "partial")
        try await eventually { c.messages.last?.text == "partial" }
        store.draft = "\nnext turn\n"; await store.send(queue: true)
        try await emit(c.key.storedID, type: "message.complete", text: "original answer")
        try await eventually { !c.generating }
        XCTAssertEqual(c.messages.map(\.text), ["original", "original answer", "next turn"])
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.last?["params"]["queued"], .bool(true))
        XCTAssertEqual(stats["requests"].array.last?["params"]["text"].string, "next turn")
        XCTAssertFalse(stats["requests"].array.contains { $0["method"].string == "session.redirect" })
    }

    func testCorrectionAtCompletionBecomesSingleNextTurn() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "original"; await store.send()
        _ = try await fixture(["action": .string("configure"), "complete_on_correction": .bool(true)])
        store.draft = "follow up"; await store.send()
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "prompt.submit" }.count, 2)
        XCTAssertEqual(store.current?.messages.filter { $0.text == "follow up" }.count, 1)
        XCTAssertEqual(store.current?.messages.first { $0.text == "follow up" }?.deliveryStatus, DeliveryStatus.submittedNextTurn.localizedTitle)
    }

    func testCorrectionRefusalRestoresDraftWithoutRetry() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "original"; await store.send()
        _ = try await fixture(["action": .string("configure"), "correction_error": .number(4004)])
        let originalDraft = "\nretry manually\n"
        store.draft = originalDraft; await store.send()
        XCTAssertEqual(store.draft, originalDraft)
        XCTAssertEqual(store.current?.messages.last?.text, "retry manually")
        XCTAssertEqual(store.current?.messages.last?.deliveryStatus, DeliveryStatus.failed.localizedTitle)
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.last?["method"].string, "session.steer")
    }

    func testCorrectionDisconnectDoesNotResubmit() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "original"; await store.send()
        let c = try XCTUnwrap(store.current)
        _ = try await fixture(["action": .string("configure"), "drop_on_correction": .bool(true)])
        store.draft = "unknown"; await store.send()
        XCTAssertTrue(c.uncertain)
        XCTAssertEqual(c.messages.last?.deliveryStatus, DeliveryStatus.unknown.localizedTitle)
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "prompt.submit" }.count, 1)
        XCTAssertFalse(stats["requests"].array.contains { $0["method"].string == "session.redirect" })
    }

    func testCorrectionStaysWithOriginalConversationAfterNavigation() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "original"; await store.send()
        let c = try XCTUnwrap(store.current)
        _ = try await fixture(["action": .string("configure"), "correction_delay": .number(0.2)])
        store.draft = "correction"
        let sending = Task { await store.send() }
        try await eventually { c.messages.last?.text == "correction" }
        await store.selectProfile("b"); store.draft = "unsent B"
        await sending.value
        XCTAssertEqual(store.draft, "unsent B")
        XCTAssertEqual(c.messages.last?.deliveryStatus, DeliveryStatus.steerSubmitted.localizedTitle)
        await store.selectProfile("a")
        store.newSession(); store.draft = "another session"
        XCTAssertTrue(store.canSend)
    }

    func testSessionListAndSearchExcludeCronBeforePagination() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        var rows: [JSON] = (0..<45).flatMap { index in
            [JSON.object(["id": .string("cron-\(index)"), "title": .string("match scheduled run"), "source": .string("cron"), "profile": .string("a")]),
             JSON.object(["id": .string("chat-\(index)"), "title": .string("match cron discussion"), "source": .string("cli"), "profile": .string("a")])]
        }
        rows.append(.object(["id": .string("other-profile"), "title": .string("match other"), "source": .string("cli"), "profile": .string("b")]))
        _ = try await fixture(["action": .string("configure"), "session_rows": .array(rows)])

        await store.loadSessions(profile: "a")
        XCTAssertEqual(store.sessions["a"]?.map(\.id), (0..<40).map { "chat-\($0)" })
        XCTAssertEqual(store.listHasMore["a"], true)
        await store.loadSessions(profile: "a", more: true)
        XCTAssertEqual(store.sessions["a"]?.map(\.id), (0..<45).map { "chat-\($0)" } + ["cli-readonly"])
        XCTAssertEqual(store.listHasMore["a"], false)

        await store.loadSessions(profile: "a", query: "match")
        XCTAssertEqual(store.sessions["a"]?.map(\.id), (0..<40).map { "chat-\($0)" })
        let stats = try await fixture(["action": .string("stats")])
        let reads = stats["session_reads"].array
        XCTAssertTrue(reads.allSatisfy { $0["exclude_sources"].string == "cron" })
        XCTAssertEqual(reads.dropLast().last?["offset"].string, "40")
        XCTAssertEqual(reads.last?["path"].string, "/api/sessions/search")
    }

    func testColdStartAutomaticallyRetriesAndRestoresSavedNativeLogin() async throws {
        guard !address.isEmpty else { throw XCTSkip("Run script/test.sh to enable protocol integration tests") }
        _ = try await fixture(["action": .string("reset")])
        _ = try await fixture(["action": .string("configure"), "native": .bool(true)])
        let name = "HermesMacStartupTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let local = LocalState(defaults: defaults); local.address = address
        local.update(address) { $0.selectedProfile = "b"; $0.drafts[LocalState.draftKey(profile: "b", session: nil)] = "saved draft" }
        try Keychain.save(Credentials(accessToken: "fresh-token", refreshToken: "refresh-token", provider: "fixture", expiresAt: 9999999999), service: address)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StartupOfflineProtocol.self]
        StartupOfflineProtocol.failNextRequest()
        let client = try HermesClient(address: address, session: URLSession(configuration: config))
        let store = AppStore(local: local, makeClient: { _ in client })
        defer {
            client.disconnect(); defaults.removePersistentDomain(forName: name)
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.hermes.mac.credentials", kSecAttrAccount as String: address] as CFDictionary)
        }
        await store.connect()
        XCTAssertFalse(store.connected)
        XCTAssertTrue(store.connecting)
        XCTAssertEqual(store.connection, L10n.tr("等待自动重连…", "Waiting to reconnect…"))
        try await eventually { store.connected && store.selectedProfile == "b" }
        XCTAssertEqual(store.draft, "saved draft")
        XCTAssertNil(store.error)
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["refreshes"].number, 0)
        XCTAssertEqual(stats["tickets"].number, 1)
    }

    func testConcurrentSessionsInSameProfileKeepStreamsAndDraftsIsolated() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "first question"; await store.send()
        let first = try XCTUnwrap(store.current)
        store.draft = "first draft"
        store.newSession(); store.draft = "second question"
        XCTAssertTrue(store.canSend)
        XCTAssertTrue(store.canSwitchModel)
        await store.send()
        let second = try XCTUnwrap(store.current)
        XCTAssertNotEqual(first.key, second.key)
        XCTAssertTrue(first.generating && second.generating)
        store.draft = "second draft"
        try await emit(first.key.storedID, type: "message.delta", text: "first partial")
        try await emit(second.key.storedID, type: "message.delta", text: "second partial")
        try await eventually { first.messages.last?.text == "first partial" && second.messages.last?.text == "second partial" }
        try await emit(first.key.storedID, type: "message.complete", text: "first answer")
        try await eventually { !first.generating }
        XCTAssertTrue(second.generating)
        XCTAssertTrue(first.unread)
        XCTAssertEqual(store.draft, "second draft")
        await store.openSession(first.key.storedID)
        XCTAssertEqual(store.draft, "first draft")
        XCTAssertEqual(first.messages.map(\.text), ["first question", "first answer"])
        XCTAssertFalse(first.unread)
        XCTAssertTrue(store.canSwitchModel)
        await store.openSession(second.key.storedID)
        XCTAssertFalse(store.canSwitchModel)
        await store.openSession(first.key.storedID)
        let stats = try await fixture(["action": .string("stats")])
        let submissions = stats["requests"].array.filter { $0["method"].string == "prompt.submit" }
        XCTAssertEqual(Set(submissions.map { $0["params"]["session_id"].string }), [try XCTUnwrap(first.runtimeID), try XCTUnwrap(second.runtimeID)])
    }

    func testPendingSubmitOnlyLocksItsOwnSessionAndKeepsProfileModelGuard() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "first initial"; await store.send()
        let first = try XCTUnwrap(store.current)
        try await emit(first.key.storedID, type: "message.complete", text: "first answer")
        try await eventually { !first.generating }
        store.newSession(); store.draft = "second initial"; await store.send()
        let second = try XCTUnwrap(store.current)
        try await emit(second.key.storedID, type: "message.complete", text: "second answer")
        try await eventually { !second.generating }
        await store.openSession(first.key.storedID)
        _ = try await fixture(["action": .string("configure"), "submit_delay": .number(0.5)])
        store.draft = "first next"
        let firstSend = Task { await store.send() }
        try await eventually { first.generating }
        // Finish its stream before the RPC acknowledgement: the pending send must
        // still lock this session and keep profile-level model changes disabled.
        try await emit(first.key.storedID, type: "message.complete", text: "fast answer")
        try await eventually { !first.generating }
        store.draft = "duplicate"
        XCTAssertFalse(store.canSend)
        XCTAssertFalse(store.canSwitchModel)
        XCTAssertTrue(store.profileBusy("a"))
        await store.send()
        await store.openSession(second.key.storedID)
        store.draft = "second next"
        XCTAssertTrue(store.canSend)
        XCTAssertTrue(store.canRemoveSession(second.key.storedID, profile: "a"))
        XCTAssertFalse(store.canRemoveSession(first.key.storedID, profile: "a"))
        _ = try await fixture(["action": .string("configure"), "submit_delay": .number(0.8)])
        let secondSend = Task { await store.send() }
        try await eventually { second.generating }
        await firstSend.value
        // Completing one submission must not release another session's lock.
        store.draft = "second duplicate"
        XCTAssertFalse(store.canSend)
        await secondSend.value
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "prompt.submit" }.count, 4)
    }

    func testPendingFollowUpOnlyLocksItsOwnSession() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "first question"; await store.send()
        let first = try XCTUnwrap(store.current)
        store.newSession(); store.draft = "second question"; await store.send()
        let second = try XCTUnwrap(store.current)
        try await emit(second.key.storedID, type: "message.complete", text: "second answer")
        try await eventually { !second.generating }
        await store.openSession(first.key.storedID)
        _ = try await fixture(["action": .string("configure"), "correction_delay": .number(0.3)])
        store.draft = "first guidance"
        let sending = Task { await store.send() }
        try await eventually { first.messages.last?.text == "first guidance" }
        store.draft = "duplicate guidance"
        XCTAssertFalse(store.canSend)
        await store.openSession(second.key.storedID)
        store.draft = "second next turn"
        XCTAssertTrue(store.canSend)
        XCTAssertTrue(store.canRemoveSession(second.key.storedID, profile: "a"))
        XCTAssertFalse(store.canRemoveSession(first.key.storedID, profile: "a"))
        XCTAssertTrue(store.canSwitchModel)
        await store.send()
        XCTAssertTrue(second.generating)
        await sending.value
        XCTAssertEqual(first.messages.last?.deliveryStatus, L10n.tr("已提交补充，等待执行边界", "Guidance submitted, waiting for next step"))
        XCTAssertEqual(second.messages.filter { $0.role == "user" }.map(\.text), ["second question", "second next turn"])
    }

    func testNewComposerDuringPendingCreateKeepsSelectionAndDraft() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "create_delay": .number(0.3)])
        store.draft = "first question"
        let firstSend = Task { await store.send() }
        try await eventually { store.profileBusy("a") }
        XCTAssertFalse(store.canSwitchModel)
        store.draft = "duplicate"
        XCTAssertFalse(store.canSend)
        store.newSession(); store.draft = "second question"
        XCTAssertTrue(store.canSend)
        let secondSend = Task { await store.send() }
        try await eventually { store.conversations.values.contains { $0.messages.first?.text == "first question" } }
        // A late first creation must not select itself or clear the new composer.
        XCTAssertNotEqual(store.current?.messages.first?.text, "first question")
        await firstSend.value
        await secondSend.value
        let second = try XCTUnwrap(store.current)
        XCTAssertEqual(second.messages.first?.text, "second question")
        XCTAssertEqual(store.local.state(store.service).lastSession["a"], second.key.storedID)
        XCTAssertTrue(store.draft.isEmpty)
        XCTAssertEqual(store.conversations.values.filter { $0.generating }.count, 2)
    }

    func testConcurrentProfilesApprovalUnreadAndDraftIsolation() async throws {
        var notifications: [ConversationKey] = []
        let (store, client, defaults, name) = try await prepare(onApprovalRequested: { key, _, _ in notifications.append(key) })
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "A question"
        await store.send()
        let a = try XCTUnwrap(store.current)
        XCTAssertTrue(a.generating)
        store.draft = "A draft"
        await store.selectProfile("b")
        store.draft = "B question"
        await store.send()
        let b = try XCTUnwrap(store.current)
        store.draft = "B draft"
        try await emit(a.key.storedID, type: "message.delta", text: "A partial")
        try await emit(b.key.storedID, type: "future.event", text: "ignored")
        _ = try await fixture(["action": .string("emit"), "stored_id": .string(a.key.storedID), "frame": .object([
            "method": .string("event"),
            "params": .object([
                "type": .string("approval.request"),
                "execution_generation": .number(1),
                "payload": .object([
                    "kind": .string("approval"),
                    "prompt_id": .string("approval-a"),
                    "execution_generation": .number(1),
                    "command": .string("echo A"),
                    "choices": .array([.string("once"), .string("deny")])
                ])
            ])
        ])])
        try await eventually { store.profileApproval("a") }
        XCTAssertFalse(store.profileApproval("b"))
        XCTAssertEqual(notifications, [a.key])
        XCTAssertEqual(store.current?.key, b.key)
        XCTAssertEqual(a.messages.last?.text, "A partial")
        await store.selectProfile("a")
        XCTAssertEqual(store.draft, "A draft")
        let approval = try XCTUnwrap(a.approvals.first)
        await store.approve(approval, conversation: a, choice: "deny")
        await store.selectProfile("b")
        XCTAssertEqual(store.draft, "B draft")
        try await emit(a.key.storedID, type: "message.complete", text: "A complete")
        try await eventually { store.profileUnread("a") }
        XCTAssertTrue(b.generating)
        XCTAssertFalse(store.profileUnread("b"))
        await store.selectProfile("a")
        XCTAssertFalse(store.profileUnread("a"))
        XCTAssertEqual(a.messages.map(\.text), ["A question", "A complete"])
        let stats = try await fixture(["action": .string("stats")])
        let approvalCalls = stats["requests"].array.filter { $0["method"].string == "approval.respond" }
        XCTAssertEqual(approvalCalls.count, 1)
        XCTAssertEqual(approvalCalls.first?["params"]["prompt_id"].string, "approval-a")
        XCTAssertEqual(approvalCalls.first?["params"]["choice"].string, "deny")
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "prompt.submit" }.count, 2)
    }

    func testApprovalUsesQueueIdentityAndRequiresConfirmation() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "question"
        await store.send()
        let conversation = try XCTUnwrap(store.current)
        for choice in ["once", "session", "deny"] {
            let approval = Approval(id: "apr-\(choice)", params: .object([
                "kind": .string("approval"),
                "prompt_id": .string("prompt-\(choice)"),
                "execution_generation": .number(5),
                "choices": .array([.string(choice)])
            ]))
            conversation.approvals.append(approval)
            await store.approve(approval, conversation: conversation, choice: choice)
            XCTAssertTrue(conversation.approvals.isEmpty)
            XCTAssertTrue(conversation.submittingApprovals.isEmpty)
            XCTAssertNil(conversation.approvalErrors[approval.id])
        }
        let expired = Approval(id: "expired", params: .object([
            "kind": .string("approval"),
            "prompt_id": .string("expired"),
            "execution_generation": .number(5),
            "choices": .array([.string("once")])
        ]))
        conversation.approvals.append(expired)
        await store.approve(expired, conversation: conversation, choice: "once")
        XCTAssertEqual(conversation.approvals.map(\.id), [expired.id])
        XCTAssertNotNil(conversation.approvalErrors[expired.id])
        XCTAssertTrue(conversation.submittingApprovals.isEmpty)
        let stats = try await fixture(["action": .string("stats")])
        let calls = stats["requests"].array.filter { $0["method"].string == "approval.respond" }
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(calls.first?["params"]["prompt_id"].string, "prompt-once")
        XCTAssertEqual(calls.first?["params"]["execution_generation"].int, 5)
        XCTAssertEqual(calls.first?["params"]["profile"].string, conversation.key.profile)
        XCTAssertEqual(calls.first?["params"]["session_id"].string, conversation.runtimeID)
        XCTAssertTrue(stats["responses"].array.isEmpty)
    }

    func testCanonicalApprovalRequestEventNotifiesAndRespondsWithPromptID() async throws {
        var notifications: [ConversationKey] = []
        let (store, client, defaults, name) = try await prepare(onApprovalRequested: { key, _, _ in
            notifications.append(key)
        })
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "upgrade and restart"
        await store.send()
        let conversation = try XCTUnwrap(store.current)

        _ = try await fixture(["action": .string("emit"), "stored_id": .string(conversation.key.storedID), "frame": .object([
            "method": .string("event"),
            "params": .object([
                "type": .string("approval.request"),
                "execution_generation": .number(7),
                "payload": .object([
                    "kind": .string("approval"),
                    "prompt_id": .string("apr-upgrade"),
                    "execution_generation": .number(7),
                    "command": .string("hermes upgrade && systemctl restart hermes"),
                    "description": .string("Upgrade and restart Hermes"),
                    "choices": .array([.string("once"), .string("session"), .string("deny")])
                ])
            ])
        ])])
        try await eventually { conversation.approvals.map(\.id) == ["apr-upgrade"] }
        XCTAssertEqual(notifications, [conversation.key])
        XCTAssertTrue(store.profileApproval(conversation.key.profile))

        let approval = try XCTUnwrap(conversation.approvals.first)
        await store.approve(approval, conversation: conversation, choice: "once")
        XCTAssertTrue(conversation.approvals.isEmpty)
        XCTAssertNil(conversation.approvalErrors[approval.id])

        // Already-resolved status also clears the card cleanly; approval.settled removes an unanswered card.
        _ = try await fixture(["action": .string("emit"), "stored_id": .string(conversation.key.storedID), "frame": .object([
            "method": .string("event"),
            "params": .object([
                "type": .string("approval.request"),
                "execution_generation": .number(7),
                "payload": .object([
                    "kind": .string("approval"),
                    "prompt_id": .string("already"),
                    "execution_generation": .number(7),
                    "command": .string("echo done"),
                    "choices": .array([.string("once"), .string("deny")])
                ])
            ])
        ])])
        try await eventually { conversation.approvals.map(\.id) == ["already"] }
        await store.approve(try XCTUnwrap(conversation.approvals.first), conversation: conversation, choice: "once")
        XCTAssertTrue(conversation.approvals.isEmpty)

        _ = try await fixture(["action": .string("emit"), "stored_id": .string(conversation.key.storedID), "frame": .object([
            "method": .string("event"),
            "params": .object([
                "type": .string("approval.request"),
                "execution_generation": .number(7),
                "payload": .object([
                    "kind": .string("approval"),
                    "prompt_id": .string("apr-timeout"),
                    "execution_generation": .number(7),
                    "command": .string("echo timeout"),
                    "choices": .array([.string("once"), .string("deny")])
                ])
            ])
        ])])
        try await eventually { conversation.approvals.map(\.id) == ["apr-timeout"] }
        _ = try await fixture(["action": .string("emit"), "stored_id": .string(conversation.key.storedID), "frame": .object([
            "method": .string("event"),
            "params": .object([
                "type": .string("approval.settled"),
                "payload": .object([
                    "prompt_id": .string("apr-timeout"),
                    "execution_generation": .number(7)
                ])
            ])
        ])])
        try await eventually { conversation.approvals.isEmpty }

        let stats = try await fixture(["action": .string("stats")])
        let calls = stats["requests"].array.filter { $0["method"].string == "approval.respond" }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0]["params"]["profile"].string, conversation.key.profile)
        XCTAssertEqual(calls[0]["params"]["session_id"].string, conversation.runtimeID)
        XCTAssertEqual(calls[0]["params"]["execution_generation"].int, 7)
        XCTAssertEqual(calls[0]["params"]["prompt_id"].string, "apr-upgrade")
        XCTAssertEqual(calls[0]["params"]["choice"].string, "once")
        XCTAssertEqual(calls[1]["params"]["prompt_id"].string, "already")
    }

    private func clarifyQuestions() -> JSON {
        .array([
            .object(["qid": .string("q0"), "question": .string("Deploy to which env?"),
                     "choices": .array([.string("staging (Recommended)"), .string("prod")]),
                     "multi_select": .bool(false)]),
            .object(["qid": .string("q1"), "question": .string("Which targets?"),
                     "choices": .array([.string("api (Recommended)"), .string("web")]),
                     "multi_select": .bool(true)]),
            .object(["qid": .string("q2"), "question": .string("Anything else?"), "choices": .null,
                     "multi_select": .bool(false)])
        ])
    }
    private func deliverClarify(_ stored: String, id: String = "srq-clarify", answers: JSON = .null) async throws {
        var body: [String: JSON] = ["action": .string("clarify"), "stored_id": .string(stored),
                                    "id": .string(id), "questions": clarifyQuestions()]
        if answers != .null { body["answers"] = answers }
        _ = try await fixture(body)
    }

    func testClarifyPromptEventUsesRespondAndWaitsForConfirmation() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "question"
        await store.send()
        let c = try XCTUnwrap(store.current)
        func deliver(_ id: String, type: String = "clarify.request") async throws {
            let payload: JSON = .object([
                "kind": .string("clarify"), "prompt_id": .string(id), "execution_generation": .number(7),
                "question": .string("Which targets?"), "multi_select": .bool(true),
                "choices": .array([.string("web (Recommended)"), .string("api")])
            ])
            _ = try await fixture(["action": .string("emit"), "stored_id": .string(c.key.storedID),
                                   "frame": .object(["method": .string("event"),
                                                     "params": .object(["type": .string(type), "payload": payload])])])
        }
        try await deliver("clr-1")
        try await eventually { c.clarifyRequests.first?.id == "clr-1" }
        let request = try XCTUnwrap(c.clarifyRequests.first)
        XCTAssertTrue(c.approvals.isEmpty)
        let qid = try XCTUnwrap(request.questions.first?.qid)
        for choice in ["web (Recommended)", "api"] {
            store.selectClarifyChoice(request, conversation: c, qid: qid, choice: choice)
        }
        await store.submitClarify(request, conversation: c)
        XCTAssertTrue(c.clarifyRequests.isEmpty)
        try await deliver("already")
        try await eventually { c.clarifyRequests.count == 1 }
        let skip = try XCTUnwrap(c.clarifyRequests.first)
        await store.cancelClarify(skip, conversation: c)
        XCTAssertTrue(c.clarifyRequests.isEmpty)
        let stats = try await fixture(["action": .string("stats")])
        let calls = stats["requests"].array.filter { $0["method"].string == "clarify.respond" }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.first?["params"], .object([
            "profile": .string(c.key.profile), "session_id": .string(try XCTUnwrap(c.runtimeID)),
            "execution_generation": .number(7), "prompt_id": .string("clr-1"),
            "answer": .string("[\"web\",\"api\"]")
        ]))
        XCTAssertEqual(calls.last?["params"]["answer"], .string(""))
        try await deliver("expired")
        try await eventually { c.clarifyRequests.count == 1 }
        let expired = try XCTUnwrap(c.clarifyRequests.first)
        await store.cancelClarify(expired, conversation: c)
        XCTAssertNotNil(c.clarifyErrors["expired"])
        XCTAssertEqual(c.clarifyRequests.first?.id, "expired")
        try await deliver("expired", type: "clarify.settled")
        try await eventually { c.clarifyRequests.isEmpty }
        XCTAssertTrue(c.clarifyErrors.isEmpty)
    }

    func testClarifyStaysInlineInOriginatingChat() async throws {
        _ = NSApplication.shared
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "question"
        await store.send()
        let conversation = try XCTUnwrap(store.current)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ContentView(store: store).defaultAppStorage(defaults))
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(window.attachedSheet)
        try await deliverClarify(conversation.key.storedID)
        try await eventually { conversation.clarifyRequests.count == 1 }
        let request = try XCTUnwrap(conversation.clarifyRequests.first)
        store.editClarifyDraft(request, conversation: conversation, qid: "q2", text: "inline answer")
        func containsAnswer(_ view: NSView) -> Bool {
            if let editor = view as? NSTextView, editor.string == "inline answer" { return true }
            return view.subviews.contains(where: containsAnswer)
        }
        let content = try XCTUnwrap(window.contentView)
        try await eventually { containsAnswer(content) }
        XCTAssertNil(window.attachedSheet)
        store.newSession()
        XCTAssertNil(store.current)
        XCTAssertTrue(store.profileApproval(conversation.key.profile))
        await store.openSession(conversation.key.storedID)
        try await eventually { containsAnswer(content) }
        XCTAssertNil(window.attachedSheet)
        _ = try await fixture(["action": .string("cancel_request"), "stored_id": .string(conversation.key.storedID),
                               "id": .string("srq-clarify"), "reason": .string("timeout")])
        try await eventually { conversation.clarifyRequests.isEmpty && !containsAnswer(content) }
    }

    func testClarifyRequestIsAnsweredAndCleared() async throws {
        var notifications: [String] = []
        let (store, client, defaults, name) = try await prepare(isAppActive: { false }, onClarifyRequested: { notifications.append($0) })
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "question"
        await store.send()
        let conversation = try XCTUnwrap(store.current)
        try await deliverClarify(conversation.key.storedID)
        try await eventually { conversation.clarifyRequests.count == 1 }

        let request = try XCTUnwrap(conversation.clarifyRequests.first)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertEqual(request.id, "srq-clarify")
        XCTAssertEqual(request.questions.map(\.qid), ["q0", "q1", "q2"])
        XCTAssertFalse(request.isComplete)
        // An incomplete card never submits.
        await store.submitClarify(request, conversation: conversation)
        XCTAssertEqual(conversation.clarifyErrors[request.id], L10n.tr("还有问题没有回答", "Some questions are still unanswered"))
        XCTAssertEqual(conversation.clarifyRequests.map(\.id), ["srq-clarify"])

        // The server marks the first choice "(Recommended)"; picking it must strip the label.
        store.selectClarifyChoice(request, conversation: conversation, qid: "q0", choice: "staging (Recommended)")
        store.selectClarifyChoice(request, conversation: conversation, qid: "q1", choice: "web")
        store.selectClarifyChoice(request, conversation: conversation, qid: "q1", choice: "api (Recommended)")
        store.editClarifyDraft(request, conversation: conversation, qid: "q2", text: "先备份")
        XCTAssertTrue(conversation.clarifyRequests[0].isComplete)
        XCTAssertEqual(conversation.clarifyRequests[0].choices(for: "q1"), ["web", "api (Recommended)"])

        await store.submitClarify(conversation.clarifyRequests[0], conversation: conversation)
        XCTAssertTrue(conversation.clarifyRequests.isEmpty)
        XCTAssertNil(conversation.clarifyErrors[request.id])
        XCTAssertTrue(conversation.submittingClarify.isEmpty)

        let stats = try await fixture(["action": .string("stats")])
        let answers = try XCTUnwrap(stats["responses"].array.first { $0["id"].string == "srq-clarify" })
        XCTAssertEqual(answers["result"]["outcome"].string, "submitted")
        XCTAssertEqual(answers["result"]["answers"]["q0"].string, "staging")
        // Multi-select answers travel as a JSON array string.
        XCTAssertEqual(answers["result"]["answers"]["q1"].string, "[\"web\",\"api\"]")
        XCTAssertEqual(answers["result"]["answers"]["q2"].string, "先备份")
        XCTAssertTrue(stats["clarify_open"].array.isEmpty)
    }

    func testClarifyCancelSendsEmptyResultAndWithdrawnRequestRemovesCard() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "question"
        await store.send()
        let conversation = try XCTUnwrap(store.current)
        try await deliverClarify(conversation.key.storedID, id: "srq-cancel")
        try await eventually { conversation.clarifyRequests.count == 1 }
        let request = try XCTUnwrap(conversation.clarifyRequests.first)
        await store.cancelClarify(request, conversation: conversation)
        XCTAssertTrue(conversation.clarifyRequests.isEmpty)
        let stats = try await fixture(["action": .string("stats")])
        let response = try XCTUnwrap(stats["responses"].array.first { $0["id"].string == "srq-cancel" })
        // An empty result frame is "cancel all" for the server's clarify bridge.
        XCTAssertEqual(response["result"], .object([:]))

        // A server-side withdrawal (timeout / interrupt) tears the card down through request.cancel.
        try await deliverClarify(conversation.key.storedID, id: "srq-withdrawn")
        try await eventually { conversation.clarifyRequests.count == 1 }
        _ = try await fixture(["action": .string("cancel_request"), "stored_id": .string(conversation.key.storedID),
                               "id": .string("srq-withdrawn"), "reason": .string("timeout")])
        try await eventually { conversation.clarifyRequests.isEmpty }
        XCTAssertTrue(conversation.clarifyRequests.isEmpty)
    }

    func testResumeReplaysOpenClarifyRequest() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "question"
        await store.send()
        let conversation = try XCTUnwrap(store.current)
        _ = try await fixture(["action": .string("configure"), "clarify_questions": clarifyQuestions()])
        // A reconnect drops the runtime binding, so reopening the session resumes it and the
        // server replays the unanswered request through `open_requests`.
        conversation.runtimeID = nil
        await store.openSession(conversation.key.storedID)
        try await eventually { !conversation.clarifyRequests.isEmpty }
        let request = try XCTUnwrap(conversation.clarifyRequests.first)
        XCTAssertEqual(request.id, "srq-resume")
        XCTAssertEqual(request.questions.map(\.qid), ["q0", "q1", "q2"])
    }

    func testSecretRequestIsAnsweredCancelledWithdrawnAndReplayed() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "setup skill"
        await store.send()
        let conversation = try XCTUnwrap(store.current)

        // 1. Live secret request submission sends {value: "<secret>"} and clears the card.
        _ = try await fixture([
            "action": .string("secret"),
            "stored_id": .string(conversation.key.storedID),
            "id": .string("srq-secret-submit"),
            "env_var": .string("OPENAI_API_KEY"),
            "prompt": .string("Enter OpenAI API key")
        ])
        try await eventually { conversation.secretRequests.count == 1 }
        let request = try XCTUnwrap(conversation.secretRequests.first)
        XCTAssertEqual(request.id, "srq-secret-submit")
        XCTAssertEqual(request.envVar, "OPENAI_API_KEY")
        XCTAssertEqual(request.prompt, "Enter OpenAI API key")
        XCTAssertNil(conversation.error)
        XCTAssertTrue(store.profileApproval("a"))

        // Empty value is rejected locally without sending.
        let emptySubmitted = await store.submitSecret(request, value: "", conversation: conversation)
        XCTAssertFalse(emptySubmitted)
        XCTAssertEqual(conversation.secretRequests.map(\.id), ["srq-secret-submit"])

        let submitted = await store.submitSecret(request, value: "sk-test-123", conversation: conversation)
        XCTAssertTrue(submitted)
        XCTAssertTrue(conversation.secretRequests.isEmpty)
        XCTAssertNil(conversation.secretErrors[request.id])

        var stats = try await fixture(["action": .string("stats")])
        let submitResponse = try XCTUnwrap(stats["responses"].array.first { $0["id"].string == "srq-secret-submit" })
        XCTAssertEqual(submitResponse["result"]["value"].string, "sk-test-123")
        XCTAssertTrue(stats["secret_open"].array.isEmpty)

        // 2. Skip/cancel sends {value: ""} so the server skips saving cleanly.
        _ = try await fixture([
            "action": .string("secret"),
            "stored_id": .string(conversation.key.storedID),
            "id": .string("srq-secret-cancel"),
            "env_var": .string("GH_TOKEN"),
            "prompt": .string("Enter GitHub token")
        ])
        try await eventually { conversation.secretRequests.count == 1 }
        let cancelReq = try XCTUnwrap(conversation.secretRequests.first)
        await store.cancelSecret(cancelReq, conversation: conversation)
        XCTAssertTrue(conversation.secretRequests.isEmpty)
        stats = try await fixture(["action": .string("stats")])
        let cancelResponse = try XCTUnwrap(stats["responses"].array.first { $0["id"].string == "srq-secret-cancel" })
        XCTAssertEqual(cancelResponse["result"]["value"].string, "")

        // 3. Server-side withdrawal via request.cancel removes the card.
        _ = try await fixture([
            "action": .string("secret"),
            "stored_id": .string(conversation.key.storedID),
            "id": .string("srq-secret-withdrawn"),
            "env_var": .string("BRAVE_API_KEY"),
            "prompt": .string("Enter Brave key")
        ])
        try await eventually { conversation.secretRequests.count == 1 }
        _ = try await fixture([
            "action": .string("cancel_request"),
            "stored_id": .string(conversation.key.storedID),
            "id": .string("srq-secret-withdrawn"),
            "method": .string("secret"),
            "reason": .string("timeout")
        ])
        try await eventually { conversation.secretRequests.isEmpty }

        // 4. Resume replays an open secret request through open_requests without rejecting it.
        _ = try await fixture([
            "action": .string("configure"),
            "secret_prompt": .object(["env_var": .string("STRIPE_KEY"), "prompt": .string("Enter Stripe key")])
        ])
        conversation.runtimeID = nil
        await store.openSession(conversation.key.storedID)
        try await eventually { !conversation.secretRequests.isEmpty }
        let replayed = try XCTUnwrap(conversation.secretRequests.first)
        XCTAssertEqual(replayed.id, "srq-secret-resume")
        XCTAssertEqual(replayed.envVar, "STRIPE_KEY")
        XCTAssertNil(conversation.error)
    }

    func testSudoRequestIsAnsweredCancelledWithdrawnAndReplayed() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "install package"
        await store.send()
        let conversation = try XCTUnwrap(store.current)

        // 1. Live sudo request submission sends {value: "<password>"} and clears the card.
        _ = try await fixture([
            "action": .string("sudo"),
            "stored_id": .string(conversation.key.storedID),
            "id": .string("srq-sudo-submit"),
            "command": .string("sudo apt-get update"),
            "description": .string("Update packages")
        ])
        try await eventually { conversation.sudoRequests.count == 1 }
        let request = try XCTUnwrap(conversation.sudoRequests.first)
        XCTAssertEqual(request.id, "srq-sudo-submit")
        XCTAssertEqual(request.command, "sudo apt-get update")
        XCTAssertEqual(request.description, "Update packages")
        XCTAssertNil(conversation.error)
        XCTAssertTrue(store.profileApproval("a"))

        let emptySubmitted = await store.submitSudo(request, password: "", conversation: conversation)
        XCTAssertFalse(emptySubmitted)
        XCTAssertEqual(conversation.sudoRequests.map(\.id), ["srq-sudo-submit"])

        let submitted = await store.submitSudo(request, password: "s3cr3t-password", conversation: conversation)
        XCTAssertTrue(submitted)
        XCTAssertTrue(conversation.sudoRequests.isEmpty)
        XCTAssertNil(conversation.sudoErrors[request.id])

        var stats = try await fixture(["action": .string("stats")])
        let submitResponse = try XCTUnwrap(stats["responses"].array.first { $0["id"].string == "srq-sudo-submit" })
        XCTAssertEqual(submitResponse["result"]["value"].string, "s3cr3t-password")
        XCTAssertTrue(stats["sudo_open"].array.isEmpty)

        // 2. Cancel sends {value: ""} so sudo refuses safely.
        _ = try await fixture([
            "action": .string("sudo"),
            "stored_id": .string(conversation.key.storedID),
            "id": .string("srq-sudo-cancel"),
            "command": .string("sudo reboot")
        ])
        try await eventually { conversation.sudoRequests.count == 1 }
        let cancelReq = try XCTUnwrap(conversation.sudoRequests.first)
        await store.cancelSudo(cancelReq, conversation: conversation)
        XCTAssertTrue(conversation.sudoRequests.isEmpty)
        stats = try await fixture(["action": .string("stats")])
        let cancelResponse = try XCTUnwrap(stats["responses"].array.first { $0["id"].string == "srq-sudo-cancel" })
        XCTAssertEqual(cancelResponse["result"]["value"].string, "")

        // 3. Server-side withdrawal via request.cancel removes the card.
        _ = try await fixture([
            "action": .string("sudo"),
            "stored_id": .string(conversation.key.storedID),
            "id": .string("srq-sudo-withdrawn"),
            "command": .string("sudo ls")
        ])
        try await eventually { conversation.sudoRequests.count == 1 }
        _ = try await fixture([
            "action": .string("cancel_request"),
            "stored_id": .string(conversation.key.storedID),
            "id": .string("srq-sudo-withdrawn"),
            "method": .string("sudo"),
            "reason": .string("timeout")
        ])
        try await eventually { conversation.sudoRequests.isEmpty }

        // 4. Resume replays an open sudo request through open_requests without rejecting it.
        _ = try await fixture([
            "action": .string("configure"),
            "sudo_prompt": .object(["command": .string("sudo systemctl status nginx")])
        ])
        conversation.runtimeID = nil
        await store.openSession(conversation.key.storedID)
        try await eventually { !conversation.sudoRequests.isEmpty }
        let replayed = try XCTUnwrap(conversation.sudoRequests.first)
        XCTAssertEqual(replayed.id, "srq-sudo-resume")
        XCTAssertEqual(replayed.command, "sudo systemctl status nginx")
        XCTAssertNil(conversation.error)
    }

    func testLateCreateResponseRemainsOwnedByOriginalProfile() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "create_delay": .number(0.25)])
        store.draft = "delayed A"
        let sending = Task { await store.send() }
        try await eventually { store.profileBusy("a") }
        await store.selectProfile("b")
        store.draft = "unsent B"
        await sending.value
        XCTAssertEqual(store.selectedProfile, "b")
        XCTAssertNil(store.current)
        XCTAssertEqual(store.draft, "unsent B")
        let a = try XCTUnwrap(store.conversations.values.first { $0.key.profile == "a" })
        XCTAssertEqual(a.messages.first?.text, "delayed A")
        await store.selectProfile("a")
        XCTAssertEqual(store.current?.key, a.key)
        XCTAssertEqual(store.draft, "")
    }

    func testCLIHistoryFallsBackToReadOnly() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.openSession("cli-readonly")
        let c = try XCTUnwrap(store.current)
        XCTAssertNotNil(c.readOnlyReason)
        XCTAssertNil(c.runtimeID)
        XCTAssertEqual(c.messages.map(\.text), ["CLI question", "CLI answer"])
        store.draft = "cannot send"
        XCTAssertFalse(store.canSend)
    }

    func testLargeToolHistoryUsesBoundedHTTPPagesAndMetadataOnlyResume() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "large_history": .bool(true)])
        await store.openSession("large-history")
        let c = try XCTUnwrap(store.current)
        XCTAssertTrue(store.connected)
        XCTAssertNotNil(c.runtimeID)
        XCTAssertNil(c.readOnlyReason)
        XCTAssertEqual(c.historyOffset, 20)
        XCTAssertTrue(c.hasOlder)
        XCTAssertTrue(c.messages.allSatisfy { $0.role == "user" || $0.role == "assistant" })
        XCTAssertEqual(c.messages.first?.text, "message-46")
        XCTAssertEqual(c.messages.last?.text, "message-64")
        for _ in 0..<3 { await store.loadOlder(c) }
        XCTAssertEqual(c.historyOffset, 66)
        XCTAssertFalse(c.hasOlder)
        XCTAssertEqual(c.messages.count, 43)
        XCTAssertEqual(Set(c.messages.map(\.id)).count, c.messages.count)
        XCTAssertFalse(c.messages.contains { $0.role == "tool" })
        await store.connect()
        XCTAssertTrue(store.connected)
        XCTAssertNil(c.readOnlyReason)
        let stats = try await fixture(["action": .string("stats")])
        let resumes = stats["requests"].array.filter { $0["method"].string == "session.resume" }
        XCTAssertFalse(resumes.isEmpty)
        XCTAssertTrue(resumes.allSatisfy { $0["params"]["omit_messages"].bool })
        XCTAssertTrue(stats["history_reads"].array.allSatisfy {
            $0["limit"].string == "20" && $0["order"].string == "latest" && $0["inline_images"].string == "false"
        })
    }

    func testStatusQueryConfirmsUserBeyondLatestToolPage() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "confirmed before tool records"; await store.send()
        let c = try XCTUnwrap(store.current)
        try await emit(c.key.storedID, type: "message.complete", text: "done")
        try await eventually { !c.generating }
        _ = try await fixture(["action": .string("append_tools"), "stored_id": .string(c.key.storedID), "count": .number(25)])
        _ = try await fixture(["action": .string("configure"), "resume_delay": .number(0.2)])
        c.uncertain = true
        let querying = Task { await store.retryResume() }
        try await eventually { c.queryingStatus }
        await store.retryResume()
        await querying.value
        XCTAssertFalse(c.queryingStatus)
        XCTAssertFalse(c.uncertain)
        XCTAssertNil(c.statusQueryResult)
        XCTAssertTrue(c.messages.contains { $0.text == "confirmed before tool records" })
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "session.resume" }.count, 1)
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "prompt.submit" }.count, 1)
        XCTAssertEqual(stats["history_reads"].array.map { $0["offset"].string }, ["0", "20"])
    }

    func testUnconfirmedIdleMessageCanBeRecoveredWithoutResending() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "original"; await store.send()
        let c = try XCTUnwrap(store.current)
        try await emit(c.key.storedID, type: "message.complete", text: "done")
        try await eventually { !c.generating }
        c.begin("unconfirmed message"); c.uncertain = true
        store.draft = "existing draft"
        await store.retryResume()
        XCTAssertTrue(c.uncertain)
        XCTAssertNotNil(c.statusQueryResult)
        XCTAssertNotNil(c.recoverableMessageID)
        XCTAssertFalse(store.canSend)
        store.recoverUnconfirmedMessage()
        XCTAssertEqual(store.draft, "existing draft\n\nunconfirmed message")
        XCTAssertFalse(c.uncertain)
        XCTAssertTrue(store.canSend)
        store.recoverUnconfirmedMessage()
        XCTAssertEqual(store.draft, "existing draft\n\nunconfirmed message")
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "prompt.submit" }.count, 1)
    }

    func testDisconnectReattachesWithoutResubmittingAndInterrupts() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "only once"
        await store.send()
        let c = try XCTUnwrap(store.current)
        try await emit(c.key.storedID, type: "message.delta", text: "visible partial")
        try await eventually { c.messages.last?.text == "visible partial" }
        _ = try await fixture(["action": .string("drop")])
        try await eventually { !store.connected }
        XCTAssertEqual(c.messages.last?.text, "visible partial")
        XCTAssertTrue(c.uncertain)
        try await eventually { store.connected && c.runtimeID != nil && !c.uncertain }
        XCTAssertTrue(c.generating)
        XCTAssertEqual(c.messages.last?.text, "visible partial")
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "prompt.submit" }.count, 1)
        XCTAssertEqual(stats["requests"].array.filter { $0["method"].string == "session.resume" }.count, 1)
        await store.interrupt()
        try await eventually { !c.generating }
        XCTAssertEqual(c.messages.last?.text, "interrupted")
    }
    func testCompletionBetweenHistoryPageAndResumeIsNotLost() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "finish while reconnecting"
        await store.send()
        let c = try XCTUnwrap(store.current)
        _ = try await fixture(["action": .string("configure"), "complete_on_resume": .bool(true)])
        await store.connect()
        try await eventually { c.messages.last?.text == "finished during resume" }
        XCTAssertEqual(c.messages.map(\.text), ["finish while reconnecting", "finished during resume"])
        XCTAssertFalse(c.generating)
        XCTAssertFalse(c.uncertain)
        XCTAssertTrue(store.connected)
    }
    func testNativeTokenRefreshAndWebSocketTicket() async throws {
        guard !address.isEmpty else { throw XCTSkip("Run script/test.sh to enable protocol integration tests") }
        _ = try await fixture(["action": .string("reset")])
        _ = try await fixture(["action": .string("configure"), "native": .bool(true)])
        let client = try HermesClient(address: address, credentials: Credentials(accessToken: "expired", refreshToken: "refresh-token", provider: "fixture", expiresAt: 0))
        defer {
            client.disconnect()
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.hermes.mac.credentials", kSecAttrAccount as String: client.service] as CFDictionary)
        }
        try await client.connect()
        XCTAssertTrue(client.isConnected)
        let profiles = try await client.rest("/api/profiles")
        XCTAssertEqual(profiles["profiles"].array.count, 2)
        let stats = try await fixture(["action": .string("stats")])
        XCTAssertEqual(stats["refreshes"].number, 1)
        XCTAssertEqual(stats["tickets"].number, 1)
        XCTAssertEqual(stats["requests"].array.first?["method"].string, "client.capabilities")
        client.disconnect()
        let restarted = try HermesClient(address: address)
        defer { restarted.disconnect() }
        try await restarted.connect()
        XCTAssertTrue(restarted.isConnected)
        let afterRestart = try await fixture(["action": .string("stats")])
        XCTAssertEqual(afterRestart["refreshes"].number, 1)
        XCTAssertEqual(afterRestart["tickets"].number, 2)

    }

    func testDraftEditedDuringSessionCreationMigratesToCreatedSession() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "create_delay": .number(0.25)])
        store.draft = "submitted question"
        let sending = Task { await store.send() }
        try await eventually { store.profileBusy("a") }
        XCTAssertNil(store.selectedSession)
        store.draft = "next 中文 draft"
        await sending.value
        let c = try XCTUnwrap(store.current)
        XCTAssertEqual(c.messages.first?.text, "submitted question")
        XCTAssertEqual(store.draft, "next 中文 draft")
        let persistedKey = LocalState.draftKey(profile: "a", session: c.key.storedID)
        XCTAssertEqual(store.local.state(store.service).drafts[persistedKey], "next 中文 draft")
        await store.selectProfile("b")
        await store.selectProfile("a")
        XCTAssertEqual(store.current?.key, c.key)
        XCTAssertEqual(store.draft, "next 中文 draft")
    }

    func testInvalidServiceAddressPreservesConnectionAndBackgroundEvents() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        store.draft = "background A"
        await store.send()
        let a = try XCTUnwrap(store.current)
        await store.selectProfile("b")
        store.draft = "B draft"
        let service = store.service
        await store.connect(address: "invalid-service-address")
        XCTAssertNotNil(store.error)
        XCTAssertTrue(store.connected)
        XCTAssertTrue(client.isConnected)
        XCTAssertEqual(store.service, service)
        XCTAssertEqual(store.selectedProfile, "b")
        XCTAssertEqual(store.draft, "B draft")
        try await emit(a.key.storedID, type: "message.delta", text: "still streaming")
        try await eventually { a.messages.last?.text == "still streaming" }
        try await emit(a.key.storedID, type: "message.complete", text: "still completes")
        try await eventually { store.profileUnread("a") }
        XCTAssertEqual(a.messages.last?.text, "still completes")
        XCTAssertFalse(a.generating)
    }

    func testModelSettingsMainAndFallbackChain() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        await store.loadModelSettings()
        XCTAssertEqual(store.modelSettingsCatalog?.model, "default-a")
        XCTAssertEqual(store.modelSettingsCatalog?.provider, "fixture")
        XCTAssertTrue(store.fallbackChain.isEmpty)
        XCTAssertNil(store.modelSettingsError)

        await store.setMainModel(ModelChoice(provider: "other", model: "new-model"))
        XCTAssertEqual(store.modelSettingsCatalog?.model, "new-model")
        XCTAssertEqual(store.modelSettingsCatalog?.provider, "other")
        XCTAssertNil(store.modelSettingsError)

        let first = ModelChoice(provider: "fixture", model: "default-a")
        let second = ModelChoice(provider: "other", model: "new-model")
        await store.addFallback(first)
        await store.addFallback(second)
        XCTAssertEqual(store.fallbackChain, [first, second])

        await store.loadModelSettings()
        XCTAssertEqual(store.modelSettingsCatalog?.model, "new-model")
        XCTAssertEqual(store.fallbackChain, [first, second])

        await store.moveFallback(from: 0, to: 1)
        XCTAssertEqual(store.fallbackChain, [second, first])
        await store.removeFallback(at: 0)
        XCTAssertEqual(store.fallbackChain, [first])
        await store.loadModelSettings()
        XCTAssertEqual(store.fallbackChain, [first])

        await store.setFallbackChain([])
        XCTAssertTrue(store.fallbackChain.isEmpty)
        await store.loadModelSettings()
        XCTAssertTrue(store.fallbackChain.isEmpty)

        // Main model set was written to mock server and read back via model.options
        await store.loadModelSettings()
        XCTAssertEqual(store.modelSettingsCatalog?.model, "new-model")
        XCTAssertEqual(store.modelSettingsCatalog?.provider, "other")
    }

    func testCanonicalRuntimeDescribeNegotiatesGUIAndOmitsCloseOnDisconnect() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture([
            "action": .string("configure"),
            "runtime_describe": .bool(true),
            "session_describe_error": .bool(true),
            "strict_create_params": .bool(true),
            "create_sources": .array([.string("cli"), .string("tui"), .string("gui")]),
            "create_parameters": .object(["profile": .object([:]), "source": .object([:])])
        ])
        await store.connect()
        XCTAssertEqual(client.createSource, "gui")
        XCTAssertNil(client.createCloseOnDisconnect)

        store.draft = "canonical create"
        await store.send()
        XCTAssertNil(store.error)
        XCTAssertNotNil(store.current)

        let report = try await fixture(["action": .string("stats")])
        let createReq = report["requests"].array.first { $0["method"].string == "session.create" }
        XCTAssertEqual(createReq?["params"]["source"], .string("gui"))
        XCTAssertEqual(createReq?["params"]["close_on_disconnect"], .null)
    }

    func testLegacySessionDescribeFallbackSendsGUIAndCloseOnDisconnectFalse() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture([
            "action": .string("configure"),
            "runtime_describe": .bool(false),
            "session_describe_error": .bool(false),
            "create_sources": .array([.string("gui")])
        ])
        await store.connect()
        XCTAssertEqual(client.createSource, "gui")
        XCTAssertEqual(client.createCloseOnDisconnect, false)

        store.draft = "legacy describe create"
        await store.send()
        XCTAssertNil(store.error)

        let report = try await fixture(["action": .string("stats")])
        let createReq = report["requests"].array.first { $0["method"].string == "session.create" }
        XCTAssertEqual(createReq?["params"]["source"], .string("gui"))
        XCTAssertEqual(createReq?["params"]["close_on_disconnect"], .bool(false))
    }

    func testVeryOldServerWithoutDescribeFallsBackToDashboardAndCloseOnDisconnectFalse() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture([
            "action": .string("configure"),
            "runtime_describe": .bool(false),
            "session_describe_error": .bool(true)
        ])
        await store.connect()
        XCTAssertEqual(client.createSource, "dashboard")
        XCTAssertEqual(client.createCloseOnDisconnect, false)

        store.draft = "very old create"
        await store.send()
        XCTAssertNil(store.error)

        let report = try await fixture(["action": .string("stats")])
        let createReq = report["requests"].array.first { $0["method"].string == "session.create" }
        XCTAssertEqual(createReq?["params"]["source"], .string("dashboard"))
        XCTAssertEqual(createReq?["params"]["close_on_disconnect"], .bool(false))
    }

    func testDurableAdmissionSteerAndInterruptSendExecutionGeneration() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture([
            "action": .string("configure"),
            "runtime_describe": .bool(true),
            "durable_admission": .bool(true),
            "create_sources": .array([.string("gui")])
        ])
        await store.connect()
        XCTAssertTrue(client.usesDurableAdmission)

        store.draft = "start durable turn"
        await store.send()
        let c = try XCTUnwrap(store.current)
        XCTAssertNil(c.error)
        XCTAssertEqual(c.executionGeneration, 1)

        store.draft = "steer with generation"
        await store.send()
        XCTAssertNil(c.error)
        XCTAssertEqual(c.messages.last?.deliveryStatus, DeliveryStatus.steerSubmitted.localizedTitle)

        await store.interrupt(conversation: c)
        XCTAssertNil(c.error)
        try await eventually { !c.generating }

        let report = try await fixture(["action": .string("stats")])
        let submitReq = report["requests"].array.first { $0["method"].string == "prompt.submit" }
        XCTAssertFalse(submitReq?["params"]["submission_id"].string.isEmpty ?? true)
        let steerReq = report["requests"].array.last { $0["method"].string == "session.steer" }
        XCTAssertEqual(steerReq?["params"]["execution_generation"], .number(1))
        let interruptReq = report["requests"].array.last { $0["method"].string == "session.interrupt" }
        XCTAssertEqual(interruptReq?["params"]["execution_generation"], .number(1))
    }

    func testDurableAdmissionStaleGenerationSteerFallsBackToQueuedPrompt() async throws {
        let (store, client, defaults, name) = try await prepare()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture([
            "action": .string("configure"),
            "runtime_describe": .bool(true),
            "durable_admission": .bool(true),
            "create_sources": .array([.string("gui")])
        ])
        await store.connect()

        store.draft = "first turn"
        await store.send()
        let c = try XCTUnwrap(store.current)
        XCTAssertEqual(c.executionGeneration, 1)

        _ = try await fixture(["action": .string("configure"), "complete_on_correction": .bool(true)])
        store.draft = "follow up after turn ended"
        await store.send()
        XCTAssertNil(c.error)
        XCTAssertEqual(c.messages.first { $0.text == "follow up after turn ended" }?.deliveryStatus, DeliveryStatus.submittedNextTurn.localizedTitle)
        XCTAssertEqual(c.executionGeneration, 2)

        let report = try await fixture(["action": .string("stats")])
        let methods = report["requests"].array.suffix(2).map { $0["method"].string }
        XCTAssertEqual(methods, ["session.steer", "prompt.submit"])
        let fallbackSubmit = report["requests"].array.last
        XCTAssertEqual(fallbackSubmit?["params"]["queued"], .bool(true))
        XCTAssertFalse(fallbackSubmit?["params"]["submission_id"].string.isEmpty ?? true)
    }

}
