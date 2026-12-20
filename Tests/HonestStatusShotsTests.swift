import AppKit
import SwiftUI
import Vision

@MainActor private final class ShotTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?; var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { let id = saved ?? ProviderIdentity(id: UUID().uuidString); identity = id; return id }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}; func stopPrevious() async throws {}; func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic") }
}
@main struct HonestStatusShotsTests {
    @MainActor static func main() throws {
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("honest-shots-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let shots = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SILKWIRE_HONEST_SHOTS"] ?? root.appendingPathComponent("shots").path)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        var project = Project(); project.name = "Observatory"; project.participants = ["codex", "claude"]; project.autoPlaceholder = false; project.expanded = true
        var room = Conversation(); room.projectID = project.id; room.title = "Provider reply"; room.roomMembers = ["codex"]; room.focusedAgent = "codex"; room.recipient = "codex"
        let failure = ProviderTurnFailure.parse(["error": ["category": "misalignmentPolicyViolation", "message": "FAKE_SECRET", "guidance": "Please rephrase your request."]], provider: "OpenAI")
        var reply = Message(author: "Codex", text: "I can help outline the observing plan. This is the text Silkwire received before the provider stopped the reply.", state: "failed"); reply.providerFailure = failure; reply.detail = failure.summary; reply.unread = true
        room.messages = [Message(author: ReplyScroll.userAuthor, text: "Help outline a synthetic observing plan.", state: "sent"), reply]; room.unread = true
        var closed = Conversation(); closed.projectID = project.id; closed.title = "Unread · closed room"; closed.roomMembers = ["claude"]; closed.messages = [reply]; closed.unread = true
        var working = Conversation(); working.projectID = project.id; working.title = "Working room"; working.roomMembers = ["claude"]
        var prefs = WorkspacePreferences(); prefs.reduceMotion = true; prefs.completionChime = false
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, closed, working], projects: [project], preferences: prefs); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        AgentBriefing.folderOverride = root.appendingPathComponent("About You"); SetupModel.folderOverride = root.appendingPathComponent("Setup")
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in ShotTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        store.seats["codex"] = Seat(state: "connected", message: "Connected")
        let keys = [ThemeChoice.storageKey, "silo.deck.v1", "room.width.v1"]
        let defaults = keys.map { ($0, SilkwireDefaults.store.object(forKey: $0)) }; defer { for (key, value) in defaults { SilkwireDefaults.store.set(value, forKey: key) } }
        SilkwireDefaults.store.set("", forKey: "silo.deck.v1"); SilkwireDefaults.store.set(720.0, forKey: "room.width.v1")
        var ocr = ""
        for color in [ColorScheme.light, .dark] {
            let name = color == .dark ? "dark" : "light"
            SilkwireDefaults.store.set((color == .dark ? ThemeChoice.midnight : .parchment).rawValue, forKey: ThemeChoice.storageKey)
            let host = NSHostingView(rootView: ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, color))
            host.frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
            let window = NSWindow(contentRect: host.bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false); window.isReleasedWhenClosed = false; window.contentView = host
            window.appearance = NSAppearance(named: color == .dark ? .darkAqua : .aqua); window.orderFront(nil)
            let end = Date().addingTimeInterval(1)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            guard window.frame.maxX < 0, !NSApp.isActive, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw nativeFailure("Offscreen capture refused") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: shots.appendingPathComponent("refusal-unread-" + name + ".png"))
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: bitmap.cgImage!, options: [:]).perform([request])
            let words = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            ocr += name + "\n" + words + "\n"
            guard !words.contains("FAKE_SECRET"), words.contains("declined"), words.contains("Details") else { throw nativeFailure("Refusal screenshot OCR did not verify required safe wording") }
            print("PASS native " + name + " refused reply and unread sidebar screenshot"); window.close()
        }
        try ocr.write(to: shots.appendingPathComponent("ocr.txt"), atomically: true, encoding: .utf8)
    }
}
