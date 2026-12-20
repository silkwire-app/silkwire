import AppKit
import Foundation
import SwiftUI
import Vision

// Room search + replaced notes, drawn in the real views offscreen (run with --offscreen):
// 1. a teammate's reply citing room-search results, each with a link to the original message;
// 2. that link opened: the condensed (archived) part of the room, landed on the cited message;
// 3. Settings › Memory: Proposed replacements (Confirm, Edit, Reject; one with Scope unclear)
//    above the one "Replaced notes" list and its Undo buttons.
// Each picture is read back with on-device OCR. Synthetic library only; no provider is contacted.
// SILKWIRE_ROOM_SEARCH_SHOTS=<folder> keeps the PNGs; otherwise they go to a temporary folder.

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

@MainActor final class QuietShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { identity ?? ProviderIdentity(id: UUID().uuidString, started: false) }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { eventHandler?(.delta("Fixture.")); eventHandler?(.finished(status: "completed", message: nil)) }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct RoomSearchShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func normalized(_ text: String) -> String { String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        func has(_ text: String, _ phrase: String) -> Bool { text.contains(normalized(phrase)) }
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_ROOM_SEARCH_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("room-search-shots-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? FileManager.default.removeItem(at: shots) } }
        func save(_ view: NSView, _ name: String) -> String {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "" }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
            var background = SilkwireTheme.windowNSColor.cgColor
            view.effectiveAppearance.performAsCurrentDrawingAppearance { background = SilkwireTheme.windowNSColor.cgColor }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard let image = context.makeImage() else { return "" }
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return normalized((request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " "))
        }

        // MARK: Synthetic library: a team room the history cap condenses, and a one-on-one.
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("room-search-shots-lib-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = Date().addingTimeInterval(-70 * 86_400)
        func message(_ author: String, _ text: String, days: Double) -> Message {
            var m = Message(author: author, text: text, state: author == "Jason" ? "sent" : "completed"); m.createdAt = base.addingTimeInterval(days * 86_400); return m
        }
        var project = Project(); project.name = "Synthetic Silkwire"; project.participants = ["claude", "codex"]
        let teal = MemoryNote(kind: "decision", text: "In Staging, the dock color is TEAL.", author: "Claude", createdAt: base.addingTimeInterval(0.2 * 86_400))
        let mineNote = MemoryNote(kind: "preference", text: "In Staging, my private dock shortcut is WALRUS-KEY.", author: "Claude", createdAt: base.addingTimeInterval(0.3 * 86_400))
        let releaseNote = MemoryNote(kind: "preference", text: "Release notes are long paragraphs.", author: "Codex", createdAt: base.addingTimeInterval(0.25 * 86_400))
        let launchNote = MemoryNote(kind: "decision", text: "In Staging, the launch screen shows the welcome page first.", author: "Codex", createdAt: base.addingTimeInterval(0.26 * 86_400))
        var team = Conversation(); team.projectID = project.id; team.title = "Team room"; team.recipient = "claude,codex"
        let tealSaid = message("Jason", "Decision for now: the Staging dock color is TEAL.", days: 0.1)
        var messages = [tealSaid, message("Claude", "Noted: TEAL for the Staging dock.", days: 0.11)]
        for i in 0..<80 {
            messages.append(message("Jason", "Synthetic question \(i) about the onboarding copy.", days: 1 + Double(i) * 0.8))
            messages.append(message(i % 2 == 0 ? "Claude" : "Codex", "Synthetic answer \(i): the onboarding copy reads well in plain English.", days: 1.01 + Double(i) * 0.8))
        }
        let amberSaid = message("Jason", "Change of plan: the Staging dock color is AMBER from today. Please update memory.", days: 66)
        messages.append(amberSaid)
        let releaseSaid = message("Jason", "From now on, release notes are short bullet lists.", days: 66.2)
        let launchSaid = message("Jason", "Staging should open on the room list, not the welcome page.", days: 66.3)
        messages.append(contentsOf: [releaseSaid, launchSaid])
        team.messages = messages
        var mine = Conversation(); mine.projectID = project.id; mine.title = "Claude one-on-one"; mine.recipient = "claude"; mine.focusedAgent = "claude"; mine.roomMembers = ["claude"]
        let privateSaid = message("Jason", "Just between us: in Staging my private dock shortcut is now OCTOPUS-KEY.", days: 67)
        mine.messages = [privateSaid]
        var privateNote = mineNote; privateNote.privateRoom = mine.id
        project.memory = [teal, privateNote, releaseNote, launchNote]
        project.library = try ProjectMemory.updatedPages([], notes: project.memory!, roomID: nil, requestID: nil, now: base.addingTimeInterval(0.4 * 86_400))
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, mine], projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in QuietShotsTransport() }, environment: environment, workspaceSandbox: environment)
        store.capRoomHistoryIfIdle()
        guard let archiveID = store.conversation.archiveRoomID else { throw nativeFailure("the team room must be condensed") }
        check(store.savedConversation(archiveID)?.messages.contains { $0.id == tealSaid.id } == true, "the TEAL decision is in the room's condensed part")

        // What a teammate's search and replacements produce (the requests the room would broker).
        guard let snapshot = store.roomHistorySnapshot(team.id) else { throw nativeFailure("snapshot") }
        let result = await RoomHistorySearch.searchInBackground(snapshot, query: "\"dock color\" staging")
        let hits = result["results"] as? [[String: Any]] ?? []
        check(hits.count == 2, "search finds the recent AMBER and the condensed TEAL decisions")
        // Round 2: requests are proposals; Jason confirms two, and two more stay pending for the picture.
        for (old, text, said, room) in [(teal, "In Staging, the dock color is AMBER.", amberSaid, team.id), (privateNote, "In Staging, my private dock shortcut is OCTOPUS-KEY.", privateSaid, mine.id)] {
            let result = try store.proposeMemoryReplacement(.init(noteID: old.id.uuidString, text: text, messageID: said.id.uuidString, appliesTo: nil, kind: nil), roomID: room, actor: "Claude")
            check(store.confirmMemoryProposal(UUID(uuidString: result["proposalId"] as? String ?? "")!, projectID: project.id), "confirmed: " + text)
        }
        _ = try store.proposeMemoryReplacement(.init(noteID: releaseNote.id.uuidString, text: "Release notes are short bullet lists.", messageID: releaseSaid.id.uuidString, appliesTo: nil, kind: nil), roomID: team.id, actor: "Codex")
        _ = try store.proposeMemoryReplacement(.init(noteID: launchNote.id.uuidString, text: "In Staging, the launch screen shows the room list first.", messageID: launchSaid.id.uuidString, appliesTo: nil, kind: nil), roomID: team.id, actor: "Claude")
        let formatter = DateFormatter(); formatter.dateFormat = "MMM d"; formatter.locale = Locale(identifier: "en_US_POSIX")
        let lines = hits.enumerated().map { i, hit -> String in
            let date = (hit["date"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }.map { formatter.string(from: $0) } ?? "?"
            let part = (hit["part"] as? String ?? "").hasPrefix("condensed") ? " (condensed part of this room)" : ""
            return "\(i + 1). [\(hit["author"] as? String ?? "?"), \(date)](\(hit["link"] as? String ?? "")) “\(hit["excerpt"] as? String ?? "")”" + part
        }
        let reply = "I searched this room's whole history for “dock color” Staging:\n\n" + lines.joined(separator: "\n") + "\n\nYour newest decision is AMBER, so I proposed replacing the saved TEAL note with it. It changes only when you confirm it in Settings › Memory."
        var answer = Message(author: "Claude", text: reply, state: "completed"); answer.createdAt = base.addingTimeInterval(66.01 * 86_400)
        store.updateConversation(team.id) { $0.messages.append(answer) }
        check(MessageMarkdown(source: reply).inline("[a](" + RoomMessageLink.url(room: team.id, message: amberSaid.id) + ")").runs.contains { $0.link?.scheme == RoomMessageLink.scheme }, "a room-message link stays clickable in a chat message")
        check(MessageMarkdown(source: "").inline("[a](file:///etc/hosts) [b](x-other://y)").runs.allSatisfy { $0.link == nil }, "other custom links are still stripped")

        // MARK: Drawn screens
        let window = NSWindow(contentRect: offscreenRect(width: 1184, height: 2200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        let roomSize = NSSize(width: 1184, height: 760), settingsSize = NSSize(width: 1184, height: 1500)
        window.appearance = NSAppearance(named: .darkAqua)
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)

        let room = NSHostingView(rootView: ConversationView(store: store, notifications: CompletionNotifications()).frame(width: roomSize.width, height: roomSize.height))
        room.frame = NSRect(origin: .zero, size: roomSize)
        window.contentView?.addSubview(room); spin(8)
        let first = save(room, "1-search-result-in-room")
        check(has(first, "I searched this room's whole history") && has(first, "condensed part of this room") && has(first, "Jason"), "shot 1: the reply lists results with author, date and the condensed part")
        check(has(first, "dock color is AMBER") && has(first, "dock color is TEAL"), "shot 1: excerpts from both parts")

        // The link: open the cited TEAL message (it lives in the condensed part).
        check(store.openMessage(link: URL(string: hits.first { ($0["part"] as? String ?? "").hasPrefix("condensed") }?["link"] as? String ?? "")!, from: team.id), "the condensed result's link opens")
        // Yield the main actor while pumping, so the room's own landing task can run (as in the app).
        for _ in 0..<15 { try await Task.sleep(for: .milliseconds(80)); spin(1) }
        check(store.conversation.id == archiveID, "it opened the room's condensed part")
        let second = save(room, "2-link-opens-original-message")
        check(has(second, "Team room · earlier") && has(second, "viewing an archived room"), "shot 2: the room's condensed (archived) part is on screen, read-only")
        check(has(second, "Decision for now: the Staging dock color is TEAL") && has(second, "Noted: TEAL for the Staging dock"), "shot 2: landed on the cited message, the oldest in the room")
        room.removeFromSuperview(); spin(1)

        SettingsNavigation.shared.show(.memory)
        let settings = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: settingsSize))
        settings.frame = NSRect(origin: .zero, size: settingsSize)
        window.contentView?.addSubview(settings); spin(8)
        let third = save(settings, "3-settings-proposed-and-replaced")
        check(has(third, "Proposed replacements") && has(third, "Teammate's wording") && has(third, "Confirm") && has(third, "Reject") && has(third, "Edit"), "shot 3: Proposed replacements with the teammate's wording and Confirm, Edit, Reject")
        check(has(third, "Release notes are long paragraphs") && has(third, "You said: From now on, release notes are short bullet lists"), "shot 3: the old note and Jason's quoted message")
        check(has(third, "Scope unclear") && has(third, "Pick the scope") && has(third, "Scope: Staging"), "shot 3: an unclear scope asks for a pick; a certain one is shown")
        check(has(third, "Replaced notes") && has(third, "Undo") && has(third, "Open your message"), "shot 3: the Replaced list with Undo and the cited message")
        check(has(third, "Replaced by: In Staging, the dock color is AMBER") && !has(third, "User's decision"), "shot 3: what replaced it, never labeled the user's decision")
        check(has(third, "one-on-one, private"), "shot 3: the private replacement is marked private")
        settings.removeFromSuperview(); spin(1)

        print("Shots: " + shots.path)
        print("RoomSearchShotsTests: \(checks) checks, \(failures) failures")
        store.disconnect()
        if failures > 0 { exit(1) }
    }
}
