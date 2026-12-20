import AppKit
import CoreGraphics

/// picture-viewer-1: the private agent-test driver for the picture viewer. Only a private
/// agent-test copy (its own synthetic library) reaches it. Pointer and key input is posted to
/// this app's own event queue as real events for the viewer's window; scroll events are made
/// the way a trackpad, a Magic Mouse or a wheel makes them and sent through that window, so
/// AppKit's own hit-testing picks the view that gets them. Nothing leaves this process.
@MainActor enum AgentTestPictureDriver {
    static func perform(_ request: [String: Any], store: ConversationStore, window: NSWindow?) throws -> [String: Any] {
        guard store.environment.agentTest else { throw nativeFailure("Private tests only") }
        switch request["action"] as? String {
        case "pictureSeed": return try seed(request, store: store)
        case "pictureOpen": return try open(request, window: window)
        default: return try viewer(request, window: window)
        }
    }

    private static var root: URL { WorkspaceEnvironment.current.library.deletingLastPathComponent() }

    /// A message with one picture from a file in this session's own folder, stored in the
    /// library's Media as any new picture is.
    private static func seed(_ request: [String: Any], store: ConversationStore) throws -> [String: Any] {
        guard let path = request["path"] as? String, let name = request["name"] as? String else { throw nativeFailure("pictureSeed needs path and name") }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard url.path.hasPrefix(root.standardizedFileURL.path + "/") else { throw nativeFailure("The picture must be in this private session's folder") }
        let data = try Data(contentsOf: url)
        guard data.count <= 8 * 1024 * 1024, !data.isEmpty else { throw nativeFailure("Picture too large or empty") }
        let inspection = request["kind"] as? String == "inspection"
        let attachment = Attachment(name: name, mimeType: request["mimeType"] as? String ?? "image/png", data: data)
        let message = Message(author: inspection ? "Web inspection" : (request["author"] as? String ?? "Claude"),
                              text: request["text"] as? String ?? "Here is the picture.", state: "completed", attachments: [attachment])
        store.updateConversation(store.conversation.id) { $0.messages.append(message) }
        store.storeNewPictures([attachment])
        store.saveSoon()
        return ["message": message.id.uuidString, "attachment": attachment.id.uuidString]
    }

    /// Opens a picture in the room: a pointer click at a point of the room window (top-left
    /// points), or `direct`: the thumbnail is asked to open itself, as its own tap does. (An
    /// offscreen copy is never the active app, and AppKit swallows that first click.)
    private static func open(_ request: [String: Any], window: NSWindow?) throws -> [String: Any] {
        guard let window, let name = request["name"] as? String else { throw nativeFailure("pictureOpen needs a name and the room window") }
        if request["direct"] as? Bool == true {
            AgentTestPicture.openRequests.send(name)
            return ["opened": name, "how": "direct request to the thumbnail"]
        }
        let point: NSPoint
        if let given = request["point"] as? [Double], given.count == 2, let content = window.contentView {
            point = NSPoint(x: given[0], y: content.bounds.height - given[1])
        } else { throw nativeFailure("Name a point to click, or ask for direct: true") }
        click(at: point, in: window, count: 1)
        return ["clicked": name, "how": "pointer click", "pointInWindow": [Double(point.x), Double(point.y)]]
    }

    private static func viewer(_ request: [String: Any], window: NSWindow?) throws -> [String: Any] {
        let op = request["op"] as? String ?? "state"
        if op == "state" { return state(window) }
        if op == "hit", let window, let point = request["point"] as? [Double], point.count == 2, let content = window.contentView {
            // What is under a point of the room window (top-left points), deepest first.
            let local = NSPoint(x: point[0], y: content.bounds.height - point[1])
            var chain: [String] = [], view = content.hitTest(local)
            while let current = view, chain.count < 40 { chain.append(String(describing: type(of: current)) + " " + NSStringFromRect(current.convert(current.bounds, to: nil))); view = current.superview }
            return ["chain": chain, "windows": NSApp.windows.map { [$0.title, String(describing: type(of: $0)), NSStringFromRect($0.frame), $0.isVisible ? "visible" : "hidden"] }]
        }
        guard let canvas = AgentTestPicture.canvas, let sheet = canvas.window, sheet.isVisible else { throw nativeFailure("No picture is open") }
        /// A point of the picture area from fractions of its width and height (top left 0,0).
        func at(_ key: String) -> NSPoint {
            let value = request[key] as? [Double] ?? [0.5, 0.5]
            return NSPoint(x: canvas.bounds.width * value[0], y: canvas.bounds.height * value[1])
        }
        func inWindow(_ point: NSPoint) -> NSPoint { canvas.convert(point, to: nil) }
        switch op {
        case "scroll":
            let before = AgentTestPicture.handled.values.reduce(0, +)
            let event = try scrollEvent(request, at: inWindow(at("at")))
            sheet.sendEvent(event)
            var route = "window"
            if AgentTestPicture.handled.values.reduce(0, +) == before { canvas.scrollWheel(with: event); route = "direct" }
            return ["route": route, "precise": event.hasPreciseScrollingDeltas, "phase": Int(event.phase.rawValue), "momentumPhase": Int(event.momentumPhase.rawValue),
                    "scrollingDelta": [Double(event.scrollingDeltaX), Double(event.scrollingDeltaY)], "state": state(window)]
        case "drag":
            let from = inWindow(at("from")), to = inWindow(at("to"))
            post(.leftMouseDown, at: from, in: sheet, count: 1)
            for step in 1...8 {
                let t = CGFloat(step) / 8
                post(.leftMouseDragged, at: NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), in: sheet, count: 1)
            }
            post(.leftMouseUp, at: to, in: sheet, count: 1)
        case "doubleClick": click(at: inWindow(at("at")), in: sheet, count: 2)
        case "pinch":
            guard let amount = request["magnification"] as? Double, amount.isFinite else { throw nativeFailure("pinch needs a magnification") }
            canvas.pinch(CGFloat(amount), at: at("at"))
            return state(window)
        case "key":
            let characters = request["characters"] as? String ?? ""
            let code = request["keyCode"] as? Int ?? 0
            let flags: NSEvent.ModifierFlags = request["command"] as? Bool == true ? .command : []
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                                               context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)) else { throw nativeFailure("Key event unavailable") }
            NSApp.postEvent(event, atStart: false)
        case "press":
            guard let label = request["label"] as? String, let point = probe("control:" + label, in: sheet) else { throw nativeFailure("No control with that label in the viewer") }
            click(at: point, in: sheet, count: 1)
        case "button":
            // The fallback: the button's own action, when a pointer click was swallowed.
            guard let label = request["label"] as? String, let action = AgentTestPicture.buttons[label] else { throw nativeFailure("No viewer button with that label") }
            action()
            return ["ran": label, "how": "the button's own action"]
        case "screenshot":
            guard let content = sheet.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { throw nativeFailure("Viewer unavailable") }
            content.cacheDisplay(in: content.bounds, to: rep)
            let name = (request["name"] as? String ?? "viewer").filter { $0.isLetter || $0.isNumber || $0 == "-" }
            let file = root.appendingPathComponent("picture-\(name).png")
            guard let data = rep.representation(using: .png, properties: [:]) else { throw nativeFailure("Cannot capture the viewer") }
            try data.write(to: file, options: .atomic)
            return ["screenshot": file.path]
        default: throw nativeFailure("Unknown picture operation")
        }
        return [:]
    }

    /// A scroll event as each device makes one. "wheel": line deltas, no phase. "trackpad" and
    /// "magicMouse": continuous point deltas with a gesture phase (both send these; a Magic Mouse
    /// swipe is a scroll event, not a gesture), and "momentum" for the glide after a flick.
    private static func scrollEvent(_ request: [String: Any], at point: NSPoint) throws -> NSEvent {
        let device = request["device"] as? String ?? "magicMouse"
        let dx = request["dx"] as? Double ?? 0, dy = request["dy"] as? Double ?? 0
        let wheel = device == "wheel"
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: wheel ? .line : .pixel, wheelCount: 2, wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) else { throw nativeFailure("Scroll event unavailable") }
        if !wheel {
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            let phases: [String: Int64] = ["mayBegin": 128, "began": 1, "changed": 2, "ended": 4]
            let phase = request["phase"] as? String ?? "began"
            if phase == "momentum" { cg.setIntegerValueField(CGEventField(rawValue: 123)!, value: 2) }
            else { cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: phases[phase] ?? 1) }
        }
        if request["command"] as? Bool == true { cg.flags = .maskCommand }
        // A made event has no window: AppKit reads its location as a flipped screen point, so
        // this puts locationInWindow at `point` in the viewer's window.
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        cg.location = CGPoint(x: point.x, y: top - point.y)
        guard let event = NSEvent(cgEvent: cg) else { throw nativeFailure("Scroll event unavailable") }
        return event
    }

    private static func post(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow, count: Int, later: TimeInterval = 0) {
        eventNumber += 1
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime + later, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: eventNumber, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1) else { return }
        NSApp.postEvent(event, atStart: false)
    }
    private static var eventNumber = 1000
    private static func click(at point: NSPoint, in window: NSWindow, count: Int) {
        for index in 1...count {
            post(.leftMouseDown, at: point, in: window, count: index)
            post(.leftMouseUp, at: point, in: window, count: index, later: 0.05)
        }
    }

    /// The middle of a probed thing, in its window's coordinates, when it is drawn in `window`
    /// and not clipped away.
    private static func probe(_ name: String, in window: NSWindow) -> NSPoint? {
        guard let view = AgentTestPicture.probes.object(forKey: name as NSString), view.window === window else { return nil }
        let visible = view.visibleRect
        guard visible.width > 2, visible.height > 2 else { return nil }
        return view.convert(NSPoint(x: visible.midX, y: visible.midY), to: nil)
    }

    /// Every probe: whether it is in `window`, its frame there and the part not clipped away.
    private static func probeReport(_ window: NSWindow?) -> [String: Any] {
        var report: [String: Any] = ["probing": AgentTestPicture.probing]
        for case let key as NSString in AgentTestPicture.probes.keyEnumerator() {
            guard let view = AgentTestPicture.probes.object(forKey: key) else { continue }
            let frame = view.window == nil ? .zero : view.convert(view.bounds, to: nil), visible = view.visibleRect
            report[key as String] = ["inWindow": view.window === window, "hasWindow": view.window != nil, "frame": [frame.minX, frame.minY, frame.width, frame.height].map(Double.init),
                                     "visible": [visible.minX, visible.minY, visible.width, visible.height].map(Double.init), "hidden": view.isHiddenOrHasHiddenAncestor]
        }
        return report
    }
    private static func state(_ window: NSWindow?) -> [String: Any] {
        var result: [String: Any] = ["handled": AgentTestPicture.handled, "copiesOpened": AgentTestPicture.opened,
                                     "copiesFolder": PictureCopies.folder().path]
        let canvas = AgentTestPicture.canvas
        let sheet = canvas?.window
        result["open"] = sheet?.isVisible == true && window?.attachedSheet === sheet
        result["sheetAttached"] = window?.attachedSheet != nil
        if let canvas { result["canvasSize"] = [Double(canvas.bounds.width), Double(canvas.bounds.height)]; result["firstResponderIsPicture"] = sheet?.firstResponder === canvas }
        if let viewport = AgentTestPicture.model?.viewport {
            let rect = viewport.imageRect, shown = viewport.shownPixels
            result["viewport"] = ["pixels": [Double(viewport.pixels.width), Double(viewport.pixels.height)], "recordedScale": viewport.recordedScale.map(Double.init) ?? NSNull(),
                                  "zoom": Double(viewport.zoom), "percent": viewport.percent, "fitting": viewport.fitting, "shown": viewport.shown.map(\.rawValue),
                                  "sizes": viewport.sizes.map(\.rawValue), "center": [Double(viewport.center.x), Double(viewport.center.y)],
                                  "imageRect": [rect.minX, rect.minY, rect.width, rect.height].map(Double.init),
                                  "shownPixels": [shown.minX, shown.minY, shown.width, shown.height].map(Double.init),
                                  "canPan": [viewport.canPanX, viewport.canPanY], "screenPoints": viewport.screenPoints.map { [Double($0.width), Double($0.height)] } ?? NSNull()]
        }
        result["probes"] = probeReport(window)
        result["editors"] = AgentTestPicture.model == nil ? [] : PictureApps.editors(for: "image/png").map(\.name)
        return result
    }
}
