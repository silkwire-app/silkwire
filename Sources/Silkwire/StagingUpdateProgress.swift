import AppKit
import Foundation

/// One real count from the installer: how far through a known total it has read.
struct StagingCount: Equatable, Sendable {
    var label: String
    var files: Int
    var totalFiles: Int
    var bytes: Int64
    var totalBytes: Int64
    /// Data decides the bar, so a few huge files can't throw it off; files are the fallback.
    var fraction: Double {
        if totalBytes > 0 { return min(1, Double(bytes) / Double(totalBytes)) }
        return totalFiles > 0 ? min(1, Double(files) / Double(totalFiles)) : 0
    }
    var text: String {
        let number = NumberFormatter(); number.numberStyle = .decimal
        let bytes = ByteCountFormatter(); bytes.countStyle = .file
        func files(_ value: Int) -> String { number.string(from: NSNumber(value: value)) ?? String(value) }
        return "\(files(min(self.files, totalFiles))) of \(files(totalFiles)) files · "
            + "\(bytes.string(fromByteCount: min(self.bytes, totalBytes))) of \(bytes.string(fromByteCount: totalBytes))"
    }
}

/// What the update is doing, built only from what the installer really reported.
/// Bars move on real counts; a step with no count shows no percentage of its own.
struct StagingUpdateProgress: Equatable, Sendable {
    enum Step: Int, CaseIterable, Sendable {
        case waiting, closing, checking, backingUp, verifying, installing, reopening
        var title: String {
            switch self {
            case .waiting: return "Waiting for running work"
            case .closing: return "Saving and closing \(AppEdition.appWord)"
            case .checking: return "Checking your library"
            case .backingUp: return "Backing up"
            case .verifying: return "Verifying the backup"
            case .installing: return "Installing"
            case .reopening: return "Reopening \(AppEdition.appWord)"
            }
        }
        /// Share of the whole update, from where the time really goes on a large library.
        var weight: Double {
            switch self {
            case .waiting: return 0
            case .closing: return 0.05
            case .checking: return 0.30
            case .backingUp: return 0.10
            case .verifying: return 0.45
            case .installing: return 0.08
            case .reopening: return 0.02
            }
        }
    }
    var step: Step = .waiting
    var line = "Getting ready…"
    /// How far through this step, or nil when the step has nothing to count.
    var stepFraction: Double?
    var detail = ""
    var finished = false
    var failure: String?

    var overall: Double {
        if finished { return 1 }
        let done = Step.allCases.filter { $0.rawValue < step.rawValue }.map(\.weight).reduce(0, +)
        return min(1, done + step.weight * (stepFraction ?? 0))
    }
    private mutating func advance(to next: Step) {
        guard next.rawValue >= step.rawValue else { return }
        if next != step { stepFraction = nil; detail = "" }
        step = next
    }
    /// A status line from the lane or the installer. Steps only ever move forward.
    mutating func note(_ text: String) {
        line = text
        let starts: [(String, Step)] = [
            ("Running the \(AppEdition.appWord)", .closing), ("Waiting for \(AppEdition.appWord) to close", .closing),
            ("Rechecking the candidate", .checking), ("Acquiring the \(AppEdition.appWord)", .checking), ("Checking the installed", .checking),
            ("Checking the selected", .checking), ("Counting", .checking), ("Checking \(AppEdition.stagingWord)library", .checking),
            ("Copying the complete", .backingUp), ("Verifying the library", .verifying), ("Confirming the original", .verifying),
            ("Installing the verified", .installing), ("Restoring the matched", .installing), ("Verifying the installed", .installing),
            ("Saving the install", .installing), ("Reopening", .reopening)
        ]
        if let match = starts.first(where: { text.hasPrefix($0.0) }) { advance(to: match.1) }
    }
    /// A real count. The backup is checked twice, so each pass is half of that step.
    mutating func count(_ count: StagingCount) {
        note(count.label)
        detail = count.text
        if count.label.hasPrefix("Verifying the library") { stepFraction = count.fraction / 2 }
        else if count.label.hasPrefix("Confirming the original") { stepFraction = 0.5 + count.fraction / 2 }
        else { stepFraction = count.fraction }
    }
    /// Plain words once the numbers stop moving. It never claims the work has stopped:
    /// the install can't safely be cut off, so this only says what we can actually see.
    func stallText(seconds: Int) -> String? {
        guard step != .waiting, !finished, failure == nil, seconds >= 60 else { return nil }
        let minutes = seconds / 60
        return "No change for \(minutes) minute\(minutes == 1 ? "" : "s"). A large library can take a while, so this may still be working."
    }
}

/// Lets installer threads report while the window reads on the main thread.
final class StagingUpdateFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var state = StagingUpdateProgress()
    private var changedAt = Date()
    func note(_ text: String) { update { $0.note(text) } }
    func count(_ count: StagingCount) { update { $0.count(count) } }
    func finish() { update { $0.finished = true } }
    func fail(_ text: String) { update { $0.failure = text } }
    private func update(_ change: (inout StagingUpdateProgress) -> Void) {
        lock.lock(); defer { lock.unlock() }
        change(&state); changedAt = Date()
    }
    var snapshot: (state: StagingUpdateProgress, changedAt: Date) {
        lock.lock(); defer { lock.unlock() }
        return (state, changedAt)
    }
}

/// Asks before a rollback: every message that would leave the app, in a list that scrolls.
/// Keeping the current library is the default. The app asks first; the update helper asks
/// again if the library changed before it could go back.
@MainActor enum RollbackReviewAlert {
    static let keep = "Keep Current Library", goBack = "Go Back"
    static func make(_ review: StagingInstaller.LibraryRecoveryReview, version: String, again: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = again ? "The library changed since you looked. Still go back?" : "Go back to \(version)?"
        alert.informativeText = review.summary
        alert.addButton(withTitle: keep); alert.addButton(withTitle: goBack)
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 460, height: 220)
        scroll.borderType = .bezelBorder
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false; view.isRichText = false
            view.font = .systemFont(ofSize: 12); view.textContainerInset = NSSize(width: 6, height: 6)
            view.string = review.list
            view.setAccessibilityLabel("Messages and drafts that would leave the app")
        }
        alert.accessoryView = scroll
        return alert
    }
    static func ask(_ review: StagingInstaller.LibraryRecoveryReview, version: String, again: Bool = false) -> Bool {
        let alert = make(review, version: version, again: again)
        if again { // From the helper, whose own window floats.
            NSApplication.shared.activate(ignoringOtherApps: true)
            alert.window.level = .modalPanel
        }
        return alert.runModal() == .alertSecondButtonReturn
    }
    /// The same question from the installer's own thread, which waits for the answer.
    nonisolated static func askFromInstaller(_ review: StagingInstaller.LibraryRecoveryReview, version: String) -> Bool {
        let show: @Sendable () -> Bool = { MainActor.assumeIsolated { ask(review, version: version, again: true) } }
        return Thread.isMainThread ? show() : DispatchQueue.main.sync(execute: show)
    }
}

/// The update's own window. It belongs to the helper, so it stays up after Staging
/// closes, floats above other apps and opens on the screen the pointer is on.
@MainActor final class StagingUpdateWindow: NSObject, NSApplicationDelegate {
    /// A quit that arrives before the install has started withdraws it instead.
    var onWithdraw: (() -> Void)?
    private let feed: StagingUpdateFeed
    private var startedAt = Date()
    private let panel: NSPanel
    private var rows: [NSTextField] = []
    private let overallBar = NSProgressIndicator(), stepBar = NSProgressIndicator()
    private let overallLabel = NSTextField(labelWithString: ""), lineLabel = NSTextField(wrappingLabelWithString: "")
    private let detailLabel = NSTextField(labelWithString: ""), stallLabel = NSTextField(wrappingLabelWithString: "")
    private let failureLabel = NSTextField(wrappingLabelWithString: "")
    private let okButton = NSButton(title: "OK", target: nil, action: nil)
    private var ticker: Task<Void, Never>?
    private var acknowledged = false
    private var failureShown = false

    /// What the person chose in the blocker view shown before any progress step.
    enum BlockerDecision: Equatable, Sendable { case clearAndContinue, wait, stopAndContinue, checkAgain, cancel }
    private var progressStack: NSStackView?
    private var blockerStack: NSStackView?
    private var blockerTexts: [String] = []
    private var blockerButtons: [NSButton] = []
    private var decision: BlockerDecision?
    /// Cancel update (or a quit) was chosen in the blocker view. It stays chosen: no later
    /// look, refresh or redraw of the blockers can undo it, and the update never starts.
    private(set) var cancelRequested = false
    private var started = false

    init(feed: StagingUpdateFeed, restoring: Bool = false) {
        self.feed = feed
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420), styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        panel.title = restoring ? "Restoring \(AppEdition.displayName)" : "Updating \(AppEdition.displayName)"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let heading = NSTextField(labelWithString: panel.title); heading.font = .systemFont(ofSize: 17, weight: .semibold)
        rows = StagingUpdateProgress.Step.allCases.map { NSTextField(labelWithString: $0.title) }
        for bar in [overallBar, stepBar] {
            bar.style = .bar; bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 416).isActive = true
        }
        for label in [overallLabel, detailLabel] { label.font = .systemFont(ofSize: 12); label.textColor = .secondaryLabelColor }
        lineLabel.font = .systemFont(ofSize: 13); lineLabel.preferredMaxLayoutWidth = 416
        stallLabel.font = .systemFont(ofSize: 12); stallLabel.textColor = .systemOrange; stallLabel.preferredMaxLayoutWidth = 416
        failureLabel.font = .systemFont(ofSize: 13, weight: .medium); failureLabel.textColor = .systemRed; failureLabel.preferredMaxLayoutWidth = 416
        stallLabel.isHidden = true; failureLabel.isHidden = true; okButton.isHidden = true
        okButton.target = self; okButton.action = #selector(acknowledge); okButton.keyEquivalent = "\r"

        let stack = NSStackView(views: [heading] + rows + [overallLabel, overallBar, lineLabel, stepBar, detailLabel, stallLabel, failureLabel, okButton])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 34, left: 22, bottom: 20, right: 22)
        stack.setCustomSpacing(12, after: rows[rows.count - 1]); stack.setCustomSpacing(12, after: heading)
        panel.contentView = stack
        progressStack = stack
        render()
    }

    /// Becomes the app's delegate (so a quit can withdraw), without showing anything yet.
    func prepare() {
        let application = NSApplication.shared
        application.delegate = self
        application.setActivationPolicy(.accessory)
    }
    /// Whether the progress steps are on screen (never before the blocker check is done).
    var isShowingProgress: Bool { panel.contentView === progressStack && panel.isVisible }
    /// Shows, before any progress step, what holds the update up: each blocker by owner and
    /// task, whether it is still running, and only the buttons its evidence allows.
    func showBlockers(_ blockers: UpdateBlockerPanel) {
        decision = cancelRequested ? .cancel : nil
        let heading = NSTextField(wrappingLabelWithString: blockers.heading)
        heading.font = .systemFont(ofSize: 15, weight: .semibold); heading.preferredMaxLayoutWidth = 416
        var views: [NSView] = [heading]
        blockerTexts = [blockers.heading]
        for blocker in blockers.blockers {
            let title = NSTextField(labelWithString: "\(blocker.title) — \(blocker.status)")
            title.font = .systemFont(ofSize: 13, weight: .medium)
            let why = NSTextField(wrappingLabelWithString: blocker.reason)
            why.font = .systemFont(ofSize: 12); why.textColor = .secondaryLabelColor; why.preferredMaxLayoutWidth = 416
            views += [title, why]; blockerTexts += [title.stringValue, why.stringValue]
        }
        if let note = blockers.footnote {
            let label = NSTextField(wrappingLabelWithString: note); label.font = .systemFont(ofSize: 12); label.preferredMaxLayoutWidth = 416
            views.append(label); blockerTexts.append(note)
        }
        blockerButtons = blockers.actions.map { action in
            let button = NSButton(title: action.rawValue, target: self, action: #selector(chooseAction(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(action.rawValue)
            return button
        } + [NSButton(title: "Cancel update", target: self, action: #selector(chooseAction(_:)))]
        blockerButtons.first?.keyEquivalent = "\r"
        let buttons = NSStackView(views: blockerButtons); buttons.orientation = .horizontal; buttons.spacing = 8
        views.append(buttons)
        let stack = NSStackView(views: views)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 34, left: 22, bottom: 20, right: 22)
        blockerStack = stack
        panel.contentView = stack
        place(); panel.orderFrontRegardless()
    }
    /// What the blocker view says, and its buttons, for tests.
    var renderedBlockers: [String] { blockerTexts + blockerButtons.map(\.title) }
    /// Waits for a choice in the blocker view. A quit request counts as Cancel. With
    /// `lookAgainWhen`, asked about once a second, a true answer counts as Check again: the
    /// update then goes on by itself once what held it up has gone, with no click.
    /// A Cancel that arrives while that look is still waiting on the registry wins over it.
    func blockerDecision(lookAgainWhen: (@MainActor () async -> Bool)? = nil) async -> BlockerDecision {
        var polls = 0
        while decision == nil, !cancelRequested {
            try? await Task.sleep(for: .milliseconds(50))
            polls += 1
            if let lookAgainWhen, polls % 20 == 0, decision == nil, !cancelRequested {
                let changed = await lookAgainWhen()
                if cancelRequested { return .cancel }
                if changed, decision == nil { return .checkAgain }
            }
        }
        return cancelRequested ? .cancel : decision!
    }
    /// For tests: presses a button in the blocker view by its title.
    func press(_ title: String) { if let button = blockerButtons.first(where: { $0.title == title }) { chooseAction(button) } }
    @objc private func chooseAction(_ sender: NSButton) {
        switch sender.title {
        case UpdateBlocker.Action.clearAndContinue.rawValue: decision = .clearAndContinue
        case UpdateBlocker.Action.wait.rawValue: decision = .wait
        case UpdateBlocker.Action.stopAndContinue.rawValue: decision = .stopAndContinue
        case UpdateBlocker.Action.checkAgain.rawValue: decision = .checkAgain
        default: cancelRequested = true; decision = .cancel
        }
    }

    /// Starts the progress view. The caller runs NSApp, which delivers its events.
    func start() {
        prepare()
        if let progressStack { panel.contentView = progressStack }
        if !started { startedAt = Date() }
        started = true
        place(); panel.orderFrontRegardless()
        ticker?.cancel()
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.render()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
    /// Quit requests arrive here like any app's, and quitting mid-install could leave
    /// Staging half replaced. So a quit never ends this helper while it's working: before
    /// the install starts it withdraws the request, and after that the install finishes.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let state = feed.snapshot.state
        if state.finished || state.failure != nil { return .terminateNow }
        if state.step == .waiting { onWithdraw?(); if panel.contentView === blockerStack { cancelRequested = true; decision = .cancel } }
        return .terminateCancel
    }
    /// The screen the pointer is on: that's where Jason is looking.
    private func place() {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
        panel.layoutIfNeeded()
        guard let visible = screen?.visibleFrame else { panel.center(); return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
    }
    private func render() {
        let (state, changedAt) = feed.snapshot
        for (index, step) in StagingUpdateProgress.Step.allCases.enumerated() {
            let done = state.finished || step.rawValue < state.step.rawValue, current = !state.finished && step == state.step
            rows[index].stringValue = (done ? "✓  " : current ? "▸  " : "○  ") + step.title
            rows[index].font = current ? .systemFont(ofSize: 13, weight: .semibold) : .systemFont(ofSize: 13)
            rows[index].textColor = done || current ? .labelColor : .tertiaryLabelColor
        }
        overallBar.doubleValue = state.overall
        let elapsed = Int(Date().timeIntervalSince(startedAt))
        overallLabel.stringValue = "Overall \(Int(state.overall * 100))% · \(elapsed / 60)m \(elapsed % 60)s"
        if let fraction = state.stepFraction {
            if stepBar.isIndeterminate { stepBar.stopAnimation(nil); stepBar.isIndeterminate = false }
            stepBar.doubleValue = fraction
        } else if !stepBar.isIndeterminate { stepBar.isIndeterminate = true; stepBar.startAnimation(nil) }
        else { stepBar.startAnimation(nil) }
        lineLabel.stringValue = state.line
        detailLabel.stringValue = state.detail
        let stall = state.stallText(seconds: Int(Date().timeIntervalSince(changedAt)))
        stallLabel.stringValue = stall ?? ""; stallLabel.isHidden = stall == nil
        if let failure = state.failure, !failureShown {
            failureShown = true
            failureLabel.stringValue = failure; failureLabel.isHidden = false; okButton.isHidden = false
            stepBar.stopAnimation(nil); stepBar.isHidden = true
            panel.level = .modalPanel
        }
    }
    /// Shown once everything is done, long enough to read.
    func finish() async {
        feed.finish(); render()
        try? await Task.sleep(for: .milliseconds(1500))
        close()
    }
    /// A failure comes to the front on the screen in use, with a sound, and waits.
    func presentFailure() async {
        if let progressStack, panel.contentView !== progressStack { panel.contentView = progressStack }
        render(); place()
        NSApplication.shared.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil); panel.orderFrontRegardless()
        NSSound(named: "Basso")?.play()
        while !acknowledged { try? await Task.sleep(for: .milliseconds(50)) }
        close()
    }
    func close() { ticker?.cancel(); ticker = nil; panel.orderOut(nil) }
    @objc private func acknowledge() { acknowledged = true }
    /// What's on screen, for tests.
    var rendered: [String] { render(); return rows.map(\.stringValue) + [overallLabel.stringValue, lineLabel.stringValue, detailLabel.stringValue, stallLabel.stringValue, failureLabel.stringValue] }
    var isFloating: Bool { panel.level.rawValue >= NSWindow.Level.floating.rawValue && !panel.hidesOnDeactivate }
}

/// AppKit refuses to quit while a sheet is open ("App termination blocked by modal
/// sheet") and never asks the app delegate, and Update itself runs in a sheet. So every
/// sheet closes first. Call this only after the store has saved and shut down.
@MainActor enum StagingQuit {
    private static var sheets: [(NSWindow, NSWindow)] { NSApp.windows.compactMap { window in window.attachedSheet.map { (window, $0) } } }
    static func quit(closing close: () -> Void) async {
        close()
        for _ in 0..<40 where !sheets.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        for (window, sheet) in sheets { window.endSheet(sheet) }
        try? await Task.sleep(for: .milliseconds(100))
        NSApp.terminate(nil)
        // terminate returns only if AppKit aborted the quit. Everything is already saved
        // and the installer holds the lane, so staying open could only strand the update.
        exit(0)
    }
}

/// One decision per update, shared by the app and its helper, about who is responsible
/// for Staging if the update stops. It's a single file created atomically, so exactly
/// one side wins: the app saying "I'm quitting" or the helper saying "I've gone". Only
/// `quitting` means the app is really leaving; `revoked` means it changed its mind.
enum StagingHandoff {
    enum State: String, Sendable { case quitting, revoked, declined }
    private static func marker(_ operation: UUID) -> URL {
        SilkwireTemporary.directory.appendingPathComponent("silkwire-update-\(operation.uuidString).handoff")
    }
    private static func claim(_ state: State, _ operation: UUID) -> Bool {
        let target = marker(operation), draft = target.appendingPathExtension(UUID().uuidString)
        guard (try? Data(state.rawValue.utf8).write(to: draft)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: draft) }
        return link(draft.path, target.path) == 0
    }
    /// The app, before saving. False means the helper already left, so stay open.
    static func acknowledge(_ operation: UUID) -> Bool { claim(.quitting, operation) }
    /// The helper, giving up on an app that never answered. False means the app won.
    static func decline(_ operation: UUID) -> Bool { claim(.declined, operation) }
    /// The app, staying open after all (saving failed).
    static func revoke(_ operation: UUID) { try? Data(State.revoked.rawValue.utf8).write(to: marker(operation), options: .atomic) }
    static func state(_ operation: UUID) -> State? {
        (try? String(contentsOf: marker(operation), encoding: .utf8)).flatMap(State.init(rawValue:))
    }
    static func clear(_ operation: UUID) { try? FileManager.default.removeItem(at: marker(operation)) }
}

/// After an update that didn't happen, Staging may be closing because of it: the update
/// can be withdrawn in the moment after the app saw it take the lane. If the app said it
/// was quitting, wait for it to close however long saving takes, then reopen it. If the
/// app never answered, this helper leaves first, atomically, so the app knows to stay.
@MainActor enum StagingUpdateRecovery {
    @discardableResult static func reopenAfterHandoff(state: () -> StagingHandoff.State?, decline: () -> Bool, isRunning: () -> Bool, reopen: () async -> Bool, gracePolls: Int = 50, closingPolls: Int = 6000, delay: Duration = .milliseconds(100)) async -> Bool {
        var polls = 0
        while state() == nil {
            if polls >= gracePolls, decline() { return false }
            polls += 1
            try? await Task.sleep(for: delay)
        }
        for _ in 0..<closingPolls {
            guard state() == .quitting else { return false }
            guard isRunning() else { break }
            try? await Task.sleep(for: delay)
        }
        guard state() == .quitting, !isRunning() else { return false }
        return await reopen()
    }
}
