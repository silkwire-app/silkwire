import SwiftUI

// Alexandria's views: the right-side rail tab, the library drawer (over the chats beside the
// rail, like Future and Workbench; its pages read in the same drawer) and the site-wide search
// results. One shared state object keeps the selected page and any unsaved drafts.

@MainActor final class AlexandriaState: ObservableObject {
    struct Draft: Equatable, Codable {
        var projectID: UUID?
        var title: String
        var body: String
        var section: String
        var baseRevision: Int?
    }
    enum Screen: Equatable { case home, section(LibrarySection), page(UUID), history(UUID), screenshots, screenshot(UUID), teamMemory }
    /// The display choices Alexandria used to offer (Peek, Dock, Drawer, Below; pages Full or Dock).
    /// Panels 1 removed them: Alexandria opens one way, as a drawer. A saved choice is dropped quietly.
    static let retiredDisplayKeys = ["alexandria.placement", "alexandria.mode"]
    /// The block at the top of each page's reading view ("md-<n>"), kept while Jason
    /// leaves a page and comes back.
    @Published var readingAnchor: [UUID: String] = [:]
    /// The reader rail shows the page's own headings, or the library to browse.
    enum Rail: String { case onThisPage, browse }
    @Published var rail: Rail = .onThisPage
    /// A heading chosen in "On this page"; the reader scrolls to it.
    @Published var jump: String?
    static let draftsKey = "alexandria.drafts"
    private let defaults: UserDefaults
    /// Unsaved drafts are written to this Mac's app preferences on every change,
    /// so quitting or a crash never loses an edit in progress. Saving or
    /// discarding a draft removes it.
    init(defaults: UserDefaults = SilkwireDefaults.store) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.draftsKey), let saved = try? JSONDecoder().decode([UUID: Draft].self, from: data) { drafts = saved }
        for key in Self.retiredDisplayKeys { defaults.removeObject(forKey: key) }
        PanelWidths.seed(defaults)
        #if SILKWIRE_TEST_HARNESS
        drawer = Self.initialDrawer
        #endif
    }
    #if SILKWIRE_TEST_HARNESS
    /// Render harnesses open a drawer before the window first draws.
    static var initialDrawer: Drawer?
    #endif
    enum Drawer { case alexandria, future, workbench, ariadne, folio }
    @Published private(set) var drawer: Drawer?
    var open: Bool {
        get { drawer == .alexandria }
        set { setDrawer(.alexandria, open: newValue) }
    }
    var futureOpen: Bool { drawer == .future }
    var featuresOpen: Bool { drawer == .workbench }
    var ariadneOpen: Bool { drawer == .ariadne }
    @Published private(set) var futureItem: UUID?

    /// Opening a drawer remembers the composer that had the keyboard; closing the last drawer puts
    /// the keyboard back there (all three panels, as Workbench always did). Going from one panel to
    /// another (a Workbench card link to Alexandria, Future to Alexandria) keeps the remembered
    /// composer until the drawer is dismissed, even if Workbench is reopened first.
    func setDrawer(_ next: Drawer, open: Bool) {
        guard open ? drawer != next : drawer == next else { return }
        let previous = drawer
        let destination = open ? next : nil
        if previous == nil && destination != nil { WorkbenchFocus.remember() }
        if previous == .alexandria { closeReader() }
        if next == .future || previous == .future { futureItem = nil }
        drawer = destination
        if previous != nil && destination == nil { WorkbenchFocus.restore() }
    }
    func toggleDrawer(_ next: Drawer) { setDrawer(next, open: drawer != next) }
    func showFutureItem(_ id: UUID) {
        setDrawer(.future, open: true)
        futureItem = id
    }
    /// A page (or its History, or a picture) is open in the drawer's reader; the draft and chat
    /// position stay as they were.
    @Published var reading = false
    /// True when the reader opened because a page was chosen from a list;
    /// going back then returns to that list.
    var readerOpenedForPage = false
    /// The last list (home, shelf, vault) shown, so closing the reader returns to it.
    var lastList: Screen = .home
    @Published var screen: Screen = .home
    /// A page, revision or image is owned by the main reader, never mirrored in its browser.
    func screen(for surface: AlexandriaSurface) -> Screen {
        surface == .browser && reading ? .home : screen
    }
    @Published var drafts: [UUID: Draft] = [:] {
        didSet {
            guard drafts != oldValue else { return }
            if drafts.isEmpty { defaults.removeObject(forKey: Self.draftsKey) }
            else if let data = try? JSONEncoder().encode(drafts) { defaults.set(data, forKey: Self.draftsKey) }
        }
    }
    @Published var editing: UUID?
    @Published var highlight = ""
    @Published var notice: String?
    @Published var conflict: LibraryPage?
    @Published var viewingRevision: UUID?

    func show(page: UUID, highlight: String = "") {
        self.highlight = highlight; viewingRevision = nil; notice = nil
        screen = .page(page); open = true; openReader()
    }
    /// Lists are for finding; a page reads in the drawer's reader, with its contents rail.
    func openReader() { open = true; if !reading { reading = true; readerOpenedForPage = true } }
    /// Leaves the reader; a page chosen from a list goes back to that list.
    func closeReader() {
        reading = false
        if readerOpenedForPage { switch screen { case .page, .history, .screenshot: screen = lastList; highlight = ""; notice = nil; viewingRevision = nil; default: break } }
        readerOpenedForPage = false
    }
    func go(_ next: Screen) {
        notice = nil; viewingRevision = nil
        switch next {
        case .page, .history, .screenshot: openReader()
        default:
            highlight = ""; lastList = next
            if readerOpenedForPage { reading = false; readerOpenedForPage = false }
        }
        screen = next
    }
    func startNew(in section: LibrarySection, projectID: UUID?) {
        let raw = section == .home ? LibrarySection.shared.rawValue : section.rawValue
        // focused-update-1: a second New page click (or a double click) in the same section
        // reopens the blank draft already waiting there instead of leaving it behind as an
        // orphaned "New page · Not saved yet" entry. Drafts with any text are never reused.
        let id = drafts.first { $0.value.projectID == projectID && $0.value.section == raw && $0.value.baseRevision == nil && $0.value.title.isEmpty && $0.value.body.isEmpty }?.key ?? UUID()
        if drafts[id] == nil { drafts[id] = Draft(projectID: projectID, title: "", body: "", section: raw, baseRevision: nil) }
        editing = id; highlight = ""; notice = nil; screen = .page(id); openReader()
    }
    /// Writes one field of an open draft. A write that arrives after the draft is gone (the
    /// editor's text fields hand back their text while the editor is torn down after Save)
    /// changes nothing: it never re-creates a draft under the page that was just saved, which
    /// is what left saved pages listed as "New page · Unsaved edits · Not saved yet".
    func updateDraft(_ id: UUID, _ value: Draft) {
        guard drafts[id] != nil else { return }
        drafts[id] = value
    }
    enum DraftSave: Equatable { case saved, conflict(LibraryPage), refused(String), missing }
    /// Saves one draft as its own page and clears that draft (and only that draft). An empty
    /// title is saved as "Untitled page" (numbered when the section already has one).
    func saveDraft(_ id: UUID, store: ConversationStore, projectID: UUID?, overTheirs: LibraryPage? = nil) -> DraftSave {
        guard var draft = drafts[id] else { return .missing }
        guard draft.projectID == projectID else { return .refused("This draft belongs to another Project. Open a conversation there to save it.") }
        if let overTheirs { draft.baseRevision = overTheirs.revision }
        let pages = store.libraryPages
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Alexandria.untitledTitle(in: pages, section: draft.section, excluding: id) : draft.title
        switch store.saveLibraryPage(id: id, section: draft.section, title: title, body: draft.body, baseRevision: draft.baseRevision) {
        case .saved, .unchanged:
            drafts[id] = nil
            if editing == id { editing = nil }
            conflict = nil
            return .saved
        case .conflict(let theirs): return .conflict(theirs)
        case .invalid(let message): return .refused(message)
        }
    }
    /// v2 (focused-update-2): the corrected rule runs once more even where v1 already ran.
    static let cleanedProjectsKey = "alexandria.drafts.cleaned.v2"
    /// One-time cleanup, once per Project. A draft is cleared only when it provably carries no
    /// edit of Jason's (`carriesNoEdit`), tied to its OWN saved page (same page ID). Emptiness is
    /// never proof on its own, text matching another page proves nothing, and every other draft
    /// stays exactly as it is. Nothing is rewritten. Returns the IDs cleared.
    @discardableResult func clearSavedDrafts(pages: [LibraryPage], projectID: UUID?) -> [UUID] {
        guard let projectID else { return [] }
        var done = Set(defaults.stringArray(forKey: Self.cleanedProjectsKey) ?? [])
        guard !done.contains(projectID.uuidString) else { return [] }
        let stale = drafts.filter { id, draft in
            guard draft.projectID == projectID, id != editing, let page = pages.first(where: { $0.id == id }) else { return false }
            return Self.carriesNoEdit(draft, page: page)
        }.map(\.key)
        for id in stale { drafts[id] = nil }
        done.insert(projectID.uuidString)
        defaults.set(done.sorted(), forKey: Self.cleanedProjectsKey)
        return stale
    }
    /// True only when saving this draft could change nothing Jason meant to change:
    /// 1. It is exactly its page as saved now (title, text and section): there is nothing to save.
    /// 2. It is the earlier build's close write-back. That draft was made by the editor's
    ///    fallback after Save, so it names no revision; a real edit of a saved page always
    ///    carries the revision it was opened at (`edit(_:)`). And it holds nothing but that
    ///    page's own saved title or text, or nothing.
    /// A draft opened as an edit whose text Jason cleared, or set back to an older version, is
    /// neither, so it is always kept. This build never makes a write-back (`updateDraft`).
    static func carriesNoEdit(_ draft: Draft, page: LibraryPage) -> Bool {
        if draft.title == page.title && draft.body == page.body && draft.section == page.section { return true }
        guard draft.baseRevision == nil else { return false }
        return (draft.title.isEmpty || draft.title == page.title) && (draft.body.isEmpty || draft.body == page.body)
    }
    func edit(_ page: LibraryPage, projectID: UUID?) {
        // Silkwire rewrites its briefing pages on every send, so an edit would be lost: read-only.
        guard !ProjectMemory.isBriefing(page) else { notice = Alexandria.briefingReadOnly; return }
        if drafts[page.id] == nil { drafts[page.id] = Draft(projectID: projectID, title: page.title, body: page.body, section: page.section, baseRevision: page.revision) }
        editing = page.id; highlight = ""; notice = nil
    }
    func drafts(for projectID: UUID?) -> [(UUID, Draft)] { drafts.filter { $0.value.projectID == projectID }.map { ($0.key, $0.value) } }
    /// Opens a saved link (by page ID, or by the title it was stored with). Links written
    /// before readable titles keep opening the same note, with its History.
    @discardableResult func open(link url: URL, pages: [LibraryPage]) -> Bool {
        guard Alexandria.linkedPageID(url) != nil || Alexandria.linkedTitle(url) != nil else { return false }
        if let page = Alexandria.linkedPage(url, in: pages) { show(page: page.id) }
        else if Alexandria.linkedPageID(url) != nil { notice = "That saved note is not available in this Project." }
        else { notice = "There's no page called “\(Alexandria.linkedTitle(url) ?? "")” in Alexandria yet." }
        return true
    }
}

/// Silhouette of an anvil sized for the rail and drawer header.
struct WorkbenchAnvil: Shape {
    func path(in rect: CGRect) -> Path {
        let outline: [(CGFloat, CGFloat)] = [
            (0.02, 0.13), (0.33, 0.13), (0.33, 0.04), (0.96, 0.04),
            (0.96, 0.33), (0.72, 0.33), (0.63, 0.50), (0.63, 0.69),
            (0.82, 0.78), (0.86, 0.96), (0.24, 0.96), (0.28, 0.78),
            (0.45, 0.69), (0.45, 0.47), (0.19, 0.38), (0.02, 0.19)
        ]
        var path = Path()
        path.addLines(outline.map { CGPoint(x: rect.minX + $0.0 * rect.width, y: rect.minY + $0.1 * rect.height) })
        path.closeSubpath()
        return path
    }
}

/// Future's earlier "fairy dust" (the SF Symbol `sparkles` its rail tab wore in the Dec 1 design
/// preview, 9bc9cee, before e735b9c put back the star), redrawn only to match Alexandria's mark:
/// the same three four-point stars in the same places, as outlines at Alexandria's line weight
/// in one color. Its box is the symbol's own box at the rail's 17-point size, so it sits where
/// `sparkles` would.
struct FairyDustMark: Shape {
    /// (center x, center y, half-width, half-height) in the symbol's box, traced from `sparkles`.
    static let stars: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (0.559, 0.632, 0.346, 0.295),  // the big star, lower right
        (0.261, 0.368, 0.168, 0.144),  // the middle star, left
        (0.473, 0.158, 0.106, 0.094),  // the small star, top
    ]
    /// How far in toward the center each side curves (0: straight sides).
    static let pinch: CGFloat = 0.96
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (x, y, w, h) in Self.stars {
            let c = CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
            let rx = w * rect.width, ry = h * rect.height
            let tips = [CGPoint(x: c.x, y: c.y - ry), CGPoint(x: c.x + rx, y: c.y), CGPoint(x: c.x, y: c.y + ry), CGPoint(x: c.x - rx, y: c.y)]
            path.move(to: tips[0])
            for i in 0..<4 {
                let a = tips[i], b = tips[(i + 1) % 4]
                // The control point sits between the corner of the two tips and the center.
                let corner = CGPoint(x: i % 2 == 0 ? b.x : a.x, y: i % 2 == 0 ? a.y : b.y)
                path.addQuadCurve(to: b, control: CGPoint(x: corner.x + (c.x - corner.x) * Self.pinch, y: corner.y + (c.y - corner.y) * Self.pinch))
            }
            path.closeSubpath()
        }
        return path
    }
}

/// Future's rail mark (Jason picked the fairy dust, Dec 3): outlines at Alexandria's line weight, one color.
struct FairyDustRailIcon: View {
    /// Alexandria's `building.columns` at 17 points regular draws its lines about 1.25 pt wide.
    static let lineWidth: CGFloat = 1.25
    /// `sparkles`' own box at 17 points (376 × 438 at 340 points).
    static let size = CGSize(width: 18.8, height: 21.9)
    var body: some View {
        FairyDustMark().stroke(style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round, lineJoin: .round))
            .frame(width: Self.size.width, height: Self.size.height)
            .accessibilityHidden(true)
    }
}

/// The Workbench button's mark while a card waits on Jason's decision: a small dot, no count.
struct WorkbenchWaitingDot: View {
    var body: some View {
        Circle().fill(WB.accFill).frame(width: 7, height: 7)
            .overlay(Circle().strokeBorder(SilkwireTheme.canvas, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// The tab rail on the right edge. Tabs appear only once they do something real.
/// The right rail's hover labels (Beta 16 polish): one plain line each.
enum RailHelp {
    static let alexandria = "Alexandria: notes and pages your team shares (⇧⌘L)"
    static let future = "Future: your goals and what comes next (⌥⌘F)"
    static let forge = "Forge: work cards for your project"
    static let ariadne = "Ariadne: a web browser beside your rooms (⌥⌘A)"
    static let folio = "Folio: the files in your project's folder"
    static let all = [alexandria, future, forge, ariadne, folio]
}

struct AlexandriaRail: View {
    @ObservedObject var state: AlexandriaState
    var featuresEnabled = false
    /// Cards waiting on Jason's decision (Card.needsJason). Questions polish: no count, only a
    /// small dot on the Workbench button while there is at least one.
    var workbenchYouUp = 0
    /// Ariadne, the web browser (Dec 5): Staging only for now, like Workbench.
    var browserEnabled = false
    var body: some View {
        VStack(spacing: 6) {
            Button { state.toggleDrawer(.alexandria) } label: {
                VStack(spacing: 4) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "building.columns").font(.system(size: 17))
                        if !state.drafts.isEmpty { Circle().fill(SilkwireTheme.accent).frame(width: 6, height: 6).offset(x: 5, y: -2) }
                    }
                    Text(Alexandria.name).font(.system(size: 9.5, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
                }
                .frame(width: 58, height: 54)
                .background(state.open ? SilkwireTheme.wash(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(state.open ? SilkwireTheme.accent : Color.secondary)
            .help(RailHelp.alexandria)
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .accessibilityLabel(state.open ? "Close Alexandria" : "Open Alexandria")
            Button { state.toggleDrawer(.future) } label: {
                VStack(spacing: 4) {
                    FairyDustRailIcon()
                    Text("Future").font(.system(size: 9.5, weight: .medium)).lineLimit(1)
                }
                .frame(width: 58, height: 54)
                .background(state.futureOpen ? SilkwireTheme.wash(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(state.futureOpen ? SilkwireTheme.accent : Color.secondary)
            .help(RailHelp.future)
            .keyboardShortcut("f", modifiers: [.command, .option])
            .accessibilityLabel(state.futureOpen ? "Close Future" : "Open Future")
            if featuresEnabled {
                Button { state.toggleDrawer(.workbench) } label: {
                    VStack(spacing: 4) { WorkbenchAnvil().frame(width: 19, height: 15); Text("Forge").font(.system(size: 9.5, weight: .medium)) }
                        .frame(width: 58, height: 54)
                        .background(state.featuresOpen ? SilkwireTheme.wash(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay {
                            if state.featuresOpen { RoundedRectangle(cornerRadius: 8).strokeBorder(WB.accLine) }
                        }
                        .overlay(alignment: .topTrailing) {
                            if workbenchYouUp > 0 { WorkbenchWaitingDot().offset(x: -12, y: 7) }
                        }
                }.buttonStyle(.plain).foregroundStyle(state.featuresOpen ? SilkwireTheme.accent : Color.secondary)
                    .help(RailHelp.forge)
                    .accessibilityLabel((state.featuresOpen ? "Close Forge" : "Open Forge") + (workbenchYouUp > 0 ? ", a card is waiting on your decision" : ""))
            }
            if browserEnabled {
                Button { state.toggleDrawer(.ariadne) } label: {
                    VStack(spacing: 4) {
                        AriadneRailIcon()
                        Text(Ariadne.name).font(.system(size: 9.5, weight: .medium)).lineLimit(1)
                    }
                    .frame(width: 58, height: 54)
                    .background(state.ariadneOpen ? SilkwireTheme.wash(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(state.ariadneOpen ? SilkwireTheme.accent : Color.secondary)
                .help(RailHelp.ariadne)
                .keyboardShortcut("a", modifiers: [.command, .option])
                .accessibilityLabel(state.ariadneOpen ? "Close Ariadne" : "Open Ariadne")
                Button { state.toggleDrawer(.folio) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "doc.on.doc").font(.system(size: 17))
                        Text("Folio").font(.system(size: 9.5, weight: .medium))
                    }
                    .frame(width: 58, height: 54)
                    .background(state.drawer == .folio ? SilkwireTheme.wash(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(state.drawer == .folio ? SilkwireTheme.accent : Color.secondary)
                .help(RailHelp.folio)
                .accessibilityLabel(state.drawer == .folio ? "Close Folio" : "Open Folio")
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 12).frame(width: WorkbenchLayout.railWidth)
        .background(SilkwireTheme.wash(0.02))
        // Sidebar fix 2 (Jason, Dec 4): the rail's left border runs all the way up, through the
        // title-bar strip, so the frame before the Alexandria column has no missing piece.
        .overlay(alignment: .leading) { Rectangle().fill(SilkwireTheme.line).frame(width: 1).ignoresSafeArea(.container, edges: .top) }
    }
}

/// One disclosure owner per contents list: opening a folder replaces the previous
/// one. This is view state only; browsing never changes a page or its saved folder.
struct AlexandriaFolderDisclosure: Equatable {
    private(set) var expandedFolder: String?

    func isExpanded(_ folder: String) -> Bool {
        folder.isEmpty || expandedFolder == folder
    }

    mutating func toggle(_ folder: String) {
        guard !folder.isEmpty else { return }
        expandedFolder = expandedFolder == folder ? nil : folder
    }

    mutating func reveal(pageID: UUID, in pages: [LibraryPage]) {
        let folder = Alexandria.contentsGroups(pages).first { group in
            group.pages.contains { $0.id == pageID }
        }?.folder
        expandedFolder = folder?.isEmpty == false ? folder : nil
    }

    mutating func reconcile(in pages: [LibraryPage]) {
        guard let expandedFolder else { return }
        if !Alexandria.contentsGroups(pages).contains(where: { $0.folder == expandedFolder }) {
            self.expandedFolder = nil
        }
    }
}

/// A folder is a disclosure control, never a page. Top-level pages have no
/// artificial folder; contained pages sit one clear step inside their folder.
/// Expansion comes from the list owner, never independent state in each row.
struct AlexandriaContentsGroup: View {
    let folder: String
    let pages: [LibraryPage]
    let currentID: UUID
    let expanded: Bool
    var toggle: () -> Void
    var open: (UUID) -> Void

    init(folder: String, pages: [LibraryPage], currentID: UUID, expanded: Bool = false, toggle: @escaping () -> Void = {}, open: @escaping (UUID) -> Void) {
        self.folder = folder; self.pages = pages; self.currentID = currentID
        self.expanded = expanded; self.toggle = toggle; self.open = open
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !folder.isEmpty {
                Button { toggle() } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold)).frame(width: 10, height: 14)
                        Image(systemName: expanded ? "folder.fill" : "folder")
                            .foregroundStyle(SilkwireTheme.accent).frame(width: 14)
                        Text(folder).font(.system(size: 11, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                        Spacer(minLength: 2)
                        Text("\(pages.count)").font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.top, 6)
                .help((expanded ? "Collapse folder: " : "Expand folder: ") + folder)
                .accessibilityLabel("Folder: " + folder)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityHint("Show or hide this folder's pages. Opening it closes the other folder.")
            }
            if folder.isEmpty || expanded {
                ForEach(pages) { page in
                    Button { open(page.id) } label: {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "doc.text").font(.system(size: 11)).frame(width: 14, height: 16)
                            Text(Alexandria.displayTitle(page)).font(.system(size: 12, weight: page.id == currentID ? .medium : .regular))
                                .lineLimit(3).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(page.id == currentID ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5).padding(.horizontal, 8)
                        .background(page.id == currentID ? SilkwireTheme.wash(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).padding(.leading, folder.isEmpty ? 0 : 22)
                    .id(page.id).help(page.sourcePath ?? Alexandria.displayTitle(page))
                    .accessibilityLabel("Page: " + Alexandria.displayTitle(page))
                    .accessibilityValue(page.id == currentID ? "Current page" : "")
                }
            }
        }
    }
}

/// A fresh list starts with every folder closed, including the selected page's
/// folder. Later navigation reveals only the destination folder. The caller gives
/// the whole list a Project/vault identity so disclosure cannot leak across them.
struct AlexandriaContentsList: View {
    let title: String
    let pages: [LibraryPage]
    let currentID: UUID
    var open: (UUID) -> Void
    @State private var disclosure = AlexandriaFolderDisclosure()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold, design: .serif)).padding(.horizontal, 8).padding(.bottom, 4)
                    ForEach(Alexandria.contentsGroups(pages), id: \.folder) { group in
                        AlexandriaContentsGroup(folder: group.folder, pages: group.pages, currentID: currentID,
                                                expanded: disclosure.isExpanded(group.folder),
                                                toggle: { disclosure.toggle(group.folder) }) { id in
                            open(id)
                        }
                    }
                }.padding(10)
            }
            .onAppear { proxy.scrollTo(currentID, anchor: .center) }
            .onChange(of: currentID) { _, id in disclosure.reveal(pageID: id, in: pages) }
            .onChange(of: pages) { _, updated in disclosure.reconcile(in: updated) }
        }
    }
}

/// The browser finds pages; only the explicitly hosted reader draws their contents.
enum AlexandriaSurface { case browser, reader }

/// Browse for a saved note: the Team memory shelf by month, readable titles only.
struct AlexandriaMemoryBrowse: View {
    let pages: [LibraryPage]
    let currentID: UUID
    var open: (UUID) -> Void
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    Text(Alexandria.teamMemoryShelf).font(.system(size: 13, weight: .semibold, design: .serif)).padding(.horizontal, 8).padding(.bottom, 4)
                    ForEach(Alexandria.teamMemoryMonths(pages), id: \.month) { group in
                        Text(group.month.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(1.1).foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 2)
                        ForEach(group.pages) { page in
                            Button { open(page.id) } label: {
                                Text(Alexandria.displayTitle(page)).font(.system(size: 12, weight: page.id == currentID ? .medium : .regular))
                                    .multilineTextAlignment(.leading).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                                    .foregroundStyle(page.id == currentID ? Color.primary : Color.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4).padding(.horizontal, 8)
                                    .background(page.id == currentID ? SilkwireTheme.wash(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).id(page.id)
                            .accessibilityLabel("Saved note: " + Alexandria.displayTitle(page))
                        }
                    }
                }.padding(10)
            }
            .onAppear { proxy.scrollTo(currentID, anchor: .center) }
        }
    }
}

enum AlexandriaReaderLayout {
    /// Wide enough for whole headings such as Future's numbered items (Alexandria cleanup).
    static let contentsWidth: CGFloat = 300
    static let minimumPageWidth: CGFloat = 460
    static func showsContents(availableWidth: CGFloat) -> Bool {
        availableWidth.isFinite && availableWidth >= contentsWidth + 1 + minimumPageWidth
    }
}

struct AlexandriaPanel: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var state: AlexandriaState
    /// The drawer is the one Alexandria view (Panels 1): it lists the library and reads its pages.
    var surface: AlexandriaSurface = .reader
    @State private var contentsVisible = true
    @State private var contentsPopover = false
    private var displayScreen: AlexandriaState.Screen { state.screen(for: surface) }
    @State private var confirmDiscard: UUID?
    @State private var showImport = false
    /// The Add a line field on today's team page.
    @State private var dailyLine = ""
    @AppStorage("alexandria.readerSerif", store: SilkwireDefaults.store) private var readerSerif = false
    @AppStorage("alexandria.readerSize", store: SilkwireDefaults.store) private var readerSize = 17.0
    @State private var removingVault: ImportedVaultGroup?
    @State private var vaultNotice: String?

    private var pages: [LibraryPage] { store.libraryPages }
    private var projectID: UUID? { store.conversation.projectID }
    #if SILKWIRE_TEST_HARNESS
    /// Alexandria views on screen right now (test harness only): the one-view rule is counted, not guessed.
    static var mounted: [UUID: AlexandriaSurface] = [:]
    @State private var mountID = UUID()
    #endif

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(SilkwireTheme.line).frame(height: 1)
            if surface == .browser && state.reading {
                // Keep the dock on Welcome while the sole reader owns the page/editor/image.
                ScrollView { homeView.padding(16) }
            }
            else if surface == .reader, state.reading, case .page(let id) = displayScreen, let current = pages.first(where: { $0.id == id }), state.editing != id {
                GeometryReader { geometry in
                    let fits = AlexandriaReaderLayout.showsContents(availableWidth: geometry.size.width)
                    VStack(spacing: 0) {
                        // Two separate controls: the page's own headings, and the library to browse.
                        HStack(spacing: 10) {
                            railButton("On this page", symbol: "list.bullet.indent", rail: .onThisPage, fits: fits, current: current)
                                .disabled(outline(current).isEmpty)
                            railButton("Browse", symbol: "books.vertical", rail: .browse, fits: fits, current: current)
                            Spacer()
                        }
                        .font(.caption).padding(.horizontal, 12).padding(.vertical, 8)
                        .popover(isPresented: $contentsPopover, arrowEdge: .leading) {
                            readerRail(current).frame(width: AlexandriaReaderLayout.contentsWidth, height: 520)
                        }
                        HStack(spacing: 0) {
                            if fits && contentsVisible {
                                readerRail(current)
                                Rectangle().fill(SilkwireTheme.line).frame(width: 1)
                            }
                            content.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
            else { content }
        }
        .background(SilkwireTheme.reading)
        .confirmationDialog("Discard your unsaved changes?", isPresented: Binding(get: { confirmDiscard != nil }, set: { if !$0 { confirmDiscard = nil } })) {
            Button("Discard changes", role: .destructive) { if let id = confirmDiscard { discard(id) }; confirmDiscard = nil }
            Button("Keep editing", role: .cancel) { confirmDiscard = nil }
        } message: { Text("The saved page stays as it was.") }
        .alert("Remove \(removingVault?.name ?? "vault") from Alexandria?", isPresented: Binding(get: { removingVault != nil }, set: { if !$0 { removingVault = nil } }), presenting: removingVault) { vault in
            Button("Remove \(vault.pageIDs.count) page" + (vault.pageIDs.count == 1 ? "" : "s"), role: .destructive) {
                switch store.removeImportedVault(vault.id) {
                case .success(let n): vaultNotice = "Removed \(n) page" + (n == 1 ? "" : "s") + " from \(vault.name). A backup was saved in Silkwire's Removed Pages folder, and your Obsidian vault is unchanged."
                case .failure(.message(let m)): vaultNotice = m
                }
                removingVault = nil
            }
            Button("Cancel", role: .cancel) { removingVault = nil }
        } message: { vault in
            Text("This removes the \(vault.pageIDs.count) imported page" + (vault.pageIDs.count == 1 ? "" : "s") + " from this Project's Alexandria. Your Obsidian vault and the team's own pages stay as they are, and a backup of the removed pages is saved first." + (vault.editedTitles.isEmpty ? "" : "\n\nEdited here since import (kept in the backup): " + vault.editedTitles.prefix(5).joined(separator: ", ") + (vault.editedTitles.count > 5 ? "…" : "")))
        }
        .sheet(isPresented: $showImport) { VaultImportSheet(store: store) { _ in state.go(.section(.vaults)) } }
        // Links between pages (from imported [[wiki links]]) open inside Alexandria.
        .environment(\.openURL, OpenURLAction { url in
            state.open(link: url, pages: pages) ? .handled : .systemAction
        })
        .onAppear { state.clearSavedDrafts(pages: pages, projectID: projectID) }
        .onChange(of: projectID) { _, id in state.clearSavedDrafts(pages: pages, projectID: id) }
        #if SILKWIRE_TEST_HARNESS
        .onAppear {
            Self.mounted[mountID] = surface
            if AgentTestWorkbench.recording && Self.mounted.count > 1 {
                AgentTestWorkbench.events.append("multiple Alexandria surfaces")
            }
        }
        .onDisappear { Self.mounted[mountID] = nil }
        #endif
    }

    // MARK: Header
    private var header: some View {
        HStack(spacing: 8) {
            if displayScreen != .home {
                Button { goBack() } label: { Image(systemName: "chevron.left") }.buttonStyle(.borderless).help("Back").accessibilityLabel("Back")
            }
            Image(systemName: "building.columns").foregroundStyle(SilkwireTheme.accent)
            Text(Alexandria.name).font(.system(size: 15, weight: .semibold, design: .serif)).lineLimit(1).fixedSize()
            if let crumb = breadcrumb { Text("› " + crumb).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).layoutPriority(-1) }
            Spacer(minLength: 4)
            Button { withAnimation(.easeOut(duration: 0.18)) { state.closeReader(); state.open = false } } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help("Close Alexandria · unsaved drafts are kept · Esc").accessibilityLabel("Close Alexandria")
                // On a narrow window the breadcrumb gives way first; Close always shows.
                .fixedSize().layoutPriority(1)
                .agentTestMark("alexandria.close")
        }
        .frame(minHeight: SiloLayout.headerRowHeight)
        .padding(.horizontal, 14).padding(.vertical, SiloLayout.headerVerticalPadding)
    }
    private var breadcrumb: String? {
        switch displayScreen {
        case .home: return nil
        case .section(let s): return s.fullTitle
        case .page(let id), .history(let id):
            let page = pages.first { $0.id == id }
            var title = page.map(Alexandria.displayTitle) ?? state.drafts[id].map { $0.title.isEmpty ? "New page" : $0.title } ?? "Page"
            if let page, Alexandria.isTeamMemory(page) { title = Alexandria.teamMemoryShelf + " › " + title }
            if case .history = state.screen { return title + " › History" }
            return title
        case .screenshots: return "Screenshots"
        case .screenshot: return "Screenshots › Image"
        case .teamMemory: return Alexandria.teamMemoryShelf
        }
    }
    private func goBack() {
        switch state.screen {
        case .home: break
        case .section: state.go(.home)
        case .page(let id):
            if let page = pages.first(where: { $0.id == id }), Alexandria.isTeamMemory(page) { state.go(.teamMemory); return }
            let section = pages.first { $0.id == id }?.librarySection ?? state.drafts[id].flatMap { LibrarySection(rawValue: $0.section) } ?? .home
            state.go(.section(section))
        case .history(let id): state.go(.page(id))
        case .screenshots: state.go(.home)
        case .screenshot: state.go(.screenshots)
        case .teamMemory: state.go(.home)
        }
    }

    // MARK: Full panel
    @ViewBuilder private var content: some View {
        switch state.screen {
        case .home: ScrollView { homeView.padding(16) }
        case .section(let s): ScrollView { sectionView(s).padding(16) }
        case .page(let id): pageView(id)
        case .history(let id): ScrollView { historyView(id).padding(16) }
        case .screenshots: ScrollView { ScreenshotGallery(appDirectory: store.directory, projectID: projectID) { state.go(.screenshot($0)) }.padding(16) }
        case .screenshot(let id): ScrollView { ScreenshotViewer(appDirectory: store.directory, projectID: projectID, id: id) }
        case .teamMemory: teamMemoryView
        }
    }

    private func addDailyLine() {
        switch store.addToDailyPage(dailyLine, project: projectID, author: ReplyScroll.userAuthor) {
        case .saved, .unchanged: dailyLine = ""; state.notice = nil
        case .conflict: state.notice = "Someone added a line first. Your line is still in the field; add it again."
        case .invalid(let message): state.notice = message
        }
    }
    @State private var footerDetails = false
    /// First-day tidy: one plain line, and the earlier explanation kept behind Details.
    private var notPrivateNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(Alexandria.homesFooter, systemImage: "person.3")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Details", isExpanded: $footerDetails) {
                Text(Alexandria.notPrivate).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }.font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(SilkwireTheme.tile(0.035), in: RoundedRectangle(cornerRadius: 8))
    }
    /// Homes for real people only: you, and each teammate in this Project's team. A home
    /// that already holds pages always stays, so nothing anyone wrote is hidden.
    private var visibleHomes: [LibrarySection] {
        let team = store.savedProject(projectID ?? UUID()).map(ConversationStore.liveTeam) ?? []
        return Alexandria.homes(team: team, pages: pages)
    }

    private var homeView: some View {
        VStack(alignment: .leading, spacing: 14) {
            welcome
            groupLabel("SHELVES")
            sectionRow(.shared)
            teamMemoryRow
            Button { state.go(.screenshots) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle").frame(width: 18).foregroundStyle(.secondary)
                    Text("Screenshots").font(.system(size: 13))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary)
                }.padding(.vertical, 6).padding(.horizontal, 8).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(projectID == nil).help("Screenshots sent in this project")
            groupLabel("HOMES")
            ForEach(visibleHomes) { sectionRow($0) }
            // Outside Reviews appear once a report has been filed there.
            if Alexandria.hasOutsideReviews(pages) {
                groupLabel("OUTSIDE REVIEWS")
                Text("Reports from outside agents and models, filed by kind.").font(.system(size: 11)).foregroundStyle(.secondary)
                ForEach([LibrarySection.reviewDesign, .reviewSecurity, .reviewCode]) { sectionRow($0) }
            }
            groupLabel("VAULTS")
            let vaults = Alexandria.importedVaults(pages)
            if vaults.isEmpty { Text("No vaults imported yet.").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 8) }
            ForEach(vaults) { vault in
                Button { state.go(.section(.vaults)) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "archivebox").frame(width: 18).foregroundStyle(.secondary)
                        Text(vault.name).font(.system(size: 13))
                        Spacer()
                        Text("\(vault.pageIDs.count) page" + (vault.pageIDs.count == 1 ? "" : "s")).font(.system(size: 11)).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary)
                    }.padding(.vertical, 6).padding(.horizontal, 8).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            importButton.padding(.leading, 8)
            let unsaved = state.drafts(for: projectID)
            if !unsaved.isEmpty {
                groupLabel("UNSAVED DRAFTS")
                ForEach(unsaved, id: \.0) { id, draft in
                    // A draft of a saved page is that page's unsaved edits, never a new page.
                    let saved = pages.first { $0.id == id }
                    pageRow(title: draft.title.isEmpty ? (saved.map(Alexandria.displayTitle) ?? "New page") : draft.title,
                            detail: (saved == nil ? "Not saved yet · " : "Edits not saved yet · ") + (LibrarySection(rawValue: draft.section)?.fullTitle ?? ""), draft: true) { state.editing = id; state.go(.page(id)) }
                }
            }
            notPrivateNote.padding(.top, 8)
        }
    }
    // A front door rather than a form: greeting, one clear action, recent work first.
    private var welcome: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Welcome to Alexandria").font(.system(size: 20, weight: .semibold, design: .serif))
                Spacer(minLength: 8)
                Button {
                    if let id = store.openDailyPage(project: projectID) { state.show(page: id) } else { state.notice = "Today's team page could not be opened." }
                } label: { Label("Today", systemImage: "calendar") }
                    .buttonStyle(SoftAccentButtonStyle(small: true)).disabled(store.storageError != nil || projectID == nil)
                    .help("Today's team page: a few lines worth remembering, not a work log")
                Button { state.startNew(in: .shared, projectID: projectID) } label: { Label("New page", systemImage: "plus") }
                    .buttonStyle(SoftAccentButtonStyle(small: true)).disabled(store.storageError != nil || projectID == nil)
            }
            Text(pages.isEmpty ? "No pages yet. Write one in Shared, import an Obsidian vault, or ask a teammate to start one. Screenshots you send are already collected under Screenshots." : "The team's shared library: plans, decisions and notes that stay put between conversations.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            // The front page is for pages people write: saved notes live on Team memory.
            let recent = Alexandria.recentlyEdited(pages, limit: 5)
            if !recent.isEmpty {
                groupLabel("RECENTLY EDITED")
                ForEach(Array(recent)) { page in pageRow(page) }
            }
        }.padding(.bottom, 4)
    }
    /// One Import… menu (first-day tidy); Obsidian is its first source.
    private var importButton: some View {
        Menu {
            Button("Obsidian vault…") { showImport = true }
        } label: { Label("Import…", systemImage: "square.and.arrow.down") }
            .menuStyle(.borderlessButton).fixedSize().disabled(store.storageError != nil || projectID == nil)
            .help("Bring notes into Alexandria, such as an Obsidian vault")
    }
    private func groupLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold)).tracking(1.2).foregroundStyle(.secondary).padding(.top, 6)
    }
    private var teamMemoryRow: some View {
        let count = Alexandria.savedNoteCount(pages)
        return Button { state.go(.teamMemory) } label: {
            HStack(spacing: 10) {
                Image(systemName: "brain").frame(width: 18).foregroundStyle(.secondary)
                Text(Alexandria.teamMemoryShelf).font(.system(size: 13)).foregroundStyle(count == 0 ? Color.secondary : Color.primary)
                Spacer()
                if count > 0 { Text("\(count.formatted()) note\(count == 1 ? "" : "s")").font(.system(size: 11)).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
            }.padding(.vertical, 6).padding(.horizontal, 8).contentShape(Rectangle())
        }.buttonStyle(.plain).help(Alexandria.teamMemoryBlurb)
    }
    private func sectionRow(_ section: LibrarySection) -> some View {
        let count = pages.filter { $0.librarySection == section && !Alexandria.isTeamMemory($0) }.count
        return Button { state.go(.section(section)) } label: {
            HStack(spacing: 10) {
                Image(systemName: section.symbol).frame(width: 18).foregroundStyle(.secondary)
                Text(section.title).font(.system(size: 13)).foregroundStyle(count == 0 ? Color.secondary : Color.primary)
                Spacer()
                if count > 0 { Text("\(count) page\(count == 1 ? "" : "s")").font(.system(size: 11)).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
            }.padding(.vertical, 6).padding(.horizontal, 8).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private func pageRow(_ page: LibraryPage) -> some View {
        pageRow(title: Alexandria.displayTitle(page), detail: page.sourcePath.map { "From " + $0 } ?? "\(Alexandria.shelfTitle(page)) · edited by \(MemoryNames.label(page.updatedBy)) \(page.updatedAt.formatted(.relative(presentation: .named)))", draft: state.drafts[page.id] != nil) { state.show(page: page.id) }
    }
    private func pageRow(title: String, detail: String, draft: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "doc.text").foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .medium)).lineLimit(2)
                    Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if draft { Text("Unsaved edits").font(.system(size: 10)).foregroundStyle(SilkwireTheme.accent) }
            }.padding(.vertical, 6).padding(.horizontal, 8).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func sectionView(_ section: LibrarySection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(section.fullTitle, systemImage: section.symbol).font(.system(size: 16, weight: .semibold, design: .serif))
                Spacer()
                Button { state.startNew(in: section, projectID: projectID) } label: { Label("New page", systemImage: "plus") }
                    .buttonStyle(.bordered).disabled(store.storageError != nil || projectID == nil)
            }
            Text(section.blurb).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if section.isPersonHome || section.isOutsideReview { notPrivateNote }
            if section == .vaults {
                importButton
                ForEach(Alexandria.importedVaults(pages)) { vault in
                    HStack(spacing: 8) {
                        Image(systemName: "archivebox").foregroundStyle(.secondary)
                        Text(vault.name).font(.system(size: 13, weight: .medium))
                        Text("\(vault.pageIDs.count) page" + (vault.pageIDs.count == 1 ? "" : "s")).font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        Button("Remove from Alexandria…") { removingVault = vault }.buttonStyle(.borderless).font(.system(size: 11))
                            .disabled(store.storageError != nil).help("Removes this vault's imported pages from this Project. Your Obsidian vault is not touched.")
                    }.padding(8).background(SilkwireTheme.tile(0.035), in: RoundedRectangle(cornerRadius: 8))
                }
                if let vaultNotice { Text(vaultNotice).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            let unsaved = state.drafts(for: projectID).filter { id, draft in draft.section == section.rawValue && !pages.contains { $0.id == id } }
            ForEach(unsaved, id: \.0) { id, draft in
                pageRow(title: draft.title.isEmpty ? "New page" : draft.title, detail: "Not saved yet", draft: true) { state.editing = id; state.go(.page(id)) }
            }
            let list = Alexandria.shelfPages(pages, in: section)
            if list.isEmpty && unsaved.isEmpty { emptyShelf(section) }
            if section == .shared && pages.contains(where: Alexandria.isTeamMemory) {
                Button { state.go(.teamMemory) } label: { Label("Saved team-memory notes are on the Team memory shelf", systemImage: "brain") }
                    .buttonStyle(.borderless).font(.system(size: 11.5))
            }
            ForEach(list) { page in pageRow(page) }
        }
    }

    // MARK: Team memory
    @State private var memoryFilter = ""
    @State private var briefingsOpen = false
    /// Saved notes by month, readable titles with kind, author and date; filtering is by their words.
    private var teamMemoryView: some View {
        let filter = memoryFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = pages.filter { Alexandria.isTeamMemory($0) && !ProjectMemory.isBriefing($0) }
        let months = Alexandria.teamMemoryMonths(notes).map { group in
            (group.month, filter.isEmpty ? group.pages : group.pages.filter { Alexandria.contains($0.body, filter) || Alexandria.contains(Alexandria.displayTitle($0), filter) })
        }.filter { !$0.1.isEmpty }
        let total = notes.count
        let briefings = pages.filter(ProjectMemory.isBriefing)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                Label(Alexandria.teamMemoryShelf, systemImage: "brain").font(.system(size: 16, weight: .semibold, design: .serif))
                Text(Alexandria.teamMemoryBlurb).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
                TextField("Filter \(total.formatted()) notes by their words", text: $memoryFilter).textFieldStyle(.roundedBorder).padding(.bottom, 4)
                if months.isEmpty { Text(filter.isEmpty ? Alexandria.teamMemoryEmpty : "No note mentions “\(filter)”.").font(.callout).foregroundStyle(.secondary).padding(.top, 6) }
                ForEach(months, id: \.0) { month, list in
                    groupLabel(month.uppercased() + " · \(list.count)")
                    ForEach(list) { page in memoryRow(page) }
                }
                // Silkwire's own pages: what teammates read on the way in, kept out of the counts.
                if !briefings.isEmpty {
                    DisclosureGroup(Alexandria.briefingsFoldOut, isExpanded: $briefingsOpen) {
                        Text(Alexandria.briefingsNote).font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                        ForEach(briefings) { page in memoryRow(page) }
                    }.font(.system(size: 12)).padding(.top, 12)
                }
            }.padding(16)
        }
    }
    private func memoryRow(_ page: LibraryPage) -> some View {
        let kind = ProjectMemory.isBriefing(page) ? "Briefing" : (Alexandria.memoryKind(page) ?? "Note")
        let detail = kind + " · " + MemoryNames.label(page.createdBy) + " · " + page.createdAt.formatted(date: .abbreviated, time: .omitted) + (ProjectMemory.isOutdated(page) ? " · outdated" : "")
        return pageRow(title: Alexandria.displayTitle(page), detail: detail, draft: state.drafts[page.id] != nil) { state.show(page: page.id) }
    }

    /// An empty shelf invites all three ways in: write, import, or ask a teammate.
    private func emptyShelf(_ section: LibrarySection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(section == .vaults ? "No vaults imported yet." : "Nothing on this shelf yet.").font(.callout).foregroundStyle(.secondary)
            Text(section == .vaults ? "Bring in notes from an Obsidian vault. The vault itself is only read, never changed." : "Write the first page yourself, import notes from Obsidian, or ask a teammate in the conversation to draft one here.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if section != .vaults {
                    Button { state.startNew(in: section, projectID: projectID) } label: { Label("Write a page", systemImage: "square.and.pencil") }
                        .buttonStyle(.bordered).controlSize(.small).disabled(store.storageError != nil || projectID == nil)
                }
                importButton
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(SilkwireTheme.tile(0.03), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Reader rail
    /// "On this page" and "Browse" are separate controls. Choosing the one that is showing
    /// hides the rail; on a narrow reader each opens as a popover instead.
    private func railButton(_ title: String, symbol: String, rail: AlexandriaState.Rail, fits: Bool, current: LibraryPage) -> some View {
        let effective: AlexandriaState.Rail = outline(current).isEmpty ? .browse : state.rail
        let showing = effective == rail && (fits ? contentsVisible : contentsPopover)
        return Button {
            if state.rail == rail { if fits { contentsVisible.toggle() } else { contentsPopover.toggle() } }
            else { state.rail = rail; if fits { contentsVisible = true } else { contentsPopover = true } }
        } label: { Label(title, systemImage: symbol) }
            .buttonStyle(.borderless)
            .foregroundStyle(showing ? SilkwireTheme.accent : Color.secondary)
            .accessibilityLabel(title).accessibilityValue(showing ? "Showing" : "Hidden")
            .help(rail == .onThisPage ? "Jump to a heading on this page" : "Browse the other pages on this shelf")
    }
    private func outline(_ page: LibraryPage) -> [AlexandriaHeading] {
        AlexandriaReading.outline(AlexandriaPresentation.make(page, pages: pages).body)
    }
    /// A page without headings (most saved notes) shows Browse; "On this page" waits for headings.
    @ViewBuilder private func readerRail(_ current: LibraryPage) -> some View {
        if state.rail == .onThisPage && !outline(current).isEmpty { onThisPage(current) }
        else { contentsSidebar(current) }
    }
    /// The page's own headings (Future: North Stars and each numbered item), whole, never cut off.
    private func onThisPage(_ current: LibraryPage) -> some View {
        let headings = outline(current)
        return ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                Text("On this page").font(.system(size: 13, weight: .semibold, design: .serif)).padding(.horizontal, 8).padding(.bottom, 4)
                if headings.isEmpty {
                    Text("This page has no headings.").font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 8)
                }
                ForEach(headings) { heading in
                    Button { state.jump = AlexandriaHeading.anchor(heading.id); contentsPopover = false } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if !heading.number.isEmpty { Text(heading.number).monospacedDigit().foregroundStyle(.secondary) }
                            if let checked = heading.checked { TaskBox(checked: checked, size: 11) }
                            Text(heading.text).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: heading.level <= 2 ? 12.5 : 12, weight: heading.level == 1 ? .semibold : .regular))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4).padding(.horizontal, 8).padding(.leading, CGFloat(max(0, heading.level - 2)) * 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Heading: " + (heading.number.isEmpty ? "" : heading.number + " ") + heading.text)
                }
            }.padding(10)
        }
        .frame(width: AlexandriaReaderLayout.contentsWidth)
        .background(SilkwireTheme.wash(0.02))
    }

    // MARK: Contents sidebar
    /// The open page's shelf (or vault, grouped by folder), so another page is one click away.
    @ViewBuilder private func contentsSidebar(_ current: LibraryPage) -> some View {
        if Alexandria.isTeamMemory(current) {
            AlexandriaMemoryBrowse(pages: pages, currentID: current.id) { id in state.go(.page(id)); contentsPopover = false }
                .id("\(projectID?.uuidString ?? "")/team-memory")
                .frame(width: AlexandriaReaderLayout.contentsWidth)
                .background(SilkwireTheme.wash(0.02))
        } else { shelfContents(current) }
    }
    private func shelfContents(_ current: LibraryPage) -> some View {
        let key = Alexandria.vaultKey(of: current)
        let siblings = key != nil ? pages.filter { Alexandria.vaultKey(of: $0) == key } : Alexandria.shelfPages(pages, in: current.librarySection)
        let title = key != nil ? Alexandria.vaultName(of: current) : current.librarySection.fullTitle
        return AlexandriaContentsList(title: title, pages: siblings, currentID: current.id) { id in
            state.go(.page(id)); contentsPopover = false
        }
        // Reset the single open-folder choice when entering another Project or vault/shelf.
        .id("\(projectID?.uuidString ?? "")/\(key ?? current.librarySection.rawValue)")
        .frame(width: AlexandriaReaderLayout.contentsWidth)
        .background(SilkwireTheme.wash(0.02))
    }

    // MARK: Page
    @ViewBuilder private func pageView(_ id: UUID) -> some View {
        if state.editing == id, state.drafts[id] != nil { editor(id) }
        else if let page = pages.first(where: { $0.id == id }) { reader(page).frame(maxWidth: .infinity) }
        else if state.drafts[id] != nil { editor(id) }
        else { VStack(spacing: 10) { Text("This page isn't in this Project's library.").foregroundStyle(.secondary); Button("Library home") { state.go(.home) } }.frame(maxWidth: .infinity, maxHeight: .infinity) }
    }

    private func reader(_ page: LibraryPage) -> some View {
        let query = state.highlight.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = Alexandria.displayTitle(page)
        let shown = AlexandriaPresentation.make(page, pages: pages)
        let highlighting = !query.isEmpty && Alexandria.contains(shown.body, query)
        let size = state.reading ? readerSize : 14.5
        // One column at a comfortable measure: a wider window adds room around the text, not longer lines.
        let column = DocumentTypography.measure(size) + 32
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(title).customAttribute(PageSpan(title))
                        .font(.system(size: state.reading ? 28 : 20, weight: .semibold, design: .serif)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if ProjectMemory.isRecord(page) {
                        Text([Alexandria.teamMemoryShelf, Alexandria.memoryKind(page), MemoryNames.label(page.createdBy), page.createdAt.formatted(date: .abbreviated, time: .shortened), page.revision > 1 ? "version \(page.revision)" : nil].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    } else {
                        Text("\(Alexandria.shelfTitle(page)) · edited by \(MemoryNames.label(page.updatedBy)), \(page.updatedAt.formatted(date: .abbreviated, time: .shortened)) · version \(page.revision)").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if let statement = ProjectMemory.statementLabel(page) { Text(statement).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                    if ProjectMemory.isOutdated(page) { Label("Superseded or outdated · history only", systemImage: "clock.arrow.circlepath").font(.callout.weight(.semibold)) }
                    if DailyPage.isDaily(page) && page.title == DailyPage.title(Date()) {
                        HStack(spacing: 8) {
                            TextField("Add a line worth remembering today", text: $dailyLine).textFieldStyle(.roundedBorder).onSubmit { addDailyLine() }
                            Button("Add line") { addDailyLine() }
                                .disabled(store.storageError != nil || dailyLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        Text("One short line, \(DailyPage.lineLimit) characters at most, up to \(DailyPage.maxLines) a day. Teammates in group conversations can add lines too.")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    HStack {
                        if let id = page.corrects, pages.contains(where: { $0.id == id }) { Button("View original") { state.show(page: id) } }
                        if let id = page.supersededBy, pages.contains(where: { $0.id == id }) { Button("View correction") { state.show(page: id) } }
                    }
                    if let source = page.sourcePath { Label("Imported from " + source, systemImage: "archivebox").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2) }
                    HStack(spacing: 8) {
                        Button { state.edit(page, projectID: projectID) } label: { Label(state.drafts[page.id] == nil ? "Edit" : "Continue editing", systemImage: "pencil") }.buttonStyle(.bordered).disabled(store.storageError != nil || ProjectMemory.isBriefing(page))
                            .help(ProjectMemory.isBriefing(page) ? Alexandria.briefingReadOnly : "Edit this page")
                        Button { state.go(.history(page.id)) } label: { Label("History", systemImage: "clock.arrow.circlepath") }.buttonStyle(.bordered).disabled(page.history.isEmpty)
                        // memory-part1: the Project's ONE decisions page, followed by ID.
                        if let projectID, DecisionsPage.isEligible(page) {
                            if store.projects.first(where: { $0.id == projectID })?.decisionsPageID == page.id {
                                Label("Decisions page", systemImage: "checkmark.seal").font(.system(size: 11)).foregroundStyle(.secondary)
                                    .help("Teammates get this page's entries that match each message, in full.")
                            } else {
                                Button {
                                    state.notice = store.designateDecisionsPage(page.id, project: projectID) ? "Teammates now get this page's matching entries with each message." : "That page could not be made the decisions page. Nothing changed."
                                } label: { Label("Use as decisions page", systemImage: "checkmark.seal") }.buttonStyle(.bordered).disabled(store.storageError != nil)
                                    .help("Make this the Project's decisions page: teammates get its entries that match each message, in full.")
                            }
                        }
                        if state.reading {
                            Menu {
                                Picker("Reading font", selection: $readerSerif) { Text("Default").tag(false); Text("Serif").tag(true) }.pickerStyle(.inline)
                                Divider()
                                Button("Larger text") { readerSize = min(readerSize + 1, 24) }.disabled(readerSize >= 24)
                                Button("Smaller text") { readerSize = max(readerSize - 1, 13) }.disabled(readerSize <= 13)
                                Button("Default size") { readerSize = 17 }.disabled(readerSize == 17)
                            } label: { Image(systemName: "textformat.size") }
                                .menuStyle(.borderlessButton).fixedSize().help("Reading font and text size").accessibilityLabel("Reading font and text size")
                        }
                        Spacer()
                    }
                    if let notice = state.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                    if highlighting {
                        HStack {
                            Image(systemName: "text.magnifyingglass")
                            Text("Matches for “\(query)” are highlighted.")
                            Spacer()
                            Button("Show formatted") { state.highlight = "" }.buttonStyle(.borderless)
                        }.font(.system(size: 11)).foregroundStyle(.secondary).padding(8).background(SilkwireTheme.tile(0.04), in: RoundedRectangle(cornerRadius: 7))
                        HighlightedLines(text: shown.body, query: query)
                    } else if shown.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && shown.details.isEmpty {
                        Text("This page is empty.").foregroundStyle(.tertiary)
                    } else {
                        // Full-size reading gets bigger type and more air between lines.
                        MessageMarkdown(source: shown.body, libraryLinks: true, bodySize: size, serif: state.reading && readerSerif, extraDetails: shown.details, pageSelection: true).equatable()
                            .font(state.reading && readerSerif ? .system(size: readerSize, design: .serif) : SilkwireReadingType.body(size)).lineSpacing(state.reading ? 6 : 3)
                    }
                }
                .pageSelection(page.id)
                .padding(16).frame(maxWidth: column, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            // The block at the top is the reading position: kept per page, so Full ⇄ Dock
            // (a different place in the window) opens at the same spot.
            .scrollPosition(id: Binding(get: { state.readingAnchor[page.id] }, set: { if let value = $0 { state.readingAnchor[page.id] = value } }), anchor: .top)
            .onAppear {
                if !query.isEmpty { scrollToMatch(shown.body, query: query, proxy: proxy) }
                else if let anchor = state.readingAnchor[page.id] { restore(anchor, proxy: proxy) }
            }
            .onChange(of: state.highlight) { _, _ in scrollToMatch(shown.body, query: state.highlight, proxy: proxy) }
            .onChange(of: state.jump) { _, target in
                guard let target else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(target, anchor: .top) }
                state.readingAnchor[page.id] = target; state.jump = nil
            }
        }
    }
    private func restore(_ anchor: String, proxy: ScrollViewProxy) {
        // Twice: once laid out, and again after lazy text measurement settles.
        Task { @MainActor in
            for delay in [40, 160] { try? await Task.sleep(for: .milliseconds(delay)); proxy.scrollTo(anchor, anchor: .top) }
        }
    }
    private func scrollToMatch(_ text: String, query: String, proxy: ScrollViewProxy) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let line = text.components(separatedBy: "\n").firstIndex(where: { Alexandria.contains($0, q) }) else { return }
        Task { @MainActor in try? await Task.sleep(for: .milliseconds(120)); withAnimation { proxy.scrollTo("hl-\(line)", anchor: .center) } }
    }

    private func draftBinding(_ id: UUID) -> Binding<AlexandriaState.Draft> {
        Binding(get: { state.drafts[id] ?? AlexandriaState.Draft(projectID: projectID, title: "", body: "", section: LibrarySection.shared.rawValue, baseRevision: nil) },
                set: { state.updateDraft(id, $0) })
    }
    private func editor(_ id: UUID) -> some View {
        let draft = draftBinding(id)
        let existing = pages.first { $0.id == id }
        return VStack(alignment: .leading, spacing: 10) {
            TextField("Page title", text: draft.title).textFieldStyle(.plain).font(.system(size: 18, weight: .semibold, design: .serif))
            Picker("Section", selection: draft.section) {
                ForEach(LibrarySection.allCases.filter { $0 != .home }) { Text($0.fullTitle).tag($0.rawValue) }
            }.fixedSize()
            if let conflict = state.conflict, conflict.id == id { conflictBanner(id, conflict) }
            if let notice = state.notice { Text(notice).font(.caption).foregroundStyle(.orange) }
            TextEditor(text: draft.body)
                .font(.system(size: 13, design: .monospaced)).scrollContentBackground(.hidden)
                .padding(6).background(SilkwireTheme.tile(0.03), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SilkwireTheme.line))
                .frame(minHeight: 220, maxHeight: .infinity)
            Text("Markdown welcome. Each save keeps the previous version in History (the latest 50). " + Alexandria.notMemory).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let existing { Text("Editing version \(draft.wrappedValue.baseRevision ?? existing.revision)").font(.system(size: 10.5)).foregroundStyle(.tertiary) }
                Spacer()
                Button("Cancel") { cancel(id) }.keyboardShortcut(.cancelAction)
                Button("Save") { save(id) }.buttonStyle(.borderedProminent).filledControl().keyboardShortcut("s", modifiers: .command)
                    .disabled(store.storageError != nil)
                    .help(draft.wrappedValue.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Saves as “Untitled page”. You can rename it any time." : "Save this page")
            }
        }.padding(16)
    }
    private func conflictBanner(_ id: UUID, _ theirs: LibraryPage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("\(MemoryNames.label(theirs.updatedBy)) saved this page at \(theirs.updatedAt.formatted(date: .omitted, time: .shortened)) while you were editing. Nothing was overwritten, and your edits are still here.", systemImage: "exclamationmark.triangle")
                .font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Save mine as a copy") { saveCopy(id) }
                Button("Save mine anyway") { save(id, overTheirs: true) }.help("Their version stays in History")
            }.buttonStyle(.bordered).font(.system(size: 11))
        }.padding(10).background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func save(_ id: UUID, overTheirs: Bool = false) {
        // Overwrite only the version shown in the warning. If yet another save
        // arrived while the warning was open, the engine refuses and warns again.
        var shown: LibraryPage?
        if overTheirs { guard let conflict = state.conflict, conflict.id == id else { return }; shown = conflict }
        switch state.saveDraft(id, store: store, projectID: projectID, overTheirs: shown) {
        case .saved: state.notice = "Saved."; state.screen = .page(id)
        case .conflict(let theirs): state.conflict = theirs; state.notice = nil
        case .refused(let message): state.notice = message
        case .missing: break
        }
    }
    private func saveCopy(_ id: UUID) {
        guard let draft = state.drafts[id], draft.projectID == projectID else { return }
        let copy = UUID()
        let title = String(draft.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Alexandria.titleLimit - 16)) + " (your copy)"
        switch store.saveLibraryPage(id: copy, section: draft.section, title: title, body: draft.body, baseRevision: nil) {
        case .saved:
            state.drafts[id] = nil; state.editing = nil; state.conflict = nil
            state.show(page: copy); state.notice = "Saved as a separate page."
        case .conflict, .unchanged: break
        case .invalid(let message): state.notice = message
        }
    }
    private func cancel(_ id: UUID) {
        guard let draft = state.drafts[id] else { state.editing = nil; return }
        let page = pages.first { $0.id == id }
        let changed = page.map { draft.title != $0.title || draft.body != $0.body || draft.section != $0.section } ?? (!draft.title.isEmpty || !draft.body.isEmpty)
        if changed { confirmDiscard = id } else { discard(id) }
    }
    private func discard(_ id: UUID) {
        let existed = pages.contains { $0.id == id }
        let section = state.drafts[id].flatMap { LibrarySection(rawValue: $0.section) } ?? .home
        state.drafts[id] = nil; state.editing = nil; state.conflict = nil; state.notice = nil
        if !existed { state.go(.section(section)) }
    }

    // MARK: History
    private func historyView(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let page = pages.first(where: { $0.id == id }) {
                Text("The latest \(Alexandria.historyLimit) earlier versions are kept here; older ones drop off. Restoring saves the old text as a new version, so the current text stays in History too.").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                historyRow(title: "Version \(page.revision) · current", detail: "\(MemoryNames.label(page.updatedBy)) · \(page.updatedAt.formatted(date: .abbreviated, time: .shortened))", selected: state.viewingRevision == nil) { state.viewingRevision = nil }
                ForEach(page.history.reversed()) { old in
                    historyRow(title: "Version \(old.revision)" + (old.title == page.title ? "" : " · “\(old.title)”"), detail: "\(MemoryNames.label(old.author)) · \(old.savedAt.formatted(date: .abbreviated, time: .shortened))", selected: state.viewingRevision == old.id) { state.viewingRevision = old.id }
                }
                Rectangle().fill(SilkwireTheme.line).frame(height: 1).padding(.vertical, 4)
                if let rid = state.viewingRevision, let old = page.history.first(where: { $0.id == rid }) {
                    HStack {
                        Text("Version \(old.revision)").font(.headline)
                        Spacer()
                        Button("Restore this version") {
                            switch store.restoreLibraryRevision(pageID: page.id, revisionID: rid) {
                            case .saved: state.notice = "Restored version \(old.revision) as version \(page.revision + 1)."; state.viewingRevision = nil; state.screen = .page(page.id)
                            case .unchanged: state.notice = "That version matches the current page."
                            case .conflict: state.notice = "The page changed just now. Try again."
                            case .invalid(let message): state.notice = message
                            }
                        }.buttonStyle(.bordered).disabled(store.storageError != nil)
                    }
                    MessageMarkdown(source: old.body).equatable()
                } else {
                    let shown = AlexandriaPresentation.make(page, pages: pages)
                    MessageMarkdown(source: shown.body, libraryLinks: true, extraDetails: shown.details).equatable()
                }
                if let notice = state.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            } else { Text("This page isn't in this Project's library.").foregroundStyle(.secondary) }
        }
    }
    private func historyRow(title: String, detail: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle").font(.system(size: 10)).foregroundStyle(selected ? SilkwireTheme.accent : Color.secondary)
                Text(title).font(.system(size: 12, weight: selected ? .semibold : .regular))
                Spacer()
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }.padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// Plain text with every match highlighted; each line is a scroll target ("hl-N").
struct HighlightedLines: View {
    let text: String
    let query: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { index, line in
                Text(Self.highlighted(line, query)).customAttribute(PageSpan(line)).font(.system(size: 13)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).id("hl-\(index)")
            }
        }
    }
    static func highlighted(_ line: String, _ query: String) -> AttributedString {
        var value = AttributedString(line)
        for range in SearchHit.ranges(line, query) {
            guard let swiftRange = Range(range, in: line),
                  let lower = AttributedString.Index(swiftRange.lowerBound, within: value),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: value) else { continue }
            value[lower..<upper].backgroundColor = Color.yellow.opacity(0.45)
        }
        return value
    }
}

/// Site-wide search results, shown under the search bar.
struct SiteSearchResults: View {
    let query: String
    let currentMatches: Int
    let conversations: [ConversationSearchHit]
    /// Formats the date beside each room result (day-dividers-1).
    var clock: TranscriptClock = .system
    let pages: [LibraryHit]
    let cards: [FeatureItem]
    let searchesWorkbench: Bool
    var pick: (String) -> Void
    var openCurrent: () -> Void
    var openConversation: (ConversationSearchHit) -> Void
    var openPage: (LibraryHit) -> Void
    var openCard: (FeatureItem) -> Void
    var close: () -> Void
    static let examples = ["Pass button", "chime", "Outside Reviews", "memory"]
    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if trimmed.isEmpty {
                        group("TRY")
                        ForEach(Self.examples, id: \.self) { example in row("magnifyingglass", example, nil) { pick(example) } }
                    } else {
                        if !cards.isEmpty {
                            group("FORGE")
                            ForEach(cards) { card in
                                row("rectangle.on.rectangle", card.title, cards.count > 1 ? card.description : nil) { openCard(card) }
                            }
                        }
                        if currentMatches > 0 {
                            group("IN THIS CONVERSATION")
                            row("text.magnifyingglass", "\(currentMatches) match\(currentMatches == 1 ? "" : "es") here", "Step through them with the arrows", action: openCurrent)
                        }
                        if !conversations.isEmpty {
                            group("ROOMS")
                            ForEach(conversations) { hit in
                                row("bubble.left", (hit.archived ? "Archived · " : "") + hit.title, hit.excerpt, trailing: hit.matches > 0 ? "\(hit.matches)" : nil, date: hit.date) { openConversation(hit) }
                            }
                        }
                        if !pages.isEmpty {
                            group("ALEXANDRIA")
                            ForEach(pages) { hit in row(hit.shelf == Alexandria.teamMemoryShelf ? "brain" : "doc.text", hit.title, (hit.shelf.isEmpty ? hit.section.fullTitle : hit.shelf) + (hit.excerpt.isEmpty ? "" : " · " + hit.excerpt)) { openPage(hit) } }
                        }
                        if currentMatches == 0 && conversations.isEmpty && pages.isEmpty && cards.isEmpty {
                            Text("No matches for “\(trimmed)”.").font(.callout).foregroundStyle(.secondary).padding(10)
                        }
                    }
                }.padding(8)
            }
            Rectangle().fill(SilkwireTheme.line).frame(height: 1)
            HStack {
                Text(searchesWorkbench ? "Searches rooms, this Project’s Alexandria, and exact Forge card titles." : "Searches every conversation and this Project's Alexandria. Files come later.").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Button("Close", action: close).buttonStyle(.borderless).font(.system(size: 10.5))
            }.padding(.horizontal, 10).padding(.vertical, 7)
        }
        .frame(width: 440).frame(maxHeight: 420)
        .background(SilkwireTheme.canvas, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(SilkwireTheme.line))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
    }
    private func group(_ text: String) -> some View {
        Text(text).font(.system(size: 9.5, weight: .semibold)).tracking(1.2).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
    }
    private func row(_ symbol: String, _ title: String, _ detail: String?, trailing: String? = nil, date: Date? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 16).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        // When the excerpted message was said: "Yesterday, 11:50 PM" (day-dividers-1).
                        if let date { Text(TranscriptTime.dated(date, clock)).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
                            .help(TranscriptTime.full(date, clock)).accessibilityLabel(TranscriptTime.full(date, clock)) }
                    }
                    if let detail, !detail.isEmpty { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2) }
                }
                Spacer(minLength: 0)
                if let trailing { Text(trailing).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.tertiary) }
            }.padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// What the reader shows of a page. Many notes open with a heading that repeats the
/// page's own title; the reader already shows the title, so that first heading is
/// hidden. Presentation only: the stored page is never changed.
enum AlexandriaReading {
    static func displayBody(_ body: String, title: String) -> String {
        let wanted = title.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return body }
        var lines = body.components(separatedBy: "\n")
        // Share the reader's conservative metadata recognition. An ordinary quote
        // is content, so a heading after it must not be mistaken for a repeated title.
        let details = DocumentDetails.split(body)
        var index = details.fields.isEmpty ? 0 : lines.count - details.body.components(separatedBy: "\n").count
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.isEmpty { index += 1; continue }
            for marker in ["# ", "## "] where line.hasPrefix(marker) {
                if line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces).lowercased() == wanted {
                    lines.remove(at: index)
                    return lines.joined(separator: "\n")
                }
            }
            return body
        }
        return body
    }
}
