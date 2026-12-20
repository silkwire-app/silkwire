import Foundation
import CryptoKit
import Darwin

/// A bounded, non-executable container of committed regular-file bytes, not a Git archive.
/// No extraction program, attributes, filters, hooks, links, or history are interpreted.
enum SourceSnapshot {
    static let format = "silkwire-source-snapshot-v1"
    static let maximumBytes = 128 * 1024 * 1024
    struct File: Codable { let path: String; let mode: String; let sha256: String; let content: Data }
    struct Archive: Codable { let format: String; let files: [File] }
    struct Manifest: Codable {
        let format: String
        /// Original build revision, never the newly initialized repository's HEAD.
        let revision: String
        let sourceDigest: String
        let archiveSHA256: String
    }
    static func failure() -> Error { NSError(domain: "Silkwire.SourceSnapshot", code: 1, userInfo: [NSLocalizedDescriptionKey: "Source snapshot is unsafe, incomplete, or does not match its provenance. Nothing connected."]) }
    static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func validHash(_ value: String, length: Int = 64) -> Bool { value.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func validPath(_ path: String) -> Bool {
        let pieces = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.isEmpty && path.utf8.count <= 4096 && !path.contains("\\") && !path.contains(":") &&
            !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } &&
            pieces.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" && !$0.hasSuffix(".") && !$0.hasSuffix(" ") }
    }
    static func digest(_ entries: [File]) -> String {
        var input = Data()
        for entry in entries.sorted(by: { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }) {
            input.append(Data(entry.path.utf8)); input.append(0); input.append(Data(entry.sha256.utf8)); input.append(10)
        }
        return sha(input)
    }
    static func validate(_ entries: [File]) throws {
        guard !entries.isEmpty, entries.count <= 100_000 else { throw failure() }
        var names = Set<String>(), spellings: [String: String] = [:], bytes = 0
        for entry in entries {
            let canonical = entry.path.precomposedStringWithCanonicalMapping.lowercased()
            var prefix = ""
            for part in entry.path.split(separator: "/", omittingEmptySubsequences: false) {
                prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
                let key = prefix.precomposedStringWithCanonicalMapping.lowercased()
                guard spellings[key] == nil || spellings[key] == prefix else { throw failure() }
                spellings[key] = prefix
            }
            bytes += entry.content.count
            guard validPath(entry.path), ["100644", "100755"].contains(entry.mode),
                  entry.sha256 == sha(entry.content), bytes <= maximumBytes,
                  names.insert(canonical).inserted else { throw failure() }
        }
        for name in names {
            var parent = name as NSString
            while parent.deletingLastPathComponent != "" {
                parent = parent.deletingLastPathComponent as NSString
                guard !names.contains(parent as String) else { throw failure() }
            }
        }
    }
    static func decode(_ data: Data, manifest: Manifest) throws -> Archive {
        guard data.count <= maximumBytes, manifest.format == format, validHash(manifest.revision, length: 40),
              validHash(manifest.sourceDigest), sha(data) == manifest.archiveSHA256,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == Set(["format", "files"]), let rows = object["files"] as? [[String: Any]],
              rows.allSatisfy({ Set($0.keys) == Set(["path", "mode", "sha256", "content"]) }) else { throw failure() }
        let archive = try JSONDecoder().decode(Archive.self, from: data)
        guard archive.format == format else { throw failure() }
        try validate(archive.files)
        guard digest(archive.files) == manifest.sourceDigest else { throw failure() }
        return archive
    }
    /// The selected toolchain's own Git, read from the system's selection as NativeSandboxState does.
    /// /usr/bin/git is a launcher: it looks the real tool up again on every start (about 1.6 s each
    /// inside the private build sandbox) and leaves Xcode cache files in its home folder.
    static var git: URL {
        let selected = URL(fileURLWithPath: "/var/db/xcode_select_link").resolvingSymlinksInPath()
        for developer in [selected, URL(fileURLWithPath: "/Library/Developer/CommandLineTools")] {
            let tool = developer.appendingPathComponent("usr/bin/git")
            if FileManager.default.isExecutableFile(atPath: tool.path) { return tool }
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }
    private static func gitJob(_ arguments: [String], root: URL) -> Process {
        let job = Process()
        job.executableURL = git
        job.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"] + arguments
        job.currentDirectoryURL = root
        // The home is empty and unwritable, so nothing this runs can leave a file in the source.
        job.environment = ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_NO_REPLACE_OBJECTS": "1"]
        job.standardError = FileHandle.nullDevice
        return job
    }
    /// One Git process that answers for every file: an object ID goes in, then its type, size and
    /// exact bytes come back. The size is checked before any of the bytes are read.
    private final class Objects {
        private let job: Process, input = Pipe(), output = Pipe()
        private var buffer = Data()
        init(root: URL) throws {
            job = SourceSnapshot.gitJob(["cat-file", "--batch"], root: root)
            job.standardInput = input; job.standardOutput = output
            // Git ending early is an error to report, not a signal that ends this process.
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw SourceSnapshot.failure() }
            try job.run()
        }
        deinit { if job.isRunning { job.terminate() } }
        private func fill() throws {
            // read(2) returns what has arrived; FileHandle would wait for the whole count.
            var bytes = [UInt8](repeating: 0, count: 1 << 16)
            var count: Int
            repeat { count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count) } while count < 0 && errno == EINTR
            guard count > 0 else { throw SourceSnapshot.failure() }
            buffer.append(contentsOf: bytes.prefix(count))
        }
        private func take(_ count: Int) throws -> Data {
            while buffer.count < count { try fill() }
            defer { buffer = Data(buffer.dropFirst(count)) }
            return Data(buffer.prefix(count))
        }
        func blob(_ id: String, limit: Int) throws -> Data {
            guard SourceSnapshot.validHash(id, length: 40) else { throw SourceSnapshot.failure() }
            try input.fileHandleForWriting.write(contentsOf: Data((id + "\n").utf8))
            while buffer.firstIndex(of: 10) == nil { guard buffer.count <= 256 else { throw SourceSnapshot.failure() }; try fill() }
            let header = String(decoding: try take(buffer.distance(from: buffer.startIndex, to: buffer.firstIndex(of: 10)!)), as: UTF8.self).split(separator: " ")
            guard try take(1) == Data([10]), header.count == 3, header[0] == id, header[1] == "blob",
                  let size = Int(header[2]), size >= 0, size <= limit else { throw SourceSnapshot.failure() }
            let content = try take(size)
            guard try take(1) == Data([10]) else { throw SourceSnapshot.failure() }
            return content
        }
        /// Every answer was asked for, and Git itself reports success.
        func finish() throws {
            try input.fileHandleForWriting.close()
            let rest = try output.fileHandleForReading.readToEnd() ?? Data()
            job.waitUntilExit()
            guard buffer.isEmpty, rest.isEmpty, job.terminationStatus == 0 else { throw SourceSnapshot.failure() }
        }
    }
    /// Read blobs by object ID from the pinned commit, never export-ignore/export-subst or the working tree.
    static func create(root: URL, revision: String, expectedDigest: String) throws -> (Data, Manifest) {
        guard validHash(revision, length: 40) else { throw failure() }
        let listing = gitJob(["ls-tree", "-rz", "--full-tree", revision], root: root), pipe = Pipe()
        listing.standardOutput = pipe
        try listing.run(); let tree = pipe.fileHandleForReading.readDataToEndOfFile(); listing.waitUntilExit()
        guard listing.terminationStatus == 0 else { throw failure() }
        let objects = try Objects(root: root)
        var entries: [File] = [], totalBytes = 0
        for row in tree.split(separator: 0) {
            guard let tab = row.firstIndex(of: 9), let path = String(data: row.suffix(from: row.index(after: tab)), encoding: .utf8) else { throw failure() }
            let fields = String(decoding: row.prefix(upTo: tab), as: UTF8.self).split(separator: " ")
            guard fields.count == 3, fields[1] == "blob", ["100644", "100755"].contains(String(fields[0])), validPath(path) else { throw failure() }
            guard entries.count < 100_000 else { throw failure() }
            let content = try objects.blob(String(fields[2]), limit: maximumBytes - totalBytes)
            totalBytes += content.count
            entries.append(File(path: path, mode: String(fields[0]), sha256: sha(content), content: content))
        }
        try objects.finish()
        try validate(entries)
        guard digest(entries) == expectedDigest else { throw failure() }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Archive(format: format, files: entries))
        guard data.count <= maximumBytes else { throw failure() }
        return (data, Manifest(format: format, revision: revision, sourceDigest: expectedDigest, archiveSHA256: sha(data)))
    }
}
