import Foundation
import AppKit

// Sidebar + Usage 1 (Jason, Dec 2). No provider, account or real library is touched: readings are
// made up here, the store runs on scripted teammates in a synthetic library, and Grok's protocol
// is exercised as bytes. Runs under the sealed launcher (no git, no helper process, no sandbox-exec).
//
//  1. Rows: Anthropic and OpenAI always, SpaceXSI once Grok is known (grok-parity-1); most critical
//     first; "Not reported" last, never critical
//  2. Seats sharing a provider: the tightest window that came back, named by its seat (Jason's follow-up)
//  3. A failed refresh keeps the last good reading and adds "Couldn't refresh · <time>"
//  4. Sign-out and account switch clear the reading (and the failure line)
//  5. "Reading from <time>" is the reading's time, not the last attempt's
//  6. The interval setting and its due rule
//  7. Open-ended: a new provider is a new entry
//  8. Colors: one per provider, percent text readable on every bar, both themes
//  9. Grok: the _x.ai/billing answer, and the protocol request (no session, no prompt)
// 10. The store's own refresh, end to end on scripted teammates
// 11. The sidebar: Ari alone on the divider (fix 1, Dec 3), no wordmark, web line or Find field; ⌘F unchanged

@MainActor private final class ScriptedUsageTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    /// What the next usage read answers; nil throws; `hang` never answers.
    static var answers: [String: ConnectionDetail] = [:]
    static var hang: Set<String> = []
    static var reads: [String] = []
    static var prompts = 0
    init(agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { throw nativeFailure("never connects") }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Self.prompts += 1; throw nativeFailure("never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("connection checks aren't part of this suite") }
    func usageDetail() async throws -> ConnectionDetail {
        Self.reads.append(agent)
        if Self.hang.contains(agent) { try await Task.sleep(for: .seconds(30)) }
        guard let answer = Self.answers[agent] else { throw nativeFailure("scripted: no answer") }
        return answer
    }
}

@main struct SidebarUsageTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        // A fixed clock in the local time zone: 1:42 PM on Tue Dec 1 2026.
        var calendar = Calendar.current; calendar.timeZone = .current
        let reading = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 13, minute: 42))!
        let later = reading.addingTimeInterval(3600)              // 2:42 PM
        let friday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 9))!.timeIntervalSince1970
        func detail(_ agent: String, _ windows: [UsageWindow], status: ConnectorStatus = .confirmed, account: String? = nil, readAt: Date? = nil) -> ConnectionDetail {
            var value = ConnectionDetail(agent: agent, installed: status != .missing, signedIn: status == .confirmed, account: account ?? "\(agent)@example.invalid",
                                         model: "", effort: "", speed: "", permissions: "", usage: windows, models: [], note: nil, accountStatus: status)
            value.usageReadAt = readAt; value.checkedAt = readAt
            return value
        }
        func weekly(_ left: Double, resets: Double? = nil) -> UsageWindow { UsageWindow(label: "Weekly", remainingPercent: left, resetsAt: resets) }
        func fiveHours(_ left: Double) -> UsageWindow { UsageWindow(label: "5 hours", remainingPercent: left, resetsAt: reading.addingTimeInterval(4 * 3600).timeIntervalSince1970) }
        let seatNames = ["claude": "Claude", "codex": "Codex", "grok": "Grok", "eve": "Eve", "remote-hedy": "Hedy"]
        func rows(_ book: UsageBook, models: [String: String] = [:], providers: [UsageProvider] = UsageProvider.all, now: Date = reading) -> [UsageRow] {
            UsageRow.rows(book, providers: providers, model: { models[$0] }, name: { seatNames[$0] ?? $0 }, now: now)
        }

        // MARK: 1. Rows and order
        print("== 1. Rows and order")
        let empty = rows(UsageBook())
        // grok-parity-1: SpaceXSI is named only once Grok is known to be the user's (connected or signed in).
        check(empty.map(\.provider.name) == ["Anthropic", "OpenAI"], "nothing reported yet: Anthropic and OpenAI rows in their usual order; no SpaceXSI row before Grok connects")
        check(empty.allSatisfy { !$0.reported && $0.detail(now: reading) == "Not reported" && $0.readingLine(now: reading) == nil && $0.failureLine(now: reading) == nil }, "each says Not reported, with no reading time and no failure line")
        var book = UsageBook()
        book.absorb(detail("claude", [weekly(18, resets: friday), fiveHours(71)], readAt: reading), at: reading, refresh: true)
        book.absorb(detail("codex", [weekly(62), fiveHours(88)], readAt: reading), at: reading, refresh: true)
        book.absorb(detail("grok", [UsageWindow(label: "Weekly", remainingPercent: 40, resetsAt: nil)], readAt: reading), at: reading, refresh: true)
        var shown = rows(book)
        check(shown.map(\.provider.name) == ["Anthropic", "SpaceXSI", "OpenAI"], "most critical first: 18% (Anthropic), then 40% (SpaceXSI), then 62% (OpenAI) (got \(shown.map(\.provider.name)))")
        check(shown[0].detail(now: reading) == "Weekly · 18% left · resets Fri", "the window with the least left, labeled: \"\(shown[0].detail(now: reading))\"")
        check(shown[0].summary == "Anthropic · Claude · Weekly · 18% left", "the row names its seat: \"\(shown[0].summary)\"")
        check(shown[2].window?.label == "Weekly" && shown[2].window?.remainingPercent == 62, "OpenAI shows its tightest window (Weekly 62%, not 5 hours 88%)")
        var partial = UsageBook()
        partial.absorb(detail("codex", [weekly(94)], readAt: reading), at: reading, refresh: true)
        shown = rows(partial)
        check(shown.map(\.provider.name) == ["OpenAI", "Anthropic"] && shown[0].reported && !shown[1].reported,
              "a provider with a reading sorts above ones with none, even at 94% left")
        partial.absorb(detail("claude", [weekly(0)], readAt: reading), at: reading, refresh: true)
        shown = rows(partial)
        let withGrokKnown = UsageRow.rows(partial, name: { seatNames[$0] ?? $0 }, connected: { _ in true }, now: reading)
        check(shown.first?.provider.name == "Anthropic" && withGrokKnown.first?.provider.name == "Anthropic" && withGrokKnown.last?.provider.name == "SpaceXSI" && withGrokKnown.last?.reported == false,
              "0% left is the most critical; Not reported still sorts last and is never treated as critical")
        let expired = UsageWindow(label: "Weekly", remainingPercent: 3, resetsAt: reading.addingTimeInterval(-60).timeIntervalSince1970)
        var stale = UsageBook()
        stale.absorb(detail("claude", [expired, fiveHours(50)], readAt: reading), at: reading, refresh: true)
        check(rows(stale).first { $0.provider.id == "anthropic" }?.window?.label == "5 hours", "a window past its reset never wins over a current one")
        stale = UsageBook(); stale.absorb(detail("claude", [expired], readAt: reading), at: reading, refresh: true)
        let staleRow = rows(stale).first { $0.provider.id == "anthropic" }
        check(staleRow?.stale == true && staleRow?.detail(now: reading) == "Weekly · 3% left · reset passed", "only a past-reset window: kept, marked \"reset passed\" (\(staleRow?.detail(now: reading) ?? "nil"))")
        var broken = UsageBook()
        broken.absorb(detail("claude", [UsageWindow(label: "Weekly", remainingPercent: .nan, resetsAt: nil), UsageWindow(label: "Odd", remainingPercent: 140, resetsAt: nil)], readAt: reading), at: reading, refresh: true)
        check(rows(broken).allSatisfy { !$0.reported }, "unreadable numbers are no reading: never drawn as 0% or 100%")

        // MARK: 2. Seats sharing a provider (Jason's follow-up)
        print("== 2. Seats sharing a provider")
        let eveOnOpenAI = ["eve": "openai-codex/gpt-5.5"]
        var shared = UsageBook()
        shared.absorb(detail("codex", [weekly(94), fiveHours(97)], readAt: reading), at: reading, refresh: true)
        shared.absorb(detail("eve", [], account: "Local OpenClaw Gateway connected"), at: reading, refresh: true)
        var openAI = rows(shared, models: eveOnOpenAI).first { $0.provider.id == "openai" }
        check(openAI?.summary == "OpenAI · Codex · Weekly · 94% left", "Codex reported, Eve (also on OpenAI) reported nothing: \"\(openAI?.summary ?? "nil")\"")
        check(openAI?.reported == true && openAI?.seat == "codex", "a seat with no reading never pulls the row down to Not reported")
        shared.absorb(detail("eve", [], status: .unavailable), at: later, refresh: true)
        openAI = rows(shared, models: eveOnOpenAI, now: later).first { $0.provider.id == "openai" }
        check(openAI?.summary == "OpenAI · Codex · Weekly · 94% left" && openAI?.failureLine(now: later) == nil, "Eve's check failing doesn't touch Codex's row or add a failure line to it")
        shared.absorb(detail("eve", [weekly(40, resets: friday)], account: "Local OpenClaw Gateway connected", readAt: later), at: later, refresh: true)
        openAI = rows(shared, models: eveOnOpenAI, now: later).first { $0.provider.id == "openai" }
        check(openAI?.summary == "OpenAI · Eve · Weekly · 40% left" && openAI?.readingLine(now: later) == "Checked " + UsageRow.time(later),
              "when both seats report, the tightest window wins and names its seat: \"\(openAI?.summary ?? "nil")\"")
        openAI = rows(shared, models: ["eve": "anthropic/claude-sonnet-5-5"], now: later).first { $0.provider.id == "openai" }
        let anthropic = rows(shared, models: ["eve": "anthropic/claude-sonnet-5-5"], now: later).first { $0.provider.id == "anthropic" }
        check(openAI?.seat == "codex" && anthropic?.summary == "Anthropic · Eve · Weekly · 40% left", "a seat follows the provider its model names (Eve on a Claude model counts under Anthropic)")
        openAI = rows(shared, models: [:], now: later).first { $0.provider.id == "openai" }
        check(openAI?.seat == "codex" && rows(shared, models: [:], now: later).filter { $0.seat == "eve" }.isEmpty, "a seat whose provider nothing says adds to no row")
        check(UsageProvider.provider(for: "remote-hedy", model: "openrouter/openai/gpt-5.4")?.id == "openai"
              && UsageProvider.provider(for: "remote-hedy", model: "xai/grok-4.2")?.id == "spacexsi"
              && UsageProvider.provider(for: "remote-hedy", model: "claude-opus-5-5")?.id == "anthropic"
              && UsageProvider.provider(for: "remote-hedy", model: "openrouter/auto") == nil
              && UsageProvider.provider(for: "remote-hedy", model: nil) == nil
              && UsageProvider.provider(for: "codex", model: "anthropic/claude")?.id == "openai",
              "model names map seats to providers; fixed seats keep their own provider")
        var twoEmpty = UsageBook()
        twoEmpty.absorb(detail("codex", [], readAt: reading), at: reading, refresh: true)
        twoEmpty.absorb(detail("eve", [], account: "gateway"), at: reading, refresh: true)
        check(rows(twoEmpty, models: eveOnOpenAI).first { $0.provider.id == "openai" }?.reported == false, "when no seat on a provider reported, the row says Not reported")

        // MARK: 3. A failed refresh keeps the last good reading
        print("== 3. Failed refresh")
        var kept = UsageBook()
        kept.absorb(detail("claude", [weekly(18, resets: friday)], readAt: reading), at: reading, refresh: true)
        kept.absorb(detail("claude", [], status: .unavailable), at: later, refresh: true)
        var claudeRow = rows(kept, now: later).first { $0.provider.id == "anthropic" }
        check(claudeRow?.window?.remainingPercent == 18 && claudeRow?.readingLine(now: later) == "Checked " + UsageRow.time(reading),
              "a refresh that couldn't reach Claude keeps the 1:42 reading (\(claudeRow?.readingLine(now: later) ?? "nil"))")
        check(claudeRow?.failureLine(now: later) == "Couldn't refresh · " + UsageRow.time(later) && claudeRow?.old == true, "and says \"\(claudeRow?.failureLine(now: later) ?? "nil")\", its bar drawn faded")
        kept = UsageBook()
        kept.absorb(detail("claude", [weekly(18)], readAt: reading), at: reading, refresh: true)
        kept.absorb(detail("claude", [], readAt: later), at: later, refresh: true)
        claudeRow = rows(kept, now: later).first { $0.provider.id == "anthropic" }
        check(claudeRow?.window?.remainingPercent == 18 && claudeRow?.failureLine(now: later) != nil, "a signed-in answer without meters is a failed refresh too: old reading kept, marked")
        kept = UsageBook()
        kept.absorb(detail("claude", [weekly(18)], readAt: reading), at: reading, refresh: true)
        kept.refreshFailed(["claude", "codex"], at: later)
        claudeRow = rows(kept, now: later).first { $0.provider.id == "anthropic" }
        check(claudeRow?.failureLine(now: later) == "Couldn't refresh · " + UsageRow.time(later) && kept.seat("codex") == nil,
              "a refresh that timed out marks only seats that had a reading")
        kept.absorb(detail("claude", [weekly(16)], readAt: later.addingTimeInterval(60)), at: later.addingTimeInterval(60), refresh: true)
        claudeRow = rows(kept, now: later).first { $0.provider.id == "anthropic" }
        check(claudeRow?.window?.remainingPercent == 16 && claudeRow?.failureLine(now: later) == nil && claudeRow?.old == false, "the next good reading replaces it and clears the failure line")
        var check2 = UsageBook()
        check2.absorb(detail("grok", [weekly(40)], account: "Signed in", readAt: reading), at: reading, refresh: true)
        check2.absorb(detail("grok", [], account: "Signed in"), at: later, refresh: false)
        check(check2.seat("grok")?.failedAt == nil && check2.seat("grok")?.reading?.windows.first?.remainingPercent == 40,
              "a connection check without meters (Grok's never has any) is not a failed usage refresh")
        check2.absorb(detail("grok", [], status: .unavailable), at: later, refresh: false)
        check(check2.seat("grok")?.failedAt == nil, "nor is a connection check that couldn't reach the account")

        // MARK: 4. Sign-out and account switch
        print("== 4. Sign-out and account switch")
        var account = UsageBook()
        account.absorb(detail("claude", [weekly(18)], account: "first@example.invalid", readAt: reading), at: reading, refresh: true)
        account.refreshFailed(["claude"], at: later)
        account.absorb(detail("claude", [], status: .signedOut), at: later, refresh: false)
        // grok-parity-1: the reading and its failure line go; why stays ("Signed out"), so the row says it.
        let signedOutRow = rows(account, now: later).first { $0.provider.id == "anthropic" }
        check(account.seat("claude")?.reading == nil && account.seat("claude")?.account == nil && signedOutRow?.reported == false && signedOutRow?.detail(now: later) == "Signed out",
              "a sign-out (seen even by a connection check) clears the reading and its failure line, and the row says \"\(signedOutRow?.detail(now: later) ?? "nil")\"")
        account.absorb(detail("claude", [weekly(18)], account: "first@example.invalid", readAt: reading), at: reading, refresh: true)
        account.absorb(detail("claude", [], account: "second@example.invalid"), at: later, refresh: true)
        claudeRow = rows(account, now: later).first { $0.provider.id == "anthropic" }
        check(claudeRow?.reported == false && claudeRow?.detail(now: later) == "Couldn't refresh Claude usage" && claudeRow?.failureLine(now: later) == "Tried " + UsageRow.time(later),
              "a different account with no meters yet: the first account's reading is gone; the row says the refresh brought none (\(claudeRow?.detail(now: later) ?? "nil"))")
        account.absorb(detail("claude", [weekly(18)], account: "first@example.invalid", readAt: reading), at: reading, refresh: true)
        account.refreshFailed(["claude"], at: later)
        account.absorb(detail("claude", [weekly(77)], account: "second@example.invalid", readAt: later), at: later, refresh: false)
        claudeRow = rows(account, now: later).first { $0.provider.id == "anthropic" }
        check(claudeRow?.window?.remainingPercent == 77 && claudeRow?.failureLine(now: later) == nil && account.seat("claude")?.account == "second@example.invalid",
              "a different account's reading replaces the old one outright")
        account.absorb(detail("claude", [], status: .missing), at: later, refresh: true)
        check(account.seat("claude")?.reading == nil && rows(account, now: later).first { $0.provider.id == "anthropic" }?.detail(now: later) == "Connector not installed", "a teammate whose tool is gone clears too, and says so")

        // MARK: 5. Reading time
        print("== 5. Reading time")
        var timed = UsageBook()
        timed.absorb(detail("claude", [weekly(30)], readAt: reading), at: later, refresh: true)
        check(rows(timed, now: later).first { $0.provider.id == "anthropic" }?.readingLine(now: later) == "Checked " + UsageRow.time(reading),
              "\"Checked\" is when the provider gave the numbers, not when Silkwire asked")
        let nextDay = reading.addingTimeInterval(86_400)
        check(rows(timed, now: nextDay).first { $0.provider.id == "anthropic" }?.readingLine(now: nextDay) == "Checked " + reading.formatted(.dateTime.month(.abbreviated).day()) + ", " + UsageRow.time(reading),
              "a reading from an earlier day carries its date, so it never passes for today's")
        timed.absorb(detail("claude", [weekly(55)], readAt: reading.addingTimeInterval(-600)), at: later, refresh: false)
        check(timed.seat("claude")?.reading?.windows.first?.remainingPercent == 30, "an older reading (from a connection check) never replaces a newer one")
        var undated = UsageBook()
        var plain = detail("codex", [weekly(50)]); plain.checkedAt = reading
        undated.absorb(plain, at: later, refresh: false)
        check(undated.seat("codex")?.reading?.readAt == reading, "without its own reading time, a reading is dated by its check")
        let fri = UsageRow.resetText(friday, now: reading), today = UsageRow.resetText(reading.addingTimeInterval(3600).timeIntervalSince1970, now: reading)
        let farDate = reading.addingTimeInterval(20 * 86_400), far = UsageRow.resetText(farDate.timeIntervalSince1970, now: reading)
        check(fri == "resets " + Date(timeIntervalSince1970: friday).formatted(.dateTime.weekday(.abbreviated)), "resets this week: the weekday (\(fri ?? "nil"))")
        check(today == "resets " + UsageRow.time(reading.addingTimeInterval(3600)), "resets later today: the time (\(today ?? "nil"))")
        check(far == "resets " + farDate.formatted(.dateTime.month(.abbreviated).day()) && far != fri, "resets further out: month and day, in the Mac's own order (\(far ?? "nil"))")

        // MARK: 6. Interval
        print("== 6. Interval")
        check(UsageCheckInterval.allCases.map(\.title) == ["15 min", "1 hr", "3 hr", "6 hr"] && UsageCheckInterval.standard == .hour, "choices 15 min / 1 hr / 3 hr / 6 hr; 1 hr is the default")
        check(UsageCheckInterval.saved(999) == .hour && UsageCheckInterval.saved(180) == .threeHours, "an unknown saved value falls back to 1 hr")
        check(UsageCheckInterval.due(lastAttempt: nil, interval: .hour, now: reading), "never read: due now")
        check(!UsageCheckInterval.due(lastAttempt: reading.addingTimeInterval(-59 * 60), interval: .hour, now: reading)
              && UsageCheckInterval.due(lastAttempt: reading.addingTimeInterval(-60 * 60), interval: .hour, now: reading)
              && UsageCheckInterval.due(lastAttempt: reading.addingTimeInterval(-15 * 60), interval: .quarterHour, now: reading)
              && !UsageCheckInterval.due(lastAttempt: reading.addingTimeInterval(-5 * 3600), interval: .sixHours, now: reading),
              "due once the chosen interval has passed since the last try")
        check(UsageCheckInterval.due(lastAttempt: reading.addingTimeInterval(3600), interval: .sixHours, now: reading), "a last try in the future (clock change) is due, not waited out")

        // MARK: 7. Open-ended providers
        print("== 7. Open-ended providers")
        let google = UsageProvider(id: "google", name: "Google", agents: [], modelHints: ["google", "gemini"], midnight: ThemeRGB(hex: 0xE3B341), parchment: ThemeRGB(hex: 0x7A5A00))
        var withGoogle = UsageBook()
        withGoogle.absorb(detail("remote-hedy", [weekly(12)], account: "gateway", readAt: reading), at: reading, refresh: true)
        let fourRows = rows(withGoogle, models: ["remote-hedy": "google/gemini-3-pro"], providers: UsageProvider.all + [google])
        check(fourRows.map(\.provider.name) == ["Google", "Anthropic", "OpenAI"] && fourRows[0].summary == "Google · Hedy · Weekly · 12% left",
              "a new provider is one more entry: its row appears and sorts like the others (\(fourRows.map(\.summary)))")

        // MARK: 8. Colors
        print("== 8. Colors")
        let fills = UsageProvider.all.flatMap { [$0.midnight, $0.parchment] }
        check(Set(fills.map { "\($0.red),\($0.green),\($0.blue)" }).count == fills.count, "every provider has its own color in each theme")
        for provider in UsageProvider.all {
            let dark = ThemeRGB.contrast(provider.midnight, UsageProvider.onBarMidnight), light = ThemeRGB.contrast(provider.parchment, UsageProvider.onBarParchment)
            check(dark >= 4.5 && light >= 4.5, "\(provider.name): percent text on its bar is readable (Midnight \(String(format: "%.1f", dark)):1, Parchment \(String(format: "%.1f", light)):1)")
            let trackDark = ThemeRGB.contrast(ThemePalette.midnight.ink, ThemePalette.midnight.sidebar), trackLight = ThemeRGB.contrast(ThemePalette.parchment.ink, ThemePalette.parchment.sidebar)
            check(trackDark >= 4.5 && trackLight >= 4.5, "\(provider.name): percent text past a short fill sits on the track in ink (\(String(format: "%.1f", trackDark)):1 / \(String(format: "%.1f", trackLight)):1)")
        }
        let orange = UsageProvider.all[0], blue = UsageProvider.all[1]
        check(orange.midnight.red > orange.midnight.blue && orange.parchment.red > orange.parchment.blue && blue.midnight.blue > blue.midnight.red && blue.parchment.blue > blue.parchment.red,
              "Anthropic is orange and OpenAI is blue, in both themes")

        // MARK: 9. Grok
        print("== 9. Grok's usage answer (_x.ai/billing)")
        let answer: [String: Any] = ["config": ["creditUsagePercent": 23.5, "currentPeriod": ["start": "2026-11-28T00:00:00Z", "end": "2026-12-05T00:00:00Z"]],
                                     "on_demand_enabled": false, "subscription_tier": "SuperGrok"]
        let plan = GrokPlanUsage.reading(answer)
        let end = ISO8601DateFormatter().date(from: "2026-12-05T00:00:00Z")!.timeIntervalSince1970
        check(plan.windows == [UsageWindow(label: "Weekly", remainingPercent: 76.5, resetsAt: end)] && plan.tier == "SuperGrok",
              "BillingConfigResponse: creditUsagePercent 23.5 over a 7-day period is Weekly, 76.5% left, resetting at the period's end")
        check(GrokPlanUsage.reading(answer["config"]).windows.first?.remainingPercent == 76.5, "a bare BillingConfig reads the same")
        // grok-parity-1: grok 1.0.104's live shape (Dec 5): milliseconds and "+00:00", and a period type.
        let live = GrokPlanUsage.reading(["config": ["billingPeriodEnd": "2026-12-11T01:37:16.965+00:00", "billingPeriodStart": "2026-12-04T01:37:16.965+00:00", "creditUsagePercent": 2.0,
                                                     "currentPeriod": ["end": "2026-12-11T01:37:16.965+00:00", "start": "2026-12-04T01:37:16.965+00:00", "type": "USAGE_PERIOD_TYPE_WEEKLY"],
                                                     "isUnifiedBillingUser": true, "prepaidBalance": ["val": 0]], "subscription_tier": "SuperGrok Fixture"])
        check(live.windows.count == 1 && live.windows[0].label == "Weekly" && live.windows[0].remainingPercent == 98 && abs((live.windows[0].resetsAt ?? 0) - 1_796_953_036.965) < 0.01,
              "grok 1.0.104's answer: 2.0% used → Weekly, 98% left, resetting at currentPeriod.end (\(live.windows))")
        check(GrokPlanUsage.label(type: "USAGE_PERIOD_TYPE_MONTHLY") == "Monthly" && GrokPlanUsage.label(type: "USAGE_PERIOD_TYPE_DAILY") == "Daily" && GrokPlanUsage.label(type: "USAGE_PERIOD_TYPE_UNKNOWN") == nil,
              "the period type names the window; an unknown type falls back to the period's length")
        let monthly = GrokPlanUsage.reading(["creditUsagePercent": 90, "currentPeriod": ["start": 1_793_577_600_000, "end": 1_796_169_600_000]])
        check(monthly.windows.first?.label == "Monthly" && monthly.windows.first?.remainingPercent == 10 && monthly.windows.first?.resetsAt == 1_796_169_600,
              "millisecond times and a 30-day period: Monthly, 10% left")
        check(GrokPlanUsage.reading(["config": ["prepaidBalance": 12]]).windows.isEmpty && GrokPlanUsage.reading(["config": ["creditUsagePercent": 140]]).windows.isEmpty
              && GrokPlanUsage.reading(nil).windows.isEmpty && GrokPlanUsage.reading("No billing data available.").windows.isEmpty,
              "no percent, an impossible one, or no answer: no meter (never 0% or 100%)")
        check(GrokPlanUsage.label(start: nil, end: end) == "Billing period" && GrokPlanUsage.label(start: end - 86_400, end: end) == "Daily", "a period of unknown or other length keeps a plain name")

        func line(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }
        func feed(_ rpc: inout GrokBuildRPC, _ object: [String: Any]) throws -> [GrokBuildRPC.Event] {
            try rpc.receive(JSONSerialization.data(withJSONObject: object) + Data([10]))
        }
        var rpc = GrokBuildRPC()
        check((try? rpc.billing()) == nil, "no usage request before the helper is connected")
        let initialize = line(try rpc.start())
        let initEvents = try feed(&rpc, ["jsonrpc": "2.0", "id": initialize["id"]!, "result": ["protocolVersion": 1, "authMethods": [["id": "cached_token"]], "agentCapabilities": [:] as [String: Any]]])
        guard case .send(let authPacket)? = initEvents.first else { throw nativeFailure("no authenticate packet") }
        _ = try feed(&rpc, ["jsonrpc": "2.0", "id": line(authPacket)["id"]!, "result": [:] as [String: Any]])
        check(rpc.state == .connected && rpc.sessionID == nil, "connected with no session")
        let billing = line(try rpc.billing())
        check(billing["method"] as? String == "_x.ai/billing" && (billing["params"] as? [String: Any])?.isEmpty == true && billing["id"] != nil,
              "the usage request is _x.ai/billing (spelled out here) with empty params: not session/new, not session/prompt")
        let answered = try feed(&rpc, ["jsonrpc": "2.0", "id": billing["id"]!, "result": answer])
        check(answered == [.billing(plan)] && rpc.state == .connected && rpc.sessionID == nil, "the answer is a plan reading; the helper is still just connected (no session made)")
        let again = line(try rpc.billing())
        let refused = try feed(&rpc, ["jsonrpc": "2.0", "id": again["id"]!, "error": ["code": -32601, "message": "Method not found"]])
        check(refused == [.billingRefused(-32601)] && rpc.state == .connected, "a helper without the method refuses it; the helper stays usable")
        let session = line(try rpc.createSession(cwd: "/private/tmp/usage-fixture"))
        check(session["method"] as? String == "session/new", "after a refused usage read the helper can still open a session as before")

        // MARK: 10. The store's own refresh
        print("== 10. Store refresh")
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SidebarUsage-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        var project = Project(); project.name = "Usage fixture"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: WorkspacePreferences())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in ScriptedUsageTransport(agent: agent) }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        func settle(_ label: String) async throws {
            let deadline = Date().addingTimeInterval(10)
            while store.usageLoading { guard Date() < deadline else { throw nativeFailure("usage read never finished: " + label) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        let connectionsBefore = store.connectionDetails.count
        ScriptedUsageTransport.answers = ["claude": detail("claude", [weekly(18, resets: friday)], readAt: reading),
                                          "codex": detail("codex", [weekly(94)], readAt: reading),
                                          "eve": detail("eve", [], account: "Local OpenClaw Gateway connected")]
        store.refreshUsage()
        check(store.usageLoading && store.usageBook.lastAttempt != nil, "Refresh starts a usage read and records the attempt")
        try await settle("first")
        check(Set(ScriptedUsageTransport.reads) == Set(agents), "every teammate was asked for usage (\(ScriptedUsageTransport.reads.sorted()))")
        check(ScriptedUsageTransport.prompts == 0, "no chat prompt was sent to read usage")
        check(store.connectionDetails.count == connectionsBefore && !store.connectionsLoading, "the usage read is not a connection check: the account list wasn't emptied or reloaded")
        var storeRows = UsageRow.rows(store.usageBook, model: { ["eve": "openai/gpt-5.5"][$0] }, name: { seatNames[$0] ?? $0 }, now: reading)
        check(storeRows.map(\.summary) == ["Anthropic · Claude · Weekly · 18% left", "OpenAI · Codex · Weekly · 94% left"],
              "the store's book draws the corner: \(storeRows.map(\.summary))")
        ScriptedUsageTransport.answers["claude"] = detail("claude", [], status: .unavailable)
        ScriptedUsageTransport.answers["codex"] = nil   // throws
        store.refreshUsage()
        try await settle("second")
        storeRows = UsageRow.rows(store.usageBook, name: { seatNames[$0] ?? $0 }, now: reading)
        check(storeRows.prefix(2).allSatisfy { $0.reported && $0.failureLine(now: reading)?.hasPrefix("Couldn't refresh · ") == true && $0.readingLine(now: reading) == "Checked " + UsageRow.time(reading) },
              "a refresh that failed (one couldn't check, one threw) keeps both last readings, each marked \"Couldn't refresh\"")
        ConversationStore.usageReadLimit = 0.5
        ScriptedUsageTransport.hang = ["claude"]
        ScriptedUsageTransport.answers["claude"] = detail("claude", [weekly(10)], readAt: Date())
        ScriptedUsageTransport.answers["codex"] = detail("codex", [weekly(90)], readAt: Date())
        store.refreshUsage()
        try await settle("timeout")
        let claudeSeat = store.usageBook.seat("claude"), codexSeat = store.usageBook.seat("codex")
        check(claudeSeat?.reading?.windows.first?.remainingPercent == 18 && claudeSeat?.failedAt != nil && codexSeat?.reading?.windows.first?.remainingPercent == 90 && codexSeat?.failedAt == nil,
              "a teammate that doesn't answer in time keeps its reading, marked; the one that answered is updated")
        ScriptedUsageTransport.hang = []
        ScriptedUsageTransport.answers["claude"] = detail("claude", [], status: .signedOut)
        store.refreshUsage()
        try await settle("signed out")
        check(store.usageBook.seat("claude")?.reading == nil && UsageRow.rows(store.usageBook, now: reading).first { $0.provider.id == "anthropic" }?.reported == false,
              "signing out clears Anthropic's reading in the store")

        // MARK: 11. Sidebar
        print("== 11. Sidebar")
        let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        guard let sidebarStart = app.range(of: "private var sidebar: some View {"), let sidebarEnd = app.range(of: "private func rooms(_ project: Project)", range: sidebarStart.upperBound..<app.endIndex) else {
            throw nativeFailure("sidebar body not found")
        }
        let sidebar = String(app[sidebarStart.lowerBound..<sidebarEnd.lowerBound])
        // Sidebar fix 1 (Jason's mockup, Dec 3): Ari is back, alone, on the header's divider line.
        let ariAt = sidebar.range(of: "AriOnDivider(lineY: sidebarDividerY, reduceMotion: store.preferences.reduceMotion)"), projectsAt = sidebar.range(of: "Text(\"PROJECTS\")")
        check(ariAt != nil && projectsAt != nil && ariAt!.lowerBound < projectsAt!.lowerBound, "Ari is at the top of the sidebar, above the Projects")
        check(!sidebar.contains("AriOnWire") && !sidebar.contains("AriWalkingMark") && !sidebar.contains("AriSidebarMark") && !sidebar.contains("SilkwireWordmark") && !sidebar.contains("SILKWIRE"),
              "no wordmark: not the stacked mark, not the walking mark, not Ari on her wire, no SILKWIRE text")
        let ariSource = try String(contentsOfFile: "Sources/Silkwire/AriOnWire.swift", encoding: .utf8)
        guard let divStart = ariSource.range(of: "struct AriOnDivider: View {"), let divEnd = ariSource.range(of: "extension AriSidebar {", range: divStart.upperBound..<ariSource.endIndex) else { throw nativeFailure("AriOnDivider not found") }
        let divider = String(ariSource[divStart.lowerBound..<divEnd.lowerBound])
        check(divider.contains("kind: .strand") && divider.contains("strand: false") && !divider.contains("drawWire") && !divider.contains("drawWord") && !divider.contains("wordLayout"),
              "Ari is drawn alone: her mark without the word, and without her web line (strand: false)")
        check(sidebar.contains(".overlay(alignment: .bottom) { Rectangle().fill(SilkwireTheme.line).frame(height: AriSidebar.dividerThickness) }") && AriSidebar.dividerThickness == 1
              && app.contains(".overlay(alignment: .bottom) { Rectangle().fill(SilkwireTheme.line).frame(height: 1) }"),
              "the line under her is the room header's divider (SilkwireTheme.line, 1 pt), not a wire of her own")
        check(app.contains(".onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { headerRowBottom = $0 }")
              && app.contains("let measured = row + SiloLayout.headerVerticalPadding - top"), "it runs at the header's divider height, measured in the window")
        for width: CGFloat in [236, 293, 350] {
            let mark = AriMarkLayout(kind: .strand, finish: .midnight, violet: true, small: true)
            let lineY = SiloLayout.headerRowHeight + 2 * SiloLayout.headerVerticalPadding
            let place = AriSidebar.dividerPlacement(width: width, lineY: lineY, mark: mark)
            let feet = place.minY + -mark.viewBox.minY * place.height / mark.viewBox.height
            check(abs(place.midX - width / 2) < 0.01 && abs(feet - (lineY - 0.5)) < 0.01 && lineY >= AriSidebar.heightAboveDivider(mark: mark) && mark.word == nil,
                  "\(Int(width)) pt sidebar: Ari centred (\(String(format: "%.1f", place.midX)) of \(Int(width))), her feet on the line's centre, room above her")
        }
        check(!app.contains("Find a Project or room") && !app.contains("Find words inside a room with ⌘F") && !app.contains("projectSearch"),
              "the sidebar's Find field and its ⌘F hint are gone")
        check(sidebar.contains("Text(\"PROJECTS\")") && sidebar.contains("sidebarFooter") && app.contains("SubscriptionHUD(store: store)"), "Projects and the footer with the Usage corner remain")
        check(app.contains(".keyboardShortcut(\"f\", modifiers: .command)"), "⌘F is still bound (unchanged by this pass)")

        print("SidebarUsageTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
