import AppKit
import CryptoKit
import Foundation

// Update window 1 (Jason, Dec 3): which build the Update window offers, and what it hands delivery.
// Everything here is a synthetic fixture: tiny made-up .app folders and WHATS-HERE.txt records in a
// fresh temporary "loading dock". The real loading dock, handoffs and installed apps are never read.
// Delivery is FakeUpdateDelivery: it installs nothing and its progress is labelled simulated.
//
// Fixture conventions (also in handoffs/cc2/update-window-1/REPORT.md):
//   <dock>/WHATS-HERE.txt          the promotion record, in the live record's wording
//   <dock>/Silkwire Staging.app    the promoted bundle
//   <dock>/RELEASE-NOTES.md        Jason's highlights, one Markdown bullet each (optional)
//   "promotion" writes the bundle tree SHA-256 of the bundle it approves; the updater only compares.

@main struct UpdateWindowSelectionTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("UpdateWindowSelection-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        let staging = "app.silkwire.staging"
        /// For failure lines only; never prints the app's folder name (the sealed run stops on it).
        func show(_ value: Any) -> String { String(describing: value).replacingOccurrences(of: "Silkwire Staging", with: "<app>") }
        let iso = ISO8601DateFormatter()
        func date(_ text: String) -> Date { iso.date(from: text)! }
        func write(_ text: String, _ url: URL, mode: Int = 0o644) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        /// A made-up app bundle. `payload` changes the executable's bytes (a different bundle).
        func makeApp(_ app: URL, id: String = staging, revision: String, built: String?, payload: String) throws {
            if files.fileExists(atPath: app.path) { try files.removeItem(at: app) }
            var info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleExecutable": "Silkwire", "SilkwireEnvironment": "staging", "SilkwireGitRevision": revision]
            if let built { info["SilkwireBuiltAt"] = built }
            let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
            try write(payload, app.appendingPathComponent("Contents/MacOS/Silkwire"), mode: 0o755)
            try write("resources", app.appendingPathComponent("Contents/Resources/README.md"))
            for folder in ["", "Contents", "Contents/MacOS", "Contents/Resources"] { try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.appendingPathComponent(folder).path) }
        }
        /// Promotion: approves (or holds) a bundle and records ITS checksum, in the live record's words.
        func record(revision: String, built: String, checksum: String?, ok: Bool, channel: String = staging, short: String? = nil, notesSum: String? = nil) -> String {
            """
            Silkwire Staging — loading dock

            Build: \(short ?? String(revision.prefix(7))) (fixture).
            Reviews: Claude source review PASS; Codex review PASS; packaging PASS.
            Identity: SilkwireGitRevision \(revision), codesign Identifier=\(channel) (adhoc),
              built \(built)\(checksum.map { ", bundle tree SHA-256 \($0)" } ?? "").
            \(notesSum.map { "Release notes SHA-256: " + $0 } ?? "")

            \(ok ? "OK TO UPDATE: yes." : "NOT OKAY TO UPDATE YET. Hold installation until Codex passes.")
            """
        }
        func promote(_ dock: URL, revision: String, built: String, payload: String, ok: Bool = true, channel: String = staging, notes: [String]? = nil) throws -> String {
            try files.createDirectory(at: dock, withIntermediateDirectories: true)
            let app = dock.appendingPathComponent("Silkwire Staging.app")
            try makeApp(app, id: channel, revision: revision, built: built, payload: payload)
            let sum = try BundleTreeHash.sha256(app)
            // Promotion also records the notes' checksum when it writes notes.
            let notesURL = dock.appendingPathComponent("RELEASE-NOTES.md")
            let notesText = notes.map { $0.map { "- " + $0 }.joined(separator: "\n") + "\n" }
            if let notesText { try write(notesText, notesURL) } else { try? files.removeItem(at: notesURL) }
            try write(record(revision: revision, built: built, checksum: sum, ok: ok, channel: channel, notesSum: notesText.map { sha($0) }), dock.appendingPathComponent("WHATS-HERE.txt"))
            return sum
        }
        func sha(_ text: String) -> String { BundleTreeHash.hex(SHA256.hash(data: Data(text.utf8))) }
        var docks = 0
        func freshDock() -> URL { docks += 1; return base.appendingPathComponent("dock-\(docks)/loading-dock", isDirectory: true) }

        let revA = String(repeating: "a", count: 40), revF = "f20fc53e3b61610784b45bd96254ad61a5aa6dd6", revNov = String(repeating: "9", count: 40)
        // The running app in Jason's screenshot: a Dec 2 build.
        let dec2 = RunningBuild(bundleID: staging, revision: revA, builtAt: date("2026-12-02T18:24:42Z"), treeSHA256: String(repeating: "0", count: 64))

        // 1. The checksum is the recorded convention, byte for byte (golden value computed separately in Python).
        do {
            let app = base.appendingPathComponent("golden/Golden.app")
            try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try write("<plist>golden</plist>\n", app.appendingPathComponent("Contents/Info.plist"))
            try write("golden-binary", app.appendingPathComponent("Contents/MacOS/Silkwire"), mode: 0o755)
            try write("space name", app.appendingPathComponent("Contents/Resources/a b.txt"), mode: 0o600)
            try write("upper", app.appendingPathComponent("Contents/Resources/Z.txt"))
            try write("sig", app.appendingPathComponent("Contents/_CodeSignature/CodeResources"))
            for folder in ["Contents", "Contents/MacOS", "Contents/Resources", "Contents/_CodeSignature"] { try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.appendingPathComponent(folder).path) }
            check((try? BundleTreeHash.sha256(app)) == "7fce1f6f1d6957a6ae83321f5505ffd36071258380fb49255a844b2a614d730d", "1a bundle tree SHA-256 matches the independently computed golden value (sorted TSV of type, mode, hash, path)")
            let manifest = (try? BundleTreeHash.manifest(app)) ?? ""
            check(manifest.hasPrefix("dir\t0755\t-\tContents\n") && manifest.contains("Contents/Resources/Z.txt\nfile\t0600\t") && manifest.hasSuffix("Contents/_CodeSignature/CodeResources\n"), "1b manifest: byte order, 4-digit modes, LF after every line, no line for the .app itself")
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: app.appendingPathComponent("Contents/Resources/a b.txt").path)
            check((try? BundleTreeHash.sha256(app)) != "7fce1f6f1d6957a6ae83321f5505ffd36071258380fb49255a844b2a614d730d", "1c a permission change alone changes the checksum")
            try files.createSymbolicLink(atPath: app.appendingPathComponent("Contents/Resources/link").path, withDestinationPath: "Z.txt")
            var refused = false
            do { _ = try BundleTreeHash.sha256(app) } catch is BundleTreeHash.Unverifiable { refused = true }
            check(refused, "1d a bundle with a link is refused, not guessed at")
        }

        // 2. The live record's wording (f20fc53, approved) and the older held wording (7834c6b) parse as written.
        do {
            let live = """
            Build: f20fc53 (combine/preview-1). INSTALLED on Jason's Studio Dec 3, 2026 (via Update > Advanced).
            Reviews: Claude source review PASS; Eve Preview first-run PASS; packaging PASS.
            Identity: SilkwireGitRevision f20fc53e3b61610784b45bd96254ad61a5aa6dd6, codesign Identifier=app.silkwire.staging (adhoc),
              built 2026-12-04T00:03:25Z, bundle tree SHA-256 2eee3a9f0d30fe6ee2ccbb67b8915278fae79c5e8322850c312c40cb437c63e5.

            OK TO UPDATE: yes (already running on the Studio).
            """
            let parsed = PromotionRecord.parse(Data(live.utf8))
            check(parsed.approved && parsed.bundleTreeSHA256 == "2eee3a9f0d30fe6ee2ccbb67b8915278fae79c5e8322850c312c40cb437c63e5" && parsed.channel == staging
                  && parsed.revision == revF && parsed.builtAt == date("2026-12-04T00:03:25Z"), "2a live record: approved, checksum, channel, commit and build time read")
            let held = PromotionRecord.parse(Data("NOT OKAY TO UPDATE YET. Wait until Codex passes 5731f5e.\nIdentity: manifest fdde2544013424cda0c06dc48ddeddf1f9cea1f40bf96223173cec23da06e607".utf8))
            check(!held.approved && held.bundleTreeSHA256 == nil, "2b held record: not approved; its older installer 'manifest' is not taken as a bundle tree checksum")
            check(!PromotionRecord.parse(Data("OK TO UPDATE: no".utf8)).approved && !PromotionRecord.parse(Data("OK TO UPDATE: yes\nNOT OK TO UPDATE".utf8)).approved, "2c 'no', or any NOT OK line, is a hold")
        }

        // 3. Jason's screenshot: a Dec 2 app, and the current promotion is a Nov 26 build marked "Hold installation".
        //    Newer approved builds sit in superseded-*, previous/ and handoffs/: none of them may be offered.
        do {
            let dock = freshDock()
            _ = try promote(dock, revision: revNov, built: "2026-11-26T20:00:00Z", payload: "nov26", ok: false, notes: ["Should never show"])
            for decoy in [dock.appendingPathComponent("superseded-bbbbbbb"), dock.appendingPathComponent("previous/2026-12-03-ccccccc"), dock.deletingLastPathComponent().appendingPathComponent("handoffs/cc2/x")] {
                _ = try promote(decoy, revision: String(repeating: "b", count: 40), built: "2026-12-05T10:00:00Z", payload: "decoy-" + decoy.lastPathComponent, notes: ["Decoy"])
            }
            let result = UpdateSource(dock: dock).check(running: dec2)
            if case .upToDate(.held(let line)) = result { check(line.contains("NOT OKAY TO UPDATE YET"), "3a older held build: nothing offered; Advanced names the hold") } else { check(false, "3a older held build: nothing offered (got \(show(result)))") }
            let screen = UpdateScreen.make(result: result, running: dec2, appName: "App", progress: nil, deliveryConnected: true)
            check(screen.title == "You're up to date" && screen.highlights.isEmpty && screen.primary == "Done", "3b it says “You're up to date”, with no highlights and no install button")
            let center = UpdateCenter(source: UpdateSource(dock: dock), delivery: FakeUpdateDelivery(), running: { dec2 })
            await center.check()
            check(center.available == nil, "3c no sidebar pill")
            // Same older build, now approved: still not an update.
            _ = try promote(dock, revision: revNov, built: "2026-11-26T20:00:00Z", payload: "nov26", ok: true)
            if case .upToDate(.notNewer) = UpdateSource(dock: dock).check(running: dec2) { check(true, "3d an approved but older build isn't an update") } else { check(false, "3d an approved but older build isn't an update") }
        }

        // 4. The build already running: its checksum is the approved one.
        do {
            let dock = freshDock()
            let sum = try promote(dock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "staging-install")
            let running = RunningBuild(bundleID: staging, revision: revF, builtAt: date("2026-12-04T00:03:25Z"), treeSHA256: sum)
            check(UpdateSource(dock: dock).check(running: running) == .upToDate(.running), "4a already-running build: up to date")
            // Same build time but a rebuilt app running (different checksum): still nothing newer.
            var rebuilt = running; rebuilt.treeSHA256 = String(repeating: "e", count: 64)
            if case .upToDate(.notNewer) = UpdateSource(dock: dock).check(running: rebuilt) { check(true, "4b same build time, other bytes: not newer") } else { check(false, "4b same build time, other bytes: not newer") }
        }

        // 5. Same commit, wrong bundle: staging-install was approved; fix-2's bytes (same f20fc53) sit in the dock.
        do {
            let dock = freshDock()
            _ = try promote(dock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "staging-install", notes: ["Approved highlight"])
            try makeApp(dock.appendingPathComponent("Silkwire Staging.app"), revision: revF, built: "2026-12-04T00:03:25Z", payload: "fix-2")
            let result = UpdateSource(dock: dock).check(running: dec2)
            if case .couldNotVerify(let why) = result { check(why.contains("isn't the approved bundle"), "5a same commit, wrong bundle: “Couldn't verify this update”") } else { check(false, "5a same commit, wrong bundle (got \(show(result)))") }
            let screen = UpdateScreen.make(result: result, running: dec2, appName: "App", progress: nil, deliveryConnected: true)
            check(screen.title == "Couldn't verify this update" && screen.primary == "Update & Restart" && !screen.primaryEnabled && screen.highlights.isEmpty, "5b installation is disabled and no highlights show")
            let center = UpdateCenter(source: UpdateSource(dock: dock), delivery: FakeUpdateDelivery(), running: { dec2 })
            await center.check()
            check(center.available == nil, "5c no sidebar pill")
            // The app is missing entirely.
            try files.removeItem(at: dock.appendingPathComponent("Silkwire Staging.app"))
            if case .couldNotVerify = UpdateSource(dock: dock).check(running: dec2) { check(true, "5d approved record, no app: couldn't verify") } else { check(false, "5d approved record, no app: couldn't verify") }
        }

        // 6. A valid newer release.
        let notes = ["One compact Update window", "Blue Update available pill", "Exact-bundle checks", "Roll Back lists verified backups only", "Parchment and Midnight", "Sixth highlight, Learn more only", "Seventh"]
        let dock6 = freshDock()
        let sum6 = try promote(dock6, revision: revF, built: "2026-12-04T00:03:25Z", payload: "staging-install", notes: notes)
        do {
            let result = UpdateSource(dock: dock6).check(running: dec2)
            guard case .available(let release) = result else { check(false, "6a valid newer release offered (got \(show(result)))"); throw nativeFailure("stop") }
            check(release.bundleTreeSHA256 == sum6 && release.revision == revF && release.version == StagingVersion.name(date("2026-12-04T00:03:25Z")), "6a valid newer release: offered with its approved checksum and date-based version")
            check(release.highlights == Array(notes.prefix(5)) && release.notes == notes, "6b five highlights, in Jason's order; all seven under Learn more")
            let screen = UpdateScreen.make(result: result, running: dec2, appName: "App", progress: nil, deliveryConnected: true)
            check(screen.title == "Update available" && screen.cancel == "Cancel" && screen.primary == "Update & Restart" && screen.primaryEnabled && screen.learnMore, "6c Update available: Learn more, Cancel and one Update & Restart")
            check(screen.lines.first == "App \(release.version)" && screen.lines.contains("You have \(dec2.version)"), "6d it names the new and the current version")
            check(!screen.highlights.contains { $0.contains("PASS") || $0.contains("Review") }, "6e review text from the record never stands in for highlights")
            let center = UpdateCenter(source: UpdateSource(dock: dock6), delivery: FakeUpdateDelivery(), running: { dec2 })
            await center.check()
            check(center.available == release, "6f the sidebar pill shows for it")
            let offline = UpdateScreen.make(result: result, running: dec2, appName: "App", progress: nil, deliveryConnected: false)
            check(!offline.primaryEnabled && offline.lines.contains { $0.contains("isn't connected yet") }, "6g no delivery connected: Update & Restart stays off and says why")
        }

        // 7. Release notes show only when RELEASE-NOTES.md matches "Release notes SHA-256:" in the record.
        //    Missing or mismatched notes hide the highlights; they never block an approved build.
        do {
            let dock = freshDock()
            let built = "2026-12-04T00:03:25Z"
            let sum = try promote(dock, revision: revF, built: built, payload: "n", notes: nil)
            func release() -> VerifiedRelease? { if case .available(let found) = UpdateSource(dock: dock).check(running: dec2) { return found }; return nil }
            func setRecord(notesSum: String?) throws { try write(record(revision: revF, built: built, checksum: sum, ok: true, notesSum: notesSum), dock.appendingPathComponent("WHATS-HERE.txt")) }
            let notesURL = dock.appendingPathComponent("RELEASE-NOTES.md")
            let text = "- First\n- Second\n"
            check(release().map { $0.highlights.isEmpty && $0.notesStatus == .noChecksum } == true, "7a no notes, no field: offered, no highlights")
            try write(text, notesURL); try setRecord(notesSum: sha(text))
            check(release().map { $0.highlights == ["First", "Second"] && $0.notesStatus == .matched } == true, "7b notes match their recorded checksum: highlights shown")
            try setRecord(notesSum: nil)
            check(release().map { $0.highlights.isEmpty && $0.notesStatus == .noChecksum } == true, "7c notes file but no checksum in the record: hidden, build still offered")
            try setRecord(notesSum: sha(text)); try files.removeItem(at: notesURL)
            check(release().map { $0.highlights.isEmpty && $0.notesStatus == .missing } == true, "7d checksum recorded, notes file missing: hidden, build still offered")
            try write(text + "- Added after promotion\n", notesURL)
            check(release().map { $0.highlights.isEmpty && $0.notesStatus == .mismatched } == true, "7e notes edited after promotion (mismatch): hidden, build still offered")
            try write(text, notesURL)
            try write(record(revision: revF, built: built, checksum: sum, ok: true, notesSum: sha(text)) + "\nRelease notes SHA-256: " + String(repeating: "c", count: 64), dock.appendingPathComponent("WHATS-HERE.txt"))
            check(release().map { $0.highlights.isEmpty && $0.notesStatus == .mismatched } == true, "7f two different notes checksums: hidden, build still offered")
            try write("# Notes\n\nJust prose, no bullets.\n", notesURL); try setRecord(notesSum: sha("# Notes\n\nJust prose, no bullets.\n"))
            check(release().map { $0.highlights.isEmpty && $0.notesStatus == .matched } == true, "7g matching notes with no bullets: no highlights")
            check(ReleaseNotes.bullets("- one\n* two\n+ three\n-not a bullet\n  - nested four\n") == ["one", "two", "three", "nested four"], "7h one Markdown bullet per highlight")
            let parsed = PromotionRecord.parse(Data("Release notes SHA-256: \(sha(text).uppercased())".utf8))
            check(parsed.releaseNotesSHA256 == sha(text) && !parsed.approved, "7i the field is read (any case); it approves nothing by itself")
        }

        // 8. Records that can't verify their bundle, other channels and disagreements.
        do {
            let dock = freshDock()
            _ = try promote(dock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "x")
            try write(record(revision: revF, built: "2026-12-04T00:03:25Z", checksum: nil, ok: true), dock.appendingPathComponent("WHATS-HERE.txt"))
            if case .couldNotVerify(let why) = UpdateSource(dock: dock).check(running: dec2) { check(why.contains("no bundle checksum"), "8a no checksum in the record: couldn't verify") } else { check(false, "8a no checksum") }
            let real = try BundleTreeHash.sha256(dock.appendingPathComponent("Silkwire Staging.app"))
            try write(record(revision: revF, built: "2026-12-04T00:03:25Z", checksum: real, ok: true) + "\nbundle tree SHA-256 " + String(repeating: "d", count: 64), dock.appendingPathComponent("WHATS-HERE.txt"))
            if case .couldNotVerify = UpdateSource(dock: dock).check(running: dec2) { check(true, "8b two different checksums: couldn't verify") } else { check(false, "8b two checksums") }
            try write(record(revision: revA, built: "2026-12-04T00:03:25Z", checksum: real, ok: true), dock.appendingPathComponent("WHATS-HERE.txt"))
            if case .couldNotVerify = UpdateSource(dock: dock).check(running: dec2) { check(true, "8c record and app name different commits: couldn't verify") } else { check(false, "8c commits") }
            try write(record(revision: revF, built: "2026-12-05T00:00:00Z", checksum: real, ok: true), dock.appendingPathComponent("WHATS-HERE.txt"))
            if case .couldNotVerify = UpdateSource(dock: dock).check(running: dec2) { check(true, "8d record and app give different build times: couldn't verify") } else { check(false, "8d build times") }
            let preview = freshDock()
            _ = try promote(preview, revision: revF, built: "2026-12-04T00:03:25Z", payload: "p", channel: "app.silkwire.native.preview")
            check(UpdateSource(dock: preview).check(running: dec2) == .upToDate(.otherChannel("app.silkwire.native.preview")), "8e a build for another channel isn't offered")
            let undated = freshDock()
            _ = try promote(undated, revision: revF, built: "2026-12-04T00:03:25Z", payload: "u")
            try makeApp(undated.appendingPathComponent("Silkwire Staging.app"), revision: revF, built: nil, payload: "u")
            let undatedSum = try BundleTreeHash.sha256(undated.appendingPathComponent("Silkwire Staging.app"))
            try write(record(revision: revF, built: "2026-12-04T00:03:25Z", checksum: undatedSum, ok: true), undated.appendingPathComponent("WHATS-HERE.txt"))
            if case .couldNotVerify = UpdateSource(dock: undated).check(running: dec2) { check(true, "8f an app with no build time has no version: couldn't verify") } else { check(false, "8f undated") }
        }

        // 9. A failed check offers Retry, and Retry checks again.
        do {
            let dock = freshDock()
            let center = UpdateCenter(source: UpdateSource(dock: dock), delivery: FakeUpdateDelivery(), running: { dec2 })
            await center.windowOpened()
            check(center.screen.kind == .failed && center.screen.title == "Couldn't check for updates" && center.screen.primary == "Retry" && center.screen.primaryEnabled, "9a no dock: “Couldn't check for updates” with Retry")
            try files.createDirectory(at: dock, withIntermediateDirectories: true)
            await center.windowOpened()
            if case .failed = center.windowResult { check(true, "9b a dock with no record is a failed check too") } else { check(false, "9b no record") }
            _ = try promote(dock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "r")
            await center.windowOpened()   // what Retry calls
            check(center.screen.kind == .available, "9c Retry finds the release once it is there")
        }

        // 10. Update & Restart installs exactly the release shown; it never resolves "latest" again.
        do {
            let dock = freshDock()
            let shownSum = try promote(dock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "shown", notes: ["Shown"])
            let fake = FakeUpdateDelivery()
            let center = UpdateCenter(source: UpdateSource(dock: dock), delivery: fake, running: { dec2 })
            await center.windowOpened()
            guard case .available(let shown) = center.windowResult else { check(false, "10a window shows a release"); throw nativeFailure("stop") }
            // A newer build gets promoted while the window is open, and the pill's background check sees it.
            await center.check()   // the pill's background check, while the window is open
            let checksBefore = center.checkCount
            await center.install()
            check(fake.installed == [shown] && fake.installed.first?.bundleTreeSHA256 == shownSum, "10a delivery got exactly the release on screen")
            check(center.checkCount == checksBefore, "10b Update & Restart ran no second check")
            check(center.progress?.simulated == true && center.progress?.finished == true && center.screen.lines.first == "Simulated progress. Nothing is being installed.", "10c fake delivery's progress is labelled simulated")
        }
        do {
            // The window keeps its release even when a background check finds a different one.
            let dock = freshDock()
            _ = try promote(dock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "first")
            let fake = FakeUpdateDelivery()
            let center = UpdateCenter(source: UpdateSource(dock: dock), delivery: fake, running: { dec2 })
            await center.windowOpened()
            guard case .available(let shown) = center.windowResult else { check(false, "10d"); throw nativeFailure("stop") }
            let newer = try promote(dock, revision: revA, built: "2026-12-05T00:00:00Z", payload: "second")
            await center.check()
            check(center.available?.bundleTreeSHA256 == newer && center.windowResult == .available(shown), "10d a background check updates the pill but not the open window")
            // The shown release's bytes are gone now (the dock holds the newer app): refuse, don't switch.
            await center.install()
            check(fake.installed.isEmpty, "10e a newer promotion replaced the shown one: nothing is handed to delivery")
            check(center.refusal == .replaced(shown) && center.screen.title == "A different update was promoted" && center.screen.primary == "Check Again", "10f …and the window says so instead of installing the new one")
        }

        // 11. Progress: one title, percentages only when measured, waiting names the task, steps only go forward.
        do {
            var progress = UpdateProgressState(simulated: false)
            progress.apply(.waiting(task: "Codex: Fix the sidebar"))
            check(progress.title(of: .waiting) == "Waiting for Codex: Fix the sidebar to finish" && progress.overallPercent == nil && progress.stepPercent == nil, "11a waiting names the task, with no made-up percentage")
            progress.apply(.step(.checking, fraction: 0.5, detail: "1,655 of 3,310 files"))
            check(progress.stepPercent == "50%" && progress.overallPercent == "\(Int(((0.05 + 0.15) * 100).rounded()))%" && progress.state(of: .closing) == .done, "11b a measured step shows its own and the overall percentage")
            progress.apply(.step(.verifying, fraction: nil, detail: nil))
            check(progress.stepPercent == nil && progress.overallPercent == nil && progress.detail == nil, "11c an unmeasured step shows no percentages")
            progress.apply(.step(.closing, fraction: 1, detail: nil))
            check(progress.step == .verifying, "11d steps never move backward")
            let screen = UpdateScreen.make(result: nil, running: dec2, appName: "App", progress: progress, deliveryConnected: true)
            check(screen.kind == .progress && screen.title == "Updating App" && screen.lines.isEmpty, "11e real progress: one title and no simulated label")
            progress.failure = "Nothing was installed. Disk full."
            let failed = UpdateScreen.make(result: nil, running: dec2, appName: "App", progress: progress, deliveryConnected: true)
            check(failed.lines == ["Nothing was installed. Disk full."] && failed.cancel == "Close", "11f a delivery failure is shown with Close")
        }

        // 12. Roll Back lists verified app-and-library backups only.
        do {
            let fake = FakeUpdateDelivery()
            fake.points = [UpdateRollbackPoint(id: "good", version: "2026.12.02.182442", savedAt: date("2026-12-03T22:00:00Z"), appAndLibraryVerified: true),
                           UpdateRollbackPoint(id: "app-only", version: "2026.11.26.200000", savedAt: date("2026-12-01T22:00:00Z"), appAndLibraryVerified: false)]
            let center = UpdateCenter(source: UpdateSource(dock: dock6), delivery: fake, running: { dec2 })
            await center.windowOpened()
            check(center.rollbackPoints.map(\.id) == ["good"], "12a an unverified or app-only backup is not offered under Roll Back")
            await center.rollBack(fake.points[1])
            check(center.progress == nil, "12b rolling back to an unverified backup does nothing")
        }

        // 13. After the restart: the version really running, and the backup result.
        do {
            let report = UpdateRestartReport(bundleTreeSHA256: sum6, version: "2026.12.04.000325", backup: .verified(savedAt: date("2026-12-04T01:00:00Z")))
            let now = RunningBuild(bundleID: staging, revision: revF, builtAt: date("2026-12-04T00:03:25Z"), treeSHA256: sum6)
            let note = UpdateRestartNote.make(report, running: now)
            check(note.tookEffect && note.headline == "Updated to \(now.version)" && note.backupOK && note.backup.hasPrefix("App and library backed up and verified"), "13a the note shows the running version and the verified backup")
            let stale = UpdateRestartNote.make(UpdateRestartReport(bundleTreeSHA256: sum6, version: "2026.12.04.000325", backup: .failed("not enough space")), running: dec2)
            check(!stale.tookEffect && stale.headline.hasPrefix("Still running \(dec2.version)") && stale.backup == "Backup failed: not enough space", "13b it reads the real running build, not delivery's claim")
            let fake = FakeUpdateDelivery(); fake.report = report
            let center = UpdateCenter(source: nil, delivery: fake, running: { now })
            center.start()
            for _ in 0..<100 where center.restartNote == nil { try? await Task.sleep(for: .milliseconds(10)) }
            check(center.restartNote == note && fake.report == nil, "13c the report is read once at start and shown as a note")
        }

        print("UpdateWindowSelectionTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
