import Foundation
import SwiftUI

// Day dividers and message times in room transcripts (day-dividers-1, Dec 7 2026).
//
// Only the stored `Message.createdAt` is read. Nothing here writes a message, a timestamp or the
// order of a room's messages: the dividers and times are drawn beside the rows as they already are.

/// "Now", the calendar and the locale the transcript dates are drawn with. The app uses the Mac's own
/// (autoupdating, so the Mac's region, 12/24-hour choice and time zone apply). Tests put a fixed clock
/// in the environment instead, so nothing depends on the Mac's clock.
struct TranscriptClock {
    var now: () -> Date
    var calendar: Calendar
    var locale: Locale
    static let system = TranscriptClock(now: { Date() }, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
    var timeZone: TimeZone { calendar.timeZone }
}

private struct TranscriptClockKey: EnvironmentKey {
    static let defaultValue = TranscriptClock.system
}

extension EnvironmentValues {
    var transcriptClock: TranscriptClock {
        get { self[TranscriptClockKey.self] }
        set { self[TranscriptClockKey.self] = newValue }
    }
}

/// The Mac's preferred date and time formats (DateFormatter styles follow System Settings ›
/// Language & Region, including its Date format and 24-hour time choices).
@MainActor enum TranscriptTime {
    private static var formatters: [String: DateFormatter] = [:]
    private static var watching = false
    private static func formatter(_ date: DateFormatter.Style, _ time: DateFormatter.Style, _ clock: TranscriptClock) -> DateFormatter {
        if !watching {
            watching = true
            // A change of region, format or time zone on the Mac takes effect at the next drawing.
            for name in [NSLocale.currentLocaleDidChangeNotification, .NSSystemTimeZoneDidChange] {
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { formatters = [:] } }
            }
        }
        let key = "\(date.rawValue)|\(time.rawValue)|\(clock.locale.identifier)|\(clock.timeZone.identifier)|\(clock.calendar.identifier)"
        if let kept = formatters[key] { return kept }
        let made = DateFormatter()
        made.locale = clock.locale; made.calendar = clock.calendar; made.timeZone = clock.timeZone
        made.dateStyle = date; made.timeStyle = time
        formatters[key] = made
        return made
    }
    /// A message's time, as the Mac writes a time ("12:10 AM", or "00:10" with 24-hour time).
    static func time(_ date: Date, _ clock: TranscriptClock = .system) -> String { formatter(.none, .short, clock).string(from: date) }
    /// Its full date and time, for hover and VoiceOver ("Monday, December 7, 2026 at 12:10 AM").
    static func full(_ date: Date, _ clock: TranscriptClock = .system) -> String { formatter(.full, .short, clock).string(from: date) }
    /// A day older than yesterday, in the Mac's date format ("12/5/26").
    static func day(_ date: Date, _ clock: TranscriptClock = .system) -> String { formatter(.short, .none, clock).string(from: date) }
    /// A day's full name, for VoiceOver ("Saturday, December 6, 2026").
    static func fullDay(_ date: Date, _ clock: TranscriptClock = .system) -> String { formatter(.full, .none, clock).string(from: date) }
    /// Where a search result was said: "Yesterday, 11:50 PM", "Today, 12:10 AM", "12/5/26, 9:00 AM".
    static func dated(_ date: Date, _ clock: TranscriptClock = .system) -> String {
        TranscriptDays.label(day: date, clock: clock) + ", " + time(date, clock)
    }
}

enum TranscriptDays {
    /// The first shown message of each local calendar day, in the room's stored order, keyed by
    /// message ID with the start of its day. Exactly one per day that has a shown message, even
    /// when stored times run backwards. Messages without a stored time belong to no day.
    static func openers(_ messages: some Sequence<Message>, calendar: Calendar, shows: (Message) -> Bool) -> [UUID: Date] {
        var seen = Set<Date>(), result: [UUID: Date] = [:]
        // The day the last message fell in: most rooms are in time order, so the calendar is asked
        // only when a message leaves it.
        var current: (start: Date, end: Date)?
        for message in messages {
            guard let at = message.createdAt, shows(message) else { continue }
            if let current, at >= current.start, at < current.end { continue }
            guard let interval = calendar.dateInterval(of: .day, for: at) else { continue }
            current = (interval.start, interval.end)
            if seen.insert(interval.start).inserted { result[message.id] = interval.start }
        }
        return result
    }

    /// Which drawn rows carry a divider, in the order they are drawn. A day gets its divider only when
    /// its first shown message is among the rows drawn now (a day that began above the drawn rows has
    /// its divider there, with Show earlier). The divider sits above that day's first row as drawn, so
    /// a reply still waiting its turn never leaves its day without one. Never more than one per day.
    static func placements(drawn order: [Message], drawnIDs: Set<UUID>, openers: [UUID: Date], calendar: Calendar) -> [UUID: Date] {
        let days = Set(openers.lazy.filter { drawnIDs.contains($0.key) }.map(\.value))
        guard !days.isEmpty else { return [:] }
        var placed: [UUID: Date] = [:], done = Set<Date>()
        for message in order {
            guard let at = message.createdAt else { continue }
            let day = openers[message.id] ?? calendar.startOfDay(for: at)
            if days.contains(day), done.insert(day).inserted { placed[message.id] = day }
        }
        return placed
    }

    /// "Today" and "Yesterday" for the two most recent calendar days; any other day in the Mac's date format.
    @MainActor static func label(day: Date, clock: TranscriptClock) -> String {
        let calendar = clock.calendar
        let today = calendar.startOfDay(for: clock.now())
        if calendar.isDate(day, inSameDayAs: today) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        return TranscriptTime.day(day, clock)
    }
}

/// The line above a day's first message: "Today", "Yesterday", or the date. It reads "now" every
/// minute, so a room left open past midnight moves its labels on by itself. Fixed height.
struct TranscriptDayDivider: View {
    let day: Date
    @Environment(\.transcriptClock) private var clock
    static let height: CGFloat = 22
    var body: some View {
        TimelineView(.everyMinute) { _ in
            let label = TranscriptDays.label(day: day, clock: clock)
            let full = TranscriptTime.fullDay(day, clock)
            HStack(spacing: 10) {
                Rectangle().fill(SilkwireTheme.line).frame(height: 1)
                Text(label).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(SilkwireTheme.inkSoft).lineLimit(1).fixedSize()
                Rectangle().fill(SilkwireTheme.line).frame(height: 1)
            }
            .frame(height: Self.height).frame(maxWidth: 820)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label == full ? label : label + ", " + full)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("day-divider")
            // After the element is made, so hover (and VoiceOver's hint) keep the full date.
            .help(full)
        }
    }
}

/// A message's time in the Mac's time format, with the full date and time on hover and for VoiceOver.
struct TranscriptMessageTime: View {
    let date: Date
    @Environment(\.transcriptClock) private var clock
    var body: some View {
        let full = TranscriptTime.full(date, clock)
        Text(TranscriptTime.time(date, clock))
            .help(full)
            .accessibilityLabel(full)
    }
}
