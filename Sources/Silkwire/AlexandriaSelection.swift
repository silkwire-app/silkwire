import AppKit
import SwiftUI

/// Only the reader marks content. The overlay leaves buttons, metadata and the
/// contents rail out of both the plain text and the pointer's hit region.
struct PageSpan: TextAttribute {
    let text: String
    var separator = "\n"
    var links: [NSRange: URL] = [:]

    init(_ text: String, separator: String = "\n") {
        self.text = text
        self.separator = separator
    }

    init(_ value: AttributedString, separator: String = "\n") {
        self.init(String(value.characters), separator: separator)
        for run in value.runs {
            if let url = run.link, let range = Range(run.range, in: text) {
                links[NSRange(range, in: text)] = url
            }
        }
    }
}

extension View {
    func pageSelection(_ page: UUID) -> some View {
        overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { geo in
                PageOverlay(page: page, blocks: layouts.compactMap { box in
                    guard let span = box.layout.lazy.compactMap({ $0.first?[PageSpan.self] }).first else { return nil }
                    return PageOverlay.Block(span: span, origin: geo[box.origin], layout: box.layout)
                })
            }
        }
    }
}

private struct PageOverlay: NSViewRepresentable {
    struct Block: Equatable {
        let span: PageSpan
        let origin: CGPoint
        let layout: Text.Layout
    }

    let page: UUID
    let blocks: [Block]

    func makeNSView(context: Context) -> PageSelectionView { PageSelectionView() }

    func updateNSView(_ view: PageSelectionView, context: Context) {
        view.open = context.environment.openURL
        guard view.page != page || view.blocks != blocks else { return }
        view.update(page, blocks)
    }
}

/// Keep the existing SwiftUI layout (including scroll targets, code buttons,
/// tables and typography). Use its actual glyphs for both hit testing and paint.
final class PageSelectionView: NSView {
    fileprivate var page: UUID?
    fileprivate var blocks: [PageOverlay.Block] = []
    fileprivate var open: OpenURLAction?
    var pasteboard: any NativeTextPasteboard = NSPasteboard.general
    private(set) var text = ""
    private var selection = NSRange() { didSet { if selection != oldValue { needsDisplay = true } } }
    private var start: (point: CGPoint, offset: Int, link: URL?)?
    private var dragging = false
    private var scrollTimer: Timer?
    private var lastDrag: NSEvent?

    struct Glyph {
        let box: CGRect
        let range: NSRange
        let rtl: Bool
        let link: URL?
    }
    private(set) var glyphs: [Glyph] = []
    private struct Line {
        let box: CGRect
        let indices: Range<Int>
    }
    private var lines: [Line] = []

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    fileprivate func update(_ id: UUID, _ items: [PageOverlay.Block]) {
        var string = "", offset = 0
        glyphs.removeAll(keepingCapacity: true)
        lines.removeAll(keepingCapacity: true)
        for item in items {
            if !string.isEmpty {
                string += item.span.separator
                offset += item.span.separator.utf16.count
            }
            append(item, offset: offset)
            offset += item.span.text.utf16.count
            string += item.span.text
        }
        if page != id || !text.utf8.elementsEqual(string.utf8) {
            cancelDrag()
            selection = NSRange()
        }
        page = id
        blocks = items
        text = string
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    private func append(_ item: PageOverlay.Block, offset: Int) {
        // Layout indices are UTF-16 offsets per hard paragraph. Soft wraps
        // continue counting. A ligature can cover several characters, and
        // several glyphs can form one composed character.
        let source = item.span.text as NSString
        var paragraph = 0, contentEnd = 0, nextLine = 0
        var first: Text.Layout.CharacterIndex?
        var previous: Text.Layout.CharacterIndex?
        let starts = item.layout.map { Set($0.flatMap(\.characterIndices)).sorted() }
        for (index, line) in item.layout.enumerated() {
            let indices = starts[index]
            let low = indices.first
            let wrapped: Bool
            if let low, let previous { wrapped = low > previous } else { wrapped = false }
            if !wrapped {
                paragraph = nextLine
                source.getLineStart(nil, end: &nextLine, contentsEnd: &contentEnd,
                                    for: NSRange(location: paragraph, length: 0))
                first = low
            }
            previous = indices.last
            guard let origin = first else { continue }
            // The final glyph might itself be a ligature. Cap it at the next
            // soft wrap or the end of this paragraph, excluding the newline.
            let limit: Int
            if index + 1 < starts.count, let next = starts[index + 1].first, let last = indices.last, next > last {
                limit = paragraph + origin.distance(to: next)
            } else {
                limit = contentEnd
            }
            let bounds = indices.map { paragraph + origin.distance(to: $0) }
            let next = Dictionary(uniqueKeysWithValues: zip(bounds, bounds.dropFirst() + [limit]))
            let start = glyphs.count
            var box = CGRect.null
            for run in line {
                for slice in run {
                    guard let index = slice.characterIndices.first else { continue }
                    let pos = paragraph + origin.distance(to: index)
                    guard pos >= paragraph, pos < contentEnd else { continue }
                    let composed = source.rangeOfComposedCharacterSequence(at: pos)
                    let upper = min(contentEnd, max(NSMaxRange(composed), next[pos] ?? 0))
                    let rect = slice.typographicBounds.rect.offsetBy(dx: item.origin.x, dy: item.origin.y)
                    box = box.union(rect)
                    let link = item.span.links.first { NSLocationInRange(pos, $0.key) }?.value
                    glyphs.append(Glyph(box: rect, range: NSRange(location: offset + composed.location, length: upper - composed.location),
                                        rtl: run.layoutDirection == .rightToLeft, link: link))
                }
            }
            if start < glyphs.count { lines.append(Line(box: box, indices: start..<glyphs.count)) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard selection.length > 0 else { return }
        let path = NSBezierPath()
        for line in lines where dirtyRect.intersects(line.box) {
            for glyph in glyphs[line.indices] where NSIntersectionRange(selection, glyph.range).length > 0 {
                path.appendRect(glyph.box)
            }
        }
        NSColor.selectedTextBackgroundColor.withAlphaComponent(0.38).setFill()
        path.fill()
    }

    override func resetCursorRects() {
        for line in lines where visibleRect.intersects(line.box) {
            addCursorRect(line.box, cursor: .iBeam)
            for g in glyphs[line.indices] where g.link != nil { addCursorRect(g.box, cursor: .pointingHand) }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        guard bounds.contains(p), lines.contains(where: { $0.box.insetBy(dx: -6, dy: 0).contains(p) }) else { return nil }
        return self
    }

    // Prefer the closest line vertically, then the nearest cell or list marker
    // on that line. Drag updates only inspect glyphs on the chosen line.
    private func nearest(_ p: CGPoint) -> Glyph? {
        var best = CGFloat.infinity, result: Line?
        for line in lines {
            let dy = max(0, abs(line.box.midY - p.y) - line.box.height / 2)
            let dx = max(0, abs(line.box.midX - p.x) - line.box.width / 2)
            let distance = dy * (bounds.width + 1) + dx
            if distance < best {
                best = distance
                result = line
                if best == 0 { break }
            }
        }
        guard let result else { return nil }
        let row = glyphs[result.indices]
        return row.first { $0.box.minX <= p.x && p.x < $0.box.maxX }
            ?? row.min { abs($0.box.midX - p.x) < abs($1.box.midX - p.x) }
    }

    private func insertion(_ p: CGPoint) -> Int {
        guard let g = nearest(p) else { return 0 }
        return (p.x < g.box.midX) != g.rtl ? g.range.location : NSMaxRange(g.range)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        cancelDrag()
        let p = convert(event.locationInWindow, from: nil)
        let offset = insertion(p)
        let hit = nearest(p).flatMap { $0.box.contains(p) ? $0 : nil }
        start = (event.locationInWindow, offset, event.clickCount == 1 ? hit?.link : nil)
        selection = NSRange(location: offset, length: 0)
        if event.clickCount >= 3 {
            selection = (text as NSString).lineRange(for: selection)
        } else if event.clickCount == 2, let hit {
            (text as NSString).enumerateSubstrings(in: NSRange(location: 0, length: text.utf16.count), options: .byWords) { _, range, _, stop in
                if NSLocationInRange(hit.range.location, range) { self.selection = range; stop.pointee = true }
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = event.locationInWindow
        guard dragging || hypot(p.x - start.point.x, p.y - start.point.y) >= 3 else { return }
        dragging = true
        lastDrag = event
        extend()
        if scrollTimer == nil, !visibleRect.contains(convert(p, from: nil)) {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.extend()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            scrollTimer = timer
        }
    }

    private func extend() {
        guard let start, let event = lastDrag else { return }
        let p = convert(event.locationInWindow, from: nil)
        if !visibleRect.contains(p) {
            autoscroll(with: event)
        } else {
            scrollTimer?.invalidate()
            scrollTimer = nil
        }
        let end = insertion(convert(event.locationInWindow, from: nil))
        selection = NSRange(location: min(start.offset, end), length: abs(start.offset - end))
    }

    override func mouseUp(with event: NSEvent) {
        defer { cancelDrag() }
        if dragging { lastDrag = event; extend() }
        else if let url = start?.link {
            let p = convert(event.locationInWindow, from: nil)
            if let hit = nearest(p), hit.box.contains(p), hit.link == url { open?(url) }
        }
    }

    private func cancelDrag() {
        scrollTimer?.invalidate()
        scrollTimer = nil
        lastDrag = nil
        dragging = false
        start = nil
    }

    override func resignFirstResponder() -> Bool {
        cancelDrag()
        selection = NSRange()
        return super.resignFirstResponder()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        let menu = NSMenu()
        if selection.length > 0 {
            menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "").target = self
        return menu
    }

    override func selectAll(_ sender: Any?) {
        selection = NSRange(location: 0, length: text.utf16.count)
    }

    @objc func copy(_ sender: Any?) {
        guard selection.length > 0 else { return }
        copyText((text as NSString).substring(with: selection), pasteboard: pasteboard)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return false }
        switch event.charactersIgnoringModifiers {
        case "a": selectAll(nil)
        case "c": copy(nil)
        default: return false
        }
        return true
    }
}
