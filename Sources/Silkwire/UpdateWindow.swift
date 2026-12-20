import AppKit
import SwiftUI

// Update window 1 (Jason, Dec 3). One compact window: what's new, Cancel, one Update & Restart.
// Details and recovery live under Advanced. The rules for what is offered are in UpdateRelease.swift;
// the install itself is delivery's (UpdateDelivery.swift).

/// Progress as delivery reports it. Steps only move forward. A percentage exists only where
/// delivery counted something; otherwise the bars say "working" without a number.
struct UpdateProgressState: Equatable {
    var step: UpdateStep = .waiting
    var fraction: Double?
    var detail: String?
    /// Named while waiting for running work.
    var waitingFor: String?
    var simulated: Bool
    var finished = false
    var failure: String?
    init(simulated: Bool) { self.simulated = simulated }

    mutating func apply(_ event: UpdateDeliveryEvent) {
        switch event {
        case .waiting(let task):
            guard step == .waiting else { return }
            waitingFor = task; fraction = nil; detail = nil
        case .step(let next, let fraction, let detail):
            guard next.rawValue >= step.rawValue else { return }
            if next != step { waitingFor = nil }
            step = next; self.fraction = fraction.map { min(max($0, 0), 1) }; self.detail = detail
        }
    }
    /// Steps before the current one, plus the measured part of this one.
    var overall: Double {
        if finished { return 1 }
        let done = UpdateStep.allCases.filter { $0.rawValue < step.rawValue }.map(\.weight).reduce(0, +)
        return min(1, done + step.weight * (fraction ?? 0))
    }
    /// The overall percentage, only while the current step is measured (or all done).
    var overallPercent: String? { finished || fraction != nil ? "\(Int((overall * 100).rounded()))%" : nil }
    var stepPercent: String? { finished ? nil : fraction.map { "\(Int(($0 * 100).rounded()))%" } }
    func title(of step: UpdateStep) -> String {
        if step == .waiting, let waitingFor { return "Waiting for \(waitingFor) to finish" }
        return step.title
    }
    func state(of row: UpdateStep) -> RowState {
        if finished || row.rawValue < step.rawValue { return .done }
        return row == step ? .current : .ahead
    }
    enum RowState { case done, current, ahead }
}

/// What the person reads after the restart, compared with what is really running.
struct UpdateRestartNote: Equatable {
    var tookEffect: Bool
    var headline: String
    var backup: String
    var backupOK: Bool
    static func make(_ report: UpdateRestartReport, running: RunningBuild) -> UpdateRestartNote {
        let took = running.treeSHA256 != nil && running.treeSHA256 == report.bundleTreeSHA256
        let headline = took ? "Updated to \(running.version)" : "Still running \(running.version). The update to \(report.version) didn't take."
        switch report.backup {
        case .verified(let savedAt): return UpdateRestartNote(tookEffect: took, headline: headline, backup: "App and library backed up and verified · " + savedAt.formatted(date: .abbreviated, time: .shortened), backupOK: true)
        case .failed(let why): return UpdateRestartNote(tookEffect: took, headline: headline, backup: "Backup failed: " + why, backupOK: false)
        case .notMade: return UpdateRestartNote(tookEffect: took, headline: headline, backup: "No backup was made.", backupOK: false)
        }
    }
}

/// The words and buttons of each screen, so tests can read them without pixels.
struct UpdateScreen: Equatable {
    enum Kind: Equatable { case checking, upToDate, available, couldNotVerify, failed, progress, refused }
    var kind: Kind
    var title: String
    var lines: [String] = []
    var highlights: [String] = []
    var cancel: String?
    var primary: String?
    var primaryEnabled = false
    var learnMore = false

    static func make(result: UpdateCheck?, running: RunningBuild, appName: String, progress: UpdateProgressState?, deliveryConnected: Bool,
                     refusal: UpdateHandoffRefusal? = nil, handingOff: Bool = false, busy: Bool = false) -> UpdateScreen {
        if progress == nil, let refusal {
            // Update & Restart looked again and stopped before delivery was called.
            switch refusal {
            case .notApproved(let release, let line):
                return UpdateScreen(kind: .refused, title: "This update is no longer approved",
                                    lines: ["\(appName) \(release.version) was taken off approval after this window opened. Nothing was installed.", "The loading dock now says: “\(line)”"],
                                    cancel: "Cancel", primary: "Check Again", primaryEnabled: true)
            case .replaced(let release):
                return UpdateScreen(kind: .refused, title: "A different update was promoted",
                                    lines: ["\(appName) \(release.version) is no longer the approved build, so it wasn't installed, and the new one wasn't installed in its place. Check again to see it."],
                                    cancel: "Cancel", primary: "Check Again", primaryEnabled: true)
            case .couldNotVerify(_, let why):
                return UpdateScreen(kind: .refused, title: "Couldn't verify this update", lines: [why, "Nothing was installed."],
                                    cancel: "Cancel", primary: "Check Again", primaryEnabled: true)
            }
        }
        if let progress {
            var lines: [String] = []
            if progress.simulated { lines.append("Simulated progress. Nothing is being installed.") }
            if let failure = progress.failure { lines.append(failure) }
            return UpdateScreen(kind: .progress, title: progress.finished ? "\(appName) is updated" : "Updating \(appName)", lines: lines,
                                cancel: progress.failure != nil || progress.finished ? "Close" : nil)
        }
        switch result {
        case nil:
            return UpdateScreen(kind: .checking, title: "Checking for updates…", cancel: "Cancel")
        case .upToDate:
            return UpdateScreen(kind: .upToDate, title: "You're up to date", lines: ["\(appName) \(running.version)"], primary: "Done", primaryEnabled: true)
        case .available(let release):
            var lines = ["\(appName) \(release.version)", "You have \(running.version)"]
            if !deliveryConnected { lines.append("Installing from this window isn't connected yet. Nothing will be installed.") }
            if handingOff { lines.append("Checking that this build is still approved…") }
            return UpdateScreen(kind: .available, title: "Update available", lines: lines, highlights: release.highlights,
                                cancel: "Cancel", primary: "Update & Restart", primaryEnabled: deliveryConnected && !handingOff && !busy, learnMore: true)
        case .couldNotVerify:
            return UpdateScreen(kind: .couldNotVerify, title: "Couldn't verify this update",
                                lines: ["The build waiting in the loading dock doesn't match its approval record, so it won't be installed."],
                                cancel: "Cancel", primary: "Update & Restart", primaryEnabled: false)
        case .failed(let why):
            return UpdateScreen(kind: .failed, title: "Couldn't check for updates", lines: [why], cancel: "Cancel", primary: "Retry", primaryEnabled: true)
        }
    }
}

/// Why Update & Restart stopped before calling delivery. It always names the release on screen.
enum UpdateHandoffRefusal: Equatable {
    case notApproved(VerifiedRelease, String)
    case replaced(VerifiedRelease)
    case couldNotVerify(VerifiedRelease, String)
}

/// Checks, keeps the result for the sidebar pill, and runs the window.
/// What holds the update window's one guard.
enum UpdateOperation: Equatable, Sendable { case update, rollBack }

@MainActor final class UpdateCenter: ObservableObject {
    static let shared = UpdateCenter()

    /// The latest check, for the sidebar pill.
    @Published private(set) var result: UpdateCheck?
    /// What the open window shows. Set by its own check and kept while it's open, so a later
    /// background check can never swap the build under the person's cursor.
    @Published private(set) var windowResult: UpdateCheck?
    @Published private(set) var progress: UpdateProgressState?
    @Published private(set) var rollbackPoints: [UpdateRollbackPoint] = []
    @Published var restartNote: UpdateRestartNote?
    @Published private(set) var running: RunningBuild
    /// The one guard Update & Restart and Roll Back share. Claimed at the click, before verification;
    /// kept until the operation succeeds, fails, or is safely canceled before delivery. A competing
    /// click while it is held is discarded, never queued.
    @Published private(set) var busy: UpdateOperation?
    private var claimID: UUID?
    /// Delivery has been called for the claimed operation; from here only its own answer releases it.
    private var delivering = false
    /// Update & Restart is between its click and delivery's call (checking the approval again).
    var handingOff: Bool { busy == .update && !delivering }
    /// Update & Restart looked again and stopped; cleared by Check Again (a new check).
    @Published private(set) var refusal: UpdateHandoffRefusal?
    /// Update & Restart's look at the current record for the release on screen. Off the main thread
    /// by default; tests replace it to hold the look open.
    var recheck: @Sendable (VerifiedRelease) async -> UpdateSource.Recheck = { release in
        await Task.detached(priority: .userInitiated) { UpdateSource(dock: release.recordURL.deletingLastPathComponent()).recheck(release) }.value
    }

    var source: UpdateSource?
    var delivery: UpdateDelivery?
    var appName: String
    private let readRunning: @Sendable () -> RunningBuild
    /// How many times the rules ran (tests: Update & Restart must not run them again).
    private(set) var checkCount = 0
    private var periodic: Task<Void, Never>?

    init(source: UpdateSource? = nil, delivery: UpdateDelivery? = nil, appName: String = "\(AppEdition.displayName)",
         running: @escaping @Sendable () -> RunningBuild = { RunningBuild.current() }) {
        self.source = source; self.delivery = delivery; self.appName = appName; self.readRunning = running
        self.running = RunningBuild(bundleID: Bundle.main.bundleIdentifier ?? "", revision: "", builtAt: nil, treeSHA256: nil)
    }

    var available: VerifiedRelease? { if case .available(let release) = result { return release }; return nil }
    var screen: UpdateScreen {
        UpdateScreen.make(result: windowResult, running: running, appName: appName, progress: progress, deliveryConnected: delivery != nil, refusal: refusal, handingOff: handingOff, busy: busy != nil)
    }

    /// Runs the rules off the main thread and returns what they found.
    @discardableResult func check() async -> UpdateCheck {
        checkCount += 1
        let source = source, readRunning = readRunning
        let (found, current) = await Task.detached(priority: .utility) { () -> (UpdateCheck, RunningBuild) in
            let current = readRunning()
            return (source.map { $0.check(running: current) } ?? .failed("Updates aren't available for this app."), current)
        }.value
        running = current; result = found
        return found
    }
    /// Staging only: once now, then hourly. Also reads the restart report once.
    func start() {
        guard periodic == nil else { return }
        if let report = delivery?.takeRestartReport() {
            Task { let current = await Task.detached { [readRunning] in readRunning() }.value; running = current; restartNote = UpdateRestartNote.make(report, running: current) }
        }
        periodic = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }
    /// The window opened (or Retry): check now and keep that answer for the window.
    func windowOpened() async {
        guard progress == nil, busy == nil else { return }
        windowResult = nil; refusal = nil
        windowResult = await check()
        rollbackPoints = ((try? await delivery?.rollbackPoints()) ?? []).filter(\.appAndLibraryVerified)
    }
    func windowClosed() {
        // Closing during verification cancels the pending update before delivery: its guard goes now,
        // and its check, whenever it returns, finds the claim gone and hands nothing over. Once
        // delivery has been called, closing never releases the guard.
        if busy == .update, !delivering, let id = claimID { release(id) }
        if progress?.finished == true || progress?.failure != nil { progress = nil }
        if progress == nil { windowResult = nil; refusal = nil }
    }

    /// Takes the shared guard, or nil if anything holds it or a finished operation is still on screen.
    private func claim(_ operation: UpdateOperation) -> UUID? {
        guard busy == nil, claimID == nil, progress?.finished != true else { return nil }
        let id = UUID()
        claimID = id; busy = operation; delivering = false
        return id
    }
    private func holds(_ id: UUID) -> Bool { claimID == id }
    private func release(_ id: UUID) {
        guard claimID == id else { return }
        claimID = nil; busy = nil; delivering = false
    }

    /// Installs exactly the release on screen, once. Before calling delivery it looks again at the
    /// current record: this exact checksum must still be approved and the bytes unchanged. It never
    /// asks which build is newest and never puts another build in its place. A second activation
    /// while the first is still checking or handing off does nothing.
    func install() async {
        guard refusal == nil, case .available(let release) = windowResult, let delivery, let id = claim(.update) else { return }
        let outcome = await recheck(release)
        // Closed meanwhile: the claim was canceled and may already belong to a newer click.
        guard holds(id) else { return }
        // The window may have checked again meanwhile: then nothing is handed over.
        guard case .available(let shown) = windowResult, shown == release else { self.release(id); return }
        switch outcome {
        case .stillApproved: break
        case .withdrawn(let line): refusal = .notApproved(release, line); self.release(id); return
        case .replaced: refusal = .replaced(release); self.release(id); return
        case .couldNotVerify(let why): refusal = .couldNotVerify(release, why); self.release(id); return
        }
        delivering = true
        progress = UpdateProgressState(simulated: delivery.isSimulated)
        do {
            try await delivery.install(release) { [weak self] event in if self?.holds(id) == true { self?.progress?.apply(event) } }
            if delivery.isSimulated { progress?.finished = true }
        } catch {
            progress?.failure = "Nothing was installed. " + error.localizedDescription
        }
        self.release(id)
    }
    func rollBack(_ point: UpdateRollbackPoint) async {
        guard point.appAndLibraryVerified, let delivery, let id = claim(.rollBack) else { return }
        delivering = true
        progress = UpdateProgressState(simulated: delivery.isSimulated)
        do {
            try await delivery.rollBack(to: point) { [weak self] event in if self?.holds(id) == true { self?.progress?.apply(event) } }
            if delivery.isSimulated { progress?.finished = true }
        } catch { progress?.failure = "Nothing was restored. " + error.localizedDescription }
        release(id)
    }
    /// Tests and screenshots: show a state without running anything.
    func preview(result: UpdateCheck?, running: RunningBuild, progress: UpdateProgressState? = nil, rollbackPoints: [UpdateRollbackPoint] = []) {
        self.windowResult = result; self.result = result; self.running = running; self.progress = progress; self.rollbackPoints = rollbackPoints
    }
}

extension SilkwireTheme {
    /// The update blue: Midnight's and Parchment's project blue.
    @ThemeColor(\.projectBlue) static var updateBlue
    @ThemeColor(\.window, light: 0xffffff) static var updateBlueInk
}

/// The window. `chooseApp` is given only in Staging.
struct UpdateWindowView: View {
    @ObservedObject var center: UpdateCenter
    var chooseApp: (() -> Void)?
    var close: () -> Void
    /// Screenshots open these directly.
    @State var showAdvanced = false
    @State var learnMore = false
    var checksOnAppear = true

    var body: some View {
        let screen = center.screen
        VStack(alignment: .leading, spacing: 0) {
            if screen.kind == .progress, let progress = center.progress { UpdateProgressScreen(screen: screen, progress: progress) }
            else if learnMore, case .available(let release) = center.windowResult { learnMoreScreen(release) }
            else { offer(screen) }
            if screen.kind != .progress, screen.kind != .checking, !learnMore {
                Rectangle().fill(SilkwireTheme.line).frame(height: 1).padding(.top, 16)
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) { advanced.padding(.top, 8) }
                    .font(.system(size: 12)).foregroundStyle(SilkwireTheme.inkSoft).padding(.top, 10)
            }
            buttons(screen).padding(.top, 18)
        }
        .padding(24)
        .frame(width: 460)
        .background(SilkwireTheme.surface)
        .silkwireAppearance()
        .task { if checksOnAppear { await center.windowOpened() } }
        .onDisappear { center.windowClosed() }
    }

    @ViewBuilder private func offer(_ screen: UpdateScreen) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage()).resizable().frame(width: 56, height: 56).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if screen.kind == .checking { ProgressView().controlSize(.small) }
                    Text(screen.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(SilkwireTheme.ink)
                }
                ForEach(Array(screen.lines.enumerated()), id: \.offset) { index, line in
                    Text(line).font(.system(size: index == 0 && screen.kind != .couldNotVerify && screen.kind != .failed ? 13 : 12, weight: index == 0 && screen.kind == .available ? .medium : .regular))
                        .foregroundStyle(index == 0 && screen.kind == .available ? SilkwireTheme.ink : SilkwireTheme.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !screen.highlights.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(screen.highlights.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Circle().fill(SilkwireTheme.updateBlue).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                                Text(item).font(.system(size: 13)).foregroundStyle(SilkwireTheme.ink).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.padding(.top, 8)
                }
                if screen.learnMore { Button("Learn more") { learnMore = true }.buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(SilkwireTheme.updateBlue).padding(.top, 6) }
            }
            Spacer(minLength: 0)
        }
    }
    @ViewBuilder private func learnMoreScreen(_ release: VerifiedRelease) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What's in \(release.version)").font(.system(size: 17, weight: .semibold)).foregroundStyle(SilkwireTheme.ink)
            if release.notes.isEmpty { Text(release.notesStatus.reason ?? "There are no release notes for this build.").font(.system(size: 13)).foregroundStyle(SilkwireTheme.inkSoft).fixedSize(horizontal: false, vertical: true) }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(release.notes.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) { Text("•").foregroundStyle(SilkwireTheme.updateBlue); Text(item).font(.system(size: 13)).foregroundStyle(SilkwireTheme.ink).fixedSize(horizontal: false, vertical: true) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 260)
            Text("Commit \(release.revision.prefix(7)) · built \(release.builtAt.formatted(date: .abbreviated, time: .shortened)) · checksum verified").font(.system(size: 11)).foregroundStyle(SilkwireTheme.inkSoft)
            Button("Back") { learnMore = false }.buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(SilkwireTheme.updateBlue)
        }
    }
    private var advanced: some View {
        VStack(alignment: .leading, spacing: 10) {
            fact("This app", "\(center.running.version) · commit \(center.running.revision.prefix(7))" + (center.running.treeSHA256.map { " · checksum \($0.prefix(12))…" } ?? ""))
            fact("Loading dock", advancedFinding)
            VStack(alignment: .leading, spacing: 4) {
                Text("Roll Back").font(.system(size: 11, weight: .semibold)).foregroundStyle(SilkwireTheme.inkSoft)
                if center.rollbackPoints.isEmpty {
                    Text(center.delivery == nil ? "Verified backups appear here once delivery is connected." : "No verified app-and-library backups yet.").font(.system(size: 11)).foregroundStyle(SilkwireTheme.inkSoft)
                }
                ForEach(center.rollbackPoints) { point in
                    HStack {
                        Text("\(point.version) · saved \(point.savedAt.formatted(date: .abbreviated, time: .shortened))").font(.system(size: 11)).foregroundStyle(SilkwireTheme.ink)
                        Spacer()
                        Button("Roll Back") { Task { await center.rollBack(point) } }.controlSize(.small).disabled(center.busy != nil)
                    }
                }
            }
            if let chooseApp { Button("Choose app…") { chooseApp() }.controlSize(.small) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var advancedFinding: String {
        guard let source = center.source else { return "None for this app." }
        let place = (source.record.path as NSString).abbreviatingWithTildeInPath
        switch center.windowResult {
        case .upToDate(.running): return "The approved build is the one running. (\(place))"
        case .upToDate(.notNewer(let version)): return "The approved build, \(version), isn't newer than this app. (\(place))"
        case .upToDate(.held(let line)): return "The build there is on hold: “\(line)” (\(place))"
        case .upToDate(.otherChannel(let id)): return "The build there is for another app (\(id))."
        case .available(let release): return "\(release.approvalLine) Commit \(release.revision.prefix(7)), checksum \(release.bundleTreeSHA256.prefix(12))… matches." + (release.notesStatus.reason.map { " " + $0 } ?? " Release notes match their checksum.") + " (\(place))"
        case .couldNotVerify(let why): return why + " (\(place))"
        case .failed(let why): return why
        case nil: return "Checking…"
        }
    }
    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(SilkwireTheme.inkSoft)
            Text(value).font(.system(size: 11)).foregroundStyle(SilkwireTheme.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
    @ViewBuilder private func buttons(_ screen: UpdateScreen) -> some View {
        HStack(spacing: 10) {
            Spacer()
            if let cancel = screen.cancel { Button(cancel) { close() }.keyboardShortcut(.cancelAction) }
            if let primary = screen.primary {
                Button(primary) {
                    switch screen.kind {
                    case .failed, .refused: Task { await center.windowOpened() }
                    case .upToDate: close()
                    default: Task { await center.install() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(UpdatePrimaryButtonStyle())
                .disabled(!screen.primaryEnabled)
            }
        }
    }
}

/// One title, room between steps, the overall bar and the current step's bar. Numbers only when
/// delivery measured them; waiting names the task.
struct UpdateProgressScreen: View {
    var screen: UpdateScreen
    var progress: UpdateProgressState
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(screen.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(SilkwireTheme.ink)
            if progress.simulated {
                Text("SIMULATED").font(.system(size: 10, weight: .bold)).tracking(0.8).foregroundStyle(SilkwireTheme.attention)
                    .padding(.horizontal, 6).padding(.vertical, 2).overlay(Capsule().stroke(SilkwireTheme.attention, lineWidth: 1)).padding(.top, 6)
            }
            VStack(alignment: .leading, spacing: 12) {
                ForEach(UpdateStep.allCases, id: \.rawValue) { step in
                    let state = progress.state(of: step)
                    HStack(spacing: 10) {
                        Image(systemName: state == .done ? "checkmark.circle.fill" : state == .current ? "circle.dotted.circle" : "circle")
                            .foregroundStyle(state == .ahead ? SilkwireTheme.inkSoft.opacity(0.5) : SilkwireTheme.updateBlue)
                        Text(progress.title(of: step)).font(.system(size: 13, weight: state == .current ? .semibold : .regular))
                            .foregroundStyle(state == .ahead ? SilkwireTheme.inkSoft : SilkwireTheme.ink)
                    }
                }
            }.padding(.top, 16)
            VStack(alignment: .leading, spacing: 6) {
                bar("Overall", value: progress.overall, measured: true, percent: progress.overallPercent)
                if !progress.finished, progress.failure == nil {
                    bar(progress.title(of: progress.step), value: progress.fraction ?? 0, measured: progress.fraction != nil, percent: progress.stepPercent).padding(.top, 8)
                    if let detail = progress.detail { Text(detail).font(.system(size: 11)).foregroundStyle(SilkwireTheme.inkSoft) }
                }
            }.padding(.top, 20)
            ForEach(screen.lines, id: \.self) { line in
                Text(line).font(.system(size: 12)).foregroundStyle(line == progress.failure ? Color.red : SilkwireTheme.inkSoft)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }
        }
    }
    @ViewBuilder private func bar(_ label: String, value: Double, measured: Bool, percent: String?) -> some View {
        HStack {
            Text(label).font(.system(size: 11)).foregroundStyle(SilkwireTheme.inkSoft)
            Spacer()
            if let percent { Text(percent).font(.system(size: 11).monospacedDigit()).foregroundStyle(SilkwireTheme.inkSoft) }
        }
        UpdateBar(value: measured ? value : nil)
    }
}

/// A bar in the update blue that looks the same whether or not the window is active. `value` nil
/// means unmeasured: a segment slides along (still, under Reduce Motion), with no number.
struct UpdateBar: View {
    var value: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(SilkwireTheme.tile(0.08)).overlay(Capsule().stroke(SilkwireTheme.cardEdge, lineWidth: 0.5))
                if let value {
                    Capsule().fill(SilkwireTheme.updateBlue).frame(width: max(value > 0 ? 6 : 0, geometry.size.width * value))
                } else {
                    TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                        let width = geometry.size.width * 0.28
                        let phase = reduceMotion ? 0.36 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                        Capsule().fill(SilkwireTheme.updateBlue.opacity(0.85)).frame(width: width)
                            .offset(x: (geometry.size.width + width) * phase - width)
                    }
                }
            }.clipShape(Capsule())
        }
        .frame(height: 6)
        .accessibilityElement().accessibilityLabel(value.map { "\(Int(($0 * 100).rounded())) percent" } ?? "In progress")
    }
}

/// Update & Restart: the update blue, drawn the same in an active or inactive window; dimmed when off.
struct UpdatePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(SilkwireTheme.updateBlueInk)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(SilkwireTheme.updateBlue))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .contentShape(RoundedRectangle(cornerRadius: 7))
    }
}

/// The blue pill in the sidebar when a verified newer build is waiting.
struct UpdateAvailablePill: View {
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) { Image(systemName: "arrow.down.circle.fill"); Text("Update available").lineLimit(1).fixedSize() }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SilkwireTheme.updateBlueInk)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(Capsule().fill(SilkwireTheme.updateBlue))
        }.buttonStyle(.plain).help("A newer approved build is ready. Click to see what's new.").accessibilityLabel("Update available")
    }
}

/// After a restart: the version really running and how the backup went. Sits in the sidebar; never
/// takes focus or covers the room.
struct UpdateRestartNoteView: View {
    var note: UpdateRestartNote
    var dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: note.tookEffect && note.backupOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(note.tookEffect && note.backupOK ? SilkwireTheme.updateBlue : SilkwireTheme.attention)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.headline).font(.system(size: 11, weight: .semibold)).foregroundStyle(SilkwireTheme.ink).fixedSize(horizontal: false, vertical: true)
                Text(note.backup).font(.system(size: 10)).foregroundStyle(SilkwireTheme.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }.buttonStyle(.borderless).foregroundStyle(SilkwireTheme.inkSoft).accessibilityLabel("Dismiss")
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8).fill(SilkwireTheme.tile(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(SilkwireTheme.cardEdge, lineWidth: 1))
    }
}
