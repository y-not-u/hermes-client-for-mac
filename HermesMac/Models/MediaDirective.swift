import Foundation

enum MarkdownSegment: Equatable {
    case text(String)
    case code(String, language: String)
    case image(String)
    /// Non-image `MEDIA:` path: no inline preview, only a user-initiated download.
    case file(String)
}

/// One parse per source revision, owned by a single mounted Markdown view.
/// Retain only the latest revision so streamed prefixes cannot fill a global cache.
final class MarkdownSegmentCache {
    private var source: String?
    private var rendersMedia = false
    private var value: [MarkdownSegment] = []
    private var checkpointState = MediaDirective.ScanState()
    private var checkpointUTF8Count = 0

    func segments(for text: String, renderMedia: Bool) -> [MarkdownSegment] {
        guard source != text || rendersMedia != renderMedia else { return value }
        if let previousSource = source,
           rendersMedia == renderMedia,
           checkpointUTF8Count > 0,
           text.hasPrefix(previousSource),
           let tailStart = text.utf8.index(text.utf8.startIndex, offsetBy: checkpointUTF8Count, limitedBy: text.utf8.endIndex),
           let prevEnd = previousSource.utf8.index(previousSource.utf8.startIndex, offsetBy: checkpointUTF8Count, limitedBy: previousSource.utf8.endIndex),
           text[..<tailStart] == previousSource[..<prevEnd] {
            let tail = String(text[tailStart...])
            let outcome = MediaDirective.scan(tail, renderMedia: renderMedia, initialState: checkpointState)
            value = outcome.segments
            if outcome.checkpointOffsetInText > 0 {
                checkpointState = outcome.checkpointState
                checkpointUTF8Count += outcome.checkpointOffsetInText
            }
        } else {
            let outcome = MediaDirective.scan(text, renderMedia: renderMedia, initialState: MediaDirective.ScanState())
            value = outcome.segments
            checkpointState = outcome.checkpointState
            checkpointUTF8Count = outcome.checkpointOffsetInText
        }
        source = text
        rendersMedia = renderMedia
        return value
    }
}

enum MediaDirective {
    struct ScanState {
        var result: [MarkdownSegment] = []
        var buffer: [String] = []
        var fence: String?
        var fenceLength = 0
        var language = ""
        var seen: Set<String> = []

        mutating func flush() {
            guard !buffer.isEmpty else { return }
            let value = buffer.joined(separator: "\n")
            result.append(fence == nil ? .text(value) : .code(value, language: language))
            buffer.removeAll(keepingCapacity: true)
        }
    }

    struct ScanOutcome {
        let segments: [MarkdownSegment]
        let checkpointState: ScanState
        let checkpointOffsetInText: Int
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp"]
    private static let tags = try! NSRegularExpression(
        pattern: #"(?<!\S)MEDIA:\s*(?:"([^"]+)"|'([^']+)'|`([^`]+)`|((?:/|~/)[^\s`<>"']+))"#
            + #"|!\[(?:\\.|[^\[\]\\]|\[(?:\\.|[^\[\]\\])*\])*\]\(\s*"#
            + #"(?:<((?:/|~/)(?:\\.|[^<>\\])+)>|((?:/|~/)(?:\\.|[^\s()\\<>]|\((?:\\.|[^\s()\\])*\))+))"#
            + #"(?:\s+(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\((?:\\.|[^()\\])*\)))?\s*\)"#
    )
    private static let markdownEscape = try! NSRegularExpression(pattern: #"\\([\x21-\x2F\x3A-\x40\x5B-\x60\x7B-\x7E])"#)
    private static let inlineCode = try! NSRegularExpression(pattern: #"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)"#)

    /// Only assistant media references are promoted. Code and quoted examples stay text.
    static func segments(_ text: String, renderMedia: Bool) -> [MarkdownSegment] {
        scan(text, renderMedia: renderMedia, initialState: ScanState()).segments
    }

    static func scan(_ text: String, renderMedia: Bool, initialState: ScanState) -> ScanOutcome {
        var state = initialState
        let lines = text.components(separatedBy: "\n")
        var checkpointState = initialState
        var checkpointOffsetInText = 0
        let lastIndex = lines.count - 1

        for index in 0..<lines.count {
            if index == lastIndex && lines.count > 1 {
                checkpointState = state
                checkpointOffsetInText = lastNewlineEndUTF8Offset(in: text)
            }
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let markerChar = trimmed.first, markerChar == "`" || markerChar == "~" {
                let count = trimmed.prefix(while: { $0 == markerChar }).count
                if count >= 3 {
                    let marker = String(markerChar)
                    if state.fence == nil {
                        state.flush()
                        state.fence = marker
                        state.fenceLength = count
                        state.language = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
                        continue
                    } else if state.fence == marker, count >= state.fenceLength,
                              trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty {
                        state.flush()
                        state.fence = nil
                        state.language = ""
                        continue
                    }
                }
            }
            guard state.fence == nil, renderMedia, !trimmed.hasPrefix(">"), !line.hasPrefix("    "), !line.hasPrefix("\t") else {
                state.buffer.append(line); continue
            }
            let source = line as NSString
            guard source.range(of: "MEDIA:", options: .literal).location != NSNotFound
                    || source.range(of: "![", options: .literal).location != NSNotFound else {
                state.buffer.append(line); continue
            }
            let fullRange = NSRange(location: 0, length: source.length)
            let codeRanges = inlineCode.matches(in: line, range: fullRange).map(\.range)
            var cursor = 0
            for match in tags.matches(in: line, range: fullRange) {
                guard !codeRanges.contains(where: {
                    NSIntersectionRange($0, match.range).length > 0 && !NSEqualRanges(NSIntersectionRange($0, match.range), $0)
                }) else { continue }
                guard let group = (1...6).first(where: { match.range(at: $0).location != NSNotFound }) else { continue }
                let isMarkdownImage = group >= 5
                var path = source.substring(with: match.range(at: group))
                if isMarkdownImage {
                    var start = match.range.location
                    while start > 0, source.character(at: start - 1) == 0x5C { start -= 1 }
                    guard (match.range.location - start).isMultiple(of: 2) else { continue }
                    path = markdownEscape.stringByReplacingMatches(in: path, range: NSRange(path.startIndex..., in: path), withTemplate: "$1")
                    path = path.removingPercentEncoding ?? path
                }
                let isImage = imageExtensions.contains((path as NSString).pathExtension.lowercased())
                guard path.hasPrefix("/") || path.hasPrefix("~/"),
                      !(path as NSString).lastPathComponent.isEmpty,
                      !isMarkdownImage || (isImage && !path.hasPrefix("//")) else { continue }
                let before = source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                if !before.trimmingCharacters(in: .whitespaces).isEmpty { state.buffer.append(before) }
                state.flush()
                if state.seen.insert(path).inserted {
                    state.result.append(isImage ? .image(path) : .file(path))
                }
                cursor = NSMaxRange(match.range)
            }
            let remainder = source.substring(from: cursor)
            if cursor == 0 || !remainder.trimmingCharacters(in: .whitespaces).isEmpty { state.buffer.append(remainder) }
        }
        state.flush()
        return ScanOutcome(segments: state.result, checkpointState: checkpointState, checkpointOffsetInText: checkpointOffsetInText)
    }

    private static func lastNewlineEndUTF8Offset(in text: String) -> Int {
        var copy = text
        return copy.withUTF8 { buffer in
            var index = buffer.count
            while index > 0 {
                index -= 1
                if buffer[index] == 0x0A {
                    return index + 1
                }
            }
            return 0
        }
    }
}

struct RemoteImageRequest: Hashable, Sendable {
    let conversation: ConversationKey
    let messageID: String
    let path: String
    var filename: String { (path as NSString).lastPathComponent }
}

/// Identity of one non-image `MEDIA:` attachment. Downloads are not cached: the
/// user may save the same path twice after the service rewrites it.
struct RemoteFileRequest: Hashable, Sendable {
    let conversation: ConversationKey
    let messageID: String
    let path: String
    var filename: String { (path as NSString).lastPathComponent }
}
