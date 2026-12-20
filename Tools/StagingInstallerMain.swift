import Foundation
import AppKit
import Darwin

// The standalone installer shares StagingHandoff with the app, but has no
// app test harness. Both production targets use Foundation’s temp directory.
enum SilkwireTemporary {
    static var directory: URL { FileManager.default.temporaryDirectory }
}

// Operator-only bootstrap for working app versions that predate the install sheet.
// Shares the exact installation/recovery implementation, and the exclusive host
// lane (StagingInstallLane over HostExecutionCoordinator), with the app. No seed,
// promotion or provider operation is exposed here. Deferred operations wait for
// the caller to exit before making a matched app/library recovery point.
/// Thread-safe stop flag for SIGTERM/SIGINT: while waiting for the lane it withdraws
/// the request; once admitted the install itself always finishes and is joined.
final class HelperStop: @unchecked Sendable {
    private let lock = NSLock(); private var stopped = false
    private var sources: [DispatchSourceSignal] = []
    var requested: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func request() { lock.lock(); stopped = true; lock.unlock() }
    func install() {
        for value in [SIGTERM, SIGINT] {
            signal(value, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: value, queue: .global())
            source.setEventHandler { [weak self] in guard let self else { return }; self.lock.lock(); self.stopped = true; self.lock.unlock() }
            source.resume(); sources.append(source)
        }
    }
}

@main struct StagingInstallerMain {
    /// Not an async main: Swift exits the process when an async main's run loop returns,
    /// and that loop can return at any moment once AppKit is involved, which would end
    /// this helper mid-install. The window lives in NSApp.run instead, Terminal runs in a
    /// loop that can't finish, and only `run` ends the process.
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let stop = HelperStop(), feed = StagingUpdateFeed()
        // Update's own window: it stays up after Staging closes, so progress and any
        // failure can't get lost. Terminal runs keep their plain [Staging] lines.
        let window = args.first?.hasPrefix("after-exit-") == true ? StagingUpdateWindow(feed: feed, restoring: args.first?.hasSuffix("restore") == true) : nil
        window?.onWithdraw = { stop.request() }
        // The progress view opens only after the blocker check (see `run`).
        window?.prepare()
        Task { @MainActor in await run(args, stop: stop, feed: feed, window: window); exit(0) }
        if window != nil { NSApplication.shared.run() }
        let keepAlive = Timer(timeInterval: 3600, repeats: true) { _ in }
        RunLoop.main.add(keepAlive, forMode: .common)
        while true { CFRunLoopRun() }
    }
    @MainActor static func run(_ args: [String], stop: HelperStop, feed: StagingUpdateFeed, window: StagingUpdateWindow?) async {
        let usage = """
        Silkwire Staging installer (operator-run)
        Target: /Applications/Silkwire Staging.app
          review APP                    Read identity and manifest; change nothing
          backups                       List retained bundles; change nothing
          holds                         Say what would hold up an update; change nothing
          install APP EXPECTED_MANIFEST  Back up and install reviewed Staging app
          review-restore APP            Say what restoring this backup would take out of the
                                        app, and the approval code for it; change nothing
          restore APP EXPECTED_MANIFEST  Restore reviewed app from backup folder. Its library
                                        needs that code in SILKWIRE_LIBRARY_RESTORE_APPROVAL;
                                        exit 3 means the library changed: review it again
          repair                        Finish what an interrupted install or restore left undone
        Install and restore run in Silkwire's exclusive host lane: they wait for running
        Silkwire work to finish (Ctrl-C withdraws) and new work waits until they end.
        Quit Silkwire Staging before install/restore. App and library are backed up together.
        """
        guard let action = args.first, action != "--help" else { print(usage); return }
        let failure: @Sendable (Int, String) -> NSError = { code, text in NSError(domain: "Silkwire.Installer", code: code, userInfo: [NSLocalizedDescriptionKey: text]) }
        let status: @MainActor (String) -> Void = { fputs("[Staging] " + $0 + "\n", stderr); feed.note($0) }
        let installer: StagingInstaller
        let coordinator: HostExecutionCoordinator
        #if SILKWIRE_UPDATER_TEST
        let root: URL?
        if action == "watch-sparkle", args.count == 3 {
            // The fixture is the nearest folder above the backup that carries the fixture marker
            // (Staging's backups are three folders down, Beta's two); installer(for:) still checks it.
            var candidate = URL(fileURLWithPath: args[2]).deletingLastPathComponent()
            while candidate.path != "/", !FileManager.default.fileExists(atPath: candidate.appendingPathComponent(".silkwire-updater-fixture").path) {
                candidate = candidate.deletingLastPathComponent()
            }
            root = candidate.path == "/" ? nil : candidate
        } else {
            root = ProcessInfo.processInfo.environment["SILKWIRE_TEST_INSTALL_ROOT"].map { URL(fileURLWithPath: $0) }
        }
        guard let root, let test = UpdaterTestLaunch.installer(for: root) else {
            fputs("This updater rehearsal helper only opens a marked disposable library.\n", stderr); exit(1)
        }
        installer = StagingInstaller(applications: test.applications, library: test.library, progress: { feed.note($0) }, counted: { feed.count($0) })
        coordinator = HostExecutionCoordinator(directory: test.library.appendingPathComponent("Host Ownership"))
        #else
        installer = StagingInstaller(progress: { fputs("[Staging] " + $0 + "\n", stderr); feed.note($0) }, counted: { feed.count($0) })
        coordinator = .application
        #endif
        if action == "watch-sparkle", args.count == 3 {
            do { try await StagingFirstLaunch.watchSparkle(installer, planURL: URL(fileURLWithPath: args[1])) }
            catch { fputs("Update launch watch did not start or finish: " + error.localizedDescription + "\n", stderr); exit(1) }
            return
        }
        stop.install()
        let lane = StagingInstallLane(coordinator: coordinator, observeSelfForks: true)
        // A Staging app with the blocker check passes --checked after the handoff: it has
        // already shown what was running, so only something it didn't settle is asked again.
        let libraryApproval = ProcessInfo.processInfo.environment["SILKWIRE_LIBRARY_RESTORE_APPROVAL"]
        let checked = args.count == 7 && args[6] == "--checked"
        let handoff = (args.count == 6 || checked) && args[4] == "--exclusive-operation" ? UUID(uuidString: args[5]) : nil
        do {
            var result: Any
            // after-exit-ACTION PID APP MANIFEST [--exclusive-operation UUID]
            if ["after-exit-install", "after-exit-restore"].contains(action), args.count == 4 || handoff != nil, let pid = Int32(args[1]), pid > 1 {
                let app = URL(fileURLWithPath: args[2]), manifest = args[3]
                let started = Date()
                // The app that handed off is identified by kernel unique ID, never by PID: it
                // started this helper, and the kernel keeps its unique ID as this process's
                // parent even after it exits. It is running only while PID `pid` still
                // belongs to that exact process, so a recycled PID never counts as Staging.
                guard case .live(let me) = try StagingInstallWorkload.identity(getpid()), getppid() == pid || getppid() == 1 else {
                    throw failure(1, "This update helper was not started by the Staging app it was asked to wait for. Nothing installed.")
                }
                let creator = me.parent
                let appRunning: @Sendable () -> Bool = {
                    if case .live(let id)? = try? StagingInstallWorkload.identity(pid), id.unique == creator { return true }
                    return false
                }
                // With a handoff the app keeps running (and its work keeps running) until we
                // hold the lane; it then quits. An older app quits at once, so bound the wait.
                // The app quits as soon as it sees us hold the lane, possibly between our
                // reservation and begin: once our record exists, its exit is expected.
                let registry = lane.coordinator.storage.directory
                let mayOperate: @MainActor () -> Bool = handoff.map { operation in {
                    guard !stop.requested else { return false }
                    if appRunning() { return true }
                    guard let records = try? PhysicalWorkOwnership(directory: registry, capacity: HostOwnershipStorage.capacity).snapshot() else { return true }
                    return records.contains { $0.operationID == operation && $0.holdsResources }
                } } ?? { !stop.requested && Date().timeIntervalSince(started) < 300 }
                let restoring = action == "after-exit-restore"
                // What is installed now, before any wait: only that may be moved aside.
                let seen = restoring ? try installer.installedState() : nil
                // What holds the update up, before any progress step, after any interrupted
                // install has been through its own recovery. Running work belongs to the
                // Staging app that handed off, so only that app can stop it. One registry-lock
                // deadline covers this check, the lane's admission and its final recheck.
                let box = try await StagingUpdateGate.run(lane, action: restoring ? .rollback : .install, operationID: handoff ?? UUID(),
                                                          excluding: handoff, checked: checked, window: window,
                                                          resource: installer.applications, mayOperate: mayOperate, status: status,
                                                          log: { fputs("[Staging] " + $0 + "\n", stderr) },
                                                          cancelled: { stop.request(); return failure(1, "The update was cancelled before it started. Nothing installed.") }) { () throws -> ResultBox in
                    feed.note("Waiting for Staging to close…")
                    let deadline = Date().addingTimeInterval(120)
                    while appRunning(), Date() < deadline, !stop.requested { Thread.sleep(forTimeInterval: 0.1) }
                    guard !stop.requested else { throw failure(1, "The update was cancelled before it started. Nothing installed.") }
                    guard !appRunning() else { throw failure(1, "Staging didn't close, so nothing was installed. Quit it with Cmd-Q, then try Update again.") }
                    let identity = try StagingInstaller.identify(app)
                    guard identity.manifestSHA256 == manifest else { throw failure(2, "The selected build changed. Nothing installed.") }
                    if restoring {
                        return ResultBox(try installer.recover(backup: .init(path: app, identity: identity, savedAt: nil), reviewed: identity, libraryApproval: libraryApproval, seen: seen,
                                                               askAgain: { RollbackReviewAlert.askFromInstaller($0, version: identity.shortRevision) }))
                    }
                    return ResultBox(try installer.install(candidate: app, reviewed: identity))
                }
                result = box.value
                handoff.map(StagingHandoff.clear)
                feed.note("Reopening Silkwire Staging…")
                if restoring { _ = NSWorkspace.shared.open(installer.target) }
                else { await StagingFirstLaunch.confirmFileInstall(installer, result: box.value) }
                await window?.finish()
            } else if action == "review", args.count == 2 {
                result = try StagingInstaller.identify(URL(fileURLWithPath: args[1])).asJSON
            } else if action == "review-restore", args.count == 2 {
                let app = URL(fileURLWithPath: args[1]), identity = try StagingInstaller.identify(app)
                let review = try installer.reviewLibraryRecovery(backup: .init(path: app, identity: identity, savedAt: nil))
                result = ["summary": review.summary, "list": review.list, "leaving": review.leaving.count, "damaged": review.damaged,
                          "approval": review.fingerprint, "manifestSHA256": identity.manifestSHA256, "revision": identity.revision]
            } else if action == "holds", args.count == 1 {
                print(UpdateBlockerCheck.readOnlyReport(directory: lane.coordinator.storage.directory)); return
            } else if action == "backups", args.count == 1 {
                result = installer.listBackups().map { backup -> [String: Any] in
                    ["path": backup.path.path, "identity": backup.identity?.asJSON ?? [:]]
                }
            } else if ["install", "restore"].contains(action) && args.count == 3 || action == "repair" && args.count == 1 {
                let repairing = action == "repair"
                let app = URL(fileURLWithPath: repairing ? installer.target.path : args[1]), manifest = repairing ? "" : args[2]
                let restoring = action != "install"
                // What is installed now, before any wait: only that may be repaired or moved aside.
                let seen = restoring ? try installer.installedState() : nil
                // Terminal: name every blocker first. Proved-stopped holds are cleared (and
                // logged); anything that needs recovery refuses; running work is waited for.
                // An interrupted install goes through its own evidence-based recovery first.
                let lockDeadline = RegistryLockDeadline()
                let blockers = try await HostRegistryLock.$deadline.withValue(lockDeadline) { () async throws -> [UpdateBlocker] in
                    await lane.recoverInterrupted()
                    return try await UpdateBlockerCheck.clearProvenStopped(lane.coordinator.storage)
                }
                for line in blockers.map(\.line) { fputs("[Staging] " + line + "\n", stderr) }
                let stuck = blockers.filter { if case .needsRecovery = $0.state { return true }; return false }
                guard stuck.isEmpty else { throw failure(1, "Nothing was installed. " + (UpdateBlockerPanel(blockers: blockers, canStop: false).footnote ?? "")) }
                let box = try await HostRegistryLock.$deadline.withValue(lockDeadline) { try await lane.run(restoring ? .rollback : .install, requester: UUID(), resource: installer.applications,
                                             mayOperate: { !stop.requested }, status: status) { () throws -> ResultBox in
                    if repairing { return ResultBox(["action": "repair", "repaired": try installer.repair(seen: seen) ?? ""]) }
                    let identity = try StagingInstaller.identify(app)
                    guard identity.manifestSHA256 == manifest else { throw NSError(domain: "Silkwire.StagingInstaller", code: 2, userInfo: [NSLocalizedDescriptionKey: "Manifest differs from the review. Nothing changed."]) }
                    if restoring { return ResultBox(try installer.recover(backup: .init(path: app, identity: identity, savedAt: nil), reviewed: identity, libraryApproval: libraryApproval, seen: seen)) }
                    return ResultBox(try installer.install(candidate: app, reviewed: identity))
                } }
                result = box.value
            } else {
                fputs(usage + "\n", stderr); exit(2)
            }
            let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed])
            print(String(decoding: data, as: UTF8.self))
        } catch {
            fputs(StagingInstallLane.describe(error) + "\n", stderr)
            if action.hasPrefix("after-exit-") {
                if stop.requested { window?.close() }
                else {
                    feed.fail((action.hasSuffix("restore") ? "Silkwire Staging did not go back. " : "The update did not finish. ") + StagingInstallLane.describe(error) + " If Staging doesn't come back on its own, open it from Applications.")
                    await window?.presentFailure()
                }
                // Never leave Staging closed after an update that didn't happen, including
                // one withdrawn just as the app began to quit. An older app calls without
                // a handoff and has already quit, so its departure is a given.
                await StagingUpdateRecovery.reopenAfterHandoff(state: { handoff == nil ? .quitting : StagingHandoff.state(handoff!) }, decline: { handoff.map(StagingHandoff.decline) ?? false }, isRunning: { installer.isRunning() }, reopen: {
                    await lane.reopenExclusively(resource: installer.applications, shouldOpen: { !installer.hasInterruptedOperation && !installer.isRunning() }, open: { _ = NSWorkspace.shared.open(installer.target) })
                })
                // A declined marker stays: it is how a late app learns this helper left.
                if let handoff, StagingHandoff.state(handoff) != .declined { StagingHandoff.clear(handoff) }
            }
            exit((error as NSError).domain == "Silkwire.StagingInstaller" && (error as NSError).code == StagingInstaller.reviewAgainCode ? 3 : 1)
        }
    }
}

/// Carries an installer receipt across the lane's joined task.
struct ResultBox: @unchecked Sendable { let value: [String: Any]; init(_ value: [String: Any]) { self.value = value } }
