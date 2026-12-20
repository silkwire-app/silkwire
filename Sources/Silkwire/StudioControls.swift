import SwiftUI

enum ReplyOrdering: String, CaseIterable {
    case fixed, rotating, random
    var title: String { switch self { case .fixed: return "Fixed"; case .rotating: return "Rotating (Round Robin)"; case .random: return "Random (Shuffle)" } }
    // Shuffle never repeats the previous order, so it visibly mixes things up.
    func arrange(_ selected: [String], round: Int, previous: [String] = []) -> [String] {
        guard selected.count > 1 else { return selected }
        switch self {
        case .fixed: return selected
        case .rotating:
            let offset = max(0, round) % selected.count
            return Array(selected.dropFirst(offset)) + Array(selected.prefix(offset))
        case .random:
            var order = selected.shuffled()
            if order == previous { order = Array(order.dropFirst()) + [order[0]] }
            return order
        }
    }
}

/// The sidebar's Usage corner (sidebar-usage-1, Dec 2): one row per provider, Anthropic, OpenAI and
/// SpaceXSI. providers-1 (Dec 13): only providers the person added, and only with a real reading. The provider with the least left is on top; a provider nobody reported
/// for says "Not reported" and sits last. Each row says when its reading was taken, and when a later
/// refresh didn't bring a new one. Readings live in the store's UsageBook, so a room switch or a
/// connection check never blanks the corner. Silkwire reads usage by itself on the interval chosen
/// in Settings › Teammates (an hour unless changed), and on Refresh.
struct SubscriptionHUD: View {
    @ObservedObject var store: ConversationStore
    @AppStorage(UsageCheckInterval.storageKey, store: SilkwireDefaults.store) private var interval = UsageCheckInterval.standard.rawValue
    /// Posted by the store when a check of every account could not run.
    static let checkFailed = Notification.Name("SilkwireUsageCheckFailed")
    static let emptyLine = "Usage appears here when you connect your teammates."
    var body: some View {
        SilkwireClock { now in
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("Usage").font(.sidebar(12.5, weight: .bold)).foregroundStyle(SilkwireTheme.sectionTitle).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    if store.usageLoading { Text("Checking…").font(.sidebar(9.5)).foregroundStyle(.secondary) }
                    // The button stays put during a read (dimmed), so the header never changes shape.
                    Button { store.refreshUsage() } label: { Image(systemName: "arrow.clockwise").font(.sidebar(9.5, weight: .semibold)) }
                        .buttonStyle(.borderless).disabled(store.usageLoading)
                        .help(store.usageLoading ? "Checking usage now…" : "Check usage now. Silkwire also checks every \(UsageCheckInterval.saved(interval).title) (Settings › Teammates).")
                        .accessibilityLabel(store.usageLoading ? "Checking usage now" : "Refresh usage")
                }
                let rows = UsageRow.rows(store.usageBook, model: { store.lastReplyModel($0) }, name: { names[$0] ?? $0 }, connected: { store.usageKnowsConnected($0) }, added: { store.isTeammateAdded($0) }, now: now)
                if rows.isEmpty {
                    // Beta 16: an empty corner says what will appear here, instead of a bare heading.
                    Text(Self.emptyLine).font(.sidebar(10.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("usage.empty")
                }
                ForEach(rows) { row in
                    UsageCornerRow(row: row, now: now) { store.connectionsPresented = true }
                }
            }.padding(.vertical, 4)
        }
        .task(id: interval) {
            // Silkwire's own usage read: now if it's due, then whenever the chosen interval passes.
            // Connection checks keep their own 30-minute idle refresh (unchanged).
            let every = UsageCheckInterval.saved(interval)
            // A moment after launch, so the first read doesn't compete with rooms connecting.
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            if UsageCheckInterval.due(lastAttempt: store.usageBook.lastAttempt, interval: every, now: Date()) { store.refreshUsage() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                if UsageCheckInterval.due(lastAttempt: store.usageBook.lastAttempt, interval: every, now: Date()) { store.refreshUsage() }
                if FuelGauge.shouldAutoRefresh(checkedAt: store.connectionsCheckedAt, loading: store.connectionsLoading, busy: store.busy || store.connecting, now: Date()) {
                    store.refreshConnections()
                }
            }
        }
    }
}

/// One provider's row: name and seat, the bar with its percent on it, the window, and when.
struct UsageCornerRow: View {
    let row: UsageRow
    let now: Date
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(row.provider.name).fontWeight(.semibold)
                    if let seat = row.seatName { Text("· " + seat).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer(minLength: 0)
                }.font(.sidebar(10.5))
                if let window = row.window {
                    UsageBar(percent: window.remainingPercent, color: row.provider.color, faded: row.old)
                } else {
                    // A missing meter stays missing: never drawn as 0% or 100%.
                    Capsule().fill(SilkwireTheme.fieldFill(0.06)).overlay(Capsule().strokeBorder(SilkwireTheme.line, lineWidth: 0.5)).frame(height: 5)
                }
                // grok-parity-1: a row with no number says why, on up to two lines.
                Text(row.detail(now: now)).font(.sidebar(9.5)).foregroundStyle(row.reported ? Color.primary : Color.secondary)
                    .lineLimit(row.reason == nil ? 1 : 2).fixedSize(horizontal: false, vertical: true)
                if let reading = row.readingLine(now: now) {
                    Text(reading).font(.sidebar(9)).foregroundStyle(.secondary).lineLimit(1)
                }
                if let failure = row.failureLine(now: now) {
                    Text(failure).font(.sidebar(9, weight: .medium)).foregroundStyle(row.reported ? SilkwireTheme.attention : Color.secondary).lineLimit(1)
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([row.summary] + [row.reported ? row.detail(now: now) : nil, row.readingLine(now: now), row.failureLine(now: now), row.reported ? row.note : nil].compactMap { $0 }).joined(separator: ". "))
        .help(row.reported
              ? "\(row.summary). The tightest window that came back for \(row.provider.name)\(row.seatName.map { ", from " + $0 } ?? "").\(row.note.map { " Last refresh: " + $0 } ?? "") Open Teammates for every meter and reset time."
              : row.reason.map { "\($0) A missing meter is not shown as 0% or 100%." }
                ?? "No teammate on \(row.provider.name) reported usage. A missing meter is not shown as 0% or 100%.")
    }
}

/// A provider-colored bar with its percent drawn on it: inside the fill when it fits (in ink made
/// for the fill), else just past the fill on the track.
struct UsageBar: View {
    let percent: Double
    let color: Color
    var faded = false
    static let height: CGFloat = 13
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let share = max(0, min(1, percent / 100))
            let fill = share > 0 ? max(Self.height, share * width) : 0
            let inside = fill >= 36
            ZStack(alignment: .leading) {
                Capsule().fill(SilkwireTheme.fieldFill(0.06)).overlay(Capsule().strokeBorder(SilkwireTheme.line, lineWidth: 0.5))
                Capsule().fill(color.opacity(faded ? 0.45 : 1)).frame(width: fill)
                Text("\(Int(percent.rounded(.down)))%")
                    .font(.sidebar(9, weight: .bold)).monospacedDigit()
                    .foregroundStyle(inside && !faded ? UsageProvider.onBar : SilkwireTheme.ink)
                    .frame(width: inside ? fill - 6 : nil, alignment: .trailing)
                    .offset(x: inside ? 0 : fill + 5)
            }
        }
        .frame(height: Self.height)
        .accessibilityHidden(true)
    }
}
