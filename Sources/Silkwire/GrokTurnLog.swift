import Foundation
import AppKit
import Darwin

/// grok-latency-2 (Dec 1): one small timing record per Grok turn, Staging only.
///
/// - Where: the Staging library's `Logs/Grok Turns/`, one file per turn
///   (`<UTC time>-<request ID>.jsonl`). Only the newest `keep` records are kept.
/// - What: the request ID, then one JSON line per event: its name and the milliseconds since the
///   turn started. A few events carry a short label (a status, a step kind, an outcome). Event
///   names are exactly the `Event` cases; label names are exactly the `labels` keys, each with its
///   own allowed values. Anything else is dropped before it's queued, so prompt text, replies,
///   file names, paths and credentials can't be written, even by mistake.
/// - When: each event is appended as it happens, in its own write, so a turn that is killed,
///   timed out or never gets a first word still leaves everything up to that point.
/// - Cost to the reply: the caller only reads the clock and queues a line. Files are created,
///   written, pruned and read on one serial background queue, in order. Nothing on the reply's
///   path, and nothing on the main thread, waits for the disk.
///
/// grok-latency-3 (Dec 1): file safety. Every file operation is made relative to the folder
/// opened as `<library>` → `Logs` → `Grok Turns`, each step refusing a link (`O_NOFOLLOW`), so
/// nothing is ever written, removed or read outside that folder. Cleanup and Copy touch only
/// regular files the logger made: a record-shaped name, not a link (symbolic or hard), owned by
/// this user, and starting with this logger's own `turn_start` line for the request in its name.
/// Folders, links and other files there are never removed or read. Copy checks every field of
/// every line again and leaves out any line not in the exact form written here.
///
/// grok-latency-4 (Dec 1): one file per turn. The turn keeps the file its `turn_start` line
/// created open, and appends only to that file, only while `Grok Turns/<its name>` still is that
/// file. If the record can't be created, its first line can't be written, the folder can't be
/// opened, or the name now holds something else, logging stops for that turn: nothing is
/// written anywhere, a replacement is left untouched, and no later event opens anything by name
/// (so a planted FIFO can't hold the log queue, and Copy and timing never wait on it).
@MainActor final class GrokTurnLog {
    /// Every event Silkwire writes. Writing and copying accept these exact names and no others.
    enum Event: String, CaseIterable {
        case turn_start
        case helper_prepare_start, helper_reused, helper_launch_start, helper_launch_end, session_ready, helper_ready, helper_failed
        case model_check_start, model_check_end, model_check_skipped
        case option_start, option_end, settings_applied
        case sent_to_helper, send_failed, helper_status, helper_first_progress, first_text
        case step_start, step_end, step_handed_off
        case reply_timed_out, reply_finished, posted
        case record_full
    }
    /// The labels an event may carry, and what each may hold. Nil: any `[a-z0-9_]{1,32}` word
    /// (a run status, or the teammate's id on `turn_start`).
    nonisolated static let labels: [String: Set<String>?] = [
        "agent": nil,
        "status": nil,
        "dispatch": Set((1...999).map(String.init)),
        "ok": ["true", "false"],
        "kind": ["project_read", "project_work", "web", "computer"],
        "reason": ["no_model", "list_known", "asked_this_connection"],
        "outcome": ["ok", "empty", "failed", "timed_out", "not_run"],
        "mode": ["launch", "reconnect"],
        "how": ["kept", "resumed", "new"],
        "option": ["model", "reasoning_effort"],
        "limit": ["idle", "turn"],
    ]
    nonisolated static let folderPath = ["Logs", "Grok Turns"]
    static let folderName = folderPath.joined(separator: "/")
    nonisolated static let keep = 50
    /// A runaway turn can't grow its file without bound (a turn has at most a few dozen events).
    static let maxEvents = 400
    /// Copy reads at most this much (400 events are about 40 KB).
    nonisolated static let maxRecordBytes = 256 * 1024
    nonisolated static let queue = DispatchQueue(label: "app.silkwire.grok-turn-log", qos: .utility)
    #if SILKWIRE_TEST_HARNESS
    /// Test builds: a synthetic library (records go in its `Logs/Grok Turns/`), or no record.
    static var libraryForTesting: URL?
    /// Holds every write this long on the background queue (proves the reply doesn't wait).
    nonisolated(unsafe) static var writeDelayForTesting: TimeInterval = 0
    #endif
    /// The library the records live under. Nil when this isn't a Staging library: no record.
    static var library: URL? {
        #if SILKWIRE_TEST_HARNESS
        return libraryForTesting.map { TestIsolation.admit($0, "Grok turn timing") }
        #else
        let environment = WorkspaceEnvironment.current
        guard environment.staging else { return nil }
        return environment.library
        #endif
    }
    static var folder: URL? { library.map { $0.appendingPathComponent(folderName, isDirectory: true) } }

    /// One turn's record file, used only on `queue`: the file this turn created, kept open so
    /// later events go to that file and no other. Closed when logging stops or the turn is done.
    final class RecordFile: @unchecked Sendable {
        let name: String
        private(set) var fd: Int32 = -1
        private(set) var stopped = false
        init(name: String) { self.name = name }
        func adopt(_ fd: Int32) { self.fd = fd }
        /// Logging stops for this turn; nothing more is written for it.
        func stop() { if fd >= 0 { close(fd) }; fd = -1; stopped = true }
        deinit { if fd >= 0 { close(fd) } }
    }

    let requestID: String
    let name: String
    private let libraryPath: String
    private let file: RecordFile
    private let began = ContinuousClock.now
    private var once: Set<String> = []
    private var count = 0

    private init(requestID: String, name: String, libraryPath: String) {
        self.requestID = requestID; self.name = name; self.libraryPath = libraryPath; self.file = RecordFile(name: name)
    }

    /// Starts this turn's record with its `turn_start` line. Nil outside Staging or for an
    /// ID that isn't a request UUID.
    static func begin(requestID: String, agent: String) -> GrokTurnLog? {
        guard let library, let id = UUID(uuidString: requestID)?.uuidString.lowercased() else { return nil }
        let log = GrokTurnLog(requestID: id, name: Self.stamp.string(from: Date()) + "-" + id + ".jsonl", libraryPath: library.path)
        var header: [String: Any] = ["ms": 0, "event": Event.turn_start.rawValue, "request": id, "at": Self.iso.string(from: Date())]
        if let label = value(agent, for: "agent") { header["agent"] = label }
        guard let line = try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]) else { return nil }
        let file = log.file, path = log.libraryPath
        log.count = 1
        queue.async {
            #if SILKWIRE_TEST_HARNESS
            if writeDelayForTesting > 0 { Thread.sleep(forTimeInterval: writeDelayForTesting) }
            #endif
            guard let folder = openFolder(path, create: true) else { file.stop(); return }
            defer { close(folder) }
            // The header creates the file (O_EXCL, no link followed, never waits): a record is
            // always a file this logger made. Anything already at the name stays as it is.
            let fd = openat(folder, file.name, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard fd >= 0 else { file.stop(); return }
            file.adopt(fd)
            guard append(line, to: file, in: folder) else {
                // The first line didn't go in: remove the file this turn made (only if the name
                // still holds it), and stop.
                if let made = ownRegularFile(fd) { removeIfStill(file.name, made, in: folder) }
                file.stop(); return
            }
            prune(folder, keeping: file.name)
        }
        return log
    }

    /// One event, appended now. Labels outside their allowed names or values are left out.
    func record(_ event: Event, _ fields: [String: String] = [:]) { record(named: event.rawValue, fields) }
    /// The one way in: refuses any name that isn't exactly one of Silkwire's events.
    func record(named event: String, _ fields: [String: String] = [:]) {
        guard let name = Event(rawValue: event), name != .turn_start, count < Self.maxEvents else { return }
        let ms = Int((ContinuousClock.now - began) / .milliseconds(1))
        var object: [String: Any] = ["ms": ms, "event": name.rawValue]
        for (key, value) in fields where key != "agent" { if let v = Self.value(value, for: key) { object[key] = v } }
        count += 1
        if count == Self.maxEvents { object = ["ms": ms, "event": Event.record_full.rawValue] }
        guard let line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        let file = self.file, path = libraryPath
        Self.queue.async {
            guard !file.stopped else { return }
            #if SILKWIRE_TEST_HARNESS
            if Self.writeDelayForTesting > 0 { Thread.sleep(forTimeInterval: Self.writeDelayForTesting) }
            #endif
            guard let folder = Self.openFolder(path, create: false) else { file.stop(); return }
            defer { close(folder) }
            if !Self.append(line, to: file, in: folder) { file.stop() }
        }
    }
    /// The first time only, per key (a first status or first text per dispatch).
    func recordOnce(_ key: String, _ event: Event, _ fields: [String: String] = [:]) {
        guard once.insert(key).inserted else { return }
        record(event, fields)
    }

    nonisolated static func safe(_ text: String) -> String? {
        guard (1...32).contains(text.utf8.count), text.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) else { return nil }
        return text
    }
    /// A label's value, if that label exists and the value is one it allows.
    nonisolated static func value(_ text: String, for key: String) -> String? {
        guard let allowed = labels[key], let word = safe(text) else { return nil }
        if let allowed, !allowed.contains(word) { return nil }
        return word
    }

    // MARK: Files, all relative to the opened folder

    /// Opens `<library>/Logs/Grok Turns` one step at a time, refusing a link or a non-folder at
    /// either step. With `create`, makes a missing step (0700). Nil: no folder to use.
    nonisolated static func openFolder(_ libraryPath: String, create: Bool) -> Int32? {
        var fd = open(libraryPath, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        for step in folderPath {
            if create { _ = mkdirat(fd, step, 0o700) }
            let next = openat(fd, step, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }
    /// Whether an open file is one this logger could have made: a regular file, one name only
    /// (not hard-linked), owned by this user.
    nonisolated private static func ownRegularFile(_ fd: Int32) -> stat? {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid() else { return nil }
        return info
    }
    /// One write per event, to the file this turn created and nothing else: only if it is still
    /// a regular, single-name file of this user's, and `Grok Turns/<its name>` (not following a
    /// link) is that same file. False: nothing was written, or the line didn't go in whole.
    nonisolated private static func append(_ line: Data, to file: RecordFile, in folder: Int32) -> Bool {
        guard file.fd >= 0, let mine = ownRegularFile(file.fd) else { return false }
        var there = stat()
        guard fstatat(folder, file.name, &there, AT_SYMLINK_NOFOLLOW) == 0, there.st_dev == mine.st_dev, there.st_ino == mine.st_ino else { return false }
        var data = line; data.append(10)
        return data.withUnsafeBytes { Darwin.write(file.fd, $0.baseAddress, $0.count) } == data.count
    }
    /// Removes `name` only if it still is the file checked (same device and inode, regular, one
    /// name). `unlinkat` never follows a link and can't remove a folder.
    nonisolated private static func removeIfStill(_ name: String, _ info: stat, in folder: Int32) {
        var now = stat()
        guard fstatat(folder, name, &now, AT_SYMLINK_NOFOLLOW) == 0, now.st_dev == info.st_dev, now.st_ino == info.st_ino,
              now.st_mode & S_IFMT == S_IFREG, now.st_nlink == 1 else { return }
        _ = unlinkat(folder, name, 0)
    }
    nonisolated static func isRecordName(_ name: String) -> Bool { requestID(inRecordName: name) != nil }
    /// `<yyyyMMdd>-<HHmmssSSS>-<uuid>.jsonl` → the lowercased uuid.
    nonisolated private static func requestID(inRecordName name: String) -> String? {
        let parts = name.split(separator: "-", maxSplits: 2)
        guard parts.count == 3, parts[0].count == 8, parts[1].count == 9, parts[0].allSatisfy(\.isASCII), parts[0].allSatisfy(\.isNumber),
              parts[1].allSatisfy(\.isASCII), parts[1].allSatisfy(\.isNumber), name.hasSuffix(".jsonl") else { return nil }
        let id = String(parts[2].dropLast(".jsonl".count))
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id else { return nil }
        return id
    }
    nonisolated private static func names(in folder: Int32) -> [String] {
        let copy = dup(folder)
        guard copy >= 0, let dir = fdopendir(copy) else { if copy >= 0 { close(copy) }; return [] }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
    /// Opens a record for reading only if it is a file this logger made (see `ownRegularFile`)
    /// and begins with its `turn_start` line for the request in its name. Returns the open file
    /// and its identity; the caller closes it.
    nonisolated private static func openRecord(_ name: String, in folder: Int32) -> (fd: Int32, info: stat)? {
        guard let id = requestID(inRecordName: name) else { return nil }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard let info = ownRegularFile(fd), info.st_size > 0, info.st_size <= maxRecordBytes else { close(fd); return nil }
        var head = [UInt8](repeating: 0, count: 1024)
        let got = pread(fd, &head, head.count, 0)
        guard got > 0, let end = head[..<got].firstIndex(of: 10),
              let object = try? JSONSerialization.jsonObject(with: Data(head[..<end])) as? [String: Any],
              check(object, request: id, header: true) else { close(fd); return nil }
        return (fd, info)
    }
    /// Keeps the newest `keep` records (names sort by time). Removes only records this logger
    /// made; folders, links and other files in the folder are never touched.
    nonisolated private static func prune(_ folder: Int32, keeping current: String) {
        var records: [(name: String, info: stat)] = []
        for name in names(in: folder) where isRecordName(name) {
            guard let (fd, info) = openRecord(name, in: folder) else { continue }
            close(fd); records.append((name, info))
        }
        records.sort { $0.name < $1.name }
        guard records.count > keep else { return }
        for record in records.prefix(records.count - keep) where record.name != current {
            // Still the same file that was checked (not swapped for a link or another file)?
            removeIfStill(record.name, record.info, in: folder)
        }
    }

    // MARK: Copy timing for this reply

    /// Checks one line of a record field by field: exact event names, an elapsed time, label
    /// names and values it may carry, and on the first line the request and start time.
    nonisolated static func check(_ object: [String: Any], request: String, header: Bool) -> Bool {
        guard let event = object["event"] as? String, let name = Event(rawValue: event), (name == .turn_start) == header,
              let ms = object["ms"] as? NSNumber, CFGetTypeID(ms) != CFBooleanGetTypeID(), ms.doubleValue == Double(ms.int64Value),
              (0...604_800_000).contains(ms.int64Value) else { return false }
        for (key, raw) in object where key != "event" && key != "ms" {
            if header && key == "request" { guard raw as? String == request else { return false }; continue }
            if header && key == "at" {
                let parser = ISO8601DateFormatter(); parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                guard let at = raw as? String, at.utf8.count <= 40, parser.date(from: at) != nil else { return false }; continue
            }
            guard header == (key == "agent"), let text = raw as? String, value(text, for: key) == text else { return false }
        }
        return !header || (ms.int64Value == 0 && object["request"] != nil && object["at"] != nil)
    }
    enum Copied: Equatable { case none, refused, text(String) }
    /// Reads one reply's record on the log queue, after every write already queued for it.
    nonisolated static func readRecord(_ id: String, libraryPath: String) -> Copied {
        guard let folder = openFolder(libraryPath, create: false) else {
            // A missing folder means no record yet; anything else in its place (a link) is refused.
            var probe = stat(), path = libraryPath
            for step in folderPath {
                path += "/" + step
                if lstat(path, &probe) != 0 { return errno == ENOENT ? .none : .refused }
                if probe.st_mode & S_IFMT != S_IFDIR { return .refused }
            }
            return .refused
        }
        defer { close(folder) }
        guard let name = names(in: folder).filter({ requestID(inRecordName: $0) == id }).sorted().last else { return .none }
        guard let (fd, _) = openRecord(name, in: folder) else { return .refused }
        defer { close(fd) }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count <= maxRecordBytes {
            let got = read(fd, &buffer, buffer.count)
            if got <= 0 { break }
            data.append(contentsOf: buffer[..<got])
        }
        guard data.count <= maxRecordBytes else { return .refused }
        var lines: [String] = [], leftOut = 0
        for (index, raw) in data.split(separator: 10, omittingEmptySubsequences: false).enumerated() {
            if raw.isEmpty && index > 0 { continue }
            guard let object = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                  check(object, request: id, header: index == 0), let event = object["event"] as? String, let ms = object["ms"] as? NSNumber else {
                if index == 0 { return .refused }
                leftOut += 1; continue
            }
            if index == 0 { lines.append("Grok reply timing · request \(id) · started \(object["at"] as? String ?? "")") }
            let labels = object.filter { !["ms", "event", "request", "at"].contains($0.key) }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            lines.append(String(format: "%8lld ms  ", ms.int64Value) + event + (labels.isEmpty ? "" : "  " + labels.joined(separator: " ")))
        }
        if leftOut > 0 { lines.append("(\(leftOut) line\(leftOut == 1 ? "" : "s") left out: not in the form Silkwire writes)") }
        return .text(lines.joined(separator: "\n"))
    }
    /// What "Copy timing for this reply" puts on the clipboard: the same event names and times,
    /// one per line. It waits for that turn's queued writes on the log queue, never on the main
    /// thread: the screen keeps working while it waits.
    static func copyText(for requestID: String) async -> String {
        guard let library, let id = UUID(uuidString: requestID)?.uuidString.lowercased() else { return missingText }
        let path = library.path
        let copied = await withCheckedContinuation { (done: CheckedContinuation<Copied, Never>) in
            queue.async { done.resume(returning: readRecord(id, libraryPath: path)) }
        }
        switch copied {
        case .text(let text): return text
        case .none: return missingText
        case .refused: return "This reply's timing record wasn't copied: it isn't a file Silkwire wrote."
        }
    }
    static var missingText: String { "No timing record for this reply. \(AppEdition.displayName) keeps one for each of the last \(keep) Grok replies." }
    static func copyToPasteboard(requestID: String) async {
        let text = await copyText(for: requestID)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    #if SILKWIRE_TEST_HARNESS
    /// Tests: waits for every queued write, then the newest record file for a request.
    static func recordFileForTesting(_ request: String) -> URL? {
        guard let folder, let id = UUID(uuidString: request)?.uuidString.lowercased() else { return nil }
        queue.sync {}
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { requestID(inRecordName: $0) == id }.sorted().last.map { folder.appendingPathComponent($0) }
    }
    #endif

    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd-HHmmssSSS"; return f
    }()
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
}
