import AppKit
import SwiftUI
import Foundation

// Beta 16 polish: focused checks for each app change, and a real-dispatch test of "typing goes
// where you're looking" (item 2). Two rooms side by side in one offscreen window; clicks and keys
// go on the app's own event queue and reach the app through its normal dispatch (key monitors,
// the responder chain), as hardware input does. Synthetic rooms and a fixture transport only:
// Jason's library is never opened and nothing reaches a provider.

@MainActor private final class PolishTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var sent: [String] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-beta16-polish-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Self.sent.append(text) }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

@main struct Beta16PolishTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let source = ProcessInfo.processInfo.environment["SILKWIRE_SOURCE_CHECKOUT"] ?? FileManager.default.currentDirectoryPath
        func read(_ file: String) -> String { (try? String(contentsOfFile: source + "/Sources/Silkwire/" + file, encoding: .utf8)) ?? "" }

        // MARK: 1. The welcome card's words
        check(SetupCopy.welcomeTitle == "You and your agents.\nOne room. Or many.", "1: title, exactly")
        check(SetupCopy.welcomeBody == "Bring your super intelligent agents together from different apps. Talk one on one, or let them collaborate.", "1: body, exactly")
        check(SetupCopy.welcomeProviders == "ChatGPT, Claude, Grok, and more.", "1: the providers line, exactly")
        check(SetupCopy.welcomeRoomsTitle == "Work in multiple rooms at once." && SetupCopy.welcomeRoomsBody == "Plan a product launch with one agent while three others build your website in another room.", "1: the rooms lines, exactly")
        let onboarding = read("Onboarding.swift")
        check(onboarding.contains("\"Sign in with accounts you already have\"") && onboarding.contains("\"A few minutes to set up\"") && onboarding.contains("Created by Jason Armstrong · Open source"),
              "1: the two sign-in lines and the footer stay")
        if let start = onboarding.range(of: "private var welcome: some View {"), let end = onboarding.range(of: "private func promise(", range: start.upperBound..<onboarding.endIndex) {
            let welcome = String(onboarding[start.lowerBound..<end.lowerBound])
            check(!welcome.contains("minimumScaleFactor") && !welcome.contains("ScrollView"), "1: no text shrinking and no scroll view of its own (the fit is measured in Beta16PolishShotsTests)")
        } else { check(false, "1: the welcome view's source was found") }

        // MARK: 11. Who is "chosen" under the web
        check(SetupCopy.caption(teammates: ["claude", "codex"], folder: nil, connected: []) == "You, with Claude and ChatGPT chosen. You can add more teammates later.", "11: no one connected: both chosen")
        check(SetupCopy.caption(teammates: ["claude", "codex"], folder: nil, connected: ["codex"]) == "You and ChatGPT, with Claude chosen. You can add more teammates later.", "11: one connected joins you; the other is chosen")
        check(SetupCopy.caption(teammates: ["claude", "codex"], folder: nil, connected: ["claude", "codex"]) == "You, Claude and ChatGPT. You can add more teammates later.", "11: everyone connected: no one is 'chosen'")
        check(SetupCopy.caption(teammates: ["claude"], folder: "Projects", connected: ["claude"]) == "You and Claude. You can add more teammates later. Projects folder: Projects.", "11: the folder line is unchanged")
        check(SetupCopy.caption(teammates: [], folder: nil, connected: []).isEmpty, "11: nobody picked: no caption")
        check(onboarding.contains("note(\"OpenClaw agents can be added from Teammates after setup.\").padding(.bottom, 12)"), "11: the OpenClaw line has room below it (measured in Beta16PolishShotsTests)")

        // MARK: 3. The setting's name, and on for new libraries only
        let settings = read("MemorySettings.swift")
        check(WorkspacePreferences.multipleRoomsTitle == "Allow multiple rooms to work simultaneously" && settings.contains("SettingsToggleRow(WorkspacePreferences.multipleRoomsTitle,"), "3: Settings shows the new name")
        let allSources = (try? FileManager.default.contentsOfDirectory(atPath: source + "/Sources/Silkwire").filter { $0.hasSuffix(".swift") }.map(read).joined()) ?? ""
        check(!allSources.contains("\"Two rooms side by side, both live\""), "3: the old name is gone from the app")
        check(WorkspacePreferences().backgroundRoom, "3: a new library's preferences start on")
        func decoded(_ json: String) -> WorkspacePreferences? { try? JSONDecoder().decode(WorkspacePreferences.self, from: Data(json.utf8)) }
        check(decoded("{}")?.backgroundRoom == false, "3: a saved library from before the setting keeps it off")
        check(decoded("{\"backgroundRoom\":false}")?.backgroundRoom == false && decoded("{\"backgroundRoom\":true}")?.backgroundRoom == true, "3: a saved choice is kept, off or on")
        if let again = try? JSONDecoder().decode(WorkspacePreferences.self, from: JSONEncoder().encode(WorkspacePreferences())) { check(again.backgroundRoom, "3: a new library saves its on and reads it back on") }
        var oldProject = Project(); oldProject.name = "Old"; oldProject.participants = ["claude"]
        var oldRoom = Conversation(); oldRoom.projectID = oldProject.id
        var legacy = ConversationWorkspace(activeID: oldRoom.id, conversations: [oldRoom], projects: [oldProject])
        legacy.version = 1
        if var object = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy))) as? [String: Any] {
            object.removeValue(forKey: "preferences")
            let data = try JSONSerialization.data(withJSONObject: object)
            check((try? JSONDecoder().decode(ConversationWorkspace.self, from: data))?.preferences.backgroundRoom == false, "3: a version-1 library (no preferences) stays off")
        }
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("Beta16Polish-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        do {
            let newLibrary = root.appendingPathComponent("New"), oldLibrary = root.appendingPathComponent("Old")
            for folder in [newLibrary, oldLibrary] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
            let newEnv = WorkspaceEnvironment(staging: true, library: newLibrary)
            let created = ConversationStore(directory: newLibrary, transportFactory: { _, _ in PolishTransport() }, environment: newEnv, workspaceSandbox: newEnv, sqlite: false)
            check(created.storageError == nil && created.preferences.backgroundRoom && created.livePanes, "3: a brand-new library opens with multiple rooms on")
            created.shutdown()
            var kept = WorkspacePreferences(); kept.backgroundRoom = false
            var project = Project(); project.name = "Kept"; project.participants = ["claude"]; project.autoPlaceholder = false
            var room = Conversation(); room.projectID = project.id; room.title = "Kept"
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: kept)
            workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: oldLibrary.appendingPathComponent("workspace.json"))
            let oldEnv = WorkspaceEnvironment(staging: true, library: oldLibrary)
            let existing = ConversationStore(directory: oldLibrary, transportFactory: { _, _ in PolishTransport() }, environment: oldEnv, workspaceSandbox: oldEnv, sqlite: false)
            check(existing.storageError == nil && !existing.preferences.backgroundRoom && !existing.livePanes, "3: an existing library that chose off stays off")
            existing.shutdown()
        }

        // MARK: 4. "Replying…", never "0 replies"
        check(RoomHeaderRounds.label(replies: 0, streaming: true) == "Replying…" && RoomHeaderRounds.label(replies: 2, streaming: true) == "Replying…", "4: Replying… while replies stream")
        check(RoomHeaderRounds.label(replies: 0, streaming: false) == nil, "4: never “0 replies”")
        check(RoomHeaderRounds.label(replies: 1, streaming: false) == "1 reply" && RoomHeaderRounds.label(replies: 3, streaming: false) == "3 replies", "4: a count once there is one and nothing streams")
        check(!read("SilkwireApp.swift").contains("Text(\"\\(rounds.replies) \\(rounds.replies == 1"), "4: the header no longer prints the raw count")

        // MARK: 5. Your own words get more contrast than the teammates'
        for palette in [ThemePalette.midnight, .parchment, .phosphor] {
            let yours = ThemeRGB.contrast(palette.userInk, palette.jasonBubble)
            let theirs = ThemeRGB.contrast(palette.bodyInk, palette.agentBubble)
            check(yours > theirs + 0.3, "5: \(palette.name): your messages \(String(format: "%.2f", yours)):1 vs teammates' \(String(format: "%.2f", theirs)):1")
        }
        check(read("SilkwireApp.swift").contains("Text(message.text).foregroundStyle(SilkwireTheme.userInk)"), "5: your message text is drawn in the user ink")

        // MARK: 6. One plain line on each rail button
        let alexandria = read("AlexandriaView.swift")
        let rail: [(String, String)] = [("Alexandria", RailHelp.alexandria), ("Future", RailHelp.future), ("Forge", RailHelp.forge), ("Ariadne", RailHelp.ariadne), ("Folio", RailHelp.folio)]
        for (name, line) in rail {
            check(line.hasPrefix(name + ": ") && !line.contains("\n") && line.count <= 60, "6: \(name): “\(line)”")
        }
        check(["alexandria", "future", "forge", "ariadne", "folio"].allSatisfy { alexandria.contains(".help(RailHelp.\($0))") }, "6: each rail button shows its line on hover")

        // MARK: 7. A little more space between paragraphs and bullets; the text is unchanged
        func height(_ text: AttributedString, width: CGFloat = 420) -> CGFloat {
            let view = NSHostingView(rootView: Text(text).font(SilkwireReadingType.body(15)).lineSpacing(4).frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true))
            return view.fittingSize.height
        }
        let body: CGFloat = 14.5
        let oldParagraphs = AttributedString("First paragraph.\n\nSecond paragraph.")
        let newParagraphs = AttributedString("First paragraph.") + MessageMarkdown.paragraphBreak(bodySize: body) + AttributedString("Second paragraph.")
        let paragraphGain = height(newParagraphs) - height(oldParagraphs)
        check(String(newParagraphs.characters) == String(oldParagraphs.characters), "7: paragraphs: the same characters (selection and Copy unchanged)")
        check(paragraphGain >= 3 && paragraphGain <= 12, "7: paragraphs: \(String(format: "%.1f", paragraphGain)) pt more space between them")
        let oldBullets = AttributedString("Intro.\n\n• one\n• two\n• three")
        let newBullets = AttributedString("Intro.") + MessageMarkdown.paragraphBreak(bodySize: body) + ["one", "two", "three"].map { AttributedString("•") + MessageMarkdown.markerSpace(bodySize: body) + AttributedString($0) }.reduce(AttributedString()) { $0.characters.isEmpty ? $1 : $0 + AttributedString("\n") + $1 }
        let bulletGain = height(newBullets) - height(oldBullets)
        check(String(newBullets.characters) == String(oldBullets.characters), "7: bullets: the same characters (selection and Copy unchanged)")
        check(bulletGain >= 8 && bulletGain <= 30, "7: a paragraph and three bullets: \(String(format: "%.1f", bulletGain)) pt more space across four gaps")
        check(String(MessageMarkdown.markerSpace(bodySize: body).characters) == " ", "7: each marker is followed by one ordinary space")

        // MARK: 8. Phosphor's own Ari, made from Midnight's
        let phosphor = AriWalkModel(finish: .phosphor), midnight = AriWalkModel(finish: .midnight)
        let violet = ["#7a62c8", "#8d6bff", "#352c5e", "#352b66", "#d5cdff"]
        let phosphorHex = (phosphor.legStops + phosphor.ballStops + AriWalkModel.phosphorRim).map { $0.hex.lowercased() }
        check(!phosphorHex.contains { violet.contains($0) }, "8: no Midnight violet left in Phosphor's Ari")
        check(phosphorHex.contains("#55ee86") && phosphorHex.contains("#abffbf"), "8: Phosphor's greens (tint #55ee86, focus #abffbf) light her")
        check(phosphor.legStops.count == midnight.legStops.count && phosphor.ballStops.count == midnight.ballStops.count && zip(phosphor.legStops, midnight.legStops).allSatisfy { $0.location == $1.location },
              "8: the same shape and lighting as Midnight's Ari (stop for stop)")
        check(phosphor.rimAlpha == midnight.rimAlpha && phosphor.opacity("legL1") == 1 && AriWalkModel.Finish.phosphor.midnightLit, "8: Midnight's lighting")
        check(AriWalkModel.sidebarFinish(isDark: true, phosphor: true) == .phosphor && AriWalkModel.sidebarFinish(isDark: true) == .midnight && AriWalkModel.sidebarFinish(isDark: false, phosphor: true) == .graphite,
              "8: only Phosphor changes; Midnight and Parchment keep their Ari")

        // MARK: 9. The running app's own version and build number
        check(SettingsBuildLine.text(name: "Silkwire Beta", info: ["CFBundleShortVersionString": "2026.12.17", "CFBundleVersion": "16", "SilkwireGitRevision": "d360e4a2cceac21d"]) == "Silkwire Beta · Version 2026.12.17 (16)",
              "9: version and build from the app's Info.plist, never the code revision")
        check(SettingsBuildLine.text(name: "Silkwire", info: [:]) == "Silkwire" && SettingsBuildLine.text(name: "Silkwire", info: ["CFBundleVersion": "16"]) == "Silkwire · Build 16", "9: what's missing is left out, never made up")
        check(!settings.contains("· build \\(revision") && settings.contains("Bundle.main.infoDictionary"), "9: the footer reads the running bundle, not LaunchGuard's revision")

        // MARK: 2. Which keys are moved
        func keyEvent(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }
        check(TypeToRoom.types(keyEvent("h", 4)) && TypeToRoom.types(keyEvent("H", 4, .shift)) && TypeToRoom.types(keyEvent(" ", 49)) && TypeToRoom.types(keyEvent("é", 14, .option)), "2: letters, capitals, space and Option characters move")
        check(!TypeToRoom.types(keyEvent("c", 8, .command)) && !TypeToRoom.types(keyEvent("a", 0, .command)) && !TypeToRoom.types(keyEvent("a", 0, .control)), "2: Command and Control shortcuts (Copy, Select All) are never moved")
        let arrow = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        check(!TypeToRoom.types(keyEvent(arrow, 125, [.function, .numericPad])) && !TypeToRoom.types(keyEvent("\t", 48)) && !TypeToRoom.types(keyEvent("\r", 36)) && !TypeToRoom.types(keyEvent("\u{1b}", 53)) && !TypeToRoom.types(keyEvent("\u{7f}", 51)),
              "2: arrows, Tab, Return, Esc and Delete are never moved")
        let editor = NSTextView(); editor.isEditable = true
        let reader = NSTextView(); reader.isEditable = false
        check(TypeToRoom.typingElsewhere(editor) && !TypeToRoom.typingElsewhere(reader) && !TypeToRoom.typingElsewhere(nil), "2: an editable field elsewhere keeps its typing; read-only text doesn't")
        let probe = TypeToRoom.Probe(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        check(probe.hitTest(NSPoint(x: 50, y: 50)) == nil && !probe.acceptsFirstResponder, "2: the probe never takes a click or the keyboard")

        // MARK: 2. Two rooms side by side, real clicks and keys
        // The real-window part of item 2 moved to TypingFocusTests in the sidebar build: the rule
        // changed (a plain click now moves the cursor at once; see TypeToRoom).

        print("Beta16PolishTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
