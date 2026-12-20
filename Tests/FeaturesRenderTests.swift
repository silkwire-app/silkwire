import Foundation
import SwiftUI
import AppKit

/// Render the real views in hidden hosting windows with a disposable library.
@main struct FeaturesRenderTests {
    @MainActor static func main() throws {
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FeaturesRender-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let output = ProcessInfo.processInfo.environment["FEATURES_CAPTURE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent("output/features-capture")
        try files.createDirectory(at: output, withIntermediateDirectories: true)

        var project = Project(); project.name = "Imports"; project.participants = ["codex", "claude"]
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        let message = Message(author: "Jason", text: "Keep valid rows when an import contains mistakes. Show the reason beside each row that needs attention.", state: "sent")
        room.messages = [message, Message(author: "Codex", text: "The sample sheet now keeps the valid rows and points out which cells need a correction.", state: "completed")]
        var reviewRoom = Conversation(); reviewRoom.projectID = project.id; reviewRoom.title = "Review with Claude"
        reviewRoom.focusedAgent = "claude"; reviewRoom.recipient = "claude"
        reviewRoom.messages = [
            Message(author: "Jason", text: "Check the import fix against the sample sheet.", state: "sent"),
            Message(author: "Claude", text: "I checked the finished changes and approved this revision. The sample covers both valid and invalid rows.", state: "completed")
        ]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true
        preferences.backgroundRoom = false
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, reviewRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in preconditionFailure("Screenshots never connect") },
                                      environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }

        let defaults = SilkwireDefaults.store
        let themeKey = ThemeChoice.storageKey, deckKey = "silo.deck.v1"
        let oldTheme = defaults.object(forKey: themeKey), oldDeck = defaults.object(forKey: deckKey)
        defer {
            defaults.set(oldTheme, forKey: themeKey)
            defaults.set(oldDeck, forKey: deckKey)
        }
        defaults.set(SiloNavigator.encode(.init(openIDs: [room.id, reviewRoom.id], focusedID: room.id)), forKey: deckKey)

        let saved = try seedEvidence(store: store, project: project, room: room, reviewRoom: reviewRoom)
        let approved = FeatureItem(id: "F000001", title: "Show import row errors", description: "Keep valid rows and explain why each invalid row was skipped.",
                                   acceptanceCriteria: ["Mark the invalid row and name the problem.", "Keep valid rows available."],
                                   status: .readyToTest, owner: "codex", discussions: [.init(roomID: room.id, messageID: message.id)],
                                   work: saved.work, candidateRevision: saved.delivery.revision,
                                   independentReview: .init(roomID: reviewRoom.id, workspaceID: saved.work.workspaceID),
                                   installation: .init(state: .notInstalled), jasonDecision: "Keep the existing import flow.",
                                   priority: .high, originRoomID: room.id, delivery: saved.delivery)
        let items: [FeatureItem] = [
            approved,
            .init(id: "F000002", title: "Keyboard access to filters", description: "Reach each filter using Tab.",
                  acceptanceCriteria: ["Tab reaches each filter in order."], status: .ready, owner: "claude", originRoomID: room.id),
            .init(id: "F000003", title: "Export validation summary", description: "Make a short report of rows that need correction.",
                  status: .building, owner: "codex", blocker: "Waiting for sample sheets from the team.", originRoomID: room.id),
            .init(id: "F000004", title: "Remember column mappings", description: "Reuse the last mapping for similar spreadsheets.",
                  priority: .low, parked: true, originRoomID: room.id)
        ]
        let records = try store.featureRecords(project: project.id, room: room.id)
        let summary = records.summary(approved)
        guard records.deliveryStatus(approved) == "Verified and independently approved",
              summary.contains(where: { $0.contains("Task “Import row validation”") }),
              summary.contains(where: { $0.contains("Claude approved this exact revision and diff") }),
              summary.contains(where: { $0.contains("Recorded build and test passed") }),
              try records.tasks(in: reviewRoom.id, owner: nil).isEmpty else {
            throw nativeFailure("Fixture could not read the exact room's saved task, checks and independent approval")
        }
        print("PASS Workbench resolves shared room task, exact-revision checks and independent approval from the private library")

        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        func setItems(_ items: [FeatureItem]) throws -> Int {
            let revision = try file.read().revision
            return try file.update(expected: revision) { board in
                board.items = items; board.nextID = 5
                board.changes = items.enumerated().map { index, item in
                    .init(revision: revision + index + 1, actor: "Jason", roomID: room.id, requestID: nil,
                          reason: "Saved the sample work item.", at: Date(timeIntervalSince1970: 1_794_780_000), before: nil, after: item)
                }
                board.revision = revision + max(1, items.count)
            }.revision
        }

        func render<V: View>(_ view: V, size: NSSize, name: String, theme: ThemeChoice) throws {
            let appearance = theme.appearanceName.flatMap(NSAppearance.init(named:))
            let scheme: ColorScheme = theme == .parchment ? .light : .dark
            defaults.set(theme.rawValue, forKey: themeKey)
            NSApplication.shared.appearance = appearance
            let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme).background(SilkwireTheme.canvas))
            host.appearance = appearance; host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            guard !window.isVisible, !NSApplication.shared.isActive,
                  let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw nativeFailure("Expected an offscreen bitmap")
            }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw nativeFailure("No PNG") }
            try data.write(to: output.appendingPathComponent(name), options: .atomic)
            print("Captured \(name) · \(bitmap.pixelsWide) × \(bitmap.pixelsHigh) · window hidden")
        }

        func drawer(expanded: Set<String> = []) -> some View {
            let rail = AlexandriaState(defaults: IsolatedDefaults(suiteName: "FeaturesRender-" + UUID().uuidString)!)
            rail.setDrawer(.workbench, open: true)
            return HStack(spacing: 0) {
                FeaturesDrawer(store: store, close: {}, presenter: WorkbenchPresenter(), initiallyOpen: expanded.first).frame(width: 348)
                AlexandriaRail(state: rail, featuresEnabled: true)
            }
        }

        let sample = ImageRenderer(content:
            HStack(spacing: 8) {
                ForEach(["Collaboration", "Review with Claude"], id: \.self) { title in
                    VStack(alignment: .leading) {
                        Text(title).font(.caption.bold())
                        Divider()
                        Spacer()
                        Text("Same gray outline").font(.caption)
                    }.padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.gray))
                }
            }.padding(8).frame(width: 370, height: 115).background(Color.white).foregroundStyle(Color.black)
        )
        guard let cg = sample.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            throw nativeFailure("No synthetic outline attachment")
        }
        let outline = try file.storeScreenshot(Attachment(name: "Two-column room outlines.png", mimeType: "image/png", data: png))
        var building = FeatureItem(id: "F000005", title: "Restore room outlines",
                                   description: "Give every room column the same normal gray outline that inactive columns had in Staging build b4759f7. Restore it around the active column too. Remove only the brighter active highlight.\n\nKeep the outline when focus moves. Use it on a single room and on every column in a multi-room layout, in light and dark.",
                                   acceptanceCriteria: ["Both room outlines match the normal gray.", "Focusing either composer leaves the outlines unchanged.", "Check a single room and two rooms in both themes."],
                                   status: .building, owner: "codex", agentProposal: "Use one shared outline style for all room columns.",
                                   screenshots: [outline], briefVersion: 1)
        building.buildStart = .init(builder: "codex", version: 1, boardRevision: 1, at: Date(timeIntervalSince1970: 1_794_780_000))
        var readyForYou = building
        readyForYou.status = .readyToTest
        readyForYou.checkedCriteria = [0, 1, 2]
        let exampleImages = try [("Settings.png", Color.gray), ("New session.png", .purple), ("Other room.png", .blue)].map { name, color in
            let thumbnail = ImageRenderer(content:
                VStack(alignment: .leading, spacing: 6) {
                    Text(name.replacingOccurrences(of: ".png", with: "")).font(.caption2.bold())
                    Rectangle().fill(color.opacity(0.16)).overlay(Rectangle().strokeBorder(color)).frame(height: 22)
                    Rectangle().fill(color.opacity(0.35)).frame(width: 45, height: 3)
                }.padding(7).frame(width: 114, height: 77, alignment: .topLeading).background(Color.white).foregroundStyle(Color.black)
            )
            guard let image = thumbnail.cgImage, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw nativeFailure("Missing editor screenshot fixture")
            }
            return try file.storeScreenshot(.init(name: name, mimeType: "image/png", data: data))
        }
        let example = FeatureItem(title: "Team Settings & New Session Button",
                                  description: "Add a New Session button to each teammate’s Team Settings in a room. It starts a fresh session for that teammate in that room only. Restore the model, reasoning, and speed choices that the provider supports.",
                                  acceptanceCriteria: ["New Session creates a fresh session for Claude in this room.", "Claude’s session in another room stays open."],
                                  owner: "claude", blocker: "Claude’s provider hasn’t reported its model list.\nWaiting for a supported reasoning-level list.",
                                  priority: .high, screenshots: Array(exampleImages.prefix(2)))
        for (theme, name): (ThemeChoice, String) in [(.parchment, "light"), (.midnight, "dark")] {
            _ = try setItems([])
            try render(drawer(), size: NSSize(width: 414, height: 290), name: "workbench-empty-\(name).png", theme: theme)
            let revision = try setItems(items)
            try render(drawer(), size: NSSize(width: 414, height: 825), name: "workbench-drawer-\(name).png", theme: theme)
            let add = FeatureEditorSnapshot(projectID: project.id, roomID: room.id, revision: revision, item: .init())
            try render(FeatureEditor(store: store, snapshot: add, saved: {}), size: NSSize(width: 858, height: 900), name: "workbench-add-\(name).png", theme: theme)
            let filled = FeatureEditorSnapshot(projectID: project.id, roomID: room.id, revision: revision, item: example)
            try render(FeatureEditor(store: store, snapshot: filled, saved: {}), size: NSSize(width: 858, height: 900), name: "workbench-add-filled-\(name).png", theme: theme)
            var attached = example
            attached.id = "F000005"
            attached.screenshots = exampleImages
            _ = try setItems([attached])
            try render(drawer(expanded: [attached.id]), size: NSSize(width: 414, height: 840),
                       name: "workbench-open-card-\(name).png", theme: theme)
            let edit = FeatureEditorSnapshot(projectID: project.id, roomID: room.id, revision: revision, item: approved)
            try render(FeatureEditor(store: store, snapshot: edit, saved: {}), size: NSSize(width: 858, height: 900), name: "workbench-edit-\(name).png", theme: theme)
            _ = try setItems([approved])
            try render(drawer(expanded: [approved.id]), size: NSSize(width: 414, height: 640), name: "workbench-approved-card-\(name).png", theme: theme)
            for (card, label) in [(building, "building"), (readyForYou, "ready-for-you")] {
                _ = try setItems([card])
                try render(drawer(expanded: [card.id]), size: NSSize(width: 414, height: 1070),
                           name: "restore-room-outlines-\(label)-\(name).png", theme: theme)
            }
            let evidence = FeatureEvidenceSelection(item: approved, projectID: project.id, roomID: room.id)
            try render(FeatureEvidenceSheet(store: store, selection: evidence), size: NSSize(width: 570, height: 330), name: "workbench-evidence-\(name).png", theme: theme)
            try render(ConversationView(store: store, notifications: CompletionNotifications()), size: NSSize(width: 1480, height: 780),
                       name: "room-outlines-\(name).png", theme: theme)
        }
        print("FeaturesRenderTests: 22 captures in Parchment and Midnight from the actual views using synthetic records.")
    }

    @MainActor private static func seedEvidence(store: ConversationStore, project: Project, room: Conversation, reviewRoom: Conversation) throws
        -> (work: FeatureWork, delivery: FeatureDelivery) {
        let workspace = UUID(), head = String(repeating: "a1", count: 20), base = String(repeating: "b2", count: 20)
        let bundleHash = String(repeating: "c3", count: 32)
        let delivery = FeatureDelivery(filename: "import-row-errors.bundle", revision: head, sha256: bundleHash)
        var task = WorkspaceTask(title: "Import row validation", folderID: "imports", paths: ["ImportRows.swift"], owner: "codex")
        task.status = "review"; task.workspaceID = workspace.uuidString.lowercased()
        task.projectID = project.id.uuidString.lowercased(); task.roomID = room.id.uuidString.lowercased(); task.roomName = room.title
        var neighboringTask = WorkspaceTask(title: "Unrelated sample claim", folderID: "imports", paths: ["FixtureRows.swift"], owner: "codex")
        neighboringTask.repositoryID = "sample-imports"; neighboringTask.projectID = task.projectID; neighboringTask.roomID = task.roomID
        neighboringTask.workspaceID = UUID().uuidString.lowercased(); neighboringTask.canonicalScopes = true
        let claims = RepositoryClaims(root: RepositoryClaims.directory(store.workspaceSandbox))
        try claims.transaction { state in
            state.tasks = [task, neighboringTask]
            state.projectRepositories = [project.id.uuidString.lowercased(): ["sample-imports"]]
        }

        let diff = "+Tell the importer which row needs attention.\n+Keep valid rows in the result."
        let checkpoint = "2026-11-19T10:00:00Z"
        let checks: [[String: Any]] = ["build", "test"].map {
            ["check": $0, "status": "passed", "verifiedHead": head, "exitCode": 0,
             "startedAt": checkpoint, "timedOut": false, "outputTruncated": false,
             "evidence": "bash pipefail + per-step statuses", "absorbedNonzero": [] as [Int]]
        }
        let receipt: [String: Any] = [
            "id": workspace.uuidString.lowercased(), "owner": "codex", "status": "review", "finishedAt": checkpoint,
            "diff": diff, "diffTruncated": false, "baseCommit": head, "sourceUnchanged": true,
            "transfer": ["available": true, "headCommit": head, "baseCommit": base, "conflictMarkersRemain": false, "conflictScanComplete": true] as [String: Any],
            "bundleImport": ["revision": head, "sha256": bundleHash, "reviewBase": base],
            "steps": checks, "checkpoint": ["headCommit": head, "at": checkpoint],
            "fileOperations": [["action": "checkpoint", "status": "completed"]]
        ]
        let workRoot = store.workspaceStorage.appendingPathComponent(room.id.uuidString.lowercased() + "/codex/" + workspace.uuidString)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: receipt).write(to: workRoot.appendingPathComponent("receipt.json"))
        let ledger = WorkspaceReviewLedger(root: store.workspaceStorage.appendingPathComponent(reviewRoom.id.uuidString.lowercased() + "/Reviews"))
        let hash = NativeScopedRoot.sha256(Data(diff.utf8))
        ledger.read(agent: "claude", id: workspace.uuidString, page: ["diffSha256": hash, "startLine": 1, "lines": diff.components(separatedBy: "\n")])
        _ = try ledger.record(agent: "claude", saved: receipt, head: head, hash: hash, decision: "approved", summary: "Read both lines of the synthetic diff.")
        return (.init(roomID: room.id, taskID: task.id, workspaceID: workspace.uuidString.lowercased()), delivery)
    }
}
