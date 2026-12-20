import Foundation
import Darwin

// Forge phase 1 (Dec 15): Workbench is Forge to a person, the first stage is Draft, cards carry
// a Target release, combined-build records come from the build's own code, and Next Build reads
// "Included" only from the latest record. Everything is disposable: a private library, private
// boards, a throwaway Git repository and a fake app bundle (an Info.plist, nothing that runs).
// No provider, account, live library or network is used.

@main struct ForgeNextBuildTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func refused(_ label: String, _ action: () throws -> Void) {
            do { try action(); check(false, label + " (it was accepted)") } catch { check(true, label + ": " + error.localizedDescription) }
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("ForgeNextBuild-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SILKWIRE_SOURCE_CHECKOUT"] ?? FileManager.default.currentDirectoryPath)

        // MARK: 1. Rename coverage: no "Workbench" a person sees or hears

        // Every string literal in the app's source that says "workbench" (any case) must be one of
        // these, none of which is drawn, spoken or shown: stored keys and test identifiers, the
        // teammates' unchanged action name (in their own briefing), and the marker older drafts
        // carry so they keep their link.
        let allowed: [String: Set<String>] = [
            "AgentTestSession.swift": ["workbench"],
            "AgentTestWorkbench.swift": ["Unknown workbench operation"],
            "NativeRoom.swift": ["workbench", "Forge (formerly Workbench) cards: read and update: on.",
                                 "workbench: read and update Forge cards (READ_PROJECT features / feature / feature_update / feature_take / feature_image)."],
            "WorkbenchCardPage.swift": ["workbench.card.waitingDraft", "workbench.card.sendNote"],
            "WorkbenchDrawer.swift": ["workbench.list", "workbench", "workbench.row."],
            "WorkbenchOverlay.swift": ["workbench.panelWidth.v1", "workbench"],
            "WorkbenchPending.swift": ["Workbench card "],
        ]
        let sourcesFolder = source.appendingPathComponent("Sources/Silkwire")
        let names = try files.contentsOfDirectory(atPath: sourcesFolder.path).filter { $0.hasSuffix(".swift") }.sorted()
        check(names.contains("SilkwireApp.swift") && names.count > 100, "the scan reads every app source file, SilkwireApp.swift included (\(names.count) files)")
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
        var unexpected: [String] = [], seen: [String: Set<String>] = [:]
        for name in names {
            let text = try String(contentsOf: sourcesFolder.appendingPathComponent(name), encoding: .utf8)
            for line in text.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for match in literal.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    let value = (line as NSString).substring(with: match.range(at: 1))
                    // Code inside \( … ) is not text anyone sees; only the words around it are.
                    let shown = value.replacingOccurrences(of: #"\\\((?:[^()]|\([^()]*\))*\)"#, with: "", options: .regularExpression)
                    guard shown.range(of: "workbench", options: .caseInsensitive) != nil else { continue }
                    seen[name, default: []].insert(value)
                    if allowed[name]?.contains(value) != true { unexpected.append(name + ": " + value) }
                }
            }
        }
        check(unexpected.isEmpty, "no visible or spoken string says Workbench" + (unexpected.isEmpty ? "" : ": " + unexpected.joined(separator: " | ")))
        check(seen["NativeRoom.swift"]?.contains("workbench") == true, "the scan sees the teammates' action name, so an empty scan can't pass")
        check(WorkbenchPendingPrompt.marker(card: "F000041", version: 3) == "Forge card F000041 · brief v3", "new drafts carry the Forge marker")
        let pending = WorkbenchPendingPrompt(projectID: UUID(), roomID: UUID(), cardID: "F000041", to: "claude", version: 3, prompt: "Question safeguard\n\nWhat to build\nAsk first.", title: "Question safeguard", at: Date())
        check(pending.carried(by: "Workbench card F000041 · brief v3\n\nQuestion safeguard…"), "old link: a draft written by an older build (Workbench marker) still links to its card")
        check(!pending.carried(by: "Workbench card F000042 · brief v3"), "old link: a Workbench marker for another card doesn't")

        // A board saved by an older build (no Target release, stage stored as "Proposed") opens.
        let library = base.appendingPathComponent("OldLibrary")
        let oldProject = UUID()
        let oldBoard = """
        {"schemaVersion":1,"projectID":"\(oldProject.uuidString)","revision":2,"nextID":3,"items":[
          {"id":"F000001","title":"An idea saved before the rename","description":"","acceptanceCriteria":["It opens"],"status":"Proposed","dependencies":[],"discussions":[],"installation":{"state":"unknown","locations":[],"note":""},"jasonDecision":"","agentProposal":"","acceptanceConfirmed":false,"blocker":""},
          {"id":"F000002","title":"Already building","description":"Brief","acceptanceCriteria":["Check"],"status":"Building","owner":"codex","dependencies":[],"discussions":[],"installation":{"state":"unknown","locations":[],"note":""},"jasonDecision":"","agentProposal":"","acceptanceConfirmed":false,"blocker":""}
        ],"changes":[]}
        """
        let oldFolder = library.appendingPathComponent("Features/" + oldProject.uuidString.lowercased())
        try files.createDirectory(at: oldFolder, withIntermediateDirectories: true)
        try Data(oldBoard.utf8).write(to: oldFolder.appendingPathComponent("board.json"))
        let opened = try FeatureBoardFile(root: library.appendingPathComponent("Features"), projectID: oldProject).read()
        check(opened.items.count == 2 && opened.items.allSatisfy { $0.targetRelease == nil }, "old link: a saved card from before Target release opens, with no release (Later)")

        // MARK: 2. Stage migration: Idea → Draft, every card in its place

        let draft = opened.items[0], building = opened.items[1]
        check(draft.status == .proposed && draft.status.rawValue == "Proposed", "the saved stage value is unchanged (Proposed)")
        check(draft.stageLabel == "Draft" && draft.stageIndex == 0 && FeatureItem.stageNames[0] == "Draft", "an old Idea card reads Draft, in the first place")
        check(building.stageLabel == "Building" && building.stageIndex == 2, "other stages keep their names and places")
        check(FeatureItem.stageNames == ["Draft", "Ready", "Building", "Review", "Ready for you", "Installed"], "the six stages: Draft, Ready, Building, Review, Ready for you, Installed")
        check(!FeatureItem.stageNames.contains("Idea") && FeatureStatus.allCases.allSatisfy { $0.cardLabel != "Idea" }, "no stage is called Idea")
        var ready = draft; ready.status = .ready
        check(ready.missingRequired(wasDone: false).contains("What to build is required past Draft. Write the brief."), "the brief rule says “past Draft”")
        let encoded = String(decoding: try JSONEncoder().encode(draft), as: UTF8.self)
        check(encoded.contains("\"status\":\"Proposed\"") && !encoded.contains("Draft"), "saving it again writes the same stage value, so nothing moves")

        // MARK: 3. Target release: a field on the card; moving it changes only that field

        let p1 = UUID(), room = UUID()
        let context = FeatureHostContext(participants: ["codex", "claude"], rooms: [room], discussionExists: { _ in false }, tasks: { _ in [] },
                                         receipt: { _, _ in nil }, review: { _, _ in throw nativeFailure("No review in this fixture") })
        let boardsRoot = base.appendingPathComponent("Library/Features")
        let service = FeaturesService(file: FeatureBoardFile(root: boardsRoot, projectID: p1), context: { context })
        var board = try service.save(.init(expectedRevision: 0, item: FeatureItem(title: "Typing stays smooth", description: "Brief", acceptanceCriteria: ["Smooth"], targetRelease: "Beta 15"),
                                           reason: "Proposed"), actor: ReplyScroll.userAuthor, roomID: room)
        let planned = board.items[0]
        check(planned.targetRelease == "Beta 15", "a new card saves its Target release")
        var moved = planned; moved.targetRelease = "Beta 16"
        board = try service.save(.init(expectedRevision: board.revision, item: moved, reason: "Moved to Beta 16"), actor: ReplyScroll.userAuthor, roomID: room)
        let after = board.items[0]
        var same = after; same.targetRelease = planned.targetRelease
        check(board.items.count == 1 && after.id == planned.id, "moving to Beta 16 keeps one card with the same ID: nothing is copied")
        check(after.targetRelease == "Beta 16" && same == planned, "moving changes the Target release and nothing else (stage, brief version and records unchanged)")
        check(board.changes.last?.before?.targetRelease == "Beta 15" && board.changes.last?.after.targetRelease == "Beta 16", "the move is in the card's history, from Beta 15 to Beta 16")
        var teammateMove = after; teammateMove.targetRelease = nil
        board = try service.save(.init(expectedRevision: board.revision, item: teammateMove, reason: "Later"), actor: "codex", roomID: room)
        check(board.items[0].targetRelease == nil, "a card can go back to Later (no release)")
        for bad in ["Beta 16\nBeta 17", " Beta 16", String(repeating: "B", count: 41), ""] {
            var wrong = board.items[0]; wrong.targetRelease = bad
            refused("Target release “\(bad.prefix(12))” is refused") { _ = try service.save(.init(expectedRevision: board.revision, item: wrong, reason: "bad"), actor: ReplyScroll.userAuthor, roomID: room) }
        }
        check(ForgeRelease.planned([FeatureItem(targetRelease: "Beta 16"), FeatureItem(targetRelease: "Beta 9"), FeatureItem(targetRelease: "Beta 15")]) == ["Beta 9", "Beta 15", "Beta 16"],
              "releases are in shipping order (Beta 9, Beta 15, Beta 16)")

        // MARK: Fixtures: a Git history, a fake built app, two Projects' boards

        func git(_ arguments: [String], in folder: URL) throws -> String {
            let job = Process(), pipe = Pipe()
            job.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            job.arguments = ["-c", "user.name=Forge Test", "-c", "user.email=forge-test@example.invalid", "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main", "-C", folder.path] + arguments
            job.environment = ["PATH": "/usr/bin:/bin", "HOME": base.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0"]
            job.standardOutput = pipe; job.standardError = pipe
            try job.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
            let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard job.terminationStatus == 0 else { throw nativeFailure("git \(arguments.joined(separator: " ")) failed: \(out)") }
            return out
        }
        let repo = base.appendingPathComponent("repo")
        try files.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = try git(["init", "-q"], in: repo)
        func commit(_ file: String, _ message: String) throws -> String {
            try Data((file + "\n").utf8).write(to: repo.appendingPathComponent(file))
            _ = try git(["add", file], in: repo); _ = try git(["commit", "-q", "-m", message], in: repo)
            return try git(["rev-parse", "HEAD"], in: repo)
        }
        // app.txt is a file several features touch; #41's change is one line of it.
        try Data((1...30).map { "line \($0)\n" }.joined().utf8).write(to: repo.appendingPathComponent("app.txt"))
        _ = try git(["add", "app.txt"], in: repo)
        let root = try commit("base.txt", "Base")                                       // every fixture card's review base
        func edit(_ line: Int, _ text: String, _ message: String) throws -> String {
            let url = repo.appendingPathComponent("app.txt")
            var lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            lines[line - 1] = text
            try Data(lines.joined(separator: "\n").utf8).write(to: url)
            _ = try git(["commit", "-q", "-am", message], in: repo)
            return try git(["rev-parse", "HEAD"], in: repo)
        }
        _ = try git(["checkout", "-q", "-b", "safeguard"], in: repo)
        let safeguard = try edit(10, "line 10: ask before answering", "Question safeguard")   // card #41's reviewed revision
        _ = try git(["checkout", "-q", "-b", "typing", root], in: repo)
        let typing = try commit("typing.txt", "Typing stays smooth")                    // card #47's, never merged
        _ = try git(["checkout", "-q", "-b", "combined", root], in: repo)
        _ = try git(["merge", "-q", "--no-ff", "-m", "Combined: #41 Question safeguard; #47 Typing stays smooth (F000047) is NOT merged", safeguard], in: repo)
        let buildA = try git(["rev-parse", "HEAD"], in: repo)
        _ = try git(["checkout", "-q", "-b", "rebuild", root], in: repo)
        let buildB = try commit("other.txt", "Rebuild without the safeguard: mentions #41 Question safeguard and F000041")
        let unknown = String(repeating: "c", count: 40)
        // After build A: the safeguard reverted (its commit stays in the history), and separately an
        // unrelated later edit to the same file.
        _ = try git(["checkout", "-q", "-b", "reverted", buildA], in: repo)
        _ = try git(["revert", "--no-edit", "-m", "1", "HEAD"], in: repo)
        let buildReverted = try git(["rev-parse", "HEAD"], in: repo)
        _ = try git(["checkout", "-q", "-b", "later", buildA], in: repo)
        let buildLater = try edit(25, "line 25: the sidebar keeps its width", "Unrelated: sidebar width")

        func app(_ name: String, commit: String, status: String = "clean", revision: Bool = true) throws -> URL {
            let bundle = base.appendingPathComponent("apps/" + name + "/Silkwire Beta.app")
            try files.createDirectory(at: bundle.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleIdentifier": "app.silkwire.mac", "SilkwireEdition": "beta", "CFBundleShortVersionString": "2026.12.15",
                                       "CFBundleVersion": "15", "SilkwireBuiltAt": "2026-12-15T22:00:00Z", "SilkwireSourceStatus": status]
            if revision { info["SilkwireGitRevision"] = commit }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            try Data("not a program\n".utf8).write(to: bundle.appendingPathComponent("Contents/MacOS/Silkwire"))
            return bundle
        }
        let appA = try app("A", commit: buildA), appB = try app("B", commit: buildB)
        let appReverted = try app("reverted", commit: buildReverted), appLater = try app("later", commit: buildLater)
        // Each fixture card's reviewed change runs from `root` to its reviewed revision.
        let changes: CombinedBuildAssembly.Change = { _, item in item.reviewedRevision.map { ReviewedChange(base: root, revision: $0) } }
        let gitSource = CombinedBuildAssembly.git(repository: repo)

        func card(_ number: Int, _ title: String, _ status: FeatureStatus, revision: String? = nil, release: String? = "Beta 15", parked: Bool = false, installed: Bool = false) -> FeatureItem {
            var item = FeatureItem(id: String(format: "F%06d", number), title: title, description: "Brief", acceptanceCriteria: ["Check"], status: status)
            item.candidateRevision = revision; item.targetRelease = release; item.parked = parked ? true : nil
            if status != .proposed { item.owner = "codex" }
            if installed { item.installation = .init(state: .installed, locations: ["Synthetic Staging"], note: "") }
            return item
        }
        // Boards are written as fixtures: the review rules aren't under test here, the labels are.
        let projectA = UUID(), projectB = UUID()
        func write(_ project: UUID, _ items: [FeatureItem]) throws -> FeatureBoard {
            try FeatureBoardFile(root: boardsRoot, projectID: project).update { board in
                board.items = items; board.revision += 1; board.nextID = 100
            }
        }
        let boardA = try write(projectA, [
            card(41, "Question safeguard", .readyToTest, revision: safeguard),
            card(47, "Typing stays smooth in long rooms", .readyToTest, revision: typing),
            card(58, "Alexandria: saved pages stop showing as 'Unsaved drafts'", .building),
            card(44, "Headroom fix: no Forge hang", .review, revision: safeguard),        // in the history, but not reviewed yet
            card(60, "Parked for later", .readyToTest, revision: safeguard, parked: true),
            card(55, "Per-room disconnected and stalled warnings", .readyToTest, revision: safeguard, release: "Beta 16"),
            card(49, "Cards that wait on other cards", .proposed, release: "Beta 16"),
        ])
        // The other Project has its own card #41, same title, at a revision the build doesn't contain.
        let boardB = try write(projectB, [card(41, "Question safeguard", .readyToTest, revision: typing)])

        // MARK: 4. Next Build with no combined build recorded

        guard let none = NextBuildSummary.make(board: boardA, records: []) else { throw nativeFailure("Next Build missing") }
        let labels = Dictionary(uniqueKeysWithValues: none.features.map { ($0.item.id, $0.label) })
        check(none.release == "Beta 15" && none.later == "Beta 16", "Next Build is Beta 15; the release after is Beta 16")
        check(Set(labels.keys) == ["F000041", "F000047", "F000058", "F000044"], "it lists the Beta 15 cards (the parked one is Later, Beta 16's wait)")
        check(labels["F000041"] == .readyToInclude && labels["F000047"] == .readyToInclude, "passed review: Ready to include")
        check(labels["F000058"] == .proposed && labels["F000044"] == .proposed, "not passed review yet: Proposed (even when its revision is in a build)")
        check(!labels.values.contains(.included), "with no record, nothing is Included")
        check(none.summaryLine == "2 features ready · no combined build yet", "closed: “2 features ready · no combined build yet” (\(none.summaryLine))")
        check(none.thenLine == "Then: Beta 16 · 1 feature ready", "the release after: “Then: Beta 16 · 1 feature ready” (\(none.thenLine ?? "nil"))")
        check(none.steps.map(\.name) == ["Combined build", "Key export", "Signing", "Notarizing", "Publish"], "release steps: combined build, key export, signing, notarizing, publish")
        check(none.steps[0].status == "No combined build recorded" && !none.steps[0].done, "the combined build step says “No combined build recorded”")
        check(none.steps.dropFirst().allSatisfy { !$0.done && $0.status == "Waits for the combined build" }, "each later step has a status, and none claims to be done")
        check(none.steps.map(\.owner) == ["Team", "You", "Team", "Team", "You"], "who each step waits on: Team, You, Team, Team, You")

        // MARK: 5. Inclusion comes from code

        refused("a build from source with uncommitted changes can't be recorded") { _ = try CombinedBuildAssembly.identity(app: try app("dirty", commit: buildA, status: "modified")) }
        refused("a build that doesn't name its commit can't be recorded") { _ = try CombinedBuildAssembly.identity(app: try app("nameless", commit: buildA, revision: false)) }
        refused("a build whose commit isn't in the repository can't be recorded") {
            _ = try CombinedBuildAssembly.record(release: "Beta 15", app: try app("stranger", commit: unknown), boards: [boardA], number: 1, source: gitSource, change: changes)
        }
        let identity = try CombinedBuildAssembly.identity(app: appA)
        check(identity.commit == buildA && identity.bundleID == "app.silkwire.mac" && identity.edition == "beta" && identity.buildNumber == "15" && identity.treeSHA256.count == 64,
              "the build's identity is read from the built app: commit, bundle ID, edition, build number, bundle checksum")
        check(try gitSource.includes(.init(base: root, revision: safeguard), buildA) && !(try gitSource.includes(.init(base: root, revision: typing), buildA)),
              "Git says build A has #41's reviewed change and not #47's")
        let log = CombinedBuildLog(library: base.appendingPathComponent("Library"))
        let recordA = try log.append(release: "Beta 15") { number in
            try CombinedBuildAssembly.record(release: "Beta 15", app: appA, boards: [boardA, boardB], number: number, source: gitSource, change: changes)
        }
        check(recordA.number == 1 && recordA.build.commit == buildA, "build A is recorded as Beta 15 build 1, commit \(buildA.prefix(7))")
        check(recordA.cards == [.init(projectID: projectA, cardID: "F000041", reviewedRevision: safeguard, reviewBase: root)],
              "build A's record holds exactly one card: Project A's #41 at its reviewed revision (\(recordA.cards))")
        check(recordA.contains(project: projectA, card: "F000047") == nil, "#47 isn't in build A, though the merge message names it and its ID")
        check(recordA.contains(project: projectA, card: "F000044") == nil && recordA.contains(project: projectA, card: "F000055") == nil && recordA.contains(project: projectA, card: "F000060") == nil,
              "a revision in the history isn't enough: #44 (not reviewed), #55 (Beta 16) and #60 (parked: Later) aren't listed")
        var records = try log.read()
        guard let withA = NextBuildSummary.make(board: boardA, records: records) else { throw nativeFailure("Next Build missing") }
        let labelsA = Dictionary(uniqueKeysWithValues: withA.features.map { ($0.item.id, $0.label) })
        check(labelsA["F000041"] == .included && labelsA["F000047"] == .readyToInclude && labelsA["F000058"] == .proposed, "after build A: #41 Included, #47 Ready to include, #58 Proposed")
        check(withA.summaryLine == "Build 1 recorded · 1 included · 1 ready to include · 2 proposed", "summary after build A (\(withA.summaryLine))")
        check(withA.steps[0].done && withA.steps[0].status.hasPrefix("Build 1 · " + String(buildA.prefix(7))), "the combined build step names build 1 and its commit")

        // A record that names a card, but not at the revision that passed review, is not Included.
        var forged = recordA; forged.number = 2; forged.id = UUID()
        forged.cards.append(.init(projectID: projectA, cardID: "F000047", reviewedRevision: safeguard))
        check(NextBuildSummary.label(boardA.items.first { $0.id == "F000047" }!, projectID: projectA, record: forged) == .readyToInclude,
              "a record listing #47 at a revision other than its reviewed one never makes #47 Included")
        check(NextBuildSummary.label(boardA.items.first { $0.id == "F000058" }!, projectID: projectA,
                                     record: CombinedBuildRecord(release: "Beta 15", number: 9, recordedAt: Date(), build: identity,
                                                                 cards: [.init(projectID: projectA, cardID: "F000058", reviewedRevision: safeguard)])) == .proposed,
              "a card that hasn't passed review is never Included, whatever a record says")

        // MARK: 6. Two Projects, each with a card #41

        let labelB = NextBuildSummary.make(board: boardB, records: records)?.features.first?.label
        check(labelB == .readyToInclude, "Project B's #41 isn't Included because Project A's #41 is (\(labelB?.rawValue ?? "none"))")
        var sameRevision = boardB; sameRevision.items[0].candidateRevision = safeguard
        check(NextBuildSummary.make(board: sameRevision, records: records)?.features.first?.label == .readyToInclude,
              "even at the same revision, Project B's #41 doesn't inherit Project A's Included")
        check(NextBuildSummary.make(board: boardA, records: records)?.features.first { $0.item.id == "F000041" }?.label == .included, "Project A's #41 stays Included")

        // MARK: 7. Rebuild: build B leaves #41 out

        let recordB = try log.append(release: "Beta 15") { number in
            try CombinedBuildAssembly.record(release: "Beta 15", app: appB, boards: [boardA, boardB], number: number, source: gitSource, change: changes)
        }
        records = try log.read()
        check(recordB.number == 2 && recordB.cards.isEmpty, "build B is build 2 and contains no card (its message names #41; its history doesn't have it)")
        guard let withB = NextBuildSummary.make(board: boardA, records: records) else { throw nativeFailure("Next Build missing") }
        let rebuilt = withB.features.first { $0.item.id == "F000041" }
        check(rebuilt?.label == .readyToInclude && rebuilt?.detail == "Passed review. Not in build 2.", "after build B, #41 is no longer Included: “\(rebuilt?.detail ?? "")”")
        let keptA = records.first { $0.number == 1 && $0.release == "Beta 15" }
        check(keptA == recordA && keptA?.cards.first?.reviewedRevision == safeguard, "build A's record still shows the exact revision it contained")
        check(CombinedBuildLog.latest(records, release: "Beta 15")?.id == recordB.id, "Next Build reads the latest record, build 2")

        // MARK: 7b. Reverted after review: the commit is in the history, the change isn't in the build

        let log2 = CombinedBuildLog(library: base.appendingPathComponent("Library2"))
        let stable = JSONEncoder(); stable.outputFormatting = [.sortedKeys]; stable.dateEncodingStrategy = .iso8601
        let firstBytes: Data
        let first = try log2.append(release: "Beta 15") { try CombinedBuildAssembly.record(release: "Beta 15", app: appA, boards: [boardA], number: $0, source: gitSource, change: changes) }
        firstBytes = try stable.encode(try log2.read()[0])
        check(first.contains(project: projectA, card: "F000041")?.reviewedRevision == safeguard, "revert (a): build 1 includes #41")
        check(try git(["merge-base", "--is-ancestor", safeguard, buildReverted], in: repo).isEmpty, "revert (a): the reverted build still has #41's reviewed commit in its history")
        let afterRevert = try log2.append(release: "Beta 15") { try CombinedBuildAssembly.record(release: "Beta 15", app: appReverted, boards: [boardA], number: $0, source: gitSource, change: changes) }
        check(afterRevert.number == 2 && afterRevert.contains(project: projectA, card: "F000041") == nil, "revert (a): build 2, made after the revert, doesn't include #41")
        let revertedLabel = NextBuildSummary.make(board: boardA, records: try log2.read())?.features.first { $0.item.id == "F000041" }
        check(revertedLabel?.label == .readyToInclude && revertedLabel?.detail == "Passed review. Not in build 2.", "revert (a): Next Build shows #41 not Included (“\(revertedLabel?.detail ?? "")”)")
        let kept = try log2.read()
        let keptBytes = try stable.encode(kept[0])
        check(kept.count == 2 && kept[0] == first && keptBytes == firstBytes && kept[0].contains(project: projectA, card: "F000041")?.reviewedRevision == safeguard,
              "revert (a): build 1's record is untouched and still holds #41 at \(safeguard.prefix(7))")
        let later = try log2.append(release: "Beta 15") { try CombinedBuildAssembly.record(release: "Beta 15", app: appLater, boards: [boardA], number: $0, source: gitSource, change: changes) }
        check(later.contains(project: projectA, card: "F000041")?.reviewedRevision == safeguard, "revert (b): an unrelated later edit to the same file keeps #41 Included")
        check(NextBuildSummary.make(board: boardA, records: try log2.read())?.features.first { $0.item.id == "F000041" }?.label == .included, "revert (b): Next Build shows #41 Included from build 3")
        // Working files are never read: only the build's commit counts.
        _ = try git(["checkout", "-q", "reverted"], in: repo)
        var working = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        working = working.replacingOccurrences(of: "line 10\n", with: "line 10: ask before answering\n")
        try Data(working.utf8).write(to: repo.appendingPathComponent("app.txt"))
        check(!(try gitSource.includes(.init(base: root, revision: safeguard), buildReverted)), "working files: the change typed back in, uncommitted, doesn't make the reverted build include it")
        _ = try git(["checkout", "-q", "-f", "later"], in: repo)
        try Data("nothing\n".utf8).write(to: repo.appendingPathComponent("app.txt"))
        check(try gitSource.includes(.init(base: root, revision: safeguard), buildLater), "working files: wiping the file, uncommitted, doesn't take the change out of a build commit")
        _ = try git(["checkout", "-q", "-f", "later"], in: repo)
        let tooClose = try edit(11, "line 11: next to the safeguard", "Edit beside the safeguard")
        let adjacent = try gitSource.includes(.init(base: root, revision: safeguard), tooClose)
        print("NOTE edit on the very next line to the reviewed change: included = \(adjacent) (Git treats touching edits as overlapping; such a card reads Ready to include until reviewed again)")

        // MARK: 7c. Empty builds: the commit is checked even when no card qualifies

        let projectC = UUID()
        let noneEligible = try write(projectC, [card(70, "Only a draft", .proposed), card(71, "Parked", .readyToTest, revision: safeguard, parked: true)])
        let emptyLibrary = base.appendingPathComponent("EmptyLibrary")
        let emptyLog = CombinedBuildLog(library: emptyLibrary)
        refused("empty (a): zero eligible cards and a commit Git doesn't have is refused") {
            _ = try emptyLog.append(release: "Beta 15") { try CombinedBuildAssembly.record(release: "Beta 15", app: try app("ghost", commit: unknown), boards: [noneEligible], number: $0, source: gitSource, change: changes) }
        }
        refused("empty (a): …also with no boards at all") {
            _ = try emptyLog.append(release: "Beta 15") { try CombinedBuildAssembly.record(release: "Beta 15", app: try app("ghost2", commit: String(repeating: "d", count: 40)), boards: [], number: $0, source: gitSource, change: changes) }
        }
        check(try emptyLog.read().isEmpty && !files.fileExists(atPath: emptyLibrary.appendingPathComponent("Features/combined-builds.json").path), "empty (a): no record was created")
        let empty = try emptyLog.append(release: "Beta 15") { try CombinedBuildAssembly.record(release: "Beta 15", app: appB, boards: [noneEligible], number: $0, source: gitSource, change: changes) }
        let emptySaved = try emptyLog.read()
        check(empty.number == 1 && empty.cards.isEmpty && empty.build.commit == buildB && emptySaved == [empty], "empty (b): zero eligible cards and a real commit is recorded, with no cards")

        // MARK: 7d. The reviewed change comes from the card's own receipt and approval

        let workRoom = UUID(), reviewRoom = UUID(), workspaceID = UUID().uuidString.lowercased()
        var reviewed = card(41, "Question safeguard", .readyToTest, revision: safeguard)
        reviewed.work = .init(roomID: workRoom, taskID: UUID().uuidString.lowercased(), workspaceID: workspaceID)
        reviewed.independentReview = .init(roomID: reviewRoom, workspaceID: workspaceID)
        var receiptHead = safeguard, receiptBase = root, approved = true
        func hostContext() -> FeatureHostContext {
            FeatureHostContext(participants: ["codex", "claude"], rooms: [workRoom, reviewRoom], discussionExists: { _ in false }, tasks: { _ in [] },
                               receipt: { room, workspace in
                                   guard room == workRoom, workspace == workspaceID else { return nil }
                                   return ["id": workspaceID, "owner": "codex", "status": "review", "finishedAt": "2026-12-15T20:00:00Z",
                                           "transfer": ["available": true, "headCommit": receiptHead, "baseCommit": receiptBase, "conflictMarkersRemain": false, "conflictScanComplete": true]]
                               },
                               review: { _, _ in
                                   guard approved else { throw nativeFailure("No independent approval") }
                                   return ["reviewer": "claude", "decision": "approved", "headCommit": safeguard]
                               })
        }
        check(CombinedBuildAssembly.reviewedChange(reviewed, context: hostContext()) == ReviewedChange(base: root, revision: safeguard),
              "the reviewed change is read from the candidate receipt: its transfer base to the reviewed revision")
        approved = false
        check(CombinedBuildAssembly.reviewedChange(reviewed, context: hostContext()) == nil, "no independent approval: no reviewed change, so never listed")
        approved = true; receiptHead = typing
        check(CombinedBuildAssembly.reviewedChange(reviewed, context: hostContext()) == nil, "a receipt for another revision: no reviewed change")
        receiptHead = safeguard; receiptBase = safeguard
        check(CombinedBuildAssembly.reviewedChange(reviewed, context: hostContext()) == nil, "a receipt whose base is the revision itself: no reviewed change")
        receiptBase = root
        var unreviewed = reviewed; unreviewed.status = .review
        check(CombinedBuildAssembly.reviewedChange(unreviewed, context: hostContext()) == nil, "a card that hasn't passed review: no reviewed change")

        // A newer review of #41 after the build it was in: Ready to include, naming the older revision.
        _ = try git(["checkout", "-q", "safeguard"], in: repo)
        let round2 = try commit("safeguard-2.txt", "Question safeguard, round 2")
        var newer = boardA; newer.items[0].candidateRevision = round2
        let againA = NextBuildSummary.make(board: newer, records: [recordA])?.features.first { $0.item.id == "F000041" }
        check(againA?.label == .readyToInclude && againA?.detail.contains(String(safeguard.prefix(7))) == true,
              "a card reviewed again after the build reads Ready to include and names the build's earlier revision")

        // MARK: 8. The store records from the build and the repository, for every Project

        let storeRoot = base.appendingPathComponent("StoreLibrary")
        try files.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        var projectOne = Project(); projectOne.name = "Silkwire"; projectOne.participants = ["codex"]
        var projectTwo = Project(); projectTwo.name = "Other"; projectTwo.participants = ["codex"]
        var roomOne = Conversation(); roomOne.projectID = projectOne.id; roomOne.title = "Room"; roomOne.roomMembers = ["codex"]
        var roomTwo = Conversation(); roomTwo.projectID = projectTwo.id; roomTwo.title = "Other room"; roomTwo.roomMembers = ["codex"]
        var workspace = ConversationWorkspace(activeID: roomOne.id, conversations: [roomOne, roomTwo], projects: [projectOne, projectTwo], preferences: WorkspacePreferences())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: storeRoot.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: storeRoot)
        let store = ConversationStore(directory: storeRoot, transportFactory: { _, _ in FeatureFixtureTransportForge() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        let storeBoards = storeRoot.appendingPathComponent("Features")
        _ = try FeatureBoardFile(root: storeBoards, projectID: projectOne.id).update {
            $0.items = [card(41, "Question safeguard", .readyToTest, revision: safeguard)]; $0.revision += 1; $0.nextID = 42
        }
        // #42 is made the way Jason makes a card, through the store's Forge service.
        guard let oneService = store.featuresService(project: projectOne.id, room: roomOne.id) else { throw nativeFailure("no Forge service in the fixture library") }
        let made = try oneService.save(.init(expectedRevision: try oneService.read().revision,
                                             item: FeatureItem(title: "Name your teammate", description: "Brief", acceptanceCriteria: ["Check"], targetRelease: "Beta 15"), reason: "Proposed"),
                                       actor: ReplyScroll.userAuthor, roomID: roomOne.id)
        check(made.items.map(\.id) == ["F000041", "F000042"], "a new card is #42 in Project one")
        _ = try FeatureBoardFile(root: storeBoards, projectID: projectTwo.id).update { $0.items = [card(41, "Question safeguard", .readyToTest, revision: typing)]; $0.revision += 1 }
        // By default the store reads each card's reviewed change from its host receipts. These
        // fixture cards have none, so nothing can be shown to be in the build.
        let unproven = try store.recordCombinedBuild(release: "Beta 15", app: appA, repository: repo)
        check(unproven.cards.isEmpty, "a card with no host receipt for its review is never listed, even when its revision is in the build")
        let stored = try store.recordCombinedBuild(release: "Beta 15", app: appA, repository: repo, change: changes)
        check(stored.cards == [.init(projectID: projectOne.id, cardID: "F000041", reviewedRevision: safeguard, reviewBase: root)], "the store records from every Project's board; only the contained card is listed")
        check(store.combinedBuildRecords() == [unproven, stored], "the records are saved in the library (Features/combined-builds.json), build 1 and build 2")
        refused("the store refuses a build from another repository") { _ = try store.recordCombinedBuild(release: "Beta 15", app: try app("elsewhere", commit: unknown), repository: repo, change: changes) }
        check(store.combinedBuildRecords().count == 2, "a refused build adds no record")

        // The presenter's Move to Beta 16 changes the card's release only, through the store and the
        // same save every card edit uses.
        let presenter = WorkbenchPresenter()
        presenter.refresh(store)
        check(presenter.nextBuild?.features.first { $0.item.id == "F000041" }?.label == .included, "Forge's Next Build shows Project one's #41 Included from the stored record")
        guard let shown = presenter.board?.items.first(where: { $0.id == "F000042" }) else { throw nativeFailure("presenter has no #42") }
        let moveProblem = presenter.setRelease(shown, to: "Beta 16", store: store)
        check(moveProblem == nil && presenter.board?.items.count == 2, "Move to Beta 16 saves, with no copy (\(moveProblem ?? "saved"))")
        let movedCard = presenter.board?.items.first { $0.id == "F000042" }
        var unmoved = movedCard; unmoved?.targetRelease = "Beta 15"
        check(movedCard?.targetRelease == "Beta 16" && unmoved == shown && presenter.board?.changes.last?.reason == "Moved to Beta 16",
              "only the Target release changed, and the history says “Moved to Beta 16”")
        check(try FeatureBoardFile(root: storeBoards, projectID: projectOne.id).read().items.first { $0.id == "F000042" }?.targetRelease == "Beta 16", "the move is saved on the card's board")
        check(presenter.nextBuild?.release == "Beta 15" && presenter.nextBuild?.features.map(\.item.id) == ["F000041"]
              && presenter.nextBuild?.thenLine == "Then: Beta 16 · 1 feature proposed, none ready",
              "Next Build drops it from Beta 15 and the Then line counts it for Beta 16 (\(presenter.nextBuild?.thenLine ?? "nil"))")
        check(presenter.setRelease(shown, to: " ", store: store) != nil, "a blank release name is refused, not saved as Later")
        // A card that moves releases leaves the old release's record behind.
        if var board = presenter.board, let index = board.items.firstIndex(where: { $0.id == "F000041" }) {
            board.items[index].targetRelease = "Beta 16"
            let beta16 = NextBuildSummary.make(board: board, records: store.combinedBuildRecords())
            check(beta16?.release == "Beta 16" && beta16?.record == nil && beta16?.features.first { $0.item.id == "F000041" }?.label == .readyToInclude,
                  "in Beta 16 it is Ready to include: Beta 15's record doesn't follow it")
        } else { check(false, "in Beta 16 it is Ready to include: Beta 15's record doesn't follow it") }

        print("\(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}

@MainActor final class FeatureFixtureTransportForge: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { ProviderIdentity(id: "synthetic-forge", started: false) }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("synthetic") }
}
