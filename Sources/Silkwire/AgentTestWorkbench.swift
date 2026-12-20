import SwiftUI
import AppKit

/// Private agent-test hooks for the Workbench drawer (never used by ordinary sessions).
/// They seed a synthetic board in the private test library, open the drawer, and report
/// where each list row is drawn, which card is open, and which row is highlighted, so a
/// test can click real rows with private-window mouse events.
@MainActor enum AgentTestWorkbench {
    /// Set by the window only in a private agent-test session.
    static weak var library: AlexandriaState?
    /// Each drawn row's frame in the window's SwiftUI (top-left) coordinates, while recording.
    static var recording = false
    static var rowFrames: [String: CGRect] = [:]
    static var hovered: String?
    static var listFrame: CGRect?
    /// The width the open room was given in the last layout.
    static var roomWidth: CGFloat = 0
    static var roomArea: CGFloat = 0
    static var roomColumns = 0
    /// The Workbench panel's drawn width.
    static var panelWidth: CGFloat = 0
    /// Each open drawer's frame (Future, Workbench, Alexandria) in global SwiftUI coordinates.
    static var drawerFrames: [String: CGRect] = [:]
    /// A drawer's resize-grip drag handlers (the ones its DragGesture calls), by drawer name.
    static var resizeDrag: [String: (changed: (CGFloat) -> Void, ended: () -> Void)] = [:]
    static var listFocused = false
    static var events: [String] = []
    /// The panel's close button (X), in the window's top-left-origin space, for a real click.
    static var closeFrame: CGRect?
    /// Parts of the open card drawn now (sections, footer step, stage labels), with their frames.
    static var shown: [String: CGRect] = [:]

    static func perform(_ request: [String: Any], store: ConversationStore, window: NSWindow?) throws -> [String: Any] {
        guard store.environment.agentTest else { throw nativeFailure("Private tests only") }
        recording = true
        let presenter = WorkbenchPresenter.shared
        switch request["operation"] as? String {
        case "seed":
            // Jason's live board shape: four Proposed cards, two High, his drag order on top.
            // "extra" adds plain cards below so the list scrolls.
            guard let projectID = store.conversation.projectID, store.featuresService(project: projectID, room: store.conversation.id) != nil else {
                throw nativeFailure("Open a Staging Project room first")
            }
            if let supplied = request["board"] as? [String: Any] {
                // A copy of a saved board's cards and drag order (read-only source; written only to the private library).
                let data = try JSONSerialization.data(withJSONObject: supplied)
                let source = try JSONDecoder().decode(FeatureBoard.self, from: data)
                let file = FeatureBoardFile(root: store.directory.appendingPathComponent("Features"), projectID: projectID)
                let board = try file.update { board in
                    board.items = source.items.map { var item = $0; item.originRoomID = store.conversation.id; item.discussions = []; return item }
                    board.nextID = source.nextID; board.listOrder = source.listOrder; board.revision += 1
                }
                presenter.refresh(store)
                return ["order": board.drawerGroups.active.map(\.id)]
            }
            let extra = min(max(request["extra"] as? Int ?? 0, 0), 30)
            let file = FeatureBoardFile(root: store.directory.appendingPathComponent("Features"), projectID: projectID)
            func card(_ id: String, _ title: String, _ priority: FeaturePriority) -> FeatureItem {
                FeatureItem(id: id, title: title, description: "Synthetic card for the click test.", acceptanceCriteria: ["The click opens this card"],
                            status: .proposed, owner: "claude", priority: priority, originRoomID: store.conversation.id)
            }
            var items = [card("F000001", "Team Settings & New Session Button", .high),
                         card("F000002", "Real model, effort and speed per teammate", .high),
                         card("F000003", "Message actions: icon toolbar on hover", .normal),
                         card("F000004", "Save says which field was rejected and why", .normal)]
            for index in 0..<extra { items.append(card(String(format: "F%06d", 5 + index), "Synthetic card \(index + 1) for scrolling", .normal)) }
            let board = try file.update { board in
                board.items = items
                board.nextID = items.count + 1
                board.listOrder = ["F000004", "F000002", "F000001", "F000003"] + items.dropFirst(4).map(\.id)
                board.revision += 1
            }
            presenter.refresh(store)
            return ["order": board.drawerGroups.active.map(\.id)]
        case "open":
            guard let library else { throw nativeFailure("Window not mounted") }
            library.setDrawer(.workbench, open: true)
            presenter.refresh(store)
            if let card = request["card"] as? String { presenter.openCard = card.isEmpty ? nil : card }
        case "back":
            presenter.openCard = nil
        case "reorder":
            guard let source = request["source"] as? String, let target = request["target"] as? String,
                  let projectID = store.conversation.projectID, let service = store.featuresService(project: projectID, room: store.conversation.id),
                  let board = presenter.board else { throw nativeFailure("reorder needs source, target and an open board") }
            presenter.board = try service.reorder(source, onto: target, expected: board.revision, roomID: store.conversation.id)
        case "scroll":
            // Private scroll-wheel events over the list, as a trackpad would send them.
            guard let window, let dy = request["dy"] as? Double, let row = rowFrames.values.min(by: { $0.minY < $1.minY }), let content = window.contentView else { throw nativeFailure("Drawer list not mounted") }
            let point = NSPoint(x: row.midX, y: content.isFlipped ? row.midY : content.bounds.height - row.midY)
            let local = content.convert(point, to: nil)
            var left = dy
            while abs(left) > 0.5 {
                let step = max(-40, min(40, left)); left -= step
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-step), wheel2: 0, wheel3: 0) else { throw nativeFailure("No wheel event") }
                // Without a window, AppKit reads the location as a flipped window point.
                let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
                cg.location = CGPoint(x: local.x, y: top - local.y)
                guard let event = NSEvent(cgEvent: cg) else { throw nativeFailure("No wheel event") }
                window.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        case "click", "move":
            // Private events on this app's own queue (never the system's), the way hardware input
            // arrives: the pointer moves onto the point, then (for click) presses and releases there.
            guard let window, let x = request["x"] as? Double, let y = request["y"] as? Double else { throw nativeFailure("click needs x and y") }
            let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
            let local = window.convertPoint(fromScreen: NSPoint(x: x, y: top - y))
            guard let content = window.contentView, content.bounds.contains(content.convert(local, from: nil)) else { throw nativeFailure("The point is outside the private window. No input posted.") }
            window.acceptsMouseMovedEvents = true
            let types: [NSEvent.EventType] = request["operation"] as? String == "move" ? [.mouseMoved] : [.mouseMoved, .leftMouseDown, .leftMouseUp]
            for type in types {
                guard let event = NSEvent.mouseEvent(with: type, location: local, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) else { throw nativeFailure("No event") }
                NSApp.postEvent(event, atStart: false)
                RunLoop.main.run(until: Date().addingTimeInterval(type == .mouseMoved ? 0.15 : 0.06))
            }
        case "hover":
            // A private mouse-moved event at a point (top-left screen coordinates, as clicks use).
            guard let window, let x = request["x"] as? Double, let y = request["y"] as? Double else { throw nativeFailure("hover needs x and y") }
            let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
            let local = window.convertPoint(fromScreen: NSPoint(x: x, y: top - y))
            window.acceptsMouseMovedEvents = true
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: local, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { throw nativeFailure("No event") }
            window.sendEvent(event)
        case "key":
            // Makes this private window the app's key window. The app is never activated and the
            // window stays off every screen.
            guard let window else { throw nativeFailure("Window unavailable") }
            window.makeKey()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            return ["isKey": window.isKeyWindow, "active": NSApp.isActive, "firstResponder": String(describing: window.firstResponder.map { type(of: $0) })]
        case "clearEvents": events = []
        case "state", nil: break
        default: throw nativeFailure("Unknown workbench operation")
        }
        return state(store: store, window: window)
    }

    static func state(store: ConversationStore, window: NSWindow?) -> [String: Any] {
        let presenter = WorkbenchPresenter.shared
        var rows: [String: [Double]] = [:]
        var list: [Double] = []
        if let window, let content = window.contentView {
            let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
            func screen(_ rect: CGRect) -> [Double] {
                let inView = NSRect(x: rect.minX, y: content.isFlipped ? rect.minY : content.bounds.height - rect.maxY, width: rect.width, height: rect.height)
                let screen = window.convertToScreen(content.convert(inView, to: nil))
                return [screen.minX, top - screen.maxY, screen.width, screen.height]
            }
            for (id, rect) in rowFrames { rows[id] = screen(rect) }
            if let listFrame { list = screen(listFrame) }
        }
        let board = presenter.board
        return ["drawerOpen": library?.featuresOpen ?? false, "openCard": presenter.openCard ?? "", "highlighted": presenter.returnFocus ?? "",
                "hovered": hovered ?? "", "order": board?.drawerGroups.active.map(\.id) ?? [], "revision": board?.revision ?? -1,
                "titles": Dictionary(uniqueKeysWithValues: (board?.items ?? []).map { ($0.id, $0.title) }),
                "rows": rows, "list": list, "listFocused": listFocused, "events": events, "isKey": window?.isKeyWindow ?? false,
                "firstResponder": String(describing: window?.firstResponder.map { type(of: $0) }),
                "error": presenter.error ?? ""]
    }
}

extension View {
    /// Records that this part of a Workbench card is drawn, and where, while a test records.
    func agentTestMark(_ name: String) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if AgentTestWorkbench.recording { AgentTestWorkbench.shown[name] = frame }
        }
        .onDisappear { if AgentTestWorkbench.recording { AgentTestWorkbench.shown[name] = nil } }
    }
}
