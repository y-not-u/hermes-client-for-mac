import AppKit
import Foundation

/// Protocol implemented by selectable AppKit text views inside a conversation transcript
/// so mouse dragging can seamlessly extend selection across blocks and messages.
@MainActor
protocol TranscriptSelectableView: AnyObject {
    var selectableNSView: NSView { get }
    var selectableTextLength: Int { get }
    var selectableSelectedRange: NSRange { get }
    var isMultiBlockSelected: Bool { get set }
    /// Non-nil for cells belonging to the same table row so copied text joins them with tabs.
    var selectableTableRowID: String? { get }
    func setSelectableRange(_ range: NSRange)
    func selectableCharacterIndex(atWindowPoint point: NSPoint) -> Int
    func selectableSubstring(for range: NSRange) -> String
}

/// Coordinates free mouse text selection across multiple text views (paragraphs,
/// headings, lists, blockquotes, code blocks, tables, and separate messages) inside
/// a single transcript `NSScrollView`.
@MainActor
final class TranscriptSelectionCoordinator {
    private static let coordinators = NSMapTable<NSScrollView, TranscriptSelectionCoordinator>.weakToStrongObjects()

    static func coordinator(for scrollView: NSScrollView) -> TranscriptSelectionCoordinator {
        if let existing = coordinators.object(forKey: scrollView) {
            return existing
        }
        let created = TranscriptSelectionCoordinator(scrollView: scrollView)
        coordinators.setObject(created, forKey: scrollView)
        return created
    }

    static func enclosingTranscriptScrollView(for view: NSView) -> NSScrollView? {
        var ancestor = view.superview
        while let current = ancestor {
            if let transcript = current as? TranscriptScrollView {
                return transcript
            }
            if let scroll = current as? NSScrollView,
               !(scroll is CodeContentView.CodeScrollView),
               !(scroll is MarkdownTableHorizontalScrollView),
               !(scroll.documentView is NSTextView),
               scroll.hasVerticalScroller || scroll.bounds.height >= 200 {
                // Skip horizontal-only scroll views (such as MarkdownTableView's horizontal scroller).
                let isHorizontalOnly = scroll.hasHorizontalScroller && !scroll.hasVerticalScroller && scroll.bounds.height < 600
                if !isHorizontalOnly {
                    return scroll
                }
            }
            ancestor = current.superview
        }
        return nil
    }

    private weak var scrollView: NSScrollView?
    private let participants = NSHashTable<NSView>.weakObjects()
    private(set) var isMultiBlockSelectionActive = false
    private var anchorDocumentPoint: NSPoint?

    private init(scrollView: NSScrollView) {
        self.scrollView = scrollView
    }

    func register(_ view: TranscriptSelectableView) {
        let nsView = view.selectableNSView
        if !participants.contains(nsView) {
            participants.add(nsView)
        }
    }

    func unregister(_ view: TranscriptSelectableView) {
        participants.remove(view.selectableNSView)
    }

    var activeParticipants: [TranscriptSelectableView] {
        participants.allObjects.compactMap { $0 as? TranscriptSelectableView }
    }

    var hasMultiBlockSelection: Bool {
        guard isMultiBlockSelectionActive else { return false }
        var count = 0
        for view in activeParticipants where view.selectableSelectedRange.length > 0 {
            count += 1
            if count >= 2 { return true }
        }
        return count == 1
    }

    func clearSelection(except kept: TranscriptSelectableView? = nil) {
        isMultiBlockSelectionActive = false
        for view in activeParticipants {
            if let kept, view === kept {
                if view.isMultiBlockSelected {
                    view.isMultiBlockSelected = false
                    view.selectableNSView.needsDisplay = true
                }
                continue
            }
            if view.isMultiBlockSelected || view.selectableSelectedRange.length > 0 {
                view.isMultiBlockSelected = false
                view.setSelectableRange(NSRange(location: 0, length: 0))
            }
        }
    }

    /// Returns all visible participating views ordered visually in document coordinates
    /// (top-to-bottom, and left-to-right for items on the same horizontal band).
    func orderedVisibleParticipants(in documentView: NSView) -> [(view: TranscriptSelectableView, frame: NSRect)] {
        guard let window = documentView.window else { return [] }
        var items: [(view: TranscriptSelectableView, frame: NSRect)] = []
        for view in activeParticipants {
            let nsView = view.selectableNSView
            guard nsView.window === window,
                  !nsView.isHiddenOrHasHiddenAncestor,
                  nsView.bounds.width > 0.5,
                  nsView.bounds.height > 0.5,
                  view.selectableTextLength > 0 else {
                continue
            }
            let frameInDoc = nsView.convert(nsView.bounds, to: documentView)
            items.append((view: view, frame: frameInDoc))
        }
        let isFlipped = documentView.isFlipped
        items.sort { lhs, rhs in
            let sameBand = abs(lhs.frame.midY - rhs.frame.midY) < min(lhs.frame.height, rhs.frame.height) * 0.5
            if sameBand {
                return lhs.frame.minX < rhs.frame.minX
            }
            return isFlipped ? lhs.frame.minY < rhs.frame.minY : lhs.frame.maxY > rhs.frame.maxY
        }
        return items
    }

    /// Programmatically updates selection across all participating blocks between two points
    /// in the transcript document view's coordinate space.
    func updateSelection(from startDocPoint: NSPoint, to endDocPoint: NSPoint) {
        guard let scrollView, let documentView = scrollView.documentView else { return }
        let ordered = orderedVisibleParticipants(in: documentView)
        guard !ordered.isEmpty else { return }

        let isFlipped = documentView.isFlipped
        let topDocPoint: NSPoint
        let bottomDocPoint: NSPoint
        if isFlipped {
            if startDocPoint.y < endDocPoint.y || (abs(startDocPoint.y - endDocPoint.y) < 1 && startDocPoint.x <= endDocPoint.x) {
                topDocPoint = startDocPoint
                bottomDocPoint = endDocPoint
            } else {
                topDocPoint = endDocPoint
                bottomDocPoint = startDocPoint
            }
        } else {
            if startDocPoint.y > endDocPoint.y || (abs(startDocPoint.y - endDocPoint.y) < 1 && startDocPoint.x <= endDocPoint.x) {
                topDocPoint = startDocPoint
                bottomDocPoint = endDocPoint
            } else {
                topDocPoint = endDocPoint
                bottomDocPoint = startDocPoint
            }
        }

        let topWindowPoint = documentView.convert(topDocPoint, to: nil)
        let bottomWindowPoint = documentView.convert(bottomDocPoint, to: nil)

        var selectedIndices: [Int] = []
        selectedIndices.reserveCapacity(ordered.count)

        for (index, entry) in ordered.enumerated() {
            let frame = entry.frame
            let isBefore: Bool
            let isAfter: Bool
            if isFlipped {
                let topInRow = topDocPoint.y >= frame.minY && topDocPoint.y <= frame.maxY
                let bottomInRow = bottomDocPoint.y >= frame.minY && bottomDocPoint.y <= frame.maxY
                if frame.maxY < topDocPoint.y {
                    isBefore = true
                    isAfter = false
                } else if frame.minY > bottomDocPoint.y {
                    isBefore = false
                    isAfter = true
                } else if topInRow && bottomInRow {
                    isBefore = frame.maxX < topDocPoint.x
                    isAfter = frame.minX > bottomDocPoint.x
                } else if topInRow {
                    isBefore = frame.maxX < topDocPoint.x
                    isAfter = false
                } else if bottomInRow {
                    isBefore = false
                    isAfter = frame.minX > bottomDocPoint.x
                } else {
                    isBefore = false
                    isAfter = false
                }
            } else {
                isBefore = frame.minY > topDocPoint.y
                isAfter = frame.maxY < bottomDocPoint.y
            }

            if !isBefore && !isAfter {
                selectedIndices.append(index)
            }
        }

        let selectedSet = Set(selectedIndices)
        isMultiBlockSelectionActive = selectedIndices.count > 1

        for (index, entry) in ordered.enumerated() {
            guard selectedSet.contains(index) else {
                if entry.view.isMultiBlockSelected || entry.view.selectableSelectedRange.length > 0 {
                    entry.view.isMultiBlockSelected = false
                    entry.view.setSelectableRange(NSRange(location: 0, length: 0))
                }
                continue
            }

            let length = entry.view.selectableTextLength
            let range: NSRange
            if selectedIndices.count == 1 {
                let idxA = entry.view.selectableCharacterIndex(atWindowPoint: topWindowPoint)
                let idxB = entry.view.selectableCharacterIndex(atWindowPoint: bottomWindowPoint)
                let lo = max(0, min(idxA, idxB))
                let hi = min(length, max(idxA, idxB))
                range = NSRange(location: lo, length: max(0, hi - lo))
            } else if index == selectedIndices.first {
                let topInside = isFlipped
                    ? (topDocPoint.y >= entry.frame.minY && topDocPoint.y <= entry.frame.maxY)
                    : (topDocPoint.y <= entry.frame.maxY && topDocPoint.y >= entry.frame.minY)
                let startIdx = topInside
                    ? max(0, min(length, entry.view.selectableCharacterIndex(atWindowPoint: topWindowPoint)))
                    : 0
                range = NSRange(location: startIdx, length: max(0, length - startIdx))
            } else if index == selectedIndices.last {
                let bottomInside = isFlipped
                    ? (bottomDocPoint.y >= entry.frame.minY && bottomDocPoint.y <= entry.frame.maxY)
                    : (bottomDocPoint.y <= entry.frame.maxY && bottomDocPoint.y >= entry.frame.minY)
                let endIdx = bottomInside
                    ? max(0, min(length, entry.view.selectableCharacterIndex(atWindowPoint: bottomWindowPoint)))
                    : length
                range = NSRange(location: 0, length: max(0, endIdx))
            } else {
                range = NSRange(location: 0, length: length)
            }

            entry.view.isMultiBlockSelected = selectedIndices.count > 1 && range.length > 0
            entry.view.setSelectableRange(range)
        }
    }

    /// Runs a smooth mouse-drag tracking loop starting from `anchorView` (or empty
    /// transcript background when `anchorView == nil`). Returns `true` if the event
    /// was handled as a drag or empty-space click, `false` if a plain non-dragged
    /// click should fall through to native click handling (e.g. links).
    @discardableResult
    func trackSelection(from anchorView: TranscriptSelectableView?, initialEvent: NSEvent) -> Bool {
        guard let scrollView,
              let documentView = scrollView.documentView,
              let window = scrollView.window else {
            return false
        }

        let initialWindowPoint = initialEvent.locationInWindow
        let initialDocPoint = documentView.convert(initialWindowPoint, from: nil)
        let isShiftExtend = initialEvent.modifierFlags.contains(.shift) && anchorDocumentPoint != nil
        let effectiveAnchorDocPoint = isShiftExtend ? (anchorDocumentPoint ?? initialDocPoint) : initialDocPoint
        anchorDocumentPoint = effectiveAnchorDocPoint

        if isShiftExtend {
            updateSelection(from: effectiveAnchorDocPoint, to: initialDocPoint)
        } else {
            clearSelection(except: nil)
            if let anchorView {
                window.makeFirstResponder(anchorView.selectableNSView)
                let idx = anchorView.selectableCharacterIndex(atWindowPoint: initialWindowPoint)
                anchorView.setSelectableRange(NSRange(location: idx, length: 0))
            } else {
                window.makeFirstResponder(documentView)
            }
        }

        let anchorFrameInDoc: NSRect? = anchorView.map {
            $0.selectableNSView.convert($0.selectableNSView.bounds, to: documentView)
        }
        let anchorCharIndex: Int = anchorView?.selectableCharacterIndex(atWindowPoint: initialWindowPoint) ?? 0

        var didDrag = isShiftExtend
        var multiBlockEngaged = isShiftExtend || anchorView == nil
        var periodicRunning = false
        var lastDragEvent: NSEvent = initialEvent

        func stopPeriodicIfNeeded() {
            if periodicRunning {
                NSEvent.stopPeriodicEvents()
                periodicRunning = false
            }
        }

        defer { stopPeriodicIfNeeded() }

        while let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
            if nextEvent.type == .leftMouseUp {
                break
            }

            if nextEvent.type == .periodic {
                documentView.autoscroll(with: lastDragEvent)
            } else {
                lastDragEvent = nextEvent
            }

            let currentWindowPoint = lastDragEvent.locationInWindow

            if !didDrag {
                let dx = currentWindowPoint.x - initialWindowPoint.x
                let dy = currentWindowPoint.y - initialWindowPoint.y
                if hypot(dx, dy) < 2.5 {
                    continue
                }
                didDrag = true
            }

            // Auto-scroll when pointer is above or below the transcript viewport.
            let pointInClip = scrollView.contentView.convert(currentWindowPoint, from: nil)
            let clipBounds = scrollView.contentView.bounds
            let needsAutoScroll = pointInClip.y < clipBounds.minY || pointInClip.y > clipBounds.maxY
            if needsAutoScroll {
                documentView.autoscroll(with: lastDragEvent)
                if !periodicRunning {
                    NSEvent.startPeriodicEvents(afterDelay: 0.04, withPeriod: 0.025)
                    periodicRunning = true
                }
            } else {
                stopPeriodicIfNeeded()
            }

            let updatedDocPoint = documentView.convert(currentWindowPoint, from: nil)

            if !multiBlockEngaged, let anchorView, let anchorFrame = anchorFrameInDoc {
                let outsideVertically = updatedDocPoint.y < anchorFrame.minY - 2 || updatedDocPoint.y > anchorFrame.maxY + 2
                let outsideHorizontallyForTableCell = anchorView.selectableTableRowID != nil
                    && (updatedDocPoint.x < anchorFrame.minX - 2 || updatedDocPoint.x > anchorFrame.maxX + 2)
                if outsideVertically || outsideHorizontallyForTableCell {
                    multiBlockEngaged = true
                } else {
                    let currentIdx = anchorView.selectableCharacterIndex(atWindowPoint: currentWindowPoint)
                    let lo = max(0, min(anchorCharIndex, currentIdx))
                    let hi = min(anchorView.selectableTextLength, max(anchorCharIndex, currentIdx))
                    anchorView.setSelectableRange(NSRange(location: lo, length: max(0, hi - lo)))
                    continue
                }
            }

            updateSelection(from: effectiveAnchorDocPoint, to: updatedDocPoint)
        }

        return didDrag || anchorView == nil
    }

    /// Collects the selected text across all participating views in visual document order.
    func selectedText() -> String {
        guard let documentView = scrollView?.documentView else { return "" }
        let ordered = orderedVisibleParticipants(in: documentView)
        var result = ""
        var previousRowID: String?
        var hasContent = false

        for entry in ordered {
            let range = entry.view.selectableSelectedRange
            guard range.length > 0 else { continue }
            let snippet = entry.view.selectableSubstring(for: range)
            guard !snippet.isEmpty else { continue }

            if hasContent {
                if let rowID = entry.view.selectableTableRowID, rowID == previousRowID {
                    result += "\t"
                } else if entry.view.selectableTableRowID != nil && previousRowID != nil {
                    result += "\n"
                } else {
                    result += "\n\n"
                }
            }
            result += snippet
            previousRowID = entry.view.selectableTableRowID
            hasContent = true
        }
        return result
    }

    @discardableResult
    func copySelectedText() -> Bool {
        let text = selectedText()
        guard !text.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return true
    }
}

// MARK: - Shared NSTextView Helpers for Multi-Block Selection

@MainActor
extension NSTextView {
    func drawMultiBlockSelectionHighlight(in dirtyRect: NSRect) {
        guard window?.firstResponder !== self,
              let layoutManager,
              let textContainer else { return }
        let range = selectedRange()
        guard range.length > 0 else { return }
        let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return }

        NSColor.selectedTextBackgroundColor.setFill()
        let origin = textContainerOrigin
        layoutManager.enumerateEnclosingRects(
            forGlyphRange: glyphRange,
            withinSelectedGlyphRange: glyphRange,
            in: textContainer
        ) { rect, _ in
            var shifted = rect.offsetBy(dx: origin.x, dy: origin.y)
            shifted = shifted.intersection(dirtyRect)
            if !shifted.isEmpty {
                shifted.fill()
            }
        }
    }

    func transcriptCharacterIndex(atWindowPoint windowPoint: NSPoint) -> Int {
        let localPoint = convert(windowPoint, from: nil)
        guard let layoutManager, let textContainer else { return 0 }
        let length = (string as NSString).length
        guard length > 0 else { return 0 }

        let origin = textContainerOrigin
        let containerPoint = NSPoint(
            x: max(0, localPoint.x - origin.x),
            y: max(0, localPoint.y - origin.y)
        )
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        var charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        if fraction >= 0.5 && charIndex < length {
            charIndex += 1
        }
        return max(0, min(length, charIndex))
    }

    func transcriptSubstring(for range: NSRange) -> String {
        let ns = string as NSString
        guard range.location >= 0, range.location + range.length <= ns.length else { return "" }
        return ns.substring(with: range)
    }

    func linkAtWindowPoint(_ windowPoint: NSPoint) -> URL? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let localPoint = convert(windowPoint, from: nil)
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: localPoint.x - origin.x, y: localPoint.y - origin.y)
        let glyphIndex = layoutManager.glyphIndex(for: containerPoint, in: textContainer)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        guard glyphRect.insetBy(dx: -2, dy: -2).contains(containerPoint) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < storage.length else { return nil }
        if let url = storage.attribute(.link, at: charIndex, effectiveRange: nil) as? URL {
            return url
        }
        if let raw = storage.attribute(.link, at: charIndex, effectiveRange: nil) as? String {
            return URL(string: raw)
        }
        return nil
    }
}
