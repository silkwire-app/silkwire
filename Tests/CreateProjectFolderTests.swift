import AppKit
import Combine
import Foundation
import SwiftUI

/// first-project-folder-1: Create Project with no Projects home must not be a dead end.
/// Disposable library, one connected sample teammate, project setup skipped, no Projects home.
/// The person fills the real sheet; `ProjectLocation.testPick` stands in for them at the macOS
/// picker (the panel itself is configured exactly as the app shows it). Nothing here touches a
/// real library, account or provider, and nothing is created outside this suite's fixture folder.

@MainActor private final class ConnectedSample: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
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

@MainActor private final class NoComputer: ComputerDriving {
    let backendName = "Fixture"
    let lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget() }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("No screen in this fixture.") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        throw nativeFailure("This fixture does not drive the Mac.")
    }
}

@main struct CreateProjectFolderTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        let fm = FileManager.default
        var passed = 0
        func check(_ ok: @autoclosure () throws -> Bool, _ label: String) throws {
            guard try ok() else { throw nativeFailure("FAIL " + label) }
            passed += 1
            print("PASS " + label)
        }
        func spin(_ seconds: Double = 0.2) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func wait(_ label: String, _ ready: () -> Bool) throws {
            let stop = Date().addingTimeInterval(8)
            while !ready(), Date() < stop { spin(0.05) }
            try check(ready(), label)
        }
        let base = SilkwireTemporary.directory.appendingPathComponent("Create-Project-Folder-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let root = URL(fileURLWithPath: ProjectLocation.normalizedPath(base.resolvingSymlinksInPath().path), isDirectory: true)
        let shotsFolder = ProcessInfo.processInfo.environment["SILKWIRE_CREATE_PROJECT_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shotsFolder { try fm.createDirectory(at: shotsFolder, withIntermediateDirectories: true) }

        func mount<V: View>(_ view: V, width: CGFloat = 640, height: CGFloat = 900) -> (NSWindow, NSHostingView<V>) {
            let frame = NSRect(x: -40_000, y: -40_000, width: width, height: height)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: frame.size)
            window.contentView = host; window.orderBack(nil)
            spin(0.3)
            return (window, host)
        }
        func unmount<V: View>(_ mounted: (NSWindow, NSHostingView<V>)) {
            mounted.0.contentView = nil; mounted.0.orderOut(nil); spin()
        }
        let themes: [ThemeChoice] = [.midnight, .parchment, .phosphor]
        func setTheme(_ theme: ThemeChoice, _ window: NSWindow) {
            SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            window.appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua)
            spin(0.45)
        }
        /// An offscreen render of the hosting view (cacheDisplay), not a screen capture.
        func capture(_ name: String, _ host: NSView) throws {
            guard let shotsFolder else { return }
            host.layoutSubtreeIfNeeded(); host.display()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw nativeFailure("No screenshot bitmap") }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw nativeFailure("No screenshot context") }
            var shade: CGColor = NSColor.windowBackgroundColor.cgColor
            host.effectiveAppearance.performAsCurrentDrawingAppearance { shade = SilkwireTheme.windowNSColor.cgColor }
            let bounds = CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height)
            context.setFillColor(shade); context.fill(bounds); context.draw(drawn, in: bounds)
            guard let image = context.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw nativeFailure("No screenshot image")
            }
            try png.write(to: shotsFolder.appendingPathComponent(name + ".png"))
            print("SHOT " + name + ".png")
        }
        func shot<V: View>(_ name: String, _ mounted: (NSWindow, NSHostingView<V>)) throws {
            guard shotsFolder != nil else { return }
            for theme in themes { setTheme(theme, mounted.0); try capture(name + "-" + theme.rawValue, mounted.1) }
        }

        // Disposable library: one connected teammate, setup skipped at Your project, no Projects home.
        let library = root.appendingPathComponent("Library", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        let environment = WorkspaceEnvironment(staging: true, library: library)
        SetupModel.folderOverride = library.appendingPathComponent("Setup")
        AgentBriefing.folderOverride = library.appendingPathComponent("Briefing")
        defer { SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil; ProjectLocation.testPick = nil; ProjectEditor.testDriver = nil }
        let control = ComputerControlCenter(root: library.appendingPathComponent("Computer Control"), driver: NoComputer(), live: false)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in ConnectedSample() },
                                      environment: environment, workspaceSandbox: environment, computer: control, sqlite: true)
        defer { store.shutdown() }
        try check(store.storageError == nil, "disposable SQLite library opens")
        try check(store.addTeammates(["claude"]) && store.renameTeammate("claude", to: "Morgan"), "one sample teammate is added")
        let setup = SetupModel()
        try check(setup.update { $0.dismissed = true; $0.resumeStep = "project"; $0.teammates = ["claude"] }, "project setup was skipped (Finish later at Your project)")
        try check(!setup.state.completed && setup.startedUnfinished, "setup reads as skipped, not finished")
        try check(store.preferences.projectsHome == nil, "no Projects home is configured")
        try wait("the sample teammate is connected") { store.canChangeConversation }
        let computerBefore = store.computer?.settings

        struct Snapshot: Equatable { let projects: [UUID]; let rooms: Int; let grants: Int; let trusted: Int; let home: String? }
        func snapshot() -> Snapshot {
            Snapshot(projects: store.projects.map(\.id), rooms: store.conversations.count,
                     grants: store.projects.reduce(0) { $0 + $1.connectedFolders.count },
                     trusted: store.projects.filter { $0.trustedStaging == true }.count, home: store.preferences.projectsHome?.path)
        }

        // The picker the sheet opens, as configured for the person.
        var panels: [NSOpenPanel] = []
        var nextPick: (() throws -> URL?) = { nil }
        ProjectLocation.testPick = { panel in
            panels.append(panel)
            return (try? nextPick()) ?? nil
        }

        func openSheet(_ project: Project? = nil, width: CGFloat = 640, height: CGFloat = 900) throws -> (driver: ProjectEditorTestDriver, mounted: (NSWindow, NSHostingView<ProjectEditor>)) {
            let driver = ProjectEditorTestDriver()
            ProjectEditor.testDriver = driver
            let mounted = mount(ProjectEditor(project: project ?? store.newProjectDraft(), isNew: project == nil, store: store), width: width, height: height)
            ProjectEditor.testDriver = nil
            try wait("Create Project sheet is on screen with its driver") { driver.read != nil }
            return (driver, mounted)
        }
        func reading(_ driver: ProjectEditorTestDriver) -> ProjectEditorTestDriver.Reading { driver.read!() }

        // 1. Reproduce: names entered, no Projects home, no folder yet. Create is off and says why.
        let start = snapshot()
        var sheet = try openSheet()
        try check(reading(sheet.driver).enabled == false && reading(sheet.driver).reason == "Name the first room.", "a fresh sheet (default name New Project) says what's missing first · \(reading(sheet.driver))")
        sheet.driver.setName?("Lighthouse Survey"); sheet.driver.setRoom?("Planning"); spin()
        var now = reading(sheet.driver)
        try check(now.name == "Lighthouse Survey" && now.room == "Planning", "project and first-room names are entered")
        try check(!now.enabled && now.reason == "Choose where to save finished files.", "with no folder, Create Project is disabled and says why beside the button · \(now.reason ?? "nil")")
        try check(now.sharedFolders == 0 && !now.trustedStaging, "no shared folder and no private workspaces are switched on for the person")
        try shot("1-blocked-no-folder", sheet.mounted)

        // 2. The picker: New Folder is on, and it opens in Documents (no Projects home to start in).
        nextPick = { nil }
        sheet.driver.chooseFolder?(); spin()
        let panel = panels.last
        try check(panel?.canCreateDirectories == true, "the macOS picker has New Folder enabled")
        try check(panel?.canChooseDirectories == true && panel?.canChooseFiles == false && panel?.allowsMultipleSelection == false, "the picker chooses exactly one folder")
        try check(panel?.directoryURL?.lastPathComponent == "Documents", "with no Projects home the picker opens in Documents")
        try check(panel?.message.contains("New Folder") == true, "the picker tells the person they can make a folder there")
        now = reading(sheet.driver)
        try check(now.name == "Lighthouse Survey" && now.room == "Planning" && now.folder == nil && now.problem == nil, "canceling the picker keeps the form entries")
        try check(snapshot() == start, "canceling the picker creates nothing")

        // 3. Too broad: the home folder and all of Documents are refused, the form is kept.
        for broad in [fm.homeDirectoryForCurrentUser, fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)] {
            nextPick = { broad }
            sheet.driver.chooseFolder?(); spin()
            now = reading(sheet.driver)
            try check(now.folder == nil && !now.enabled && now.problem != nil && now.name == "Lighthouse Survey" && now.room == "Planning",
                      "\(broad.lastPathComponent) is refused as the project folder · \(now.problem ?? "")")
        }

        // 4. New folder made in the picker (as New Folder does), then Create.
        let picked = root.appendingPathComponent("Picked", isDirectory: true)
        try fm.createDirectory(at: picked, withIntermediateDirectories: true)
        let made = picked.appendingPathComponent("Lighthouse Survey", isDirectory: true)
        nextPick = { try fm.createDirectory(at: made, withIntermediateDirectories: false); return made }
        sheet.driver.chooseFolder?(); spin()
        now = reading(sheet.driver)
        try check(now.folder == made.path && now.enabled && now.reason == nil && now.problem == nil, "a folder made with New Folder is chosen and Create Project is enabled")
        try check(snapshot() == start, "choosing the folder registers nothing until Create")
        nextPick = { nil }
        sheet.driver.chooseFolder?(); spin()
        try check(reading(sheet.driver).folder == made.path && reading(sheet.driver).name == "Lighthouse Survey", "canceling the picker again keeps the chosen folder and names")
        try shot("2-ready-new-folder", sheet.mounted)
        sheet.driver.submit?()
        try wait("the new project is created and connected") { store.canChangeConversation && store.projects.count == start.projects.count + 1 }
        var created = store.projects.first { !start.projects.contains($0.id) }
        try check(created?.name == "Lighthouse Survey" && created?.destination?.path == made.path, "exactly one project, registered at the new folder")
        try check(store.conversations.filter { $0.projectID == created?.id }.map(\.title) == ["Planning"] && store.conversation.projectID == created?.id,
                  "exactly one first room, named Planning, in the new project")
        try check(store.conversations.count == start.rooms + 1, "no other room was created")
        try check(created?.connectedFolders.isEmpty == true && created?.trustedStaging != true && snapshot().grants == start.grants,
                  "no folder access was granted and private workspaces stay off")
        try check(store.preferences.projectsHome == nil, "no Projects home was set behind the person's back")
        try check(store.projectDestination(for: store.conversation.id)?.path == made.path, "the first room delivers to the intended folder")
        try check(try fm.contentsOfDirectory(atPath: made.path).isEmpty, "the new folder is left empty")
        sheet.driver.submit?(); spin()
        try check(store.projects.count == start.projects.count + 1 && store.conversations.count == start.rooms + 1, "a second click creates nothing more")
        unmount(sheet.mounted)
        let afterFirst = snapshot()
        let settings = mount(ProjectEditor(project: created!, isNew: false, store: store))
        try shot("3-created-new-folder-project-settings", settings)
        unmount(settings)

        // 5. Canceling the form: a folder made in the picker stays, and nothing is created.
        sheet = try openSheet()
        sheet.driver.setName?("Abandoned"); sheet.driver.setRoom?("Kickoff")
        let leftover = picked.appendingPathComponent("Made then canceled", isDirectory: true)
        nextPick = { try fm.createDirectory(at: leftover, withIntermediateDirectories: false); return leftover }
        sheet.driver.chooseFolder?(); spin()
        try check(reading(sheet.driver).folder == leftover.path && reading(sheet.driver).enabled, "a second sheet is ready to create")
        unmount(sheet.mounted)   // Cancel only dismisses the sheet.
        try check(snapshot() == afterFirst, "canceling the form creates no project, room or access grant")
        var isFolder: ObjCBool = false
        try check(fm.fileExists(atPath: leftover.path, isDirectory: &isFolder) && isFolder.boolValue, "the folder the person made in the picker is not deleted")

        // 6. An existing folder, with its files, registered in place.
        let existing = root.appendingPathComponent("Existing/Harbor Map", isDirectory: true)
        try fm.createDirectory(at: existing, withIntermediateDirectories: true)
        let notes = Data("Tide tables for Friday.\n".utf8)
        try notes.write(to: existing.appendingPathComponent("Notes.txt"))
        sheet = try openSheet()
        sheet.driver.setName?("Harbor Map"); sheet.driver.setRoom?("Charts"); spin()
        nextPick = { made }
        sheet.driver.chooseFolder?(); spin()
        now = reading(sheet.driver)
        try check(now.folder == nil && !now.enabled && now.problem == "This folder is already registered to a project.", "a folder already used by a project is refused when picked")
        nextPick = { existing }
        sheet.driver.chooseFolder?(); spin()
        now = reading(sheet.driver)
        try check(now.folder == existing.path && now.enabled && now.problem == nil, "an existing folder is chosen and the refusal clears")
        sheet.driver.edit? { $0.icon = "planet"; $0.color = "peach" }; spin()
        try shot("4-ready-existing-folder", sheet.mounted)
        sheet.driver.submit?()
        try wait("the second project is created and connected") { store.canChangeConversation && store.projects.count == afterFirst.projects.count + 1 }
        created = store.projects.first { !afterFirst.projects.contains($0.id) }
        try check(created?.name == "Harbor Map" && created?.destination?.path == existing.path, "exactly one project, registered at the existing folder")
        try check(created?.icon == "planet" && created?.color == "peach", "the chosen icon and color are saved with it")
        try check(store.conversations.filter { $0.projectID == created?.id }.map(\.title) == ["Charts"] && store.conversations.count == afterFirst.rooms + 1,
                  "exactly one first room, named Charts")
        try check(created?.connectedFolders.isEmpty == true && created?.trustedStaging != true && snapshot().grants == start.grants && store.preferences.projectsHome == nil,
                  "no folder access, private workspaces or Projects home")
        try check(try fm.contentsOfDirectory(atPath: existing.path) == ["Notes.txt"] && (try Data(contentsOf: existing.appendingPathComponent("Notes.txt"))) == notes,
                  "the existing folder's files are unchanged")
        unmount(sheet.mounted)
        try check(store.computer?.settings == computerBefore, "computer-control settings are unchanged")

        // 7. Every other way Create is held says why (the button never just sits there).
        sheet = try openSheet()
        sheet.driver.setName?("Third"); spin()
        try check(reading(sheet.driver).reason == "Name the first room.", "a missing room name is named beside the button")
        sheet.driver.setRoom?("   "); spin()
        try check(reading(sheet.driver).reason == "Name the first room.", "a blank room name is not a name")
        unmount(sheet.mounted)
        try check(snapshot().projects.count == afterFirst.projects.count + 1, "closing the last sheet created nothing")

        // 8. MacBook height, offscreen renders: a 13-inch MacBook Air (1440 × 900) leaves 875 points
        // below the menu bar, so the sheet is 775 tall. In every theme, the fields scroll and
        // Cancel, Create Project and the reason it's off stay in view.
        func scrollViews(_ view: NSView) -> [NSScrollView] { view.subviews.flatMap { ($0 as? NSScrollView).map { [$0] } ?? scrollViews($0) } }
        var drawn: [String: CGRect] = [:]
        ProjectEditor.testFrames = { key, frame in drawn[key] = frame }
        ProjectEditor.visibleScreenHeight = 875
        let macHeight: CGFloat = 775
        sheet = try openSheet(width: 610, height: macHeight)
        sheet.driver.setName?("Tide Log"); sheet.driver.setRoom?("Soundings"); spin()
        try check(reading(sheet.driver).reason == "Choose where to save finished files." && !reading(sheet.driver).enabled, "MacBook sheet: Create is off for want of a folder")
        let window = sheet.mounted.0, host = sheet.mounted.1
        guard let fields = scrollViews(host).max(by: { $0.frame.height < $1.frame.height }), let document = fields.documentView else { throw nativeFailure("FAIL the form has a scroll view") }
        try check(abs(host.fittingSize.height - macHeight) < 1, "the sheet is MacBook height · \(Int(host.fittingSize.height)) pt")
        try check(document.bounds.height > fields.contentSize.height + 200, "at MacBook height the fields are taller than their view, so they scroll · \(Int(document.bounds.height)) in \(Int(fields.contentSize.height))")
        func footerInView(_ label: String) throws -> [CGRect] {
            guard let form = drawn["fields"] else { throw nativeFailure("FAIL \(label): the form reported no frame") }
            guard let sheetBounds = drawn["sheet"] else { throw nativeFailure("FAIL \(label): the sheet reported no frame") }
            try check(abs(sheetBounds.height - macHeight) < 0.5, "\(label): the sheet is \(Int(macHeight)) pt tall")
            var frames: [CGRect] = []
            for (key, name) in [("cancel", "Cancel"), ("primary", "Create Project"), ("reason", "the reason Create is off")] {
                guard let frame = drawn[key] else { throw nativeFailure("FAIL \(label): \(name) reported no frame") }
                try check(sheetBounds.contains(frame) && frame.minY >= form.maxY - 0.5 && frame.width > 0,
                          "\(label): \(name) is in view, below the scrolling fields · \(Int(frame.minX - sheetBounds.minX)),\(Int(frame.minY - sheetBounds.minY)) \(Int(frame.width))×\(Int(frame.height)) in \(Int(sheetBounds.width))×\(Int(sheetBounds.height))")
                frames.append(frame)
            }
            return frames
        }
        func scrollFields(to fraction: CGFloat) {
            let travel = max(0, document.bounds.height - fields.contentSize.height)
            let y = travel * fraction
            fields.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? y : travel - y))
            fields.reflectScrolledClipView(fields.contentView); spin(0.3)
        }
        for theme in themes {
            setTheme(theme, window)
            scrollFields(to: 0)
            let top = try footerInView("\(theme.title), fields at the top")
            try check((drawn["name"].map { $0.minY >= drawn["fields"]!.minY }) == true, "\(theme.title): the top field is in view before scrolling")
            try capture("5-macbook-\(theme.rawValue)-top", host)
            let before = fields.contentView.bounds.origin
            scrollFields(to: 1)
            try check(fields.contentView.bounds.origin != before, "\(theme.title): the fields scrolled")
            try check((drawn["name"].map { $0.maxY <= drawn["fields"]!.minY }) == true, "\(theme.title): the top field has scrolled out of view")
            let bottom = try footerInView("\(theme.title), fields at the bottom")
            try check(top == bottom, "\(theme.title): the footer didn't move while the fields scrolled")
            try capture("5-macbook-\(theme.rawValue)-bottom", host)
        }
        // The theme's focus ring on the field being typed in (Phosphor adds its glow).
        func textFields(_ view: NSView) -> [NSTextField] { view.subviews.flatMap { sub -> [NSTextField] in (sub as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? textFields(sub) } }
        scrollFields(to: 0)
        let nameBox = textFields(host).first { $0.stringValue == "Tide Log" }
        try check(nameBox != nil && window.makeFirstResponder(nameBox), "the project-name field takes the keyboard")
        for theme in themes { setTheme(theme, window); try capture("7-focus-\(theme.rawValue)", host) }
        _ = window.makeFirstResponder(nil)
        unmount(sheet.mounted)

        // 9. Project Settings: edit then Cancel changes nothing; a rename alone saves, keeps
        // everything else and survives reopening the sheet and the library.
        guard let harbor = store.projects.first(where: { $0.name == "Harbor Map" }) else { throw nativeFailure("FAIL Harbor Map project exists") }
        let saved = harbor
        let roomsBefore = store.conversations.count
        var settings2 = try openSheet(saved, width: 610, height: macHeight)
        try check(reading(settings2.driver).enabled && reading(settings2.driver).reason == nil && reading(settings2.driver).room.isEmpty,
                  "Project Settings is ready to save with no first-room name")
        try check(reading(settings2.driver).folder == existing.path, "Project Settings shows where finished files are saved")
        for theme in themes { setTheme(theme, settings2.mounted.0); try capture("6-settings-\(theme.rawValue)", settings2.mounted.1) }
        settings2.driver.edit? { $0.name = "Changed then canceled"; $0.icon = "rocket"; $0.color = "mint"; $0.brief = "A draft brief"; $0.trustedStaging = true; $0.replyOrder = "random" }
        spin()
        try check(settings2.driver.project?().icon == "rocket", "the sheet holds the unsaved edits")
        settings2.driver.cancel?()   // the Cancel button's own action: dismiss, nothing saved
        spin()
        try check(store.projects.first { $0.id == saved.id } == saved && store.conversations.count == roomsBefore, "edit then Cancel changes nothing")
        unmount(settings2.mounted)

        settings2 = try openSheet(saved, width: 610, height: macHeight)
        try check(reading(settings2.driver).name == "Harbor Map", "a reopened sheet shows the saved name, not the canceled one")
        settings2.driver.setName?("Harbor Map, North"); spin()
        try check(reading(settings2.driver).enabled, "a rename alone can be saved")
        settings2.driver.submit?()   // the Save button's own action (only when the button is on)
        try wait("the rename is saved") { store.projects.first { $0.id == saved.id }?.name == "Harbor Map, North" }
        let renamed = store.projects.first { $0.id == saved.id }
        try check(renamed?.destination == saved.destination && renamed?.connectedFolders == saved.connectedFolders, "the rename keeps the folder and shared folders")
        try check(renamed?.trustedStaging == saved.trustedStaging && renamed?.participants == saved.participants, "the rename keeps permissions and the team")
        try check(renamed?.icon == "planet" && renamed?.color == "peach", "the rename keeps the chosen icon and color")
        func fieldsChanged(_ a: Project?, _ b: Project?) -> [String] {
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            guard let a, let b, let left = try? JSONSerialization.jsonObject(with: encoder.encode(a)) as? [String: Any],
                  let right = try? JSONSerialization.jsonObject(with: encoder.encode(b)) as? [String: Any] else { return ["unreadable"] }
            // Beta 14's updateProject turns no access-verification list into an empty one on any
            // save (ConversationStore.updateProject). Both mean nothing was verified; compare them as one.
            func value(_ side: [String: Any], _ key: String) -> String? {
                if key == "accessVerifications", (side[key] as? [String: Any])?.isEmpty ?? true { return nil }
                return side[key].map { "\($0)" }
            }
            return Set(left.keys).union(right.keys).sorted().filter { value(left, $0) != value(right, $0) }
        }
        try check(fieldsChanged(saved, renamed) == ["name"], "nothing but the name changed · \(fieldsChanged(saved, renamed))")
        try check(store.conversations.count == roomsBefore, "saving settings creates no room")
        unmount(settings2.mounted)
        settings2 = try openSheet(store.projects.first { $0.id == saved.id }!, width: 610, height: macHeight)
        try check(reading(settings2.driver).name == "Harbor Map, North" && reading(settings2.driver).folder == existing.path, "reopened Project Settings shows the new name and the same folder")
        unmount(settings2.mounted)
        ProjectEditor.visibleScreenHeight = nil; ProjectEditor.testFrames = nil

        // The saved library, reopened from a copy (the live one stays locked by this store).
        let reopenedLibrary = root.appendingPathComponent("Reopened Library", isDirectory: true)
        try fm.copyItem(at: library, to: reopenedLibrary)
        try? fm.removeItem(at: reopenedLibrary.appendingPathComponent(".conversation.lock"))
        let reopenedEnvironment = WorkspaceEnvironment(staging: true, library: reopenedLibrary)
        let reopenedControl = ComputerControlCenter(root: reopenedLibrary.appendingPathComponent("Computer Control"), driver: NoComputer(), live: false)
        let reopened = ConversationStore(directory: reopenedLibrary, transportFactory: { _, _ in ConnectedSample() },
                                         environment: reopenedEnvironment, workspaceSandbox: reopenedEnvironment, computer: reopenedControl, sqlite: true)
        try check(reopened.storageError == nil, "the saved library reopens · \(reopened.storageError ?? "")")
        try check(fieldsChanged(saved, reopened.projects.first { $0.id == saved.id }) == ["name"], "after reopening the library, only the name changed · \(fieldsChanged(saved, reopened.projects.first { $0.id == saved.id }))")
        reopened.shutdown()
        print("Create Project folder acceptance passed · \(passed) checks")
    }
}
