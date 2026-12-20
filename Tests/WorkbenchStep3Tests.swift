import AppKit
import Foundation
import SwiftUI

/// Workbench 6, step 3: teammates create and edit cards from a room through the real NativeRoom
/// protocol (synthetic transport), refusals name the field and the fix, required fields match
/// what Save checks, long checks save whole, and two separate screenshot picks both survive
/// Save and reopen in a real mounted Edit sheet. Offscreen; no provider is contacted.
@main struct WorkbenchStep3Tests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var count = 0
        func check(_ condition: Bool, _ label: String) { count += 1; guard condition else { fatalError("FAIL " + label) }; print("PASS " + label) }
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchStep3-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        // A real store with one Project and two rooms.
        let library = root.appendingPathComponent("Library"), env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in FeatureStep3Transport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        var project = Project(); project.name = "Step 3"; project.participants = ["codex", "claude"]
        check(store.createProject(project, reconnect: false), "created a synthetic Project")
        let projectID = store.activeProject!.id, room = store.conversation.id
        let service = store.featuresService(project: projectID, room: room)!

        // MARK: Teammates through the real room protocol
        func send(_ agent: String, _ requests: [[String: Any]]) async throws -> [String] {
            let transport = FeatureStep3Transport()
            transport.replies = try requests.map { "<<READ_PROJECT " + (try nativeJSON($0)) + ">>" } + ["Done."]
            let native = NativeRoom(emit: { _ in }, factory: { _, _ in transport }, trustedSandbox: env)
            native.featuresProvider = { $0 == projectID ? service : nil }
            await native.dispatch(["action": "connect", "conversationID": room.uuidString, "projectID": projectID.uuidString, "participants": [agent]])
            await native.dispatch(["action": "send", "requestId": UUID().uuidString, "text": "Save the card we discussed", "targets": [agent]])
            for _ in 0..<500 where transport.prompts.count < requests.count + 1 { try await Task.sleep(for: .milliseconds(10)) }
            await native.dispatch(["action": "disconnect"])
            return Array(transport.prompts.dropFirst())
        }
        func update(_ item: [String: Any], revision: Int, reason: String = "Saved from the room") -> [String: Any] {
            ["action": "feature_update", "featureMutation": ["expectedRevision": revision, "item": item, "reason": reason]]
        }
        let minimal: [String: Any] = ["id": "", "title": "Message actions: icon toolbar on hover",
                                      "description": "Show a small icon toolbar above a message on hover.",
                                      "acceptanceCriteria": ["Hovering any message shows the toolbar without moving or wrapping the header."]]
        var results = try await send("claude", [update(minimal, revision: 0)])
        var board = try service.read()
        check(results.count == 1 && results[0].contains("\"revision\":1") && board.items.count == 1 && board.items[0].owner == nil
              && board.items[0].priority == nil && board.items[0].screenshots == nil && board.items[0].status == .proposed,
              "an unassigned Proposed card from a teammate saves on the first try (no owner, priority or screenshots)")
        check(WorkbenchText.briefCaption(board: board, item: board.items[0]).hasPrefix("Brief by Claude")
              && !board.items[0].prompt.contains("You asked for"), "a teammate's card says Brief by Claude, never You asked for")

        // Three real refusals, each with its own reason, each saving once corrected.
        var withEmptyShots = minimal; withEmptyShots["title"] = "Empty screenshots case"; withEmptyShots["screenshots"] = [] as [Any]
        var withPriority = minimal; withPriority["title"] = "Priority case"; withPriority["priority"] = "Normal"
        var withBlankOwner = minimal; withBlankOwner["title"] = "Blank owner case"; withBlankOwner["owner"] = ""
        let cases: [(String, [String: Any], String, String)] = [
            ("screenshots", withEmptyShots, "Only \(UserIdentity.prompt) adds screenshots. Leave screenshots out (an empty list counts too) and try again.", "Empty screenshots case"),
            ("priority", withPriority, "Only \(UserIdentity.prompt) can set priority. Leave it out and try again.", "Priority case"),
            ("owner", withBlankOwner, "Owner can’t be blank. Leave owner out for an unassigned card and try again.", "Blank owner case"),
        ]
        for (field, bad, reason, title) in cases {
            var fixed = bad; fixed.removeValue(forKey: field)
            let revision = try service.read().revision
            results = try await send("codex", [update(bad, revision: revision), update(fixed, revision: revision)])
            board = try service.read()
            check(results.count == 2 && results[0].contains(reason) && !results[0].contains("\"revision\"")
                  && results[1].contains("\"revision\":\(revision + 1)") && board.items.contains { $0.title == title },
                  "a teammate's \(field) mistake gets its own reason, then saves once corrected: “\(reason)”")
        }

        // Teammates edit Proposed cards written by another teammate or by Jason.
        let claudeCard = board.items.first { $0.title == "Message actions: icon toolbar on hover" }!
        var edited = try nativeEncoded(claudeCard); edited["description"] = "Codex: also show it for keyboard focus."
        let jasonCard = try service.save(.init(expectedRevision: board.revision, item: .init(title: "Jason's own idea", acceptanceCriteria: ["It works"], priority: .high), reason: "Jason"), actor: "Jason", roomID: room)
        var jasonEdited = try nativeEncoded(jasonCard.items.last!); jasonEdited["description"] = "Codex wrote the brief for this."
        results = try await send("codex", [update(edited, revision: jasonCard.revision), update(jasonEdited, revision: jasonCard.revision + 1)])
        board = try service.read()
        check(results.count == 2 && board.items.first { $0.id == claudeCard.id }?.description == "Codex: also show it for keyboard focus."
              && board.items.last?.description == "Codex wrote the brief for this." && board.items.last?.priority == .high,
              "a teammate edits Proposed cards written by another teammate and by Jason (Jason's priority kept)")

        // Jason-only fields stay Jason's, each with its reason.
        var toReady = try nativeEncoded(board.items.first { $0.id == claudeCard.id }!); toReady["status"] = "Ready"
        var toFuture = try nativeEncoded(board.items.first { $0.id == claudeCard.id }!); toFuture["futureItemID"] = UUID().uuidString
        var newPriority = try nativeEncoded(board.items.last!); newPriority["priority"] = "Low"
        var unknown = minimal; unknown["reviewr"] = "claude"
        var badStatus = minimal; badStatus["status"] = "Idea"
        results = try await send("codex", [update(toReady, revision: board.revision), update(toFuture, revision: board.revision),
                                           update(newPriority, revision: board.revision), update(unknown, revision: board.revision),
                                           update(badStatus, revision: board.revision)])
        check(results.count == 5 && results[0].contains("Only \(UserIdentity.prompt) moves a card to Ready.")
              && results[1].contains("Only \(UserIdentity.prompt) links Future items. Leave futureItemID out and try again."),
              "Ready and Future links stay Jason's, with reasons")
        check(results.count == 5 && results[2].contains("Only \(UserIdentity.prompt) can set priority. Keep it as it was (High) and try again.")
              && results[3].contains("“reviewr” isn’t a Forge card field.") && results[4].contains("status must be one of"),
              "priority stays Jason's; an unknown field and a wrong status are named")
        check(try service.read().revision == board.revision, "none of those refusals changed the board")

        // MARK: Long checks save whole (F000003 was cut mid-sentence)
        let long = "Hovering any message shows the toolbar without moving or wrapping the header, in light and dark, in side-by-side columns, with the keyboard, and with VoiceOver reading each icon's name before its action, so nothing about the message itself shifts while the pointer moves across it from the name to the time and back again."
        board = try service.read()
        var longCard = board.items.first { $0.id == claudeCard.id }!
        longCard.acceptanceCriteria = [long]
        board = try service.save(.init(expectedRevision: board.revision, item: longCard, reason: "Long check"), actor: "Jason", roomID: room)
        check(try FeatureBoardFile(root: library.appendingPathComponent("Features"), projectID: projectID).read().items.first { $0.id == claudeCard.id }?.acceptanceCriteria == [long],
              "a \(long.count)-character check saves and reopens in full")

        // MARK: A real Edit sheet: required marks, checks with line breaks, two separate picks
        let images = try ["first.png", "second.png"].enumerated().map { index, name -> URL in
            let picture = ImageRenderer(content: Rectangle().fill(index == 0 ? Color.blue : Color.green).frame(width: 64, height: 40))
            guard let cg = picture.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { throw nativeFailure("No image") }
            let url = root.appendingPathComponent(name); try png.write(to: url); return url
        }
        var card = board.items.first { $0.id == claudeCard.id }!
        let snapshot = FeatureEditorSnapshot(projectID: projectID, roomID: room, revision: board.revision, item: card)
        var closed = false
        let host = NSHostingView(rootView: FeatureEditor(store: store, snapshot: snapshot, saved: {}, close: { closed = true }).frame(width: 858, height: 1000))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 858, height: 1000), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func settle(_ seconds: Double = 0.4) async { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .seconds(seconds)) }
        await settle()
        check(!window.isVisible, "the Edit sheet is mounted offscreen")
        WorkbenchEditorTesting.actions.send(.importScreenshots([images[0]], .reference)); await settle(0.8)
        WorkbenchEditorTesting.actions.send(.importScreenshots([images[1]], .reference)); await settle(0.8)
        WorkbenchEditorTesting.actions.send(.setCheck(1, "Pasted first line\nPasted second line that keeps going to the end")); await settle()
        WorkbenchEditorTesting.actions.send(.save); await settle(0.8)
        let reopened = try FeatureBoardFile(root: library.appendingPathComponent("Features"), projectID: projectID).read()
        card = reopened.items.first { $0.id == claudeCard.id }!
        check(closed && card.screenshots?.count == 2 && card.screenshots?.map(\.name) == ["first.png", "second.png"],
              "screenshots from two separate picks both survive Save and reopen")
        check(card.acceptanceCriteria == [long, "Pasted first line", "Pasted second line that keeps going to the end"],
              "a check with a line break becomes two checks; nothing is cut")

        // Required fields: what the sheet marks is exactly what Save refuses.
        var idea = FeatureItem(title: "T", acceptanceCriteria: ["c"])
        check(idea.requiredFields(wasDone: false) == [.title, .checks], "at Idea, Title and one check are required")
        idea.status = .ready
        check(idea.requiredFields(wasDone: false) == [.title, .checks, .brief], "at Ready, What to build is required too")
        idea.status = .building
        check(idea.requiredFields(wasDone: false) == [.title, .checks, .brief, .assignee, .buildRecords], "from Building, the builder and task are required")
        idea.status = .done
        check(idea.requiredFields(wasDone: false).contains(.acceptance) && !idea.requiredFields(wasDone: true).contains(.acceptance), "Installed needs the checks confirmed once")
        board = try service.read()
        for (stage, marked) in [(FeatureStatus.proposed, false), (.ready, true)] {
            var blank = FeatureItem(title: "Brief rule \(stage.rawValue)", acceptanceCriteria: ["c"], status: stage)
            blank.description = ""
            var refused = false
            do { board = try service.save(.init(expectedRevision: board.revision, item: blank, reason: "rule"), actor: "Jason", roomID: room) } catch { refused = true }
            check(refused == marked && blank.missingRequired(wasDone: false).isEmpty == !marked,
                  "What to build at \(stage.cardLabel): marked \(marked ? "required" : "optional"), and Save agrees")
        }
        for (field, item) in [("Title", FeatureItem(title: " ", acceptanceCriteria: ["c"])), ("checks", FeatureItem(title: "T", acceptanceCriteria: []))] {
            var refused = false
            do { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "rule"), actor: "Jason", roomID: room) } catch { refused = true }
            check(refused && !item.missingRequired(wasDone: false).isEmpty, "\(field) is marked required, and Save refuses it empty")
        }
        print("WorkbenchStep3Tests: \(count) checks passed")
    }
}

@MainActor final class FeatureStep3Transport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = [], replies: [String] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { let id = ProviderIdentity(id: "synthetic-step3", started: false); self.identity = id; return id }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        eventHandler?(.delta(replies.isEmpty ? "Done." : replies.removeFirst()))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("synthetic") }
}
