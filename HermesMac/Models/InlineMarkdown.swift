import Foundation

/// Foundation follows CommonMark's punctuation flanking rules, which leave
/// Chinese phrases such as **适合怎么放：**若… literal. Add temporary letters
/// inside paired strong delimiters so those boundaries parse consistently.
enum InlineMarkdown {
    private final class CachedAttributedString {
        let value: AttributedString

        init(_ value: AttributedString) {
            self.value = value
        }
    }

    static let sharedCacheCountLimit = 1024
    static let maxCachedUTF8Bytes = 4096

    private static let cache: NSCache<NSString, CachedAttributedString> = {
        let cache = NSCache<NSString, CachedAttributedString>()
        cache.countLimit = sharedCacheCountLimit
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func clearCache() {
        cache.removeAllObjects()
    }

    static func hasCachedEntry(for source: String) -> Bool {
        cache.object(forKey: source as NSString) != nil
    }

    static func parse(_ source: String) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }
        let inspection = inspect(source)
        guard inspection.needsMarkdown else { return AttributedString(source) }

        let utf8Count = source.utf8.count
        let cacheKey: NSString? = utf8Count <= maxCachedUTF8Bytes ? (source as NSString) : nil
        if let cacheKey, let cached = cache.object(forKey: cacheKey) {
            return cached.value
        }

        let parsed = parseMarkdown(source, hasDoubleStar: inspection.hasDoubleStar)
        if let cacheKey {
            cache.setObject(CachedAttributedString(parsed), forKey: cacheKey, cost: max(1, utf8Count))
        }
        return parsed
    }

    private static func parseMarkdown(_ source: String, hasDoubleStar: Bool) -> AttributedString {
        guard hasDoubleStar else { return normalizedLinks(nativeParse(source)) }

        let characters = Array(source)
        var boundaries: [Int] = []
        var opener: Int?
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\" {
                index += 2
                continue
            }
            if character == "`" {
                let start = index
                while index < characters.count, characters[index] == "`" { index += 1 }
                let count = index - start
                var cursor = index
                var end: Int?
                while cursor < characters.count {
                    if characters[cursor] != "`" { cursor += 1; continue }
                    let runStart = cursor
                    while cursor < characters.count, characters[cursor] == "`" { cursor += 1 }
                    if cursor - runStart == count { end = cursor; break }
                }
                if let end { index = end }
                continue
            }
            // Link destinations (including nested parentheses) and autolinks
            // contain literal stars, not emphasis delimiters.
            if character == "(", index > 0, characters[index - 1] == "]" {
                var depth = 1
                index += 1
                while index < characters.count, depth > 0 {
                    if characters[index] == "\\" { index += 2; continue }
                    if characters[index] == "(" { depth += 1 }
                    if characters[index] == ")" { depth -= 1 }
                    index += 1
                }
                continue
            }
            if character == "<", let end = characters[index...].firstIndex(of: ">") {
                index = end + 1
                continue
            }
            guard character == "*" else { index += 1; continue }
            let start = index
            while index < characters.count, characters[index] == "*" { index += 1 }
            // Leave single/triple emphasis and thematic breaks to Foundation.
            guard index - start == 2 else { continue }
            if let opening = opener, start > opening + 2,
               !characters[start - 1].isWhitespace {
                boundaries.append(opening + 2)
                boundaries.append(start)
                opener = nil
            } else if index < characters.count, !characters[index].isWhitespace {
                opener = start
            }
        }

        guard !boundaries.isEmpty else { return normalizedLinks(nativeParse(source)) }
        var marker = "HermesStrongBoundary"
        while source.contains(marker) { marker += "X" }
        var normalized = ""
        var boundaryIndex = 0
        for index in characters.indices {
            if boundaryIndex < boundaries.count, boundaries[boundaryIndex] == index {
                normalized += marker
                boundaryIndex += 1
            }
            normalized.append(characters[index])
        }
        var result = normalizedLinks(nativeParse(normalized))
        // Removing the temporary letters from the attributed result preserves
        // native links, nested emphasis and code attributes, without hidden text.
        while let range = result.range(of: marker) {
            result.removeSubrange(range)
        }
        return result
    }

    /// Foundation keeps bare and relative destinations as scheme-less URLs. SwiftUI hands
    /// those to LaunchServices, which answers paramErr (-50) and shows the system alert
    /// "应用程序无法打开。", so each link becomes a proper URL or loses the link attribute.
    private static func normalizedLinks(_ value: AttributedString) -> AttributedString {
        guard value.runs.contains(where: { $0.link != nil }) else { return value }
        var result = value
        for run in value.runs {
            guard let link = run.link else { continue }
            result[run.range].link = MarkdownLinkTarget.linkURL(for: link)
        }
        return result
    }

    private static func inspect(_ source: String) -> (needsMarkdown: Bool, hasDoubleStar: Bool) {
        var copy = source
        return copy.withUTF8 { buffer in
            var needsMarkdown = false
            var index = 0
            let count = buffer.count
            while index < count {
                let byte = buffer[index]
                switch byte {
                case 0x2A: // '*'
                    needsMarkdown = true
                    if index + 1 < count, buffer[index + 1] == 0x2A {
                        return (true, true)
                    }
                case 0x5F, // '_'
                     0x60, // '`'
                     0x5B, // '['
                     0x5D, // ']'
                     0x3C, // '<'
                     0x3E, // '>'
                     0x5C, // '\'
                     0x7E, // '~'
                     0x26, // '&'
                     0x3A, // ':'
                     0x40, // '@'
                     0x0A, // '\n'
                     0x0D: // '\r'
                    needsMarkdown = true
                case 0x2E: // '.' (autolink prefix "www.")
                    if index >= 3,
                       buffer[index - 1] == 0x77,
                       buffer[index - 2] == 0x77,
                       buffer[index - 3] == 0x77 {
                        needsMarkdown = true
                    }
                default:
                    break
                }
                index += 1
            }
            return (needsMarkdown, false)
        }
    }

    private static func nativeParse(_ source: String) -> AttributedString {
        (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
    }
}
