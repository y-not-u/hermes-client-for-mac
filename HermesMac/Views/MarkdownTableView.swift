import SwiftUI
import AppKit

// Keep parsed cells across streamed suffixes. The cache belongs to one table view
// and retains only its current cells, rather than every partial streamed value.
@MainActor final class MarkdownTableLayoutCache {
    struct CellKey: Hashable {
        let source: String
        let header: Bool
    }

    final class Cell {
        let content: AttributedString
        let measured: NSAttributedString
        let idealWidth: CGFloat
        private var heights: [CGFloat: CGFloat] = [:]

        init(source: String, header: Bool, fontSize: CGFloat) {
            content = InlineMarkdown.parse(source)
            let measured = NSMutableAttributedString(attributedString: NSAttributedString(content))
            let fullRange = NSRange(location: 0, length: measured.length)
            if fullRange.length > 0 {
                measured.addAttribute(.foregroundColor, value: NSColor.labelColor, range: fullRange)
            }
            for run in content.runs {
                let nsRange = NSRange(run.range, in: content)
                let intent = run.inlinePresentationIntent ?? []
                let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : header ? .semibold : .regular
                var font = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: fontSize, weight: weight) : NSFont.systemFont(ofSize: fontSize, weight: weight)
                if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                measured.addAttribute(.font, value: font, range: nsRange)
                if intent.contains(.code) {
                    measured.addAttribute(.backgroundColor, value: NSColor.labelColor.withAlphaComponent(0.06), range: nsRange)
                }
                if intent.contains(.strikethrough) {
                    measured.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: nsRange)
                }
                if let link = run.link {
                    measured.addAttribute(.link, value: link, range: nsRange)
                    measured.addAttribute(.foregroundColor, value: NSColor.linkColor, range: nsRange)
                }
            }
            self.measured = measured
            idealWidth = ceil(measured.size().width)
        }

        func height(for width: CGFloat, fontSize: CGFloat) -> CGFloat {
            if let height = heights[width] { return height }
            let bounds = measured.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
            let font = NSFont.systemFont(ofSize: fontSize)
            // Round up with a small allowance for SwiftUI's text baseline metrics.
            let height = ceil(max(bounds.height, font.ascender - font.descender + font.leading)) + 2
            heights = [width: height]
            return height
        }
    }

    struct Layout {
        let cells: [[Cell]]
        let widths: [CGFloat]
        let rowHeights: [CGFloat]
        var height: CGFloat { rowHeights.reduce(0, +) }
    }

    private final class SharedLayoutKey: NSObject {
        let table: MarkdownTable
        let fontSize: CGFloat
        private let cachedHash: Int

        init(table: MarkdownTable, fontSize: CGFloat) {
            self.table = table
            self.fontSize = fontSize
            var hasher = Hasher()
            hasher.combine(fontSize)
            hasher.combine(table.headers)
            hasher.combine(table.alignments.count)
            for alignment in table.alignments {
                switch alignment {
                case .leading: hasher.combine(0)
                case .center: hasher.combine(1)
                case .trailing: hasher.combine(2)
                }
            }
            hasher.combine(table.rows)
            self.cachedHash = hasher.finalize()
        }

        override var hash: Int { cachedHash }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? SharedLayoutKey else { return false }
            return fontSize == other.fontSize && table == other.table
        }
    }

    private final class SharedLayoutEntry {
        let layout: Layout
        let cells: [CellKey: Cell]

        init(layout: Layout, cells: [CellKey: Cell]) {
            self.layout = layout
            self.cells = cells
        }
    }

    static let sharedCacheCountLimit = 128
    static let maxSharedCellCount = 1024

    private static let sharedCache: NSCache<SharedLayoutKey, SharedLayoutEntry> = {
        let cache = NSCache<SharedLayoutKey, SharedLayoutEntry>()
        cache.countLimit = sharedCacheCountLimit
        return cache
    }()

    static func clearSharedCache() {
        sharedCache.removeAllObjects()
    }

    static func hasSharedCacheEntry(for table: MarkdownTable, fontSize: CGFloat) -> Bool {
        sharedCache.object(forKey: SharedLayoutKey(table: table, fontSize: fontSize)) != nil
    }

    private var table: MarkdownTable?
    private var fontSize: CGFloat?
    private var cells: [CellKey: Cell] = [:]
    private var layout: Layout?

    func layout(for table: MarkdownTable, fontSize: CGFloat) -> Layout {
        if self.table == table, self.fontSize == fontSize, let layout { return layout }

        let cellCount = table.headers.count + table.rows.reduce(0) { $0 + $1.count }
        let sharedKey: SharedLayoutKey? = cellCount <= Self.maxSharedCellCount
            ? SharedLayoutKey(table: table, fontSize: fontSize)
            : nil

        if let sharedKey, let cached = Self.sharedCache.object(forKey: sharedKey) {
            self.table = table
            self.fontSize = fontSize
            self.cells = cached.cells
            self.layout = cached.layout
            return cached.layout
        }

        if self.fontSize != fontSize { cells.removeAll() }
        var retained: [CellKey: Cell] = [:]
        let rows = ([table.headers] + table.rows).enumerated().map { index, row in
            row.map { source in
                let key = CellKey(source: source, header: index == 0)
                let cell = retained[key] ?? cells[key] ?? Cell(source: source, header: index == 0, fontSize: fontSize)
                retained[key] = cell
                return cell
            }
        }
        let widths = table.headers.indices.map { column in
            min(320, max(64, (rows.map { $0[column].idealWidth }.max() ?? 0) + 4))
        }
        let heights = rows.map { row in
            (row.indices.map { row[$0].height(for: widths[$0], fontSize: fontSize) }.max() ?? 0) + 16
        }
        let layout = Layout(cells: rows, widths: widths, rowHeights: heights)
        self.table = table
        self.fontSize = fontSize
        self.cells = retained
        self.layout = layout
        if let sharedKey {
            Self.sharedCache.setObject(SharedLayoutEntry(layout: layout, cells: retained), forKey: sharedKey)
        }
        return layout
    }
}

/// Horizontal-only `OverlayScrollView` for Markdown tables that always forwards
/// vertical scroll-wheel / trackpad gestures (and horizontal gestures when the
/// table fits without overflow) to the enclosing transcript scroll view.
final class MarkdownTableHorizontalScrollView: OverlayScrollView {
    override var hasHorizontalScroller: Bool {
        didSet {
            if hasHorizontalScroller, !(horizontalScroller is TransparentOverlayScroller) {
                horizontalScroller = TransparentOverlayScroller()
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasVerticalScroller = false
        hasHorizontalScroller = false
        autohidesScrollers = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        hasVerticalScroller = false
        hasHorizontalScroller = false
        autohidesScrollers = true
    }

    static func shouldForwardScrollWheel(
        deltaX: CGFloat,
        deltaY: CGFloat,
        canScrollHorizontally: Bool
    ) -> Bool {
        if !canScrollHorizontally {
            return true
        }
        return abs(deltaY) >= abs(deltaX)
    }

    private func updateHorizontalScrollerVisibility() {
        let docWidth = documentView?.frame.width ?? 0
        let clipWidth = contentView.bounds.width
        let needsHorizontal = clipWidth > 1 && docWidth > clipWidth + 0.5
        if hasHorizontalScroller != needsHorizontal {
            hasHorizontalScroller = needsHorizontal
        }
        if !needsHorizontal && contentView.bounds.origin.x != 0 {
            contentView.scroll(to: NSPoint(x: 0, y: contentView.bounds.origin.y))
            reflectScrolledClipView(contentView)
        }
    }

    override func layout() {
        super.layout()
        updateHorizontalScrollerVisibility()
    }

    override func scrollWheel(with event: NSEvent) {
        let docWidth = documentView?.frame.width ?? 0
        let clipWidth = contentView.bounds.width
        let canScrollHorizontally = clipWidth > 1 && docWidth > clipWidth + 0.5
        if Self.shouldForwardScrollWheel(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            canScrollHorizontally: canScrollHorizontally
        ) {
            if let enclosing = enclosingScrollViewForForwarding() {
                enclosing.scrollWheel(with: event)
            } else {
                nextResponder?.scrollWheel(with: event)
            }
            return
        }
        super.scrollWheel(with: event)
    }

    private func enclosingScrollViewForForwarding() -> NSScrollView? {
        var ancestor = superview
        while let current = ancestor {
            if let scroll = current as? NSScrollView, scroll !== self {
                return scroll
            }
            ancestor = current.superview
        }
        return nil
    }
}

private struct MarkdownTableHorizontalScrollContainer<Content: View>: NSViewRepresentable {
    let contentWidth: CGFloat
    let contentHeight: CGFloat
    let content: Content

    func makeNSView(context: Context) -> MarkdownTableHorizontalScrollView {
        let scroll = MarkdownTableHorizontalScrollView()
        let host = NSHostingView(rootView: content)
        host.frame = NSRect(x: 0, y: 0, width: max(1, contentWidth), height: max(1, contentHeight))
        scroll.documentView = host
        return scroll
    }

    func updateNSView(_ scroll: MarkdownTableHorizontalScrollView, context: Context) {
        let targetSize = NSSize(width: max(1, contentWidth), height: max(1, contentHeight))
        if let host = scroll.documentView as? NSHostingView<Content> {
            host.rootView = content
            if abs(host.frame.width - targetSize.width) > 0.5 || abs(host.frame.height - targetSize.height) > 0.5 {
                host.frame = NSRect(origin: .zero, size: targetSize)
            }
        } else {
            let host = NSHostingView(rootView: content)
            host.frame = NSRect(origin: .zero, size: targetSize)
            scroll.documentView = host
        }
        scroll.needsLayout = true
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownTableHorizontalScrollView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? max(1, $0) : nil } ?? max(1, contentWidth)
        return CGSize(width: width, height: max(1, contentHeight))
    }
}

struct MarkdownTableView: View, Equatable {
    let table: MarkdownTable
    let fontSize: CGFloat
    @State private var cache = MarkdownTableLayoutCache()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.table == rhs.table && lhs.fontSize == rhs.fontSize
    }

    var body: some View {
        let layout = cache.layout(for: table, fontSize: fontSize)
        let totalWidth = layout.widths.reduce(0) { $0 + $1 + 24 }
        MarkdownTableHorizontalScrollContainer(
            contentWidth: totalWidth,
            contentHeight: layout.height,
            content: VStack(spacing: 0) {
                ForEach(layout.cells.indices, id: \.self) { index in
                    row(layout.cells[index], rowIndex: index, widths: layout.widths, height: layout.rowHeights[index], header: index == 0)
                        .background(Color.secondary.opacity(index == 0 ? 0.09 : index.isMultiple(of: 2) ? 0.055 : 0.025))
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
        )
        // A nested horizontal scroll view must not derive an unbounded ideal
        // height through Grid while the transcript is also laying out/scrolling.
        .frame(height: layout.height)
        .padding(.bottom, 4)
    }

    private func nsTextAlignment(for column: Int) -> NSTextAlignment {
        switch table.alignments[column] {
        case .leading: return .left
        case .center: return .center
        case .trailing: return .right
        }
    }

    private func row(_ cells: [MarkdownTableLayoutCache.Cell], rowIndex: Int, widths: [CGFloat], height: CGFloat, header: Bool) -> some View {
        let rowID = "\(ObjectIdentifier(cache))-\(rowIndex)"
        return HStack(alignment: .top, spacing: 0) {
            ForEach(table.headers.indices, id: \.self) { column in
                MarkdownTableCellTextView(
                    attributedString: cells[column].measured,
                    alignment: nsTextAlignment(for: column),
                    rowID: rowID
                )
                .equatable()
                .frame(width: widths[column], alignment: .topLeading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .frame(height: height, alignment: .top)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(header ? 0.65 : 0.3))
                .frame(height: 0.5)
        }
    }
}
