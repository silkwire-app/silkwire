import CryptoKit
import Foundation

// Update window 1, fix 1 (Codex HOLD on 5a36ecb). What Update & Restart does between the click and
// delivery:
//   1. It looks again at the CURRENT approval for the exact release on screen, not only its bytes. A
//      withdrawn approval is explained and delivery is never called; a newly promoted release is never
//      put in its place.
//   2. Only one handoff at a time: with the approval check held open, two activations make exactly one
//      delivery call for the displayed release. After a failed check, an explicit Check Again / Retry works.
// Synthetic fixture docks in a temporary folder and FakeUpdateDelivery (installs nothing). Every case
// prints "DELIVERY CALLS <case>: <n>" with the number of install calls the fake received.

@MainActor private final class Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if opened { return }; await withCheckedContinuation { waiters.append($0) } }
    func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
}
@MainActor private final class Counter { var value = 0; func bump() { value += 1 } }

@main struct UpdateWindowHandoffTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("UpdateWindowHandoff-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        let staging = "app.silkwire.staging", iso = ISO8601DateFormatter()
        let revF = "f20fc53e3b61610784b45bd96254ad61a5aa6dd6", revG = String(repeating: "b", count: 40)
        let dec2 = RunningBuild(bundleID: staging, revision: String(repeating: "a", count: 40), builtAt: iso.date(from: "2026-12-02T18:24:42Z"), treeSHA256: String(repeating: "0", count: 64))
        func sha(_ data: Data) -> String { BundleTreeHash.hex(SHA256.hash(data: data)) }
        func write(_ text: String, _ url: URL, mode: Int = 0o644) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url); try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        func makeApp(_ app: URL, revision: String, built: String, payload: String) throws {
            if files.fileExists(atPath: app.path) { try files.removeItem(at: app) }
            let info: [String: Any] = ["CFBundleIdentifier": staging, "CFBundleExecutable": "Silkwire", "SilkwireGitRevision": revision, "SilkwireBuiltAt": built]
            try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
            try write(payload, app.appendingPathComponent("Contents/MacOS/Silkwire"), mode: 0o755)
        }
        func record(revision: String, built: String, checksum: String, ok: Bool, notesSum: String? = nil) -> String {
            """
            Build: \(revision.prefix(7)) (fixture).
            Identity: SilkwireGitRevision \(revision), codesign Identifier=\(staging) (adhoc),
              built \(built), bundle tree SHA-256 \(checksum).
            \(notesSum.map { "Release notes SHA-256: " + $0 } ?? "")
            \(ok ? "OK TO UPDATE: yes." : "NOT OKAY TO UPDATE YET. Hold installation.")
            """
        }
        struct Dock { let url: URL; let sum: String; var app: URL { url.appendingPathComponent("Silkwire Staging.app") }; var record: URL { url.appendingPathComponent("WHATS-HERE.txt") } }
        var made = 0
        func dock(revision: String = revF, built: String = "2026-12-04T00:03:25Z", payload: String = "approved", ok: Bool = true) throws -> Dock {
            made += 1
            let url = base.appendingPathComponent("dock-\(made)/loading-dock", isDirectory: true)
            try makeApp(url.appendingPathComponent("Silkwire Staging.app"), revision: revision, built: built, payload: payload)
            let sum = try BundleTreeHash.sha256(url.appendingPathComponent("Silkwire Staging.app"))
            try write(record(revision: revision, built: built, checksum: sum, ok: ok), url.appendingPathComponent("WHATS-HERE.txt"))
            return Dock(url: url, sum: sum)
        }
        /// Opens the window on `dock` and returns the release it shows.
        func open(_ dock: Dock, _ fake: FakeUpdateDelivery) async -> (UpdateCenter, VerifiedRelease?) {
            let center = UpdateCenter(source: UpdateSource(dock: dock.url), delivery: fake, running: { dec2 })
            await center.windowOpened()
            if case .available(let shown) = center.windowResult { return (center, shown) }
            return (center, nil)
        }
        func calls(_ name: String, _ fake: FakeUpdateDelivery) -> Int { print("DELIVERY CALLS \(name): \(fake.installed.count)"); return fake.installed.count }
        func settle(_ until: () -> Bool) async { for _ in 0..<500 where !until() { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) } }

        // ---- Finding 1: recheck current approval for the exact release shown ----

        // 1a. Approval withdrawn after the window opened; the app is unchanged.
        do {
            let d = try dock(); let fake = FakeUpdateDelivery()
            let (center, shown) = await open(d, fake)
            check(shown?.bundleTreeSHA256 == d.sum, "1a window opened on the approved build")
            let appBefore = try BundleTreeHash.sha256(d.app)
            try write(record(revision: revF, built: "2026-12-04T00:03:25Z", checksum: d.sum, ok: false), d.record)
            check((try BundleTreeHash.sha256(d.app)) == appBefore, "1a the app is left unchanged; only the approval is withdrawn")
            await center.install()
            check(calls("1a withdrawn", fake) == 0, "1a Update & Restart made zero delivery calls")
            if let shown { check(center.refusal == .notApproved(shown, "NOT OKAY TO UPDATE YET. Hold installation."), "1a the refusal names the shown release and the dock's hold line") }
            let screen = center.screen
            check(screen.kind == .refused && screen.title == "This update is no longer approved" && screen.lines.first?.contains("Nothing was installed") == true && screen.primary == "Check Again" && screen.primaryEnabled,
                  "1a the window explains it's no longer approved, says nothing was installed, offers Check Again")
            await center.install()
            check(calls("1a withdrawn, clicked again", fake) == 0, "1a clicking again on the refusal still calls nothing")
        }
        // 1b. Another release was promoted while the window was open: not substituted.
        do {
            let d = try dock(); let fake = FakeUpdateDelivery()
            let (center, shown) = await open(d, fake)
            try makeApp(d.app, revision: revG, built: "2026-12-05T09:00:00Z", payload: "promoted later")
            let newer = try BundleTreeHash.sha256(d.app)
            try write(record(revision: revG, built: "2026-12-05T09:00:00Z", checksum: newer, ok: true), d.record)
            await center.install()
            check(calls("1b another release promoted", fake) == 0, "1b another release promoted: zero delivery calls, nothing substituted")
            if let shown { check(center.refusal == .replaced(shown) && center.screen.title == "A different update was promoted", "1b the window says a different update was promoted") }
            // Only an explicit Check Again shows the new one; only a second click installs it.
            await center.windowOpened()
            guard case .available(let fresh) = center.windowResult else { check(false, "1b Check Again shows the new release"); throw nativeFailure("stop") }
            check(fresh.bundleTreeSHA256 == newer && fake.installed.isEmpty, "1b Check Again shows the new release; still nothing installed")
            await center.install()
            check(calls("1b after Check Again + click", fake) == 1 && fake.installed == [fresh], "1b after Check Again, one click installs exactly the release now shown")
        }
        // 1c. Same checksum still approved, record text otherwise edited (a notes field added): goes ahead.
        do {
            let d = try dock(); let fake = FakeUpdateDelivery()
            let (center, shown) = await open(d, fake)
            try write(record(revision: revF, built: "2026-12-04T00:03:25Z", checksum: d.sum, ok: true, notesSum: String(repeating: "f", count: 64)), d.record)
            await center.install()
            check(calls("1c still approved, record reworded", fake) == 1 && fake.installed.first == shown, "1c still approved for the same checksum: exactly one call, for the shown release")
        }
        // 1d. Still approved, but the bytes changed; 1e. the record can't be read.
        do {
            let d = try dock(); let fake = FakeUpdateDelivery()
            let (center, _) = await open(d, fake)
            try write("tampered", d.app.appendingPathComponent("Contents/MacOS/Silkwire"), mode: 0o755)
            await center.install()
            check(calls("1d bytes changed", fake) == 0 && center.screen.title == "Couldn't verify this update", "1d approved checksum, changed bytes: couldn't verify, zero calls")
            let e = try dock(); let fakeE = FakeUpdateDelivery()
            let (centerE, _) = await open(e, fakeE)
            try files.removeItem(at: e.record)
            await centerE.install()
            check(calls("1e record gone", fakeE) == 0 && centerE.screen.kind == .refused, "1e record gone: couldn't verify, zero calls")
        }

        // ---- Finding 2: one handoff at a time ----

        // 2a. Verification held open; Update & Restart activated twice; then verification finishes.
        do {
            let d = try dock(); let fake = FakeUpdateDelivery()
            let (center, shown) = await open(d, fake)
            let gate = Gate(), rechecks = Counter()
            center.recheck = { release in
                await rechecks.bump(); await gate.wait()
                return await Task.detached { UpdateSource(dock: release.recordURL.deletingLastPathComponent()).recheck(release) }.value
            }
            let first = Task { await center.install() }
            await settle { rechecks.value >= 1 }
            check(center.handingOff && !center.screen.primaryEnabled && center.screen.lines.contains("Checking that this build is still approved…"), "2a while verification is held open, Update & Restart is off and says it's checking")
            let second = Task { await center.install() }
            await second.value   // returns at once: a handoff is already under way
            check(rechecks.value == 1 && fake.installed.isEmpty, "2a the second activation started no second check and no delivery call")
            gate.open()
            await first.value
            check(calls("2a two activations, verification held", fake) == 1 && fake.installed == [shown].compactMap { $0 }, "2a exactly one delivery call, for the displayed release")
            await center.install()
            check(calls("2a third activation after the handoff", fake) == 1 && !center.handingOff, "2a a later activation makes no second call")
        }
        // 2b. Window closed while verification is held: nothing is handed over.
        do {
            let d = try dock(); let fake = FakeUpdateDelivery()
            let (center, _) = await open(d, fake)
            let gate = Gate(), rechecks = Counter()
            center.recheck = { release in await rechecks.bump(); await gate.wait(); return .stillApproved }
            let first = Task { await center.install() }
            await settle { rechecks.value >= 1 }
            center.windowClosed()
            gate.open(); await first.value
            check(calls("2b window closed during verification", fake) == 0 && !center.handingOff, "2b closing the window during verification hands nothing over")
        }
        // 2c. A failed check during a held double activation, then an explicit retry works.
        do {
            let d = try dock(); let fake = FakeUpdateDelivery()
            let (center, _) = await open(d, fake)
            let gate = Gate(), rechecks = Counter()
            center.recheck = { release in
                await rechecks.bump(); await gate.wait()
                return await Task.detached { UpdateSource(dock: release.recordURL.deletingLastPathComponent()).recheck(release) }.value
            }
            let first = Task { await center.install() }
            await settle { rechecks.value >= 1 }
            await center.install()
            try write(record(revision: revF, built: "2026-12-04T00:03:25Z", checksum: d.sum, ok: false), d.record)   // withdrawn while held
            gate.open(); await first.value
            check(calls("2c held, withdrawn, two activations", fake) == 0 && center.screen.kind == .refused && !center.handingOff, "2c the held check fails: zero calls, refusal shown, handoff released")
            try write(record(revision: revF, built: "2026-12-04T00:03:25Z", checksum: d.sum, ok: true), d.record)   // approved again
            await center.windowOpened()   // what Check Again calls
            guard case .available(let again) = center.windowResult else { check(false, "2c Check Again shows the release"); throw nativeFailure("stop") }
            await center.install()
            check(calls("2c after Check Again + click", fake) == 1 && fake.installed == [again] && rechecks.value == 2, "2c explicit retry works: one check, one delivery call")
        }
        // 2d. The first check failed outright (no dock yet): Retry, then one click, one call.
        do {
            let url = base.appendingPathComponent("late/loading-dock", isDirectory: true); let fake = FakeUpdateDelivery()
            let center = UpdateCenter(source: UpdateSource(dock: url), delivery: fake, running: { dec2 })
            await center.windowOpened()
            check(center.screen.title == "Couldn't check for updates" && center.screen.primary == "Retry", "2d failed check offers Retry")
            await center.install()
            check(calls("2d install on a failed check", fake) == 0, "2d nothing to install from a failed check")
            try makeApp(url.appendingPathComponent("Silkwire Staging.app"), revision: revF, built: "2026-12-04T00:03:25Z", payload: "late")
            let sum = try BundleTreeHash.sha256(url.appendingPathComponent("Silkwire Staging.app"))
            try write(record(revision: revF, built: "2026-12-04T00:03:25Z", checksum: sum, ok: true), url.appendingPathComponent("WHATS-HERE.txt"))
            await center.windowOpened()   // Retry
            await center.install()
            check(calls("2d after Retry + click", fake) == 1 && fake.installed.first?.bundleTreeSHA256 == sum, "2d after Retry, one click makes exactly one call")
        }
        // 2e. Delivery itself fails: Close, reopen, one click tries again (one more call, never two).
        do {
            let d = try dock(); let fake = FakeUpdateDelivery(); fake.failure = "The disk is full."
            let (center, _) = await open(d, fake)
            async let a: Void = center.install()
            async let b: Void = center.install()
            _ = await (a, b)
            check(calls("2e delivery failed, two activations", fake) == 1 && center.screen.lines.contains("Nothing was installed. The disk is full.") && center.screen.cancel == "Close", "2e two activations, delivery fails once: one call, failure shown with Close")
            center.windowClosed(); fake.failure = nil
            await center.windowOpened()
            await center.install()
            check(calls("2e after Close, reopen + click", fake) == 2 && center.progress?.finished == true, "2e reopening and clicking again makes exactly one more call")
        }

        print("UpdateWindowHandoffTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
