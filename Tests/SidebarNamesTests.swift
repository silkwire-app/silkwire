import AppKit
import Foundation
import SwiftUI
import Vision

// The sidebar's names, its width and its "+ New room", in real windows (offscreen) at 236, 290 and
// 420 pt, in Midnight and Parchment, at today's text size and with every sidebar text two sizes larger.
//
//  rows    the app's own teammate row: every status with "Your teammate", "Claude" and a long name.
//          The name wins; the status is words when both fit, else a symbol saying the words on hover
//          and to VoiceOver; the name shortens only when the symbol doesn't fit either
//  window  the app's own room window, its sidebar moved to each width: "+ New room" in words and at
//          least 8 pt clear of the card's edge; the heading shortens first; nothing wider than the card
//  width   the app's own room view in a WindowGroup, one process after another under one disposable
//          home: opens at 290, drags between 236 and 420, and a dragged width survives a relaunch
//
// Disposable libraries and scripted seats only. Pictures go to SILKWIRE_SIDEBAR_NAMES_SHOTS.

private let roleVariable = "SILKWIRE_SIDEBAR_NAMES_ROLE", libraryVariable = "SILKWIRE_SIDEBAR_NAMES_LIBRARY"
private let longName = "Bartholomew the Careful Reviewer"

@MainActor private final class SilentTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { throw nativeFailure("Scripted seat, no provider") }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Scripted seat, no provider") }
}

private struct Word { let text: String; let rect: CGRect }
private func plain(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
private func pt(_ v: CGFloat) -> String { String(format: "%.1f", v) }

@MainActor private func pump(_ seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }
}

@MainActor private enum AX {
    static func on() { for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) } }
    static func str(_ node: NSObject, _ key: String) -> String { (node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) as? String : nil) ?? "" }
    static func children(_ node: NSObject) -> [NSObject] { node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] }
    static func all(in root: NSObject, _ match: (NSObject) -> Bool) -> [NSObject] {
        var out: [NSObject] = []
        func walk(_ node: NSObject, _ depth: Int) {
            guard depth < 90 else { return }
            if match(node) { out.append(node) }
            for child in children(node) { walk(child, depth + 1) }
        }
        walk(root, 0); return out
    }
    static func element(_ id: String, in root: NSObject) -> NSObject? { all(in: root) { str($0, "accessibilityIdentifier") == id }.first }
    /// Top-left points inside `view`, whatever the view's own flip.
    static func frame(_ node: NSObject, in view: NSView) -> CGRect {
        let screen = (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
        guard let window = view.window else { return .zero }
        let r = view.convert(window.convertFromScreen(screen), from: nil)
        return view.isFlipped ? r : CGRect(x: r.minX, y: view.bounds.height - r.maxY, width: r.width, height: r.height)
    }
}

/// A view's picture at three pixels a point, for reading and for pixel checks.
@MainActor private struct Picture {
    static let scale: CGFloat = 3
    let image: CGImage
    private let data: [UInt8]
    private let width: Int, height: Int
    init?(_ view: NSView, crop: CGRect? = nil) {
        view.layoutSubtreeIfNeeded(); view.display()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * Self.scale), pixelsHigh: Int(view.bounds.height * Self.scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        guard var made = rep.cgImage else { return nil }
        if let crop, let part = made.cropping(to: CGRect(x: crop.minX * Self.scale, y: crop.minY * Self.scale, width: crop.width * Self.scale, height: crop.height * Self.scale)) { made = part }
        width = made.width; height = made.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(made, in: CGRect(x: 0, y: 0, width: width, height: height))
        image = made; data = bytes
    }
    private func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int) { let i = (y * width + x) * 4; return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2])) }
    /// Whether the column of pixels at `x` points, from `top` to `bottom`, is all one fill (Parchment has a faint grain).
    func blank(_ x: CGFloat, _ top: CGFloat, _ bottom: CGFloat) -> Bool {
        let column = Int(x * Self.scale), from = max(0, Int(top * Self.scale)), to = min(height - 1, Int(bottom * Self.scale))
        guard column >= 0, column < width, from < to else { return false }
        let first = pixel(column, from)
        for y in from...to { let p = pixel(column, y); if abs(p.0 - first.0) + abs(p.1 - first.1) + abs(p.2 - first.2) > 60 { return false } }
        return true
    }
    func save(_ name: String, in folder: URL) {
        if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: folder.appendingPathComponent(name + ".png")) }
    }
    func words(_ part: CGRect? = nil) -> [Word] {
        let whole = CGRect(x: 0, y: 0, width: CGFloat(width) / Self.scale, height: CGFloat(height) / Self.scale), part = part ?? whole
        // Black on white, by how far each pixel is from the fill, so faint grey words read as well as bold ones.
        let left = max(0, Int(part.minX * Self.scale)), top = max(0, Int(part.minY * Self.scale))
        let wide = min(width - left, Int(part.width * Self.scale)), high = min(height - top, Int(part.height * Self.scale))
        guard wide > 8, high > 8 else { return [] }
        let fill = pixel(left + 2, top + high / 2)
        var ink = [UInt8](repeating: 255, count: wide * high)
        for y in 0..<high { for x in 0..<wide { let p = pixel(left + x, top + y); ink[y * wide + x] = UInt8(255 - min(255, max(0, abs(p.0 - fill.0) + abs(p.1 - fill.1) + abs(p.2 - fill.2) - 24))) } }
        guard let image = CGContext(data: &ink, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage() else { return [] }
        let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false; request.minimumTextHeight = 0
        try? VNImageRequestHandler(cgImage: image).perform([request])
        let size = part.size
        return (request.results ?? []).compactMap { seen in
            guard let text = seen.topCandidates(1).first?.string else { return nil }
            let box = seen.boundingBox
            return Word(text: text, rect: CGRect(x: part.minX + box.minX * size.width, y: part.minY + (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height))
        }
    }
}

private final class NamesWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor private func splitView(in view: NSView?) -> NSSplitView? {
    guard let view else { return nil }
    if let split = view as? NSSplitView, split.isVertical, split.subviews.count >= 2 { return split }
    for child in view.subviews { if let found = splitView(in: child) { return found } }
    return nil
}
@MainActor private func sidebarWidth(_ split: NSSplitView) -> CGFloat { split.arrangedSubviews.first?.frame.width ?? 0 }

@MainActor private func openLibrary(_ library: URL) throws -> ConversationStore {
    SetupModel.folderOverride = library.appendingPathComponent("Setup", isDirectory: true)
    AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
    UserIdentity.invalidate()
    let env = WorkspaceEnvironment(staging: true, library: library)
    return ConversationStore(directory: library, transportFactory: { _, _ in SilentTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
}
/// A Project with three teammates nobody has a chat with yet, and two rooms.
@MainActor private func makeLibrary(_ library: URL) throws -> Project {
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    var project = Project(); project.name = "Launch"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
    func room(_ title: String, _ order: Double) -> Conversation {
        var c = Conversation(); c.projectID = project.id; c.title = title; c.roomMembers = ["claude", "codex"]; c.recipient = "team"; c.markRoom()
        c.createdAt = Date(timeIntervalSinceNow: -9000 + order * 600)
        c.messages = [Message(author: "Jason", text: "Hello", state: "sent")]
        return c
    }
    let first = room("Team conversation", 1), second = room("Planning the launch week in detail", 2)
    var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false; preferences.grok.created = false
    preferences.addedTeammates = ["eve", "claude", "codex"]
    var workspace = ConversationWorkspace(activeID: first.id, conversations: [first, second], projects: [project], preferences: preferences)
    workspace.environment = "staging"
    try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
    return project
}
private func detail(_ agent: String, _ status: ConnectorStatus) -> ConnectionDetail {
    ConnectionDetail(agent: agent, installed: status != .missing, signedIn: status == .confirmed, account: "", model: "", effort: "", speed: "", permissions: "", usage: [], models: [], note: nil, accountStatus: status)
}

// MARK: - The room view in a WindowGroup, as the app has it (a process of its own)

/// This simulated Mac's own preferences. macOS saves a split view's width in the standard defaults,
/// which belong to the real user whatever HOME says, so here they are a file under the disposable home.
private enum MacPreferences {
    nonisolated(unsafe) static var store: UserDefaults!
    static var file: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Preferences/sidebar-names.plist") }
    static func install() {
        store = IsolatedDefaults.make()
        if let saved = NSDictionary(contentsOf: file) as? [String: Any] { for (key, value) in saved { store.set(value as Any?, forKey: key) } }
        let original = class_getClassMethod(UserDefaults.self, #selector(getter: UserDefaults.standard))!
        method_exchangeImplementations(original, class_getClassMethod(UserDefaults.self, #selector(getter: UserDefaults.sidebarNames_standard))!)
    }
    static func quit() throws {
        let kept = store.dictionaryRepresentation().filter { $0.key.hasPrefix("NSSplitView") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (kept as NSDictionary).write(to: file, atomically: true) else { throw nativeFailure("Cannot save the simulated Mac's preferences") }
        print("CHILD saved \(kept.count) split view width in \(file.path)")
    }
}
extension UserDefaults { @objc class var sidebarNames_standard: UserDefaults { MacPreferences.store } }

@MainActor private enum Relaunch { static var store: ConversationStore!; static let notes = CompletionNotifications() }
private struct RelaunchApp: App {
    var body: some Scene {
        WindowGroup("Silkwire") { ConversationView(store: Relaunch.store, notifications: Relaunch.notes) }
            .windowStyle(.hiddenTitleBar).defaultSize(width: 1200, height: 900)
    }
}
/// Role "open" reports the width the sidebar opens at; "drag 333" then moves its divider, as a drag does.
@MainActor private func relaunchChild(_ role: String) throws {
    MacPreferences.install()
    Relaunch.store = try openLibrary(URL(fileURLWithPath: ProcessInfo.processInfo.environment[libraryVariable] ?? ""))
    Task { @MainActor in
        var split: NSSplitView?
        AX.on()
        for _ in 0..<600 {
            split = NSApp.windows.lazy.compactMap { splitView(in: $0.contentView) }.first
            if let split, sidebarWidth(split) > 0 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .seconds(2))
        guard let split else { print("CHILD no split view"); exit(3) }
        print("CHILD opened \(pt(sidebarWidth(split)))")
        if role.hasPrefix("drag "), let to = Double(role.dropFirst(5)) {
            split.setPosition(to, ofDividerAt: 0)
            try? await Task.sleep(for: .seconds(2))
        }
        if role == "small", let window = split.window, let content = window.contentView {
            // The smallest window there is, at today's text size and two larger.
            for extra in [CGFloat(0), 2] { for width in [CGFloat(236), 420] {
                SidebarText.extra = extra; Relaunch.store.objectWillChange.send()
                window.setContentSize(CGSize(width: 840, height: 650)); try? await Task.sleep(for: .milliseconds(600))
                split.setPosition(width, ofDividerAt: 0); try? await Task.sleep(for: .milliseconds(900))
                let help = AX.all(in: content) { AX.str($0, "accessibilityLabel") == "Help" || AX.str($0, "accessibilityTitle") == "Help" }.map { AX.frame($0, in: content) }.filter { $0.minX < width && $0.width > 10 }.map(\.maxY).max() ?? -1
                let inside = split.frame.height <= content.bounds.height + 0.5 && help > 0 && help <= content.bounds.height && abs(sidebarWidth(split) - width) < 1
                print("CHILD small \(inside ? "holds" : "BREAKS") text +\(Int(extra)), \(Int(width)) pt: window \(pt(content.bounds.width))x\(pt(content.bounds.height)) split \(pt(split.frame.width))x\(pt(split.frame.height)) sidebar \(pt(sidebarWidth(split))) help ends \(pt(help))")
            } }
        }
        print("CHILD left \(pt(sidebarWidth(split)))")
        do { try MacPreferences.quit() } catch { print("CHILD \(error.localizedDescription)"); exit(4) }
        fflush(stdout); exit(0)
    }
    RelaunchApp.main()
}

@main struct SidebarNamesTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        if let role = ProcessInfo.processInfo.environment[roleVariable] { try relaunchChild(role); return }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        var failures = 0, checks = 0, tally: [String: (Int, Int)] = [:]
        func check(_ group: String, _ ok: Bool, _ what: String) {
            checks += 1; var t = tally[group] ?? (0, 0); if ok { t.0 += 1 } else { t.1 += 1; failures += 1 }; tally[group] = t
            print((ok ? "PASS " : "FAIL: ") + "[\(group)] " + what)
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("sidebar-names-" + UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_SIDEBAR_NAMES_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? base.appendingPathComponent("Shots")
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        AX.on()
        let defaults = SilkwireDefaults.store
        func window(_ size: CGSize, _ theme: ThemeChoice) -> NSWindow {
            let made = NamesWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            made.isReleasedWhenClosed = false; made.titlebarAppearsTransparent = true
            defaults.set(theme.rawValue, forKey: ThemeChoice.storageKey); AppearanceFollow.shared.applySaved()
            made.appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua); NSApp.appearance = made.appearance
            made.backgroundColor = SilkwireTheme.windowNSColor
            return made
        }
        func textWidth(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight) -> CGFloat { (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size + SidebarText.extra, weight: weight)]).width }

        // "rows", "window" or "width" alone while working on one; everything otherwise.
        let only = ProcessInfo.processInfo.environment["SILKWIRE_SIDEBAR_NAMES_ONLY"]
        func wanted(_ part: String) -> Bool { only == nil || only == part }
        let widths: [CGFloat] = [236, 290, 420], themes: [ThemeChoice] = [.midnight, .parchment], sizes: [CGFloat] = [0, 2]

        // MARK: rows
        struct Case { let title: String; var action: String?; var archived = false; var status: SidebarRoomStatus?; var words: String? }
        let cases: [Case] = [
            Case(title: "no status"),
            Case(title: "Not set up", action: "Not set up", words: "Not set up"),
            Case(title: "Sign in again", action: "Sign in again", words: "Sign in again"),
            Case(title: "Finish setup", action: "Finish setup", words: "Finish setup"),
            Case(title: "Archived", archived: true, words: "Archived"),
            Case(title: "Not set up, 2 unread", action: "Not set up", status: SidebarRoomStatus(light: .unread, unread: true, unreadCount: 2), words: "Not set up"),
            Case(title: "writing", status: SidebarRoomStatus(light: .working, detail: "Teammate is writing")),
            Case(title: "stuck", status: SidebarRoomStatus(light: .stalled, detail: "Claude stuck 6 min")),
            Case(title: "question", status: SidebarRoomStatus(light: .waiting, detail: "Waiting on you: Claude")),
            Case(title: "problem", status: SidebarRoomStatus(light: .problem, detail: "Nobody connected here")),
            Case(title: "unread", status: SidebarRoomStatus(light: .unread, unread: true, unreadCount: 2)),
        ]
        if wanted("rows") { for extra in sizes { for theme in themes { for width in widths {
            SidebarText.extra = extra
            let at = "\(Int(width)) pt, \(theme.title)\(extra > 0 ? ", text +2" : "")"
            let group = "rows \(Int(width))\(extra > 0 ? " +2" : "")"
            let names = ["Your teammate", "Claude", longName]
            let rows = VStack(alignment: .leading, spacing: 2) {
                ForEach(0..<(cases.count * names.count), id: \.self) { i in
                    let one = cases[i / names.count], name = names[i % names.count]
                    SidebarParticipantRow(agent: "row\(i)", name: name, accountAction: one.action, connections: [], openRoom: {}, openHelp: "Row \(i)", status: one.status, archived: one.archived) { _ in EmptyView() }
                }
            }.frame(width: width - 20).background(SilkwireTheme.panel).background(Color(nsColor: theme == .parchment ? NSColor(srgbRed: 0.91, green: 0.87, blue: 0.79, alpha: 1) : .black)).environment(\.colorScheme, theme == .parchment ? .light : .dark)
            let win = window(CGSize(width: width - 20, height: CGFloat(cases.count * names.count) * 36), theme)
            let host = NSHostingView(rootView: AnyView(rows)); host.frame = CGRect(origin: .zero, size: win.contentRect(forFrameRect: win.frame).size)
            win.contentView = host; host.appearance = win.appearance; win.orderFront(nil); pump(0.6)
            guard let picture = Picture(host) else { check(group, false, "\(at): the rows are drawn"); continue }
            picture.save("rows-\(Int(width))-\(theme.rawValue)\(extra > 0 ? "-larger" : "")", in: shots)
            for i in 0..<(cases.count * names.count) {
                let one = cases[i / names.count], name = names[i % names.count], what = "\(at): \(name), \(one.title)"
                guard let node = AX.element("sidebar.teammate.row\(i)", in: host) else { check(group, false, what + ": the row is there"); continue }
                let row = AX.frame(node, in: host)
                // Read what follows the avatar (its letter isn't the name) and stops before the •••.
                let line = picture.words(CGRect(x: row.minX + 40 + 24 + 4, y: row.minY, width: row.width - 40 - 24 - 4, height: row.height)).sorted { $0.rect.minX < $1.rect.minX }
                let read = plain(line.map(\.text).joined(separator: " "))
                // From after the avatar to the row's end, less its inset and a badge when there is one.
                let left = row.minX + 40 + 24 + 8
                let room = row.maxX - left - (one.status == nil ? 2 : 6 + 16 + 8)
                let nameWide = textWidth(name, 12, .medium), wordsWide = one.words.map { textWidth($0, 10, .regular) }
                let symbolWide: CGFloat = one.words == nil ? 0 : 4 + 13 + extra * 1.4
                let whole = read.contains(plain(name)), worded = one.words.map { read.contains(plain($0)) } ?? false
                if nameWide + symbolWide <= room - 1 {
                    check(group, whole, "\(what): the name is whole (\(pt(nameWide)) of \(pt(room)) pt; read “\(line.map(\.text).joined(separator: " "))”)")
                } else if nameWide + symbolWide > room + 1 {
                    check(group, !whole && !read.isEmpty && plain(name).hasPrefix(String(read.prefix(3))), "\(what): no room even beside a symbol, so the name shortens (\(pt(nameWide)) of \(pt(room)) pt; read “\(line.map(\.text).joined(separator: " "))”)")
                }
                if let words = one.words, let wordsWide {
                    if nameWide + 8 + wordsWide <= room - 1 { check(group, worded, "\(what): both fit, so the status stays in words") }
                    else if nameWide + 8 + wordsWide > room + 1 {
                        check(group, !worded, "\(what): the status gives way to the name")
                        // Everywhere a symbol can be, from the name's end to the row's.
                        let hovers = Set(stride(from: left + min(nameWide, room - symbolWide) + 4, to: row.maxX - 2, by: 3).map { tooltip(in: host, at: CGPoint(x: $0, y: row.midY)) ?? "" })
                        check(group, hovers.allSatisfy { $0.contains(words) }, "\(what): hovering the symbol says “\(words)” (\(hovers.map { $0.replacingOccurrences(of: "\n", with: " / ") }))")
                    }
                    let spoken = AX.str(node, "accessibilityLabel")
                    check(group, spoken.hasPrefix(name) && spoken.contains(words), "\(what): VoiceOver says “\(spoken)”")
                }
                check(group, abs(row.height - 34) < 0.6 && row.maxX <= width - 20, "\(what): the row keeps its height and stays inside the card")
            }
            win.orderOut(nil); win.contentView = nil; win.close()
        } } } }
        SidebarText.extra = 0

        // MARK: window
        let library = base.appendingPathComponent("Library")
        let project = try makeLibrary(library)
        let store = try openLibrary(library)
        defer { store.shutdown(); SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil }
        check("window", store.storageError == nil, "the disposable library opens \(store.storageError ?? "")")
        defaults.removeObject(forKey: "silo.deck.v1")
        if wanted("window") { for extra in sizes { for theme in themes { for width in widths {
            SidebarText.extra = extra
            let at = "\(Int(width)) pt, \(theme.title)\(extra > 0 ? ", text +2" : "")"
            let group = "window \(Int(width))\(extra > 0 ? " +2" : "")"
            let size = CGSize(width: 1200, height: 900)
            let win = window(size, theme)
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, theme == .parchment ? .light : .dark)))
            host.frame = CGRect(origin: .zero, size: size); win.contentView = host; host.appearance = win.appearance; win.orderFront(nil); pump(0.8)
            guard let split = splitView(in: host) else { check(group, false, "\(at): the window has its sidebar"); continue }
            if width == 290 { check(group, abs(sidebarWidth(split) - 290) < 1, "\(at): the sidebar opens at 290 pt (\(pt(sidebarWidth(split))))") }
            split.setPosition(width, ofDividerAt: 0); pump(0.5)
            check(group, abs(sidebarWidth(split) - width) < 1, "\(at): the sidebar can be \(Int(width)) pt (\(pt(sidebarWidth(split))))")
            store.connectionDetails = [detail("eve", .missing), detail("claude", .missing), detail("codex", .signedOut)]
            pump(0.5)
            guard let header = AX.element("sidebar.card." + project.id.uuidString, in: host).map({ AX.frame($0, in: host) }),
                  let button = AX.element("sidebar.newRoom." + project.id.uuidString, in: host).map({ AX.frame($0, in: host) }),
                  let picture = Picture(host, crop: CGRect(x: 0, y: 0, width: sidebarWidth(split), height: size.height)) else { check(group, false, "\(at): the card and + New room are found"); continue }
            picture.save("sidebar-\(Int(width))-\(theme.rawValue)\(extra > 0 ? "-larger" : "")", in: shots)
            func read(_ rect: CGRect) -> String { picture.words(rect.insetBy(dx: 0, dy: -4)).sorted { $0.rect.minX < $1.rect.minX }.map(\.text).joined(separator: " ") }
            // The card: its ID is on its header's button, which ends at the ••• column and its 4 pt.
            let section = CGRect(x: header.minX, y: header.minY, width: header.width + 34 + 4, height: header.height)
            check(group, abs(section.minX - 10) < 1 && abs(section.maxX - (sidebarWidth(split) - 10)) < 1, "\(at): the card fills the sidebar and nothing pushes it wider (\(pt(section.minX))–\(pt(section.maxX)) of \(pt(sidebarWidth(split))))")
            // The gap, in pixels: from the card's edge back to the last pixel of "New room".
            let edge = section.maxX, top = button.minY, bottom = button.maxY
            var x = edge - 1.7 // inside the card's 1 pt border
            while x > edge - 80, picture.blank(x, top, bottom) { x -= 1 / Picture.scale }
            let gap = edge - x - 1 / Picture.scale
            print("MEASURE \(at): + New room ends \(pt(gap)) pt from the card's edge")
            check(group, gap >= 8 && gap < 60, "\(at): “+ New room” has at least 8 pt of clear space from the card's edge (\(pt(gap)))")
            let heading = CGRect(x: section.minX + 2, y: top, width: section.width - 4, height: bottom - top)
            check(group, plain(read(heading)).contains("newroom"), "\(at): “+ New room” keeps its words (read “\(read(heading))”)")
            let headingWide = textWidth("Collaboration Rooms", 12.5, .bold)
            let room = button.minX - (section.minX + 30)
            check(group, plain(read(heading)).contains("collaborationrooms") == (headingWide <= room) || abs(headingWide - room) < 4, "\(at): the heading is whole when it fits, and shortens before the button (\(pt(headingWide)) of \(pt(room)) pt)")
            check(group, plain(read(heading)).hasPrefix("collabor"), "\(at): a shortened heading still reads Collabor…")
            // The names, as a new user sees them.
            for (agent, name) in [("eve", store.preferences.localOpenClawDisplayName), ("claude", "Claude"), ("codex", "Codex")] {
                guard let row = AX.element("sidebar.teammate." + agent, in: host).map({ AX.frame($0, in: host) }) else { check(group, false, "\(at): \(name)'s row is there"); continue }
                let fits = textWidth(name, 12, .medium) + 17 + extra * 1.4 <= row.width - 78
                check(group, plain(read(CGRect(x: row.minX + 68, y: row.minY, width: row.width - 68, height: row.height))).contains(plain(name)) || !fits, "\(at): \(name) reads whole\(fits ? "" : " (no room at this width)") (read “\(read(row))”)")
                check(group, row.maxX <= edge, "\(at): \(name)'s row stays inside the card (\(pt(row.minX))–\(pt(row.maxX)))")
            }
            // Nothing in the sidebar is wider than the sidebar, its footer included.
            for label in ["Settings", "Help", "Teammates"] {
                let found = AX.all(in: host) { AX.str($0, "accessibilityLabel") == label || AX.str($0, "accessibilityTitle") == label }.map { AX.frame($0, in: host) }.filter { $0.minX < section.maxX && $0.width > 10 && $0.width < width }
                check(group, !found.isEmpty && found.allSatisfy { $0.minX >= section.minX && $0.maxX <= section.maxX && $0.maxY <= size.height }, "\(at): “\(label)” stays inside the sidebar and the window (\(found.map { "\(pt($0.minX))–\(pt($0.maxX)), ends \(pt($0.maxY)) of \(Int(size.height))" }))")
            }
            win.orderOut(nil); win.contentView = nil; win.close()
        } } } }
        SidebarText.extra = 0

        // MARK: width
        // One simulated Mac per story: its own home, so macOS keeps the width there and nowhere else.
        let environment = ProcessInfo.processInfo.environment
        guard let temp = try? NativeTemporaryDirectory.canonical(URL(fileURLWithPath: environment["TMPDIR"] ?? "")) else { throw nativeFailure("Run through Scripts/test.swift") }
        func mac(_ roles: [String]) throws -> [(opened: Double, left: Double, lines: [String])] {
            var template = Array(temp.appendingPathComponent("Names-XXXXXX").path.utf8CString)
            guard let made = mkdtemp(&template), let real = realpath(made, nil) else { throw nativeFailure("Cannot make a simulated Mac") }
            let root = URL(fileURLWithPath: String(cString: real), isDirectory: true); free(real)
            defer { try? files.removeItem(at: root) }
            let marker = root.appendingPathComponent(TestIsolation.markerName).path
            for folder in ["Home", "tmp"] { guard mkdir(root.appendingPathComponent(folder).path, 0o700) == 0 else { throw nativeFailure("Cannot prepare " + folder) } }
            let library = root.appendingPathComponent("Home/Library/Application Support/Sidebar Names/Library", isDirectory: true)
            _ = try makeLibrary(library)
            return try roles.map { role in
                // Each process takes its own token, and a root holding only Home and tmp.
                let token = UUID().uuidString
                for extra in try files.contentsOfDirectory(atPath: root.path) where !["Home", "tmp", TestIsolation.markerName].contains(extra) { try files.removeItem(at: root.appendingPathComponent(extra)) }
                let fd = open(marker, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600), bytes = Array(TestIsolation.marker(token: token).utf8)
                guard fd >= 0, write(fd, bytes, bytes.count) == bytes.count, close(fd) == 0 else { throw nativeFailure("Cannot mark the simulated Mac") }
                var env = environment
                env[TestIsolation.rootVariable] = root.path; env[TestIsolation.tokenVariable] = token
                env["HOME"] = root.appendingPathComponent("Home").path; env["CFFIXED_USER_HOME"] = env["HOME"]
                env["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"; env["SILKWIRE_DEV_DATA"] = root.appendingPathComponent("Library").path
                env[roleVariable] = role; env[libraryVariable] = library.path
                let child = Process(), pipe = Pipe()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
                child.environment = env; child.standardOutput = pipe; child.standardError = pipe
                try child.run()
                let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); child.waitUntilExit()
                let lines = text.split(separator: "\n").filter { $0.hasPrefix("CHILD") }
                print("PROCESS \(child.processIdentifier) “\(role)”: \(lines.joined(separator: "; ")) (exit \(child.terminationStatus))")
                if lines.count < 3 { print(text.suffix(1500)) }
                func value(_ key: String) -> Double { lines.first { $0.hasPrefix("CHILD \(key) ") }.flatMap { Double($0.split(separator: " ").last ?? "") } ?? -1 }
                return (value("opened"), value("left"), lines.map(String.init))
            }
        }
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1 }
        if wanted("width") {
        for line in try mac(["small"])[0].lines where line.hasPrefix("CHILD small ") {
            check("small window", line.hasPrefix("CHILD small holds"), "the smallest window keeps its whole sidebar, Help included: " + line.dropFirst(12))
        }
        let fresh = try mac(["open", "open", "drag 333", "open", "drag 600", "open", "drag 236", "open"])
        check("width", near(fresh[0].opened, 290), "a new library's sidebar opens at 290 pt (\(fresh[0].opened))")
        check("width", near(fresh[1].opened, 290), "and again after a relaunch (\(fresh[1].opened))")
        check("width", near(fresh[2].left, 333), "it can be dragged to 333 pt (\(fresh[2].left))")
        check("width", near(fresh[3].opened, 333), "that width survives a relaunch (\(fresh[3].opened))")
        check("width", near(fresh[4].left, 420), "the widest is 420 pt (\(fresh[4].left))")
        check("width", near(fresh[5].opened, 420), "which survives a relaunch too (\(fresh[5].opened))")
        check("width", near(fresh[6].left, 236), "the narrowest is still 236 pt (\(fresh[6].left))")
        check("width", near(fresh[7].opened, 236), "and someone who chose it keeps it (\(fresh[7].opened))")
        }

        for (group, t) in tally.sorted(by: { $0.key < $1.key }) { print("RESULT \(group): \(t.0) pass, \(t.1) fail") }
        let left = "/Users/\(NSUserName())/Library/Preferences/SidebarNamesTests.plist"
        check("isolation", !files.fileExists(atPath: left), "nothing was saved in the real user's preferences")
        print(failures == 0 ? "PASS SidebarNamesTests: \(checks) checks" : "FAIL SidebarNamesTests: \(failures) of \(checks) failed")
        if failures > 0 { exit(1) }
    }

    /// What hovering this point says: the question AppKit asks SwiftUI's own tooltip owner there.
    @MainActor static func tooltip(in host: NSView, at point: CGPoint) -> String? {
        let ask = NSSelectorFromString("dynamicToolTipStringAtPoint:trackingRect:")
        typealias Ask = @convention(c) (NSObject, Selector, NSPoint, UnsafeMutablePointer<NSRect>?) -> Unmanaged<NSString>?
        guard let owner = host.trackingAreas.lazy.compactMap({ $0.owner as? NSObject }).first(where: { $0.responds(to: ask) }) else { return nil }
        var rect = NSRect.zero
        let local = host.isFlipped ? point : CGPoint(x: point.x, y: host.bounds.height - point.y)
        return unsafeBitCast(owner.method(for: ask), to: Ask.self)(owner, ask, local, &rect)?.takeUnretainedValue() as String?
    }
}
