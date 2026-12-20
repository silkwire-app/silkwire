import AppKit
import Combine
import Foundation
import SwiftUI

/// Claude, connected (onboarding-picker-1): setup's provider states without real sign-ins.
@MainActor private final class ReadyClaude: ProviderSetupSource {
    var changed: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }
    func state(_ provider: SetupProvider) -> ProviderSetupState { provider == .claude ? .ready([ProviderSeat(agent: "claude", name: "Morgan")]) : .notFound }
    func detect() {}
    func connect(_ provider: SetupProvider) {}
    func cancel(_ provider: SetupProvider) {}
    func continueChoice(_ provider: SetupProvider) {}
    var listMembers: [String] { ["claude"] }
    var installConsent: ConnectorInstallPlan? { nil }
    func confirmInstall() {}
    func declineInstall() {}
}

@MainActor private final class FolderFixtureTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let record: (String) -> Void
    init(record: @escaping (String) -> Void) { self.record = record }

    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        record(capabilities)
        let id = saved ?? ProviderIdentity(id: "sample-" + UUID().uuidString)
        identity = id
        return id
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        ConnectionDetail(agent: "claude", installed: true, signedIn: true, account: "Sample account", model: "", effort: "",
                         speed: "", permissions: "", usage: [], models: [], note: nil, accountStatus: .confirmed)
    }
}

@MainActor private final class FolderFixtureComputer: ComputerDriving {
    let backendName = "Fixture"
    let lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget() }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        throw nativeFailure("This fixture does not capture the screen.")
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        throw nativeFailure("This fixture does not drive the Mac.")
    }
}

private final class UnwritableProjectsHomeLibrary: WorkspacePersister {
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        throw nativeFailure("The fixture disk is read-only.")
    }
}

@main struct ProjectsHomeTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        let fm = FileManager.default
        let base = SilkwireTemporary.directory.appendingPathComponent("Project-Folder-Fixtures", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let screenshots = ProcessInfo.processInfo.environment["SILKWIRE_PROJECT_FOLDER_SHOTS"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let screenshots { try fm.createDirectory(at: screenshots, withIntermediateDirectories: true) }

        func check(_ ok: @autoclosure () throws -> Bool, _ label: String) throws {
            guard try ok() else { throw nativeFailure("FAIL " + label) }
            print("PASS " + label)
        }
        func rejects(_ label: String, _ operation: () throws -> Void) throws {
            do { try operation() } catch { print("PASS " + label + " · " + error.localizedDescription); return }
            throw nativeFailure("FAIL " + label)
        }
        func spin(_ seconds: Double = 0.2) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func wait(_ ready: () -> Bool) throws {
            let stop = Date().addingTimeInterval(8)
            while !ready(), Date() < stop { spin(0.05) }
            try check(ready(), "asynchronous fixture ready")
        }
        func mount<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> (NSWindow, NSHostingView<V>) {
            let frame = NSRect(x: -40_000, y: -40_000, width: width, height: height)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: frame.size)
            window.contentView = host; window.orderBack(nil)
            spin()
            return (window, host)
        }
        func shots(_ screen: String, window: NSWindow, host: NSView, color: () -> NSColor) throws {
            guard let screenshots else { return }
            for (theme, appearance) in [(ThemeChoice.midnight, NSAppearance.Name.darkAqua), (.parchment, .aqua)] {
                SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
                window.appearance = NSAppearance(named: appearance)
                spin(0.45)
                host.layoutSubtreeIfNeeded(); host.display()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw nativeFailure("No screenshot bitmap") }
                host.cacheDisplay(in: host.bounds, to: rep)
                guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height,
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw nativeFailure("No screenshot context") }
                var shade: CGColor = NSColor.windowBackgroundColor.cgColor
                host.effectiveAppearance.performAsCurrentDrawingAppearance { shade = color().cgColor }
                let bounds = CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height)
                context.setFillColor(shade); context.fill(bounds); context.draw(drawn, in: bounds)
                guard let image = context.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw nativeFailure("No screenshot image")
                }
                try png.write(to: screenshots.appendingPathComponent(screen + "-" + theme.rawValue + ".png"))
            }
        }
        func makeFolder(_ parent: URL, _ name: String) throws -> URL {
            let url = parent.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return URL(fileURLWithPath: ProjectLocation.normalizedPath(url.path), isDirectory: true)
        }
        func bookmark(_ url: URL) throws -> Data {
            try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        func seedProject(at url: URL) throws -> Data {
            let original = Data("# Field notes\n\nMeasure the samples on Friday.\n".utf8)
            try original.write(to: url.appendingPathComponent("Field notes.md"))
            try Data("<!doctype html><title>Sample report</title><h1>Sample report</h1>".utf8)
                .write(to: url.appendingPathComponent("Report.html"))
            let session = try makeFolder(url, "Research")
            try Data("Sample count: 12".utf8).write(to: session.appendingPathComponent("Observations.txt"))
            try Data("sample placeholder".utf8).write(to: url.appendingPathComponent("passwords.txt"))
            try Data("sample placeholder".utf8).write(to: url.appendingPathComponent("sample.key"))
            try Data("[InternetShortcut]".utf8).write(to: url.appendingPathComponent("Shortcut.url"))
            let outside = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Outside.txt")
            try Data("Outside the grant".utf8).write(to: outside)
            try fm.createSymbolicLink(at: url.appendingPathComponent("Linked note.txt"), withDestinationURL: outside)
            return original
        }

        do {
            let fixture = try makeFolder(base, "Storage errors")
            let library = try makeFolder(fixture, "Private Library")
            let home = try makeFolder(fixture, "Selected Projects Home")
            let stage = WorkspaceEnvironment(staging: true, library: library)
            let store = ConversationStore(environment: stage, workspaceSandbox: stage)
            defer { store.shutdown() }
            try check(store.storageError == nil, "the library opens before the induced write failure")
            let location = try ProjectLocation.choose(home, environment: stage)
            store.persisterOverride = UnwritableProjectsHomeLibrary()
            var problem = ""
            do { try store.setProjectsHome(location) } catch { problem = error.localizedDescription }
            try check(problem.contains(home.path) && problem.contains(library.path) && problem.contains("fixture disk is read-only"),
                      "Projects home save reports the chosen folder, library folder and write error")
            try check(store.preferences.projectsHome == nil, "a failed save leaves the previous Projects home preference")

            let escapedStorage = fixture.appendingPathComponent("Outside Workspace Storage")
            let trusted = NativeTrustedWorkspaces(storage: escapedStorage, sandbox: stage, receipt: { _, _ in })
            do { try trusted.configure(grants: [], trustedIDs: ["fixture"]); problem = "" }
            catch { problem = error.localizedDescription }
            try check(problem.contains(escapedStorage.path) && problem.contains(library.path) && problem.contains("must be inside"),
                      "Trusted Staging configure reports the folder and why it was refused")

            let privateStorage = library.appendingPathComponent("Trusted Workspace Storage")
            let configured = NativeTrustedWorkspaces(storage: privateStorage, sandbox: stage, receipt: { _, _ in })
            let grant = NativeProjectFolderGrant(id: "fixture", name: home.lastPathComponent, root: home)
            do { try configured.configure(grants: [grant, grant], trustedIDs: ["fixture", "missing"]); problem = "" }
            catch { problem = error.localizedDescription }
            try check(problem.contains(privateStorage.path) && problem.contains("do not match"), "A duplicate cannot stand in for a missing trusted grant")
        }

        OnboardingView.testFolderBookmark = bookmark
        OnboardingView.testProviders = { _ in ReadyClaude() }
        defer { OnboardingView.testFolderBookmark = nil; OnboardingView.testProviders = nil; OnboardingView.testDriver = nil; SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil }

        for allow in [false, true] {
            let fixture = try makeFolder(base, allow ? "Read allowed" : "Read deferred")
            let homeURL = try makeFolder(fixture, "Creative Projects")
            // Setup creates the project's folder (onboarding-picker-1); the files arrive after it.
            let fieldURL = homeURL.appendingPathComponent("Field Study", isDirectory: true)
            let library = try makeFolder(fixture, "Library")
            var environment = WorkspaceEnvironment(staging: true, library: library)
            let legacyURL = try makeFolder(fixture, "Projects")
            environment.projectsRoot = legacyURL
            SetupModel.folderOverride = library.appendingPathComponent("Setup")
            AgentBriefing.folderOverride = library.appendingPathComponent("Briefing")
            var briefings: [String] = []
            func open(_ library: URL, environment: WorkspaceEnvironment) -> ConversationStore {
                let control = ComputerControlCenter(root: library.appendingPathComponent("Computer Control"),
                                                    driver: FolderFixtureComputer(), live: false)
                return ConversationStore(directory: library, transportFactory: { _, _ in
                    FolderFixtureTeammate { briefings.append($0) }
                }, environment: environment, workspaceSandbox: environment, computer: control, sqlite: true)
            }

            var store: ConversationStore? = open(library, environment: environment)
            try check(store?.storageError == nil, "fresh disposable SQLite library opens · " + (store?.storageError ?? "no storage error"))
            try check(store?.renameTeammate("claude", to: "Morgan") == true, "generic sample teammate is configured")
            try check(store?.renameTeammate("codex", to: "Rowan") == true, "generic second sample teammate is configured")
            store?.computer?.update {
                $0 = .freshInstall
                $0.projectFolders = [fixture.appendingPathComponent("Separate approvals").path]
            }
            let originalSettings = store?.computer?.settings
            try check(originalSettings != nil, "computer permissions snapshot available")
            let setup = SetupModel()
            try setup.setName("Avery", share: true)
            try check(setup.update { $0.teammates = ["claude"]; $0.resumeStep = "project" }, "resume at Your project")
            var driver: OnboardingTestDriver? = OnboardingTestDriver()
            OnboardingView.testDriver = driver
            var onboarding: (NSWindow, NSHostingView<OnboardingView>)? =
                mount(OnboardingView(store: store!, setup: setup), width: 960, height: 640)
            try wait { driver?.read?().step == .project }
            try rejects("disk root refused") { _ = try ProjectLocation.choose(URL(fileURLWithPath: "/"), environment: environment) }
            try rejects("entire home refused") { _ = try ProjectLocation.choose(fm.homeDirectoryForCurrentUser, environment: environment) }
            for folder in [fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents"),
                           fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop"), WorkspaceEnvironment.iCloudDrive] {
                do { _ = try ProjectLocation.choose(folder, environment: environment); throw nativeFailure("Expected dedicated subfolder") }
                catch { try check(error.localizedDescription.contains("dedicated subfolder"), "suggests a dedicated subfolder for " + folder.lastPathComponent) }
            }
            driver?.useFolder?(homeURL)
            try check(driver?.read?().selectedFolder?.path == homeURL.path, "onboarding accepts actual path")
            try check(store?.activeProject?.connectedFolders.isEmpty == true, "selection alone leaves read grants untouched")
            try check(store?.preferences.projectsHome?.path == homeURL.path, "choice saves the chosen Projects home")
            try check(driver?.read?().showsDescription == false, "the description waits for a project name")
            driver?.setProjectName?("Field Study")
            try wait { driver?.read?().showsDescription == true }
            driver?.setPurpose?("Measure the samples.")
            if allow { try shots("onboarding", window: onboarding!.0, host: onboarding!.1) { SilkwireTheme.windowNSColor } }
            driver?.primary?()
            try wait { SetupModel().state.completed && store?.canChangeConversation == true }
            try check(store!.activeProject!.connectedFolders.isEmpty, "setup grants no read access: it saves the Projects folder location only")
            try check(fm.fileExists(atPath: fieldURL.path) && (try fm.contentsOfDirectory(atPath: fieldURL.path)).isEmpty, "setup created the named project folder in Projects home, empty")
            let original = try seedProject(at: fieldURL)
            let fileInventory = try fm.contentsOfDirectory(atPath: fieldURL.path).sorted()
            if allow {
                // The read grant this suite goes on to use is added after setup, as Edit Project adds one.
                let grant = try store!.preferences.projectsHome!.makeReadGrant(bookmark: bookmark)
                try check(store!.updateProject(store!.activeProject!.id) { $0.folders = $0.connectedFolders + [grant] }, "a read grant can be added after setup")
            }
            let firstRoom = store!.conversation.id
            let firstProject = store!.activeProject!.id
            try check(store!.projectDestination(for: firstRoom)?.path == fieldURL.path, "first room uses its registered folder")
            try check(briefings.contains { $0.contains(fieldURL.path) }, "agent receives the registered default path")
            try check(store!.computer?.settings == originalSettings, "write rules and deletion settings match the before snapshot")
            try check(store!.activeProject!.connectedFolders.count == (allow ? 1 : 0), "only the later grant adds read access")
            if let read = store!.activeProject!.connectedFolders.first {
                try check(read.path == homeURL.path && read.builderAllowed != true && !read.hasLegacyDeletionExemption,
                          "Allow grant is for the stated path and adds no build or deletion exemption")
            }
            try check(try fm.contentsOfDirectory(atPath: fieldURL.path).sorted() == fileInventory, "the project folder keeps its entries")
            try check(try Data(contentsOf: fieldURL.appendingPathComponent("Field notes.md")) == original, "project file bytes preserved")

            onboarding?.0.contentView = nil; onboarding?.0.orderOut(nil); onboarding = nil
            OnboardingView.testDriver = nil; driver = nil
            store?.shutdown(); store = nil; spin()
            // Reopen the persisted library snapshot independently of AppKit retaining a view/store lock.
            let restartedLibrary = fixture.appendingPathComponent("Reopened Library", isDirectory: true)
            try fm.copyItem(at: library, to: restartedLibrary)
            try fm.removeItem(at: restartedLibrary.appendingPathComponent(".conversation.lock"))
            SetupModel.folderOverride = restartedLibrary.appendingPathComponent("Setup")
            AgentBriefing.folderOverride = restartedLibrary.appendingPathComponent("Briefing")
            environment = WorkspaceEnvironment(staging: true, library: restartedLibrary)
            environment.projectsRoot = legacyURL
            let reopened = open(restartedLibrary, environment: environment)
            try check(reopened.storageError == nil, "persisted library reopens · " + (reopened.storageError ?? "no storage error"))
            try check(reopened.preferences.projectsHome?.path == homeURL.path,
                      allow ? "Allow survives library relaunch" : "Not now survives library relaunch")
            try check(reopened.activeProject?.connectedFolders.count == (allow ? 1 : 0) &&
                      reopened.computer?.settings == originalSettings, "read and deletion settings survive relaunch independently")
            try check(reopened.projectDestination(for: firstRoom)?.path == fieldURL.path, "registered destination survives library relaunch")

            var copyPreferences = reopened.preferences
            let projectID = reopened.activeProject!.id
            if let grant = reopened.activeProject?.connectedFolders.first {
                copyPreferences.folioStarts = [projectID: FolioStart(grant)]
            }
            let snapshot = ConversationWorkspace(activeID: reopened.conversation.id, conversations: [reopened.conversation],
                                                 projects: [reopened.activeProject!], preferences: copyPreferences)
            let diagnostic = try WorkspaceEnvironment.isolatedSnapshot(snapshot)
            try check(diagnostic.preferences.projectsHome == nil && diagnostic.preferences.folioStarts == nil
                      && diagnostic.projects[0].destination == nil && diagnostic.projects[0].connectedFolders.isEmpty,
                      "isolated copies omit live home, destinations, Folio starts and grants")

            let model = FolioModel()
            model.sync(reopened.activeProject, environment: environment, home: reopened.preferences.projectsHome)
            if allow {
                let read = reopened.activeProject!.connectedFolders[0]
                let report = ReportLibrary(grant: read, environment: environment)
                try check(model.absolutePath == homeURL.path && model.entries.map(\.name) == ["Field Study"], "new Folio starts at the granted Projects home")
                model.browse("Field Study", library: report)
                try check(model.absolutePath == fieldURL.path && Set(model.entries.map(\.name)) == Set(["Field notes.md", "Report.html", "Research"]),
                          "nested listing keeps actual path and excludes passwords, keys, shortcuts and links")
                model.browse("Field Study/Research", library: report)
                try check(model.absolutePath == fieldURL.appendingPathComponent("Research").path &&
                          model.entries.map(\.name) == ["Observations.txt"], "nested navigation stays inside the selected grant")
                model.browse("Field Study", library: report)
                let notes = model.entries.first { $0.name == "Field notes.md" }!
                model.select(notes)
                try check(model.preview == nil && model.selected == notes.path, "single click selects without reading a preview")
                model.view(notes.path, library: report)
                try check(model.preview?.bytes == original, "optional View file reads the selected file")

                SettingsNavigation.shared.section = .permissions
                let settings = UnifiedSettingsView(store: reopened, notifications: CompletionNotifications(), liveChecks: false,
                                                   size: CGSize(width: 925, height: 552))
                let settingsWindow = mount(settings, width: 925, height: 552)
                try shots("permissions", window: settingsWindow.0, host: settingsWindow.1) { SilkwireTheme.windowNSColor }
                settingsWindow.0.orderOut(nil)
                let panel = FolioPanel(model: model, folders: [read], home: reopened.preferences.projectsHome, homeRefresh: 0,
                                      library: { report }, choose: { _ in }, locateHome: {}, showPermissions: {},
                                      attach: { _ in }, openPage: { _, _ in }, close: {})
                    .frame(width: 540, height: 590).silkwireAppearance()
                let folioWindow = mount(panel, width: 540, height: 590)
                try shots("folio", window: folioWindow.0, host: folioWindow.1) { SilkwireTheme.windowNSColor }
                folioWindow.0.orderOut(nil)

                let moved = fixture.appendingPathComponent("Project drive offline")
                try fm.moveItem(at: homeURL, to: moved)
                model.checkAvailability(library: report)
                try check(reopened.preferences.projectsHome?.available == false && model.absolutePath == fieldURL.path &&
                          model.entries.isEmpty && model.preview == nil, "missing home clears preview and keeps its last known path")
                try check(!fm.fileExists(atPath: homeURL.path) && reopened.activeProject?.connectedFolders == [read], "missing home creates no replacement and revokes nothing")
                let newLocation = try ProjectLocation.choose(moved, environment: environment)
                try reopened.setProjectsHome(newLocation)
                try check(reopened.activeProject?.connectedFolders == [read] && (try? report.entries(in: "")) == nil,
                          "Locate saves the new path without moving the grant")
                try fm.moveItem(at: moved, to: homeURL)
                try reopened.setProjectsHome(.choose(homeURL, environment: environment))
                model.checkAvailability(library: report)
                try check(model.entries.contains(notes), "return of the original folder restores its eligible listing")

                let browser = AriadneBrowser()
                try browser.openProjectPage("Field Study/Report.html", library: report) {
                    guard reopened.savedProject(firstProject)?.connectedFolders.contains(where: { $0.sameReadGrant(as: read) }) == true else {
                        throw nativeFailure("Read grant was revoked")
                    }
                    return report
                }
                try check(browser.folderPage != nil && browser.folder != nil, "Ariadne page opens under the Folio grant")
                var edited = reopened.activeProject!
                edited.folders = []
                try check(reopened.updateProject(edited, reconnect: false), "read grant explicitly revoked")
                model.sync(reopened.activeProject, environment: environment)
                browser.closeInvalidProjectPage()
                try check(model.entries.isEmpty && model.preview == nil && model.grant == nil && browser.folderPage == nil && browser.folder == nil,
                          "revocation clears listing and preview and closes the Ariadne page")
            } else {
                try check(model.grant == nil && model.entries.isEmpty, "Folio creates no grant after Not now")
            }

            var sibling = Project()
            sibling.name = "Studio Journal"; sibling.participants = ["claude"]
            let home = reopened.preferences.projectsHome!
            sibling.destination = try reopened.registerProjectFolder(.create(home: home, name: sibling.name), for: sibling.id)
            try check(reopened.createProject(sibling, conversationTitle: reopened.conversation.title), "created a sibling project with the same room title")
            try wait { reopened.canChangeConversation }
            try check(reopened.projectDestination(for: reopened.conversation.id)?.path == sibling.destination?.path &&
                      reopened.projectDestination(for: firstRoom)?.path == fieldURL.path &&
                      briefings.contains { $0.contains(sibling.destination!.path) }, "project IDs route each room and its agent to its own folder")
            try check(try fm.contentsOfDirectory(atPath: sibling.destination!.path).isEmpty, "new project folder has no template subfolders")
            try rejects("same existing folder cannot be registered twice") {
                _ = try reopened.registerProjectFolder(.existing(.choose(fieldURL, environment: environment)), for: sibling.id)
            }
            try check(reopened.computer?.settings == originalSettings, "registering and creating project folders leaves all computer settings unchanged")

            let legacy = ProjectFolder(name: "Archive", path: legacyURL.path, bookmark: try bookmark(legacyURL))
            let other = try makeFolder(fixture, "Other shared folder")
            let custom = ProjectFolder(name: "All Projects", path: other.path, bookmark: try bookmark(other))
            let managed = try makeFolder(environment.sources, "Managed code copy")
            let internalGrant = ProjectFolder(name: "Managed code copy", path: managed.path, bookmark: try bookmark(managed))
            var legacyProject = Project()
            legacyProject.folders = [custom, internalGrant, legacy]
            let legacyModel = FolioModel()
            legacyModel.sync(legacyProject, environment: environment)
            try check(legacyModel.grant == legacy, "first use finds the real ~/Projects grant despite misleading names")
            try check(FolioModel.folders(in: legacyProject, environment: environment) == [custom, legacy], "internal source copy is omitted from the chooser")
            let restored = FolioModel()
            restored.sync(legacyProject, environment: environment, saved: FolioStart(custom))
            try check(restored.absolutePath == other.path, "valid saved start wins over the legacy default")
            legacyProject.folders = [custom]
            let chooser = FolioModel()
            chooser.sync(legacyProject, environment: environment)
            try check(chooser.grant == nil, "nondefault grants wait for a chooser selection")
            reopened.shutdown()
        }
        print("Projects home acceptance passed")
    }
}
