import AppKit
import CryptoKit
import Darwin
import Foundation
import SwiftUI

// openrouter-images-1 (To Do #74): pictures reach OpenRouter teammates whose model takes them,
// inline in the request as standard image parts (base64 PNG data URLs), with no outside hosting.
// Whether a model takes pictures is read from OpenRouter's models list, never from its name.
//
// A fake OpenRouter (in-process URLProtocol: the sealed sandbox has no network) answers both the
// models list and chat. The other teammates are synthetic transports. Dummy keys only; no real key,
// no Keychain, no live library. The library is the 0c8efa2 fixture (Marie on moonshotai/kimi-k2.5,
// her one-on-one, a shared Collaboration room with history), copied into the sealed root.
//
// Checked:
// 1. A vision-capable model gets a pasted screenshot and an attached image (both paths: her
//    one-on-one and the shared room); the request body carries them as image_url parts.
// 2. Pixels arrive: two pictures with neutral names (a red triangle on the left, a blue circle on
//    the right) are decoded back out of the request and sampled; no text in the request says
//    what they show, and their names aren't in it.
// 3. A text-only model gets the text and a visible "can't see pictures" note; no picture is sent.
// 4. Late join: a picture posted before Marie joined is not sent on her first reply (nor later).
// 5. Nothing goes to a teammate not in the room.

private final class FakeOpenRouter: URLProtocol {
    struct Request { let path: String; let body: Data; let authorization: String? }
    static let lock = NSLock()
    nonisolated(unsafe) static var requests: [Request] = []
    /// The models list's entries: id → input types.
    nonisolated(unsafe) static var catalog: [String: [String]] = [:]
    nonisolated(unsafe) static var catalogStatus = 200
    static var chats: [Request] { lock.lock(); defer { lock.unlock() }; return requests.filter { $0.path == "/api/v1/chat/completions" } }
    static var listReads: Int { lock.lock(); defer { lock.unlock() }; return requests.filter { $0.path == "/api/v1/models/user" }.count }
    static func ok(_ text: String = "Picture reply from the fake server.") -> String {
        let object: [String: Any] = ["id": "gen-fixture", "model": "fixture/resolved",
                                     "choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": text]]],
                                     "usage": ["prompt_tokens": 12, "completion_tokens": 34, "cost": 0.00042]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    static func list() -> String {
        let data = catalog.keys.sorted().map { id -> [String: Any] in
            ["id": id, "name": id, "architecture": ["input_modalities": catalog[id]!, "output_modalities": ["text"]]]
        }
        return String(decoding: try! JSONSerialization.data(withJSONObject: ["data": data]), as: UTF8.self)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 65536)
            while true { let n = stream.read(&bytes, maxLength: bytes.count); if n <= 0 { break }; body.append(contentsOf: bytes.prefix(n)) }
        }
        let path = request.url!.path
        Self.lock.lock()
        Self.requests.append(Request(path: path, body: body, authorization: request.value(forHTTPHeaderField: "Authorization")))
        let (status, json) = path == "/api/v1/models/user" ? (Self.catalogStatus, Self.list()) : (200, Self.ok())
        Self.lock.unlock()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Every other teammate: answers each prompt and records the pictures it was given.
@MainActor private final class MateTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var prompts: [String] = []
    var pictures: [[Attachment]] = []
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "fixture-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text); pictures.append(attachments)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(15))
            self?.eventHandler?(.delta("\(self?.agent ?? "")-reply-canary"))
            self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

/// One request's messages, read back: each line's role, its text parts and its pictures.
private struct WireMessage {
    var role: String
    var texts: [String]
    var images: [String]
}

@main struct OpenRouterImagesTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let fm = FileManager.default
        guard let isolated = ProcessInfo.processInfo.environment["SILKWIRE_ISOLATED_ROOT"] else { throw nativeFailure("Sealed root required.") }
        let root = SilkwireTemporary.directory.appendingPathComponent("router-images-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Tests/Fixtures/openrouter-0c8efa2-library")
        let directory = root.appendingPathComponent("library", isDirectory: true)
        try fm.copyItem(at: fixture, to: directory)
        let library = directory.resolvingSymlinksInPath()
        let env = WorkspaceEnvironment(staging: true, library: library)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        defer { AgentBriefing.folderOverride = nil }
        let environment = ProcessInfo.processInfo.environment
        let shots: URL? = (environment["SILKWIRE_OPENROUTER_IMAGES_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/openrouter-images-shots" })
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try? fm.createDirectory(at: shots, withIntermediateDirectories: true) }

        let marieID = UUID(uuidString: "65B9B717-ABB4-4840-BF8E-B59EB7801FF6")!
        let marie = "openrouter-65b9b717-abb4-4840-bf8e-b59eb7801ff6"
        let collab = UUID(uuidString: "7D58D687-26B0-499A-A059-68186BC33761")!
        let marieRoom = UUID(uuidString: "7241CF83-AD18-483F-B8AF-CD422A7BB841")!

        let marieKey = "sk-or-v1-images-marie-" + UUID().uuidString
        let theoKey = "sk-or-v1-images-theo-" + UUID().uuidString
        let adaKey = "sk-or-v1-images-ada-" + UUID().uuidString
        var keys: [UUID: String] = [marieID: marieKey]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeOpenRouter.self]
        let client = OpenRouterClient(session: URLSession(configuration: config), read: { id in
            guard let value = keys[id] else { throw nativeFailure("Enter this teammate’s OpenRouter key in Settings.") }; return value
        }, write: { keys[$0] = $1 })
        // What OpenRouter's list says. Kimi K2.5 takes images; the text-only model doesn't.
        FakeOpenRouter.catalog = ["moonshotai/kimi-k2.5": ["text", "image"], "example/text-only": ["text"]]

        var mates: [String: MateTransport] = [:]
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            let made = MateTransport(agent); mates[agent] = made; return made
        }, environment: env, workspaceSandbox: env, sqlite: true)
        if let error = store.storageError { throw nativeFailure("Fixture library startup: " + error) }
        store.openRouter = client
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        defer { store.shutdown() }

        func waitFor(_ label: String, seconds: Int = 15, _ predicate: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while !predicate() {
                guard ContinuousClock.now < deadline else { print("TIMED OUT: " + label); return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            for _ in 0..<10 { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
            return true
        }
        func messages(_ room: UUID) -> [Message] { room == store.conversation.id ? store.conversation.messages : store.savedConversation(room)?.messages ?? [] }
        func roomIdle(_ label: String, seconds: Int = 15) async -> Bool {
            await waitFor(label, seconds: seconds) {
                !store.busy && !store.conversation.messages.contains { ["sending", "streaming", "queued", "waiting", "pending"].contains($0.state) }
            }
        }
        func calls(_ key: String) -> [FakeOpenRouter.Request] { FakeOpenRouter.chats.filter { $0.authorization == "Bearer " + key } }
        func wire(_ request: FakeOpenRouter.Request?) -> [WireMessage] {
            guard let request, let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let lines = body["messages"] as? [[String: Any]] else { return [] }
            return lines.map { line in
                let role = line["role"] as? String ?? ""
                if let text = line["content"] as? String { return WireMessage(role: role, texts: [text], images: []) }
                let parts = line["content"] as? [[String: Any]] ?? []
                return WireMessage(role: role,
                                   texts: parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String },
                                   images: parts.filter { $0["type"] as? String == "image_url" }.compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String })
            }
        }
        func allText(_ request: FakeOpenRouter.Request?) -> String { wire(request).flatMap(\.texts).joined(separator: "\n") }
        func pictureCount(_ request: FakeOpenRouter.Request?) -> Int { wire(request).reduce(0) { $0 + $1.images.count } }
        func bytes(_ url: String) -> Data? {
            guard url.hasPrefix("data:image/png;base64,") else { return nil }
            return Data(base64Encoded: String(url.dropFirst("data:image/png;base64,".count)))
        }
        func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        func say(_ text: String, to recipient: String, pictures: [Attachment] = []) throws {
            store.conversation.recipient = recipient
            for picture in pictures { try store.addAttachment(picture) }
            store.setDraft(text, for: store.conversation.id)
            store.send()
        }

        // ---- Pictures, drawn here. Names are neutral; only the pixels say what they show. ----
        func drawn(_ draw: (CGContext, CGRect) -> Void) -> NSImage {
            let width = 640, height = 480
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let frame = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); context.fill(frame)
            draw(context, frame)
            return NSImage(cgImage: context.makeImage()!, size: NSSize(width: width, height: height))
        }
        // A red triangle in the left half.
        let triangle = drawn { context, _ in
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.beginPath(); context.move(to: CGPoint(x: 40, y: 60)); context.addLine(to: CGPoint(x: 280, y: 60)); context.addLine(to: CGPoint(x: 160, y: 420)); context.closePath(); context.fillPath()
        }
        // A blue circle in the right half.
        let circle = drawn { context, _ in
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fillEllipse(in: CGRect(x: 380, y: 120, width: 220, height: 220))
        }
        let plain = drawn { context, _ in
            context.setFillColor(CGColor(red: 0, green: 0.6, blue: 0, alpha: 1)); context.fill(CGRect(x: 200, y: 140, width: 240, height: 200))
        }
        /// The colour at a spot (x from the left, y from the top) of a PNG.
        func pixel(_ png: Data, x: Int, y: Int) -> (r: Int, g: Int, b: Int)? {
            guard let source = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
            guard let context = CGContext(data: &buffer, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let sx = x * image.width / 640, sy = y * image.height / 480
            let i = (sy * image.width + sx) * 4
            return (Int(buffer[i]), Int(buffer[i + 1]), Int(buffer[i + 2]))
        }
        func red(_ c: (r: Int, g: Int, b: Int)?) -> Bool { c.map { $0.r > 200 && $0.g < 60 && $0.b < 60 } ?? false }
        func blue(_ c: (r: Int, g: Int, b: Int)?) -> Bool { c.map { $0.b > 200 && $0.r < 60 && $0.g < 60 } ?? false }
        func white(_ c: (r: Int, g: Int, b: Int)?) -> Bool { c.map { $0.r > 230 && $0.g > 230 && $0.b > 230 } ?? false }

        // ================= Marie's panel before any check =================
        let marieSeat = store.openRouterSeat(marie)!
        check(marieSeat.model == "moonshotai/kimi-k2.5" && marieSeat.inputs == nil && marieSeat.pictures == .unchecked,
              "Marie from the 0c8efa2 library: her model's input types aren't known yet (nothing guessed from the name)")
        check(OpenRouterCitizen.receives(marieSeat) == "Text · pictures not checked", "her panel no longer says just \"Text only\": \(OpenRouterCitizen.receives(marieSeat))")
        check(FakeOpenRouter.listReads == 0, "nothing was read from OpenRouter at launch")

        // ================= 1. One-on-one: a pasted screenshot and an attached image =================
        check(store.conversation.id == marieRoom || store.selectConversation(marieRoom, reconnect: true), "her one-on-one opens")
        let screenshotPNG = try Attachment.fromImage(drawn { context, _ in
            context.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1)); context.fill(CGRect(x: 0, y: 440, width: 640, height: 40))
        }) // the paste path: an NSImage from the pasteboard becomes "Pasted image.png"
        let fileURL = root.appendingPathComponent("photo-1.png")
        let photoData = try Attachment.fromImage(plain, name: "photo-1.png").data
        try photoData.write(to: fileURL)
        do {
            let before = calls(marieKey).count
            try store.addAttachment(screenshotPNG, to: marieRoom)
            store.addAttachments([fileURL], to: marieRoom) // the attach-a-file path
            check(store.savedConversation(marieRoom)?.draftAttachments.count == 2 || store.conversation.draftAttachments.count == 2, "both pictures are in her composer")
            store.setDraft("one-on-one-pictures-canary", for: marieRoom)
            check(store.canSendOpenRouter(marieRoom), "Send is on with pictures and text (no \"text only\" refusal)")
            store.send()
            check(await waitFor("one-on-one settled") { store.openRouterTurns[marieRoom] == nil }, "the request finished")
            let sent = calls(marieKey)
            check(sent.count == before + 1, "exactly one chat request")
            check(FakeOpenRouter.listReads == 1, "Silkwire read OpenRouter's models list once to learn her model's input types")
            let saved = store.openRouterSeat(marie)
            check(saved?.pictures == .accepted && saved?.inputs?.modalities == ["text", "image"] && saved?.inputs?.model == "moonshotai/kimi-k2.5",
                  "the list's answer is kept on her seat: \(saved?.inputs?.modalities ?? [])")
            check(OpenRouterCitizen.receives(saved!) == "Text and pictures", "her panel now says what she can receive: \(OpenRouterCitizen.receives(saved!))")
            let lines = wire(sent.last)
            let last = lines.last
            check(last?.role == "user" && last?.texts == ["one-on-one-pictures-canary"] && last?.images.count == 2, "the last line is the message: its text and 2 image parts")
            check(lines.dropLast().allSatisfy { $0.images.isEmpty }, "no other line carries a picture")
            let room = messages(marieRoom)
            let mine = room.last { $0.text == "one-on-one-pictures-canary" }
            let stored = (mine?.attachments ?? []).compactMap { try? $0.readData() }
            check(stored.count == 2 && last?.images.compactMap(bytes) == stored, "the image parts are base64 PNG data URLs of exactly the attached bytes")
            check(last?.images.allSatisfy { $0.hasPrefix("data:image/png;base64,") } == true, "standard image_url parts with inline data, no outside link")
            let raw = String(decoding: sent.last!.body, as: UTF8.self)
            check(!raw.contains("http://") && !raw.contains("https://") && !raw.contains("Pasted image") && !raw.contains("photo-1"), "no hosted URL and no file names in the request")
            check(room.last?.author == marie && room.last?.state == "completed" && room.last?.detail == nil, "her reply arrives with no picture note")
            check(mine?.state == "sent", "my message is marked sent")
        }

        // ================= Shared room: before Marie joins =================
        check(store.selectConversation(collab, reconnect: true), "the shared room opens")
        let team = store.participants
        check(!team.contains(marie), "Marie isn't in the shared room yet")
        check(await waitFor("team connected") { team.allSatisfy { store.seats[$0]?.state == "connected" } }, "the team is connected")
        let other = team.contains("claude") ? "claude" : team.first!
        let earlyPicture = try Attachment.fromImage(plain, name: "picture-early.png")
        var earlyBytes = Data()
        do {
            let before = FakeOpenRouter.chats.count
            try say("early-picture-canary", to: other, pictures: [earlyPicture])
            check(await roomIdle("early picture"), "the early message was answered")
            earlyBytes = mates[other]?.pictures.last?.first?.data ?? Data()
            check(!earlyBytes.isEmpty, "the picture went to \(other), who is in the room")
            // 5. Not in the room: nothing goes to her, even with a picture on the message.
            try say("everyone-picture-canary", to: "team", pictures: [earlyPicture])
            _ = await roomIdle("everyone picture")
            check(FakeOpenRouter.chats.count == before, "5. Marie isn't in this room: zero OpenRouter requests for either picture message")
        }
        let earlyMessage = messages(collab).last { $0.text == "early-picture-canary" }

        // ================= 4. Late join =================
        let recent = OpenRouterRoomShare.recent(messages(collab))
        check(earlyMessage.map { recent.ids.contains($0.id) } == true, "Recent history includes the early message's text (so its picture is the only thing held back)")
        try store.setOpenRouterRoomMember(marie, included: true, sharing: .recentHistory, approved: recent.ids)
        check(store.participants.contains(marie), "Marie joins the shared room with Recent history")
        check(await waitFor("Marie seat connected") { store.seats[marie]?.state == "connected" }, "her seat is connected")
        do {
            let before = calls(marieKey).count
            try say("first-reply-after-join-canary", to: marie)
            check(await roomIdle("first reply after join"), "her first turn finished")
            let sent = calls(marieKey)
            check(sent.count == before + 1, "one request")
            let lines = wire(sent.last)
            check(pictureCount(sent.last) == 0, "4. the picture posted before she joined is not sent on her first reply")
            check(lines.contains { $0.texts.contains { $0.hasSuffix("early-picture-canary") } }, "the early message's text (approved) is there, without its picture")
            let raw = String(decoding: sent.last!.body, as: UTF8.self)
            check(!raw.contains(earlyBytes.base64EncodedString().prefix(64)), "the early picture's bytes appear nowhere in the request")
            check(messages(collab).last?.author == "Marie" && messages(collab).last?.state == "completed", "her reply lands in the room")
        }

        // ================= 2. Pixels arrive (shared room, the room transport) =================
        let left = try Attachment.fromImage(triangle, name: "picture-a.png")
        let right = try Attachment.fromImage(circle, name: "picture-b.png")
        do {
            let before = calls(marieKey).count, prompted = mates.mapValues(\.prompts.count)
            try say("What do these two pictures show?", to: marie, pictures: [left, right])
            check(await roomIdle("two pictures"), "the turn with two pictures finished")
            let sent = calls(marieKey)
            check(sent.count == before + 1 && mates.mapValues(\.prompts.count) == prompted, "one request to Marie; no other teammate prompted")
            let lines = wire(sent.last)
            let images = lines.last?.images ?? []
            check(lines.last?.role == "user" && images.count == 2 && lines.dropLast().allSatisfy { $0.images.isEmpty }, "the request carries both pictures, on the message line only")
            let a = images.first.flatMap(bytes), b = images.dropFirst().first.flatMap(bytes)
            check(a.map(sha) == sha(left.data) && b.map(sha) == sha(right.data), "the bytes are exactly the attached pictures, in order (sha256 \(a.map(sha)?.prefix(12) ?? "-"), \(b.map(sha)?.prefix(12) ?? "-"))")
            if let a, let b {
                check(red(pixel(a, x: 160, y: 300)) && white(pixel(a, x: 480, y: 240)), "picture 1 decoded from the request: red on the left (\(pixel(a, x: 160, y: 300).map { "\($0)" } ?? "-")), white on the right")
                check(blue(pixel(b, x: 490, y: 240)) && white(pixel(b, x: 160, y: 240)), "picture 2 decoded from the request: blue on the right (\(pixel(b, x: 490, y: 240).map { "\($0)" } ?? "-")), white on the left")
                if let shots {
                    try? a.write(to: shots.appendingPathComponent("request-picture-1.png"))
                    try? b.write(to: shots.appendingPathComponent("request-picture-2.png"))
                }
            } else { check(false, "both pictures decode as PNG") }
            let text = allText(sent.last).lowercased()
            let words = Set(text.split { !$0.isLetter && $0 != "-" }.map(String.init))
            let tells = ["red", "blue", "triangle", "triangles", "circle", "circles", "picture-a", "picture-b"]
            check(!tells.contains(where: words.contains), "nothing in the request's text says what the pictures show (\(tells.filter(words.contains)))")
            let raw = String(decoding: sent.last!.body, as: UTF8.self)
            check(!raw.contains("picture-a") && !raw.contains("picture-b"), "the pictures' names aren't in the request")
            // Separate path: the turn's text lines (what the room builds) hold no picture data.
            check(!lines.flatMap(\.texts).contains { $0.contains("base64") || $0.contains("data:image") }, "picture data travels only in image parts, never in the turn's text")
            check(messages(collab).last?.author == "Marie" && messages(collab).last?.detail == nil, "her reply, with no picture note")
        }
        // Pictures go only with the message they're on: a follow-up resends none.
        do {
            let before = calls(marieKey).count
            try say("follow-up-without-pictures-canary", to: marie)
            _ = await roomIdle("follow-up")
            check(calls(marieKey).count == before + 1 && pictureCount(calls(marieKey).last) == 0, "a later message carries no earlier picture")
        }

        // ================= 3. A text-only model =================
        // Theo is set up through the setup sheet's model: Browse reads OpenRouter's list, and Save
        // keeps the chosen model's input types.
        let setup = OpenRouterSetupModel(store: store)
        setup.key = theoKey
        await setup.browse()?.value
        check(setup.models.contains { $0.id == "example/text-only" && !$0.acceptsImages } && setup.models.contains { $0.id == "moonshotai/kimi-k2.5" && $0.acceptsImages },
              "Browse shows each model's input types from the list")
        setup.selected = "example/text-only"; setup.name = "Theo"; setup.job = "theo-job-canary"
        check(setup.save(), "Theo saved with his one-on-one")
        let theo = store.preferences.openRouterSeats?.first { $0.name == "Theo" }
        check(theo?.inputs?.modalities == ["text"] && theo?.pictures == .refused, "Theo's seat keeps what the list said: text only")
        check(theo.map(OpenRouterCitizen.receives) == "Text only" && theo.map(OpenRouterCitizen.receivesDetail)?.contains("can't take images") == true,
              "his panel says text only, and why")
        let theoRoom = store.conversation.id
        do {
            let listReads = FakeOpenRouter.listReads
            try store.addAttachment(try Attachment.fromImage(triangle, name: "picture-c.png"), to: theoRoom)
            store.setDraft("text-only-canary", for: theoRoom)
            store.send()
            check(await waitFor("Theo settled") { store.openRouterTurns[theoRoom] == nil }, "Theo's request finished")
            let sent = calls(theoKey)
            check(sent.count == 1 && pictureCount(sent.last) == 0, "3. Theo's request carries no picture")
            check(wire(sent.last).last?.texts == ["text-only-canary"], "he got the text")
            check(FakeOpenRouter.listReads == listReads, "the kept answer was used; the list wasn't read again")
            let reply = messages(theoRoom).last
            check(reply?.author == theo?.agent && reply?.state == "completed" && reply?.detail == "Theo's model can't see pictures; Theo got the text.",
                  "a visible note on his reply: \(reply?.detail ?? "none")")
        }
        // The same in the shared room, through the room transport.
        do {
            check(store.selectConversation(collab, reconnect: true), "back to the shared room")
            _ = await waitFor("room reconnected") { (team + [marie]).allSatisfy { store.seats[$0]?.state == "connected" } }
            try store.setOpenRouterRoomMember(theo!.agent, included: true, sharing: .fromNow)
            check(await waitFor("Theo connected") { store.seats[theo!.agent]?.state == "connected" }, "Theo joins the shared room")
            let before = calls(theoKey).count
            try say("shared-text-only-canary", to: theo!.agent, pictures: [left])
            check(await roomIdle("Theo shared"), "Theo's shared-room turn finished")
            check(calls(theoKey).count == before + 1 && pictureCount(calls(theoKey).last) == 0, "3. shared room: the request carries no picture")
            let reply = messages(collab).last { $0.author == "Theo" }
            check(reply?.state == "completed" && reply?.detail == "Theo's model can't see pictures; Theo got the text.", "shared room: the note shows on his reply: \(reply?.detail ?? "none")")
        }

        // ---- A model the list doesn't include: unchecked, so the pictures stay home ----
        do {
            let ada = OpenRouterSeat(name: "Ada", job: "ada-job-canary", model: "example/unlisted")
            keys[ada.id] = adaKey
            try store.saveOpenRouterSeat(ada, createRoom: true)
            let adaRoom = store.conversation.id
            try store.addAttachment(try Attachment.fromImage(circle, name: "picture-d.png"), to: adaRoom)
            store.setDraft("unlisted-canary", for: adaRoom)
            store.send()
            _ = await waitFor("Ada settled") { store.openRouterTurns[adaRoom] == nil }
            check(calls(adaKey).count == 1 && pictureCount(calls(adaKey).last) == 0, "a model the list doesn't include gets no picture")
            check(messages(adaRoom).last?.detail?.hasPrefix("Silkwire couldn't check whether Ada's model can see pictures") == true, "and the note says so: \(messages(adaRoom).last?.detail ?? "none")")
            check(store.openRouterSeat(ada.agent)?.pictures == .unchecked, "nothing is guessed or saved for her model")
        }

        // ---- 5. Not in the room, after removal ----
        do {
            check(store.selectConversation(collab, reconnect: true), "back to the shared room")
            try store.setOpenRouterRoomMember(marie, included: false)
            let before = FakeOpenRouter.chats.count
            try say("after-removal-picture-canary", to: "team", pictures: [left])
            _ = await roomIdle("after removal")
            check(FakeOpenRouter.chats.count == before, "5. after Marie leaves the room, a picture message sends her nothing")
            check(!store.selectedRecipients.contains(marie), "she can't be chosen as a recipient there")
            // Nothing from the shared room ever reached Ada, who was never in it.
            check(calls(adaKey).allSatisfy { !allText($0).contains("picture-canary") && pictureCount($0) == 0 }, "Ada (never in the room) got nothing from it")
        }

        // ---- Files still don't go; limits are the same as every teammate's ----
        do {
            let file = Attachment(name: "notes.txt", mimeType: "text/plain", data: Data("attached".utf8))
            check(store.selectConversation(theoRoom, reconnect: false), "Theo's room")
            let before = calls(theoKey).count
            store.updateConversation(theoRoom) { $0.draftAttachments = [file] }
            store.setDraft("with-file-canary", for: theoRoom)
            store.send(in: theoRoom)
            check(calls(theoKey).count == before && store.openRouterNotices[theoRoom] == OpenRouterTurn.fileRefusalNotice, "a text file: nothing sent, and the notice says pictures yes, files no")
            store.updateConversation(theoRoom) { $0.draftAttachments = [] }; store.setDraft("", for: theoRoom)
            let seven = (0..<7).map { _ in left }
            if case .failure(.notSent(let why)) = OpenRouterClient.pictureCopies(seven) { check(why.contains("6"), "7 pictures are refused before sending: \(why)") } else { check(false, "7 pictures are refused") }
            let fake = Attachment(name: "x.png", mimeType: "image/png", data: Data("not a picture".utf8))
            if case .failure = OpenRouterClient.pictureCopies([fake]) { check(true, "bytes that aren't PNG or JPEG are refused, whatever the name says") } else { check(false, "non-PNG bytes are refused") }
            let big = Attachment(name: "big.png", mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(count: 2 * 1024 * 1024))
            if case .failure = OpenRouterClient.pictureCopies([big]) { check(true, "a picture over 2 MB is refused") } else { check(false, "over 2 MB is refused") }
        }

        // ---- Her panel (the room's Team panel), drawn ----
        if let shots {
            check(store.selectConversation(collab, reconnect: true), "shared room for the panel pictures")
            try? store.setOpenRouterRoomMember(marie, included: true, sharing: .fromNow)
            func render(_ agent: String, _ name: String) {
                // The panel takes up to 745 points; the window gives it that and the height it needs.
                let host = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: .constant(agent)).frame(width: 745, height: 820, alignment: .top))
                host.frame = NSRect(x: 0, y: 0, width: 745, height: 820)
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView = host; window.isReleasedWhenClosed = false
                let end = Date().addingTimeInterval(0.6)
                while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded(); host.display() }
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + ".png"))
                }
                window.close()
            }
            render(marie, "panel-marie-text-and-pictures")
            if let theo { render(theo.agent, "panel-theo-text-only") }
            if let ada = store.preferences.openRouterSeats?.first(where: { $0.name == "Ada" }) { render(ada.agent, "panel-ada-not-checked") }
            check(fm.fileExists(atPath: shots.appendingPathComponent("panel-marie-text-and-pictures.png").path), "panel pictures written to \(shots.path)")
        }

        try? await Task.sleep(for: .milliseconds(200))
        for key in [marieKey, theoKey, adaKey] {
            check(try scan(URL(fileURLWithPath: isolated, isDirectory: true), for: key) > 1, "no written file holds a dummy key")
        }
        print("OpenRouterImagesTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }

    static func scan(_ folder: URL, for needle: String) throws -> Int {
        var count = 0
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { throw nativeFailure("Could not enumerate files.") }
        for case let file as URL in files {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            if try Data(contentsOf: file, options: .mappedIfSafe).range(of: Data(needle.utf8)) != nil { throw nativeFailure("Credential in written file: " + file.lastPathComponent) }
            count += 1
        }
        return count
    }
}
