import Foundation
import Darwin

// The source packer reads every file through one Git process. This compares it with the packer it
// replaced (two /usr/bin/git launches per file, kept here only as the reference) on the same commit:
// same paths, file modes, content and archive. Then each safety check, and that the source is untouched.
// Synthetic repositories only.
@main struct SourcePackerTests {
    static var checks = 0, failures = 0
    static func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
    static func git(_ arguments: [String], at root: URL, input: Data? = nil) throws -> Data {
        let job = Process(), output = Pipe(), feed = Pipe()
        job.executableURL = SourceSnapshot.git; job.currentDirectoryURL = root
        job.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false"] + arguments
        job.environment = ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
        job.standardOutput = output; job.standardError = FileHandle.nullDevice
        if input != nil { job.standardInput = feed }
        try job.run()
        if let input { try feed.fileHandleForWriting.write(contentsOf: input); try feed.fileHandleForWriting.close() }
        let data = output.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
        guard job.terminationStatus == 0 else { throw SourceSnapshot.failure() }
        return data
    }
    static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The packer before this change, file by file.
    static func reference(root: URL, revision: String) throws -> [SourceSnapshot.File] {
        try git(["ls-tree", "-rz", "--full-tree", revision], at: root).split(separator: 0).map { row in
            let tab = row.firstIndex(of: 9)!, fields = String(decoding: row.prefix(upTo: tab), as: UTF8.self).split(separator: " ")
            let content = try git(["cat-file", "blob", String(fields[2])], at: root)
            guard Int(text(try git(["cat-file", "-s", String(fields[2])], at: root))) == content.count else { throw SourceSnapshot.failure() }
            return .init(path: String(decoding: row.suffix(from: row.index(after: tab)), as: UTF8.self), mode: String(fields[0]), sha256: SourceSnapshot.sha(content), content: content)
        }
    }
    static func inventory(_ root: URL) -> Set<String> {
        Set((FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []).filter { !$0.hasPrefix(".git/") })
    }
    static func main() throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-packer-" + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        func repository(_ name: String, _ contents: [(String, Data, Int)]) throws -> (URL, String) {
            let place = root.appendingPathComponent(name)
            try files.createDirectory(at: place, withIntermediateDirectories: true)
            for (path, data, mode) in contents {
                let file = place.appendingPathComponent(path)
                try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file); try files.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
            }
            _ = try git(["init", "-q"], at: place); _ = try git(["add", "."], at: place); _ = try git(["commit", "-qm", "Synthetic source"], at: place)
            return (place, text(try git(["rev-parse", "HEAD"], at: place)))
        }
        func refuses(_ label: String, _ body: () throws -> Void) { do { try body(); check(false, label) } catch { check(true, label) } }

        // Sizes around the pipe and read buffers, bytes that look like Git's own answers, and odd names.
        var contents: [(String, Data, Int)] = [
            ("empty.txt", Data(), 0o644), ("newline.txt", Data("\n".utf8), 0o644), ("no-newline.txt", Data("x".utf8), 0o644),
            ("looks-like-a-header.txt", Data((String(repeating: "a", count: 40) + " blob 12\nnot the end\n").utf8), 0o644),
            ("binary.dat", Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }), 0o644),
            ("large.dat", Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: ($0 >> 8) ^ $0) }), 0o644),
            ("Scripts/run me.sh", Data("#!/bin/sh\necho hi\n".utf8), 0o755), ("Names/é-ü-日本.txt", Data("name\n".utf8), 0o644),
            (".gitattributes", Data("*.txt export-ignore\n*.sh export-subst\n".utf8), 0o644), ("crlf.txt", Data("a\r\nb\r\n".utf8), 0o644)]
        for size in [65_535, 65_536, 65_537] { contents.append(("size-\(size).dat", Data(repeating: 10, count: size), 0o644)) }
        for index in 0..<300 { contents.append(("many/file-\(index).txt", Data("same or different \(index % 7)\n".utf8), 0o644)) }
        let (source, head) = try repository("source", contents)
        let before = inventory(source), old = try reference(root: source, revision: head)
        // Uncommitted edits never reach the archive: the packer reads the commit.
        try Data("edited later\n".utf8).write(to: source.appendingPathComponent("newline.txt"))
        let (data, manifest) = try SourceSnapshot.create(root: source, revision: head, expectedDigest: SourceSnapshot.digest(old))
        let packed = try SourceSnapshot.decode(data, manifest: manifest).files
        check(packed.count == contents.count && packed.map(\.path) == old.map(\.path), "the same \(old.count) paths, in the same order")
        check(packed.map(\.mode) == old.map(\.mode) && packed.contains { $0.mode == "100755" }, "the same file modes, including a program")
        check(packed.map(\.sha256) == old.map(\.sha256) && zip(packed, old).allSatisfy { $0.content == $1.content }, "the same content and hashes")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        check(data == (try encoder.encode(SourceSnapshot.Archive(format: SourceSnapshot.format, files: old))), "the same archive, byte for byte")
        check(inventory(source) == before, "packing leaves no new file in the source")
        check(SourceSnapshot.git.path != "/usr/bin/git" || !files.fileExists(atPath: "/var/db/xcode_select_link/usr/bin/git"), "the selected toolchain's own Git is used, not the launcher")

        refuses("a digest that doesn't match is refused") { _ = try SourceSnapshot.create(root: source, revision: head, expectedDigest: String(repeating: "0", count: 64)) }
        refuses("a revision that isn't a full hash is refused") { _ = try SourceSnapshot.create(root: source, revision: "HEAD", expectedDigest: SourceSnapshot.digest(old)) }
        refuses("a revision this repository doesn't have is refused") { _ = try SourceSnapshot.create(root: source, revision: String(repeating: "a", count: 40), expectedDigest: SourceSnapshot.digest(old)) }

        func tree(_ name: String, _ rows: (URL) throws -> String) throws -> (URL, String) {
            let (place, _) = try repository(name, [("kept.txt", Data("kept\n".utf8), 0o644)])
            let made = text(try git(["mktree", "--missing"], at: place, input: Data(try rows(place).utf8)))
            return (place, text(try git(["commit-tree", made, "-m", "Synthetic tree"], at: place)))
        }
        func blob(_ text: String, _ place: URL) throws -> String { Self.text(try git(["hash-object", "-w", "--stdin"], at: place, input: Data(text.utf8))) }
        for (label, rows) in [
            ("a symbolic link is refused", { "120000 blob \(try blob("/etc/hosts", $0))\tlink\n" }),
            ("a submodule is refused", { _ in "160000 commit \(String(repeating: "b", count: 40))\tmodule\n" }),
            ("an unsafe path is refused", { "100644 blob \(try blob("x", $0))\tcolon:name\n" }),
            ("names that clash on a Mac are refused", { "100644 blob \(try blob("x", $0))\tName\n100644 blob \(try blob("y", $0))\tname\n" }),
            ("a file whose bytes are missing is refused", { _ in "100644 blob \(String(repeating: "c", count: 40))\tmissing.txt\n" })
        ] as [(String, (URL) throws -> String)] {
            let (place, revision) = try tree(UUID().uuidString, rows)
            // The digest the caller would have computed, so only the check under test can refuse it.
            let digest = (try? reference(root: place, revision: revision)).map(SourceSnapshot.digest) ?? String(repeating: "0", count: 64)
            refuses(label) { _ = try SourceSnapshot.create(root: place, revision: revision, expectedDigest: digest) }
        }
        // Over the limit: refused from the size Git reports, before the bytes are read.
        let (big, bigHead) = try repository("big", [("big.dat", Data(count: SourceSnapshot.maximumBytes + 1), 0o644)])
        refuses("a source over the size limit is refused") { _ = try SourceSnapshot.create(root: big, revision: bigHead, expectedDigest: String(repeating: "0", count: 64)) }
        print("SourcePackerTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
