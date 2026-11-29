import SwiftUI
import AppKit

struct MarkdownView: View, Equatable {
    let text: String
    var media: MediaPresentation? = nil
    @State private var parsed = MarkdownSegmentCache()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.media == rhs.media
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(parsed.segments(for: text, renderMedia: media != nil).enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .code(let code, let language):
                    CodeBlockView(code: code, language: language)
                        .equatable()
                case .text(let text):
                    MarkdownTextBlock(text: text)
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
    @AppStorage(ChatTypography.key) private var fontSize = ChatTypography.defaultSize
    let code: String
    let language: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.code == rhs.code && lhs.language == rhs.language
    }

    var displayLanguage: String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "CODE" : trimmed.uppercased()
    }

    var body: some View {
        let content = CodeContentView(code: code, fontSize: ChatTypography.scaled(12.5, for: fontSize))
        VStack(alignment: .leading, spacing: 0) {
            // Header bar
            HStack {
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

                CopyButton(text: code, labelText: "复制", isDark: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(red: 0.15, green: 0.16, blue: 0.19))

            // Code Content
            content
                .frame(height: content.viewportHeight)
                .frame(maxWidth: .infinity)
                .background(Color(red: 0.10, green: 0.11, blue: 0.13))
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.8)
        }
        .shadow(color: Color.black.opacity(0.12), radius: 3, y: 1.5)
    }
}

// A lazy transcript must receive a finite height without asking a nested SwiftUI
// ScrollView to derive its ideal size from unwrapped text. AppKit owns scrolling;
// SwiftUI only measures the bounded viewport, independent of code line width.
struct CodeContentView: NSViewRepresentable {
    let code: String
    let fontSize: CGFloat
    let documentHeight: CGFloat
    var viewportHeight: CGFloat { min(Self.maximumHeight, documentHeight) }
    init(code: String, fontSize: CGFloat = 12.5) {
        self.code = code
        self.fontSize = fontSize
        documentHeight = Self.contentHeight(for: code, fontSize: fontSize)
    }
    static let lineSpacing: CGFloat = 3.5
    static let inset: CGFloat = 12
    static let maximumHeight: CGFloat = 360

    static func contentHeight(for code: String, fontSize: CGFloat = 12.5) -> CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let lines = lineCount(in: code)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return CGFloat(lines) * (lineHeight + lineSpacing) + inset * 2
    }

    static func viewportHeight(for code: String, fontSize: CGFloat = 12.5) -> CGFloat {
        min(maximumHeight, contentHeight(for: code, fontSize: fontSize))
    }

    private static func lineCount(in code: String) -> Int {
        var copy = code
        return copy.withUTF8 { buffer in
            var lines = 1
            var index = 0
            let count = buffer.count
            while index < count {
                let byte = buffer[index]
                if byte == 0x0A || byte == 0x0B || byte == 0x0C {
                    lines += 1
                    index += 1
                } else if byte == 0x0D {
                    lines += 1
                    index += (index + 1 < count && buffer[index + 1] == 0x0A) ? 2 : 1
                } else if byte == 0xC2, index + 1 < count, buffer[index + 1] == 0x85 {
                    lines += 1
                    index += 2
                } else if byte == 0xE2, index + 2 < count, buffer[index + 1] == 0x80,
                          buffer[index + 2] == 0xA8 || buffer[index + 2] == 0xA9 {
                    lines += 1
                    index += 3
                } else {
                    index += 1
                }
            }
            return lines
        }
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

    // NSScrollView resizes NSTextView to its clip width while tiling. Keep the
    // measured unwrapped width so long lines remain reachable after resizing.
    final class UnwrappedTextView: NSTextView {
        var contentWidth: CGFloat = 0
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(NSSize(width: max(newSize.width, contentWidth), height: newSize.height))
        }
    }

    final class Coordinator {
        var renderedCode: String = ""
        var renderedFontSize: CGFloat = 0
        var cachedMaxContentWidth: CGFloat = 0
        var cachedAttributes: [NSAttributedString.Key: Any]?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScroller = TransparentOverlayScroller()
        scroll.verticalScroller = TransparentOverlayScroller()
        let text = UnwrappedTextView()
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.autoresizingMask = []
        text.drawsBackground = false
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isHorizontallyResizable = true
        text.isVerticallyResizable = true
        text.textContainerInset = NSSize(width: Self.inset, height: Self.inset)
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.heightTracksTextView = false
        scroll.documentView = text
        scroll.setAccessibilityLabel("代码，可选择和滚动")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.renderedCode != code || coordinator.renderedFontSize != fontSize,
              let text = scroll.documentView as? UnwrappedTextView else { return }

        let attributes: [NSAttributedString.Key: Any]
        if coordinator.renderedFontSize == fontSize, let cached = coordinator.cachedAttributes {
            attributes = cached
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = Self.lineSpacing
            paragraph.lineBreakMode = .byClipping
            let built: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
                .paragraphStyle: paragraph,
                .foregroundColor: NSColor(calibratedRed: 0.92, green: 0.94, blue: 0.96, alpha: 1)
            ]
            coordinator.cachedAttributes = built
            attributes = built
        }

        let height = documentHeight
        let canAppend = coordinator.renderedFontSize == fontSize
            && !coordinator.renderedCode.isEmpty
            && code.hasPrefix(coordinator.renderedCode)

        let width: CGFloat
        if canAppend,
           let splitIndex = code.utf8.index(code.utf8.startIndex,
                                            offsetBy: coordinator.renderedCode.utf8.count,
                                            limitedBy: code.utf8.endIndex),
           code[..<splitIndex] == coordinator.renderedCode,
           let storage = text.textStorage {
            let suffix = String(code[splitIndex...])
            let affectedStartOffset = Self.lastLineStartUTF8Offset(in: coordinator.renderedCode)
            let affectedWidth = Self.maxContentWidth(in: code, fromUTF8Offset: affectedStartOffset, attributes: attributes)
            coordinator.cachedMaxContentWidth = max(coordinator.cachedMaxContentWidth, affectedWidth)
            width = coordinator.cachedMaxContentWidth + Self.inset * 2

            text.textContainer?.containerSize = NSSize(width: max(1, width - Self.inset * 2), height: CGFloat.greatestFiniteMagnitude)
            text.contentWidth = max(1, width)
            storage.beginEditing()
            storage.append(NSAttributedString(string: suffix, attributes: attributes))
            storage.endEditing()
        } else {
            // Measure when content or typography changes, never during SwiftUI size proposals.
            let maxWidth = Self.maxContentWidth(in: code, fromUTF8Offset: 0, attributes: attributes)
            coordinator.cachedMaxContentWidth = maxWidth
            width = maxWidth + Self.inset * 2

            text.textContainer?.containerSize = NSSize(width: max(1, width - Self.inset * 2), height: CGFloat.greatestFiniteMagnitude)
            text.contentWidth = max(1, width)
            text.textStorage?.setAttributedString(NSAttributedString(string: code, attributes: attributes))
        }

        text.frame = NSRect(x: 0, y: 0, width: max(1, width), height: height)
        scroll.hasVerticalScroller = height > Self.maximumHeight
        coordinator.renderedCode = code
        coordinator.renderedFontSize = fontSize
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        return CGSize(width: width, height: viewportHeight)
    }
}

// MARK: - Markdown Text Block

private final class MarkdownTableBlockCache {
    private var source: String?
    private var value: [MarkdownTextBlockContent] = []

    func blocks(in text: String) -> [MarkdownTextBlockContent] {
        if source != text {
            value = MarkdownTable.blocks(in: text)
            source = text
        }
        return value
    }
}

private struct MarkdownTextBlock: View, Equatable {
    @AppStorage(ChatTypography.key) private var fontSize = ChatTypography.defaultSize
    let text: String
    @State private var blocksCache = MarkdownTableBlockCache()

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocksCache.blocks(in: text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .table(let table):
                    MarkdownTableView(table: table, fontSize: ChatTypography.scaled(13.5, for: fontSize))
                        .equatable()
                case .line(let line):
                    MarkdownLineView(line: line, fontSize: fontSize)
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
