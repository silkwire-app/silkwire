import AppKit
import Combine
import Foundation
import SwiftUI

// onboarding-picker-1 (Dec 13 2026): Welcome → Your name → Add a teammate → Connect → Your project
// (optional), the one Add a teammate picker, the provider states drawn honestly, a first chat with no
// Project, folder or grant that saves and reopens, step 5's project fields, and Exit setup vs
// interruption. Beta 14 onboarding polish (Dec 13 MacBook run): five numbered steps, one "Continue"
// from Connect, "Connect <name>" once an app is found.
// Offline synthetic libraries only; the provider layer is a fake (CC2 owns the real one).

@MainActor private final class PickerTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var sends = 0
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-picker-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Self.sends += 1 }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

/// The provider layer, faked: states set by the test, actions recorded.
@MainActor private final class FakeProviders: ProviderSetupSource {
    var states: [SetupProvider: ProviderSetupState] = [:]
    var connected: [SetupProvider] = []
    var cancelled: [SetupProvider] = []
    var detected = 0
    let subject = PassthroughSubject<Void, Never>()
    var changed: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    func state(_ provider: SetupProvider) -> ProviderSetupState { states[provider] ?? .notFound }
    func detect() { detected += 1 }
    func connect(_ provider: SetupProvider) { connected.append(provider) }
    func cancel(_ provider: SetupProvider) { cancelled.append(provider) }
    func continueChoice(_ provider: SetupProvider) {}
    var listMembers: [String] { states.values.flatMap(\.seats).map(\.agent) }
    var installConsent: ConnectorInstallPlan? { nil }
    func confirmInstall() {}
    func declineInstall() {}
}

@main struct OnboardingPickerTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        let files = FileManager.default
        let base = SilkwireTemporary.directory.appendingPathComponent("OnboardingPicker-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        func spin(_ seconds: Double = 0.15) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func wait(_ label: String, _ ready: () -> Bool) {
            let stop = Date().addingTimeInterval(8)
            while !ready(), Date() < stop { spin(0.05) }
            check(ready(), label)
        }
        let claude = ProviderSeat(agent: "claude", name: "Claude"), codex = ProviderSeat(agent: "codex", name: "Codex")

        // MARK: Pure rules

        check(SetupProvider.grok.maker == "SpaceXSI" && TeammateDirectory.groups(["grok"]).first?.provider == "SpaceXSI", "Grok has the same company in setup and Settings > Teammates")
        check(ProjectLocation.noAccess == "Configured · access not granted", "a configured destination alone carries no grant")

        let found: [SetupProvider: ProviderSetupState] = [.claude: .found(note: nil), .chatGPT: .notFound, .grok: .ready([ProviderSeat(agent: "grok", name: "Grok")]), .openRouter: .notFound]
        check(TeammatePickerRules.preselected(found, context: .setup) == [.claude, .grok], "setup preselects what was found or is ready")
        check(TeammatePickerRules.preselected(found, context: .teammates).isEmpty, "the picker from Teammates preselects nothing")
        let none: [SetupProvider: ProviderSetupState] = Dictionary(uniqueKeysWithValues: SetupProvider.allCases.map { ($0, .notFound) })
        check(TeammatePickerRules.preselected(none, context: .setup).isEmpty, "nothing found means nothing selected")
        check(TeammatePickerRules.accountLinks.map(\.familiarName) == ["ChatGPT", "Claude", "Grok", "OpenRouter"], "homepage links are A–Z")
        check(TeammatePickerRules.accountLinks.map { $0.homepage.absoluteString } == ["https://chatgpt.com", "https://claude.ai", "https://grok.com", "https://openrouter.ai"], "each link goes to its own homepage")
        check(TeammatePickerRules.noAccountTitle == "Don't have an account yet?", "links sit under \"Don't have an account yet?\"")
        check(SetupProvider.allCases.map(\.familiarName) == ["Claude", "ChatGPT", "Grok", "OpenRouter"], "the picker offers Claude, ChatGPT, Grok and OpenRouter by familiar names")
        check(SetupProvider.allCases.map { TeammatePickerRules.card($0).name }.allSatisfy { !["Claude Code", "Codex", "Grok Build"].contains($0) }, "picker cards never use tool names")
        check(SetupProvider.allCases.allSatisfy { ($0.tool ?? "") .isEmpty || ProviderRowCopy.details($0).contains($0.tool!) }, "tool names are explained on the Connect step's details")
        check(TeammatePickerRules.badge(.claude, .found(note: nil)).text == "Found on this Mac" && !TeammatePickerRules.badge(.claude, .found(note: nil)).ready, "found is not shown as ready")
        check(TeammatePickerRules.badge(.claude, .ready([claude])).ready, "only ready is green")

        for first in SetupProvider.allCases {
            let order = [first] + SetupProvider.allCases.filter { $0 != first }
            let seat = ProviderSeat(agent: first == .openRouter ? "openrouter-" + UUID().uuidString.lowercased() : first.rawValue, name: first.familiarName)
            for state: ProviderSetupState in [.found(note: nil), .notFound, .checking, .connecting("Busy"), .problem("Retry"), .reconnectNeeded([seat])] {
                let plan = SetupFlow.connectPlan(selected: order, states: [first: state])
                check(!plan.enabled && plan.title == "Continue" && !plan.reason.isEmpty, "\(first) first, \(state) never offers a shared login")
            }
            let plan = SetupFlow.connectPlan(selected: Array(order.prefix(3)), states: [first: .ready([seat]), order[1]: .connecting("Busy")])
            check(plan.enabled && plan.title == "Continue" && plan.reason == "1 of 3 connected. You can connect the others later." && plan.seats == [seat], "\(first) first, only ready carries forward")
        }
        check(SetupFlow.actionTitle(.claude, .found(note: nil)) == "Connect Claude" && SetupFlow.actionTitle(.chatGPT, .problem("Retry"), appHere: true) == "Connect ChatGPT", "provider actions stay on the cards")
        check(SetupFlow.actionTitle(.chatGPT, .problem("Couldn't install."), appHere: false) == "Set up ChatGPT", "a failed install (no app): \"Set up ChatGPT\"")
        check(AddTeammatePage.buttonTitle(.chatGPT, state: .found(note: nil)) == "Connect ChatGPT" && AddTeammatePage.buttonTitle(.grok, state: .notFound) == "Set up Grok",
              "Settings › Add a teammate says the same: Connect once found, Set up otherwise")
        let both = SetupFlow.connectPlan(selected: [.claude, .chatGPT], states: [.claude: .ready([claude]), .chatGPT: .ready([codex])])
        check(both.enabled && both.seats == [claude, codex] && both.reason == "2 of 2 connected.", "all ready continue together")
        check(!SetupFlow.connectPlan(selected: [], states: none).enabled, "no picks cannot continue")
        let onList: [SetupProvider: ProviderSetupState] = [.claude: .reconnectNeeded([claude]), .chatGPT: .setupNeeded([codex], "Needs sign-in"), .grok: .added([ProviderSeat(agent: "grok", name: "Grok")]), .openRouter: .notFound]
        check(TeammatePickerRules.preselected(onList, context: .setup) == [.claude, .chatGPT, .grok], "setup preselects everyone already on the list, signed out or not")
        check(onList.values.allSatisfy { !$0.isReady } && SetupFlow.readySeats(selected: [.claude, .chatGPT, .grok], states: onList).isEmpty, "on the list is not ready: nobody joins the first room until connected")
        check(SetupFlow.actionTitle(.claude, onList[.claude]!) == "Reconnect Claude", "the card offers reconnect")
        check(TeammatePickerRules.badge(.chatGPT, onList[.chatGPT]!).text == "Needs sign-in" && TeammatePickerRules.badge(.grok, onList[.grok]!).text == "On your team", "setup needed shows the provider layer's words; added reads On your team")
        check(SetupFlow.connectPlan(selected: [.claude, .chatGPT], states: [.claude: .reconnectNeeded([claude]), .chatGPT: .ready([codex])]).seats == [codex], "only ready teammates join")
        check(SetupFlow.roomTitle([claude]) == "Claude · one on one" && SetupFlow.roomTitle([claude, codex]) == "Group chat", "room titles")

        check(SetupStep.numbered.map(\.label) == ["Welcome", "Your name", "Add a teammate", "Connect", "Your project (optional)"], "five steps: Welcome → Your name → Add a teammate → Connect → Your project (optional)")
        check(SetupStep(key: "purpose") == .team && SetupStep(key: "accounts") == .connect && SetupStep(key: "hello") == .connect && SetupStep(key: "folder") == .project,
              "older saved steps reopen at the step that replaced them")
        let welcome = SetupCopy.welcomeTitle + SetupCopy.welcomeBody
        // Beta 16 polish: Jason's welcome copy names the apps in one line of its own
        // ("ChatGPT, Claude, Grok, and more."); the title and body still name no one.
        check(!SetupProvider.allCases.contains { welcome.contains($0.familiarName) || welcome.contains($0.maker) }, "no names in the welcome title and body")
        check(SetupCopy.welcomeProviders == "ChatGPT, Claude, Grok, and more.", "the apps are named in their own line")
        check(TeammateDirectory.provider("grok") == "SpaceXSI" && SetupProvider.grok.maker == "SpaceXSI", "SpaceXSI in Settings and setup")
        check(SetupCopy.nameGreeting == "This is how your agents will greet you.", "name screen greeting line")
        check(SetupCopy.nameSharing.contains("model providers receive your name") && SetupCopy.nameSharing.contains("Settings") && !SetupCopy.nameSharing.contains("About you"),
              "name screen says who receives the name and where to change it; no About you (setup hasn't asked for it)")
        check(SetupCopy.initials("John Smith") == "J" && SetupCopy.initials("  avery ") == "A" && SetupCopy.initials("") == "Y", "no photo: the first initial")
        check(SetupCopy.caption(teammates: [], folder: nil).isEmpty, "no premature \"Pick a teammate\" text")
        let sources = try ["Onboarding.swift", "OnboardingKit.swift", "SetupFirstConversation.swift", "TeammatePicker.swift", "FirstChat.swift"].map {
            try String(contentsOf: URL(fileURLWithPath: ProcessInfo.processInfo.environment["SILKWIRE_SOURCE_CHECKOUT"] ?? files.currentDirectoryPath, isDirectory: true).appendingPathComponent("Sources/Silkwire/" + $0), encoding: .utf8)
        }.joined()
        check(!sources.contains("Nothing changes on your Mac without your OK"), "the blanket Mac safety promise is gone")
        check(!sources.contains("My first project"), "the placeholder project name is gone")
        check(!sources.contains("Pick a teammate to get started"), "the premature \"Pick a teammate\" caption is gone")
        check(!sources.contains("\"Set up later\""), "\"Set up later\" is gone")
        check(!sources.contains("\"Continue setup\""), "\"Continue setup\" is gone: Connect has one Continue")
        check(!sources.contains("Change it any time in Settings › About you"), "the name step's photo line doesn't mention About you either")
        check(sources.contains("SetupWeb.thread(ready: !dashed)") && SetupWeb.thread(ready: true).color == SetupColors.success && SetupWeb.thread(ready: false).color == SetupColors.pending
              && SetupWeb.thread(ready: true).style.dash.isEmpty && !SetupWeb.thread(ready: false).style.dash.isEmpty,
              "legend samples are drawn by the same rule as the threads: green solid, teal dashed")

        // MARK: Libraries: reminder rules, the driven window, Start chatting saved and reopened

        for sql in [false, true] {
            let tag = sql ? "SQLite" : "JSON"
            let root = base.appendingPathComponent(tag, isDirectory: true)
            let library = root.appendingPathComponent("Library", isDirectory: true)
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            SetupModel.folderOverride = library.appendingPathComponent("Setup")
            AgentBriefing.folderOverride = library.appendingPathComponent("About You")
            defer { SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil; OnboardingView.testDriver = nil; OnboardingView.testProviders = nil }
            func open(_ directory: URL) -> ConversationStore {
                let own = WorkspaceEnvironment(staging: true, library: directory)
                return ConversationStore(directory: directory, transportFactory: { _, _ in PickerTransport() }, environment: own, workspaceSandbox: own, sqlite: sql)
            }
            var store: ConversationStore? = open(library)
            check(store?.storageError == nil && store.map { $0.isBootstrapRoom($0.conversation) } == true, "fresh library opens on its hidden starter (\(tag))")

            let setup = SetupModel()
            check(!setup.showsReminder && !setup.startedUnfinished, "first welcome: no \"Finish setting up\" anywhere (\(tag))")
            check(setup.shouldAutoPresent(store!), "a new library opens setup (\(tag))")

            let fake = FakeProviders()
            fake.states = none
            OnboardingView.testProviders = { _ in fake }
            var driver: OnboardingTestDriver? = OnboardingTestDriver()
            OnboardingView.testDriver = driver
            func mount() -> (NSWindow, NSHostingView<OnboardingView>) {
                let frame = NSRect(x: -40_000, y: -40_000, width: 960, height: 640)
                let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: OnboardingView(store: store!, setup: setup))
                host.frame = NSRect(origin: .zero, size: frame.size)
                window.contentView = host; window.orderBack(nil); spin()
                return (window, host)
            }
            func unmount(_ mounted: inout (NSWindow, NSHostingView<OnboardingView>)?) {
                mounted?.0.contentView = nil; mounted?.0.orderOut(nil); mounted = nil; spin()
            }
            var window: (NSWindow, NSHostingView<OnboardingView>)? = mount()
            wait("setup window registers its controls (\(tag))") { driver?.read != nil }
            var reading = driver!.read!()
            check(reading.step == .welcome && reading.eyebrow == "STEP 1 OF 5 · WELCOME" && reading.primaryTitle == "Let's set up your room", "first welcome has no \"Finish setting up\" (\(tag))")
            check(fake.detected > 0, "setup asks the provider layer to detect, read-only (\(tag))")
            driver?.primary?()
            driver?.setName?("Avery Quinn")
            driver?.primary?()
            reading = driver!.read!()
            check(reading.step == .team && setup.userName == "Avery Quinn", "name saved, on to Add a teammate (\(tag))")
            check(reading.picks.isEmpty && !reading.primaryEnabled && reading.reason == "Pick a teammate to continue", "nothing found: nothing selected, and the reason says what to do (\(tag))")
            driver?.toggle?(.claude); driver?.toggle?(.chatGPT)
            reading = driver!.read!()
            check(reading.primaryEnabled && SetupModel().state.teammates == ["claude", "codex"], "picks save as they change, so an interruption keeps them (\(tag))")
            driver?.primary?()
            reading = driver!.read!()
            check(reading.step == .connect && reading.primaryTitle == "Continue" && !reading.primaryEnabled && reading.reason != nil, "disabled Continue explains why (\(tag))")
            driver?.primary?()
            check(fake.connected.isEmpty && driver?.read?().step == .connect, "disabled primary cannot start login")
            driver?.setUp?(.claude)
            check(fake.connected == [.claude], "Set up runs the provider layer's own flow (\(tag))")

            // Interruption: the window goes away without Exit. Setup reopens where it was.
            unmount(&window)
            check(!SetupModel().state.dismissed && SetupModel().shouldAutoPresent(store!), "an interruption leaves setup to reopen on relaunch (\(tag))")
            check(SetupModel().startedUnfinished, "the reminder may show after an interruption (\(tag))")
            window = mount()
            wait("setup reopens (\(tag))") { driver?.read?().step == .connect }
            reading = driver!.read!()
            check(reading.picks == [.claude, .chatGPT] && reading.name == "Avery Quinn", "progress intact after the interruption (\(tag))")
            check(reading.eyebrow.hasPrefix("FINISH SETTING UP"), "\"Finish setting up\" on return to unfinished setup (\(tag))")

            // Exit setup: stays exited on relaunch.
            if sql, let window,
               let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.0.windowNumber,
                    context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13) {
                let handled = window.0.performKeyEquivalent(with: event)
                spin()
                check(handled && SetupModel().state.dismissed, "Command-W invokes Exit setup")
            } else {
                driver?.exit?()
            }
            check(SetupModel().state.dismissed && !SetupModel().shouldAutoPresent(store!), "Exit setup stays exited on relaunch (\(tag))")
            unmount(&window)

            // Back in from the sidebar: progress intact; one ready → Start chatting with Claude.
            fake.states[.claude] = .ready([claude]); fake.states[.chatGPT] = .found(note: nil)
            window = mount()
            wait("setup reopens after Exit (\(tag))") { driver?.read?().step == .connect }
            check(!SetupModel().state.dismissed, "opening setup again clears the earlier Exit (\(tag))")
            reading = driver!.read!()
            check(reading.primaryTitle == "Continue" && reading.primaryEnabled && reading.secondaryTitles == ["Back"], "one ready: one Continue, no \"Continue setup\" (\(tag))")
            check(reading.states[.chatGPT] == .found(note: nil), "the found-only provider is drawn as found, not connected (\(tag))")

            fake.states[.chatGPT] = .ready([codex])
            reading = driver!.read!()
            check(reading.primaryTitle == "Continue" && reading.primaryEnabled && reading.reason == "2 of 2 connected.", "everyone ready, no recipient picker (\(tag))")

            // Continue → step 5: folder, optional name, optional description revealed after a name. Back keeps entries.
            driver?.primary?()
            reading = driver!.read!()
            check(reading.step == .project && !reading.showsDescription && reading.eyebrow.hasSuffix("STEP 5 OF 5 · YOUR PROJECT (OPTIONAL)"), "Continue shows step 5 of 5, description hidden until a name (\(tag): \(reading.eyebrow))")
            check(reading.primaryEnabled && reading.primaryTitle == "Start chatting", "skipping every optional field is valid (\(tag))")
            driver?.setProjectName?("Field Notes")
            check(driver!.read!().showsDescription, "\"What should your agents know about this project?\" appears after a name (\(tag))")
            driver?.setPurpose?("A small field guide.")
            spin()
            unmount(&window)
            window = mount()
            reading = driver!.read!()
            check(reading.step == .project && reading.projectName == "Field Notes" && reading.purpose == "A small field guide." && SetupModel().state.readyTeam == ["claude", "codex"], "interruption restores in-progress project fields and recipients (\(tag))")
            check(SetupModel().state.resumeStep == "project" && SetupModel.resume(SetupModel().state, hasName: true) == .project, "step 5 is saved, so a relaunch resumes at step 5 (\(tag))")
            driver?.back?()
            check(driver!.read!().step == .connect, "Back goes to Connect (\(tag))")
            driver?.primary?()
            reading = driver!.read!()
            check(reading.step == .project && reading.projectName == "Field Notes" && reading.purpose == "A small field guide." && reading.showsDescription, "Back preserves the entries (\(tag))")
            driver?.setProjectName?("")
            check(!driver!.read!().showsDescription, "clearing the name hides the description again (\(tag))")

            // Skip step 5 (Start chatting with nothing filled in): no folder, no grant, nothing sent.
            PickerTransport.sends = 0
            driver?.primary?()
            wait("Start chatting completes (\(tag))") { SetupModel().state.completed }
            unmount(&window)
            let room = store!.conversation
            let project = store!.activeProject
            check(room.title == "Group chat" && room.focusedAgent == nil && Set(room.roomMembers ?? []) == ["claude", "codex"], "every ready teammate is in the first room (\(tag))")
            check(Set(store!.targets) == ["claude", "codex"], "everyone ready is addressed (\(tag))")
            check(project?.connectedFolders.isEmpty == true && project?.destination == nil && store!.preferences.projectsHome == nil, "no folder and no grant (\(tag))")
            check(store!.conversations.count == 1 && !store!.isBootstrapRoom(room), "the starter became the room: no empty room left behind (\(tag))")
            check(room.messages.isEmpty && PickerTransport.sends == 0, "opening the room sent nothing (\(tag))")
            check(!SetupModel().showsReminder, "finished setup shows no reminder (\(tag))")

            // Quit and reopen: the conversation comes back, and nothing asks for folder access.
            let roomID = room.id
            store?.shutdown(); store = nil; spin()
            let reopened = root.appendingPathComponent("Reopened", isDirectory: true)
            try files.copyItem(at: library, to: reopened)
            try? files.removeItem(at: reopened.appendingPathComponent(".conversation.lock"))
            let again = open(reopened)
            check(again.storageError == nil && again.conversation.id == roomID, "the first chat reopens after quit (\(tag)) · error \(again.storageError ?? "none") · title \(again.conversation.title) · rooms \(again.conversations.map(\.title))")
            check(Set(again.targets) == ["claude", "codex"] && Set(again.conversation.roomMembers ?? []) == ["claude", "codex"], "members and recipients survive (\(tag))")
            check(again.activeProject?.connectedFolders.isEmpty == true && again.preferences.projectsHome == nil, "reopening needs no folder access: nothing to resolve (\(tag))")
            again.shutdown()
            OnboardingView.testDriver = nil; driver = nil
        }

        // MARK: One ready teammate; the named project from step 5

        for sql in [false, true] {
            let tag = sql ? "SQLite" : "JSON"
            let library = base.appendingPathComponent("Solo-" + tag, isDirectory: true)
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            let environment = WorkspaceEnvironment(staging: true, library: library)
            let store = ConversationStore(directory: library, transportFactory: { _, _ in PickerTransport() }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            check(!store.startFirstChat(seats: [claude, codex], recipients: []), "several with no recipient is refused (\(tag))")
            check(store.isBootstrapRoom(store.conversation), "a refused start changes nothing (\(tag))")
            check(store.startFirstChat(seats: [claude], recipients: []), "one ready: a one-on-one (\(tag))")
            check(store.conversation.focusedAgent == "claude" && store.targets == ["claude"] && store.conversation.title == "Claude · one on one", "the one-on-one is its own recipient (\(tag))")
            store.shutdown()

            let named = base.appendingPathComponent("Named-" + tag, isDirectory: true)
            try files.createDirectory(at: named, withIntermediateDirectories: true)
            let env2 = WorkspaceEnvironment(staging: true, library: named)
            let second = ConversationStore(directory: named, transportFactory: { _, _ in PickerTransport() }, environment: env2, workspaceSandbox: env2, sqlite: sql)
            check(second.startFirstProject(name: "  ", brief: nil, home: nil, seats: [claude], recipients: []) != nil, "a blank project name is not a project (\(tag))")
            check(second.startFirstProject(name: "Field Notes", brief: "A small field guide.", home: nil, seats: [claude, codex], recipients: ["claude"]) == nil, "step 5 with a name makes the project (\(tag))")
            check(second.activeProject?.name == "Field Notes" && second.activeProject?.brief == "A small field guide." && second.targets == ["claude"], "name, description and recipient carried (\(tag))")
            check(second.projects.count == 1 && second.activeProject?.connectedFolders.isEmpty == true, "the unused container is retired; no grant made (\(tag))")
            second.shutdown()
        }

        print("\(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
