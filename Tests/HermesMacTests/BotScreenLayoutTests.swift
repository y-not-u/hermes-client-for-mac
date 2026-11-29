import XCTest
import SwiftUI
import AppKit
@testable import HermesMac

/// Renders the production split in a real NSHostingView. A viewer must survive
/// expansion: recreating it would disconnect the WebSocket and reuse its ticket.
@MainActor final class BotScreenLayoutTests: XCTestCase {
    func testExpansionRestoresSplitAndPreservesViewerAtNarrowWindowWidth() async throws {
        _ = NSApplication.shared
        let state = SplitLayoutState()
        let probes = SplitLayoutProbes()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Hermes split layout test"
        window.contentView = NSHostingView(rootView: SplitLayoutRoot(state: state, probes: probes))
        // Rendering requires a real window; orderBack avoids stealing the user's focus.
        window.orderBack(nil)
        defer { window.close() }

        try await waitForLayout(window) {
            (probes.chat?.bounds.width ?? 0) > 250 && (probes.computer?.bounds.width ?? 0) > 250
        }
        let chat = try XCTUnwrap(probes.chat)
        let computer = try XCTUnwrap(probes.computer)
        let originalChatWidth = chat.bounds.width
        let originalComputerWidth = computer.bounds.width
        XCTAssertEqual(originalChatWidth + originalComputerWidth, 799, accuracy: 1)
        XCTAssertEqual(probes.computerCreationCount, 1)

        state.expanded = true
        try await waitForLayout(window) { chat.bounds.width == 0 && computer.bounds.width >= 799 }
        XCTAssertEqual(chat.bounds.width, 0, accuracy: 0.5)
        XCTAssertEqual(computer.bounds.width, 800, accuracy: 0.5,
                       "Expanding must consume the chat's space, not leave an invisible split column")
        XCTAssertTrue(probes.computer === computer)
        XCTAssertEqual(probes.computerCreationCount, 1, "Expansion must not recreate the desktop viewer")

        state.expanded = false
        try await waitForLayout(window) { abs(chat.bounds.width - originalChatWidth) < 1 }
        XCTAssertEqual(chat.bounds.width, originalChatWidth, accuracy: 0.5)
        XCTAssertEqual(computer.bounds.width, originalComputerWidth, accuracy: 0.5)
        XCTAssertTrue(probes.computer === computer)

        // The minimum main window leaves roughly 510 points for chat and desktop.
        window.setContentSize(NSSize(width: 510, height: 600))
        try await waitForLayout(window) { chat.bounds.width < 300 && computer.bounds.width < 300 }
        XCTAssertGreaterThanOrEqual(chat.bounds.width, 250)
        XCTAssertGreaterThanOrEqual(computer.bounds.width, 250)
        XCTAssertEqual(chat.bounds.width + computer.bounds.width, 509, accuracy: 1)
        XCTAssertTrue(probes.computer === computer)
        XCTAssertEqual(probes.computerCreationCount, 1)
    }

    func testResizingPlacesExistingPanelsWithoutUpdatingTheirContent() async throws {
        _ = NSApplication.shared
        let state = SplitLayoutState()
        let probes = SplitLayoutProbes()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SplitLayoutRoot(state: state, probes: probes))
        window.orderBack(nil)
        defer { window.close() }

        for isOpen in [true, false] {
            state.isOpen = isOpen
            try await waitForLayout(window) {
                abs((probes.chat?.bounds.width ?? 0) - (isOpen ? 399.5 : 800)) < 1
            }
            // Allow queued representable updates from changing the mode to finish.
            try await Task.sleep(for: .milliseconds(40))
            let updates = probes.contentBuildCount
            for width: CGFloat in [900, 720, 1_100, 510, 800] {
                window.setContentSize(NSSize(width: width, height: width / 2 + 200))
                let expected = isOpen ? (width - 1) / 2 : width
                try await waitForLayout(window) {
                    abs((probes.chat?.bounds.width ?? 0) - expected) < 1
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(probes.contentBuildCount, updates,
                           "Resizing should only place panels, not update their content trees")
        }
    }

    func testSessionListSplitPersistsAndRestoresAcrossWindowRecreations() async throws {
        _ = NSApplication.shared
        let suiteName = "HermesSessionListSplit-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        func makeWindow() -> (NSWindow, SessionSplitProbes) {
            let probes = SessionSplitProbes()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SessionSplitTestRoot(defaults: defaults, probes: probes))
            window.orderBack(nil)
            return (window, probes)
        }

        // First launch: starts at default width, then user drags divider to 332pt and closes immediately.
        do {
            let (window, probes) = makeWindow()
            defer { window.close() }
            try await waitForLayout(window) {
                guard let split = self.findSplitView(in: window.contentView),
                      split.arrangedSubviews.count >= 2 else { return false }
                return abs(split.arrangedSubviews[0].frame.width - SessionListSplit.defaultWidth) < 1
            }
            // Wait a tick for restore guard to clear before simulating user drag.
            try await Task.sleep(for: .milliseconds(50))
            let split = try XCTUnwrap(findSplitView(in: window.contentView))
            split.setPosition(332, ofDividerAt: 0)
            split.layoutSubtreeIfNeeded()
            try await waitForLayout(window) {
                abs(split.arrangedSubviews[0].frame.width - 332) < 1
            }
            _ = probes
            // Close immediately (before the 0.2s debounce fires) to verify flush-on-close.
            window.close()
        }

        let persisted = try XCTUnwrap(LocalPrefs.sessionListWidth(in: defaults))
        XCTAssertEqual(persisted, 332, accuracy: 1, "Dragged session list width must be saved immediately on close")

        // Second launch: recreated window must restore the saved 332pt width and not overwrite it.
        do {
            let (window, _) = makeWindow()
            defer { window.close() }
            try await waitForLayout(window) {
                guard let split = self.findSplitView(in: window.contentView),
                      split.arrangedSubviews.count >= 2 else { return false }
                return abs(split.arrangedSubviews[0].frame.width - 332) < 1
            }
            // Wait past the debounce window to make sure initial layout did not clobber the saved width.
            try await Task.sleep(for: .milliseconds(300))
            let split = try XCTUnwrap(findSplitView(in: window.contentView))
            XCTAssertEqual(split.arrangedSubviews[0].frame.width, 332, accuracy: 1)
            XCTAssertEqual(try XCTUnwrap(LocalPrefs.sessionListWidth(in: defaults)), 332, accuracy: 1)
        }
    }

    func testChatComputerSplitRestoresSavedFractionAndPreservesZero() async throws {
        _ = NSApplication.shared
        let suiteName = "HermesChatSplit-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        LocalPrefs.setChatSplitFraction(0, in: defaults)
        XCTAssertEqual(try XCTUnwrap(LocalPrefs.chatSplitFraction(in: defaults)), 0, accuracy: 0.0001)

        LocalPrefs.setChatSplitFraction(0.35, in: defaults)
        let state = SplitLayoutState()
        let probes = SplitLayoutProbes()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SplitLayoutRoot(state: state, probes: probes, defaults: defaults))
        window.orderBack(nil)
        defer { window.close() }

        let expectedChat = 799 * 0.35
        try await waitForLayout(window) {
            abs((probes.chat?.bounds.width ?? 0) - expectedChat) < 1
        }
        XCTAssertEqual(try XCTUnwrap(probes.chat?.bounds.width), expectedChat, accuracy: 1)
    }

    private func findSplitView(in root: NSView?) -> NSSplitView? {
        guard let root else { return nil }
        if let split = root as? NSSplitView { return split }
        for child in root.subviews {
            if let found = findSplitView(in: child) { return found }
        }
        return nil
    }

    private func waitForLayout(_ window: NSWindow, matching predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Native split layout did not reach the expected rendered widths")
        throw NSError(domain: "BotScreenLayoutTests", code: 1)
    }
}

@MainActor private final class SplitLayoutState: ObservableObject {
    @Published var expanded = false
    @Published var isOpen = true
}

@MainActor private final class SplitLayoutProbes {
    var chat: NSView?
    var computer: NSView?
    var computerCreationCount = 0
    var contentBuildCount = 0
}

@MainActor private struct SplitLayoutProbe: NSViewRepresentable {
    let computer: Bool
    let probes: SplitLayoutProbes

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        if computer {
            probes.computer = view
            probes.computerCreationCount += 1
        } else {
            probes.chat = view
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

@MainActor private struct SplitLayoutRoot: View {
    @ObservedObject var state: SplitLayoutState
    let probes: SplitLayoutProbes
    let defaults: UserDefaults

    init(state: SplitLayoutState, probes: SplitLayoutProbes, defaults: UserDefaults = UserDefaults(suiteName: "HermesSplitLayoutTest-\(UUID().uuidString)") ?? .standard) {
        self.state = state
        self.probes = probes
        self.defaults = defaults
    }

    var body: some View {
        ChatComputerSplit(isOpen: state.isOpen, expanded: state.expanded, defaults: defaults) {
            let _ = { probes.contentBuildCount += 1 }()
            SplitLayoutProbe(computer: false, probes: probes)
        } computer: {
            let _ = { probes.contentBuildCount += 1 }()
            SplitLayoutProbe(computer: true, probes: probes)
        }
    }
}

@MainActor private final class SessionSplitProbes {}

@MainActor private struct SessionSplitTestRoot: View {
    let defaults: UserDefaults
    let probes: SessionSplitProbes
    @State private var initialWidth: CGFloat

    init(defaults: UserDefaults, probes: SessionSplitProbes) {
        self.defaults = defaults
        self.probes = probes
        _initialWidth = State(initialValue: SessionListSplit.clampedWidth(
            LocalPrefs.sessionListWidth(in: defaults) ?? SessionListSplit.defaultWidth
        ))
    }

    var body: some View {
        HSplitView {
            Color.clear
                .frame(minWidth: SessionListSplit.minWidth,
                       idealWidth: initialWidth,
                       maxWidth: SessionListSplit.maxWidth)
                .background(SessionListSplitController(defaults: defaults))

            Color.clear
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
