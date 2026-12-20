import Foundation

// Alexandria: the team's shared library. Pages are Markdown, saved inside the
// Project with a full revision history. Sections are organizational homes,
// never private: everyone on the team can read and edit every page.

/// Keep the original string keys on disk. Guest homes use the stable seat ID,
/// so a rename or a removed account never strands a page.
struct LibrarySection: RawRepresentable, Hashable, Codable, Identifiable {
    let rawValue: String
    private init(_ key: String) { rawValue = key }
    static let home = LibrarySection("home")
    static let shared = LibrarySection("shared")
    static let jason = LibrarySection("jason")
    static let eve = LibrarySection("eve")
    static let claude = LibrarySection("claude")
    static let codex = LibrarySection("codex")
    static let grok = LibrarySection("grok")
    static let reviewDesign = LibrarySection("reviewDesign")
    static let reviewSecurity = LibrarySection("reviewSecurity")
    static let reviewCode = LibrarySection("reviewCode")
    static let vaults = LibrarySection("vaults")

    fileprivate static let builtIns: [Self] = [.home, .shared, .jason, .eve, .claude, .codex, .grok, .reviewDesign, .reviewSecurity, .reviewCode, .vaults]

    /// The editor offers the same Homes as the library. Decoding remains independent
    /// of the currently open library, including when a teammate has been removed.
    @MainActor static var allCases: [Self] {
        let library = Alexandria.activeLibrary
        let team = library?.activeProject.map(ConversationStore.liveTeam) ?? []
        let homes = Alexandria.homes(team: team, pages: library?.libraryPages ?? [])
        return [.home, .shared] + homes + [.reviewDesign, .reviewSecurity, .reviewCode, .vaults]
    }

    init?(rawValue key: String) {
        guard Self.builtIns.contains(where: { $0.rawValue == key })
            || (GuestSeat.owns(key) && key.split(separator: "-", maxSplits: 1).last.flatMap { UUID(uuidString: String($0)) } != nil)
        else { return nil }
        rawValue = key
    }
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: return "Home"
        case .shared: return "Shared"
        case .jason: return "You"
        case .eve: return names["eve"] ?? "OpenClaw"
        case .claude: return names["claude"] ?? "Claude"
        case .codex: return names["codex"] ?? "Codex"
        case .grok: return names["grok"] ?? "Grok"
        case .reviewDesign: return "Design"
        case .reviewSecurity: return "Security"
        case .reviewCode: return "Code"
        case .vaults: return "Vaults"
        default: return names[rawValue] ?? "Former teammate"
        }
    }
    /// Section name with its group, for result lists and breadcrumbs.
    var fullTitle: String { isOutsideReview ? "Outside Reviews › " + title : title }
    var isPersonHome: Bool { [.jason, .eve, .claude, .codex, .grok].contains(self) || GuestSeat.owns(rawValue) }
    var isOutsideReview: Bool { [.reviewDesign, .reviewSecurity, .reviewCode].contains(self) }
    var symbol: String {
        switch self {
        case .home: return "house"
        case .shared: return "square.stack"
        case .reviewDesign: return "paintbrush"
        case .reviewSecurity: return "lock.shield"
        case .reviewCode: return "chevron.left.forwardslash.chevron.right"
        case .vaults: return "archivebox"
        default: return "person"
        }
    }
    var blurb: String {
        switch self {
        case .home: return "Start here."
        case .shared: return "Pages the whole team owns together: plans, decisions, how-tos."
        case .jason: return "Your home shelf: where you keep your notes and drafts. It is an organizational home, not a private one. Everyone can read and edit it."
        case .reviewDesign: return "Design reports from outside reviewers (other agents and models), kept as they were received."
        case .reviewSecurity: return "Security reports from outside reviewers (other agents and models), kept as they were received."
        case .reviewCode: return "Code reports from outside reviewers (other agents and models), kept as they were received."
        case .vaults: return "Notes imported from Obsidian vaults. The originals are only read, never changed; importing again brings in newer versions without overwriting edits made here."
        default: return "\(title)'s home shelf: where \(title) keeps their notes and drafts. It is an organizational home, not a private one. Everyone can read and edit it."
        }
    }
}

struct LibraryRevision: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var body: String
    var section: String
    var author: String
    var savedAt: Date
    var revision: Int
    var briefingStamp: Data? = nil
}

struct LibraryPage: Codable, Identifiable, Equatable {
    var id = UUID()
    var section: String
    var title: String
    var body: String
    var createdBy: String
    var createdAt: Date
    var updatedBy: String
    var updatedAt: Date
    /// Increments on every save; used to refuse silent overwrites.
    var revision: Int
    var briefingStamp: Data? = nil
    /// Earlier versions, oldest first. The current text is not repeated here.
    var history: [LibraryRevision]
    /// Imported pages: where the note came from (vault name/relative path), the
    /// revision the import wrote, and the source file's modification date.
    var sourcePath: String? = nil
    var sourceVault: String? = nil
    var importedRevision: Int? = nil
    var sourceModified: Date? = nil
    /// Explicit saved-memory relationships, independent of editable page prose/titles.
    var supersededBy: UUID? = nil
    var corrects: UUID? = nil
    var memoryClaim: MemoryClaim? = nil
    var librarySection: LibrarySection { LibrarySection(rawValue: section) ?? .shared }
}

enum LibrarySaveResult: Equatable {
    case saved(LibraryPage)
    case unchanged
    /// Someone else saved first. Nothing was written; the editor's text is kept.
    case conflict(LibraryPage)
    case invalid(String)
}

struct LibraryHit: Identifiable, Equatable {
    var pageID: UUID
    var title: String
    var section: LibrarySection
    var excerpt: String
    var titleMatch: Bool
    /// The shelf a reader sees it on ("Team memory" for saved notes).
    var shelf: String = ""
    var id: UUID { pageID }
}

struct ConversationSearchHit: Identifiable, Equatable {
    var conversationID: UUID
    var title: String
    var archived: Bool
    var matches: Int
    var excerpt: String
    /// The message the excerpt comes from, and when it was said (day-dividers-1): the result shows
    /// the date and opens that message. Nil for a title match or a message with no stored time.
    var messageID: UUID? = nil
    var date: Date? = nil
    var id: UUID { conversationID }
}

enum Alexandria {
    static let name = "Alexandria"
    static let linkScheme = "alexandria"
    /// A link to another Alexandria page by title, e.g. from an Obsidian [[wiki link]].
    static func pageLink(_ title: String) -> String {
        var parts = URLComponents(); parts.scheme = linkScheme; parts.host = "page"; parts.queryItems = [URLQueryItem(name: "title", value: title)]
        return parts.url?.absoluteString ?? ""
    }
    static func pageLink(id: UUID) -> String { "alexandria://page?id=" + id.uuidString }
    static func linkedPageID(_ url: URL) -> UUID? {
        guard url.scheme == linkScheme, url.host == "page" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value.flatMap(UUID.init(uuidString:))
    }
    static func linkedTitle(_ url: URL) -> String? {
        guard url.scheme == linkScheme, url.host == "page" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "title" }?.value
    }
    /// Finds the page a link names: exact title first, then an imported note's file name.
    static func page(titled target: String, in pages: [LibraryPage]) -> LibraryPage? {
        let name = (target as NSString).lastPathComponent
        return pages.first { $0.title.caseInsensitiveCompare(name) == .orderedSame }
            ?? pages.first { ($0.sourcePath as NSString?)?.lastPathComponent.caseInsensitiveCompare(name + ".md") == .orderedSame }
    }
    static let historyLimit = 50
    static let titleLimit = 120
    static let bodyLimit = 200_000
    static let notPrivate = "Sections are organizational homes, not private spaces. You and your teammates can all read and edit every page, and earlier versions (the latest 50) are kept in History."
    static let notMemory = "Saving a page keeps it in the library. It does not add it to team memory."
    // First-day tidy (Nov 27).
    static let homesFooter = "Homes organize pages; they aren't private. Teammate access depends on the permissions you grant."
    static let teamMemoryEmpty = "Notes you and your teammates choose to remember will appear here."
    static let briefingsFoldOut = "Teammate briefings — what your teammates read on the way in"
    static let briefingsNote = "Silkwire writes these from your saved notes and rewrites them every time a message is sent. They aren't saved notes, and they can't be edited here (an edit would be replaced on the next message). To change what they say, edit, correct or forget the notes they list."
    static let briefingReadOnly = "Silkwire rewrites this briefing every time a message is sent, so it can't be edited here. Change the saved notes it lists instead."
    /// Real saved notes only: the two Silkwire-written briefing pages never count.
    static func savedNoteCount(_ pages: [LibraryPage]) -> Int { pages.filter { isTeamMemory($0) && !ProjectMemory.isBriefing($0) }.count }
    static func hasOutsideReviews(_ pages: [LibraryPage]) -> Bool { pages.contains { $0.librarySection.isOutsideReview } }
    /// Like the display names, Home choices follow the open library. Keep a weak
    /// reference so switching rooms or editing membership never leaves a cached roster.
    @MainActor static weak var activeLibrary: ConversationStore?

    /// A guest gets a Home through room membership, without becoming a project host.
    @MainActor static func homes(team: [String], pages: [LibraryPage]) -> [LibrarySection] {
        let saved = pages.filter { !isTeamMemory($0) }.map(\.section)
        var keys = team + saved
        if let library = activeLibrary, let project = library.activeProject,
           ConversationStore.liveTeam(project) == team {
            keys += library.homeGuests(project)
        }
        let guests = keys.filter(GuestSeat.owns).compactMap(LibrarySection.init(rawValue:))
        var seen: Set<LibrarySection> = []
        return (LibrarySection.builtIns + guests).filter { home in
            home.isPersonHome && (home == .jason || keys.contains(home.rawValue)) && seen.insert(home).inserted
        }
    }

    static func save(_ pages: inout [LibraryPage], id: UUID, section: String, title: String, body: String, author: String, baseRevision: Int?, now: Date = Date()) -> LibrarySaveResult {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return .invalid("Give the page a title first.") }
        guard cleanTitle.utf16.count <= titleLimit else { return .invalid("That title is too long (\(titleLimit) characters at most).") }
        guard body.utf16.count <= bodyLimit else { return .invalid("That page is too long to save (\(bodyLimit / 1000)k characters at most).") }
        guard let target = LibrarySection(rawValue: section), target != .home else { return .invalid("Choose a section for this page.") }
        if let i = pages.firstIndex(where: { $0.id == id }) {
            var page = pages[i]
            guard baseRevision == page.revision else { return .conflict(page) }
            if page.title == cleanTitle && page.body == body && page.section == target.rawValue { return .unchanged }
            page.history.append(LibraryRevision(title: page.title, body: page.body, section: page.section, author: page.updatedBy, savedAt: page.updatedAt, revision: page.revision, briefingStamp: page.briefingStamp))
            page.briefingStamp = nil
            if ProjectMemory.briefingTitle(page.title, section: page.section) || ProjectMemory.briefingTitle(cleanTitle, section: target.rawValue) {
                // Keep the newest generated versions and every unproven edit, in original order.
                var generated = 0
                page.history = page.history.reversed().filter { old in
                    guard ProjectMemory.generated(old, pageID: id) else { return true }
                    generated += 1
                    return generated <= ProjectMemory.generatedHistoryLimit
                }.reversed()
            } else if page.history.count > historyLimit { page.history.removeFirst(page.history.count - historyLimit) }
            page.title = cleanTitle; page.body = body; page.section = target.rawValue
            page.updatedBy = author; page.updatedAt = now; page.revision += 1
            pages[i] = page
            return .saved(page)
        }
        guard baseRevision == nil else { return .invalid("This page is no longer in the library. Copy your text before closing.") }
        let page = LibraryPage(id: id, section: target.rawValue, title: cleanTitle, body: body, createdBy: author, createdAt: now, updatedBy: author, updatedAt: now, revision: 1, history: [])
        pages.append(page)
        return .saved(page)
    }

    static let untitled = "Untitled page"
    /// The title an untitled save gets: "Untitled page", or the next free "Untitled page N"
    /// in that section, so two untitled saves never share a title.
    static func untitledTitle(in pages: [LibraryPage], section: String, excluding id: UUID? = nil) -> String {
        let taken = Set(pages.filter { $0.section == section && $0.id != id }.map { $0.title.lowercased() })
        if !taken.contains(untitled.lowercased()) { return untitled }
        var n = 2
        while taken.contains("\(untitled) \(n)".lowercased()) { n += 1 }
        return "\(untitled) \(n)"
    }

    static func pages(_ pages: [LibraryPage], in section: LibrarySection) -> [LibraryPage] {
        section == .vaults ? pages.filter { $0.librarySection == section }.sorted { ($0.sourcePath ?? $0.title).localizedStandardCompare($1.sourcePath ?? $1.title) == .orderedAscending } : pages.filter { $0.librarySection == section }.sorted { $0.updatedAt > $1.updatedAt }
    }

    static func search(_ pages: [LibraryPage], query: String, limit: Int = 20) -> [LibraryHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        // Briefings duplicate source notes and may mix statement types. Search the sources.
        let hits: [LibraryHit] = pages.filter { !ProjectMemory.isOutdated($0) && !ProjectMemory.isBriefing($0) }.compactMap { page in
            // Saved notes are found by their words; results show readable titles, never IDs.
            let shown = displayTitle(page)
            let inTitle = contains(page.title, q) || contains(shown, q), inBody = contains(page.body, q)
            guard inTitle || inBody else { return nil }
            let label = ProjectMemory.statementLabel(page).map { "[" + $0 + "] " } ?? ""
            return LibraryHit(pageID: page.id, title: shown, section: page.librarySection, excerpt: label + (inBody ? excerpt(page.body, query: q) : firstLine(page.body)), titleMatch: inTitle, shelf: shelfTitle(page))
        }
        let order = Dictionary(uniqueKeysWithValues: pages.map { ($0.id, $0.updatedAt) })
        return Array(hits.sorted { a, b in a.titleMatch != b.titleMatch ? a.titleMatch : (order[a.pageID] ?? .distantPast) > (order[b.pageID] ?? .distantPast) }.prefix(limit))
    }

    static func conversations(_ rooms: [Conversation], query: String, excluding: UUID? = nil, limit: Int = 25) -> [ConversationSearchHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return Array(rooms.filter { $0.id != excluding }.sorted { $0.updatedAt > $1.updatedAt }.compactMap { room in
            let matching = room.messages.filter { contains($0.text, q) }
            let inTitle = contains(room.title, q)
            guard inTitle || !matching.isEmpty else { return nil }
            // The excerpt (and its date) come from the first match Find can land on: Find skips Pass
            // receipts, so one is used only when nothing else matches.
            let shown = matching.first { !$0.isPassReceipt } ?? matching.first
            return ConversationSearchHit(conversationID: room.id, title: room.title, archived: room.archived, matches: matching.count, excerpt: shown.map { "\($0.author): " + excerpt($0.text, query: q) } ?? "Title match",
                                         messageID: shown.map(\.id), date: shown?.createdAt)
        }.prefix(limit))
    }

    static func contains(_ text: String, _ query: String) -> Bool {
        text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// A one-line window of text around the first match, with ellipses where clipped.
    static func excerpt(_ text: String, query: String, radius: Int = 60) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        guard let match = flat.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return firstLine(text) }
        let start = flat.index(match.lowerBound, offsetBy: -radius, limitedBy: flat.startIndex) ?? flat.startIndex
        let end = flat.index(match.upperBound, offsetBy: radius, limitedBy: flat.endIndex) ?? flat.endIndex
        let core = flat[start..<end].trimmingCharacters(in: .whitespaces)
        return (start > flat.startIndex ? "…" : "") + core + (end < flat.endIndex ? "…" : "")
    }

    static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return line.count > 120 ? String(line.prefix(120)) + "…" : line
    }
}
