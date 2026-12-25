import AppKit
import SwiftUI

private extension NSAttributedString.Key {
    static let markdownBlockquote = NSAttributedString.Key("HermesMarkdownBlockquote")
    static let markdownHorizontalRule = NSAttributedString.Key("HermesMarkdownHorizontalRule")
}

/// Builds and caches `NSAttributedString` representations and measured heights for
/// contiguous Markdown text runs (headings, paragraphs, bullet lists, blockquotes,
/// horizontal rules, and inline formatting/links).
@MainActor
final class MarkdownRichTextCache {
    private final class AttributedKey: NSObject {
        let source: String
        let fontSize: Double
        private let cachedHash: Int

        init(source: String, fontSize: Double) {
            self.source = source
            self.fontSize = fontSize
            var hasher = Hasher()
            hasher.combine(source)
            hasher.combine(fontSize)
            self.cachedHash = hasher.finalize()
        }

        override var hash: Int { cachedHash }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? AttributedKey else { return false }
            return fontSize == other.fontSize && source == other.source
        }
    }

    private final class CacheEntry {
        let attributedString: NSAttributedString
        var heightOrder: [CGFloat] = []
        var heightsByWidth: [CGFloat: CGFloat] = [:]

        init(attributedString: NSAttributedString) {
            self.attributedString = attributedString
        }
    }

    static let shared = MarkdownRichTextCache()
    static let countLimit = 512
    static let maxCachedUTF8Bytes = 65_536

    private let cache: NSCache<AttributedKey, CacheEntry> = {
        let cache = NSCache<AttributedKey, CacheEntry>()
        cache.countLimit = countLimit
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private let scratchStorage = NSTextStorage()
    private let scratchLayoutManager = NSLayoutManager()
    private let scratchContainer = NSTextContainer(size: .zero)

    private init() {
        scratchContainer.lineFragmentPadding = 0
        scratchLayoutManager.addTextContainer(scratchContainer)
        scratchStorage.addLayoutManager(scratchLayoutManager)
    }

    func clear() {
        cache.removeAllObjects()
    }

    func attributedString(for lines: [String], fontSize: Double) -> NSAttributedString {
        let joined = lines.joined(separator: "\n")
        return entry(for: lines, joined: joined, fontSize: fontSize).attributedString
    }

    func measureHeight(for lines: [String], fontSize: Double, width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 1 else {
            return ceil(ChatTypography.scaled(13.5, for: fontSize) * 1.4)
        }
        let joined = lines.joined(separator: "\n")
        let entry = entry(for: lines, joined: joined, fontSize: fontSize)
        let quantizedWidth = (width * 2).rounded() / 2
        if let cached = entry.heightsByWidth[quantizedWidth] {
            return cached
        }

        let height = measureHeight(of: entry.attributedString, width: quantizedWidth)
        if entry.heightsByWidth[quantizedWidth] == nil {
            if entry.heightOrder.count >= 4, let evicted = entry.heightOrder.first {
                entry.heightOrder.removeFirst()
                entry.heightsByWidth.removeValue(forKey: evicted)
            }
            entry.heightOrder.append(quantizedWidth)
        }
        entry.heightsByWidth[quantizedWidth] = height
        return height
    }

    func measureHeight(of attributedString: NSAttributedString, width: CGFloat) -> CGFloat {
        guard attributedString.length > 0, width.isFinite, width > 1 else { return 0 }
        scratchStorage.setAttributedString(attributedString)
        scratchContainer.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        scratchLayoutManager.ensureLayout(for: scratchContainer)
        let used = ceil(scratchLayoutManager.usedRect(for: scratchContainer).height)
        scratchStorage.setAttributedString(NSAttributedString())
        return max(1, used)
    }

    private func entry(for lines: [String], joined: String, fontSize: Double) -> CacheEntry {
        let utf8Count = joined.utf8.count
        let key: AttributedKey? = utf8Count <= Self.maxCachedUTF8Bytes
            ? AttributedKey(source: joined, fontSize: fontSize)
            : nil
        if let key, let cached = cache.object(forKey: key) {
            return cached
        }
        let built = buildAttributedString(lines: lines, fontSize: fontSize)
        let entry = CacheEntry(attributedString: built)
        if let key {
            cache.setObject(entry, forKey: key, cost: max(1, utf8Count))
        }
        return entry
    }

    private func buildAttributedString(lines: [String], fontSize: Double) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let bodySize = ChatTypography.scaled(13.5, for: fontSize)
        let h1Size = ChatTypography.scaled(18, for: fontSize)
        let h2Size = ChatTypography.scaled(16, for: fontSize)
        let h3Size = ChatTypography.scaled(14, for: fontSize)
        let inlineCodeBg = NSColor.labelColor.withAlphaComponent(0.06)

        for (index, line) in lines.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n"))
            }
            let isFirst = index == 0
            let isLast = index == lines.count - 1
            let trailingSpacing: CGFloat = isLast ? 0 : 6

            if line.hasPrefix("### ") {
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacingBefore = isFirst ? 0 : 6
                paragraph.paragraphSpacing = trailingSpacing
                result.append(inlineAttributed(
                    String(line.dropFirst(4)),
                    baseFontSize: h3Size,
                    baseWeight: .bold,
                    baseColor: .labelColor,
                    paragraphStyle: paragraph,
                    inlineCodeBackground: inlineCodeBg
                ))
            } else if line.hasPrefix("## ") {
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacingBefore = isFirst ? 0 : 8
                paragraph.paragraphSpacing = trailingSpacing
                result.append(inlineAttributed(
                    String(line.dropFirst(3)),
                    baseFontSize: h2Size,
                    baseWeight: .bold,
                    baseColor: .labelColor,
                    paragraphStyle: paragraph,
                    inlineCodeBackground: inlineCodeBg
                ))
            } else if line.hasPrefix("# ") {
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacingBefore = isFirst ? 0 : 10
                paragraph.paragraphSpacing = trailingSpacing
                result.append(inlineAttributed(
                    String(line.dropFirst(2)),
                    baseFontSize: h1Size,
                    baseWeight: .bold,
                    baseColor: .labelColor,
                    paragraphStyle: paragraph,
                    inlineCodeBackground: inlineCodeBg
                ))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                let paragraph = NSMutableParagraphStyle()
                paragraph.firstLineHeadIndent = 8
                paragraph.headIndent = 20
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 20)]
                paragraph.lineSpacing = 2.0
                paragraph.paragraphSpacing = trailingSpacing

                let bullet = NSAttributedString(string: "•\t", attributes: [
                    .font: NSFont.systemFont(ofSize: bodySize, weight: .medium),
                    .foregroundColor: NSColor.labelColor.withAlphaComponent(0.6),
                    .paragraphStyle: paragraph
                ])
                result.append(bullet)
                result.append(inlineAttributed(
                    String(line.dropFirst(2)),
                    baseFontSize: bodySize,
                    baseWeight: .regular,
                    baseColor: .labelColor,
                    paragraphStyle: paragraph,
                    inlineCodeBackground: inlineCodeBg
                ))
            } else if line.hasPrefix("> ") {
                let paragraph = NSMutableParagraphStyle()
                paragraph.firstLineHeadIndent = 16
                paragraph.headIndent = 16
                paragraph.lineSpacing = 2.0
                paragraph.paragraphSpacingBefore = isFirst ? 2 : 4
                paragraph.paragraphSpacing = isLast ? 2 : 8

                let quote = inlineAttributed(
                    String(line.dropFirst(2)),
                    baseFontSize: bodySize,
                    baseWeight: .regular,
                    baseColor: .secondaryLabelColor,
                    paragraphStyle: paragraph,
                    inlineCodeBackground: inlineCodeBg
                )
                quote.addAttribute(.markdownBlockquote, value: true, range: NSRange(location: 0, length: quote.length))
                result.append(quote)
            } else if line == "---" || line == "***" {
                let paragraph = NSMutableParagraphStyle()
                paragraph.minimumLineHeight = 13
                paragraph.maximumLineHeight = 13
                paragraph.paragraphSpacing = trailingSpacing
                let rule = NSAttributedString(string: "\u{200B}", attributes: [
                    .font: NSFont.systemFont(ofSize: 1),
                    .foregroundColor: NSColor.clear,
                    .paragraphStyle: paragraph,
                    .markdownHorizontalRule: true
                ])
                result.append(rule)
            } else if line.isEmpty {
                let paragraph = NSMutableParagraphStyle()
                paragraph.minimumLineHeight = 4
                paragraph.maximumLineHeight = 4
                paragraph.paragraphSpacing = 0
                result.append(NSAttributedString(string: "", attributes: [
                    .font: NSFont.systemFont(ofSize: 4),
                    .paragraphStyle: paragraph
                ]))
            } else {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 2.5
                paragraph.paragraphSpacing = trailingSpacing
                result.append(inlineAttributed(
                    line,
                    baseFontSize: bodySize,
                    baseWeight: .regular,
                    baseColor: .labelColor,
                    paragraphStyle: paragraph,
                    inlineCodeBackground: inlineCodeBg
                ))
            }
        }
        return result
    }

    func inlineAttributed(
        _ source: String,
        baseFontSize: CGFloat,
        baseWeight: NSFont.Weight,
        baseColor: NSColor,
        paragraphStyle: NSParagraphStyle,
        inlineCodeBackground: NSColor
    ) -> NSMutableAttributedString {
        let parsed = InlineMarkdown.parse(source)
        let plain = String(parsed.characters)
        let attributed = NSMutableAttributedString(string: plain, attributes: [
            .font: NSFont.systemFont(ofSize: baseFontSize, weight: baseWeight),
            .foregroundColor: baseColor,
            .paragraphStyle: paragraphStyle
        ])
        guard !plain.isEmpty else { return attributed }

        for run in parsed.runs {
            let nsRange = NSRange(run.range, in: parsed)
            guard nsRange.length > 0 else { continue }
            let intent = run.inlinePresentationIntent ?? []
            let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : baseWeight
            var font: NSFont
            if intent.contains(.code) {
                font = NSFont.monospacedSystemFont(ofSize: max(10, baseFontSize - 0.5), weight: weight)
                attributed.addAttribute(.backgroundColor, value: inlineCodeBackground, range: nsRange)
            } else {
                font = NSFont.systemFont(ofSize: baseFontSize, weight: weight)
            }
            if intent.contains(.emphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            attributed.addAttribute(.font, value: font, range: nsRange)
            if intent.contains(.strikethrough) {
                attributed.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: nsRange)
            }
            if let link = run.link {
                attributed.addAttribute(.link, value: link, range: nsRange)
                attributed.addAttribute(.foregroundColor, value: NSColor.linkColor, range: nsRange)
            }
        }
        return attributed
    }
}

/// Non-scrolling, selectable `NSTextView` rendering contiguous Markdown text blocks
/// with native link handling, blockquote/rule drawing, and cross-block drag selection.
@MainActor
final class MarkdownRichTextNSView: NSTextView, TranscriptSelectableView {
    var isMultiBlockSelected = false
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
        let handledAsDrag = coordinator.trackSelection(from: self, initialEvent: event)
        if !handledAsDrag, let url = linkAtWindowPoint(event.locationInWindow) {
            _ = openMarkdownLink(url)
        }
    }

    @discardableResult
    func openMarkdownLink(_ url: URL) -> Bool {
        switch MarkdownLinkTarget.resolve(url) {
        case .system:
            NSWorkspace.shared.open(url)
            return true
        case .localFile(let fileURL):
            NSWorkspace.shared.open(fileURL)
            return true
        case .unsupported:
            return false
        }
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

    override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = abs(frame.size.width - newSize.width) > 0.5 || abs(frame.size.height - newSize.height) > 0.5
        super.setFrameSize(newSize)
        syncTextContainerSize(forceDisplay: sizeChanged)
    }

    override func layout() {
        super.layout()
        syncTextContainerSize(forceDisplay: false)
    }

    private func syncTextContainerSize(forceDisplay: Bool) {
        guard let textContainer else { return }
        let targetWidth = max(1, bounds.width)
        let targetSize = NSSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
        let containerChanged = abs(textContainer.containerSize.width - targetSize.width) > 0.5
            || textContainer.containerSize.height < max(1, bounds.height)
        if containerChanged {
            textContainer.containerSize = targetSize
        }
        if containerChanged || forceDisplay {
            layoutManager?.ensureLayout(for: textContainer)
            needsDisplay = true
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawBlockDecorations(in: rect)
        if isMultiBlockSelected {
            drawMultiBlockSelectionHighlight(in: rect)
        }
    }

    private func drawBlockDecorations(in dirtyRect: NSRect) {
        guard let storage = textStorage,
              let layoutManager,
              let textContainer,
              storage.length > 0 else { return }

        let fullRange = NSRange(location: 0, length: storage.length)
        let origin = textContainerOrigin

        storage.enumerateAttribute(.markdownBlockquote, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            var blockRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            blockRect.origin.x = 0
            blockRect.size.width = bounds.width
            blockRect = blockRect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 0, dy: -2)
            guard blockRect.intersects(dirtyRect) else { return }

            let bgPath = NSBezierPath(roundedRect: blockRect, xRadius: 6, yRadius: 6)
            NSColor.secondaryLabelColor.withAlphaComponent(0.05).setFill()
            bgPath.fill()

            let barRect = NSRect(x: blockRect.minX + 6, y: blockRect.minY + 3, width: 3, height: max(2, blockRect.height - 6))
            let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.5, yRadius: 1.5)
            NSColor.controlAccentColor.withAlphaComponent(0.7).setFill()
            barPath.fill()
        }

        storage.enumerateAttribute(.markdownHorizontalRule, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            let lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                .offsetBy(dx: origin.x, dy: origin.y)
            let ruleRect = NSRect(x: 0, y: floor(lineRect.midY), width: bounds.width, height: 1)
            guard ruleRect.intersects(dirtyRect) else { return }
            NSColor.separatorColor.withAlphaComponent(0.5).setFill()
            ruleRect.fill()
        }
    }
}

/// SwiftUI wrapper rendering a contiguous run of Markdown lines inside a single
/// `MarkdownRichTextNSView` for fast layout and free multi-line / cross-block selection.
struct MarkdownRichTextView: NSViewRepresentable, Equatable {
    let lines: [String]
    let fontSize: Double

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lines == rhs.lines && lhs.fontSize == rhs.fontSize
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var renderedLines: [String] = []
        var renderedFontSize: Double = 0

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL?
            if let direct = link as? URL {
                url = direct
            } else if let raw = link as? String {
                url = URL(string: raw)
            } else {
                url = nil
            }
            guard let url, let richView = textView as? MarkdownRichTextNSView else { return false }
            return richView.openMarkdownLink(url)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MarkdownRichTextNSView {
        let view = MarkdownRichTextNSView()
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.allowsUndo = false
        view.drawsBackground = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.layoutManager?.allowsNonContiguousLayout = true
        view.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .cursor: NSCursor.pointingHand
        ]
        view.delegate = context.coordinator
        applyContent(to: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ nsView: MarkdownRichTextNSView, context: Context) {
        applyContent(to: nsView, coordinator: context.coordinator)
    }

    private func applyContent(to view: MarkdownRichTextNSView, coordinator: Coordinator) {
        guard coordinator.renderedLines != lines || coordinator.renderedFontSize != fontSize else { return }
        let previousSelection = coordinator.renderedLines == lines ? view.selectedRange() : nil
        let attributed = MarkdownRichTextCache.shared.attributedString(for: lines, fontSize: fontSize)
        view.textStorage?.setAttributedString(attributed)
        view.needsDisplay = true
        coordinator.renderedLines = lines
        coordinator.renderedFontSize = fontSize
        if let previousSelection, previousSelection.location + previousSelection.length <= attributed.length {
            view.setSelectedRange(previousSelection)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownRichTextNSView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? max(1, $0) : nil } ?? 600
        let height = MarkdownRichTextCache.shared.measureHeight(for: lines, fontSize: fontSize, width: width)
        return CGSize(width: width, height: height)
    }
}

/// Lightweight selectable `NSTextView` for Markdown table cells so users can
/// drag-select freely across table cells and across surrounding prose/code blocks.
struct MarkdownTableCellTextView: NSViewRepresentable, Equatable {
    let attributedString: NSAttributedString
    let alignment: NSTextAlignment
    let rowID: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rowID == rhs.rowID
            && lhs.alignment == rhs.alignment
            && lhs.attributedString.isEqual(to: rhs.attributedString)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var lastAttributed: NSAttributedString?
        var lastAlignment: NSTextAlignment = .left

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL?
            if let direct = link as? URL {
                url = direct
            } else if let raw = link as? String {
                url = URL(string: raw)
            } else {
                url = nil
            }
            guard let url, let richView = textView as? MarkdownRichTextNSView else { return false }
            return richView.openMarkdownLink(url)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MarkdownRichTextNSView {
        let view = MarkdownRichTextNSView()
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.allowsUndo = false
        view.drawsBackground = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .cursor: NSCursor.pointingHand
        ]
        view.selectableTableRowID = rowID
        view.delegate = context.coordinator
        apply(to: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ nsView: MarkdownRichTextNSView, context: Context) {
        nsView.selectableTableRowID = rowID
        apply(to: nsView, coordinator: context.coordinator)
    }

    private func apply(to view: MarkdownRichTextNSView, coordinator: Coordinator) {
        if let last = coordinator.lastAttributed,
           coordinator.lastAlignment == alignment,
           last.isEqual(to: attributedString) {
            return
        }
        let mutable = NSMutableAttributedString(attributedString: attributedString)
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        mutable.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: mutable.length))
        view.textStorage?.setAttributedString(mutable)
        view.needsDisplay = true
        coordinator.lastAttributed = attributedString
        coordinator.lastAlignment = alignment
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownRichTextNSView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? max(1, $0) : nil } ?? 200
        let height = MarkdownRichTextCache.shared.measureHeight(of: attributedString, width: width)
        return CGSize(width: width, height: height)
    }
}
