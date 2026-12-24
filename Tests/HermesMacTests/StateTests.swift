import Observation
import XCTest
import Security
import SwiftUI
import AppKit
@testable import HermesMac

@MainActor final class StateTests: XCTestCase {
    private final class RecordingDefaults: UserDefaults {
        var writes: [String] = []
        override func set(_ value: Any?, forKey defaultName: String) {
            writes.append(defaultName)
            super.set(value, forKey: defaultName)
        }
    }
    func testTranscriptIndexPreservesToolOrderAndUnloadedAnchors() {
        let c = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "stored"))
        c.messages = [Message(id: "question", role: "user", text: "question"), Message(id: "answer", role: "assistant", text: "answer")]
        c.toolActivities = [
            ToolActivity(id: "first", afterMessageID: "question", tools: [ToolCall(id: "1", name: "read", details: "")]),
            ToolActivity(id: "unloaded", afterMessageID: "older", tools: []),
            ToolActivity(id: "leading", afterMessageID: nil, tools: []),
            ToolActivity(id: "second", afterMessageID: "question", tools: [ToolCall(id: "2", name: "read", details: "")])
        ]
        XCTAssertEqual(c.entries.map(\.id), ["tools-leading", "message-question", "tools-first", "tools-second", "message-answer"])
        XCTAssertEqual(c.toolCount, 2)
        c.messages.insert(Message(id: "older", role: "user", text: "older"), at: 0)
        XCTAssertEqual(c.entries.map(\.id), ["tools-leading", "message-older", "tools-unloaded", "message-question", "tools-first", "tools-second", "message-answer"])
    }

    func testUncertainSessionOnlyBlocksItsOwnComposer() throws {
        let name = "HermesConcurrent-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppStore(local: LocalState(defaults: defaults))
        store.connected = true; store.selectedProfile = "a"
        let first = Conversation(key: ConversationKey(service: store.service, profile: "a", storedID: "first"))
        first.generating = true; first.uncertain = true
        let second = Conversation(key: ConversationKey(service: store.service, profile: "a", storedID: "second"))
        second.runtimeID = "second-runtime"
        store.conversations[first.key] = first; store.conversations[second.key] = second
        store.selectedSession = first.key.storedID; store.draft = "retry"
        XCTAssertFalse(store.canSend)
        XCTAssertFalse(store.canSwitchModel)
        store.selectedSession = second.key.storedID
        XCTAssertTrue(store.canSend)
        XCTAssertTrue(store.canRemoveSession(second.key.storedID, profile: "a"))
        XCTAssertTrue(store.canSwitchModel)
        store.newSession(); store.draft = "new question"
        XCTAssertTrue(store.canSend)
        XCTAssertTrue(store.canSwitchModel)
        XCTAssertTrue(store.profileBusy("a"))
    }

    func testConversationCacheProtectsStateAndRetriesPreviouslyProtectedEntries() throws {
        let name = "HermesMemory-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppStore(local: LocalState(defaults: defaults))
        store.selectedProfile = "a"
        let protected = (0..<8).map { index -> Conversation in
            let c = Conversation(key: ConversationKey(service: store.service, profile: "a", storedID: "protected-\(index)"))
            store.conversations[c.key] = c
            return c
        }
        store.selectedSession = protected[0].key.storedID
        protected[1].generating = true
        protected[2].uncertain = true
        protected[3].loading = true
        protected[4].queryingStatus = true
        protected[5].unread = true
        protected[6].approvals = [Approval(id: "approval", params: .object([:]))]
        protected[7].submittingApprovals = ["approval"]
        for index in 0..<30 {
            let key = ConversationKey(service: store.service, profile: "a", storedID: "idle-\(index)")
            store.conversations[key] = Conversation(key: key)
        }
        store.pruneConversationCache()
        XCTAssertEqual(store.conversations.count, 20)
        for c in protected { XCTAssertTrue(store.conversations[c.key] === c) }
        // All protected entries may exceed the soft limit without losing state.
        for c in store.conversations.values { c.generating = true }
        for index in 0..<5 {
            let key = ConversationKey(service: store.service, profile: "a", storedID: "active-\(index)")
            let c = Conversation(key: key); c.generating = true; store.conversations[key] = c
        }
        store.pruneConversationCache()
        XCTAssertEqual(store.conversations.count, 25)
        for c in store.conversations.values { c.generating = false }
        store.pruneConversationCache()
        XCTAssertEqual(store.conversations.count, 20, "Skipped entries must remain eviction candidates")
        XCTAssertTrue(store.current === protected[0])
    }

    func testApprovalNotificationsInForegroundAndBackgroundWithoutReplayDuplicates() {
        var active = true
        var notifications: [(ConversationKey, String, String)] = []
        let store = AppStore(isAppActive: { active }, onApprovalRequested: { notifications.append(($0, $1, $2)) })
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        let prompt = JSON.object([
            "kind": .string("approval"),
            "prompt_id": .string("approval-1"),
            "execution_generation": .number(1),
            "description": .string("Run command")
        ])
        let snapshot = JSON.object(["session_id": .string("runtime"), "prompts": .array([prompt])])
        c.snapshot(snapshot)
        store.notifyPendingApprovals(in: c)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertEqual(notifications.first?.0, c.key)
        XCTAssertEqual(notifications.first?.1, "a")
        XCTAssertEqual(notifications.first?.2, "Run command")

        active = false
        c.snapshot(snapshot)
        store.notifyPendingApprovals(in: c)
        XCTAssertEqual(notifications.count, 1, "Restoring the same pending approval must not notify again")
        c.approvals.append(Approval(id: "approval-2", params: .object([:])))
        store.notifyPendingApprovals(in: c)
        XCTAssertEqual(notifications.count, 2)
        XCTAssertEqual(notifications.last?.2, "")
        c.approvals = []
        store.notifyPendingApprovals(in: c)
        XCTAssertEqual(notifications.count, 2)
    }

    func testReplyDockBadgeCountsBackgroundCompletionsAndClearsOnActivation() {
        var active = false
        var badges: [String?] = []
        let notifications = ReplyNotifications(isAppActive: { active }, updateDockBadge: { badges.append($0) })

        notifications.replyCompleted(profile: "a", text: "first answer")
        notifications.replyCompleted(profile: "b", text: "second answer")
        XCTAssertEqual(notifications.pendingReplyCount, 2)
        XCTAssertEqual(badges, ["1", "2"])

        notifications.approvalRequested(profile: "a", description: "Run command")
        XCTAssertEqual(notifications.pendingReplyCount, 2)
        XCTAssertEqual(badges.count, 2)

        active = true
        notifications.clearReplyBadge()
        XCTAssertEqual(notifications.pendingReplyCount, 0)
        XCTAssertNil(badges.last!)
        notifications.replyCompleted(profile: "a", text: "foreground answer")
        XCTAssertEqual(notifications.pendingReplyCount, 0)
        XCTAssertEqual(badges.count, 3)

        active = false
        notifications.replyCompleted(profile: "a", text: "another answer")
        XCTAssertEqual(notifications.pendingReplyCount, 1)
        XCTAssertEqual(badges.last!, "1")
    }

    func testReplyNotificationsOnlyForSuccessfulBackgroundCompletion() {
        var active = true
        var replies: [(ConversationKey, String, String)] = []
        let store = AppStore(isAppActive: { active }, onReplyCompleted: { replies.append(($0, $1, $2)) })
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("foreground")
        store.applyEvent(type: "message.complete", payload: .object(["text": .string("foreground answer")]), to: c)
        XCTAssertTrue(replies.isEmpty)

        active = false
        c.begin("background")
        store.applyEvent(type: "message.delta", payload: .object(["text": .string("partial")]), to: c)
        XCTAssertTrue(replies.isEmpty)
        let completed = JSON.object(["text": .string("background answer")])
        store.applyEvent(type: "message.complete", payload: completed, to: c)
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.0, c.key)
        XCTAssertEqual(replies.first?.1, "a")
        XCTAssertEqual(replies.first?.2, "background answer")
        XCTAssertTrue(c.unread)
        store.applyEvent(type: "message.complete", payload: completed, to: c)
        XCTAssertEqual(replies.count, 1, "Duplicate completions must not notify again")

        c.begin("failed")
        store.applyEvent(type: "message.complete", payload: .object(["error": .string("failed")]), to: c)
        XCTAssertEqual(replies.count, 1)
        c.begin("stream failed")
        store.applyEvent(type: "error", payload: .object(["message": .string("failed")]), to: c)
        XCTAssertEqual(replies.count, 1)
    }

    func testRefusedCorrectionKeepsOriginalReplyStream() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("question"); c.appendStream("partial")
        let id = c.appendFollowUp("correction", splitReply: true)
        c.setDelivery(id, "提交失败", preserveReply: true)
        c.apply(type: "message.complete", payload: .object(["text": .string("original answer")]), visible: true)
        XCTAssertEqual(c.messages.map(\.text), ["question", "original answer", "correction"])
    }

    func testResumeRebuildsInflightCorrectionsWithoutDuplicatingLocalInput() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("question")
        _ = c.appendFollowUp("correction", splitReply: true)
        c.snapshot(.object(["session_id": .string("runtime"), "messages_omitted": .bool(true), "running": .bool(true),
            "inflight": .object(["user": .string("question"), "assistant": .string("partial"), "corrections": .array([.string("correction"), .string("another note")])])]))
        XCTAssertEqual(c.messages.map(\.text), ["question", "partial", "correction", "another note"])
        c.appendStream("continued")
        XCTAssertEqual(c.messages.last?.text, "continued")
    }

    func testCodeFontChangeUpdatesExistingNativeViewAndMeasurements() throws {
        let code = String(repeating: "let answer = 42; ", count: 20) + "\nprint(answer)"
        let hosting = NSHostingView(rootView: CodeContentView(code: code, fontSize: 12.5))
        hosting.frame = NSRect(x: 0, y: 0, width: 500, height: 200)
        hosting.layoutSubtreeIfNeeded()
        func editor(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        let text = try XCTUnwrap(editor(in: hosting))
        let oldWidth = text.frame.width
        let oldHeight = text.frame.height
        hosting.rootView = CodeContentView(code: code, fontSize: 22)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(editor(in: hosting) === text)
        XCTAssertEqual(text.font?.pointSize, 22)
        XCTAssertEqual(text.string, code)
        XCTAssertGreaterThan(text.frame.width, oldWidth)
        XCTAssertGreaterThan(text.frame.height, oldHeight)
        XCTAssertEqual(CodeContentView.viewportHeight(for: String(repeating: "line\n", count: 500), fontSize: 22), 360)
    }

    func testComposerFontChangePreservesDraftAndSelection() throws {
        let draft = "中文草稿，继续编辑"
        let hosting = NSHostingView(rootView: ComposerTextView(text: .constant(draft), enabled: true, fontSize: 13.5, onSubmit: {}))
        hosting.frame = NSRect(x: 0, y: 0, width: 500, height: 100)
        hosting.layoutSubtreeIfNeeded()
        func editor(in view: NSView) -> SubmitTextView? {
            if let text = view as? SubmitTextView { return text }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        let text = try XCTUnwrap(editor(in: hosting))
        let selection = NSRange(location: 2, length: 2)
        text.setSelectedRange(selection)
        hosting.rootView = ComposerTextView(text: .constant(draft), enabled: true, fontSize: 24, onSubmit: {})
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(editor(in: hosting) === text)
        XCTAssertEqual(text.font?.pointSize, 24)
        XCTAssertEqual(text.string, draft)
        XCTAssertEqual(text.selectedRange(), selection)
    }

    func testCodeViewportHasFiniteHeightIndependentOfLineWidth() {
        let short = CodeContentView.viewportHeight(for: "x")
        let wide = CodeContentView.viewportHeight(for: String(repeating: "x", count: 20_000))
        XCTAssertEqual(short, wide)
        XCTAssertGreaterThan(short, 24)
        XCTAssertEqual(CodeContentView.contentHeight(for: "a\r\nb"), CodeContentView.contentHeight(for: "a\nb"))
        XCTAssertEqual(CodeContentView.viewportHeight(for: String(repeating: "line\n", count: 500)), 360)
    }

    func testLazyTranscriptLayoutWithWideCodeAndStreamingFences() throws {
        let suite = "HermesCodeWrapLayout-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let longLine = String(repeating: "let long_name = 123; ", count: 300)
        let blocks = "Before\n```swift\n" + longLine + "\n" + String(repeating: "line\n", count: 80) + "```\nAfter\n```sh\necho ok\n```"
        func transcript(_ text: String) -> some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(0..<3) { _ in
                        HStack(alignment: .top, spacing: 10) {
                            Color.clear.frame(width: 28, height: 28)
                            MarkdownView(text: text).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .cleanScrollBars()
            .defaultAppStorage(defaults)
        }
        func collectCodeScrolls(in view: NSView) -> [NSScrollView] {
            var result: [NSScrollView] = []
            func walk(_ current: NSView) {
                if let scroll = current as? NSScrollView, scroll.documentView is NSTextView {
                    result.append(scroll)
                }
                current.subviews.forEach(walk)
            }
            walk(view)
            return result
        }

        // Default mode wraps long lines within the code block viewport.
        let hosting = NSHostingView(rootView: transcript(blocks))
        window.contentView = hosting
        let wrappedStart = Date()
        for index in 0..<12 {
            let width: CGFloat = index.isMultiple(of: 2) ? 320 : 900
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: 600)
            hosting.rootView = transcript(blocks + "\n```python\n" + String(repeating: "x", count: index * 100))
            hosting.layoutSubtreeIfNeeded()
            XCTAssertTrue(hosting.fittingSize.height.isFinite)
        }
        XCTAssertLessThan(Date().timeIntervalSince(wrappedStart), 8, "Wrapped lazy layout should settle promptly during resize and streaming")
        let wrappedScrolls = collectCodeScrolls(in: hosting)
        XCTAssertFalse(wrappedScrolls.isEmpty, "Code should use native scroll views")
        XCTAssertTrue(wrappedScrolls.allSatisfy { !$0.hasHorizontalScroller })
        XCTAssertTrue(wrappedScrolls.allSatisfy { ($0.documentView?.frame.width ?? .infinity) <= $0.bounds.width + 1 })
        XCTAssertTrue(wrappedScrolls.allSatisfy { $0.frame.height <= 360 })
        XCTAssertTrue(wrappedScrolls.allSatisfy { ($0.documentView as? NSTextView)?.isSelectable == true })

        // Unwrapped mode keeps horizontal scrolling for wide lines.
        defaults.set(false, forKey: CodeBlockDisplay.wrapKey)
        let unwrappedHosting = NSHostingView(rootView: transcript(blocks))
        window.contentView = unwrappedHosting
        let unwrappedStart = Date()
        for index in 0..<12 {
            let width: CGFloat = index.isMultiple(of: 2) ? 320 : 900
            unwrappedHosting.frame = NSRect(x: 0, y: 0, width: width, height: 600)
            unwrappedHosting.rootView = transcript(blocks + "\n```python\n" + String(repeating: "x", count: index * 100))
            unwrappedHosting.layoutSubtreeIfNeeded()
            XCTAssertTrue(unwrappedHosting.fittingSize.height.isFinite)
        }
        XCTAssertLessThan(Date().timeIntervalSince(unwrappedStart), 8, "Unwrapped lazy layout should settle promptly during resize and streaming")
        let unwrappedScrolls = collectCodeScrolls(in: unwrappedHosting)
        XCTAssertFalse(unwrappedScrolls.isEmpty, "Code should use native scroll views")
        XCTAssertTrue(unwrappedScrolls.contains { ($0.documentView?.frame.width ?? 0) > 900 })
        XCTAssertTrue(unwrappedScrolls.allSatisfy { $0.hasHorizontalScroller })
        XCTAssertTrue(unwrappedScrolls.allSatisfy { $0.frame.height <= 360 })
        XCTAssertTrue(unwrappedScrolls.allSatisfy { ($0.documentView as? NSTextView)?.isSelectable == true })
    }

    func testCodeWrapModeMeasurementAndLiveToggle() throws {
        let shortHeight = CodeContentView.wrappedViewportHeight(for: "let x = 1", fontSize: 12.5, width: 320)
        let longLine = String(repeating: "let longVariableName = 42; ", count: 14)
        let wideWrapped = CodeContentView.wrappedViewportHeight(for: longLine, fontSize: 12.5, width: 480)
        let narrowWrapped = CodeContentView.wrappedViewportHeight(for: longLine, fontSize: 12.5, width: 240)
        XCTAssertGreaterThan(wideWrapped, shortHeight)
        XCTAssertGreaterThan(narrowWrapped, wideWrapped)
        XCTAssertLessThanOrEqual(narrowWrapped, CodeContentView.maximumHeight)

        let chineseLine = String(repeating: "中文注释与代码混合测试_value ", count: 12)
        let chineseWrapped = CodeContentView.wrappedViewportHeight(for: chineseLine, fontSize: 12.5, width: 260)
        XCTAssertGreaterThan(chineseWrapped, shortHeight)

        let hugeStart = Date()
        let hugeSingleLine = CodeContentView.wrappedViewportHeight(for: String(repeating: "x", count: 20_000), fontSize: 12.5, width: 400)
        let hugeMultiline = CodeContentView.wrappedViewportHeight(for: String(repeating: "line\n", count: 500), fontSize: 12.5, width: 400)
        XCTAssertEqual(hugeSingleLine, CodeContentView.maximumHeight)
        XCTAssertEqual(hugeMultiline, CodeContentView.maximumHeight)
        XCTAssertLessThan(Date().timeIntervalSince(hugeStart), 0.2, "Large code blocks must short-circuit wrapped measurement")

        // Live toggling on the same view preserves text view identity and selection.
        let hosting = NSHostingView(rootView: CodeContentView(code: longLine, fontSize: 12.5, wrapLines: false))
        hosting.frame = NSRect(x: 0, y: 0, width: 360, height: 300)
        hosting.layoutSubtreeIfNeeded()
        func findScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
            return view.subviews.lazy.compactMap { findScroll(in: $0) }.first
        }
        let scroll = try XCTUnwrap(findScroll(in: hosting))
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertTrue(scroll.hasHorizontalScroller)
        XCTAssertGreaterThan(text.frame.width, 360)
        let unwrappedHeight = text.frame.height
        let selection = NSRange(location: 4, length: 12)
        text.setSelectedRange(selection)

        hosting.rootView = CodeContentView(code: longLine, fontSize: 12.5, wrapLines: true)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(findScroll(in: hosting)?.documentView === text)
        XCTAssertEqual(text.selectedRange(), selection)
        XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertEqual(text.textContainer?.widthTracksTextView, true)
        XCTAssertLessThanOrEqual(text.frame.width, scroll.bounds.width + 1)
        XCTAssertGreaterThan(text.frame.height, unwrappedHeight)

        let wrappedHeightAt360 = text.frame.height
        hosting.frame = NSRect(x: 0, y: 0, width: 220, height: 300)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(text.frame.width, scroll.bounds.width + 1)
        XCTAssertGreaterThan(text.frame.height, wrappedHeightAt360)

        hosting.rootView = CodeContentView(code: longLine, fontSize: 12.5, wrapLines: false)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(scroll.hasHorizontalScroller)
        XCTAssertGreaterThan(text.frame.width, 360)
        XCTAssertEqual(text.selectedRange(), selection)
    }

    func testCodeBlockWrapPreferenceUpdatesLiveInMarkdownView() async throws {
        let suite = "HermesCodeWrapPref-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let longCode = String(repeating: "let item = computeValue(); ", count: 20)
        let markdown = "```swift\n\(longCode)\n```"
        let hosting = NSHostingView(rootView: MarkdownView(text: markdown).defaultAppStorage(defaults))
        hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 400)
        hosting.layoutSubtreeIfNeeded()

        func findScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
            return view.subviews.lazy.compactMap { findScroll(in: $0) }.first
        }

        let scroll = try XCTUnwrap(findScroll(in: hosting))
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertLessThanOrEqual(text.frame.width, scroll.bounds.width + 1)

        defaults.set(false, forKey: CodeBlockDisplay.wrapKey)
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(scroll.hasHorizontalScroller)
        XCTAssertGreaterThan(text.frame.width, scroll.bounds.width)

        defaults.set(true, forKey: CodeBlockDisplay.wrapKey)
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertLessThanOrEqual(text.frame.width, scroll.bounds.width + 1)
    }

    func testToolLogLayoutRemainsBoundedDuringResizeAndCollapse() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let details = String(repeating: "long log entry ", count: 1_000) + "\n" + String(repeating: "line\n", count: 500)
        func row(_ expanded: Bool, revision: Int) -> some View {
            ToolCallRow(title: "terminal", isComplete: true, details: details,
                        isExpanded: expanded).id(revision)
        }
        let hosting = NSHostingView(rootView: row(true, revision: 0))
        window.contentView = hosting
        func logs(in view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).flatMap { $0.documentView is NSTextView ? $0 : nil }
            return (own.map { [$0] } ?? []) + view.subviews.flatMap { logs(in: $0) }
        }
        let start = Date()
        for revision in 0..<12 {
            let expanded = revision.isMultiple(of: 2)
            hosting.frame = NSRect(x: 0, y: 0, width: expanded ? 320 : 900, height: 600)
            hosting.rootView = row(expanded, revision: revision)
            hosting.layoutSubtreeIfNeeded()
            let visibleLogs = logs(in: hosting)
            if expanded {
                XCTAssertEqual(visibleLogs.count, 1)
                XCTAssertLessThanOrEqual(visibleLogs.first?.frame.height ?? .infinity, 360)
                XCTAssertTrue((visibleLogs.first?.documentView?.frame.width ?? 0) > 900)
            } else {
                XCTAssertTrue(visibleLogs.isEmpty, "Collapsing must remove the log viewport")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
    }

    func testAutomaticRetryOnlyHandlesTransientConnectionErrors() {
        XCTAssertTrue(HermesClient.isTransientConnectionError(URLError(.notConnectedToInternet)))
        XCTAssertTrue(HermesClient.isTransientConnectionError(URLError(.cannotConnectToHost)))
        XCTAssertTrue(HermesClient.isTransientConnectionError(ClientError(message: "socket unavailable", retryable: true)))
        XCTAssertFalse(HermesClient.isTransientConnectionError(URLError(.cancelled)))
        XCTAssertFalse(HermesClient.isTransientConnectionError(ClientError(message: "认证已失效")))
        XCTAssertFalse(HermesClient.isTransientConnectionError(KeychainError(message: "Keychain locked")))
    }

    func testKeychainReadFailuresAreNotTreatedAsMissingCredentials() throws {
        XCTAssertEqual(try Keychain.decode(status: errSecItemNotFound, data: nil).accessToken, "")
        for status in [errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled] {
            XCTAssertThrowsError(try Keychain.decode(status: status, data: nil)) { error in
                XCTAssertTrue(error.localizedDescription.contains(String(status)))
            }
        }
        XCTAssertThrowsError(try Keychain.decode(status: errSecSuccess, data: Data("invalid".utf8)))
        let value = Credentials(accessToken: "test-access", refreshToken: "test-refresh")
        let restored = try Keychain.decode(status: errSecSuccess, data: JSONEncoder().encode(value))
        XCTAssertEqual(restored.accessToken, value.accessToken)
        XCTAssertEqual(restored.refreshToken, value.refreshToken)
    }

    func testToolsAppearBeforeFinalReplyAndRemainInTheirTurn() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("question")
        c.appendStream("checking")
        c.apply(type: "tool.start", payload: .object(["tool_id": .string("one"), "name": .string("search")]), visible: true)
        c.apply(type: "tool.complete", payload: .object(["tool_id": .string("one"), "result": .string("found")]), visible: true)
        c.apply(type: "tool.start", payload: .object(["tool_id": .string("two"), "name": .string("read")]), visible: true)
        c.apply(type: "tool.complete", payload: .object(["tool_id": .string("two"), "result": .string("read result")]), visible: true)
        c.appendStream("answer")
        c.apply(type: "message.complete", payload: .object(["text": .string("final answer")]), visible: true)

        XCTAssertEqual(c.messages.map(\.text), ["question", "checking", "final answer"])
        XCTAssertEqual(c.entries.count, 4)
        guard case .tools(let activity) = c.entries[2] else { return XCTFail("Tools must precede the final reply") }
        XCTAssertEqual(activity.tools.map(\.name), ["search", "read"])
        XCTAssertTrue(activity.tools.allSatisfy(\.complete))

        c.begin("next question")
        c.apply(type: "tool.start", payload: .object(["tool_id": .string("three"), "name": .string("terminal")]), visible: true)
        c.apply(type: "message.complete", payload: .object(["text": .string("next answer")]), visible: true)
        XCTAssertEqual(c.toolActivities.count, 2)
        guard case .tools(let previous) = c.entries[2], case .tools(let next) = c.entries[5],
              case .message(let reply) = c.entries[6] else { return XCTFail("Each turn must retain its tool group before its reply") }
        XCTAssertEqual(previous.id, activity.id)
        XCTAssertEqual(next.tools.map(\.name), ["terminal"])
        XCTAssertEqual(reply.text, "next answer")
    }

    func testToolGroupFollowsRestoredHistoryIDs() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("question")
        c.apply(type: "tool.start", payload: .object(["tool_id": .string("one"), "name": .string("search")]), visible: true)
        c.apply(type: "message.complete", payload: .object(["text": .string("answer")]), visible: true)
        c.snapshot(.object(["session_id": .string("runtime")]), history: [
            Message(id: "server-user", role: "user", text: "question"),
            Message(id: "server-answer", role: "assistant", text: "answer")
        ])
        XCTAssertEqual(c.entries.count, 3)
        guard case .tools(let activity) = c.entries[1] else { return XCTFail("Restored tools must remain before the answer") }
        XCTAssertEqual(activity.afterMessageID, "server-user")
    }

    func testStreamingCompletionAndUnknownEvents() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("question")
        c.apply(type: "message.delta", payload: .object(["text": .string("partial")]), visible: false)
        c.apply(type: "future.event", payload: .object(["anything": .array([.null])]), visible: false)
        XCTAssertEqual(c.messages.map(\.text), ["question", "partial"])
        c.apply(type: "message.complete", payload: .object(["text": .string("complete")]), visible: false)
        XCTAssertEqual(c.messages.map(\.text), ["question", "complete"])
        XCTAssertFalse(c.generating)
        XCTAssertTrue(c.unread)
    }

    func testDraftsAndSelectionPersistPerService() throws {
        let name = "HermesMacTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let local = LocalState(defaults: defaults)
        let key = LocalState.draftKey(profile: "a", session: "session")
        local.update("service-a") { $0.drafts[key] = "中文草稿"; $0.lastSession["a"] = "session"; $0.selectedProfile = "a" }
        local.update("service-b") { $0.drafts[key] = "other" }
        let restored = LocalState(defaults: defaults)
        XCTAssertEqual(restored.state("service-a").drafts[key], "中文草稿")
        XCTAssertEqual(restored.state("service-b").drafts[key], "other")
        XCTAssertEqual(restored.state("service-a").lastSession["a"], "session")
        XCTAssertNotEqual(key, LocalState.draftKey(profile: "b", session: "session"))
    }

    func testLastSessionPersistsPerProfileAndClearsWithoutRewritingMetadata() throws {
        let name = "HermesMacTests-LastSession-" + UUID().uuidString
        let defaults = try XCTUnwrap(RecordingDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let local = LocalState(defaults: defaults)
        local.update("service-a") { $0.selectedProfile = "a" }
        defaults.writes = []

        local.setLastSession("s1", for: "a", service: "service-a")
        local.setLastSession("s2", for: "中文", service: "service-a")
        local.setLastSession("s3", for: "a", service: "service-b")

        XCTAssertEqual(defaults.writes.count, 3)
        XCTAssertTrue(defaults.writes.allSatisfy { $0.contains(".lastSession.") && !$0.hasSuffix(".metadata") })
        XCTAssertEqual(local.lastSession(for: "a", service: "service-a"), "s1")
        XCTAssertEqual(local.lastSession(for: "中文", service: "service-a"), "s2")
        XCTAssertEqual(local.lastSession(for: "a", service: "service-b"), "s3")
        XCTAssertEqual(local.state("service-a").lastSession, ["a": "s1", "中文": "s2"])

        defaults.writes = []
        local.setLastSession("s1", for: "a", service: "service-a")
        XCTAssertTrue(defaults.writes.isEmpty)

        let restored = LocalState(defaults: defaults)
        XCTAssertEqual(restored.lastSession(for: "a", service: "service-a"), "s1")
        XCTAssertEqual(restored.lastSession(for: "中文", service: "service-a"), "s2")
        XCTAssertEqual(restored.lastSession(for: "a", service: "service-b"), "s3")

        restored.setLastSession(nil, for: "a", service: "service-a")
        XCTAssertNil(restored.lastSession(for: "a", service: "service-a"))
        XCTAssertNil(restored.state("service-a").lastSession["a"])

        let afterClear = LocalState(defaults: defaults)
        XCTAssertNil(afterClear.lastSession(for: "a", service: "service-a"))
        XCTAssertEqual(afterClear.lastSession(for: "中文", service: "service-a"), "s2")
        XCTAssertEqual(afterClear.lastSession(for: "a", service: "service-b"), "s3")
    }

    func testLastSessionFallsBackToLegacyMetadataAndHonorsClearAcrossRestarts() throws {
        let name = "HermesMacTests-LegacyLastSession-" + UUID().uuidString
        let defaults = try XCTUnwrap(RecordingDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let service = "http://127.0.0.1:9119"
        let metadataKey = "serviceState.v2." + Data(service.utf8).base64EncodedString() + ".metadata"
        var legacy = ServiceState()
        legacy.selectedProfile = "a"
        legacy.profileIcons = ["a": "🦊"]
        legacy.lastSession = ["a": "legacy-a", "b": "legacy-b", "c": "legacy-c"]
        defaults.set(try JSONEncoder().encode(legacy), forKey: metadataKey)
        defaults.writes = []

        let local = LocalState(defaults: defaults)
        XCTAssertEqual(local.lastSession(for: "a", service: service), "legacy-a")
        XCTAssertEqual(local.lastSession(for: "b", service: service), "legacy-b")
        XCTAssertEqual(local.lastSession(for: "c", service: service), "legacy-c")
        XCTAssertEqual(local.state(service).lastSession, ["a": "legacy-a", "b": "legacy-b", "c": "legacy-c"])
        XCTAssertTrue(defaults.writes.isEmpty)

        local.setLastSession("fresh-a", for: "a", service: service)
        local.setLastSession(nil, for: "b", service: service)
        XCTAssertFalse(defaults.writes.contains(metadataKey))

        let restored = LocalState(defaults: defaults)
        XCTAssertEqual(restored.lastSession(for: "a", service: service), "fresh-a")
        XCTAssertNil(restored.lastSession(for: "b", service: service))
        XCTAssertEqual(restored.lastSession(for: "c", service: service), "legacy-c")
        XCTAssertEqual(restored.state(service).selectedProfile, "a")
        XCTAssertEqual(restored.state(service).profileIcons, ["a": "🦊"])

        // Unrelated metadata updates migrate remaining legacy entries and drop cleared tombstones cleanly.
        restored.update(service) { $0.selectedProfile = "c" }
        let migrated = LocalState(defaults: defaults)
        XCTAssertEqual(migrated.lastSession(for: "a", service: service), "fresh-a")
        XCTAssertNil(migrated.lastSession(for: "b", service: service))
        XCTAssertEqual(migrated.lastSession(for: "c", service: service), "legacy-c")
        XCTAssertEqual(migrated.state(service).selectedProfile, "c")
    }

    func testSetLastSessionDoesNotInvalidateMetadataObservation() throws {
        final class AtomicFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.lock(); value = true; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let name = "HermesMacTests-LastSessionObservation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let local = LocalState(defaults: defaults)
        let service = "local"

        let iconsChanged = AtomicFlag()
        let pinnedChanged = AtomicFlag()
        withObservationTracking {
            _ = local.state(service).profileIcons
        } onChange: {
            iconsChanged.set()
        }
        withObservationTracking {
            _ = local.state(service).pinnedSessions
        } onChange: {
            pinnedChanged.set()
        }

        local.setLastSession("s1", for: "a", service: service)
        local.setLastSession("s2", for: "a", service: service)
        local.setLastSession(nil, for: "a", service: service)
        local.update(service) { $0.lastSession["a"] = "s3" }
        XCTAssertFalse(iconsChanged.get())
        XCTAssertFalse(pinnedChanged.get())
        XCTAssertEqual(local.lastSession(for: "a", service: service), "s3")

        local.update(service) { $0.pinnedSessions = ["a": [SessionSummary(id: "s1", title: "Pinned")]] }
        XCTAssertTrue(iconsChanged.get())
        XCTAssertTrue(pinnedChanged.get())
    }

    func testProfileIconPersistsLocallyAndFallsBackToInitial() throws {
        let name = "HermesMacTests-Icon-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppStore(local: LocalState(defaults: defaults))
        XCTAssertNil(store.profileIcon("a"))
        store.setProfileIcon("  🦊 ", for: "a")
        XCTAssertEqual(store.profileIcon("a"), "🦊")
        // One grapheme only, so a pasted sequence cannot overflow the badge.
        store.setProfileIcon("🤖🧪", for: "b")
        XCTAssertEqual(store.profileIcon("b"), "🤖")
        let restored = AppStore(local: LocalState(defaults: defaults))
        XCTAssertEqual(restored.profileIcon("a"), "🦊")
        XCTAssertEqual(restored.profileIcon("b"), "🤖")
        restored.setProfileIcon(nil, for: "a")
        XCTAssertNil(restored.profileIcon("a"))
        XCTAssertNil(AppStore(local: LocalState(defaults: defaults)).profileIcon("a"))
    }

    func testSnapshotRestoresInflightAndApproval() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.snapshot(.object([
            "session_id": .string("runtime"), "running": .bool(true),
            "messages": .array([.object(["role": .string("system"), "content": .string("hidden")])]),
            "inflight": .object(["user": .string("question"), "assistant": .string("partial")]),
            "prompts": .array([.object([
                "kind": .string("approval"),
                "prompt_id": .string("approval"),
                "execution_generation": .number(1)
            ])])
        ]))
        XCTAssertEqual(c.runtimeID, "runtime")
        XCTAssertEqual(c.messages.map(\.text), ["question", "partial"])
        XCTAssertTrue(c.generating)
        XCTAssertEqual(c.approvals.map(\.id), ["approval"])
    }

    func testCanonicalApprovalEventsAndSnapshotPrompts() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.snapshot(.object([
            "session_id": .string("runtime"),
            "running": .bool(true),
            "execution_generation": .number(3),
            "prompts": .array([
                .object([
                    "kind": .string("approval"),
                    "prompt_id": .string("apr-1"),
                    "execution_generation": .number(3),
                    "command": .string("brew upgrade && sudo reboot"),
                    "description": .string("Upgrade and restart"),
                    "choices": .array([.string("once"), .string("deny")])
                ]),
                .object([
                    "kind": .string("clarify"),
                    "prompt_id": .string("clr-1"),
                    "execution_generation": .number(3)
                ])
            ])
        ]))
        XCTAssertEqual(c.approvals.map(\.id), ["apr-1"])
        XCTAssertEqual(c.approvals.first?.promptID, "apr-1")
        XCTAssertEqual(c.approvals.first?.executionGeneration, 3)
        XCTAssertEqual(c.approvals.first?.kind, .command)
        XCTAssertEqual(c.approvals.first?.commandText, "brew upgrade && sudo reboot")

        // Duplicate approval.request event for the same prompt_id is ignored.
        c.apply(type: "approval.request", payload: .object([
            "kind": .string("approval"),
            "prompt_id": .string("apr-1"),
            "execution_generation": .number(3),
            "command": .string("brew upgrade && sudo reboot"),
            "choices": .array([.string("once"), .string("deny")])
        ]), visible: true)
        XCTAssertEqual(c.approvals.count, 1)

        // Second approval.request appends; approval.settled removes only the matching prompt.
        c.apply(type: "approval.request", payload: .object([
            "kind": .string("approval"),
            "prompt_id": .string("apr-2"),
            "execution_generation": .number(4),
            "command": .string("systemctl restart hermes"),
            "choices": .array([.string("once"), .string("session"), .string("deny")])
        ]), visible: true)
        XCTAssertEqual(c.approvals.map(\.id), ["apr-1", "apr-2"])
        XCTAssertEqual(c.executionGeneration, 4)

        c.approvalErrors["apr-1"] = "transient"
        c.apply(type: "approval.settled", payload: .object([
            "prompt_id": .string("apr-1"),
            "execution_generation": .number(3)
        ]), visible: true)
        XCTAssertEqual(c.approvals.map(\.id), ["apr-2"])
        XCTAssertNil(c.approvalErrors["apr-1"])

        c.apply(type: "approval.cancelled", payload: .object([
            "reason": .string("interrupt"),
            "cancelled_count": .number(1),
            "request_ids": .array([.string("apr-2")])
        ]), visible: true)
        XCTAssertTrue(c.approvals.isEmpty)

        let req = HermesRPCRequest.approve(
            profile: "a",
            runtimeID: "runtime",
            executionGeneration: 4,
            promptID: "apr-2",
            choice: "once"
        )
        XCTAssertEqual(req.method, "approval.respond")
        XCTAssertEqual(req.params, [
            "profile": .string("a"),
            "session_id": .string("runtime"),
            "execution_generation": .number(4),
            "prompt_id": .string("apr-2"),
            "choice": .string("once")
        ])
    }
    func testUnconfirmedMessageCannotBeRecoveredWhileServerIsRunning() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("unconfirmed"); c.uncertain = true
        c.snapshot(.object(["session_id": .string("runtime"), "running": .bool(true)]), history: [])
        XCTAssertTrue(c.uncertain)
        XCTAssertNil(c.recoverableMessageID)
        XCTAssertNil(c.recoverUnconfirmedMessage())
    }

    func testUnconfirmedMessageRequiresAuthoritativeHistoryForRecovery() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("unconfirmed"); c.uncertain = true
        c.snapshot(.object(["session_id": .string("runtime"), "messages": .array([])]))
        XCTAssertTrue(c.uncertain)
        XCTAssertNil(c.recoverableMessageID)
        XCTAssertNil(c.recoverUnconfirmedMessage())
    }
    func testMetadataOnlySnapshotPreservesHistoryAndReplacesPartialStream() {
        let c = Conversation(key: ConversationKey(service: "local", profile: "a", storedID: "stored"))
        c.begin("question")
        c.appendStream("partial")
        c.snapshot(.object([
            "session_id": .string("runtime"), "messages_omitted": .bool(true), "running": .bool(true),
            "inflight": .object(["user": .string("question"), "assistant": .string("partial restored")])
        ]))
        XCTAssertEqual(c.messages.map(\.text), ["question", "partial restored"])
        c.snapshot(.object(["session_id": .string("runtime"), "messages_omitted": .bool(true)]))
        XCTAssertEqual(c.messages.map(\.text), ["question", "partial restored"])
        c.apply(type: "message.complete", payload: .object(["text": .string("partial restored")]), visible: true)
        XCTAssertEqual(c.messages.count, 2)
    }

    func testCleanScrollerOptimizationAndTransparentScroller() {
        XCTAssertTrue(TransparentOverlayScroller.isCompatibleWithOverlayScrollers)

        let scroll = OverlayScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        scroll.hasVerticalScroller = true
        let overlayScroller = TransparentOverlayScroller(frame: NSRect(x: 0, y: 0, width: 14, height: 100))
        scroll.verticalScroller = overlayScroller
        scroll.scrollerStyle = .legacy
        XCTAssertEqual(scroll.scrollerStyle, .overlay)
        XCTAssertEqual(scroll.verticalScroller?.scrollerStyle, .overlay)

        // Verify drawing works cleanly without errors
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 14,
            pixelsHigh: 100,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep else { return }
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current = ctx
        overlayScroller.draw(NSRect(x: 0, y: 0, width: 14, height: 100))
        NSGraphicsContext.restoreGraphicsState()
    }

    func testHostingCleanScrollBarsModifier() {
        let view = ScrollView {
            Text("Sample Content")
        }
        .cleanScrollBars()

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 200, height: 200)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        var found: NSScrollView?
        func traverse(_ v: NSView) {
            if let s = v as? NSScrollView { found = s; return }
            for sub in v.subviews { traverse(sub) }
        }
        traverse(hosting)
        XCTAssertNotNil(found)
        XCTAssertEqual(found?.drawsBackground, false)
        XCTAssertEqual(found?.contentView.drawsBackground, false)
        XCTAssertEqual(found?.scrollerStyle, .overlay)
    }

    func testCleanScrollBarsConfiguresEachSiblingScrollViewAndSurvivesLegacyReset() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let view = HStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                Text("Rail")
            }
            .frame(width: 60)

            ScrollView {
                VStack {
                    ForEach(0..<40, id: \.self) { index in
                        Text("Session \(index)")
                    }
                }
            }
            .cleanScrollBars()
            .frame(width: 220)

            ScrollView {
                VStack {
                    ForEach(0..<40, id: \.self) { index in
                        Text("Message \(index)")
                    }
                }
            }
            .cleanScrollBars()
        }

        let hosting = NSHostingView(rootView: view)
        window.contentView = hosting
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        var scrollViews: [NSScrollView] = []
        func collect(_ v: NSView) {
            if let s = v as? NSScrollView {
                scrollViews.append(s)
                return
            }
            for sub in v.subviews { collect(sub) }
        }
        collect(hosting)

        XCTAssertEqual(scrollViews.count, 3)
        let configured = Array(scrollViews.dropFirst())
        for scroll in configured {
            XCTAssertEqual(scroll.scrollerStyle, .overlay)
            XCTAssertEqual(scroll.verticalScroller?.scrollerStyle, .overlay)
            XCTAssertFalse(scroll.drawsBackground)
            XCTAssertFalse(scroll.contentView.drawsBackground)
        }

        // Simulate AppKit resetting scrollerStyle to .legacy (e.g. external mouse preference).
        for scroll in configured {
            scroll.scrollerStyle = .legacy
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        for scroll in configured {
            XCTAssertEqual(scroll.scrollerStyle, .overlay)
            XCTAssertEqual(scroll.verticalScroller?.scrollerStyle, .overlay)
        }
    }

    func testCleanScrollStyleOnlyChangesTheSelectedScrollView() {
        let unrelated = NSScrollView()
        unrelated.drawsBackground = true; unrelated.backgroundColor = .red
        unrelated.contentView.drawsBackground = true; unrelated.contentView.backgroundColor = .blue
        unrelated.scrollerStyle = .legacy
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        CleanScrollViewStyle.configure(scroll)
        XCTAssertTrue(unrelated.drawsBackground)
        XCTAssertEqual(unrelated.backgroundColor, .blue)
        XCTAssertTrue(unrelated.contentView.drawsBackground)
        XCTAssertEqual(unrelated.contentView.backgroundColor, .blue)
        XCTAssertEqual(unrelated.scrollerStyle, .legacy)
        XCTAssertEqual(scroll.scrollerStyle, .overlay)
        XCTAssertFalse(scroll.drawsBackground)
        XCTAssertEqual(scroll.backgroundColor, .clear)
        XCTAssertFalse(scroll.contentView.drawsBackground)
        XCTAssertEqual(scroll.contentView.backgroundColor, .clear)
    }

    func testApprovalKindAndExtendedFields() {
        let access = Approval(id: "a1", params: .object([
            "kind": .string("access"),
            "description": .string("Read workspace folder"),
            "path": .string(" /tmp/project "),
            "access": .string("read_write"),
            "risk": .string("Allows editing files"),
            "choices": .array([.string("once"), .string("session"), .string("always"), .string("deny")])
        ]))
        XCTAssertEqual(access.kind, .access)
        XCTAssertEqual(access.pathText, "/tmp/project")
        XCTAssertEqual(access.accessLevel, "read_write")
        XCTAssertEqual(access.riskText, "Allows editing files")
        XCTAssertEqual(access.choices, ["once", "session", "always", "deny"])

        let network = Approval(id: "a2", params: .object([
            "kind": .string("network"),
            "host": .string("api.example.com"),
            "label": .string("Example API"),
            "choices": .array([.string("once"), .string("deny")])
        ]))
        XCTAssertEqual(network.kind, .network)
        XCTAssertEqual(network.hostText, "api.example.com")
        XCTAssertEqual(network.labelText, "Example API")

        let legacy = Approval(id: "a3", params: .object([
            "command": .string("rm -rf /tmp/foo")
        ]))
        XCTAssertEqual(legacy.kind, .command)
        XCTAssertEqual(legacy.commandText, "rm -rf /tmp/foo")
    }

    func testCodeMetricsCacheNoWrapFastPathAndMultiWidthCaching() {
        CodeMetricsCache.clearSharedCache()
        let samples = [
            "",
            "let x = 1",
            "a\nb\nc",
            "a\nb\n",
            "a\r\nb\r\n",
            "\tlet item = \"中文\" // 注释",
            "第一行中文\n第二行\u{2028}第三行"
        ]
        let availableWidth: CGFloat = 520
        let innerWidth = availableWidth - CodeContentView.inset * 2

        for fontSize: CGFloat in [11.5, 12.5, 18.0] {
            let attributes = CodeContentView.textAttributes(fontSize: fontSize, wrapLines: true)
            for sample in samples {
                CodeMetricsCache.clearSharedCache()
                let fastHeight = CodeContentView.wrappedViewportHeight(
                    for: sample,
                    fontSize: fontSize,
                    width: availableWidth
                )
                let exactHeight = min(
                    CodeContentView.maximumHeight,
                    CodeWrapMeasurer.shared.measureHeight(
                        for: sample,
                        fontSize: fontSize,
                        innerWidth: innerWidth,
                        attributes: attributes
                    )
                )
                XCTAssertEqual(fastHeight, exactHeight, accuracy: 1.0,
                               "Fast path height mismatch for \(sample.debugDescription) at \(fontSize)pt")
                XCTAssertTrue(CodeMetricsCache.hasSharedCacheEntry(for: sample))
            }
        }

        // Multi-width caching retains multiple proposals without thrashing.
        CodeMetricsCache.clearSharedCache()
        let snippet = String(repeating: "let value = compute(index: 1); ", count: 6)
        let widths: [CGFloat] = [240, 320, 480, 640]
        let heights = widths.map { CodeContentView.wrappedViewportHeight(for: snippet, fontSize: 12.5, width: $0) }
        XCTAssertTrue(CodeMetricsCache.hasSharedCacheEntry(for: snippet))
        for (width, expected) in zip(widths, heights) {
            XCTAssertEqual(
                CodeMetricsCache.wrappedMetrics(for: snippet, fontSize: 12.5, quantizedWidth: (width * 2).rounded() / 2)?.viewportHeight,
                expected
            )
        }

        // Oversized blocks skip process-wide shared cache retention.
        let oversized = String(repeating: "x", count: CodeMetricsCache.maxCachedUTF8Bytes + 128)
        _ = CodeContentView.wrappedViewportHeight(for: oversized, fontSize: 12.5, width: 400)
        XCTAssertFalse(CodeMetricsCache.hasSharedCacheEntry(for: oversized))
    }

    func testCodeScrollViewShouldForwardScrollWheelMatrix() {
        typealias Scroll = CodeContentView.CodeScrollView

        // Neither axis scrollable -> always forward.
        XCTAssertTrue(Scroll.shouldForwardScrollWheel(deltaX: 0, deltaY: 10, hasHorizontalScroller: false, hasVerticalScroller: false))
        XCTAssertTrue(Scroll.shouldForwardScrollWheel(deltaX: 10, deltaY: 0, hasHorizontalScroller: false, hasVerticalScroller: false))
        XCTAssertTrue(Scroll.shouldForwardScrollWheel(deltaX: 0, deltaY: 0, hasHorizontalScroller: false, hasVerticalScroller: false))

        // Vertical-only scrollable -> consume vertical, forward horizontal.
        XCTAssertFalse(Scroll.shouldForwardScrollWheel(deltaX: 1, deltaY: 5, hasHorizontalScroller: false, hasVerticalScroller: true))
        XCTAssertTrue(Scroll.shouldForwardScrollWheel(deltaX: 8, deltaY: 2, hasHorizontalScroller: false, hasVerticalScroller: true))
        XCTAssertFalse(Scroll.shouldForwardScrollWheel(deltaX: 4, deltaY: 4, hasHorizontalScroller: false, hasVerticalScroller: true))

        // Horizontal-only scrollable -> forward vertical, consume horizontal.
        XCTAssertTrue(Scroll.shouldForwardScrollWheel(deltaX: 1, deltaY: 5, hasHorizontalScroller: true, hasVerticalScroller: false))
        XCTAssertFalse(Scroll.shouldForwardScrollWheel(deltaX: 8, deltaY: 2, hasHorizontalScroller: true, hasVerticalScroller: false))
        XCTAssertTrue(Scroll.shouldForwardScrollWheel(deltaX: 4, deltaY: 4, hasHorizontalScroller: true, hasVerticalScroller: false))

        // Both axes scrollable -> consume both.
        XCTAssertFalse(Scroll.shouldForwardScrollWheel(deltaX: 1, deltaY: 5, hasHorizontalScroller: true, hasVerticalScroller: true))
        XCTAssertFalse(Scroll.shouldForwardScrollWheel(deltaX: 8, deltaY: 2, hasHorizontalScroller: true, hasVerticalScroller: true))
    }

    func testConversationHasMessagesTransitions() {
        let conversation = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "has-msg"))
        XCTAssertFalse(conversation.hasMessages)

        conversation.begin("hello")
        XCTAssertTrue(conversation.hasMessages)

        conversation.appendStream("world")
        XCTAssertTrue(conversation.hasMessages)

        conversation.messages = []
        XCTAssertFalse(conversation.hasMessages)

        conversation.snapshot(.object(["session_id": .string("s1")]), history: [
            Message(id: "m1", role: "user", text: "q")
        ])
        XCTAssertTrue(conversation.hasMessages)

        conversation.snapshot(.object(["session_id": .string("s1")]), history: [])
        XCTAssertFalse(conversation.hasMessages)
    }
}

