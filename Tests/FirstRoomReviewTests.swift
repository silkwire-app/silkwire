import AppKit
import SwiftUI
import Foundation

@MainActor private final class ReviewSeat: NativeAgentTransport {
    static var deliveries: [(agent: String, body: String)] = []
    let agent: String
    init(_ agent: String) { self.agent = agent }
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "fixture-" + UUID().uuidString)
        identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.deliveries.append((agent, text))
        eventHandler?(.delta("Receipt from " + agent + " for violet lighthouse."))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        ConnectionDetail(agent: agent, installed: true, signedIn: true, account: "fixture",
                         model: "fixture", effort: "default", speed: "default", permissions: "none",
                         usage: [], models: [], accountStatus: .confirmed)
    }
}

@MainActor private final class ReviewLogin: SetupSignInConnector {
    var starts: [String] = []
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        starts.append(provider)
        Task { @MainActor in ended(.confirmed) }
        return (true, "")
    }
    func cancel() {}
}

private final class ReviewRouter: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) private static var count = 0
    static var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response: String
        if request.url?.path == "/api/v1/models/user" {
            response = #"{"data":[{"id":"demo/reader","name":"Reader","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#
        } else {
            Self.lock.lock(); Self.count += 1; Self.lock.unlock()
            response = #"{"id":"gen-test","model":"demo/reader","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Router saw the violet lighthouse."}}],"usage":{"prompt_tokens":5,"completion_tokens":6,"cost":0.0001}}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct FirstRoomReviewTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        var failures = 0
        for sql in [false, true] {
            for first in SetupProvider.allCases {
                let scenario = first.familiarName + " first"
                let tag = (sql ? "SQLite " : "JSON ") + scenario
                func check(_ ok: Bool, _ label: String) {
                    if !ok { failures += 1 }
                    print(ok ? "PASS" : "FAIL", tag, label)
                }
                func spin(_ seconds: Double = 0.1) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
                func wait(_ condition: () -> Bool) -> Bool {
                    let end = Date().addingTimeInterval(8)
                    while !condition(), end > Date() { spin(0.04) }
                    return condition()
                }
                let root = SilkwireTemporary.directory.appendingPathComponent(tag)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                SetupModel.folderOverride = root.appendingPathComponent("Setup")
                AgentBriefing.folderOverride = root.appendingPathComponent("About You")
                UserIdentity.invalidate()
                let env = WorkspaceEnvironment(staging: true, library: root)
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [ReviewRouter.self]
                var keys: [UUID: String] = [:]
                let router = OpenRouterClient(session: URLSession(configuration: config), read: { keys[$0] ?? "" }, write: { keys[$0] = $1 })
                func open() -> ConversationStore {
                    let store = ConversationStore(directory: root, transportFactory: { agent, _ in ReviewSeat(agent) }, environment: env, workspaceSandbox: env, sqlite: sql)
                    store.openRouter = router
                    return store
                }
                let login = ReviewLogin()
                OnboardingView.testInstalled = { _ in true }
                OnboardingView.testConnector = { login }
                ReviewSeat.deliveries = []
                let routerBefore = ReviewRouter.calls
                let withRouter = first == .openRouter || first == .grok
                let starter = "Violet lighthouse " + UUID().uuidString
                var expected: [Message] = []
                var roomID = UUID()
                var wanted = Set(["claude", "codex", "grok"])
                autoreleasepool {
                    let store = open()
                    defer { store.shutdown() }
                    let setup = SetupModel()
                    let driver = OnboardingTestDriver()
                    driver.order = [first] + SetupProvider.allCases.filter { $0 != first }
                    OnboardingView.testDriver = driver
                    let window = NSWindow(contentRect: NSRect(x: -40000, y: -40000, width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = NSHostingView(rootView: OnboardingView(store: store, setup: setup))
                    window.orderBack(nil)
                    defer { OnboardingView.testDriver = nil; window.contentView = nil; window.orderOut(nil); window.close() }
                    guard wait({ driver.read != nil }) else { check(false, "mount"); return }
                    driver.primary!(); driver.setName!("Rowan"); driver.primary!(); spin()
                    check(driver.read!().picks == [.claude,.chatGPT,.grok] && store.addedTeammates.isEmpty && login.starts.isEmpty, "detection selects installed tools and adds nobody")
                    if withRouter { driver.toggle!(.openRouter) }
                    driver.primary!(); spin()
                    func pressReturn() -> Bool {
                        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
                        return window.performKeyEquivalent(with: key)
                    }
                    spin(0.3)
                    check(setup.state.teammates.first == first.rawValue && driver.read!().heading == "Connect your teammates", "top card, shared heading neutral")
                    driver.primary!()
                    _ = pressReturn()
                    spin(0.3)
                    check(driver.read!().step == .connect && !driver.read!().primaryEnabled && login.starts.isEmpty && store.addedTeammates.isEmpty && window.attachedSheet == nil, "disabled Continue and Return never start sign-in")
                    let order = driver.order!.filter { $0 != .openRouter }
                    for provider in order {
                        driver.setUp!(provider)
                        check(wait { !store.connectionsLoading && driver.read!().states[provider]?.isReady == true }, "ready " + provider.familiarName)
                    }
                    check(Set(store.sidebarTeam(store.activeProject!)) == wanted, "confirmed teammates appear during setup, including Grok")
                    check(login.starts == ["grok"], "signed-in Claude and ChatGPT need no login")
                    if withRouter {
                        let sheet = OpenRouterSetupModel(store: store)
                        sheet.key = "offline-" + UUID().uuidString
                        sheet.name = "Reader"; sheet.job = "Reads."
                        sheet.browse()
                        guard wait({ sheet.canSave }), sheet.save(createRoom: false), let seat = store.preferences.openRouterSeats?.first else {
                            check(false, "OpenRouter sheet save " + sheet.problem); return
                        }
                        wanted.insert(seat.agent)
                        check(driver.read!().states[.openRouter]?.isReady == true && store.isBootstrapRoom(store.conversation), "OpenRouter ready without a separate room")
                    }
                    let chosen = wanted
                    check(driver.read!().primaryEnabled && driver.read!().primaryTitle == "Continue", "all ready can continue")
                    spin(0.3)
                    if sql { check(pressReturn(), "Return handled by Continue") } else { driver.primary!() }
                    spin(0.3)
                    check(login.starts == ["grok"] && window.attachedSheet == nil, "ready Continue and Return did not start another login")
                    check(driver.read!().step == .project && driver.read!().primaryTitle == "Start chatting", "step 5 of 5: Start chatting")
                    driver.primary!(); spin()          // Step 5 skipped: Start chatting
                    roomID = store.conversation.id
                    let connected = wait { !store.connecting && wanted.allSatisfy { store.seats[$0]?.state == "connected" } }
                    check(connected && Set(store.roomParticipants) == wanted && store.conversations.count == 1, "all connected in one room \(store.roomParticipants)")
                    let homes = Alexandria.homes(team: ConversationStore.liveTeam(store.activeProject!), pages: [])
                    check(LibrarySection.allCases.filter(\.isPersonHome) == homes, "section choices match the room's Homes")
                    check(Set(homes.map(\.rawValue)) == wanted.union(["jason"]), "each teammate has an Alexandria Home")
                    check(Set(store.targets) == chosen && store.conversation.messages.isEmpty && store.conversation.draft.isEmpty && ReviewSeat.deliveries.isEmpty && ReviewRouter.calls == routerBefore, "opening sends nothing and preserves recipients")
                    check(store.activeProject?.folderFreeChats == true && store.preferences.projectsHome == nil && store.activeProject?.connectedFolders.isEmpty == true && store.activeProject?.destination == nil, "no folder, project choice or grant")
                    store.setDraft(starter, for: roomID)
                    check(ReviewSeat.deliveries.isEmpty && ReviewRouter.calls == routerBefore, "typing sends nothing")
                    store.send()
                    check(wait { !store.busy && store.conversation.messages.count >= chosen.count + 1 && store.conversation.messages.last?.state == "completed" }, "replies arrive " + store.status)
                    let delivery = ReviewSeat.deliveries
                    let native = chosen.filter { !OpenRouterSeat.owns($0) }
                    check(Set(delivery.map(\.agent)) == native && delivery.count == native.count && delivery.allSatisfy { $0.body.contains(starter) && $0.body.contains(SlimBrief.conversationGuidance) } && ReviewRouter.calls - routerBefore == (withRouter ? 1 : 0), "exact first recipients after Send " + delivery.map(\.agent).description)
                    if !withRouter {
                        check(delivery.count == 3 && delivery[1].body.contains("Receipt from " + delivery[0].agent) && delivery[2].body.contains("Receipt from " + delivery[1].agent), "later recipients see earlier replies")
                    }
                    expected = store.conversation.messages
                    check(expected.count == chosen.count + 1 && expected.first?.text == starter && expected.first?.author == ReplyScroll.userAuthor && expected.dropFirst().allSatisfy { $0.text.contains("violet lighthouse") && $0.state == "completed" } && Set(expected.dropFirst().map(\.author)) == Set(chosen.compactMap { names[$0] }), "starter, reply texts and authors")
                }
                spin(0.3)
                let again = open()
                defer { again.shutdown() }
                let actual = again.conversation.messages
                check(again.storageError == nil && again.conversation.id == roomID && !expected.isEmpty && actual.map(\.text) == expected.map(\.text) && actual.map(\.author) == expected.map(\.author) && actual.map(\.id) == expected.map(\.id), "same library reopened with identical messages and authors " + (again.storageError ?? ""))
                check(again.activeProject?.folderFreeChats == true && again.activeProject?.connectedFolders.isEmpty == true && again.activeProject?.destination == nil && again.preferences.projectsHome == nil && !again.isBootstrapRoom(again.conversation) && again.conversations.contains { $0.id == roomID && !$0.archived } && Set(again.roomParticipants) == wanted, "findable in Chats without grants on reopen")
            }
        }
        if failures > 0 { exit(1) }
    }
}
