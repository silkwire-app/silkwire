import AppKit
import SwiftUI
import Vision

// Questions polish, fix round 1 (Dec 3, Codex's review and Eve's tests): clicks in a running
// test window, with real mouse events, on the room Jason sees.
//
// Targets are found the way a person finds them: in the window's own picture (Vision reads the
// text and where it is drawn); the click is a real mouse-down/up posted at that point.
//
// 1. Two open questions from the same teammate. A click on the WRAPPED second line of one
//    question's long choice answers that question only; the other stays open.
// 2. The answer chip (the draft has words and an attachment): its send is refused before
//    anything leaves ("didn't send"), so the question stays open, the chip stays with Send
//    again, and the draft's text, attachments and recipients are untouched; Send again then
//    delivers it, and across both attempts the teammate has exactly one copy.
// 3. Fix round 2: the teammate receives a chip's answer but the confirmation is lost. The chip
//    keeps the answer and its note on screen with no Send (no one-click resend); the teammate
//    has exactly one copy.
//
// Pretend teammates only (synthetic transports, a synthetic library in this suite's own root),
// windows kept off every screen (AgentTestOffscreen). Nothing leaves the machine.
// Pictures: SILKWIRE_QUESTIONS_CLICK_SHOTS=<folder>; else, in a sealed run,
// <checkout>/output/questions-polish-click; else a temporary folder removed afterwards.

@MainActor private final class ClickTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var prompts: [String] = []
    var answer = "Noted."
    /// The next send is refused before anything leaves (an input refusal): Silkwire knows it didn't send.
    var refuseNext = false
    /// The next send reaches the teammate, but its confirmation is lost (delivery unconfirmed).
    var dropConfirmationNext = false
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "fixture-click-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        if refuseNext { refuseNext = false; throw nativeInputRefusal("Synthetic refusal before sending") }
        prompts.append(text)
        if dropConfirmationNext { dropConfirmationNext = false; throw nativeFailure("Synthetic lost confirmation") }
        let words = answer
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(15))
            self?.eventHandler?(.delta(words))
            self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

private final class ClickWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct QuestionsPolishClickTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let environment = ProcessInfo.processInfo.environment
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let files = FileManager.default
        let keep: String? = environment["SILKWIRE_QUESTIONS_CLICK_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/questions-polish-click" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("questions-click-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("QuestionsPolishClick-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()

        // Long enough to read the Undo line after a click (the click itself pumps half a second).
        QuestionClicks.undoSeconds = 2.0
        var project = Project(); project.name = "Repair guide"; project.participants = ["eve", "codex"]; project.autoPlaceholder = false; project.expanded = true
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.roomMembers = ["eve", "codex"]; team.recipient = "eve"
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        var made: [String: ClickTransport] = [:]
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in let t = ClickTransport(agent); made[agent] = t; return t }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is ClickWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func wait(_ label: String, seconds: Double = 12, _ predicate: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { print("TIMEOUT: " + label); return false }
                pump(0.05)
            }
            return true
        }

        Task { @MainActor in await store.start() }
        guard wait("connected", seconds: 20, { !store.connecting && store.seats["eve"]?.state == "connected" && store.seats["codex"]?.state == "connected" }),
              let eve = made["eve"], let codex = made["codex"], let eveName = names["eve"] else {
            print("QuestionsPolishClickTests: could not connect the synthetic teammates"); exit(1)
        }
        let roomID = store.conversation.id
        let open = "<<ASK_JASON "
        let longChoice = "Ring binder with a pocket for the member's receipt, the warranty card, the loaner-bike agreement and a spare spoke key"
        /// Eve asks, the way a real reply does: the marker at the end of her finished reply.
        func ask(_ words: String, _ json: String) -> Message? {
            eve.answer = words + "\n\n" + open + json + ">>"
            store.conversation.recipient = "eve"
            store.conversation.draft = "Over to you, Eve."
            let heard = eve.prompts.count
            store.send()
            _ = wait("Eve asked") { !store.busy && eve.prompts.count > heard && store.conversation.messages.last?.author == eveName && store.conversation.messages.last?.state == "completed" }
            eve.answer = "Noted."
            return store.conversation.messages.last { $0.author == eveName && $0.ask != nil }
        }
        guard let first = ask("Two wrappers would work.", #"{"question":"Which wrapper should the printed repair guide come in?","choices":["Plain sleeve","Folded sheet",""# + longChoice + #""]}"#),
              let second = ask("And one about the cover.", #"{"question":"Print in color?","choices":["Color","Black and white"]}"#),
              first.id != second.id else { print("FAIL: Eve's two questions were not captured"); exit(1) }
        func stored(_ id: UUID) -> JasonAsk? { store.conversation.messages.first { $0.id == id }?.ask }
        func jasonLines() -> [Message] { store.conversation.messages.filter { $0.author == ReplyScroll.userAuthor } }
        check(stored(first.id)?.isOpen == true && stored(second.id)?.isOpen == true, "two open questions from Eve")

        // The room, on screen (off every display).
        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey) }
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        let appearance = NSAppearance(named: .darkAqua)
        NSApplication.shared.appearance = appearance
        let size = NSSize(width: 1120, height: 900)
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).silkwireAppearance()))
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: size)
        let window = ClickWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
        window.backgroundColor = SilkwireTheme.windowNSColor
        window.contentView = host
        window.orderFront(nil) // parked off every screen by AgentTestOffscreen
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); pump(0.25) }
        defer { window.orderOut(nil); window.contentView = nil; window.close() }

        /// A real mouse click (down, then up) at a point in window coordinates.
        func click(at point: NSPoint) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!, atStart: false)
                pump(0.1)
            }
            pump(0.3)
        }
        func picture() -> CGImage? {
            host.layoutSubtreeIfNeeded(); host.display()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap.cgImage
        }
        /// Each line of text drawn in the window, with its box in window coordinates (y up).
        func screenLines() -> [(text: String, box: CGRect)] {
            guard let image = picture() else { return [] }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let size = host.bounds.size
            return (request.results ?? []).compactMap { observation in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let b = observation.boundingBox
                return (text, CGRect(x: b.minX * size.width, y: b.minY * size.height, width: b.width * size.width, height: b.height * size.height))
            }
        }
        func screenText() -> String { screenLines().map(\.text).joined(separator: " | ") }
        /// Where each occurrence of `words` is drawn (window coordinates), from Vision's own boxes.
        func boxes(of words: String) -> [CGRect] {
            guard let image = picture() else { return [] }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let size = host.bounds.size
            var found: [CGRect] = []
            for observation in request.results ?? [] {
                guard let candidate = observation.topCandidates(1).first else { continue }
                var start = candidate.string.startIndex
                while let range = candidate.string.range(of: words, range: start..<candidate.string.endIndex) {
                    // A whole word only ("Send", not "Sending").
                    let after = range.upperBound == candidate.string.endIndex || !candidate.string[range.upperBound].isLetter
                    if after, let b = (try? candidate.boundingBox(for: range))?.boundingBox {
                        found.append(CGRect(x: b.minX * size.width, y: b.minY * size.height, width: b.width * size.width, height: b.height * size.height))
                    }
                    start = range.upperBound
                }
            }
            return found
        }
        func save(_ name: String) {
            guard let image = picture(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
            try? png.write(to: shots.appendingPathComponent(name + ".png"))
        }
        let label = SetupModel.shared.label(for: eveName)

        // 1. Click the wrapped answer of the first question, on its second line.
        let drawn = screenLines()
        let firstLine = drawn.first { $0.text.contains("3. Ring binder with a pocket") }
        let wrapped = drawn.first { $0.text.contains("loaner-bike agreement") && !$0.text.contains("3. Ring binder") }
        print("long choice lines: \(String(describing: firstLine)) / \(String(describing: wrapped))")
        check(firstLine != nil && wrapped != nil && (wrapped?.box.midY ?? 0) < (firstLine?.box.minY ?? 0), "the long choice wraps onto a second line, never cut off")
        save("click-1-two-questions")
        let eveBefore = eve.prompts.count, codexBefore = codex.prompts.count, linesBefore = jasonLines().count
        if let wrapped { click(at: NSPoint(x: wrapped.box.minX + min(60, wrapped.box.width / 2), y: wrapped.box.midY)) } else { check(false, "the wrapped line is on screen to click") }
        check(store.questionClicks.pending[first.id] != nil || stored(first.id)?.isOpen == false, "the click on the wrapped line started that answer (Undo showing)")
        let undoText = screenText()
        check(undoText.contains("Sending to \(label)") && undoText.contains("Undo"), "the window shows Sending to \(label)… with Undo")
        save("click-2-undo")
        _ = wait("first answer delivered") { !store.busy && stored(first.id)?.isOpen == false }
        check(stored(first.id)?.answer == longChoice, "only the clicked question closes, with that choice")
        check(stored(second.id)?.isOpen == true, "Eve's other open question stays open")
        check(jasonLines().count == linesBefore + 1 && jasonLines().last?.text == "3. " + longChoice && jasonLines().last?.answersAsk == first.id, "one line from Jason in the room, tied to the clicked question")
        check(eve.prompts.count == eveBefore + 1 && eve.prompts.last?.contains("3. " + longChoice) == true && codex.prompts.count == codexBefore, "only Eve gets it, once")
        pump(0.5)
        save("click-3-answered")

        // 2. The chip, with words and an attachment in the draft: a failed send keeps the question
        //    open and the chip in place; the draft is untouched; Send again delivers it.
        let note = Attachment(name: "note.txt", mimeType: "text/plain", data: Data("draft attachment".utf8))
        store.conversation.draft = "Half-written thought for Codex"
        store.conversation.draftAttachments = [note]
        store.conversation.recipient = "codex"
        let recipientBefore = store.conversation.recipient, targetsBefore = store.targets
        pump(0.6)
        if let color = boxes(of: "1. Color").first { click(at: NSPoint(x: color.midX, y: color.midY)) } else { check(false, "1. Color is on screen to click") }
        check(store.questionClicks.chip(for: roomID)?.ask == second.id && store.questionClicks.pending.isEmpty, "with words in the draft the click offers the chip (no Undo)")
        pump(0.4)
        check(screenText().contains("Answer \(label): 1. Color"), "the chip is on screen: Answer \(label): 1. Color")
        /// The chip's own Send: the topmost "Send…" drawn (the composer's Send sits below it).
        func chipSend() -> CGRect? { boxes(of: "Send").max { $0.midY < $1.midY } }
        eve.refuseNext = true
        let failLines = jasonLines().count, eveAtFirstTry = eve.prompts.count
        if let send = chipSend() { click(at: NSPoint(x: send.midX, y: send.midY)) } else { check(false, "the chip's Send is on screen") }
        _ = wait("chip send refused") { !store.busy && store.answerRequest(for: second.id) == nil && jasonLines().count == failLines + 1 && jasonLines().last?.state == "failed" }
        pump(0.5)
        check(stored(second.id)?.isOpen == true, "chip, failed send: the question stays open")
        check(store.questionClicks.chip(for: roomID)?.outcome == .notSent && eve.prompts.count == eveAtFirstTry, "chip, didn't send: the chip stays, marked as not sent; nothing reached Eve")
        let failedText = screenText()
        check(failedText.contains("Answer \(label): 1. Color") && failedText.contains("Send again") && failedText.contains("didn't send"), "the window still shows the chip, with its note (didn't send) and Send again")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [note.id] && store.conversation.recipient == recipientBefore && store.targets == targetsBefore,
              "chip, failed send: the draft's text, attachments and recipients are untouched")
        save("click-4-chip-failed")
        // The topmost "Send again" drawn is the chip's button.
        if let send = boxes(of: "Send again").max(by: { $0.midY < $1.midY }) { click(at: NSPoint(x: send.midX, y: send.midY)) } else { check(false, "Send again is on screen to click") }
        _ = wait("chip retry delivered") { !store.busy && stored(second.id)?.isOpen == false }
        pump(0.5)
        // Counted across BOTH attempts, from before the first one (fix round 2).
        check(stored(second.id)?.answer == "Color" && eve.prompts.count == eveAtFirstTry + 1, "Send again delivers the answer; across both attempts Eve has exactly one copy (\(eve.prompts.count - eveAtFirstTry))")
        check(store.questionClicks.chip(for: roomID) == nil && !screenText().contains("Answer \(label): 1. Color"), "the chip goes once the answer is delivered")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [note.id] && store.conversation.recipient == recipientBefore,
              "and the draft is still untouched")
        save("click-5-chip-delivered")

        // 3. Received, confirmation lost: one copy, the note, no resend.
        store.reopenAsk(second.id)
        pump(0.6)
        // The question has scrolled up out of view: Questions ↑ 1 takes the room to it.
        if let jump = boxes(of: "Questions").first { click(at: NSPoint(x: jump.midX, y: jump.midY)); pump(1.5) } else { check(false, "Questions ↑ 1 is on screen to click") }
        if let bw = boxes(of: "2. Black and white").first { click(at: NSPoint(x: bw.midX, y: bw.midY)) } else { check(false, "2. Black and white is on screen to click") }
        check(store.questionClicks.chip(for: roomID)?.choice == "Black and white", "the draft still has words: the click offers the chip")
        eve.dropConfirmationNext = true
        let eveAtDrop = eve.prompts.count, dropLines = jasonLines().count
        if let send = chipSend() { click(at: NSPoint(x: send.midX, y: send.midY)) } else { check(false, "the chip's Send is on screen") }
        _ = wait("confirmation dropped") { !store.busy && store.answerRequest(for: second.id) == nil && jasonLines().count == dropLines + 1 && jasonLines().last?.state == "unconfirmed" }
        pump(0.5)
        check(eve.prompts.count == eveAtDrop + 1 && eve.prompts.last?.contains("2. Black and white") == true, "Eve received the answer, once")
        check(store.questionClicks.chip(for: roomID)?.outcome == .unconfirmed, "delivery unconfirmed: the chip stays")
        let unsureText = screenText()
        check(unsureText.contains("Answer \(label): 2. Black and white") && unsureText.contains("unconfirmed") && !unsureText.contains("Send again") && unsureText.contains("Close"),
              "the window keeps the answer and its note, with Close and no Send again")
        save("click-6-chip-unconfirmed")
        // Whatever "Send" is drawn now is the composer's own (below the chip), not a resend.
        let chipTop = boxes(of: "Answer \(label): 2. Black and white").first?.minY ?? 0
        check(!boxes(of: "Send").contains { $0.midY > chipTop - 30 }, "no Send button beside the unconfirmed chip")
        store.sendAnswerChip(room: roomID)
        pump(0.6)
        check(eve.prompts.count == eveAtDrop + 1 && jasonLines().count == dropLines + 1, "nothing resends it: Eve has exactly one copy")
        check(store.conversation.draft == "Half-written thought for Codex" && store.conversation.draftAttachments.map(\.id) == [note.id] && store.conversation.recipient == recipientBefore,
              "delivery unconfirmed: the draft is untouched")

        print("QuestionsPolishClickTests: \(checks) checks, \(failures) failures")
        exit(failures > 0 ? 1 : 0)
    }
}
