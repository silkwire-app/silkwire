import Foundation

// Day dividers and message times (day-dividers-1, Dec 7 2026). Every date comes from a simulated
// clock in a fixed time zone; nothing reads the Mac's clock or time zone.
@main struct TranscriptDaysTests {
    @MainActor static func main() throws {
        var failures = 0, checks = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        func at(_ day: Int, _ hour: Int, _ minute: Int, month: Int = 12) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }
        let now = at(7, 8, 0)
        let us = TranscriptClock(now: { now }, calendar: calendar, locale: Locale(identifier: "en_US"))

        // The brief's two messages.
        let late = Message(author: "Jason", text: "Is the build lock still held?", state: "sent", createdAt: at(6, 23, 50))
        let early = Message(author: "Claude", text: "The build lock cleared just after midnight.", state: "completed", createdAt: at(7, 0, 10))
        let older = Message(author: "Eve", text: "Older note", state: "completed", createdAt: at(5, 9, 0))
        let morning = Message(author: "Codex", text: "Morning", state: "completed", createdAt: at(7, 7, 55))
        let room = [older, late, early, morning]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let snapshot = try encoder.encode(room), copy = room

        let openers = TranscriptDays.openers(room, calendar: calendar, shows: { _ in true })
        check(openers.count == 3, "one divider per calendar day with messages (3 days, 4 messages)")
        check(openers[late.id] == calendar.startOfDay(for: at(6, 12, 0)) && openers[early.id] == calendar.startOfDay(for: now) && openers[morning.id] == nil,
              "Dec 6 11:50 PM opens Dec 6; Dec 7 12:10 AM opens Dec 7; a later Dec 7 message opens nothing")
        check(TranscriptDays.label(day: openers[late.id]!, clock: us) == "Yesterday", "Dec 6 11:50 PM is under Yesterday (now Dec 7 8:00 AM)")
        check(TranscriptDays.label(day: openers[early.id]!, clock: us) == "Today", "Dec 7 12:10 AM is under Today")
        check(TranscriptDays.label(day: openers[older.id]!, clock: us) == "12/5/26", "an older day uses the Mac's (short) date format: \(TranscriptDays.label(day: openers[older.id]!, clock: us))")
        let future = calendar.startOfDay(for: at(8, 9, 0))
        check(TranscriptDays.label(day: future, clock: us) == "12/8/26", "a day after today (a clock ahead) is a date, never Today")

        // Midnight moves the labels on.
        let next = TranscriptClock(now: { at(8, 0, 1) }, calendar: calendar, locale: Locale(identifier: "en_US"))
        check(TranscriptDays.label(day: openers[early.id]!, clock: next) == "Yesterday" && TranscriptDays.label(day: openers[late.id]!, clock: next) == "12/6/26",
              "one minute past the next midnight, Dec 7 is Yesterday and Dec 6 a date")

        // Times in the Mac's format; full date and time for hover and VoiceOver.
        check(TranscriptTime.time(at(6, 23, 50), us) == "11:50\u{202F}PM" || TranscriptTime.time(at(6, 23, 50), us) == "11:50 PM", "12-hour time in en_US: \(TranscriptTime.time(at(6, 23, 50), us))")
        let gb = TranscriptClock(now: { now }, calendar: calendar, locale: Locale(identifier: "en_GB"))
        check(TranscriptTime.time(at(7, 0, 10), gb) == "00:10", "24-hour time where the Mac's format is 24-hour (en_GB): \(TranscriptTime.time(at(7, 0, 10), gb))")
        let de = TranscriptClock(now: { now }, calendar: calendar, locale: Locale(identifier: "de_DE"))
        check(TranscriptDays.label(day: openers[older.id]!, clock: de) == "05.12.26", "an older day follows the locale's date format (de_DE): \(TranscriptDays.label(day: openers[older.id]!, clock: de))")
        let full = TranscriptTime.full(at(7, 0, 10), us)
        check(full.hasPrefix("Monday, December 7, 2026") && full.contains("12:10"), "full date and time: \(full)")
        check(TranscriptTime.dated(at(6, 23, 50), us).hasPrefix("Yesterday, 11:50"), "a dated search result: \(TranscriptTime.dated(at(6, 23, 50), us))")

        // The local calendar day, not UTC: Dec 6 11:50 PM Chicago is already Dec 7 in UTC.
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let utcOpeners = TranscriptDays.openers([late, early], calendar: utc, shows: { _ in true })
        check(utcOpeners.count == 1 && openers.count == 3, "days are local: in UTC both messages are Dec 7 (one divider), in Chicago two")

        // Stored times out of order: still one divider per day, and nothing is moved.
        let backwards = Message(author: "Grok", text: "late arrival", state: "completed", createdAt: at(6, 23, 55))
        let skewed = [late, early, backwards, morning]
        let skewOpeners = TranscriptDays.openers(skewed, calendar: calendar, shows: { _ in true })
        check(skewOpeners.count == 2 && skewOpeners[backwards.id] == nil, "a message stored after a later day gets no second divider for its day")
        check(skewed.map(\.id) == [late.id, early.id, backwards.id, morning.id], "the room's order is untouched")

        // Hidden rows: a day opens at its first shown message.
        let hiddenFirst = TranscriptDays.openers(room, calendar: calendar, shows: { $0.id != early.id })
        check(hiddenFirst[morning.id] == calendar.startOfDay(for: now) && hiddenFirst[early.id] == nil, "a hidden message never carries the divider; the day's next shown one does")
        let noTime = Message(author: "Eve", text: "old message without a time", state: "completed", createdAt: nil)
        let withNil = TranscriptDays.openers([noTime] + room, calendar: calendar, shows: { _ in true })
        check(withNil.count == 3 && withNil[noTime.id] == nil, "a message with no stored time belongs to no day and adds no divider")

        // Drawn rows: a day's divider is drawn only when its first message is drawn; one per day.
        let drawnAll = TranscriptDays.placements(drawn: room, drawnIDs: Set(room.map(\.id)), openers: openers, calendar: calendar)
        check(drawnAll == openers, "all rows drawn: the dividers are exactly the openers")
        let tail = Array(room.suffix(2))
        let drawnTail = TranscriptDays.placements(drawn: tail, drawnIDs: Set(tail.map(\.id)), openers: openers, calendar: calendar)
        check(drawnTail == [early.id: calendar.startOfDay(for: now)], "drawing from Dec 7 12:10 AM: Today above it, nothing above the later row")
        let fromMorning = [morning]
        check(TranscriptDays.placements(drawn: fromMorning, drawnIDs: [morning.id], openers: openers, calendar: calendar).isEmpty,
              "a day whose first message is above the drawn rows draws no divider (Show earlier is there)")
        // The day's first message is drawn but waiting its turn (not yet in the drawn order).
        let waiting = TranscriptDays.placements(drawn: [late, morning], drawnIDs: Set([late.id, early.id, morning.id]), openers: openers, calendar: calendar)
        check(waiting[morning.id] == calendar.startOfDay(for: now) && waiting.count == 2, "a reply waiting its turn leaves its day's divider on the day's first drawn row")
        // Speaking order puts a later reply before the day's first: still one divider, on the first drawn.
        let swapped = TranscriptDays.placements(drawn: [late, morning, early], drawnIDs: Set(room.map(\.id)), openers: openers, calendar: calendar)
        check(swapped[morning.id] != nil && swapped[early.id] == nil && Set(swapped.values).count == swapped.count, "rows drawn in speaking order still get one divider per day")

        // The stored messages and timestamps are never written.
        check(try encoder.encode(room) == snapshot && room == copy, "the messages and their stored times are unchanged after all of the above")

        // Site search: each room result carries the excerpted message's ID and time.
        var other = Conversation(); other.title = "Disposable"
        other.messages = [late, early]
        let hits = Alexandria.conversations([other], query: "build lock")
        check(hits.count == 1 && hits[0].matches == 2 && hits[0].messageID == late.id && hits[0].date == late.createdAt && hits[0].excerpt.hasPrefix("Jason: "),
              "a room result is dated with the message its excerpt shows")
        var receipt = Message(author: "Silkwire", text: "build lock pass receipt", state: "sent", createdAt: at(6, 1, 0)); receipt.detail = BackgroundJobText.everyonePassedDetail
        other.messages = [receipt, early]
        let skip = Alexandria.conversations([other], query: "build lock")
        check(receipt.isPassReceipt && skip.first?.messageID == early.id && skip.first?.matches == 2, "a Pass receipt (which Find skips) is not the dated result when another message matches")
        var titled = Conversation(); titled.title = "build lock notes"
        check(Alexandria.conversations([titled], query: "build lock").first.map { $0.date == nil && $0.messageID == nil && $0.excerpt == "Title match" } == true, "a title-only match has no date")

        print("\(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
