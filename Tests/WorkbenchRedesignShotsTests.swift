import AppKit
import Foundation
import SwiftUI

// Workbench redesign (workbench-6): draws the real window, drawer, card page and Edit work sheet
// at the GOAL screenshots' sizes, light and dark, offscreen only. Fixture library: the cards in the
// GOAL pictures plus Jason's real Staging card (F000001) copied read-only when it is present.
// SILKWIRE_WORKBENCH_SHOTS=<folder> receives the PNGs. The sheet script adds the title bar.

/// Connects to nothing: no provider is contacted, nothing is ever sent.
@MainActor private final class ShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-workbench-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Render fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

@main struct WorkbenchRedesignShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let shotsPath = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_SHOTS"] else { print("Set SILKWIRE_WORKBENCH_SHOTS"); exit(2) }
        let output = URL(fileURLWithPath: shotsPath, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: output, withIntermediateDirectories: true)
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchShots-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        // MARK: Times (today is the GOAL's Nov 21)
        let calendar = Calendar.current
        func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute)) ?? Date()
        }

        // MARK: Library: the Silkwire Project, Collaboration and two one-on-ones.
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false
        let futureTitles = ["Onboarding should work for new people", "Dependable shared memory", "Rooms that work for building (not just chat)",
                            "MacBook over Tailscale", "Who's doing what, now? Web precursor", "iOS app: remote chat", "Broader integrations: OpenRouter, etc.",
                            "Terminal app in drawer", "File manager in drawer", "One-on-one room / goal prompt / brief", "Web visualizer",
                            "Room work status: accurate, calm, connected"]
        let future = futureTitles.map { FutureItem(title: $0) }
        project.library = [LibraryPage(section: LibrarySection.shared.rawValue, title: FutureStore.pageTitle, body: try FutureMarkdown.encode(future),
                                       createdBy: "Jason", createdAt: at(20, 9, 0), updatedBy: "Jason", updatedAt: at(20, 9, 0), revision: 1, history: [])]
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        let decision = Message(author: "Jason", text: "Pick option 1: show what Silkwire knows and offer Stop. Quiet isn’t a fault.", state: "sent", createdAt: at(21, 12, 58))
        room.messages = [
            decision,
            Message(author: "Jason", text: "Which choice for a quiet build: option 1, 2 or 3?", state: "sent", createdAt: at(21, 13, 6)),
            Message(author: "Claude", text: "**Pick 1.** It shows what Silkwire actually knows: “no new output for 12 min.” It flags the card and offers Stop, without claiming anything is broken.\n\nOption 2 would call Eve “not responding” during a normal long build.", state: "completed", createdAt: at(21, 13, 6)),
            Message(author: "Codex", text: "Build for “Room work status” is verified. It’s in Workbench, ready for you to try.", state: "completed", createdAt: at(21, 13, 12)),
        ]
        var grokRoom = Conversation(); grokRoom.projectID = project.id; grokRoom.title = "Grok"; grokRoom.focusedAgent = "grok"; grokRoom.recipient = "grok"
        var claudeRoom = Conversation(); claudeRoom.projectID = project.id; claudeRoom.title = "Claude"; claudeRoom.focusedAgent = "claude"; claudeRoom.recipient = "claude"
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true
        preferences.backgroundRoom = false
        preferences.grok.created = true
        preferences.localOpenClawDisplayName = "Eve"
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, grokRoom, claudeRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in ShotsTransport() },
                                      environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let themeKey = ThemeChoice.storageKey, deckKey = "silo.deck.v1"
        let oldTheme = defaults.object(forKey: themeKey), oldDeck = defaults.object(forKey: deckKey)
        defer { defaults.set(oldTheme, forKey: themeKey); defaults.set(oldDeck, forKey: deckKey) }
        defaults.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: deckKey)

        // MARK: Screenshots (drawn mock windows, like the mockup's thumbnails)
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        func mock(_ name: String, accent: Bool, role: FeatureScreenshotRole?) throws -> FeatureScreenshot {
            let picture = ImageRenderer(content:
                HStack(alignment: .top, spacing: 8) {
                    VStack(spacing: 6) { ForEach(0..<5, id: \.self) { _ in RoundedRectangle(cornerRadius: 3).fill(Color(white: 0.16)).frame(height: 14) } }.frame(width: 150)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(white: 0.75))
                        RoundedRectangle(cornerRadius: 4).fill(accent ? Color(red: 0.43, green: 0.31, blue: 0.9).opacity(0.5) : Color(white: 0.2)).frame(height: 52)
                        ForEach(0..<4, id: \.self) { index in RoundedRectangle(cornerRadius: 3).fill(Color(white: 0.17)).frame(width: index == 1 ? 220 : nil, height: 16) }
                    }
                }.padding(14).frame(width: 640, height: 400, alignment: .topLeading).background(Color(red: 0.06, green: 0.055, blue: 0.08))
            )
            picture.scale = 1
            guard let cg = picture.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { throw nativeFailure("No mock image") }
            var shot = try file.storeScreenshot(Attachment(name: name + ".png", mimeType: "image/png", data: png))
            shot.role = role
            return shot
        }

        // MARK: Cards
        var status = FeatureItem(id: "F000002", title: "Room work status: calm wording",
                                 description: "When a teammate goes quiet during a long build, say what Silkwire actually knows: “No new output for 12 min.” Flag the card as needing attention and offer Stop, without claiming anything is broken.\n\nNever label a teammate “Not responding” during a normal long build.",
                                 acceptanceCriteria: ["Quiet builds read “No new output for N min”, not “Not responding”", "The card shows Stop while a build is quiet", "Nothing claims a failure that didn’t happen"],
                                 status: .readyToTest, owner: "codex", discussions: [.init(roomID: room.id, messageID: decision.id)],
                                 originRoomID: room.id, futureItemID: future[11].id,
                                 screenshots: [try mock("Quiet build: Stop offered", accent: true, role: .result), try mock("09 Team panel", accent: false, role: .result)])
        status.checkedCriteria = [0, 1, 2]
        let settings = FeatureItem(id: "F000003", title: "Settings redesign: one sidebar, Teammates drill-down", description: "One Settings sidebar with search.",
                                   acceptanceCriteria: ["Teammates opens on the overview"], status: .building, owner: "claude", priority: .high, originRoomID: room.id)
        var real = FeatureItem(id: "F000001", title: "Team Settings & New Session Button",
                               description: "In the current, per room Team Settings modal (there is one per room), please add a New Session button that would start a new session for that agent in that room only, not app-wide. Also, add back in all of the possible model-specific settings per agent like Model Name, Reasoning Level, Speed, etc. and wire them to actually work to the best of your abitlity. If you need another team members help, or Jason's help, let Jason know.",
                               acceptanceCriteria: ["When a new session is actually initiated."], status: .proposed, owner: "claude",
                               blocker: "Per vendor limitations.", priority: .high, originRoomID: room.id)
        var realChanges: [FeatureChange] = []
        let realFolder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Silkwire Staging/Features")
        if let projects = try? files.contentsOfDirectory(at: realFolder, includingPropertiesForKeys: nil) {
            for folder in projects {
                guard let data = try? Data(contentsOf: folder.appendingPathComponent("board.json")),
                      let board = try? JSONDecoder().decode(FeatureBoard.self, from: data),
                      var card = board.items.first(where: { $0.id == "F000001" }) else { continue }
                card.originRoomID = room.id
                var shots: [FeatureScreenshot] = []
                for shot in card.screenshots ?? [] {
                    let media = folder.appendingPathComponent("Screenshots/" + String(shot.sha256.prefix(2)) + "/" + shot.sha256)
                    if let bytes = try? Data(contentsOf: media) {
                        shots.append(try file.storeScreenshot(Attachment(name: shot.name, mimeType: "image/png", data: bytes)))
                    }
                }
                card.screenshots = shots
                real = card
                realChanges = board.changes.filter { $0.after.id == card.id }.map { change in
                    var copy = change; copy.roomID = room.id; copy.after = card; return copy
                }
                print("Using Jason's real Staging card F000001 (read-only copy): \(card.title)")
            }
        }
        var onboarding = FeatureItem(id: "F000004", title: "Onboarding for new people",
                                     description: "Walk a new person from first launch to a room with one teammate ready, in three short steps.\n\nEach step says what it does in plain words and shows what happens next. End in a room with one teammate ready.",
                                     acceptanceCriteria: ["Three steps, each under 30 words", "Ends in a room with one teammate ready"],
                                     status: .review, owner: "codex", originRoomID: room.id, futureItemID: future[0].id,
                                     screenshots: [try mock("Your sketch: three steps", accent: true, role: nil), try mock("Step 1 of 3", accent: true, role: .result), try mock("Last step: a room with Eve", accent: true, role: .result)])
        onboarding.checkedCriteria = [0]
        onboarding.reviewer = "eve"
        let polish = FeatureItem(id: "F000005", title: "Workbench polish", description: "Tidy the drawer.", acceptanceCriteria: ["Rows read clearly"],
                                 status: .ready, owner: "codex", originRoomID: room.id)
        let ios = FeatureItem(id: "F000006", title: "iOS app: remote chat lobby",
                              description: "A small iPhone app that opens to a lobby of your rooms and lets you read and answer one from anywhere.\n\nPark this until the desktop rooms settle.",
                              acceptanceCriteria: ["The lobby lists every room", "Answering from the phone shows up in the Mac room"], owner: "codex", priority: .low, parked: true, originRoomID: room.id)
        let terminal = FeatureItem(id: "F000007", title: "Terminal app in drawer", description: "A terminal.", acceptanceCriteria: ["Terminal opens"], status: .ready, parked: true, originRoomID: room.id)
        let installed = ["Make Future its own module", "Release readiness", "Marketing site", "North Star: public, open-source beta"].enumerated().map { index, title in
            FeatureItem(id: String(format: "F%06d", 8 + index), title: title, description: title + ".", acceptanceCriteria: ["Done"], status: .done,
                        installation: .init(state: .installed, locations: ["Silkwire Staging"]), acceptanceConfirmed: true, originRoomID: room.id)
        }
        let cards = [real, status, settings, onboarding, polish, ios, terminal] + installed
        _ = try file.update { board in
            board.items = cards
            board.nextID = 12
            var changes: [FeatureChange] = []
            func add(_ item: FeatureItem, _ actor: String, _ reason: String, _ when: Date) {
                let before = changes.last { $0.after.id == item.id }?.after
                changes.append(.init(revision: changes.count + 1, actor: actor, roomID: room.id, requestID: nil, reason: reason, at: when, before: before, after: item))
            }
            for item in cards where item.id != real.id { add(item, item.id == status.id ? "Jason" : "claude", "Saved this card from Collaboration", at(20, 21, 2)) }
            changes += realChanges.isEmpty ? [.init(revision: 0, actor: "Jason", roomID: room.id, requestID: nil, reason: "Edited in Workbench", at: at(21, 6, 36), before: nil, after: real)] : realChanges
            add(onboarding, "codex", "Build finished", at(21, 10, 5))
            add(status, "claude", "Approved revision 7d2e0b4", at(21, 11, 40))
            add(status, "codex", "Build verified", at(21, 11, 52))
            for index in changes.indices { changes[index].revision = index + 1 }
            board.changes = changes
            board.revision = changes.count
        }

        // MARK: Rendering
        let presenter = WorkbenchPresenter.shared
        func render<V: View>(_ view: V, size: NSSize, name: String, dark: Bool, settle: Double = 0.6) throws {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defaults.set((dark ? ThemeChoice.midnight : .parchment).rawValue, forKey: themeKey)
            NSApplication.shared.appearance = appearance
            let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
            host.appearance = appearance; host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.contentView = host
            defer { window.close() }
            for _ in 0..<3 {
                host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(settle / 3))
            }
            guard !window.isVisible, !NSApplication.shared.isActive, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw nativeFailure("Expected an offscreen bitmap")
            }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            // Composite onto the window's own background, as the real window draws it.
            guard let drawn = bitmap.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0,
                                                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw nativeFailure("No context") }
            var background = SilkwireTheme.windowNSColor.cgColor
            (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance { background = SilkwireTheme.windowNSColor.cgColor }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard let flat = context.makeImage(), let data = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) else { throw nativeFailure("No PNG") }
            try data.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
            print("wrote \(name).png \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
        }
        func reset() {
            presenter.openCard = nil; presenter.editing = nil; presenter.lightbox = nil; presenter.scrollTo = nil
            presenter.parkedOpen = true; presenter.installedOpen = false; presenter.evidenceOpen = []
            presenter.refresh(store)
        }
        AlexandriaState.initialDrawer = .workbench
        let window = NSSize(width: 1092, height: 844 - 28)
        func drawer() -> some View { FeaturesDrawer(store: store, close: {}) }
        let board = try file.read()
        for dark in [true, false] {
            let mode = dark ? "dark" : "light"
            reset()
            try render(ConversationView(store: store, notifications: CompletionNotifications()), size: window, name: "01-window-list-\(mode)", dark: dark, settle: 1.2)
            reset(); presenter.openCard = real.id
            try render(ConversationView(store: store, notifications: CompletionNotifications()), size: window, name: "03-window-card-idea-\(mode)", dark: dark, settle: 1.2)
            reset(); presenter.openCard = onboarding.id; presenter.scrollTo = "checks"
            try render(ConversationView(store: store, notifications: CompletionNotifications()), size: window, name: "05-window-card-review-\(mode)", dark: dark, settle: 1.2)
            reset(); presenter.openCard = real.id
            presenter.editing = .init(projectID: project.id, roomID: room.id, revision: board.revision, item: real)
            try render(ConversationView(store: store, notifications: CompletionNotifications()), size: window, name: "07-window-edit-\(mode)", dark: dark, settle: 1.2)
            reset(); presenter.installedOpen = true
            try render(drawer(), size: NSSize(width: 348, height: 927), name: "12-drawer-list-\(mode)", dark: dark)
            reset()
            let snapshot = FeatureEditorSnapshot(projectID: project.id, roomID: room.id, revision: board.revision, item: status)
            try render(FeatureEditor(store: store, snapshot: snapshot, saved: {}, close: {}), size: NSSize(width: 858, height: 1164), name: "17-edit-sheet-\(mode)", dark: dark)
        }
        // The rest of the GOAL pictures.
        func shot(_ name: String, width: CGFloat = 1092, dark: Bool) throws {
            try render(ConversationView(store: store, notifications: CompletionNotifications()), size: NSSize(width: width, height: 844 - 28), name: name, dark: dark, settle: 1.2)
        }
        func full(_ id: String, height: CGFloat, name: String, dark: Bool) throws {
            reset(); presenter.openCard = id
            try render(drawer(), size: NSSize(width: 348, height: height), name: name, dark: dark)
        }
        reset(); presenter.openCard = status.id; try shot("06-window-card-ready-dark", dark: true)
        reset(); try shot("09-window-narrow-list-dark", width: 860, dark: true)
        reset(); presenter.openCard = real.id; try shot("10-window-narrow-card-dark", width: 860, dark: true)
        reset(); presenter.openCard = status.id
        presenter.editing = .init(projectID: project.id, roomID: room.id, revision: board.revision, item: status)
        try shot("11-window-narrow-edit-light", width: 860, dark: false)
        try full(real.id, height: 1505, name: "13-drawer-card-idea-full-dark", dark: true)
        try full(onboarding.id, height: 1132, name: "14-drawer-card-review-full-dark", dark: true)
        try full(status.id, height: 1451, name: "15-drawer-card-ready-full-light", dark: false)
        try full(ios.id, height: 839, name: "16-drawer-card-parked-full-dark", dark: true)
        reset(); presenter.openCard = real.id
        let confirm = FeatureEditorSnapshot(projectID: project.id, roomID: room.id, revision: board.revision, item: real)
        try render(ZStack(alignment: .top) {
            ConversationView(store: store, notifications: CompletionNotifications())
        }.overlay {
            // The window's own overlay shows the sheet; this one adds the Discard question for the picture.
            GeometryReader { geometry in
                ZStack(alignment: .top) {
                    WB.scrim
                    FeatureEditor(store: store, snapshot: confirm, saved: {}, close: {}, confirmingDiscard: true)
                        .frame(width: min(WorkbenchLayout.sheetWidth, geometry.size.width - 40)).frame(maxHeight: geometry.size.height - 28)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding(.top, 14)
                }.frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
            }
        }, size: window, name: "19-window-discard-dark", dark: true, settle: 1.2)
        reset(); presenter.openCard = real.id
        if let shot = real.screenshots?.first {
            presenter.lightbox = .init(projectID: project.id, roomID: room.id, itemID: real.id, builder: "Claude", group: [shot], current: shot.id)
        }
        try shot("20-window-large-reference-dark", dark: true)
        _ = try file.update { $0.items = []; $0.listOrder = nil }
        reset(); try shot("21-window-empty-dark", dark: true)
        AlexandriaState.initialDrawer = nil
        print("WorkbenchRedesignShots: done")
    }
}
