import AppKit
import CoreText
import SwiftUI

// MARK: - Lightweight Selectable Non-Scrolling Code Display View

/// Ultra-lightweight `NSView` for non-scrolling code blocks (blocks that fit within
/// `CodeContentView.maximumHeight` and do not overflow horizontally). Draws cached
/// `NSAttributedString` directly without creating an `NSScrollView` or `NSTextView`,
/// while still participating fully in single-block and cross-block mouse selection.
@MainActor
final class InlineCodeDisplayView: NSView, TranscriptSelectableView, NSUserInterfaceValidations {
    private var code: String = ""
    private var fontSize: CGFloat = 12.5
    private var wrapLines: Bool = true
    private var attributed: NSAttributedString = NSAttributedString()
    private var cachedCTFrame: CTFrame?
    private var cachedCTFrameSize: CGSize = .zero
    private var selectionRange: NSRange = NSRange(location: 0, length: 0)
    var isMultiBlockSelected: Bool = false
    var selectableTableRowID: String? = nil
    private weak var selectionCoordinator: TranscriptSelectionCoordinator?

    private static let scratchStorage = NSTextStorage()
    private static let scratchLayout = NSLayoutManager()
    private static let scratchContainer: NSTextContainer = {
        let c = NSTextContainer(size: .zero)
        c.lineFragmentPadding = 0
        scratchLayout.addTextContainer(c)
        scratchStorage.addLayoutManager(scratchLayout)
        return c
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    var selectableNSView: NSView { self }
    var selectableTextLength: Int { (code as NSString).length }
    var selectableSelectedRange: NSRange { selectionRange }

    func configure(code: String, fontSize: CGFloat, wrapLines: Bool) {
        if self.code == code && self.fontSize == fontSize && self.wrapLines == wrapLines {
            return
        }
        self.code = code
        self.fontSize = fontSize
        self.wrapLines = wrapLines
        self.attributed = CodeMetricsCache.attributedString(for: code, fontSize: fontSize, wrapLines: wrapLines)
        self.cachedCTFrame = nil
        self.cachedCTFrameSize = .zero
        self.selectionRange = NSRange(location: 0, length: 0)
        self.isMultiBlockSelected = false
        needsDisplay = true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        code = ""
        attributed = NSAttributedString()
        cachedCTFrame = nil
        cachedCTFrameSize = .zero
        selectionRange = NSRange(location: 0, length: 0)
        isMultiBlockSelected = false
        selectionCoordinator?.unregister(self)
        selectionCoordinator = nil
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

    func setSelectableRange(_ range: NSRange) {
        if selectionRange != range {
            selectionRange = range
            needsDisplay = true
        }
    }

    func selectableCharacterIndex(atWindowPoint point: NSPoint) -> Int {
        let length = (code as NSString).length
        guard length > 0 else { return 0 }
        let local = convert(point, from: nil)
        let inset = CodeContentView.inset
        let innerWidth = max(1, bounds.width - inset * 2)
        let containerPoint = NSPoint(x: max(0, local.x - inset), y: max(0, local.y - inset))

        Self.scratchStorage.setAttributedString(attributed)
        Self.scratchContainer.containerSize = NSSize(
            width: wrapLines ? innerWidth : CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        Self.scratchLayout.ensureLayout(for: Self.scratchContainer)
        var fraction: CGFloat = 0
        let glyphIdx = Self.scratchLayout.glyphIndex(
            for: containerPoint,
            in: Self.scratchContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        var charIdx = Self.scratchLayout.characterIndexForGlyph(at: glyphIdx)
        if fraction >= 0.5 && charIdx < length {
            charIdx += 1
        }
        Self.scratchStorage.setAttributedString(NSAttributedString())
        return max(0, min(length, charIdx))
    }

    func selectableSubstring(for range: NSRange) -> String {
        let ns = code as NSString
        guard range.location >= 0, range.location + range.length <= ns.length else { return "" }
        return ns.substring(with: range)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            selectionCoordinator?.clearSelection(except: self)
            window?.makeFirstResponder(self)
            let idx = selectableCharacterIndex(atWindowPoint: event.locationInWindow)
            let ns = code as NSString
            if ns.length > 0 {
                let clamped = min(idx, ns.length - 1)
                let wordRange = ns.rangeOfComposedCharacterSequence(at: clamped)
                // Expand to word boundaries
                var start = wordRange.location
                var end = NSMaxRange(wordRange)
                let wordChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
                while start > 0, let scalar = UnicodeScalar(ns.character(at: start - 1)), wordChars.contains(scalar) {
                    start -= 1
                }
                while end < ns.length, let scalar = UnicodeScalar(ns.character(at: end)), wordChars.contains(scalar) {
                    end += 1
                }
                setSelectableRange(NSRange(location: start, length: max(1, end - start)))
            }
            return
        }
        if event.clickCount >= 3 {
            selectionCoordinator?.clearSelection(except: self)
            window?.makeFirstResponder(self)
            setSelectableRange(NSRange(location: 0, length: (code as NSString).length))
            return
        }
        if let coordinator = selectionCoordinator {
            _ = coordinator.trackSelection(from: self, initialEvent: event)
        }
    }

    @objc func copy(_ sender: Any?) {
        if let coordinator = selectionCoordinator, coordinator.hasMultiBlockSelection {
            if coordinator.copySelectedText() { return }
        }
        let text = selectableSubstring(for: selectionRange)
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            if let coordinator = selectionCoordinator, coordinator.hasMultiBlockSelection {
                return true
            }
            return selectionRange.length > 0
        }
        return false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let hasSelection = selectionRange.length > 0 || (selectionCoordinator?.hasMultiBlockSelection == true)
        guard hasSelection else { return nil }
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: L10n.tr("复制", "Copy"), action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.target = self
        menu.addItem(copyItem)
        return menu
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func draw(_ dirtyRect: NSRect) {
        let fillRect = bounds.intersection(dirtyRect)
        guard !fillRect.isEmpty else { return }
        NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.13, alpha: 1).setFill()
        fillRect.fill()

        guard attributed.length > 0 else { return }
        let inset = CodeContentView.inset
        let innerWidth = max(1, bounds.width - inset * 2)
        let innerHeight = max(1, bounds.height - inset * 2)

        if selectionRange.length > 0 {
            Self.scratchStorage.setAttributedString(attributed)
            Self.scratchContainer.containerSize = NSSize(
                width: wrapLines ? innerWidth : CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            Self.scratchLayout.ensureLayout(for: Self.scratchContainer)
            let glyphRange = Self.scratchLayout.glyphRange(forCharacterRange: selectionRange, actualCharacterRange: nil)
            if glyphRange.length > 0 {
                NSColor.selectedTextBackgroundColor.setFill()
                Self.scratchLayout.enumerateEnclosingRects(
                    forGlyphRange: glyphRange,
                    withinSelectedGlyphRange: glyphRange,
                    in: Self.scratchContainer
                ) { rect, _ in
                    let shifted = rect.offsetBy(dx: inset, dy: inset).intersection(dirtyRect)
                    if !shifted.isEmpty {
                        shifted.fill()
                    }
                }
            }
            Self.scratchStorage.setAttributedString(NSAttributedString())
        }

        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let frameSize = CGSize(width: innerWidth, height: innerHeight)
        let frame: CTFrame
        if let cached = cachedCTFrame,
           abs(cachedCTFrameSize.width - frameSize.width) <= 0.5,
           abs(cachedCTFrameSize.height - frameSize.height) <= 0.5 {
            frame = cached
        } else {
            let path = CGPath(rect: CGRect(origin: .zero, size: frameSize), transform: nil)
            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let created = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            cachedCTFrame = created
            cachedCTFrameSize = frameSize
            frame = created
        }

        ctx.saveGState()
        // Flip back to CoreText's bottom-up coordinate system for CTFrameDraw.
        ctx.translateBy(x: inset, y: bounds.height - inset)
        ctx.scaleBy(x: 1, y: -1)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }
}

// MARK: - Pure AppKit Code Block View (Zero-Layer-Explosion, Direct-Drawn Chrome)

/// Pure AppKit code block (direct-drawn header bar & pill buttons + lightweight
/// `InlineCodeDisplayView` for non-scrolling blocks or `CodeViewportContainerView`
/// for scrollable blocks).
@MainActor
final class AppKitCodeBlockView: NSView {
    static let headerHeight: CGFloat = 32

    let codeContainer = CodeViewportContainerView()
    private let inlineDisplayView = InlineCodeDisplayView()
    private let coordinator = CodeContentView.Coordinator()
    private var usesScrollContainer = false

    private var currentCode: String = ""
    private var currentLanguage: String = ""
    private var currentDisplayLanguage: String = "CODE"
    private var currentFontSize: Double = ChatTypography.defaultSize
    private var currentWrapLines: Bool = CodeBlockDisplay.defaultWrap
    private var currentAppLanguage: ResolvedLanguage = L10n.language
    private var onToggleWrap: (() -> Void)?
    private var copiedState = false
    private var copyResetTask: Task<Void, Never>?

    private var wrapButtonRect: NSRect = .zero
    private var copyButtonRect: NSRect = .zero

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        codeContainer.coordinator = coordinator
        inlineDisplayView.isHidden = true
        codeContainer.isHidden = true
        addSubview(inlineDisplayView)
        addSubview(codeContainer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        let cardPath = NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9)
        NSGraphicsContext.saveGraphicsState()
        cardPath.addClip()

        NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.13, alpha: 1).setFill()
        bounds.fill()

        let headerRect = NSRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight)
        if headerRect.intersects(dirtyRect) {
            NSColor(calibratedRed: 0.15, green: 0.16, blue: 0.19, alpha: 1).setFill()
            headerRect.fill()

            let labelAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .bold),
                .foregroundColor: NSColor(calibratedRed: 0.75, green: 0.80, blue: 0.88, alpha: 1)
            ]
            let labelStr = "</> " + currentDisplayLanguage
            let labelSize = (labelStr as NSString).size(withAttributes: labelAttrs)
            let badgeW = min(max(44, ceil(labelSize.width) + 12), max(44, bounds.width - 150))
            let badgeRect = NSRect(x: 12, y: 6, width: badgeW, height: 20)
            NSColor.white.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4).fill()

            let textRect = NSRect(
                x: badgeRect.minX + 6,
                y: badgeRect.minY + floor((badgeRect.height - labelSize.height) * 0.5),
                width: max(8, badgeRect.width - 12),
                height: ceil(labelSize.height)
            )
            (labelStr as NSString).draw(in: textRect, withAttributes: labelAttrs)

            // Wrap button pill
            let normalFg = NSColor(calibratedRed: 0.75, green: 0.80, blue: 0.88, alpha: 1)
            (currentWrapLines
                ? NSColor.controlAccentColor.withAlphaComponent(0.18)
                : NSColor.white.withAlphaComponent(0.08)).setFill()
            NSBezierPath(roundedRect: wrapButtonRect, xRadius: 5, yRadius: 5).fill()
            drawCenteredTitle(
                L10n.tr("换行", "Wrap"),
                in: wrapButtonRect,
                color: currentWrapLines ? .controlAccentColor : normalFg
            )

            // Copy button pill
            NSColor.white.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: copyButtonRect, xRadius: 5, yRadius: 5).fill()
            drawCenteredTitle(
                copiedState ? L10n.tr("已复制", "Copied") : L10n.tr("复制", "Copy"),
                in: copyButtonRect,
                color: copiedState ? .systemGreen : normalFg
            )
        }

        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.1).setStroke()
        let borderPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.4, dy: 0.4), xRadius: 9, yRadius: 9)
        borderPath.lineWidth = 0.8
        borderPath.stroke()
    }

    private func drawCenteredTitle(_ title: String, in rect: NSRect, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: color
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        let drawRect = NSRect(
            x: rect.minX + floor((rect.width - size.width) * 0.5),
            y: rect.minY + floor((rect.height - size.height) * 0.5),
            width: ceil(size.width),
            height: ceil(size.height)
        )
        (title as NSString).draw(in: drawRect, withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if wrapButtonRect.contains(point) {
            onToggleWrap?()
            return
        }
        if copyButtonRect.contains(point) {
            handleCopy()
            return
        }
        super.mouseDown(with: event)
    }

    func configure(
        code: String,
        language: String,
        fontSize: Double,
        wrapLines: Bool,
        appLanguage: ResolvedLanguage,
        onToggleWrap: @escaping () -> Void
    ) {
        let codeChanged = currentCode != code
        let isStreamAppend = !currentCode.isEmpty && code.hasPrefix(currentCode)
        let wrapChanged = currentWrapLines != wrapLines
        if (codeChanged && !isStreamAppend) || wrapChanged {
            codeContainer.savedScrollOrigin = .zero
        }

        currentCode = code
        currentLanguage = language
        currentFontSize = fontSize
        currentWrapLines = wrapLines
        currentAppLanguage = appLanguage
        self.onToggleWrap = onToggleWrap
        copiedState = false

        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        currentDisplayLanguage = trimmed.isEmpty ? "CODE" : trimmed.uppercased()

        let scaledFont = ChatTypography.scaled(12.5, for: fontSize)
        let docHeight = CodeContentView.contentHeight(for: code, fontSize: scaledFont)
        coordinator.desiredCode = code
        coordinator.desiredFontSize = scaledFont
        coordinator.desiredWrapLines = wrapLines
        coordinator.desiredDocumentHeight = docHeight
        coordinator.desiredViewportHeight = min(CodeContentView.maximumHeight, docHeight)

        updateDisplayMode(forWidth: bounds.width)
        needsLayout = true
        needsDisplay = true
    }

    private func needsScrolling(forWidth width: CGFloat) -> Bool {
        let scaledFont = ChatTypography.scaled(12.5, for: currentFontSize)
        let docHeight = CodeContentView.contentHeight(for: currentCode, fontSize: scaledFont)
        if docHeight > CodeContentView.maximumHeight {
            return true
        }
        if currentWrapLines {
            guard width > 1 else { return false }
            return coordinator.wrappedMetrics(
                for: currentCode,
                fontSize: scaledFont,
                availableWidth: width,
                unwrappedHeight: docHeight
            ).exceedsMaximumHeight
        } else {
            // Unwrapped mode needs horizontal scrolling if any line can exceed the container width.
            let fontMetrics = CodeMetricsCache.fontMetrics(for: scaledFont)
            let summary = CodeMetricsCache.summary(for: currentCode)
            let innerWidth = max(1, width - CodeContentView.inset * 2)
            return width > 1 && CGFloat(summary.maxLineUpperBoundColumns) * fontMetrics.asciiAdvance > innerWidth
        }
    }

    private func updateDisplayMode(forWidth width: CGFloat) {
        let shouldScroll = needsScrolling(forWidth: width)
        usesScrollContainer = shouldScroll
        let scaledFont = ChatTypography.scaled(12.5, for: currentFontSize)
        if shouldScroll {
            inlineDisplayView.isHidden = true
            codeContainer.isHidden = false
            if let scroll = codeContainer.mountedScrollView {
                coordinator.apply(to: scroll, availableWidth: codeContainer.bounds.width > 1 ? codeContainer.bounds.width : nil)
            } else {
                codeContainer.evaluateVisibility()
            }
        } else {
            if codeContainer.mountedScrollView != nil {
                codeContainer.detachScrollView()
            }
            codeContainer.isHidden = true
            inlineDisplayView.isHidden = false
            inlineDisplayView.configure(code: currentCode, fontSize: scaledFont, wrapLines: currentWrapLines)
        }
    }

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        let scaledFont = ChatTypography.scaled(12.5, for: currentFontSize)
        let docHeight = CodeContentView.contentHeight(for: currentCode, fontSize: scaledFont)
        let bodyHeight: CGFloat
        if currentWrapLines {
            bodyHeight = coordinator.wrappedMetrics(
                for: currentCode,
                fontSize: scaledFont,
                availableWidth: max(1, width),
                unwrappedHeight: docHeight
            ).viewportHeight
        } else {
            bodyHeight = min(CodeContentView.maximumHeight, docHeight)
        }
        return Self.headerHeight + bodyHeight
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        copyResetTask?.cancel()
        copyResetTask = nil
        codeContainer.dismantle()
        inlineDisplayView.prepareForReuse()
        usesScrollContainer = false
        currentCode = ""
        currentLanguage = ""
        onToggleWrap = nil
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height

        let copyWidth: CGFloat = 54
        let wrapWidth: CGFloat = 54
        let rightEdge = w - 12
        copyButtonRect = NSRect(x: max(80, rightEdge - copyWidth), y: 5, width: copyWidth, height: 22)
        wrapButtonRect = NSRect(x: max(20, copyButtonRect.minX - 6 - wrapWidth), y: 5, width: wrapWidth, height: 22)

        let bodyRect = NSRect(x: 0, y: Self.headerHeight, width: w, height: max(0, h - Self.headerHeight))
        if w > 1 {
            updateDisplayMode(forWidth: w)
        }
        if usesScrollContainer {
            if codeContainer.frame != bodyRect {
                codeContainer.frame = bodyRect
            }
        } else {
            if inlineDisplayView.frame != bodyRect {
                inlineDisplayView.frame = bodyRect
            }
        }
    }

    private func handleCopy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(currentCode, forType: .string)
        copiedState = true
        needsDisplay = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            self?.copiedState = false
            self?.needsDisplay = true
        }
    }
}

// MARK: - Pure AppKit Transcript Message Row View (Direct-Drawn Chrome)

/// Pure AppKit message row view that draws avatar, header, role badge, and bubble
/// directly in `draw(_:)` so scrolling incurs zero SwiftUI `NSHostingView` overhead
/// and minimal CALayer/NSView allocations.
@MainActor
final class AppKitMessageRowView: NSView {
    struct Configuration {
        let message: Message
        let profileName: String
        let profileTitle: String
        let profileEmoji: String?
        let tools: [ToolCall]
        let isRunning: Bool
        let conversation: ConversationKey
        let store: AppStore
        let previewImage: (RemoteImageFile, String) -> Void
        let fontSize: Double
        let wrapLines: Bool
        let onToggleWrap: () -> Void
        let language: ResolvedLanguage
    }

    var rowID: String = ""
    var contentHash: Int = 0
    var onIntrinsicSizeInvalidated: ((String) -> Void)?

    private var config: Configuration?

    // Cached geometry for direct drawing in draw(_:)
    private var isUserMessage = false
    private var avatarRect: NSRect = .zero
    private var avatarTint: NSColor = .systemBlue
    private var avatarText: String = ""
    private var avatarIsEmoji = false
    private var titleText: String = ""
    private var titleRect: NSRect = .zero
    private var roleBadgeRect: NSRect = .zero
    private var roleBadgeText: String = ""
    private var deliveryText: String?
    private var deliveryRect: NSRect = .zero
    private var bubbleRect: NSRect = .zero
    private var copyButtonRect: NSRect = .zero
    private var copiedState = false
    private var copyResetTask: Task<Void, Never>?

    private var toolsHost: TranscriptRowHostView?
    private var generatingHost: TranscriptRowHostView?

    private enum SegmentItem {
        case richText(MarkdownRichTextNSView, lines: [String], fontSize: Double)
        case code(AppKitCodeBlockView, code: String, language: String, fontSize: Double, wrapLines: Bool)
        case hosted(TranscriptRowHostView, key: String, fixedWidth: Bool)
    }
    private var segmentItems: [SegmentItem] = []
    private var attachmentHosts: [TranscriptRowHostView] = []

    private var richTextPool: [MarkdownRichTextNSView] = []
    private var codeBlockPool: [AppKitCodeBlockView] = []

    private var lastLaidOutWidth: CGFloat = 0
    private let segmentCache = MarkdownSegmentCache()
    private let tableBlockCache = MarkdownTableBlockCache()

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard config != nil else { return }

        if isUserMessage {
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            if titleRect.intersects(dirtyRect) {
                (titleText as NSString).draw(in: titleRect, withAttributes: titleAttrs)
            }
            if let delivery = deliveryText, deliveryRect.intersects(dirtyRect) {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
                (delivery as NSString).draw(in: deliveryRect, withAttributes: attrs)
            }
            if !bubbleRect.isEmpty && bubbleRect.intersects(dirtyRect) {
                let path = NSBezierPath(roundedRect: bubbleRect, xRadius: 15, yRadius: 15)
                NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
                path.fill()
                NSColor.controlAccentColor.withAlphaComponent(0.2).setStroke()
                path.lineWidth = 0.8
                path.stroke()
            }
        } else {
            if avatarRect.intersects(dirtyRect) {
                let path = NSBezierPath(roundedRect: avatarRect, xRadius: 8, yRadius: 8)
                avatarTint.withAlphaComponent(0.16).setFill()
                path.fill()

                let font = avatarIsEmoji ? NSFont.systemFont(ofSize: 15) : NSFont.systemFont(ofSize: 12, weight: .bold)
                let color: NSColor = avatarIsEmoji ? .labelColor : avatarTint
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                let size = (avatarText as NSString).size(withAttributes: attrs)
                let textRect = NSRect(
                    x: avatarRect.minX + floor((avatarRect.width - size.width) * 0.5),
                    y: avatarRect.minY + floor((avatarRect.height - size.height) * 0.5),
                    width: ceil(size.width),
                    height: ceil(size.height)
                )
                (avatarText as NSString).draw(in: textRect, withAttributes: attrs)
            }

            if titleRect.intersects(dirtyRect) {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: NSColor.labelColor
                ]
                (titleText as NSString).draw(in: titleRect, withAttributes: attrs)
            }

            if roleBadgeRect.intersects(dirtyRect) {
                NSColor.secondaryLabelColor.withAlphaComponent(0.08).setFill()
                NSBezierPath(roundedRect: roleBadgeRect, xRadius: 7, yRadius: 7).fill()
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 9.5, weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
                let textRect = NSRect(x: roleBadgeRect.minX + 5, y: roleBadgeRect.minY + 1, width: roleBadgeRect.width - 10, height: 13)
                (roleBadgeText as NSString).draw(in: textRect, withAttributes: attrs)
            }

            if !bubbleRect.isEmpty && bubbleRect.intersects(dirtyRect) {
                let path = NSBezierPath(roundedRect: bubbleRect, xRadius: 15, yRadius: 15)
                NSColor.secondaryLabelColor.withAlphaComponent(0.08).setFill()
                path.fill()
                NSColor.secondaryLabelColor.withAlphaComponent(0.16).setStroke()
                path.lineWidth = 0.8
                path.stroke()
            }
        }

        if !copyButtonRect.isEmpty && copyButtonRect.intersects(dirtyRect) {
            let title = copiedState
                ? L10n.tr("已复制", "Copied")
                : (isUserMessage ? L10n.tr("复制", "Copy") : L10n.tr("复制回答", "Copy Reply"))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: copiedState ? NSColor.systemGreen : NSColor.tertiaryLabelColor
            ]
            let size = (title as NSString).size(withAttributes: attrs)
            let drawRect = NSRect(
                x: copyButtonRect.maxX - ceil(size.width),
                y: copyButtonRect.minY + floor((copyButtonRect.height - size.height) * 0.5),
                width: ceil(size.width),
                height: ceil(size.height)
            )
            (title as NSString).draw(in: drawRect, withAttributes: attrs)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !copyButtonRect.isEmpty && copyButtonRect.contains(point) {
            handleCopyMessage()
            return
        }
        // Forward clicks in blank areas of the row to the transcript document view so
        // dragging from row margins/gaps initiates cross-block selection smoothly.
        superview?.mouseDown(with: event)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        copyResetTask?.cancel()
        copyResetTask = nil
        copiedState = false
        rowID = ""
        contentHash = 0
        onIntrinsicSizeInvalidated = nil
        config = nil
        lastLaidOutWidth = 0
        recycleSegmentViews()
        recycleAttachments()
        if let toolsHost {
            toolsHost.onIntrinsicSizeInvalidated = nil
            toolsHost.rootView = AnyView(EmptyView())
            toolsHost.removeFromSuperview()
            self.toolsHost = nil
        }
        if let generatingHost {
            generatingHost.onIntrinsicSizeInvalidated = nil
            generatingHost.rootView = AnyView(EmptyView())
            generatingHost.removeFromSuperview()
            self.generatingHost = nil
        }
    }

    private func recycleSegmentViews() {
        for item in segmentItems {
            recycleSingleSegment(item)
        }
        segmentItems.removeAll(keepingCapacity: true)
    }

    private func recycleSingleSegment(_ item: SegmentItem) {
        switch item {
        case .richText(let view, _, _):
            view.isMultiBlockSelected = false
            view.setSelectedRange(NSRange(location: 0, length: 0))
            view.removeFromSuperview()
            if richTextPool.count < 8 {
                richTextPool.append(view)
            }
        case .code(let codeView, _, _, _, _):
            codeView.prepareForReuse()
            codeView.removeFromSuperview()
            if codeBlockPool.count < 8 {
                codeBlockPool.append(codeView)
            }
        case .hosted(let host, _, _):
            host.onIntrinsicSizeInvalidated = nil
            host.rootView = AnyView(EmptyView())
            host.removeFromSuperview()
        }
    }

    private func recycleAttachments() {
        for host in attachmentHosts {
            host.onIntrinsicSizeInvalidated = nil
            host.rootView = AnyView(EmptyView())
            host.removeFromSuperview()
        }
        attachmentHosts.removeAll(keepingCapacity: true)
    }

    private func acquireRichTextView() -> MarkdownRichTextNSView {
        if let reused = richTextPool.popLast() {
            return reused
        }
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
        return view
    }

    private func acquireCodeBlockView() -> AppKitCodeBlockView {
        if let reused = codeBlockPool.popLast() {
            return reused
        }
        return AppKitCodeBlockView(frame: .zero)
    }

    func configure(with newConfig: Configuration, width: CGFloat) -> CGFloat {
        let sameMessageID = self.config?.message.id == newConfig.message.id && self.config?.message.role == newConfig.message.role
        self.config = newConfig
        if !sameMessageID {
            recycleSegmentViews()
            copiedState = false
        }
        recycleAttachments()

        isUserMessage = newConfig.message.role == "user"

        if isUserMessage {
            titleText = L10n.tr("你", "You")
            deliveryText = newConfig.message.deliveryStatus?.isEmpty == false ? newConfig.message.deliveryStatus : nil

            if let toolsHost {
                toolsHost.removeFromSuperview()
                self.toolsHost = nil
            }
            if let generatingHost {
                generatingHost.removeFromSuperview()
                self.generatingHost = nil
            }

            let sent = newConfig.message.attachmentContent
            let text = sent?.text ?? newConfig.message.text
            let attachments = sent?.attachments ?? []
            buildSegments(for: text, renderMedia: false, config: newConfig)
            for attachment in attachments {
                let host = TranscriptRowHostView(rootView: AnyView(SentAttachmentCardProxy(attachment: attachment, language: newConfig.language)))
                host.translatesAutoresizingMaskIntoConstraints = true
                addSubview(host)
                attachmentHosts.append(host)
            }
        } else {
            configureAvatar(name: newConfig.profileName, displayName: newConfig.profileTitle, emoji: newConfig.profileEmoji)
            titleText = newConfig.profileTitle
            roleBadgeText = L10n.tr("AI 助手", "AI Assistant")
            deliveryText = nil

            if !newConfig.tools.isEmpty {
                let host = toolsHost ?? TranscriptRowHostView(rootView: AnyView(EmptyView()))
                host.isSuppressingIntrinsicNotifications = true
                host.rowID = rowID
                host.rootView = AnyView(TranscriptToolGroupProxy(tools: newConfig.tools, isRunning: newConfig.isRunning))
                host.isSuppressingIntrinsicNotifications = false
                host.onIntrinsicSizeInvalidated = { [weak self] _ in
                    guard let self, !self.rowID.isEmpty else { return }
                    self.onIntrinsicSizeInvalidated?(self.rowID)
                }
                if host.superview !== self {
                    addSubview(host)
                }
                toolsHost = host
            } else if let toolsHost {
                toolsHost.onIntrinsicSizeInvalidated = nil
                toolsHost.rootView = AnyView(EmptyView())
                toolsHost.removeFromSuperview()
                self.toolsHost = nil
            }

            let showGenerating = newConfig.message.text.isEmpty && newConfig.isRunning
                && (newConfig.tools.isEmpty || newConfig.tools.allSatisfy(\.complete))
            if !newConfig.message.text.isEmpty {
                if let generatingHost {
                    generatingHost.removeFromSuperview()
                    self.generatingHost = nil
                }
                buildSegments(for: newConfig.message.text, renderMedia: true, config: newConfig)
            } else {
                recycleSegmentViews()
                if showGenerating {
                    let host = generatingHost ?? TranscriptRowHostView(rootView: AnyView(EmptyView()))
                    host.rootView = AnyView(
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(L10n.tr("正在生成回复…", "Generating reply…"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.06), in: Capsule())
                    )
                    if host.superview !== self {
                        addSubview(host)
                    }
                    generatingHost = host
                } else if let generatingHost {
                    generatingHost.removeFromSuperview()
                    self.generatingHost = nil
                }
            }
        }

        needsDisplay = true
        return layoutContent(forWidth: width)
    }

    private func buildSegments(for text: String, renderMedia: Bool, config: Configuration) {
        guard !text.isEmpty else {
            recycleSegmentViews()
            return
        }
        let segments = segmentCache.segments(for: text, renderMedia: renderMedia)

        enum DesiredSegment {
            case richText([String])
            case code(String, String)
            case table(MarkdownTable)
            case image(String)
            case file(String)
        }

        var desired: [DesiredSegment] = []
        desired.reserveCapacity(segments.count)
        for segment in segments {
            switch segment {
            case .code(let code, let language):
                desired.append(.code(code, language))
            case .text(let chunk):
                let blocks = tableBlockCache.blocks(in: chunk)
                var pendingLines: [String] = []
                for block in blocks {
                    switch block {
                    case .line(let line):
                        pendingLines.append(line)
                    case .table(let table):
                        if !pendingLines.isEmpty {
                            desired.append(.richText(pendingLines))
                            pendingLines.removeAll(keepingCapacity: true)
                        }
                        desired.append(.table(table))
                    }
                }
                if !pendingLines.isEmpty {
                    desired.append(.richText(pendingLines))
                }
            case .image(let path):
                desired.append(.image(path))
            case .file(let path):
                desired.append(.file(path))
            }
        }

        var newItems: [SegmentItem] = []
        newItems.reserveCapacity(desired.count)

        for (index, target) in desired.enumerated() {
            let existing = index < segmentItems.count ? segmentItems[index] : nil
            switch target {
            case .richText(let lines):
                if case .richText(let view, let oldLines, let oldFontSize) = existing {
                    if oldLines != lines || oldFontSize != config.fontSize {
                        let attributed = MarkdownRichTextCache.shared.attributedString(for: lines, fontSize: config.fontSize)
                        view.textStorage?.setAttributedString(attributed)
                    }
                    newItems.append(.richText(view, lines: lines, fontSize: config.fontSize))
                } else {
                    if let existing { recycleSingleSegment(existing) }
                    let richView = acquireRichTextView()
                    let attributed = MarkdownRichTextCache.shared.attributedString(for: lines, fontSize: config.fontSize)
                    richView.textStorage?.setAttributedString(attributed)
                    addSubview(richView)
                    newItems.append(.richText(richView, lines: lines, fontSize: config.fontSize))
                }

            case .code(let code, let language):
                if case .code(let codeView, let oldCode, let oldLang, let oldFont, let oldWrap) = existing {
                    if oldCode != code || oldLang != language || oldFont != config.fontSize || oldWrap != config.wrapLines {
                        codeView.configure(
                            code: code,
                            language: language,
                            fontSize: config.fontSize,
                            wrapLines: config.wrapLines,
                            appLanguage: config.language,
                            onToggleWrap: config.onToggleWrap
                        )
                    }
                    newItems.append(.code(codeView, code: code, language: language, fontSize: config.fontSize, wrapLines: config.wrapLines))
                } else {
                    if let existing { recycleSingleSegment(existing) }
                    let codeView = acquireCodeBlockView()
                    codeView.configure(
                        code: code,
                        language: language,
                        fontSize: config.fontSize,
                        wrapLines: config.wrapLines,
                        appLanguage: config.language,
                        onToggleWrap: config.onToggleWrap
                    )
                    addSubview(codeView)
                    newItems.append(.code(codeView, code: code, language: language, fontSize: config.fontSize, wrapLines: config.wrapLines))
                }

            case .table(let table):
                let key = "table-\(table.headers.count)-\(table.rows.count)-\(config.fontSize)"
                if case .hosted(let host, let oldKey, true) = existing, oldKey == key {
                    host.rootView = AnyView(MarkdownTableView(table: table, fontSize: ChatTypography.scaled(13.5, for: config.fontSize)))
                    newItems.append(.hosted(host, key: key, fixedWidth: true))
                } else {
                    if let existing { recycleSingleSegment(existing) }
                    let tableHost = TranscriptRowHostView(rootView: AnyView(
                        MarkdownTableView(table: table, fontSize: ChatTypography.scaled(13.5, for: config.fontSize))
                    ))
                    tableHost.rowID = rowID
                    tableHost.onIntrinsicSizeInvalidated = { [weak self] _ in
                        guard let self, !self.rowID.isEmpty else { return }
                        self.onIntrinsicSizeInvalidated?(self.rowID)
                    }
                    addSubview(tableHost)
                    newItems.append(.hosted(tableHost, key: key, fixedWidth: true))
                }

            case .image(let path):
                let key = "img-\(path)"
                if case .hosted(let host, let oldKey, false) = existing, oldKey == key {
                    newItems.append(.hosted(host, key: key, fixedWidth: false))
                } else {
                    if let existing { recycleSingleSegment(existing) }
                    let request = RemoteImageRequest(conversation: config.conversation, messageID: config.message.id, path: path)
                    let host = TranscriptRowHostView(rootView: AnyView(
                        RemoteImageView(request: request, store: config.store, preview: config.previewImage)
                    ))
                    host.rowID = rowID
                    host.onIntrinsicSizeInvalidated = { [weak self] _ in
                        guard let self, !self.rowID.isEmpty else { return }
                        self.onIntrinsicSizeInvalidated?(self.rowID)
                    }
                    addSubview(host)
                    newItems.append(.hosted(host, key: key, fixedWidth: false))
                }

            case .file(let path):
                let key = "file-\(path)"
                if case .hosted(let host, let oldKey, false) = existing, oldKey == key {
                    newItems.append(.hosted(host, key: key, fixedWidth: false))
                } else {
                    if let existing { recycleSingleSegment(existing) }
                    let request = RemoteFileRequest(conversation: config.conversation, messageID: config.message.id, path: path)
                    let host = TranscriptRowHostView(rootView: AnyView(
                        RemoteFileView(request: request, store: config.store)
                    ))
                    host.rowID = rowID
                    host.onIntrinsicSizeInvalidated = { [weak self] _ in
                        guard let self, !self.rowID.isEmpty else { return }
                        self.onIntrinsicSizeInvalidated?(self.rowID)
                    }
                    addSubview(host)
                    newItems.append(.hosted(host, key: key, fixedWidth: false))
                }
            }
        }

        if desired.count < segmentItems.count {
            for index in desired.count..<segmentItems.count {
                recycleSingleSegment(segmentItems[index])
            }
        }
        segmentItems = newItems
    }

    @discardableResult
    func layoutContent(forWidth totalWidth: CGFloat) -> CGFloat {
        guard let config else { return 24 }
        let safeWidth = max(120, totalWidth)
        lastLaidOutWidth = safeWidth
        return isUserMessage
            ? layoutUserMessage(width: safeWidth, config: config)
            : layoutAssistantMessage(width: safeWidth, config: config)
    }

    override func layout() {
        super.layout()
        if bounds.width > 1, abs(bounds.width - lastLaidOutWidth) > 0.5 {
            _ = layoutContent(forWidth: bounds.width)
        }
    }

    private func layoutUserMessage(width: CGFloat, config: Configuration) -> CGFloat {
        var y: CGFloat = 0
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]
        let titleSize = (titleText as NSString).size(withAttributes: titleAttrs)
        let titleW = ceil(titleSize.width)
        let titleH = max(14, ceil(titleSize.height))
        titleRect = NSRect(x: width - titleW, y: y, width: titleW, height: titleH)

        let text = config.message.attachmentContent?.text ?? config.message.text
        copyButtonRect = text.isEmpty ? .zero : NSRect(x: titleRect.minX - 54, y: y - 1, width: 48, height: 16)
        y += titleH + 4

        if let delivery = deliveryText {
            let size = (delivery as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10)])
            let h = max(13, ceil(size.height))
            deliveryRect = NSRect(x: max(60, width - ceil(size.width)), y: y, width: ceil(size.width), height: h)
            y += h + 4
        } else {
            deliveryRect = .zero
        }

        if !segmentItems.isEmpty || !attachmentHosts.isEmpty {
            let maxBubbleWidth = max(120, width - 60)
            let innerMaxWidth = max(80, maxBubbleWidth - 28)
            let contentSize = measureAndPositionBubbleChildren(
                originX: 0,
                originY: y,
                maxInnerWidth: innerMaxWidth,
                config: config,
                shrinkWrap: true
            )
            let bubbleWidth = min(maxBubbleWidth, max(44, contentSize.width + 28))
            let bubbleHeight = contentSize.height + 20
            let bubbleX = width - bubbleWidth
            bubbleRect = NSRect(x: bubbleX, y: y, width: bubbleWidth, height: bubbleHeight)
            shiftBubbleChildren(byX: bubbleX)
            y += bubbleHeight
        } else {
            bubbleRect = .zero
        }

        return max(24, ceil(y))
    }

    private func layoutAssistantMessage(width: CGFloat, config: Configuration) -> CGFloat {
        avatarRect = NSRect(x: 0, y: 2, width: 28, height: 28)
        let contentX: CGFloat = 38
        let contentWidth = max(100, width - contentX)
        var y: CGFloat = 0

        let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]
        let titleSize = (titleText as NSString).size(withAttributes: titleAttrs)
        let titleH = max(16, ceil(titleSize.height))
        let titleW = min(ceil(titleSize.width), max(60, contentWidth - 110))
        titleRect = NSRect(x: contentX, y: y, width: titleW, height: titleH)

        let badgeAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9.5, weight: .medium)]
        let badgeW = ceil((roleBadgeText as NSString).size(withAttributes: badgeAttrs).width) + 10
        let badgeH: CGFloat = 15
        roleBadgeRect = NSRect(x: titleRect.maxX + 8, y: y + (titleH - badgeH) * 0.5, width: badgeW, height: badgeH)

        copyButtonRect = config.message.text.isEmpty ? .zero : NSRect(x: width - 64, y: y, width: 64, height: 16)
        y += titleH + 6

        if let toolsHost {
            toolsHost.frame = NSRect(x: contentX, y: y, width: contentWidth, height: 40)
            let h = max(36, ceil(toolsHost.fittingSize.height))
            toolsHost.frame = NSRect(x: contentX, y: y + 4, width: contentWidth, height: h)
            y += h + 10
        }

        if !segmentItems.isEmpty {
            let innerMaxWidth = max(80, contentWidth - 28)
            let contentSize = measureAndPositionBubbleChildren(
                originX: contentX,
                originY: y,
                maxInnerWidth: innerMaxWidth,
                config: config,
                shrinkWrap: false
            )
            let bubbleHeight = contentSize.height + 20
            bubbleRect = NSRect(x: contentX, y: y, width: contentWidth, height: bubbleHeight)
            y += bubbleHeight
        } else {
            bubbleRect = .zero
            if let generatingHost {
                let size = generatingHost.fittingSize
                let h = max(24, ceil(size.height))
                generatingHost.frame = NSRect(x: contentX, y: y, width: min(contentWidth, ceil(size.width)), height: h)
                y += h
            }
        }

        return max(34, ceil(y))
    }

    private func measureAndPositionBubbleChildren(
        originX: CGFloat,
        originY: CGFloat,
        maxInnerWidth: CGFloat,
        config: Configuration,
        shrinkWrap: Bool
    ) -> CGSize {
        var y: CGFloat = originY + 10
        let innerX = originX + 14
        var maxUsedWidth: CGFloat = 0
        let segmentSpacing: CGFloat = 12
        var isFirst = true

        for item in segmentItems {
            if !isFirst { y += segmentSpacing }
            isFirst = false

            switch item {
            case .richText(let view, let lines, _):
                let targetWidth: CGFloat
                if shrinkWrap {
                    let attributed = MarkdownRichTextCache.shared.attributedString(for: lines, fontSize: config.fontSize)
                    let ideal = ceil(attributed.size().width) + 2
                    targetWidth = min(maxInnerWidth, max(16, ideal))
                } else {
                    targetWidth = maxInnerWidth
                }
                let h = MarkdownRichTextCache.shared.measureHeight(for: lines, fontSize: config.fontSize, width: targetWidth)
                view.frame = NSRect(x: innerX, y: y, width: targetWidth, height: h)
                y += h
                maxUsedWidth = max(maxUsedWidth, targetWidth)

            case .code(let codeView, _, _, _, _):
                let h = codeView.preferredHeight(forWidth: maxInnerWidth)
                codeView.frame = NSRect(x: innerX, y: y, width: maxInnerWidth, height: h)
                y += h
                maxUsedWidth = max(maxUsedWidth, maxInnerWidth)

            case .hosted(let host, _, let fixedWidth):
                if fixedWidth {
                    host.frame = NSRect(x: innerX, y: y, width: maxInnerWidth, height: 40)
                    let h = max(24, ceil(host.fittingSize.height))
                    host.frame = NSRect(x: innerX, y: y, width: maxInnerWidth, height: h)
                    y += h
                    maxUsedWidth = max(maxUsedWidth, maxInnerWidth)
                } else {
                    let size = host.fittingSize
                    let w = min(maxInnerWidth, max(40, ceil(size.width)))
                    let h = max(24, ceil(size.height))
                    host.frame = NSRect(x: innerX, y: y, width: w, height: h)
                    y += h
                    maxUsedWidth = max(maxUsedWidth, w)
                }
            }
        }

        for host in attachmentHosts {
            if !isFirst { y += 8 }
            isFirst = false
            let size = host.fittingSize
            let w = min(maxInnerWidth, max(80, ceil(size.width)))
            let h = max(44, ceil(size.height))
            host.frame = NSRect(x: innerX, y: y, width: w, height: h)
            y += h
            maxUsedWidth = max(maxUsedWidth, w)
        }

        return CGSize(width: maxUsedWidth, height: max(0, y - (originY + 10)))
    }

    private func shiftBubbleChildren(byX dx: CGFloat) {
        guard dx != 0 else { return }
        for item in segmentItems {
            switch item {
            case .richText(let view, _, _):
                view.frame.origin.x += dx
            case .code(let codeView, _, _, _, _):
                codeView.frame.origin.x += dx
            case .hosted(let host, _, _):
                host.frame.origin.x += dx
            }
        }
        for host in attachmentHosts {
            host.frame.origin.x += dx
        }
    }

    private func configureAvatar(name: String, displayName: String, emoji: String?) {
        let palette: [NSColor] = [.systemBlue, .systemPurple, .systemTeal, .systemOrange, .systemPink, .systemIndigo]
        var hash = 0
        for scalar in name.unicodeScalars {
            hash = (hash &* 31) &+ Int(scalar.value)
        }
        avatarTint = palette[abs(hash) % palette.count]
        if let emoji, !emoji.isEmpty {
            avatarIsEmoji = true
            avatarText = emoji
        } else {
            avatarIsEmoji = false
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            avatarText = trimmed.first.map { String($0).uppercased() } ?? "H"
        }
    }

    private func handleCopyMessage() {
        guard let config else { return }
        let text = isUserMessage
            ? (config.message.attachmentContent?.text ?? config.message.text)
            : config.message.text
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copiedState = true
        needsDisplay = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            self?.copiedState = false
            self?.needsDisplay = true
        }
    }
}

// MARK: - Thin SwiftUI Proxies for Rare Sub-elements

private struct SentAttachmentCardProxy: View {
    let attachment: SentAttachment
    let language: ResolvedLanguage

    var body: some View {
        HStack(spacing: 8) {
            if let data = attachment.thumbnail, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 96, height: 64)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                Image(systemName: attachment.isImage ? "photo" : "doc")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: attachment.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                let ext = (attachment.name as NSString).pathExtension
                Text(attachment.isImage ? L10n.tr("图片", "Image") : (ext.isEmpty ? L10n.tr("文件", "File") : ext.uppercased()))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: 140, alignment: .leading)
        }
        .padding(6)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
        }
    }
}

private struct TranscriptToolGroupProxy: View {
    let tools: [ToolCall]
    let isRunning: Bool
    @State private var isExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            if let latest = tools.last {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: latest.complete ? "checkmark.circle.fill" : "gearshape.2.fill")
                            .foregroundStyle(latest.complete ? Color.accentColor : Color.orange)
                        Text(latest.name)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                        Text(latest.complete ? L10n.tr("执行完成", "Completed") : L10n.tr("执行中…", "Running…"))
                            .font(.system(size: 10))
                            .foregroundStyle(latest.complete ? Color.accentColor : Color.orange)
                        Spacer(minLength: 8)
                        Text(L10n.tr("\(tools.count) 次工具调用", tools.count == 1 ? "1 tool call" : "\(tools.count) tool calls"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if isExpanded {
                Divider().opacity(0.4)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(tools) { tool in
                            ToolCallRow(tool: tool)
                            if tool.id != tools.last?.id {
                                Divider().opacity(0.4).padding(.horizontal, 12)
                            }
                        }
                    }
                }
                .cleanScrollBars()
                .frame(height: 240)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 0.8)
        }
        .onChange(of: isRunning) { _, running in
            if !running { isExpanded = false }
        }
    }
}
