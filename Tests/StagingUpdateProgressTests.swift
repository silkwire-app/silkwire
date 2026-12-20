import AppKit
import Foundation

/// Update's progress and quit behavior. The quit checks run a real app with a real sheet
/// in a child process, because that is what stranded Jason's update on Nov 6.
final class OSAllocatedUnfairLockBox: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    func add() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
private final class QuitDelegate: NSObject, NSApplicationDelegate {
    let marker: String
    init(marker: String) { self.marker = marker }
    func applicationWillTerminate(_ notification: Notification) { FileManager.default.createFile(atPath: marker, contents: Data("clean".utf8)) }
}

@main struct StagingUpdateProgressTests {
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 3, ["child-quit", "child-bare"].contains(arguments[1]) { child(arguments[1], marker: arguments[2]); return }
        if arguments.count == 3, ["child-working", "child-waiting"].contains(arguments[1]) { pumpChild(arguments[1], marker: arguments[2]); return }
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try checks(); try quitChecks(); try await laneChecks()
                for _ in 0..<100 where !recovery { try await Task.sleep(for: .milliseconds(20)) }
                try check(recovery, "the reopen checks finished")
                print("StagingUpdateProgressTests: \(count) checks passed"); exit(0)
            }
            catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
        }
        app.run()
    }
    @MainActor static var count = 0
    @MainActor static var recovery = false
    @MainActor static func recoveryChecks() async throws {
        let fast = Duration.milliseconds(1)
        var opened = 0
        typealias State = StagingHandoff.State
        func reopen(state: @escaping () -> State?, decline: @escaping () -> Bool = { true }, isRunning: @escaping () -> Bool, may: Bool = true, closing: Int = 6000) async -> Bool {
            await StagingUpdateRecovery.reopenAfterHandoff(state: state, decline: decline, isRunning: isRunning, reopen: { if may { opened += 1 }; return may }, gracePolls: 5, closingPolls: closing, delay: fast)
        }
        var polls = 0
        var did = await reopen(state: { .quitting }, isRunning: { polls += 1; return polls < 4 })
        try check(did && opened == 1, "a quit the app announced is reopened once it has closed")
        opened = 0; polls = 0
        did = await StagingUpdateRecovery.reopenAfterHandoff(state: { .quitting }, decline: { true }, isRunning: { polls += 1; return polls < 400 }, reopen: { opened += 1; return true }, delay: fast)
        try check(did && opened == 1 && polls >= 400, "recovery keeps waiting for an app that takes a long time to close")
        opened = 0; polls = 0
        did = await reopen(state: { polls += 1; return polls > 3 ? .quitting : nil }, isRunning: { false })
        try check(did && opened == 1, "an answer that arrives a moment late still counts")
        opened = 0
        did = await reopen(state: { nil }, isRunning: { false })
        try check(!did && opened == 0, "with no answer the helper leaves and does nothing")
        var declined = false, late: State? = nil
        did = await reopen(state: { late }, decline: { declined = true; late = .quitting; return false }, isRunning: { false })
        try check(declined && did && opened == 1, "if the app wins the last-moment race, the helper stays and reopens it")
        opened = 0; polls = 0
        did = await reopen(state: { polls += 1; return polls < 3 ? .quitting : .revoked }, isRunning: { true })
        try check(!did && opened == 0, "the app can take its quit back after the helper accepted it")
        did = await reopen(state: { .revoked }, isRunning: { false })
        try check(!did && opened == 0, "a revoked handoff never reopens for some later quit")
        did = await reopen(state: { .quitting }, isRunning: { true }, closing: 5)
        try check(!did && opened == 0, "an app still open at the very end isn't reopened over itself")
        did = await reopen(state: { .quitting }, isRunning: { false }, may: false)
        try check(!did && opened == 0, "nothing opens if the lane says no")

        let appFirst = UUID()
        try check(StagingHandoff.state(appFirst) == nil, "no decision to begin with")
        try check(StagingHandoff.acknowledge(appFirst) && !StagingHandoff.decline(appFirst) && StagingHandoff.state(appFirst) == .quitting, "if the app claims first, the helper can't")
        StagingHandoff.revoke(appFirst)
        try check(StagingHandoff.state(appFirst) == .revoked, "the app can revoke its claim")
        StagingHandoff.clear(appFirst)
        try check(StagingHandoff.state(appFirst) == nil, "it can be cleared")
        let helperFirst = UUID()
        try check(StagingHandoff.decline(helperFirst) && !StagingHandoff.acknowledge(helperFirst) && StagingHandoff.state(helperFirst) == .declined, "if the helper leaves first, the app can't claim")
        StagingHandoff.clear(helperFirst)
        let raced = UUID(), wins = OSAllocatedUnfairLockBox()
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            if index % 2 == 0 ? StagingHandoff.acknowledge(raced) : StagingHandoff.decline(raced) { wins.add() }
        }
        try check(wins.count == 1, "exactly one side wins when they race (\(wins.count))")
        StagingHandoff.clear(raced)
    }
    @MainActor static func laneChecks() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("silkwire-lane-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: directory))
        let opened = OSAllocatedUnfairLockBox(), free = await lane.reopenExclusively(resource: directory, shouldOpen: { true }, open: { opened.add() })
        try check(free && opened.count == 1, "with the lane free, Staging reopens from inside it")
        let refused = await lane.reopenExclusively(resource: directory, shouldOpen: { false }, open: { opened.add() })
        try check(!refused && opened.count == 1, "the last check inside the lane can still say no")
        let held = OSAllocatedUnfairLockBox(), release = OSAllocatedUnfairLockBox()
        let install = Task { @MainActor in try await lane.run(.install, requester: UUID(), resource: directory) { () -> Bool in
            held.add(); while release.count == 0 { usleep(10_000) }; return true
        } }
        for _ in 0..<500 where held.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try check(held.count == 1, "the fixture install holds the lane")
        let busy = await lane.reopenExclusively(resource: directory, patience: .milliseconds(400), shouldOpen: { true }, open: { opened.add() })
        try check(!busy && opened.count == 1, "nothing opens while an install holds the lane")
        release.add()
        _ = try await install.value
        // Unproved ordinary work can be released at any moment, so it never licenses an open.
        let work = directory.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let ownership = try PhysicalWorkOwnership(directory: directory, capacity: HostOwnershipStorage.capacity)
        let lease = try ownership.reserve(workspace: work, owner: .init(conversationID: UUID(), kind: .backgroundJob), operationID: UUID())
        try ownership.beginExecution(lease)
        try ownership.markUncertain(lease, evidence: "synthetic ordinary work awaiting proof")
        let unproved = await lane.reopenExclusively(resource: directory, patience: .milliseconds(400), shouldOpen: { true }, open: { opened.add() })
        try check(!unproved && opened.count == 1, "without the lane nothing opens, even when only unproved work holds it")
        try await realLaunchChecks()
    }
    /// A real app launched by the real API: a counter can't show what the app inherits.
    @MainActor static func realLaunchChecks() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("silkwire-reopen-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let started = root.appendingPathComponent("started.json"), stop = root.appendingPathComponent("stop"), ended = root.appendingPathComponent("ended")
        defer { FileManager.default.createFile(atPath: stop.path, contents: Data()); usleep(200_000); try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Reopened.app"), macos = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("fixture.swift")
        try """
        import AppKit
        let root = URL(fileURLWithPath: Bundle.main.object(forInfoDictionaryKey: "FixtureRoot") as! String)
        NSApplication.shared.setActivationPolicy(.accessory)
        let values: [String: Any] = ["pid": getpid(), "tag": ProcessInfo.processInfo.environment["SILKWIRE_STAGING_INSTALL"] ?? "absent"]
        try JSONSerialization.data(withJSONObject: values).write(to: root.appendingPathComponent("started.json"))
        let deadline = Date().addingTimeInterval(20)
        let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("stop").path) || Date() > deadline {
                try? Data().write(to: root.appendingPathComponent("ended")); exit(0)
            }
        }
        NSApplication.shared.run()
        """.write(to: source, atomically: true, encoding: .utf8)
        let compile = Process(); compile.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
        compile.arguments = [source.path, "-o", macos.appendingPathComponent("Reopened").path]
        try compile.run(); compile.waitUntilExit()
        try check(compile.terminationStatus == 0, "the fixture app compiles")
        let plist: [String: Any] = ["CFBundleExecutable": "Reopened", "CFBundleIdentifier": "invalid.silkwire.reopen-" + UUID().uuidString, "CFBundlePackageType": "APPL", "CFBundleName": "Reopened", "FixtureRoot": root.path]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let registry = root.appendingPathComponent("registry")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let coordinator = HostExecutionCoordinator(directory: registry)
        let lane = StagingInstallLane(coordinator: coordinator, observeSelfForks: true)
        let reopened = await lane.reopenExclusively(resource: root, shouldOpen: { true }, open: { _ = NSWorkspace.shared.open(app) })
        let limit = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: started.path), Date() < limit { try await Task.sleep(for: .milliseconds(20)) }
        let startup = (try? JSONSerialization.jsonObject(with: Data(contentsOf: started))) as? [String: Any]
        let pid = (startup?["pid"] as? Int).map { pid_t($0) } ?? 0
        try check(pid > 1 && kill(pid, 0) == 0, "the reopened app is really running")
        try check(startup?["tag"] as? String == "absent", "the reopened app doesn't carry the install tag")
        try check(reopened, "reopening reports success with the app running")
        let state = try await coordinator.admissionState()
        try check(state.held.isEmpty && state.exclusiveHeld == nil, "nothing stays held while the reopened app runs")
        let work = root.appendingPathComponent("new-workspace")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let ownership = try PhysicalWorkOwnership(directory: registry, capacity: HostOwnershipStorage.capacity)
        try check((try? ownership.reserve(workspace: work, owner: .init(conversationID: UUID(), kind: .backgroundJob), operationID: UUID())) != nil, "new private work is admitted while the reopened app runs")
        FileManager.default.createFile(atPath: stop.path, contents: Data())
        let closing = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: ended.path), Date() < closing { try await Task.sleep(for: .milliseconds(20)) }
    }
    @MainActor static func check(_ good: Bool, _ label: String) throws {
        guard good else { throw NSError(domain: "StagingUpdateProgressTests", code: 1, userInfo: [NSLocalizedDescriptionKey: label]) }
        count += 1
    }
    typealias Progress = StagingUpdateProgress
    @MainActor static func checks() throws {
        var state = Progress()
        try check(state.step == .waiting && state.overall == 0, "starts waiting at zero")
        state.note("Waiting for 1 running Silkwire job to finish before the update starts.")
        try check(state.step == .waiting && state.overall == 0, "waiting for work doesn't count as progress")
        try check(state.stallText(seconds: 600) == nil, "a wait for work isn't called a stall; its own line says why")
        state.note("Running the Staging install exclusively; new Silkwire work waits until it finishes.")
        try check(state.step == .closing, "holding the lane means Staging is saving and closing")
        state.note("Waiting for Staging to close…")
        try check(state.step == .closing, "still closing")
        for (line, step) in [("Rechecking the candidate bytes and signature…", Progress.Step.checking), ("Acquiring the Staging installer and library locks…", .checking), ("Checking the installed Staging app…", .checking), ("Counting what's in the Staging library…", .checking)] {
            state.note(line); try check(state.step == step, "real installer line maps to its step: " + line)
        }
        let total = (files: 131_922, bytes: Int64(126_000_000_000))
        func counted(_ label: String, _ share: Double) -> StagingCount {
            StagingCount(label: label, files: Int(Double(total.files) * share), totalFiles: total.files, bytes: Int64(Double(total.bytes) * share), totalBytes: total.bytes)
        }
        state.count(counted("Checking Staging library before backup", 0))
        let start = state.overall
        state.count(counted("Checking Staging library before backup", 0.5))
        try check(state.stepFraction == 0.5 && state.overall > start, "the bars move on real counts")
        try check(state.detail.contains("65,961 of 131,922 files") && state.detail.contains("of 126 GB"), "shows counts against the known total: " + state.detail)
        state.count(counted("Checking Staging library before backup", 1))
        let checked = state.overall
        state.note("Copying the complete Staging library to its recovery point…")
        try check(state.step == .backingUp && state.stepFraction == nil && state.detail.isEmpty, "a step with nothing to count shows no made-up percentage")
        try check(state.overall >= checked, "the overall bar never goes backward between steps")
        state.count(counted("Verifying the library backup", 1))
        try check(state.step == .verifying && state.stepFraction == 0.5, "verifying the backup is the first of two passes")
        state.count(counted("Confirming the original library is unchanged", 0.5))
        try check(state.stepFraction == 0.75, "confirming the original is the second pass")
        let late = state.step
        state.note("Checking the installed Staging app…")
        try check(state.step == late, "steps only move forward")
        state.note("Unrecognized status line")
        try check(state.step == late && state.line == "Unrecognized status line", "an unknown line is shown without guessing a step")
        state.note("Installing the verified candidate after its matched backup…")
        try check(state.step == .installing, "installing")
        state.note("Reopening Silkwire Staging…")
        try check(state.step == .reopening && state.overall < 1, "not 100% until it's finished")
        state.finished = true
        try check(state.overall == 1, "100% only when finished")

        var rollback = Progress(); rollback.note("Checking the selected rollback app and matched library…")
        try check(rollback.step == .checking, "rollback checks")
        rollback.note("Restoring the matched Staging app and library…")
        try check(rollback.step == .installing, "rollback restores")

        var stalled = Progress(); stalled.note("Copying the complete Staging library to its recovery point…")
        try check(stalled.stallText(seconds: 59) == nil, "under a minute is quiet")
        try check(stalled.stallText(seconds: 60)?.contains("No change for 1 minute.") == true, "one minute without change says so")
        try check(stalled.stallText(seconds: 300)?.contains("5 minutes") == true && stalled.stallText(seconds: 300)?.contains("may still be working") == true, "it never claims the work has stopped")
        let unknown = StagingCount(label: "x", files: 5, totalFiles: 10, bytes: 0, totalBytes: 0)
        try check(unknown.fraction == 0.5, "files decide when there's no data total")
        let over = StagingCount(label: "x", files: 12, totalFiles: 10, bytes: 300, totalBytes: 200)
        try check(over.fraction == 1 && over.text.hasPrefix("10 of 10 files"), "counts never read past their total")

        let feed = StagingUpdateFeed(), window = StagingUpdateWindow(feed: feed)
        try check(window.isFloating, "the window floats above other apps and stays when the app loses focus")
        feed.note("Rechecking the candidate bytes and signature…")
        feed.count(counted("Checking Staging library before backup", 0.5))
        let rendered = window.rendered
        try check(rendered[0].hasPrefix("✓") && rendered[2].hasPrefix("▸") && rendered[3].hasPrefix("○"), "the checklist shows done, current and still to come: \(rendered)")
        try check(rendered.contains { $0.contains("131,922 files") }, "the window shows the counts")
        feed.fail("The update did not finish. Staging didn't close, so nothing was installed.")
        try check(window.rendered.contains { $0.contains("did not finish") }, "a failure stays in the window")
        window.close()

        let job = StagingInstallLane.unprovedParts(jobs: 1, workspaces: 0).joined(), workspace = StagingInstallLane.unprovedParts(jobs: 0, workspaces: 2).joined()
        try check(job.contains("Release"), "a background job's wait points to its Release button: " + job)
        try check(!workspace.contains("Release") && workspace.contains("2 finished workspaces") && workspace.contains("restart the Mac"), "an in-turn workspace's wait doesn't point to a button that isn't there: " + workspace)

        try selectionChecks(); try tallyChecks()
        Task { @MainActor in
            do { try await recoveryChecks(); recovery = true } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
        }

        // Nothing in the window ever came from a timer guess: same input, same bars.
        var replay = Progress(); replay.count(counted("Checking Staging library before backup", 0.25))
        var again = Progress(); again.count(counted("Checking Staging library before backup", 0.25))
        try check(replay == again, "progress comes only from what was reported")
    }
    static func identity(_ path: String, _ manifest: String) -> StagingInstaller.Identity {
        StagingInstaller.Identity(path: path, bundleID: "app.silkwire.staging", environment: "staging", revision: manifest, sourceStatus: "clean", sourceDigest: "", executableSHA256: manifest, manifestSHA256: manifest, fileCount: 1, signatureValid: true)
    }
    @MainActor static func selectionChecks() throws {
        typealias Candidate = StagingInstallView.Candidate
        let provenance = StagingInstaller.Provenance?.none
        let old = Candidate(identity: identity("/a/App.app", "old"), provenance: provenance)
        let rebuilt = identity("/a/App.app", "new")
        let path = old.identity.path
        try check(StagingInstallView.reselected(old, discovered: [], checkedPath: path, checked: rebuilt)?.identity.manifestSHA256 == "new", "a chosen app rebuilt at the same path takes its new identity")
        try check(StagingInstallView.reselected(old, discovered: [Candidate(identity: rebuilt, provenance: provenance)], checkedPath: path, checked: nil)?.identity.manifestSHA256 == "new", "a listed build takes its refreshed identity")
        try check(StagingInstallView.reselected(old, discovered: [], checkedPath: path, checked: nil) == nil, "a chosen app that's gone is dropped")
        try check(StagingInstallView.reselected(old, discovered: [], checkedPath: path, checked: old.identity)?.identity.manifestSHA256 == "old", "an unchanged choice stays")
        try check(StagingInstallView.reselected(nil, discovered: [], checkedPath: path, checked: rebuilt) == nil, "nothing chosen stays nothing chosen")
        let other = Candidate(identity: identity("/b/Other.app", "other"), provenance: provenance)
        try check(StagingInstallView.reselected(other, discovered: [], checkedPath: path, checked: rebuilt)?.identity.path == "/b/Other.app", "a build chosen during Refresh isn't replaced by the earlier choice")
        try check(StagingInstallView.reselected(other, discovered: [], checkedPath: path, checked: nil)?.identity.path == "/b/Other.app", "a build chosen during Refresh isn't dropped either")
    }
    @MainActor static func tallyChecks() throws {
        let files = FileManager.default
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("silkwire-tally-" + UUID().uuidString)
        try files.createDirectory(at: folder.appendingPathComponent("inside"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try Data("hello".utf8).write(to: folder.appendingPathComponent("one.txt"))
        try Data("more".utf8).write(to: folder.appendingPathComponent("inside/two.txt"))
        try files.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "one.txt")
        var reported = (0, Int64(0))
        let manifest = try StagingInstaller.manifest(folder) { reported = ($0, $1) }
        let total = StagingInstaller.tally(folder)
        try check(total.files == manifest.count && total.files == 3, "the total counts what the manifest records, links included (\(total.files) vs \(manifest.count))")
        try check(reported.0 == total.files && reported.1 == total.bytes, "the final count lands exactly on the total (\(reported) vs \(total))")
    }
    /// Runs one real app with a real sheet open, in a child process.
    @MainActor static func run(_ mode: String) throws -> (status: Int32, marker: String) {
        let marker = NSTemporaryDirectory() + "silkwire-quit-" + UUID().uuidString
        let job = Process(); job.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); job.arguments = [mode, marker]
        try job.run(); job.waitUntilExit()
        let text = (try? String(contentsOfFile: marker, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(atPath: marker)
        return (job.terminationStatus, text)
    }
    @MainActor static func quitChecks() throws {
        let bare = try run("child-bare")
        try check(bare.marker == "aborted", "control: plain terminate with a sheet open is refused, which is what stranded the update (got \(bare.marker), status \(bare.status))")
        let fixed = try run("child-quit")
        try check(fixed.status == 0 && fixed.marker == "clean", "StagingQuit closes the sheet, then AppKit really quits (got \(fixed.marker), status \(fixed.status))")
        let working = try run("child-working")
        try check(working.marker == "survived", "a real quit request can't end the helper mid-install (got \(working.marker), status \(working.status))")
        let waiting = try run("child-waiting")
        try check(waiting.marker == "withdrawn", "a quit before the install starts withdraws it (got \(waiting.marker), status \(waiting.status))")
    }
    /// Runs the window the way the helper does and sends itself a real quit request.
    @MainActor static func pumpChild(_ mode: String, marker: String) {
        let feed = StagingUpdateFeed(), window = StagingUpdateWindow(feed: feed)
        func finish(_ text: String) -> Never { FileManager.default.createFile(atPath: marker, contents: Data(text.utf8)); exit(0) }
        window.onWithdraw = { finish("withdrawn") }
        if mode == "child-working" { feed.note("Running the Staging install exclusively; new Silkwire work waits until it finishes.") }
        window.start()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            _ = NSRunningApplication.current.terminate()
            try? await Task.sleep(for: .milliseconds(1500))
            finish("survived")
        }
        withExtendedLifetime(window) { NSApplication.shared.run() }
    }
    @MainActor static func child(_ mode: String, marker: String) {
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        let delegate = QuitDelegate(marker: marker); app.delegate = delegate
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.orderFrontRegardless()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            window.beginSheet(sheet, completionHandler: nil)
            try? await Task.sleep(for: .milliseconds(400))
            guard window.attachedSheet != nil else { FileManager.default.createFile(atPath: marker, contents: Data("no sheet".utf8)); exit(3) }
            if mode == "child-bare" {
                app.terminate(nil)
                FileManager.default.createFile(atPath: marker, contents: Data("aborted".utf8)); exit(0)
            }
            await StagingQuit.quit { }
        }
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
