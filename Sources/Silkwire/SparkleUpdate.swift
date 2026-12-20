#if SILKWIRE_SPARKLE
import AppKit
import Sparkle

/// Sparkle presents its standard windows and performs the download, verification and install.
@MainActor final class SparkleUpdate: NSObject, SPUUpdaterDelegate {
    static let shared = SparkleUpdate()
    private weak var store: ConversationStore?
    private var updater: SPUUpdater?
    private var preparing: Task<Void, Never>?
    private var admission: HostExecutionAdmission?
    private var watcher: Process?
    /// The update point folder the watch reports into; it writes its result there when it stops.
    private var watchPoint: URL?
    private var preparedVersion: String?
    private var relaunchApproved = false
    fileprivate private(set) var formatRefusal: String?
    private let lane = StagingInstallLane.application
    /// Only Beta builds link Sparkle. Never offer a channel for another edition or format.
    static var format: String { (AppEdition.current?.channelPrefix ?? "") + libraryFormat }
    static var libraryFormat: String { "sqlite-\(LibraryDatabase.schemaVersion)-workspace-\(ConversationWorkspace.currentFormat)" }
    /// Plain words for an item meant for another Silkwire app or another library format.
    static func refusal(for channel: String?) -> String {
        guard let channel, channel != format else { return "" }
        // A different schema on this edition's channel is a format mismatch.
        let ownPrefix = (AppEdition.current?.channelPrefix ?? "") + "sqlite-"
        let otherApp = !channel.hasPrefix(ownPrefix) && (channel.hasPrefix("sqlite-") || channel.hasSuffix(libraryFormat))
        return otherApp ? "The available update is for a different Silkwire app, so it was not installed. Nothing changed."
            : "The available update does not declare the same library format as this Silkwire. Nothing was installed."
    }

    func check(_ store: ConversationStore) {
        guard start(store) else { return }
        updater?.checkForUpdates()
    }

    #if SILKWIRE_UPDATER_TEST
    /// The check Sparkle runs on its own schedule (it honours skipped versions; a user's check doesn't).
    func checkInBackground(_ store: ConversationStore) {
        guard start(store) else { return }
        updater?.checkForUpdatesInBackground()
    }
    #endif

    private func start(_ store: ConversationStore) -> Bool {
        guard store.storageError == nil, store.environment.staging, !store.environment.agentTest, !store.environment.remoteTest,
              StagingInstaller.forWorkspace(store.environment.library).isInstalledCopy(Bundle.main.bundleURL) else {
            present("Open the installed Silkwire app with its library before checking for updates.")
            return false
        }
        self.store = store
        do {
            if updater == nil {
                let driver = SilkwireSparkleDriver(hostBundle: .main, delegate: nil)
                driver.gate = self
                let controller = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
                try controller.start()
                // Sparkle hides Remind Me Later when checks are disabled.
                controller.automaticallyChecksForUpdates = true
                controller.automaticallyDownloadsUpdates = false
                updater = controller
            }
            formatRefusal = nil
            return true
        } catch { present(error.localizedDescription); return false }
    }

    /// Sparkle's "skip" is the only answer that removes a downloaded update, so nothing installs it
    /// when Silkwire quits. It also hides that version from every later automatic check. A refusal
    /// is about this attempt (a watch that ended, a helper that doesn't match), never the version:
    /// put back exactly what the skip wrote, so the next automatic check offers it again.
    static let skipKeys = ["SUSkippedVersion", "SUSkippedMajorVersion", "SUSkippedMajorSubreleaseVersion"]
    fileprivate func skipWithoutHiding(_ reply: (SPUUserUpdateChoice) -> Void) {
        let defaults = UserDefaults.standard
        let before = Self.skipKeys.map { defaults.object(forKey: $0) }
        let restore = {
            for (key, value) in zip(Self.skipKeys, before) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        reply(.skip)
        SparkleUpdate.trace("skip wrote: " + Self.skipKeys.map { "\($0)=\(defaults.object(forKey: $0) ?? "none")" }.joined(separator: " "))
        restore()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            restore()
            SparkleUpdate.trace("skip undone: " + Self.skipKeys.map { "\($0)=\(defaults.object(forKey: $0) ?? "none")" }.joined(separator: " "))
        }
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> { [Self.format] }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        guard let installed = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init) else { return }
        let newer = appcast.items.filter { (Int($0.versionString) ?? 0) > installed }
        if !newer.isEmpty, newer.allSatisfy({ $0.channel != Self.format }) {
            formatRefusal = Self.refusal(for: newer.first?.channel ?? "unspecified")
            store?.status = formatRefusal ?? ""
        }
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard item.channel == Self.format, item.installationType == "application" else {
            throw nativeFailure(Self.refusal(for: item.channel ?? "unspecified").isEmpty ? "This release is not an application update. Nothing was installed." : Self.refusal(for: item.channel ?? "unspecified"))
        }
    }

    // Sparkle can install an already staged update when the app exits. Get the verified
    // backup and an independently running watcher before giving Sparkle the Install choice.
    // The later postponement callback still authorizes the normal relaunch.
    fileprivate func prepare(_ item: SUAppcastItem, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard preparing == nil, preparedVersion == nil, let store else { reply(.dismiss); return }
        preparing = Task { @MainActor in
            defer { preparing = nil }
            do {
                guard item.channel == Self.format, item.installationType == "application" else {
                    throw nativeFailure("This release uses a different or unspecified library format. Nothing was installed.")
                }
                let blockers = try await StagingUpdateGate.blockers(lane)
                guard blockers.allSatisfy({ $0.state == .running }) else {
                    throw nativeFailure(AppEdition.isBeta ? "Earlier Silkwire work needs a decision before updating: " + blockers.filter { $0.state != .running }.map(\.line).joined(separator: " ") : "Earlier Silkwire work needs a decision before updating. Open Install from File to review what is holding it.")
                }
                let settling = Set(store.conversations.flatMap { room in
                    (room.backgroundJobs ?? []).filter { [.running, .stopping].contains($0.phase) }.map(\.id)
                })
                store.status = "Update waiting for running Silkwire work to finish…"
                let installer = StagingInstaller.forWorkspace(store.environment.library)
                // Bounded (test 10f): it never waits for hours. After the lane's limit it stops and
                // says what it was waiting for.
                let waitStarted = Date()
                var waitedTooLong = false
                do {
                    admission = try await lane.coordinator.admitExclusive(operationID: UUID(), requester: UUID(), resource: installer.applications,
                        mayOperate: {
                            if Date().timeIntervalSince(waitStarted) >= StagingInstallLane.waitLimit { waitedTooLong = true; return false }
                            return !Task.isCancelled
                        })
                } catch where waitedTooLong {
                    let running = store.conversations.flatMap { room in (room.backgroundJobs ?? []).filter { !$0.isEnded }.map { "“\($0.title)” in \(room.title)" } }
                    throw nativeFailure("The update stopped waiting after \(Int(StagingInstallLane.waitLimit)) seconds and won't retry on its own. It was waiting for running Silkwire work to finish" + (running.isEmpty ? "." : ": " + running.joined(separator: ", ") + ".") + " Nothing was installed. Try Update again when that work is done.")
                }
                let resultDeadline = Date().addingTimeInterval(45)
                // Physical work can release its slot just before the host publishes the
                // durable result. Give that result time to reach the room before saving it.
                while !store.everyRoomIdle || awaitingRoomResults(store, for: settling) {
                    if let reason = store.storageError { throw nativeFailure(reason) }
                    guard Date() < resultDeadline else {
                        throw nativeFailure("A teammate's stopping point or saved result could not be confirmed. Nothing was installed.")
                    }
                    try await Task.sleep(for: .milliseconds(150))
                }
                store.status = "Making a verified app and library backup…"
                let backup = try store.prepareSparkleBackup(installer)
                // Which library this is, by room ID: the new build must find the same one (test 10a/b).
                try StagingFirstLaunch.recordLibrary(store.conversations.map(\.id), at: backup.deletingLastPathComponent())
                let (job, ready) = try StagingFirstLaunch.arm(installer, backup: backup, nextVersion: item.versionString)
                watcher = job
                watchPoint = backup.deletingLastPathComponent()
                // The watch must outlive this app. If it ends while this app is still running, the
                // update can no longer be watched: stop Sparkle's waiting installer (beta job 1).
                job.terminationHandler = { [weak self] ended in
                    Task { @MainActor in self?.watchEnded(ended) }
                }
                Self.trace("armed helper pid \(job.processIdentifier) for \(item.versionString)")
                let deadline = Date().addingTimeInterval(12)
                while job.isRunning, Date() < deadline, !FileManager.default.fileExists(atPath: ready.path) {
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard job.isRunning, FileManager.default.fileExists(atPath: ready.path) else {
                    throw nativeFailure("The outside update helper did not confirm it could watch the next launch. Nothing was installed.")
                }
                preparedVersion = item.versionString
                watchUntilHandedOver(job)
                Self.trace("prepared; replying install")
                reply(.install)
            } catch {
                await Task { @MainActor in await self.release() }.value
                reply(.dismiss)
                if !(error is CancellationError) { present("Silkwire couldn't prepare the update. " + error.localizedDescription) }
            }
        }
    }

    private func awaitingRoomResults(_ store: ConversationStore, for settling: Set<UUID>) -> Bool {
        store.conversations.contains { room in
            (room.backgroundJobs ?? []).contains { card in
                if [.running, .stopping].contains(card.phase) { return true }
                guard settling.contains(card.id), card.phase == .completed, !card.resultAcknowledged else { return false }
                guard let receipt = card.resultID?.uuidString.lowercased() else { return true }
                return !room.messages.contains { $0.author == BackgroundJobText.resultAuthor && $0.requestId == receipt }
            }
        }
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock install: @escaping () -> Void) -> Bool {
        Task { @MainActor in
            guard preparedVersion == item.versionString, watching, let store,
                  store.updateProtectingLibrary, store.storageError == nil else {
                present("The verified update backup or launch watch could not be confirmed. Restart is paused.")
                return
            }
            relaunchApproved = true
            // macOS refuses to quit while a sheet is attached (first-run setup, an editor…), before
            // applicationShouldTerminate can close it; the person already chose Install Update, so
            // close them now or the restart never happens (beta job 1, test 10).
            var closed = await Self.closeSheetsForRestart()
            if !closed {
                // A sheet the app can't close for them: ask, and go ahead once it's closed. If it never
                // is, the watch gives up and watchEnded stops Sparkle's installer (nothing unwatched).
                Self.trace("sheets STILL OPEN after 5 s; asking the person to close them")
                store.status = "The update is ready. Close the open sheet in \(AppEdition.displayName) to restart and finish it."
                let deadline = Date().addingTimeInterval(max(5, StagingInstallLane.waitLimit - 10))
                while Date() < deadline, watching, !closed {
                    try? await Task.sleep(for: .milliseconds(500))
                    closed = NSApp.windows.allSatisfy { $0.attachedSheet == nil } && NSApp.modalWindow == nil
                }
                guard closed, watching else {
                    Self.trace("sheets never closed; restart not handed over")
                    return
                }
            }
            // The last moment to find the watch gone (it may have stopped while this app was busy).
            guard watching else {
                Self.trace("watch gone just before the restart; not handed over")
                if let job = watcher { watchEnded(job) }
                return
            }
            Self.trace("relaunch approved; sheets closed; handing over to Sparkle")
            install()
        }
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        if !relaunchApproved { Task { @MainActor in await release() } }
    }

    /// Test 10g: before Sparkle replaces the working app, look inside the update it downloaded and
    /// unpacked. It must be this same Silkwire app (identifier and edition), read the same library
    /// format, and carry its update helper, executable. Anything missing refuses the update before
    /// the working app is touched, naming the missing piece. Returns nil when it is fine.
    fileprivate func extractedUpdateProblem() -> String? {
        guard let version = preparedVersion else { return "Silkwire had no prepared update to check." }
        guard let app = Self.extractedApp(version: version) else {
            return "Silkwire couldn't find the downloaded update to check it."
        }
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] else {
            return "The downloaded update has no readable Info.plist."
        }
        guard info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier else {
            return "The downloaded update is a different app (\(info["CFBundleIdentifier"] as? String ?? "no identifier")), not this Silkwire."
        }
        guard let edition = AppEdition.of(info), edition == AppEdition.current else {
            return "The downloaded update doesn't say it is this Silkwire app."
        }
        guard info["SilkwireLibraryFormat"] as? String == Self.libraryFormat else {
            return "The downloaded update was built for a different library format (\(info["SilkwireLibraryFormat"] as? String ?? "none")), so it can't safely open your library."
        }
        let helperName = (AppEdition.current ?? .staging).helperName
        let helper = app.appendingPathComponent("Contents/Helpers/" + helperName)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: helper.path, isDirectory: &isFolder), !isFolder.boolValue else {
            return "The downloaded update is missing its update helper (Contents/Helpers/\(helperName))."
        }
        guard access(helper.path, X_OK) == 0 else {
            return "The downloaded update's helper (Contents/Helpers/\(helperName)) can't run."
        }
        // Present and runnable is not enough: the helper must be the one built with this app, for
        // this Silkwire, speaking this protocol (receipt 2, item 1). Read, never run.
        guard let helperInfo = CFBundleCopyInfoDictionaryForURL(helper as CFURL) as? [String: Any],
              let helperProtocol = helperInfo["SilkwireHelperProtocol"] as? Int else {
            return "The downloaded update's helper (Contents/Helpers/\(helperName)) doesn't say which Silkwire build it comes from, so it can't be trusted to finish the update."
        }
        guard let helperEdition = AppEdition.of(helperInfo), helperEdition == AppEdition.current else {
            return "The downloaded update's helper (Contents/Helpers/\(helperName)) is for a different Silkwire app (\(helperInfo["SilkwireEdition"] as? String ?? "none"))."
        }
        guard helperProtocol == StagingFirstLaunch.helperProtocol else {
            return "The downloaded update's helper (Contents/Helpers/\(helperName)) speaks a different update protocol (\(helperProtocol)) than this Silkwire (\(StagingFirstLaunch.helperProtocol))."
        }
        guard let appRevision = info["SilkwireGitRevision"] as? String, let appBuilt = info["SilkwireBuiltAt"] as? String,
              helperInfo["SilkwireGitRevision"] as? String == appRevision, helperInfo["SilkwireBuiltAt"] as? String == appBuilt else {
            return "The downloaded update's helper (Contents/Helpers/\(helperName)) comes from a different build than the app it came with, so they can't be trusted to work together."
        }
        guard access(app.appendingPathComponent("Contents/MacOS/Silkwire").path, X_OK) == 0 else {
            return "The downloaded update's app program (Contents/MacOS/Silkwire) is missing or can't run."
        }
        return nil
    }

    /// Where Sparkle 2.10.1 unpacks an update before installing it: under this app's caches folder,
    /// org.sparkle-project.Sparkle. The newest app there with the expected version is the one.
    static func extractedApp(version: String) -> URL? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        var roots = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        roots.append(WorkspaceEnvironment.passwordHome.appendingPathComponent("Library/Caches"))
        var found: [(URL, Date)] = []
        for root in Set(roots.map { $0.appendingPathComponent(id + "/org.sparkle-project.Sparkle", isDirectory: true).standardizedFileURL }) {
            guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walk {
                if walk.level > 6 { walk.skipDescendants(); continue }
                guard url.pathExtension == "app" else { continue }
                walk.skipDescendants()
                guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                      let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
                      info["CFBundleVersion"] as? String == version || info["CFBundleShortVersionString"] as? String == version else { continue }
                found.append((url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast))
            }
        }
        return found.max { $0.1 < $1.1 }?.0
    }

    fileprivate func refuseExtracted(_ problem: String) {
        Task { @MainActor in
            await release()
            present("This update wasn't installed: " + problem + " Your current Silkwire wasn't changed and keeps working.")
        }
    }

    fileprivate var mayInstallPreparedUpdate: Bool {
        preparedVersion != nil && watching && store?.updateProtectingLibrary == true
    }

    /// AppKit's termination reply remains pending until the existing host exclusion is released.
    func finishForQuit() async {
        preparing?.cancel()
        if let admission {
            self.admission = nil
            do { try await lane.coordinator.finishPersistently(admission, exit: .verified(evidence: "The app completed its update preparation."), patience: .seconds(12)) }
            catch { NSLog("Update ownership release: %@", error.localizedDescription) }
        }
    }

    var quitNeedsPreparation: Bool { admission != nil || preparing != nil }

    /// The launch watch is really still running. Process.isRunning lags (it changes only when this
    /// app handles the exit), so also: the helper hasn't written its result (it always does when it
    /// stops), and its process isn't an exited one waiting to be collected (test 10f).
    private var watching: Bool {
        guard let job = watcher, job.isRunning else { return false }
        if let point = watchPoint, FileManager.default.fileExists(atPath: point.appendingPathComponent(StagingFirstLaunch.resultName).path) { return false }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, job.processIdentifier]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return info.kp_proc.p_stat != SZOMB
    }
    /// The launch watch ended while this app still runs (it gave up, or failed). Sparkle's
    /// installer may still be waiting to install on the next quit, unwatched: stop it, from this
    /// app's own bundle only, and say plainly that nothing was installed.
    /// While a watch is armed, check every 2 s that it is still alive, whichever way Sparkle goes
    /// next (test 10f: after a pause Sparkle may report an error instead of asking to install, and
    /// the exit may never reach this app). The helper writes its result only when it stops, and in
    /// a good update this app has quit by then.
    private func watchUntilHandedOver(_ job: Process) {
        Task { @MainActor [weak self] in
            while let self, self.watcher === job {
                try? await Task.sleep(for: .seconds(2))
                if self.watcher === job, !self.watching { Self.trace("watch found ended (check)"); self.watchEnded(job); return }
            }
        }
    }
    /// The watch may have ended without its exit reaching this app (test 10f: this app was paused
    /// while the helper gave up). Handle it as an ended watch: say so, stop the waiting installer.
    fileprivate func noticeEndedWatch() {
        if let job = watcher, !watching { Self.trace("watch found ended"); watchEnded(job) }
    }
    private func watchEnded(_ job: Process) {
        guard watcher === job else { return }
        // terminationStatus may only be read once Foundation has seen the exit.
        Self.trace("helper ended" + (job.isRunning ? " (exit not yet collected)" : " with \(job.terminationStatus)") + " while this app runs")
        let stopped = Self.stopWaitingInstaller()
        Self.trace("stopped waiting Sparkle installer processes: \(stopped)")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        Task { @MainActor in
            await release()
            relaunchApproved = false
            Self.trace("released after the watch ended; telling the person")
            // An alert as well as the status line: the person pressed Install, and the status line
            // is shared with everything else the app reports.
            present("The update didn't finish, so nothing was installed. You're still on Silkwire \(version).")
        }
    }
    /// SIGTERM to Sparkle's Autoupdate and Updater processes that run from THIS app's bundle.
    static func stopWaitingInstaller() -> [Int32] {
        let sparkle = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/Sparkle.framework").resolvingSymlinksInPath().path + "/"
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var stopped: [Int32] = []
        for pid in pids.prefix(max(0, count)) where pid > 0 && pid != getpid() {
            var buffer = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
            let path = URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
            if path.hasPrefix(sparkle), kill(pid, SIGTERM) == 0 { stopped.append(pid) }
        }
        return stopped
    }
    /// Closes attached sheets and any modal session, as quitting does, so the restart can go ahead.
    /// Waits (up to 5 s) until none is attached any more: a closing sheet still blocks the quit.
    static func closeSheetsForRestart() async -> Bool {
        NotificationCenter.default.post(name: Notification.Name("SilkwireDismissEditors"), object: nil)
        let deadline = Date().addingTimeInterval(5)
        var clearSince: Date?
        while Date() < deadline {
            if NSApp.modalWindow != nil { NSApp.abortModal() }
            let open = NSApp.windows.compactMap(\.attachedSheet)
            for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
            if open.isEmpty && NSApp.modalWindow == nil {
                if let since = clearSince, Date().timeIntervalSince(since) >= 0.5 { return true }
                clearSince = clearSince ?? Date()
            } else { clearSince = nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
    /// Rehearsal builds only: each update step, in the fixture ("Sparkle Trace.log").
    static func trace(_ line: String) {
        #if SILKWIRE_UPDATER_TEST
        guard let root = StagingInstaller.testInstallContext?.applications.deletingLastPathComponent() else { return }
        let url = root.appendingPathComponent("Sparkle Trace.log")
        let text = ISO8601DateFormatter().string(from: Date()) + " " + line + "\n"
        if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(Data(text.utf8)); try? handle.close() }
        else { try? Data(text.utf8).write(to: url) }
        #endif
    }

    private func release() async {
        watcher?.terminate()
        watcher = nil
        preparedVersion = nil
        await finishForQuit()
        store?.updateProtectingLibrary = false
        store?.status = ""
    }

    private func present(_ reason: String) {
        store?.status = reason
        Self.alert(reason)
    }
    #if SILKWIRE_UPDATER_TEST
    private static var rehearsalAlerts: [NSAlert] = []
    #endif
    /// One plain alert. In a disposable rehearsal it says it is a test and closes itself (test 10f).
    static func alert(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Silkwire Update"
        alert.informativeText = text
        #if SILKWIRE_UPDATER_TEST
        // No nested modal loop in a rehearsal: one aborted from a timer left the app's own async
        // work stalled (tests 6, 10f, 10g). The alert is an ordinary window that says it is a test
        // and closes itself; a person ends the real one with its button.
        alert.messageText = "Silkwire Update — REHEARSAL (test only)"
        UpdaterRehearsalJobs.lastAlert = text
        alert.layout()
        alert.window.title = "Silkwire Update — REHEARSAL (test only)"
        alert.window.makeKeyAndOrderFront(nil)
        rehearsalAlerts.append(alert)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            alert.window.orderOut(nil)
            rehearsalAlerts.removeAll { $0 === alert }
        }
        return
        #else
        alert.runModal()
        #endif
    }
}

@MainActor private final class SilkwireSparkleDriver: SPUStandardUserDriver {
    weak var gate: SparkleUpdate?

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        SparkleUpdate.trace("found: \(item.versionString) userInitiated=\(state.userInitiated)")
        super.showUpdateFound(with: item, state: state) { [weak self] choice in
            guard choice == .install else { reply(choice); return }
            guard let gate = self?.gate else { reply(.dismiss); return }
            gate.prepare(item, reply: reply)
        }
    }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // The user already confirmed this exact update in Sparkle's release-notes window.
        // Cancel any resumed install that lacks our verified backup.
        guard let gate, gate.mayInstallPreparedUpdate else {
            SparkleUpdate.trace("ready: not prepared; skip")
            gate?.noticeEndedWatch()
            if let gate { gate.skipWithoutHiding(reply) } else { reply(.skip) }
            return
        }
        // Skip (not dismiss) removes the downloaded copy, so Sparkle can't install it on quit;
        // the version itself stays on offer (skipWithoutHiding).
        if let problem = gate.extractedUpdateProblem() { SparkleUpdate.trace("ready: refused: " + problem); gate.skipWithoutHiding(reply); gate.refuseExtracted(problem); return }
        SparkleUpdate.trace("ready: checked; install")
        reply(.install)
    }

    #if SILKWIRE_UPDATER_TEST
    /// Sparkle's own error alert never closes itself and would hold a disposable rehearsal app
    /// (test 10f: after a helper gives up, Sparkle reports its stopped installer).
    override func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        SparkleUpdate.trace("updater error shown: \(error.localizedDescription)")
        SparkleUpdate.alert(error.localizedDescription)
        acknowledgement()
    }
    #endif
    override func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        if let refusal = gate?.formatRefusal {
            SparkleUpdate.alert(refusal)
            acknowledgement()
        } else {
            #if SILKWIRE_UPDATER_TEST
            // Sparkle's own alert never closes itself and would hold a disposable rehearsal app.
            SparkleUpdate.alert(error.localizedDescription)
            acknowledgement()
            #else
            super.showUpdateNotFoundWithError(error, acknowledgement: acknowledgement)
            #endif
        }
    }

}
#endif

#if SILKWIRE_UPDATER_TEST
import Foundation

/// In the disposable updater build, a fixture runs through the real background host,
/// work registry, result outbox and room desk. Only its executor is synthetic.
@MainActor enum UpdaterRehearsalJobs {
    /// The last update alert's words, for the rehearsal's report.
    static var lastAlert = ""
    private static var hosts: [UUID: HostBackgroundJobService] = [:]
    private static var executors: [UUID: AgentTestJobExecutor] = [:]

    static func wiring() -> BackgroundJobDesk.Wiring {
        .init(host: { room in
            guard let host = hosts[room] else { throw BackgroundWorkError.unavailable }
            return host
        }, scope: { room, workspace, agent in
            .init(projectID: room, conversationID: room, workspaceID: workspace, agentID: agent, sourceRevision: String(repeating: "1", count: 40))
        }, open: { try await open($0) }, attach: { store in
            for room in store.conversations where !(room.backgroundJobs ?? []).isEmpty { try? await open(room.id) }
        })
    }

    private static func open(_ room: UUID) async throws {
        guard hosts[room] == nil else { return }
        guard let fixture = StagingInstaller.testInstallContext else { throw BackgroundWorkError.unavailable }
        let root = fixture.library.appendingPathComponent("Synthetic Jobs/" + room.uuidString)
        let workspace = root.appendingPathComponent("executor")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let ledgerFolder = try AgentTestRoomDemo.prepareLedger(root)
        // Foundation can shorten /private/var to /var. The ledger rejects symlinks
        // on every component, so pass the actual path as the app's normal job bootstrap does.
        guard let realLedger = realpath(ledgerFolder.path, nil) else { throw BackgroundWorkError.unavailable }
        let ledger = URL(fileURLWithPath: String(cString: realLedger), isDirectory: true)
        free(realLedger)
        let storage = try await BackgroundWorkStorageSession.open(directory: ledger, projectID: room, conversationID: room)
        let executor = AgentTestJobExecutor(audit: root.appendingPathComponent("executor-audit.jsonl"))
        let execution = HostBackgroundExecution(coordinator: .application, resolve: { scope in
            guard scope.conversationID == room, scope.workspaceID == room, scope.agentID == "codex" else { throw BackgroundWorkError.invalidInput }
            return HostAuthorizedWorkspace(executionRoot: workspace, conflictRoot: workspace)
        }, cancel: { _ in }, join: { await executor.join($0) })
        hosts[room] = try await HostBackgroundJobService.open(storage: storage, execution: execution,
            authorize: { $0.conversationID == room && $0.workspaceID == room && $0.agentID == "codex" },
            execute: { try await executor.execute($0) })
        executors[room] = executor
    }

    static func runIfRequested(_ store: ConversationStore) async {
        guard let fixture = StagingInstaller.testInstallContext, let desk = store.jobDesk else { return }
        let root = fixture.applications.deletingLastPathComponent()
        let request = root.appendingPathComponent("Run Rehearsal Job")
        guard let expected = try? String(contentsOf: request, encoding: .utf8),
              expected == Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              (try? FileManager.default.removeItem(at: request)) != nil else { return }
        let room = store.conversation.id
        let work = Task { await desk.submit(conversationID: room, agent: "codex", workspaceID: room,
            args: ["action": "run", "command": "Updater rehearsal teammate job"], originRequestID: UUID().uuidString.lowercased()) }
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline, !Task.isCancelled {
            if let executor = executors[room], let id = executor.active.first {
                // End this step and go on to the next (the job stays running): test 10a.
                let next = root.appendingPathComponent("Checkpoint Rehearsal Job")
                if FileManager.default.fileExists(atPath: next.path), (try? FileManager.default.removeItem(at: next)) != nil {
                    executor.outcomes[id] = "checkpoint:Updater rehearsal step 1 done; step 2 next."
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                let execution = root.appendingPathComponent("Rehearsal Job Running")
                if !FileManager.default.fileExists(atPath: execution.path) {
                    try? Data(id.uuidString.utf8).write(to: execution, options: .atomic)
                }
                if FileManager.default.fileExists(atPath: root.appendingPathComponent("Finish Rehearsal Job").path) {
                    executor.outcomes[id] = "Updater rehearsal result: the teammate finished its owned step."
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        _ = await work.value
    }
}
#endif
