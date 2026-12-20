import AppKit
import Foundation
import SwiftUI
import Vision

// Pictures for Forge phase 1 (Dec 15): the real window (ConversationView) offscreen in Midnight and
// Parchment, with a throwaway library: Forge with Next Build closed and open, and a card's Target
// release field. The combined-build record in the pictures is made the real way, from a throwaway
// Git repository and a fake built app (an Info.plist), never typed in. No provider is contacted.
// SILKWIRE_FORGE_SHOTS=<folder> receives the PNGs and ocr.txt.

@MainActor private final class ForgeShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-forge-shots-" + UUID().uuidString); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Render fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

@main struct ForgeNextBuildShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let shotsPath = ProcessInfo.processInfo.environment["SILKWIRE_FORGE_SHOTS"] else { print("Set SILKWIRE_FORGE_SHOTS"); exit(2) }
        let output = URL(fileURLWithPath: shotsPath, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: output, withIntermediateDirectories: true)
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("ForgeShots-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }

        // MARK: Library
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        room.messages = [Message(author: "Jason", text: "What’s going into Beta 15?", state: "sent", createdAt: Date().addingTimeInterval(-600))]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true; preferences.localOpenClawDisplayName = "Eve"
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        let library = root.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in ForgeShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let themeKey = ThemeChoice.storageKey, deckKey = "silo.deck.v1"
        let oldTheme = defaults.object(forKey: themeKey), oldDeck = defaults.object(forKey: deckKey)
        defer { defaults.set(oldTheme, forKey: themeKey); defaults.set(oldDeck, forKey: deckKey) }
        defaults.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: deckKey)

        // MARK: A throwaway Git history and a fake built app
        let repo = root.appendingPathComponent("repo")
        try files.createDirectory(at: repo, withIntermediateDirectories: true)
        func git(_ arguments: [String]) throws -> String {
            let job = Process(), pipe = Pipe()
            job.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            job.arguments = ["-c", "user.name=Forge Shots", "-c", "user.email=forge-shots@example.invalid", "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main", "-C", repo.path] + arguments
            job.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0"]
            job.standardOutput = pipe; job.standardError = pipe
            try job.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
            guard job.terminationStatus == 0 else { throw nativeFailure("git failed: " + String(decoding: data, as: UTF8.self)) }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit(_ name: String) throws -> String {
            try Data((name + "\n").utf8).write(to: repo.appendingPathComponent(name + ".txt"))
            _ = try git(["add", name + ".txt"]); _ = try git(["commit", "-q", "-m", name]); return try git(["rev-parse", "HEAD"])
        }
        _ = try git(["init", "-q"])
        let base = try commit("base")
        _ = try git(["checkout", "-q", "-b", "safeguard"]); let safeguard = try commit("question-safeguard")
        _ = try git(["checkout", "-q", "-b", "names", base]); let names = try commit("name-your-teammate")
        _ = try git(["checkout", "-q", "-b", "typing", base]); let typing = try commit("typing-smooth")
        _ = try git(["checkout", "-q", "-b", "combined", base])
        _ = try git(["merge", "-q", "--no-ff", "-m", "combined", safeguard]); _ = try git(["merge", "-q", "--no-ff", "-m", "combined", names])
        let build = try git(["rev-parse", "HEAD"])
        let app = root.appendingPathComponent("apps/Silkwire Beta.app")
        try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "app.silkwire.mac", "SilkwireEdition": "beta", "CFBundleShortVersionString": "2026.12.15",
                                                             "CFBundleVersion": "15", "SilkwireSourceStatus": "clean", "SilkwireGitRevision": build] as [String: Any],
                                           format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("not a program\n".utf8).write(to: app.appendingPathComponent("Contents/MacOS/Silkwire"))

        // MARK: Cards
        func card(_ number: Int, _ title: String, _ status: FeatureStatus, _ release: String?, revision: String? = nil, owner: String? = "codex", brief: String = "") -> FeatureItem {
            var item = FeatureItem(id: String(format: "F%06d", number), title: title, description: brief.isEmpty ? "Build it as the card says." : brief, acceptanceCriteria: ["It works in Staging"], status: status)
            item.owner = status == .proposed ? nil : owner; item.candidateRevision = revision; item.targetRelease = release; item.originRoomID = room.id
            return item
        }
        let file = FeatureBoardFile(root: library.appendingPathComponent("Features"), projectID: project.id)
        _ = try file.update { board in
            board.items = [
                card(41, "Question safeguard", .readyToTest, "Beta 15", revision: safeguard, brief: "Before a teammate answers a question it wasn’t asked, it checks."),
                card(43, "Name your teammate", .readyToTest, "Beta 15", revision: names, owner: "claude"),
                card(47, "Typing stays smooth in long rooms", .readyToTest, "Beta 15", revision: typing),
                card(58, "Alexandria: saved pages stop showing as “Unsaved drafts”", .building, "Beta 15", owner: "claude"),
                card(55, "Per-room disconnected and stalled warnings", .readyToTest, "Beta 16", revision: typing),
                card(49, "Cards that wait on other cards", .proposed, "Beta 16"),
                card(60, "iOS app: remote chat", .proposed, nil),
            ]
            board.nextID = 61; board.revision += 1
        }

        // MARK: Drawing
        let presenter = WorkbenchPresenter.shared
        var ocr = ""
        func read(_ image: CGImage) -> String {
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }
        @discardableResult func render<V: View>(_ view: V, size: NSSize, name: String, dark: Bool, settle: Double = 1.2) throws -> String {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defaults.set((dark ? ThemeChoice.midnight : .parchment).rawValue, forKey: themeKey)
            NSApplication.shared.appearance = appearance
            let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
            host.appearance = appearance; host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.contentView = host
            defer { window.close() }
            for _ in 0..<3 { host.layoutSubtreeIfNeeded(); host.displayIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(settle / 3)) }
            guard !window.isVisible, !NSApplication.shared.isActive, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw nativeFailure("Expected an offscreen bitmap") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let drawn = bitmap.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0,
                                                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw nativeFailure("No context") }
            var background = SilkwireTheme.windowNSColor.cgColor
            (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance { background = SilkwireTheme.windowNSColor.cgColor }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard let flat = context.makeImage(), let data = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) else { throw nativeFailure("No PNG") }
            try data.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
            let text = read(flat)
            ocr += "== \(name).png \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)\n" + text + "\n\n"
            print("wrote \(name).png \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
            return text
        }
        func reset(open: Bool, card: String? = nil) {
            presenter.openCard = card; presenter.editing = nil; presenter.lightbox = nil; presenter.scrollTo = nil
            presenter.parkedOpen = false; presenter.installedOpen = false; presenter.evidenceOpen = []
            presenter.nextBuildOpen = open
            presenter.refresh(store)
        }
        func flat(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: " ") }
        AlexandriaState.initialDrawer = .workbench
        let size = NSSize(width: 1180, height: 900)
        func window() -> some View { ConversationView(store: store, notifications: CompletionNotifications()) }

        for dark in [true, false] {
            let theme = dark ? "midnight" : "parchment"
            // Before any combined build.
            try? files.removeItem(at: library.appendingPathComponent("Features/combined-builds.json"))
            reset(open: false)
            var text = flat(try render(window(), size: size, name: "01-forge-next-build-closed-no-build-\(theme)", dark: dark))
            check(text.contains("Next Build") && text.contains("Beta 15") && text.contains("3 features ready") && text.contains("no combined build yet"),
                  "\(theme): closed Next Build reads “Beta 15 · 3 features ready · no combined build yet”")
            check(text.contains("Then: Beta 16") && text.contains("1 feature ready"), "\(theme): the Then line reads “Then: Beta 16 · 1 feature ready”")
            check(text.range(of: "Workbench", options: .caseInsensitive) == nil, "\(theme): no “Workbench” on screen")
            reset(open: true)
            text = flat(try render(window(), size: NSSize(width: 1180, height: 1240), name: "02-forge-next-build-open-no-build-\(theme)", dark: dark))
            check(text.contains("No combined build recorded") && text.contains("Ready to include") && !text.contains("Included:  ")
                  && text.contains("Proposed"), "\(theme): open with no record: “No combined build recorded”, Ready to include and Proposed")

            // The combined build is recorded from the app and the repository.
            // Each fixture card's reviewed change runs from `base` (the fixture has no host receipts).
            let record = try store.recordCombinedBuild(release: "Beta 15", app: app, repository: repo,
                                                       change: { _, item in item.reviewedRevision.map { ReviewedChange(base: base, revision: $0) } })
            check(Set(record.cards.map(\.cardID)) == ["F000041", "F000043"], "\(theme): the recorded build contains #41 and #43 (not #47, not merged)")
            reset(open: false)
            text = flat(try render(window(), size: size, name: "03-forge-next-build-closed-\(theme)", dark: dark))
            check(text.contains("Build 1 recorded") && text.contains("2 included"), "\(theme): closed after the build: “Build 1 recorded · 2 included …”")
            reset(open: true)
            text = flat(try render(window(), size: NSSize(width: 1180, height: 1240), name: "04-forge-next-build-open-\(theme)", dark: dark))
            check(text.contains("Included") && text.contains("In build 1") && text.contains("Not in build 1") && text.contains("Move to Beta 16"),
                  "\(theme): open after the build: Included “In build 1”, “Not in build 1”, Move to Beta 16")
            check(text.contains("Key export") && text.contains("Signing") && text.contains("Notarizing") && text.contains("Publish"), "\(theme): release steps drawn")
            check(text.range(of: "Workbench", options: .caseInsensitive) == nil, "\(theme): no “Workbench” on screen")

            // A card's Target release field.
            reset(open: false, card: "F000047")
            text = flat(try render(window(), size: size, name: "05-card-target-release-\(theme)", dark: dark))
            check(text.contains("Target release") && text.contains("Beta 15"), "\(theme): the card shows its Target release, Beta 15")
            let snapshot = FeatureEditorSnapshot(projectID: project.id, roomID: room.id, revision: try file.read().revision, item: try file.read().items.first { $0.id == "F000047" }!)
            reset(open: false)
            text = flat(try render(FeatureEditor(store: store, snapshot: snapshot, saved: {}, close: {}), size: NSSize(width: 858, height: 1300), name: "06-edit-target-release-\(theme)", dark: dark, settle: 0.6))
            check(text.contains("Target release"), "\(theme): Edit work has the Target release field")
        }
        AlexandriaState.initialDrawer = nil
        try ocr.write(to: output.appendingPathComponent("ocr.txt"), atomically: true, encoding: .utf8)
        print("\(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
