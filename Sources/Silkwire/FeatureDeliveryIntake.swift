import Foundation
import CryptoKit
import Darwin

enum FeatureDeliveryIntake {
    /// Records what the selected bundle advertises. The trusted workspace import
    /// performs Git verification later using its existing grant and exact fingerprint.
    static func inspect(_ url: URL) throws -> FeatureDelivery {
        guard url.pathExtension == "bundle" else { throw nativeFailure("Choose a .bundle file.") }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw nativeFailure("The selected bundle could not be opened.") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var before = stat()
        let limit = 128 * 1024 * 1024
        guard fstat(descriptor, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_nlink == 1,
              before.st_size > 0, before.st_size <= limit else {
            throw nativeFailure("Choose a regular Git bundle no larger than 128 MiB.")
        }
        let prefix = try file.read(upToCount: 65_536) ?? Data()
        guard let end = prefix.range(of: Data([10, 10])), let header = String(data: prefix[..<end.lowerBound], encoding: .utf8) else {
            throw nativeFailure("The Git bundle header is missing or too large.")
        }
        let lines = header.split(separator: "\n")
        guard let version = lines.first, ["# v2 git bundle", "# v3 git bundle"].contains(version),
              !lines.contains(where: { $0.hasPrefix("@object-format=") && $0 != "@object-format=sha1" }) else {
            throw nativeFailure("Choose a Git bundle with a SHA-1 revision.")
        }
        let heads = lines.dropFirst().compactMap { line -> (String, String)? in
            guard !line.hasPrefix("-"), !line.hasPrefix("@") else { return nil }
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, (parts[1] == "HEAD" || parts[1].hasPrefix("refs/heads/")), FeatureRules.validHead(String(parts[0])) else { return nil }
            return (String(parts[0]), String(parts[1]))
        }
        let explicit = heads.filter { $0.1 == "HEAD" }
        let revisions = Set((explicit.isEmpty ? heads : explicit).map { $0.0 })
        guard revisions.count == 1, let revision = revisions.first else {
            throw nativeFailure("The bundle must advertise HEAD or one unambiguous revision.")
        }
        var digest = SHA256()
        digest.update(data: prefix)
        var total = prefix.count
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            total += chunk.count
            guard total <= before.st_size else { throw nativeFailure("The bundle changed during intake.") }
            digest.update(data: chunk)
        }
        var after = stat()
        guard total == before.st_size, fstat(descriptor, &after) == 0, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else {
            throw nativeFailure("The bundle changed during intake.")
        }
        return .init(filename: url.lastPathComponent, revision: revision,
                     sha256: digest.finalize().map { String(format: "%02x", $0) }.joined())
    }
}
