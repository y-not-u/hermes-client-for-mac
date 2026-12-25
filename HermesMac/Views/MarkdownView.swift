import SwiftUI
import AppKit

struct MarkdownView: View, Equatable {
    let text: String
    var media: MediaPresentation? = nil
    var appLanguage: ResolvedLanguage = L10n.language
    @AppStorage(ChatTypography.key) private var fontSize = ChatTypography.defaultSize
    @AppStorage(CodeBlockDisplay.wrapKey) private var wrapLines = CodeBlockDisplay.defaultWrap
    @State private var parsed = MarkdownSegmentCache()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.media == rhs.media && lhs.appLanguage == rhs.appLanguage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(parsed.segments(for: text, renderMedia: media != nil).enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .code(let code, let language):
                    CodeBlockView(
                        code: code,
                        language: language,
                        fontSize: fontSize,
                        wrapLines: wrapLines,
                        appLanguage: appLanguage,
                        onToggleWrap: { wrapLines.toggle() }
                    )
                    .equatable()
                case .text(let text):
                    MarkdownTextBlock(text: text, fontSize: fontSize)
                        .equatable()
                        .textSelection(.enabled)
                case .image(let path):
                    if let media {
                        let request = RemoteImageRequest(conversation: media.conversation, messageID: media.messageID, path: path)
                        RemoteImageView(request: request, store: media.store, preview: media.preview)
                            .id(request)
                    }
                case .file(let path):
                    if let media {
                        RemoteFileView(request: RemoteFileRequest(conversation: media.conversation, messageID: media.messageID, path: path),
                                       store: media.store)
                            .id(path)
                    }
                }
            }
        }
    }
}

struct MediaPresentation: Equatable {
    let conversation: ConversationKey
    let messageID: String
    let store: AppStore
    let preview: (RemoteImageFile, String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.conversation == rhs.conversation && lhs.messageID == rhs.messageID
    }
}

// MARK: - Modern Developer Code Block

private struct CodeBlockView: View, Equatable {
    let code: String
    let language: String
    let fontSize: Double
    let wrapLines: Bool
    var appLanguage: ResolvedLanguage = L10n.language
    let onToggleWrap: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.code == rhs.code
            && lhs.language == rhs.language
            && lhs.fontSize == rhs.fontSize
            && lhs.wrapLines == rhs.wrapLines
            && lhs.appLanguage == rhs.appLanguage
    }

    var displayLanguage: String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "CODE" : trimmed.uppercased()
    }

    var body: some View {
        let content = CodeContentView(
            code: code,
            fontSize: ChatTypography.scaled(12.5, for: fontSize),
            wrapLines: wrapLines
        )
        VStack(alignment: .leading, spacing: 0) {
            // Header bar
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color(red: 0.65, green: 0.70, blue: 0.78))

                    Text(displayLanguage)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color(red: 0.75, green: 0.80, blue: 0.88))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))

                Spacer()

                CodeWrapToggleButton(wrapLines: wrapLines, onToggle: onToggleWrap)
                CopyButton(text: code, labelText: L10n.tr("复制", "Copy"), isDark: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(red: 0.15, green: 0.16, blue: 0.19))

            // Code Content
            content
                .frame(maxWidth: .infinity)
                .background(Color(red: 0.10, green: 0.11, blue: 0.13))
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(red: 0.10, green: 0.11, blue: 0.13))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.8)
        }
    }
}

private struct CodeWrapToggleButton: View {
    let wrapLines: Bool
    let onToggle: () -> Void

    var body: some View {
        Button {
            onToggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.turn.down.left")
                    .font(.system(size: 10, weight: .medium))
                    .frame(width: 12)
                Text(L10n.tr("换行", "Wrap"))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(wrapLines ? Color.accentColor : Color(red: 0.75, green: 0.80, blue: 0.88))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                wrapLines ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .help(
            wrapLines
                ? L10n.tr("关闭代码块自动换行（切换为横向滚动）", "Disable code block line wrapping (horizontal scroll)")
                : L10n.tr("开启代码块自动换行", "Enable code block line wrapping")
        )
        .accessibilityLabel(L10n.tr("代码块自动换行", "Wrap Code Lines"))
        .accessibilityValue(wrapLines ? L10n.tr("已开启", "On") : L10n.tr("已关闭", "Off"))
        .animation(.easeInOut(duration: 0.15), value: wrapLines)
    }
}

@MainActor
final class CodeWrapMeasurer {
    static let shared = CodeWrapMeasurer()
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)

    private init() {
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
    }

    func measureHeight(
        for code: String,
        fontSize: CGFloat,
        innerWidth: CGFloat,
        attributes: [NSAttributedString.Key: Any]
    ) -> CGFloat {
        let minLineHeight = CodeMetricsCache.fontMetrics(for: fontSize).lineHeight
        guard !code.isEmpty else {
            return minLineHeight + CodeContentView.inset * 2
        }
        storage.setAttributedString(NSAttributedString(string: code, attributes: attributes))
        container.containerSize = NSSize(width: max(1, innerWidth), height: CGFloat.greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let usedHeight = ceil(layoutManager.usedRect(for: container).height)
        // Release backing string so the shared scratch storage never retains a large code block.
        storage.setAttributedString(NSAttributedString())
        return max(minLineHeight, usedHeight) + CodeContentView.inset * 2
    }
}

// A lazy transcript must receive a finite height without asking a nested SwiftUI
// ScrollView to derive its ideal size from unwrapped text. AppKit owns scrolling;
// SwiftUI only measures the bounded viewport, independent of code line width.
struct CodeContentView: NSViewRepresentable {
    let code: String
    let fontSize: CGFloat
    let wrapLines: Bool
    let documentHeight: CGFloat
    var viewportHeight: CGFloat { min(Self.maximumHeight, documentHeight) }
    init(code: String, fontSize: CGFloat = 12.5, wrapLines: Bool = false) {
        self.code = code
        self.fontSize = fontSize
        self.wrapLines = wrapLines
        documentHeight = Self.contentHeight(for: code, fontSize: fontSize)
    }
    static let lineSpacing: CGFloat = 3.5
    static let inset: CGFloat = 12
    static let maximumHeight: CGFloat = 360

    struct WrappedMetrics: Equatable {
        let viewportHeight: CGFloat
        let exceedsMaximumHeight: Bool
    }

    static func contentHeight(for code: String, fontSize: CGFloat = 12.5) -> CGFloat {
        let metrics = CodeMetricsCache.fontMetrics(for: fontSize)
        let lines = CodeMetricsCache.summary(for: code).lineCount
        return CGFloat(lines) * (metrics.lineHeight + lineSpacing) + inset * 2
    }

    static func viewportHeight(for code: String, fontSize: CGFloat = 12.5) -> CGFloat {
        min(maximumHeight, contentHeight(for: code, fontSize: fontSize))
    }

    @MainActor
    static func wrappedViewportHeight(for code: String, fontSize: CGFloat = 12.5, width: CGFloat) -> CGFloat {
        let unwrapped = contentHeight(for: code, fontSize: fontSize)
        return wrappedMetrics(
            for: code,
            fontSize: fontSize,
            availableWidth: width,
            unwrappedHeight: unwrapped,
            attributes: textAttributes(fontSize: fontSize, wrapLines: true)
        ).viewportHeight
    }

    @MainActor
    static func textAttributes(fontSize: CGFloat, wrapLines: Bool) -> [NSAttributedString.Key: Any] {
        CodeMetricsCache.textAttributes(for: fontSize, wrapLines: wrapLines)
    }

    /// Computes a bounded viewport height for wrapped code, short-circuiting
    /// non-wrapping and overflowing blocks without running full AppKit layout.
    @MainActor
    static func wrappedMetrics(
        for code: String,
        fontSize: CGFloat,
        availableWidth: CGFloat,
        unwrappedHeight: CGFloat,
        attributes: [NSAttributedString.Key: Any]
    ) -> WrappedMetrics {
        let innerWidth = availableWidth - Self.inset * 2
        guard innerWidth.isFinite, innerWidth > 1 else {
            return WrappedMetrics(
                viewportHeight: min(Self.maximumHeight, unwrappedHeight),
                exceedsMaximumHeight: unwrappedHeight > Self.maximumHeight
            )
        }
        let quantizedWidth = (availableWidth * 2).rounded() / 2
        if let cached = CodeMetricsCache.wrappedMetrics(
            for: code,
            fontSize: fontSize,
            quantizedWidth: quantizedWidth
        ) {
            return cached
        }

        if unwrappedHeight > Self.maximumHeight {
            let result = WrappedMetrics(viewportHeight: Self.maximumHeight, exceedsMaximumHeight: true)
            CodeMetricsCache.storeWrappedMetrics(result, for: code, fontSize: fontSize, quantizedWidth: quantizedWidth)
            return result
        }

        let fontMetrics = CodeMetricsCache.fontMetrics(for: fontSize)
        let summary = CodeMetricsCache.summary(for: code)

        // No-wrap fast path: if every line's conservative width upper bound fits
        // inside innerWidth, exact height needs zero NSLayoutManager work.
        if code.isEmpty || CGFloat(summary.maxLineUpperBoundColumns) * fontMetrics.asciiAdvance <= innerWidth - 2 {
            let visualLines = summary.lineCount
            let usedHeight = ceil(
                CGFloat(visualLines) * fontMetrics.layoutLineHeight
                + CGFloat(max(0, visualLines - 1)) * Self.lineSpacing
            )
            let exactHeight = max(fontMetrics.lineHeight, usedHeight) + Self.inset * 2
            let result = WrappedMetrics(
                viewportHeight: min(Self.maximumHeight, exactHeight),
                exceedsMaximumHeight: exactHeight > Self.maximumHeight
            )
            CodeMetricsCache.storeWrappedMetrics(result, for: code, fontSize: fontSize, quantizedWidth: quantizedWidth)
            return result
        }

        let lineStep = max(1, fontMetrics.lineHeight + Self.lineSpacing)
        let maxVisualLines = Int(ceil((Self.maximumHeight - Self.inset * 2) / lineStep)) + 1
        let safeCharsPerLine = max(1, Int(ceil(innerWidth / fontMetrics.asciiAdvance)) + 1)

        if wrappedLineLowerBoundExceeds(code, safeCharsPerLine: safeCharsPerLine, limit: maxVisualLines) {
            let result = WrappedMetrics(viewportHeight: Self.maximumHeight, exceedsMaximumHeight: true)
            CodeMetricsCache.storeWrappedMetrics(result, for: code, fontSize: fontSize, quantizedWidth: quantizedWidth)
            return result
        }

        let exactHeight = CodeWrapMeasurer.shared.measureHeight(
            for: code,
            fontSize: fontSize,
            innerWidth: innerWidth,
            attributes: attributes
        )
        let result = WrappedMetrics(
            viewportHeight: min(Self.maximumHeight, exactHeight),
            exceedsMaximumHeight: exactHeight > Self.maximumHeight
        )
        CodeMetricsCache.storeWrappedMetrics(result, for: code, fontSize: fontSize, quantizedWidth: quantizedWidth)
        return result
    }

    private static func wrappedLineLowerBoundExceeds(_ code: String, safeCharsPerLine: Int, limit: Int) -> Bool {
        var copy = code
        return copy.withUTF8 { buffer in
            var visualLines = 1
            var lineColumns = 0
            var index = 0
            let count = buffer.count
            while index < count {
                let byte = buffer[index]
                if byte == 0x0A || byte == 0x0B || byte == 0x0C {
                    if lineColumns > safeCharsPerLine {
                        visualLines += (lineColumns - 1) / safeCharsPerLine
                    }
                    visualLines += 1
                    if visualLines > limit { return true }
                    lineColumns = 0
                    index += 1
                } else if byte == 0x0D {
                    if lineColumns > safeCharsPerLine {
                        visualLines += (lineColumns - 1) / safeCharsPerLine
                    }
                    visualLines += 1
                    if visualLines > limit { return true }
                    lineColumns = 0
                    index += (index + 1 < count && buffer[index + 1] == 0x0A) ? 2 : 1
                } else if byte >= 0x20 && byte <= 0x7E || byte == 0x09 {
                    lineColumns += 1
                    if lineColumns > safeCharsPerLine,
                       visualLines + (lineColumns - 1) / safeCharsPerLine > limit {
                        return true
                    }
                    index += 1
                } else if byte >= 0xE4 && byte <= 0xE9 {
                    // CJK Unified Ideographs lead bytes are always full-width (>= asciiAdvance).
                    lineColumns += 1
                    if lineColumns > safeCharsPerLine,
                       visualLines + (lineColumns - 1) / safeCharsPerLine > limit {
                        return true
                    }
                    index += 1
                } else {
                    index += 1
                }
            }
            if lineColumns > safeCharsPerLine {
                visualLines += (lineColumns - 1) / safeCharsPerLine
            }
            return visualLines > limit
        }
    }

    /// Estimates full wrapped document height for tall scrollable code blocks in a
    /// single UTF-8 pass without forcing eager AppKit text layout.
    @MainActor
    private static func estimatedWrappedHeight(for code: String, fontSize: CGFloat, innerWidth: CGFloat) -> CGFloat {
        let fontMetrics = CodeMetricsCache.fontMetrics(for: fontSize)
        let lineStep = max(1, fontMetrics.lineHeight + Self.lineSpacing)
        let charsPerLine = max(1, Int(floor(max(1, innerWidth) / fontMetrics.asciiAdvance)))

        var copy = code
        let visualLines = copy.withUTF8 { buffer -> Int in
            var lines = 1
            var columns = 0
            var index = 0
            let count = buffer.count
            while index < count {
                let byte = buffer[index]
                if byte == 0x0A || byte == 0x0B || byte == 0x0C {
                    if columns > charsPerLine {
                        lines += (columns - 1) / charsPerLine
                    }
                    lines += 1
                    columns = 0
                    index += 1
                } else if byte == 0x0D {
                    if columns > charsPerLine {
                        lines += (columns - 1) / charsPerLine
                    }
                    lines += 1
                    columns = 0
                    index += (index + 1 < count && buffer[index + 1] == 0x0A) ? 2 : 1
                } else if byte == 0x09 {
                    columns += 4
                    index += 1
                } else if byte < 0x80 {
                    columns += 1
                    index += 1
                } else {
                    if (byte & 0xC0) != 0x80 {
                        columns += 2
                    }
                    index += 1
                }
            }
            if columns > charsPerLine {
                lines += (columns - 1) / charsPerLine
            }
            return lines
        }
        return CGFloat(visualLines) * lineStep + Self.inset * 2
    }

    private static func lastLineStartUTF8Offset(in string: String) -> Int {
        var copy = string
        return copy.withUTF8 { buffer in
            var index = buffer.count
            while index > 0 {
                index -= 1
                let byte = buffer[index]
                if byte == 0x0A || byte == 0x0D {
                    return index + 1
                }
            }
            return 0
        }
    }

    /// Measures only candidate widest lines with AppKit instead of laying out the full code block.
    private static func maxContentWidth(in code: String, fromUTF8Offset startOffset: Int, attributes: [NSAttributedString.Key: Any]) -> CGFloat {
        struct LineCandidate {
            let start: Int
            let end: Int
            let estimatedWidth: Int
        }
        var copy = code
        return copy.withUTF8 { buffer in
            let count = buffer.count
            guard startOffset < count else { return 0 }

            let directMeasureLimit = 64
            let topCandidateLimit = 5
            var totalLines = 0
            var smallLines: [LineCandidate] = []
            smallLines.reserveCapacity(16)
            var topCandidates: [LineCandidate] = []
            topCandidates.reserveCapacity(topCandidateLimit)

            func recordLine(start: Int, end: Int, estimatedWidth: Int) {
                guard end > start else { return }
                let candidate = LineCandidate(start: start, end: end, estimatedWidth: estimatedWidth)
                totalLines += 1
                if totalLines <= directMeasureLimit {
                    smallLines.append(candidate)
                } else if !smallLines.isEmpty {
                    smallLines.removeAll(keepingCapacity: false)
                }
                if topCandidates.count < topCandidateLimit {
                    topCandidates.append(candidate)
                } else if let minIdx = topCandidates.indices.min(by: { topCandidates[$0].estimatedWidth < topCandidates[$1].estimatedWidth }),
                          estimatedWidth > topCandidates[minIdx].estimatedWidth {
                    topCandidates[minIdx] = candidate
                }
            }

            var lineStart = startOffset
            var estimatedWidth = 0
            var index = startOffset
            while index < count {
                let byte = buffer[index]
                if byte == 0x0A {
                    recordLine(start: lineStart, end: index, estimatedWidth: estimatedWidth)
                    index += 1
                    lineStart = index
                    estimatedWidth = 0
                } else if byte == 0x0D {
                    recordLine(start: lineStart, end: index, estimatedWidth: estimatedWidth)
                    index += (index + 1 < count && buffer[index + 1] == 0x0A) ? 2 : 1
                    lineStart = index
                    estimatedWidth = 0
                } else if byte == 0x09 {
                    estimatedWidth += 8
                    index += 1
                } else if byte < 0x80 {
                    estimatedWidth += 1
                    index += 1
                } else {
                    if (byte & 0xC0) != 0x80 {
                        estimatedWidth += 2
                    }
                    index += 1
                }
            }
            recordLine(start: lineStart, end: count, estimatedWidth: estimatedWidth)

            let linesToMeasure = smallLines.isEmpty ? topCandidates : smallLines
            var maxWidth: CGFloat = 0
            for candidate in linesToMeasure {
                let line = String(decoding: buffer[candidate.start..<candidate.end], as: UTF8.self)
                let width = (line as NSString).size(withAttributes: attributes).width
                if width > maxWidth {
                    maxWidth = width
                }
            }
            return ceil(maxWidth)
        }
    }

    // NSScrollView resizes NSTextView to its clip width while tiling. In unwrapped
    // mode keep the measured width so long lines remain horizontally reachable; in
    // wrapped mode track the clip width cleanly so text reflows on resize.
    @MainActor
    final class CodeTextView: NSTextView, TranscriptSelectableView {
        var wrapsLines: Bool = false
        var contentWidth: CGFloat = 0
        var isMultiBlockSelected: Bool = false
        var selectableTableRowID: String? = nil
        private weak var selectionCoordinator: TranscriptSelectionCoordinator?

        var selectableNSView: NSView { self }
        var selectableTextLength: Int { (string as NSString).length }
        var selectableSelectedRange: NSRange { selectedRange() }

        func setSelectableRange(_ range: NSRange) {
            if selectedRange() != range {
                setSelectedRange(range)
            }
            needsDisplay = true
        }

        func selectableCharacterIndex(atWindowPoint point: NSPoint) -> Int {
            transcriptCharacterIndex(atWindowPoint: point)
        }

        func selectableSubstring(for range: NSRange) -> String {
            transcriptSubstring(for: range)
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            refreshSelectionCoordinator()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refreshSelectionCoordinator()
        }

        private func refreshSelectionCoordinator() {
            guard superview != nil else {
                selectionCoordinator?.unregister(self)
                selectionCoordinator = nil
                return
            }
            if let scroll = TranscriptSelectionCoordinator.enclosingTranscriptScrollView(for: self) {
                let coordinator = TranscriptSelectionCoordinator.coordinator(for: scroll)
                if selectionCoordinator !== coordinator {
                    selectionCoordinator?.unregister(self)
                    selectionCoordinator = coordinator
                    coordinator.register(self)
                }
            } else {
                selectionCoordinator?.unregister(self)
                selectionCoordinator = nil
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount >= 2 {
                selectionCoordinator?.clearSelection(except: self)
                super.mouseDown(with: event)
                return
            }
            guard let coordinator = selectionCoordinator else {
                super.mouseDown(with: event)
                return
            }
            _ = coordinator.trackSelection(from: self, initialEvent: event)
        }

        override func copy(_ sender: Any?) {
            if let coordinator = selectionCoordinator, coordinator.hasMultiBlockSelection {
                if coordinator.copySelectedText() {
                    return
                }
            }
            super.copy(sender)
        }

        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(copy(_:)),
               let coordinator = selectionCoordinator,
               coordinator.hasMultiBlockSelection {
                return true
            }
            return super.validateUserInterfaceItem(item)
        }

        override func drawBackground(in rect: NSRect) {
            super.drawBackground(in: rect)
            if isMultiBlockSelected {
                drawMultiBlockSelectionHighlight(in: rect)
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            let width = wrapsLines ? newSize.width : max(newSize.width, contentWidth)
            super.setFrameSize(NSSize(width: width, height: newSize.height))
        }
    }

    final class CodeScrollView: OverlayScrollView {
        var wrapsLines: Bool = false
        var onWrappedBoundsChange: ((CodeScrollView, CGFloat) -> Void)?
        private var lastWrappedLayoutWidth: CGFloat = 0

        override var hasHorizontalScroller: Bool {
            didSet {
                if hasHorizontalScroller, !(horizontalScroller is TransparentOverlayScroller) {
                    horizontalScroller = TransparentOverlayScroller()
                }
            }
        }

        override var hasVerticalScroller: Bool {
            didSet {
                if hasVerticalScroller, !(verticalScroller is TransparentOverlayScroller) {
                    verticalScroller = TransparentOverlayScroller()
                }
            }
        }

        static func shouldForwardScrollWheel(
            deltaX: CGFloat,
            deltaY: CGFloat,
            hasHorizontalScroller: Bool,
            hasVerticalScroller: Bool
        ) -> Bool {
            if !hasVerticalScroller && !hasHorizontalScroller {
                return true
            }
            if abs(deltaY) >= abs(deltaX) {
                return !hasVerticalScroller
            }
            return !hasHorizontalScroller
        }

        func invalidateWrappedLayout() {
            lastWrappedLayoutWidth = 0
        }

        func recordWrappedLayoutSize(_ size: CGSize) {
            lastWrappedLayoutWidth = size.width
        }

        override func scrollWheel(with event: NSEvent) {
            if Self.shouldForwardScrollWheel(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                hasHorizontalScroller: hasHorizontalScroller,
                hasVerticalScroller: hasVerticalScroller
            ) {
                nextResponder?.scrollWheel(with: event)
                return
            }
            super.scrollWheel(with: event)
        }

        override func layout() {
            super.layout()
            guard wrapsLines else { return }
            let clipSize = contentView.bounds.size
            guard clipSize.width > 1 else { return }
            if lastWrappedLayoutWidth <= 0 || abs(clipSize.width - lastWrappedLayoutWidth) > 0.5 {
                lastWrappedLayoutWidth = clipSize.width
                onWrappedBoundsChange?(self, clipSize.width)
            }
        }
    }

    @MainActor
    final class Coordinator {
        var desiredCode: String = ""
        var desiredFontSize: CGFloat = 12.5
        var desiredWrapLines: Bool = false
        var desiredDocumentHeight: CGFloat = 0
        var desiredViewportHeight: CGFloat = 0

        var renderedCode: String = ""
        var renderedFontSize: CGFloat = 0
        var renderedWrapLines: Bool?
        var renderedDocumentHeight: CGFloat = 0
        var cachedMaxContentWidth: CGFloat = 0

        private var cachedWrappedCode: String = ""
        private var cachedWrappedFontSize: CGFloat = 0
        private var cachedWrappedWidthsOrder: [CGFloat] = []
        private var cachedWrappedMetricsByWidth: [CGFloat: WrappedMetrics] = [:]

        func attributes(for fontSize: CGFloat, wrapLines: Bool) -> [NSAttributedString.Key: Any] {
            CodeMetricsCache.textAttributes(for: fontSize, wrapLines: wrapLines)
        }

        func invalidateWrappedCache() {
            cachedWrappedWidthsOrder.removeAll(keepingCapacity: true)
            cachedWrappedMetricsByWidth.removeAll(keepingCapacity: true)
        }

        func resetRenderedState() {
            renderedCode = ""
            renderedFontSize = 0
            renderedWrapLines = nil
            renderedDocumentHeight = 0
        }

        func acquireScrollView() -> CodeScrollView {
            let scroll = CodeScrollViewPool.shared.acquire {
                let codeBg = NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.13, alpha: 1)
                let scroll = CodeScrollView()
                scroll.drawsBackground = true
                scroll.backgroundColor = codeBg
                scroll.contentView.drawsBackground = true
                scroll.contentView.backgroundColor = codeBg
                scroll.autohidesScrollers = true
                scroll.scrollerStyle = .overlay
                let text = CodeTextView()
                text.isEditable = false
                text.isSelectable = true
                text.isRichText = false
                text.allowsUndo = false
                text.isAutomaticQuoteSubstitutionEnabled = false
                text.isAutomaticDashSubstitutionEnabled = false
                text.isAutomaticTextReplacementEnabled = false
                text.isAutomaticSpellingCorrectionEnabled = false
                text.isAutomaticLinkDetectionEnabled = false
                text.isAutomaticDataDetectionEnabled = false
                text.isContinuousSpellCheckingEnabled = false
                text.isGrammarCheckingEnabled = false
                text.smartInsertDeleteEnabled = false
                text.layoutManager?.allowsNonContiguousLayout = true
                text.drawsBackground = true
                text.backgroundColor = codeBg
                text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                text.isVerticallyResizable = true
                text.textContainerInset = NSSize(width: CodeContentView.inset, height: CodeContentView.inset)
                text.textContainer?.lineFragmentPadding = 0
                text.textContainer?.heightTracksTextView = false
                scroll.documentView = text
                return scroll
            }
            scroll.onWrappedBoundsChange = { [weak self] scrollView, clipWidth in
                self?.applyWrappedLayout(to: scrollView, clipWidth: clipWidth)
            }
            scroll.setAccessibilityLabel(L10n.tr("代码，可选择和滚动", "Code, selectable and scrollable"))
            return scroll
        }

        func wrappedMetrics(
            for code: String,
            fontSize: CGFloat,
            availableWidth: CGFloat,
            unwrappedHeight: CGFloat
        ) -> WrappedMetrics {
            let quantizedWidth = availableWidth.isFinite ? (availableWidth * 2).rounded() / 2 : -1
            if cachedWrappedCode == code,
               cachedWrappedFontSize == fontSize,
               let cached = cachedWrappedMetricsByWidth[quantizedWidth] {
                return cached
            }
            let attrs = attributes(for: fontSize, wrapLines: true)
            let computed = CodeContentView.wrappedMetrics(
                for: code,
                fontSize: fontSize,
                availableWidth: availableWidth,
                unwrappedHeight: unwrappedHeight,
                attributes: attrs
            )
            if cachedWrappedCode != code || cachedWrappedFontSize != fontSize {
                cachedWrappedCode = code
                cachedWrappedFontSize = fontSize
                cachedWrappedWidthsOrder.removeAll(keepingCapacity: true)
                cachedWrappedMetricsByWidth.removeAll(keepingCapacity: true)
            }
            if cachedWrappedMetricsByWidth[quantizedWidth] == nil {
                if cachedWrappedWidthsOrder.count >= 4, let evicted = cachedWrappedWidthsOrder.first {
                    cachedWrappedWidthsOrder.removeFirst()
                    cachedWrappedMetricsByWidth.removeValue(forKey: evicted)
                }
                cachedWrappedWidthsOrder.append(quantizedWidth)
            }
            cachedWrappedMetricsByWidth[quantizedWidth] = computed
            return computed
        }

        func applyWrappedLayout(to scroll: CodeScrollView, clipWidth: CGFloat) {
            guard renderedWrapLines == true,
                  let text = scroll.documentView as? CodeTextView else { return }
            let metrics = wrappedMetrics(
                for: renderedCode,
                fontSize: renderedFontSize,
                availableWidth: clipWidth,
                unwrappedHeight: renderedDocumentHeight
            )
            let innerWidth = max(1, clipWidth - CodeContentView.inset * 2)
            text.textContainer?.containerSize = NSSize(width: innerWidth, height: CGFloat.greatestFiniteMagnitude)
            scroll.hasVerticalScroller = metrics.exceedsMaximumHeight

            let clipHeight = scroll.contentView.bounds.height
            if !metrics.exceedsMaximumHeight {
                text.isVerticallyResizable = false
                text.frame = NSRect(x: 0, y: 0, width: clipWidth, height: metrics.viewportHeight)
                if scroll.contentView.bounds.origin != .zero {
                    scroll.contentView.scroll(to: .zero)
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            } else {
                text.isVerticallyResizable = true
                let estimatedHeight = max(
                    clipHeight,
                    max(
                        renderedDocumentHeight,
                        CodeContentView.estimatedWrappedHeight(
                            for: renderedCode,
                            fontSize: renderedFontSize,
                            innerWidth: innerWidth
                        )
                    )
                )
                if abs(text.frame.width - clipWidth) > 0.5 || abs(text.frame.height - estimatedHeight) > 0.5 {
                    text.setFrameSize(NSSize(width: clipWidth, height: estimatedHeight))
                }
                if scroll.contentView.bounds.origin.x != 0 {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.origin.y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
            scroll.recordWrappedLayoutSize(scroll.contentView.bounds.size)
        }

        func apply(to scroll: CodeScrollView, restoreScrollOrigin: NSPoint = .zero, availableWidth: CGFloat? = nil) {
            scroll.setAccessibilityLabel(L10n.tr("代码，可选择和滚动", "Code, selectable and scrollable"))
            let code = desiredCode
            let fontSize = desiredFontSize
            let wrapLines = desiredWrapLines
            let height = desiredDocumentHeight
            let viewportHeight = desiredViewportHeight

            guard renderedCode != code
                    || renderedFontSize != fontSize
                    || renderedWrapLines != wrapLines,
                  let text = scroll.documentView as? CodeTextView else { return }

            let codeUnchanged = renderedCode == code
            let fontUnchanged = renderedFontSize == fontSize
            let previousSelection = codeUnchanged ? text.selectedRange() : nil
            let attributes = attributes(for: fontSize, wrapLines: wrapLines)

            let canUpdateParagraphStyleInPlace = codeUnchanged
                && fontUnchanged
                && renderedWrapLines != nil
                && renderedWrapLines != wrapLines
            let canAppend = fontUnchanged
                && renderedWrapLines == wrapLines
                && !renderedCode.isEmpty
                && code.hasPrefix(renderedCode)

            scroll.wrapsLines = wrapLines
            text.wrapsLines = wrapLines
            if !codeUnchanged || !fontUnchanged {
                invalidateWrappedCache()
            }
            scroll.invalidateWrappedLayout()

            if wrapLines {
                scroll.hasHorizontalScroller = false
                text.isHorizontallyResizable = false
                text.isVerticallyResizable = true
                text.autoresizingMask = [.width]
                text.contentWidth = 0
                text.textContainer?.widthTracksTextView = true
                text.textContainer?.heightTracksTextView = false

                if canUpdateParagraphStyleInPlace {
                    if let storage = text.textStorage,
                       storage.length > 0,
                       let paragraphStyle = attributes[.paragraphStyle] {
                        storage.beginEditing()
                        storage.addAttribute(
                            .paragraphStyle,
                            value: paragraphStyle,
                            range: NSRange(location: 0, length: storage.length)
                        )
                        storage.endEditing()
                    }
                } else if canAppend,
                   let splitIndex = code.utf8.index(code.utf8.startIndex,
                                                    offsetBy: renderedCode.utf8.count,
                                                    limitedBy: code.utf8.endIndex),
                   code[..<splitIndex] == renderedCode,
                   let storage = text.textStorage {
                    let suffix = String(code[splitIndex...])
                    storage.beginEditing()
                    storage.append(NSAttributedString(string: suffix, attributes: attributes))
                    storage.endEditing()
                } else {
                    text.textStorage?.setAttributedString(
                        CodeMetricsCache.attributedString(for: code, fontSize: fontSize, wrapLines: true)
                    )
                }

                renderedCode = code
                renderedFontSize = fontSize
                renderedWrapLines = true
                renderedDocumentHeight = height

                let clipWidth = availableWidth ?? scroll.contentView.bounds.width
                if clipWidth > 1 {
                    applyWrappedLayout(to: scroll, clipWidth: clipWidth)
                } else {
                    text.frame = NSRect(x: 0, y: 0, width: max(1, clipWidth), height: viewportHeight)
                    scroll.hasVerticalScroller = height > CodeContentView.maximumHeight
                }
            } else {
                scroll.hasHorizontalScroller = true
                text.isHorizontallyResizable = true
                text.isVerticallyResizable = false
                text.autoresizingMask = []
                text.textContainer?.widthTracksTextView = false
                text.textContainer?.heightTracksTextView = false

                let width: CGFloat
                if canUpdateParagraphStyleInPlace {
                    let maxWidth: CGFloat
                    if let cached = CodeMetricsCache.cachedMaxContentWidth(for: code, fontSize: fontSize) {
                        maxWidth = cached
                    } else {
                        maxWidth = CodeContentView.maxContentWidth(in: code, fromUTF8Offset: 0, attributes: attributes)
                        CodeMetricsCache.storeMaxContentWidth(maxWidth, for: code, fontSize: fontSize)
                    }
                    cachedMaxContentWidth = maxWidth
                    width = maxWidth + CodeContentView.inset * 2

                    text.textContainer?.containerSize = NSSize(width: max(1, width - CodeContentView.inset * 2), height: CGFloat.greatestFiniteMagnitude)
                    text.contentWidth = max(1, width)
                    if let storage = text.textStorage,
                       storage.length > 0,
                       let paragraphStyle = attributes[.paragraphStyle] {
                        storage.beginEditing()
                        storage.addAttribute(
                            .paragraphStyle,
                            value: paragraphStyle,
                            range: NSRange(location: 0, length: storage.length)
                        )
                        storage.endEditing()
                    }
                } else if canAppend,
                   let splitIndex = code.utf8.index(code.utf8.startIndex,
                                                    offsetBy: renderedCode.utf8.count,
                                                    limitedBy: code.utf8.endIndex),
                   code[..<splitIndex] == renderedCode,
                   let storage = text.textStorage {
                    let suffix = String(code[splitIndex...])
                    let affectedStartOffset = CodeContentView.lastLineStartUTF8Offset(in: renderedCode)
                    let affectedWidth = CodeContentView.maxContentWidth(in: code, fromUTF8Offset: affectedStartOffset, attributes: attributes)
                    cachedMaxContentWidth = max(cachedMaxContentWidth, affectedWidth)
                    CodeMetricsCache.storeMaxContentWidth(cachedMaxContentWidth, for: code, fontSize: fontSize)
                    width = cachedMaxContentWidth + CodeContentView.inset * 2

                    text.textContainer?.containerSize = NSSize(width: max(1, width - CodeContentView.inset * 2), height: CGFloat.greatestFiniteMagnitude)
                    text.contentWidth = max(1, width)
                    storage.beginEditing()
                    storage.append(NSAttributedString(string: suffix, attributes: attributes))
                    storage.endEditing()
                } else {
                    // Measure when content or typography changes, never during SwiftUI size proposals.
                    let maxWidth: CGFloat
                    if let cached = CodeMetricsCache.cachedMaxContentWidth(for: code, fontSize: fontSize) {
                        maxWidth = cached
                    } else {
                        maxWidth = CodeContentView.maxContentWidth(in: code, fromUTF8Offset: 0, attributes: attributes)
                        CodeMetricsCache.storeMaxContentWidth(maxWidth, for: code, fontSize: fontSize)
                    }
                    cachedMaxContentWidth = maxWidth
                    width = maxWidth + CodeContentView.inset * 2

                    text.textContainer?.containerSize = NSSize(width: max(1, width - CodeContentView.inset * 2), height: CGFloat.greatestFiniteMagnitude)
                    text.contentWidth = max(1, width)
                    text.textStorage?.setAttributedString(
                        CodeMetricsCache.attributedString(for: code, fontSize: fontSize, wrapLines: false)
                    )
                }

                text.frame = NSRect(x: 0, y: 0, width: max(1, width), height: height)
                scroll.hasVerticalScroller = height > CodeContentView.maximumHeight
                if height <= CodeContentView.maximumHeight, scroll.contentView.bounds.origin.y != 0 {
                    scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: 0))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
                renderedCode = code
                renderedFontSize = fontSize
                renderedWrapLines = false
                renderedDocumentHeight = height
            }

            if restoreScrollOrigin != .zero {
                let docSize = text.frame.size
                let clipSize = scroll.contentView.bounds.width > 1
                    ? scroll.contentView.bounds.size
                    : scroll.bounds.size
                let maxX = max(0, docSize.width - clipSize.width)
                let maxY = max(0, docSize.height - clipSize.height)
                let clamped = NSPoint(
                    x: min(max(0, restoreScrollOrigin.x), maxX),
                    y: min(max(0, restoreScrollOrigin.y), maxY)
                )
                if clamped != .zero {
                    scroll.contentView.scroll(to: clamped)
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }

            if let previousSelection, previousSelection.location + previousSelection.length <= (text.string as NSString).length {
                text.setSelectedRange(previousSelection)
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> CodeViewportContainerView {
        let container = CodeViewportContainerView()
        let coordinator = context.coordinator
        coordinator.desiredCode = code
        coordinator.desiredFontSize = fontSize
        coordinator.desiredWrapLines = wrapLines
        coordinator.desiredDocumentHeight = documentHeight
        coordinator.desiredViewportHeight = viewportHeight
        container.coordinator = coordinator
        return container
    }

    func updateNSView(_ container: CodeViewportContainerView, context: Context) {
        let coordinator = context.coordinator
        let codeChanged = coordinator.desiredCode != code
        let isStreamAppend = !coordinator.desiredCode.isEmpty && code.hasPrefix(coordinator.desiredCode)
        let wrapChanged = coordinator.desiredWrapLines != wrapLines
        if (codeChanged && !isStreamAppend) || wrapChanged {
            container.savedScrollOrigin = .zero
        }

        coordinator.desiredCode = code
        coordinator.desiredFontSize = fontSize
        coordinator.desiredWrapLines = wrapLines
        coordinator.desiredDocumentHeight = documentHeight
        coordinator.desiredViewportHeight = viewportHeight

        if let scroll = container.mountedScrollView {
            coordinator.apply(to: scroll)
        } else {
            container.evaluateVisibility()
        }
    }

    static func dismantleNSView(_ container: CodeViewportContainerView, coordinator: Coordinator) {
        container.dismantle()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CodeViewportContainerView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        guard wrapLines else {
            return CGSize(width: width, height: viewportHeight)
        }
        let metrics = context.coordinator.wrappedMetrics(
            for: code,
            fontSize: fontSize,
            availableWidth: width,
            unwrappedHeight: documentHeight
        )
        return CGSize(width: width, height: metrics.viewportHeight)
    }
}

// MARK: - Markdown Text Block

final class MarkdownTableBlockCache {
    private final class CacheEntry {
        let blocks: [MarkdownTextBlockContent]

        init(_ blocks: [MarkdownTextBlockContent]) {
            self.blocks = blocks
        }
    }

    static let sharedCacheCountLimit = 256
    static let maxSharedTextUTF8Bytes = 65_536

    private static let sharedCache: NSCache<NSString, CacheEntry> = {
        let cache = NSCache<NSString, CacheEntry>()
        cache.countLimit = sharedCacheCountLimit
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static func clearSharedCache() {
        sharedCache.removeAllObjects()
    }

    static func hasSharedCacheEntry(for text: String) -> Bool {
        sharedCache.object(forKey: text as NSString) != nil
    }

    private var source: String?
    private var value: [MarkdownTextBlockContent] = []

    func blocks(in text: String) -> [MarkdownTextBlockContent] {
        if source == text {
            return value
        }

        let utf8Count = text.utf8.count
        let cacheKey: NSString? = utf8Count <= Self.maxSharedTextUTF8Bytes ? (text as NSString) : nil
        if let cacheKey, let cached = Self.sharedCache.object(forKey: cacheKey) {
            source = text
            value = cached.blocks
            return value
        }

        let computed = MarkdownTable.blocks(in: text)
        source = text
        value = computed
        if let cacheKey {
            Self.sharedCache.setObject(CacheEntry(computed), forKey: cacheKey, cost: max(1, utf8Count))
        }
        return value
    }
}

private enum MarkdownGroupedBlock: Equatable {
    case richText([String])
    case table(MarkdownTable)
}

private struct MarkdownTextBlock: View, Equatable {
    let text: String
    let fontSize: Double
    @State private var blocksCache = MarkdownTableBlockCache()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.fontSize == rhs.fontSize
    }

    private func groupedBlocks() -> [MarkdownGroupedBlock] {
        let rawBlocks = blocksCache.blocks(in: text)
        var result: [MarkdownGroupedBlock] = []
        var pendingLines: [String] = []

        func flushLines() {
            guard !pendingLines.isEmpty else { return }
            result.append(.richText(pendingLines))
            pendingLines.removeAll(keepingCapacity: true)
        }

        for block in rawBlocks {
            switch block {
            case .line(let line):
                pendingLines.append(line)
            case .table(let table):
                flushLines()
                result.append(.table(table))
            }
        }
        flushLines()
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(groupedBlocks().enumerated()), id: \.offset) { _, block in
                switch block {
                case .table(let table):
                    MarkdownTableView(table: table, fontSize: ChatTypography.scaled(13.5, for: fontSize))
                        .equatable()
                case .richText(let lines):
                    MarkdownRichTextView(lines: lines, fontSize: fontSize)
                        .equatable()
                }
            }
        }
    }
}

// A streamed suffix changes only its line; completed lines keep their attributed text.
private struct MarkdownLineView: View, Equatable {
    let line: String
    let fontSize: Double

    @ViewBuilder var body: some View {
        if line.hasPrefix("### ") {
            inline(String(line.dropFirst(4)))
                .font(.system(size: ChatTypography.scaled(14, for: fontSize), weight: .bold))
                .padding(.top, 6)
        } else if line.hasPrefix("## ") {
            inline(String(line.dropFirst(3)))
                .font(.system(size: ChatTypography.scaled(16, for: fontSize), weight: .bold))
                .padding(.top, 8)
        } else if line.hasPrefix("# ") {
            inline(String(line.dropFirst(2)))
                .font(.system(size: ChatTypography.scaled(18, for: fontSize), weight: .bold))
                .padding(.top, 10)
        } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle()
                    .fill(Color.primary.opacity(0.6))
                    .frame(width: 4.5, height: 4.5)
                    .offset(y: -1)
                inline(String(line.dropFirst(2)))
                    .font(.system(size: ChatTypography.scaled(13.5, for: fontSize)))
            }
            .padding(.leading, 8)
        } else if line.hasPrefix("> ") {
            HStack(alignment: .top, spacing: 10) {
                Capsule()
                    .fill(Color.accentColor.opacity(0.7))
                    .frame(width: 3)
                inline(String(line.dropFirst(2)))
                    .font(.system(size: ChatTypography.scaled(13.5, for: fontSize)))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
            .background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else if line == "---" || line == "***" {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.5))
                .frame(height: 1)
                .padding(.vertical, 6)
        } else if line.isEmpty {
            Color.clear.frame(width: 0, height: 4)
        } else {
            inline(line)
                .font(.system(size: ChatTypography.scaled(13.5, for: fontSize)))
                .lineSpacing(2.5)
        }
    }

    private func inline(_ value: String) -> some View {
        let content = InlineMarkdown.parse(value)
        return Text(content)
            .modifier(MarkdownLinkCursor(enabled: content.runs.contains { $0.link != nil }))
            .environment(\.openURL, MarkdownLinkAction.handler)
    }
}

// MARK: - Link Handling

/// Opens markdown link clicks that survived `MarkdownLinkTarget` normalisation.
/// Local files open through `NSWorkspace`; everything else keeps the system behaviour.
enum MarkdownLinkAction {
    static let handler = OpenURLAction { url in
        switch MarkdownLinkTarget.resolve(url) {
        case .system:
            return .systemAction
        case .localFile(let fileURL):
            NSWorkspace.shared.open(fileURL)
            return .handled
        case .unsupported:
            return .discarded
        }
    }
}
