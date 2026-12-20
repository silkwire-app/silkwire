import AppKit
import SwiftUI
import Vision

// Pictures of New Room, Participants and Marie's menu, from a disposable library.
// Nothing here opens Jason's app or his library. Windows stay off screen.

private final class RoomsShotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor private final class RoomsShotTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-shot")
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic shot, no account read.") }
}

@main struct RoomsForEveryoneShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = SilkwireTemporary.directory.appendingPathComponent("RoomsShots-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        var count = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            count += 1
            print((value ? "PASS " : "FAIL ") + label)
            if !value { failures += 1 }
        }
        let priorBrief = AgentBriefing.folderOverride, priorSetup = SetupModel.folderOverride
        let priorCatalog = RemoteOpenClawCatalog.records
        AgentBriefing.folderOverride = base.appendingPathComponent("About")
        SetupModel.folderOverride = base.appendingPathComponent("Setup")
        defer {
            AgentBriefing.folderOverride = priorBrief
            SetupModel.folderOverride = priorSetup
            RemoteOpenClawCatalog.records = priorCatalog
            OpenRouterSeats.activate(nil)
        }
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.3", user: "synthetic", localPort: 28792, privateKeyPath: "/private/synthetic/key", knownHostsPath: "/private/synthetic/hosts")
        RemoteOpenClawCatalog.records = [hedy]
        let root = base.appendingPathComponent("library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in RoomsShotTransport() }, environment: environment, workspaceSandbox: environment, sqlite: false)
        RemoteOpenClawCatalog.records = [hedy]
        let marie = OpenRouterSeat(name: "Marie", job: "Research", model: "moonshotai/kimi-k2.5")
        try store.saveOpenRouterSeat(marie, createRoom: false)
        var project = Project()
        project.name = "Build 6"
        project.autoPlaceholder = nil
        project.participants = ["eve", "claude", "codex"]
        check(store.createProject(project, conversationTitle: "Collaboration", reconnect: false), "disposable project opens")
        store.conversation.remoteParticipants = [hedy.agent]
        store.conversation.roomMembers = ["eve", "claude", "codex", hedy.agent]
        check(store.save(), "Hedy is in the open room and not on the saved team")
        let shots = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SILKWIRE_ROOMS_SHOTS"] ?? (files.currentDirectoryPath + "/output/rooms-for-everyone-shots"), isDirectory: true)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)

        let light = NSAppearance(named: .aqua)
        NSApp.appearance = light
        func pump(_ seconds: TimeInterval = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        func capture(_ view: some View, name: String, size: NSSize) -> CGImage? {
            let host = NSHostingView(rootView: AnyView(view.preferredColorScheme(.light).background(Color.white).frame(width: size.width, height: size.height)))
            host.appearance = light
            host.frame = NSRect(origin: .zero, size: size)
            let window = RoomsShotWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = light
            window.backgroundColor = .white
            window.contentView = host
            window.orderFront(nil)
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump() }
            host.display()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return nil }
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? png.write(to: shots.appendingPathComponent(name + ".png"))
            }
            window.orderOut(nil)
            return image
        }
        func words(_ image: CGImage) -> String {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }

        let saved = store.projects.first { $0.id == store.conversation.projectID }!
        let newRoom = capture(NewRoomSheet(store: store, projectID: saved.id), name: "new-room", size: NSSize(width: 480, height: 520))
        let participants = capture(ProjectEditor(project: saved, isNew: false, store: store), name: "participants", size: NSSize(width: 640, height: 860))

        let newRoomText = newRoom.map(words) ?? ""
        let participantsText = participants.map(words) ?? ""
        check(newRoomText.contains("New Room") && newRoomText.contains("Marie") && newRoomText.contains("Hedy"), "New Room picture lists Marie and Hedy (\(newRoomText.replacingOccurrences(of: "\n", with: " | ")))")
        check(participantsText.contains("Participants") && participantsText.contains("Marie") && participantsText.contains("Hedy"), "Participants picture lists Marie and Hedy (\(participantsText.replacingOccurrences(of: "\n", with: " | ")))")
        // Beta 16: her one-on-one opens from a click on her name in the sidebar (no "Chat with … one on
        // one" in her ••• any more, which holds person actions only); RoomFixesSidebarTests clicks it.
        let appFile = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        check(appFile.contains("openRoom: { openOneOnOneFromSidebar(agent, project: project) }"), "her name in the sidebar opens her one-on-one")
        print("RoomsForEveryoneShotsTests: \(count) checks, \(failures) failures")
        print("Pictures: " + shots.path)
        if failures > 0 { exit(1) }
    }
}
