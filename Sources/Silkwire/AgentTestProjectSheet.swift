import AppKit
import SwiftUI

/// Private agent-test hooks for Create Project and Project Settings (first-project-folder-1,
/// round 2). Never used by ordinary sessions: AgentTestSession only calls this in a private
/// copy with a synthetic library. It presents the real ProjectEditor exactly as the room window
/// does (SwiftUI `.sheet(item:)`, so its Cancel and Create close it the same way), on a private
/// window of MacBook size, sizes the sheet for a given screen height, clicks its own buttons with
/// private mouse events, scrolls its fields, and reports where it drew its parts and what the
/// library holds.
@MainActor enum AgentTestProjectSheet {
    private static var root: URL { WorkspaceEnvironment.current.library.deletingLastPathComponent() }
    private static var driver: ProjectEditorTestDriver?
    private final class Presenter: ObservableObject { @Published var editing: Project? }
    private struct SheetHost: View {
        @ObservedObject var presenter: Presenter
        @ObservedObject var store: ConversationStore
        var body: some View {
            SetupColors.window.frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheet(item: $presenter.editing) { proposal in
                    ProjectEditor(project: proposal, isNew: !store.projects.contains { $0.id == proposal.id }, store: store)
                }
                .silkwireAppearance()
        }
    }
    private static let presenter = Presenter()
    private static var hostWindow: NSWindow?
    private static var sheetWindow: NSWindow? { hostWindow?.attachedSheet }
    private static var drawn: [String: CGRect] = [:]
    private static var eventNumber = 5000

    static func perform(_ request: [String: Any], store: ConversationStore, window: NSWindow?) throws -> [String: Any] {
        guard store.environment.agentTest else { throw nativeFailure("Private tests only") }
        let spin = { (seconds: Double) in RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        switch request["operation"] as? String {
        case "open":
            guard presenter.editing == nil, sheetWindow == nil else { throw nativeFailure("A sheet is already open") }
            ProjectEditor.visibleScreenHeight = (request["screenHeight"] as? Double).map { CGFloat($0) }
            ProjectEditor.testFrames = { key, frame in drawn[key] = frame }
            drawn = [:]
            let fresh = ProjectEditorTestDriver()
            driver = fresh
            ProjectEditor.testDriver = fresh
            let project: Project
            let isNew = request["new"] as? Bool ?? true
            if isNew { project = store.newProjectDraft() }
            else {
                guard let name = request["project"] as? String, let saved = store.projects.first(where: { $0.name == name }) else { throw nativeFailure("No project with that name") }
                project = saved
            }
            if hostWindow == nil {
                // A 13-inch MacBook Air's room window: 1440 × 900 screen, 875 pt below the menu bar.
                let made = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                made.isReleasedWhenClosed = false
                made.title = "Private project sheet"
                made.contentView = NSHostingView(rootView: SheetHost(presenter: presenter, store: store))
                made.orderFront(nil)
                hostWindow = made
            }
            presenter.editing = project
            spin(1.0)
            ProjectEditor.testDriver = nil
            guard fresh.read != nil, sheetWindow != nil else { throw nativeFailure("The sheet did not open") }
            _ = window
        case "theme":
            guard let raw = request["theme"] as? String, ThemeChoice(rawValue: raw) != nil else { throw nativeFailure("Name a theme") }
            SilkwireDefaults.store.set(raw, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            for open in NSApp.windows { AppearanceFollow.shared.paint(open) }
            spin(0.6)
        case "set":
            guard let driver else { throw nativeFailure("No sheet") }
            if let name = request["name"] as? String { driver.setName?(name) }
            if let room = request["room"] as? String { driver.setRoom?(room) }
            let icon = request["icon"] as? String, color = request["color"] as? String, brief = request["brief"] as? String, trusted = request["trusted"] as? Bool
            if icon != nil || color != nil || brief != nil || trusted != nil {
                driver.edit? { draft in
                    if let icon { draft.icon = icon }
                    if let color { draft.color = color }
                    if let brief { draft.brief = brief }
                    if let trusted { draft.trustedStaging = trusted }
                }
            }
            spin(0.3)
        case "folder":
            // Stands in for the person at the macOS picker: the folder must already exist inside
            // this private session (made as New Folder would make it), or nil for Cancel.
            guard let driver else { throw nativeFailure("No sheet") }
            let path = request["path"] as? String
            // One spelling for both (Foundation writes /private/tmp as /tmp when it standardizes).
            if let path { guard ProjectLocation.normalizedPath(path).hasPrefix(ProjectLocation.normalizedPath(root.path) + "/") else { throw nativeFailure("Folders stay inside the private session") } }
            var configured: [String: Any] = [:]
            ProjectLocation.testPick = { panel in
                configured = ["canCreateDirectories": panel.canCreateDirectories, "start": panel.directoryURL?.path ?? "", "message": panel.message ?? ""]
                return path.map { URL(fileURLWithPath: $0, isDirectory: true) }
            }
            defer { ProjectLocation.testPick = nil }
            driver.chooseFolder?()
            spin(0.3)
            return ["panel": configured]
        case "scroll":
            guard let sheet = sheetWindow, let content = sheet.contentView, let fraction = request["fraction"] as? Double else { throw nativeFailure("No sheet, or no fraction") }
            guard let fields = scrollViews(content).max(by: { $0.frame.height < $1.frame.height }), let document = fields.documentView else { throw nativeFailure("The sheet has no scrolling form") }
            let travel = max(0, document.bounds.height - fields.contentSize.height)
            let y = travel * CGFloat(min(max(fraction, 0), 1))
            fields.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? y : travel - y))
            fields.reflectScrolledClipView(fields.contentView)
            spin(0.4)
            return ["offset": Double(fields.contentView.bounds.origin.y), "travel": Double(travel), "documentHeight": Double(document.bounds.height), "viewport": Double(fields.contentSize.height)]
        case "focus":
            guard let sheet = sheetWindow, let content = sheet.contentView else { throw nativeFailure("No sheet") }
            let first = textFields(content).sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }.first
            guard let first, sheet.makeFirstResponder(first) else { throw nativeFailure("The first field would not take the keyboard") }
            spin(0.3)
        case "click":
            // A private left click (this app's own queue only) at the middle of the sheet's own
            // Cancel or Create/Save button, where the sheet reported drawing it.
            guard let sheet = sheetWindow, let content = sheet.contentView, let target = request["target"] as? String,
                  ["cancel", "primary"].contains(target), let frame = drawn[target], let origin = drawn["sheet"] else { throw nativeFailure("No sheet, or that button isn't drawn") }
            let point = NSPoint(x: frame.midX - origin.minX, y: content.bounds.height - (frame.midY - origin.minY))
            for (type, later) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseUp, 0.06)] {
                eventNumber += 1
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime + later,
                                                     windowNumber: sheet.windowNumber, context: nil, eventNumber: eventNumber, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { throw nativeFailure("No event") }
                NSApp.postEvent(event, atStart: false)
            }
            // The click's effect, as the room window sees it: SwiftUI clears the sheet's item at
            // once (dismissed), and AppKit takes the sheet away after its closing animation.
            let started = Date()
            var dismissedAfter: Double?
            while Date().timeIntervalSince(started) < 6, sheetWindow != nil {
                spin(0.1)
                if dismissedAfter == nil, presenter.editing == nil { dismissedAfter = Date().timeIntervalSince(started) }
            }
            if dismissedAfter == nil, presenter.editing == nil { dismissedAfter = Date().timeIntervalSince(started) }
            if sheetWindow == nil { driver = nil }
            return ["clicked": target, "at": [Double(point.x), Double(point.y)], "sheetOpen": sheetWindow != nil,
                    "dismissedAfter": dismissedAfter as Any, "goneAfter": sheetWindow == nil ? Date().timeIntervalSince(started) : -1]
        case "screenshot":
            guard let sheet = sheetWindow, let content = sheet.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { throw nativeFailure("No sheet") }
            content.cacheDisplay(in: content.bounds, to: rep)
            let name = (request["name"] as? String ?? "sheet").filter { $0.isLetter || $0.isNumber || $0 == "-" }
            let file = root.appendingPathComponent("project-sheet-\(name).png")
            guard let data = rep.representation(using: .png, properties: [:]) else { throw nativeFailure("Cannot capture the sheet") }
            try data.write(to: file, options: .atomic)
            return ["screenshot": file.path, "pixels": [rep.pixelsWide, rep.pixelsHigh]]
        case "close":
            presenter.editing = nil
            driver = nil; spin(0.6)
        case "read": break
        default: throw nativeFailure("Unknown project-sheet operation")
        }
        return state(store)
    }

    private static func state(_ store: ConversationStore) -> [String: Any] {
        var result: [String: Any] = ["sheetOpen": sheetWindow != nil]
        if let sheet = sheetWindow {
            result["sheetWindow"] = ["width": Double(sheet.frame.width), "height": Double(sheet.frame.height), "isSheet": sheet.isSheet,
                                     "parentAttached": sheet.sheetParent != nil, "appearance": sheet.effectiveAppearance.name.rawValue]
            if let origin = drawn["sheet"] {
                result["frames"] = drawn.mapValues { [Double($0.minX - origin.minX), Double($0.minY - origin.minY), Double($0.width), Double($0.height)] }
            }
        }
        if let reading = driver?.read?() {
            result["form"] = ["name": reading.name, "room": reading.room, "folder": reading.folder as Any, "enabled": reading.enabled,
                              "reason": reading.reason as Any, "problem": reading.problem as Any, "sharedFolders": reading.sharedFolders, "trustedStaging": reading.trustedStaging]
        }
        result["theme"] = AppearanceFollow.shared.choice.rawValue
        result["rooms"] = store.conversations.count
        result["projectsHome"] = store.preferences.projectsHome?.path as Any
        result["projects"] = store.projects.map { project -> [String: Any] in
            ["id": project.id.uuidString, "name": project.name, "icon": project.icon, "color": project.color,
             "destination": project.destination?.path as Any, "sharedFolders": project.connectedFolders.count,
             "trustedStaging": project.trustedStaging == true, "participants": project.participants, "brief": project.brief as Any,
             "replyOrder": project.replyOrder as Any,
             "rooms": store.conversations.filter { $0.projectID == project.id }.map(\.title)]
        }
        return result
    }

    private static func scrollViews(_ view: NSView) -> [NSScrollView] { view.subviews.flatMap { ($0 as? NSScrollView).map { [$0] } ?? scrollViews($0) } }
    private static func textFields(_ view: NSView) -> [NSTextField] {
        view.subviews.flatMap { sub -> [NSTextField] in (sub as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? textFields(sub) }
    }
}
