import AppKit
import Darwin
import Foundation

/// This code also runs in the installer executable, outside the bundle Sparkle replaces.
@MainActor enum StagingFirstLaunch {
    struct Plan: Codable {
        let backup: URL
        let previous: InstalledUpdateBuild
        let nextVersion: String
        let installerPID: pid_t
        let installerUnique: UInt64
    }

    /// The helper and app rendezvous beside the app backup. The library admission record
    /// retains its existing format and is still the only authority for app rollback.
    private struct LaunchWatch: Codable {
        let point: URL
        let previous: InstalledUpdateBuild
        let nextVersion: String
        let helper: StagingInstallWorkload.Identity

        var started: URL { point.appendingPathComponent("First Launch Process.json") }
        var quit: URL { point.appendingPathComponent("First Launch Normal Quit.json") }

        static func address(_ installer: StagingInstaller) -> URL {
            installer.backups.appendingPathComponent("Active First Launch.json")
        }

        static func publish(_ installer: StagingInstaller, backup: URL, previous: InstalledUpdateBuild,
                            nextVersion: String) throws -> Self {
            guard case .live(let helper) = try StagingInstallWorkload.identity(getpid()) else {
                throw CocoaError(.fileReadUnknown)
            }
            let point = backup.deletingLastPathComponent().standardizedFileURL
            guard point.deletingLastPathComponent().path == installer.backups.standardizedFileURL.path,
                  point.resolvingSymlinksInPath().path == point.path else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let watch = Self(point: point, previous: previous, nextVersion: nextVersion, helper: helper)
            try JSONEncoder().encode(watch).write(to: address(installer), options: .atomic)
            return watch
        }

        static func process(at file: URL) -> StagingInstallWorkload.Identity? {
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(StagingInstallWorkload.Identity.self, from: data)
        }
    }

    private(set) static var quitting: (URL, StagingInstallWorkload.Identity)?
    /// The rendezvous folder when this process is the first launch of a Sparkle update.
    private(set) static var activePoint: URL?
    static var isUpdateFirstLaunch: Bool { activePoint != nil }

    // MARK: An update proves itself (beta job 1, tests 10b and 10c)
    //
    // The update counts as complete only when the new build has reopened the SAME library (every
    // room the old build had, by ID; an empty new library fails) and passed a safe read-and-write
    // check. Until then it is pending: the helper says "Update paused. Silkwire is checking your
    // library." and never "complete". "Your library is safe" is said only by an app that has just
    // opened the library and checked it.
    static let roomsName = "Library Rooms.json", verifiedName = "Update Verified.json"
    static let newBuildPausedName = "Update Paused By New Build.json", resultName = "Update Result.json"
    static let pausedMarkerName = "Update Paused.json"
    static let pausedLead = "Update paused. Silkwire is checking your library."
    /// What the update helper and the app agree on (the helper's embedded SilkwireHelperProtocol).
    static let helperProtocol = 1
    struct Verified: Codable { let process: StagingInstallWorkload.Identity; let version: String; let rooms: Int; let checkedAt: Date }
    /// `rooms`: every room the old build had before the update (by ID), copied from the update point,
    /// so the old build, put back, can check them one by one before it says "safe". `point`: where
    /// the backup from before the update is kept.
    struct Paused: Codable { let reason: String; let version: String; let at: Date; var rooms: [String]? = nil; var point: String? = nil }

    /// The old build, before it hands over: which library this is, by room ID.
    static func recordLibrary(_ rooms: [UUID], at point: URL) throws {
        try JSONEncoder().encode(rooms.map(\.uuidString).sorted()).write(to: point.appendingPathComponent(roomsName), options: .atomic)
    }

    /// Before the new build claims the library: can it really read and write it? A locked or
    /// wrong-owner file, or a folder it can't write, stops it here, before anything changes.
    static func libraryProblem(_ library: URL) -> String? {
        guard isUpdateFirstLaunch else { return nil }
        return fileProblem(library)
    }
    /// The same file check anywhere (owner, lock flags, read and write access, a probe write): the
    /// previous build uses it too before it may say the library is safe after a paused update.
    static func fileProblem(_ library: URL) -> String? {
        let files = FileManager.default
        var names = (try? files.contentsOfDirectory(atPath: library.path)) ?? []
        let sqlite = library.appendingPathComponent("SQLite Library")
        if let inner = try? files.contentsOfDirectory(atPath: sqlite.path) { names += inner.map { "SQLite Library/" + $0 } }
        for name in names.sorted() where !name.hasPrefix(".") || name == ".conversation.lock" {
            let path = library.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            if info.st_uid != getuid() { return "“\(name)” in your library belongs to another user account, so this Silkwire can't safely change it." }
            if info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) != 0 { return "“\(name)” in your library is locked, so this Silkwire can't safely change it." }
            if access(path, R_OK | W_OK) != 0 { return "“\(name)” in your library can't be read and written (\(String(cString: strerror(errno))))." }
        }
        let probe = library.appendingPathComponent(".update-check-" + UUID().uuidString)
        let fd = open(probe.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return "Your library folder can't be written (\(String(cString: strerror(errno))))." }
        let wrote = write(fd, "check", 5) == 5 && fsync(fd) == 0
        close(fd); unlink(probe.path)
        return wrote ? nil : "Your library folder couldn't finish a test write."
    }

    /// The new build could not use the library. It writes why for the helper. If it never
    /// claimed the library (its build record), it quits so the helper can put the old build back.
    static func reportUnusableLibrary(_ reason: String, claimed: Bool) {
        guard let point = activePoint else { return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let paused = Paused(reason: reason, version: version, at: Date())
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(paused).write(to: point.appendingPathComponent(newBuildPausedName), options: .atomic)
        log(pausedLead + " " + reason)
        if !claimed { announceQuit(); exit(75) }
    }


    static func registerLaunch() {
        let installer = StagingInstaller.testInstallContext ?? StagingInstaller()
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard app.path == installer.target.resolvingSymlinksInPath().path,
              let build = try? InstalledUpdateBuild.read(app),
              let data = try? Data(contentsOf: LaunchWatch.address(installer)),
              let watch = try? JSONDecoder().decode(LaunchWatch.self, from: data),
              watch.point.deletingLastPathComponent().path == installer.backups.standardizedFileURL.path,
              watch.point.resolvingSymlinksInPath().path == watch.point.path,
              build.version == watch.nextVersion, build.builtAt > watch.previous.builtAt,
              case .live(let helper)? = try? StagingInstallWorkload.identity(watch.helper.pid),
              helper.unique == watch.helper.unique,
              case .live(let process)? = try? StagingInstallWorkload.identity(getpid()) else { return }

        do {
            // A later launch cannot claim this watching session or mask the first launch's crash.
            try JSONEncoder().encode(process).write(to: watch.started, options: .withoutOverwriting)
            quitting = (watch.quit, process)
            activePoint = watch.point
        } catch {
            log("Could not register this process with the update helper: " + error.localizedDescription)
        }
    }

    static func announceQuit() {
        guard let (file, process) = quitting else { return }
        do {
            try JSONEncoder().encode(process).write(to: file, options: .withoutOverwriting)
        } catch {
            log("Could not record normal quit for the update helper: " + error.localizedDescription)
        }
    }

    static func arm(_ installer: StagingInstaller, backup: URL, nextVersion: String) throws -> (Process, URL) {
        let folder = backup.deletingLastPathComponent()
        let source = installer.target.appendingPathComponent("Contents/Helpers/" + (AppEdition.current ?? .staging).helperName)
        let helper = folder.appendingPathComponent("silkwire-first-launch")
        try FileManager.default.copyItem(at: source, to: helper)
        let planURL = folder.appendingPathComponent("First Launch.json")
        guard case .live(let identity) = try StagingInstallWorkload.identity(getpid()) else {
            throw CocoaError(.fileReadUnknown)
        }
        let plan = Plan(backup: backup, previous: try InstalledUpdateBuild.read(backup),
                        nextVersion: nextVersion, installerPID: getpid(), installerUnique: identity.unique)
        try JSONEncoder().encode(plan).write(to: planURL, options: .atomic)
        let job = Process()
        job.executableURL = helper
        job.arguments = ["watch-sparkle", planURL.path, folder.path]
        let log = folder.appendingPathComponent("First Launch.log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: log)
        job.standardOutput = output
        job.standardError = output
        try job.run()
        return (job, folder.appendingPathComponent("First Launch Ready"))
    }

    static func watchSparkle(_ installer: StagingInstaller, planURL: URL) async throws {
        let plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: planURL))
        let point = plan.backup.deletingLastPathComponent().standardizedFileURL
        guard point.deletingLastPathComponent().path == installer.backups.standardizedFileURL.path,
              planURL.deletingLastPathComponent().standardizedFileURL.path == point.path,
              plan.backup.lastPathComponent == installer.target.lastPathComponent,
              plan.previous == (try InstalledUpdateBuild.read(plan.backup)) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let watch = try LaunchWatch.publish(installer, backup: plan.backup, previous: plan.previous, nextVersion: plan.nextVersion)
        try Data().write(to: point.appendingPathComponent("First Launch Ready"), options: .withoutOverwriting)
        // Bounded (test 10f): the old app quits as soon as Sparkle installs. If it hasn't within
        // the lane's wait limit, the helper stops and says what it was waiting for.
        let quitDeadline = Date().addingTimeInterval(StagingInstallLane.waitLimit)
        while case .live(let identity)? = try? StagingInstallWorkload.identity(plan.installerPID), identity.unique == plan.installerUnique {
            guard Date() < quitDeadline else {
                announce(pausedLead + " The update helper was waiting for Silkwire \(plan.previous.version) to quit so the new version could be put in place, and it didn't quit in time. The helper stopped and won't try again; nothing was installed by it.", at: plan.backup, complete: false)
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let build = try? InstalledUpdateBuild.read(installer.target),
               build != plan.previous, build.version == plan.nextVersion {
                await confirm(installer, backup: plan.backup, update: build, requestOpen: false, launchWatch: watch)
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        announce(pausedLead + " The update helper waited for the new version to be put in place, and it wasn't. The helper stopped and won't try again. Nothing was restored or changed by it.", at: plan.backup, complete: false)
    }

    static func confirmFileInstall(_ installer: StagingInstaller, result: [String: Any]) async {
        guard result["action"] as? String == "install", let backupPath = result["backup"] as? String,
              let update = try? InstalledUpdateBuild.read(installer.target) else {
            _ = NSWorkspace.shared.open(installer.target)
            return
        }
        let backup = URL(fileURLWithPath: backupPath)
        // A failure to record the quit handshake must not bypass the existing launch and
        // rollback checks for an install that already happened.
        let launchWatch: LaunchWatch?
        do {
            let previous = try InstalledUpdateBuild.read(backup)
            launchWatch = try LaunchWatch.publish(installer, backup: backup, previous: previous, nextVersion: update.version)
        } catch {
            log("Could not prepare normal quit tracking: " + error.localizedDescription)
            launchWatch = nil
        }
        await confirm(installer, backup: backup, update: update, requestOpen: true, launchWatch: launchWatch)
    }

    private static var timeout: TimeInterval {
        #if SILKWIRE_UPDATER_TEST
        28
        #else
        120
        #endif
    }

    @MainActor private final class Watch {
        var launched = false
    }

    private static func confirm(_ installer: StagingInstaller, backup: URL, update: InstalledUpdateBuild,
                                requestOpen: Bool, launchWatch: LaunchWatch?) async {
        guard let previous = try? InstalledUpdateBuild.read(backup), update.builtAt > previous.builtAt else {
            announce(pausedLead + " The helper could not confirm the new build is newer than the one it replaced, so it changed nothing more.", at: backup, complete: false)
            return
        }
        let watch = Watch()
        let workspace = NSWorkspace.shared
        let events = workspace.notificationCenter
        let launch = events.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   belongs(app, to: installer.target) {
                    watch.launched = true
                }
            }
        }
        defer { events.removeObserver(launch) }
        let acceptedByMac = !requestOpen || workspace.open(installer.target)
        var reason = acceptedByMac ? "The new Silkwire didn't open your library in time." : "macOS could not open the new Silkwire."
        let deadline = Date().addingTimeInterval(acceptedByMac ? timeout : 0)
        var confirmedAt: Date?
        let point = launchWatch?.point
        // Without a launch watch (Staging's own file install) there is nothing to check against.
        func verified(_ process: StagingInstallWorkload.Identity?) -> Bool {
            guard let point else { return true }
            guard let process, let data = try? Data(contentsOf: point.appendingPathComponent(verifiedName)) else { return false }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode(Verified.self, from: data))?.process == process
        }
        func newBuildPaused() -> String? {
            guard let point, let data = try? Data(contentsOf: point.appendingPathComponent(newBuildPausedName)) else { return nil }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode(Paused.self, from: data))?.reason
        }
        func complete(_ text: String) { announce(text, at: backup, complete: true, quiet: true) }
        func pending(_ text: String) { announce(pausedLead + " " + text, at: backup, complete: false) }
        do {
            while true {
                let record = try LibraryBuildRecord.read(in: installer.library)
                let running = workspace.runningApplications.first { belongs($0, to: installer.target) && !$0.isTerminated }
                if running != nil { watch.launched = true }
                if update.owns(record) {
                    if confirmedAt == nil { confirmedAt = Date(); log("Updated Silkwire claimed the library.") }
                    let process = launchWatch.flatMap { LaunchWatch.process(at: $0.started) }
                    if verified(process) {
                        complete("Update complete. Silkwire \(update.version) opened your library and checked it.")
                        return
                    }
                    if let problem = newBuildPaused() {
                        pending(problem + " The new version is installed but the update isn't complete. Your library wasn't changed after this was found.")
                        return
                    }
                    let exited: Bool
                    if let process {
                        // Launch Services can miss a short-lived process or report a different
                        // launch. Use the kernel identity recorded by the first process itself.
                        switch try? StagingInstallWorkload.identity(process.pid) {
                        case .live(let live): exited = live.unique != process.unique
                        case .gone: exited = true
                        case nil: exited = running == nil && Date() >= deadline
                        }
                    } else {
                        exited = running == nil && (watch.launched || Date() >= deadline)
                    }
                    if exited {
                        if verified(process) { complete("Update complete. Silkwire \(update.version) opened your library and checked it."); return }
                        pending("The new Silkwire opened your library and then quit before it finished checking it, so the update isn't complete. Open Silkwire again; it checks the library when it opens.")
                        return
                    }
                    if let confirmedAt, Date().timeIntervalSince(confirmedAt) > timeout {
                        pending("The new Silkwire claimed your library but didn't finish checking it in time, so the update isn't complete.")
                        return
                    }
                } else {
                    if let problem = newBuildPaused() { reason = problem }
                    if !acceptedByMac || (watch.launched && running == nil) || Date() >= deadline {
                        if watch.launched && running == nil, newBuildPaused() == nil { reason = "The new Silkwire quit before it opened your library." }
                        if let running {
                            let pid = running.processIdentifier
                            guard case .live(let observed) = try StagingInstallWorkload.identity(pid),
                                  !update.owns(try LibraryBuildRecord.read(in: installer.library)),
                                  belongs(running, to: installer.target), kill(pid, SIGTERM) == 0 else {
                                pending(reason + " The new Silkwire is still running and couldn't be stopped safely.")
                                return
                            }
                            for _ in 0..<30 {
                                guard case .live(let current)? = try? StagingInstallWorkload.identity(pid), current.unique == observed.unique else { break }
                                try await Task.sleep(for: .milliseconds(200))
                            }
                        }
                        let latest = try LibraryBuildRecord.read(in: installer.library)
                        if update.owns(latest) {
                            pending("The new Silkwire claimed your library but didn't finish checking it, so the update isn't complete.")
                            return
                        }
                        guard !installer.isRunning() else {
                            pending(reason + " The app is still running. Quit it, and the helper's backup stays ready.")
                            return
                        }
                        try installer.restoreUnclaimedApp(from: backup, replacing: update)
                        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
                        let point = backup.deletingLastPathComponent()
                        let rooms = try? JSONDecoder().decode([String].self, from: Data(contentsOf: point.appendingPathComponent(roomsName)))
                        try? encoder.encode(Paused(reason: reason, version: update.version, at: Date(), rooms: rooms, point: point.path))
                            .write(to: installer.backups.appendingPathComponent(pausedMarkerName), options: .atomic)
                        let reopened = workspace.open(installer.target)
                        pending(reason + (reopened ? " Silkwire \(previous.version) was put back and is reopening; it will tell you once it has checked your library." : " Silkwire \(previous.version) was put back, but macOS could not open it. Open it yourself; it checks your library when it opens."))
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(150))
            }
        } catch {
            pending("The helper couldn't confirm the update: " + error.localizedDescription)
        }
    }

    private static func belongs(_ app: NSRunningApplication, to bundle: URL) -> Bool {
        app.bundleURL?.resolvingSymlinksInPath().path == bundle.resolvingSymlinksInPath().path
    }
    static func log(_ text: String) { fputs(text + "\n", stderr) }
    private static func announce(_ text: String, at backup: URL, complete: Bool = false, quiet: Bool = false) {
        log(text)
        let point = backup.deletingLastPathComponent()
        let confirmation = point.appendingPathComponent("Launch Result.txt")
        try? Data(text.utf8).write(to: confirmation, options: .atomic)
        let result: [String: Any] = ["state": complete ? "complete" : "pending", "message": text, "at": ISO8601DateFormatter().string(from: Date())]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: point.appendingPathComponent(resultName), options: .atomic)
        }
        // A finished update needs no window: the app is open and working.
        if quiet { return }
        #if SILKWIRE_UPDATER_TEST && SILKWIRE_OFFSCREEN_REHEARSAL
        guard AgentTestOffscreen.install() else { return }
        #endif
        let alert = NSAlert()
        #if SILKWIRE_UPDATER_TEST
        alert.messageText = "Silkwire Update — REHEARSAL (test only)"
        alert.informativeText = "This is a test rehearsal with a disposable library. " + text
        // The helper can enter runModal from a main-queue task. A second main-queue
        // block can then wait behind the very alert it is supposed to dismiss.
        alert.addButton(withTitle: "OK")
        let dismiss = Timer(timeInterval: 20, repeats: false) { _ in
            MainActor.assumeIsolated { alert.buttons.first?.performClick(nil) }
        }
        RunLoop.main.add(dismiss, forMode: .modalPanel)
        defer { dismiss.invalidate() }
        #else
        alert.messageText = "Silkwire Update"
        alert.informativeText = text
        #endif
        let presenter = NSApplication.shared
        presenter.setActivationPolicy(.accessory)
        presenter.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
