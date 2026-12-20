import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct NativeComposer: NSViewRepresentable {
    private let darkChoice = AppearanceFollow.shared.darkChoice
    @Binding var text: String
    var enabled: Bool
    var textCompletion = true
    var automaticCorrection = false
    /// "Press Return to send": Return sends and Shift+Return adds a line.
    var returnSends = false
    var focusRequest: UUID? = nil
    /// Whether a writing space that has just been mounted takes the keyboard for the request
    /// it was mounted with. True for the room being written in. A column beside it is
    /// mounted with a request made earlier (often long ago, for another reason), so it
    /// takes the keyboard only for a request made after it is on screen.
    var focusOnMount = true
    var addURLs: ([URL]) -> Void
    var addImage: (NSImage) -> Void
    var send: () -> Void
    /// Typing performance: when set, keystrokes stay inside the text field and are
    /// committed to the conversation (`owner`) after a short pause, on Send, or when
    /// switching conversations, instead of redrawing the whole window on every key.
    var owner: UUID? = nil
    var commitDraft: ((String, UUID) -> Void)? = nil
    var onTyping: (() -> Void)? = nil
    var registerFlush: (((() -> Void)?) -> Void)? = nil
    /// Called when this writing space is clicked (a second column becomes the main one).
    var onActivate: (() -> Void)? = nil
    /// Esc in this writing space (a live pane's own Stop prompt). nil keeps AppKit's default.
    var escape: (() -> Void)? = nil
    /// Room kept clear at the bottom of the text (the capacity notice lies over it).
    var bottomInset: CGFloat = 0
    static let commitDelay: TimeInterval = 0.15
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let field = AttachmentTextView(); field.delegate = context.coordinator
        field.isRichText = false; field.drawsBackground = false
        field.font = SilkwireReadingType.nsBody(14); field.textContainerInset = NSSize(width: 10, height: 12)
        field.isContinuousSpellCheckingEnabled = true; field.isGrammarCheckingEnabled = true
        field.isAutomaticSpellingCorrectionEnabled = false; field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false; field.isAutomaticTextReplacementEnabled = false
        // Cmd+Z / Shift+Cmd+Z undo typing in this field only: each composer has its own undo
        // history (Coordinator.undoManager(for:)), never the window's shared one.
        field.allowsUndo = true
        field.isVerticallyResizable = true; field.isHorizontallyResizable = false
        field.autoresizingMask = [.width]; field.textContainer?.widthTracksTextView = true
        field.setAccessibilityLabel("Message your team")
        field.registerForDraggedTypes([.fileURL, .png, .tiff])
        scroll.documentView = field
        // The writing space changing height under a capacity notice keeps the caret in view.
        scroll.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.heightChanged(_:)), name: NSView.frameDidChangeNotification, object: scroll)
        if !ComposerFocus.honoursOnMount(focusOnMount) { context.coordinator.lastFocus = focusRequest }
        updateNSView(scroll, context: context); return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let previousOwner = context.coordinator.parent.owner
        context.coordinator.parent = self
        guard let field = scroll.documentView as? AttachmentTextView else { return }
        if context.coordinator.appliedChoice != darkChoice {
            let palette = darkChoice.palette(systemIsDark: true)
            field.textColor = SilkwireTheme.inkNSColor
            field.insertionPointColor = palette.dark.usesAccentControls ? palette.accent.nsColor() : .textInsertionPointColor
            context.coordinator.appliedChoice = darkChoice
        }
        if scroll.contentInsets.bottom != bottomInset {
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
            scroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
            // Keep the caret in view above the notice (again once this pass has laid out).
            field.scrollRangeToVisible(field.selectedRange())
            DispatchQueue.main.async { [weak field] in if let field { field.scrollRangeToVisible(field.selectedRange()) } }
        }
        field.identifier = ComposerFocus.identifier(for: owner)
        if previousOwner != owner, let typed = context.coordinator.takePending() {
            // Conversation changed with typing not yet committed: it belongs to the old one.
            let commit = commitDraft
            DispatchQueue.main.async { commit?(typed.text, typed.owner) }
        }
        // Another room's draft now owns this field, even when both drafts read the same
        // (an emptied draft and an empty one): its undo history starts fresh.
        if previousOwner != owner { field.undoManager?.removeAllActions() }
        if !context.coordinator.registered, let registerFlush {
            context.coordinator.registered = true
            let coordinator = context.coordinator
            DispatchQueue.main.async { registerFlush({ [weak coordinator] in coordinator?.commitNow() }) }
        }
        context.coordinator.synchronizeText(in: field, ownerChanged: previousOwner != owner)
        if field.isAutomaticTextCompletionEnabled != textCompletion { field.isAutomaticTextCompletionEnabled = textCompletion }
        let prediction: NSTextInputTraitType = textCompletion ? .yes : .no
        if field.inlinePredictionType != prediction { field.inlinePredictionType = prediction }
        if field.isAutomaticSpellingCorrectionEnabled != automaticCorrection { field.isAutomaticSpellingCorrectionEnabled = automaticCorrection }
        if ComposerFocus.shouldFocus(request: focusRequest, last: context.coordinator.lastFocus) { context.coordinator.lastFocus = focusRequest; field.requestComposerFocus() }
        if field.isEditable != enabled { field.isEditable = enabled }; field.addURLs = addURLs; field.addImage = addImage; field.send = send; field.returnSends = returnSends; field.onActivate = onActivate; field.escape = escape
    }
    class Coordinator: NSObject, NSTextViewDelegate {
        var appliedChoice: ThemeChoice?
        var parent: NativeComposer
        var lastFocus: UUID?
        var registered = false
        private var lastModelText: String?
        /// Typed text not yet written to the conversation, and which conversation it's for.
        private(set) var pending: (text: String, owner: UUID)?
        private var commitWork: DispatchWorkItem?
        /// This writing space's own undo history. With the window's shared one, Cmd+Z in one
        /// room's composer undid typing in another composer in the same window.
        private let undo = UndoManager()
        private weak var field: NSTextView?
        init(_ parent: NativeComposer) {
            self.parent = parent
            super.init()
            // Undo and Redo change the text without a typing notification. They commit to the
            // room exactly like typing, so the saved draft (and Send) match what is shown.
            for name in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoneOrRedone), name: name, object: undo)
            }
        }
        deinit { NotificationCenter.default.removeObserver(self) }
        func undoManager(for view: NSTextView) -> UndoManager? { field = view; return undo }
        @objc private func undoneOrRedone() { if let field { changed(field) } }
        @objc func heightChanged(_ note: Notification) {
            guard let scroll = note.object as? NSScrollView, scroll.contentInsets.bottom > 0, let field = scroll.documentView as? NSTextView else { return }
            field.scrollRangeToVisible(field.selectedRange())
        }
        func takePending() -> (text: String, owner: UUID)? {
            commitWork?.cancel(); commitWork = nil
            defer { pending = nil }
            return pending
        }
        func commitNow() {
            guard let typed = takePending() else { return }
            lastModelText = typed.text
            parent.commitDraft?(typed.text, typed.owner)
        }
        func synchronizeText(in field: NSTextView, ownerChanged: Bool = false) {
            // While typing is uncommitted, the field is the source of truth.
            guard pending == nil else { return }
            let requested = parent.text
            // AppKit owns provisional prediction/IME text. A reply/timer render
            // must not treat that temporary difference as a new external draft.
            guard lastModelText != requested, !field.hasMarkedText() else { return }
            lastModelText = requested
            guard field.string != requested else { return }
            let selection = field.selectedRanges.map(\.rangeValue), wasEmpty = field.string.isEmpty
            field.string = requested
            // A draft put here by the app (another room's draft, Send clearing it, an unsent
            // message coming back) starts a fresh history: Cmd+Z never reaches back into
            // text that belonged to another room or that was already sent.
            field.undoManager?.removeAllActions()
            let count = (requested as NSString).length
            // Another room's draft came in (a room switch), or a draft filled an empty writing
            // space (the room's field drawn anew, an unsent message coming back): the caret goes
            // to its end, where Jason left off. Keeping the old caret put it at the start of the
            // draft, so the next keys went in front of what was already written (typing-smooth).
            if ownerChanged || wasEmpty { field.setSelectedRange(NSRange(location: count, length: 0)); return }
            field.selectedRanges = selection.map { range in
                let location = min(range.location, count)
                return NSValue(range: NSRange(location: location, length: min(range.length, count - location)))
            }
        }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { changed(view) }
        }
        private func changed(_ view: NSTextView) {
            lastModelText = view.string
            guard let owner = parent.owner, parent.commitDraft != nil else { parent.text = view.string; return }
            pending = (view.string, owner)
            parent.onTyping?()
            commitWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.commitNow() }
            commitWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + NativeComposer.commitDelay, execute: work)
        }
    }
}
protocol NativeTextPasteboard {
    @discardableResult func clearContents() -> Int
    @discardableResult func setString(_ string: String, forType: NSPasteboard.PasteboardType) -> Bool
}
protocol NativeAttachmentPasteboard: NativeTextPasteboard {
    func availableType(from types: [NSPasteboard.PasteboardType]) -> NSPasteboard.PasteboardType?
    var attachmentURLs: [URL] { get }
    var attachmentImage: NSImage? { get }
}
extension NSPasteboard: NativeAttachmentPasteboard {
    var attachmentURLs: [URL] { readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [] }
    var attachmentImage: NSImage? { NSImage(pasteboard: self) }
}
/// Which room a writing space belongs to, and which one has keyboard focus. Every composer
/// field is named "silkwire-composer-<room>" (NativeComposer.updateNSView).
enum ComposerFocus {
    static let prefix = "silkwire-composer-"
    /// A newly mounted writing space acts on the focus request it starts with only when it
    /// belongs to the room being written in (NativeComposer.focusOnMount).
    static func honoursOnMount(_ focusOnMount: Bool) -> Bool { focusOnMount }
    /// What a writing space does with the request it is shown: nothing when it has already
    /// acted on (or deliberately skipped) that same request.
    static func shouldFocus(request: UUID?, last: UUID?) -> Bool { request != nil && request != last }
    static func identifier(for room: UUID?) -> NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(prefix + (room?.uuidString ?? "main")) }
    static func room(of view: NSView?) -> UUID? {
        guard let raw = (view as? AttachmentTextView)?.identifier?.rawValue, raw.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(raw.dropFirst(prefix.count)))
    }
    /// The room whose composer is being typed in, if the focus is in a composer at all.
    static func focusedRoom(in window: NSWindow?) -> UUID? { room(of: window?.firstResponder as? NSView) }
    static func field(for room: UUID, in window: NSWindow?) -> AttachmentTextView? {
        func find(_ view: NSView) -> AttachmentTextView? {
            if let field = view as? AttachmentTextView, self.room(of: field) == room { return field }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        return window?.contentView.flatMap(find)
    }
    /// Puts keyboard focus in `room`'s own composer. False if it isn't in this window.
    @discardableResult static func focus(_ room: UUID, in window: NSWindow?) -> Bool {
        guard let field = field(for: room, in: window) else { return false }
        return window?.firstResponder === field || window?.makeFirstResponder(field) == true
    }
    /// Emoji & Symbols types into whatever has keyboard focus, and clicking a button doesn't
    /// move focus. So the button's own room takes focus first: the emoji lands in the
    /// composer the button sits under, never in the room beside it.
    /// If that composer isn't in the window, or won't take the focus, nothing opens: a
    /// palette opened anyway would type into whichever field does have the focus.
    @MainActor @discardableResult static func showEmoji(for room: UUID, in window: NSWindow? = NSApp.keyWindow ?? NSApp.mainWindow,
                                                        palette: (Any?) -> Void = { NSApp.orderFrontCharacterPalette($0) }) -> Bool {
        guard let window, let field = field(for: room, in: window), focus(room, in: window), window.firstResponder === field else { return false }
        palette(field)
        return true
    }
    /// The Attach files panel, the same for every composer. The caller names the room.
    @MainActor static func chooseFiles() -> [URL] {
        let panel = NSOpenPanel(); panel.title = "Attach images or text files"; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.message = "Images are resized to 1600 px. UTF-8 text/code: 12,000 characters per file. PDF, Office, audio, video and archives are unsupported. Up to six files, 12 MB total."
        return panel.runModal() == .OK ? panel.urls : []
    }
}
final class AttachmentTextView: NSTextView {
    var attachmentPasteboard: any NativeAttachmentPasteboard = NSPasteboard.general
    private var pendingComposerFocus = false
    func requestComposerFocus() { pendingComposerFocus = true; applyComposerFocus() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyComposerFocus() }
    private func applyComposerFocus() { if let window, pendingComposerFocus, window.makeFirstResponder(self) { pendingComposerFocus = false } }
    var addURLs: (([URL]) -> Void)?
    var addImage: ((NSImage) -> Void)?
    var send: (() -> Void)?
    var returnSends = false
    var onActivate: (() -> Void)?
    var escape: (() -> Void)?
    /// Esc in the composer: its room's Esc action (Stop), or, for a composer without one (the open
    /// room's chat draft, or a second room's with live panes off), the next responder's. NSTextView
    /// has no `cancelOperation` of its own, so calling super threw "unrecognized selector" on every
    /// such Esc: the app logged it and dropped the key, and a test harness stopped on it (Panels
    /// round 3).
    override func cancelOperation(_ sender: Any?) {
        if let escape { escape() } else { nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender) }
    }
    // Only a real click activates (never keyboard focus at launch), so a second
    // column can't take over the window by itself.
    override func mouseDown(with event: NSEvent) { onActivate?(); super.mouseDown(with: event) }
    // NSTextView's plain-text Paste validation otherwise rejects image-only clipboard data
    // before our paste override is called. Advertise formats and accept them in the responder chain.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.fileURL, .png, .tiff] + super.readablePasteboardTypes }
    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        consume(pasteboard) || super.readSelection(from: pasteboard, type: type)
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if [#selector(paste(_:)), #selector(pasteAsPlainText(_:))].contains(item.action), isEditable, attachmentPasteboard.availableType(from: [.fileURL, .png, .tiff]) != nil { return true }
        return super.validateUserInterfaceItem(item)
    }
    /// AppKit offers a key equivalent to every view in the window, in view order, not only
    /// to the one with keyboard focus. With two composers side by side the first one in the
    /// window took every Cmd+V image, whichever composer was being typed in. So a composer
    /// takes a pasted picture or file only while it is the one being typed in. With the
    /// focus in a search field, or nowhere, no room is chosen: the key goes on as usual.
    /// A field in no window is never offered a key by AppKit; only code holding the field
    /// itself can hand it one (NativePasteboardTests, RefinementTests), so it is its own target.
    var hasKeyboardFocus: Bool { window.map { $0.firstResponder === self } ?? true }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard hasKeyboardFocus else { return super.performKeyEquivalent(with: event) }
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command, event.charactersIgnoringModifiers?.lowercased() == "v", consume(attachmentPasteboard) { return true }
        return super.performKeyEquivalent(with: event)
    }
    /// Whether this key press sends the message. While an input method is composing
    /// (accents, Japanese), Return belongs to it and nothing sends, Command+Return included.
    /// Otherwise Command+Return always sends; and with "Press Return to send" on, so does a
    /// plain Return or keypad Enter, while Shift+Return (and Option+Return) add a line.
    static func sends(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, returnSends: Bool, composing: Bool) -> Bool {
        guard !composing else { return false }
        if keyCode == 36 && modifiers.contains(.command) { return true }
        guard returnSends, keyCode == 36 || keyCode == 76 else { return false }
        return modifiers.intersection([.command, .shift, .option, .control]).isEmpty
    }
    override func keyDown(with event: NSEvent) {
        if Self.sends(keyCode: event.keyCode, modifiers: event.modifierFlags, returnSends: returnSends, composing: hasMarkedText()) { send?(); return }
        super.keyDown(with: event)
    }
    func consume(_ pasteboard: any NativeAttachmentPasteboard) -> Bool {
        guard isEditable else { return false }
        let urls = pasteboard.attachmentURLs
        if !urls.isEmpty { addURLs?(urls); return true }
        if pasteboard.availableType(from: [.png, .tiff]) != nil, let image = pasteboard.attachmentImage { addImage?(image); return true }
        return false
    }
    override func pasteAsPlainText(_ sender: Any?) { if !consume(attachmentPasteboard) { super.pasteAsPlainText(sender) } }
    override func paste(_ sender: Any?) { if !consume(attachmentPasteboard) { super.paste(sender) } }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isEditable else { return [] }
        return sender.draggingPasteboard.availableType(from: [.fileURL, .png, .tiff]) != nil ? .copy : super.draggingEntered(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { consume(sender.draggingPasteboard) || super.performDragOperation(sender) }
}
/// A picture as the chat draws it: a small thumbnail from PictureLoader, loaded while the view
/// is on screen (pictures-lazy-1). The picture's bytes are never held by the view.
struct PictureThumbnail: View {
    let attachment: Attachment
    let width: CGFloat
    let height: CGFloat
    var fill = true
    @State private var image: CGImage?
    @State private var failed = false
    init(attachment: Attachment, width: CGFloat, height: CGFloat, fill: Bool = true) {
        self.attachment = attachment; self.width = width; self.height = height; self.fill = fill
        _image = State(initialValue: PictureLoader.shared.cached(PictureLoader.Key(attachment, width: width, height: height, fill: fill)))
    }
    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(SilkwireTheme.wash(0.06))
                    .overlay { if failed { Image(systemName: "photo").foregroundStyle(.secondary).help("This picture can't be read from the library.") } }
            }
        }
        .frame(width: fill || image == nil ? width : nil, height: fill || image == nil ? height : nil)
        .frame(maxWidth: fill ? nil : width, maxHeight: fill ? nil : height)
        .task(id: attachment.id) {
            guard image == nil else { return }
            let loaded = await PictureLoader.shared.thumbnail(attachment, width: width, height: height, fill: fill)
            if Task.isCancelled { return }
            image = loaded; failed = loaded == nil
        }
    }
}
// FullPicture (the opened picture) is in PictureViewer.swift.
struct AttachmentPreview: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.attachment.id == rhs.attachment.id && (lhs.remove == nil) == (rhs.remove == nil) }
    let attachment: Attachment
    var remove: (() -> Void)? = nil
    @State private var opened = false
    var body: some View {
        if attachment.isImage {
            // Images show as just the picture with a thin outline (Jason); the repeated
            // label is gone, but the name stays on hover and for VoiceOver. Click to open it.
            PictureThumbnail(attachment: attachment, width: 56, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1))
                .contentShape(Rectangle()).onTapGesture { opened = true }
                .agentTestOpens(attachment.name) { opened = true }
                .overlay(alignment: .topTrailing) {
                    if let remove {
                        Button(action: remove) { Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, Color.black.opacity(0.65)) }
                            .buttonStyle(.plain).offset(x: 5, y: -5).accessibilityLabel("Remove \(attachment.name)")
                    }
                }
                .padding(.top, remove == nil ? 0 : 5).padding(.trailing, remove == nil ? 0 : 5)
                .help(attachment.name).accessibilityElement(children: .contain).accessibilityLabel("Image: \(attachment.name)")
                .accessibilityAction(named: "Open") { opened = true }
                .sheet(isPresented: $opened) { FullPicture(attachment: attachment) { opened = false } }
        } else {
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(SilkwireTheme.accent)
                Text(attachment.name).lineLimit(1)
                if let remove { Button(action: remove) { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).accessibilityLabel("Remove \(attachment.name)") }
            }.font(.caption).padding(.horizontal, 8).padding(.vertical, 6).background(SilkwireTheme.wash(0.04), in: RoundedRectangle(cornerRadius: 7))
            .help("Text file: " + attachment.name)
        }
    }
}
final class PassThroughView: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
/// Which transcript a scrolling key (Page Up, Home, Up) pauses, when several are on screen:
/// the one the key actually scrolled, and no other. Where the pointer rests and which
/// column is being written in play no part.
enum ScrollKeyOwner {
    /// How long after the key a transcript is watched for the scroll the key causes
    /// (a page scroll can be animated and start a moment later).
    static let watch: TimeInterval = 0.6
    /// A key typed into a text editor moves its caret (or scrolls that editor) and reaches
    /// no transcript, so no transcript is watched for it.
    static func watches(textEditor: Bool) -> Bool { !textEditor }
    /// True when a transcript's scroll position moved back toward older words.
    static func scrolledBack(before: CGFloat, after: CGFloat) -> Bool { after < before - 0.5 }
    /// True when it moved on toward newer words (Page Down, End, Down, or the scroll bar).
    static func scrolledForward(before: CGFloat, after: CGFloat) -> Bool { after > before + 0.5 }
    /// The transcripts a key scrolled, given every transcript's position before and after.
    static func recipients(before: [CGFloat], after: [CGFloat]) -> [Int] {
        zip(before, after).enumerated().filter { scrolledBack(before: $0.element.0, after: $0.element.1) }.map(\.offset)
    }
    /// The scroll view a transcript's observer lies over: the smallest one containing the
    /// observer's centre. Frames are in window coordinates.
    static func scrollView(under observer: CGRect, among frames: [CGRect]) -> Int? {
        let centre = CGPoint(x: observer.midX, y: observer.midY)
        return frames.indices.filter { frames[$0].contains(centre) }.min { frames[$0].width * frames[$0].height < frames[$1].width * frames[$1].height }
    }
}
/// Jason's own scrolling of one transcript: back toward older words (`pause`) and on toward
/// newer ones (`forward`), from the wheel or trackpad (momentum included), the scrolling
/// keys, or dragging or clicking that transcript's scroll bar. Programmatic and layout
/// movement never reaches either callback. `pressed`: the mouse went down on the transcript's own
/// words (a click, the start of a selection, a link), never on its scroll bar or the buttons over it.
/// It is given how far down the transcript the press was.
struct ScrollIntentObserver: NSViewRepresentable {
    var pause: () -> Void
    var forward: () -> Void = {}
    var pressed: (CGFloat) -> Void = { _ in }
    func makeNSView(context: Context) -> NSView { let view = PassThroughView(); context.coordinator.view = view; return view }
    func updateNSView(_ view: NSView, context: Context) { context.coordinator.pause = pause; context.coordinator.forward = forward; context.coordinator.pressed = pressed }
    func makeCoordinator() -> Coordinator { let coordinator = Coordinator(pause); coordinator.forward = forward; coordinator.pressed = pressed; return coordinator }
    class Coordinator {
        weak var view: NSView?
        var pause: () -> Void
        var forward: () -> Void = {}
        var pressed: (CGFloat) -> Void = { _ in }
        var monitor: Any?
        private var keyWatch: NSObjectProtocol?
        private var keyWatchSerial = 0
        private var dragWatch: NSObjectProtocol?
        init(_ pause: @escaping () -> Void) {
            self.pause = pause
            Self.coordinators.add(self)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown, .leftMouseUp]) { [weak self] event in
                self?.handle(event, window: event.window); return event
            }
        }
        private static let coordinators = NSHashTable<Coordinator>.weakObjects()
        /// The private agent-test driver hands a wheel event to every transcript's observer,
        /// as the monitor does (a synthesized wheel event carries no window of its own).
        static func deliverForAgentTest(_ event: NSEvent, window: NSWindow) { for item in coordinators.allObjects { item.handle(event, window: window) } }
        private func handle(_ event: NSEvent, window: NSWindow?) {
            guard let view, window == view.window else { return }
            let point = view.convert(event.locationInWindow, from: nil)
            if view.bounds.contains(point), event.type == .scrollWheel, event.scrollingDeltaY > 0 { self.pause() }
            if view.bounds.contains(point), event.type == .scrollWheel, event.scrollingDeltaY < 0 { self.forward() }
            // Dragging or clicking this transcript's own scroll bar moves it either way.
            if event.type == .leftMouseDown, view.bounds.contains(point) {
                if let scroller = scroller(at: event.locationInWindow, in: view) { watchScrollerDrag(scroller, view) }
                else if pressesContent(at: event.locationInWindow, in: view) { self.pressed(view.isFlipped ? point.y : view.bounds.height - point.y) }
            }
            if event.type == .leftMouseUp { endDragWatch() }
            // A scrolling key pauses the transcript it actually scrolls, and only that one. A
            // key in a text editor (caret movement in a composer) pauses nothing.
            if event.type == .keyDown, [116, 115, 126].contains(Int(event.keyCode)), view.window?.firstResponder is NSTextView == false { self.pauseIfKeyScrolls(view) }
            // Page Down, End and Down: a move on toward newer words, if the key moves this transcript.
            if event.type == .keyDown, [121, 119, 125].contains(Int(event.keyCode)), view.window?.firstResponder is NSTextView == false { self.forwardIfKeyScrolls(view) }
        }
        /// The scroll bar of this transcript's own scroll view under a click, if any.
        private func scroller(at location: NSPoint, in view: NSView) -> NSScroller? {
            // Hit-test first: only a click that lands on a scroll bar looks for the transcript's own.
            guard let frame = view.window?.contentView?.superview else { return nil }
            var hit = frame.hitTest(location)
            while let current = hit, !(current is NSScroller) { hit = current.superview }
            guard let scroller = hit as? NSScroller, let scroll = transcriptScroll(view), scroller.isDescendant(of: scroll) else { return nil }
            return scroller
        }
        /// The press landed inside this transcript's scrolled content.
        private func pressesContent(at location: NSPoint, in view: NSView) -> Bool {
            guard let hit = view.window?.contentView?.superview?.hitTest(location), let clip = transcriptScroll(view)?.contentView else { return false }
            return hit === clip || hit.isDescendant(of: clip)
        }
        /// While the button is held on the scroll bar, each move of this transcript is Jason's.
        private func watchScrollerDrag(_ scroller: NSScroller, _ view: NSView) {
            guard let clip = transcriptScroll(view)?.contentView else { return }
            endDragWatch()
            var last = clip.bounds.origin.y
            clip.postsBoundsChangedNotifications = true
            dragWatch = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self, weak clip] _ in
                guard let self, let clip else { return }
                guard NSEvent.pressedMouseButtons & 1 != 0 else { self.endDragWatch(); return }
                let y = clip.bounds.origin.y
                if ScrollKeyOwner.scrolledBack(before: last, after: y) { self.pause() } else if ScrollKeyOwner.scrolledForward(before: last, after: y) { self.forward() }
                last = y
            }
        }
        private func endDragWatch() { if let dragWatch { NotificationCenter.default.removeObserver(dragWatch) }; dragWatch = nil }
        /// As pauseIfKeyScrolls, for a key that moves this transcript on toward newer words.
        private func forwardIfKeyScrolls(_ view: NSView) {
            guard ScrollKeyOwner.watches(textEditor: view.window?.firstResponder is NSTextView), let clip = transcriptScroll(view)?.contentView else { return }
            endKeyWatch()
            let before = clip.bounds.origin.y
            keyWatchSerial += 1; let serial = keyWatchSerial
            clip.postsBoundsChangedNotifications = true
            keyWatch = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self, weak clip] _ in
                guard let self, let clip, ScrollKeyOwner.scrolledForward(before: before, after: clip.bounds.origin.y) else { return }
                self.endKeyWatch(); self.forward()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + ScrollKeyOwner.watch) { [weak self] in
                if let self, self.keyWatchSerial == serial { self.endKeyWatch() }
            }
        }
        /// This transcript's own scroll view (the observer lies over it).
        private func transcriptScroll(_ view: NSView) -> NSScrollView? {
            guard let content = view.window?.contentView else { return nil }
            func all(_ root: NSView) -> [NSScrollView] { ((root as? NSScrollView).map { [$0] } ?? []) + root.subviews.flatMap { all($0) } }
            let scrolls = all(content).filter { !($0.documentView is NSTextView) && !$0.isHiddenOrHasHiddenAncestor }
            return ScrollKeyOwner.scrollView(under: view.convert(view.bounds, to: nil), among: scrolls.map { $0.convert($0.bounds, to: nil) }).map { scrolls[$0] }
        }
        /// Watches this transcript for a moment after a scrolling key: if the key moves it
        /// back toward older words, it pauses. A transcript the key does not move is left alone.
        private func pauseIfKeyScrolls(_ view: NSView) {
            guard ScrollKeyOwner.watches(textEditor: view.window?.firstResponder is NSTextView), let clip = transcriptScroll(view)?.contentView else { return }
            endKeyWatch()
            let before = clip.bounds.origin.y
            keyWatchSerial += 1; let serial = keyWatchSerial
            clip.postsBoundsChangedNotifications = true
            keyWatch = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self, weak clip] _ in
                guard let self, let clip, ScrollKeyOwner.scrolledBack(before: before, after: clip.bounds.origin.y) else { return }
                self.endKeyWatch(); self.pause()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + ScrollKeyOwner.watch) { [weak self] in
                if let self, self.keyWatchSerial == serial { self.endKeyWatch() }
            }
        }
        private func endKeyWatch() { if let keyWatch { NotificationCenter.default.removeObserver(keyWatch) }; keyWatch = nil }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) }; endKeyWatch(); endDragWatch() }
    }
}
struct SearchHit: Identifiable {
    var messageID: UUID
    var line: Int
    var range: NSRange
    var id: String { "\(messageID)-\(line)-\(range.location)" }
    var anchor: String { "\(messageID)-line-\(line)" }
    static func find(in messages: [Message], query: String) -> [SearchHit] {
        guard !query.isEmpty else { return [] }
        return messages.filter { !$0.isPassReceipt }.flatMap { message in message.text.components(separatedBy: "\n").enumerated().flatMap { line, text in
            ranges(text, query).map { SearchHit(messageID: message.id, line: line, range: $0) }
        } }
    }
    static func ranges(_ text: String, _ query: String) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let value = text as NSString; var cursor = 0; var result: [NSRange] = []
        while cursor < value.length {
            let range = value.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: cursor, length: value.length - cursor))
            if range.location == NSNotFound { break }; result.append(range); cursor = range.location + max(1, range.length)
        }
        return result
    }
}
struct SearchMessage: View {
    let message: Message
    let query: String
    var selected: SearchHit?
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(message.text.components(separatedBy: "\n").enumerated()), id: \.offset) { index, line in
                Text(highlight(line, index)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).id("\(message.id)-line-\(index)")
            }
        }
    }
    private func highlight(_ text: String, _ line: Int) -> AttributedString {
        let value = NSMutableAttributedString(string: text)
        for range in SearchHit.ranges(text, query) {
            let current = selected?.messageID == message.id && selected?.line == line && selected?.range == range
            value.addAttributes([.backgroundColor: current ? NSColor.systemOrange : NSColor.systemYellow.withAlphaComponent(0.6), .foregroundColor: NSColor.black], range: range)
        }
        return AttributedString(value)
    }
}

/// The staging bar draws the window name. The system's own title is removed so a live
/// appearance change cannot put a second copy back in the bar.
struct HideSystemWindowTitle: ViewModifier {
    func body(content: Content) -> some View {
        // `.title` placement is macOS 15+. The app builds for macOS 14 (Scripts/build.swift), where
        // the system title stays (Polish 1: dc150af's macOS 14 check failed that build).
        if #available(macOS 15.0, *) { content.toolbar(removing: .title) }
        else { content }
    }
}

struct WindowChrome: NSViewRepresentable {
    private let darkChoice = AppearanceFollow.shared.darkChoice
    func makeNSView(context: Context) -> NSView { Chrome() }
    func updateNSView(_ view: NSView, context: Context) {
        guard let chrome = view as? Chrome else { return }
        chrome.paint()
        if chrome.appliedChoice != darkChoice {
            chrome.window?.backgroundColor = SilkwireTheme.windowNSColor
            chrome.appliedChoice = darkChoice
        }
    }
    /// The appearance is set before the first layout, so the title bar never flashes the other one.
    /// The toolbar style is applied on the next turn. Setting it while the view is joining the
    /// window collapses the room column to a zero width.
    final class Chrome: NSView {
        var appliedChoice: ThemeChoice?
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            guard let newWindow else { return }
            newWindow.titlebarAppearsTransparent = true
            newWindow.backgroundColor = SilkwireTheme.windowNSColor
            newWindow.titleVisibility = .hidden
            AppearanceFollow.shared.paint(newWindow)
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.applyToolbar() }
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            paint()
            guard let window else { return }
            window.backgroundColor = SilkwireTheme.windowNSColor
            // A live switch puts the system title back. Hide it again once this change has settled,
            // not while the view is still joining the window.
            DispatchQueue.main.async { [weak self] in self?.applyToolbar() }
        }
        func paint() { if let window { AppearanceFollow.shared.paint(window) } }
        /// Runs after the window has a size. The toolbar style can put the system title back,
        /// so the title is hidden again in the same turn.
        private func applyToolbar() {
            guard let window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.toolbarStyle = .unifiedCompact
        }
    }
}

struct InspectionImagePreview: View {
    let attachment: Attachment
    @State private var expanded = false
    var body: some View {
        Button { expanded = true } label: {
            VStack(alignment: .leading, spacing: 5) {
                PictureThumbnail(attachment: attachment, width: 640, height: 360, fill: false)
                Label("Open inspection image", systemImage: "arrow.up.left.and.arrow.down.right").font(.caption)
            }
        }.buttonStyle(.plain).accessibilityLabel("Open web inspection image").agentTestOpens(attachment.name) { expanded = true }
        .sheet(isPresented: $expanded) { FullPicture(attachment: attachment) { expanded = false } }
    }
}

struct TranscriptFrames: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) { value.merge(nextValue()) { _, new in new } }
}
// Observe this transcript's window only. Retain the logical reading anchor before
// SwiftUI reflows variable-height rows, then restore it after the new layout.
struct TranscriptResizeObserver: NSViewRepresentable {
    var resized: () -> Void
    func makeNSView(context: Context) -> NSView { let view = PassThroughView(); context.coordinator.view = view; return view }
    func updateNSView(_ view: NSView, context: Context) { context.coordinator.resized = resized }
    func makeCoordinator() -> Coordinator { Coordinator(resized) }
    class Coordinator {
        weak var view: NSView?
        var resized: () -> Void
        var observation: NSObjectProtocol?
        init(_ resized: @escaping () -> Void) {
            self.resized = resized
            observation = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let window = note.object as? NSWindow, window === self.view?.window else { return }
                self.resized()
            }
        }
        deinit { if let observation { NotificationCenter.default.removeObserver(observation) } }
    }
}
