import Foundation

// Shared meter rules: the most constrained readable window, "Checked …" wording, staleness and the
// connection checks' idle refresh. (The sidebar's own rows, by provider, are SidebarUsageTests since
// sidebar-usage-1, which removed the weekly-row choice, pins and "every meter".)
@main struct FuelGaugeTests {
    static func main() {
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            guard condition() else { fatalError("FAIL: \(name)") }
            print("PASS: \(name)")
        }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let later = now.addingTimeInterval(3600).timeIntervalSince1970
        let fiveHour = UsageWindow(label: "5 hours", remainingPercent: 96, resetsAt: later)
        let weekly = UsageWindow(label: "Weekly", remainingPercent: 40, resetsAt: nil)
        check(FuelGauge.mostConstrained([fiveHour, weekly], now: now)?.label == "Weekly", "the window closest to empty is shown")
        check(FuelGauge.mostConstrained([weekly, fiveHour], now: now)?.label == "Weekly", "order of windows does not matter")
        let expired = UsageWindow(label: "Expired", remainingPercent: 5, resetsAt: now.addingTimeInterval(-60).timeIntervalSince1970)
        let broken = UsageWindow(label: "Broken", remainingPercent: -3, resetsAt: nil)
        let impossible = UsageWindow(label: "Impossible", remainingPercent: .nan, resetsAt: nil)
        check(FuelGauge.mostConstrained([fiveHour, expired, broken, impossible], now: now)?.label == "5 hours", "expired or invalid readings never win")
        check(FuelGauge.mostConstrained([], now: now) == nil, "no readings shows nothing rather than a guess")
        check(FuelGauge.mostConstrained([expired, broken], now: now) == nil, "only invalid readings shows nothing")

        check(FuelGauge.checkedLabel(nil, now: now) == "Not checked yet", "never checked")
        check(FuelGauge.checkedLabel(now.addingTimeInterval(-20), now: now) == "Checked just now", "seconds ago")
        check(FuelGauge.checkedLabel(now.addingTimeInterval(-5 * 60 - 10), now: now) == "Checked 5 min ago", "minutes ago")
        check(FuelGauge.checkedLabel(now.addingTimeInterval(-2 * 3600 - 5), now: now) == "Checked 2 hr ago", "hours ago")
        check(FuelGauge.checkedLabel(now.addingTimeInterval(-3 * 86400), now: now) == "Checked 3 d ago", "days ago")
        check(FuelGauge.checkedLabel(now.addingTimeInterval(30), now: now) == "Checked just now", "a slightly ahead clock is not shown as negative")

        check(FuelGauge.checkedLabel(now.addingTimeInterval(10 * 60), now: now) == "Check time unclear", "a check time well in the future is not shown as fresh")

        let highWeek = UsageWindow(label: "Weekly", remainingPercent: 70, resetsAt: later + 86_400)
        let staleWeek = UsageWindow(label: "Weekly", remainingPercent: 40, resetsAt: now.addingTimeInterval(-120).timeIntervalSince1970)
        let staleGauge = AllowancePresentation(window: staleWeek, checkedAt: now, now: now)
        check(staleGauge.stale && staleGauge.percent == 40 && staleGauge.label.contains("stale") && staleGauge.level == .neutral, "a meter past its reset is stale, not current")
        let freshGauge = AllowancePresentation(window: highWeek, checkedAt: now, now: now)
        check(!freshGauge.stale && freshGauge.percent == 70, "a weekly meter before its reset stays current")

        check(!FuelGauge.shouldAutoRefresh(checkedAt: now.addingTimeInterval(-29 * 60), loading: false, busy: false, now: now), "no automatic check before 30 minutes")
        check(FuelGauge.shouldAutoRefresh(checkedAt: now.addingTimeInterval(-31 * 60), loading: false, busy: false, now: now), "automatic check after 30 idle minutes")
        check(!FuelGauge.shouldAutoRefresh(checkedAt: now.addingTimeInterval(-31 * 60), loading: false, busy: true, now: now), "never interrupts a reply in progress")
        check(!FuelGauge.shouldAutoRefresh(checkedAt: now.addingTimeInterval(-31 * 60), loading: true, busy: false, now: now), "never starts a second check")
        check(!FuelGauge.shouldAutoRefresh(checkedAt: nil, loading: false, busy: false, now: now), "never runs before a first check")

        let gauge = AllowancePresentation(window: FuelGauge.mostConstrained([fiveHour, weekly], now: now), checkedAt: now, now: now)
        check(gauge.label == "40% left" && gauge.level == .amber, "the chosen window drives the colour: 40% is amber")
        print("PASS: 20 fuel gauge checks")
    }
}
