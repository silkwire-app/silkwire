import Foundation
import CryptoKit
import Darwin
import Security
import SQLite3

/// Set while Staging install/recovery runs inside the exclusive lane
/// (StagingInstallLane). The lane's strict exit proof relies on the installer
/// launching no child process there, so every launch site refuses while it is set.
enum StagingInstallScope {
    @TaskLocal static var exclusiveOperation: UUID?
    static func refuseChildLaunch(_ what: String) throws {
        if exclusiveOperation != nil {
            throw NSError(domain: "Silkwire.StagingInstaller", code: 3, userInfo: [NSLocalizedDescriptionKey: "\(what) would launch a child process inside the exclusive install lane. Nothing was launched."])
        }
    }
}

/// Jason-operated installation of an exact Silkwire Staging candidate. Agents have no
/// route here (no WORK_PROJECT action exists for it). A closed Staging library
/// and its app are retained together before installation or recovery. The stable
/// app, stable library and provider sign-ins have no target in this installer.
struct StagingInstaller {
    struct Identity: Equatable {
        var path: String
        var bundleID: String
        var environment: String
        var revision: String
        var sourceStatus: String
        var sourceDigest: String
        var executableSHA256: String
        /// SHA-256 over every file's relative path and content hash.
        var manifestSHA256: String
        var fileCount: Int
        var signatureValid: Bool
        /// When the bundle was built (newer builds record it), for date-based version labels.
        var builtAt: Date? = nil
        var shortRevision: String { String(revision.prefix(12)) }
        var asJSON: [String: Any] {
            ["path": path, "bundleID": bundleID, "environment": environment, "revision": revision, "sourceStatus": sourceStatus, "sourceDigest": sourceDigest,
             "executableSHA256": executableSHA256, "manifestSHA256": manifestSHA256, "fileCount": fileCount, "signatureValid": signatureValid]
        }
    }
    struct Backup: Identifiable {
        var id: String { path.path }; let path: URL; let identity: Identity?; let savedAt: Date?
        var hasRecoveryPoint: Bool { FileManager.default.fileExists(atPath: path.deletingLastPathComponent().appendingPathComponent("RecoveryPoint.json").path) }
    }
    /// Where a candidate came from, when it was built inside a private team workspace.
    struct Provenance {
        var receiptID: String
        var owner: String
        var status: String
        var headCommit: String?
        /// The worktree's current files match what was built, and it is clean at its
        /// committed head: the candidate is exactly that commit.
        var builtFromHead: Bool?
        var detail: String
    }

    static let installApplications = URL(fileURLWithPath: "/Applications", isDirectory: true)
    let applications: URL
    let library: URL
    /// Executable paths of running processes, or nil when the listing failed
    /// (treated as "Staging may be open"). In-process: no child is launched.
    private let processPaths: () -> [String]?
    private let progress: (String) -> Void
    private let counted: (StagingCount) -> Void
    /// Tests only: runs just before each save of the operation's record, where a full disk or a
    /// crash would strike. Nothing in the app or the helper sets it.
    var beforeRecordSave: (InterruptedOperation) throws -> Void = { _ in }
    init(applications: URL = StagingInstaller.installApplications, library: URL? = nil, processPaths: @escaping () -> [String]? = StagingInstaller.runningExecutablePaths, progress: @escaping (String) -> Void = { _ in }, counted: @escaping (StagingCount) -> Void = { _ in }) {
        self.applications = applications; self.processPaths = processPaths
        self.progress = progress
        self.counted = counted
        let home = FileManager.default.homeDirectoryForCurrentUser
        // An injected Applications directory must never implicitly select owner data.
        self.library = library ?? (applications.standardizedFileURL == Self.installApplications.standardizedFileURL
            ? (AppEdition.current ?? .staging).liveLibrary(home: home)
            : applications.deletingLastPathComponent().appendingPathComponent("Library"))
    }
    /// This edition's app file name ("Silkwire Staging.app", "Silkwire Beta.app").
    static var appFile: String { AppEdition.appFileName + ".app" }
    /// Words for messages: Staging keeps its old wording; Beta never says "Staging".
    static var stagingWord: String { AppEdition.isBeta ? "" : "Staging " }
    static var appWord: String { AppEdition.isBeta ? "Silkwire" : "Staging" }
    static var backupsName: String { AppEdition.isBeta ? "Updates" : "Silkwire Staging Backups" }
    /// The bundle ID this build installs or updates (its own edition; the updater rehearsal's own ID).
    static var expectedIdentifier: String {
        let edition = AppEdition.current ?? .staging
        return isUpdaterTestBuild ? edition.updaterTestIdentifier : edition.bundleIdentifier
    }
    var target: URL { applications.appendingPathComponent(Self.appFile) }
    var backups: URL { (AppEdition.current ?? .staging).backupsFolder(applications: applications, home: FileManager.default.homeDirectoryForCurrentUser) }
    var receipts: URL { backups.appendingPathComponent("Install Receipts") }
    var operationLock: URL { backups.appendingPathComponent(".installer.lock") }
    /// Durable record of an install or rollback that has started changing the target.
    /// A crash leaves it behind; the next install or rollback first repairs from it.
    var interruptedMarker: URL { backups.appendingPathComponent(".operation-in-progress.json") }
    var hasInterruptedOperation: Bool { FileManager.default.fileExists(atPath: interruptedMarker.path) }

    static var isUpdaterTestBuild: Bool {
        #if SILKWIRE_UPDATER_TEST
        return true
        #else
        return false
        #endif
    }
    static var testInstallContext: StagingInstaller? {
        #if SILKWIRE_UPDATER_TEST
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        return UpdaterTestLaunch.installer(for: bundle.deletingLastPathComponent().deletingLastPathComponent())
        #else
        return nil
        #endif
    }
    static func forWorkspace(_ library: URL, progress: @escaping (String) -> Void = { _ in }) -> StagingInstaller {
        if let test = testInstallContext {
            return StagingInstaller(applications: test.applications, library: test.library, progress: progress)
        }
        return StagingInstaller(library: library, progress: progress)
    }

    /// A shared startup lock closes the interval when rollback swaps library
    /// directories. The app takes it before acquiring its normal library lock.
    static func startupLock() throws -> Int32 { try StagingInstaller().takeStartupLock() }
    func takeStartupLock() throws -> Int32 {
        let path = operationLock.path
        guard FileManager.default.fileExists(atPath: path) else { return -1 }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw Self.failure("Cannot check the \(StagingInstaller.stagingWord)update lock.") }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { Darwin.close(fd); throw Self.failure("\(StagingInstaller.appWord) is being updated or rolled back. Reopen it when that finishes.") }
        return fd
    }
    private func lockOperation() throws -> Int32 {
        for path in [applications, backups] where FileManager.default.fileExists(atPath: path.path) {
            guard path.standardizedFileURL.resolvingSymlinksInPath() == path.standardizedFileURL else { throw Self.failure("Installer directories must not be symbolic links.") }
        }
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(operationLock.path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Self.failure("Cannot lock the \(StagingInstaller.stagingWord)installer.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw Self.failure("Another \(StagingInstaller.stagingWord)install or rollback is in progress.") }
        return fd
    }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "Silkwire.StagingInstaller", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
    static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func identify(_ app: URL) throws -> Identity {
        var info = stat()
        guard lstat(app.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw failure("Choose an existing \(AppEdition.displayName) app bundle (not a link).") }
        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        guard let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any] else { throw failure("The bundle has no readable Info.plist.") }
        let identifier = expectedIdentifier
        // The same edition only: a Staging app never replaces Beta, and Beta never replaces Staging.
        guard plist["CFBundleIdentifier"] as? String == identifier, AppEdition.of(plist) == .some(AppEdition.current ?? .staging), plist["CFBundleExecutable"] as? String == "Silkwire" else {
            throw failure("Only a \(AppEdition.displayName) bundle (\(identifier)) can be installed here. Nothing changed.")
        }
        let revision = plist["SilkwireGitRevision"] as? String ?? ""
        guard revision.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil else { throw failure("The bundle does not identify its source revision. Rebuild it with Scripts/build.swift --staging.") }
        let manifest = try manifest(app)
        guard let executable = manifest["Contents/MacOS/Silkwire"] else { throw failure("The bundle has no Silkwire executable.") }
        guard FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/Silkwire").path) else { throw failure("The Silkwire executable is not executable. Nothing was changed.") }
        let entries = try manifest.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map { path in
            let permissions = try FileManager.default.attributesOfItem(atPath: app.appendingPathComponent(path).path)[.posixPermissions] as? NSNumber
            return path + "\u{0}" + manifest[path]! + "\u{0}" + (permissions?.stringValue ?? "unknown") + "\n"
        }.joined()
        return Identity(path: app.path, bundleID: identifier, environment: "staging", revision: revision,
                        sourceStatus: plist["SilkwireSourceStatus"] as? String ?? "not recorded", sourceDigest: plist["SilkwireSourceDigest"] as? String ?? "",
                        executableSHA256: executable, manifestSHA256: sha(Data(entries.utf8)), fileCount: manifest.count, signatureValid: signatureValid(app), builtAt: (plist["SilkwireBuiltAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) })
    }
    /// Counts what `manifest` will record, without reading it, so progress has a real
    /// total: every regular file and symbolic link, with data for the regular files only.
    static func tally(_ folder: URL) -> (files: Int, bytes: Int64) {
        guard let listing = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return (0, 0) }
        var files = 0, bytes: Int64 = 0
        for case let url as URL in listing {
            autoreleasepool {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return }
                if values.isSymbolicLink == true { files += 1 }
                else if values.isRegularFile == true { files += 1; bytes += Int64(values.fileSize ?? 0) }
            }
        }
        return (files, bytes)
    }
    static func manifest(_ bundle: URL, progress: ((Int, Int64) -> Void)? = nil) throws -> [String: String] {
        var failed = false
        guard let listing = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey], errorHandler: { _, _ in failed = true; return false }) else { throw failure("Cannot read the app bundle.") }
        var result: [String: String] = [:]
        var bytes: Int64 = 0, lastReport = Date.distantPast
        for case let url as URL in listing {
            try autoreleasepool {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                let key = String(url.standardizedFileURL.path.dropFirst(bundle.standardizedFileURL.path.count + 1))
                if values.isSymbolicLink == true { result[key] = "link:" + ((try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? "") }
                else if values.isRegularFile == true {
                    let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
                    var digest = SHA256()
                    while true {
                        // Foundation's NSData buffers are autoreleased. A GCD work
                        // item can otherwise retain every chunk until the whole
                        // library scan ends, despite the small per-read bound.
                        let count = try autoreleasepool { () throws -> Int in
                            guard let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty else { return 0 }
                            digest.update(data: chunk); return chunk.count
                        }
                        guard count > 0 else { break }
                        bytes += Int64(count)
                        if Date().timeIntervalSince(lastReport) >= 0.2 { progress?(result.count, bytes); lastReport = Date() }
                    }
                    result[key] = digest.finalize().map { String(format: "%02x", $0) }.joined()
                }
                else if values.isDirectory != true { throw failure("The bundle contains a special file; refusing it.") }
            }
        }
        guard !failed else { throw failure("The app bundle could not be read completely.") }
        progress?(result.count, bytes)
        return result
    }
    /// In-process equivalent of `codesign --verify --deep --strict`: static validity of
    /// the bundle and all nested code, strict validation, and the code's own designated
    /// requirement. No child process, so the install lane can prove its own exit.
    static func signatureValid(_ app: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidityWithErrors(code, flags, requirement, nil) == errSecSuccess
    }
    /// Executable paths of this user's visible processes (libproc, in-process), or nil.
    static func runningExecutablePaths() -> [String]? {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 256)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var paths: [String] = []
        for pid in pids.prefix(Int(count)) where pid > 0 {
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 { paths.append(String(cString: buffer)) }
        }
        return paths
    }
    /// Same algorithm as Scripts/build.swift: per-file SHA-256 over tracked and
    /// untracked, non-ignored files as they are on disk.
    static func sourceDigest(_ root: URL) throws -> (digest: String, clean: Bool, headCommit: String) {
        func git(_ arguments: [String]) throws -> Data {
            try StagingInstallScope.refuseChildLaunch("Reading workspace source")
            let job = Process(), pipe = Pipe(); job.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            job.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"] + arguments; job.currentDirectoryURL = root
            job.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0"]
            job.standardOutput = pipe; job.standardError = FileHandle.nullDevice
            try job.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
            guard job.terminationStatus == 0 else { throw failure("Cannot inventory workspace source files.") }
            return data
        }
        let files = FileManager.default
        let inventory = Set(try git(["ls-files", "-z", "--cached", "--others", "--exclude-standard"]).split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
        var input = Data()
        for path in inventory.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            let url = root.appendingPathComponent(path)
            guard let kind = try? files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else { continue }
            let content = kind == .typeSymbolicLink ? Data(("link:" + ((try? files.destinationOfSymbolicLink(atPath: url.path)) ?? "")).utf8) : kind == .typeRegular ? try Data(contentsOf: url) : Data("special".utf8)
            input.append(Data(path.utf8)); input.append(0); input.append(Data(sha(content).utf8)); input.append(10)
        }
        return (sha(input), try git(["status", "--porcelain=v1", "--untracked-files=all"]).isEmpty,
                String(decoding: try git(["rev-parse", "HEAD"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    /// Matches a candidate built inside a private workspace to that workspace's receipt.
    static func provenance(of candidate: Identity, receipt: [String: Any], worktree: URL) -> Provenance {
        let id = receipt["id"] as? String ?? "", owner = receipt["owner"] as? String ?? "", status = receipt["status"] as? String ?? "unknown"
        let head = (receipt["transfer"] as? [String: Any])?["headCommit"] as? String
        guard !candidate.sourceDigest.isEmpty else { return Provenance(receiptID: id, owner: owner, status: status, headCommit: head, builtFromHead: nil, detail: "This build did not record a source digest; its exact source cannot be matched.") }
        guard let current = try? sourceDigest(worktree) else { return Provenance(receiptID: id, owner: owner, status: status, headCommit: head, builtFromHead: nil, detail: "The workspace source could not be read.") }
        if current.digest == candidate.sourceDigest, current.clean, current.headCommit == head, status == "review" {
            return Provenance(receiptID: id, owner: owner, status: status, headCommit: head, builtFromHead: true, detail: "Built from exactly the finished workspace's committed head.")
        }
        if current.digest == candidate.sourceDigest { return Provenance(receiptID: id, owner: owner, status: status, headCommit: head, builtFromHead: false, detail: "Built from the workspace's current files, which are not a finished committed head.") }
        return Provenance(receiptID: id, owner: owner, status: status, headCommit: head, builtFromHead: false, detail: "The workspace changed after this build; the candidate does not match its final source.")
    }

    func installed() -> Identity? { FileManager.default.fileExists(atPath: target.path) ? try? Self.identify(target) : nil }
    /// A fixed filename alone is not proof that an existing app is Staging.
    /// Refuse a renamed stable app or a link before moving any existing bundle.
    private func checkedInstalled() throws -> Identity? {
        var status = stat()
        guard lstat(target.path, &status) == 0 else {
            guard errno == ENOENT else { throw Self.failure("Cannot inspect the existing \(StagingInstaller.stagingWord)destination. Nothing replaced.") }
            return nil
        }
        return try Self.identify(target)
    }
    /// For going back only: the app being replaced may be missing or too damaged to identify, which
    /// is when going back matters most. A damaged one is still only moved aside, never deleted. A
    /// link, or an app that says it is something else, is refused as ever.
    private func checkedForRollback() throws -> Identity? {
        do { return try checkedInstalled() }
        catch {
            guard Self.isRealFolder(target) else { throw error }
            let info = target.appendingPathComponent("Contents/Info.plist")
            if let data = try? Data(contentsOf: info), let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let identifier = plist["CFBundleIdentifier"] as? String, identifier != Self.expectedIdentifier { throw error }
            progress("The installed \(StagingInstaller.stagingWord)app is damaged. It will be kept aside, not deleted…")
            return nil
        }
    }
    /// Exactly what stands where Staging is installed, and the record of any interrupted operation.
    /// A person reviews one of these; going back or repairing may act only on that same one.
    struct InstalledState: Equatable {
        /// "missing", or a SHA-256 over every entry on disk. A healthy app and a damaged one are
        /// read the same way, so one damaged app never passes for another.
        let app: String
        /// "none", or the SHA-256 of the record's exact bytes.
        let record: String
        var fingerprint: String { StagingInstaller.sha(Data("app \(app)\nrecord \(record)\n".utf8)) }
    }
    func installedState() throws -> InstalledState {
        var status = stat()
        guard lstat(target.path, &status) == 0 || errno == ENOENT else { throw Self.failure("Cannot inspect the installed \(StagingInstaller.stagingWord)app. Nothing was changed.") }
        guard lstat(interruptedMarker.path, &status) == 0 || errno == ENOENT else { throw Self.failure("Cannot inspect the interrupted operation's record. Nothing was changed.") }
        return InstalledState(app: Self.onDisk(target) ?? "missing", record: Self.onDisk(interruptedMarker) ?? "none")
    }
    /// SHA-256 over every folder, file and link at `root`: its path, kind, permissions and bytes.
    /// What can't be read counts as the exact file it is. Nil: there is nothing there.
    private static func onDisk(_ root: URL) -> String? {
        var digest = SHA256(), found = false
        func add(_ text: String) { digest.update(data: Data("\(text.utf8.count):\(text)".utf8)) }
        func visit(_ path: String, as name: String) {
            var status = stat()
            guard lstat(path, &status) == 0 else { if errno != ENOENT { add(name); add("uninspectable \(errno)"); found = true }; return }
            found = true
            add(name); add(String(status.st_mode, radix: 8))
            func unreadable() { add("unreadable \(status.st_dev) \(status.st_ino) \(status.st_size) \(status.st_mtimespec.tv_sec).\(status.st_mtimespec.tv_nsec)") }
            switch status.st_mode & S_IFMT {
            case S_IFDIR:
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { unreadable(); return }
                add("\(names.count) entries")
                for child in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) { visit(path + "/" + child, as: name + "/" + child) }
            case S_IFLNK:
                guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { unreadable(); return }
                add(link)
            case S_IFREG:
                let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { unreadable(); return }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var content = SHA256()
                do {
                    while try autoreleasepool(invoking: { () throws -> Bool in
                        guard let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty else { return false }
                        content.update(data: chunk); return true
                    }) {}
                    add(content.finalize().map { String(format: "%02x", $0) }.joined())
                } catch { unreadable() }
            default: unreadable()
            }
        }
        visit(root.path, as: "")
        return found ? digest.finalize().map { String(format: "%02x", $0) }.joined() : nil
    }
    /// Call with both locks held, before anything is repaired or moved. `approval` carries what was
    /// installed when the person reviewed; `seen` is what the caller saw before it waited.
    private func requireUnchanged(since approval: String?, _ seen: InstalledState?) throws {
        guard approval != nil || seen != nil else { return }
        let now = try installedState()
        guard approval.map({ LibraryRecoveryReview.installedPart($0) == LibraryRecoveryReview.installedPart(now.fingerprint) }) ?? true, seen.map({ $0 == now }) ?? true else {
            throw Self.failure("The installed \(AppEdition.displayName) isn't the build you looked at when you chose this: another install, or one that was interrupted, has put something else there since. So nothing was changed. Choose it again to see what is there now.")
        }
    }
    func isRunning() -> Bool {
        guard let paths = processPaths() else { return true }
        var prefixes = [target.appendingPathComponent("Contents/MacOS/").path]
        if let real = realpath(applications.path, nil) {
            prefixes.append(URL(fileURLWithPath: String(cString: real)).appendingPathComponent(Self.appFile + "/Contents/MacOS/").path); free(real)
        }
        return paths.contains { path in prefixes.contains { path.hasPrefix($0) } }
    }
    func listBackups() -> [Backup] {
        guard let folders = try? FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.creationDateKey]) else { return [] }
        return folders.filter { $0.lastPathComponent != "Install Receipts" && !$0.lastPathComponent.hasPrefix(".") }.compactMap { folder in
            let app = folder.appendingPathComponent(Self.appFile)
            guard FileManager.default.fileExists(atPath: app.path) else { return nil }
            return Backup(path: app, identity: try? Self.identify(app), savedAt: (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate)
        }.sorted { ($0.savedAt ?? .distantPast) > ($1.savedAt ?? .distantPast) }
    }
    private func recoveryFolder(label: String) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folder = backups.appendingPathComponent("\(stamp)-\(label)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let exists = FileManager.default.fileExists(atPath: library.path)
        var point: [String: Any] = ["version": 1, "libraryExisted": exists, "libraryPath": library.path, "savedAt": ISO8601DateFormatter().string(from: Date())]
        if exists {
            let snapshot = folder.appendingPathComponent("Library")
            progress("Counting what's in the \(StagingInstaller.stagingWord)library…")
            let total = Self.tally(library)
            func inventory(_ url: URL, label: String) throws -> [String: String] {
                progress(label)
                return try Self.manifest(url) { count, bytes in
                    let current = StagingCount(label: label, files: count, totalFiles: total.files, bytes: bytes, totalBytes: total.bytes)
                    progress(label + " · " + current.text); counted(current)
                }
            }
            let before = try inventory(library, label: "Checking \(StagingInstaller.stagingWord)library before backup")
            progress("Copying the complete \(StagingInstaller.stagingWord)library to its recovery point…")
            try FileManager.default.copyItem(at: library, to: snapshot)
            guard try inventory(snapshot, label: "Verifying the library backup") == before,
                  try inventory(library, label: "Confirming the original library is unchanged") == before else { throw Self.failure("Library changed during backup. Nothing installed.") }
            point["libraryManifest"] = before
        }
        try JSONSerialization.data(withJSONObject: point, options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent("RecoveryPoint.json"), options: .atomic)
        return folder
    }
    /// The running app owns the library lock and has flushed its saves while work is excluded.
    func copyRunningBackup(_ running: URL, libraryLock: Int32) throws -> URL {
        guard isInstalledCopy(running), libraryLock >= 0 else { throw Self.failure("This app does not own the installed library. Nothing installed.") }
        // Lock ordering is normally installer then library. This lock is nonblocking so a
        // competing installer cannot deadlock with our already-held library lock.
        let operation = try lockOperation(); defer { Darwin.close(operation) }
        guard !hasInterruptedOperation else { throw Self.failure("An earlier install still needs recovery. Nothing installed.") }
        let original = try Self.identify(target)
        guard original.signatureValid else { throw Self.failure("The current app's signature did not verify. Nothing installed.") }
        let folder = try recoveryFolder(label: "before-update")
        let copy = folder.appendingPathComponent(target.lastPathComponent)
        try FileManager.default.copyItem(at: target, to: copy)
        let backup = try Self.identify(copy)
        guard backup.signatureValid, backup.manifestSHA256 == original.manifestSHA256 else {
            throw Self.failure("The previous app's backup could not be verified. Nothing installed.")
        }
        return copy
    }

    private func retain(_ app: URL, label: String, beforeMove: (URL) throws -> Void = { _ in }) throws -> URL {
        let folder = try recoveryFolder(label: label)
        let destination = folder.appendingPathComponent(Self.appFile)
        try beforeMove(destination)
        try FileManager.default.moveItem(at: app, to: destination)
        return destination
    }
    /// Same exclusive lock as ConversationStore. Keep the inode in place while
    /// copying; a running app cannot race its final save against our snapshot.
    private func lockLibrary() throws -> Int32 {
        for path in [applications, backups, library] {
            if FileManager.default.fileExists(atPath: path.path), path.standardizedFileURL.resolvingSymlinksInPath() != path.standardizedFileURL {
                throw Self.failure("Installer destinations must not be symbolic links. Nothing changed.")
            }
        }
        guard FileManager.default.fileExists(atPath: library.path) else { return -1 }
        let fd = Darwin.open(library.appendingPathComponent(".conversation.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Self.failure("Cannot lock the \(StagingInstaller.stagingWord)library. Nothing changed.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw Self.failure("\(AppEdition.displayName) still has its library open. Quit it before installing or rolling back.") }
        return fd
    }
    private func plannedReceipt() -> URL {
        receipts.appendingPathComponent(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-") + "-" + UUID().uuidString.prefix(8) + ".json")
    }
    private func writeReceipt(_ value: [String: Any], to url: URL? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        let url = url ?? plannedReceipt()
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
        return url
    }

    /// What an install or rollback had done when it was interrupted. Every path is
    /// saved BEFORE the move it describes, so a crash at any point can be undone.
    struct InterruptedOperation: Codable, Equatable {
        var version = 1
        var attempt = UUID()
        var action: String
        /// Whether a Staging app was installed when the operation began.
        var hadPrevious: Bool
        /// Where the previously installed app is (being) retained.
        var retainedPrevious: String?
        /// Restore only: where the later library is (being) moved aside.
        var laterLibrary: String?
        var libraryReplacementBegan = false
        /// Planned receipt; once it exists the operation committed.
        var receipt: String?
    }
    func interruptedOperation() -> InterruptedOperation? {
        var status = stat()
        guard lstat(interruptedMarker.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              let data = try? Data(contentsOf: interruptedMarker) else { return nil }
        return try? JSONDecoder().decode(InterruptedOperation.self, from: data)
    }
    private func saveInterrupted(_ value: InterruptedOperation) throws {
        try beforeRecordSave(value)
        let data = try JSONEncoder().encode(value)
        let temporary = backups.appendingPathComponent(".operation-\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Self.failure("Cannot record the operation's progress. Nothing more was changed.") }
        defer { Darwin.close(fd); unlink(temporary.path) }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == data.count, fsync(fd) == 0, rename(temporary.path, interruptedMarker.path) == 0 else {
            throw Self.failure("Cannot record the operation's progress. Nothing more was changed.")
        }
        let directory = Darwin.open(backups.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if directory >= 0 { _ = fsync(directory); Darwin.close(directory) }
    }
    private func clearInterrupted() { unlink(interruptedMarker.path) }
    private static func isRealFolder(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFDIR
    }
    /// Puts the library that was in place before a rollback back where it was. A partly restored
    /// one is moved to `incomplete`, never deleted. Returns only once the library is confirmed back.
    private func putLibraryBack(from later: URL, incomplete: URL) throws {
        let files = FileManager.default
        guard Self.isRealFolder(later) else { throw Self.failure("The library moved aside is not at \(later.path).") }
        if files.fileExists(atPath: library.path) { try files.moveItem(at: library, to: incomplete) }
        try files.moveItem(at: later, to: library)
        guard Self.isRealFolder(library), !files.fileExists(atPath: later.path) else { throw Self.failure("The library could not be confirmed back at \(library.path).") }
    }
    /// The operation's record may be erased only when the app and library it moved are both back.
    /// Nil: confirmed. Otherwise, what is still out of place.
    /// `previous` is the app's files as they were, so one that was already damaged still compares.
    private func notPutBack(_ marker: InterruptedOperation, previous: [String: String]?) -> String? {
        if marker.hadPrevious {
            guard Self.isRealFolder(target) else { return "The previous \(StagingInstaller.stagingWord)app is not back at \(target.path)." }
            if let previous, (try? Self.manifest(target)) != previous { return "The app at \(target.path) is not the one that was installed." }
        }
        if let later = marker.laterLibrary {
            if FileManager.default.fileExists(atPath: later) { return "The library is still at \(later)." }
            if !Self.isRealFolder(library) { return "The library is not back at \(library.path)." }
        }
        return nil
    }
    /// Undoes an install or rollback that a crash or kill interrupted before its receipt
    /// was saved, putting back the app (and, for rollback, the library) that was in place
    /// when it began. Incomplete copies are retained, never deleted. Call with both locks held.
    private func repairInterrupted() throws -> String? {
        guard hasInterruptedOperation else { return nil }
        guard let marker = interruptedOperation() else { throw Self.failure("An interrupted \(StagingInstaller.stagingWord)operation left unreadable progress at \(interruptedMarker.path). Nothing was changed; inspect it before installing.") }
        let files = FileManager.default
        if let receipt = marker.receipt, files.fileExists(atPath: receipt) {
            clearInterrupted(); return "The interrupted \(marker.action) had already saved its receipt; nothing needed repair."
        }
        progress("Repairing an interrupted \(StagingInstaller.stagingWord)\(marker.action) before continuing…")
        var notes: [String] = []
        let before = marker.retainedPrevious.flatMap { try? Self.manifest(URL(fileURLWithPath: $0)) }
        if let later = marker.laterLibrary, files.fileExists(atPath: later) {
            let incomplete = URL(fileURLWithPath: later).deletingLastPathComponent().appendingPathComponent("Incomplete Restored Library \(UUID().uuidString.prefix(8))")
            let partial = files.fileExists(atPath: library.path)
            try putLibraryBack(from: URL(fileURLWithPath: later), incomplete: incomplete)
            if partial { notes.append("The partly restored library was kept at \(incomplete.path).") }
            notes.append("The library in place before the rollback was put back.")
        } else if marker.libraryReplacementBegan, marker.laterLibrary == nil, files.fileExists(atPath: library.path) {
            let incomplete = backups.appendingPathComponent("Incomplete Restored Library \(UUID().uuidString.prefix(8))")
            try files.moveItem(at: library, to: incomplete); notes.append("A partly restored library (none existed before) was kept at \(incomplete.path).")
        }
        if let previous = marker.retainedPrevious.map(URL.init(fileURLWithPath:)), files.fileExists(atPath: previous.path) {
            let outcome = rollback(previous: previous)
            guard outcome.restored else { throw Self.failure("Repairing the interrupted \(marker.action) could not finish. " + outcome.text) }
            notes.append(outcome.text)
        } else if !marker.hadPrevious, files.fileExists(atPath: target.path) {
            let outcome = rollback(previous: nil)
            guard outcome.restored else { throw Self.failure("Repairing the interrupted \(marker.action) could not finish. " + outcome.text) }
            notes.append(outcome.text)
        } else {
            notes.append("The installed \(StagingInstaller.stagingWord)app had not been replaced yet.")
        }
        if let problem = notPutBack(marker, previous: before) {
            throw Self.failure("Repairing the interrupted \(marker.action) could not finish. \(problem) Its record is kept at \(interruptedMarker.path), so the next install or rollback tries again.")
        }
        clearInterrupted()
        let text = "Repaired an interrupted \(StagingInstaller.stagingWord)\(marker.action): " + notes.joined(separator: " ")
        progress(text)
        return text
    }
    /// Finishes only what an interrupted install or rollback left undone. Nil: nothing was.
    /// `seen`: the app and the record when the repair was asked for. Anything else is refused.
    func repair(seen: InstalledState? = nil) throws -> String? {
        guard !isRunning() else { throw Self.failure("\(AppEdition.displayName) is open. Quit it first; nothing was changed.") }
        let operation = try lockOperation(); defer { Darwin.close(operation) }
        let lock = try lockLibrary(); defer { if lock >= 0 { Darwin.close(lock) } }
        try requireUnchanged(since: nil, seen)
        return try repairInterrupted()
    }
    /// Real-world actions cannot be rolled back with a conversation snapshot.
    /// Keep the newest control rules/audit/task history, then pause running tasks
    /// so an older library cannot automatically repeat already-performed work.
    private func preserveComputerControl(from laterLibrary: URL?, retained: URL) throws -> [String: Any] {
        let files = FileManager.default, name = "Computer Control"
        let target = library.appendingPathComponent(name)
        var latestPreserved = false
        if let latest = laterLibrary?.appendingPathComponent(name) {
            var status = stat()
            if lstat(latest.path, &status) == 0 {
                guard (status.st_mode & S_IFMT) == S_IFDIR else { throw Self.failure("The newer computer-control history is not a real directory. Nothing was discarded.") }
                let expected = try Self.manifest(latest)
                try files.createDirectory(at: library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                var old = stat()
                if lstat(target.path, &old) == 0 { try files.moveItem(at: target, to: retained.appendingPathComponent("Snapshot Computer Control")) }
                try files.copyItem(at: latest, to: target)
                guard try Self.manifest(target) == expected else { throw Self.failure("The newer computer-control history did not copy exactly.") }
                latestPreserved = true
            } else if errno != ENOENT { throw Self.failure("Cannot inspect the newer computer-control history.") }
        }
        var paused = 0, status = stat()
        if lstat(target.path, &status) == 0 {
            guard (status.st_mode & S_IFMT) == S_IFDIR else { throw Self.failure("Computer-control history must be a real directory.") }
            let tasks = target.appendingPathComponent("tasks.json")
            if lstat(tasks.path, &status) == 0 {
                guard (status.st_mode & S_IFMT) == S_IFREG,
                      var values = try JSONSerialization.jsonObject(with: Data(contentsOf: tasks)) as? [[String: Any]] else { throw Self.failure("Cannot safely pause the saved agent tasks. The previous library is retained.") }
                for index in values.indices where values[index]["state"] as? String == "running" {
                    paused += 1
                    values[index]["state"] = "blocked"
                    values[index]["resumeAfterRestart"] = false
                    values[index]["updatedAt"] = ISO8601DateFormatter().string(from: Date())
                    let reason = "Paused after \(StagingInstaller.stagingWord)rollback. Check the current state before resuming."
                    let oldNote = values[index]["note"] as? String ?? ""
                    values[index]["note"] = oldNote.isEmpty ? reason : oldNote + "\n" + reason
                    values[index]["progress"] = (values[index]["progress"] as? String ?? "") + " · paused after rollback"
                }
                if paused > 0 { try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys, .prettyPrinted]).write(to: tasks, options: .atomic) }
            } else if errno != ENOENT { throw Self.failure("Cannot inspect saved agent tasks before rollback.") }
        } else if errno != ENOENT { throw Self.failure("Cannot inspect restored computer-control history.") }
        return ["latestHistoryPreserved": latestPreserved, "runningTasksPaused": paused]
    }
    /// Report rollback only after each move succeeds. Never hide a retained app's
    /// location or promise restoration when a filesystem failure prevented it.
    /// Recovery after first launch is app-only. Refuse a changed destination or a library
    /// already claimed by another build, even if the helper's earlier observation said otherwise.
    func restoreUnclaimedApp(from backup: URL, replacing expected: InstalledUpdateBuild) throws {
        let operation = try lockOperation(); defer { Darwin.close(operation) }
        let lock = try lockLibrary(); defer { if lock >= 0 { Darwin.close(lock) } }
        guard !isRunning(), try InstalledUpdateBuild.read(target) == expected else {
            throw Self.failure("The updated app is still running or its bundle changed. Nothing restored.")
        }
        let prior = try InstalledUpdateBuild.read(backup)
        guard let current = try LibraryBuildRecord.read(in: library),
              current.builtAt == prior.builtAt, current.revision == prior.revision else {
            throw Self.failure("The library no longer belongs to the previous app. Nothing restored.")
        }
        let verified = try Self.identify(backup)
        guard verified.signatureValid else { throw Self.failure("The backup app's signature did not verify. Nothing restored.") }
        let stage = backup.deletingLastPathComponent().appendingPathComponent("Verified restore " + UUID().uuidString + ".app")
        try FileManager.default.copyItem(at: backup, to: stage)
        var exchanged = false
        defer { if !exchanged { try? FileManager.default.removeItem(at: stage) } }
        let copy = try Self.identify(stage)
        guard copy.signatureValid, copy.manifestSHA256 == verified.manifestSHA256 else {
            throw Self.failure("The copy of the backup app could not be verified. Nothing restored.")
        }
        // Same-volume atomic exchange. Until the swap succeeds, the installed target is untouched.
        guard renamex_np(stage.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Self.failure("Could not put the verified previous app back: " + String(cString: strerror(errno)))
        }
        exchanged = true
        let failed = backup.deletingLastPathComponent().appendingPathComponent("Failed Update " + UUID().uuidString + ".app")
        // If naming the retained bundle fails, its staging path still preserves it.
        try? FileManager.default.moveItem(at: stage, to: failed)
    }

    /// `aside`: an existing recovery folder that keeps the incomplete app. Without one, a new folder
    /// is made, which first copies the whole library and so needs the disk space to do it.
    private func rollback(previous: URL?, aside: URL? = nil) -> (text: String, restored: Bool) {
        do {
            if FileManager.default.fileExists(atPath: target.path) {
                if let aside { try FileManager.default.moveItem(at: target, to: aside.appendingPathComponent("Incomplete \(AppEdition.displayName) \(UUID().uuidString.prefix(8)).app")) }
                else { _ = try retain(target, label: "incomplete") }
            }
            if let previous {
                try FileManager.default.moveItem(at: previous, to: target)
                return ("The previously installed \(StagingInstaller.stagingWord)app was put back.", true)
            }
            return ("No previous \(StagingInstaller.stagingWord)app was installed; the incomplete copy was retained in \(backups.path).", true)
        } catch {
            return ("Automatic restoration could not finish: \(error.localizedDescription). Previous app retained at \(previous?.path ?? "none"); inspect \(target.path) before opening \(StagingInstaller.appWord).", false)
        }
    }
    /// Replaces the installed Staging app with `candidate`, which must still be byte-for-
    /// byte what Jason reviewed. The previous bundle is moved aside, never deleted; any
    /// failure restores it. Returns the receipt, including the installed identity.
    /// True when `running` is the installed Staging app, so it may update itself.
    func isInstalledCopy(_ running: URL) -> Bool {
        running.standardizedFileURL.resolvingSymlinksInPath().path == target.standardizedFileURL.resolvingSymlinksInPath().path
    }
    /// Kept as a fail-closed boundary for callers of older versions. Self updates
    /// now use the bundled helper after exit, never a live library snapshot.
    func installReplacingRunning(candidate: URL, reviewed: Identity, running: URL) throws -> [String: Any] {
        guard isInstalledCopy(running) else { throw Self.failure("This \(StagingInstaller.stagingWord)app is not the copy installed in Applications, so it cannot update itself. Nothing was changed.") }
        throw Self.failure("Finish saving and quit \(StagingInstaller.appWord) first. Use the bundled installer helper to install after exit, with a matched library backup.")
    }
    /// Reopens `app` once process `pid` has exited, so two copies never share the library.
    static func relaunchAfterExit(_ app: URL, pid: Int32 = getpid()) throws {
        try StagingInstallScope.refuseChildLaunch("Relaunching \(StagingInstaller.appWord)")
        let job = Process(); job.executableURL = URL(fileURLWithPath: "/bin/sh")
        job.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.3; done; /usr/bin/open \"$2\"", "silkwire-relaunch", String(pid), app.path]
        try job.run()
    }
    func install(candidate: URL, reviewed: Identity, replacingRunning: Bool = false) throws -> [String: Any] {
        progress("Rechecking the candidate bytes and signature…")
        let current = try Self.identify(candidate)
        guard current.manifestSHA256 == reviewed.manifestSHA256, current.executableSHA256 == reviewed.executableSHA256 else { throw Self.failure("The candidate changed after you reviewed it. Nothing was installed.") }
        guard current.signatureValid else { throw Self.failure("The candidate's code signature does not verify. Nothing was installed.") }
        if !hasInterruptedOperation, let installed = try checkedInstalled(), installed.signatureValid, installed.manifestSHA256 == current.manifestSHA256 {
            progress("This exact build is already installed and verified. No backup or replacement is needed.")
            return ["action": "already-installed", "installed": installed.asJSON, "target": target.path, "libraryModified": false, "backup": NSNull(), "receiptPath": NSNull()]
        }
        guard candidate.standardizedFileURL.path != target.standardizedFileURL.path else { throw Self.failure("That bundle is already the installed \(StagingInstaller.stagingWord)app.") }
        guard !replacingRunning, !isRunning() else { throw Self.failure("\(AppEdition.displayName) is open. Quit it first; nothing was changed.") }
        progress("Acquiring the \(StagingInstaller.stagingWord)installer and library locks…")
        let operation = try lockOperation(); defer { Darwin.close(operation) }
        let lock = try lockLibrary(); defer { if lock >= 0 { Darwin.close(lock) } }
        let repaired = try repairInterrupted()
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        progress("Checking the installed \(StagingInstaller.stagingWord)app…")
        let previous = try checkedInstalled()
        var backup: URL?
        var marker = InterruptedOperation(action: "install", hadPrevious: FileManager.default.fileExists(atPath: target.path))
        try saveInterrupted(marker)
        let point: URL
        do {
            if marker.hadPrevious { backup = try retain(target, label: "before-install") { marker.retainedPrevious = $0.path; try saveInterrupted(marker) } }
            point = try backup?.deletingLastPathComponent() ?? recoveryFolder(label: "before-first-install")
        } catch {
            // Nothing replaced yet; put back anything already moved aside.
            if let backup, !FileManager.default.fileExists(atPath: target.path) { try? FileManager.default.moveItem(at: backup, to: target) }
            if !FileManager.default.fileExists(atPath: marker.retainedPrevious ?? "/nonexistent") { clearInterrupted() }
            throw error
        }
        do {
            progress("Installing the verified candidate after its matched backup…")
            try FileManager.default.copyItem(at: candidate, to: target)
            progress("Verifying the installed app bytes and signature…")
            let result = try Self.identify(target)
            guard result.manifestSHA256 == reviewed.manifestSHA256, result.signatureValid else { throw Self.failure("Installed bytes did not match the reviewed candidate.") }
            var receipt: [String: Any] = ["action": "install", "candidate": reviewed.asJSON, "installed": result.asJSON, "target": target.path, "libraryModified": false, "at": ISO8601DateFormatter().string(from: Date())]
            receipt["previous"] = previous?.asJSON ?? NSNull(); receipt["backup"] = backup?.path ?? NSNull()
            receipt["recoveryPoint"] = point.path; receipt["libraryBackup"] = point.appendingPathComponent("Library").path
            receipt["attempt"] = marker.attempt.uuidString
            if let repaired { receipt["repairedInterrupted"] = repaired }
            progress("Saving the install receipt…")
            let planned = plannedReceipt(); marker.receipt = planned.path; try saveInterrupted(marker)
            receipt["receiptPath"] = planned.path
            _ = try writeReceipt(receipt, to: planned)
            clearInterrupted()
            return receipt
        } catch {
            let outcome = rollback(previous: backup)
            if outcome.restored { clearInterrupted() }
            throw Self.failure("Installation failed. " + outcome.text + " " + error.localizedDescription)
        }
    }
    /// Restores a retained backup. The currently installed bundle is retained too, and
    /// the backup itself is copied, not consumed, so recovery can be repeated.
    struct LibraryRecoveryReview: Equatable {
        /// Something that is in the app now and would leave it.
        struct Leaving: Equatable {
            enum Kind: Equatable { case added, changed, draft }
            let kind: Kind
            let author: String
            let room: String
            let date: Date?
            let text: String
            var line: String {
                let when = date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? (kind == .draft ? "Unsent draft" : "Date not recorded")
                let who = [when, kind == .draft ? "" : author, room, kind == .changed ? "changed since" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
                let short = text.replacingOccurrences(of: "\n", with: " ")
                return who + "\n" + (short.count > 280 ? short.prefix(280) + "…" : short)
            }
        }
        let damaged: Bool
        let summary: String
        /// Messages (newest first), then drafts, that would leave the app.
        let leaving: [Leaving]
        /// 64 hex digits: the first half is the library and backup, the second half is what was
        /// installed (`InstalledState`). Callers carry it whole, so both reach the installer.
        let fingerprint: String
        static func libraryPart(_ fingerprint: String) -> Substring { fingerprint.prefix(32) }
        static func installedPart(_ fingerprint: String) -> Substring { fingerprint.suffix(32) }
        var list: String { leaving.isEmpty ? "No messages or drafts would leave the app." : leaving.map(\.line).joined(separator: "\n\n") }
    }
    /// A restore was approved for a library that has since changed: show it again and ask again.
    static let reviewAgainCode = 9
    private static func reviewAgain(_ text: String) -> NSError {
        NSError(domain: "Silkwire.StagingInstaller", code: reviewAgainCode, userInfo: [NSLocalizedDescriptionKey: text])
    }
    /// Files in the library folder that Silkwire rewrites by itself while it is open or closing.
    /// None holds conversations, and a rollback keeps every one in Later Library. A change to
    /// one is not a change to what was reviewed. Computer Control always stays the newest.
    private static let bookkeeping = [".conversation.lock", ".SQLite Library.migration-lock", "SQLite Library/Library.sqlite-shm", LibraryBuildRecord.name]
    private static let bookkeepingFolders = ["Computer Control/", "Diagnostics/", "Runtime/", "Host Ownership/", "Logs/"]
    private static func withoutBookkeeping(_ manifest: [String: String]) -> [String: String] {
        manifest.filter { entry in !bookkeeping.contains(entry.key) && !bookkeepingFolders.contains { entry.key.hasPrefix($0) } }
    }

    /// What restoring this backup's library would take out of the app. It changes nothing. It is
    /// repeated under both installer locks immediately before a restore. Private copies are read,
    /// so SQLite cannot touch the active library or the recovery point.
    func reviewLibraryRecovery(backup: Backup) throws -> LibraryRecoveryReview {
        // Read first: an app swapped in while the libraries are read is then not the reviewed one.
        let installed = try installedState()
        let folder = backup.path.deletingLastPathComponent()
        let point = folder.appendingPathComponent("RecoveryPoint.json")
        let data = try Data(contentsOf: point)
        guard let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              receipt["libraryPath"] as? String == library.path,
              let expected = receipt["libraryManifest"] as? [String: String] else {
            throw Self.failure("This backup has no verified snapshot of this library. Nothing restored.")
        }
        let snapshot = folder.appendingPathComponent("Library")
        guard try Self.manifest(snapshot) == expected else {
            throw Self.failure("The library snapshot changed. Nothing restored.")
        }
        guard Self.isRealFolder(library) else { throw Self.failure("There is no \(StagingInstaller.stagingWord)library at \(library.path). Nothing restored.") }
        // Silkwire may be open and saving during the first review, so look again if it moved.
        var settled: (files: [String: String], content: RecoveryContent)?
        for _ in 0..<3 where settled == nil {
            let before = try Self.withoutBookkeeping(Self.manifest(library))
            let content = try Self.readForRecovery(library)
            if try Self.withoutBookkeeping(Self.manifest(library)) == before { settled = (before, content) }
        }
        guard let (files, active) = settled else {
            throw Self.failure("The library kept changing during the review. Wait for replies to finish, then try again. Nothing restored.")
        }
        let saved = try Self.readForRecovery(snapshot)
        guard saved.damage.isEmpty else { throw Self.failure("The recovery snapshot is damaged too. Nothing restored.") }
        let dated = (receipt["savedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? backup.savedAt
        guard let dated else { throw Self.failure("The snapshot date is unavailable. Nothing restored.") }

        func leaving(_ message: RecoveryMessage, _ kind: LibraryRecoveryReview.Leaving.Kind) -> LibraryRecoveryReview.Leaving {
            .init(kind: kind, author: message.author, room: active.rooms[message.room]?.title ?? "", date: message.date == .distantPast ? nil : message.date, text: message.text)
        }
        var messages: [LibraryRecoveryReview.Leaving] = [], detailsOnly = 0
        for (id, message) in active.messages {
            guard let old = saved.messages[id] else { messages.append(leaving(message, .added)); continue }
            if old.text != message.text || old.author != message.author { messages.append(leaving(message, .changed)) }
            else if old.body != message.body { detailsOnly += 1 }
        }
        messages.sort { ($0.date ?? .distantPast, $0.text) > ($1.date ?? .distantPast, $1.text) }
        let damaged = !active.damage.isEmpty
        if damaged, let newest = messages.first, newest.date == nil {
            throw Self.failure("Some messages would be lost, but their dates could not be verified. Nothing restored.")
        }
        let drafts = active.rooms.filter { !$0.value.draft.isEmpty && $0.value.draft != saved.rooms[$0.key]?.draft }
            .map { LibraryRecoveryReview.Leaving(kind: .draft, author: "", room: $0.value.title, date: nil, text: $0.value.draft) }.sorted { $0.room < $1.room }
        let returning = saved.messages.keys.filter { active.messages[$0] == nil }.count
        let newRooms = active.rooms.keys.filter { saved.rooms[$0] == nil }.count
        func count(_ number: Int, _ one: String, _ many: String) -> String { "\(number) \(number == 1 ? one : many)" }
        var parts = [damaged ? "The active library is damaged. \(active.damage.joined(separator: " "))" : "The library in the app now is healthy.",
                     "The snapshot is from \(dated.formatted(date: .abbreviated, time: .shortened))."]
        parts.append(messages.isEmpty && drafts.isEmpty ? "No messages or drafts would leave the app."
            : "\(count(messages.count, "message", "messages")) and \(count(drafts.count, "unsent draft", "unsent drafts")) written or changed since then would leave the app.")
        if newRooms > 0 { parts.append("\(count(newRooms, "newer room", "newer rooms")) would leave too.") }
        if detailsOnly > 0 { parts.append("\(count(detailsOnly, "older message goes", "older messages go")) back to earlier details, such as status or attachments, with the same words.") }
        if returning > 0 { parts.append("\(count(returning, "message", "messages")) removed since then would come back.") }
        parts.append("Settings, memory and everything else in the library go back to that time too. The newer library is kept whole, in a “Later Library” folder inside \(StagingInstaller.backupsName). It is never deleted.")
        let digest = try Self.sha(JSONSerialization.data(withJSONObject: files.filter { !$0.key.hasPrefix("SQLite Library/Library.sqlite") }, options: [.sortedKeys])
            + Data(active.rowDigest.utf8) + Data(active.damage.joined().utf8) + data)
        return LibraryRecoveryReview(damaged: damaged, summary: parts.joined(separator: " "), leaving: messages + drafts,
                                     fingerprint: String(LibraryRecoveryReview.libraryPart(digest) + LibraryRecoveryReview.installedPart(installed.fingerprint)))
    }

    private struct RecoveryMessage {
        let author: String
        let text: String
        let date: Date
        let body: String
        let room: String
    }
    private struct RecoveryContent {
        var damage: [String] = []
        var messages: [String: RecoveryMessage] = [:]
        var rooms: [String: (title: String, draft: String)] = [:]
        /// Every saved row, whatever file (database or write-ahead log) it is in right now.
        var rowDigest = ""
    }

    private static func readForRecovery(_ root: URL) throws -> RecoveryContent {
        let source = root.appendingPathComponent("SQLite Library/Library.sqlite")
        let files = FileManager.default
        let temp = SilkwireTemporary.directory.appendingPathComponent("Silkwire recovery review " + UUID().uuidString)
        try files.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: temp) }
        for suffix in ["", "-wal", "-journal"] {
            let from = URL(fileURLWithPath: source.path + suffix)
            if !suffix.isEmpty && !files.fileExists(atPath: from.path) { continue }
            let type = try from.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard type.isRegularFile == true, type.isSymbolicLink != true else {
                throw Self.failure("The library cannot be reviewed safely. Nothing restored.")
            }
            try files.copyItem(at: from, to: temp.appendingPathComponent(from.lastPathComponent))
        }
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        let db = temp.appendingPathComponent(source.lastPathComponent)
        guard sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw Self.failure("Cannot inspect the library's messages safely. Nothing restored.")
        }
        func query(_ sql: String, _ row: (OpaquePointer) throws -> Void) throws {
            var prepared: OpaquePointer?
            defer { sqlite3_finalize(prepared) }
            guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
                throw Self.failure("Cannot verify the library and identify newer messages. Nothing restored.")
            }
            var status = sqlite3_step(prepared)
            while status == SQLITE_ROW { try row(prepared); status = sqlite3_step(prepared) }
            guard status == SQLITE_DONE else { throw Self.failure("The library's messages could not be reviewed completely. Nothing restored.") }
        }
        func text(_ statement: OpaquePointer, _ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }
        var content = RecoveryContent()
        try query("PRAGMA integrity_check") { if text($0, 0) != "ok" { content.damage.append("SQLite integrity check failed.") } }
        try query("PRAGMA foreign_key_check") { _ in if content.damage.isEmpty { content.damage.append("Some saved rows point to records that are missing.") } }
        var tables: Set<String> = []
        try query("SELECT name FROM sqlite_master WHERE type = 'table'") { tables.insert(text($0, 0)) }
        if tables.contains("conversations") {
            try query("SELECT id, title, body FROM conversations") {
                let body = try JSONSerialization.jsonObject(with: Data(text($0, 2).utf8)) as? [String: Any]
                content.rooms[text($0, 0)] = (text($0, 1), body?["draft"] as? String ?? "")
            }
        }
        try query("SELECT id, author, text, body, conversation_id FROM messages") {
            let body = text($0, 3)
            guard let object = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else {
                throw Self.failure("A saved message could not be read. Nothing restored.")
            }
            let seconds = object["createdAt"] as? Double
            content.messages[text($0, 0)] = RecoveryMessage(author: text($0, 1), text: text($0, 2),
                date: seconds.map(Date.init(timeIntervalSinceReferenceDate:)) ?? .distantPast, body: body, room: text($0, 4))
        }
        try query("SELECT DISTINCT sha256, byte_count FROM attachments") {
            let digest = text($0, 0)
            guard digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                if content.damage.isEmpty { content.damage.append("A saved attachment reference is invalid.") }
                return
            }
            let media = source.deletingLastPathComponent().appendingPathComponent("Media/\(digest.prefix(2))/\(digest)")
            var info = stat()
            if lstat(media.path, &info) != 0 {
                if errno != ENOENT { throw Self.failure("An attachment could not be checked. Nothing restored.") }
                if content.damage.isEmpty { content.damage.append("A saved attachment is missing.") }
            } else if (info.st_mode & S_IFMT) != S_IFREG || info.st_size != sqlite3_column_int64($0, 1) {
                if content.damage.isEmpty { content.damage.append("A saved attachment is damaged.") }
            }
        }
        var rows = SHA256()
        for (table, order) in [("meta", "key"), ("conversations", "id"), ("messages", "id"), ("attachments", "message_id, position")] where tables.contains(table) {
            rows.update(data: Data((table + "\n").utf8))
            try query("SELECT * FROM \(table) ORDER BY \(order)") { row in
                for column in 0..<sqlite3_column_count(row) {
                    let value = Data(text(row, column).utf8)
                    rows.update(data: Data("\(value.count):".utf8)); rows.update(data: value)
                }
            }
        }
        content.rowDigest = rows.finalize().map { String(format: "%02x", $0) }.joined()
        return content
    }

    /// `libraryApproval` is the fingerprint of the review Jason confirmed. If the library has changed
    /// since, `askAgain` shows him the new review, with both locks held; without it, nothing is restored.
    /// The same fingerprint says what was installed, and `seen` is what the caller found installed before
    /// it waited for its turn. If either differs now, nothing is repaired, moved or asked again.
    func recover(backup: Backup, reviewed: Identity, libraryApproval: String? = nil, seen: InstalledState? = nil, askAgain: ((LibraryRecoveryReview) -> Bool)? = nil) throws -> [String: Any] {
        progress("Checking the selected rollback app and matched library…")
        let folder = backups.standardizedFileURL.resolvingSymlinksInPath().path
        guard backup.path.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(folder + "/") else { throw Self.failure("Choose a backup from the \(StagingInstaller.backupsName) folder.") }
        let current = try Self.identify(backup.path)
        guard current.manifestSHA256 == reviewed.manifestSHA256 else { throw Self.failure("The backup changed after you reviewed it. Nothing was restored.") }
        guard current.signatureValid else { throw Self.failure("The backup's code signature does not verify. Nothing was restored.") }
        guard !isRunning() else { throw Self.failure("\(AppEdition.displayName) is open. Quit it first; nothing was changed.") }
        let operation = try lockOperation(); defer { Darwin.close(operation) }
        let lock = try lockLibrary(); defer { if lock >= 0 { Darwin.close(lock) } }
        try requireUnchanged(since: libraryApproval, seen)
        let repaired = try repairInterrupted()
        guard FileManager.default.fileExists(atPath: backup.path.path) else { throw Self.failure("The selected backup was used to repair an interrupted operation and is now installed. Nothing more was restored. " + (repaired ?? "")) }
        let pointURL = backup.path.deletingLastPathComponent().appendingPathComponent("RecoveryPoint.json")
        var restoreLibrary = false, libraryExisted = false
        var libraryManifest: [String: String]?
        var pointStatus = stat()
        if lstat(pointURL.path, &pointStatus) == 0 {
            guard (pointStatus.st_mode & S_IFMT) == S_IFREG else { throw Self.failure("Recovery point metadata must be a regular file. Nothing restored.") }
            guard let point = try JSONSerialization.jsonObject(with: Data(contentsOf: pointURL)) as? [String: Any],
                  point["version"] as? Int == 1, point["libraryPath"] as? String == library.path,
                  let existed = point["libraryExisted"] as? Bool else { throw Self.failure("The recovery point does not match this \(StagingInstaller.stagingWord)library.") }
            if existed {
                guard var approved = libraryApproval else {
                    throw Self.failure("Going back replaces the library, so it needs your review of the messages that would leave the app. Nothing restored.")
                }
                progress("Checking the library against what you reviewed…")
                var review = try reviewLibraryRecovery(backup: backup)
                // Only the library half: a reviewed repair has just changed what is installed.
                while LibraryRecoveryReview.libraryPart(approved) != LibraryRecoveryReview.libraryPart(review.fingerprint) {
                    guard let askAgain else { throw Self.reviewAgain("The library changed after you reviewed it. Nothing restored. Review it again.") }
                    progress("The library changed after you reviewed it. Waiting for your answer…")
                    guard askAgain(review) else { throw Self.failure("You kept the current library. Nothing was changed.") }
                    approved = review.fingerprint
                    review = try reviewLibraryRecovery(backup: backup)
                }
                libraryExisted = true
                restoreLibrary = true
            } else if FileManager.default.fileExists(atPath: library.path) {
                throw Self.failure("This backup predates the active library. Nothing restored.")
            }
            if existed {
                var snapshotStatus = stat()
                let snapshot = backup.path.deletingLastPathComponent().appendingPathComponent("Library")
                guard lstat(snapshot.path, &snapshotStatus) == 0, (snapshotStatus.st_mode & S_IFMT) == S_IFDIR else { throw Self.failure("The library backup must be a real directory, not a link. Nothing restored.") }
                guard let expected = point["libraryManifest"] as? [String: String],
                      try Self.manifest(snapshot) == expected else { throw Self.failure("The library backup changed. Nothing restored.") }
                libraryManifest = expected
            }
        } else if errno != ENOENT { throw Self.failure("Cannot inspect recovery point metadata. Nothing restored.")
        }
        let previous = try checkedForRollback(), previousFiles = Self.isRealFolder(target) ? try Self.manifest(target) : nil
        var retained: URL?
        var marker = InterruptedOperation(action: "rollback", hadPrevious: FileManager.default.fileExists(atPath: target.path))
        try saveInterrupted(marker)
        let retainedFolder: URL
        do {
            if marker.hadPrevious { retained = try retain(target, label: "before-recovery") { marker.retainedPrevious = $0.path; try saveInterrupted(marker) } }
            retainedFolder = try retained?.deletingLastPathComponent() ?? recoveryFolder(label: "before-recovery")
        } catch {
            if let retained, !FileManager.default.fileExists(atPath: target.path) { try? FileManager.default.moveItem(at: retained, to: target) }
            if !FileManager.default.fileExists(atPath: marker.retainedPrevious ?? "/nonexistent") { clearInterrupted() }
            throw error
        }
        var displacedLibrary: URL?
        var libraryReplacementBegan = false
        var control: [String: Any] = ["latestHistoryPreserved": false, "runningTasksPaused": 0]
        do {
            progress("Restoring the matched \(StagingInstaller.stagingWord)app and library…")
            try FileManager.default.copyItem(at: backup.path, to: target)
            let result = try Self.identify(target)
            guard result.manifestSHA256 == reviewed.manifestSHA256, result.signatureValid else { throw Self.failure("Restored bytes or signature did not match the backup.") }
            if restoreLibrary {
                if FileManager.default.fileExists(atPath: library.path) {
                    let saved = retainedFolder.appendingPathComponent("Later Library")
                    marker.laterLibrary = saved.path; try saveInterrupted(marker)
                    do { try FileManager.default.moveItem(at: library, to: saved) }
                    catch {
                        // The library never left. Set any partial copy apart, so a repair can't take it for the library.
                        if Self.isRealFolder(library) {
                            if FileManager.default.fileExists(atPath: saved.path) { try FileManager.default.moveItem(at: saved, to: retainedFolder.appendingPathComponent("Incomplete Later Library")) }
                            marker.laterLibrary = nil
                        }
                        throw error
                    }
                    displacedLibrary = saved
                }
                // From here the library is out of its place, whether or not the next save works.
                libraryReplacementBegan = true
                marker.libraryReplacementBegan = true; try saveInterrupted(marker)
                if libraryExisted {
                    try FileManager.default.copyItem(at: backup.path.deletingLastPathComponent().appendingPathComponent("Library"), to: library)
                    guard try Self.manifest(library) == libraryManifest else { throw Self.failure("Restored library bytes did not match the recovery point.") }
                }
                control = try preserveComputerControl(from: displacedLibrary, retained: retainedFolder)
            }
            var receipt: [String: Any] = ["action": "recover", "restoredFrom": backup.path.path, "installed": result.asJSON, "target": target.path, "libraryModified": restoreLibrary && (displacedLibrary != nil || libraryExisted), "laterLibraryRetained": displacedLibrary?.path ?? "", "at": ISO8601DateFormatter().string(from: Date())]
            receipt["previous"] = previous?.asJSON ?? NSNull(); receipt["retainedPrevious"] = retained?.path ?? NSNull()
            receipt["computerControl"] = control
            receipt["attempt"] = marker.attempt.uuidString
            if let repaired { receipt["repairedInterrupted"] = repaired }
            let planned = plannedReceipt(); marker.receipt = planned.path; try saveInterrupted(marker)
            receipt["receiptPath"] = planned.path
            _ = try writeReceipt(receipt, to: planned)
            clearInterrupted()
            return receipt
        } catch {
            var libraryOutcome = ""
            if libraryReplacementBegan {
                do {
                    let incomplete = retainedFolder.appendingPathComponent("Incomplete Restored Library")
                    if let displacedLibrary { try putLibraryBack(from: displacedLibrary, incomplete: incomplete) }
                    else if FileManager.default.fileExists(atPath: library.path) { try FileManager.default.moveItem(at: library, to: incomplete) }
                } catch { libraryOutcome = " The preceding library could not be put back; its verified recovery point is at \(retainedFolder.path). \(error.localizedDescription)" }
            }
            let outcome = rollback(previous: retained, aside: retainedFolder)
            // The record goes only once both are confirmed back; until then the next install,
            // rollback or repair finds it and finishes the job.
            let problem = notPutBack(marker, previous: previousFiles)
            if outcome.restored, libraryOutcome.isEmpty, problem == nil { clearInterrupted() }
            else { libraryOutcome += (problem.map { " " + $0 } ?? "") + " The next install or rollback first puts back what is still out of place." }
            throw Self.failure("Recovery failed. " + outcome.text + libraryOutcome + " " + error.localizedDescription)
        }
    }
}

struct LibraryBuildRecord: Codable, Equatable {
    static let name = "Last Opened Build.json"
    var builtAt: Date
    var revision: String

    static func read(in folder: URL) throws -> Self? {
        let data: Data
        do { data = try Data(contentsOf: folder.appendingPathComponent(name)) }
        catch {
            var cause: NSError? = error as NSError
            while let current = cause {
                if (current.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(current.code))
                    || (current.domain == NSPOSIXErrorDomain && current.code == Int(ENOENT)) { return nil }
                cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            throw error
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: data)
    }
}

struct InstalledUpdateBuild: Codable, Equatable {
    let version: String
    let builtAt: Date
    let revision: String
    let format: String?

    static func read(_ app: URL) throws -> Self {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = plist["CFBundleVersion"] as? String,
              let stamp = plist["SilkwireBuiltAt"] as? String,
              let date = ISO8601DateFormatter().date(from: stamp),
              let revision = plist["SilkwireGitRevision"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Self(version: version, builtAt: date, revision: revision, format: plist["SilkwireLibraryFormat"] as? String)
    }

    func owns(_ record: LibraryBuildRecord?) -> Bool {
        record?.builtAt == builtAt && record?.revision == revision
    }
}

#if SILKWIRE_UPDATER_TEST
enum UpdaterTestLaunch {
    private static let prefix = "silkwire-updater-test-"
    static func installer(for root: URL) -> StagingInstaller? {
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        guard canonical.deletingLastPathComponent().path == temporary.path,
              canonical.lastPathComponent.hasPrefix(prefix),
              (try? String(contentsOf: canonical.appendingPathComponent(".silkwire-updater-fixture"), encoding: .utf8)) == canonical.lastPathComponent else { return nil }
        let applications = canonical.appendingPathComponent("Applications", isDirectory: true)
        // A fixture with a Home folder stands in for a whole home: each edition's library is in its
        // own place there (Home/Library/Application Support/<edition folder>), chosen by the same
        // edition rules as the real app. Without one, the fixture's Library folder, as before.
        let home = canonical.appendingPathComponent("Home", isDirectory: true)
        let library = FileManager.default.fileExists(atPath: home.path)
            ? (AppEdition.current ?? .staging).liveLibrary(home: home)
            : canonical.appendingPathComponent("Library", isDirectory: true)
        guard applications.resolvingSymlinksInPath().path == applications.path,
              library.resolvingSymlinksInPath().path == library.path else { return nil }
        return StagingInstaller(applications: applications, library: library)
    }
    private static func mode() -> String? {
        guard let test = StagingInstaller.testInstallContext,
              let expected = try? String(contentsOf: test.applications.deletingLastPathComponent().appendingPathComponent("scenario"), encoding: .utf8) else { return nil }
        let fields = expected.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, String(fields[0]) == (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) else { return nil }
        return String(fields[1])
    }
    static func beforeRecord() {
        if mode() == "before-record" { _exit(81) }
        if mode() == "slow" { Thread.sleep(forTimeInterval: 15) }
    }
    static func willCommitRecord() throws {
        if mode() == "record-fails" { throw CocoaError(.fileWriteNoPermission) }
    }
    static func afterRecord() { if mode() == "after-record" { _exit(82) } }
    /// Between the two writes that claim a library for a newer build (review marker, then record).
    static func betweenMarkerAndRecord() { if mode() == "between-writes" { _exit(84) } }
    /// What this launch's job desk decided each time it asked "is this right after an update?"
    nonisolated(unsafe) static var reviewDecisions: [Bool] = []
    static func duringDraftMove() { if mode() == "draft-move" { _exit(83) } }
}
#endif
