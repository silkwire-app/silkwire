import Darwin
import Foundation

// Update holds, round 2: the graphical helper's path from Update to the installer
// (StagingUpdateGate, as Tools/StagingInstallerMain.swift runs it), with the real update
// window. Synthetic registries, apps and library only; the app is never launched.

private typealias Ownership = PhysicalWorkOwnership
private let files = FileManager.default

private struct Receipt: @unchecked Sendable { let value: [String: Any] }
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); defer { lock.unlock() }; value = true }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
private final class RegistryLock: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var held = true
    init(_ registry: URL) throws {
        fd = open(registry.appendingPathComponent("ownership.lock").path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw nativeFailure("Fixture could not open its lock.") }
        var tries = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard tries < 400 else { close(fd); throw nativeFailure("Fixture could not acquire its lock.") }
            tries += 1; usleep(5_000)
        }
    }
    func release() { lock.lock(); defer { lock.unlock() }; guard held else { return }; held = false; flock(fd, LOCK_UN); close(fd) }
    func release(after seconds: Double) { DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in release() } }
}

@main struct UpdateHoldsGateTests {
    @MainActor private static var failed = 0
    @MainActor private static func check(_ condition: Bool, _ message: String) {
        print((condition ? "PASS " : "FAIL ") + message)
        if !condition { failed += 1 }
    }
    private static func directory(_ url: URL) throws -> URL {
        try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    private static func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock(), end = clock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while clock.now < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    private static func app(_ url: URL, revision: String) throws -> StagingInstaller.Identity {
        let contents = url.appendingPathComponent("Contents")
        let macOS = try directory(contents.appendingPathComponent("MacOS"))
        try files.copyItem(atPath: "/usr/bin/true", toPath: macOS.appendingPathComponent("Silkwire").path)
        let plist = ["CFBundleExecutable": "Silkwire", "CFBundleIdentifier": "app.silkwire.staging",
                     "CFBundlePackageType": "APPL", "SilkwireEnvironment": "staging", "SilkwireGitRevision": revision]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        let sign = Process(); sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", url.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run(); sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw nativeFailure("Fixture could not sign its app.") }
        return try StagingInstaller.identify(url)
    }
    @MainActor private static func failure(_ body: () async throws -> Void) async -> String {
        do { try await body(); return "<unexpected success>" } catch { return StagingInstallLane.describe(error) }
    }

    /// A Silkwire process that saved a hold, then quit without cleaning up (a crash).
    /// "reserved": a private reservation that never began. "install": an exclusive install
    /// that began and wrote its journal; with "survivor", it first starts a process that
    /// outlives it.
    static func crashingChild(_ json: String) -> Never {
        guard let data = json.data(using: .utf8), let spec = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let registry = spec["registry"].map(URL.init(fileURLWithPath:)), let resource = spec["resource"].map(URL.init(fileURLWithPath:)),
              let mode = spec["mode"], let operation = spec["operation"].flatMap(UUID.init(uuidString:)),
              let disk = try? Ownership(directory: registry, capacity: HostOwnershipStorage.capacity) else { exit(3) }
        do {
            if mode == "reserved" {
                _ = try disk.reserve(workspace: resource, owner: .init(conversationID: UUID(), kind: .backgroundJob), operationID: operation)
            } else {
                let lineage = try StagingInstallWorkload.lineage()
                guard case .admitted(let lease) = try disk.reserveExclusive(resource: resource, owner: .init(conversationID: UUID(), kind: .exclusiveOperation), operationID: operation) else { exit(4) }
                try StagingInstallLane.save(.init(operationID: operation, action: .install, host: try HostProcessToken.read(getpid()), createdAt: Date(), lineage: lineage), in: registry)
                try disk.beginExecution(lease)
                if let pidFile = spec["survivor"] {
                    var pid: pid_t = 0
                    let words: [String] = ["/bin/sleep", "600"]
                    let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
                    guard posix_spawn(&pid, "/bin/sleep", nil, nil, argv, environ) == 0 else { exit(5) }
                    try Data(String(pid).utf8).write(to: URL(fileURLWithPath: pidFile))
                }
            }
        } catch { exit(6) }
        exit(0)
    }
    private static func crash(_ spec: [String: String]) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        var environment = ProcessInfo.processInfo.environment
        environment["SILKWIRE_UPDATE_GATE_CHILD"] = String(decoding: try JSONSerialization.data(withJSONObject: spec), as: UTF8.self)
        child.environment = environment
        try child.run(); child.waitUntilExit()
        guard child.terminationStatus == 0 else { throw nativeFailure("Crashing fixture failed (\(child.terminationStatus)).") }
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let child = ProcessInfo.processInfo.environment["SILKWIRE_UPDATE_GATE_CHILD"] { crashingChild(child) }
        let root = try directory(files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-update-gate-" + UUID().uuidString))
        defer { try? files.removeItem(at: root) }
        let clock = ContinuousClock()
        let candidate = root.appendingPathComponent("candidate.app")
        let next = try app(candidate, revision: String(repeating: "b", count: 40))
        func fixture(_ name: String) throws -> (registry: URL, installer: StagingInstaller, old: StagingInstaller.Identity, lane: StagingInstallLane) {
            let base = try directory(root.appendingPathComponent(name))
            let registry = try directory(base.appendingPathComponent("registry"))
            _ = try Ownership(directory: registry, capacity: HostOwnershipStorage.capacity)
            let library = try directory(base.appendingPathComponent("Library"))
            try Data("synthetic conversation\n".utf8).write(to: library.appendingPathComponent("conversation.txt"))
            let installer = StagingInstaller(applications: try directory(base.appendingPathComponent("Applications")), library: library, processPaths: { [] })
            let old = try app(installer.target, revision: String(repeating: "a", count: 40))
            return (registry, installer, old, StagingInstallLane(coordinator: HostExecutionCoordinator(directory: registry)))
        }
        func gate(_ f: (registry: URL, installer: StagingInstaller, old: StagingInstaller.Identity, lane: StagingInstallLane), window: StagingUpdateWindow, ran: Flag) async throws -> Receipt {
            let installer = f.installer
            return try await StagingUpdateGate.run(f.lane, action: .install, operationID: UUID(), excluding: nil, checked: false, window: window,
                                                   resource: installer.applications, mayOperate: { true }, status: { _ in },
                                                   cancelled: { nativeFailure("The update was cancelled before it started. Nothing installed.") }) {
                ran.set(); return Receipt(value: try installer.install(candidate: candidate, reviewed: next))
            }
        }

        // 1. A lock that outlasts the window, through the graphical helper's whole path (blocker
        //    check, admission, final recheck), ends it once with the plain timeout, before the
        //    installer runs and before any progress step.
        do {
            let f = try fixture("graphical-lock")
            let window = StagingUpdateWindow(feed: StagingUpdateFeed()), ran = Flag()
            let lock = try RegistryLock(f.registry); lock.release(after: 7)
            let started = clock.now
            let error = await failure { _ = try await gate(f, window: window, ran: ran) }
            let elapsed = clock.now - started
            print("Graphical path with a 7 s lock: \(elapsed): \(error)")
            check(elapsed >= .seconds(4) && elapsed < .milliseconds(6500) && error.contains("did not let go in time"),
                  "the graphical path stops with the plain lock timeout within one window (\(elapsed))")
            check(!ran.isSet && f.installer.installed()?.manifestSHA256 == f.old.manifestSHA256, "the installer never ran and the installed app is untouched")
            check(!window.isShowingProgress && window.renderedBlockers.isEmpty, "no progress step and no blocker panel was shown for a lock timeout")
            window.close()
            lock.release()
        }

        // 2. The person's time to choose is not lock contention: after a 6 s pause on the panel, a
        //    1 s lock held just as they press Clear and continue is waited out, not refused.
        do {
            let f = try fixture("person-pause")
            let workspace = try directory(root.appendingPathComponent("person-pause/work"))
            try crash(["mode": "reserved", "registry": f.registry.path, "resource": workspace.path, "operation": UUID().uuidString])
            let window = StagingUpdateWindow(feed: StagingUpdateFeed()), ran = Flag()
            let task = Task { @MainActor in try await gate(f, window: window, ran: ran) }
            let shown = await waitFor(15) { window.renderedBlockers.contains("Clear and continue") }
            check(shown && !window.isShowingProgress, "a reservation left by a crashed Silkwire process is shown first, with Clear and continue: \(window.renderedBlockers)")
            try await Task.sleep(for: .seconds(6))
            let lock = try RegistryLock(f.registry); lock.release(after: 1)
            window.press("Clear and continue")
            let outcome = await failure { _ = try await task.value }
            check(outcome == "<unexpected success>" && ran.isSet && f.installer.installed()?.manifestSHA256 == next.manifestSHA256,
                  "after the person's pause, a brief lock is waited out and the update installs: \(outcome)")
            window.close()
        }

        // 3. An install that crashed in THIS boot (no restart) is repaired through the update
        //    window: its evidence-based recovery runs before the blocker check, so no panel stops
        //    it, and the installer puts the previous app back before installing.
        do {
            let f = try fixture("no-restart")
            let operation = UUID()
            try crash(["mode": "install", "registry": f.registry.path, "resource": f.installer.applications.path, "operation": operation.uuidString])
            let retained = try directory(f.installer.backups.appendingPathComponent("crash-old")).appendingPathComponent("Silkwire Staging.app")
            try files.moveItem(at: f.installer.target, to: retained)
            try Data("partial binary".utf8).write(to: try directory(f.installer.target.appendingPathComponent("Contents/MacOS")).appendingPathComponent("Silkwire"))
            try JSONEncoder().encode(StagingInstaller.InterruptedOperation(action: "install", hadPrevious: true, retainedPrevious: retained.path)).write(to: f.installer.interruptedMarker)
            let before = UpdateBlockerPanel(blockers: try await UpdateBlockerCheck.inspect(HostOwnershipStorage(directory: f.registry)), canStop: false)
            check(before.needsRecovery.count == 1, "before recovery, the crashed install's hold needs recovery: \(before.lines)")
            let window = StagingUpdateWindow(feed: StagingUpdateFeed()), ran = Flag()
            let outcome: Receipt? = try? await gate(f, window: window, ran: ran)
            check(window.renderedBlockers.isEmpty && window.isShowingProgress, "the update window went straight to progress: no blocker panel for a provably finished install")
            check((outcome?.value["repairedInterrupted"] as? String ?? "").contains("put back") && f.installer.installed()?.manifestSHA256 == next.manifestSHA256 && !f.installer.hasInterruptedOperation,
                  "the interrupted install was repaired first, then the update installed: \(outcome?.value["repairedInterrupted"] as? String ?? "none")")
            window.close()
        }

        // 4. If recovery can't prove it yet (a process the crashed install started is still
        //    running), the panel offers Check again, never Clear. Once that process exits,
        //    Check again frees it from evidence and the update goes on.
        do {
            let f = try fixture("check-again")
            let operation = UUID(), pidFile = root.appendingPathComponent("check-again/survivor.pid")
            try crash(["mode": "install", "registry": f.registry.path, "resource": f.installer.applications.path,
                       "operation": operation.uuidString, "survivor": pidFile.path])
            let survivor = pid_t((try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0) } ?? 0)
            let window = StagingUpdateWindow(feed: StagingUpdateFeed()), ran = Flag()
            let task = Task { @MainActor in try await gate(f, window: window, ran: ran) }
            let shown = await waitFor(20) { window.renderedBlockers.contains("Cancel update") }
            let buttons = window.renderedBlockers.filter { ["Clear and continue", "Wait", "Stop it and continue", "Check again", "Cancel update"].contains($0) }
            check(shown && buttons == ["Check again", "Cancel update"] && !ran.isSet, "while a process from the crashed install runs, only Check again or Cancel: \(window.renderedBlockers)")
            // The survivor is this fixture's own /bin/sleep: confirm that before signalling it.
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            if survivor > 1, proc_pidpath(survivor, &path, UInt32(path.count)) > 0, String(cString: path) == "/bin/sleep" { kill(survivor, SIGKILL) }
            _ = await waitFor(10) { kill(survivor, 0) != 0 }
            try await Task.sleep(for: .milliseconds(300))
            window.press("Check again")
            let outcome = await failure { _ = try await task.value }
            check(outcome == "<unexpected success>" && ran.isSet && f.installer.installed()?.manifestSHA256 == next.manifestSHA256,
                  "Check again freed it from evidence once the process had exited, and the update installed: \(outcome)")
            window.close()
        }

        // 5. Round 5: the same, but nobody presses anything. The window says plainly that the last
        //    update is still running, and once that process exits the update goes on by itself:
        //    Silkwire's background re-check frees the slot and the gate looks again on its own.
        do {
            let f = try fixture("no-click")
            let operation = UUID(), pidFile = root.appendingPathComponent("no-click/survivor.pid")
            try crash(["mode": "install", "registry": f.registry.path, "resource": f.installer.applications.path,
                       "operation": operation.uuidString, "survivor": pidFile.path])
            let survivor = pid_t((try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0) } ?? 0)
            let window = StagingUpdateWindow(feed: StagingUpdateFeed()), ran = Flag()
            let task = Task { @MainActor in try await gate(f, window: window, ran: ran) }
            let shown = await waitFor(20) { window.renderedBlockers.contains("Cancel update") }
            check(shown && window.renderedBlockers.first == "The last update is still running." && !ran.isSet,
                  "while a process from the crashed install runs, the window says the last update is still running: \(window.renderedBlockers.prefix(3))")
            try await Task.sleep(for: .seconds(3))
            check(!ran.isSet && !window.isShowingProgress, "it never goes on while that process runs")
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            if survivor > 1, proc_pidpath(survivor, &path, UInt32(path.count)) > 0, String(cString: path) == "/bin/sleep" { kill(survivor, SIGKILL) }
            _ = await waitFor(10) { kill(survivor, 0) != 0 }
            let exited = clock.now
            let installed = await waitFor(30) { ran.isSet }
            if !installed { window.press("Cancel update") }
            let outcome = await failure { _ = try await task.value }
            check(installed && outcome == "<unexpected success>" && f.installer.installed()?.manifestSHA256 == next.manifestSHA256,
                  "once it exited, the update went on by itself with no click, and installed (\(clock.now - exited)): \(outcome)")
            window.close()
        }

        print("UpdateHoldsGateTests: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
