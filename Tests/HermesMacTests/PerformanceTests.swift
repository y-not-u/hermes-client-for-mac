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

    func testCodeBlockHeavyTranscriptBenchmark() async throws {
        _ = NSApplication.shared
        let name = "HermesCodeHeavyBench-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: CodeBlockDisplay.wrapKey)

        let store = AppStore(local: LocalState(defaults: defaults))
        store.selectedProfile = "fixture"
        store.selectedSession = "code-heavy"
        let key = try XCTUnwrap(store.currentKey)
        let conversation = Conversation(key: key)
        conversation.runtimeID = "runtime-code-heavy"

        func shortBlock(_ index: Int) -> String {
            switch index % 3 {
            case 0:
                return "```text\nHermesMac/Views/MarkdownView.swift:\(100 + index)\n```"
            case 1:
                return "```sh\n$ git rev-parse --short HEAD\n9f8c7a\(index)\n```"
            default:
                return "```json\n{\"status\": \"ok\", \"count\": \(index)}\n```"
            }
        }

        func mediumBlock(_ index: Int) -> String {
            let lines = (0..<14).map { line in
                "\tlet entry_\(line) = \"模块_\(index)_字段_\(line)\" // tab & CJK 混合对齐测试"
            }.joined(separator: "\n")
            return "```swift\nfunc processBatch_\(index)() {\n\(lines)\n}\n```"
        }

        func tallWideBlock(_ index: Int) -> String {
            let longLine = String(repeating: "let payloadSegment_\(index) = \"value_\(index)\"; ", count: 8)
            let body = (0..<78).map { line in
                if line % 15 == 0 {
                    return "\(longLine) // line \(line)"
                }
                return "    let line_\(line) = computeMetric(index: \(index), step: \(line))"
            }.joined(separator: "\n")
            return "```swift\n// Tall & wide block \(index)\n\(body)\n```"
        }

        // Construct 30 messages containing 60 code blocks total:
        // - 35 short (1-3 lines)
        // - 15 medium (12-20 lines with CJK & tabs)
        // - 10 tall/wide (80 lines + long lines)
        var shortCursor = 0
        var mediumCursor = 0
        var tallCursor = 0
        var messages: [Message] = []
        messages.reserveCapacity(30)

        for turn in 0..<15 {
            let userText: String
            if turn < 5 {
                userText = "请检查第 \(turn) 组片段：\n\n\(shortBlock(shortCursor))"
                shortCursor += 1
            } else {
                userText = "请优化第 \(turn) 轮的代码块渲染性能与内存占用。"
            }
            messages.append(Message(id: "u-\(turn)", role: "user", text: userText))

            var sections: [String] = ["### 第 \(turn) 轮诊断结果"]
            // Each assistant message gets 2 short blocks (= 30 short + 5 in user = 35 short).
            sections.append(shortBlock(shortCursor))
            shortCursor += 1
            sections.append(shortBlock(shortCursor))
            shortCursor += 1

            // Each assistant message gets 1 medium block (= 15 medium).
            sections.append(mediumBlock(mediumCursor))
            mediumCursor += 1

            // First 10 assistant messages get 1 tall/wide block (= 10 tall/wide).
            if tallCursor < 10 {
                sections.append(tallWideBlock(tallCursor))
                tallCursor += 1
            }
            messages.append(Message(id: "a-\(turn)", role: "assistant", text: sections.joined(separator: "\n\n")))
        }
        XCTAssertEqual(messages.count, 30)
        XCTAssertEqual(shortCursor, 35)
        XCTAssertEqual(mediumCursor, 15)
        XCTAssertEqual(tallCursor, 10)
        conversation.messages = messages
        store.conversations[key] = conversation

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }

        func flushUI() async {
            for _ in 0..<4 {
                await Task.yield()
                drainMainRunLoop()
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }

        func countCodeTextViews(in view: NSView) -> Int {
            var count = 0
            func walk(_ current: NSView) {
                if let scroll = current as? NSScrollView,
                   let text = scroll.documentView as? NSTextView,
                   !text.isEditable {
                    count += 1
                }
                current.subviews.forEach(walk)
            }
            walk(view)
            return count
        }

        // 1. mountMs
        let mountStart = CFAbsoluteTimeGetCurrent()
        window.contentView = NSHostingView(rootView: ChatView(store: store).defaultAppStorage(defaults))
        await flushUI()
        let mountMs = (CFAbsoluteTimeGetCurrent() - mountStart) * 1000.0

        let rootView = try XCTUnwrap(window.contentView)
        var peakLiveCodeTextViews = countCodeTextViews(in: rootView)

        let transcriptScroll = try XCTUnwrap(
            scrollViews(in: rootView)
                .filter { !($0.documentView is NSTextView) }
                .max { $0.bounds.height < $1.bounds.height }
        )
        let document = try XCTUnwrap(transcriptScroll.documentView)
        let maxOffsetY = max(0, document.bounds.height - transcriptScroll.contentSize.height)
        XCTAssertGreaterThan(maxOffsetY, 1000, "Transcript must be scrollable for viewport benchmark")

        // 2 & 3. scrollSweepMs + peakLiveCodeTextViews (bottom -> top -> bottom in ~16 steps)
        let sweepStart = CFAbsoluteTimeGetCurrent()
        let halfSteps = 8
        for step in 0...halfSteps {
            let fraction = 1.0 - (Double(step) / Double(halfSteps))
            transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: maxOffsetY * fraction))
            transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
            await flushUI()
            peakLiveCodeTextViews = max(peakLiveCodeTextViews, countCodeTextViews(in: rootView))
        }
        for step in 1...halfSteps {
            let fraction = Double(step) / Double(halfSteps)
            transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: maxOffsetY * fraction))
            transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
            await flushUI()
            peakLiveCodeTextViews = max(peakLiveCodeTextViews, countCodeTextViews(in: rootView))
        }
        let scrollSweepMs = (CFAbsoluteTimeGetCurrent() - sweepStart) * 1000.0

        // 4. resizeMs (10 resize steps alternating 900x700 <-> 540x620)
        let resizeStart = CFAbsoluteTimeGetCurrent()
        for step in 0..<10 {
            let size = step.isMultiple(of: 2) ? NSSize(width: 540, height: 620) : NSSize(width: 900, height: 700)
            window.setContentSize(size)
            await flushUI()
        }
        let resizeMs = (CFAbsoluteTimeGetCurrent() - resizeStart) * 1000.0

        // 5. wrapToggleMs (true -> false -> true)
        let wrapStart = CFAbsoluteTimeGetCurrent()
        defaults.set(false, forKey: CodeBlockDisplay.wrapKey)
        await flushUI()
        defaults.set(true, forKey: CodeBlockDisplay.wrapKey)
        await flushUI()
        let wrapToggleMs = (CFAbsoluteTimeGetCurrent() - wrapStart) * 1000.0

        // 6. streamMs (20 streaming deltas to last assistant message, including open fenced code block)
        conversation.generating = true
        let lastIndex = conversation.messages.count - 1
        let streamDeltas: [String] = [
            "\n\n### 流式代码生成\n```swift\n",
            "func streamStep0() {\n",
            "    let a = 1\n",
            "    let b = 2\n",
            "    print(a + b)\n",
            "}\n",
            "let token1 = \"alpha\"\n",
            "let token2 = \"beta\"\n",
            "let token3 = \"gamma\"\n",
            "let token4 = \"delta\"\n",
            "let token5 = \"epsilon\"\n",
            "let token6 = \"zeta\"\n",
            "let token7 = \"eta\"\n",
            "let token8 = \"theta\"\n",
            "let token9 = \"iota\"\n",
            "let token10 = \"kappa\"\n",
            "let token11 = \"lambda\"\n",
            "let token12 = \"mu\"\n",
            "let token13 = \"nu\"\n",
            "```\n"
        ]
        let streamStart = CFAbsoluteTimeGetCurrent()
        for delta in streamDeltas {
            conversation.messages[lastIndex].text += delta
            await flushUI()
        }
        let streamMs = (CFAbsoluteTimeGetCurrent() - streamStart) * 1000.0

        print(String(
            format: "CODE_BENCHMARK mountMs=%.2f peakLiveCodeTextViews=%d scrollSweepMs=%.2f resizeMs=%.2f wrapToggleMs=%.2f streamMs=%.2f",
            mountMs, peakLiveCodeTextViews, scrollSweepMs, resizeMs, wrapToggleMs, streamMs
        ))
        XCTAssertLessThanOrEqual(peakLiveCodeTextViews, 20,
                                 "Viewport virtualization must keep live code text views tightly bounded")
    }

    func testCodeBlockViewportVirtualizationAndRecycling() async throws {
        _ = NSApplication.shared
        let name = "HermesCodeVirtTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: CodeBlockDisplay.wrapKey)

        let store = AppStore(local: LocalState(defaults: defaults))
        store.selectedProfile = "fixture"
        store.selectedSession = "code-virt"
        let key = try XCTUnwrap(store.currentKey)
        let conversation = Conversation(key: key)

        var messages: [Message] = []
        for turn in 0..<20 {
            let marker = "TURN_MARKER_\(turn)"
            let blockA = "```swift\n// \(marker) short\nlet val = \(turn)\n```"
            let blockB = "```sh\necho \(marker)\n```"
            let tallBody = (0..<80).map { "    let line_\($0) = \(turn * 100 + $0)" }.joined(separator: "\n")
            let blockC = "```swift\n// \(marker) tall\n\(tallBody)\n```"
            messages.append(Message(
                id: "virt-\(turn)",
                role: turn.isMultiple(of: 2) ? "user" : "assistant",
                text: "\(blockA)\n\n\(blockB)\n\n\(blockC)"
            ))
        }
        // 20 messages * 3 code blocks = 60 code blocks total.
        conversation.messages = messages
        store.conversations[key] = conversation

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(store: store).defaultAppStorage(defaults))
        window.orderBack(nil)
        defer { window.close() }

        func flushUI() async {
            for _ in 0..<5 {
                await Task.yield()
                drainMainRunLoop()
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }

        func liveCodeScrolls(in view: NSView) -> [CodeContentView.CodeScrollView] {
            var result: [CodeContentView.CodeScrollView] = []
            func walk(_ current: NSView) {
                if let scroll = current as? CodeContentView.CodeScrollView,
                   scroll.documentView is CodeContentView.CodeTextView {
                    result.append(scroll)
                }
                current.subviews.forEach(walk)
            }
            walk(view)
            return result
        }

        await flushUI()
        let root = try XCTUnwrap(window.contentView)
        let transcriptScroll = try XCTUnwrap(
            scrollViews(in: root)
                .filter { !($0.documentView is NSTextView) }
                .max { $0.bounds.height < $1.bounds.height }
        )
        let document = try XCTUnwrap(transcriptScroll.documentView)
        let maxOffsetY = max(0, document.bounds.height - transcriptScroll.contentSize.height)
        XCTAssertGreaterThan(maxOffsetY, 3000)

        let initialScrolls = liveCodeScrolls(in: root)
        XCTAssertGreaterThan(initialScrolls.count, 0)
        XCTAssertLessThanOrEqual(initialScrolls.count, 20)

        // Pick the bottom-most scrollable tall code block (TURN_MARKER_19 tall) and scroll it internally.
        let bottomTallScroll = try XCTUnwrap(
            initialScrolls.first {
                ($0.documentView as? NSTextView)?.string.contains("TURN_MARKER_19 tall") == true
            }
        )
        XCTAssertTrue(bottomTallScroll.hasVerticalScroller)
        bottomTallScroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        bottomTallScroll.reflectScrolledClipView(bottomTallScroll.contentView)
        XCTAssertEqual(bottomTallScroll.contentView.bounds.origin.y, 120, accuracy: 2)

        // Scroll transcript to top: top blocks materialize, bottom tall block is detached/recycled.
        transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
        await flushUI()

        let topScrolls = liveCodeScrolls(in: root)
        XCTAssertGreaterThan(topScrolls.count, 0)
        XCTAssertLessThanOrEqual(topScrolls.count, 20)
        XCTAssertTrue(topScrolls.contains { ($0.documentView as? NSTextView)?.string.contains("TURN_MARKER_0") == true })
        XCTAssertFalse(topScrolls.contains { ($0.documentView as? NSTextView)?.string.contains("TURN_MARKER_19 tall") == true })

        // Scroll back to bottom: bottom tall block re-materializes with its inner scroll offset preserved.
        transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: maxOffsetY))
        transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
        await flushUI()

        let restoredScroll = try XCTUnwrap(
            liveCodeScrolls(in: root).first {
                ($0.documentView as? NSTextView)?.string.contains("TURN_MARKER_19 tall") == true
            }
        )
        XCTAssertEqual(restoredScroll.contentView.bounds.origin.y, 120, accuracy: 2,
                       "Inner scroll offset must be preserved across recycle and remount")

        // Eviction guard 1: active text selection prevents eviction when scrolled away.
        let selectedText = try XCTUnwrap(restoredScroll.documentView as? CodeContentView.CodeTextView)
        selectedText.setSelectedRange(NSRange(location: 0, length: 12))
        transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
        await flushUI()
        XCTAssertTrue(liveCodeScrolls(in: root).contains {
            ($0.documentView as? NSTextView)?.string.contains("TURN_MARKER_19 tall") == true
        }, "Code block with active selection must not be evicted")

        // Clear selection -> now it can be evicted.
        selectedText.setSelectedRange(NSRange(location: 0, length: 0))
        transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: 1))
        transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
        await flushUI()
        XCTAssertFalse(liveCodeScrolls(in: root).contains {
            ($0.documentView as? NSTextView)?.string.contains("TURN_MARKER_19 tall") == true
        })

        // Eviction guard 2: first responder status prevents eviction when scrolled away.
        let topBlockText = try XCTUnwrap(
            liveCodeScrolls(in: root).first {
                ($0.documentView as? NSTextView)?.string.contains("TURN_MARKER_0") == true
            }?.documentView as? CodeContentView.CodeTextView
        )
        let topBlockSnippet = topBlockText.string
        XCTAssertTrue(window.makeFirstResponder(topBlockText))
        XCTAssertTrue(window.firstResponder === topBlockText)
        transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: maxOffsetY))
        transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
        await flushUI()
        XCTAssertTrue(liveCodeScrolls(in: root).contains {
            ($0.documentView as? NSTextView)?.string == topBlockSnippet
        }, "First responder code block must not be evicted")
    }

    func testRichMarkdownTranscriptScrollBenchmark() async throws {
        _ = NSApplication.shared
        let name = "HermesRichScrollBench-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: CodeBlockDisplay.wrapKey)

        let store = AppStore(local: LocalState(defaults: defaults))
        store.selectedProfile = "fixture"
        store.selectedSession = "rich-scroll"
        let key = try XCTUnwrap(store.currentKey)
        let conversation = Conversation(key: key)
        conversation.runtimeID = "runtime-rich-scroll"

        var messages: [Message] = []
        messages.reserveCapacity(60)
        for turn in 0..<30 {
            messages.append(Message(
                id: "rich-u-\(turn)",
                role: "user",
                text: "第 \(turn) 轮问题：请分析 **滚动性能** 与 `MarkdownRichTextView` 的排版表现。"
            ))
            messages.append(Message(
                id: "rich-a-\(turn)",
                role: "assistant",
                text: """
                ### 第 \(turn) 轮分析报告
                这一段包含**加粗强调**、`内联代码`、以及 [参考文档](https://example.com/doc/\(turn))。

                - 第一条要点：使用虚拟化容器只挂载视口附近的消息行。
                - 第二条要点：合并连续 Markdown 文本行为单个可自由选择的视图。
                - 第三条要点：非滚动代码块使用 CoreText 缓存绘制。

                > 引用说明：长对话滚动时应保持低帧耗时与稳定内存占用。

                ```swift
                struct Metric_\(turn) {
                    let frameBudgetMs = 8.3
                    let turnIndex = \(turn)
                }
                ```
                """
            ))
        }
        conversation.messages = messages
        store.conversations[key] = conversation

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }

        func flushUI() async {
            for _ in 0..<4 {
                await Task.yield()
                drainMainRunLoop()
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }

        let mountStart = CFAbsoluteTimeGetCurrent()
        window.contentView = NSHostingView(rootView: ChatView(store: store).defaultAppStorage(defaults))
        await flushUI()
        let mountMs = (CFAbsoluteTimeGetCurrent() - mountStart) * 1000.0

        let rootView = try XCTUnwrap(window.contentView)
        let transcriptScroll = try XCTUnwrap(
            scrollViews(in: rootView)
                .filter { !($0.documentView is NSTextView) }
                .max { $0.bounds.height < $1.bounds.height }
        )
        let document = try XCTUnwrap(transcriptScroll.documentView)
        let maxOffsetY = max(0, document.bounds.height - transcriptScroll.contentSize.height)
        XCTAssertGreaterThan(maxOffsetY, 3000)

        // Measure 40 smooth scroll steps (bottom -> top -> bottom) measuring direct scroll + layout CPU time.
        let steps = 20
        let cpuStart = CFAbsoluteTimeGetCurrent()
        for step in 0...steps {
            let fraction = 1.0 - (Double(step) / Double(steps))
            transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: maxOffsetY * fraction))
            transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        for step in 1...steps {
            let fraction = Double(step) / Double(steps)
            transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: maxOffsetY * fraction))
            transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let scrollCPUMs = (CFAbsoluteTimeGetCurrent() - cpuStart) * 1000.0
        let avgStepMs = scrollCPUMs / Double(steps * 2 + 1)

        print(String(
            format: "RICH_SCROLL_BENCHMARK messages=%d mountMs=%.2f scrollCPU41StepsMs=%.2f avgStepMs=%.2f",
            messages.count, mountMs, scrollCPUMs, avgStepMs
        ))
        // Guard against catastrophic regression without flaking on slower shared CI VMs.
        XCTAssertLessThan(avgStepMs, 100.0, "Smooth scroll step CPU time must stay bounded")
        XCTAssertLessThanOrEqual(
            document.subviews.count,
            VirtualizedTranscriptView.warmNativeRowLimit + 4,
            "Virtualized transcript must keep mounted rows strictly bounded"
        )
    }

    func testFreeMouseCrossBlockTextSelectionAndCopy() async throws {
        _ = NSApplication.shared
        let name = "HermesSelectionTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: CodeBlockDisplay.wrapKey)

        let store = AppStore(local: LocalState(defaults: defaults))
        store.selectedProfile = "fixture"
        store.selectedSession = "selection"
        let key = try XCTUnwrap(store.currentKey)
        let conversation = Conversation(key: key)
        conversation.messages = [
            Message(id: "sel-user", role: "user", text: "USER_PROMPT_ALPHA"),
            Message(
                id: "sel-assistant",
                role: "assistant",
                text: """
                ### HEADING_BETA
                - BULLET_GAMMA
                > QUOTE_DELTA

                ```swift
                let codeToken = "CODE_EPSILON"
                ```

                | COL_A | COL_B |
                |---|---|
                | CELL_ZETA | CELL_ETA |

                TRAILING_PARAGRAPH_THETA
                """
            )
        ]
        store.conversations[key] = conversation

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(store: store).defaultAppStorage(defaults))
        window.orderBack(nil)
        defer { window.close() }
        await settle(window)

        let root = try XCTUnwrap(window.contentView)
        let transcriptScroll = try XCTUnwrap(
            scrollViews(in: root)
                .filter { !($0.documentView is NSTextView) }
                .max { $0.bounds.height < $1.bounds.height }
        )
        let document = try XCTUnwrap(transcriptScroll.documentView)
        let coordinator = TranscriptSelectionCoordinator.coordinator(for: transcriptScroll)

        // Verify all blocks (user prose, heading+bullet+quote unified rich text, code block, table cells, trailing text)
        // are registered and ordered in the selection coordinator.
        let ordered = coordinator.orderedVisibleParticipants(in: document)
        XCTAssertGreaterThanOrEqual(ordered.count, 5, "Expected user text, markdown prose, code block, table cells, and trailing prose")

        // 1. Unified MarkdownRichTextNSView must hold heading + bullet + quote in ONE contiguous selectable view.
        let unifiedProse = ordered.first {
            let full = $0.view.selectableSubstring(for: NSRange(location: 0, length: $0.view.selectableTextLength))
            return full.contains("HEADING_BETA") && full.contains("BULLET_GAMMA") && full.contains("QUOTE_DELTA")
        }
        XCTAssertNotNil(unifiedProse, "Heading, bullet list, and blockquote must be selectable together in one view")

        // 2. Simulate a vertical drag from the top of the transcript down to the bottom across ALL blocks and messages.
        let startPoint = NSPoint(x: 10, y: 0)
        let endPoint = NSPoint(x: document.bounds.width - 10, y: document.bounds.height)
        coordinator.updateSelection(from: startPoint, to: endPoint)
        XCTAssertTrue(coordinator.hasMultiBlockSelection)

        let combined = coordinator.selectedText()
        XCTAssertTrue(combined.contains("USER_PROMPT_ALPHA"), "Must include user message text")
        XCTAssertTrue(combined.contains("HEADING_BETA"), "Must include heading")
        XCTAssertTrue(combined.contains("BULLET_GAMMA"), "Must include bullet item")
        XCTAssertTrue(combined.contains("QUOTE_DELTA"), "Must include blockquote")
        XCTAssertTrue(combined.contains("CODE_EPSILON"), "Must include code block")
        XCTAssertTrue(combined.contains("CELL_ZETA\tCELL_ETA"), "Must join table cells on the same row with a tab")
        XCTAssertTrue(combined.contains("TRAILING_PARAGRAPH_THETA"), "Must include trailing paragraph")

        // 3. Verify copySelectedText writes the combined cross-block selection to the pasteboard.
        XCTAssertTrue(coordinator.copySelectedText())
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), combined)

        // 4. Verify clearSelection clears every participating block.
        coordinator.clearSelection()
        XCTAssertFalse(coordinator.hasMultiBlockSelection)
        XCTAssertEqual(coordinator.selectedText(), "")
    }
}
