import AppKit
import Foundation

/// Bounded process-wide pool of reusable `CodeScrollView` instances so off-screen
/// code blocks do not retain hundreds of AppKit text views and tracking areas.
@MainActor
final class CodeScrollViewPool {
    static let shared = CodeScrollViewPool()
    static let capacity = 16

    private var available: [CodeContentView.CodeScrollView] = []
    var count: Int { available.count }

    private init() {}

    func acquire(makeScrollView: () -> CodeContentView.CodeScrollView) -> CodeContentView.CodeScrollView {
        if let reused = available.popLast() {
            return reused
        }
        return makeScrollView()
    }

    func recycle(_ scroll: CodeContentView.CodeScrollView) {
        if let text = scroll.documentView as? CodeContentView.CodeTextView {
            if text.window?.firstResponder === text {
                text.window?.makeFirstResponder(nil)
            }
            text.isMultiBlockSelected = false
            text.setSelectedRange(NSRange(location: 0, length: 0))
            text.textStorage?.setAttributedString(NSAttributedString())
            text.contentWidth = 0
            text.wrapsLines = false
        }
        scroll.onWrappedBoundsChange = nil
        scroll.invalidateWrappedLayout()
        scroll.wrapsLines = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.removeFromSuperview()
        if available.count < Self.capacity {
            available.append(scroll)
        }
    }

    func clear() {
        available.removeAll(keepingCapacity: false)
    }
}

/// Shared per-enclosing-scrollView visibility coordinator that observes clipView
/// bounds/frame changes once per transcript instead of once per code block.
@MainActor
final class CodeViewportScrollCoordinator {
    private static let coordinators = NSMapTable<NSScrollView, CodeViewportScrollCoordinator>.weakToStrongObjects()

    static let mountMargin: CGFloat = 160
    static let keepAliveMargin: CGFloat = 600

    static func coordinator(for scrollView: NSScrollView) -> CodeViewportScrollCoordinator {
        if let existing = coordinators.object(forKey: scrollView) {
            return existing
        }
        let created = CodeViewportScrollCoordinator(scrollView: scrollView)
        coordinators.setObject(created, forKey: scrollView)
        return created
    }

    private weak var scrollView: NSScrollView?
    private let containers = NSHashTable<CodeViewportContainerView>.weakObjects()

    private init(scrollView: NSScrollView) {
        self.scrollView = scrollView
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipViewGeometryChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipViewGeometryChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: clipView
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func register(_ container: CodeViewportContainerView) {
        if !containers.contains(container) {
            containers.add(container)
        }
    }

    func unregister(_ container: CodeViewportContainerView) {
        containers.remove(container)
    }

    @objc private func handleClipViewGeometryChange(_ notification: Notification) {
        evaluateAll()
    }

    func evaluateAll() {
        for container in containers.allObjects {
            evaluate(container)
        }
    }

    func evaluate(_ container: CodeViewportContainerView) {
        guard let scrollView, container.enclosingTranscriptScrollView === scrollView else { return }
        let clipView = scrollView.contentView
        let clipBounds = clipView.bounds
        guard clipBounds.width > 1,
              clipBounds.height > 1,
              container.bounds.width > 1,
              container.bounds.height > 1 else { return }

        // Keep already-mounted views in hidden pooled panes ready for instant switch-back,
        // while avoiding eager materialization of off-screen blocks in hidden panes.
        if container.isHiddenOrHasHiddenAncestor {
            return
        }

        let rectInClip = container.convert(container.bounds, to: clipView)
        if container.mountedScrollView == nil {
            let mountRect = clipBounds.insetBy(dx: 0, dy: -Self.mountMargin)
            if rectInClip.intersects(mountRect) {
                container.attachScrollView()
            }
        } else {
            let keepAliveRect = clipBounds.insetBy(dx: 0, dy: -Self.keepAliveMargin)
            if !rectInClip.intersects(keepAliveRect), container.canEvictScrollView() {
                container.detachScrollView()
            }
        }
    }
}

/// Lightweight placeholder NSView for `CodeContentView` that lazily mounts and
/// recycles a `CodeScrollView` + `CodeTextView` when near the enclosing viewport.
@MainActor
final class CodeViewportContainerView: NSView {
    weak var coordinator: CodeContentView.Coordinator?
    private(set) var mountedScrollView: CodeContentView.CodeScrollView?
    private(set) weak var enclosingTranscriptScrollView: NSScrollView?
    private weak var scrollCoordinator: CodeViewportScrollCoordinator?
    var savedScrollOrigin: NSPoint = .zero

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        refreshEnclosingScrollView()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshEnclosingScrollView()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        evaluateVisibility()
    }

    override func layout() {
        super.layout()
        if let scroll = mountedScrollView, scroll.frame != bounds {
            scroll.frame = bounds
        }
        evaluateVisibility()
    }

    func refreshEnclosingScrollView() {
        guard superview != nil else {
            scrollCoordinator?.unregister(self)
            scrollCoordinator = nil
            enclosingTranscriptScrollView = nil
            return
        }

        var found: NSScrollView?
        var ancestor = superview
        while let current = ancestor {
            if let scroll = current as? NSScrollView, !(scroll is CodeContentView.CodeScrollView) {
                found = scroll
                break
            }
            ancestor = current.superview
        }

        if found !== enclosingTranscriptScrollView {
            scrollCoordinator?.unregister(self)
            enclosingTranscriptScrollView = found
            if let found {
                let coordinator = CodeViewportScrollCoordinator.coordinator(for: found)
                scrollCoordinator = coordinator
                coordinator.register(self)
            } else {
                scrollCoordinator = nil
            }
        }

        evaluateVisibility()
    }

    func evaluateVisibility() {
        guard superview != nil, bounds.width > 1, bounds.height > 1 else { return }
        if let scrollCoordinator {
            scrollCoordinator.evaluate(self)
        } else if mountedScrollView == nil {
            attachScrollView()
        }
    }

    func canEvictScrollView() -> Bool {
        guard enclosingTranscriptScrollView != nil,
              let scroll = mountedScrollView,
              let text = scroll.documentView as? CodeContentView.CodeTextView else {
            return false
        }
        if text.selectedRange().length > 0 { return false }
        if text.window?.firstResponder === text { return false }
        return true
    }

    func attachScrollView() {
        guard mountedScrollView == nil, let coordinator else { return }
        let scroll = coordinator.acquireScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = true
        scroll.autoresizingMask = [.width, .height]
        scroll.frame = bounds
        scroll.contentView.frame = scroll.bounds
        addSubview(scroll)
        mountedScrollView = scroll
        let restoreOrigin = savedScrollOrigin != .zero
            ? savedScrollOrigin
            : CodeMetricsCache.savedScrollOrigin(for: coordinator.desiredCode)
        coordinator.apply(to: scroll, restoreScrollOrigin: restoreOrigin, availableWidth: bounds.width)
    }

    func detachScrollView() {
        guard let scroll = mountedScrollView else { return }
        savedScrollOrigin = scroll.contentView.bounds.origin
        if let code = coordinator?.desiredCode, !code.isEmpty {
            CodeMetricsCache.storeSavedScrollOrigin(savedScrollOrigin, for: code)
        }
        mountedScrollView = nil
        coordinator?.resetRenderedState()
        CodeScrollViewPool.shared.recycle(scroll)
    }

    func dismantle() {
        scrollCoordinator?.unregister(self)
        scrollCoordinator = nil
        enclosingTranscriptScrollView = nil
        if let scroll = mountedScrollView {
            savedScrollOrigin = scroll.contentView.bounds.origin
            if let code = coordinator?.desiredCode, !code.isEmpty {
                CodeMetricsCache.storeSavedScrollOrigin(savedScrollOrigin, for: code)
            }
            mountedScrollView = nil
            coordinator?.resetRenderedState()
            CodeScrollViewPool.shared.recycle(scroll)
        }
    }
}
