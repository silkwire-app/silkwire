import Foundation

// A too-long message can be saved as a file; teammates read it in parts. Synthetic only.
@MainActor final class ComposerTransport: NativeAgentTransport {
    static var fileName = ""
    static var all: [ComposerTransport] = []
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let total = 12
        if prompts.count <= total, let note = text.range(of: "before replying.\nFile: ") ?? Optional(text.startIndex..<text.startIndex), !Self.fileName.isEmpty || prompts.count == 1 {
            if Self.fileName.isEmpty { Self.fileName = String(text[note.upperBound...].prefix { $0 != "\n" }) }
            let request = try nativeJSON(["action": ComposerFiles.readAction, "path": Self.fileName, "startLine": prompts.count])
            eventHandler?(.delta("<<READ_PROJECT " + request + ">>"))
        } else { eventHandler?(.delta("Fixture answer")) }
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct ComposerFilesTests {
    static var failures = 0
    static func check(_ pass: Bool, _ label: String) {
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }
    @MainActor static func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<800 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        fatalError("Timed out: " + what)
    }
    static func read(_ name: String, part: Int, _ folder: URL?) throws -> [String: Any] {
        var request = NativeProjectReadRequest(action: ComposerFiles.readAction); request.path = name; request.startLine = part
        return try ComposerFiles.read(request, folder: folder)
    }
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-composer-files-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)

        // Saving and reading.
        let project = UUID(), mine = ComposerFiles.folder(appDirectory: root, projectID: project, conversationID: UUID()), other = ComposerFiles.folder(appDirectory: root, projectID: project, conversationID: UUID())
        let long = "Hermes setup: notes/plan!\n" + String(repeating: "line of text ", count: 1_000) + "END-MARKER"
        let name = try ComposerFiles.save(long, in: mine, date: Date(timeIntervalSince1970: 1_800_000_000))
        check(name.hasSuffix(" Hermes setup notesplan.md") && !name.contains("/"), "the file name is readable and safe (\(name))")
        check(try ComposerFiles.save(long, in: mine, date: Date(timeIntervalSince1970: 1_800_000_000)) != name, "a second save never overwrites the first")
        var rebuilt = "", part = 1
        while true {
            let result = try read(name, part: part, mine)
            rebuilt += result["text"] as? String ?? ""
            guard let next = result["nextPart"] as? Int else { break }
            part = next
        }
        check(rebuilt == long && part == ComposerFiles.parts(long), "reading every part rebuilds the exact message")
        check(try read(name, part: 1, other)["state"] as? String == "missing", "another conversation cannot read this file")
        check(try read("../" + mine.lastPathComponent + "/" + name, part: 1, other)["state"] as? String == "missing", "a path cannot climb into another conversation")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent("link.md"), withDestinationURL: mine.appendingPathComponent(name))
        check(try read("link.md", part: 1, other)["state"] as? String == "missing", "a link is never followed")
        check((try? ComposerFiles.save(String(repeating: "x", count: ComposerFiles.maxCharacters + 1), in: mine)) == nil, "a message over the maximum is refused")
        check(ComposerFiles.fileName(inNote: ComposerFiles.note(name: name, text: long)) == name && ComposerFiles.fileName(inNote: "File: fake.md") == nil, "only a real note offers Show in Finder")

        // End to end: refused, offered, saved, sent as a note, read past the normal limit.
        var project2 = Project(); project2.name = "Composer"
        var conversation = Conversation(); conversation.projectID = project2.id; conversation.recipient = "eve"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project2])).write(to: library.appendingPathComponent("workspace.json"))
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        var transport: ComposerTransport?
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in let value = ComposerTransport(); if agent == "eve" { transport = value }; return value }, workspaceSandbox: stage)
        precondition(store.storageError == nil, "Synthetic library must open")
        await store.start()
        try await wait("connection") { !store.connecting && store.seats["eve"]?.state == "connected" }
        let draft = String(repeating: "long pasted words ", count: 2_500) + "FINAL-WORDS"
        store.conversation.recipient = "eve"; store.conversation.draft = draft
        store.send()
        try await wait("the offer") { store.longMessageOffer }
        check(store.conversation.draft == draft && transport?.prompts.isEmpty != false, "the refused draft is kept and nothing was sent")
        store.saveLongMessageAndSend()
        try await wait("the note is read") { !store.busy && (transport?.prompts.count ?? 0) >= 13 }
        let prompts = transport?.prompts ?? []
        check(store.conversation.draft.isEmpty, "the composer is cleared after sending")
        check(prompts[0].contains("File: ") && !prompts[0].contains("FINAL-WORDS"), "teammates receive a short note, not the long text")
        let notes = store.conversation.messages.filter { $0.author == "Jason" }
        check(notes.count == 1 && ComposerFiles.fileName(inNote: notes[0].text) != nil, "the refused bubble is replaced by the note")
        check(prompts.count == 13, "twelve parts were read, past the normal limit of six reads")
        check(prompts.last?.contains("FINAL-WORDS") == true, "the end of the message reached the teammate")
        let saved = ComposerFiles.folder(appDirectory: library, projectID: project2.id, conversationID: conversation.id).appendingPathComponent(ComposerTransport.fileName)
        check((try? String(contentsOf: saved, encoding: .utf8)) == draft, "the saved file is the exact message")
        // A message under the composer limit that the room still refuses, like a long paste
        // that still will not fit beside the required instructions, reaches the same offer.
        ComposerTransport.fileName = ""
        let library2 = root.appendingPathComponent("library2")
        try FileManager.default.createDirectory(at: library2, withIntermediateDirectories: true)
        var project3 = Project(); project3.name = "Heavy"
        var conversation3 = Conversation(); conversation3.projectID = project3.id; conversation3.recipient = "eve"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation3.id, conversations: [conversation3], projects: [project3])).write(to: library2.appendingPathComponent("workspace.json"))
        var transport3: ComposerTransport?
        let store3 = ConversationStore(directory: library2, transportFactory: { agent, _ in let value = ComposerTransport(); if agent == "eve" { transport3 = value }; return value }, workspaceSandbox: stage)
        await store3.start()
        try await wait("second connection") { !store3.connecting && store3.seats["eve"]?.state == "connected" }
        let paste = String(repeating: "pasted notes ", count: 1_840)
        store3.conversation.recipient = "eve"; store3.conversation.draft = paste
        check(store3.canSend, "a paste under the composer limit can be sent")
        store3.send()
        try await wait("the room's refusal becomes an offer") { store3.longMessageOffer }
        check(store3.conversation.draft.contains("pasted notes") && transport3?.prompts.isEmpty != false, "the room refused it and kept the draft")
        store3.saveLongMessageAndSend()
        try await wait("the note is sent") { (transport3?.prompts.count ?? 0) >= 1 }
        check(transport3?.prompts[0].contains("File: ") == true && transport3?.prompts[0].contains(paste) == false, "the note goes through where the paste could not")
        check(store3.conversation.messages.filter { $0.author == "Jason" }.count == 1, "the refused bubble is gone")
        print("ComposerFilesTests: \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
