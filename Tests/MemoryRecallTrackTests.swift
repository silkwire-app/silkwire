import Foundation

// Memory track acceptance (Jason, Nov 15). Synthetic data, a fresh disposable library and
// fake transports only: no provider, account or live library is touched.
//
// Save a preference in room A; quit and reopen; in a new room B with no shared transcript a
// different teammate retrieves it from memory; correct it and only the new version is used;
// forgetting removes it from briefings; one-on-one notes stay in their conversation; the
// daily team page takes short lines from group rooms and Jason.
@MainActor private final class RecallTransport: NativeAgentTransport {
    struct Prompt { let agent: String; let room: String; let text: String }
    static var prompts: [Prompt] = []
    /// Per teammate: what to answer, given the prompt it received.
    static var replies: [String: (String) -> String] = [:]
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, room: String
    init(agent: String, room: String) { self.agent = agent; self.room = room }
    func connect(_ old: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let id = old ?? ProviderIdentity(id: "synthetic-" + UUID().uuidString, started: false); identity = id; return id
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.prompts.append(.init(agent: agent, room: room, text: text))
        let reply = Self.replies[agent]?(text) ?? "Synthetic answer."
        eventHandler?(.delta(reply)); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic provider only") }
}

@main struct MemoryRecallTrackTests {
    static var checks = 0
    static var reviewFailures = 0
    static func reviewProbe(_ value: Bool, _ label: String) {
        checks += 1
        if !value { reviewFailures += 1 }
        print((value ? "PASS " : "FAIL ") + label)
    }
    static func check(_ value: Bool, _ name: String) throws {
        checks += 1; guard value else { print("FAIL " + name); throw nativeFailure(name) }; print("PASS " + name)
    }
    @MainActor static func wait(_ label: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Timed out: " + label)
    }
    static func remember(_ kind: String, _ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["kind": kind, "text": text], options: [.sortedKeys])
        return "<<REMEMBER " + String(decoding: data, as: UTF8.self) + ">>"
    }
    static func alexandria(_ fields: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        return "<<UPDATE_ALEXANDRIA " + String(decoding: data, as: UTF8.self) + ">>"
    }
    /// The saved-notes section of a prompt (header through how-to), apart from the room's own history.
    static func memory(_ prompt: String) -> String {
        guard let start = prompt.range(of: TeamMemory.header), let end = prompt.range(of: TeamMemory.howTo, range: start.upperBound..<prompt.endIndex) else { return "" }
        return String(prompt[start.lowerBound..<end.lowerBound])
    }
    /// Today's block of a prompt, when it was included.
    static func today(_ prompt: String) -> String {
        guard let start = prompt.range(of: "\nTODAY'S TEAM PAGE") else { return "" }
        let rest = prompt[start.lowerBound...]
        let end = rest.range(of: "put " + DailyPage.marker) ?? rest.range(of: DailyPage.privateRefusal)
        return String(rest[..<(end?.upperBound ?? rest.endIndex)])
    }
    /// The memory line a teammate quotes back: proof it came from the delivered memory.
    static func quote(_ prompt: String, _ word: String) -> String {
        memory(prompt).components(separatedBy: "\n").first { $0.hasPrefix("- [") && $0.contains(word) }.map { "From memory: " + $0 } ?? "Nothing in memory about " + word + "."
    }

    /// One real send from the room on screen to one teammate; returns the prompt its transport received.
    @MainActor static func send(_ store: ConversationStore, _ text: String, to agent: String) async throws -> String {
        store.conversation.recipient = agent; store.conversation.conversationRounds = 1
        if store.seats[agent]?.state != "connected" { store.connect() }
        try await wait("\(agent) connects") { !store.connecting && store.seats[agent]?.state == "connected" }
        let before = RecallTransport.prompts.count, room = store.conversation.id
        store.conversation.draft = text
        try check(store.canSend, "room is ready to send to \(agent)")
        store.send()
        try await wait("\(agent) answers") {
            RecallTransport.prompts.count > before && !store.busy
                && store.savedConversation(room)?.messages.last?.author == names[agent]
                && store.savedConversation(room)?.messages.last?.state == "completed"
        }
        try check(RecallTransport.prompts.last?.agent == agent, "the prompt went to \(agent)'s own transport")
        return RecallTransport.prompts.last!.text
    }
    @MainActor static func lastReply(_ store: ConversationStore, _ room: UUID) -> Message? {
        store.savedConversation(room)?.messages.last { $0.author != "Jason" }
    }
    /// A synthetic profile name, so the user's own lines prove they use it.
    static let profileName = "Robin"
    static func briefing(_ pages: [LibraryPage]) -> String {
        pages.filter { [ProjectMemory.recentTitle, ProjectMemory.indexTitle].contains($0.title) }.map(\.body).joined(separator: "\n")
    }

    @MainActor static func flow(_ root: URL, sqlite: Bool) async throws {
        let label = sqlite ? "SQLite" : "JSON"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        RecallTransport.prompts = []; RecallTransport.replies = [:]
        let env = WorkspaceEnvironment(staging: true, library: root)
        func open() -> ConversationStore {
            let store = ConversationStore(directory: root, transportFactory: { agent, room in RecallTransport(agent: agent, room: room) },
                                          environment: env, workspaceSandbox: env, sqlite: sqlite)
            store.completionHandler = { _ in }; store.builderCompletionHandler = {}
            return store
        }
        func reopen(_ current: inout ConversationStore?) async throws {
            current!.shutdown(); _ = await current!.saveDurably()
            weak var previous = current; current = nil
            try await wait("old store releases the library") { previous == nil }
            current = open()
            try check(current!.storageError == nil && current!.savesToSQLite == sqlite, "\(label): the library reopens with the same storage")
        }

        // Fresh library: nothing saved yet, only Silkwire's bare placeholder.
        var store: ConversationStore? = open()
        try check(store!.storageError == nil && store!.projects.count == 1 && store!.projects[0].autoPlaceholder == true
                  && (store!.projects[0].memory ?? []).isEmpty && (store!.projects[0].library ?? []).isEmpty, "\(label): fresh library starts empty")
        // The user names the local OpenClaw seat; lines and notes carry that name, never "OpenClaw".
        try check(store!.setLocalOpenClawDisplayName("Eve") && names["eve"] == "Eve", "\(label): the user names the local seat Eve")
        var team = Project(); team.name = "Synthetic recall Project"
        try check(store!.createProject(team, conversationTitle: "Room A", reconnect: false), "create a Project with the default team")
        let projectID = team.id, roomA = store!.conversation.id
        func project() -> Project { store!.savedProject(projectID)! }

        // 1. Room A: Claude saves Jason's preference.
        RecallTransport.replies["claude"] = { _ in "Noted.\n" + remember("preference", "Jason prefers TEAL_RIVER_7 for chart accents.") }
        _ = try await send(store!, "ROOM_A_ONLY_PHRASE: please remember I like TEAL_RIVER_7 for chart accents.", to: "claude")
        try await wait("note captured") { (project().memory ?? []).contains { $0.text.contains("TEAL_RIVER_7") } }
        let saved = project().memory!.first { $0.text.contains("TEAL_RIVER_7") }!
        try check(saved.author == "Claude" && saved.kind == "preference" && !saved.isPrivate, "room A's preference is a shared team note by Claude")
        let record = project().library!.first { $0.id == saved.id }
        try check(record.map(ProjectMemory.isRecord) == true && record!.body.contains(roomA.uuidString), "its Alexandria record keeps room A as provenance")
        try check(briefing(project().library!).contains("TEAL_RIVER_7"), "the shared briefing (Recent) carries it")
        try check(lastReply(store!, roomA)?.text == "Noted." && lastReply(store!, roomA)?.detail?.contains("Saved 1 team note") == true, "the marker leaves room A's transcript and Jason sees the notice")

        // 2. Quit and reopen.
        try await reopen(&store)
        try check(project().memory?.contains(saved) == true && project().library?.contains { $0.id == saved.id } == true, "\(label): note and record survive quit and reopen")

        // 3. New room B, no shared transcript; a different teammate (Eve) retrieves it.
        try check(store!.newConversation(title: "Room B", reconnect: false), "open a new room B")
        let roomB = store!.conversation.id
        try check(roomB != roomA && store!.conversation.projectID == projectID && store!.conversation.messages.isEmpty, "room B is new, in the same Project, with an empty transcript")
        RecallTransport.replies["eve"] = { quote($0, "chart accents") }
        let eveFirst = try await send(store!, "Which chart accent colour do I prefer?", to: "eve")
        try check(memory(eveFirst).contains("TEAL_RIVER_7"), "Eve's prompt in room B carries the preference from memory")
        try check(!eveFirst.contains("ROOM_A_ONLY_PHRASE") && !eveFirst.contains("please remember I like"), "room B's prompt carries no room A transcript")
        try check(lastReply(store!, roomB)?.text.contains("TEAL_RIVER_7") == true && lastReply(store!, roomB)?.author == names["eve"], "Eve answers from memory in room B")
        try check(store!.savedConversation(roomB)?.memoryDeliveries?.last?.manifest.notes.contains(saved.id) == true, "room B's delivery manifest records the note")
        let found = try AlexandriaReader.perform(.init(action: AlexandriaReader.searchAction, query: "TEAL_RIVER_7"), pages: project().library)
        try check(found["state"] as? String == "found", "alexandria_search from room B also finds it")

        // 4. A one-on-one with Claude: its notes stay there, and it cannot write today's shared page.
        try check(store!.newFocusedChat(with: "claude"), "open a one-on-one with Claude")
        let roomP = store!.conversation.id
        RecallTransport.replies["claude"] = { prompt in
            memory(prompt).contains("PLUM_PRIVATE_3") ? "Still private: PLUM_PRIVATE_3." :
                "Kept here.\n" + remember("preference", "PLUM_PRIVATE_3 is the codename for this one-on-one only.") + "\n"
                + alexandria(["mode": "today", "body": "PLUM_PRIVATE_3 leak attempt"])
        }
        _ = try await send(store!, "Keep PLUM_PRIVATE_3 between us.", to: "claude")
        try await wait("private note captured") { (project().memory ?? []).contains { $0.text.contains("PLUM_PRIVATE_3") } }
        let secret = project().memory!.first { $0.text.contains("PLUM_PRIVATE_3") }!
        try check(secret.privateRoom == roomP, "a one-on-one note is private to that conversation")
        try check(!project().library!.contains { $0.id == secret.id || $0.body.contains("PLUM_PRIVATE_3") }, "it has no Alexandria page and appears on no page (briefing, index, daily)")
        let secretSearch = try AlexandriaReader.perform(.init(action: AlexandriaReader.searchAction, query: "PLUM_PRIVATE_3"), pages: project().library)
        try check(secretSearch["state"] as? String == "noMatch" && Alexandria.search(project().library!, query: "PLUM_PRIVATE_3").isEmpty, "no teammate or user search finds it")
        let pDetail = lastReply(store!, roomP)?.detail ?? ""
        try check(pDetail.contains("private to this one-on-one") && pDetail.contains(DailyPage.privateRefusal), "Jason sees it was kept private and the daily line was refused")
        try check(DailyPage.page(for: Date(), in: project().library!) == nil, "nothing from the one-on-one reached today's page on its own")
        // The user can still share a line they choose from the one-on-one, under their profile name.
        let pickable = DailyPage.candidates("Kept here.\n- **Pitch review** moved to Friday.\n```\ncode\n```\n<<REMEMBER {}>>")
        try check(pickable == ["Kept here.", "Pitch review moved to Friday."], "Share to Today offers the message's plain lines, without markers or code")
        try check(store!.shareToTodayResult(pickable[1], project: projectID) == nil, "the user shares one chosen line from the one-on-one")
        let sharedLine = DailyPage.lines(DailyPage.page(for: Date(), in: project().library!)!.body)
        try check(sharedLine == ["- Pitch review moved to Friday. — " + profileName], "only that line is on today's page, signed with the profile name")
        let pAgain = try await send(store!, "What is our codename?", to: "claude")
        try check(memory(pAgain).contains("PLUM_PRIVATE_3") && memory(pAgain).contains("TEAL_RIVER_7"), "the one-on-one still receives its own note and the shared ones")
        try check(store!.selectConversation(roomB), "back to room B")
        let eveAfterPrivate = try await send(store!, "Anything new about chart accents?", to: "eve")
        RecallTransport.replies["claude"] = { _ in "Synthetic answer." }
        let claudeInB = try await send(store!, "Claude, what is our codename?", to: "claude")
        try check(!eveAfterPrivate.contains("PLUM_PRIVATE_3") && !claudeInB.contains("PLUM_PRIVATE_3"), "room B never receives the one-on-one note, for Eve or for Claude in another room")

        // 5. Daily team page: lines from a group room's teammate and from Jason; Markdown, short.
        RecallTransport.replies["eve"] = { _ in "Added.\n" + alexandria(["mode": "today", "body": "Picked TEAL_RIVER_7\nfor charts in the recall drill."]) }
        _ = try await send(store!, "Add today's line, please.", to: "eve")
        var daily = DailyPage.page(for: Date(), in: project().library!)
        try check(daily?.section == "shared" && daily?.title == DailyPage.title(Date()) && daily?.createdBy == ReplyScroll.userAuthor && daily?.updatedBy == "Eve", "Eve's line joins the shared line on today's page")
        try check(daily!.body.hasPrefix("# ") && daily!.body.contains(DailyPage.intro) && daily!.body.contains("- Picked TEAL_RIVER_7 for charts in the recall drill. — Eve"),
                  "the page is Markdown: a dated heading, the intro and one attributed bullet line")
        try check(lastReply(store!, roomB)?.text == "Added." && lastReply(store!, roomB)?.detail?.contains("Added to Alexandria · " + DailyPage.title(Date())) == true, "the marker leaves the transcript with a save notice")
        if case .saved = store!.addToDailyPage("Jason ran the synthetic recall drill.", project: projectID, author: "Jason") {} else { try check(false, "Jason adds a line") }
        try check(store!.addToDailyPage("jason ran the synthetic recall drill.", project: projectID, author: "Jason") != .unchanged
                  && DailyPage.lines(DailyPage.page(for: Date(), in: project().library!)!.body).count == 3, "a repeated line is refused")
        try check(DailyPage.page(for: Date(), in: project().library!)!.body.contains("- Jason ran the synthetic recall drill. — " + profileName), "the user's line carries the profile name, not a built-in one")
        RecallTransport.replies["eve"] = { _ in alexandria(["pageID": daily!.id.uuidString, "baseRevision": 3, "body": "Replaced with a work log."]) }
        _ = try await send(store!, "Try replacing it.", to: "eve")
        daily = DailyPage.page(for: Date(), in: project().library!)
        try check(daily!.revision == 3 && !daily!.body.contains("Replaced with") && lastReply(store!, roomB)?.detail?.contains("kept by its own tools") == true, "a teammate cannot replace the daily page wholesale")
        RecallTransport.replies["eve"] = { quote($0, "chart accents") }
        let eveDaily = try await send(store!, "What did we note today?", to: "eve")
        try check(eveDaily.contains("TODAY'S TEAM PAGE") && eveDaily.contains("Jason ran the synthetic recall drill."), "the next request carries today's page")
        let reader = try AlexandriaReader.perform(.init(action: AlexandriaReader.searchAction, query: "recall drill"), pages: project().library)
        try check((reader["results"] as? [[String: Any]])?.contains { $0["pageId"] as? String == daily!.id.uuidString && ($0["memoryStatus"] as? String)?.hasPrefix("dated daily page") == true } == true,
                  "daily pages are searchable later, labelled as dated history")

        // 6. Correct it: only the new version is used from now on.
        let page = project().library!.first { $0.id == saved.id }!
        let correctionID = store!.supersedeMemory(saved, projectID: projectID, pageRevision: page.revision,
                                                  correction: "Jason prefers AMBER_DUNE_9 for chart accents.", claim: .jasonDecision)
        try check(correctionID != nil, "Jason corrects the preference in Settings")
        let eveCorrected = try await send(store!, "Which chart accent colour do I prefer now?", to: "eve")
        try check(memory(eveCorrected).contains("AMBER_DUNE_9") && !memory(eveCorrected).contains("TEAL_RIVER_7"), "Eve's next prompt carries only the correction in its memory")
        // (Room B's own transcript still quotes the old colour; only memory and Today are checked here.)
        try check(today(eveCorrected).contains("Jason ran the synthetic recall drill.") && !today(eveCorrected).contains("TEAL_RIVER_7"), "Today travels with Eve's prompt, without the old colour")
        let diary = DailyPage.page(for: Date(), in: project().library!)!
        try check(diary.body.contains("- ~~Picked TEAL_RIVER_7 for charts in the recall drill. — Eve~~ _(" + DailyPage.heldLabel + DailyPage.HoldReason.corrected.rawValue + ")_")
                  && diary.body.contains("- Jason ran the synthetic recall drill. — " + profileName), "the diary keeps the old line as struck, labelled history and leaves the others alone")
        let copy = root.appendingPathComponent("Alexandria Recovery/\(projectID.uuidString)/\(diary.id.uuidString)/revision-\(diary.revision - 1).json")
        try check((try? JSONDecoder().decode(LibraryPage.self, from: Data(contentsOf: copy)))?.body.contains("- Picked TEAL_RIVER_7 for charts") == true, "a recovery copy keeps the page as it was before the correction")
        let todayNow = DailyPage.context(project().library!, now: Date(), canAdd: true, obsolete: DailyPage.obsolete(in: project().memory!, room: roomB))
        try check(!todayNow.contains("TEAL_RIVER_7") && todayNow.contains("Jason ran the synthetic recall drill.") && todayNow.contains("1 line left out"),
                  "today's block, whenever it fits, carries the other lines and never the corrected one")
        try check(lastReply(store!, roomB)?.text.contains("AMBER_DUNE_9") == true && lastReply(store!, roomB)?.text.contains("TEAL") == false, "Eve answers with the new version")
        RecallTransport.replies["eve"] = { _ in "Adding.\n" + alexandria(["mode": "today", "body": "Chart accents stay TEAL_RIVER_7."]) }
        _ = try await send(store!, "Add the colour to today's page.", to: "eve")
        try check(!DailyPage.page(for: Date(), in: project().library!)!.body.contains("stay TEAL_RIVER_7") && lastReply(store!, roomB)?.detail?.contains("corrected earlier") == true,
                  "a teammate cannot write the corrected fact back onto today's page")
        try check(store!.shareToTodayResult("Chart accents: TEAL_RIVER_7", project: projectID) != nil, "nor can a shared line from a conversation")
        RecallTransport.replies["eve"] = { quote($0, "chart accents") }
        try check(!briefing(project().library!).contains("TEAL_RIVER_7") && briefing(project().library!).contains("AMBER_DUNE_9"), "Recent and Index show the new version and never the old as current")
        try check(Alexandria.search(project().library!, query: "TEAL_RIVER_7 for chart accents").isEmpty, "default search no longer returns the old version")
        // A teammate whose transcript still has the old words cannot save them back as current.
        try check(store!.selectConversation(roomA), "back to room A, whose transcript still has the old preference")
        RecallTransport.replies["claude"] = { _ in "Re-noting.\n" + remember("preference", "Jason prefers TEAL_RIVER_7 for chart accents.") }
        _ = try await send(store!, "Remind the team about my accent colour.", to: "claude")
        try check(!(project().memory ?? []).contains { !$0.isOutdated && $0.text.contains("TEAL_RIVER_7") }
                  && lastReply(store!, roomA)?.detail?.contains("you corrected it earlier") == true, "re-saving the corrected words is refused: corrections win")
        // Nor can it come back as a private note in the one-on-one.
        try check(store!.selectConversation(roomP), "to the one-on-one")
        _ = try await send(store!, "Note my accent colour here.", to: "claude")
        try check(!(project().memory ?? []).contains { !$0.isOutdated && $0.text.contains("TEAL_RIVER_7") }
                  && lastReply(store!, roomP)?.detail?.contains("you corrected it earlier") == true, "a one-on-one cannot re-save the corrected shared words either")
        try check(store!.newConversation(title: "Room C", reconnect: false), "open a new room C")
        RecallTransport.replies["codex"] = { quote($0, "chart accents") }
        let codexC = try await send(store!, "Which accent colour?", to: "codex")
        try check(codexC.contains("AMBER_DUNE_9") && !codexC.contains("TEAL_RIVER_7 for chart accents"), "a third teammate in a third room also gets only the correction")
        try await reopen(&store)
        let roomCAfter = store!.conversation.id
        let codexReopened = try await send(store!, "After reopening, which accent colour?", to: "codex")
        try check(memory(codexReopened).contains("AMBER_DUNE_9") && !codexReopened.contains("TEAL_RIVER_7 for chart accents") && roomCAfter == store!.conversation.id,
                  "\(label): after another reopen, still only the correction")

        // Review fixture: a realistic larger wiki triggers the production write-index
        // fallback, leaving room for Today. Do not change the 4,000-character budget.
        for index in 0..<32 {
            let title = "Unrelated reference \(index) " + String(repeating: "x", count: 80)
            guard case .saved = store!.saveLibraryPage(project: projectID, id: UUID(), section: "shared", title: title,
                body: "Synthetic reference material.", baseRevision: nil, author: "Jason") else {
                throw nativeFailure("Could not create review reference page")
            }
        }
        // An unrelated long planning page keeps the all-or-nothing continuity extra
        // over budget even after Forget shortens Recent/Index. Today can then fit.
        guard case .saved = store!.saveLibraryPage(project: projectID, id: UUID(), section: "shared", title: FutureStore.pageTitle,
            body: "# Planning\n" + String(repeating: "Unrelated roadmap material.\n", count: 240), baseRevision: nil, author: "Jason") else {
            throw nativeFailure("Could not create review planning page")
        }
        try check(store!.alexandriaContinuityContext.utf16.count > TeamMemory.deliveredLimit,
                  "\(label): unrelated planning context leaves the production selector room for Today")
        try check(store!.alexandriaWriteContext.utf16.count >= TeamMemory.deliveredLimit,
                  "\(label): real page index uses the existing compact-write fallback")
        try check(store!.newConversation(title: "Review corrected diary", reconnect: false), "review opens a fresh room after correction")
        try check(store!.conversation.messages.isEmpty, "corrected-diary review room has no transcript")
        let correctedDiaryPrompt = try await send(store!, "Summarize today's diary.", to: "codex")
        try check(correctedDiaryPrompt.contains("TODAY'S TEAM PAGE") && correctedDiaryPrompt.contains("Jason ran the synthetic recall drill."),
                  "\(label): corrected-fact transport prompt actually includes Today and its harmless control line")
        try check(memory(correctedDiaryPrompt).contains("AMBER_DUNE_9") && !memory(correctedDiaryPrompt).contains("TEAL_RIVER_7"),
                  "\(label): current memory itself contains only the corrected fact")
        reviewProbe(!correctedDiaryPrompt.contains("TEAL_RIVER_7"),
                    "\(label): with Today delivered, complete fresh-room prompt excludes the obsolete fact")

        // 7. Forget the corrected note: the whole chain leaves memory and the briefing.
        let current = project().memory!.first { $0.id == correctionID }!
        store!.forgetMemory(current, projectID: projectID)
        try check(!(project().memory ?? []).contains { $0.text.contains("TEAL_RIVER_7") || $0.text.contains("AMBER_DUNE_9") }
                  && !project().library!.contains { $0.id == saved.id || $0.id == correctionID }, "forget removes the correction and its earlier version, notes and record pages")
        try check(!briefing(project().library!).contains("TEAL_RIVER_7") && !briefing(project().library!).contains("AMBER_DUNE_9"), "forgotten note leaves Recent and Index")
        let codexForgot = try await send(store!, "Which accent colour, now?", to: "codex")
        try check(!memory(codexForgot).contains("AMBER_DUNE_9") && !memory(codexForgot).contains("TEAL_RIVER_7") && !memory(codexForgot).isEmpty, "the next prompt's memory carries neither version")
        try check(project().memory!.contains { $0.id == secret.id }, "forgetting a shared note leaves other notes, including private ones, alone")
        store!.forgetMemory(secret, projectID: projectID)
        try check(!(project().memory ?? []).contains { $0.id == secret.id }, "a private note can be forgotten too")
        try await reopen(&store)
        try check(!(project().memory ?? []).contains { $0.text.contains("TEAL_RIVER_7") || $0.text.contains("AMBER_DUNE_9") || $0.text.contains("PLUM_PRIVATE_3") }, "\(label): forgotten notes stay gone after reopening")
        try check(DailyPage.page(for: Date(), in: project().library!)!.body.contains("~~Picked TEAL_RIVER_7 for charts in the recall drill. — Eve~~"), "\(label): the diary still holds its dated, struck line after Forget and reopening")
        try check(store!.newConversation(title: "Review forgotten diary", reconnect: false), "review opens a fresh room after Forget and restart")
        try check(store!.conversation.messages.isEmpty, "forgotten-diary review room has no transcript")
        let forgottenDiaryPrompt = try await send(store!, "Summarize today's diary.", to: "codex")
        try check(forgottenDiaryPrompt.contains("TODAY'S TEAM PAGE") && forgottenDiaryPrompt.contains("Jason ran the synthetic recall drill."),
                  "\(label): post-Forget transport prompt actually includes Today and its harmless control line")
        try check(!memory(forgottenDiaryPrompt).contains("TEAL_RIVER_7") && !memory(forgottenDiaryPrompt).contains("AMBER_DUNE_9"),
                  "\(label): saved-notes section excludes both forgotten versions")
        reviewProbe(!forgottenDiaryPrompt.contains("TEAL_RIVER_7") && !forgottenDiaryPrompt.contains("AMBER_DUNE_9"),
                    "\(label): with Today delivered, complete fresh-room prompt excludes both forgotten versions after restart")

        // Review regression: a teammate in the old room still has the forgotten
        // words in its transcript. The user does NOT re-enter or reauthorize them.
        // Exercise the real today-marker ingestion, then inspect another room's
        // complete transport prompt after reopening, with a harmless Today control.
        try check(store!.selectConversation(roomB), "\(label): return to the old room holding the forgotten words")
        RecallTransport.replies["eve"] = { _ in "Diary update.\n" + alexandria(["mode": "today", "body": "Chart accents stay TEAL_RIVER_7."]) }
        _ = try await send(store!, "Record any diary update you need.", to: "eve")
        let afterReplay = DailyPage.lines(DailyPage.page(for: Date(), in: project().library!)!.body)
        reviewProbe(!afterReplay.contains { !DailyPage.isHeld($0) && $0.contains("TEAL_RIVER_7") },
                    "\(label): after Forget, a teammate cannot resurrect the old fact as a new active Today line")
        try await reopen(&store)
        try check(store!.newConversation(title: "Review teammate replay after Forget", reconnect: false), "\(label): open a fresh room after the teammate replay and restart")
        try check(store!.conversation.messages.isEmpty, "\(label): replay review room has no transcript")
        let replayPrompt = try await send(store!, "Summarize today's diary.", to: "codex")
        try check(replayPrompt.contains("TODAY'S TEAM PAGE") && replayPrompt.contains("Jason ran the synthetic recall drill."),
                  "\(label): replay review prompt actually delivers Today and its harmless control")
        reviewProbe(!replayPrompt.contains("TEAL_RIVER_7") && !replayPrompt.contains("AMBER_DUNE_9"),
                    "\(label): complete fresh-room prompt still excludes forgotten facts after a teammate's attempted re-add")
        // The user may still put a forgotten fact back on purpose; only teammates' repeats are refused.
        let restored: Bool = { if case .saved = store!.shareToToday("Chart accents are TEAL_RIVER_7 again.", project: projectID) { return true }; return false }()
        try check(restored && DailyPage.lines(DailyPage.page(for: Date(), in: project().library!)!.body).contains { !DailyPage.isHeld($0) && $0.contains("TEAL_RIVER_7") },
                  "\(label): the user's own Share to Today can restore a forgotten fact")
        store!.shutdown(); _ = await store!.saveDurably()
    }

    /// The same privacy and correction rules at the function level.
    @MainActor static func units() throws {
        let legacy = try JSONDecoder().decode(MemoryNote.self, from: Data(#"{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","kind":"preference","text":"Legacy","author":"Eve","createdAt":0}"#.utf8))
        try check(legacy.privateRoom == nil && legacy.visible(in: UUID()), "notes saved before this change decode as shared")
        let room = UUID(), other = UUID()
        let mine = MemoryNote(kind: "preference", text: "Same words", author: "Claude", privateRoom: room)
        try check(mine.visible(in: room) && !mine.visible(in: other) && !mine.visible(in: nil), "a private note is visible only in its own room")
        let shared = MemoryNote(kind: "preference", text: "Same words", author: "Eve")
        try check(TeamMemory.merge([mine], adding: [shared]).count == 2 && TeamMemory.merge([shared], adding: [shared]).count == 1, "dedup compares notes in the same scope")
        let pages = try ProjectMemory.updatedPages([], notes: [mine, shared], roomID: room, requestID: "r")
        try check(!pages.contains { $0.id == mine.id || $0.body.contains(mine.id.uuidString) } && pages.contains { $0.id == shared.id }, "private notes never get Alexandria pages")
        try check(MemoryCapsule.noteEntry(mine).hasSuffix("; private to this one-on-one)") && MemoryCapsule.noteEntry(shared).hasSuffix(")"), "note entries are closed and say when private")
        // Private correction stays private and touches no page.
        var p = Project(); p.memory = [mine, shared]; p.library = pages
        let fixed = try SharedMemoryCorrection.apply(to: p, original: mine, pageRevision: nil, text: "Different words", claim: .unclassified)
        var withToday = p
        _ = Alexandria.save(&withToday.library!, id: UUID(), section: "shared", title: DailyPage.title(Date()), body: DailyPage.newBody(Date()) + "\n- Same words — Robin\n", author: "Jason", baseRevision: nil)
        let privateFix = try SharedMemoryCorrection.apply(to: withToday, original: mine, pageRevision: nil, text: "Different words", claim: .unclassified)
        try check(privateFix.project.library == withToday.library && DailyPage.deliverable(["- Same words — Robin"], obsolete: DailyPage.obsolete(in: privateFix.project.memory!, room: room)).isEmpty
                  && DailyPage.deliverable(["- Same words — Robin"], obsolete: DailyPage.obsolete(in: privateFix.project.memory!, room: other)).count == 1,
                  "a private correction changes no shared page; only its own room's briefings leave the line out")
        try check(fixed.correction.privateRoom == room && fixed.project.library == p.library && fixed.project.memory!.first { $0.id == mine.id }!.replacedBy == fixed.correction.id,
                  "correcting a private note keeps the correction private and leaves Alexandria untouched")
        let a = MemoryNote(kind: "decision", text: "A", author: "Jason")
        var b = MemoryNote(kind: "decision", text: "B", author: "Jason"); b.corrects = a.id
        var c = MemoryNote(kind: "decision", text: "C", author: "Jason"); c.corrects = b.id
        var loose = MemoryNote(kind: "decision", text: "Loose", author: "Jason"); loose.replacedBy = c.id
        let all = [a, b, c, loose, shared]
        try check(Set(SharedMemoryCorrection.chain(of: a, in: all).map(\.id)) == [a.id, b.id, c.id]
                  && Set(SharedMemoryCorrection.chain(of: c, in: all).map(\.id)) == [a.id, b.id, c.id]
                  && SharedMemoryCorrection.chain(of: shared, in: all).map(\.id) == [shared.id], "the chain follows explicit corrections both ways and nothing else")
        var oldA = a; oldA.outdatedAt = Date()
        var oldPrivate = MemoryNote(kind: "decision", text: "P", author: "Jason", privateRoom: room); oldPrivate.outdatedAt = Date()
        var fixedPrivate = MemoryNote(kind: "decision", text: "Q", author: "Jason", privateRoom: room); fixedPrivate.corrects = oldPrivate.id
        let corrections = [oldA, b, oldPrivate, fixedPrivate]
        try check(SharedMemoryCorrection.isCorrectedText("a", scope: nil, in: corrections) && SharedMemoryCorrection.isCorrectedText("a", scope: room, in: corrections)
                  && SharedMemoryCorrection.isCorrectedText("p", scope: room, in: corrections) && !SharedMemoryCorrection.isCorrectedText("p", scope: nil, in: corrections)
                  && !SharedMemoryCorrection.isCorrectedText("p", scope: other, in: corrections) && !SharedMemoryCorrection.isCorrectedText("Loose", scope: nil, in: all),
                  "corrected words are refused wherever the corrected note was visible: shared everywhere, private only in its room")
        // Daily page format and limits, in a fixed time zone near midnight UTC.
        var central = Calendar(identifier: .gregorian); central.timeZone = TimeZone(identifier: "America/Chicago")!
        let lateEvening = ISO8601DateFormatter().date(from: "2026-11-16T04:30:00Z")! // Nov 15, 10:30 pm in Beaumont
        try check(DailyPage.title(lateEvening, calendar: central) == "Daily / 2026-11-15" && DailyPage.newBody(lateEvening, calendar: central).hasPrefix("# Sunday, November 15, 2026\n"),
                  "the day follows the local calendar, not UTC")
        var body = DailyPage.newBody(lateEvening, calendar: central)
        body = try DailyPage.appending("  - First\nline  ", author: "Codex", to: body)
        try check(body.hasSuffix("\n\n- First line — Codex\n"), "a line is cleaned to one bullet with its author")
        for i in 2...DailyPage.maxLines { body = try DailyPage.appending("Line \(i)", author: "Eve", to: body) }
        try check((try? DailyPage.appending("One too many", author: "Eve", to: body)) == nil, "a day holds at most \(DailyPage.maxLines) lines")
        try check((try? DailyPage.clean(String(repeating: "x", count: DailyPage.lineLimit + 1))) == nil && (try? DailyPage.clean(" \n ")) == nil, "overlong and empty lines are refused")
        // 2b19f18's first-run rule: text that reaches prompts or notices names nobody.
        let surfaces = [TeamMemory.howTo, AlexandriaAgentWrite.howTo, DailyPage.intro, DailyPage.privateRefusal,
                        DailyPage.context([], now: Date(), canAdd: true), DailyPage.context([], now: Date(), canAdd: false),
                        MemoryClaim.allCases.map(\.label).joined(separator: " ")]
        // (A note's author is still the internal author ID, ReplyScroll.userAuthor, as everywhere else in 2b19f18.)
        try check(!surfaces.contains { $0.range(of: "\\b(Jason|Eve|Hedy|Glyph|Trace)\\b", options: .regularExpression) != nil }, "new prompt and label text names no person")
        // Corrected, outdated and forgotten facts leave Today's briefing; the diary keeps them.
        let teal = DailyPage.Obsolete(text: "Use teal for chart accents.", replacement: "Use amber for chart accents.")
        try check(DailyPage.restates("Went with teal on the charts", teal) && !DailyPage.restates("Teal looks great on the logo", teal)
                  && !DailyPage.restates("Use amber for chart accents", teal), "a correction holds lines with the changed words in the old context only")
        let gone = DailyPage.Obsolete(text: "Release train leaves on Thursday mornings.")
        try check(DailyPage.restates("The release train leaves Thursday", gone) && !DailyPage.restates("Thursday standup moved", gone), "a forgotten note holds lines carrying most of its terms")
        var page = Project(); page.library = []
        _ = Alexandria.save(&page.library!, id: UUID(), section: "shared", title: DailyPage.title(Date()), body: DailyPage.newBody(Date()) + "\n- Went with teal on the charts — Eve\n- Lunch at noon — Robin\n", author: "Eve", baseRevision: nil)
        let heldPages = DailyPage.holding(page.library!, obsolete: [teal], reason: .outdated, author: ReplyScroll.userAuthor)
        let heldLines = DailyPage.lines(heldPages[0].body)
        try check(heldLines.count == 2 && DailyPage.isHeld(heldLines[0]) && !DailyPage.isHeld(heldLines[1]) && heldPages[0].revision == 2, "holding strikes only the matching line, as a new page revision")
        try check(DailyPage.deliverable(heldLines, obsolete: []) == ["- Lunch at noon — Robin"] && DailyPage.deliverable(DailyPage.lines(page.library![0].body), obsolete: [teal]) == ["- Lunch at noon — Robin"],
                  "briefings skip struck lines, and lines restating an obsolete note even when not struck")
        let back = DailyPage.releasing(heldPages, note: teal.text, author: ReplyScroll.userAuthor)
        try check(back[0].body == page.library![0].body, "putting an outdated note back releases exactly the lines it held")
        try check(DailyPage.releasing(DailyPage.holding(page.library!, obsolete: [teal], reason: .forgotten, author: "x"), note: teal.text, author: "x")[0].body != page.library![0].body,
                  "a forgotten note's lines are never released")
        // Pass-5 fix 2: a teammate's line repeating a struck line is refused; one that shares a topic is not.
        let forgottenPages = DailyPage.holding(page.library!, obsolete: [DailyPage.Obsolete(text: "Went with teal on the charts")], reason: .forgotten, author: "x")
        try check(DailyPage.echoesHeld("Chart accents stay teal", in: forgottenPages, current: []), "a teammate's paraphrase of a forgotten diary line is recognized")
        try check(!DailyPage.echoesHeld("Charts are due Friday", in: forgottenPages, current: []) && !DailyPage.echoesHeld("Lunch moved to one", in: forgottenPages, current: []),
                  "a line sharing one word or none with a struck line is still added")
        // Nov 16 review: an unrelated current note or live Today line that shares one word is not
        // permission to restore the struck fact (this used to pass the bypass).
        try check(DailyPage.echoesHeld("Chart accents stay teal", in: forgottenPages, current: ["Teal is the logo colour."])
                  && DailyPage.echoesHeld("Chart accents stay teal", in: forgottenPages, current: ["Teal is the logo colour.", "Charts are due Friday."])
                  && DailyPage.echoesHeld("Teal again on the charts", in: forgottenPages, current: ["Teal is the logo colour."]),
                  "an unrelated current note sharing a word does not open a way back for the struck fact")
        var liveTeal = page.library!
        _ = Alexandria.save(&liveTeal, id: UUID(), section: "shared", title: DailyPage.title(Date().addingTimeInterval(-86_400)), body: DailyPage.newBody(Date()) + "\n- Teal mugs ordered for the team — Robin\n", author: "Robin", baseRevision: nil)
        let liveTealForgotten = DailyPage.holding(liveTeal, obsolete: [DailyPage.Obsolete(text: "Went with teal on the charts")], reason: .forgotten, author: "x")
        try check(DailyPage.echoesHeld("Chart accents stay teal", in: liveTealForgotten, current: []), "nor does an unrelated live Today line sharing a word")
        // Genuinely different facts that merely share a topic, or repeat a fact that is still current, are still added.
        try check(!DailyPage.echoesHeld("Teal is the logo colour", in: forgottenPages, current: ["Teal is the logo colour."])
                  && !DailyPage.echoesHeld("Charts are due Friday", in: forgottenPages, current: ["Teal is the logo colour."])
                  && !DailyPage.echoesHeld("Chart accents stay teal", in: forgottenPages, current: ["Chart accents are teal again (the user put it back)."]),
                  "a line sharing a topic, or repeating a current note that says every shared word, is still added")
        try check(!DailyPage.echoesHeld("Chart accents stay teal", in: page.library!, current: []), "nothing is refused by this check without a struck line (room provenance covers facts never on Today)")
        var oldNote = MemoryNote(kind: "preference", text: teal.text, author: "Eve"); oldNote.outdatedAt = Date()
        var newNote = MemoryNote(kind: "preference", text: teal.replacement!, author: ReplyScroll.userAuthor); newNote.corrects = oldNote.id
        try check(DailyPage.obsolete(in: [oldNote, newNote], room: UUID()) == [teal], "a room's obsolete list pairs each outdated note with its correction")
        // Names: a teammate's own name; OpenClaw only names the app; the user's lines use the profile.
        try check(MemoryNames.label("OpenClaw") == MemoryNames.unnamedTeammate && MemoryNames.label("Hedy") == "Hedy" && MemoryNames.label(ReplyScroll.userAuthor) == profileName,
                  "memory surfaces never call a teammate OpenClaw and sign the user's lines with the profile name")
        // First-day tidy fix 3: the label a teammate reads follows "Let my teammates use this name".
        // This fixture saves the name with sharing off, so the entry says "the user"; with sharing on, the name.
        try check(MemoryCapsule.noteEntry(newNote).contains("(the user, ") && !MemoryCapsule.noteEntry(newNote).contains(profileName), "a correction's note entry says 'the user' while the name isn't shared")
        var sharing = AgentBriefing.loadProfile(); sharing.shareIntroduction = true; try AgentBriefing.save(sharing)
        try check(MemoryCapsule.noteEntry(newNote).contains("(" + profileName + ", "), "a correction's note entry names the user by profile name once it's shared")
        sharing.shareIntroduction = false; try AgentBriefing.save(sharing)
        print("PASS function-level memory track checks")
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MemoryRecallTrack-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // Never read the real About You profile.
        AgentBriefing.folderOverride = root.appendingPathComponent("Synthetic About You"); AgentBriefing.usePreferencesBackstop = false; try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) // already answered the Beta name notice
        var profile = UserProfile(); profile.preferredName = profileName
        try AgentBriefing.save(profile)
        try units()
        for sqlite in [false, true] { try await flow(root.appendingPathComponent(sqlite ? "sqlite" : "json"), sqlite: sqlite) }
        print("Memory delivery review: \(checks) checks, \(reviewFailures) acceptance failures; synthetic data and fake transports only")
        if reviewFailures > 0 { exit(1) }
    }
}
