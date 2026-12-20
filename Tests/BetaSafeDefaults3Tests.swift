import AppKit
import Darwin
import Foundation

// Beta safe defaults, round 3 (Jason, Nov 29; Codex's rule). Run inside logs/scripts/run-check.sh
// (private HOME, clean environment, isolation sandbox). Written against calls that already existed
// at ec26a51, so the same file runs before the fix and after it.
//   0. Isolation first: no real key, sign-in, SSH agent or outside network is reachable.
//   1. A missing, null or malformed teammate switch map is everything off, across restarts, with
//      the original file kept and set aside for recovery (never deleted or overwritten). A source
//      check: open() builds its center from the checked settings, never the decoder's old grants.
//   2. A valid empty map (what a fresh library writes) reopens normally: no notice, no set-aside.
//   3. A sparse map keeps each explicit on/off; a teammate it doesn't list is off (never a grant),
//      whatever the file's age or default.
// Synthetic libraries and a synthetic screen only.

fileprivate func socketsNow() -> Int {
    let pid = getpid()
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return -1 }
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 16)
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

/// A synthetic screen: records requests; touches no real pointer, keyboard or screen.
@MainActor final class Round3Screen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var performed: [String] = []
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { performed.append("screenshot"); throw nativeFailure("synthetic screen") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { performed.append(request.action.rawValue); return [:] }
}

@main struct BetaSafeDefaults3Tests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        var failedSections = Set<String>()
        var section = ""
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; failedSections.insert(section); print("FAIL: " + label) }
        }
        let files = FileManager.default
        let environment = ProcessInfo.processInfo.environment

        // MARK: 0. Isolation first
        do {
            var problems: [String] = []
            let real = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
            if real.isEmpty { problems.append("the account's home folder could not be looked up") }
            if NSHomeDirectory() == real { problems.append("HOME is the real home") }
            for name in ["SSH_AUTH_SOCK", "GH_TOKEN", "GITHUB_TOKEN"] where environment[name] != nil { problems.append(name + " is set") }
            // Folders only: listing is refused by the sandbox; no key or credential file is opened.
            for folder in [".ssh", ".config/gh", "Library/Keychains", ".openclaw/workspace/secrets"] where !real.isEmpty {
                if (try? files.contentsOfDirectory(atPath: real + "/" + folder)) != nil { problems.append(real + "/" + folder + " is readable") }
            }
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
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("BetaSafeDefaults3-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        // The teammates this Mac has when the library opens; "grok" and the others are added later.
        let team = ["eve", "claude", "codex"]
        let everyone = team + ["grok", "later-teammate", "remote-hedy"]

        func open(_ folder: URL) -> ComputerControlCenter { ComputerControlCenter.open(library: folder, teammates: team, driver: Round3Screen(), live: false, initialIdle: 3600) }
        func folder(_ label: String) -> URL { base.appendingPathComponent(label, isDirectory: true).appendingPathComponent("Computer Control", isDirectory: true) }
        func settingsFile(_ folder: URL) -> URL { folder.appendingPathComponent("settings.json") }
        func write(_ label: String, _ text: String) throws -> URL {
            let value = folder(label)
            try files.createDirectory(at: value.appendingPathComponent("Audit/Screens"), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: settingsFile(value))
            return value
        }
        func on(_ center: ComputerControlCenter) -> [String] { everyone.filter { center.isEnabled(for: $0) || !center.capabilities(for: $0, conversationID: "x").isEmpty } }
        func asides(_ folder: URL) -> [URL] {
            ((try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix("settings.unreadable-") }
        }
        func saved(_ folder: URL) -> [String: Any]? { (try? Data(contentsOf: settingsFile(folder))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
        let scratch = base.appendingPathComponent("scratch", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        /// Asks for a harmless local command as Claude; returns whether it ran (a tripwire file appears).
        func ran(_ center: ComputerControlCenter, _ name: String) async -> (ran: Bool, sockets: Int) {
            let tripwire = scratch.appendingPathComponent("tripwire-" + name); try? files.removeItem(at: tripwire)
            let before = socketsNow()
            let request = try! ComputerRequest.validate(["action": "shell", "command": "touch '\(tripwire.path)'", "cwd": scratch.path])
            _ = await center.perform(request, agent: "claude", conversationID: "round-3", projectRoots: [scratch.path]) { _ in }
            return (files.fileExists(atPath: tripwire.path), socketsNow() - before)
        }
        // The rest of a settings file exactly as 237403a wrote it (sorted keys), around a given map.
        let rulesJSON = String(decoding: try JSONEncoder().encode(AskFirstPolicy.defaultRules), as: UTF8.self)
        func file(map: String, extra: String = "") -> String {
            #"{"#
                + extra
                + #""disabledConnections":[],"enabledAgents":"# + map
                + #","idleSeconds":20,"projectFolders":["~\/Projects"],"rules":"# + rulesJSON + "}"
        }

        // MARK: 1. A missing, null or malformed switch map: everything off, file kept for recovery
        section = "1 damaged switch map"
        // Null: the round-2 and 237403a shapes. Malformed: wrong types and truncation.
        let damaged: [(String, String)] = [
            ("null map, 237403a shape", file(map: "null")),
            ("null map, round-2 shape", file(map: "null", extra: #""agentDefault":false,"serverSetUp":true,"#)),
            ("map is a string", file(map: #""on""#)),
            ("map is an array", file(map: "[true]")),
            ("switch is a number", file(map: #"{"claude":1,"codex":1,"eve":1}"#)),
            ("switch is a string", file(map: #"{"claude":"true"}"#)),
            ("switch is null", file(map: #"{"claude":null}"#)),
            ("map missing", file(map: "{}").replacingOccurrences(of: #""enabledAgents":{},"#, with: "")),
            ("truncated file", String(file(map: #"{"claude":true}"#).prefix(60))),
        ]
        for (index, (label, text)) in damaged.enumerated() {
            let value = try write("damaged-\(index)", text)
            let original = try Data(contentsOf: settingsFile(value))
            let center = open(value)
            check(on(center).isEmpty, "\(label): every teammate is off (on: \(on(center)))")
            let attempt = await ran(center, "damaged-\(index)")
            check(!attempt.ran && attempt.sockets == 0, "\(label): Claude's command is refused, nothing ran, 0 sockets opened (ran \(attempt.ran), sockets \(attempt.sockets))")
            check(center.notice?.contains("could not be read") == true, "\(label): the notice says the settings could not be read (\(center.notice ?? "none"))")
            check((try? Data(contentsOf: settingsFile(value))) == original && asides(value).isEmpty, "\(label): the file is kept exactly as it was")
            let restarted = open(value)
            check(on(restarted).isEmpty && (try? Data(contentsOf: settingsFile(value))) == original, "\(label): still off after a restart, file still unchanged (on: \(on(restarted)))")
            // Recovery: the first change keeps the original beside the new file, never over it.
            restarted.update { $0.enabledAgents["claude"] = true }
            let aside = asides(value)
            check(aside.count == 1 && aside.first.flatMap { try? Data(contentsOf: $0) } == original, "\(label): the first change sets the original aside unchanged (\(aside.map(\.lastPathComponent)))")
            let recovered = open(value)
            check(on(recovered) == ["claude"] && recovered.notice == nil, "\(label): after that, a restart has only the change made (on: \(on(recovered)), notice \(recovered.notice ?? "none"))")
        }

        // Source: the installed app's open() builds its center from the checked settings, so it never
        // holds the old all-on grants, even before the first line after construction.
        let source = (try? String(contentsOfFile: "Sources/Silkwire/ComputerControlCenter.swift", encoding: .utf8)) ?? ""
        let openBody = source.components(separatedBy: "static func open(library root: URL").dropFirst().first?.components(separatedBy: "\n    }\n").first ?? ""
        check(!openBody.isEmpty && openBody.contains("systemIdle: systemIdle, settings: settings)") && !openBody.contains("center.settings = settings"),
              "source: open(library:) constructs the center with the checked settings, never the decoder's fallback")

        // MARK: 2. A valid empty map (fresh library) reopens normally
        section = "2 empty map"
        do {
            let fresh = folder("fresh")
            let first = open(fresh)
            let written = try Data(contentsOf: settingsFile(fresh))
            let map = saved(fresh)?["enabledAgents"] as? [String: Any]
            check(map?.isEmpty == true && saved(fresh)?["agentDefault"] as? Bool == false && on(first).isEmpty, "fresh library: writes an empty map with agentDefault false, everything off")
            let again = open(fresh)
            check(again.notice == nil && !again.unreadableSettings && on(again).isEmpty, "fresh library, restarted: opens normally, not as damaged (notice \(again.notice ?? "none"))")
            check((try? Data(contentsOf: settingsFile(fresh))) == written && asides(fresh).isEmpty, "fresh library, restarted: the file isn't rewritten or set aside")
            again.update { $0.enabledAgents["codex"] = true }
            let third = open(fresh)
            check(on(third) == ["codex"] && third.notice == nil && asides(fresh).isEmpty, "fresh library: a saved choice survives the next restart (on: \(on(third)))")
            // The smallest valid file: an empty map and the default off.
            let minimal = try write("minimal", #"{"agentDefault":false,"enabledAgents":{}}"#)
            let minimalBytes = try Data(contentsOf: settingsFile(minimal))
            let small = open(minimal)
            check(small.notice == nil && on(small).isEmpty && (try? Data(contentsOf: settingsFile(minimal))) == minimalBytes && asides(minimal).isEmpty,
                  "minimal valid file (empty map, default off): opens normally and stays as written (notice \(small.notice ?? "none"))")
        }

        // MARK: 3. A sparse map keeps its saved choices; unlisted teammates are off
        section = "3 sparse map"
        let sparse: [(String, String, [String])] = [
            // label, file, the teammates expected on
            ("round-2 shape, sparse", file(map: #"{"claude":true,"codex":false}"#, extra: #""agentDefault":false,"serverSetUp":true,"#), ["claude"]),
            ("237403a shape, sparse", file(map: #"{"claude":true,"codex":false}"#), ["claude"]),
            ("237403a shape, empty map", file(map: "{}"), []),
            ("explicit default on, sparse", file(map: #"{"codex":true}"#, extra: #""agentDefault":true,"#), ["codex"]),
            ("237403a shape, every teammate listed", file(map: #"{"claude":false,"codex":true,"eve":true}"#), ["codex", "eve"]),
        ]
        for (index, (label, text, expected)) in sparse.enumerated() {
            let value = try write("sparse-\(index)", text)
            let center = open(value)
            check(Set(on(center)) == Set(expected), "\(label): on exactly \(expected), unlisted teammates off (on: \(on(center)))")
            check(center.notice == nil && asides(value).isEmpty, "\(label): opens as valid, nothing set aside (notice \(center.notice ?? "none"))")
            let listed = saved(value)?["enabledAgents"] as? [String: Bool] ?? [:]
            check(expected.allSatisfy { listed[$0] == true } && listed.filter { $0.value }.keys.allSatisfy { expected.contains($0) },
                  "\(label): the saved file grants nobody it didn't list as on (saved: \(listed.sorted { $0.key < $1.key }))")
            let restarted = open(value)
            check(Set(on(restarted)) == Set(expected), "\(label): the same after a restart (on: \(on(restarted)))")
            if expected.contains("claude") {
                let attempt = await ran(restarted, "sparse-\(index)")
                check(attempt.ran && attempt.sockets == 0, "\(label): Claude's saved on still works (ran \(attempt.ran))")
            } else {
                let attempt = await ran(restarted, "sparse-\(index)")
                check(!attempt.ran && attempt.sockets == 0, "\(label): unlisted or off Claude is refused, 0 sockets (ran \(attempt.ran), sockets \(attempt.sockets))")
            }
        }

        print("sections with a failure: \(failedSections.sorted())")
        print("BetaSafeDefaults3Tests: \(checks) checks, \(failures) failed")
        if failures > 0 { throw nativeFailure("BetaSafeDefaults3Tests: \(failures) of \(checks) checks failed") }
    }
}
