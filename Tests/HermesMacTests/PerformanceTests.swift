import XCTest
import SwiftUI
import AppKit
@testable import HermesMac

@MainActor final class PerformanceTests: XCTestCase {
    func testTranscriptResizePreservesReadingPositionAndStreamingFollow() async throws {
        _ = NSApplication.shared
        let name = "HermesResizeTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppStore(local: LocalState(defaults: defaults))
        store.selectedProfile = "fixture"
        store.selectedSession = "resize"
        let key = try XCTUnwrap(store.currentKey)
        let conversation = Conversation(key: key)
        conversation.messages = (0..<12).map { index in
            Message(id: "reply-\(index)", role: "assistant",
                    text: String(repeating: "调整窗口时保留阅读位置，回复正文应该正常换行。\n", count: 4))
        }
        store.conversations[key] = conversation
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(store: store))
        window.orderBack(nil)
        defer { window.close() }
        await settle(window)
        let scroll = try XCTUnwrap(scrollViews(in: try XCTUnwrap(window.contentView))
            .max { $0.bounds.height < $1.bounds.height })
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.height, scroll.bounds.height * 2)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 5)

        scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle(window)
        conversation.generating = true
        conversation.messages[11].text += "新增回复内容。\n"
        await settle(window)
        XCTAssertLessThan(scroll.documentVisibleRect.maxY, document.bounds.maxY - 100,
                          "Streaming must not pull a reader back to the bottom")

        window.setContentSize(NSSize(width: 540, height: 560))
        await settle(window)
        XCTAssertLessThan(scroll.documentVisibleRect.maxY, document.bounds.maxY - 100)

        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.maxY - scroll.contentSize.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle(window)
        conversation.messages[11].text += String(repeating: "继续跟随新回复。\n", count: 5)
        await settle(window)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 5,
                       "Returning to the bottom must resume following streamed text")
    }

    private func drainMainRunLoop() {
        RunLoop.main.run(until: Date())
    }

    private func settle(_ window: NSWindow) async {
        for _ in 0..<8 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    func testLongTranscriptAssemblyPerformance() {
        let conversation = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "long"))
        for index in 0..<1_000 {
            let user = Message(id: "user-\(index)", role: "user", text: "Question \(index)")
            conversation.messages.append(user)
            conversation.messages.append(Message(id: "reply-\(index)", role: "assistant", text: "Answer \(index)"))
            conversation.toolActivities.append(ToolActivity(id: "activity-\(index)", afterMessageID: user.id,
                tools: [ToolCall(id: "tool-\(index)", name: "read", details: "result", complete: true)]))
        }
        measure {
            for _ in 0..<10 {
                XCTAssertEqual(conversation.entries.count, 3_000)
            }
        }
    }

    func testConversationViewPoolKeepAliveAndLRUEviction() {
        let keys = (0..<5).map {
            ConversationKey(service: "fixture", profile: "a", storedID: "s-\($0)")
        }
        var pool = ConversationViewPool(capacity: 4)
        var valid = Set(keys)

        for index in 0..<4 {
            pool.update(activeKey: keys[index], validKeys: valid)
        }
        XCTAssertEqual(pool.accessOrder, Array(keys[0..<4]))
        XCTAssertEqual(Set(pool.mountedKeys), Set(keys[0..<4]))

        // Re-activating key 0 refreshes its LRU recency without duplicating mounted entries.
        pool.update(activeKey: keys[0], validKeys: valid)
        XCTAssertEqual(pool.accessOrder, [keys[1], keys[2], keys[3], keys[0]])
        XCTAssertEqual(pool.mountedKeys.count, 4)

        // Adding key 4 exceeds capacity (4) and evicts least-recently-used key 1.
        pool.update(activeKey: keys[4], validKeys: valid)
        XCTAssertEqual(pool.accessOrder, [keys[2], keys[3], keys[0], keys[4]])
        XCTAssertEqual(Set(pool.mountedKeys), Set([keys[2], keys[3], keys[0], keys[4]]))

        // Pure resolution previews the updated mounted set without mutating the pool.
        let preview = pool.resolvedMountedKeys(activeKey: keys[1]) { valid.contains($0) }
        XCTAssertEqual(Set(preview), Set([keys[3], keys[0], keys[4], keys[1]]))
        XCTAssertEqual(Set(pool.mountedKeys), Set([keys[2], keys[3], keys[0], keys[4]]))

        // Removing key 2 from valid conversations prunes it immediately.
        valid.remove(keys[2])
        pool.update(activeKey: nil, validKeys: valid)
        XCTAssertEqual(pool.accessOrder, [keys[3], keys[0], keys[4]])
        XCTAssertEqual(Set(pool.mountedKeys), Set([keys[3], keys[0], keys[4]]))
    }

    func testSessionSwitchPreservesScrollPositionAndEvictsOldestPane() async throws {
        _ = NSApplication.shared
        let name = "HermesPoolSwitchTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppStore(local: LocalState(defaults: defaults))
        store.selectedProfile = "fixture"

        let keys = (0..<5).map { index in
            ConversationKey(service: store.service, profile: "fixture", storedID: "pool-\(index)")
        }
        for (sessionIndex, key) in keys.enumerated() {
            let conversation = Conversation(key: key)
            conversation.messages = (0..<12).map { msgIndex in
                Message(
                    id: "pool-\(sessionIndex)-msg-\(msgIndex)",
                    role: "assistant",
                    text: String(repeating: "会话 \(sessionIndex) 第 \(msgIndex) 条长文本，用于撑开滚动视图高度。\n", count: 4)
                )
            }
            store.conversations[key] = conversation
        }

        store.selectedSession = keys[0].storedID
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(store: store))
        window.orderBack(nil)
        defer { window.close() }

        func transcriptScrollViews() throws -> [NSScrollView] {
            let root = try XCTUnwrap(window.contentView)
            return scrollViews(in: root).filter { $0.bounds.height >= 400 }
        }

        await settle(window)
        let firstScroll = try XCTUnwrap(try transcriptScrollViews().first)
        let firstDocument = try XCTUnwrap(firstScroll.documentView)
        XCTAssertGreaterThan(firstDocument.bounds.height, firstScroll.bounds.height * 2)
        XCTAssertEqual(firstScroll.documentVisibleRect.maxY, firstDocument.bounds.maxY, accuracy: 5)

        // Scroll session 0 up away from the bottom.
        firstScroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        firstScroll.reflectScrolledClipView(firstScroll.contentView)
        await settle(window)
        XCTAssertLessThan(firstScroll.documentVisibleRect.maxY, firstDocument.bounds.maxY - 100)

        // Switch to session 1: session 0 remains mounted in the pool, session 1 starts at bottom.
        store.selectedSession = keys[1].storedID
        await settle(window)
        let twoPanes = try transcriptScrollViews()
        XCTAssertEqual(twoPanes.count, 2)
        let secondScroll = try XCTUnwrap(twoPanes.first { $0 !== firstScroll })
        let secondDocument = try XCTUnwrap(secondScroll.documentView)
        XCTAssertEqual(secondScroll.documentVisibleRect.maxY, secondDocument.bounds.maxY, accuracy: 5)

        // Switch back to session 0: same NSScrollView instance and reading position are preserved.
        store.selectedSession = keys[0].storedID
        await settle(window)
        let backToFirst = try transcriptScrollViews()
        XCTAssertEqual(backToFirst.count, 2)
        XCTAssertTrue(backToFirst.contains { $0 === firstScroll })
        XCTAssertLessThan(firstScroll.documentVisibleRect.maxY, firstDocument.bounds.maxY - 100,
                          "Switching back to a pooled session must preserve its scroll position")

        // Open sessions 2, 3, 4: mounted transcript panes stay capped at pool capacity 4.
        for index in 2...4 {
            store.selectedSession = keys[index].storedID
            await settle(window)
        }
        let cappedPanes = try transcriptScrollViews()
        XCTAssertEqual(cappedPanes.count, 4)

        // Switching to empty state (new session) hides pooled panes without destroying them.
        store.newSession()
        await settle(window)
        let hiddenPanes = try transcriptScrollViews()
        XCTAssertEqual(hiddenPanes.count, 4)
        if let hitView = window.contentView?.hitTest(NSPoint(x: 450, y: 350)) {
            XCTAssertFalse(hiddenPanes.contains { hitView.isDescendant(of: $0) },
                           "Empty state must not be obstructed by hidden pooled panes")
        }

        // Deleting a pooled conversation prunes its kept pane.
        store.conversations.removeValue(forKey: keys[4])
        await settle(window)
        XCTAssertEqual(try transcriptScrollViews().count, 3)
    }

    func testSessionSwitchBenchmark() async throws {
        _ = NSApplication.shared
        let name = "HermesSwitchBench-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppStore(local: LocalState(defaults: defaults))
        store.selectedProfile = "fixture"

        let keys = (0..<5).map { index in
            ConversationKey(service: store.service, profile: "fixture", storedID: "session-\(index)")
        }
        for (sessionIndex, key) in keys.enumerated() {
            let conversation = Conversation(key: key)
            conversation.runtimeID = "runtime-\(sessionIndex)"
            conversation.messages = (0..<20).map { msgIndex in
                if msgIndex.isMultiple(of: 2) {
                    return Message(
                        id: "s\(sessionIndex)-u\(msgIndex)",
                        role: "user",
                        text: "第 \(sessionIndex)-\(msgIndex) 轮：**请整理对比方案**并给出 `Swift` 示例与 [文档](https://example.com/\(sessionIndex)/\(msgIndex))。"
                    )
                } else {
                    return Message(
                        id: "s\(sessionIndex)-a\(msgIndex)",
                        role: "assistant",
                        text: """
                        ### 分析结论 \(sessionIndex)-\(msgIndex)
                        - **核心要点：**保持主线程响应，避免重复解析与重建。
                        - 详细信息见 `CacheKey_\(sessionIndex)_\(msgIndex)` 与 [参考资料](https://example.com/ref/\(sessionIndex)/\(msgIndex))。

                        | 模块 | 耗时 (ms) | 状态 |
                        |---|---:|:---:|
                        | 解析 \(sessionIndex)-\(msgIndex) | \(12 + msgIndex) | **已优化** |
                        | 排版 \(sessionIndex)-\(msgIndex) | \(8 + msgIndex) | 正常 |

                        ```swift
                        struct SessionMetric_\(sessionIndex)_\(msgIndex) {
                            let id = "\(sessionIndex)-\(msgIndex)"
                            let count = \(msgIndex * 10)
                        }
                        ```
                        """
                    )
                }
            }
            store.conversations[key] = conversation
        }

        store.selectedSession = keys[0].storedID
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(store: store))
        window.orderBack(nil)
        defer { window.close() }

        func flushUI() async {
            for _ in 0..<4 {
                await Task.yield()
                drainMainRunLoop()
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }

        await flushUI()
        // Warm up session 1 too before measuring ping-pong switches.
        store.selectedSession = keys[1].storedID
        await flushUI()

        let pingPongStart = CFAbsoluteTimeGetCurrent()
        for step in 0..<10 {
            let target = keys[step.isMultiple(of: 2) ? 0 : 1].storedID
            store.selectedSession = target
            await flushUI()
        }
        let pingPongElapsedMs = (CFAbsoluteTimeGetCurrent() - pingPongStart) * 1000.0

        // Open sessions 2, 3, 4 (with pool capacity 4, session 0 is evicted), then reopen session 0.
        for index in 2...4 {
            store.selectedSession = keys[index].storedID
            await flushUI()
        }
        let reopenStart = CFAbsoluteTimeGetCurrent()
        store.selectedSession = keys[0].storedID
        await flushUI()
        let reopenElapsedMs = (CFAbsoluteTimeGetCurrent() - reopenStart) * 1000.0

        print(String(format: "BENCHMARK pingPong10=%.2fms (avg=%.2fms) reopenEvicted=%.2fms",
                     pingPongElapsedMs, pingPongElapsedMs / 10.0, reopenElapsedMs))
    }
}
