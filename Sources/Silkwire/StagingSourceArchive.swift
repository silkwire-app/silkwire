import Foundation

/// Recover exact installed files into a NEW root repository. Original history is not embedded.
enum StagingSourceArchive {
    typealias Manifest = SourceSnapshot.Manifest
    struct Provenance: Codable {
        let originalBuild: Manifest
        let recoveredRepositoryRevision: String
        let history: String
    }
    static func restore(app: URL, destination: URL) throws -> URL {
        let identity = try StagingInstaller.identify(app)
        guard identity.signatureValid, identity.sourceStatus == "clean" else {
            throw nativeFailure("The installed \(AppEdition.stagingWord)build has no verified clean source snapshot. Its existing source was not replaced.")
        }
        let source = app.appendingPathComponent("Contents/Resources/Source")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: source.appendingPathComponent("manifest.json")))
        guard manifest.revision == identity.revision, manifest.sourceDigest == identity.sourceDigest else {
            throw nativeFailure("Installed source provenance does not match the app. Nothing restored.")
        }
        return try restore(archive: source.appendingPathComponent("source.snapshot.json"), manifest: manifest, destination: destination)
    }
    static func restore(archive: URL, manifest: Manifest, destination: URL) throws -> URL {
        let files = FileManager.default
        // Foundation does not resolve ancestor links when the final component is absent.
        // Walk every existing ancestor explicitly instead of trusting URL canonicalization.
        var ancestor = destination.deletingLastPathComponent()
        while ancestor.path != "/" {
            if let attributes = try? files.attributesOfItem(atPath: ancestor.path),
               attributes[.type] as? FileAttributeType != .typeDirectory { throw SourceSnapshot.failure() }
            ancestor = ancestor.deletingLastPathComponent()
        }
        guard (try files.attributesOfItem(atPath: archive.path)[.type] as? FileAttributeType) == .typeRegular,
              (try files.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)?.intValue ?? Int.max <= SourceSnapshot.maximumBytes,
              (try? files.attributesOfItem(atPath: destination.path)) == nil,
              !destination.pathComponents.contains("..") else {
            throw nativeFailure("Source snapshot or destination is unsafe or already exists. No existing source was changed.")
        }
        // Validate every byte, name and mode before creating any destination.
        let snapshot = try SourceSnapshot.decode(Data(contentsOf: archive), manifest: manifest)
        try files.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for entry in snapshot.files {
            let target = destination.appendingPathComponent(entry.path)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try entry.content.write(to: target, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: entry.mode == "100755" ? 0o755 : 0o644], ofItemAtPath: target.path)
        }
        func git(_ args: [String], input: URL? = nil) throws -> Data {
            let job = Process(), pipe = Pipe(); job.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            job.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.autocrlf=false", "-c", "commit.gpgsign=false"] + args
            job.currentDirectoryURL = destination
            job.environment = ["PATH": "/usr/bin:/bin", "HOME": destination.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
                "GIT_AUTHOR_NAME": "Silkwire Snapshot", "GIT_AUTHOR_EMAIL": "snapshot@example.invalid", "GIT_COMMITTER_NAME": "Silkwire Snapshot", "GIT_COMMITTER_EMAIL": "snapshot@example.invalid",
                "GIT_AUTHOR_DATE": "2000-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2000-01-01T00:00:00Z"]
            let handle = try input.map { try FileHandle(forReadingFrom: $0) }; defer { try? handle?.close() }
            job.standardInput = handle ?? FileHandle.nullDevice
            job.standardOutput = pipe; job.standardError = FileHandle.nullDevice
            try job.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
            guard job.terminationStatus == 0 else { throw nativeFailure("Source recovery failed at git \(args.first ?? ""). The partial copy was retained; nothing connected.") }
            return data
        }
        _ = try git(["init", "-q", "--template=", "--initial-branch=preserved/installed-snapshot"])
        // Write exact bytes without interpreting source-controlled attributes or filters.
        var index = Data()
        for start in stride(from: 0, to: snapshot.files.count, by: 100) {
            let batch = Array(snapshot.files[start..<min(start + 100, snapshot.files.count)])
            let hashes = String(decoding: try git(["hash-object", "-w", "--no-filters", "--"] + batch.map(\.path)), as: UTF8.self).split(separator: "\n")
            guard hashes.count == batch.count else { throw SourceSnapshot.failure() }
            for (entry, hash) in zip(batch, hashes) { index.append(Data("\(entry.mode) \(hash)\t\(entry.path)\0".utf8)) }
        }
        let indexInput = destination.appendingPathComponent(".git/snapshot-index-input")
        try index.write(to: indexInput)
        _ = try git(["update-index", "-z", "--index-info"], input: indexInput)
        try files.removeItem(at: indexInput)
        let tree = String(decoding: try git(["write-tree"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let head = String(decoding: try git(["commit-tree", tree, "-m", "Recovered source snapshot of build \(manifest.revision). Original ancestry not included."]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["update-ref", "HEAD", head])
        let recovered = try StagingInstaller.sourceDigest(destination)
        guard recovered.clean, recovered.headCommit == head, recovered.digest == manifest.sourceDigest, head != manifest.revision else {
            throw nativeFailure("Recovered source did not match the installed source digest. The copy was retained for inspection; nothing was connected.")
        }
        let provenance = Provenance(originalBuild: manifest, recoveredRepositoryRevision: head,
            history: "New snapshot root; not the original build commit. Historical reviews/transfers require shared ancestry and cannot use the old history here.")
        try JSONEncoder().encode(provenance).write(to: destination.appendingPathComponent(".git/silkwire-source-provenance.json"), options: .atomic)
        return destination
    }
}
