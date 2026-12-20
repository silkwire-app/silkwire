import Foundation
import AppKit

@MainActor private final class PhotoPrivacyTransport: NativeAgentTransport {
    struct Request: Codable {
        let text: String
        let requestID: String
        let attachments: [Attachment]
        let capabilities: String
    }
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var requests: [Request] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-photo-teammate")
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        requests.append(Request(text: text, requestID: requestID, attachments: attachments, capabilities: capabilities))
        eventHandler?(.delta("Synthetic photo privacy reply"))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fake teammate only") }
}

// One end-to-end regression: the saved About You demo photo is display-only.
// Every outgoing transport field is captured; no provider or live account is used.
@main struct ProviderMarksPhotoTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ yes: Bool, _ label: String) {
            checks += 1
            if !yes { failures += 1 }
            print((yes ? "PASS " : "FAIL ") + label)
        }
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while !condition() {
                guard ContinuousClock.now < deadline else { throw nativeFailure("Photo fixture timed out") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let files = FileManager.default
        let root = SilkwireTemporary.directory.appendingPathComponent("provider-photo-" + UUID().uuidString)
        let library = root.appendingPathComponent("library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        let prior = AgentBriefing.folderOverride
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        defer { AgentBriefing.folderOverride = prior }
        var profile = UserProfile(); profile.preferredName = "Demo Person"; profile.shareIntroduction = true
        try AgentBriefing.save(profile)
        // A real, synthetic PNG, generated without reading any personal picture.
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for y in 0..<8 { for x in 0..<8 {
            rep.setColor(NSColor(calibratedRed: CGFloat(x) / 8, green: CGFloat(y) / 8, blue: 0.7, alpha: 1), atX: x, y: y)
        } }
        let source = root.appendingPathComponent("demo-private-photo.png")
        let sourceBytes = rep.representation(using: .png, properties: [:])!
        try sourceBytes.write(to: source)
        try UserPhoto.save(from: source)
        let savedBytes = try Data(contentsOf: UserPhoto.url)
        check(UserPhoto.load() != nil && !savedBytes.isEmpty, "demo photo is actually set and readable")
        let environment = WorkspaceEnvironment(staging: true, library: library)
        var project = Project(); project.name = "Photo privacy fixture"; project.participants = ["claude"]
        var room = Conversation(); room.projectID = project.id; room.recipient = "claude"; room.focusedAgent = "claude"
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let transport = PhotoPrivacyTransport()
        let store = ConversationStore(directory: library, transportFactory: { _, _ in transport },
            environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }
        check(store.storageError == nil, "synthetic library opens")
        await store.start()
        print("PHOTO fixture startup: " + store.status + "; participants=" + store.roomParticipants.joined(separator: ","))
        try await wait { !store.connecting && store.seats["claude"]?.state == "connected" }
        print("PHOTO fixture connected")
        let marker = "PHOTO-PRIVACY-OUTGOING-MESSAGE"
        store.setDraft(marker, for: store.conversation.id); store.send()
        print("PHOTO fixture send: " + store.status)
        try await wait { !transport.requests.isEmpty && !store.busy }
        check(transport.requests.count == 1, "exactly one outgoing request reaches the fake teammate")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        let wire = try encoder.encode(transport.requests)
        let text = String(decoding: wire, as: UTF8.self)
        check(transport.requests.first?.text.contains(marker) == true, "positive control: outgoing request contains the message")
        check(transport.requests.allSatisfy { $0.attachments.isEmpty }, "photo is not an outgoing attachment")
        check([sourceBytes, savedBytes].allSatisfy { wire.range(of: $0) == nil && !text.contains($0.base64EncodedString()) },
              "neither original nor saved image bytes appear raw or base64 in any outgoing field")
        let unescaped = text
        check([source, UserPhoto.url].allSatisfy { !unescaped.contains($0.path) && !unescaped.contains($0.absoluteString) },
              "neither original nor saved photo path appears in any outgoing field")
        check(try Data(contentsOf: UserPhoto.url) == savedBytes, "local photo remains unchanged after send")
        print("ProviderMarksPhotoTests: \(checks) checks, \(failures) failures (1 regression scenario)")
        if failures > 0 { exit(1) }
    }
}
