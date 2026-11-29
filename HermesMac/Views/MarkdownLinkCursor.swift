import SwiftUI
import AppKit

/// Keep SwiftUI's selectable Text and native link actions; use its AppKit text
/// accessibility geometry to identify the actual link under the pointer.
@MainActor struct MarkdownLinkCursor: ViewModifier {
    let enabled: Bool
    @State private var probe: MarkdownLinkCursorProbe

    init(enabled: Bool, probe: MarkdownLinkCursorProbe? = nil) {
        self.enabled = enabled
        _probe = State(initialValue: probe ?? MarkdownLinkCursorProbe())
    }

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content
                .background(MarkdownLinkCursorReader(probe: probe))
                .onContinuousHover { phase in
                    switch phase {
                    case .active:
                        let isLink = probe.isLink(at: NSEvent.mouseLocation)
                        if isLink {
                            NSCursor.pointingHand.set()
                        } else if probe.hoveringLink {
                            NSCursor.iBeam.set()
                        }
                        probe.hoveringLink = isLink
                    case .ended:
                        if probe.hoveringLink { NSCursor.arrow.set() }
                        probe.hoveringLink = false
                    }
                }
        } else {
            content
        }
    }
}

@MainActor final class MarkdownLinkCursorProbe {
    weak var view: NSView?
    var hoveringLink = false
    private weak var cachedField: NSTextField?
    private var cachedPlainText: String?
    private var cachedAttributedTextLength = 0
    private var cachedLinkRanges: [NSRange] = []
    private var cachedBounds = NSRect.zero
    private var cachedLinkRects: [NSRect] = []

    func isLink(at screenPoint: NSPoint) -> Bool {
        guard let view, let window = view.window else { return false }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let localPoint = view.convert(windowPoint, from: nil)
        guard view.bounds.contains(localPoint) else { return false }

        if let cachedField,
           !cachedField.isHiddenOrHasHiddenAncestor,
           cachedField.window === window {
            let point = cachedField.convert(windowPoint, from: nil)
            if cachedField.bounds.contains(point) {
                return linkRects(in: cachedField).contains { $0.contains(point) }
            }
        }

        // SwiftUI may add hosting containers. Stop at the nearest ancestor with
        // a selectable text field at this point, without depending on private types.
        var ancestor = view.superview
        while let container = ancestor {
            if let field = textField(in: container, at: windowPoint) {
                let point = field.convert(windowPoint, from: nil)
                return linkRects(in: field).contains { $0.contains(point) }
            }
            ancestor = container.superview
        }
        return false
    }

    private func linkRects(in field: NSTextField) -> [NSRect] {
        let plainText = field.stringValue
        let bounds = field.bounds
        let text = field.attributedStringValue
        let textLength = text.length

        if cachedField === field,
           cachedBounds == bounds,
           cachedPlainText == plainText,
           cachedAttributedTextLength == textLength,
           linkRangesMatch(in: text, expected: cachedLinkRanges) {
            return cachedLinkRects
        }

        guard let window = field.window else { return [] }
        var linkRanges: [NSRange] = []
        var rects: [NSRect] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: textLength)) { link, range, _ in
            guard link != nil else { return }
            linkRanges.append(range)
            appendLinkRects(for: range, in: field, window: window, to: &rects)
        }
        cachedField = field
        cachedPlainText = plainText
        cachedAttributedTextLength = textLength
        cachedLinkRanges = linkRanges
        cachedBounds = bounds
        cachedLinkRects = rects
        return rects
    }

    private func linkRangesMatch(in text: NSAttributedString, expected: [NSRange]) -> Bool {
        var index = 0
        var matches = true
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { link, range, stop in
            guard link != nil else { return }
            if index >= expected.count || expected[index] != range {
                matches = false
                stop.pointee = true
                return
            }
            index += 1
        }
        return matches && index == expected.count
    }

    private func appendLinkRects(for range: NSRange, in field: NSTextField, window: NSWindow, to rects: inout [NSRect]) {
        guard range.length > 0 else { return }
        let wholeScreenRect = field.accessibilityFrame(for: range)
        guard !wholeScreenRect.isEmpty else { return }
        if range.length == 1 {
            rects.append(field.convert(window.convertFromScreen(wholeScreenRect), from: nil))
            return
        }

        let firstCharScreenRect = field.accessibilityFrame(for: NSRange(location: range.location, length: 1))
        if !firstCharScreenRect.isEmpty, wholeScreenRect.height <= firstCharScreenRect.height * 1.4 {
            rects.append(field.convert(window.convertFromScreen(wholeScreenRect), from: nil))
            return
        }

        // Wrapped links fall back to per-character geometry, merging contiguous
        // glyphs on the same line so empty space between lines is excluded.
        var currentLineRect: NSRect?
        for index in range.location..<NSMaxRange(range) {
            let screenRect = index == range.location
                ? firstCharScreenRect
                : field.accessibilityFrame(for: NSRange(location: index, length: 1))
            guard !screenRect.isEmpty else { continue }
            let localRect = field.convert(window.convertFromScreen(screenRect), from: nil)
            if let existing = currentLineRect,
               abs(localRect.midY - existing.midY) <= min(existing.height, localRect.height) * 0.5 {
                currentLineRect = existing.union(localRect)
            } else {
                if let existing = currentLineRect {
                    rects.append(existing)
                }
                currentLineRect = localRect
            }
        }
        if let existing = currentLineRect {
            rects.append(existing)
        }
    }

    private func textField(in view: NSView, at windowPoint: NSPoint) -> NSTextField? {
        guard !view.isHidden, view.bounds.contains(view.convert(windowPoint, from: nil)) else { return nil }
        if let field = view as? NSTextField { return field }
        for child in view.subviews.reversed() {
            if let field = textField(in: child, at: windowPoint) { return field }
        }
        return nil
    }
}

private struct MarkdownLinkCursorReader: NSViewRepresentable {
    let probe: MarkdownLinkCursorProbe

    func makeNSView(context: Context) -> NSView {
        let view = CursorProbeView()
        probe.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        probe.view = view
    }

    private final class CursorProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
