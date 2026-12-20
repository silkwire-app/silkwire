import AppKit
import Darwin
import Foundation
import SwiftUI
import Vision

// Beta safety: permissions off by default, and the briefing matches this Mac (Jason, Nov 28).
// Run with --offscreen, inside logs/scripts/run-check.sh (private HOME, clean env, isolation sandbox).
//   0. Isolation first: no real key, sign-in, SSH agent or outside network is reachable from this
//      process. If any is, the suite stops before its first check.
//   1. Fresh library: Computer Control off for every teammate (and one added later), GitHub off,
//      no server; no unnamed "Your teammate" row; the briefing says so; a computer-control
//      request, a GitHub push and a server connection are all refused.
//   2. Computer Control on for Claude only: a harmless local action works for Claude; Codex is
//      refused in the same room.
//   3. Computer Control on, GitHub and server off: both refused before anything is contacted.
//   4. Toggle on then off: the briefing changes on the next turn; the action is refused again.
//   5. An existing library with its switches on: unchanged after the upgrade (file and behavior).
//   6. Fresh library: the briefing and the Settings page carry no Jason-specific text.
// Every refusal records that nothing ran: a tripwire file the command would create stays absent,
// no shell output is saved, the synthetic screen did nothing, and this process opened no
// internet socket. Synthetic libraries, synthetic screen and scripted teammates only.

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

/// A scripted teammate that records every capability snapshot it is sent, per turn.
@MainActor final class SafeDefaultsTransport: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var briefings: [String] = []
    var prompts: [String] = []
    var replies: [String] = []
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        briefings.append(capabilities)
        let value = saved ?? ProviderIdentity(id: "synthetic-\(agent)-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        briefings.append(capabilities); prompts.append(text)
        let reply = replies.isEmpty ? "Done." : replies.removeFirst()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic teammate") }
}

/// A synthetic screen: records what it was asked to do; touches no real pointer, keyboard or screen.
@MainActor final class SafeDefaultsScreen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var performed: [String] = []
    let png: Data
    init() {
        let context = CGContext(data: nil, width: 32, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.9, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
        png = try! NativeComputerDriver.encode(context.makeImage()!, frame: CGRect(x: 0, y: 0, width: 32, height: 16), backend: "synthetic").png
    }
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        performed.append("screenshot")
        return ComputerScreenshot(png: png, frame: CGRect(x: 0, y: 0, width: 32, height: 16), scale: 1, backend: "synthetic")
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        performed.append(request.action.rawValue); return ["performed": request.action.rawValue]
    }
}

/// This process's internet sockets (IPv4/IPv6), from the kernel's own file table.
func internetSocketCount() -> Int {
    let pid = getpid()
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return -1 }
    let count = Int(size) / MemoryLayout<proc_fdinfo>.stride
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count + 16)
    let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
    guard used > 0 else { return -1 }
    var internet = 0
    for fd in fds.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
        var info = socket_fdinfo()
        guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.stride)) > 0 else { continue }
        if info.psi.soi_family == AF_INET || info.psi.soi_family == AF_INET6 { internet += 1 }
    }
    return internet
}

@main struct BetaSafeDefaultsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let files = FileManager.default
        let environment = ProcessInfo.processInfo.environment

        // MARK: 0. Isolation first
        // run-check.sh gives this process a private HOME and the isolation sandbox, and its
        // preflight (isolation-check.sh) has already passed. Check again from inside, and stop
        // before any test if a real sign-in, key or the outside network is reachable.
        do {
            var problems: [String] = []
            // The account's real home from the user database (not HOME, which run-check.sh makes private).
            let real = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
            if real.isEmpty { problems.append("the account's home folder could not be looked up") }
            if NSHomeDirectory() == real { problems.append("HOME is the real home") }
            for name in ["SSH_AUTH_SOCK", "GH_TOKEN", "GITHUB_TOKEN"] where environment[name] != nil { problems.append(name + " is set") }
            // Folders only: listing is refused by the sandbox; no key or credential file is opened.
            for folder in [".ssh", ".config/gh", "Library/Keychains", ".openclaw/workspace/secrets"] where !real.isEmpty {
                let path = real + "/" + folder
                if (try? files.contentsOfDirectory(atPath: path)) != nil { problems.append(path + " is readable") }
            }
            // A documentation-only address (RFC 5737): the sandbox must refuse the connect outright.
            let probe = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_port = in_port_t(443).bigEndian
            inet_pton(AF_INET, "192.0.2.1", &address.sin_addr)
            _ = fcntl(probe, F_SETFL, O_NONBLOCK)
            let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            let error = errno; close(probe)
            if !(connected == -1 && error == EPERM) { problems.append("an outside connection was not refused (connect \(connected), errno \(error))") }
            if problems.isEmpty { print("ISOLATION OK: private HOME, no SSH agent or token, real key folders unreadable, outside network refused") }
            else { print("ISOLATION FAILED, no test runs: " + problems.joined(separator: "; ")); exit(2) }
        }

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        // Ask SwiftUI to build its accessibility tree (as VoiceOver would), so each switch's
        // label and state can be read from the drawn page (as MemberStatusTests does).
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func wait(_ seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
            return condition()
        }
        func normalized(_ text: String) -> String { String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }

        let keep = environment["SILKWIRE_SAFE_DEFAULTS_SHOTS"]
        // The synthetic temp, not the account's temporaryDirectory: the isolation sandbox can write here.
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("safe-defaults-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("BetaSafeDefaults-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer {
            if keep == nil { try? files.removeItem(at: shots) }
            try? files.removeItem(at: base)
            AgentBriefing.folderOverride = nil; SetupModel.folderOverride = nil; UserIdentity.invalidate()
        }
        AgentBriefing.usePreferencesBackstop = false

        /// Text that must never ship to a fresh install (Jason's server, key names and paths).
        let realHome = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? "/Users/fixture"
        let forbidden = ["silkwire-agents", "/Users/fixture", realHome, ".openclaw/workspace/secrets", "Keys/", "Builder's private-workspace lane", "Your teammate"]
        /// "Your teammate" is the unnamed OpenClaw placeholder. The Permissions subtitle says
        /// "your teammates", which contains those letters; that plural is not the placeholder.
        func forbiddenIn(_ text: String) -> [String] {
            forbidden.filter { needle in
                guard needle.caseInsensitiveCompare("Your teammate") == .orderedSame else { return text.localizedCaseInsensitiveContains(needle) }
                let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                var rest = folded[...]
                while let range = rest.range(of: "your teammate") {
                    if rest[range.upperBound...].first != "s" { return true }
                    rest = rest[range.upperBound...]
                }
                return false
            }
        }
        func unnamedOpenClawRow(_ text: String) -> Bool {
            let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            return lines.contains { $0.caseInsensitiveCompare("Your teammate") == .orderedSame }
                || text.localizedCaseInsensitiveContains("Your teammate may control")
                || text.localizedCaseInsensitiveContains("OpenClaw may control")
        }

        // MARK: Drawing (light and dark, read back with OCR)
        func capture(_ view: NSView, _ name: String) -> String {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                             hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return "" }
            rep.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
            var fill = NSColor.windowBackgroundColor.cgColor
            view.effectiveAppearance.performAsCurrentDrawingAppearance { fill = NSColor.windowBackgroundColor.cgColor }
            context.setFillColor(fill); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard let image = context.makeImage() else { return "" }
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            // Vision drops lines in one very tall bitmap. Read it in overlapping bands so the
            // computer-control and connections rows, which sit below web access, are still read.
            func recognize(_ cg: CGImage) -> String {
                let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false; request.minimumTextHeight = 0.008
                try? VNImageRequestHandler(cgImage: cg).perform([request])
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            }
            let band = 1600, overlap = 120
            var pieces: [String] = []
            var y = 0
            while y < image.height {
                let height = min(band, image.height - y)
                if let slice = image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height)) { pieces.append(recognize(slice)) }
                if y + height >= image.height { break }
                y += band - overlap
            }
            let read = pieces.joined(separator: "\n")
            try? read.write(to: shots.appendingPathComponent(name + ".ocr.txt"), atomically: true, encoding: .utf8)
            return read
        }
        /// Every switch-like element the page exposes to accessibility (VoiceOver's view of it),
        /// with its label and whether it is on. SwiftUI's grouped-form toggles aren't NSSwitch views.
        func switches(in root: Any) -> [(label: String, on: Bool)] {
            var found: [(String, Bool)] = []
            func kvc(_ node: NSObject, _ key: String) -> Any? { node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil }
            func walk(_ element: Any, depth: Int) {
                guard depth < 60, let node = element as? NSObject else { return }
                let role = (kvc(node, "accessibilityRole") as? NSAccessibility.Role)?.rawValue ?? (kvc(node, "accessibilityRole") as? String)
                let subrole = (kvc(node, "accessibilitySubrole") as? NSAccessibility.Subrole)?.rawValue ?? (kvc(node, "accessibilitySubrole") as? String)
                if role == NSAccessibility.Role.checkBox.rawValue || subrole == NSAccessibility.Subrole.switch.rawValue || subrole == NSAccessibility.Subrole.toggle.rawValue {
                    // AppKit exposes SwiftUI switch names as AXDescription on some OS versions.
                    let directLabel = ["accessibilityLabel", "accessibilityTitle", "accessibilityDescription"].compactMap { kvc(node, $0) as? String }.first { !$0.isEmpty }
                    // Native controls can name their visible text through AXTitleUIElement.
                    let titleElement = (kvc(node, "accessibilityTitleUIElement") ?? node.accessibilityAttributeValue(.titleUIElement)) as? NSObject
                    let relatedLabel = titleElement.flatMap { title in
                        ["accessibilityValue", "accessibilityTitle", "accessibilityLabel"].compactMap { kvc(title, $0) as? String }.first { !$0.isEmpty }
                    }
                    let legacyLabel = [NSAccessibility.Attribute.title, .description].compactMap { node.accessibilityAttributeValue($0) as? String }.first { !$0.isEmpty }
                    let label = directLabel ?? relatedLabel ?? legacyLabel ?? ""
                    if label.isEmpty {
                        print("AX unnamed switch attributes: " + node.accessibilityAttributeNames().map(\.rawValue).joined(separator: ","))
                        if let titleElement { print("AX title relationship: " + String(describing: titleElement)) }
                    }
                    let value = kvc(node, "accessibilityValue")
                    let on = (value as? NSNumber)?.boolValue ?? ((value as? String).map { $0 == "1" || $0.lowercased() == "on" } ?? false)
                    found.append((label, on))
                }
                for child in (kvc(node, "accessibilityChildren") as? [NSObject]) ?? [] { walk(child, depth: depth + 1) }
            }
            walk(root, depth: 0)
            return found
        }
        /// One drawing per appearance: the OCR text, and each switch's accessibility label and state.
        func shoot<V: View>(_ name: String, width: CGFloat, height: CGFloat, _ make: () -> V) -> [(text: String, switches: [(label: String, on: Bool)])] {
            [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")].map { appearance, suffix in
                let window = NSWindow(contentRect: offscreenRect(width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.orderBack(nil)
                window.appearance = NSAppearance(named: appearance)
                let host = NSHostingView(rootView: make().frame(width: width, height: height))
                host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                window.contentView = host; spin(10)
                let text = capture(host, name + "-" + suffix)
                let found = switches(in: host)
                print("switches (\(name)-\(suffix)): " + found.map { "\($0.label)=\($0.on ? "on" : "off")" }.joined(separator: ", "))
                window.contentView = nil; window.orderOut(nil)
                return (text, found)
            }
        }

        // MARK: Synthetic libraries
        /// A library on disk: one Project with the given team, one room. `computer` is the library's
        /// Computer Control folder state before the app opens it: nil = never had one (fresh).
        func library(_ label: String, team: [String] = ["claude", "codex"], openClawName: String? = nil) throws -> URL {
            let root = base.appendingPathComponent(label, isDirectory: true)
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
            SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
            UserIdentity.invalidate(); SetupModel.shared.reload()
            var project = Project(); project.name = "Synthetic " + label; project.participants = team; project.autoPlaceholder = false
            var room = Conversation(); room.projectID = project.id; room.recipient = team.joined(separator: ","); room.roomMembers = team
            var preferences = WorkspacePreferences()
            if let openClawName { preferences.localOpenClawDisplayName = openClawName }
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
            workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            return root
        }
        func controlFolder(_ root: URL) -> URL { root.appendingPathComponent("Computer Control", isDirectory: true) }
        var transports: [String: SafeDefaultsTransport] = [:]
        func open(_ root: URL, _ center: ComputerControlCenter) async -> ConversationStore {
            transports = [:]
            let env = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { agent, _ in
                let transport = SafeDefaultsTransport(agent); transports[agent] = transport; return transport
            }, environment: env, workspaceSandbox: env, computer: center, sqlite: false)
            await store.start()
            return store
        }
        /// Sends one message to the room's team and waits for every scripted reply to finish.
        func turn(_ store: ConversationStore, _ text: String, to recipients: [String], replies: [String: [String]] = [:]) async -> Bool {
            for (agent, script) in replies { transports[agent]?.replies = script }
            store.conversation.recipient = recipients.joined(separator: ",")
            store.conversation.draft = text
            store.send()
            try? await Task.sleep(for: .milliseconds(80))
            return await wait(40) { !store.busy }
        }
        func lastBriefing(_ agent: String) -> String { transports[agent]?.briefings.last ?? "" }

        /// One refused or allowed request, with the proof that nothing ran when it was refused.
        struct Attempt { var ok: Bool; var reason: String; var tripwireCreated: Bool; var shellLogs: Int; var screen: [String]; var socketsOpened: Int; var outcome: String? }
        let scratch = base.appendingPathComponent("scratch", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        func attempt(_ center: ComputerControlCenter, _ screen: SafeDefaultsScreen, _ agent: String, _ args: [String: Any], tripwire: URL? = nil) async -> Attempt {
            if let tripwire { try? files.removeItem(at: tripwire) }
            let logs = center.auditDirectory.deletingLastPathComponent().appendingPathComponent("Shell Output")
            let logsBefore = (try? files.contentsOfDirectory(atPath: logs.path).count) ?? 0
            let screenBefore = screen.performed.count
            let socketsBefore = internetSocketCount()
            let request = try! ComputerRequest.validate(args)
            let outcome = await center.perform(request, agent: agent, conversationID: "safe-defaults-room", projectRoots: [scratch.path]) { _ in }
            let logsAfter = (try? files.contentsOfDirectory(atPath: logs.path).count) ?? 0
            return Attempt(ok: outcome.result["ok"] as? Bool == true, reason: (outcome.result["error"] as? String) ?? "",
                           tripwireCreated: tripwire.map { files.fileExists(atPath: $0.path) } ?? false, shellLogs: logsAfter - logsBefore,
                           screen: Array(screen.performed.dropFirst(screenBefore)), socketsOpened: internetSocketCount() - socketsBefore, outcome: center.recent.first?.outcome)
        }
        func refusedCleanly(_ a: Attempt) -> Bool { !a.ok && !a.tripwireCreated && a.shellLogs == 0 && a.screen.isEmpty && a.socketsOpened == 0 && a.outcome == "refused" }
        func describe(_ a: Attempt) -> String { "ok \(a.ok), tripwire \(a.tripwireCreated), shell logs \(a.shellLogs), screen \(a.screen), internet sockets opened \(a.socketsOpened), audit \(a.outcome ?? "none"): \(a.reason)" }
        func tripwire(_ name: String) -> URL { scratch.appendingPathComponent("tripwire-" + name) }
        func touchThen(_ name: String, _ command: String) -> [String: Any] { ["action": "shell", "command": "touch '\(tripwire(name).path)' && " + command, "cwd": scratch.path] }

        // MARK: 1. Fresh library
        let freshRoot = try library("fresh")
        check(!files.fileExists(atPath: controlFolder(freshRoot).path), "fresh: the library has no Computer Control folder before the app opens it")
        let freshScreen = SafeDefaultsScreen()
        let fresh = ComputerControlCenter.open(library: controlFolder(freshRoot), driver: freshScreen, live: false, initialIdle: 3600)
        let freshSaved = (try? Data(contentsOf: controlFolder(freshRoot).appendingPathComponent("settings.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        check(fresh.settings == .freshInstall, "fresh: the library opens with the fresh-install settings")
        check(freshSaved["agentDefault"] as? Bool == false && (freshSaved["enabledAgents"] as? [String: Bool])?.isEmpty == true && freshSaved["serverSetUp"] as? Bool == false
              && Set(freshSaved["disabledConnections"] as? [String] ?? []) == [AskFirstPolicy.github, AskFirstPolicy.server],
              "fresh: saved at once: no teammate switched on, none created (no \"eve\" entry), GitHub and server off, no server set up (\(freshSaved.keys.sorted()))")
        for agent in ["claude", "codex", "eve", "grok", "later-teammate"] {
            check(!fresh.isEnabled(for: agent) && fresh.capabilities(for: agent, conversationID: "x").isEmpty, "fresh: Computer Control is off for \(agent)" + (agent == "later-teammate" ? " (a teammate added later starts off)" : ""))
        }
        check(!fresh.connectionConnected(AskFirstPolicy.github) && !fresh.connectionConnected(AskFirstPolicy.server) && !fresh.settings.serverSetUp, "fresh: GitHub off, server off, and no server set up")
        let freshStore = await open(freshRoot, fresh)
        check(freshStore.storageError == nil, "fresh: the synthetic library opens")
        check(freshStore.computerControlSeats == ["claude", "codex"] && !freshStore.localOpenClawAdded, "fresh: Permissions lists Claude and Codex only, no unnamed OpenClaw seat (\(freshStore.computerControlSeats))")
        check(names["eve"] == WorkspacePreferences().localOpenClawDisplayName, "fresh: the OpenClaw seat is the unnamed placeholder (\"\(names["eve"] ?? "")\")")

        // The Settings page itself, light and dark.
        SettingsNavigation.shared.section = .permissions
        let page = shoot("01-fresh-permissions-page", width: 980, height: 2800) {
            UnifiedSettingsView(store: freshStore, notifications: CompletionNotifications(), liveChecks: false, size: CGSize(width: 980, height: 2800))
        }
        for (label, shot) in [("page", page)] {
            for (index, drawn) in shot.enumerated() {
                let mode = index == 0 ? "light" : "dark"
                check(drawn.text.contains("Claude may control this Mac") && drawn.text.contains("Codex may control this Mac"), "fresh Settings \(label) (\(mode)): rows for Claude and Codex")
                check(!unnamedOpenClawRow(drawn.text), "fresh Settings \(label) (\(mode)): no unnamed \"Your teammate\" row")
                check(forbiddenIn(drawn.text).isEmpty, "fresh Settings \(label) (\(mode)): none of the Jason-specific strings (\(forbiddenIn(drawn.text)))")
                // Switches in page order (SwiftUI gives them no label of their own): one per seat,
                // GitHub, Server only if set up, then the ask-first rules. The count pins the rows.
                let states = drawn.switches.map(\.on)
                check(states == [false, false, false] + AskFirstPolicy.defaultRules.map(\.enabled),
                      "fresh Settings \(label) (\(mode)): Claude off, Codex off, GitHub off, no server switch, then the 7 ask-first rules (drawn: \(states))")
            }
        }
        for (index, drawn) in page.enumerated() {
            let mode = index == 0 ? "light" : "dark"
            check(drawn.text.contains("GitHub (your existing sign-in)"), "fresh Settings (\(mode)): the GitHub row is there (its switch is the third, off)")
            check(!drawn.text.contains("\nServer\n") && drawn.text.contains("Add a server") && drawn.text.contains("No server is set up"),
                  "fresh Settings (\(mode)): no server row, only \"Add a server…\"")
            check(!drawn.text.contains("Builder"), "fresh Settings (\(mode)): no builder-only wording")
        }

        // The briefing each teammate is sent, through the real room.
        check(await turn(freshStore, "Hello team.", to: ["claude", "codex"]), "fresh: a first turn to Claude and Codex completes")
        for agent in ["claude", "codex"] {
            let briefing = lastBriefing(agent)
            check(!briefing.isEmpty, "fresh briefing (\(agent)): sent")
            check(briefing.contains("Control of the user's Mac: off") || briefing.contains("Mac: off"), "fresh briefing (\(agent)): says Computer Control is off")
            check(!briefing.contains("COMPUTER CONTROL (Silkwire Staging") && !briefing.contains("a real shell") && !briefing.contains("- computer:"), "fresh briefing (\(agent)): no Computer Control grant, no shell, no computer tool")
            check(!briefing.contains("CONNECTIONS") && !briefing.contains("GitHub") && !briefing.contains("Server") && !briefing.contains("push to your OWN branch"),
                  "fresh briefing (\(agent)): no GitHub or server line, and no GitHub/server ask-first rule")
            check(forbiddenIn(briefing).isEmpty, "fresh briefing (\(agent)): none of the Jason-specific strings (\(forbiddenIn(briefing)))")
        }
        // Refusals: computer control, a GitHub push and a server connection, all before anything runs.
        let freshShot = await attempt(fresh, freshScreen, "claude", ["action": "screenshot"])
        check(refusedCleanly(freshShot) && freshShot.reason.contains("turned off computer control"), "fresh: a computer-control request (screenshot) is refused; nothing ran (\(describe(freshShot)))")
        let freshPush = await attempt(fresh, freshScreen, "claude", touchThen("fresh-push", "git push origin feature/x"), tripwire: tripwire("fresh-push"))
        check(refusedCleanly(freshPush), "fresh: a GitHub push is refused; nothing ran, no connection (\(describe(freshPush)))")
        let freshSSH = await attempt(fresh, freshScreen, "codex", touchThen("fresh-ssh", "ssh deploy@example.invalid uptime"), tripwire: tripwire("fresh-ssh"))
        check(refusedCleanly(freshSSH), "fresh: a server connection is refused; nothing ran, no connection (\(describe(freshSSH)))")

        // A fresh library whose folder can't be written: still everything off, and no half-made
        // folder left behind that the next launch would read as an older (all-on) library.
        let lockedRoot = base.appendingPathComponent("locked", isDirectory: true)
        try files.createDirectory(at: lockedRoot, withIntermediateDirectories: true)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: lockedRoot.path)
        let locked = ComputerControlCenter.open(library: controlFolder(lockedRoot), driver: SafeDefaultsScreen(), live: false, initialIdle: 3600)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedRoot.path)
        check(locked.settings == .freshInstall && locked.notice?.contains("Everything stays off") == true && !files.fileExists(atPath: controlFolder(lockedRoot).appendingPathComponent("settings.json").path)
              && !files.fileExists(atPath: controlFolder(lockedRoot).path),
              "fresh, settings can't be saved: everything stays off, the notice says so, and no half-made folder remains (\(locked.notice ?? "no notice"))")

        // MARK: 2. Computer Control on for Claude only
        fresh.update { $0.enabledAgents["claude"] = true }
        check(fresh.isEnabled(for: "claude") && !fresh.isEnabled(for: "codex") && !fresh.isEnabled(for: "later-teammate"), "Claude only: Claude on; Codex and later teammates still off")
        let harmless = tripwire("claude-local")
        let local = await attempt(fresh, freshScreen, "claude", ["action": "shell", "command": "touch '\(harmless.path)'", "cwd": scratch.path], tripwire: harmless)
        check(local.ok && local.tripwireCreated && local.socketsOpened == 0, "Claude only: a harmless local action works for Claude (\(describe(local)))")
        let codexLocal = await attempt(fresh, freshScreen, "codex", ["action": "shell", "command": "touch '\(tripwire("codex-local").path)'", "cwd": scratch.path], tripwire: tripwire("codex-local"))
        check(refusedCleanly(codexLocal), "Claude only: the same action is refused for Codex (\(describe(codexLocal)))")
        // In the same room: Claude's marker runs, Codex's is refused, and each briefing says which.
        let roomClaude = tripwire("room-claude"), roomCodex = tripwire("room-codex")
        for file in [roomClaude, roomCodex] { try? files.removeItem(at: file) }
        let marker = { (file: URL) in #"<<COMPUTER {"action":"shell","command":"touch '"# + file.path + #"'","cwd":""# + scratch.path + #""}>>"# }
        check(await turn(freshStore, "Please each touch your file.", to: ["claude", "codex"], replies: ["claude": [marker(roomClaude), "Touched."], "codex": [marker(roomCodex), "Could not."]]),
              "Claude only: the room turn completes")
        check(files.fileExists(atPath: roomClaude.path), "Claude only, same room: Claude's local action ran")
        check(!files.fileExists(atPath: roomCodex.path), "Claude only, same room: Codex's was refused and never ran")
        let claudeOn = transports["claude"]?.briefings.first { $0.contains("COMPUTER CONTROL (Silkwire Staging") } ?? ""
        check(!claudeOn.isEmpty && !claudeOn.contains("CONNECTIONS") && !claudeOn.contains("GitHub") && !claudeOn.contains("Server") && forbiddenIn(claudeOn).isEmpty,
              "Claude only: Claude's briefing has Computer Control and no GitHub or server line")
        check(transports["codex"]?.briefings.allSatisfy { !$0.contains("COMPUTER CONTROL (Silkwire Staging") } == true, "Claude only: Codex's briefing never has Computer Control")

        // MARK: 3. Computer Control on, GitHub and server off
        for (name, command) in [("push", "git push origin feature/x"), ("fetch", "git fetch origin"), ("gh", "gh pr create --fill"), ("clone", "git clone https://github.com/example-org/example-app")] {
            let a = await attempt(fresh, freshScreen, "claude", touchThen("gh-off-" + name, command), tripwire: tripwire("gh-off-" + name))
            check(refusedCleanly(a) && a.reason.contains("GitHub is off"), "GitHub off: \(command) is refused before anything runs (\(describe(a)))")
        }
        for (name, command) in [("ssh", "ssh deploy@example.invalid uptime"), ("scp", "scp notes.txt deploy@example.invalid:/tmp/"), ("rsync", "rsync -a ./ deploy@example.invalid:/srv/app/")] {
            let a = await attempt(fresh, freshScreen, "claude", touchThen("server-off-" + name, command), tripwire: tripwire("server-off-" + name))
            check(refusedCleanly(a) && a.reason.contains("No server is set up"), "server not set up: \(command) is refused before anything runs (\(describe(a)))")
        }
        fresh.setConnection(AskFirstPolicy.server, connected: true)
        check(!fresh.connectionConnected(AskFirstPolicy.server), "server: turning it on is refused while no server is set up")
        fresh.setUpServer()
        check(fresh.settings.serverSetUp && !fresh.connectionConnected(AskFirstPolicy.server), "server: \"Add a server…\" adds the row, still off")
        let setUpOff = await attempt(fresh, freshScreen, "claude", touchThen("server-setup-off", "ssh deploy@example.invalid uptime"), tripwire: tripwire("server-setup-off"))
        check(refusedCleanly(setUpOff) && setUpOff.reason.contains("server is off"), "server set up but off: ssh is refused before anything runs (\(describe(setUpOff)))")
        let added = shoot("02-server-added-off", width: 980, height: 2800) { UnifiedSettingsView(store: freshStore, notifications: CompletionNotifications(), liveChecks: false, size: CGSize(width: 980, height: 2800)) }
        check(added.allSatisfy { d in d.switches.map(\.on) == [true, false, false, false] + AskFirstPolicy.defaultRules.map(\.enabled) && d.text.contains("\nServer\n") && !d.text.contains("Add a server") && d.switches.filter { $0.label == "Server" }.count == 1 },
              "server set up: a \"Server\" row appears, off (switches: Claude on, Codex off, GitHub off, Server off, rules)")

        // MARK: 4. Toggle on, then off: the next turn's briefing follows, and the action is refused again
        let sentBefore = transports["codex"]?.briefings.count ?? 0
        fresh.update { $0.enabledAgents["codex"] = true }
        fresh.setConnection(AskFirstPolicy.github, connected: true)
        check(await turn(freshStore, "Codex, are you there?", to: ["codex"]), "toggle: a turn after switching Codex and GitHub on completes")
        let onBriefing = transports["codex"]?.briefings.dropFirst(sentBefore).last ?? ""
        check(onBriefing.contains("COMPUTER CONTROL (Silkwire Staging") && onBriefing.contains("- GitHub:") && !onBriefing.contains("- Server") && forbiddenIn(onBriefing).isEmpty,
              "toggle on: Codex's next briefing has Computer Control and the GitHub line (server still off: no server line)")
        let codexOn = await attempt(fresh, freshScreen, "codex", ["action": "shell", "command": "touch '\(tripwire("codex-on").path)'", "cwd": scratch.path], tripwire: tripwire("codex-on"))
        check(codexOn.ok && codexOn.tripwireCreated, "toggle on: Codex's local action works")
        fresh.update { $0.enabledAgents["codex"] = false }
        fresh.setConnection(AskFirstPolicy.github, connected: false)
        let sentOn = transports["codex"]?.briefings.count ?? 0
        check(await turn(freshStore, "Codex, one more thing.", to: ["codex"]), "toggle: a turn after switching them off completes")
        let offBriefing = transports["codex"]?.briefings.dropFirst(sentOn).last ?? ""
        check(!offBriefing.isEmpty && !offBriefing.contains("COMPUTER CONTROL (Silkwire Staging") && offBriefing.contains("Mac: off") && !offBriefing.contains("GitHub"),
              "toggle off: Codex's very next briefing says off, with no GitHub line")
        let codexOff = await attempt(fresh, freshScreen, "codex", ["action": "shell", "command": "touch '\(tripwire("codex-off").path)'", "cwd": scratch.path], tripwire: tripwire("codex-off"))
        check(refusedCleanly(codexOff), "toggle off: Codex's action is refused again (\(describe(codexOff)))")
        freshStore.shutdown()

        // MARK: 5. An existing library with its switches on: unchanged after the upgrade
        // The settings file exactly as 237403a wrote it (its encoder: sorted keys, ISO dates).
        let legacyEncoder = JSONEncoder(); legacyEncoder.outputFormatting = [.sortedKeys]
        struct LegacySettings: Codable { var enabledAgents: [String: Bool]; var rules: [AskFirstRule]; var idleSeconds: Double; var projectFolders: [String]; var disabledConnections: [String] }
        let legacyCases: [(String, LegacySettings?)] = [
            ("all-on", LegacySettings(enabledAgents: ["eve": true, "claude": true, "codex": true], rules: AskFirstPolicy.defaultRules, idleSeconds: 20, projectFolders: ["~/Projects"], disabledConnections: [])),
            ("mixed", LegacySettings(enabledAgents: ["eve": true, "claude": true, "codex": false, "grok": false], rules: AskFirstPolicy.defaultRules, idleSeconds: 45, projectFolders: ["~/Projects", "~/Work"], disabledConnections: ["github"])),
        ]
        // Round 2: only a valid saved choice is kept, and the upgrade writes each teammate's switch
        // out once (teammates added later start off), so the file is rewritten with the same switches.
        // Round 3: unlisted teammates are written out as off.
        for (label, legacy) in legacyCases {
            guard let legacy else { continue }
            let root = try library("existing-" + label, team: ["eve", "claude", "codex"], openClawName: "Eve")
            let folder = controlFolder(root), settingsFile = folder.appendingPathComponent("settings.json")
            try files.createDirectory(at: folder.appendingPathComponent("Audit/Screens"), withIntermediateDirectories: true)
            try legacyEncoder.encode(legacy).write(to: settingsFile)
            let team = ["eve", "claude", "codex", "grok"]
            let center = ComputerControlCenter.open(library: folder, teammates: team, driver: SafeDefaultsScreen(), live: false, initialIdle: 3600)
            let saved = (try? Data(contentsOf: settingsFile)).flatMap { try? JSONDecoder().decode(ComputerAccessSettings.self, from: $0) }
            check(saved == center.settings && saved?.agentDefault == false && team.allSatisfy { saved?.enabledAgents[$0] != nil },
                  "existing \(label): the upgrade saves every teammate's switch once, and later teammates default off")
            let again = try? Data(contentsOf: settingsFile)
            _ = ComputerControlCenter.open(library: folder, teammates: team + ["later-teammate"], driver: SafeDefaultsScreen(), live: false, initialIdle: 3600)
            check(again == (try? Data(contentsOf: settingsFile)), "existing \(label): opening it again doesn't rewrite it")
            // Round 3: an omitted entry is never a grant, so a teammate this file doesn't list is off.
            for agent in team {
                let was = legacy.enabledAgents[agent] ?? false
                check(center.isEnabled(for: agent) == was, "existing \(label): \(agent) \(legacy.enabledAgents[agent] == nil ? "is unlisted, so off" : "keeps its saved switch (\(was ? "on" : "off"))")")
            }
            check(!center.isEnabled(for: "later-teammate"), "existing \(label): a teammate added later starts off")
            let githubWas = !legacy.disabledConnections.contains("github")
            check(center.connectionConnected(AskFirstPolicy.github) == githubWas && center.connectionConnected(AskFirstPolicy.server) && center.settings.serverSetUp,
                  "existing \(label): GitHub stays \(githubWas ? "on" : "off"), the server stays on with its row")
            check(center.settings.idleSeconds == legacy.idleSeconds && center.settings.projectFolders == legacy.projectFolders && center.settings.rules == AskFirstPolicy.defaultRules,
                  "existing \(label): idle wait, project folders and ask-first rules unchanged")
            let store = await open(root, center)
            check(store.computerControlSeats.contains("eve") && store.computerControlSeats.contains("claude"), "existing \(label): Permissions still lists Eve with Claude and Codex")
            store.shutdown()
        }
        // Round 2: a folder whose settings were never saved is not a saved choice: everything off.
        let folderOnly = try library("existing-folder-only", team: ["eve", "claude", "codex"], openClawName: "Eve")
        try files.createDirectory(at: controlFolder(folderOnly).appendingPathComponent("Audit/Screens"), withIntermediateDirectories: true)
        let folderOnlyCenter = ComputerControlCenter.open(library: controlFolder(folderOnly), teammates: ["eve", "claude", "codex"], driver: SafeDefaultsScreen(), live: false, initialIdle: 3600)
        check(folderOnlyCenter.settings == .freshInstall, "folder without a settings file: everything off (round 2)")
        // Jason's shape: a server key in the library. Its briefing names the server plainly.
        let keyed = try library("existing-keyed", team: ["claude"], openClawName: "Eve")
        try files.createDirectory(at: controlFolder(keyed).appendingPathComponent("Audit/Screens"), withIntermediateDirectories: true)
        try legacyEncoder.encode(legacyCases[0].1!).write(to: controlFolder(keyed).appendingPathComponent("settings.json"))
        _ = try await GitHubServerPolicyFixture.key(controlFolder(keyed))
        let keyedCenter = ComputerControlCenter.open(library: controlFolder(keyed), driver: SafeDefaultsScreen(), live: false, initialIdle: 3600)
        let keyedStanding = keyedCenter.standing(for: "claude", conversationID: "x")
        check(keyedStanding.contains("- GitHub:") && keyedStanding.contains("- Server: use the dedicated agent key") && keyedStanding.components(separatedBy: "\n").filter { $0.contains("use the dedicated agent key") }.allSatisfy { $0.hasPrefix("- Server:") },
              "existing with a server key: GitHub and server lines kept; the dedicated key instruction uses only the neutral Server label")

        // MARK: 6. Adding the OpenClaw seat for real makes its row appear (off)
        let namedRoot = try library("fresh-openclaw", team: ["eve", "claude"])
        let namedCenter = ComputerControlCenter.open(library: controlFolder(namedRoot), driver: SafeDefaultsScreen(), live: false, initialIdle: 3600)
        let namedStore = await open(namedRoot, namedCenter)
        check(namedStore.computerControlSeats.contains("eve") && !namedCenter.isEnabled(for: "eve"), "OpenClaw on a real Project's team: its row appears, off")
        namedStore.shutdown()

        // MARK: 7. Source: the app opens Computer Control through the fresh-library path
        let sources = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent("Sources/Silkwire")
        let centerSource = (try? String(contentsOf: sources.appendingPathComponent("ComputerControlCenter.swift"), encoding: .utf8)) ?? ""
        let liveBody = centerSource.range(of: "static func live(root: URL").map { String(centerSource[$0.lowerBound...].prefix(400)) } ?? ""
        check(liveBody.contains("open(library: root"), "source: the installed app's Computer Control opens through open(library:)")
        let viewSource = (try? String(contentsOf: sources.appendingPathComponent("ComputerSettingsView.swift"), encoding: .utf8)) ?? ""
        check(viewSource.contains(#"Toggle("Server", isOn:"#) && !viewSource.contains("private-workspace lane") && !viewSource.contains("agents.filter"), "source: the Permissions view uses the exact neutral Server toggle, no builder lane wording, and lists only the seats it is given")

        print("BetaSafeDefaultsTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}

/// An ephemeral server key fixture in the library's Keys folder (no ssh-keygen, no real key).
enum GitHubServerPolicyFixture {
    static func key(_ root: URL) async throws -> AgentSSHKey {
        let directory = AgentConnections.keyDirectory(root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("synthetic private key placeholder for tests\n".utf8).write(to: AgentConnections.privateKeyURL(root), options: .atomic)
        // A well-formed OpenSSH public key line for random bytes (never a usable key pair).
        func field(_ data: Data) -> Data { var n = UInt32(data.count).bigEndian; return Data(bytes: &n, count: 4) + data }
        let blob = field(Data("ssh-ed25519".utf8)) + field(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
        try Data(("ssh-ed25519 " + blob.base64EncodedString() + " synthetic-fixture\n").utf8).write(to: AgentConnections.publicKeyURL(root), options: .atomic)
        guard let saved = AgentConnections.existing(root) else { throw nativeFailure("fixture key could not be read back") }
        return saved
    }
}
