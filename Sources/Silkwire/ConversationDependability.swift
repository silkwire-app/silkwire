import SwiftUI
import AppKit

// The same thresholds and validity rules apply in the sidebar and Connections.
struct AllowancePresentation {
    enum Level: String { case green, amber, red, neutral }
    let percent: Double?
    let stale: Bool
    init(window: UsageWindow?, checkedAt: Date?, now: Date) {
        let resetPassed = window?.resetsAt.map { $0.isFinite && $0 <= now.timeIntervalSince1970 } ?? false
        stale = resetPassed || (checkedAt.map { now.timeIntervalSince($0) > FuelGauge.staleAfter || $0 > now.addingTimeInterval(60) } ?? true)
        // A window whose reset has passed keeps its number and is marked stale.
        // It is not shown as a current allowance, and it is not dropped.
        percent = window.flatMap { value in
            guard value.remainingPercent.isFinite, (0...100).contains(value.remainingPercent) else { return nil }
            return value.remainingPercent
        }
    }
    var level: Level {
        guard !stale, let percent else { return .neutral }
        return percent >= 75 ? .green : percent >= 25 ? .amber : .red
    }
    var color: Color { switch level { case .green: return .green; case .amber: return .orange; case .red: return .red; case .neutral: return .gray } }
    var label: String { percent.map { "\(Int($0))% left" + (stale ? " · stale" : "") } ?? "Not available" }
}

// Shared meter rules: which windows are readable, the connection checks' idle refresh and the
// "Checked …" wording. The sidebar's Usage corner itself is by provider (UsageProviders.swift).
enum FuelGauge {
    /// A reading greys out after an hour. Allowances rarely move fast enough to need more,
    /// and a calm gauge is easier to trust than one that keeps flagging itself.
    static let staleAfter: TimeInterval = 60 * 60
    /// While Silkwire is open and idle, readings refresh themselves every 30 minutes.
    static let autoRefreshAfter: TimeInterval = 30 * 60
    /// Refreshes only when nothing is replying or connecting, never before a first check,
    /// and never while another check is already running.
    static func shouldAutoRefresh(checkedAt: Date?, loading: Bool, busy: Bool, now: Date) -> Bool {
        guard !loading, !busy, let checkedAt else { return false }
        return now.timeIntervalSince(checkedAt) >= autoRefreshAfter
    }
    static func validWindows(_ windows: [UsageWindow], now: Date) -> [UsageWindow] {
        windows.filter { window in
            window.remainingPercent.isFinite && (0...100).contains(window.remainingPercent)
                && (window.resetsAt.map { $0.isFinite && $0 > now.timeIntervalSince1970 } ?? true)
        }
    }
    /// A percentage Silkwire can draw, including one whose reset time has already passed.
    static func displayable(_ windows: [UsageWindow]) -> [UsageWindow] {
        windows.filter { $0.remainingPercent.isFinite && (0...100).contains($0.remainingPercent) }
    }
    /// The window with the lowest remaining percentage among readings that are still current.
    static func mostConstrained(_ windows: [UsageWindow], now: Date) -> UsageWindow? {
        validWindows(windows, now: now).min { $0.remainingPercent < $1.remainingPercent }
    }
    static func checkedLabel(_ checkedAt: Date?, now: Date) -> String {
        guard let checkedAt else { return "Not checked yet" }
        let seconds = now.timeIntervalSince(checkedAt)
        // A check time well in the future means a clock problem, not a fresh reading.
        if seconds < -60 { return "Check time unclear" }
        if seconds < 60 { return "Checked just now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "Checked \(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "Checked \(hours) hr ago" }
        return "Checked \(hours / 24) d ago"
    }
}

// Measures each control at its intrinsic size and moves whole controls to a new
// row. Names, identity icons and selection marks never wrap independently.
struct PillFlowLayout: Layout {
    var spacing: CGFloat = 8
    private func positions(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], height: CGFloat) {
        var points: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            points.append(CGPoint(x: x, y: y)); x += size.width + spacing; rowHeight = max(rowHeight, size.height)
        }
        return (points, y + rowHeight)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.reduce(CGFloat(0)) { $0 + $1.sizeThatFits(.unspecified).width + spacing }
        return CGSize(width: width, height: positions(subviews, width: width).height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let points = positions(subviews, width: bounds.width).points
        for (index, view) in subviews.enumerated() { view.place(at: CGPoint(x: bounds.minX + points[index].x, y: bounds.minY + points[index].y), anchor: .topLeading, proposal: .unspecified) }
    }
}

struct ReplyQueueSnapshot {
    let order: [String]
    let agent: String
    var position: Int? { order.firstIndex(of: agent).map { $0 + 1 } }
    var isFinalSpeaker: Bool { order.last == agent }
    var prompt: String {
        "CURRENT REPLY QUEUE (host supplied): " + ((try? nativeJSON(["order": order, "speaker": agent, "position": position.map { $0 as Any } ?? NSNull(), "count": order.count, "isFinalSpeaker": isFinalSpeaker])) ?? "{}") +
        ". This is the dispatch order for this request, including shuffle. Earlier disconnected or cancelled speakers may have no reply. The final-speaker flag describes queue position, not task completion."
    }
}
