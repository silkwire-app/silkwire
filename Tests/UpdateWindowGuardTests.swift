import Foundation

// Update window 1, fix 2 (Codex HOLD on df512da). Update & Restart and Roll Back share ONE guard. It is
// claimed at the click, before verification, and held until the operation succeeds, fails, or is safely
// canceled before delivery. A competing click while it is held is discarded, never queued.
// Every action is invoked through the handlers (UpdateCenter.install / rollBack / windowClosed /
// windowOpened), never through a button, so a disabled button can't make these pass. Rejected clicks
// run the way the buttons run them (in their own Task); each must return while the first operation is
// still paused, and must not have run once it has finished and pending callbacks have run.
// Synthetic fixture docks in a temporary folder and a held fake delivery (installs nothing). Every
// case prints "CALLS <case>: update <n>, rollback <n>".

@MainActor private final class Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if opened { return }; await withCheckedContinuation { waiters.append($0) } }
    func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
}
/// One gate per call, in call order: lets a test hold the first check and the second separately.
@MainActor private final class Gates {
    private(set) var gates: [Gate] = []
    var calls: Int { gates.count }
    func next() -> Gate { let gate = Gate(); gates.append(gate); return gate }
    subscript(_ i: Int) -> Gate { gates[i] }
}
@MainActor private final class Flag { var count = 0; func bump() { count += 1 } }

/// Delivery that records every call and can hold each one open. Sends one event before the hold and
/// one after, so a call that is held is visibly "started".
@MainActor private final class HeldDelivery: UpdateDelivery {
    let isSimulated = true
    private(set) var installed: [VerifiedRelease] = []
    private(set) var rolledBack: [UpdateRollbackPoint] = []
    let installHolds = Gates(), rollBackHolds = Gates()
    var holdInstall = false, holdRollBack = false
    var installFailure: String?, rollBackFailure: String?
    var points: [UpdateRollbackPoint] = []
    func install(_ release: VerifiedRelease, events: @escaping @MainActor (UpdateDeliveryEvent) -> Void) async throws {
        installed.append(release)
        events(.step(.closing, fraction: nil, detail: nil))
        if holdInstall { await installHolds.next().wait() }
        events(.step(.installing, fraction: 1, detail: nil))
        if let installFailure { throw nativeFailure(installFailure) }
    }
    func rollbackPoints() async throws -> [UpdateRollbackPoint] { points }
    func rollBack(to point: UpdateRollbackPoint, events: @escaping @MainActor (UpdateDeliveryEvent) -> Void) async throws {
        rolledBack.append(point)
        events(.step(.closing, fraction: nil, detail: nil))
        if holdRollBack { await rollBackHolds.next().wait() }
        events(.step(.installing, fraction: 1, detail: nil))
        if let rollBackFailure { throw nativeFailure(rollBackFailure) }
    }
    func takeRestartReport() -> UpdateRestartReport? { nil }
}

@main struct UpdateWindowGuardTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("UpdateWindowGuard-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        let staging = "app.silkwire.staging", iso = ISO8601DateFormatter()
        let revF = "f20fc53e3b61610784b45bd96254ad61a5aa6dd6", built = "2026-12-04T00:03:25Z"
        let dec2 = RunningBuild(bundleID: staging, revision: String(repeating: "a", count: 40), builtAt: iso.date(from: "2026-12-02T18:24:42Z"), treeSHA256: String(repeating: "0", count: 64))
        let point = UpdateRollbackPoint(id: "backup-1", version: "2026.12.02", savedAt: iso.date(from: "2026-12-02T18:30:00Z")!, appAndLibraryVerified: true)
        func write(_ text: String, _ url: URL, mode: Int = 0o644) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url); try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        var made = 0
        /// A fixture dock with one approved, newer build.
        func dock() throws -> URL {
            made += 1
            let url = base.appendingPathComponent("dock-\(made)/loading-dock", isDirectory: true)
            let app = url.appendingPathComponent("Silkwire Staging.app")
            let info: [String: Any] = ["CFBundleIdentifier": staging, "CFBundleExecutable": "Silkwire", "SilkwireGitRevision": revF, "SilkwireBuiltAt": built]
            try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
            try write("approved \(made)", app.appendingPathComponent("Contents/MacOS/Silkwire"), mode: 0o755)
            let sum = try BundleTreeHash.sha256(app)
            try write("""
                Build: \(revF.prefix(7)) (fixture).
                Identity: SilkwireGitRevision \(revF), codesign Identifier=\(staging) (adhoc),
                  built \(built), bundle tree SHA-256 \(sum).
                OK TO UPDATE: yes.
                """, url.appendingPathComponent("WHATS-HERE.txt"))
            return url
        }
        /// Opens the window on a fresh dock. The approval check runs the real recheck, but only after
        /// its own gate in `verify` opens.
        func open() async throws -> (UpdateCenter, HeldDelivery, VerifiedRelease, Gates) {
            let fake = HeldDelivery(); fake.points = [point]
            let center = UpdateCenter(source: UpdateSource(dock: try dock()), delivery: fake, running: { dec2 })
            let verify = Gates()
            center.recheck = { release in
                await verify.next().wait()
                return await Task.detached { UpdateSource(dock: release.recordURL.deletingLastPathComponent()).recheck(release) }.value
            }
            await center.windowOpened()
            guard case .available(let shown) = center.windowResult else { check(false, "the window opened on the approved build"); throw nativeFailure("stop") }
            return (center, fake, shown, verify)
        }
        func settle(_ until: () -> Bool) async { for _ in 0..<500 where !until() { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) } }
        /// Lets every pending task and callback run.
        func drain() async { for _ in 0..<40 { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) } }
        func calls(_ name: String, _ fake: HeldDelivery) -> (Int, Int) {
            print("CALLS \(name): update \(fake.installed.count), rollback \(fake.rolledBack.count)")
            return (fake.installed.count, fake.rolledBack.count)
        }
        /// A click the way a button makes it: its own Task. Returns the flag set once the handler returned.
        func click(_ action: @escaping @MainActor () async -> Void) -> Flag {
            let done = Flag(); Task { await action(); done.bump() }; return done
        }
        func returned(_ flag: Flag) async -> Bool { await settle { flag.count == 1 }; return flag.count == 1 }

        // ---- 1. Update first ----
        do {
            let (center, fake, shown, verify) = try await open(); fake.holdInstall = true
            let first = Task { await center.install() }
            await settle { verify.calls == 1 }
            check(center.busy == .update && center.handingOff, "1 Update & Restart claimed the guard before verification")
            let rb1 = click { await center.rollBack(point) }
            check(await returned(rb1), "1 Roll Back during verification returned at once (not queued)")
            let up2 = click { await center.install() }
            check(await returned(up2), "1 a second Update & Restart during verification returned at once")
            check(calls("1 paused in verification", fake) == (0, 0) && verify.calls == 1, "1 paused in verification: update 0, rollback 0, one check")
            verify[0].open()
            await settle { fake.installed.count == 1 }
            check(center.busy == .update && !center.handingOff && center.progress != nil, "1 verification passed; the update delivery call is held open with the guard still held")
            let rb2 = click { await center.rollBack(point) }
            check(await returned(rb2), "1 Roll Back during update delivery returned at once")
            check(calls("1 paused in update delivery", fake) == (1, 0), "1 paused in update delivery: update 1, rollback 0")
            fake.installHolds[0].open()
            await first.value; await drain()
            check(calls("1 after the update finished", fake) == (1, 0) && fake.installed == [shown] && verify.calls == 1 && center.busy == nil,
                  "1 after the update finished and callbacks ran: exactly one update call for the displayed build, zero rollback calls")
        }

        // ---- 2. Roll Back first ----
        do {
            let (center, fake, _, verify) = try await open(); fake.holdRollBack = true
            let first = Task { await center.rollBack(point) }
            await settle { fake.rolledBack.count == 1 }
            check(center.busy == .rollBack, "2 Roll Back holds the guard while its delivery call is open")
            let up = click { await center.install() }
            check(await returned(up), "2 Update & Restart during rollback returned at once")
            let rb2 = click { await center.rollBack(point) }
            check(await returned(rb2), "2 a second Roll Back during rollback returned at once")
            check(calls("2 paused in rollback delivery", fake) == (0, 1) && verify.calls == 0, "2 paused in rollback delivery: update 0, rollback 1, no approval check started")
            fake.rollBackHolds[0].open()
            await first.value; await drain()
            check(calls("2 after the rollback finished", fake) == (0, 1) && fake.rolledBack == [point] && verify.calls == 0 && center.busy == nil,
                  "2 after the rollback finished and callbacks ran: exactly one rollback call, zero update calls")
        }

        // ---- 3. Close and reopen ----
        // 3a. Closed during verification: the pending update is canceled; releasing its check later calls nothing.
        do {
            let (center, fake, _, verify) = try await open(); fake.holdRollBack = true
            let first = Task { await center.install() }
            await settle { verify.calls == 1 }
            center.windowClosed()
            check(center.busy == nil, "3a closing during verification cancels the pending update (before delivery)")
            await center.windowOpened()
            let rollback = Task { await center.rollBack(point) }
            await settle { fake.rolledBack.count == 1 }
            check(calls("3a reopened, Roll Back while the canceled check is still held", fake) == (0, 1) && center.busy == .rollBack, "3a after reopening, the guard is free: Roll Back runs (rollback 1)")
            verify[0].open()
            await first.value; await drain()
            check(calls("3a canceled check released", fake) == (0, 1) && center.busy == .rollBack, "3a releasing the canceled check made zero update calls and didn't take the rollback's guard")
            fake.rollBackHolds[0].open(); await rollback.value; await drain()
            check(calls("3a after the rollback finished", fake) == (0, 1) && center.busy == nil, "3a after everything finished: update 0, rollback 1")
        }
        // 3b. Closed during verification, reopened, clicked again while the old check is still held:
        //     the old check returning must neither deliver nor free the new claim.
        do {
            let (center, fake, shown, verify) = try await open()
            let first = Task { await center.install() }
            await settle { verify.calls == 1 }
            center.windowClosed(); await center.windowOpened()
            let second = Task { await center.install() }
            await settle { verify.calls == 2 }
            verify[0].open()
            await first.value; await drain()
            check(calls("3b old check released, new check held", fake) == (0, 0) && center.busy == .update && center.handingOff,
                  "3b the old check returning delivers nothing and leaves the new claim held")
            let rb = click { await center.rollBack(point) }
            check(await returned(rb), "3b Roll Back against the new claim returned at once")
            verify[1].open()
            await second.value; await drain()
            check(calls("3b new check released", fake) == (1, 0) && fake.installed == [shown] && center.busy == nil, "3b only the new click delivers: update 1, rollback 0")
        }
        // 3c. Update delivery started; close and reopen; Roll Back from the reopened window.
        do {
            let (center, fake, shown, verify) = try await open(); fake.holdInstall = true
            let first = Task { await center.install() }
            await settle { verify.calls == 1 }; verify[0].open()
            await settle { fake.installed.count == 1 }
            center.windowClosed()
            check(center.busy == .update, "3c closing during update delivery keeps the guard")
            await center.windowOpened()
            check(center.busy == .update && center.progress != nil, "3c the reopened window shows the running update")
            let rb = click { await center.rollBack(point) }
            check(await returned(rb), "3c Roll Back from the reopened window returned at once")
            let up = click { await center.install() }
            check(await returned(up), "3c Update & Restart from the reopened window returned at once")
            check(calls("3c reopened, update delivery paused", fake) == (1, 0) && verify.calls == 1, "3c paused: update 1, rollback 0")
            fake.installHolds[0].open()
            await first.value; await drain()
            check(calls("3c after the update finished", fake) == (1, 0) && fake.installed == [shown] && center.busy == nil, "3c after it finished and callbacks ran: update 1, rollback 0")
        }
        // 3d. Rollback delivery started; close and reopen; Update & Restart from the reopened window.
        do {
            let (center, fake, _, verify) = try await open(); fake.holdRollBack = true
            let first = Task { await center.rollBack(point) }
            await settle { fake.rolledBack.count == 1 }
            center.windowClosed()
            check(center.busy == .rollBack, "3d closing during rollback delivery keeps the guard")
            await center.windowOpened()
            let up = click { await center.install() }
            check(await returned(up), "3d Update & Restart from the reopened window returned at once")
            let rb = click { await center.rollBack(point) }
            check(await returned(rb), "3d Roll Back again from the reopened window returned at once")
            check(calls("3d reopened, rollback delivery paused", fake) == (0, 1) && verify.calls == 0, "3d paused: update 0, rollback 1, no approval check")
            fake.rollBackHolds[0].open()
            await first.value; await drain()
            check(calls("3d after the rollback finished", fake) == (0, 1) && center.busy == nil, "3d after it finished and callbacks ran: update 0, rollback 1")
        }

        // ---- 4. Failure and retry ----
        // 4a. Update fails; a fresh Roll Back click makes exactly one rollback call.
        do {
            let (center, fake, _, verify) = try await open(); fake.installFailure = "The disk is full."
            let first = Task { await center.install() }
            await settle { verify.calls == 1 }; verify[0].open(); await first.value; await drain()
            check(center.busy == nil && center.progress?.failure == "Nothing was installed. The disk is full.", "4a the update failed and released the guard")
            await center.rollBack(point); await drain()
            check(calls("4a update failed, then Roll Back", fake) == (1, 1) && center.busy == nil, "4a a fresh Roll Back after the failed update: exactly one rollback call")
        }
        // 4b. Rollback fails; a fresh Update & Restart click makes exactly one update call.
        do {
            let (center, fake, shown, verify) = try await open(); fake.rollBackFailure = "The backup is unreadable."
            await center.rollBack(point); await drain()
            check(center.busy == nil && center.progress?.failure == "Nothing was restored. The backup is unreadable.", "4b the rollback failed and released the guard")
            let up = Task { await center.install() }
            await settle { verify.calls == 1 }; verify[0].open(); await up.value; await drain()
            check(calls("4b rollback failed, then Update & Restart", fake) == (1, 1) && fake.installed == [shown] && center.busy == nil, "4b a fresh Update & Restart after the failed rollback: exactly one update call")
        }
        // 4c. Same-action retry: update fails, Update & Restart again makes exactly one more update call.
        do {
            let (center, fake, shown, verify) = try await open(); fake.installFailure = "The disk is full."
            let first = Task { await center.install() }
            await settle { verify.calls == 1 }; verify[0].open(); await first.value; await drain()
            fake.installFailure = nil
            let again = Task { await center.install() }
            await settle { verify.calls == 2 }; verify[1].open(); await again.value; await drain()
            check(calls("4c update failed, then Update & Restart again", fake) == (2, 0) && fake.installed == [shown, shown] && center.progress?.finished == true,
                  "4c same-action retry after a failed update: exactly one more update call")
        }
        // 4d. Same-action retry: rollback fails, Roll Back again makes exactly one more rollback call.
        do {
            let (center, fake, _, _) = try await open(); fake.rollBackFailure = "The backup is unreadable."
            await center.rollBack(point); await drain()
            fake.rollBackFailure = nil
            await center.rollBack(point); await drain()
            check(calls("4d rollback failed, then Roll Back again", fake) == (0, 2) && center.progress?.finished == true, "4d same-action retry after a failed rollback: exactly one more rollback call")
        }
        // 4e. A failed retry overlapping a competing click: the update fails, Roll Back is clicked while
        //     the retried update is paused in verification. Still one guard.
        do {
            let (center, fake, _, verify) = try await open(); fake.installFailure = "The disk is full."
            let first = Task { await center.install() }
            await settle { verify.calls == 1 }; verify[0].open(); await first.value
            fake.installFailure = nil
            let again = Task { await center.install() }
            await settle { verify.calls == 2 }
            let rb = click { await center.rollBack(point) }
            check(await returned(rb), "4e Roll Back during the retried update's verification returned at once")
            check(calls("4e retried update paused", fake) == (1, 0), "4e paused: update 1 (the failed one), rollback 0")
            verify[1].open(); await again.value; await drain()
            check(calls("4e after the retried update finished", fake) == (2, 0) && center.busy == nil, "4e after it finished: update 2, rollback 0")
        }

        print("UpdateWindowGuardTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
