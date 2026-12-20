import Foundation

/// Ariadne's saved pages (Jason, Dec 9): the page showing is saved with the star in the address bar
/// or ⌘D, and saved pages sit on an optional bar under the toolbar, inside the drawer. One click on
/// the bar opens a page. There's no new panel, no tabs, and nothing on the sidebar.
///
/// - Saved pages are kept with Ariadne's other settings (the last page, the drawer's width), so
///   they come back after a relaunch and every window's Ariadne shows the same list.
/// - Only web pages (http and https) are saved, the same rule as the last page: a folder's preview
///   (Open Folder…) has an address that lasts only while the folder is open, and an address with a
///   name and password in it is never kept.
/// - Clear Website Data leaves saved pages alone. They're addresses, not website data.
/// - Defaulted (Jason didn't pick): the bar shows once a page is saved and can be hidden from
///   ··· › Hide Saved Pages Bar or ⇧⌘B; with nothing saved it takes no room. The filled star takes
///   the page off the list again. ⌘D only saves.
struct AriadneSavedPage: Codable, Equatable, Identifiable {
    var id = UUID()
    var title: String
    var url: URL
}

@MainActor final class AriadneSavedPages: ObservableObject {
    static let key = "ariadne.savedPages.v1"
    static let barKey = "ariadne.savedPagesBar.v1"
    /// More than a bar can show; the bar scrolls sideways.
    static let limit = 200
    /// A saved page's name on the bar is the page's title, up to this many characters.
    static let titleLimit = 120

    @Published private(set) var pages: [AriadneSavedPage] = []
    /// Jason's choice to show the bar (on unless he hides it).
    @Published private(set) var barWanted = true
    /// The bar is drawn: wanted, with at least one page to show.
    var barShown: Bool { barWanted && !pages.isEmpty }

    private let defaults: UserDefaults

    /// One list for each preferences store, so every window's Ariadne sees the same saved pages.
    private static var lists: [ObjectIdentifier: AriadneSavedPages] = [:]
    static func list(for defaults: UserDefaults) -> AriadneSavedPages {
        if let made = lists[ObjectIdentifier(defaults)] { return made }
        let made = AriadneSavedPages(defaults: defaults)
        lists[ObjectIdentifier(defaults)] = made
        return made
    }

    private init(defaults: UserDefaults) {
        self.defaults = defaults
        load()
    }

    /// Reads the list again from the store. Anything that isn't a web address is left out.
    func load() {
        var loaded: [AriadneSavedPage] = []
        if let data = defaults.data(forKey: Self.key), let decoded = try? JSONDecoder().decode([AriadneSavedPage].self, from: data) {
            var seen = Set<String>()
            for page in decoded where Self.canSave(page.url) && seen.insert(page.url.absoluteString).inserted {
                loaded.append(AriadneSavedPage(id: page.id, title: Self.title(page.title, url: page.url), url: page.url))
            }
        }
        if loaded != pages { pages = Array(loaded.prefix(Self.limit)) }
        let wanted = defaults.object(forKey: Self.barKey) as? Bool ?? true
        if wanted != barWanted { barWanted = wanted }
    }

    /// An address Ariadne may save: http or https, with no name or password in it.
    static func canSave(_ url: URL?) -> Bool {
        guard let url, Ariadne.isWeb(url), url.user == nil, url.password == nil else { return false }
        return url.absoluteString.utf8.count <= 8_192
    }

    /// The name a saved page shows: its title on one line, or its site when it has no title.
    static func title(_ title: String, url: URL) -> String {
        let line = title.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        let name = line.isEmpty ? (url.host ?? url.absoluteString) : line
        return name.count > titleLimit ? String(name.prefix(titleLimit - 1)) + "…" : name
    }

    /// A title as the bar shows it: long ones cut short, the whole title in the page's tooltip.
    static let barLabelLimit = 28
    static func barLabel(_ title: String) -> String {
        title.count > barLabelLimit ? String(title.prefix(barLabelLimit - 1)).trimmingCharacters(in: .whitespaces) + "…" : title
    }

    func saved(_ url: URL?) -> AriadneSavedPage? {
        guard let url else { return nil }
        return pages.first { $0.url.absoluteString == url.absoluteString }
    }

    enum Outcome: Equatable {
        case saved(AriadneSavedPage)
        case alreadySaved(AriadneSavedPage)
        case notWeb
        case full
    }

    /// Saves a page at the end of the list.
    @discardableResult func save(title: String, url: URL?) -> Outcome {
        load()
        guard let url, Self.canSave(url) else { return .notWeb }
        if let existing = saved(url) { return .alreadySaved(existing) }
        guard pages.count < Self.limit else { return .full }
        let page = AriadneSavedPage(title: Self.title(title, url: url), url: url)
        write(pages + [page])
        return .saved(page)
    }

    func remove(_ id: AriadneSavedPage.ID) {
        load()
        guard pages.contains(where: { $0.id == id }) else { return }
        write(pages.filter { $0.id != id })
    }

    func setBarWanted(_ wanted: Bool) {
        defaults.set(wanted, forKey: Self.barKey)
        barWanted = wanted
    }

    private func write(_ next: [AriadneSavedPage]) {
        guard let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: Self.key)
        pages = next
    }
}
