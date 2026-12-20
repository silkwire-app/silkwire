import Foundation
import AppKit
import SwiftUI

// The sidebar's Usage corner, by provider (Sidebar + Usage 1, Jason, Dec 2).
//
// One row per company whose plan meters a teammate: Anthropic, OpenAI and SpaceXSI. providers-1 (Dec 13):
// the corner passes `added`, so only providers the person added, and only with a real reading.
// (Before: always shown, even before anything reported.) A row takes its reading from the teammate connections on that
// provider. When several seats share a provider (Codex and Eve both on OpenAI), the row shows the
// tightest window that actually came back and names the seat it came from; a seat that reported
// nothing never pulls the row down to "Not reported" while another seat on it did report.
//
// Readings come from Silkwire's own usage refresh (ConversationStore.refreshUsage, on the interval
// chosen in Settings › Teammates) and from connection checks that happen to carry meters. A failed
// refresh keeps the last good reading and says so; a sign-out or a different account clears it.

/// A company whose plan meters the Usage corner shows. Adding a provider (Google, say) is a new
/// entry in `all`, not new code: its fixed seats, the model names that put an OpenClaw seat on it,
/// and its bar color in each theme.
struct UsageProvider: Equatable, Identifiable {
    let id: String
    let name: String
    /// Seats that always run on this provider.
    let agents: [String]
    /// Lowercase beginnings of a reported model name's parts ("openai-codex/gpt-5.5" has parts
    /// "openai-codex" and "gpt-5.5") that put any other seat (an OpenClaw teammate) here.
    let modelHints: [String]
    /// The bar's color, on Midnight and on Parchment. Text drawn on it uses `onBar`.
    let midnight: ThemeRGB
    let parchment: ThemeRGB
    /// grok-parity-1 (Jason's rule: no provider names in Usage until Silkwire knows the user's
    /// agents): the row is drawn only once one of its seats has actually connected or answered
    /// signed in. Until then the provider isn't named at all, not even as "Not reported".
    var needsConnection = false

    static let all: [UsageProvider] = [
        UsageProvider(id: "anthropic", name: "Anthropic", agents: ["claude"], modelHints: ["anthropic", "claude"],
                      midnight: ThemeRGB(hex: 0xE0895F), parchment: ThemeRGB(hex: 0xA94A22)),   // orange
        UsageProvider(id: "openai", name: "OpenAI", agents: ["codex"], modelHints: ["openai", "chatgpt", "gpt", "codex"],
                      midnight: ThemeRGB(hex: 0x6AA5F5), parchment: ThemeRGB(hex: 0x1F5CB8)),   // blue
        UsageProvider(id: "spacexsi", name: "SpaceXSI", agents: ["grok"], modelHints: ["xai", "spacexsi", "grok"],
                      midnight: ThemeRGB(hex: 0x4CC4B0), parchment: ThemeRGB(hex: 0x16786B),    // teal, its own
                      needsConnection: true),
    ]

    /// Ink for text drawn on the filled part of a bar: near-black on Midnight's light fills,
    /// white on Parchment's deep ones (each ≥ 4.5:1 against every provider's fill; tested).
    static let onBarMidnight = ThemeRGB(hex: 0x121019)
    static let onBarParchment = ThemeRGB(hex: 0xFFFFFF)

    func rgb(light: Bool) -> ThemeRGB { light ? parchment : midnight }
    var color: Color { Color(nsColor: ThemePalette.adaptive { $0.isLight ? parchment : midnight }) }
    static let onBar = Color(nsColor: ThemePalette.adaptive { $0.isLight ? onBarParchment : onBarMidnight })

    /// The provider a seat's plan is on: its fixed provider, else the one its reported model
    /// names. Nil when nothing says (such a seat adds to no row).
    static func provider(for agent: String, model: String?, in providers: [UsageProvider] = all) -> UsageProvider? {
        if let fixed = providers.first(where: { $0.agents.contains(agent) }) { return fixed }
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !model.isEmpty else { return nil }
        let parts = model.split(whereSeparator: { $0 == "/" || $0 == ":" || $0 == " " }).map(String.init)
        for part in parts {
            if let match = providers.first(where: { provider in provider.modelHints.contains { part.hasPrefix($0) } }) { return match }
        }
        return nil
    }
}

/// How often Silkwire reads usage by itself (Settings › Teammates). An hour unless changed.
enum UsageCheckInterval: Int, CaseIterable, Identifiable {
    case quarterHour = 15, hour = 60, threeHours = 180, sixHours = 360
    static let storageKey = "silkwire.usage.interval"
    static let standard = UsageCheckInterval.hour
    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue * 60) }
    var title: String {
        switch self { case .quarterHour: return "15 min"; case .hour: return "1 hr"; case .threeHours: return "3 hr"; case .sixHours: return "6 hr" }
    }
    static func saved(_ raw: Int) -> UsageCheckInterval { UsageCheckInterval(rawValue: raw) ?? standard }
    /// Due when nothing has been tried yet, or the interval has passed since the last try.
    static func due(lastAttempt: Date?, interval: UsageCheckInterval, now: Date) -> Bool {
        guard let lastAttempt else { return true }
        // A last try in the future means a clock change: try again rather than wait it out.
        return now.timeIntervalSince(lastAttempt) >= interval.seconds || lastAttempt > now.addingTimeInterval(60)
    }
}

/// One seat's last good reading.
struct UsageSeatReading: Equatable {
    var windows: [UsageWindow]
    /// When the provider gave these numbers (not when Silkwire last asked).
    var readAt: Date
    var account: String
}

/// Every seat's last good reading, with what became of the refreshes after it.
struct UsageBook: Equatable {
    struct Seat: Equatable {
        var reading: UsageSeatReading?
        /// The last refresh after `reading` that didn't bring a new one.
        var failedAt: Date?
        /// The account the seat last confirmed. A different one clears the reading.
        var account: String?
        /// grok-parity-1: why the last refresh brought no number, as the provider's check said it
        /// (nil: not known, or the last refresh did bring one). Kept, never discarded.
        var note: String?
        /// When the last refresh that brought no number ended (with or without a `note`).
        var missedAt: Date?
    }
    private(set) var seats: [String: Seat] = [:]
    /// When Silkwire last asked for usage (for the interval), whatever came of it.
    private(set) var lastAttempt: Date?

    func seat(_ agent: String) -> Seat? { seats[agent] }
    mutating func attempted(at date: Date) { lastAttempt = date }
    init() {}
    /// providers-1: the same book with only the seats `keep` says yes to.
    init(filtering book: UsageBook, _ keep: (String) -> Bool) {
        seats = book.seats.filter { keep($0.key) }; lastAttempt = book.lastAttempt
    }

    /// Takes in one teammate's answer. `refresh`: the answer to Silkwire's own usage read, so an
    /// answer without meters is a failed refresh. A connection check (`refresh` false) only adds
    /// meters it happens to carry, and still clears on a sign-out or a different account.
    mutating func absorb(_ detail: ConnectionDetail, at date: Date, refresh: Bool) {
        let agent = detail.agent
        switch detail.connectorStatus {
        case .signedOut, .missing, .unsupportedAccount:
            // A real answer: no account here now. Nothing of the old one stays, except why, for a
            // seat the corner already knew (a seat never seen stays unknown, so it isn't named).
            if seats[agent] != nil {
                seats[agent] = Seat(note: detail.note ?? detail.connectorStatus.label, missedAt: date)
            }
        case .confirmed:
            let account = detail.account.trimmingCharacters(in: .whitespacesAndNewlines)
            var seat = seats[agent] ?? Seat()
            if let known = seat.account, !known.isEmpty, !account.isEmpty, known != account {
                // Account switch: the old account's numbers aren't this one's.
                seat = Seat()
            }
            if !account.isEmpty { seat.account = account }
            let windows = FuelGauge.displayable(detail.usage)
            let readAt = detail.usageReadAt ?? detail.checkedAt ?? date
            if !windows.isEmpty {
                if let old = seat.reading, old.readAt > readAt {
                    // An older reading (say, from a connection check) never replaces a newer one.
                } else {
                    seat.reading = UsageSeatReading(windows: windows, readAt: readAt, account: account)
                    seat.failedAt = nil
                    seat.note = nil; seat.missedAt = nil
                }
            } else if refresh {
                if seat.reading != nil { seat.failedAt = date }
                seat.note = detail.note; seat.missedAt = date
            }
            seats[agent] = seat
        case .unavailable, .notChecked:
            // No answer: the last reading stays, and says the refresh didn't work, and why if known.
            if refresh, seats[agent] != nil {
                if seats[agent]?.reading != nil { seats[agent]?.failedAt = date }
                seats[agent]?.note = detail.note; seats[agent]?.missedAt = date
            }
        }
    }
    /// The refresh couldn't reach these seats at all (it failed or timed out). Cause unknown.
    mutating func refreshFailed(_ agents: [String], at date: Date) {
        for agent in agents where seats[agent] != nil {
            if seats[agent]?.reading != nil { seats[agent]?.failedAt = date }
            seats[agent]?.note = nil; seats[agent]?.missedAt = date
        }
    }
}

/// One provider's line in the Usage corner.
struct UsageRow: Equatable, Identifiable {
    let provider: UsageProvider
    /// The seat the shown window came from.
    let seat: String?
    let seatName: String?
    let window: UsageWindow?
    let readAt: Date?
    /// A refresh of that seat after `readAt` that didn't bring a new reading.
    let failedAt: Date?
    /// The window's reset time has passed: the number is kept but marked.
    let stale: Bool
    /// grok-parity-1: why the last refresh brought no number (the seat's kept note); nil: unknown.
    var note: String? = nil
    /// The row has no number, but a seat on it is known (connected or answered): it says why.
    var missed = false
    var id: String { provider.id }
    var reported: Bool { window != nil }

    /// The rows, most critical first: the provider with the least left on top. A row with no
    /// reading says "Not reported", sorts last, and is never critical.
    /// `connected`: whether Silkwire knows a seat is the user's, connected (ConversationStore's
    /// `usageKnowsConnected`: on the team, and seen connected or answered signed in). A provider that
    /// `needsConnection` is left out until one of its seats is known. Nil: a seat is known when the
    /// book has it (a usage read or connection check answered signed in).
    static func rows(_ book: UsageBook, providers: [UsageProvider] = UsageProvider.all,
                     model: (String) -> String? = { _ in nil }, name: (String) -> String = { $0 },
                     connected: ((String) -> Bool)? = nil, added: ((String) -> Bool)? = nil, now: Date) -> [UsageRow] {
        // providers-1: with `added`, a provider nobody added gets no row, a seat nobody added is
        // ignored, and an added provider's row shows only with a real reading (no empty meter).
        let book = added.map { keep in UsageBook(filtering: book, keep) } ?? book
        let known: (String) -> Bool = connected ?? { book.seats[$0] != nil }
        let shown = providers.filter { provider in
            if let added, !(Set(provider.agents).union(book.seats.keys)).contains(where: { agent in
                added(agent) && UsageProvider.provider(for: agent, model: model(agent), in: providers)?.id == provider.id
            }) { return false }
            guard provider.needsConnection else { return true }
            return (Set(provider.agents).union(book.seats.keys)).contains { agent in
                known(agent) && UsageProvider.provider(for: agent, model: model(agent), in: providers)?.id == provider.id
            }
        }
        let built: [UsageRow] = shown.map { provider in
            var current: [(seat: String, window: UsageWindow, reading: UsageSeatReading, failedAt: Date?)] = []
            var stale: [(seat: String, window: UsageWindow, reading: UsageSeatReading, failedAt: Date?)] = []
            // Fixed seats first, then the others in a steady order, so a tie names the same seat each time.
            let seats = book.seats.keys.sorted { a, b in
                let ia = provider.agents.firstIndex(of: a) ?? Int.max, ib = provider.agents.firstIndex(of: b) ?? Int.max
                return ia != ib ? ia < ib : a < b
            }
            for agent in seats {
                guard let seat = book.seats[agent], let reading = seat.reading,
                      UsageProvider.provider(for: agent, model: model(agent), in: providers)?.id == provider.id else { continue }
                let failed = seat.failedAt.flatMap { $0 > reading.readAt ? $0 : nil }
                for window in reading.windows {
                    if FuelGauge.validWindows([window], now: now).isEmpty { stale.append((agent, window, reading, failed)) }
                    else { current.append((agent, window, reading, failed)) }
                }
            }
            // Current windows decide; a window whose reset has passed counts only when nothing current came back.
            let pool = current.isEmpty ? stale : current
            guard let pick = pool.enumerated().min(by: { a, b in
                a.element.window.remainingPercent != b.element.window.remainingPercent
                    ? a.element.window.remainingPercent < b.element.window.remainingPercent : a.offset < b.offset
            })?.element else {
                // No number. A seat the book knows on this provider says why (fixed seats first).
                if let agent = seats.first(where: { book.seats[$0]?.missedAt != nil && UsageProvider.provider(for: $0, model: model($0), in: providers)?.id == provider.id }),
                   let seat = book.seats[agent] {
                    return UsageRow(provider: provider, seat: agent, seatName: name(agent), window: nil, readAt: nil, failedAt: seat.missedAt, stale: false,
                                    note: seat.note, missed: true)
                }
                let fixed = provider.agents.first { known($0) }
                return UsageRow(provider: provider, seat: fixed, seatName: fixed.map(name), window: nil, readAt: nil, failedAt: nil, stale: false)
            }
            let seat = book.seats[pick.seat]
            return UsageRow(provider: provider, seat: pick.seat, seatName: name(pick.seat), window: pick.window,
                            readAt: pick.reading.readAt, failedAt: pick.failedAt, stale: current.isEmpty,
                            note: pick.failedAt != nil ? seat?.note : nil)
        }
        let order = Dictionary(uniqueKeysWithValues: providers.enumerated().map { ($1.id, $0) })
        return built.filter { added == nil || $0.window != nil }.sorted { a, b in
            switch (a.window, b.window) {
            case let (x?, y?) where x.remainingPercent != y.remainingPercent: return x.remainingPercent < y.remainingPercent
            case (_?, nil): return true
            case (nil, _?): return false
            default: return order[a.provider.id, default: 0] < order[b.provider.id, default: 0]
            }
        }
    }

    // MARK: Words

    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
    /// "resets Fri", "resets 4:30 PM" today, "resets Dec 12" further out.
    static func resetText(_ resetsAt: Double?, now: Date) -> String? {
        guard let resetsAt, resetsAt.isFinite else { return nil }
        let date = Date(timeIntervalSince1970: resetsAt)
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "resets " + time(date) }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 99
        if days > 0, days < 7 { return "resets " + date.formatted(.dateTime.weekday(.abbreviated)) }
        return "resets " + date.formatted(.dateTime.month(.abbreviated).day())
    }
    var percentLeft: Int? { window.map { Int($0.remainingPercent.rounded(.down)) } }
    /// grok-parity-1: why there is no number: the kept note, or "Couldn't refresh Grok usage" when
    /// the cause isn't known. Nil for a row whose seats never answered ("Not reported").
    var reason: String? {
        guard window == nil, missed else { return nil }
        if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty { return note }
        return "Couldn't refresh " + (seatName ?? provider.name) + " usage"
    }
    /// The number is not from the latest refresh: its reset passed, or a later refresh failed.
    /// The bar is drawn faded so it never looks current.
    var old: Bool { window != nil && (stale || failedAt != nil) }
    /// "Weekly · 18% left · resets Fri", the reason there's no number, or "Not reported".
    func detail(now: Date) -> String {
        if let reason { return reason }
        guard let window, let left = percentLeft else { return "Not reported" }
        let reset = stale ? "reset passed" : UsageRow.resetText(window.resetsAt, now: now)
        return ([window.label, "\(left)% left"] + [reset].compactMap { $0 }).joined(separator: " · ")
    }
    /// "OpenAI · Codex · Weekly · 94% left".
    var summary: String {
        if let reason { return [provider.name, seatName, reason].compactMap { $0 }.joined(separator: " · ") }
        guard let window, let left = percentLeft else { return provider.name + " · Not reported" }
        return [provider.name, seatName, window.label, "\(left)% left"].compactMap { $0 }.joined(separator: " · ")
    }
    /// "Checked 1:42 PM" today; "Checked Dec 4, 1:42 PM" before today, so a kept number never
    /// passes for a current one.
    func readingLine(now: Date) -> String? { readAt.map { "Checked " + UsageRow.when($0, now: now) } }
    /// "Couldn't refresh · 2:42 PM" after a number; a row without a number says it in `detail`
    /// and gets "Tried 2:42 PM" here.
    func failureLine(now: Date) -> String? {
        guard let failedAt else { return nil }
        return (window == nil ? "Tried " : "Couldn't refresh · ") + UsageRow.when(failedAt, now: now)
    }
    static func when(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? time(date) : date.formatted(.dateTime.month(.abbreviated).day()) + ", " + time(date)
    }
}
