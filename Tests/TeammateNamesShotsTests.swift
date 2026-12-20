import AppKit
import Darwin
import Foundation
import SwiftUI
import Vision

// teammate-names-1 (Dec 14): "What would you like to call your teammate?" on each card of setup's
// Connect step. Drawn offscreen in the real setup window (960 x 640, setup's fixed size: the size it
// has on a MacBook) in Midnight, Parchment and Phosphor, read back with on-device OCR.
//
// Everything is synthetic: a fresh library in this process's own temporary root, fixture "apps"
// (plain files), a fixture sign-in tool, fixture teammates that record what they are sent, and an
// in-process fake OpenRouter (URLProtocol: nothing leaves the process) with a dummy key held in
// memory, never the Keychain. No sign-in, account, provider or live library is touched, and no
// provider reply is graded: the outgoing turns are inspected.
//
// Silkwire has exactly one ChatGPT teammate per library (seat "codex"), so "two ChatGPT teammates"
// is played by two OpenRouter teammates on the same OpenAI model, both named "ChatGPT" by
// OpenRouter's own sheet (which has no duplicate-name rule). One is renamed Liora on its card.
//
// Quit and reopen is a NEW PROCESS: this executable starts itself again (TEAMMATE_NAMES_STAGE) on
// the same disposable library, with its own synthetic root, and reports back in a JSON file.
// SILKWIRE_TEAMMATE_NAMES_SHOTS=<folder> keeps the PNGs.

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

/// The fixture Mac: which apps are present (files) and which accounts are signed in.
@MainActor fileprivate enum Fixture {
    static var folder = URL(fileURLWithPath: "/nonexistent")
    static func app(_ provider: String) -> URL { folder.appendingPathComponent("Apps/\(provider)-fixture") }
    static func present(_ provider: String) -> Bool { FileManager.default.fileExists(atPath: app(provider).path) }
    static func add(_ provider: String) {
        try? FileManager.default.createDirectory(at: app(provider).deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: app(provider).path, contents: Data("fixture\n".utf8))
    }
    static var signedIn: Set<String> = []
    /// Every turn a fixture teammate was sent, exactly as the room built it.
    static var deliveries: [(agent: String, body: String)] = []
}

@MainActor fileprivate final class FixtureTransport: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        guard Fixture.signedIn.contains(agent) else { throw nativeFailure("Not signed in on this fixture Mac.") }
        let value = saved ?? ProviderIdentity(id: "fixture-\(agent)-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Fixture.deliveries.append((agent, text))
        eventHandler?(.delta("Fixture reply from \(agent)."))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        let status: ConnectorStatus = Fixture.signedIn.contains(agent) ? .confirmed : .signedOut
        return ConnectionDetail(agent: agent, installed: Fixture.present(agent), signedIn: status == .confirmed, account: status == .confirmed ? "fixture account" : "Not signed in",
                                model: "Provider default", effort: "Provider default", speed: "Provider default", permissions: "Not checked", usage: [], models: [], note: nil, accountStatus: status)
    }
}

/// The official sign-in tool, played: `hold` waits (until Cancel); otherwise it confirms.
@MainActor fileprivate final class FixtureSignIn: SetupSignInConnector {
    var hold = false
    var starts: [String] = []
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        starts.append(provider)
        progress("Finish signing in in the browser window that opened.")
        if !hold { Fixture.signedIn.insert(provider); Task { @MainActor in ended(.confirmed) } }
        return (true, "")
    }
    func cancel() {}
}

/// OpenRouter, in process. Records every chat request body.
fileprivate final class FakeRouter: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var bodies: [Data] = []
    static var chats: [Data] { lock.lock(); defer { lock.unlock() }; return bodies }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true { let n = stream.read(&bytes, maxLength: bytes.count); if n <= 0 { break }; body.append(contentsOf: bytes.prefix(n)) }
        }
        let response: String
        switch request.url?.path {
        case "/api/v1/models/user":
            response = #"{"data":[{"id":"openai/gpt-5","name":"GPT-5","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#
        case "/api/v1/key": response = #"{"data":{"limit":5,"usage":0.01}}"#
        default:
            Self.lock.lock(); Self.bodies.append(body); Self.lock.unlock()
            response = #"{"id":"gen-fixture","model":"openai/gpt-5","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Fixture router reply."}}],"usage":{"prompt_tokens":5,"completion_tokens":3,"cost":0.0001}}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    /// A chat request's lines, as [role: content].
    static func lines(_ body: Data) -> [[String: String]] {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let messages = json["messages"] as? [[String: Any]] else { return [] }
        return messages.map { line in ["role": line["role"] as? String ?? "", "content": line["content"] as? String ?? ""] }
    }
}

/// An OpenRouter client on the fake server, with a dummy key held in memory (never the Keychain).
@MainActor fileprivate func fixtureRouter() -> OpenRouterClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FakeRouter.self]
    return OpenRouterClient(session: URLSession(configuration: config), read: { _ in "sk-or-v1-names-fixture-dummy" }, write: { _, _ in })
}

fileprivate struct Word { let text: String; let rect: CGRect }
fileprivate struct Shot {
    let words: [Word]
    var text: String { words.map(\.text).joined(separator: " ") }
    /// Letters and digits only, lowercased: OCR line breaks and punctuation don't matter.
    func reads(_ phrase: String) -> Bool {
        func plain(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        return plain(text).contains(plain(phrase))
    }
}

@main struct TeammateNamesShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let env = ProcessInfo.processInfo.environment
        // Stages: none = the parent, which never opens the first library itself; "one" and "two"
        // drive setup in their own processes; "midsetup" and "after" are the plain reopens.
        let stage = env["TEAMMATE_NAMES_STAGE"]
        if let stage, stage == "midsetup" || stage == "after" { try child(stage); exit(0) }
        var failures = 0, checks = 0
        var passed: [String] = [], failed: [String] = [], notes: [String] = []
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { passed.append(label); print("PASS " + label) } else { failures += 1; failed.append(label); print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func wait(_ seconds: Double = 15, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        let files = FileManager.default
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_TEAMMATE_NAMES_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("teammate-names-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }

        // MARK: Disposable library and fixture Mac (made by the parent, used by every process)
        let base: URL, reopen: (root: URL, token: String), root: URL
        if stage == nil {
        base = URL(fileURLWithPath: realpath(SilkwireTemporary.directory.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? SilkwireTemporary.directory.path, isDirectory: true).appendingPathComponent("teammate-names-" + UUID().uuidString)
        // The library lives inside a synthetic root made now for the reopened processes, so the
        // same library can be opened by them: a test root may hold only its marker, Home and tmp
        // at the top, so the library sits in its tmp.
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        reopen = try makeReopenRoot(base)
        root = reopen.root.appendingPathComponent("tmp/Library", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        Fixture.folder = reopen.root.appendingPathComponent("tmp/Fixture")
        Fixture.add("claude"); Fixture.add("grok"); Fixture.add("codex")
        } else {
            root = URL(fileURLWithPath: env["TEAMMATE_NAMES_LIBRARY"]!, isDirectory: true)
            reopen = (root.deletingLastPathComponent().deletingLastPathComponent(), "")
            base = reopen.root.deletingLastPathComponent()
            Fixture.folder = URL(fileURLWithPath: env["TEAMMATE_NAMES_FIXTURE"]!, isDirectory: true)
        }
        defer { if stage == nil { try? files.removeItem(at: base) } }
        Fixture.signedIn = ["claude"]
        defer { SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil }
        var store: ConversationStore!
        if stage != nil {
            useLibrary(root)
            store = open(root)
            check(store.storageError == nil, "process \(stage!) (pid \(getpid())) opens the disposable library (\(store.storageError ?? "no error"))")
        }
        let quoted = "Ana \"Q\" O'Neil"
        var r: OnboardingTestDriver.Reading!

        let signIn = FixtureSignIn()
        OnboardingView.testConnector = { signIn }
        OnboardingView.testInstalled = { Fixture.present($0) }
        OnboardingView.testInstaller = {
            ConnectorInstaller(fetch: { _, _ in throw nativeFailure("No installs in this test.") }, discover: { Fixture.present($0) ? Fixture.app($0).path : nil }, home: base, timeout: 5, refusal: { nil })
        }
        defer { OnboardingView.testConnector = nil; OnboardingView.testInstalled = nil; OnboardingView.testInstaller = nil; OnboardingView.testDriver = nil }

        // MARK: Two "ChatGPT" teammates on the same OpenAI model, each with its own one-on-one
        // (added before setup, through OpenRouter's own sheet, as Teammates adds them).
        func addRouter(_ canary: String, name: String = "ChatGPT") -> OpenRouterSeat? {
            let sheet = OpenRouterSetupModel(store: store)
            sheet.key = "sk-or-v1-names-fixture-dummy"; sheet.name = name; sheet.job = "Answers questions."
            sheet.browse()
            guard wait(15, { !sheet.models.isEmpty }) else { print("models: " + sheet.problem); return nil }
            sheet.selected = "openai/gpt-5"
            guard wait(15, { sheet.canSave }), sheet.save(createRoom: true) else { print("save: " + sheet.problem); return nil }
            let seat = store.preferences.openRouterSeats?.last
            store.conversation.messages = [Message(author: ReplyScroll.userAuthor, text: canary, state: "completed")]
            _ = store.save()
            return seat
        }

        // MARK: The setup window
        var driver = OnboardingTestDriver()
        let window = NSWindow(contentRect: offscreenRect(width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        var host: NSHostingView<OnboardingView>?
        func mount(_ setup: SetupModel) {
            driver = OnboardingTestDriver(); OnboardingView.testDriver = driver
            let view = NSHostingView(rootView: OnboardingView(store: store, setup: setup))
            view.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
            window.contentView = view; host = view
            spin(6)
        }
        func unmount() { window.contentView = nil; host = nil; spin(3) }
        func reading() -> OnboardingTestDriver.Reading { driver.read!() }
        let themes: [ThemeChoice] = [.midnight, .parchment, .phosphor]
        func setTheme(_ theme: ThemeChoice) {
            SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            window.appearance = NSAppearance(named: theme.appearanceName ?? .darkAqua)
            spin(5)
        }
        /// Scrolls setup's left column so `y` (0 = top) is at the top of what shows.
        func scroll(to y: CGFloat) {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.width > 400, scroll.frame.width < 700 { return scroll }
                for sub in view.subviews { if let found = find(sub) { return found } }
                return nil
            }
            guard let view = host, let scroll = find(view) else { return }
            let flipped = scroll.documentView?.isFlipped ?? true
            let height = scroll.documentView?.frame.height ?? 0, visible = scroll.contentView.bounds.height
            let target = flipped ? min(y, max(0, height - visible)) : max(0, height - visible - y)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: target)); scroll.reflectScrolledClipView(scroll.contentView)
            spin(2)
        }
        func capture(_ name: String) -> Shot {
            guard let view = host else { return Shot(words: []) }
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return Shot(words: []) }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let image = rep.cgImage else { return Shot(words: []) }
            if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let size = view.bounds.size
            return Shot(words: (request.results ?? []).compactMap { observation in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let box = observation.boundingBox
                return Word(text: text, rect: CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height))
            })
        }

        /// This process quits as Silkwire does: shut down (a synchronous save), wait for the writer,
        /// then report and exit, which lets go of the library.
        func finishStage(_ data: [String: Any]) -> Never {
            window.contentView = nil
            store.shutdown(); store.persistenceQueue.sync {}
            var all = data
            all["checks"] = checks; all["failures"] = failures; all["passed"] = passed; all["failed"] = failed; all["notes"] = notes; all["pid"] = getpid()
            if let out = env["TEAMMATE_NAMES_OUT"], let json = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) { try? json.write(to: URL(fileURLWithPath: out)) }
            exit(0)
        }
        var first: OpenRouterSeat!, second: OpenRouterSeat!, firstRoom: UUID!, secondRoom: UUID!
        if stage == "seed" {
            first = addRouter("first-chatgpt-room-canary"); firstRoom = store.conversation.id
            // Round 2: the one name check refuses a second "ChatGPT" in OpenRouter's own sheet
            // (trimmed, any case), and saves nothing.
            do {
                let sheet = OpenRouterSetupModel(store: store)
                sheet.key = "sk-or-v1-names-fixture-dummy"; sheet.name = " chatgpt "; sheet.job = "Answers questions."
                sheet.browse(); _ = wait(15) { !sheet.models.isEmpty }; sheet.selected = "openai/gpt-5"
                let saved = wait(15) { sheet.canSave } && sheet.save(createRoom: true)
                check(!saved && sheet.nameProblem == ConversationStore.SeatNameCheck.inUse.problem && store.preferences.openRouterSeats?.count == 1,
                      "setup's OpenRouter sheet refuses a second ' chatgpt ' with a plain reason on the name field (\(sheet.nameProblem)); nothing saved")
            }
            // A library saved before Beta 15 could already hold two teammates called ChatGPT. That
            // is made the only way it can be now: this process saves the second under another
            // name and quits; the parent then writes "ChatGPT" into the library's settings directly.
            second = addRouter("second-chatgpt-room-canary", name: "Older library"); secondRoom = store.conversation.id
            guard first != nil, second != nil else { check(false, "two OpenRouter teammates saved"); finishStage([:]) }
            finishStage(["first": first.agent, "second": second.agent, "secondID": second.id.uuidString, "firstRoom": firstRoom.uuidString, "secondRoom": secondRoom.uuidString])
        } else if stage == "one" {
            first = store.openRouterSeat(env["TEAMMATE_NAMES_FIRST"]!); second = store.openRouterSeat(env["TEAMMATE_NAMES_SECOND"]!)
            firstRoom = UUID(uuidString: env["TEAMMATE_NAMES_FIRST_ROOM"]!); secondRoom = UUID(uuidString: env["TEAMMATE_NAMES_SECOND_ROOM"]!)
            guard first != nil, second != nil else { check(false, "the older library's two OpenRouter teammates load"); finishStage([:]) }

            check(first.agent != second.agent && first.name == "ChatGPT" && second.name == "ChatGPT" && first.model == second.model && firstRoom != secondRoom,
                  "fixture: two teammates named ChatGPT on openai/gpt-5, two seat IDs, two one-on-ones")
        } else if stage == "two" {
            first = store.openRouterSeat(env["TEAMMATE_NAMES_FIRST"]!); second = store.openRouterSeat(env["TEAMMATE_NAMES_SECOND"]!)
            firstRoom = UUID(uuidString: env["TEAMMATE_NAMES_FIRST_ROOM"]!); secondRoom = UUID(uuidString: env["TEAMMATE_NAMES_SECOND_ROOM"]!)
            check(first != nil && second != nil, "new process: both OpenRouter teammates are still in the library")
            guard first != nil, second != nil else { finishStage([:]) }
        }

        // MARK: The parent: each part runs as its own process on the same library
        if stage == nil {
            func absorb(_ run: (status: Int32, result: [String: Any]), _ label: String) {
                let result = run.result
                checks += result["checks"] as? Int ?? 0; failures += result["failures"] as? Int ?? 0
                passed += result["passed"] as? [String] ?? []; failed += result["failed"] as? [String] ?? []; notes += result["notes"] as? [String] ?? []
                check(run.status == 0 && result["pid"] != nil && result["pid"] as? Int32 != getpid(), "\(label) ran as its own process (pid \(result["pid"] ?? "?"), parent \(getpid()), exit \(run.status))")
            }
            let seed = try runChild("seed", library: root, reopen: reopen)
            absorb(seed, "seed (two OpenRouter teammates, a refused second ChatGPT)")
            let firstAgent = seed.result["first"] as? String ?? "?", secondAgent = seed.result["second"] as? String ?? "?"
            let firstRoomID = seed.result["firstRoom"] as? String ?? "?", secondRoomID = seed.result["secondRoom"] as? String ?? "?"
            let ids = ["TEAMMATE_NAMES_FIRST": firstAgent, "TEAMMATE_NAMES_SECOND": secondAgent, "TEAMMATE_NAMES_FIRST_ROOM": firstRoomID, "TEAMMATE_NAMES_SECOND_ROOM": secondRoomID]
            // The older library: the second teammate is called ChatGPT too, written directly.
            do {
                try writeOlderLibraryName(root, seat: seed.result["secondID"] as? String ?? "?", name: "ChatGPT")
                check(true, "an older library with two teammates called ChatGPT is written directly (the store refuses to make one)")
            } catch { check(false, "older library written: \(error.localizedDescription)") }
            let one = try runChild("one", library: root, reopen: reopen, extra: ids)
            absorb(one, "part one (setup, typing, Back)")
            let typed = one.result["typed"] as? [String: String] ?? [:]

            // MARK: Quit and reopen mid-setup, as a new process
            let mid = try runChild("midsetup", library: root, reopen: reopen)
            check(mid.status == 0 && mid.result["step"] as? String == "connect" && (mid.result["storageError"] as? String ?? "?").isEmpty, "new process: setup reopens on Connect (exit \(mid.status))")
            check(!typed.isEmpty && mid.result["nameFields"] as? [String: String] == typed, "new process: every card shows the name typed before the quit (\(mid.result["nameFields"] ?? "none"))")
            check((mid.result["caption"] as? String)?.contains("Liora") == true && mid.result["pid"] as? Int32 != getpid(), "new process (pid \(mid.result["pid"] ?? "?") vs \(getpid())): the preview shows Liora (\(mid.result["caption"] ?? ""))")

            let typedJSON = String(decoding: (try? JSONSerialization.data(withJSONObject: typed, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self)
            let two = try runChild("two", library: root, reopen: reopen, extra: ids.merging(["TEAMMATE_NAMES_TYPED": typedJSON]) { $1 })
            absorb(two, "part two (reopened setup, sign-in, Continue, first message)")

            // MARK: Quit and reopen as a new process: both names, separate chats, Liora's turn
            let after = try runChild("after", library: root, reopen: reopen, extra: ids)
            let a = after.result
            check(after.status == 0 && a["pid"] as? Int32 != getpid() && (a["storageError"] as? String ?? "?").isEmpty, "new process ran (pid \(a["pid"] ?? "?"), exit \(after.status))")
            check(a["firstName"] as? String == "ChatGPT" && a["secondName"] as? String == "Liora", "new process: both names (\(a["firstName"] ?? "?"), \(a["secondName"] ?? "?"))")
            check(a["claude"] as? String == quoted && a["grok"] as? String == "Ace", "new process: Claude and Grok keep their names (\(a["claude"] ?? "?"), \(a["grok"] ?? "?"))")
            check(a["firstRoom"] as? String == firstAgent + "|first-chatgpt-room-canary" && a["secondRoom"] as? String == secondAgent + "|second-chatgpt-room-canary",
                  "new process: two separate chats, each its own teammate's with its own messages (\(a["firstRoom"] ?? "?") / \(a["secondRoom"] ?? "?"))")
            check(a["lioraIdentity"] as? Bool == true && a["lioraNoInstruction"] as? Bool == true, "new process: Liora's outgoing one-on-one turn carries her name as identity data only")
            check(a["lioraHistory"] as? Bool == true, "new process: Liora's turn holds her own chat and not the other ChatGPT's")
            check(a["completed"] as? Bool == true && a["drafts"] as? Bool == true, "new process: setup stays complete with no leftover drafts")
            if let line = a["lioraSystem"] as? String { notes.append("Liora's outgoing one-on-one turn (new process), line 1: " + line.replacingOccurrences(of: "\n", with: "⏎")) }
        }

        // MARK: Part one (its own process): setup, the cards, typing, Back
        if stage == "one" {
            check(first.name == "ChatGPT" && second.name == "ChatGPT" && ConversationStore.duplicateTeammateNames() == [[first.agent, second.agent].sorted()],
                  "new process: the older library's two ChatGPT teammates load as they are, found and reported, nobody renamed (\(ConversationStore.duplicateTeammateNames()))")
            let setup = SetupModel()
            mount(setup)
            check(wait { driver.read != nil }, "the setup window registered its controls")
            driver.primary!(); spin(4)
            driver.setName!("Robin"); driver.primary!(); spin(6)
            for provider in [SetupProvider.claude, .grok, .openRouter] where !reading().picks.contains(provider) { driver.toggle!(provider) }
            if reading().picks.contains(.chatGPT) { driver.toggle!(.chatGPT) }
            check(reading().picks == [.claude, .grok, .openRouter], "picked Claude, Grok and OpenRouter (\(reading().picks.map(\.rawValue).sorted()))")
            driver.primary!(); spin(8)
            check(reading().step == .connect, "on Connect your teammates")

            // MARK: Defaults: each card prefilled with its product's name (OpenRouter teammates: their saved names)
            r = reading()
            let defaults = ["claude": "Claude", "grok": "Grok", first.agent: "ChatGPT", second.agent: "ChatGPT"]
            check(r.nameFields == defaults && r.givenNames == defaults && r.nameProblems.isEmpty, "defaults: Claude, Grok, and both OpenRouter teammates ChatGPT, keyed by teammate ID (\(r.nameFields))")
            // Beta 16 polish item 11: until a teammate is connected, the line says they're chosen.
            check(r.caption.hasPrefix("You, ChatGPT and ChatGPT, with Claude and Grok chosen."), "the room's summary names everyone, the unconnected as chosen (\(r.caption))")
            check(r.primaryTitle == "Continue" && r.primaryEnabled, "ready teammates can continue")
            check(store.preferences.seatNames == nil && !store.preferences.grok.created && store.addedTeammates.isEmpty, "a card's name adds nobody before sign-in")
            for theme in themes {
                setTheme(theme)
                let shot = capture("01-connect-defaults-\(theme.rawValue)")
                check(shot.reads(SetupNames.question) && shot.reads(SetupNames.hint("Claude")), "\(theme.title): the question and 'Keep Claude or choose your own name. You can change it anytime.' (read: \(shot.text.prefix(300)))")
                check(shot.reads("Connect Claude") && shot.reads("Claude") && shot.reads("Grok"), "\(theme.title): card titles and the Connect Claude button unchanged")
                scroll(to: 400)
                let lower = capture("01b-connect-defaults-lower-\(theme.rawValue)")
                check(lower.reads(SetupNames.hint("Grok")) && lower.reads("OpenRouter") && lower.reads(SetupNames.hint("ChatGPT")), "\(theme.title): Grok's and both OpenRouter teammates' fields (read: \(lower.text.prefix(300)))")
                scroll(to: 0)
            }

            // MARK: Blank input, whitespace, quotes, pasted line breaks, length and duplicates
            driver.setTeammateName!("claude", "   \n  "); spin()
            r = reading()
            check(r.givenNames["claude"] == "Claude" && r.nameProblems["claude"] == nil && r.reason != SetupNames.fixFirst, "blank or whitespace uses the default: Claude (\(r.givenNames["claude"] ?? "nil"), \(r.nameProblems["claude"] ?? "no problem"), enabled \(r.primaryEnabled), \(r.reason ?? "no reason"))")
            driver.setTeammateName!("claude", "  Steve  "); spin()
            check(reading().givenNames["claude"] == "Steve" && reading().caption.contains("Steve"), "trimmed, and the room's summary updates as typed (\(reading().caption))")
            driver.setTeammateName!("grok", "Li\nora"); spin()
            r = reading()
            check(r.nameProblems["grok"] == SetupNames.lineBreak && r.primaryEnabled, "a pasted line break is refused, and a pending card does not block ready teammates (\(r.reason ?? "nil"))")
            driver.setTeammateName!("grok", String(repeating: "x", count: 41)); spin()
            check(reading().nameProblems["grok"] == SetupNames.tooLong, "41 characters: too long (Settings' 40)")
            driver.setTeammateName!("grok", "steve"); spin()
            check(reading().nameProblems["grok"] == SetupNames.sameAsOther, "another card's name, any case: refused")
            driver.setTeammateName!("grok", "Robin"); spin()
            check(reading().nameProblems["grok"] == ConversationStore.SeatNameCheck.yours.problem, "the person's own name: refused with its reason")
            driver.setTeammateName!("grok", " robin"); spin()
            check(reading().nameProblems["grok"] == ConversationStore.SeatNameCheck.yours.problem, "' robin' (trimmed, any case): refused")
            driver.setTeammateName!("grok", "Silkwire"); spin()
            check(reading().nameProblems["grok"] == ConversationStore.SeatNameCheck.silkwire.problem, "'Silkwire': refused")
            driver.setTeammateName!("grok", "builder "); spin()
            check(reading().nameProblems["grok"] == ConversationStore.SeatNameCheck.silkwire.problem, "'builder ': refused")
            driver.setTeammateName!("grok", "codex"); spin()
            check(reading().nameProblems["grok"] == ConversationStore.SeatNameCheck.inUse.problem && reading().primaryEnabled, "'codex' (ChatGPT's seat name, kept for it before it is added): refused on the pending card")
            driver.setTeammateName!(second.agent, "Robin"); spin()
            check(reading().nameProblems[second.agent] == ConversationStore.SeatNameCheck.yours.problem, "an OpenRouter card gets the same rule: the person's own name refused")
            driver.setTeammateName!(second.agent, "Li\nora"); spin()
            check(reading().nameProblems[second.agent] == SetupNames.lineBreak, "an OpenRouter card: a line break refused")
            driver.setTeammateName!(second.agent, String(repeating: "x", count: 41)); spin()
            check(reading().nameProblems[second.agent] == SetupNames.tooLong, "an OpenRouter card: 41 characters refused (1 to 40, as everyone)")
            driver.setTeammateName!(second.agent, "ChatGPT"); spin()
            driver.setTeammateName!("grok", "Ace"); spin()
            driver.setTeammateName!("claude", quoted); spin()
            r = reading()
            check(r.givenNames["grok"] == "Ace" && r.givenNames["claude"] == quoted && r.nameProblems.isEmpty, "quotes and apostrophes are kept as typed (\(r.givenNames["claude"] ?? ""))")
            setTheme(.midnight)
            driver.setTeammateName!("grok", "Li\nora"); spin()
            scroll(to: 120)
            let problemShot = capture("02-connect-line-break-problem-midnight")
            check(problemShot.reads(SetupNames.lineBreak) || problemShot.reads("without line breaks"), "the refusal shows under the field (read: \(problemShot.text.prefix(300)))")
            scroll(to: 0)
            driver.setTeammateName!("grok", "Ace"); spin()

            // OpenRouter: rename just one of the two ChatGPT teammates.
            driver.setTeammateName!(second.agent, "Liora"); spin()
            r = reading()
            check(r.givenNames[first.agent] == "ChatGPT" && r.givenNames[second.agent] == "Liora", "only the second ChatGPT teammate becomes Liora")
            check(r.caption.hasPrefix("You, ChatGPT and Liora, with \(quoted) and Ace chosen."), "summary: \(r.caption)")
            driver.setTeammateName!(first.agent, "liora "); spin()
            check(reading().nameProblems[first.agent] == SetupNames.sameAsOther && !reading().primaryEnabled, "a second OpenRouter 'liora ' is refused on its card (was a GAP at c3caf63); Continue waits")
            driver.setTeammateName!(first.agent, "ChatGPT"); spin()
            driver.setTeammateName!("claude", "Liora"); spin()
            check(reading().nameProblems["claude"] == SetupNames.sameAsOther, "Claude's rule (Settings') still refuses a name an OpenRouter card is giving")
            driver.setTeammateName!("claude", quoted); spin()
            for theme in themes {
                setTheme(theme)
                let shot = capture("03-connect-named-\(theme.rawValue)")
                check(shot.reads("Liora") && shot.reads("Ace") && shot.reads("ONeil"), "\(theme.title): the room preview shows the names as typed (read: \(shot.text.prefix(400)))")
                scroll(to: 400)
                let lower = capture("03b-connect-named-lower-\(theme.rawValue)")
                check(shot.reads("Connect Claude") && lower.reads("Connect Grok"), "\(theme.title): setup buttons unchanged")
                check(lower.reads("Liora") && lower.reads(SetupNames.hint("ChatGPT")), "\(theme.title): Liora's field, the other teammate keeps 'Keep ChatGPT…' (read: \(lower.text.prefix(300)))")
                scroll(to: 0)
            }
            let typed = reading().nameFields
            check(store.preferences.seatNames == nil && !store.preferences.grok.created && store.preferences.openRouterSeats?.map(\.name) == ["ChatGPT", "ChatGPT"],
                  "typing saves nothing in Silkwire yet: only setup's progress")
            let state = SetupModel().state
            check(state.teammateNames?["claude"] == quoted && state.teammateNames?["grok"] == "Ace" && state.teammateNames?[second.agent] == "Liora" && state.teammateNames?["openrouter"] == nil,
                  "setup's progress keeps each name by teammate ID, never by provider (\(state.teammateNames ?? [:]))")

            // MARK: Back keeps the choice
            driver.back!(); spin(6)
            check(reading().step == .team, "Back to Add a teammate")
            driver.primary!(); spin(6)
            check(reading().step == .connect && reading().nameFields == typed, "Back, then Connect again: every name as typed")

            finishStage(["typed": typed, "first": first.agent, "second": second.agent, "firstRoom": firstRoom.uuidString, "secondRoom": secondRoom.uuidString])
        }

        // MARK: Part two (a new process on the same library): reopened setup, sign-in, Continue
        if stage == "two" {
            let typed = (try? JSONSerialization.jsonObject(with: Data(env["TEAMMATE_NAMES_TYPED"]!.utf8))) as? [String: String] ?? [:]
            mount(SetupModel())
            check(wait { driver.read != nil } && reading().step == .connect && reading().nameFields == typed,
                  "new process (pid \(getpid())): setup reopens on Connect with every name as typed (\(driver.read == nil ? "no reading" : "\(reading().step) \(reading().nameFields)"))")
            // MARK: Sign-in cancelled, then retried
            Fixture.signedIn.remove("claude"); signIn.hold = true
            driver.setUp!(.claude)
            check(wait { signIn.starts.contains("claude") }, "Claude's sign-in starts")
            driver.cancel!(.claude); spin(4)
            check(wait { reading().states[.claude]?.isBusy == false && !store.connectionsLoading }, "Claude's sign-in cancelled")
            check(reading().nameFields["claude"] == quoted && !store.isTeammateAdded("claude"), "after the cancel: the name stays, nobody added")
            signIn.hold = false
            driver.setUp!(.claude)
            check(wait(20) { reading().states[.claude]?.isReady == true && !store.connectionsLoading }, "retry: Claude connects")
            check(reading().nameFields["claude"] == quoted && SeatNames.name("claude") == "Claude", "after the retry: the name still waits on the card (given at Continue)")
            driver.setUp!(.grok)
            check(wait(20) { reading().states[.grok]?.isReady == true && !store.connectionsLoading }, "Grok connects (fixture sign-in)")
            r = reading()
            check(r.states[.openRouter]?.isReady == true && r.heading == "Connect your teammates", "everyone ready (\(r.heading))")
            check(r.primaryEnabled && r.caption.contains(quoted) && r.caption.contains("Liora"), "ready names are in the preview")

            // MARK: Continue gives the names, by teammate ID; nothing else changes
            func encoded<T: Encodable>(_ value: T) -> [String: Any] { (try? nativeEncoded(value)) ?? [:] }
            func otherPreferences() -> NSDictionary {
                var all = encoded(store.preferences)
                for key in ["seatNames", "grok", "openRouterSeats"] { all[key] = nil }
                return all as NSDictionary
            }
            func seatsWithoutNames() -> [String] { (store.preferences.openRouterSeats ?? []).map { "\($0.id) \($0.job) \($0.model) \($0.inputs?.model ?? "-")" } }
            func rooms() -> [String] { (store.conversations + [store.conversation]).map { (try? nativeJSON(encoded($0))) ?? "?" }.sorted() }
            let prefsBefore = otherPreferences(), seatsBefore = seatsWithoutNames(), roomsBefore = rooms()
            let grokAliasesBefore = store.preferences.grok.authorAliases
            driver.primary!(); spin(8)
            r = reading()
            check(r.step == .project, "Continue to step 5 (\(r.problem ?? "no problem"))")
            check(SeatNames.name("claude") == quoted && names["claude"] == quoted, "Claude's seat is now \(SeatNames.name("claude"))")
            check(store.preferences.grok.name == "Ace" && names["grok"] == "Ace" && store.preferences.grok.authorAliases.contains("Grok"), "Grok's seat is now Ace; 'Grok' stays its alias, as Settings keeps it (\(grokAliasesBefore) → \(store.preferences.grok.authorAliases))")
            check(store.openRouterSeat(first.agent)?.name == "ChatGPT" && store.openRouterSeat(second.agent)?.name == "Liora", "by seat ID: \(first.agent.suffix(6)) stays ChatGPT, \(second.agent.suffix(6)) is Liora")
            check(otherPreferences() == prefsBefore && seatsWithoutNames() == seatsBefore, "only names changed: permissions, routing, models, jobs and every other preference identical")
            check(rooms() == roomsBefore, "chats unchanged: every room, its members, recipients and messages identical")
            check(store.openRouterKeyStatus(first.agent) == .checked && store.openRouterKeyStatus(second.agent) == .checked && store.isTeammateAdded("claude") && store.isTeammateAdded("grok"),
                  "accounts unchanged: both keys still found; Claude and Grok still on the list")
            check(SetupModel().state.teammateNames == nil, "given names leave setup's progress: Silkwire's saved name is the one truth now")
            check(store.openRouterSeat(second.agent)?.authorAliases == ["ChatGPT"], "Liora's earlier name stays hers (\(store.openRouterSeat(second.agent)?.authorAliases ?? []))")
            // Round 2: once Liora is saved, setup's OpenRouter sheet refuses another "Liora", and
            // the store refuses it even when the field is skipped.
            for typed in ["Liora", "liora "] {
                let sheet = OpenRouterSetupModel(store: store)
                sheet.key = "sk-or-v1-names-fixture-dummy"; sheet.name = typed; sheet.job = "Answers questions."; sheet.selected = "openai/gpt-5"
                let count = store.preferences.openRouterSeats?.count
                check(!sheet.save(createRoom: false) && sheet.nameProblem == ConversationStore.SeatNameCheck.inUse.problem && store.preferences.openRouterSeats?.count == count,
                      "setup's OpenRouter sheet refuses a second '\(typed)' (\(sheet.nameProblem)); nothing saved")
            }
            let skipped = OpenRouterSeat(name: "LIORA", job: "Answers questions.", model: "openai/gpt-5")
            check((try? store.saveOpenRouterSeat(skipped, createRoom: false)) == nil && store.openRouterSeat(skipped.agent) == nil, "a save that skips the field is refused the same way")

            // MARK: Completion opens the room under the names, and turns carry them as data
            driver.primary!()
            check(wait { SetupModel().state.completed }, "Start chatting: setup completes")
            unmount()
            let group = store.conversation.id
            check(Set(store.targets) == ["claude", "grok", first.agent, second.agent], "first room addresses all ready teammates: \(store.targets.map { names[$0] ?? $0 })")
            _ = wait(10) { !store.connecting && store.seats["claude"]?.state == "connected" }
            Fixture.deliveries = []
            let routerBefore = FakeRouter.chats.count
            store.setDraft("group-question-canary", for: group); store.send()
            check(wait(20) { !store.busy && Set(Fixture.deliveries.map(\.agent)) == ["claude", "grok"] && FakeRouter.chats.count == routerBefore + 2 && store.openRouterTurns[group] == nil },
                  "the first message reaches all four teammates after Send (fixtures)")
            let claudeTurn = Fixture.deliveries.first { $0.agent == "claude" }?.body ?? ""
            let claudeData = TeammateIdentity.label + ": " + #"{"name":"Ana \"Q\" O'Neil","seat":"claude"}"#
            check(claudeTurn.contains(claudeData), "Claude's turn carries its name as escaped data in the identity line")
            check(!claudeTurn.contains("You are Ana") && !claudeTurn.contains("Reply as Ana") && !claudeTurn.contains("Reply as \(quoted)"), "and never inside an instruction sentence")
            let groupLiora = FakeRouter.chats.dropFirst(routerBefore).map(FakeRouter.lines).first { $0.first?["content"]?.contains(second.agent) == true } ?? []
            let lioraData = TeammateIdentity.label + ": " + #"{"name":"Liora","seat":""# + second.agent + #""}"#
            check(groupLiora.first?["role"] == "system" && groupLiora.first?["content"]?.contains(lioraData) == true, "Liora's group turn: her name as identity data, by her seat ID")
            check(!groupLiora.contains { $0["content"]?.contains("You are Liora") == true }, "Liora's group turn: no 'You are Liora' instruction")
            notes.append("Claude's outgoing group turn ends with: " + String(claudeTurn.suffix(260)).replacingOccurrences(of: "\n", with: "⏎"))
            notes.append("Liora's outgoing group turn, line 1 (system): " + (groupLiora.first?["content"] ?? "none").replacingOccurrences(of: "\n", with: "⏎"))
            finishStage([:])
        }

        // MARK: Second library: ChatGPT, and OpenRouter's name before its teammate exists
        let other = base.appendingPathComponent("Library-2")
        try files.createDirectory(at: other, withIntermediateDirectories: true)
        useLibrary(other)
        Fixture.signedIn = ["codex"]
        store = open(other)
        let setup2 = SetupModel()
        mount(setup2)
        check(wait { driver.read != nil }, "second library: setup opens")
        driver.primary!(); spin(4); driver.setName!("Robin"); driver.primary!(); spin(6)
        for provider in [SetupProvider.chatGPT, .openRouter] where !reading().picks.contains(provider) { driver.toggle!(provider) }
        for provider in [SetupProvider.claude, .grok] where reading().picks.contains(provider) { driver.toggle!(provider) }
        driver.primary!(); spin(8)
        r = reading()
        check(r.nameFields == ["codex": "ChatGPT", "openrouter": "OpenRouter"], "ChatGPT and OpenRouter cards start with their product names (\(r.nameFields))")
        driver.setTeammateName!("codex", "Sol"); driver.setTeammateName!("openrouter", "Juniper"); spin()
        check(reading().givenNames == ["codex": "Sol", "openrouter": "Juniper"], "each provider's field is its own")
        check(driver.routerSheetName!() == "Juniper", "OpenRouter's own sheet opens with the card's name")
        driver.setUp!(.openRouter); spin(3); driver.routerSheetDone!()   // closed without saving
        check(reading().nameFields["openrouter"] == "Juniper" && SetupModel().state.newOpenRouterName == "Juniper", "a cancelled OpenRouter sheet keeps the name")
        let sheet = OpenRouterSetupModel(store: store)
        sheet.key = "sk-or-v1-names-fixture-dummy"; sheet.name = driver.routerSheetName!(); sheet.job = "Writes."
        sheet.browse(); _ = wait { !sheet.models.isEmpty }; sheet.selected = "openai/gpt-5"
        check(wait { sheet.canSave } && sheet.save(createRoom: false), "OpenRouter's sheet saves the teammate as Juniper")
        driver.routerSheetDone!(); spin(3)
        let juniper = store.preferences.openRouterSeats?.first
        r = reading()
        check(juniper?.name == "Juniper" && r.nameFields == ["codex": "Sol", juniper?.agent ?? "?": "Juniper"] && SetupModel().state.newOpenRouterName == nil,
              "once saved, Juniper's field is keyed by her own seat ID (\(r.nameFields))")
        driver.setUp!(.chatGPT)
        check(wait(20) { reading().states[.chatGPT]?.isReady == true && !store.connectionsLoading }, "ChatGPT connects (fixture account)")
        check(SeatNames.name("codex") == "ChatGPT" && reading().heading == "Connect your teammates", "ChatGPT joins under its product name until Continue")
        driver.primary!(); spin(6)
        check(SeatNames.name("codex") == "Sol" && names["codex"] == "Sol" && SeatNames.aliases("codex").isSuperset(of: ["ChatGPT", "Codex"]), "Continue: ChatGPT's seat is Sol; earlier names stay its aliases")
        check(store.openRouterSeat(juniper?.agent ?? "")?.name == "Juniper", "Juniper unchanged")
        unmount(); store.shutdown(); window.orderOut(nil)

        print("\nNOTES:\n" + notes.map { "  - " + $0 }.joined(separator: "\n"))
        print("\nPASSED:\n" + passed.map { "  - " + $0 }.joined(separator: "\n"))
        print("FAILED:\n" + (failed.isEmpty ? "  (none)" : failed.map { "  - " + $0 }.joined(separator: "\n")))
        print("Screenshots: " + shots.path)
        print("\nTeammateNamesShotsTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }

    /// Writes an OpenRouter teammate's name straight into a closed SQLite library, as a library
    /// saved before Beta 15 could hold it. Test only: the store itself refuses duplicate names.
    static func writeOlderLibraryName(_ library: URL, seat id: String, name: String) throws {
        let database = try LibraryDatabase(url: LibraryLayout.singleDatabaseURL(library.appendingPathComponent("SQLite Library", isDirectory: true)))
        guard var root = try database.meta("workspace") as? [String: Any], var preferences = root["preferences"] as? [String: Any],
              var seats = preferences["openRouterSeats"] as? [[String: Any]],
              let i = seats.firstIndex(where: { ($0["id"] as? String)?.caseInsensitiveCompare(id) == .orderedSame }) else { throw nativeFailure("No such OpenRouter teammate in the library's settings.") }
        seats[i]["name"] = name; preferences["openRouterSeats"] = seats; root["preferences"] = preferences
        try database.setMeta("workspace", root)
    }
    @MainActor static func useLibrary(_ library: URL) {
        SetupModel.folderOverride = library.appendingPathComponent("Setup", isDirectory: true)
        AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
        UserIdentity.invalidate()
    }
    @MainActor fileprivate static func open(_ library: URL) -> ConversationStore {
        let environment = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in FixtureTransport(agent) }, environment: environment, workspaceSandbox: environment, sqlite: true)
        store.openRouter = fixtureRouter()
        return store
    }

    /// Starts this test executable again as a new process on the same library, with its own
    /// synthetic root, and reads what it reports.
    /// A synthetic root for the reopened processes, made before the library: marker, Home and
    /// tmp only at the top, as a fresh test root must be.
    static func makeReopenRoot(_ base: URL) throws -> (root: URL, token: String) {
        let files = FileManager.default, root = base.appendingPathComponent("reopen"), token = UUID().uuidString
        for place in [root, root.appendingPathComponent("Home"), root.appendingPathComponent("tmp")] {
            try files.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard files.createFile(atPath: root.appendingPathComponent(TestIsolation.markerName).path, contents: Data(TestIsolation.marker(token: token).utf8), attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        return (root, token)
    }

    /// Starts this test executable again as a new process on the same library, in the synthetic
    /// root that holds it, and reads what it reports. Anything an earlier process left at the
    /// root's top is moved into its tmp first (moved, never deleted), so the root is fresh again.
    @MainActor static func runChild(_ stage: String, library: URL, reopen: (root: URL, token: String), extra: [String: String] = [:]) throws -> (status: Int32, result: [String: Any]) {
        let files = FileManager.default
        let childRoot = reopen.root
        // Each process gets its own token (its isolation probe is named by it).
        let token = UUID().uuidString
        let marker = childRoot.appendingPathComponent(TestIsolation.markerName)
        try Data(TestIsolation.marker(token: token).utf8).write(to: marker)
        let out = childRoot.appendingPathComponent("tmp/child-\(stage).json")
        let allowed: Set<String> = [TestIsolation.markerName, "Home", "tmp"]
        for entry in (try files.contentsOfDirectory(atPath: childRoot.path)) where !allowed.contains(entry) {
            try files.moveItem(at: childRoot.appendingPathComponent(entry), to: childRoot.appendingPathComponent("tmp/left-before-\(stage)-" + entry))
        }
        var environment = ProcessInfo.processInfo.environment
        environment["TEAMMATE_NAMES_STAGE"] = stage
        environment["TEAMMATE_NAMES_LIBRARY"] = library.path
        environment["TEAMMATE_NAMES_OUT"] = out.path
        environment["TEAMMATE_NAMES_FIXTURE"] = Fixture.folder.path
        for (key, value) in extra { environment[key] = value }
        if environment["SILKWIRE_ISOLATED_ROOT"] != nil {
            environment["SILKWIRE_ISOLATED_ROOT"] = childRoot.path; environment["SILKWIRE_ISOLATED_TOKEN"] = token
            environment["HOME"] = childRoot.appendingPathComponent("Home").path; environment["CFFIXED_USER_HOME"] = environment["HOME"]
            environment["TMPDIR"] = childRoot.appendingPathComponent("tmp").path + "/"; environment["SILKWIRE_DEV_DATA"] = childRoot.appendingPathComponent("Library").path
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        process.environment = environment
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        print("---- child \(stage) (pid \(process.processIdentifier)) ----\n" + String(decoding: output, as: UTF8.self) + "---- end child \(stage), exit \(process.terminationStatus) ----")
        let result = (try? Data(contentsOf: out)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return (process.terminationStatus, result)
    }

    /// The reopened Silkwire, in its own process.
    @MainActor static func child(_ stage: String) throws {
        let env = ProcessInfo.processInfo.environment
        let library = URL(fileURLWithPath: env["TEAMMATE_NAMES_LIBRARY"]!, isDirectory: true)
        Fixture.folder = URL(fileURLWithPath: env["TEAMMATE_NAMES_FIXTURE"]!, isDirectory: true)
        Fixture.signedIn = ["claude", "grok", "codex"]
        useLibrary(library)
        var result: [String: Any] = ["pid": getpid(), "stage": stage]
        func finish() throws { try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]).write(to: URL(fileURLWithPath: env["TEAMMATE_NAMES_OUT"]!)) }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func wait(_ seconds: Double = 20, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        let store = open(library)
        defer { store.shutdown() }
        result["storageError"] = store.storageError ?? ""
        switch stage {
        case "midsetup":
            OnboardingView.testInstalled = { Fixture.present($0) }
            OnboardingView.testConnector = { FixtureSignIn() }
            let driver = OnboardingTestDriver(); OnboardingView.testDriver = driver
            let window = NSWindow(contentRect: offscreenRect(width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel()))
            window.orderBack(nil)
            _ = wait { driver.read != nil }
            for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            if let r = driver.read?() {
                result["step"] = r.step.key; result["nameFields"] = r.nameFields; result["givenNames"] = r.givenNames; result["caption"] = r.caption
            }
            window.contentView = nil; window.orderOut(nil)
        case "after":
            let first = env["TEAMMATE_NAMES_FIRST"]!, second = env["TEAMMATE_NAMES_SECOND"]!
            let firstRoom = UUID(uuidString: env["TEAMMATE_NAMES_FIRST_ROOM"]!)!, secondRoom = UUID(uuidString: env["TEAMMATE_NAMES_SECOND_ROOM"]!)!
            result["firstName"] = store.openRouterSeat(first)?.name ?? ""; result["secondName"] = store.openRouterSeat(second)?.name ?? ""
            result["claude"] = SeatNames.name("claude"); result["grok"] = store.preferences.grok.name
            func describe(_ id: UUID) -> String {
                guard let room = store.savedConversation(id) else { return "missing" }
                return (room.focusedAgent ?? "none") + "|" + room.messages.filter { $0.author == ReplyScroll.userAuthor }.map(\.text).joined(separator: ",")
            }
            result["firstRoom"] = describe(firstRoom); result["secondRoom"] = describe(secondRoom)
            let state = SetupModel().state
            result["completed"] = state.completed; result["drafts"] = state.teammateNames == nil && state.newOpenRouterName == nil
            // Liora's own one-on-one: one turn to the fake OpenRouter, inspected (her reply is not graded).
            let before = FakeRouter.chats.count
            store.setDraft("liora-after-relaunch-canary", for: secondRoom); store.send(in: secondRoom)
            _ = wait { FakeRouter.chats.count > before && store.openRouterTurns[secondRoom] == nil }
            let lines = FakeRouter.chats.dropFirst(before).first.map(FakeRouter.lines) ?? []
            let system = lines.first?["content"] ?? ""
            result["lioraSystem"] = system
            result["lioraIdentity"] = lines.first?["role"] == "system" && system.contains(TeammateIdentity.label + ": " + #"{"name":"Liora","seat":""# + second + #""}"#)
            result["lioraNoInstruction"] = !lines.contains { ($0["content"] ?? "").contains("You are Liora") }
            let all = lines.map { $0["content"] ?? "" }.joined(separator: "\n")
            result["lioraHistory"] = all.contains("second-chatgpt-room-canary") && all.contains("liora-after-relaunch-canary") && !all.contains("first-chatgpt-room-canary")
        default: break
        }
        try finish()
    }
}
