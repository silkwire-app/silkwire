import Foundation
import ImageIO
import AppKit
import Darwin

/// Fake built-in teammate that replies at once.
@MainActor private final class ReplyingTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var prompts: [String: [String]] = [:]
    let agent: String
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-limit-" + agent); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.prompts[agent, default: []].append(text)
        Task { @MainActor in
            self.eventHandler?(.delta("Reply from " + self.agent))
            self.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

/// Nov 19 (Jason's Collaboration room): two screenshots that each pass the room's
/// 2 MB per-image check exceeded Grok's 2 MB per-message total. The refusal used to
/// mark Grok disconnected, so Send stayed dark whenever he was selected while the
/// sidebar still showed him green. A refused input must leave Grok connected, say
/// how many images and MB it refused, and let the next text-only message through
/// without a reconnect, while the other teammates reply normally. (image-drop-notice, Dec 16:
/// an over-limit picture is now fitted or left out and named in Grok's own turn instead.)
@main struct GrokImageLimitRoomTests {
    /// Grok's helper, the synthetic one too, always runs under its own sandbox-exec profile,
    /// and macOS refuses a second profile inside a sandboxed process ("sandbox_apply:
    /// Operation not permitted", exit 71). Say so plainly, with the folders, instead of timing out.
    @MainActor static func preflight(_ suite: String, folder: URL) async {
        print(suite + " test folder (must be writable): " + folder.path)
        print("Fixture root (TMPDIR from Scripts/test.swift): " + (ProcessInfo.processInfo.environment["TMPDIR"] ?? "unset"))
        guard NativeSandboxState.isSandboxed else { return }
        let probe = try? await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", "(version 1)(allow default)(deny network*)", "/usr/bin/true"], directory: folder, environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 5, outputLimit: 4096, boundedIO: true)
        guard probe?.exitCode != 0 else { return }
        print("SKIP " + suite + ": this process is inside a command sandbox, and macOS refused the nested sandbox Grok's helper must run in (sandbox-exec exit \(probe?.exitCode ?? -1): \((probe?.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines))). Run it outside the sandbox; it needs write access to the folders above, /private/tmp and this checkout's output/tests.")
        exit(77)
    }
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        await preflight("GrokImageLimitRoomTests", folder: root)
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        let peer = root.appendingPathComponent("peer"), library = root.appendingPathComponent("library")
        for dir in [peer, library] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let helper = peer.appendingPathComponent("grok")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: peer)
        try "good".write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        func grokPrompts() -> [String] {
            ((try? String(contentsOf: peer.appendingPathComponent("prompts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }
        }
        func png(_ bytes: Int, _ name: String) -> Attachment {
            var data = Data([137, 80, 78, 71, 13, 10, 26, 10]); data.append(Data(repeating: 7, count: bytes - data.count))
            return Attachment(name: name, mimeType: "image/png", data: data)
        }

        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
        var project = Project(); project.name = "Synthetic Limit Project"; project.participants = ["claude", "codex", "grok"]
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        room.roomMembers = ["claude", "codex", "grok"]; room.recipient = "team"
        try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if agent == "grok" { return NativeGrokTransport(configuration: config) }
            return ReplyingTeammate(agent)
        }, sqlite: false)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws { guard value else { throw nativeFailure("FAIL " + label) }; checks += 1; print("PASS " + label) }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(20)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        await store.start()
        try await wait("room connects") { !store.connecting && ["claude", "codex", "grok"].allSatisfy { store.seats[$0]?.state == "connected" } }
        try check(store.targets == ["claude", "codex", "grok"], "the whole room is selected")

        // Two 1.2 MB screenshots: each passes the room's per-image check; together they exceed Grok's total.
        store.conversation.draft = "Two screenshots for everyone"
        try store.addAttachment(png(1_258_291, "one.png"))
        try store.addAttachment(png(1_258_291, "two.png"))
        try check(store.canSubmit, "Send is enabled with two 1.2 MB screenshots and Grok selected")
        try check(store.openRoomState.attachmentNote == "2 images · 2.4 MB · over Grok's 2.0 MB limit" && store.openRoomState.attachmentOverLimit, "the composer warns before Send that the images exceed Grok's limit")
        store.send()
        try await wait("round settles") { !store.busy }
        let grokReply = store.conversation.messages.last { $0.author == "Grok" }
        print("INFO Grok reply: \(grokReply?.state ?? "none") | \(grokReply?.detail ?? "")")
        // image-drop-notice: these two can't be decoded, so they can't be shrunk. The first fits
        // Grok's 2 MB alone and goes; the second is left out and named in Grok's own turn.
        try check(grokReply?.state == "completed" && grokReply?.imagesNotDelivered == "Grok didn't get 1 of 2 images (size limit): two.png.", "Grok's reply names the image he didn't get, for the user")
        try check(ConversationStore.attentionWords(grokReply!) == "Grok didn't get every image", "the room keeps Needs attention for the user")
        try check(grokPrompts().count == 1 && grokPrompts()[0].contains("1 of 2 images from \(UserIdentity.prompt) wasn't delivered (size limit): two.png."), "Grok's own turn names the image left out")
        try check(store.seats["grok"]?.state == "connected", "Grok's seat in this room stays connected")
        try check(["claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" }, "the other teammates stay connected")
        try check(store.conversation.messages.filter { ["Claude", "Codex"].contains($0.author) && $0.state == "completed" }.count >= 2, "Claude and Codex still reply to the same message")

        // The next text-only message to Grok goes straight through, with no reconnect.
        store.conversation.recipient = "grok"
        store.conversation.draft = "Text only this time"
        try check(store.canSubmit, "Send is enabled for a text-only message to Grok alone, without reconnecting")
        store.send()
        try await wait("Grok replies to text") { !store.busy && grokPrompts().count == 2 }
        try check(grokPrompts()[1].contains("Text only this time") && !grokPrompts()[1].contains("SILKWIRE DELIVERY NOTICE"), "Grok receives the text-only message, with no image notice")
        // fix-1: a turn that only sends the gap doesn't replay the first message, so nothing names two.png;
        // a full catch-up replays it, with the note for Grok beside it.
        let followUp = grokPrompts()[1], replays = followUp.contains("Two screenshots for everyone")
        print("INFO the text-only follow-up \(replays ? "replays the first message (full catch-up)" : "sends only the gap")")
        try check(replays ? followUp.contains("[Silkwire, for you only: 1 of 2 images from \(UserIdentity.prompt) wasn't delivered to you (size limit): two.png.") : !followUp.contains("two.png"),
                  "the follow-up names two.png only beside a replay of the message it came with")
        try check(store.conversation.messages.last { $0.author == "Grok" }?.state == "completed", "Grok's text-only reply completes")

        // One 1.6 MB screenshot is within both limits.
        store.conversation.draft = "One screenshot"
        try store.addAttachment(png(1_677_722, "single.png"))
        store.send()
        try await wait("Grok replies to one image") { !store.busy && grokPrompts().count == 3 }
        try check(store.conversation.messages.last { $0.author == "Grok" }?.state == "completed" && store.seats["grok"]?.state == "connected", "a single 1.6 MB screenshot reaches Grok")

        // Leave Grok out: the composer's fallback takes only Grok off this message.
        store.conversation.recipient = "team"
        store.conversation.draft = "Two screenshots again"
        try store.addAttachment(png(1_258_291, "three.png"))
        try store.addAttachment(png(1_258_291, "four.png"))
        try check(store.openRoomState.attachmentOverLimit && store.openRoomState.targets.count > 1 && store.openRoomState.targets.contains("grok"), "the Leave Grok out offer's conditions hold with the whole room selected")
        store.toggleRecipient("grok")
        print("INFO targets after Leave Grok out: \(store.targets)")
        try check(store.targets == ["claude", "codex"], "Leave Grok out removes only Grok from this message")
        try check(!store.openRoomState.attachmentOverLimit && store.openRoomState.attachmentNote == "2 images · 2.4 MB", "the over-limit warning clears once Grok is left out")
        try check(store.canSubmit && store.seats["grok"]?.state == "connected", "Send stays ready and Grok stays connected")
        store.conversation.draftAttachments = []; store.conversation.draft = ""

        // Smaller copies for Grok: real pictures (noise compresses badly, the hard case).
        func noisePNG(_ width: Int, _ height: Int, _ name: String) throws -> Attachment {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let raw = context.data else { throw nativeFailure("no bitmap") }
            let pixels = raw.bindMemory(to: UInt8.self, capacity: width * height * 4)
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
            for index in 0..<(width * height * 4) { seed = seed &* 6364136223846793005 &+ 1442695040888963407; pixels[index] = UInt8(truncatingIfNeeded: seed >> 56) }
            let data = NSMutableData()
            guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { throw nativeFailure("no png") }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw nativeFailure("png failed") }
            return Attachment(name: name, mimeType: "image/png", data: data as Data)
        }
        let big = [try noisePNG(820, 600, "shot-a.png"), try noisePNG(820, 600, "shot-b.png")]
        let bigBytes = big.reduce(0) { $0 + $1.byteCount }
        print("INFO originals: \(GrokImageLimit.megabytes(bigBytes))")
        let copies = GrokImageLimit.smallerCopies(big)
        let copyBytes = copies.reduce(0) { $0 + $1.byteCount }
        print("INFO smaller copies: \(GrokImageLimit.megabytes(copyBytes))")
        try check(bigBytes > GrokImageLimit.maxBytes && copyBytes <= GrokImageLimit.maxBytes, "smaller copies of two over-limit pictures fit under Grok's 2 MB")
        try check(copies.count == 2 && copies.allSatisfy { $0.mimeType == "image/jpeg" && $0.name.hasSuffix(".jpg") }, "smaller copies are JPEGs with matching names")
        try check(big.reduce(0, { $0 + $1.byteCount }) == bigBytes, "the originals are untouched")
        let small = [png(500_000, "small.png")]
        try check(GrokImageLimit.smallerCopies(small).first?.byteCount == 500_000, "pictures already under the limit are not re-encoded")

        store.conversation.recipient = "team"
        store.conversation.draft = "Big screenshots, smaller for Grok"
        for item in big { try store.addAttachment(item) }
        try check(store.openRoomState.attachmentOverLimit && store.openRoomState.grokCopiesOffer, "over Grok's limit, the composer offers smaller copies")
        store.prepareGrokCopies()
        try check(store.grokCopyChoice[store.conversation.id] == nil, "choosing smaller copies returns at once; the shrinking runs off the main thread")
        store.prepareGrokCopies()
        try await wait("smaller copies measured") { store.grokCopyChoice[store.conversation.id] != nil }
        let copyNote = store.openRoomState.attachmentNote ?? ""
        print("INFO note after choosing smaller copies: \(copyNote)")
        try check(copyNote.contains("Grok gets smaller copies: ") && !store.openRoomState.attachmentOverLimit && !store.openRoomState.grokCopiesOffer, "the composer shows Grok's measured size before Send and the warning clears")
        let before = grokPrompts().count
        store.send()
        try await wait("Grok replies to smaller copies") { !store.busy && grokPrompts().count == before + 1 }
        let grokLast = store.conversation.messages.last { $0.author == "Grok" }
        try check(grokLast?.state == "completed" && store.seats["grok"]?.state == "connected", "Grok receives the smaller copies and replies")
        let sent = store.conversation.messages.last { $0.author == "Jason" }
        try check(sent?.attachments?.map(\.byteCount) == big.map(\.byteCount), "the saved message keeps the original pictures")
        try check(store.grokCopyChoice[store.conversation.id] == nil, "the choice is used once, for that message only")

        // Stop, then disconnect, while Grok's smaller copies are still being made: nothing reaches Grok.
        final class Gate { var entered = false; var released = false }
        // (Disconnecting one teammate is refused while a reply is running, so closing the room is the other way in.)
        for (label, interrupt) in [("Stop", { store.stop() }), ("closing the room", { store.disconnect() })] as [(String, () -> Void)] {
            let gate = Gate()
            GrokImageLimit.sendTimeCopies = { items in
                gate.entered = true
                while !gate.released { try? await Task.sleep(for: .milliseconds(10)) }
                return GrokImageLimit.smallerCopies(items)
            }
            // Stop may restore the previous draft. Start each interruption case
            // with exactly its own two attachments and its own measured choice.
            store.conversation.recipient = "grok"
            store.conversation.draftAttachments = []
            store.grokCopyChoice[store.conversation.id] = nil
            store.conversation.draft = "Interrupted before Grok's copies are ready (" + label + ")"
            for item in big { try store.addAttachment(item) }
            store.prepareGrokCopies()
            try await wait("smaller copies measured (" + label + ")") { store.grokCopyChoice[store.conversation.id]?.ids == big.map(\.id) && !store.stopping && !store.busy && store.canSend }
            let sentBefore = grokPrompts().count
            store.send()
            try await wait("Grok's copies are being made (" + label + ")") { gate.entered }
            interrupt()
            gate.released = true
            try await wait("the room settles (" + label + ")") { !store.busy }
            try await Task.sleep(for: .milliseconds(300))
            try check(grokPrompts().count == sentBefore, label + " while Grok's smaller copies are being made sends nothing to Grok")
        }
        GrokImageLimit.sendTimeCopies = { await GrokImageLimit.smallerCopiesInBackground($0) }

        try check(GrokImageLimit.refusal(count: 1, bytes: 3 * 1024 * 1024).hasPrefix("Not sent to Grok: 1 image, 3.0 MB"), "refusal text uses the singular for one image")
        store.disconnect()
        // Sizes near the 2 MB limit never round onto it.
        try check(GrokImageLimit.megabytes(2_000_000) == "1.9 MB", "sizes well under the limit keep one decimal")
        try check(GrokImageLimit.megabytes(GrokImageLimit.maxBytes) == "2.0 MB", "the limit itself reads 2.0 MB")
        try check(GrokImageLimit.megabytes(2_110_000) == "2.01 MB", "just over the limit shows two decimals, not 2.0 MB")
        try check(GrokImageLimit.megabytes(2_090_000) == "1.99 MB", "just under the limit shows two decimals, not 2.0 MB")
        try check(GrokImageLimit.megabytes(GrokImageLimit.maxBytes + 1) == "just over 2.0 MB", "a few bytes over reads just over 2.0 MB")
        try check(GrokImageLimit.megabytes(GrokImageLimit.maxBytes - 1) == "just under 2.0 MB", "a few bytes under reads just under 2.0 MB")
        // Remote teammates are told images were attached, never that they were seen.
        try check(RemoteTeammatePolicy.imageNote([]).isEmpty, "no image note without images")
        let note = RemoteTeammatePolicy.imageNote(["a.png", "b.png"])
        try check(note.contains("2 images attached (a.png, b.png)") && note.contains("cannot confirm") && note.contains("say so plainly"), "remote image note names the images and asks for honesty")
        try check(RemoteTeammatePolicy.imageNote(["a.png"]).contains("has 1 image attached"), "remote image note uses the singular")
        print("PASS: \(checks) Grok image-limit room checks")
    }
}
