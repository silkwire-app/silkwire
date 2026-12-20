import AppKit
import Foundation

// About, licenses, Help and feedback (Jason, Dec 11). A disposable folder only.
// Nothing is sent, and the clipboard holds the build line plus the macOS version.

@MainActor private final class MemoryBoard: NativeTextPasteboard {
    var value = ""
    func clearContents() -> Int { value = ""; return 1 }
    func setString(_ string: String, forType: NSPasteboard.PasteboardType) -> Bool { value = string; return true }
}

@main struct AboutFeedbackTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var count = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            count += 1
            print((value ? "PASS " : "FAIL ") + label)
            if !value { failures += 1 }
        }
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SILKWIRE_SOURCE_CHECKOUT"] ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        let license = try String(contentsOf: root.appendingPathComponent("LICENSE"), encoding: .utf8)
        let notice = try String(contentsOf: root.appendingPathComponent("NOTICE"), encoding: .utf8)
        let font = try String(contentsOf: root.appendingPathComponent("Resources/Assets/Fonts/OFL.txt"), encoding: .utf8)
        let mac = "Version 15.2 (Build 24C101)"
        let roomText = "conversation-sentinel the room said this"
        var info = ["CFBundleShortVersionString": "2026.12.11", "CFBundleVersion": "3", "SilkwireGitRevision": "abc1234deadbeef", "SilkwireSourceDigest": "digest-sentinel", "PrivateNote": roomText]
        let facts = BuildFacts.read(info, channel: "Beta", macOS: mac)
        check(facts.identityLine == "Beta · 2026.12.11 · 3 · abc1234", "the line is channel, version, build and the short commit")
        check(!facts.identityLine.contains(mac), "the macOS version is not on the visible line")
        let board = MemoryBoard()
        check(FeedbackClipboard.write(facts, to: board) == facts.copyText, "Copy Build Info returns the build line")
        check(board.value == "Beta · 2026.12.11 · 3 · abc1234\n" + mac, "Copy Build Info is that line plus the macOS version")
        check(!board.value.contains("digest-sentinel") && !board.value.contains(roomText) && !board.value.contains("PrivateNote"), "Copy Build Info holds only those fields")
        info["SilkwireGitRevision"] = "abc1234"
        check(BuildFacts.read(info, channel: "Staging", macOS: mac).commit == "abc1234", "a commit that is already short is kept")

        let library = SilkwireTemporary.directory
        check(BuildFacts.channel(staging: true, preview: false, remoteTest: false, agentTest: false, bundleID: "app.silkwire.staging") == "Staging", "a Staging build's channel is Staging")
        let stableChannel = BuildFacts.channel(staging: false, preview: false, remoteTest: false, agentTest: false, bundleID: "app.silkwire.native.ready.preview")
        check(stableChannel == "Silkwire", "the stable app's channel is Silkwire")
        // Build 12: Beta is the real Silkwire Beta identity (edition beta, app.silkwire.mac), not a placeholder.
        check(BuildFacts.channel(staging: true, preview: false, remoteTest: false, agentTest: false, bundleID: AppEdition.beta.bundleIdentifier) == "Beta", "Silkwire Beta's bundle ID (app.silkwire.mac) is Beta, though Beta keeps staging on inside")
        check(BuildFacts.channel(staging: true, preview: false, remoteTest: false, agentTest: false, bundleID: AppEdition.beta.updaterTestIdentifier) == "Beta", "Beta's updater-test copy is Beta")
        check(BuildFacts.channel(staging: true, preview: false, remoteTest: false, agentTest: false, bundleID: nil, edition: .beta) == "Beta", "the Beta edition is Beta whatever the bundle ID")
        check(BuildFacts.channel(staging: true, preview: false, remoteTest: false, agentTest: false, bundleID: "app.silkwire.staging", edition: .staging) == "Staging", "the Staging edition is Staging")
        check(BuildFacts.channel(staging: false, preview: false, remoteTest: false, agentTest: false, bundleID: "app.silkwire.native.ready.preview", edition: nil) == "Silkwire", "app.silkwire.native.ready.preview is Silkwire")
        check(BuildFacts.channel(staging: false, preview: false, remoteTest: false, agentTest: false, bundleID: "app.silkwire.beta.placeholder") == "Silkwire", "the old placeholder ID is no longer Beta")
        check(BuildFacts.channel(staging: false, preview: false, remoteTest: false, agentTest: false, bundleID: "app.silkwire.mac.other") == "Silkwire", "an ID that only starts like Beta's is Silkwire")
        let savedEdition = TestEdition.selected
        TestEdition.selected = .beta
        check(BuildFacts.channel(environment: WorkspaceEnvironment(staging: true, library: library), bundleID: nil) == "Beta", "a running Beta (staging environment, edition beta) is Beta")
        TestEdition.selected = .staging
        check(BuildFacts.channel(environment: WorkspaceEnvironment(staging: true, library: library), bundleID: nil) == "Staging", "a running Staging (edition staging) is Staging")
        TestEdition.selected = savedEdition
        check(BuildFacts.channel(staging: false, preview: false, remoteTest: false, agentTest: false, bundleID: "app.silkwire.unknown") == "Silkwire", "any other bundle ID is Silkwire")
        check(BuildFacts.channel(environment: WorkspaceEnvironment(staging: true, library: library), bundleID: nil) == "Staging", "the Staging environment is the Staging channel")
        check(BuildFacts.channel(environment: WorkspaceEnvironment(staging: false, library: library), bundleID: nil) == "Silkwire", "an ordinary environment without the Beta bundle ID is Silkwire")
        let beta = BuildFacts(name: "Silkwire", channel: "Beta", version: "2026.12.11", build: "3", commit: "abc1234", macOS: mac)
        let staging = BuildFacts(name: "Silkwire", channel: "Staging", version: "2026.12.11", build: "3", commit: "abc1234", macOS: mac)
        let stable = BuildFacts(name: "Silkwire", channel: stableChannel, version: "2026.12.11", build: "3", commit: "abc1234", macOS: mac)
        check(beta.preRelease && beta.offersHeaderFeedback, "the beta says it is pre-release and offers the header button")
        check(!staging.preRelease && !staging.offersHeaderFeedback, "Staging does not offer the header button")
        check(!stable.preRelease && !stable.offersHeaderFeedback, "the stable app has no pre-release line and no Beta Feedback button")

        let people = try ReleaseTeam.load(from: root.appendingPathComponent("Resources/About/team.json"))
        check(people.map(\.name) == ["Jason Armstrong", "Eve", "Claude", "Codex", "Grok", "Hedy", "Marie"], "the team file names the founder, then Eve, Claude, Codex, Grok, Hedy and Marie")
        check(people.first?.role == "Founder" && people.dropFirst().allSatisfy { $0.role.isEmpty }, "Jason is Founder and the others have no role line yet")
        check(people.allSatisfy { $0.model.isEmpty }, "every model line is empty")
        let aboutSource = (try? String(contentsOf: root.appendingPathComponent("Sources/Silkwire/AboutSilkwire.swift"), encoding: .utf8)) ?? ""
        check(aboutSource.contains("if !person.model.isEmpty"), "an empty model line is hidden")

        let files = FileManager.default
        let notices = SilkwireTemporary.directory.appendingPathComponent("Notices-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: notices, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: notices) }
        try license.write(to: notices.appendingPathComponent("LICENSE"), atomically: true, encoding: .utf8)
        try notice.write(to: notices.appendingPathComponent("NOTICE"), atomically: true, encoding: .utf8)
        try font.write(to: notices.appendingPathComponent("OFL.txt"), atomically: true, encoding: .utf8)
        let loaded = try BundledNotices.load(directory: notices)
        check(loaded.map(\.text) == [license, notice, font], "the license files match the repo")
        check(BundledNotices.copyrightLine(notice) == "Copyright 2026 RocketShift LLC", "the copyright line is read from NOTICE")
        try files.removeItem(at: notices.appendingPathComponent("OFL.txt"))
        var missing = false
        do { _ = try BundledNotices.load(directory: notices) } catch { missing = true }
        check(missing, "a missing license file fails")
        try "Sparkle license text.\n".write(to: notices.appendingPathComponent("Sparkle-LICENSE"), atomically: true, encoding: .utf8)
        try font.write(to: notices.appendingPathComponent("OFL.txt"), atomically: true, encoding: .utf8)
        let withSparkle = try BundledNotices.load(directory: notices)
        check(withSparkle.last?.title == "Sparkle" && withSparkle.last?.text == "Sparkle license text.\n", "Sparkle's license is included when the file is there")

        let build = (try? String(contentsOf: root.appendingPathComponent("Scripts/build.swift"), encoding: .utf8)) ?? ""
        check(build.contains("The app is missing a required license file") && build.contains("Sparkle-LICENSE") && build.contains("OFL.txt") && build.contains("Nothing built."), "the build copies the license files and fails if one is missing")

        let helpBeta = HelpMenu.rows(staging: false).filter { !$0.divider }.map(\.title)
        let helpStaging = HelpMenu.rows(staging: true).filter { !$0.divider }.map(\.title)
        check(helpBeta == ["Silkwire Help", "Set Up Silkwire…", "Send Feedback…", "Silkwire Website"], "Help keeps the two existing items, then Send Feedback and Silkwire Website")
        check(helpStaging == helpBeta + ["Mark Blank Chat"], "Mark Blank Chat stays on the Staging menu only")
        let app = (try? String(contentsOf: root.appendingPathComponent("Sources/Silkwire/SilkwireApp.swift"), encoding: .utf8)) ?? ""
        check(app.contains("HelpMenuCommands") && app.contains("About Silkwire") && app.contains("RoomHeaderLeading"), "the app uses the About window, the Help commands and the header control")
        check(app.contains("#if SILKWIRE_STAGING") && aboutSource.contains("Mark Blank Chat"), "Mark Blank Chat is still compiled into Staging only")
        check(!aboutSource.contains("conversation.messages") && !aboutSource.contains("URLSession"), "feedback does not read a conversation or send anything itself")
        check(!aboutSource.contains("betaBundleIDPlaceholder") && !aboutSource.contains("app.silkwire.beta.placeholder") && aboutSource.contains("AppEdition.beta.bundleIdentifier"), "Beta comes from the edition's identity, not a placeholder ID")
        check(aboutSource.contains("if !AppEdition.isBeta {") && aboutSource.contains("AppEdition.trustedName"), "Beta hides Mark Blank Chat and keeps its Private workspaces wording")
        check(aboutSource.contains("Copy and Open Feedback Page puts this build line on the clipboard") && !aboutSource.contains(".onAppear(perform: write)"), "the feedback sheet copies only when Copy and Open Feedback Page is clicked")

        var opened: [URL] = []
        let handoff = FeedbackClipboard.write(beta, to: board)
        BuildLinks.open = { opened.append($0) }
        defer { BuildLinks.open = { NSWorkspace.shared.open($0) } }
        check(handoff == beta.copyText && opened.isEmpty, "putting the line on the clipboard does not open a page and does not send")
        BuildLinks.open(BuildLinks.feedback)
        check(opened == [URL(string: "https://silkwire.si/feedback/")!], "the feedback page is the only address opened")
        check(BuildLinks.website.absoluteString == "https://silkwire.si" && BuildLinks.source.absoluteString == "https://github.com/silkwire-app/silkwire", "the About buttons use the site and the source repository")
        check(!board.value.contains(roomText), "the clipboard still has no conversation text")

        print("AboutFeedbackTests: \(count) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
