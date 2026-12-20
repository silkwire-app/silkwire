import Foundation
import Darwin

#if SILKWIRE_SNAPSHOT_STANDALONE
// The app error constructor only; production snapshot/installer code is compiled unchanged.
func nativeFailure(_ text: String) -> NSError { NSError(domain: "Silkwire", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
#endif

@main struct SourceArchiveRoundTripTests {
    static func run(_ command: [String], at root: URL, environment: [String: String]? = nil, succeeds: Bool = true) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: command[0]); process.arguments = Array(command.dropFirst())
        process.currentDirectoryURL = root; process.standardOutput = pipe; process.standardError = pipe
        process.environment = environment
        try process.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        let result = String(decoding: data, as: UTF8.self)
        guard (process.terminationStatus == 0) == succeeds else { throw nativeFailure("Snapshot proof command failed: " + result) }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func check(_ value: Bool) { precondition(value) }
    static func main() throws {
        let files = FileManager.default
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--restore-app-only" {
            let app = URL(fileURLWithPath: CommandLine.arguments[2])
            let installed = try StagingInstaller.identify(app)
            let restored = try StagingSourceArchive.restore(app: app, destination: URL(fileURLWithPath: CommandLine.arguments[3]))
            let result = try StagingInstaller.sourceDigest(restored)
            precondition(installed.signatureValid && result.clean && result.digest == installed.sourceDigest && result.headCommit != installed.revision)
            print("PASS isolated signed candidate recovery without originating checkout/cache access")
            return
        }
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--restore-only" {
            let args = CommandLine.arguments
            let manifest = try JSONDecoder().decode(SourceSnapshot.Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: args[3])))
            let restored = try StagingSourceArchive.restore(archive: URL(fileURLWithPath: args[2]), manifest: manifest, destination: URL(fileURLWithPath: args[4]))
            let result = try StagingInstaller.sourceDigest(restored)
            precondition(result.clean && result.digest == manifest.sourceDigest && result.headCommit != manifest.revision)
            print("PASS isolated recovery without originating checkout/cache access")
            return
        }
        guard let canonicalTemporary = realpath(files.temporaryDirectory.path, nil) else { throw nativeFailure("Cannot resolve synthetic fixture parent") }
        let root = URL(fileURLWithPath: String(cString: canonicalTemporary)).appendingPathComponent("silkwire-source-roundtrip-" + UUID().uuidString)
        free(canonicalTemporary)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let original = root.appendingPathComponent("original")
        try files.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("print(\"synthetic recovered build\")\n".utf8).write(to: original.appendingPathComponent("feature.swift"))
        try Data("feature.swift export-ignore\n*.txt export-subst\n".utf8).write(to: original.appendingPathComponent(".gitattributes"))
        try Data("$Format:%H$\n".utf8).write(to: original.appendingPathComponent("notes.txt"))
        try Data("#!/bin/sh\nprintf synthetic\n".utf8).write(to: original.appendingPathComponent("check.sh"))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: original.appendingPathComponent("check.sh").path)
        let git = ["/usr/bin/git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false"]
        _ = try run(git + ["init", "-q"], at: original)
        _ = try run(git + ["add", "."], at: original)
        _ = try run(git + ["commit", "-qm", "Synthetic source"], at: original)
        let identity = try StagingInstaller.sourceDigest(original)
        let (data, manifest) = try SourceSnapshot.create(root: original, revision: identity.headCommit, expectedDigest: identity.digest)
        let archive = root.appendingPathComponent("source.snapshot.json")
        try data.write(to: archive)
        // Remove the source from its recorded location before recovery. There is no local-repo fallback.
        try files.moveItem(at: original, to: root.appendingPathComponent("unavailable-original"))
        let recovered = try StagingSourceArchive.restore(archive: archive, manifest: manifest, destination: root.appendingPathComponent("Library/Staging/Sources/Recovered"))
        let result = try StagingInstaller.sourceDigest(recovered)
        precondition(result.clean && result.digest == manifest.sourceDigest && result.headCommit != manifest.revision)
        let second = try StagingSourceArchive.restore(archive: archive, manifest: manifest, destination: root.appendingPathComponent("SecondLibrary/Staging/Sources/Recovered"))
        check(try StagingInstaller.sourceDigest(second).headCommit == result.headCommit)
        do { _ = try StagingSourceArchive.restore(archive: root.appendingPathComponent("missing.snapshot.json"), manifest: manifest, destination: root.appendingPathComponent("missing-recovery")); preconditionFailure("missing archive fell back") } catch {}
        let provenance = try JSONDecoder().decode(StagingSourceArchive.Provenance.self, from: Data(contentsOf: recovered.appendingPathComponent(".git/silkwire-source-provenance.json")))
        precondition(provenance.originalBuild.revision == manifest.revision && provenance.recoveredRepositoryRevision == result.headCommit)
        check(try run(git + ["rev-list", "--count", "HEAD"], at: recovered) == "1")
        check(try run(git + ["remote"], at: recovered).isEmpty)
        check(try Data(contentsOf: recovered.appendingPathComponent("notes.txt")) == Data("$Format:%H$\n".utf8))
        precondition(files.isExecutableFile(atPath: recovered.appendingPathComponent("check.sh").path))
        precondition(!files.fileExists(atPath: recovered.appendingPathComponent(".git/objects/info/alternates").path))
        // Exercise building from recovered bytes only, without the old source directory.
        _ = try run(["/usr/bin/swiftc", "-module-cache-path", root.appendingPathComponent("ModuleCache").path, "feature.swift", "-o", root.appendingPathComponent("feature").path], at: recovered)
        check(try run([root.appendingPathComponent("feature").path], at: recovered) == "synthetic recovered build")
        func refuse(_ bytes: Data, _ supplied: SourceSnapshot.Manifest, destination: URL? = nil) throws {
            let target = destination ?? root.appendingPathComponent("refused-" + UUID().uuidString)
            try bytes.write(to: archive)
            var rejected = false
            do { _ = try StagingSourceArchive.restore(archive: archive, manifest: supplied, destination: target) } catch { rejected = true }
            precondition(rejected)
            if destination == nil { precondition(!files.fileExists(atPath: target.path)) }
        }
        try refuse(data, manifest, destination: recovered)
        try refuse(Data("wrong archive".utf8), manifest)
        let encoder = JSONEncoder()
        let decoded = try SourceSnapshot.decode(data, manifest: manifest)
        for path in ["../escape", "/absolute", "a/../escape", ".git/config", "a/.GiT/hooks/run", "a\\escape", "a//b", "a:", "a\nname"] {
            let entry = SourceSnapshot.File(path: path, mode: "100644", sha256: SourceSnapshot.sha(Data()), content: Data())
            let bytes = try encoder.encode(SourceSnapshot.Archive(format: SourceSnapshot.format, files: [entry]))
            try refuse(bytes, .init(format: SourceSnapshot.format, revision: manifest.revision, sourceDigest: SourceSnapshot.digest([entry]), archiveSHA256: SourceSnapshot.sha(bytes)))
        }
        let first = decoded.files[0]
        let badSets: [[SourceSnapshot.File]] = [
            decoded.files + [first],
            [first, .init(path: first.path.uppercased(), mode: first.mode, sha256: first.sha256, content: first.content)],
            [first, .init(path: first.path + "/child", mode: first.mode, sha256: first.sha256, content: first.content)],
            [.init(path: "link", mode: "120000", sha256: first.sha256, content: first.content)],
            [.init(path: "file", mode: "100644", sha256: String(repeating: "0", count: 64), content: first.content)]
        ]
        for entries in badSets {
            let bytes = try encoder.encode(SourceSnapshot.Archive(format: SourceSnapshot.format, files: entries))
            try refuse(bytes, .init(format: SourceSnapshot.format, revision: manifest.revision, sourceDigest: SourceSnapshot.digest(entries), archiveSHA256: SourceSnapshot.sha(bytes)))
        }
        let missingBytes = try encoder.encode(SourceSnapshot.Archive(format: SourceSnapshot.format, files: Array(decoded.files.dropLast())))
        try refuse(missingBytes, .init(format: SourceSnapshot.format, revision: manifest.revision, sourceDigest: manifest.sourceDigest, archiveSHA256: SourceSnapshot.sha(missingBytes)))
        var unknownObject = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        unknownObject["unexpected"] = "must reject"
        let unknownBytes = try JSONSerialization.data(withJSONObject: unknownObject)
        try refuse(unknownBytes, .init(format: SourceSnapshot.format, revision: manifest.revision, sourceDigest: manifest.sourceDigest, archiveSHA256: SourceSnapshot.sha(unknownBytes)))
        try refuse(data, .init(format: "unsupported", revision: manifest.revision, sourceDigest: manifest.sourceDigest, archiveSHA256: manifest.archiveSHA256))
        try refuse(data, .init(format: SourceSnapshot.format, revision: "not-a-revision", sourceDigest: manifest.sourceDigest, archiveSHA256: manifest.archiveSHA256))
        let extra = SourceSnapshot.File(path: "extra.txt", mode: "100644", sha256: SourceSnapshot.sha(Data()), content: Data())
        let extraBytes = try encoder.encode(SourceSnapshot.Archive(format: SourceSnapshot.format, files: decoded.files + [extra]))
        try refuse(extraBytes, .init(format: SourceSnapshot.format, revision: manifest.revision, sourceDigest: manifest.sourceDigest, archiveSHA256: SourceSnapshot.sha(extraBytes)))
        let linked = root.appendingPathComponent("linked")
        try files.createSymbolicLink(at: linked, withDestinationURL: recovered)
        try refuse(data, manifest, destination: linked.appendingPathComponent("new"))
        try data.write(to: archive)
        let archiveLink = root.appendingPathComponent("archive-link")
        try files.createSymbolicLink(at: archiveLink, withDestinationURL: archive)
        do { _ = try StagingSourceArchive.restore(archive: archiveLink, manifest: manifest, destination: root.appendingPathComponent("link-recovery")); preconditionFailure("archive symlink accepted") } catch {}
        // Optional production proof: caller supplies one exact candidate; never search installed apps or local repositories.
        if let path = ProcessInfo.processInfo.environment["SILKWIRE_CANDIDATE_APP"] {
            let app = URL(fileURLWithPath: path)
            let installed = try StagingInstaller.identify(app)
            let source = try StagingSourceArchive.restore(app: app, destination: root.appendingPathComponent("CandidateLibrary/Staging/Sources/Recovered"))
            let candidate = try StagingInstaller.sourceDigest(source)
            precondition(installed.signatureValid && candidate.clean && candidate.headCommit != installed.revision && candidate.digest == installed.sourceDigest)
            print("PASS signed candidate exact source snapshot; original build and new repository identities differ")
        }
        // Explicit opt-in full-source build proof. Snapshot is created before the child is
        // denied all access to the originating checkout, its Git store, home and caches.
        if let sourcePath = ProcessInfo.processInfo.environment["SILKWIRE_SNAPSHOT_SOURCE_PROOF"] {
            #if !SILKWIRE_SNAPSHOT_STANDALONE
            throw nativeFailure("Use Scripts/test-source-snapshot.sh for the isolated full-source proof; its standalone harness has no checkout-local dynamic library dependency.")
            #endif
            let sourceRoot = URL(fileURLWithPath: sourcePath).resolvingSymlinksInPath()
            let committed = try StagingInstaller.sourceDigest(sourceRoot)
            guard committed.clean else { throw nativeFailure("Commit proof source first; no working-tree fallback allowed.") }
            let bytes: Data, proofManifest: SourceSnapshot.Manifest
            var proofApp: URL?
            if let candidatePath = ProcessInfo.processInfo.environment["SILKWIRE_CANDIDATE_APP"] {
                let candidate = URL(fileURLWithPath: candidatePath)
                let identity = try StagingInstaller.identify(candidate)
                guard identity.signatureValid && identity.revision == committed.headCommit && identity.sourceDigest == committed.digest else { throw nativeFailure("Candidate does not match the exact frozen proof source") }
                let copied = root.appendingPathComponent("SignedCandidate.app")
                try files.copyItem(at: candidate, to: copied)
                proofApp = copied
                let embedded = copied.appendingPathComponent("Contents/Resources/Source")
                bytes = try Data(contentsOf: embedded.appendingPathComponent("source.snapshot.json"))
                proofManifest = try JSONDecoder().decode(SourceSnapshot.Manifest.self, from: Data(contentsOf: embedded.appendingPathComponent("manifest.json")))
                _ = try SourceSnapshot.decode(bytes, manifest: proofManifest)
            } else {
                (bytes, proofManifest) = try SourceSnapshot.create(root: sourceRoot, revision: committed.headCommit, expectedDigest: committed.digest)
            }
            let proofArchive = root.appendingPathComponent("proof.snapshot.json")
            try bytes.write(to: proofArchive)
            let proofSource = root.appendingPathComponent("ProofLibrary/Staging/Sources/Recovered")
            let manifestURL = root.appendingPathComponent("proof-manifest.json")
            try JSONEncoder().encode(proofManifest).write(to: manifestURL)
            let recoveryHarness = root.appendingPathComponent("isolated-recovery-harness")
            try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: recoveryHarness)
            let commonGit = try run(["/usr/bin/git", "rev-parse", "--path-format=absolute", "--git-common-dir"], at: sourceRoot)
            func quote(_ path: String) -> String { "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
            let home = root.appendingPathComponent("ProofHome")
            try files.createDirectory(at: home, withIntermediateDirectories: true)
            // Foundation atomic writes use the OS item-replacement area even with a
            // private TMPDIR. Permit that scratch directory, not the real home/cache.
            let replacement = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: root, create: true)
            guard let replacementPath = realpath(replacement.path, nil) else { throw nativeFailure("Cannot resolve atomic-write scratch") }
            let replacementParent = URL(fileURLWithPath: String(cString: replacementPath)).deletingLastPathComponent().path
            free(replacementPath)
            let profile = "(version 1)(allow default)(deny network*)(deny file-write* (require-not (require-any (subpath " + quote(root.path) + ") (subpath " + quote(replacementParent) + ") (literal \"/dev/null\"))))" +
                [NSHomeDirectory(), sourceRoot.path, commonGit].map { "(deny file-read* (subpath " + quote($0) + "))" }.joined()
            let profileURL = root.appendingPathComponent("proof.sb")
            try profile.write(to: profileURL, atomically: true, encoding: .utf8)
            let sandbox = ["/usr/bin/sandbox-exec", "-f", profileURL.path]
            let env = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path, "CFFIXED_USER_HOME": home.path,
                "TMPDIR": root.path + "/", "CLANG_MODULE_CACHE_PATH": root.appendingPathComponent("ProofModuleCache").path,
                "SWIFT_MODULECACHE_PATH": root.appendingPathComponent("ProofModuleCache").path,
                "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
            _ = try run(sandbox + ["/bin/cat", sourceRoot.appendingPathComponent("Package.swift").path], at: root, environment: env, succeeds: false)
            _ = try run(sandbox + ["/bin/cat", URL(fileURLWithPath: commonGit).appendingPathComponent("HEAD").path], at: root, environment: env, succeeds: false)
            if let proofApp {
                _ = try run(sandbox + [recoveryHarness.path, "--restore-app-only", proofApp.path, proofSource.path], at: root, environment: env)
            } else {
                _ = try run(sandbox + [recoveryHarness.path, "--restore-only", proofArchive.path, manifestURL.path, proofSource.path], at: root, environment: env)
            }
            print("Recovery proof archive SHA-256: " + SourceSnapshot.sha(bytes))
            let buildLog = try run(sandbox + ["/usr/bin/swift", "-module-cache-path", root.appendingPathComponent("ProofScriptCache").path,
                "Scripts/build.swift", "--preview"], at: proofSource, environment: env)
            try buildLog.write(to: root.appendingPathComponent("recovered-build.log"), atomically: true, encoding: .utf8)
            let builtApp = proofSource.appendingPathComponent("output/preview/Silkwire Preview.app")
            // Preview is deliberately not an installable Staging identity; verify its
            // signature and build provenance without calling the Staging-only installer.
            _ = try run(["/usr/bin/codesign", "--verify", "--deep", "--strict", builtApp.path], at: proofSource)
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: builtApp.appendingPathComponent("Contents/Info.plist")), format: nil) as! [String: Any]
            let proofIdentity = try StagingInstaller.sourceDigest(proofSource)
            precondition(info["CFBundleIdentifier"] as? String == "app.silkwire.native.preview")
            precondition(info["SilkwireSourceDigest"] as? String == proofManifest.sourceDigest && info["SilkwireGitRevision"] as? String == proofIdentity.headCommit && proofIdentity.headCommit != proofManifest.revision && proofIdentity.clean)
            print("PASS isolated recovery AND full recovered-source Preview build with original checkout/Git/home/cache reads denied and network denied: " + builtApp.path)
        }
        print("PASS snapshot round trip, separate provenance, fresh synthetic Staging library, recovered compilation, no fallback, unsafe paths/links/extras/hash refusal")
    }
}
