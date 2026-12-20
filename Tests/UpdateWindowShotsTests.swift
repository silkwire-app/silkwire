import AppKit
import CryptoKit
import Foundation
import SwiftUI
import Vision

// Update window 1 (Jason, Dec 3): pictures of the Update window from its own views, in Midnight and
// Parchment. The loading dock is a synthetic fixture (made-up bundles and records in a temporary folder),
// delivery is FakeUpdateDelivery (installs nothing), and every progress picture is labelled SIMULATED.
// Every window is parked off screen by AgentTestOffscreen and drawn from its own views; nothing on the
// real screen is captured.
//
// Pictures, per theme (<theme>-<name>.png):
//   available            Update available: version, five highlights of seven, Learn more, Cancel, Update & Restart
//   learn-more           all seven highlights and the build facts
//   available-advanced   Advanced open: this app, the dock finding, Roll Back (verified backups only), Choose app…
//   up-to-date           Jason's screenshot case: a Dec 2 app, the dock holds a Nov 26 build marked "Hold installation"
//   up-to-date-advanced  …with Advanced open, naming the hold
//   could-not-verify     same commit, wrong bundle; Update & Restart disabled
//   no-longer-approved   fix 1: approval withdrawn after the window opened; Update & Restart explains, no delivery call
//   notes-mismatch       RELEASE-NOTES.md edited after promotion: highlights hidden, build still offered (Advanced open)
//   check-failed         no loading dock: Retry
//   progress-waiting     waiting, naming the task
//   progress-measured    a counted step: overall and step percentages
//   progress-unmeasured  an uncounted step: bars without numbers
//   sidebar-footer       the sidebar's footer pieces: the restart note and the blue Update available pill
//                        (the components, on the sidebar color; not the whole room window)
// Where they go: SILKWIRE_UPDATE_WINDOW_SHOTS=<folder>; else, in a sealed run (SILKWIRE_SOURCE_CHECKOUT
// set), <checkout>/output/update-window-1-shots; else a temporary folder that is removed afterwards.

private final class UpdateShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct UpdateWindowShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let environment = ProcessInfo.processInfo.environment
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        if let checkout = environment["SILKWIRE_SOURCE_CHECKOUT"], let icon = NSImage(contentsOfFile: checkout + "/Resources/Compiled/macOS/Silkwire.icns") { NSApp.applicationIconImage = icon }

        let files = FileManager.default
        let keep: String? = environment["SILKWIRE_UPDATE_WINDOW_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/update-window-1-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("update-window-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("UpdateWindowShots-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        // --- The synthetic loading docks ---
        let staging = "app.silkwire.staging", iso = ISO8601DateFormatter()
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
        func promote(_ dock: URL, revision: String, built: String, payload: String, ok: Bool, notes: [String]?) throws {
            let app = dock.appendingPathComponent("Silkwire Staging.app")
            try makeApp(app, revision: revision, built: built, payload: payload)
            let sum = try BundleTreeHash.sha256(app)
            let notesText = notes.map { $0.map { "- " + $0 }.joined(separator: "\n") + "\n" }
            if let notesText { try write(notesText, dock.appendingPathComponent("RELEASE-NOTES.md")) }
            try write("""
                Build: \(revision.prefix(7)) (fixture).
                Identity: SilkwireGitRevision \(revision), codesign Identifier=\(staging) (adhoc),
                  built \(built), bundle tree SHA-256 \(sum).
                \(notesText.map { "Release notes SHA-256: " + BundleTreeHash.hex(SHA256.hash(data: Data($0.utf8))) } ?? "")
                \(ok ? "OK TO UPDATE: yes." : "NOT OKAY TO UPDATE YET. Hold installation.")
                """, dock.appendingPathComponent("WHATS-HERE.txt"))
        }
        let revF = "f20fc53e3b61610784b45bd96254ad61a5aa6dd6", revNov = String(repeating: "9", count: 40)
        let dec2 = RunningBuild(bundleID: staging, revision: "7834c6b99bbf3a0712ac18521a9ea56d7554f56c", builtAt: iso.date(from: "2026-12-03T00:28:42Z"), treeSHA256: String(repeating: "0", count: 64))
        let notes = ["Update offers only the approved build from the loading dock",
                     "A blue Update available pill in the sidebar when one is ready",
                     "Each build is checked against its approved checksum",
                     "Roll Back lists only verified app-and-library backups",
                     "Midnight and Parchment throughout",
                     "Sixth highlight: under Learn more only",
                     "Seventh highlight: under Learn more only"]
        let validDock = base.appendingPathComponent("valid/loading-dock"), heldDock = base.appendingPathComponent("held/loading-dock"), wrongDock = base.appendingPathComponent("wrong/loading-dock")
        try promote(validDock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "staging-install", ok: true, notes: notes)
        try promote(heldDock, revision: revNov, built: "2026-11-26T20:00:00Z", payload: "nov26", ok: false, notes: ["Never shown"])
        try promote(wrongDock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "staging-install", ok: true, notes: ["Never shown"])
        try makeApp(wrongDock.appendingPathComponent("Silkwire Staging.app"), revision: revF, built: "2026-12-04T00:03:25Z", payload: "fix-2")
        let withdrawDock = base.appendingPathComponent("withdraw/loading-dock"), editedDock = base.appendingPathComponent("edited/loading-dock")
        try promote(withdrawDock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "staging-install", ok: true, notes: notes)
        let approvedRecord = try String(contentsOf: withdrawDock.appendingPathComponent("WHATS-HERE.txt"), encoding: .utf8)
        try promote(editedDock, revision: revF, built: "2026-12-04T00:03:25Z", payload: "staging-install", ok: true, notes: notes)
        try write("- Edited after promotion\n", editedDock.appendingPathComponent("RELEASE-NOTES.md"))

        let fake = FakeUpdateDelivery()
        fake.points = [UpdateRollbackPoint(id: "b1", version: "2026.12.02.182442", savedAt: iso.date(from: "2026-12-03T04:10:00Z")!, appAndLibraryVerified: true),
                       UpdateRollbackPoint(id: "app-only", version: "2026.11.26.200000", savedAt: iso.date(from: "2026-11-30T04:10:00Z")!, appAndLibraryVerified: false)]

        // --- Drawing ---
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is UpdateShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func capture(_ view: NSView, _ name: String) -> (text: [String], image: CGImage?) {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return ([], nil) }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return ([], nil) }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return ([], nil) }
            var background = SilkwireTheme.windowNSColor.cgColor
            (view.window?.effectiveAppearance ?? view.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (view.window?.backgroundColor ?? SilkwireTheme.windowNSColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let flat = context.makeImage() else { return ([], nil) }
            if let png = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: flat).perform([request])
            return ((request.results ?? []).compactMap { $0.topCandidates(1).first?.string.replacingOccurrences(of: "’", with: "'") }, flat)
        }
        func count(_ image: CGImage?, _ rgb: ThemeRGB, tolerance: Int = 12) -> Int {
            guard let image, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
            let target = [Int(rgb.red * 255), Int(rgb.green * 255), Int(rgb.blue * 255)]
            let perPixel = image.bitsPerPixel / 8, row = image.bytesPerRow
            var hits = 0
            for y in 0..<image.height { for x in 0..<image.width {
                let p = y * row + x * perPixel
                if abs(Int(bytes[p]) - target[0]) <= tolerance && abs(Int(bytes[p + 1]) - target[1]) <= tolerance && abs(Int(bytes[p + 2]) - target[2]) <= tolerance { hits += 1 }
            } }
            return hits
        }
        func shoot<V: View>(_ view: V, _ name: String, width: CGFloat, appearance: NSAppearance?) -> (text: [String], image: CGImage?) {
            let host = NSHostingView(rootView: AnyView(view.fixedSize(horizontal: false, vertical: true)))
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
            let window = UpdateShotWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            window.contentView = host
            window.orderFront(nil)   // parked off every screen by AgentTestOffscreen
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.2) }
            let fit = host.fittingSize
            window.setContentSize(NSSize(width: width, height: max(80, fit.height)))
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.2) }
            let result = capture(host, name)
            window.orderOut(nil); window.contentView = nil; window.close(); pump(0.1)
            return result
        }
        func has(_ text: [String], _ needle: String) -> Bool { text.contains { $0.localizedCaseInsensitiveContains(needle) } }

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey); NSApplication.shared.appearance = nil }
        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name, palette: ThemePalette)] = [("midnight", .midnight, .darkAqua, .midnight), ("parchment", .parchment, .aqua, .parchment)]
        var taken = 0
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(0.4)
            let t = theme.name

            // Valid newer release, checked from the fixture dock exactly as the app does.
            let valid = UpdateCenter(source: UpdateSource(dock: validDock), delivery: fake, running: { dec2 })
            await valid.windowOpened()
            guard case .available(let validRelease) = valid.windowResult else { throw nativeFailure("fixture dock should hold a valid release") }
            var shot = shoot(UpdateWindowView(center: valid, close: {}, checksOnAppear: false), "\(t)-available", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "Update available") && has(shot.text, "Update & Restart") && has(shot.text, "Learn more") && has(shot.text, "Cancel"), "\(t) available: title, Learn more, Cancel, Update & Restart")
            check(has(shot.text, "2026.12.0") && has(shot.text, "You have"), "\(t) available: date-based versions")
            check(notes.prefix(5).allSatisfy { note in has(shot.text, String(note.prefix(24))) } && !has(shot.text, "Sixth highlight"), "\(t) available: five highlights, not the sixth")
            check(count(shot.image, theme.palette.projectBlue) > 2000, "\(t) available: Update & Restart is the theme's update blue")
            await valid.windowOpened()   // a closed window forgets its answer; opening checks again
            shot = shoot(UpdateWindowView(center: valid, close: {}, learnMore: true, checksOnAppear: false), "\(t)-learn-more", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "Sixth highlight") && has(shot.text, "Seventh highlight") && has(shot.text, "checksum verified"), "\(t) learn more: every highlight and the build facts")
            await valid.windowOpened()
            shot = shoot(UpdateWindowView(center: valid, chooseApp: {}, close: {}, showAdvanced: true, checksOnAppear: false), "\(t)-available-advanced", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "Roll Back") && has(shot.text, "2026.12.02.182442") && !has(shot.text, "2026.11.26.200000") && has(shot.text, "Choose app"), "\(t) advanced: verified backup only, and Choose app…")

            // Jason's screenshot case.
            let held = UpdateCenter(source: UpdateSource(dock: heldDock), delivery: fake, running: { dec2 })
            await held.windowOpened()
            shot = shoot(UpdateWindowView(center: held, close: {}, checksOnAppear: false), "\(t)-up-to-date", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "You're up to date") && !has(shot.text, "Update & Restart") && !has(shot.text, "Never shown") && !has(shot.text, "2026.11.26"), "\(t) held Nov 26 build: “You're up to date”, nothing offered")
            await held.windowOpened()
            shot = shoot(UpdateWindowView(center: held, chooseApp: {}, close: {}, showAdvanced: true, checksOnAppear: false), "\(t)-up-to-date-advanced", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "on hold"), "\(t) held: Advanced names the hold")

            let wrong = UpdateCenter(source: UpdateSource(dock: wrongDock), delivery: fake, running: { dec2 })
            await wrong.windowOpened()
            shot = shoot(UpdateWindowView(center: wrong, close: {}, showAdvanced: true, checksOnAppear: false), "\(t)-could-not-verify", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "Couldn't verify this update") && !has(shot.text, "Never shown"), "\(t) wrong bundle: “Couldn't verify this update”")

            // Fix 1: approval withdrawn after the window opened; Update & Restart explains and calls nothing.
            try write(approvedRecord, withdrawDock.appendingPathComponent("WHATS-HERE.txt"))
            let withdrawFake = FakeUpdateDelivery()
            let withdrawn = UpdateCenter(source: UpdateSource(dock: withdrawDock), delivery: withdrawFake, running: { dec2 })
            await withdrawn.windowOpened()
            try write(approvedRecord.replacingOccurrences(of: "OK TO UPDATE: yes.", with: "NOT OKAY TO UPDATE YET. Hold installation."), withdrawDock.appendingPathComponent("WHATS-HERE.txt"))
            await withdrawn.install()
            shot = shoot(UpdateWindowView(center: withdrawn, close: {}, checksOnAppear: false), "\(t)-no-longer-approved", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "no longer approved") && has(shot.text, "Check Again") && withdrawFake.installed.isEmpty, "\(t) approval withdrawn: explained, Check Again, zero delivery calls")
            // Notes edited after promotion: highlights hidden, the build still offered.
            let edited = UpdateCenter(source: UpdateSource(dock: editedDock), delivery: fake, running: { dec2 })
            await edited.windowOpened()
            shot = shoot(UpdateWindowView(center: edited, close: {}, showAdvanced: true, checksOnAppear: false), "\(t)-notes-mismatch", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "Update available") && has(shot.text, "Update & Restart") && !has(shot.text, "Edited after promotion") && !has(shot.text, String(notes[0].prefix(24))) && has(shot.text, "Highlights hidden"), "\(t) notes mismatch: no highlights, still offered, Advanced says why")

            let failed = UpdateCenter(source: UpdateSource(dock: base.appendingPathComponent("missing/loading-dock")), delivery: fake, running: { dec2 })
            await failed.windowOpened()
            shot = shoot(UpdateWindowView(center: failed, close: {}, checksOnAppear: false), "\(t)-check-failed", width: 460, appearance: appearance); taken += 1
            check(has(shot.text, "Couldn't check for updates") && has(shot.text, "Retry"), "\(t) failed check: Retry")

            // Progress, from fake delivery events (simulated).
            var waiting = UpdateProgressState(simulated: true); waiting.apply(.waiting(task: "Codex: Fix the sidebar"))
            var measured = UpdateProgressState(simulated: true); measured.apply(.step(.checking, fraction: 0.4, detail: "1,324 of 3,310 files · 2.1 of 5.3 GB"))
            var unmeasured = UpdateProgressState(simulated: true); unmeasured.apply(.step(.verifying, fraction: nil, detail: nil))
            for (name, state) in [("progress-waiting", waiting), ("progress-measured", measured), ("progress-unmeasured", unmeasured)] {
                let center = UpdateCenter(source: nil, delivery: fake, running: { dec2 })
                center.preview(result: .available(validRelease), running: dec2, progress: state)
                shot = shoot(UpdateWindowView(center: center, close: {}, checksOnAppear: false), "\(t)-\(name)", width: 460, appearance: appearance); taken += 1
                check(has(shot.text, "SIMULATED") && has(shot.text, "Updating") && shot.text.filter { $0.contains("Updating") }.count == 1, "\(t) \(name): one title, labelled simulated")
                switch name {
                case "progress-waiting": check(has(shot.text, "Waiting for Codex: Fix the sidebar") && !shot.text.contains { $0.contains("%") }, "\(t) waiting names the task, no percentages")
                case "progress-measured": check(has(shot.text, "40%") && has(shot.text, "17%"), "\(t) measured step: step 40% and overall 17%")
                default: check(!shot.text.contains { $0.contains("%") }, "\(t) unmeasured step: no percentages")
                }
            }

            // The sidebar footer pieces.
            let note = UpdateRestartNote.make(UpdateRestartReport(bundleTreeSHA256: "x", version: "2026.12.04.000325", backup: .verified(savedAt: iso.date(from: "2026-12-04T01:00:00Z")!)),
                                              running: RunningBuild(bundleID: staging, revision: revF, builtAt: iso.date(from: "2026-12-04T00:03:25Z"), treeSHA256: "x"))
            let footer = VStack(spacing: 13) {
                UpdateRestartNoteView(note: note) {}
                HStack(spacing: 12) {
                    HStack(spacing: 4) { Image(systemName: "gearshape"); Text("Settings") }.font(.system(size: 11))
                    Spacer()
                    UpdateAvailablePill {}
                    Spacer()
                    HStack(spacing: 4) { Image(systemName: "questionmark.circle"); Text("Help") }.font(.system(size: 11))
                }.foregroundStyle(.secondary)
            }.padding(17).frame(width: 256).background(SilkwireTheme.sidebar).silkwireAppearance()
            shot = shoot(footer, "\(t)-sidebar-footer", width: 256, appearance: appearance); taken += 1
            check(has(shot.text, "Update available") && has(shot.text, "Updated to") && has(shot.text, StagingVersion.name(iso.date(from: "2026-12-04T00:03:25Z")!)) && has(shot.text, "verified"), "\(t) sidebar: pill and restart note (running version, backup verified)")
            check(count(shot.image, theme.palette.projectBlue) > 150, "\(t) sidebar: the pill is blue")
        }
        check(taken == 26 && (try? files.contentsOfDirectory(atPath: shots.path).filter { $0.hasSuffix(".png") }.count) ?? 0 >= 26, "26 pictures written")
        print("UpdateWindowShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
