#if SILKWIRE_UPDATER_TEST
import AppKit
import CryptoKit
import Foundation

/// Disposable updater rehearsal builds only (never compiled into Staging or Beta). A test drives
/// the real app through request files in its marked fixture folder: it seeds work, reports what the
/// app holds, starts a real update check, and presses buttons in the app's own windows (Sparkle's
/// included) exactly as a click would, with `performClick`. Requests name this build's number, so
/// a request meant for A is never handled by B.
///
///   Request-<build>-<id>.json  {"action": "...", ...}   →   Result-<build>-<id>.json
@MainActor enum RehearsalControl {
    private static var started = false
    private static var root: URL? { StagingInstaller.testInstallContext?.applications.deletingLastPathComponent() }
    private static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?" }

    static func start(_ store: ConversationStore) {
        guard !started, let root else { return }
        started = true
        // The first look at the library, before anything is asked: what this build opened.
        write(root.appendingPathComponent("Opened-\(build)-\(Int(Date().timeIntervalSince1970 * 1000)).json"), report(store, [:]))
        Task { @MainActor in
            while !Task.isCancelled {
                for request in requests(root) { await handle(request, store: store, root: root) }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private static func requests(_ root: URL) -> [URL] {
        let prefix = "Request-\(build)-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }.sorted().map { root.appendingPathComponent($0) }
    }

    private static func handle(_ request: URL, store: ConversationStore, root: URL) async {
        guard let data = try? Data(contentsOf: request), (try? FileManager.default.removeItem(at: request)) != nil,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let action = body["action"] as? String else { return }
        let id = String(request.lastPathComponent.dropFirst("Request-\(build)-".count).dropLast(5))
        var result: [String: Any] = ["action": action, "build": build]
        switch action {
        case "report":
            result = report(store, body)
        case "seed":
            result["ok"] = await seed(store, body, into: &result)
        case "check-update":
            #if SILKWIRE_SPARKLE
            SparkleUpdate.shared.check(store)
            result["ok"] = true
            #else
            result["ok"] = false
            #endif
        case "check-update-background":
            #if SILKWIRE_SPARKLE
            SparkleUpdate.shared.checkInBackground(store)
            result["ok"] = true
            #else
            result["ok"] = false
            #endif
        case "click":
            let title = body["title"] as? String ?? ""
            let found = buttons().first { $0.title == title && $0.isEnabled }
            result["visible"] = buttons().map { $0.title + ($0.isEnabled ? "" : " (off)") }
            result["windows"] = NSApp.windows.filter(\.isVisible).map(\.title)
            result["text"] = texts()
            if let found { found.performClick(nil); result["ok"] = true } else { result["ok"] = false }
        case "look":
            result["visible"] = buttons().map { $0.title + ($0.isEnabled ? "" : " (off)") }
            result["windows"] = NSApp.windows.filter(\.isVisible).map(\.title)
            result["text"] = texts()
            result["status"] = store.status
            result["lastAlert"] = UpdaterRehearsalJobs.lastAlert
            result["windowDetail"] = windowDetail()
            result["modal"] = NSApp.modalWindow.map { String(describing: type(of: $0)) + " " + $0.title } ?? ""
        case "theme":
            // Light (parchment) or dark (midnight), as Settings › Appearance saves it.
            let theme = ThemeChoice(rawValue: body["theme"] as? String ?? "") ?? .midnight
            SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
            // As the Appearance picker does: repaint every window from the saved choice.
            AppearanceFollow.shared.applySaved()
            try? await Task.sleep(for: .seconds(1))
            result["ok"] = true
        case "settings":
            // The real Settings window, opened the way the app opens it, on the page asked for.
            store.connectionsPresented = true
            try? await Task.sleep(for: .milliseconds(800))
            if let page = body["page"] as? String, let section = AppSettingsSection(rawValue: page) { SettingsNavigation.shared.section = section }
            try? await Task.sleep(for: .seconds(1))
            result["ok"] = true
            result["windows"] = NSApp.windows.filter(\.isVisible).map(\.title)
        case "close-settings":
            for window in NSApp.windows where window.isVisible && window.identifier?.rawValue.contains("Settings") == true { window.close() }
            result["ok"] = true
        case "photo":
            // Each visible window of this app (sheets too), drawn by the app itself into a PNG in the
            // fixture's Photos folder; no screen recording is involved (test 8).
            let name = (body["name"] as? String ?? "photo").replacingOccurrences(of: "/", with: "-")
            let folder = root.appendingPathComponent("Photos", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? await Task.sleep(for: .milliseconds(600))
            var saved: [String] = []
            for (index, window) in NSApp.windows.filter({ $0.isVisible && $0.frame.width > 40 && $0.frame.height > 40 }).enumerated() {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                let title = window.title.isEmpty ? (window.isSheet ? "sheet" : "window") : window.title
                let file = folder.appendingPathComponent("\(name)-\(index)-" + title.replacingOccurrences(of: "/", with: "-").prefix(60) + ".png")
                if let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: file)) != nil { saved.append(file.lastPathComponent) }
            }
            result["ok"] = !saved.isEmpty
            result["saved"] = saved
            result["text"] = texts()
        case "quit":
            // macOS refuses to quit while a sheet is attached (e.g. first-run setup), so close them
            // first, as a person would.
            NotificationCenter.default.post(name: Notification.Name("SilkwireDismissEditors"), object: nil)
            for _ in 0..<20 {
                NSApp.abortModal()
                for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
                if NSApp.windows.allSatisfy({ $0.attachedSheet == nil }) && NSApp.modalWindow == nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            result["sheetsLeft"] = NSApp.windows.filter { $0.attachedSheet != nil }.count
            write(root.appendingPathComponent("Result-\(build)-\(id).json"), result.merging(["ok": true]) { $1 })
            NSApp.terminate(nil)
            return
        default:
            result["ok"] = false
        }
        write(root.appendingPathComponent("Result-\(build)-\(id).json"), result)
    }

    private static func seed(_ store: ConversationStore, _ body: [String: Any], into result: inout [String: Any]) async -> Bool {
        if let room = body["room"] as? String {
            guard store.createRoom(in: store.conversation.projectID, name: room, members: [], reconnect: false) || store.createRoom(in: store.conversation.projectID, name: room, members: store.availableRoomTeammates(in: store.conversation.projectID).prefix(1).map { $0 }, reconnect: false)
                    // A fresh library has no teammates to put in a room: a plain new conversation is still a room.
                    || store.newConversation(title: room, reconnect: false) else { return false }
            result["roomID"] = store.conversation.id.uuidString
        }
        if let enabled = body["backgroundRoom"] as? Bool { store.setBackgroundRoom(enabled) }
        if let note = body["memory"] as? String {
            guard case .saved = store.saveLibraryPage(id: UUID(), section: "shared", title: "Settled decisions",
                                                     body: note, baseRevision: nil) else { return false }
        }
        if let draft = body["draft"] as? String { store.conversation.draft = draft }
        // A message the user sent and a reply still arriving, as they would be when Silkwire quits
        // mid-reply (test 10e). Neither may be sent again after an update.
        if let inflight = body["inflight"] as? String {
            let request = UUID().uuidString.lowercased()
            store.conversation.messages.append(Message(author: ReplyScroll.userAuthor, text: inflight, state: "completed", requestId: request, detail: nil, openRouterReceipt: nil))
            store.conversation.messages.append(Message(author: "claude", text: "(reply arriving)", state: "streaming", requestId: request, detail: nil, openRouterReceipt: nil))
            result["inflightRequest"] = request
        }
        if let agent = body["computer"] as? String {
            guard let computer = store.computer else { result["computer"] = "no computer control in this build"; return false }
            computer.update { $0.enabledAgents[agent] = true }
            result["computerEnabled"] = computer.isEnabled(for: agent)
        }
        if let signIn = body["signin"] as? [String: String], let account = signIn["account"].flatMap(UUID.init(uuidString:)), let secret = signIn["secret"] {
            let access = OpenRouterKeychainAccess(bundleIdentifier: Bundle.main.bundleIdentifier, preview: false)
            do {
                try OpenClawKeychainStore(connectionID: account, service: access.service, authorized: { access.authorized }).saveData(Data(secret.utf8))
                result["keychainService"] = access.service
            } catch { result["keychainError"] = error.localizedDescription; return false }
        }
        return await store.saveDurably()
    }

    /// Everything a test compares: which app and library, rooms, drafts, message states, job cards,
    /// teammate switches, and (when asked) whether a keychain item exists in this app's own service.
    static func report(_ store: ConversationStore, _ body: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [
            "build": build, "bundleID": Bundle.main.bundleIdentifier ?? "", "edition": AppEdition.current?.rawValue ?? "unknown",
            "displayName": AppEdition.displayName, "library": store.environment.library.path, "directory": store.directory.path,
            "storageError": store.storageError ?? "", "status": store.status, "lastAlert": UpdaterRehearsalJobs.lastAlert, "title": WorkspaceEnvironment.title,
            "activeRoom": store.conversation.id.uuidString,
            "reviewDecisions": UpdaterTestLaunch.reviewDecisions, "movedRecordForward": LaunchGuard.movedRecordForward,
            "reviewMarkerPresent": FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(LaunchGuard.updateReviewMarker).path),
            "pid": Int(ProcessInfo.processInfo.processIdentifier), "appPath": Bundle.main.bundleURL.path, "appFileName": AppEdition.appFileName,
        ]
        #if SILKWIRE_OFFSCREEN_REHEARSAL
        result["offscreen"] = AgentTestOffscreen.active && NSApp.windows.allSatisfy { !$0.isVisible || ($0.alphaValue == 0 && $0.ignoresMouseEvents) }
        #endif
        result["backgroundRoom"] = store.preferences.backgroundRoom
        result["memory"] = store.decisionsPage(project: store.conversation.projectID)?.body ?? ""
        result["rooms"] = store.conversations.map { room -> [String: Any] in
            let saved = store.savedConversation(room.id) ?? room
            return ["id": room.id.uuidString, "title": saved.title, "draft": room.id == store.conversation.id ? store.conversation.draft : saved.draft,
                    "messages": saved.messages.map { ["author": $0.author, "state": $0.state, "requestId": $0.requestId ?? "", "text": String($0.text.prefix(120))] },
                    "jobs": (saved.backgroundJobs ?? []).map { ["id": $0.id.uuidString, "phase": $0.phase.rawValue, "label": $0.stateLabel, "progress": $0.progress, "note": $0.note] }]
        }
        if let computer = store.computer {
            result["computer"] = Dictionary(uniqueKeysWithValues: store.computerControlSeats.map { ($0, computer.isEnabled(for: $0)) })
        } else { result["computer"] = "none" }
        result["openRouterSeats"] = store.preferences.openRouterSeats?.count ?? 0
        if let account = (body["keychainAccount"] as? String).flatMap(UUID.init(uuidString:)) {
            let access = OpenRouterKeychainAccess(bundleIdentifier: Bundle.main.bundleIdentifier, preview: false)
            let item = try? OpenClawKeychainStore(connectionID: account, service: access.service, authorized: { access.authorized }).loadData()
            result["keychain"] = ["service": access.service, "found": item != nil,
                                  "sha256": item.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? ""]
        }
        return result
    }

    private static func buttons() -> [NSButton] {
        var found: [NSButton] = []
        func walk(_ view: NSView) {
            if let button = view as? NSButton, !button.isHidden, !button.title.isEmpty { found.append(button) }
            view.subviews.forEach(walk)
        }
        for window in NSApp.windows where window.isVisible { window.contentView.map(walk) }
        return found
    }
    private static func texts() -> [String] {
        var found: [String] = []
        func walk(_ view: NSView) {
            if let field = view as? NSTextField, !field.isHidden, !field.stringValue.isEmpty { found.append(field.stringValue) }
            if let text = view as? NSTextView, !text.string.isEmpty { found.append(String(text.string.prefix(400))) }
            view.subviews.forEach(walk)
        }
        for window in NSApp.windows where window.isVisible { window.contentView.map(walk) }
        for panel in NSApp.windows where panel.isVisible && panel is NSPanel { found.append("panel: " + panel.title) }
        return found
    }

    /// Every visible window: class, title, sheet and modal state, attached sheet.
    private static func windowDetail() -> [[String: Any]] {
        NSApp.windows.filter(\.isVisible).map { window in
            ["class": String(describing: type(of: window)), "title": window.title, "isSheet": window.isSheet,
             "attachedSheet": window.attachedSheet.map { String(describing: type(of: $0)) } ?? "",
             "identifier": window.identifier?.rawValue ?? "", "level": window.level.rawValue]
        }
    }
    private static func write(_ url: URL, _ value: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
#endif
