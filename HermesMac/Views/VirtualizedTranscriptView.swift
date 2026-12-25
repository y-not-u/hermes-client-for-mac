import AppKit
import SwiftUI

/// Descriptor for one virtualized row in the conversation transcript.
struct TranscriptRowSpec {
    enum Content {
        case nativeMessage(AppKitMessageRowView.Configuration)
        case swiftUI(() -> AnyView)
    }

    let id: String
    let contentHash: Int
    let estimatedHeight: CGFloat
    let content: Content

    init(id: String, contentHash: Int, estimatedHeight: CGFloat, makeView: @escaping () -> AnyView) {
        self.id = id
        self.contentHash = contentHash
        self.estimatedHeight = estimatedHeight
        self.content = .swiftUI(makeView)
    }

    init(id: String, contentHash: Int, estimatedHeight: CGFloat, nativeMessage: AppKitMessageRowView.Configuration) {
        self.id = id
        self.contentHash = contentHash
        self.estimatedHeight = estimatedHeight
        self.content = .nativeMessage(nativeMessage)
    }
}

/// Dedicated `OverlayScrollView` subclass for the conversation transcript so
/// child selectable views and code viewports can unambiguously locate it.
final class TranscriptScrollView: OverlayScrollView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        drawsBackground = true
        backgroundColor = .windowBackgroundColor
        contentView.drawsBackground = true
        contentView.backgroundColor = .windowBackgroundColor
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }
}

/// Flipped AppKit document view that hosts only the visible subset of transcript
/// rows and supports starting cross-block mouse selection from blank margins/gaps.
@MainActor
final class TranscriptDocumentView: NSView, NSUserInterfaceValidations {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let scroll = enclosingScrollView else {
            super.mouseDown(with: event)
            return
        }
        let coordinator = TranscriptSelectionCoordinator.coordinator(for: scroll)
        _ = coordinator.trackSelection(from: nil, initialEvent: event)
    }

    @objc func copy(_ sender: Any?) {
        if let scroll = enclosingScrollView {
            let coordinator = TranscriptSelectionCoordinator.coordinator(for: scroll)
            _ = coordinator.copySelectedText()
        }
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)),
           let scroll = enclosingScrollView {
            return !TranscriptSelectionCoordinator.coordinator(for: scroll).selectedText().isEmpty
        }
        return false
    }
}

/// Isolated `NSHostingView` for a single transcript row that notifies the
/// virtualizer when its SwiftUI content changes intrinsic height (e.g. tool
/// expansion, image load, wrap toggle, or font size change).
@MainActor
final class TranscriptRowHostView: NSHostingView<AnyView> {
    var rowID: String = ""
    var contentHash: Int = 0
    var isSuppressingIntrinsicNotifications = false
    var onIntrinsicSizeInvalidated: ((String) -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        if !isSuppressingIntrinsicNotifications, !rowID.isEmpty {
            onIntrinsicSizeInvalidated?(rowID)
        }
    }
}

/// SwiftUI bridge for the virtualized AppKit transcript scroll view.
struct VirtualizedTranscriptView: NSViewRepresentable {
    let items: [TranscriptRowSpec]
    let conversationKey: ConversationKey
    let scrollToBottomToken: Int
    let animatedScrollToBottomToken: Int
    @Binding var isAtBottom: Bool

    static let maxContentWidth: CGFloat = 860
    static let horizontalPadding: CGFloat = 24
    static let topPadding: CGFloat = 20
    static let bottomPadding: CGFloat = 21
    static let rowSpacing: CGFloat = 20
    static let mountMargin: CGFloat = 120
    static let keepAliveMargin: CGFloat = 700
    static let hostPoolCapacity: Int = 14
    static let warmNativeRowLimit: Int = 48

    func makeCoordinator() -> Coordinator {
        Coordinator(isAtBottom: $isAtBottom)
    }

    func makeNSView(context: Context) -> TranscriptScrollView {
        let scroll = TranscriptScrollView()
        scroll.wantsLayer = true
        scroll.contentView.wantsLayer = true
        let document = TranscriptDocumentView(frame: .zero)
        document.wantsLayer = true
        document.layerContentsRedrawPolicy = .never
        scroll.documentView = document
        context.coordinator.attach(scrollView: scroll, documentView: document)
        context.coordinator.apply(
            items: items,
            conversationKey: conversationKey,
            scrollToBottomToken: scrollToBottomToken,
            animatedScrollToBottomToken: animatedScrollToBottomToken
        )
        return scroll
    }

    func updateNSView(_ scrollView: TranscriptScrollView, context: Context) {
        context.coordinator.isAtBottomBinding = $isAtBottom
        context.coordinator.apply(
            items: items,
            conversationKey: conversationKey,
            scrollToBottomToken: scrollToBottomToken,
            animatedScrollToBottomToken: animatedScrollToBottomToken
        )
    }

    static func dismantleNSView(_ scrollView: TranscriptScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject {
        struct MeasuredHeight {
            let hash: Int
            let width: CGFloat
            let height: CGFloat
        }

        var isAtBottomBinding: Binding<Bool>
        private weak var scrollView: TranscriptScrollView?
        private weak var documentView: TranscriptDocumentView?

        private var items: [TranscriptRowSpec] = []
        private var itemIndexByID: [String: Int] = [:]
        private var measuredHeights: [String: MeasuredHeight] = [:]
        private var yOffsets: [CGFloat] = []
        private var resolvedHeights: [CGFloat] = []
        private var totalDocumentHeight: CGFloat = 0

        @MainActor
        private enum MountedRow {
            case native(AppKitMessageRowView)
            case hosted(TranscriptRowHostView)

            var view: NSView {
                switch self {
                case .native(let v): return v
                case .hosted(let v): return v
                }
            }

            var contentHash: Int {
                switch self {
                case .native(let v): return v.contentHash
                case .hosted(let v): return v.contentHash
                }
            }
        }

        private var mountedRows: [String: MountedRow] = [:]
        private var rowAccessOrder: [String] = []
        private var nativeRowPool: [AppKitMessageRowView] = []
        private var hostPool: [TranscriptRowHostView] = []

        private var lastConversationKey: ConversationKey?
        private var lastScrollToBottomToken: Int = 0
        private var lastAnimatedScrollToBottomToken: Int = 0
        private var lastClipWidth: CGFloat = 0
        private var lastClipHeight: CGFloat = 0

        private var isPinnedToBottom: Bool = true
        private var reportedIsAtBottom: Bool = true
        private var isProgrammaticScroll: Bool = false
        private var pendingIntrinsicRemeasureIDs: Set<String> = []
        private var intrinsicRemeasureScheduled: Bool = false

        init(isAtBottom: Binding<Bool>) {
            self.isAtBottomBinding = isAtBottom
        }

        func attach(scrollView: TranscriptScrollView, documentView: TranscriptDocumentView) {
            self.scrollView = scrollView
            self.documentView = documentView
            let clipView = scrollView.contentView
            clipView.postsBoundsChangedNotifications = true
            clipView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleClipBoundsChanged(_:)),
                name: NSView.boundsDidChangeNotification,
                object: clipView
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleClipFrameChanged(_:)),
                name: NSView.frameDidChangeNotification,
                object: clipView
            )
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            for row in mountedRows.values {
                switch row {
                case .native(let view):
                    view.prepareForReuse()
                    view.removeFromSuperview()
                case .hosted(let host):
                    host.onIntrinsicSizeInvalidated = nil
                    host.removeFromSuperview()
                }
            }
            mountedRows.removeAll()
            nativeRowPool.removeAll()
            hostPool.removeAll()
            pendingIntrinsicRemeasureIDs.removeAll()
        }

        func apply(
            items newItems: [TranscriptRowSpec],
            conversationKey: ConversationKey,
            scrollToBottomToken: Int,
            animatedScrollToBottomToken: Int
        ) {
            let conversationChanged = lastConversationKey != conversationKey
            let previousFirstID = items.first?.id
            let previousOffsets = yOffsets
            let previousIndexByID = itemIndexByID

            self.items = newItems
            var newIndexByID: [String: Int] = [:]
            newIndexByID.reserveCapacity(newItems.count)
            for (index, item) in newItems.enumerated() {
                newIndexByID[item.id] = index
            }
            self.itemIndexByID = newIndexByID

            if conversationChanged {
                lastConversationKey = conversationKey
                measuredHeights.removeAll(keepingCapacity: true)
                recycleAllMountedRows()
                isPinnedToBottom = true
                reportIsAtBottom(true)
            } else {
                // Recycle rows whose item IDs no longer exist.
                for id in Array(mountedRows.keys) where newIndexByID[id] == nil {
                    if let row = mountedRows.removeValue(forKey: id) {
                        recycleRow(row)
                    }
                }
                // Drop cached heights for removed items.
                if measuredHeights.count > newItems.count + 32 {
                    measuredHeights = measuredHeights.filter { newIndexByID[$0.key] != nil }
                }
            }

            let forceScrollBottom = conversationChanged || scrollToBottomToken != lastScrollToBottomToken
            let forceAnimatedBottom = animatedScrollToBottomToken != lastAnimatedScrollToBottomToken
            lastScrollToBottomToken = scrollToBottomToken
            lastAnimatedScrollToBottomToken = animatedScrollToBottomToken

            if forceScrollBottom || forceAnimatedBottom {
                isPinnedToBottom = true
            }

            // Update content on already-mounted rows whose hash changed.
            let contentWidth = currentContentWidth()
            for (id, row) in mountedRows {
                guard let index = newIndexByID[id] else { continue }
                let spec = newItems[index]
                if row.contentHash != spec.contentHash {
                    configureRow(row, with: spec, contentWidth: contentWidth)
                }
            }

            recomputeLayoutMetrics(contentWidth: contentWidth)

            // Preserve reading position when older messages are prepended above the viewport.
            if !conversationChanged,
               !isPinnedToBottom,
               let scrollView,
               let prevFirst = previousFirstID,
               let newFirstIndex = newIndexByID[prevFirst],
               newFirstIndex > 0,
               let oldFirstIndex = previousIndexByID[prevFirst],
               oldFirstIndex < previousOffsets.count,
               newFirstIndex < yOffsets.count {
                let deltaY = yOffsets[newFirstIndex] - previousOffsets[oldFirstIndex]
                if abs(deltaY) > 0.5 {
                    let currentOrigin = scrollView.contentView.bounds.origin
                    scrollToY(currentOrigin.y + deltaY, animated: false)
                }
            }

            if isPinnedToBottom {
                scrollToBottom(animated: forceAnimatedBottom)
            }

            updateVisibleRows(allowUpwardScrollCompensation: !isPinnedToBottom)

            if isPinnedToBottom {
                scrollToBottom(animated: forceAnimatedBottom)
            }
            syncBottomStateFromCurrentBounds()
        }

        // MARK: - Notifications

        @objc private func handleClipBoundsChanged(_ notification: Notification) {
            guard !isProgrammaticScroll else { return }
            syncBottomStateFromCurrentBounds()
            updateVisibleRows(allowUpwardScrollCompensation: !isPinnedToBottom)
        }

        @objc private func handleClipFrameChanged(_ notification: Notification) {
            guard let scrollView else { return }
            let clipSize = scrollView.contentView.bounds.size
            guard clipSize.width > 1, clipSize.height > 1 else { return }

            let widthChanged = abs(clipSize.width - lastClipWidth) > 0.5
            let heightChanged = abs(clipSize.height - lastClipHeight) > 0.5
            guard widthChanged || heightChanged else { return }

            lastClipWidth = clipSize.width
            lastClipHeight = clipSize.height

            let contentWidth = currentContentWidth()
            if widthChanged {
                // Re-measure only currently visible mounted rows; hidden/unmounted rows re-layout when scrolled into view.
                for (id, row) in mountedRows where !row.view.isHidden {
                    guard let index = itemIndexByID[id] else { continue }
                    let spec = items[index]
                    switch row {
                    case .native(let view):
                        let h = view.layoutContent(forWidth: contentWidth)
                        measuredHeights[id] = MeasuredHeight(hash: spec.contentHash, width: contentWidth, height: h)
                    case .hosted:
                        configureRow(row, with: spec, contentWidth: contentWidth)
                    }
                }
            }

            recomputeLayoutMetrics(contentWidth: contentWidth)
            repositionMountedRows(contentWidth: contentWidth)

            if isPinnedToBottom {
                scrollToBottom(animated: false)
            }
            updateVisibleRows(allowUpwardScrollCompensation: false)
            if isPinnedToBottom {
                scrollToBottom(animated: false)
            }
            syncBottomStateFromCurrentBounds()
        }

        // MARK: - Dynamic Intrinsic Size Updates

        private func scheduleIntrinsicRemeasure(for id: String) {
            pendingIntrinsicRemeasureIDs.insert(id)
            guard !intrinsicRemeasureScheduled else { return }
            intrinsicRemeasureScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.flushIntrinsicRemeasures()
            }
        }

        private func flushIntrinsicRemeasures() {
            intrinsicRemeasureScheduled = false
            guard !pendingIntrinsicRemeasureIDs.isEmpty, let scrollView else { return }
            let ids = pendingIntrinsicRemeasureIDs
            pendingIntrinsicRemeasureIDs.removeAll(keepingCapacity: true)

            let contentWidth = currentContentWidth()
            guard contentWidth > 1 else { return }

            let visibleTop = scrollView.documentVisibleRect.minY
            var aboveViewportDelta: CGFloat = 0
            var anyChanged = false

            for id in ids {
                guard let row = mountedRows[id],
                      let index = itemIndexByID[id] else { continue }
                let spec = items[index]
                let oldHeight = index < resolvedHeights.count ? resolvedHeights[index] : spec.estimatedHeight
                let newHeight: CGFloat
                switch row {
                case .native(let view):
                    newHeight = view.layoutContent(forWidth: contentWidth)
                case .hosted(let host):
                    newHeight = measureHostHeight(host, width: contentWidth)
                }
                if abs(newHeight - oldHeight) > 0.5 {
                    measuredHeights[id] = MeasuredHeight(hash: spec.contentHash, width: contentWidth, height: newHeight)
                    if index < yOffsets.count && yOffsets[index] + oldHeight <= visibleTop + 1 {
                        aboveViewportDelta += (newHeight - oldHeight)
                    }
                    anyChanged = true
                }
            }

            guard anyChanged else { return }
            recomputeLayoutMetrics(contentWidth: contentWidth)
            repositionMountedRows(contentWidth: contentWidth)

            if isPinnedToBottom {
                scrollToBottom(animated: false)
            } else if abs(aboveViewportDelta) > 0.5 {
                let currentY = scrollView.contentView.bounds.origin.y
                scrollToY(currentY + aboveViewportDelta, animated: false)
            }
            updateVisibleRows(allowUpwardScrollCompensation: false)
            syncBottomStateFromCurrentBounds()
        }

        // MARK: - Virtualization & Layout

        private func currentContentWidth() -> CGFloat {
            let clipWidth = scrollView?.contentView.bounds.width ?? 0
            guard clipWidth > 1 else { return 600 }
            let clamped = min(VirtualizedTranscriptView.maxContentWidth, clipWidth)
            return max(1, clamped - VirtualizedTranscriptView.horizontalPadding * 2)
        }

        private func currentContentX(contentWidth: CGFloat) -> CGFloat {
            let clipWidth = scrollView?.contentView.bounds.width ?? (contentWidth + VirtualizedTranscriptView.horizontalPadding * 2)
            let containerWidth = min(VirtualizedTranscriptView.maxContentWidth, clipWidth)
            let containerX = floor(max(0, (clipWidth - containerWidth) * 0.5))
            return containerX + VirtualizedTranscriptView.horizontalPadding
        }

        private func resolvedHeight(for spec: TranscriptRowSpec, contentWidth: CGFloat) -> CGFloat {
            if let cached = measuredHeights[spec.id],
               cached.hash == spec.contentHash,
               abs(cached.width - contentWidth) <= 0.5 {
                return cached.height
            }
            return max(24, spec.estimatedHeight)
        }

        private func recomputeLayoutMetrics(contentWidth: CGFloat) {
            let count = items.count
            yOffsets.removeAll(keepingCapacity: true)
            resolvedHeights.removeAll(keepingCapacity: true)
            yOffsets.reserveCapacity(count)
            resolvedHeights.reserveCapacity(count)

            var cursor = VirtualizedTranscriptView.topPadding
            for index in 0..<count {
                let h = resolvedHeight(for: items[index], contentWidth: contentWidth)
                yOffsets.append(cursor)
                resolvedHeights.append(h)
                cursor += h
                if index + 1 < count {
                    cursor += VirtualizedTranscriptView.rowSpacing
                }
            }
            totalDocumentHeight = cursor + VirtualizedTranscriptView.bottomPadding

            guard let scrollView, let documentView else { return }
            let clipSize = scrollView.contentView.bounds.size
            let targetWidth = max(1, clipSize.width)
            let targetHeight = max(clipSize.height, totalDocumentHeight)
            if abs(documentView.frame.width - targetWidth) > 0.5 || abs(documentView.frame.height - targetHeight) > 0.5 {
                documentView.frame = NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
            }
        }

        private func repositionMountedRows(contentWidth: CGFloat) {
            let contentX = currentContentX(contentWidth: contentWidth)
            for (id, row) in mountedRows {
                guard let index = itemIndexByID[id], index < yOffsets.count else { continue }
                let targetFrame = NSRect(x: contentX, y: yOffsets[index], width: contentWidth, height: resolvedHeights[index])
                let view = row.view
                if view.frame != targetFrame {
                    view.frame = targetFrame
                }
            }
        }

        private func updateVisibleRows(allowUpwardScrollCompensation: Bool) {
            guard let scrollView, let documentView else { return }
            let clipBounds = scrollView.contentView.bounds
            guard clipBounds.width > 1, clipBounds.height > 1 else { return }

            let contentWidth = currentContentWidth()
            let contentX = currentContentX(contentWidth: contentWidth)

            let mountMinY = clipBounds.minY - VirtualizedTranscriptView.mountMargin
            let mountMaxY = clipBounds.maxY + VirtualizedTranscriptView.mountMargin
            let keepMinY = clipBounds.minY - VirtualizedTranscriptView.keepAliveMargin
            let keepMaxY = clipBounds.maxY + VirtualizedTranscriptView.keepAliveMargin

            let mountRange = itemRangeIntersecting(minY: mountMinY, maxY: mountMaxY)
            let keepRange = itemRangeIntersecting(minY: keepMinY, maxY: keepMaxY)

            // 1. Hide or evict off-screen rows outside the keepAlive window (respecting selection/firstResponder guards).
            for id in Array(mountedRows.keys) {
                guard let index = itemIndexByID[id] else {
                    if let row = mountedRows.removeValue(forKey: id) {
                        rowAccessOrder.removeAll { $0 == id }
                        recycleRow(row)
                    }
                    continue
                }
                if !keepRange.contains(index), let row = mountedRows[id], canEvictView(row.view) {
                    switch row {
                    case .native(let nativeView):
                        detachCodeScrollViews(in: nativeView)
                        if !nativeView.isHidden {
                            nativeView.isHidden = true
                        }
                    case .hosted:
                        mountedRows.removeValue(forKey: id)
                        rowAccessOrder.removeAll { $0 == id }
                        recycleRow(row)
                    }
                }
            }

            // Cap warm hidden native rows to keep memory strictly bounded.
            if mountedRows.count > VirtualizedTranscriptView.warmNativeRowLimit {
                for id in rowAccessOrder where mountedRows.count > VirtualizedTranscriptView.warmNativeRowLimit {
                    guard let index = itemIndexByID[id], !keepRange.contains(index),
                          let row = mountedRows[id], row.view.isHidden, canEvictView(row.view) else {
                        continue
                    }
                    mountedRows.removeValue(forKey: id)
                    rowAccessOrder.removeAll { $0 == id }
                    recycleRow(row)
                }
            }

            // 2. Mount or unhide rows inside the mount window and record exact measured heights.
            var anyHeightChanged = false
            var aboveViewportDelta: CGFloat = 0

            for index in mountRange {
                let spec = items[index]
                if let existing = mountedRows[spec.id] {
                    if existing.contentHash != spec.contentHash {
                        let oldHeight = resolvedHeights[index]
                        let newHeight = configureRow(existing, with: spec, contentWidth: contentWidth)
                        if abs(newHeight - oldHeight) > 0.5 {
                            anyHeightChanged = true
                        }
                    } else if case .native(let nativeView) = existing,
                              let cached = measuredHeights[spec.id],
                              abs(cached.width - contentWidth) > 0.5 {
                        let oldHeight = resolvedHeights[index]
                        let newHeight = nativeView.layoutContent(forWidth: contentWidth)
                        measuredHeights[spec.id] = MeasuredHeight(hash: spec.contentHash, width: contentWidth, height: newHeight)
                        if abs(newHeight - oldHeight) > 0.5 {
                            anyHeightChanged = true
                        }
                    }
                    let targetFrame = NSRect(x: contentX, y: yOffsets[index], width: contentWidth, height: resolvedHeights[index])
                    if existing.view.frame != targetFrame {
                        existing.view.frame = targetFrame
                    }
                    if existing.view.isHidden {
                        existing.view.isHidden = false
                    }
                    touchAccessOrder(spec.id)
                    continue
                }

                let row = acquireRow(for: spec)
                let oldHeight = resolvedHeights[index]
                let newHeight = configureRow(row, with: spec, contentWidth: contentWidth)
                row.view.isHidden = false
                row.view.frame = NSRect(x: contentX, y: yOffsets[index], width: contentWidth, height: newHeight)
                documentView.addSubview(row.view)
                mountedRows[spec.id] = row
                touchAccessOrder(spec.id)

                if abs(newHeight - oldHeight) > 0.5 {
                    if allowUpwardScrollCompensation && yOffsets[index] + oldHeight <= clipBounds.minY + 1 {
                        aboveViewportDelta += (newHeight - oldHeight)
                    }
                    anyHeightChanged = true
                }
            }

            if anyHeightChanged {
                recomputeLayoutMetrics(contentWidth: contentWidth)
                repositionMountedRows(contentWidth: contentWidth)
                if allowUpwardScrollCompensation && abs(aboveViewportDelta) > 0.5 {
                    let currentY = scrollView.contentView.bounds.origin.y
                    scrollToY(currentY + aboveViewportDelta, animated: false)
                }
            }
        }

        private func itemRangeIntersecting(minY: CGFloat, maxY: CGFloat) -> Range<Int> {
            let count = items.count
            guard count > 0 else { return 0..<0 }

            // Binary search for first index where yOffsets[i] + resolvedHeights[i] >= minY
            var low = 0
            var high = count
            while low < high {
                let mid = (low + high) >> 1
                if yOffsets[mid] + resolvedHeights[mid] < minY {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            let start = low

            // Binary search for first index where yOffsets[i] > maxY
            low = start
            high = count
            while low < high {
                let mid = (low + high) >> 1
                if yOffsets[mid] <= maxY {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return start..<low
        }

        @discardableResult
        private func configureRow(
            _ row: MountedRow,
            with spec: TranscriptRowSpec,
            contentWidth: CGFloat
        ) -> CGFloat {
            let measured: CGFloat
            switch (row, spec.content) {
            case (.native(let view), .nativeMessage(let config)):
                view.rowID = spec.id
                view.contentHash = spec.contentHash
                view.onIntrinsicSizeInvalidated = { [weak self] id in
                    self?.scheduleIntrinsicRemeasure(for: id)
                }
                measured = view.configure(with: config, width: contentWidth)
            case (.hosted(let host), .swiftUI(let makeView)):
                host.isSuppressingIntrinsicNotifications = true
                host.rowID = spec.id
                host.contentHash = spec.contentHash
                host.rootView = AnyView(makeView().frame(width: max(1, contentWidth), alignment: .leading))
                measured = measureHostHeight(host, width: contentWidth)
                host.isSuppressingIntrinsicNotifications = false
                host.onIntrinsicSizeInvalidated = { [weak self] id in
                    self?.scheduleIntrinsicRemeasure(for: id)
                }
            default:
                measured = spec.estimatedHeight
            }
            measuredHeights[spec.id] = MeasuredHeight(hash: spec.contentHash, width: contentWidth, height: measured)
            return measured
        }

        private func measureHostHeight(_ host: TranscriptRowHostView, width: CGFloat) -> CGFloat {
            let safeWidth = max(1, width)
            if abs(host.frame.width - safeWidth) > 0.5 {
                host.frame = NSRect(x: host.frame.origin.x, y: host.frame.origin.y, width: safeWidth, height: max(1, host.frame.height))
            }
            let size = host.fittingSize
            if size.height.isFinite, size.height > 0 {
                return ceil(size.height)
            }
            return 24
        }

        private func acquireRow(for spec: TranscriptRowSpec) -> MountedRow {
            switch spec.content {
            case .nativeMessage:
                if let reused = nativeRowPool.popLast() {
                    return .native(reused)
                }
                let view = AppKitMessageRowView(frame: .zero)
                view.translatesAutoresizingMaskIntoConstraints = true
                view.autoresizingMask = []
                return .native(view)
            case .swiftUI:
                if let reused = hostPool.popLast() {
                    return .hosted(reused)
                }
                let host = TranscriptRowHostView(rootView: AnyView(EmptyView()))
                host.translatesAutoresizingMaskIntoConstraints = true
                host.autoresizingMask = []
                return .hosted(host)
            }
        }

        private func recycleRow(_ row: MountedRow) {
            switch row {
            case .native(let view):
                view.prepareForReuse()
                view.removeFromSuperview()
                if nativeRowPool.count < VirtualizedTranscriptView.hostPoolCapacity {
                    nativeRowPool.append(view)
                }
            case .hosted(let host):
                host.onIntrinsicSizeInvalidated = nil
                host.isSuppressingIntrinsicNotifications = true
                host.rowID = ""
                host.contentHash = 0
                host.rootView = AnyView(EmptyView())
                host.isSuppressingIntrinsicNotifications = false
                host.removeFromSuperview()
                if hostPool.count < VirtualizedTranscriptView.hostPoolCapacity {
                    hostPool.append(host)
                }
            }
        }

        private func touchAccessOrder(_ id: String) {
            rowAccessOrder.removeAll { $0 == id }
            rowAccessOrder.append(id)
        }

        private func detachCodeScrollViews(in view: NSView) {
            if let container = view as? CodeViewportContainerView {
                if container.mountedScrollView != nil && container.canEvictScrollView() {
                    container.detachScrollView()
                }
                return
            }
            for subview in view.subviews {
                detachCodeScrollViews(in: subview)
            }
        }

        private func recycleAllMountedRows() {
            for row in mountedRows.values {
                recycleRow(row)
            }
            mountedRows.removeAll(keepingCapacity: true)
            rowAccessOrder.removeAll(keepingCapacity: true)
        }

        private func canEvictView(_ view: NSView) -> Bool {
            if let firstResponder = view.window?.firstResponder as? NSView,
               firstResponder.isDescendant(of: view) {
                return false
            }
            return !containsActiveTextSelection(in: view)
        }

        private func containsActiveTextSelection(in view: NSView) -> Bool {
            if let textView = view as? NSTextView, textView.selectedRange().length > 0 {
                return true
            }
            for subview in view.subviews {
                if containsActiveTextSelection(in: subview) {
                    return true
                }
            }
            return false
        }

        // MARK: - Scrolling Helpers

        private func scrollToBottom(animated: Bool) {
            guard let scrollView else { return }
            let clipHeight = scrollView.contentView.bounds.height
            let targetY = max(0, totalDocumentHeight - clipHeight)
            scrollToY(targetY, animated: animated)
        }

        private func scrollToY(_ y: CGFloat, animated: Bool) {
            guard let scrollView else { return }
            let clipHeight = scrollView.contentView.bounds.height
            let maxY = max(0, totalDocumentHeight - clipHeight)
            let clamped = min(max(0, y), maxY)
            let currentOrigin = scrollView.contentView.bounds.origin
            guard abs(currentOrigin.y - clamped) > 0.5 else { return }

            isProgrammaticScroll = true
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: clamped))
                } completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, let scrollView = self.scrollView else { return }
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                        self.isProgrammaticScroll = false
                        self.updateVisibleRows(allowUpwardScrollCompensation: false)
                        self.syncBottomStateFromCurrentBounds()
                    }
                }
            } else {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                isProgrammaticScroll = false
            }
        }

        private func syncBottomStateFromCurrentBounds() {
            guard let scrollView else { return }
            let clipBounds = scrollView.contentView.bounds
            let atBottom: Bool
            if clipBounds.height <= 0 || totalDocumentHeight <= clipBounds.height {
                atBottom = true
            } else {
                atBottom = clipBounds.maxY >= totalDocumentHeight - 4
            }
            isPinnedToBottom = atBottom
            reportIsAtBottom(atBottom)
        }

        private func reportIsAtBottom(_ value: Bool) {
            guard reportedIsAtBottom != value else { return }
            reportedIsAtBottom = value
            if isAtBottomBinding.wrappedValue != value {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.isAtBottomBinding.wrappedValue != self.reportedIsAtBottom {
                        self.isAtBottomBinding.wrappedValue = self.reportedIsAtBottom
                    }
                }
            }
        }
    }
}
