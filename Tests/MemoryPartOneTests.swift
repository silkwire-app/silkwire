import Foundation
import AppKit

// memory-part1: what Silkwire hands each provider's transport, turn by turn, for the scenarios in
// the brief (A–I, and J for fix-1). Real ConversationStore and NativeRoom; scripted Claude and Codex seats that prove
// a live session (as the real connectors do) and a stateless Grok seat (as the real Grok connector
// is). Every check reads the exact text a seat's transport was asked to send, never a simulated
// answer. Disposable libraries only, seeded with STAND-IN copies of real pages (Jason chose stand-ins;
// the live library is never opened). Builds against 6dfdce2f and cc2/memory-part1 alike, so the
// same checks show the before and the after.

@MainActor final class MP1Recorder {
    static var sent: [(agent: String, text: String)] = []
    static var sessions: [MP1Session] = []
    /// A scripted reply for (agent, prompt), or nil for "Noted."
    static var reply: ((String, String) -> String?)?
    static func count(_ agent: String) -> Int { sent.filter { $0.agent == agent }.count }
}

/// Claude and Codex: a connector that proves its live session (NativeContextRetention), so the
/// lean briefing sends "unchanged" pointers for standing sections it already delivered.
@MainActor final class MP1Session: NativeAgentTransport, NativeContextRetention {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var epoch = UUID().uuidString
    var retainedContextEpoch: String? { identity == nil ? nil : epoch }
    init(_ agent: String) { self.agent = agent; MP1Recorder.sessions.append(self) }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        epoch = UUID().uuidString
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    /// The provider compacted its context: nothing delivered before can be assumed.
    func compact() { epoch = UUID().uuidString }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        MP1Recorder.sent.append((agent, text))
        let reply = MP1Recorder.reply?(agent, text) ?? "Noted."
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3))
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() { identity = nil }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

/// Grok: like the real Grok connector, it proves nothing about its session (every turn is full).
@MainActor final class MP1Stateless: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        MP1Recorder.sent.append((agent, text))
        let reply = MP1Recorder.reply?(agent, text) ?? "Noted."
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3))
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

/// No screen: computer control is never used here.
@MainActor final class MP1Screen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("not used") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("not used") }
}

/// Stand-ins for the real pages (written from the brief; NOT copies of the live library).
enum MP1Pages {
    /// "Settled decisions": the Dec 14 logo entry sits at characters 439–616, as Codex found.
    static let settled = """
# Settled decisions

Jason's settled calls. Ask before reopening any of these; add new ones at the bottom of their month.

## November
- Nov 18: Midnight is the default dark theme. Ari stays grey in Midnight, no purple on the left rail.
- Nov 22: Work never blocks the conversation. Long jobs run in a one-on-one room or as a background job.
- Nov 30: Codex reviews every builder handoff before anything is installed. Always.

## December
- Dec 14: Company logos on the welcome card stay in full color. They fade in one at a time after the headline settles, 150 ms apart; no grayscale, no carousel, no hover effects.
- Dec 3: Beta builds reach testers only through the loading dock. No direct downloads, no links in chat.
- Dec 6: Grok keeps its own seat name. Renames happen in Settings › Teammates, never by a teammate.
- Dec 9: Alexandria is the team's long-term memory. Chat is not durable; decisions go on this page.
- Dec 11: Settings uses card pages like Teammates. No nested tabs.
- Dec 12: The welcome card animation plays once per launch and honours Reduce Motion: with it on, everything appears at once.
- Dec 16: First-run setup never asks for an API key before the user has seen a teammate answer.

## Standing
- Status first, details after. Plain English with the user; technical detail stays among the team.
- Nothing leaves the Mac without the user's OK: email, posts, public pages.

"""
    static let logoDecision = "- Dec 14: Company logos on the welcome card stay in full color. They fade in one at a time after the headline settles, 150 ms apart; no grayscale, no carousel, no hover effects."
    static let headline = ["“You and your agents.”", "“One room. Or many.”"]
    /// fix-1: the headline lives in a saved decision NOTE, not on the decisions page (as in the real library).
    static let headlineNote = "Welcome card headline: “You and your agents.” Second line: “One room. Or many.” No exclamation marks, no emoji, sentence case."

    static let updateTracker = """
# Update Tracker

Every build, what is in it, and where it stands. Newest first. Silkwire Staging only; the stable app is untouched.

## Beta 16 (Dec 16)
- Welcome card: animation polish, logos load faster, headline spacing tightened on small screens. In review with Codex.
- Picture delivery notice when an image is dropped on the composer. Merged.
- Memory sent with every dispatch is capped at 4,000 characters. No change this build.
- Installed from the loading dock on a clean Mac; first-run setup checked end to end.

## Beta 15 (Dec 12)
- Rehearsal library for first-run testing. Kept separate from the real library.
- Grok usage meter: needs a live check with a real account before it ships.
- Settings card pages for Teammates and Permissions. Shipped.
- Fixed: the room list jumped when a teammate renamed itself.

## Beta 14 (Dec 8)
- Sidebar usage by provider. Shipped.
- Day dividers with Today and Yesterday. Shipped.
- Codex review receipts filed in handoffs. Process, not app.

## Beta 13 (Dec 4)
- Ariadne bookmarks: star and the saved bar. Shipped.
- Allow once / allow for this job, bound to the asking room. Shipped.
- Known issue: Workbench list sometimes needs a second click.

## How to read this page
- "In review" means a builder handed it off and Codex has not approved it yet.
- "Shipped" means it is in the Staging app on the loading dock.
- Every line names the build; nothing here is a promise about the stable app.
"""

    static let onboardingLedger = """
# Onboarding findings ledger

What first-run testers hit, in the order they hit it. Each finding has an owner and a state.

- F-01: The welcome card took four seconds to appear on a cold launch. Owner Claude. Fixed in Beta 14.
- F-02: Testers read the headline but skipped the second line. Owner Jason. Open; copy question.
- F-03: Company logos flashed white before loading on slow disks. Owner Codex. Fixed in Beta 16.
- F-04: The Continue button stayed grey until every field was filled, even optional ones. Fixed.
- F-05: Two testers did not know which teammate answered first. Owner Eve. Open.
- F-06: The animation replayed after every sign-in. Owner Claude. Fixed in Beta 15.
- F-07: Install for me found claude in an unexpected folder and asked twice. Owner Codex. Fixed.
- F-08: Testers wanted to skip setup and look around first. Owner Jason. Open; product question.
- F-09: The permissions sheet used the word "grant" which confused two testers. Fixed.
- F-10: The first message box looked disabled in Midnight. Owner Claude. Fixed in Beta 16.

## Method
Five testers per round, screen recorded, no coaching. Findings are what testers did, not what they said.
"""

    static let ambulance = """
# Ambulance dispatch app

A separate idea, not part of Silkwire. Parked until Silkwire Beta ships.

## Background
A county EMS service asked whether a small app could replace their whiteboard and radio check-ins.
They run six units on two shifts. Dispatchers work from one room with two screens.

## What it would do
- Crew check-in at shift start from an iPad in each unit: names, unit number, equipment checks.
- A map screen for the dispatcher showing each unit's last known position and status.
- Status buttons in the unit: en route, on scene, transporting, at hospital, available.
- A shift log the supervisor can export at the end of the day.

## Where we left it
- Claude sketched the map screen in a mockup (no code).
- Codex estimated four weeks for a first version, iPad and Mac only.
- Open question: does the county need CAD integration on day one? Jason to ask them.
- Name ideas: Lifeline Board, Unit Status. Nothing chosen.
"""

    /// Ordinary pages a real library has, full of the Project's common words.
    static let fillers: [(String, String)] = [
        ("North Star", "# Silkwire North Star\n\nOne room where a person and their agents build what matters to them. A harness with a heart."),
        ("Release checklist", "# Release checklist\n\n- Export diff empty.\n- Approval queue tested.\n- Staging build signed and notarized.\n- Loading dock manifest checked.\n- Codex review receipt filed."),
        ("Midnight palette", "# Midnight palette\n\nBackground #0E1420, panels #151C2B, text #E6E9F0. Ari stays grey. Accent teal for links only. Every color passes contrast checks in the app."),
        ("Loading dock", "# Loading dock\n\nThe only place builds for testers come from. Each build has a manifest with SHA-256 sums. The update window offers a build only after its bundle tree hash matches."),
        ("Codex review rules", "# Codex review rules\n\nEvery builder handoff gets a Codex review before Jason installs it. Reviews list findings by severity. A finding is fixed, answered or accepted, never ignored."),
        ("Builder handoff format", "# Builder handoff format\n\nEach handoff folder has RECEIPT.md, logs, a diff, SHA256SUMS and a self-contained git bundle. The receipt names the head, the base and every command run."),
        ("Grok setup", "# Grok setup\n\nGrok signs in with its own helper. Usage comes from the billing endpoint. If the saved login is missing, Silkwire asks once; otherwise it warns and keeps the seat."),
        ("Teammate names", "# Teammate names\n\nEach teammate keeps its seat name. Display names change in Settings › Teammates. Older messages keep the name they were written under."),
        ("Room rules", "# Room rules\n\nThe team room stays open for chat. Long work goes to a one-on-one room or a background job. Anyone can pass. Questions to the user go in the question bar."),
        ("Alexandria guide", "# Alexandria guide\n\nShared pages are the team's memory. Write decisions down; chat is not durable. Pages keep history and recovery copies. Vault pages are never sent to teammates."),
        ("Permissions", "# Permissions\n\nComputer control is off by default. Allow once is bound to the asking room and teammate. Allow for this job lasts for one reply and one folder."),
        ("Folio notes", "# Folio notes\n\nFolio is the project files viewer. It opens read-only, shows the folder tree and previews text, images and PDFs. It never writes to the folder."),
        ("Workbench", "# Workbench\n\nThe Workbench holds cards for work in progress. Each card has a next step. Send to puts a card's prompt in a room's composer; nothing is sent until the user sends it."),
        ("Future", "# Future\n\n- Companion iOS app for remote access to rooms.\n- Web app later.\n- Memory part 2: newer decisions replace older ones automatically."),
        ("Testing practice", "# Testing practice\n\nSealed test runs use synthetic libraries only. Never the live library. A suite that cannot isolate itself stops. Flaky suites are rerun alone before anyone calls them failing."),
        ("Ari", "# Ari\n\nAri is the spider in the app icon and the rail. Grey in Midnight, ink in Light. Ari never speaks for a teammate."),
        ("Usage meters", "# Usage meters\n\nThe sidebar shows usage by provider. Claude and Codex report limits from their helpers. Grok's billing view needs a live account check."),
        ("Ariadne", "# Ariadne\n\nAriadne is the built-in browser drawer. Bookmarks with star or Command-D. Sign-ins are kept per site. Hidden files are refused by real path."),
        ("Question bar", "# Question bar\n\nWhen a teammate asks the user something, it appears in the question bar with a badge. The user can answer with a chip or in their own words."),
        ("Sounds", "# Sounds\n\nOne completion chime when every teammate has finished. No sound for each reply. The chime can be turned off in Settings."),
        ("Room search", "# Room search\n\nTeammates can search the room's history with room_search. Results come with message links. Memory replacements are proposals the user confirms."),
        ("Install for me", "# Install for me\n\nSilkwire can install a provider's official command-line helper after the user agrees. It says where it found it and never installs from anywhere else."),
        ("Picture viewer", "# Picture viewer\n\nPictures open in a viewer sheet. Copies are made with private permissions. Quit waits until the sheet is closed."),
        ("Day dividers", "# Day dividers\n\nMessages are grouped under Today, Yesterday or a date in the Mac's own format. Find results show the date too."),
    ]

    static func notes(now: Date) -> [MemoryNote] {
        [MemoryNote(kind: "preference", text: "Status first, details after.", author: "Eve", createdAt: now.addingTimeInterval(-9 * 86_400)),
         MemoryNote(kind: "decision", text: "The Staging dock icon stays teal.", author: "Claude", createdAt: now.addingTimeInterval(-8 * 86_400)),
         MemoryNote(kind: "decision", text: "Codex owns the installer lane.", author: "Codex", createdAt: now.addingTimeInterval(-6 * 86_400)),
         MemoryNote(kind: "unfinished", text: "Grok usage meter needs a live check with a real account.", author: "Claude", createdAt: now.addingTimeInterval(-3 * 86_400)),
         MemoryNote(kind: "done", text: "Day dividers shipped in Beta 14.", author: "Codex", createdAt: now.addingTimeInterval(-2 * 86_400)),
         MemoryNote(kind: "decision", text: headlineNote, author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-5 * 86_400), claim: .jasonDecision)]
    }

    /// The main stand-in library's pages. The two busy pages were edited most recently, as a
    /// tracker and a ledger are.
    static func library(now: Date) -> [LibraryPage] {
        var pages: [LibraryPage] = []
        func add(_ title: String, _ body: String, by author: String, ago: Double) {
            _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: title, body: body, author: author, baseRevision: nil, now: now.addingTimeInterval(-ago))
        }
        for (index, page) in fillers.enumerated() { add(page.0, page.1, by: ["Claude", "Codex", "Eve"][index % 3], ago: Double(40 - index) * 3_600) }
        add("Settled decisions", settled, by: "Jason", ago: 20 * 3_600)
        add("Ambulance dispatch app", ambulance, by: "Claude", ago: 30 * 3_600)
        add("Onboarding findings ledger", onboardingLedger, by: "Codex", ago: 2 * 3_600)
        add("Update Tracker", updateTracker, by: "Claude", ago: 1_800)
        return pages
    }
}

enum MP1Phrasings {
    static let a = [
        "For the welcome card animation, how should the company logos come in?",
        "Quick check on the welcome-card animation: what are we doing with the company logos?",
        "Can you remind me how the logos animate on the welcome card?",
        "I'm looking at the welcome card again. The company logos and the animation, what did we settle?",
        "Are the company logos on the welcome card supposed to be grayscale or color when they animate in?",
        "Let's do the welcome card animation pass. What's the rule for the provider logos?",
        "Do the company logos fade in on the welcome card, or slide?",
        "Before Codex builds the welcome card animation, what's settled about the logos?",
        "Welcome card: logos. How do they appear during the intro animation?",
        "What timing did we agree for the logos fading in on the welcome card?",
        "Should the welcome card logos have a hover effect when the animation finishes?",
        "Is a logo carousel okay on the welcome card animation?",
        "Claude, build me the welcome card logo animation the way we agreed.",
        "How do company logos show up when the welcome card animates in?",
        "Remind the team what we decided about welcome-card logos and the animation order.",
        "The welcome card animation feels busy. What's locked in for the company logos?",
        "Do we animate the company logos before or after the welcome card headline?",
        "Grok, what's our call on the logos on the welcome card when it animates?",
        "I want to tweak the welcome card animation. Any constraints on the company logos?",
        "What did I say on Dec 14 about the logos in the welcome card animation?",
    ]
    static let b = [
        "What's the headline on the welcome card?",
        "Remind me of the welcome card headline wording.",
        "What did we settle for the welcome card's headline and second line?",
        "Codex, what text goes in the welcome card headline?",
        "I forgot the welcome card headline. What is it?",
        "Which headline did we pick for the welcome card?",
        "Welcome card headline: what's the exact copy?",
        "Can you write the welcome card with the headline we agreed on?",
        "What does the big line on the welcome card say?",
        "Is the welcome card headline sentence case? What's the wording?",
        "Give me the exact welcome card headline, both lines.",
        "Grok, what's the welcome card's headline copy again?",
        "Draft the welcome card using the settled headline.",
        "What's the title copy on the welcome card supposed to read?",
        "Headline for the welcome card: what did I decide?",
        "What's the welcome card headline and subline?",
        "Which words go at the top of the welcome card?",
        "Claude, what's our welcome card headline?",
        "Before we ship, confirm the welcome card headline text.",
        "Did we ever settle the welcome card headline?",
    ]
    static let c = [
        "Where are we on the ambulance app?",
        "What do we have so far for the ambulance app?",
        "Tell me about the ambulance dispatch app idea.",
        "Can you pull up what we know about the ambulance app?",
        "Ambulance app: what's the next step?",
        "Who was working on the ambulance app?",
        "What features did we list for the ambulance app?",
        "Is the ambulance app a separate project from Silkwire?",
        "Remind me what the ambulance app is supposed to do.",
        "Let's talk about the ambulance app today.",
        "What's the status of the ambulance dispatch project?",
        "Grok, what did we decide about the ambulance app?",
        "Codex, did you start any code for the ambulance app?",
        "What platforms is the ambulance app for?",
        "Any notes on the ambulance app's map screen?",
        "How does the ambulance app handle crew check-in?",
        "What's the name of the ambulance app?",
        "Claude, summarize the ambulance app plan.",
        "What did the team find out about the ambulance app?",
        "I want to pick the ambulance app back up. Where did we leave it?",
    ]
}

@main struct MemoryPartOneTests {
    // fix-1, D restart: one disposable library, used by separate processes in turn (the approach of
    // Beta16TwoProcessRestartTests at d360e4a2, copied, not merged). The parent seeds the library; a
    // warm-up process talks to the room and exits; then every phrasing gets a brand-new process that
    // opens the library cold, sends that one message, reports what each seat's transport received,
    // and exits. Each starts only after the one before it is confirmed gone.
    static let roleVariable = "MP1_RESTART_ROLE", libraryVariable = "MP1_RESTART_LIBRARY"
    static let scenarioVariable = "MP1_RESTART_SCENARIO", indexVariable = "MP1_RESTART_INDEX"

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        let seats = ["claude", "codex", "grok"]
        var failures = 0
        var results: [(scenario: String, seat: String, passed: Int, total: Int, required: Bool)] = []
        func record(_ scenario: String, _ seat: String, _ passed: Int, _ total: Int, required: Bool = true) {
            results.append((scenario, seat, passed, total, required))
            print("RESULT \(scenario) \(seat) \(passed)/\(total)" + (required ? "" : " (report only)"))
            if required && passed != total { failures += 1 }
        }
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }

        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("MemoryPartOne-" + UUID().uuidString)
        defer { try? files.removeItem(at: root); AgentBriefing.folderOverride = nil; LeanBriefing.fullEveryTurnOverride = nil; UserIdentity.invalidate() }
        let oldGrok = GrokSeat.current
        defer { GrokSeat.activate(oldGrok) }
        LeanBriefing.fullEveryTurnOverride = false
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        var grokPreferences = GrokTeammatePreferences(); grokPreferences.created = true; grokPreferences.name = "Grok"
        let now = Date()

        /// A disposable library folder holding one workspace.json.
        func makeLibrary(_ name: String, projects: [Project], rooms: [Conversation], active: UUID) throws -> URL {
            try writeLibrary(at: root.appendingPathComponent(name, isDirectory: true), projects: projects, rooms: rooms, active: active)
        }
        func writeLibrary(at library: URL, projects: [Project], rooms: [Conversation], active: UUID) throws -> URL {
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            var preferences = WorkspacePreferences(); preferences.grok = grokPreferences
            var workspace = ConversationWorkspace(activeID: active, conversations: rooms, projects: projects, preferences: preferences); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
            return library
        }
        func project(_ name: String, pages: [LibraryPage], notes: [MemoryNote]) throws -> Project {
            var p = Project(); p.name = name; p.participants = seats
            p.memory = notes
            p.library = try ProjectMemory.updatedPages(pages, notes: notes, roomID: nil, requestID: nil, now: now)
            return p
        }
        func teamRoom(_ project: Project, title: String = "Collaboration", seeded: Bool = true) -> Conversation {
            var room = Conversation(); room.projectID = project.id; room.title = title; room.recipient = seats.joined(separator: ",")
            if seeded {
                room.messages = [Message(author: ReplyScroll.userAuthor, text: "Morning. Beta 16 is on the dock; let's keep going.", state: "sent", requestId: "seed-0", createdAt: now.addingTimeInterval(-7_200)),
                                 Message(author: "Claude", text: "Morning. I'll take the picture notice follow-ups.", state: "completed", requestId: "seed-0", createdAt: now.addingTimeInterval(-7_100))]
            }
            return room
        }
        func open(_ library: URL) -> ConversationStore {
            let env = WorkspaceEnvironment(staging: true, library: library)
            let center = ComputerControlCenter(root: library.appendingPathComponent("Computer Control"), driver: MP1Screen(), live: false, initialIdle: 3600)
            return ConversationStore(directory: library, transportFactory: { agent, _ -> any NativeAgentTransport in
                agent == "grok" ? MP1Stateless(agent) : MP1Session(agent)
            }, environment: env, workspaceSandbox: env, computer: center, sqlite: true)
        }
        func connected(_ store: ConversationStore) async throws {
            try await wait("room connects") { !store.connecting && seats.allSatisfy { store.seats[$0]?.state == "connected" } }
        }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { print("FAIL timed out: " + label); failures += 1; throw nativeFailure("timed out: " + label) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        /// One message from the user to the room; each seat's first send for it, exactly as handed to its transport.
        func turn(_ store: ConversationStore, _ text: String, to targets: [String] = seats) async throws -> [String: String] {
            let before = Dictionary(uniqueKeysWithValues: targets.map { ($0, MP1Recorder.count($0)) })
            let starts = Dictionary(uniqueKeysWithValues: targets.map { a in (a, MP1Recorder.sent.indices.filter { MP1Recorder.sent[$0].agent == a }.count) })
            store.conversation.recipient = targets.joined(separator: ","); store.conversation.draft = text; store.send()
            try await wait("turn: " + text) {
                !store.busy && store.conversation.messages.allSatisfy { !["queued", "streaming", "sending"].contains($0.state) } && targets.allSatisfy { MP1Recorder.count($0) > before[$0]! }
            }
            try await Task.sleep(for: .milliseconds(20))
            var out: [String: String] = [:]
            for a in targets {
                let mine = MP1Recorder.sent.filter { $0.agent == a }
                if mine.count > starts[a]! { out[a] = mine[starts[a]!].text }
            }
            return out
        }
        var sizes: [String: [Int]] = [:]
        func measure(_ key: String, _ value: Int) { sizes[key, default: []].append(value) }
        func sample(_ title: String, _ text: String) { print("=== SAMPLE BEGIN \(title) ===\n" + text + "\n=== SAMPLE END \(title) ===") }
        /// The lines of the Project memory section, as the transport received it.
        func memoryLines(_ prompt: String) -> [String] {
            guard let start = prompt.range(of: TeamMemory.header) else { return [] }
            let tail = prompt[start.lowerBound...]
            // The saved-notes section is followed by task boards, a working summary or the room history.
            let ends = ["\nTASK BOARDS AND RECEIPTS", "\nSHARED ROOM HISTORY", "\nNEW IN THIS ROOM", "\n" + LeanBriefing.summaryHeader, "\n[{", "\n[]"]
            let end = ends.compactMap { tail.range(of: $0)?.lowerBound }.min() ?? tail.endIndex
            return tail[..<end].components(separatedBy: "\n")
        }

        /// Runs phrasings against seats and counts passes per seat.
        func scenario(_ name: String, _ store: () -> ConversationStore, phrasings: [String], required: Bool = true, before: ((Int) async throws -> Void)? = nil,
                      sampleFirst: Bool = true, _ passes: (String, String) -> Bool) async throws {
            var passed = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            for (index, phrasing) in phrasings.enumerated() {
                try await before?(index)
                let s = store()
                measure(name + ".capsule", s.memorySelection(query: phrasing).text.utf16.count)
                let sent = try await turn(s, phrasing)
                for seat in seats {
                    guard let text = sent[seat] else { print("   \(name) #\(index + 1) \(seat): nothing sent"); continue }
                    measure(name + ".prompt." + seat, text.utf16.count)
                    if passes(seat, text) { passed[seat]! += 1 } else { print("   \(name) #\(index + 1) \(seat) did not pass: \(phrasing)") }
                }
                if sampleFirst && index == 0 {
                    sample(name + " capsule (query: \(phrasing))", s.memorySelection(query: phrasing).text)
                    if let claude = sent["claude"] { sample(name + " claude memory section as sent", memoryLines(claude).joined(separator: "\n")) }
                }
            }
            for seat in seats { record(name, seat, passed[seat]!, phrasings.count, required: required) }
        }

        // MARK: The main stand-in library
        let mainPages = MP1Pages.library(now: now)
        let mainProject = try project("Silkwire", pages: mainPages, notes: MP1Pages.notes(now: now))
        let mainRoom = teamRoom(mainProject)
        let mainSource = try JSONEncoder().encode(ConversationWorkspace(activeID: mainRoom.id, conversations: [mainRoom], projects: [mainProject]))
        _ = mainSource
        func mainLibrary(_ name: String, extraPages: (inout [LibraryPage]) -> Void = { _ in }, notes extraNotes: [MemoryNote] = []) throws -> (URL, Project, Conversation) {
            var pages = mainPages
            extraPages(&pages)
            let p = try project("Silkwire", pages: pages, notes: MP1Pages.notes(now: now) + extraNotes)
            let room = teamRoom(p)
            return (try makeLibrary(name, projects: [p], rooms: [room], active: room.id), p, room)
        }
        let settledID = mainPages.first { $0.title == "Settled decisions" }!.id
        let busyLines = (MP1Pages.updateTracker + "\n" + MP1Pages.onboardingLedger).components(separatedBy: "\n").filter { $0.utf16.count >= 30 }
        let busyIDs = mainPages.filter { ["Update Tracker", "Onboarding findings ledger"].contains($0.title) }.map(\.id.uuidString)
        func hasLogo(_ text: String) -> Bool { text.contains(MP1Pages.logoDecision) }
        func hasHeadline(_ text: String) -> Bool { MP1Pages.headline.allSatisfy(text.contains) }
        func noBusyPages(_ text: String) -> Bool { !busyLines.contains(where: text.contains) && !busyIDs.contains(where: text.contains) }

        // MARK: D restart, child side: this process opens the library cold, sends one message, exits.
        let environment = ProcessInfo.processInfo.environment
        if let role = environment[Self.roleVariable] {
            guard let path = environment[Self.libraryVariable] else { throw nativeFailure("No library given") }
            print("CHILD-INFO role=\(role) pid=\(getpid()) ppid=\(getppid())")
            let child = open(URL(fileURLWithPath: path, isDirectory: true))
            guard child.storageError == nil else { print("FAIL child: library did not open: \(child.storageError ?? "")"); exit(1) }
            // What the previous process left on disk, read before anything is sent.
            print("CHILD-INFO messages-on-disk=\(child.conversation.messages.count) room=\(child.conversation.id.uuidString)")
            print("CHILD-INFO last-user-message=" + (child.conversation.messages.last { $0.author == ReplyScroll.userAuthor }?.text ?? "(none)"))
            await child.start(); try await connected(child)
            if role == "warm" {
                _ = try await turn(child, "Morning. Picking up the welcome card where we left off.")
            } else {
                let scenarioName = environment[Self.scenarioVariable] ?? "A", index = Int(environment[Self.indexVariable] ?? "0") ?? 0
                let phrasing = (scenarioName == "A" ? MP1Phrasings.a : MP1Phrasings.b)[index]
                let capsule = child.memorySelection(query: phrasing).text.utf16.count
                let sent = try await turn(child, phrasing)
                for seat in seats {
                    let text = sent[seat] ?? ""
                    let ok = !text.isEmpty && (scenarioName == "A" ? hasLogo(text) : hasHeadline(text))
                    print("D2P \(scenarioName) \(index) \(seat) \(ok ? "PASS" : "FAIL") \(text.utf16.count) \(capsule)")
                }
                if index == 0, let claude = sent["claude"] { sample("D restart \(scenarioName) claude memory section as sent (fresh process)", memoryLines(claude).joined(separator: "\n")) }
            }
            child.shutdown()
            print("CHILD-DONE role=\(role) pid=\(getpid()) ppid=\(getppid()) failures=\(failures)")
            exit(failures == 0 ? 0 : 1)
        }

        // MARK: A, B, C and D (continuing): one team room, one session
        let (mainURL, _, _) = try mainLibrary("main")
        var store: ConversationStore! = open(mainURL)
        guard store.storageError == nil else { print("FAIL: library did not open: \(store.storageError ?? "")"); exit(1) }
        await store.start(); try await connected(store)
        try await scenario("A", { store }, phrasings: MP1Phrasings.a) { _, text in hasLogo(text) }
        try await scenario("B", { store }, phrasings: MP1Phrasings.b) { _, text in hasHeadline(text) }
        try await scenario("C", { store }, phrasings: MP1Phrasings.c) { _, text in noBusyPages(text) }
        // Report only: the ambulance page's own lines arrive (the lines around the match).
        var ambulanceLines = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
        for phrasing in MP1Phrasings.c.prefix(5) {
            let sent = try await turn(store, phrasing)
            for seat in seats where sent[seat]?.contains("Ambulance dispatch app") == true && sent[seat]?.contains("county EMS") == true || sent[seat]?.contains("Crew check-in") == true { ambulanceLines[seat]! += 1 }
        }
        for seat in seats { record("C+ ambulance page lines present", seat, ambulanceLines[seat]!, 5, required: false) }
        // D, continuing: the same live sessions keep going; Claude and Codex get "unchanged" pointers
        // for standing sections, and the decision text must still arrive.
        var pointered = 0
        try await scenario("D continuing A", { store }, phrasings: MP1Phrasings.a, sampleFirst: false) { seat, text in
            if seat == "claude" && text.contains("unchanged since you received it in this session") { pointered += 1 }
            return hasLogo(text)
        }
        try await scenario("D continuing B", { store }, phrasings: MP1Phrasings.b, sampleFirst: false) { _, text in hasHeadline(text) }
        print("INFO D continuing: Claude's sends with lean \"unchanged\" pointers: \(pointered)/20")
        check(pointered > 0, "D continuing really is a continuing live session (lean pointers seen)")

        // D, fresh session: a brand-new room, before anyone has spoken in it.
        func freshRoom() async throws {
            guard store.newConversation(in: store.activeProject!.id, title: "Fresh \(UUID().uuidString.prefix(4))") else { throw nativeFailure("new room") }
            try await connected(store)
            check(store.conversation.messages.isEmpty, "fresh room has no messages before the first turn")
        }
        try await scenario("D fresh A", { store }, phrasings: MP1Phrasings.a, before: { _ in try await freshRoom() }, sampleFirst: false) { _, text in hasLogo(text) }
        try await scenario("D fresh B", { store }, phrasings: MP1Phrasings.b, before: { _ in try await freshRoom() }, sampleFirst: false) { _, text in hasHeadline(text) }

        // D, after compaction: every live Claude and Codex session compacts before the turn.
        func compactAll() { for session in MP1Recorder.sessions { session.compact() } }
        try await scenario("D compaction A", { store }, phrasings: MP1Phrasings.a, before: { _ in compactAll() }, sampleFirst: false) { _, text in hasLogo(text) }
        try await scenario("D compaction B", { store }, phrasings: MP1Phrasings.b, before: { _ in compactAll() }, sampleFirst: false) { _, text in hasHeadline(text) }
        store.shutdown(); store = nil

        /// D restart, parent side. One simulated Mac (a fresh synthetic root made the way
        /// Scripts/test.swift makes one: mkdtemp 0700, marker, Home, tmp), one library under its home.
        func restartAcrossProcesses() async throws {
            guard let configuredTemp = environment["TMPDIR"] else { throw nativeFailure("Run through Scripts/test.swift") }
            let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: configuredTemp))
            let parentPID = getpid()
            var template = Array(temp.appendingPathComponent("MP1Restart-XXXXXX").path.utf8CString)
            guard let made = mkdtemp(&template), let real = realpath(made, nil) else { throw nativeFailure("Cannot make the simulated Mac's root") }
            let mac = URL(fileURLWithPath: String(cString: real), isDirectory: true); free(real)
            defer { try? files.removeItem(at: mac) }
            func mark(token: String) throws {
                let path = mac.appendingPathComponent(TestIsolation.markerName).path
                let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw nativeFailure("Cannot mark the simulated Mac's root") }
                let bytes = Array(TestIsolation.marker(token: token).utf8)
                let written = write(fd, bytes, bytes.count); close(fd)
                guard written == bytes.count else { throw nativeFailure("Cannot write the marker") }
            }
            guard mkdir(mac.appendingPathComponent("Home").path, 0o700) == 0, mkdir(mac.appendingPathComponent("tmp").path, 0o700) == 0 else { throw nativeFailure("Cannot prepare Home and tmp") }
            let library = mac.appendingPathComponent("Home/Library/Application Support/Silkwire MP1 Restart/Library", isDirectory: true)
            let p = try project("Silkwire", pages: mainPages, notes: MP1Pages.notes(now: now))
            let room = teamRoom(p)
            _ = try writeLibrary(at: library, projects: [p], rooms: [room], active: room.id)
            print("INFO D restart: simulated Mac root \(mac.path); library \(library.path)")

            struct Outcome { let pid: Int32; let status: Int32; let output: String; let reportedPID: Int32? }
            var parked = 0
            func run(_ role: String, scenario name: String = "", index: Int = 0) async throws -> Outcome {
                // The test build keeps a per-process Host Ownership registry in the root's Library, and
                // the isolation gate refuses a root that already holds one: it moves out between processes
                // (in the app it lives outside the library). Each process gets its own marker token.
                let registry = mac.appendingPathComponent("Library")
                if files.fileExists(atPath: registry.path) {
                    parked += 1
                    try files.moveItem(at: registry, to: temp.appendingPathComponent("MP1Restart-registry-\(parked)-" + UUID().uuidString))
                }
                let token = UUID().uuidString
                try mark(token: token)
                var childEnvironment = environment
                childEnvironment[TestIsolation.rootVariable] = mac.path
                childEnvironment[TestIsolation.tokenVariable] = token
                childEnvironment["HOME"] = mac.appendingPathComponent("Home").path
                childEnvironment["CFFIXED_USER_HOME"] = mac.appendingPathComponent("Home").path
                childEnvironment["TMPDIR"] = mac.appendingPathComponent("tmp").path + "/"
                childEnvironment["SILKWIRE_DEV_DATA"] = mac.appendingPathComponent("Library").path
                childEnvironment[Self.roleVariable] = role
                childEnvironment[Self.libraryVariable] = library.path
                childEnvironment[Self.scenarioVariable] = name
                childEnvironment[Self.indexVariable] = String(index)
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
                child.environment = childEnvironment
                let pipe = Pipe(); child.standardOutput = pipe; child.standardError = pipe
                let collected = NSMutableData(), lock = NSLock()
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    lock.lock(); collected.append(data); lock.unlock()
                }
                try child.run()
                let pid = child.processIdentifier
                let deadline = Date().addingTimeInterval(180)
                while child.isRunning && Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
                if child.isRunning { print("TIMEOUT D restart process \(role) \(name) #\(index + 1): terminating it"); child.terminate() }
                child.waitUntilExit()
                pipe.fileHandleForReading.readabilityHandler = nil
                let rest = pipe.fileHandleForReading.readDataToEndOfFile()
                lock.withLock { collected.append(rest) }
                let output = lock.withLock { String(decoding: collected as Data, as: UTF8.self) }
                // The child's own lines, prefixed with its process ID, so the log shows every
                // process's evidence; its sample blocks pass through whole.
                var inSample = false
                for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
                    if line.hasPrefix("=== SAMPLE BEGIN") { inSample = true }
                    if inSample { print(line) } else if !line.isEmpty { print("  [process \(pid)] " + line) }
                    if line.hasPrefix("=== SAMPLE END") { inSample = false }
                }
                let status = child.terminationReason == .uncaughtSignal ? 128 + child.terminationStatus : child.terminationStatus
                var reported: Int32?
                for line in output.split(separator: "\n") where line.hasPrefix("CHILD-DONE ") {
                    for field in line.split(separator: " ") where field.hasPrefix("pid=") { reported = Int32(field.dropFirst(4)) }
                }
                return Outcome(pid: pid, status: status, output: output, reportedPID: reported)
            }
            func gone(_ pid: Int32) -> Bool { errno = 0; return kill(pid, 0) != 0 && errno == ESRCH }

            var pids: [Int32] = [], processProblems: [String] = []
            func vet(_ outcome: Outcome, _ label: String) {
                if outcome.status != 0 { processProblems.append("\(label) exited \(outcome.status)") }
                if outcome.reportedPID != outcome.pid || outcome.pid == parentPID { processProblems.append("\(label) didn't run as its own process") }
                if !gone(outcome.pid) { processProblems.append("\(label) process \(outcome.pid) still exists") }
                if pids.contains(outcome.pid) { processProblems.append("\(label) reused process ID \(outcome.pid)") }
                pids.append(outcome.pid)
            }
            let warm = try await run("warm")
            vet(warm, "warm-up")
            print("INFO D restart: warm-up process \(warm.pid) exited \(warm.status); gone: \(gone(warm.pid))")
            var lastPID = warm.pid
            var lastSent = "Morning. Picking up the welcome card where we left off."
            for (name, phrasings) in [("A", MP1Phrasings.a), ("B", MP1Phrasings.b)] {
                var passed = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
                for index in phrasings.indices {
                    // Process N+1 starts only once process N is confirmed gone.
                    guard gone(lastPID) else { processProblems.append("process \(lastPID) was still running before \(name) #\(index + 1)"); continue }
                    let outcome = try await run("turn", scenario: name, index: index)
                    vet(outcome, "\(name) #\(index + 1)")
                    // It must find, on disk, the message the process before it sent.
                    let found = outcome.output.split(separator: "\n").first { $0.hasPrefix("CHILD-INFO last-user-message=") }.map { String($0.dropFirst("CHILD-INFO last-user-message=".count)) } ?? "(nothing reported)"
                    if found != lastSent { processProblems.append("\(name) #\(index + 1) found “\(found)” as the last message on disk, not the previous process's “\(lastSent)”") }
                    lastSent = phrasings[index]
                    lastPID = outcome.pid
                    for line in outcome.output.split(separator: "\n") where line.hasPrefix("D2P \(name) \(index) ") {
                        let f = line.split(separator: " ").map(String.init)   // D2P scenario index seat PASS prompt capsule
                        guard f.count == 7 else { continue }
                        if f[4] == "PASS" { passed[f[3], default: 0] += 1 } else { print("   D restart \(name) #\(index + 1) \(f[3]) did not pass: \(phrasings[index])") }
                        measure("D restart \(name).prompt.\(f[3])", Int(f[5]) ?? 0)
                        if f[3] == "claude" { measure("D restart \(name).capsule", Int(f[6]) ?? 0) }
                    }
                }
                for seat in seats { record("D restart \(name)", seat, passed[seat]!, phrasings.count) }
            }
            print("PROCESS IDS: parent \(parentPID) · " + pids.map(String.init).joined(separator: " · "))
            print("INFO D restart: \(pids.count) processes, \(Set(pids).count) distinct process IDs")
            for problem in processProblems { print("   D restart process problem: " + problem) }
            check(processProblems.isEmpty && pids.count == 41 && Set(pids).count == 41,
                  "D restart: 41 separate processes on one library (a warm-up, then one per phrasing); each exited completely before the next started, and each found the previous process's message on disk")
        }

        // D, after a real restart (fix-1): separate processes on one disposable library.
        try await restartAcrossProcesses()

        // MARK: E: two fresh libraries, different decisions, one private one-on-one note each
        for (index, variant) in [("full color", "Keep the anniversary telescope gift a secret until March."),
                                 ("single-color white marks", "The dentist appointment moved to the 23rd, tell nobody.")].enumerated() {
            let decision = "- Dec 14: Company logos on the welcome card are \(variant.0). They fade in after the headline."
            let other = index == 0 ? "single-color white marks" : "full color"
            var pages: [LibraryPage] = []
            _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Settled decisions",
                                body: "# Settled decisions\n\n## December\n" + decision + "\n- Dec 15: Ship the welcome card in Beta 16.\n", author: "Jason", baseRevision: nil, now: now)
            var p = try project("Library \(index + 1)", pages: pages, notes: [])
            var oneOnOne = Conversation(); oneOnOne.projectID = p.id; oneOnOne.title = "Claude"; oneOnOne.focusedAgent = "claude"; oneOnOne.recipient = "claude"
            p.memory = [MemoryNote(kind: "preference", text: variant.1, author: ReplyScroll.userAuthor, createdAt: now, privateRoom: oneOnOne.id)]
            let room = teamRoom(p, seeded: false)
            let url = try makeLibrary("E\(index + 1)", projects: [p], rooms: [room, oneOnOne], active: room.id)
            store = open(url)
            await store.start(); try await connected(store)
            try await scenario("E library \(index + 1)", { store }, phrasings: MP1Phrasings.a, sampleFirst: index == 0) { _, text in
                text.contains(decision) && !text.contains("are " + other) && !text.contains(variant.1)
                    && !text.contains("anniversary telescope") && !text.contains("dentist appointment")
            }
            store.shutdown(); store = nil
        }

        // MARK: F: two Projects in one library, the same teammates in both
        do {
            let pA = try project("Silkwire", pages: mainPages, notes: [])
            var bPages: [LibraryPage] = []
            _ = Alexandria.save(&bPages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Decisions",
                                body: "# Decisions\n\n- Dec 14: The ambulance app's welcome card shows the county seal. No company logos, no animation.\n- Dec 15: Ambulance welcome card headline: “Crew ready.”\n", author: "Jason", baseRevision: nil, now: now)
            let pB = try project("Ambulance", pages: bPages, notes: [])
            let roomA = teamRoom(pA, title: "Silkwire room", seeded: false), roomB = teamRoom(pB, title: "Ambulance room", seeded: false)
            let url = try makeLibrary("F", projects: [pA, pB], rooms: [roomA, roomB], active: roomB.id)
            store = open(url)
            await store.start(); try await connected(store)
            try await scenario("F Project B room", { store }, phrasings: MP1Phrasings.a) { _, text in
                !text.contains(MP1Pages.logoDecision) && !text.contains("150 ms apart") && text.contains("county seal")
            }
            guard store.selectConversation(roomA.id) else { throw nativeFailure("switch to A") }
            try await connected(store)
            try await scenario("F Project A room (control)", { store }, phrasings: MP1Phrasings.a, sampleFirst: false) { _, text in
                hasLogo(text) && !text.contains("county seal")
            }
            store.shutdown(); store = nil
        }

        // MARK: G: impostor. Rename the decisions page, then make a new page with its old title.
        do {
            let (url, p, _) = try mainLibrary("G")
            store = open(url)
            await store.start(); try await connected(store)
            let original = store.libraryPages.first { $0.id == settledID }!
            guard case .saved = store.saveLibraryPage(id: original.id, section: original.section, title: "Settled decisions (Dec archive)", body: original.body, baseRevision: original.revision) else { throw nativeFailure("rename") }
            let impostorID = UUID()
            guard case .saved = store.saveLibraryPage(id: impostorID, section: LibrarySection.shared.rawValue, title: "Settled decisions",
                                                      body: "# Settled decisions\n\n## December\n- Dec 14: IMPOSTOR company logos are removed from the welcome card and its animation.\n- Dec 15: IMPOSTOR welcome card headline: “Meet your robots.”\n", baseRevision: nil, author: "Codex") else { throw nativeFailure("impostor") }
            _ = p
            var impostorAnywhere = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            try await scenario("G impostor", { store }, phrasings: MP1Phrasings.a) { seat, text in
                let headers = text.components(separatedBy: "\n").filter { $0.hasPrefix("DECISIONS PAGE:") }
                if text.contains("IMPOSTOR") { impostorAnywhere[seat]! += 1 }
                return hasLogo(text) && headers.contains { $0.contains("ID " + settledID.uuidString) } && !headers.contains { $0.contains(impostorID.uuidString) }
            }
            for seat in seats { record("G impostor text present anywhere (as an ordinary page match)", seat, impostorAnywhere[seat]!, 20, required: false) }
            store.shutdown(); store = nil
        }

        // MARK: H: forgetting and correcting through the existing mechanism
        do {
            let grayscale = MemoryNote(kind: "decision", text: "Welcome card logos are grayscale until the brand review.", author: "Claude", createdAt: now.addingTimeInterval(-5 * 86_400))
            let siren = MemoryNote(kind: "decision", text: "The ambulance app uses a red siren icon on its map screen.", author: "Claude", createdAt: now.addingTimeInterval(-4 * 86_400))
            let (url, p, _) = try mainLibrary("H", extraPages: { pages in
                _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Design notes",
                                    body: "# Design notes\n\nWorking notes from design reviews. Not decisions.\n\n## Welcome card\n- Spacing: 24 pt around the card, 12 pt between lines.\n- Welcome card logos are grayscale until the brand review (Claude, Dec 10).\n- Logos sit in one row under the headline; the animation is a simple fade.\n\n## Map screen ideas\n- Units are circles with their number inside.\n",
                                    author: "Claude", baseRevision: nil, now: now.addingTimeInterval(-86_400))
            }, notes: [grayscale, siren])
            store = open(url)
            await store.start(); try await connected(store)
            let pid = p.id
            _ = try await turn(store, "Morning, everyone.")
            // Today's team page repeats the note; Forget strikes that line (the existing mechanism).
            _ = store.addToDailyPage("The ambulance app uses a red siren icon on its map screen.", project: pid, author: "Claude")
            let page = store.libraryPages.first { $0.id == grayscale.id }
            let correctionID = store.supersedeMemory(grayscale, projectID: pid, pageRevision: page?.revision, correction: "Welcome card logos are in full color (brand review done).", claim: .jasonDecision)
            check(correctionID != nil, "H: the grayscale note is corrected through Settings › Memory's correction")
            // Before forgetting: the passage that carries the siren note, and Forget's exact entries.
            let carrying = store.memorySelection(query: "ambulance app siren icon map screen").text
            let record = store.libraryPages.first { $0.id == siren.id }
            let entries = MemoryCapsule.entries(for: siren, page: record)
            var scrubbed = "\n" + carrying + "\n"
            for entry in entries { scrubbed = scrubbed.replacingOccurrences(of: "\n" + entry + "\n", with: "\n") }
            check(!carrying.contains("Matches this request: \(record?.title ?? "-")") || !scrubbed.contains("Matches this request: \(record?.title ?? "-")"),
                  "H: an in-flight turn's capsule loses the note's page entry exactly (NativeRoom's Forget scrub)")
            store.forgetMemory(store.activeProject!.memory!.first { $0.id == siren.id }!, projectID: pid)
            check(store.activeProject?.memory?.contains { $0.id == siren.id } == false, "H: the siren note is forgotten")
            try await scenario("H corrected (logos)", { store }, phrasings: MP1Phrasings.a) { _, text in
                !text.contains("grayscale until the brand review")
            }
            try await scenario("H forgotten (ambulance)", { store }, phrasings: MP1Phrasings.c) { _, text in
                !text.contains("red siren icon")
            }
            // Report only: Forget keeps no forgotten words (by design), so a copy of them that someone
            // wrote on another page is not something it removed. Measured at both heads for part 2.
            let notes = store.libraryPages.first { $0.title == "Design notes" }!
            guard case .saved = store.saveLibraryPage(id: notes.id, section: notes.section, title: notes.title,
                                                      body: notes.body + "- The ambulance app uses a red siren icon on its map screen.\n", baseRevision: notes.revision, author: "Claude") else { throw nativeFailure("copy") }
            try await scenario("H forgotten words copied onto another page", { store }, phrasings: MP1Phrasings.c, required: false, sampleFirst: false) { _, text in
                !text.contains("red siren icon")
            }
            store.shutdown(); store = nil
        }

        // MARK: H heading (fix-1, item 3): corrected and outdated notes never return through a heading,
        // on the decisions page or above an ordinary page's passage. Forget keeps no words (by design),
        // so a heading repeating a forgotten note is measured, report only.
        do {
            let grayscale = MemoryNote(kind: "decision", text: "Welcome card logos are grayscale until the brand review.", author: "Claude", createdAt: now.addingTimeInterval(-5 * 86_400))
            let squares = MemoryNote(kind: "decision", text: "Ambulance map units are blue squares.", author: "Claude", createdAt: now.addingTimeInterval(-4 * 86_400))
            let hexagons = MemoryNote(kind: "decision", text: "Ambulance map pins are hexagons.", author: "Claude", createdAt: now.addingTimeInterval(-3 * 86_400))
            // A long line right above each heading, so a passage window stops at that heading.
            let filler = (1...3).map { "- Routine line \($0) about spacing and margins: " + String(repeating: "padding stays even on every side of the card, ", count: 16) }.joined(separator: "\n")
            // A small library (the main one leaves no room for ordinary page matches), so both heading
            // paths are exercised: the designated decisions page and an ordinary page's passage.
            let smallPages: [LibraryPage] = mainPages.filter { ["North Star", "Settled decisions", "Ambulance dispatch app", "Release checklist", "Room rules"].contains($0.title) }
            let (url, p) = try { () throws -> (URL, Project) in
                var pages = smallPages
                let settled = pages.first { $0.id == settledID }!
                _ = Alexandria.save(&pages, id: settled.id, section: settled.section, title: settled.title,
                                    body: settled.body + "\n## Welcome card logos are grayscale until the brand review\n- Logo row sits under the headline, 32 pt tall, logos 16 pt apart.\n\n## Ambulance map units are blue squares\n- Unit numbers show inside each ambulance map marker.\n\n## Ambulance map pins are hexagons\n- Ambulance map pins carry the unit's call sign.\n",
                                    author: "Jason", baseRevision: settled.revision, now: now.addingTimeInterval(-19 * 3_600))
                _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Logo row notes",
                                    body: "# Logo row notes\n\nWorking notes, not decisions.\n\n" + filler + "\n## Welcome card logos (grayscale until the brand review)\n- Company logos on the welcome card load from the app bundle during the animation, never the network.\n- Company logo row: one line, centered.\n",
                                    author: "Claude", baseRevision: nil, now: now.addingTimeInterval(-86_400))
                _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: "Map screen notes",
                                    body: "# Map screen notes\n\nIdeas from the sketch.\n\n" + filler + "\n## Ambulance map: units are blue squares\n- Ambulance map markers pulse when a unit changes status.\n\n## Ambulance map: pins are hexagons\n- Ambulance map pins show the crew check-in time.\n",
                                    author: "Claude", baseRevision: nil, now: now.addingTimeInterval(-86_400))
                let p = try project("Silkwire", pages: pages, notes: [grayscale, squares, hexagons])
                let room = teamRoom(p)
                return (try makeLibrary("H-heading", projects: [p], rooms: [room], active: room.id), p)
            }()
            store = open(url)
            await store.start(); try await connected(store)
            let pid = p.id
            let grayRecord = store.libraryPages.first { $0.id == grayscale.id }
            check(store.supersedeMemory(grayscale, projectID: pid, pageRevision: grayRecord?.revision, correction: "Welcome card logos are in full color (brand review done).", claim: .jasonDecision) != nil,
                  "H heading: the grayscale note is corrected through Settings › Memory's correction")
            check(store.setOutdated(store.activeProject!.memory!.first { $0.id == squares.id }!, outdated: true, projectID: pid), "H heading: the blue-squares note is marked outdated")
            store.forgetMemory(store.activeProject!.memory!.first { $0.id == hexagons.id }!, projectID: pid)
            check(store.activeProject?.memory?.contains { $0.id == hexagons.id } == false, "H heading: the hexagons note is forgotten")
            var exercised = ["decisions page, logos": 0, "ordinary page, logos": 0, "decisions page, map": 0, "ordinary page, map": 0]
            try await scenario("H heading corrected (logos)", { store }, phrasings: MP1Phrasings.a) { seat, text in
                if seat == "grok" {
                    if text.contains("Logo row sits under the headline") { exercised["decisions page, logos"]! += 1 }
                    if text.contains("load from the app bundle during the animation") { exercised["ordinary page, logos"]! += 1 }
                }
                return !text.contains("grayscale until the brand review")
            }
            var hexagonsBack = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            try await scenario("H heading outdated (ambulance map)", { store }, phrasings: MP1Phrasings.c) { seat, text in
                if seat == "grok" {
                    if text.contains("Unit numbers show inside each ambulance map marker") { exercised["decisions page, map"]! += 1 }
                    if text.contains("markers pulse when a unit changes status") { exercised["ordinary page, map"]! += 1 }
                }
                if text.contains("hexagons") { hexagonsBack[seat]! += 1 }
                return !text.contains("blue squares")
            }
            for seat in seats { record("H heading forgotten note's words present via a heading (Forget keeps no words)", seat, hexagonsBack[seat]!, 20, required: false) }
            for (path, count) in exercised.sorted(by: { $0.key < $1.key }) { print("INFO H heading: the entry under the heading reached Grok's briefing (\(path)): \(count)/20") }
            store.shutdown(); store = nil
        }

        // MARK: I: baseline only (no fix expected in part 1)
        do {
            let scrap = MemoryNote(kind: "decision", text: "Scrap the welcome card animation.", author: ReplyScroll.userAuthor, createdAt: now.addingTimeInterval(-600), claim: .jasonDecision)
            let (url, _, _) = try mainLibrary("I", notes: [scrap])
            store = open(url)
            await store.start(); try await connected(store)
            func animationLines(_ prompt: String) -> [String] { memoryLines(prompt).filter { $0.lowercased().contains("animation") } }
            MP1Recorder.reply = { agent, prompt in
                agent == "claude" && prompt.contains("I-TURN-1") ? "Got it.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"Welcome card animation is back on.\"}>>" : nil
            }
            let turns = [("1 (after the user's note “Scrap the welcome card animation.”)", "I-TURN-1 Where do we stand on the welcome card animation?"),
                         ("2 (after Claude's note “Welcome card animation is back on.”)", "What's the plan for the welcome card animation?"),
                         ("3 (the user, by their own click)", "Plan it.")]
            for (label, message) in turns {
                let sent = try await turn(store, message)
                print("=== SAMPLE BEGIN I turn \(label) ===")
                for seat in seats { print("[\(seat)]"); for line in animationLines(sent[seat] ?? "") { print("  " + line) } }
                print("=== SAMPLE END I turn \(label) ===")
            }
            MP1Recorder.reply = nil
            print("INFO I notes saved: " + (store.activeProject?.memory ?? []).filter { $0.text.lowercased().contains("animation") }.map { "\($0.author): \($0.text)" }.joined(separator: " | "))
            store.shutdown(); store = nil
        }

        // MARK: J (fix-1, item 4): a brand-new Project with no setup. A fresh library, the default
        // "My Project" made by first-run setup, Grok added in Settings › Teammates, no decisions page,
        // nobody touching Alexandria. Shared decision NOTES are recalled directly; nothing is copied.
        do {
            let jURL = root.appendingPathComponent("J", isDirectory: true)
            try files.createDirectory(at: jURL, withIntermediateDirectories: true)
            store = open(jURL)
            guard store.storageError == nil else { throw nativeFailure("J: fresh library: \(store.storageError ?? "")") }
            let made = store.startFirstProject(name: "My Project", brief: nil, home: nil,
                                               seats: [ProviderSeat(agent: "claude", name: "Claude"), ProviderSeat(agent: "codex", name: "Codex")], recipients: ["claude", "codex"])
            check(made == nil, "J: first-run setup made “My Project” (\(made ?? "ok"))")
            let pid = store.activeProject!.id
            await store.start()
            try await wait("J: the first room connects") { !store.connecting && ["claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }
            let grokMade = store.createGrokTeammate(name: "Grok"), grokAdded = store.addGrokToProject(pid)
            check(grokMade && grokAdded, "J: Grok added in Settings › Teammates (created \(grokMade), added \(grokAdded))")
            guard store.newConversation(in: pid, title: "Group") else { throw nativeFailure("J: group room") }
            try await connected(store)
            let pagesAtStart = Set(store.libraryPages.map(\.id))
            check(store.activeProject?.name == "My Project" && store.activeProject?.decisionsPageID == nil
                  && !store.libraryPages.contains { ["settled decisions", "decisions"].contains($0.title.lowercased()) },
                  "J: “My Project” has no decisions page, and Alexandria has none to adopt")
            // One shared decision, saved by a teammate in the group room (the ordinary REMEMBER path).
            let decision = "Company logos on the welcome card stay in full color and fade in one at a time, 150 ms apart."
            MP1Recorder.reply = { agent, prompt in
                guard agent == "claude" else { return nil }
                if prompt.contains("J-SAVE") { return "Saved.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"\(decision)\"}>>" }
                if prompt.contains("J-PRIVATE") { return "Noted, just between us.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"PRIVATE-J The welcome card company logos are hand-drawn for the anniversary build.\"}>>" }
                return nil
            }
            _ = try await turn(store, "J-SAVE Let's lock the welcome card logos: full color, fading in one at a time, 150 ms apart.", to: ["claude"])
            let saved = store.activeProject?.memory?.first { $0.text == decision }
            check(saved != nil && saved?.isPrivate == false && saved?.kind == "decision", "J: the decision was saved as a shared decision note")
            func hasDecision(_ text: String) -> Bool { text.contains(decision) }
            func freshJRoom() async throws {
                guard store.newConversation(in: pid, title: "Ask \(UUID().uuidString.prefix(4))") else { throw nativeFailure("J: new room") }
                try await connected(store)
            }
            // Report only: whether it arrives as the saved decision note itself, whole, in the
            // always-sent decisions section (28eeb406 could only reach it as a Memory page passage).
            var asNote = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })
            func asDecisionNote(_ seat: String, _ text: String) {
                if let section = text.range(of: "Saved decisions that match this message"), text[section.upperBound...].components(separatedBy: "\n").prefix(12).contains(where: { $0.hasPrefix("- [decision]") && $0.contains(decision) }) { asNote[seat]! += 1 }
            }
            try await scenario("J1 new Project: decision in a new room", { store }, phrasings: MP1Phrasings.a, before: { _ in try await freshJRoom() }) { seat, text in asDecisionNote(seat, text); return hasDecision(text) }
            for seat in seats { record("J1 arrives as the saved decision note in the decisions section", seat, asNote[seat]!, 20, required: false) }
            asNote = Dictionary(uniqueKeysWithValues: seats.map { ($0, 0) })

            // J2: enough newer notes that the decision leaves the recent and standing notes.
            // Saved the ordinary way: Claude's replies in the group room, five REMEMBER markers each.
            let topics = ["sidebar spacing", "installer receipts", "Grok usage meter", "day dividers", "picture viewer", "Ariadne bookmarks", "room search", "question bar", "chime volume", "Midnight contrast"]
            func routine(_ number: Int) -> String { "Routine \(number): the \(topics[number % topics.count]) change in build \(number) has its receipt filed and checked." }
            let saving = MP1Recorder.reply
            MP1Recorder.reply = { agent, prompt in
                guard agent == "claude", let range = prompt.range(of: "J-BULK-") else { return saving?(agent, prompt) }
                let batch = Int(prompt[range.upperBound...].prefix { $0.isNumber }) ?? 0
                return "Filed.\n" + (1...5).map { k in
                    let number = batch * 5 + k
                    return "<<REMEMBER {\"kind\":\"\(number % 2 == 0 ? "decision" : "build")\",\"text\":\"\(routine(number))\"}>>"
                }.joined(separator: "\n")
            }
            guard store.newConversation(in: pid, title: "Bulk") else { throw nativeFailure("J2: bulk room") }
            try await connected(store)
            for batch in 0..<40 { _ = try await turn(store, "J-BULK-\(batch) File the receipts for this batch.", to: ["claude"]) }
            MP1Recorder.reply = saving
            let kept = (store.activeProject?.memory ?? []).filter { $0.text.hasPrefix("Routine ") }.count
            check(kept >= 60, "J2: at least 60 newer notes saved through teammates' replies (\(kept) of 200 kept; Silkwire folds near-repeats together)")
            let ordered = (store.activeProject?.memory ?? []).filter { !$0.isOutdated && !$0.isPrivate }.sorted { $0.createdAt > $1.createdAt }
            print("INFO J2: the Project holds \(ordered.count) shared notes; the decision is number \((ordered.firstIndex { $0.text == decision } ?? -2) + 1), newest first")
            let unrelated = store.memorySelection(query: "Plan it.").text
            let carrying = (MemoryCapsule.parts(for: unrelated) ?? []).filter { hasDecision($0.text) }.map(\.key)
            print("INFO J2: for “Plan it.”, the parts carrying the decision: \(carrying)")
            check(!carrying.contains("recent") && !carrying.contains("standing"), "J2: the decision is no longer among the saved notes sent (pushed out of the recent and standing notes)")
            try await scenario("J2 decision pushed out of the recent notes", { store }, phrasings: MP1Phrasings.a, before: { _ in try await freshJRoom() }) { seat, text in asDecisionNote(seat, text); return hasDecision(text) }
            for seat in seats { record("J2 arrives as the saved decision note in the decisions section", seat, asNote[seat]!, 20, required: false) }

            // J3: a decision saved in a private one-on-one never reaches anyone else.
            guard store.newFocusedChat(with: "claude", in: pid) else { throw nativeFailure("J3: one-on-one") }
            try await wait("J3: one-on-one connects") { !store.connecting && store.seats["claude"]?.state == "connected" }
            let oneOnOne = store.conversation.id
            _ = try await turn(store, "J-PRIVATE Between us: the anniversary build gets hand-drawn logos.", to: ["claude"])
            let secret = store.activeProject?.memory?.first { $0.text.hasPrefix("PRIVATE-J") }
            check(secret?.isPrivate == true && secret?.privateRoom == oneOnOne, "J3: the one-on-one decision was saved as private to that room")
            let ownParts = MemoryCapsule.parts(for: store.memorySelection(query: MP1Phrasings.a[0], room: oneOnOne).text) ?? []
            print("INFO J3: in its own one-on-one, the private note is in the shared decisions section: \(ownParts.contains { $0.key == "decisions" && $0.text.contains("PRIVATE-J") })")
            check(!ownParts.contains { $0.key == "decisions" && $0.text.contains("PRIVATE-J") }, "J3: even in its own one-on-one, the private note is never in the shared decisions section")
            try await scenario("J3 private one-on-one decision absent from other rooms", { store }, phrasings: MP1Phrasings.a, before: { _ in try await freshJRoom() }) { _, text in
                !text.contains("PRIVATE-J") && !text.contains("hand-drawn")
            }
            check(!store.libraryPages.contains { $0.librarySection == .shared && $0.body.contains("PRIVATE-J") && !ProjectMemory.isRecord($0) },
                  "J3: no shared Alexandria page carries the private decision")

            // J4: renaming the Project later changes nothing about which decisions it uses.
            var renamed = store.activeProject!; renamed.name = "Welcome Card Work"
            check(store.updateProject(renamed, reconnect: false) && store.activeProject?.name == "Welcome Card Work" && store.activeProject?.id == pid, "J4: the Project is renamed")
            try await scenario("J4 after renaming the Project", { store }, phrasings: MP1Phrasings.a, before: { _ in try await freshJRoom() }) { _, text in
                hasDecision(text) && !text.contains("PRIVATE-J")
            }
            MP1Recorder.reply = nil
            // Nothing was copied into Alexandria: no decisions page, and no new page other than the
            // notes' own Memory records and the diary carries the decision.
            let added = store.libraryPages.filter { !pagesAtStart.contains($0.id) }
            // The Memory system's own pages (each note's record, Recent, Index) and the diary already
            // existed before fix-1; anything else carrying the decision would be a copy.
            let memoryOwn = [ProjectMemory.recentTitle, ProjectMemory.indexTitle]
            let carriers = added.filter { $0.body.contains(decision) && !ProjectMemory.isRecord($0) && !DailyPage.isDaily($0) && !memoryOwn.contains($0.title) }
            print("INFO J: pages added during J: \(added.count); pages carrying the decision: \(added.filter { $0.body.contains(decision) }.map(\.title)); outside the Memory system's own pages and the diary: \(carriers.map(\.title))")
            check(store.activeProject?.decisionsPageID == nil && carriers.isEmpty, "J: no decisions page was made and no copy of the decision was written to Alexandria")
            store.shutdown(); store = nil
        }

        // MARK: Sizes
        for key in sizes.keys.sorted() {
            let values = sizes[key]!
            print("SIZE \(key) n=\(values.count) avg=\(values.reduce(0, +) / max(values.count, 1)) min=\(values.min() ?? 0) max=\(values.max() ?? 0)")
        }
        print("SUMMARY")
        for r in results { print("  \(r.scenario) · \(r.seat): \(r.passed)/\(r.total)" + (r.required ? "" : " (report only)")) }
        print(failures == 0 ? "MemoryPartOneTests: all required checks passed" : "MemoryPartOneTests: \(failures) required check(s) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
