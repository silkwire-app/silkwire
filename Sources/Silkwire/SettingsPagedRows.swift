import AppKit
import SwiftUI

/// Which part of a long list a Settings section shows: five rows, newest first. The place is kept by
/// the row at its top, not by number, so a new entry arriving never moves what someone is reading.
struct ListPage<ID: Hashable>: Equatable {
    static var size: Int { 5 }
    /// The list this place belongs to (the teammate picked in a filter). Another one starts at the top.
    private var key = ""
    /// Nil on the first page, which follows the newest entry.
    private var top: ID?
    private var lastStart = 0

    func start(in ids: [ID], key: String = "") -> Int {
        guard key == self.key, let top else { return 0 }
        // Its row may have dropped off the end of a capped list: stay as near as there is.
        return ids.firstIndex(of: top) ?? min(lastStart, max(0, ids.count - Self.size))
    }
    func rows(in ids: [ID], key: String = "") -> Range<Int> {
        let start = start(in: ids, key: key)
        return start..<min(ids.count, start + Self.size)
    }
    func hasNewer(in ids: [ID], key: String = "") -> Bool { start(in: ids, key: key) > 0 }
    func hasOlder(in ids: [ID], key: String = "") -> Bool { start(in: ids, key: key) + Self.size < ids.count }
    mutating func newer(in ids: [ID], key: String = "") { go(to: start(in: ids, key: key) - Self.size, in: ids, key: key) }
    mutating func older(in ids: [ID], key: String = "") {
        guard hasOlder(in: ids, key: key) else { return }
        go(to: start(in: ids, key: key) + Self.size, in: ids, key: key)
    }
    private mutating func go(to start: Int, in ids: [ID], key: String) {
        self.key = key
        lastStart = max(0, start)
        top = lastStart > 0 && ids.indices.contains(lastStart) ? ids[lastStart] : nil
    }
    /// "Showing 1–5 of 38". `recent` is how many entries the list is drawn from when older ones exist
    /// that it can't page to, so the total is never passed off as everything.
    static func label(_ rows: Range<Int>, of total: Int, recent: Int?) -> String {
        let shown = "Showing " + (rows.count == 1 ? "\(rows.lowerBound + 1)" : "\(rows.lowerBound + 1)–\(rows.upperBound)")
        guard let recent else { return shown + " of \(total)" }
        return total == recent ? shown + " of the most recent \(recent)" : shown + " of \(total), from the most recent \(recent)"
    }
}

/// The rows of one Settings list, five at a time, with Newer and Older under them. It draws its rows
/// and its footer as separate rows of the card it sits in.
struct PagedRows<Item: Identifiable, Row: View>: View {
    /// What the rows are, for VoiceOver: "web visits".
    let name: String
    /// Newest first.
    let items: [Item]
    var recent: Int? = nil
    var key = ""
    @ViewBuilder let row: (Item) -> Row
    @State private var page = ListPage<Item.ID>()

    var body: some View {
        let ids = items.map(\.id), rows = page.rows(in: ids, key: key)
        ForEach(Array(items[rows])) { row($0) }
        if items.count > ListPage<Item.ID>.size || recent != nil {
            VStack(alignment: .leading, spacing: 0) {
                // A shorter last page keeps the room of a full one, so nothing under it jumps.
                if items.count > ListPage<Item.ID>.size, rows.count < ListPage<Item.ID>.size {
                    ForEach(Array(items[(rows.lowerBound - (ListPage<Item.ID>.size - rows.count))..<rows.lowerBound])) { item in
                        SettingsCardRow(divider: true) { row(item) }
                    }.padding(.horizontal, -18).hidden().accessibilityHidden(true).allowsHitTesting(false)
                }
                HStack(spacing: 8) {
                    Text(ListPage<Item.ID>.label(rows, of: items.count, recent: recent)).font(SettingsPageMetrics.rowDetail).foregroundStyle(SettingsInk.ink2).monospacedDigit()
                    Spacer(minLength: 12)
                    if items.count > ListPage<Item.ID>.size {
                        Button("Newer") { turn { $0.newer(in: ids, key: key) } }.disabled(!page.hasNewer(in: ids, key: key)).accessibilityLabel("Newer " + name)
                        Button("Older") { turn { $0.older(in: ids, key: key) } }.disabled(!page.hasOlder(in: ids, key: key)).accessibilityLabel("Older " + name)
                    }
                }.controlSize(.small)
            }
        }
    }
    private func turn(_ change: (inout ListPage<Item.ID>) -> Void) {
        change(&page)
        let ids = items.map(\.id)
        let said = ListPage<Item.ID>.label(page.rows(in: ids, key: key), of: items.count, recent: recent)
        AccessibilityNotification.Announcement(said).post()
    }
}
