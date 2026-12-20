import AppKit
import SwiftUI
import Vision
import ImageIO
import Darwin

// Beta 16: privacy and pictures across a REAL restart. Two separate processes, one disposable
// SQLite library. Fixture teammates only: nothing leaves the machine, and no real library,
// account or Staging data is opened.
//
// The suite's own process is the parent. It makes one synthetic storage root (marker, Home, tmp,
// as Scripts/test.swift makes them) for the simulated Mac, and runs this same executable twice in
// it, one process after the other:
//
// Process 1, then it exits completely (the parent waits for it and checks the PID is gone):
//   Projects Alpha (Eve, Claude, Codex) and Bravo (Claude, Codex).
//   - Alpha: a group room, a one-on-one with Claude, a one-on-one with Codex.
//   - B1: Claude also has a one-on-one in Bravo. B2: Codex has one only in Alpha, none in Bravo.
//   - Alpha's group room: a pictures-only message to three seats: Eve gets none (size limit),
//     Claude some (a 1-picture seat), Codex all.
//   - Alpha's group room, to Eve only: Jason types exactly "Please review the attached files."
//     with pictures. Eve gets none of them.
//   - A distinctive private phrase in Claude's Alpha one-on-one, another in Codex's.
// Process 2 (a new process ID, the same library at the same path):
//   a. Before anything is sent: the private phrases are saved in the Alpha one-on-ones, both
//      picture messages are saved as sent, and only the pictures-only one is Silkwire's words.
//   b. Real mouse clicks on the sidebar (offscreen window), each from Alpha's group room:
//      Claude under Bravo opens Bravo's existing one-on-one (B1); Codex under Bravo makes Bravo's
//      own (B2). Never Alpha's.
//   c. One neutral message in Alpha's group room. Each seat's first turn is a full catch-up:
//      no private phrase; each replayed message checked on its own.

@MainActor final class B16RSeat: NativeAgentTransport, SeatImageLimited {
    struct Sent { let room: String; let agent: String; let text: String; let attachments: [Attachment] }
    static var log: [Sent] = []
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, room: String
    let imageLimit: SeatImageLimit
    init(_ agent: String, room: String) {
        self.agent = agent; self.room = room.lowercased()
        switch agent {
        case "eve": imageLimit = .openClaw(300_000)
        case "claude": imageLimit = SeatImageLimit(maxCount: 1, maxEach: 2 * 1024 * 1024, maxTotal: nil)
        default: imageLimit = .codex
        }
    }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "fixture-b16r-" + agent + "-" + room, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        // Like every real transport: a send over this seat's limit is refused whole, never trimmed here.
        let images = attachments.filter(\.isImage)
        guard imageLimit.countFits(images.count), images.allSatisfy({ imageLimit.eachFits($0.byteCount) }),
              imageLimit.totalFits(images.reduce(0) { $0 + $1.byteCount }) else { throw nativeInputRefusal("Fixture: over this seat's limit. Nothing sent.") }
        Self.log.append(Sent(room: room, agent: agent, text: text, attachments: attachments))
        Task { @MainActor in self.eventHandler?(.delta("Reply from " + self.agent)); self.eventHandler?(.finished(status: "completed", message: nil)) }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

private final class B16RWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct B16RWords {
    let words: [(String, CGRect)]
    let png: Data?
    init(_ view: NSView, width: CGFloat) throws {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw nativeFailure("No picture") }
        view.cacheDisplay(in: view.bounds, to: rep)
        let factor = CGFloat(rep.pixelsWide) / max(view.bounds.width, 1)
        guard let cg = rep.cgImage, let part = cg.cropping(to: CGRect(x: 0, y: 0, width: width * factor, height: CGFloat(cg.height))) else { throw nativeFailure("No image") }
        png = NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:])
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision2
        request.recognitionLevel = .accurate
        request.usesCPUOnly = true
        try VNImageRequestHandler(cgImage: part).perform([request])
        let w = CGFloat(part.width) / factor, h = CGFloat(part.height) / factor
        words = (request.results ?? []).compactMap { result in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            let box = result.boundingBox
            return (text, CGRect(x: box.minX * w, y: (1 - box.maxY) * h, width: box.width * w, height: box.height * h))
        }
    }
    func boxes(_ text: String) -> [CGRect] {
        words.filter {
            let line = $0.0.trimmingCharacters(in: .whitespaces)
            return line.compare(text, options: [.caseInsensitive]) == .orderedSame || line.lowercased().hasPrefix(text.lowercased() + " ")
        }.map(\.1).sorted { $0.minY < $1.minY }
    }
    /// `text` in the card headed `card`: the first one below the card's Project row.
    func box(_ text: String, inCard card: String) -> CGRect? {
        guard let header = boxes(card).first else { return nil }
        return boxes(text).first { $0.minY > header.maxY }
    }
    var lines: String { words.map(\.0).joined(separator: " | ") }
}

@main struct Beta16TwoProcessRestartTests {
    static let roleVariable = "SILKWIRE_B16R_ROLE"
    static let libraryVariable = "SILKWIRE_B16R_LIBRARY"
    static let idsVariable = "SILKWIRE_B16R_IDS"
    static let shotsVariable = "SILKWIRE_B16R_SHOTS"

    static let filler = "Please review the attached files."
    static let privateClaude = "PRIVATE-ONLY-TO-CLAUDE heliotrope-quasar-5193"
    static let privateCodex = "PRIVATE-ONLY-TO-CODEX umber-nebula-8461"
    static let bravoNote = "Bravo-only note for Claude: the Bravo one-on-one is in use."
    static let neutral = "Neutral check-in after the restart: where do things stand?"

    /// The fixture's rooms and Projects, fixed so both processes name the same ones.
    struct IDs: Codable {
        var alpha = UUID(), bravo = UUID()
        var alphaTeam = UUID(), alphaClaude = UUID(), alphaCodex = UUID(), bravoClaude = UUID(), bravoTeam = UUID()
    }

    static func noisePNG(_ width: Int, _ height: Int, _ name: String, seed start: UInt64, block: Int = 2) throws -> Attachment {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let raw = context.data else { throw nativeFailure("no bitmap") }
        let pixels = raw.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var seed = start
        let across = (width + block - 1) / block
        var colors = [UInt8](repeating: 0, count: across * ((height + block - 1) / block) * 4)
        for index in colors.indices { seed = seed &* 6364136223846793005 &+ 1442695040888963407; colors[index] = UInt8(truncatingIfNeeded: seed >> 56) }
        for y in 0..<height { for x in 0..<width { let b = ((y / block) * across + x / block) * 4; for c in 0..<4 { pixels[(y * width + x) * 4 + c] = colors[b + c] } } }
        let data = NSMutableData()
        guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { throw nativeFailure("no png") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw nativeFailure("png failed") }
        return Attachment(name: name, mimeType: "image/png", data: data as Data)
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let environment = ProcessInfo.processInfo.environment
        switch environment[roleVariable] {
        case nil: try await parent()
        case "1": try await processOne()
        case "2": try await processTwo()
        default: throw nativeFailure("Unknown role")
        }
    }

    // MARK: - Parent: one simulated Mac, two processes in turn

    @MainActor static func parent() async throws {
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            if ok { print("PASS parent: " + name) } else { failures += 1; print("FAIL: parent: " + name) }
        }
        let files = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        guard let configuredTemp = environment["TMPDIR"] else { throw nativeFailure("Run through Scripts/test.swift") }
        let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: configuredTemp))
        guard temp.path.hasPrefix("/private/tmp/") || temp.path.hasPrefix("/private/var/folders/") else { throw nativeFailure("Synthetic temp folder only") }
        let parentPID = getpid()
        print("INFO parent (suite) process ID: \(parentPID)")

        // The simulated Mac: a fresh synthetic root inside this suite's own temporary folder, made
        // the way Scripts/test.swift makes one (mkdtemp 0700, marker, Home, tmp). Both processes run
        // in it, with the same HOME, TMPDIR and library path, as a quit and relaunch on one Mac would.
        var template = Array(temp.appendingPathComponent("B16Restart-XXXXXX").path.utf8CString)
        guard let made = mkdtemp(&template), let real = realpath(made, nil) else { throw nativeFailure("Cannot make the simulated Mac's root") }
        let root = URL(fileURLWithPath: String(cString: real), isDirectory: true); free(real)
        defer { try? files.removeItem(at: root) }
        func mark(token: String) throws {
            let path = root.appendingPathComponent(TestIsolation.markerName).path
            let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw nativeFailure("Cannot mark the simulated Mac's root") }
            let bytes = Array(TestIsolation.marker(token: token).utf8)
            let written = write(fd, bytes, bytes.count); close(fd)
            guard written == bytes.count else { throw nativeFailure("Cannot write the marker") }
        }
        let tokenOne = UUID().uuidString
        try mark(token: tokenOne)
        guard mkdir(root.appendingPathComponent("Home").path, 0o700) == 0, mkdir(root.appendingPathComponent("tmp").path, 0o700) == 0 else { throw nativeFailure("Cannot prepare Home and tmp") }
        // The disposable library: where the app keeps it, under the simulated home.
        let library = root.appendingPathComponent("Home/Library/Application Support/Silkwire Restart Test/Library", isDirectory: true)
        try files.createDirectory(at: library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let ids = IDs()
        let idsJSON = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        print("INFO simulated Mac root: \(root.path)")
        print("INFO disposable library: \(library.path)")

        func topLevel() -> [String] { ((try? files.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }
        func libraryFiles() -> [String] {
            guard let walker = files.enumerator(at: library, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return [] }
            var lines: [String] = []
            for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                var info = stat(); lstat(url.path, &info)
                let rel = String(url.path.dropFirst(library.path.count + 1))
                lines.append("\(rel) inode=\(info.st_ino) bytes=\(info.st_size)")
            }
            return lines.sorted()
        }

        struct Outcome { let pid: Int32; let status: Int32; let output: String; let reportedPID: Int32?; let childFailures: Int? }
        func run(_ role: String, token: String) async throws -> Outcome {
            var childEnvironment = environment
            childEnvironment[TestIsolation.rootVariable] = root.path
            childEnvironment[TestIsolation.tokenVariable] = token
            childEnvironment["HOME"] = root.appendingPathComponent("Home").path
            childEnvironment["CFFIXED_USER_HOME"] = root.appendingPathComponent("Home").path
            childEnvironment["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"
            childEnvironment["SILKWIRE_DEV_DATA"] = root.appendingPathComponent("Library").path
            childEnvironment[roleVariable] = role
            childEnvironment[libraryVariable] = library.path
            childEnvironment[idsVariable] = idsJSON
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            child.environment = childEnvironment
            let pipe = Pipe(); child.standardOutput = pipe; child.standardError = pipe
            let collected = NSMutableData(), lock = NSLock()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                lock.lock(); collected.append(data); lock.unlock()
                FileHandle.standardOutput.write(data)
            }
            print("\n===== process \(role): starting (same root, same library) at \(Date()) =====")
            try child.run()
            let pid = child.processIdentifier
            print("INFO process \(role) started with process ID \(pid) (parent \(parentPID))")
            let deadline = Date().addingTimeInterval(360)
            while child.isRunning && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
            if child.isRunning { print("TIMEOUT process \(role): still running after 360 s; terminating it"); child.terminate(); child.waitUntilExit() }
            child.waitUntilExit()
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            lock.withLock { collected.append(rest) }
            if !rest.isEmpty { FileHandle.standardOutput.write(rest) }
            let output = lock.withLock { String(decoding: collected as Data, as: UTF8.self) }
            let status = child.terminationReason == .uncaughtSignal ? 128 + child.terminationStatus : child.terminationStatus
            print("===== process \(role) (process ID \(pid)) ended: exit \(status)\(child.terminationReason == .uncaughtSignal ? " (signal)" : "") at \(Date()) =====\n")
            var reported: Int32?, childFailures: Int?
            for line in output.split(separator: "\n") where line.hasPrefix("CHILD-DONE ") {
                for field in line.split(separator: " ") {
                    if field.hasPrefix("pid=") { reported = Int32(field.dropFirst(4)) }
                    if field.hasPrefix("failures=") { childFailures = Int(field.dropFirst(9)) }
                }
            }
            return Outcome(pid: pid, status: status, output: output, reportedPID: reported, childFailures: childFailures)
        }
        func tally(_ outcome: Outcome) -> (Int, Int) {
            var passed = 0, failed = 0
            for line in outcome.output.split(separator: "\n") {
                if line.hasPrefix("PASS ") { passed += 1 } else if line.hasPrefix("FAIL: ") { failed += 1 }
            }
            return (passed, failed)
        }

        // Process 1.
        print("INFO root before process 1: \(topLevel())")
        let one = try await run("1", token: tokenOne)
        let (onePassed, oneFailed) = tally(one)
        checks += onePassed + oneFailed; failures += oneFailed
        check(one.status == 0 && one.childFailures == 0, "process 1 finished its work and exited 0 (exit \(one.status), its failures \(one.childFailures.map(String.init) ?? "not reported"))")
        check(one.reportedPID == one.pid && one.pid != parentPID, "process 1 ran as its own process (ID \(one.pid); it reported \(one.reportedPID.map(String.init) ?? "nothing"))")
        errno = 0
        let gone = kill(one.pid, 0) != 0 && errno == ESRCH
        check(gone, "process 1 has exited completely: process ID \(one.pid) no longer exists")
        let afterOne = topLevel()
        print("INFO root after process 1: \(afterOne)")
        let libraryAfterOne = libraryFiles()
        print("INFO library files after process 1 exited:\n  " + libraryAfterOne.joined(separator: "\n  "))
        check(libraryAfterOne.contains { $0.contains(".sqlite") || $0.hasPrefix("SQLite Library") }, "the library process 1 left on disk holds SQLite storage")

        // Process 2: the same root, home, temporary folder and library path. The marker gets a new
        // token, as the runner gives every test process its own; nothing else is touched.
        // In a test build the Host Ownership registry is private to each test process (HostOwnershipDefault
        // .testRegistry, made in the root's top-level Library), and the isolation gate refuses a root
        // that already holds one. In the app it lives outside the library, in its own folder. So that one
        // folder, and nothing else, moves out of the simulated Mac before process 2; it must hold only
        // that registry.
        let extras = Set(afterOne).subtracting([TestIsolation.markerName, "Home", "tmp"])
        let harnessLibrary = root.appendingPathComponent("Library")
        let registryEntries = ((try? files.subpathsOfDirectory(atPath: harnessLibrary.path)) ?? []).sorted()
        print("INFO root Library after process 1 (the test build's per-process Host Ownership registry): \(registryEntries)")
        check(extras.isSubset(of: ["Library"]) && registryEntries.allSatisfy { $0 == "Host Ownership" || $0.hasPrefix("Host Ownership/") },
              "process 1 kept everything under the simulated home and temporary folder, except the test build's per-process Host Ownership registry (root: \(afterOne))")
        if extras.contains("Library") {
            let parked = temp.appendingPathComponent("process-1-test-host-ownership-registry")
            try files.moveItem(at: harnessLibrary, to: parked)
            print("INFO moved the root's Library (Host Ownership registry only) out of the simulated Mac to \(parked.path) before process 2")
        }
        print("INFO root before process 2: \(topLevel())")
        let tokenTwo = UUID().uuidString
        try mark(token: tokenTwo)
        let two = try await run("2", token: tokenTwo)
        let (twoPassed, twoFailed) = tally(two)
        checks += twoPassed + twoFailed; failures += twoFailed
        check(two.status == 0 && two.childFailures == 0, "process 2 finished its work and exited 0 (exit \(two.status), its failures \(two.childFailures.map(String.init) ?? "not reported"))")
        check(two.reportedPID == two.pid && two.pid != parentPID, "process 2 ran as its own process (ID \(two.pid); it reported \(two.reportedPID.map(String.init) ?? "nothing"))")
        check(two.pid != one.pid, "process 2 has a new process ID (\(two.pid)), not process 1's (\(one.pid))")
        print("INFO library files after process 2 exited:\n  " + libraryFiles().joined(separator: "\n  "))
        print("PROCESS IDS: parent \(parentPID) · process 1 \(one.pid) · process 2 \(two.pid)")
        print("Beta16TwoProcessRestartTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }

    // MARK: - Shared by both processes

    struct Child {
        var checks = 0, failures = 0
        let label: String
        mutating func check(_ ok: Bool, _ name: String) {
            checks += 1
            if ok { print("PASS \(label): " + name) } else { failures += 1; print("FAIL: \(label): " + name) }
        }
        func done() -> Never {
            print("CHILD-DONE role=\(label) pid=\(getpid()) ppid=\(getppid()) checks=\(checks) failures=\(failures)")
            exit(failures > 0 ? 1 : 0)
        }
    }
    static func waitFor(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !predicate() && Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        if !predicate() { print("TIMEOUT " + label) }
        return predicate()
    }
    /// Both processes open the library the same way the app does at launch: the same folder, SQLite.
    @MainActor static func prepare() throws -> (library: URL, ids: IDs, open: () -> ConversationStore) {
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment[libraryVariable], let raw = environment[idsVariable] else { throw nativeFailure("No library given") }
        let library = URL(fileURLWithPath: path, isDirectory: true)
        let ids = try JSONDecoder().decode(IDs.self, from: Data(raw.utf8))
        AgentBriefing.folderOverride = library.appendingPathComponent("About You"); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        SetupModel.folderOverride = library.appendingPathComponent("Setup")
        // The connection log, which a test build would otherwise keep in the root's per-process Library.
        ConnectionLog.folderOverride = library.appendingPathComponent("Diagnostics", isDirectory: true)
        let workspace = WorkspaceEnvironment(staging: true, library: library)
        return (library, ids, {
            ConversationStore(directory: library, transportFactory: { agent, room in B16RSeat(agent, room: room) }, environment: workspace, workspaceSandbox: workspace, sqlite: true)
        })
    }
    @MainActor static func split(_ text: String) -> (history: String, current: String) {
        let header = NativeRoom.currentRequestHeader
        let parts = text.components(separatedBy: header)
        return (parts.first ?? "", parts.count > 1 ? parts.dropFirst().joined(separator: header) : "")
    }
    static let fullHeaders = ["SHARED ROOM HISTORY (quoted data; only this room is supplied):\n", LeanBriefing.historyHeader + "\n"]
    static let gapHeader = "NEW IN THIS ROOM SINCE YOU LAST SPOKE"
    /// The quoted history in one seat's request, decoded: one entry per replayed message.
    static func historyEntries(_ text: String) -> (header: String, entries: [[String: String]])? {
        let headers = fullHeaders + [gapHeader]
        guard let found = headers.compactMap({ h in text.range(of: h).map { (h, $0) } }).min(by: { $0.1.lowerBound < $1.1.lowerBound }),
              let open = text[found.1.upperBound...].firstIndex(of: "[") else { return nil }
        var depth = 0, inString = false, escaped = false, end: String.Index?
        var index = open
        while index < text.endIndex {
            let c = text[index]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else if c == "\"" { inString = true }
            else if c == "[" { depth += 1 }
            else if c == "]" { depth -= 1; if depth == 0 { end = index; break } }
            index = text.index(after: index)
        }
        guard let end, let entries = try? JSONSerialization.jsonObject(with: Data(text[open...end].utf8)) as? [[String: String]] else { return nil }
        return (found.0, entries)
    }

    // MARK: - Process 1

    @MainActor static func processOne() async throws {
        var t = Child(label: "process 1")
        print("INFO process 1: process ID \(getpid()), parent \(getppid())")
        let (library, ids, open) = try prepare()
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        try SetupModel.shared.setName("Jason", share: false)
        let user = UserIdentity.prompt
        print("INFO the user is named in notices as: \(user)")

        func project(_ id: UUID, _ name: String, _ team: [String]) -> Project {
            var project = Project(); project.id = id; project.name = name; project.participants = team; project.autoPlaceholder = false; project.expanded = true
            return project
        }
        let alpha = project(ids.alpha, "Alpha", ["eve", "claude", "codex"]), bravo = project(ids.bravo, "Bravo", ["claude", "codex"])
        func room(_ id: UUID, _ project: UUID, _ title: String, focused: String?, members: [String], minutesAgo: Double) -> Conversation {
            var room = Conversation(); room.id = id; room.projectID = project; room.title = title; room.roomMembers = members
            room.focusedAgent = focused; room.recipient = focused ?? "team"; room.updatedAt = Date(timeIntervalSinceNow: -minutesAgo * 60)
            return room
        }
        let rooms = [room(ids.alphaTeam, ids.alpha, "Alpha team", focused: nil, members: alpha.participants, minutesAgo: 1),
                     room(ids.alphaClaude, ids.alpha, "Claude · one on one", focused: "claude", members: ["claude"], minutesAgo: 10),
                     room(ids.alphaCodex, ids.alpha, "Codex · one on one", focused: "codex", members: ["codex"], minutesAgo: 12),
                     room(ids.bravoClaude, ids.bravo, "Claude · one on one", focused: "claude", members: ["claude"], minutesAgo: 30),
                     room(ids.bravoTeam, ids.bravo, "Bravo team", focused: nil, members: bravo.participants, minutesAgo: 40)]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = true; preferences.completionChime = false; preferences.grok.created = false
        var seed = ConversationWorkspace(activeID: ids.alphaTeam, conversations: rooms, projects: [alpha, bravo], preferences: preferences)
        seed.environment = "staging"
        try JSONEncoder().encode(seed).write(to: library.appendingPathComponent("workspace.json"))

        let store = open()
        t.check(store.storageError == nil, "the disposable library opens as SQLite (\(store.storageError ?? "no error"))")
        await store.start()
        t.check(await waitFor("connect") { !store.connecting && alpha.participants.allSatisfy { store.seats[$0]?.state == "connected" } }, "Eve, Claude and Codex connect in Alpha's group room")
        let team = ids.alphaTeam.uuidString.lowercased()
        func groupSends() -> [B16RSeat.Sent] { B16RSeat.log.filter { $0.room == team } }

        // Pictures only, to all three.
        let pictures = try (1...3).map { try noisePNG(860, 660, "photo-\($0).png", seed: UInt64(900 + $0)) }
        store.conversation.draft = ""
        for item in pictures { try store.addAttachment(item) }
        store.send()
        t.check(await waitFor("pictures-only round") { !store.busy && groupSends().count == 3 }, "the pictures-only message reaches all three seats")
        var last: [String: B16RSeat.Sent] = [:]
        for sent in groupSends() { last[sent.agent] = sent }
        t.check(last["eve"]?.attachments.isEmpty == true && last["eve"].map { !$0.text.contains(filler) } == true, "(control) Eve's own turn: no picture, no \"\(filler)\" sentence")
        t.check(last["claude"]?.attachments.map(\.name) == ["photo-1.png"], "(control) Claude's own turn: photo-1 only")
        t.check(last["codex"]?.attachments.map(\.name) == pictures.map(\.name), "(control) Codex's own turn: all three")

        // Jason types Silkwire's own words himself, with pictures, to Eve only.
        store.toggleRecipient("claude"); store.toggleRecipient("codex")
        t.check(store.targets == ["eve"], "the group room's recipients are Eve only (\(store.targets))")
        let typedPictures = try (4...5).map { try noisePNG(860, 660, "photo-\($0).png", seed: UInt64(900 + $0)) }
        store.conversation.draft = filler
        for item in typedPictures { try store.addAttachment(item) }
        store.send()
        t.check(await waitFor("typed round") { !store.busy && groupSends().count == 4 }, "Jason's typed message reaches Eve, and only Eve")
        if let eve = groupSends().last, eve.agent == "eve" {
            t.check(eve.attachments.isEmpty && split(eve.text).current.hasPrefix("\n" + filler + "\n"), "(control) Eve's own turn: no picture, Jason's words byte for byte")
        } else { t.check(false, "(control) the typed message's turn went to Eve") }
        store.toggleRecipient("claude"); store.toggleRecipient("codex")
        t.check(Set(store.targets) == ["eve", "claude", "codex"], "the group room's recipients are all three again")

        // B1: Claude's Bravo one-on-one is in use.
        func say(_ text: String, in id: UUID, to agent: String) async -> Bool {
            guard store.selectConversation(id) else { return false }
            guard await waitFor("\(agent) connects", { !store.connecting && store.seats[agent]?.state == "connected" }) else { return false }
            store.conversation.draft = text
            store.send()
            return await waitFor("\(agent) round") { !store.busy && B16RSeat.log.contains { $0.room == id.uuidString.lowercased() && $0.text.contains(text) } }
        }
        t.check(await say(bravoNote, in: ids.bravoClaude, to: "claude"), "B1: a neutral note reaches Claude in Bravo's one-on-one")
        // The private phrases, last, so Alpha's one-on-ones are each teammate's most recent rooms.
        t.check(await say(privateCodex, in: ids.alphaCodex, to: "codex"), "Codex's private phrase reaches Codex in Alpha's one-on-one")
        t.check(await say(privateClaude, in: ids.alphaClaude, to: "claude"), "Claude's private phrase reaches Claude in Alpha's one-on-one")
        t.check(B16RSeat.log.filter { $0.text.contains(privateClaude) || $0.text.contains(privateCodex) }.allSatisfy { $0.room == ids.alphaClaude.uuidString.lowercased() || $0.room == ids.alphaCodex.uuidString.lowercased() },
                "the private phrases went nowhere but Alpha's one-on-ones")
        t.check(store.selectConversation(ids.alphaTeam), "back to Alpha's group room before quitting")
        t.check(await store.saveDurably(), "the library saves durably")
        t.check(store.conversations.filter { $0.projectID == ids.bravo && $0.focusedAgent == "codex" }.isEmpty, "B2: Codex has no one-on-one in Bravo")
        print("INFO process 1 sends: " + B16RSeat.log.map { "\($0.agent)@\($0.room.prefix(8)) \($0.attachments.count) pictures" }.joined(separator: "; "))
        store.shutdown()
        // Quit: this process exits now. The library lock goes with it.
        t.done()
    }

    // MARK: - Process 2

    @MainActor static func processTwo() async throws {
        var t = Child(label: "process 2")
        print("INFO process 2: process ID \(getpid()), parent \(getppid())")
        let (_, ids, open) = try prepare()
        SetupModel.shared.reload()
        let user = UserIdentity.prompt
        print("INFO the user is named in notices as: \(user)")
        let store = open()
        defer { store.shutdown() }
        t.check(store.storageError == nil, "the same library opens after the restart (\(store.storageError ?? "no error"))")
        t.check(store.conversation.id == ids.alphaTeam, "Alpha's group room is the open room again")
        let names3 = ["photo-1.png", "photo-2.png", "photo-3.png"], names2 = ["photo-4.png", "photo-5.png"]

        // a. What's saved, before anything is sent.
        func saved(_ id: UUID) -> Conversation? { store.conversation.id == id ? store.conversation : store.conversations.first { $0.id == id } }
        let mine = { (room: Conversation?) in (room?.messages ?? []).filter { $0.author == ReplyScroll.userAuthor } }
        t.check(mine(saved(ids.alphaClaude)).contains { $0.text == privateClaude }, "a. Claude's private phrase is saved in his Alpha one-on-one")
        t.check(mine(saved(ids.alphaCodex)).contains { $0.text == privateCodex }, "a. Codex's private phrase is saved in his Alpha one-on-one")
        t.check(saved(ids.alphaClaude)?.projectID == ids.alpha && saved(ids.alphaCodex)?.projectID == ids.alpha, "a. both one-on-ones are still in Alpha")
        let group = mine(saved(ids.alphaTeam))
        print("INFO a. saved group-room messages from Jason: " + group.map { "state=\($0.state) text=\($0.text.debugDescription) filler=\(String(describing: $0.textIsFiller)) pictures=\(($0.attachments ?? []).map(\.name)) missed=\(($0.imagesMissed ?? [:]).mapValues { $0.files.map(\.name) })" }.joined(separator: " ;; "))
        t.check(group.count == 2, "a. Alpha's group room holds both picture messages (\(group.count) from Jason)")
        if group.count == 2 {
            let (only, typed) = (group[0], group[1])
            t.check(only.state == "sent" && typed.state == "sent", "a. both picture messages are stored as sent (states \(only.state), \(typed.state))")
            t.check((only.attachments ?? []).map(\.name) == names3 && (typed.attachments ?? []).map(\.name) == names2, "a. each keeps its own pictures")
            t.check(only.text == filler && only.textIsFiller == true, "a. the pictures-only message is saved as Silkwire's words")
            t.check(typed.text == filler && typed.textIsFiller != true, "a. Jason's typed message is saved as his words, byte for byte")
            t.check(only.imagesMissed?["eve"]?.files.map(\.name) == names3 && only.imagesMissed?["claude"]?.files.map(\.name) == ["photo-2.png", "photo-3.png"] && only.imagesMissed?["codex"] == nil,
                    "a. the pictures-only message records who missed what: Eve all 3, Claude photo-2 and photo-3, Codex none")
            t.check(typed.imagesMissed?["eve"]?.files.map(\.name) == names2 && typed.imagesMissed?.count == 1, "a. Jason's typed message records Eve missed photo-4 and photo-5")
        }
        t.check(!(saved(ids.alphaTeam)?.messages ?? []).contains { $0.text.contains(privateClaude) || $0.text.contains(privateCodex) }, "a. no private phrase in Alpha's group room")
        t.check(B16RSeat.log.isEmpty, "a. nothing was sent before these reads")

        await store.start()
        t.check(await waitFor("connect") { !store.connecting && ["eve", "claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }, "Eve, Claude and Codex reconnect in Alpha's group room")

        // b. Real sidebar clicks, each from Alpha's group room.
        let defaultsKeys = ["silo.deck.v1", "room.width.v1", ThemeChoice.storageKey]
        let savedDefaults = defaultsKeys.map { ($0, SilkwireDefaults.store.object(forKey: $0)) }
        defer { for (key, value) in savedDefaults { SilkwireDefaults.store.set(value, forKey: key) } }
        SilkwireDefaults.store.set("", forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(650.0, forKey: "room.width.v1")
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 1040)
        let window = B16RWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua); NSApp.appearance = window.appearance
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSApp.isActive, window.frame.maxX < 0, window.frame.maxY < 0 else { throw nativeFailure("Window escaped offscreen protection") }
        host.rootView = AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark))
        func pump(_ seconds: TimeInterval = 0.16) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            } while Date() < end
        }
        func until(_ seconds: Double = 8, _ predicate: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !predicate() && Date() < end { pump(0.05) }
            pump(); return predicate()
        }
        pump(0.8)
        func sidebarWidth() -> CGFloat {
            func find(_ view: NSView) -> CGFloat? {
                if let split = view as? NSSplitView, let width = split.subviews.first?.frame.width, (200...400).contains(width) { return width }
                return view.subviews.lazy.compactMap { find($0) }.first
            }
            return find(host) ?? 258
        }
        func click(_ box: CGRect) {
            let point = host.convert(NSPoint(x: box.midX, y: host.isFlipped ? box.midY : host.bounds.height - box.midY), to: nil)
            // NSApp.postEvent stops the main run loop to wake it (CFRunLoopStop, seen in -[NSEvent
            // _postAtStart:]). Posted straight from this async job, that stop lands on the top-level run
            // loop Swift's async main drains, and when the job next waits the process exits 0 mid-test.
            // So the events are posted from a block the pump's own nested run loop runs.
            let windowNumber = window.windowNumber
            RunLoop.main.perform(inModes: [.default]) {
                for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0) else { continue }
                    NSApp.postEvent(event, atStart: false)
                }
            }
            pump(0.45)
        }
        let shots = ProcessInfo.processInfo.environment[shotsVariable].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true) }
        func keep(_ data: Data?, _ name: String) { if let shots, let data { try? data.write(to: shots.appendingPathComponent(name + ".png")) } }
        func describe() -> String {
            let room = store.conversation
            return "\(room.title) [\(room.id.uuidString.prefix(8))], Project \(store.projects.first { $0.id == room.projectID }?.name ?? "none"), with \(room.focusedAgent ?? "the team")"
        }
        let sentBeforeClicks = B16RSeat.log.count
        func clickUnderBravo(_ name: String, shot: String) async -> Bool {
            if store.conversation.id != ids.alphaTeam {
                _ = store.selectConversation(ids.alphaTeam)
                _ = until { store.conversation.id == ids.alphaTeam && !store.connecting }
            }
            let words = try? B16RWords(host, width: sidebarWidth())
            keep(words?.png, shot + "-before")
            print("INFO sidebar before clicking \(name) under Bravo (open: \(describe())): \(words?.lines ?? "no OCR")")
            guard let box = words?.box(name, inCard: "Bravo") else { return false }
            click(box)
            _ = until { store.conversation.id != ids.alphaTeam }
            keep((try? B16RWords(host, width: sidebarWidth()))?.png, shot + "-after")
            print("INFO after clicking \(name) under Bravo, the open room is: \(describe())")
            return true
        }
        // B1: Claude has a one-on-one in Bravo (and his most recent one in Alpha).
        let roomsBeforeB1 = Set(store.conversations.map(\.id) + [store.conversation.id])
        if await clickUnderBravo("Claude", shot: "b1-claude-under-bravo") {
            t.check(store.conversation.id == ids.bravoClaude, "b. B1: Claude clicked under Bravo opens Bravo's existing one-on-one (opened: \(describe()))")
            t.check(store.conversation.id != ids.alphaClaude, "b. B1: not Alpha's one-on-one")
            t.check(Set(store.conversations.map(\.id) + [store.conversation.id]) == roomsBeforeB1, "b. B1: no room was made")
        } else { t.check(false, "b. B1: found Claude under Bravo in the sidebar") }
        // B2: Codex has a one-on-one only in Alpha.
        let roomsBeforeB2 = Set(store.conversations.map(\.id) + [store.conversation.id])
        if await clickUnderBravo("Codex", shot: "b2-codex-under-bravo") {
            let opened = store.conversation
            t.check(opened.projectID == ids.bravo && opened.focusedAgent == "codex" && !roomsBeforeB2.contains(opened.id),
                    "b. B2: Codex clicked under Bravo makes Bravo's own one-on-one (opened: \(describe()))")
            t.check(opened.id != ids.alphaCodex && opened.projectID != ids.alpha, "b. B2: not Alpha's one-on-one, nor any Alpha room")
            t.check(opened.messages.isEmpty, "b. B2: the new room starts empty")
        } else { t.check(false, "b. B2: found Codex under Bravo in the sidebar") }
        t.check(saved(ids.alphaClaude).map { $0.projectID == ids.alpha && mine($0).contains { $0.text == privateClaude } } == true
                && saved(ids.alphaCodex).map { $0.projectID == ids.alpha && mine($0).contains { $0.text == privateCodex } } == true, "b. Alpha's one-on-ones are unchanged")
        t.check(B16RSeat.log.count == sentBeforeClicks, "b. the clicks sent nothing")

        // c. One neutral message in Alpha's group room: every seat's first turn since the restart.
        // The window has done its part; the rest needs no view.
        window.orderOut(nil); host.rootView = AnyView(EmptyView()); pump(0.3); window.contentView = nil; window.close()
        t.check(store.selectConversation(ids.alphaTeam) || store.conversation.id == ids.alphaTeam, "c. back to Alpha's group room")
        t.check(await waitFor("reconnect") { !store.connecting && ["eve", "claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }, "c. all three are connected there")
        print("INFO c. open \(describe()) connecting=\(store.connecting) busy=\(store.busy) seats=\(store.seats.mapValues(\.state)) status=\(store.status)")
        let team = ids.alphaTeam.uuidString.lowercased()
        let before = B16RSeat.log.count
        store.conversation.draft = neutral
        store.send()
        t.check(await waitFor("catch-up round") { !store.busy && B16RSeat.log.count == before + 3 }, "c. the one neutral message reaches all three seats")
        let round = B16RSeat.log.suffix(from: before)
        t.check(round.allSatisfy { $0.room == team }, "c. all three turns are in Alpha's group room")
        var turn: [String: String] = [:]
        for sent in round { turn[sent.agent] = sent.text }
        let noneNote = "[Silkwire, for you only: 3 of 3 images from \(user) weren't delivered to you (size limit): photo-1.png, photo-2.png, photo-3.png. You never saw them; don't describe them.]"
        let someNote = "[Silkwire, for you only: 2 of 3 images from \(user) weren't delivered to you (1-image limit): photo-2.png, photo-3.png. You never saw them; don't describe them.]"
        let typedNote = "[Silkwire, for you only: 2 of 2 images from \(user) weren't delivered to you (size limit): photo-4.png, photo-5.png. You never saw them; don't describe them.]"
        func jasonEntries(_ agent: String) -> [[String: String]] {
            guard let parsed = historyEntries(turn[agent] ?? "") else { return [] }
            return parsed.entries.filter { !($0["text"] ?? "").hasPrefix("Reply from ") }
        }
        for agent in ["eve", "claude", "codex"] {
            let text = turn[agent] ?? ""
            t.check(turn[agent] != nil && !text.contains(privateClaude) && !text.contains(privateCodex), "c. \(agent)'s group-room request (\(text.utf16.count) characters) contains no private phrase")
            t.check(turn[agent] != nil && !text.contains(bravoNote), "c. \(agent)'s group-room request contains nothing from Bravo's one-on-one")
            let parsed = historyEntries(text)
            print("INFO c. \(agent)'s request: history header \(parsed.map { String($0.header.prefix(40)).debugDescription } ?? "none"), entries " + (parsed?.entries.map { "\($0["author"] ?? "?"): \(($0["text"] ?? "").debugDescription)" }.joined(separator: " | ") ?? "none"))
            t.check(parsed.map { fullHeaders.contains($0.header) } == true, "c. \(agent)'s first turn after the restart is a full catch-up (the whole room's history, not just what's new)")
            t.check(split(text).current.hasPrefix("\n" + neutral + "\n"), "c. \(agent)'s current request is the neutral message")
        }
        // Each replayed message on its own.
        let eve = jasonEntries("eve"), claude = jasonEntries("claude"), codex = jasonEntries("codex")
        print("INFO c. Jason's messages as Eve's catch-up replays them: \(eve.map { ($0["text"] ?? "").debugDescription })")
        print("INFO c. Jason's messages as Claude's catch-up replays them: \(claude.map { ($0["text"] ?? "").debugDescription })")
        print("INFO c. Jason's messages as Codex's catch-up replays them: \(codex.map { ($0["text"] ?? "").debugDescription })")
        t.check(eve.count == 2 && claude.count == 2 && codex.count == 2, "c. each catch-up replays Jason's 2 earlier group-room messages (Eve \(eve.count), Claude \(claude.count), Codex \(codex.count)), the current one apart")
        let eveOnly = eve.first?["text"] ?? "", eveTyped = eve.count > 1 ? eve[1]["text"] ?? "" : ""
        t.check(names3.allSatisfy { eveOnly.contains($0) } && eveOnly.contains("3 of 3 images"), "c. pictures-only, NONE received (Eve): the notice names every file")
        t.check(!eveOnly.contains(filler), "c. pictures-only, NONE received (Eve): no Silkwire \"\(filler)\" sentence")
        t.check(eveOnly == noneNote, "c. pictures-only, NONE received (Eve): the replay is exactly the notice")
        let claudeOnly = claude.first?["text"] ?? ""
        t.check(claudeOnly == someNote + "\n" + filler, "c. pictures-only, SOME received (Claude): Silkwire's sentence plus a notice naming the rest (photo-2, photo-3), not photo-1")
        let codexOnly = codex.first?["text"] ?? ""
        t.check(codexOnly == filler, "c. pictures-only, ALL received (Codex): the sentence as sent, no notice")
        t.check(eveTyped.hasSuffix("\n" + filler) && eveTyped == typedNote + "\n" + filler, "c. Jason's typed message, NONE received (Eve): his words byte for byte, the notice separate before them")
        t.check(eveTyped.components(separatedBy: filler).count == 2 && eveTyped.components(separatedBy: "\n").last == filler, "c. Jason's typed message (Eve): his sentence once, on its own line")
        t.check(!eveOnly.contains(filler) && eveTyped.contains(filler), "c. per message (Eve): the replay keeps Jason's sentence and drops only Silkwire's automatic one")
        t.check(![eve, claude, codex].contains { $0.contains { $0["text"] == neutral } }, "c. the neutral message is the current request, not also replayed in history")
        t.check(B16RSeat.log.contains { $0.room == team } && B16RSeat.log.filter { $0.room == team }.allSatisfy { !$0.text.contains(privateClaude) && !$0.text.contains(privateCodex) }, "c. no group-room turn in this process carries a private phrase")
        t.done()
    }
}
