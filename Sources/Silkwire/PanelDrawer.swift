import SwiftUI
import AppKit

/// Future, Workbench and Alexandria share one panel style (Panels 1, Nov 24): a drawer that slides
/// out over the chat columns, right next to the rail, from just under the room header to just above
/// the window's bottom edge. The columns underneath never move, resize or rewrap while it's open.
/// There are no display options: each panel opens one way.
enum PanelDrawer {
    /// Space between the drawer and the rail, and between the drawer and the window's bottom edge.
    static let edgeGap: CGFloat = 14
    /// Space between the drawer's top and the room header's divider line.
    static let topGap: CGFloat = 8
    static let cornerRadius: CGFloat = 12
    /// The narrowest a drawer gets on a narrow window: its header (title and Close) still fits.
    static let minimumWidth: CGFloat = 380

    /// A drawer's width in a detail area this wide. It's the panel's own width (Jason's dragged one,
    /// kept within its limits), and on a narrow window the drawer shrinks first, never the chats,
    /// leaving a strip of the rooms showing on its left (Workbench's `roomPeek`) so it reads as over
    /// the chat. It never shrinks below `minimumWidth` unless the window itself is narrower.
    static func width(detailWidth: CGFloat, wanted: CGFloat) -> CGFloat {
        guard detailWidth.isFinite, detailWidth > 0 else { return 0 }
        let beside = detailWidth - WorkbenchLayout.railWidth - edgeGap
        let room = beside - WorkbenchLayout.roomPeek
        let floor = min(minimumWidth, beside - edgeGap)
        return max(0, min(wanted.isFinite ? wanted : minimumWidth, max(floor, room)))
    }
    /// Workbench's and Future's width rule (each with its own remembered width since Panels round 3).
    static func workbenchWidth(detailWidth: CGFloat, preferred: CGFloat) -> CGFloat {
        let wanted = min(max(preferred.isFinite ? preferred : WorkbenchLayout.defaultPanelWidth, WorkbenchLayout.minimumPanelWidth), WorkbenchLayout.maximumPanelWidth)
        return width(detailWidth: detailWidth, wanted: wanted)
    }
    /// Alexandria's pages read at its Dock width, wider than the other drawers on purpose. Its
    /// library (the first view) follows the Future and Forge rule instead (Beta 16).
    static func alexandriaWidth(detailWidth: CGFloat, preferred: CGFloat) -> CGFloat {
        width(detailWidth: detailWidth, wanted: SiloLayout.clampedReader(preferred))
    }
}

/// Every drawer keeps its own width (Panels round 3, Jason): Workbench, Future, Alexandria's library
/// and Alexandria's page view each have a drag handle and remember their own width, and dragging
/// one never changes another. A narrow window still shrinks a drawer for the moment only.
enum PanelWidths {
    /// Workbench (Forge) keeps `WorkbenchLayout.widthKey`.
    static let futureKey = "future.panelWidth.v1"
    /// Beta 16: Alexandria's first view (its library) is as wide as Future and Forge; documents
    /// open wider, at the page width; going back returns to the library's own narrower width.
    static let alexandriaLibraryKey = "alexandria.libraryWidth.v2"
    /// The width Alexandria always had (library and pages alike until Beta 16). It seeds the page
    /// width once and is otherwise left alone.
    static let alexandriaLegacyKey = "alexandria.readerWidth"
    static let alexandriaPageKey = "alexandria.pageWidth.v1"
    /// Folio's own width (Beta 16: it was fixed at 490 pt, with no handle).
    static let folioKey = "folio.panelWidth.v1"
    static let folioDefault: CGFloat = 490
    /// The first launch after the update: Future starts at Jason's Workbench width and Alexandria's
    /// page view at his Alexandria width. Each is written once, so from then on the four are saved
    /// separately and a later drag of one never carries over to another.
    static func seed(_ defaults: UserDefaults = SilkwireDefaults.store) {
        func number(_ key: String) -> Double? { (defaults.object(forKey: key) as? NSNumber)?.doubleValue }
        if defaults.object(forKey: futureKey) == nil {
            defaults.set(number(WorkbenchLayout.widthKey) ?? Double(WorkbenchLayout.defaultPanelWidth), forKey: futureKey)
        }
        if defaults.object(forKey: alexandriaPageKey) == nil {
            defaults.set(number(alexandriaLegacyKey) ?? Double(SiloLayout.defaultReaderWidth), forKey: alexandriaPageKey)
        }
        // Beta 16: the library starts at Future's width (Future and Forge share one default), not
        // at the wide reading width it used to share with pages.
        if defaults.object(forKey: alexandriaLibraryKey) == nil {
            defaults.set(number(futureKey) ?? Double(WorkbenchLayout.defaultPanelWidth), forKey: alexandriaLibraryKey)
        }
    }
}

extension View {
    /// A drawer's drag handle on its left edge, for the width saved in `preferred`. `name` names
    /// the drawer for tests ("workbench", "future", "alexandria.library", "alexandria.page").
    func panelResize(_ name: String, label: String, width: CGFloat, preferred: Binding<Double>, limits: ClosedRange<CGFloat>) -> some View {
        modifier(PanelResize(name: name, label: label, width: width, preferred: preferred, limits: limits))
    }
}

/// The drag handle and its drag, the same for every drawer.
struct PanelResize: ViewModifier {
    let name: String
    let label: String
    let width: CGFloat
    @Binding var preferred: Double
    let limits: ClosedRange<CGFloat>
    @State private var dragStart: Double?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .leading) {
                // Beta 16: the grip is an AppKit view that takes the mouse itself (mouseDown, then
                // mouseDragged until mouseUp), so a real drag reaches it wherever the drawer sits.
                // A SwiftUI drag gesture here didn't move Alexandria, Future or Forge.
                PanelResizeGrip(changed: { dragChanged($0, width: width) }, ended: { dragEnded() }).offset(x: -6)
                    .accessibilityElement()
                    .accessibilityLabel(label)
                    .accessibilityValue("\(Int(width)) points wide")
                    .accessibilityAdjustableAction { direction in
                        let step: CGFloat = direction == .increment ? 40 : direction == .decrement ? -40 : 0
                        preferred = Double(clamped(width + step))
                    }
            }
            .onGeometryChange(for: Hook.self) { Hook(name: name, width: $0.size.width) } action: { hook in
                // Tests that can't post mouse events can still run the grip's own drag handlers.
                if AgentTestWorkbench.recording { AgentTestWorkbench.resizeDrag[hook.name] = (changed: { dragChanged($0, width: hook.width) }, ended: { dragEnded() }) }
            }
    }
    private struct Hook: Equatable { let name: String; let width: CGFloat }
    private func clamped(_ value: CGFloat) -> CGFloat { min(max(value, limits.lowerBound), limits.upperBound) }
    /// The grip's drag, moved `translation` points from where it started (negative is left, which
    /// widens the drawer). The width is kept within its limits and remembered.
    private func dragChanged(_ translation: CGFloat, width: CGFloat) {
        let start = dragStart ?? Double(width)
        dragStart = start
        preferred = Double(clamped(CGFloat(start) - translation))
    }
    private func dragEnded() { dragStart = nil }
}

extension View {
    /// The drawer's own sheet: rounded corners, a hairline edge and a soft shadow (Future's finish).
    func panelDrawerChrome(_ background: Color = SilkwireTheme.reading) -> some View {
        self.background(background)
            .clipShape(RoundedRectangle(cornerRadius: PanelDrawer.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: PanelDrawer.cornerRadius, style: .continuous).strokeBorder(SilkwireTheme.line, lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 18, y: 6)
    }
    /// Places a drawer over the rooms: under the room header, beside the rail, above the bottom edge.
    /// A click on a drawer never chooses a room to type into (TypeToRoom, Beta 16 polish).
    func panelDrawerPlacement(headerHeight: CGFloat) -> some View {
        self.background(TypeToRoomProbe(room: nil))
            .padding(.top, headerHeight + PanelDrawer.topGap)
            .padding(.bottom, PanelDrawer.edgeGap)
            .padding(.trailing, WorkbenchLayout.railWidth + PanelDrawer.edgeGap)
            .transition(.move(edge: .trailing).combined(with: .opacity))
    }
}

/// Esc closes the drawer open in the window that received it (Future, Alexandria and Workbench,
/// whose keys, Esc and ⌘[, are `WorkbenchKeys.handle`).
/// Panels round 2 (Eve's review): one key monitor serves every window, and each window's open
/// drawer registers its own handler under that window, so Esc in one window never closes, or
/// unhooks, the drawer in another.
/// Panels round 3 (Jason, live): Esc closes the open drawer wherever the keyboard is: freshly opened
/// (the keyboard still in the chat draft), after a click in the drawer, in a card, or in a field.
/// The key never reaches the draft, so its text and cursor stay as they were. Only something that
/// uses Esc itself gets it first: a sheet or dialog, a popover or menu (their own windows), and
/// text being composed with an input method. This is the one path for all three drawers.
@MainActor enum PanelKeys {
    private struct Entry {
        weak var window: NSWindow?
        /// The drawer view that registered (`PanelEscape`): only it can unregister, so a drawer
        /// that appears before the old one in the same window has left keeps its Esc.
        let owner: ObjectIdentifier
        let panel: String
        let handle: (NSEvent) -> Bool
    }
    private static var monitor: Any?
    /// Per window, the panels registered there, newest last. A drawer and a room's own panel
    /// (room settings, Polish 1) can be open together: a key goes to the newest first, so Esc
    /// closes the panel opened last, and the next Esc the one under it.
    private static var entries: [ObjectIdentifier: [Entry]] = [:]

    static func install(_ panel: String, in window: NSWindow, owner: ObjectIdentifier, handle: @escaping (NSEvent) -> Bool) {
        prune()
        let key = ObjectIdentifier(window)
        var stack = (entries[key] ?? []).filter { $0.owner != owner && $0.window === window }
        stack.append(Entry(window: window, owner: owner, panel: panel, handle: handle))
        entries[key] = stack
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                MainActor.assumeIsolated { route(event) ? nil : event }
            }
        }
    }
    static func remove(in window: NSWindow, owner: ObjectIdentifier) {
        let key = ObjectIdentifier(window)
        guard let stack = entries[key], stack.contains(where: { $0.owner == owner }) else { return }
        let rest = stack.filter { $0.owner != owner }
        entries[key] = rest.isEmpty ? nil : rest
        prune()
        if entries.isEmpty, let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }
    private static func prune() {
        entries = entries.compactMapValues { stack in
            let live = stack.filter { $0.window != nil }
            return live.isEmpty ? nil : live
        }
    }
    /// The panel open in a window, if it has one registered (the newest; for tests and logs).
    static func panel(in window: NSWindow) -> String? {
        guard let entry = entries[ObjectIdentifier(window)]?.last, entry.window === window else { return nil }
        return entry.panel
    }
    /// A key goes only to the panels registered in the window it was sent to, newest first.
    static func route(_ event: NSEvent) -> Bool {
        guard let window = event.window, let stack = entries[ObjectIdentifier(window)] else { return false }
        for entry in stack.reversed() where entry.window === window {
            if entry.handle(event) { return true }
        }
        return false
    }
    /// Esc with no modifier keys, the key every drawer closes on.
    static func isEsc(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        return event.keyCode == 53 && flags.isEmpty
    }
    /// The shared Esc rule (all three drawers): true when Esc closed the drawer.
    static func handle(_ event: NSEvent, panel: String, close: () -> Void) -> Bool {
        guard isEsc(event), let window = event.window, window.attachedSheet == nil else { return false }
        // Text being composed with an input method (a candidate window) uses Esc to cancel it.
        if let text = window.firstResponder as? NSTextView, text.hasMarkedText() { return false }
        if AgentTestWorkbench.recording {
            AgentTestWorkbench.events.append("key esc panel \(panel) (keyboard on \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing"))")
        }
        close(); return true
    }
}

/// Registers a drawer's keys with `PanelKeys` under the window the drawer is in, for as long as
/// the drawer is in that window. It draws nothing and never takes clicks.
struct PanelEscape: NSViewRepresentable {
    let panel: String
    let handle: (NSEvent) -> Bool

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView(); view.panel = panel; view.handler = handle; return view
    }
    func updateNSView(_ view: KeyView, context: Context) { view.handler = handle }
    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.unregister() }

    final class KeyView: NSView {
        var panel = ""
        var handler: (NSEvent) -> Bool = { _ in false }
        private weak var registered: NSWindow?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== registered else { return }
            unregister()
            guard let window else { return }
            registered = window
            PanelKeys.install(panel, in: window, owner: ObjectIdentifier(self)) { [weak self] event in self?.handler(event) ?? false }
        }
        func unregister() {
            if let registered { PanelKeys.remove(in: registered, owner: ObjectIdentifier(self)) }
            registered = nil
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }
}

/// Future as a drawer, at its own width (it starts at Workbench's).
struct FuturePanel: View {
    @ObservedObject var future: FutureStore
    @ObservedObject var store: ConversationStore
    let detailWidth: CGFloat
    var focusedItem: UUID?
    var openInAlexandria: (UUID) -> Void
    var close: () -> Void
    @AppStorage(PanelWidths.futureKey, store: SilkwireDefaults.store) private var preferred = Double(WorkbenchLayout.defaultPanelWidth)

    var body: some View {
        let width = PanelDrawer.workbenchWidth(detailWidth: detailWidth, preferred: CGFloat(preferred))
        FutureDrawer(future: future, store: store, focusedItem: focusedItem, openInAlexandria: openInAlexandria, close: close)
            .frame(width: width)
            .panelDrawerChrome(SilkwireTheme.futureDrawer)
            .panelResize("future", label: "Resize Future", width: width, preferred: $preferred,
                         limits: WorkbenchLayout.minimumPanelWidth...WorkbenchLayout.maximumPanelWidth)
            .background(PanelEscape(panel: "future") { event in PanelKeys.handle(event, panel: "future", close: close) })
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if AgentTestWorkbench.recording { AgentTestWorkbench.drawerFrames["future"] = frame }
            }
    }
}

/// Alexandria as a drawer at its Dock width: its library and its pages read in the same drawer,
/// each at its own remembered width. The left edge drags to resize the view that's showing.
struct AlexandriaDrawerPanel: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var state: AlexandriaState
    let detailWidth: CGFloat
    var close: () -> Void
    @AppStorage(PanelWidths.alexandriaLibraryKey, store: SilkwireDefaults.store) private var libraryWidth = Double(WorkbenchLayout.defaultPanelWidth)
    @AppStorage(PanelWidths.alexandriaPageKey, store: SilkwireDefaults.store) private var pageWidth = Double(SiloLayout.defaultReaderWidth)

    var body: some View {
        // Beta 16: the library is as wide as Future and Forge (their rule and limits); a page opens
        // wider, at its own width; going back returns to the library's width.
        let preferred = state.reading ? $pageWidth : $libraryWidth
        let width = state.reading ? PanelDrawer.alexandriaWidth(detailWidth: detailWidth, preferred: CGFloat(pageWidth))
            : PanelDrawer.workbenchWidth(detailWidth: detailWidth, preferred: CGFloat(libraryWidth))
        AlexandriaPanel(store: store, state: state)
            .frame(width: width)
            .panelDrawerChrome()
            .panelResize(state.reading ? "alexandria.page" : "alexandria.library", label: "Resize Alexandria", width: width, preferred: preferred,
                         limits: state.reading ? SiloLayout.minimumReaderWidth...SiloLayout.maximumReaderWidth
                            : WorkbenchLayout.minimumPanelWidth...WorkbenchLayout.maximumPanelWidth)
            .background(PanelEscape(panel: "alexandria") { event in PanelKeys.handle(event, panel: "alexandria", close: close) })
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if AgentTestWorkbench.recording { AgentTestWorkbench.drawerFrames["alexandria"] = frame }
            }
    }
}

/// Folio as a drawer at its own remembered width, with the same drag handle as every drawer
/// (Beta 16: it was fixed at 490 pt).
struct FolioDrawerPanel<Content: View>: View {
    let detailWidth: CGFloat
    @ViewBuilder var content: Content
    @AppStorage(PanelWidths.folioKey, store: SilkwireDefaults.store) private var preferred = Double(PanelWidths.folioDefault)

    var body: some View {
        let width = PanelDrawer.workbenchWidth(detailWidth: detailWidth, preferred: CGFloat(preferred))
        content
            .frame(width: width)
            .panelResize("folio", label: "Resize Folio", width: width, preferred: $preferred,
                         limits: WorkbenchLayout.minimumPanelWidth...WorkbenchLayout.maximumPanelWidth)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if AgentTestWorkbench.recording { AgentTestWorkbench.drawerFrames["folio"] = frame }
            }
    }
}

/// The drag handle on a drawer's left edge (every drawer): the capsule SwiftUI draws, under an
/// AppKit view that owns the mouse for the whole drag.
struct PanelResizeGrip: View {
    var changed: (CGFloat) -> Void
    var ended: () -> Void
    @State private var hovering = false
    var body: some View {
        ZStack {
            Color.clear.frame(width: 12)
            Capsule().fill(Color.secondary.opacity(hovering ? 0.8 : 0.45)).frame(width: 4, height: 36)
            PanelGripArea(changed: changed, ended: ended, hovering: { hovering = $0 })
        }
        .frame(width: 12)
        .frame(maxHeight: .infinity)
        .help("Drag to resize")
    }
}

/// The grip's mouse: a plain NSView, so AppKit hands it the mouseDown and every mouseDragged
/// after it (window coordinates, which don't move while the drawer widens under the pointer).
/// It never lets the window move, and shows the left-right resize pointer.
struct PanelGripArea: NSViewRepresentable {
    var changed: (CGFloat) -> Void
    var ended: () -> Void
    var hovering: (Bool) -> Void
    func makeNSView(context: Context) -> GripView { GripView() }
    func updateNSView(_ view: GripView, context: Context) {
        view.changed = changed; view.ended = ended; view.hovering = hovering
    }
    final class GripView: NSView {
        var changed: ((CGFloat) -> Void)?
        var ended: (() -> Void)?
        var hovering: ((Bool) -> Void)?
        private var start: NSPoint?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        }
        override func mouseEntered(with event: NSEvent) { hovering?(true) }
        override func mouseExited(with event: NSEvent) { if start == nil { hovering?(false) } }
        override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            changed?(event.locationInWindow.x - start.x)
        }
        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            ended?()
            hovering?(bounds.contains(convert(event.locationInWindow, from: nil)))
        }
    }
}

/// The close button on a room's own panels (room settings, the Team panel): larger and higher
/// contrast than a bare ×, top-right, with a 30 pt round click target (Polish 1).
struct PanelCloseButton: View {
    let label: String
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(SilkwireTheme.ink)
                .frame(width: 30, height: 30)
                .background(Circle().fill(SilkwireTheme.wash(hovered ? 0.18 : 0.09)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label + " (Esc)")
        .accessibilityLabel(label)
    }
}
