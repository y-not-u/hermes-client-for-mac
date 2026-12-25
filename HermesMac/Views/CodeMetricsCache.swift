import AppKit
import Foundation

/// Bounded process-wide cache for code block line summaries, typography metrics,
/// and measured wrapped/unwrapped dimensions.
final class CodeMetricsCache {
    struct TextSummary: Equatable {
        let lineCount: Int
        let maxLineUpperBoundColumns: Int
        let endsWithNewline: Bool
    }

    struct FontMetrics {
        let font: NSFont
        let lineHeight: CGFloat
        let layoutLineHeight: CGFloat
        let asciiAdvance: CGFloat
    }

    private struct WrappedKey: Hashable {
        let fontSize: CGFloat
        let quantizedWidth: CGFloat
    }

    private struct AttributesKey: Hashable {
        let fontSize: CGFloat
        let wrapLines: Bool
    }

    private final class CacheEntry {
        let summary: TextSummary
        // Bounded to 4 recent (fontSize, quantizedWidth) proposals so SwiftUI's
        // multi-pass sizeThatFits probes do not thrash a single-slot cache.
        var wrappedOrder: [WrappedKey] = []
        var wrappedMetrics: [WrappedKey: CodeContentView.WrappedMetrics] = [:]
        var maxWidthOrder: [CGFloat] = []
        var maxWidths: [CGFloat: CGFloat] = [:]
        var attributedOrder: [AttributesKey] = []
        var attributedStrings: [AttributesKey: NSAttributedString] = [:]
        var savedScrollOrigin: NSPoint = .zero

        init(summary: TextSummary) {
            self.summary = summary
        }
    }

    static let sharedCacheCountLimit = 512
    static let maxCachedUTF8Bytes = 65_536

    private static let sharedCache: NSCache<NSString, CacheEntry> = {
        let cache = NSCache<NSString, CacheEntry>()
        cache.countLimit = sharedCacheCountLimit
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private static let lock = NSLock()
    private static var fontMetricsBySize: [CGFloat: FontMetrics] = [:]
    private static let scratchLayoutManager = NSLayoutManager()
    @MainActor private static var attributesCache: [AttributesKey: [NSAttributedString.Key: Any]] = [:]

    static func clearSharedCache() {
        sharedCache.removeAllObjects()
    }

    static func hasSharedCacheEntry(for code: String) -> Bool {
        sharedCache.object(forKey: code as NSString) != nil
    }

    static func fontMetrics(for fontSize: CGFloat) -> FontMetrics {
        lock.lock()
        if let cached = fontMetricsBySize[fontSize] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let asciiAdvance = max(1, ("M" as NSString).size(withAttributes: [.font: font]).width)
        let layoutLineHeight: CGFloat
        if Thread.isMainThread {
            layoutLineHeight = scratchLayoutManager.defaultLineHeight(for: font)
        } else {
            layoutLineHeight = NSLayoutManager().defaultLineHeight(for: font)
        }
        let built = FontMetrics(
            font: font,
            lineHeight: lineHeight,
            layoutLineHeight: layoutLineHeight,
            asciiAdvance: asciiAdvance
        )

        lock.lock()
        if fontMetricsBySize.count >= 32 {
            fontMetricsBySize.removeAll(keepingCapacity: true)
        }
        fontMetricsBySize[fontSize] = built
        lock.unlock()
        return built
    }

    @MainActor
    static func textAttributes(for fontSize: CGFloat, wrapLines: Bool) -> [NSAttributedString.Key: Any] {
        let key = AttributesKey(fontSize: fontSize, wrapLines: wrapLines)
        if let cached = attributesCache[key] {
            return cached
        }
        if attributesCache.count >= 64 {
            attributesCache.removeAll(keepingCapacity: true)
        }
        let metrics = fontMetrics(for: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = CodeContentView.lineSpacing
        paragraph.lineBreakMode = wrapLines ? .byCharWrapping : .byClipping
        let built: [NSAttributedString.Key: Any] = [
            .font: metrics.font,
            .paragraphStyle: paragraph,
            .foregroundColor: NSColor(calibratedRed: 0.92, green: 0.94, blue: 0.96, alpha: 1)
        ]
        attributesCache[key] = built
        return built
    }

    static func summary(for code: String) -> TextSummary {
        entry(for: code).summary
    }

    @MainActor
    static func wrappedMetrics(
        for code: String,
        fontSize: CGFloat,
        quantizedWidth: CGFloat
    ) -> CodeContentView.WrappedMetrics? {
        let utf8Count = code.utf8.count
        guard utf8Count <= maxCachedUTF8Bytes,
              let entry = sharedCache.object(forKey: code as NSString) else {
            return nil
        }
        return entry.wrappedMetrics[WrappedKey(fontSize: fontSize, quantizedWidth: quantizedWidth)]
    }

    @MainActor
    static func storeWrappedMetrics(
        _ metrics: CodeContentView.WrappedMetrics,
        for code: String,
        fontSize: CGFloat,
        quantizedWidth: CGFloat
    ) {
        let utf8Count = code.utf8.count
        guard utf8Count <= maxCachedUTF8Bytes else { return }
        let entry = entry(for: code)
        let key = WrappedKey(fontSize: fontSize, quantizedWidth: quantizedWidth)
        if entry.wrappedMetrics[key] == nil {
            if entry.wrappedOrder.count >= 4, let evicted = entry.wrappedOrder.first {
                entry.wrappedOrder.removeFirst()
                entry.wrappedMetrics.removeValue(forKey: evicted)
            }
            entry.wrappedOrder.append(key)
        }
        entry.wrappedMetrics[key] = metrics
    }

    @MainActor
    static func cachedMaxContentWidth(for code: String, fontSize: CGFloat) -> CGFloat? {
        let utf8Count = code.utf8.count
        guard utf8Count <= maxCachedUTF8Bytes,
              let entry = sharedCache.object(forKey: code as NSString) else {
            return nil
        }
        return entry.maxWidths[fontSize]
    }

    @MainActor
    static func storeMaxContentWidth(_ width: CGFloat, for code: String, fontSize: CGFloat) {
        let utf8Count = code.utf8.count
        guard utf8Count <= maxCachedUTF8Bytes else { return }
        let entry = entry(for: code)
        if entry.maxWidths[fontSize] == nil {
            if entry.maxWidthOrder.count >= 4, let evicted = entry.maxWidthOrder.first {
                entry.maxWidthOrder.removeFirst()
                entry.maxWidths.removeValue(forKey: evicted)
            }
            entry.maxWidthOrder.append(fontSize)
        }
        entry.maxWidths[fontSize] = width
    }

    @MainActor
    static func attributedString(for code: String, fontSize: CGFloat, wrapLines: Bool) -> NSAttributedString {
        let attributes = textAttributes(for: fontSize, wrapLines: wrapLines)
        let utf8Count = code.utf8.count
        guard utf8Count <= maxCachedUTF8Bytes else {
            return NSAttributedString(string: code, attributes: attributes)
        }
        let entry = entry(for: code)
        let key = AttributesKey(fontSize: fontSize, wrapLines: wrapLines)
        if let cached = entry.attributedStrings[key] {
            return cached
        }
        let built = NSAttributedString(string: code, attributes: attributes)
        if entry.attributedOrder.count >= 2, let evicted = entry.attributedOrder.first {
            entry.attributedOrder.removeFirst()
            entry.attributedStrings.removeValue(forKey: evicted)
        }
        entry.attributedOrder.append(key)
        entry.attributedStrings[key] = built
        return built
    }

    @MainActor
    static func savedScrollOrigin(for code: String) -> NSPoint {
        let utf8Count = code.utf8.count
        guard utf8Count <= maxCachedUTF8Bytes,
              let entry = sharedCache.object(forKey: code as NSString) else {
            return .zero
        }
        return entry.savedScrollOrigin
    }

    @MainActor
    static func storeSavedScrollOrigin(_ origin: NSPoint, for code: String) {
        let utf8Count = code.utf8.count
        guard utf8Count <= maxCachedUTF8Bytes else { return }
        entry(for: code).savedScrollOrigin = origin
    }

    private static func entry(for code: String) -> CacheEntry {
        let utf8Count = code.utf8.count
        if utf8Count <= maxCachedUTF8Bytes,
           let cached = sharedCache.object(forKey: code as NSString) {
            return cached
        }
        let computed = CacheEntry(summary: computeSummary(for: code))
        if utf8Count <= maxCachedUTF8Bytes {
            sharedCache.setObject(computed, forKey: code as NSString, cost: max(1, utf8Count))
        }
        return computed
    }

    static func computeSummary(for code: String) -> TextSummary {
        var copy = code
        return copy.withUTF8 { buffer in
            let count = buffer.count
            guard count > 0 else {
                return TextSummary(lineCount: 1, maxLineUpperBoundColumns: 0, endsWithNewline: false)
            }
            var lines = 1
            var currentColumns = 0
            var maxColumns = 0
            var endsWithNewline = false
            var index = 0

            while index < count {
                let byte = buffer[index]
                if byte == 0x0A || byte == 0x0B || byte == 0x0C {
                    if currentColumns > maxColumns { maxColumns = currentColumns }
                    lines += 1
                    currentColumns = 0
                    index += 1
                    endsWithNewline = (index == count)
                } else if byte == 0x0D {
                    if currentColumns > maxColumns { maxColumns = currentColumns }
                    lines += 1
                    currentColumns = 0
                    index += (index + 1 < count && buffer[index + 1] == 0x0A) ? 2 : 1
                    endsWithNewline = (index == count)
                } else if byte == 0xC2, index + 1 < count, buffer[index + 1] == 0x85 {
                    if currentColumns > maxColumns { maxColumns = currentColumns }
                    lines += 1
                    currentColumns = 0
                    index += 2
                    endsWithNewline = (index == count)
                } else if byte == 0xE2, index + 2 < count, buffer[index + 1] == 0x80,
                          buffer[index + 2] == 0xA8 || buffer[index + 2] == 0xA9 {
                    if currentColumns > maxColumns { maxColumns = currentColumns }
                    lines += 1
                    currentColumns = 0
                    index += 3
                    endsWithNewline = (index == count)
                } else if byte == 0x09 {
                    currentColumns += 8
                    index += 1
                } else if byte < 0x80 {
                    currentColumns += 1
                    index += 1
                } else {
                    if (byte & 0xC0) != 0x80 {
                        currentColumns += (byte >= 0xF0) ? 3 : 2
                    }
                    index += 1
                }
            }
            if currentColumns > maxColumns { maxColumns = currentColumns }
            return TextSummary(
                lineCount: lines,
                maxLineUpperBoundColumns: maxColumns,
                endsWithNewline: endsWithNewline
            )
        }
    }
}
