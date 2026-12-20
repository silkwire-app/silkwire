import Foundation
import Darwin

/// No free-form text field: masking provider text is not a privacy boundary.
struct ClaudeProviderDiagnostic: Codable, Equatable {
    enum Classification: String, Codable { case knownProviderError, unrecognizedProviderError, unrecognizedStderr, stderrLimit }
    let classification: Classification
    let field: String?
    let code: String?
    private static let values: [String: Set<String>] = [
        "error.type": ["authentication_error", "permission_error", "rate_limit_error", "invalid_request_error", "not_found_error", "api_error", "overloaded_error"],
        "error.code": ["ENOTFOUND", "ECONNRESET", "ECONNREFUSED", "ETIMEDOUT", "rate_limit_exceeded"],
        "result.subtype": ["error_during_execution", "error_max_turns", "error_max_budget_usd", "error_max_structured_output_retries"]
    ]
    static func codes(_ event: [String: Any]) -> [Self] {
        var result: [Self] = []
        let error = event["error"] as? [String: Any] ?? [:]
        let fields: [(String, Any?)] = [("error.type", error["type"]), ("error.code", error["code"]), ("result.subtype", event["type"] as? String == "result" ? event["subtype"] : nil)]
        for (field, value) in fields {
            if let code = value as? String, values[field]?.contains(code) == true { result.append(Self(classification: .knownProviderError, field: field, code: code)) }
        }
        if result.isEmpty { result.append(Self(classification: .unrecognizedProviderError, field: nil, code: nil)) }
        return result
    }
    static func unknown(_ classification: Classification) -> Self { Self(classification: classification, field: nil, code: nil) }
}
struct ClaudeAttemptRecord: Codable {
    enum Phase: String, Codable { case preflight, spawn, initialized, streaming, result, finished, exited }
    enum Reason: String, Codable { case userStop, timeout, stopTimeout, closed, boundaryFailure, preflightFailure, launchFailure, unconfirmedResult }
    let attemptID: UUID
    let roomID: UUID?
    let requestID: UUID?
    let sessionID: UUID
    let mode: String
    let startedUTC: String
    var endedUTC: String?
    var pid: Int32?
    var phase: Phase = .preflight
    var termination: NativeProcessTermination?
    var reasons: [Reason] = []
    var finalResultConfirmed = false
    var diagnostics: [ClaudeProviderDiagnostic] = []
}
/// Off-main serialized bounded snapshots. Repeated deltas cause no writes.
@MainActor final class ClaudeAttemptJournal {
    private(set) var record: ClaudeAttemptRecord
    private let folder: URL
    private var stderrBuffer = Data(), stderrBytes = 0, droppingLine = false
    init(roomID: UUID?, requestID: String, identity: ProviderIdentity, folder: URL) {
        self.folder = folder
        record = ClaudeAttemptRecord(attemptID: UUID(), roomID: roomID, requestID: UUID(uuidString: requestID), sessionID: UUID(uuidString: identity.id)!, mode: identity.started == true ? "resume" : "fresh", startedUTC: Self.timestamp())
        save()
    }
    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
    private func save() { ClaudeJournalStorage.append(record, folder: folder) }
    func phase(_ phase: ClaudeAttemptRecord.Phase) { guard record.phase != phase else { return }; record.phase = phase; save() }
    func spawned(_ pid: Int32) { record.pid = pid; phase(.spawn) }
    func reason(_ reason: ClaudeAttemptRecord.Reason) { if !record.reasons.contains(reason) { record.reasons.append(reason); save() } }
    private func add(_ value: ClaudeProviderDiagnostic) {
        guard !record.diagnostics.contains(value), record.diagnostics.count < 8 else { return }
        record.diagnostics.append(value); save()
    }
    func providerError(_ event: [String: Any]) { for value in ClaudeProviderDiagnostic.codes(event) { add(value) } }
    func stderr(_ data: Data) {
        let remaining = max(0, 65_536 - stderrBytes); stderrBytes += min(data.count, remaining)
        if data.count > remaining { add(.unknown(.stderrLimit)) }
        for byte in data.prefix(remaining) {
            if byte == 10 {
                if !droppingLine { parseStderrLine() }
                stderrBuffer.removeAll(keepingCapacity: true); droppingLine = false
            } else if !droppingLine {
                if stderrBuffer.count < 4096 { stderrBuffer.append(byte) }
                else { stderrBuffer.removeAll(keepingCapacity: true); droppingLine = true; add(.unknown(.unrecognizedStderr)) }
            }
        }
    }
    private func parseStderrLine() {
        guard !stderrBuffer.isEmpty else { return }
        if let value = (try? JSONSerialization.jsonObject(with: stderrBuffer)) as? [String: Any] { providerError(value) }
        else { add(.unknown(.unrecognizedStderr)) }
    }
    func finished(confirmed: Bool, launched: Bool) {
        record.finalResultConfirmed = confirmed
        if !launched { record.endedUTC = Self.timestamp() }
        if record.termination == nil { record.phase = .finished }
        save()
    }
    func ended(_ termination: NativeProcessTermination) {
        if !droppingLine { parseStderrLine() }; stderrBuffer.removeAll()
        record.termination = termination; record.endedUTC = Self.timestamp(); record.phase = .exited; save()
    }
}

enum ClaudeJournalStorage {
    static let maximumBytes = 262_144
    private static let queue = DispatchQueue(label: "app.silkwire.claude-attempt-journal", qos: .utility)
    private static let lock = NSLock()
    private static var failures = 0
    static var failedWrites: Int { lock.lock(); defer { lock.unlock() }; return failures }
    static func append(_ record: ClaudeAttemptRecord, folder: URL) {
        guard let data = try? JSONEncoder().encode(record), data.count < 4096 else { return }
        queue.async {
            do { try write(data, folder: folder) }
            catch { lock.lock(); failures += 1; lock.unlock() }
        }
    }
    static func flush() async { await withCheckedContinuation { continuation in queue.async { continuation.resume() } } }
    private static func directory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw CocoaError(.fileWriteInvalidFileName) }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        do {
            // Foundation standardization can rewrite an existing /private/... URL
            // through /var or /tmp aliases. Walk the supplied absolute path itself;
            // O_NOFOLLOW must see the same canonical components on every write.
            for part in url.path.split(separator: "/") {
                let component = String(part)
                guard component != ".", component != ".." else { throw CocoaError(.fileWriteInvalidFileName) }
                guard mkdirat(fd, component, S_IRWXU) == 0 || errno == EEXIST else { throw CocoaError(.fileWriteNoPermission) }
                let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw CocoaError(.fileWriteNoPermission) }
                Darwin.close(fd); fd = next
            }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), fchmod(fd, S_IRWXU) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            return fd
        } catch { Darwin.close(fd); throw error }
    }
    private static func regular(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1,
              fchmod(fd, S_IRUSR | S_IWUSR) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        return info
    }
    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count > 0 { offset += count }
                else if count < 0 && errno == EINTR { continue }
                else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }
    private static func tail(_ fd: Int32, size: Int64, limit: Int) throws -> Data {
        let count = min(Int(size), limit)
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(size - Int64(count))) }
        guard read == count else { throw CocoaError(.fileReadUnknown) }
        return data
    }
    private static func rotate(_ input: Int32, size: Int64, directory: Int32) throws {
        guard size > maximumBytes else { return }
        // Only rotation rewrites retained history; ordinary events append their
        // single line. Keep the newest complete lines, not a partial first one.
        var retained = try tail(input, size: size, limit: maximumBytes / 2)
        if let newline = retained.firstIndex(of: 10) { retained.removeSubrange(...newline) }
        else { retained.removeAll() }
        let temporary = ".attempts-" + UUID().uuidString
        let output = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard output >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(output); unlinkat(directory, temporary, 0) }
        try writeAll(retained, to: output)
        guard fsync(output) == 0, renameat(directory, temporary, directory, "attempts.jsonl") == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    private static func write(_ data: Data, folder: URL) throws {
        let directoryFD = try directory(folder); defer { Darwin.close(directoryFD) }
        // A stable sidecar lock also serializes independently running app-private
        // diagnostic processes across rotation, whose journal inode changes.
        let lockFD = openat(directoryFD, ".attempts.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard lockFD >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(lockFD) }
        _ = try regular(lockFD)
        guard flock(lockFD, LOCK_EX) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { flock(lockFD, LOCK_UN) }
        var file = openat(directoryFD, "attempts.jsonl", O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard file >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(file) }
        var info = try regular(file)
        // One bounded event can remain over the cap after a crash between append
        // and rotation. Refuse an unrelated oversized file without reading it.
        guard info.st_size <= maximumBytes + 4096 else { throw CocoaError(.fileReadNoPermission) }
        if info.st_size > maximumBytes {
            try rotate(file, size: info.st_size, directory: directoryFD)
            Darwin.close(file)
            file = openat(directoryFD, "attempts.jsonl", O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            info = try regular(file)
        }
        // A crashed append may leave one incomplete final line. Remove only that
        // suffix before writing the next event, never rewrite complete records.
        if info.st_size > 0 {
            let suffix = try tail(file, size: info.st_size, limit: 4096)
            if suffix.last != 10 {
                let keep: Int64
                if let end = suffix.lastIndex(of: 10) { keep = info.st_size - Int64(suffix.count - suffix.distance(from: suffix.startIndex, to: end) - 1) }
                else { guard info.st_size <= 4096 else { throw CocoaError(.fileReadCorruptFile) }; keep = 0 }
                guard ftruncate(file, off_t(keep)) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        var line = data; line.append(10)
        try writeAll(line, to: file)
        guard fsync(file) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let size = try regular(file).st_size
        if size > maximumBytes { try rotate(file, size: size, directory: directoryFD) }
    }
}
