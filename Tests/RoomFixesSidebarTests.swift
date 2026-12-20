import AppKit
import SwiftUI
import Vision

// Beta 16, part B: room and panel fixes, items 1–5, 8 and 9. The real window (ConversationView)
// is drawn offscreen with a synthetic library and scripted teammates; every click below is a real
// mouse event posted to that window at a place read off the picture (OCR), and typing goes into
// the real composer field. No provider is contacted, nothing leaves the machine, and no real
// library is opened.
// 1. A click on a teammate's name opens their one-on-one: made on the first click, reopened after.
//    Never sends, never makes a second room, never loses one (an archived one comes back).
// 2. The name and its ••• are separate targets: opening the menu never switches rooms.
// 3. A teammate's ••• holds person actions only ("Teammate settings…", connection controls).
// 4. Every ••• has the same pill: Project, room and teammate.
// 5. A half-typed message stays in its own room.
// 8. Add a teammate: a company already on the team says "Trace is already on your team" and can't
//    be clicked; OpenRouter, which can take another, still can.
// 9. An empty Usage corner says what will appear there.
// SILKWIRE_BETA16_SHOTS=<folder> keeps the pictures (Midnight and Parchment).

@MainActor private final class SidebarFixesTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var sends: [String] = []
    let key: String
    init(agent: String, room: String) { key = room + "/" + agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-" + key)
        identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.sends.append(key + ": " + text)
        eventHandler?(.delta("Synthetic reply."))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check") }
}

private final class SidebarFixesWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// A picture of a view, with its words read and their boxes (points, top-left origin).
private struct Picture {
    let image: NSBitmapImageRep
    let width: CGFloat
    let scale: CGFloat
    let words: [(String, CGRect)]
    init(_ view: NSView, crop: CGFloat? = nil) throws {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw nativeFailure("No picture") }
        view.cacheDisplay(in: view.bounds, to: rep)
        image = rep
        width = view.bounds.width
        let factor = CGFloat(rep.pixelsWide) / max(view.bounds.width, 1)
        scale = factor
        guard let cg = rep.cgImage else { throw nativeFailure("No image") }
        let part = crop.flatMap { cg.cropping(to: CGRect(x: 0, y: 0, width: $0 * factor, height: CGFloat(cg.height))) } ?? cg
        words = try Self.read(part, scale: factor)
    }
    static func read(_ image: CGImage, scale: CGFloat) throws -> [(String, CGRect)] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision2
        request.recognitionLevel = .accurate
        request.usesCPUOnly = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        let width = CGFloat(image.width) / scale, height = CGFloat(image.height) / scale
        return (request.results ?? []).compactMap { result in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            let box = result.boundingBox
            return (text, CGRect(x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width, height: box.height * height))
        }
    }
    /// The first line that is exactly `text` (or starts with it, when `prefix`).
    func box(_ text: String, prefix: Bool = false) -> CGRect? {
        words.first {
            let line = $0.0.trimmingCharacters(in: .whitespaces)
            return prefix ? line.lowercased().hasPrefix(text.lowercased()) : line.compare(text, options: [.caseInsensitive]) == .orderedSame
        }?.1
    }
    func contains(_ text: String) -> Bool { words.contains { $0.0.localizedCaseInsensitiveContains(text) } }
    var lines: String { words.map(\.0).joined(separator: " | ") }
    /// Mean luminance (0–255) of a rectangle given in points.
    func luminance(_ rect: CGRect) -> Double {
        var total = 0.0, count = 0
        for y in Int(rect.minY * scale)..<max(Int(rect.minY * scale) + 1, Int(rect.maxY * scale)) {
            for x in Int(rect.minX * scale)..<max(Int(rect.minX * scale) + 1, Int(rect.maxX * scale)) {
                guard x >= 0, y >= 0, x < image.pixelsWide, y < image.pixelsHigh,
                      let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                total += 255 * (0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent); count += 1
            }
        }
        return count == 0 ? -1 : total / Double(count)
    }
    func png(cropWidth: CGFloat? = nil) -> Data? {
        guard let cg = image.cgImage else { return nil }
        let part = cropWidth.flatMap { cg.cropping(to: CGRect(x: 0, y: 0, width: $0 * scale, height: CGFloat(cg.height))) } ?? cg
        return NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:])
    }
}

@main struct RoomFixesSidebarTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            if ok { print("PASS " + name) } else { failures += 1; print("FAIL: " + name) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        let files = FileManager.default
        guard let configuredTemp = ProcessInfo.processInfo.environment["TMPDIR"] else { throw nativeFailure("Run through Scripts/test.swift") }
        let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: configuredTemp))
        guard temp.path.hasPrefix("/private/tmp/") || temp.path.hasPrefix("/private/var/folders/") else { throw nativeFailure("Synthetic temp folder only") }
        let root = temp.appendingPathComponent("RoomFixes-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_BETA16_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }
        func keep(_ data: Data?, _ name: String) { if let shots, let data { try? data.write(to: shots.appendingPathComponent(name + ".png")) } }

        // MARK: Fixture: Breakroom (the team room, open), Planning, and Codex's one-on-one. Claude
        // is called Trace and has no one-on-one yet.
        var project = Project()
        project.name = "Silkwire"
        project.participants = ["claude", "codex"]
        project.autoPlaceholder = false
        project.expanded = true
        func room(_ title: String, agent: String? = nil, age: Double) -> Conversation {
            var room = Conversation()
            room.title = title; room.projectID = project.id
            room.focusedAgent = agent; room.recipient = agent ?? "team"
            room.roomMembers = agent.map { [$0] } ?? project.participants
            room.messages = [Message(author: "Jason", text: "Notes for \(title).", state: "sent", createdAt: Date(timeIntervalSinceNow: -age - 60)),
                             Message(author: agent == "codex" ? "Codex" : "Claude", text: "Got it.", state: "completed", createdAt: Date(timeIntervalSinceNow: -age))]
            room.updatedAt = Date(timeIntervalSinceNow: -age)
            return room
        }
        let breakroom = room("Breakroom", age: 60), planning = room("Planning", age: 600), codexRoom = room("Codex · one on one", agent: "codex", age: 1200)
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = true; preferences.completionChime = false
        preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: breakroom.id, conversations: [breakroom, planning, codexRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, room in SidebarFixesTransport(agent: agent, room: room) },
                                      environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("Synthetic library failed to load") }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You"); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        SetupModel.folderOverride = root.appendingPathComponent("Setup")
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        try SetupModel.shared.setName("Jason", share: false)
        check(store.renameTeammate("claude", to: "Trace") && names["claude"] == "Trace", "Claude is called Trace in this library")
        let defaultsKeys = ["silo.deck.v1", "room.width.v1", ThemeChoice.storageKey]
        let savedDefaults = defaultsKeys.map { ($0, SilkwireDefaults.store.object(forKey: $0)) }
        defer { for (key, value) in savedDefaults { SilkwireDefaults.store.set(value, forKey: key) } }
        SilkwireDefaults.store.set("", forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(650.0, forKey: "room.width.v1")

        let host = NSHostingView(rootView: AnyView(EmptyView()))
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 930)
        let window = SidebarFixesWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSApp.isActive, window.frame.maxX < 0, window.frame.maxY < 0 else { throw nativeFailure("Window escaped offscreen protection") }

        func pump(_ seconds: TimeInterval = 0.16) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            } while Date() < end
        }
        func wait(_ label: String, seconds: Double = 8, until: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !until() && Date() < end { pump(0.05) }
            if !until() { print("TIMEOUT " + label) }
            pump()
            return until()
        }
        func theme(_ choice: ThemeChoice) {
            SilkwireDefaults.store.set(choice.rawValue, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            let appearance = NSAppearance(named: choice == .parchment ? .aqua : .darkAqua)
            NSApp.appearance = appearance; window.appearance = appearance
            host.rootView = AnyView(ConversationView(store: store, notifications: CompletionNotifications())
                .environment(\.colorScheme, choice == .parchment ? .light : .dark))
            pump(0.5)
        }
        theme(.midnight)
        print("    sidebar width: \(sidebarWidth()) pt")
        store.connect()
        _ = wait("Breakroom connected") { !store.connecting && store.roomSeat("codex", in: breakroom.id)?.state == "connected" }

        func sidebarWidth() -> CGFloat {
            func find(_ view: NSView) -> CGFloat? {
                if let split = view as? NSSplitView, let width = split.arrangedSubviews.first?.frame.width, (200...400).contains(width) { return width }
                return view.subviews.lazy.compactMap { find($0) }.first
            }
            return find(host) ?? 258   // the sidebar's width in this window (as RoomLightsTests)
        }
        func sidebar() throws -> Picture { try Picture(host, crop: sidebarWidth()) }
        func click(x: CGFloat, y: CGFloat, type: (NSEvent.EventType, NSEvent.EventType) = (.leftMouseDown, .leftMouseUp)) {
            let point = host.convert(NSPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y), to: nil)
            for kind in [type.0, type.1] {
                guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                     pressure: kind == type.0 ? 1 : 0) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.45)
        }
        /// Clicks the words `text` in the sidebar (a teammate's name or a room's title).
        func clickName(_ text: String) throws {
            guard let box = try sidebar().box(text) else { check(false, "\(text) is in the sidebar to click"); return }
            click(x: max(80, box.midX), y: box.midY)
        }
        /// The ••• column's centre on the row whose words are `text`.
        func menuPoint(_ text: String, in picture: Picture) -> CGPoint? {
            // Sidebar build (item 5): every row is one line, and its ••• sits inside the row's
            // highlight, which is inset from the card's border: the column's centre is 33 pt in from
            // the sidebar's edge (41 pt from a fixed 258 landed on the pill's left half).
            guard let name = picture.box(text) else { return nil }
            return CGPoint(x: sidebarWidth() - 33, y: name.midY)
        }
        func oneOnOnes(_ agent: String) -> [Conversation] { store.conversations.filter { $0.focusedAgent == agent } }
        func savedDraft(_ id: UUID) -> String? { (store.conversation.id == id ? store.conversation : store.conversations.first { $0.id == id })?.draft }
        func field(_ id: UUID) -> AttachmentTextView? { ComposerFocus.field(for: id, in: window) }
        /// A popover opened by the last click: its words, and the window to close.
        func popoverOpened(after existing: Set<ObjectIdentifier>) throws -> (NSWindow, [String])? {
            pump(0.3)
            for candidate in NSApp.windows where !existing.contains(ObjectIdentifier(candidate)) && candidate.isVisible {
                guard let content = candidate.contentView, content.bounds.width > 100 else { continue }
                content.layoutSubtreeIfNeeded()
                guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { continue }
                content.cacheDisplay(in: content.bounds, to: rep)
                guard let image = rep.cgImage else { continue }
                return (candidate, try Picture.read(image, scale: CGFloat(rep.pixelsWide) / content.bounds.width).map(\.0))
            }
            return nil
        }
        func closePopover(_ popover: NSWindow) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popover.windowNumber,
                                                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) { NSApp.postEvent(event, atStart: false) }
            }
            pump(0.4)
            if popover.isVisible { popover.orderOut(nil); pump(0.2) }
        }
        func menuWords(_ words: [String]) -> String { words.joined(separator: " | ") }
        let roomOnly = ["Rename", "Archive", "Export", "Delete", "Open this chat", "Chat with", "Team settings", "Connection details"]
        /// Sidebar build (item 3): "New chat with <teammate>" is a person action on the teammate's
        /// •••, so it is not the old "Chat with" room item. Every other word is checked as before.
        func roomActions(_ words: [String]) -> Bool {
            roomOnly.contains { item in words.filter { !$0.localizedCaseInsensitiveContains("New chat with") }.contains { $0.localizedCaseInsensitiveContains(item) } }
        }

        // MARK: 4. Every ••• has the same pill (Project row, room row, teammate rows)
        func pillContrast(_ text: String, in picture: Picture) -> Double? {
            guard let point = menuPoint(text, in: picture) else { return nil }
            // Above the dots, inside the 26×22 pill, against the 4 pt gap either side of it.
            let y = point.y - 7
            let inside = picture.luminance(CGRect(x: point.x - 9, y: y - 1, width: 18, height: 2))
            let outside = (picture.luminance(CGRect(x: point.x - 17.5, y: y - 1, width: 2, height: 2)) + picture.luminance(CGRect(x: point.x + 15.5, y: y - 1, width: 2, height: 2))) / 2
            return abs(inside - outside)
        }
        for choice in [ThemeChoice.midnight, .parchment] {
            theme(choice)
            let picture = try sidebar()
            let rows = [("Project", "Silkwire"), ("room", "Planning"), ("teammate with a room", "Codex"), ("teammate without a room", "Trace")]
            var contrasts: [String: Double] = [:]
            for (kind, text) in rows { contrasts[kind] = pillContrast(text, in: picture) ?? -1 }
            print("    \(choice.title) pill contrast: " + rows.map { "\($0.0) \(String(format: "%.1f", contrasts[$0.0]!))" }.joined(separator: ", "))
            let values = rows.map { contrasts[$0.0]! }
            check(values.allSatisfy { $0 >= 2.5 }, "\(choice.title): every ••• has its pill: Project, room and both teammate rows (\(values.map { String(format: "%.1f", $0) }.joined(separator: ", ")))")
            check((values.max() ?? 0) - (values.min() ?? 0) < 3, "\(choice.title): it's the same pill on all four rows")
            keep(picture.png(cropWidth: sidebarWidth()), "sidebar-" + choice.rawValue)
        }
        theme(.midnight)

        // MARK: 9. An empty Usage corner
        let empty = try sidebar()
        // The line wraps in the sidebar, so it's read as two lines.
        check(empty.contains("Usage appears here when you connect") && empty.contains("teammates."),
              "an empty Usage corner says \"Usage appears here when you connect your teammates.\"")
        check(SubscriptionHUD.emptyLine == "Usage appears here when you connect your teammates.", "the empty line's exact words")

        // MARK: 2 and 3. A teammate's •••: never switches rooms, person actions only
        var picture = try sidebar()
        if let point = menuPoint("Codex", in: picture) {
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            click(x: point.x, y: point.y)
            check(store.conversation.id == breakroom.id, "opening Codex's ••• (his one-on-one isn't open) leaves Breakroom open")
            if let (popover, words) = try popoverOpened(after: before) {
                print("    Codex menu: " + menuWords(words))
                check(words.contains { $0.localizedCaseInsensitiveContains("Teammate settings") }, "Codex's ••• offers Teammate settings…")
                check(!roomActions(words),
                      "Codex's ••• holds no room actions (Rename, Archive, Export, Delete) and no other wording (\(menuWords(words)))")
                check(words.contains { $0.localizedCaseInsensitiveContains("New chat with Codex") }, "Codex's ••• offers New chat with Codex (sidebar build, item 3)")
                if let shots, let content = popover.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.cacheDisplay(in: content.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent("teammate-menu-midnight.png"))
                }
                closePopover(popover)
            } else { check(false, "Codex's ••• opens his menu") }
            check(store.conversation.id == breakroom.id, "closing the menu still leaves Breakroom open")
        } else { check(false, "Codex's row is in the sidebar (\(picture.lines))") }
        picture = try sidebar()
        if let point = menuPoint("Trace", in: picture) {
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            let count = store.conversations.count
            click(x: point.x, y: point.y)
            check(store.conversation.id == breakroom.id && store.conversations.count == count && oneOnOnes("claude").isEmpty,
                  "opening Trace's ••• opens no room and makes none")
            if let (popover, words) = try popoverOpened(after: before) {
                print("    Trace menu: " + menuWords(words))
                check(words.contains { $0.localizedCaseInsensitiveContains("Teammate settings") } && !roomActions(words),
                      "Trace's ••• holds person actions only (\(menuWords(words)))")
                closePopover(popover)
            } else { check(false, "Trace's ••• opens his menu") }
        } else { check(false, "Trace's row is in the sidebar (\(picture.lines))") }

        // MARK: 5 and 1. Half-typed in Breakroom, then a click on Trace's name
        guard let breakroomField = field(breakroom.id) else { throw nativeFailure("Breakroom's composer isn't on screen") }
        window.makeFirstResponder(breakroomField)
        let typed = "Half-typed note for the Breakroom"
        breakroomField.insertText(typed)
        let sendsBefore = SidebarFixesTransport.sends.count
        try clickName("Trace")   // at once: the typing hasn't been committed yet
        _ = wait("Trace's one-on-one opens") { store.conversation.focusedAgent == "claude" }
        let trace = oneOnOnes("claude")
        check(trace.count == 1 && store.conversation.id == trace.first?.id, "one click on Trace's name makes his one-on-one and opens it")
        check(store.conversation.messages.isEmpty && SidebarFixesTransport.sends.count == sendsBefore, "the click sent nothing: his new room is empty and no teammate was asked anything")
        check(store.conversations.contains { $0.id == breakroom.id && $0.messages.count == 2 }, "Breakroom is still there with its messages")
        let traceField = field(store.conversation.id)
        check(traceField != nil && traceField?.string == "" && store.conversation.draft.isEmpty,
              "Trace's one-on-one has its own empty composer (\(traceField?.string ?? "no field"))")
        check(savedDraft(breakroom.id) == typed, "the half-typed Breakroom note stays with Breakroom (\(savedDraft(breakroom.id) ?? "nil"))")
        if let traceField {
            window.makeFirstResponder(traceField)
            traceField.insertText("A note for Trace only")
            pump(0.3)
        }
        let traceID = store.conversation.id
        _ = wait("Trace connected") { store.roomSeat("claude", in: traceID)?.state == "connected" }
        // The open one-on-one's own •••: person actions, with Trace's connection control.
        picture = try sidebar()
        keep(picture.png(cropWidth: sidebarWidth()), "sidebar-trace-open-midnight")
        if let point = menuPoint("Trace", in: picture) {
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            click(x: point.x, y: point.y)
            if let (popover, words) = try popoverOpened(after: before) {
                print("    open Trace menu: " + menuWords(words))
                check(words.contains { $0.localizedCaseInsensitiveContains("Teammate settings") } && words.contains { $0.localizedCaseInsensitiveContains("Disconnect Trace") }
                      && !roomActions(words),
                      "in his open one-on-one, Trace's ••• has Teammate settings… and Disconnect Trace, and no room actions")
                closePopover(popover)
            } else { check(false, "the open one-on-one's ••• opens a menu") }
            check(store.conversation.id == traceID, "his ••• left his room open")
        }
        try clickName("Breakroom")
        _ = wait("back in Breakroom") { store.conversation.id == breakroom.id }
        check(store.conversation.id == breakroom.id && field(breakroom.id)?.string == typed,
              "back in Breakroom, the half-typed note is in its composer (\(field(breakroom.id)?.string ?? "no field"))")
        check(savedDraft(traceID) == "A note for Trace only", "Trace's own note stayed in his room (\(savedDraft(traceID) ?? "nil"))")

        // Any open one-on-one: Codex's existing room, opened by his name, then his •••.
        try clickName("Codex")
        _ = wait("Codex's one-on-one") { store.conversation.id == codexRoom.id }
        check(store.conversation.id == codexRoom.id && oneOnOnes("codex").count == 1, "a click on Codex's name opens the one-on-one he already has (no new room)")
        picture = try sidebar()
        if let point = menuPoint("Codex", in: picture) {
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            click(x: point.x, y: point.y)
            if let (popover, words) = try popoverOpened(after: before) {
                print("    open Codex menu: " + menuWords(words))
                check(words.contains { $0.localizedCaseInsensitiveContains("Teammate settings") } && !roomActions(words),
                      "in his open one-on-one, Codex's ••• opens with person actions only")
                closePopover(popover)
            } else { check(false, "in his open one-on-one, Codex's ••• opens a menu") }
            check(store.conversation.id == codexRoom.id, "and his room stays open")
        }

        // Reopened, never a second room: his row now opens the room he has.
        try clickName("Trace")
        _ = wait("Trace reopened") { store.conversation.id == traceID }
        check(store.conversation.id == traceID && oneOnOnes("claude").count == 1, "a second click on Trace reopens the same one-on-one; still one room")
        check(field(traceID)?.string == "A note for Trace only", "and his own note is in his composer")
        try clickName("Breakroom")
        _ = wait("back in Breakroom") { store.conversation.id == breakroom.id }
        // Archived: the name brings the same room back, never a new one.
        check(store.archiveConversation(traceID, archived: true), "Trace's one-on-one is archived (setup for the next check)")
        pump(0.4)
        try clickName("Trace")
        _ = wait("Trace's archived room back") { store.conversation.id == traceID }
        let after = oneOnOnes("claude")
        check(store.conversation.id == traceID && after.count == 1 && after.first?.archived == false,
              "with his one-on-one archived, a click on his name brings that same room back (\(after.count) room)")
        check(SidebarFixesTransport.sends.count == sendsBefore, "none of these clicks sent a message")
        check(store.conversations.count == 4, "four rooms in all: nothing lost, nothing doubled (\(store.conversations.count))")
        try clickName("Breakroom")
        _ = wait("back in Breakroom") { store.conversation.id == breakroom.id }
        check(field(breakroom.id)?.string == typed && savedDraft(breakroom.id) == typed, "Breakroom's half-typed note survived all of it")

        // Shots: the sidebar with Trace's one-on-one, both themes.
        for choice in [ThemeChoice.midnight, .parchment] {
            theme(choice)
            keep(try sidebar().png(cropWidth: sidebarWidth()), "sidebar-after-" + choice.rawValue)
        }
        theme(.midnight)

        // The wording, from the source: one "Teammate settings…", no other names for it.
        let source = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        check(!source.contains("\"Connection details…\"") && !source.contains("\"Open this chat\"") && !source.contains("Button(\"Team settings…\")"),
              "the sidebar menus say Teammate settings… only (no Connection details…, Open this chat, Team settings…)")
        check(source.contains("roomActions: { AnyView(conversationActions(room)) }"), "a one-on-one's room actions are on its row's right-click")

        // MARK: 8. Add a teammate: already on the team
        let states: [SetupProvider: ProviderSetupState] = [
            .claude: .ready([ProviderSeat(agent: "claude", name: "Trace")]),
            .chatGPT: .notFound,
            .grok: .added([ProviderSeat(agent: "grok", name: "Ace")]),
            .openRouter: .ready([ProviderSeat(agent: "openrouter-marie", name: "Marie")])
        ]
        let taken = TeammatePickerRules.onTeam(states)
        check(taken == [.claude: "Trace", .grok: "Ace"], "on the team and full: Claude (as Trace) and Grok (as Ace); OpenRouter can always add another (\(taken))")
        check(TeammatePickerRules.alreadyOnTeam("Trace") == "Trace is already on your team", "the words use the chosen name")
        final class Picked { var value: Set<SetupProvider> = [] }
        let picked = Picked()
        for choice in [ThemeChoice.midnight, .parchment] {
            theme(choice)
            let pickerHost = NSHostingView(rootView: AnyView(TeammatePicker(states: states, selection: Binding(get: { picked.value }, set: { picked.value = $0 }), single: true, onTeam: taken)
                .padding(24).frame(width: 668).background(SettingsInk.page)))
            pickerHost.frame = CGRect(x: 0, y: 0, width: 668, height: 420)
            let pickerWindow = SidebarFixesWindow(contentRect: pickerHost.bounds, styleMask: [.titled], backing: .buffered, defer: false)
            pickerWindow.isReleasedWhenClosed = false
            pickerWindow.appearance = NSAppearance(named: choice == .parchment ? .aqua : .darkAqua)
            pickerWindow.contentView = pickerHost
            pickerWindow.orderFront(nil)
            pump(0.5)
            let card = try Picture(pickerHost)
            keep(card.png(), "add-teammate-" + choice.rawValue)
            check(card.contains("Trace is already on your team") && card.contains("Ace is already on your team"),
                  "\(choice.title): Claude's card says \"Trace is already on your team\", Grok's \"Ace is already on your team\" (\(card.lines))")
            check(!card.contains("Marie is already"), "\(choice.title): OpenRouter's card doesn't: another can be added")
            if choice == .midnight {
                func clickCard(_ title: String) {
                    guard let box = card.box(title) else { check(false, "the \(title) card is drawn"); return }
                    let point = pickerHost.convert(NSPoint(x: box.midX, y: pickerHost.isFlipped ? box.midY : pickerHost.bounds.height - box.midY), to: nil)
                    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: pickerWindow.windowNumber,
                                                          context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0) { NSApp.postEvent(event, atStart: false) }
                    }
                    pump(0.4)
                }
                clickCard("Claude")
                check(picked.value.isEmpty, "a click on Claude's card (Trace is already on the team) picks nothing")
                clickCard("Grok")
                check(picked.value.isEmpty, "a click on Grok's card (Ace) picks nothing")
                clickCard("OpenRouter")
                check(picked.value == [.openRouter], "a click on OpenRouter's card still picks it: another teammate can be added")
                clickCard("ChatGPT")
                check(picked.value == [.chatGPT], "ChatGPT, not on the team yet, can be picked")
            }
            pickerWindow.orderOut(nil); pickerWindow.contentView = nil; pickerWindow.close()
            pump(0.2)
        }
        let addPage = try String(contentsOfFile: "Sources/Silkwire/AddTeammatePage.swift", encoding: .utf8)
        check(addPage.contains("onTeam: taken"), "Settings › Add a teammate passes who's already on the team to the picker")
        let onboarding = try String(contentsOfFile: "Sources/Silkwire/Onboarding.swift", encoding: .utf8)
        check(!onboarding.contains("onTeam:"), "setup's picker is unchanged (it passes nobody as already on the team)")

        print("RoomFixesSidebarTests: \(checks) checks, \(failures) failures")
        if failures > 0 { print("SUITE FAIL: RoomFixesSidebarTests"); exit(1) }
        print("SUITE PASS: RoomFixesSidebarTests")
    }
}
