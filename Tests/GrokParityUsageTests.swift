import Foundation
import AppKit

/// grok-parity-1 Part A (Dec 5): how the Usage corner shows Grok.
//  1. With a number: grok 1.0.104's live answer becomes "Weekly · N% left · resets …", the reset
//     worded by the same function as Claude's and Codex's, from currentPeriod.end.
//  2. With a reason: a refresh with no number keeps why (UsageBook), and the row says it.
//  3. Cause unknown: "Couldn't refresh Grok usage".
//  4. Stale: a kept number says when it was checked (with the date once it's not today), its bar is
//     faded, and the failed refresh says when and why.
//  5. No SpaceXSI row until Grok is known: not before connecting, not after a cancelled sign-in
//     (signed-out answer), not after a check that couldn't run; yes once connected or signed in.
//  6. The same through the store: refreshUsage with a scripted Grok, rows drawn with the store's
//     own `usageKnowsConnected`.
@MainActor private final class ScriptedGrokUsage: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    static var answers: [String: ConnectionDetail] = [:]
    init(agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { throw nativeFailure("never connects") }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("no connection checks here") }
    func usageDetail() async throws -> ConnectionDetail {
        guard let answer = Self.answers[agent] else { throw nativeFailure("scripted: no answer") }
        return answer
    }
}

@main struct GrokParityUsageTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        var calendar = Calendar.current; calendar.timeZone = .current
        // 1:42 PM on Sat Dec 5 2026, local time.
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 13, minute: 42))!
        let later = now.addingTimeInterval(3600)
        let end = 1_796_953_036.965   // 2026-12-11T01:37:16.965+00:00
        let live: [String: Any] = ["config": ["billingPeriodEnd": "2026-12-11T01:37:16.965+00:00", "billingPeriodStart": "2026-12-04T01:37:16.965+00:00", "creditUsagePercent": 3.0,
                                              "currentPeriod": ["end": "2026-12-11T01:37:16.965+00:00", "start": "2026-12-04T01:37:16.965+00:00", "type": "USAGE_PERIOD_TYPE_WEEKLY"],
                                              "isUnifiedBillingUser": true, "prepaidBalance": ["val": 0]], "subscription_tier": "SuperGrok Fixture"]
        func grok(_ windows: [UsageWindow], status: ConnectorStatus = .confirmed, note: String? = nil, readAt: Date? = nil) -> ConnectionDetail {
            var value = ConnectionDetail(agent: "grok", installed: status != .missing, signedIn: status == .confirmed, account: status == .confirmed ? "Signed in" : status.label,
                                         model: "", effort: "", speed: "", permissions: "", usage: windows, models: [], note: note, accountStatus: status)
            value.usageReadAt = readAt; value.checkedAt = readAt
            return value
        }
        let named = ["grok": "Grok", "claude": "Claude", "codex": "Codex"]
        func spaceXSI(_ book: UsageBook, at: Date, connected: ((String) -> Bool)? = nil) -> UsageRow? {
            UsageRow.rows(book, name: { named[$0] ?? $0 }, connected: connected, now: at).first { $0.provider.id == "spacexsi" }
        }

        // MARK: 1. With a number
        print("== 1. With a number")
        let windows = GrokPlanUsage.reading(live).windows
        var book = UsageBook()
        book.absorb(grok(windows, note: GrokPlanUsage.billingNote, readAt: now), at: now, refresh: true)
        let row = spaceXSI(book, at: now)
        let reset = UsageRow.resetText(end, now: now)
        check(row?.summary == "SpaceXSI · Grok · Weekly · 97% left", "3.0% used shows as \"\(row?.summary ?? "nil")\"")
        check(reset != nil && row?.detail(now: now) == "Weekly · 97% left · " + reset!, "the reset comes from currentPeriod.end: \"\(row?.detail(now: now) ?? "nil")\"")
        var claudeBook = UsageBook()
        claudeBook.absorb(ConnectionDetail(agent: "claude", installed: true, signedIn: true, account: "c@example.invalid", model: "", effort: "", speed: "", permissions: "",
                                           usage: [UsageWindow(label: "Weekly", remainingPercent: 97, resetsAt: end)], models: [], note: nil, usageReadAt: now, accountStatus: .confirmed), at: now, refresh: true)
        let claudeDetail = UsageRow.rows(claudeBook, now: now).first { $0.provider.id == "anthropic" }?.detail(now: now)
        check(claudeDetail == row?.detail(now: now), "worded exactly as Claude's row with the same window and reset (\(claudeDetail ?? "nil"))")
        check(row?.readingLine(now: now) == "Checked " + UsageRow.time(now) && row?.failureLine(now: now) == nil && row?.old == false && row?.reason == nil,
              "fresh: \"\(row?.readingLine(now: now) ?? "nil")\", no failure line, bar not faded")

        // MARK: 2. With a reason
        print("== 2. With a reason")
        var why = UsageBook()
        why.absorb(grok([], note: GrokPlanUsage.notSupportedNote, readAt: now), at: now, refresh: true)
        var reasonRow = spaceXSI(why, at: now)
        check(reasonRow?.reported == false && reasonRow?.detail(now: now) == "This Grok version doesn't report usage. Update Grok, then refresh.",
              "no number: the row says why (\"\(reasonRow?.detail(now: now) ?? "nil")\")")
        check(reasonRow?.summary == "SpaceXSI · Grok · This Grok version doesn't report usage. Update Grok, then refresh." && reasonRow?.failureLine(now: now) == "Tried " + UsageRow.time(now),
              "its summary names the seat, and the time of the try (\(reasonRow?.failureLine(now: now) ?? "nil"))")
        check(why.seat("grok")?.note == GrokPlanUsage.notSupportedNote, "UsageBook keeps the note")
        why.absorb(grok([], status: .unavailable, note: GrokPlanUsage.timedOutNote), at: later, refresh: true)
        reasonRow = spaceXSI(why, at: later)
        check(reasonRow?.detail(now: later) == "Grok's usage check didn't finish.", "a check that didn't finish says so")
        why.absorb(grok([], status: .signedOut, note: GrokPlanUsage.signedOutNote), at: later, refresh: true)
        check(spaceXSI(why, at: later)?.detail(now: later) == "Signed out of Grok.", "a sign-out after Grok was known: the row stays and says \"Signed out of Grok.\"")

        // MARK: 3. Cause unknown
        print("== 3. Cause unknown")
        var unknown = UsageBook()
        unknown.absorb(grok([], note: nil, readAt: now), at: now, refresh: true)
        check(spaceXSI(unknown, at: now)?.detail(now: now) == "Couldn't refresh Grok usage", "no note: \"\(spaceXSI(unknown, at: now)?.detail(now: now) ?? "nil")\"")
        unknown = UsageBook()
        unknown.absorb(grok([], note: GrokPlanUsage.noNumberNote), at: now, refresh: true)
        unknown.refreshFailed(["grok"], at: later)
        check(spaceXSI(unknown, at: later)?.detail(now: later) == "Couldn't refresh Grok usage" && unknown.seat("grok")?.note == nil,
              "a refresh that never answered replaces an old reason with the unknown one (an old reason would be a guess)")

        // MARK: 4. Stale
        print("== 4. Stale")
        var stale = UsageBook()
        stale.absorb(grok(windows, note: GrokPlanUsage.billingNote, readAt: now), at: now, refresh: true)
        stale.absorb(grok([], note: GrokPlanUsage.refusedNote(-32603)), at: later, refresh: true)
        var old = spaceXSI(stale, at: later)
        check(old?.window?.remainingPercent == 97 && old?.old == true, "a failed refresh keeps the last number, drawn faded")
        check(old?.readingLine(now: later) == "Checked " + UsageRow.time(now) && old?.failureLine(now: later) == "Couldn't refresh · " + UsageRow.time(later),
              "it says when it was checked and when the refresh failed (\(old?.readingLine(now: later) ?? "nil"); \(old?.failureLine(now: later) ?? "nil"))")
        check(old?.note == "Grok refused the usage request (error -32603).", "and keeps why, for the tooltip and VoiceOver (\(old?.note ?? "nil"))")
        let tomorrow = now.addingTimeInterval(86_400)
        old = spaceXSI(stale, at: tomorrow)
        check(old?.readingLine(now: tomorrow) == "Checked " + now.formatted(.dateTime.month(.abbreviated).day()) + ", " + UsageRow.time(now),
              "the next day it carries its date: \"\(old?.readingLine(now: tomorrow) ?? "nil")\"")
        let past = Date(timeIntervalSince1970: end + 3600)
        check(spaceXSI(stale, at: past)?.detail(now: past) == "Weekly · 97% left · reset passed", "past currentPeriod.end: \"reset passed\"")
        stale.absorb(grok(windows, note: GrokPlanUsage.billingNote, readAt: later.addingTimeInterval(60)), at: later.addingTimeInterval(60), refresh: true)
        check(spaceXSI(stale, at: later)?.old == false && stale.seat("grok")?.note == nil && spaceXSI(stale, at: later)?.failureLine(now: later) == nil, "the next good number clears it all")

        // MARK: 5. No SpaceXSI row until Grok is known
        print("== 5. Hidden until Grok is known")
        check(spaceXSI(UsageBook(), at: now) == nil && !UsageRow.rows(UsageBook(), now: now).map(\.provider.name).contains("SpaceXSI"), "a new user: no SpaceXSI anywhere in Usage")
        var cancelled = UsageBook()
        cancelled.absorb(grok([], status: .signedOut, note: GrokPlanUsage.signedOutNote), at: now, refresh: true)
        check(spaceXSI(cancelled, at: now) == nil && cancelled.seat("grok") == nil, "a cancelled sign-in (Grok answers signed out): still no row")
        cancelled.absorb(grok([], status: .unavailable, note: GrokPlanUsage.helperNote), at: now, refresh: true)
        check(spaceXSI(cancelled, at: now) == nil, "a check that couldn't run: still no row")
        check(spaceXSI(cancelled, at: now, connected: { $0 == "grok" })?.detail(now: now) == "Not reported", "once a room has Grok connected: the row appears (Not reported until the first check)")
        cancelled.absorb(grok(windows, note: GrokPlanUsage.billingNote, readAt: now), at: now, refresh: true)
        check(spaceXSI(cancelled, at: now)?.reported == true, "or once Grok's own check answers signed in")
        check(spaceXSI(cancelled, at: now, connected: { _ in false }) == nil, "and the store can still hide it (Grok removed from the team)")
        check(UsageRow.rows(cancelled, connected: { _ in false }, now: now).map(\.provider.name) == ["Anthropic", "OpenAI"], "Anthropic and OpenAI rows are unchanged by this rule")

        // MARK: 6. Through the store
        print("== 6. Store")
        let oldSeat = GrokSeat.current
        defer { GrokSeat.activate(oldSeat) }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("GrokParityUsage-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
        var project = Project(); project.name = "Usage fixture"; project.participants = ["grok"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in ScriptedGrokUsage(agent: agent) }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        func settle(_ label: String) async throws {
            let deadline = Date().addingTimeInterval(10)
            while store.usageLoading { guard Date() < deadline else { throw nativeFailure("usage read never finished: " + label) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        // The store dates failed refreshes by the real clock, so these rows are read at the real time.
        let clock = Date(), storeEnd = clock.addingTimeInterval(3 * 86_400).timeIntervalSince1970
        func storeRow() -> UsageRow? {
            UsageRow.rows(store.usageBook, name: { named[$0] ?? $0 }, connected: { store.usageKnowsConnected($0) }, now: Date()).first { $0.provider.id == "spacexsi" }
        }
        check(agents.contains("grok"), "Grok is on the team in this library")
        check(storeRow() == nil, "before any check: no SpaceXSI row")
        ScriptedGrokUsage.answers = ["grok": grok([], status: .signedOut, note: GrokPlanUsage.signedOutNote)]
        store.refreshUsage(); try await settle("signed out")
        check(storeRow() == nil && !store.usageKnowsConnected("grok"), "Grok on the team but not signed in (a cancelled sign-in): no row")
        ScriptedGrokUsage.answers = ["grok": grok([], note: GrokPlanUsage.notSupportedNote)]
        store.refreshUsage(); try await settle("no number")
        check(storeRow()?.detail(now: Date()) == GrokPlanUsage.notSupportedNote, "signed in without a number: the row appears and says why (\(storeRow()?.detail(now: Date()) ?? "nil"))")
        ScriptedGrokUsage.answers = ["grok": grok([UsageWindow(label: "Weekly", remainingPercent: 97, resetsAt: storeEnd)], note: GrokPlanUsage.billingNote, readAt: clock.addingTimeInterval(-60))]
        store.refreshUsage(); try await settle("number")
        check(storeRow()?.summary == "SpaceXSI · Grok · Weekly · 97% left", "then the number: \(storeRow()?.summary ?? "nil")")
        ScriptedGrokUsage.answers = [:]
        store.refreshUsage(); try await settle("threw")
        check(storeRow()?.window?.remainingPercent == 97 && storeRow()?.old == true && storeRow()?.failureLine(now: Date())?.hasPrefix("Couldn't refresh · ") == true,
              "a refresh that threw keeps the number, faded, marked")

        print("GrokParityUsageTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
