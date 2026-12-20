import Foundation
import Darwin

/// Test isolation (Jason, Nov 30). Design: `handoffs/openclaw-eve/architecture-discovery-3/REPORT.md` §2.
///
/// Every test process gets one fresh synthetic storage root. `Scripts/test.swift` makes it under
/// the OS temporary folder, marks it, and points HOME, CFFIXED_USER_HOME and TMPDIR inside it. In a
/// test build (`SILKWIRE_TEST_HARNESS`) every place Silkwire keeps data resolves inside that root:
/// the library, Team Workspaces, Repository Claims, Host Ownership, background ledgers, About You
/// and its revocations, Setup, Runtime, logs, provider homes, temporary workspaces and preferences
/// (`SilkwireDefaults.store`). Web inspection is refused, because WebKit's helpers run outside the
/// process and can't be confined.
///
/// The gate runs before anything else in a test process (the runner inserts `TestIsolation.gate()`
/// as the first line of every suite). If the root is missing or unusable, or the process's home or
/// temporary folder is outside it, the process STOPS (exit 70). Nothing falls back to the Staging
/// library or any other real storage.
enum TestIsolation {
    static let rootVariable = "SILKWIRE_ISOLATED_ROOT"
    static let tokenVariable = "SILKWIRE_ISOLATED_TOKEN"
    static let sourceVariable = "SILKWIRE_SOURCE_CHECKOUT"
    /// Colon-separated extra roots a test must never touch, such as open Project folders.
    static let forbiddenVariable = "SILKWIRE_FORBIDDEN_ROOTS"
    static let markerName = "SILKWIRE-SYNTHETIC-ROOT"
    static func marker(token: String) -> String { "Silkwire synthetic test storage v1\n" + token + "\n" }
    static let stopExit: Int32 = 70
    /// The only parents a root may sit in (canonical forms of the OS temporary folders).
    static let temporaryParents = ["/private/tmp", "/private/var/folders"]

    /// The places directly under the root.
    enum Kind: String, CaseIterable {
        /// `WorkspaceEnvironment.current` in a test build (a development-style library).
        case library = "Library"
        /// `WorkspaceEnvironment.stagingSandbox` in a test build: Team Workspaces and background
        /// ledgers of any store that keeps the default workspace sandbox.
        case stagingLibrary = "Staging Library"
        case home = "Home"
        case temporary = "tmp"
    }

    /// One filesystem call the gate made, for a test's spy.
    struct Attempt: Equatable, CustomStringConvertible {
        let operation: String
        let path: String
        var description: String { operation + " " + path }
    }
    struct Refusal: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// Every filesystem call the gate makes goes through this opener, so a test can watch all of
    /// them. Nothing here follows a symbolic link.
    struct Opener {
        var status: (String) -> stat? = { path in
            var value = stat(); return lstat(path, &value) == 0 ? value : nil
        }
        var openDirectory: (String) -> Int32 = { path in Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        var openFileAt: (Int32, String) -> Int32 = { fd, name in openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        var makeDirectoryAt: (Int32, String) -> Int32 = { fd, name in mkdirat(fd, name, 0o700) }
        var createFileAt: (Int32, String) -> Int32 = { fd, name in openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        var statusAt: (Int32, String) -> stat? = { fd, name in
            var value = stat(); return fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 ? value : nil
        }

        /// The same calls, each reported to `record` (with its absolute path) before it runs.
        func watched(root: @escaping (Int32) -> String?, _ record: @escaping (Attempt) -> Void) -> Opener {
            let base = self
            var spied = base
            spied.status = { path in record(Attempt(operation: "lstat", path: path)); return base.status(path) }
            spied.openDirectory = { path in record(Attempt(operation: "open-directory", path: path)); return base.openDirectory(path) }
            spied.openFileAt = { fd, name in record(Attempt(operation: "open", path: (root(fd) ?? "?") + "/" + name)); return base.openFileAt(fd, name) }
            spied.makeDirectoryAt = { fd, name in record(Attempt(operation: "mkdir", path: (root(fd) ?? "?") + "/" + name)); return base.makeDirectoryAt(fd, name) }
            spied.statusAt = { fd, name in record(Attempt(operation: "lstat", path: (root(fd) ?? "?") + "/" + name)); return base.statusAt(fd, name) }
            spied.createFileAt = { fd, name in record(Attempt(operation: "create", path: (root(fd) ?? "?") + "/" + name)); return base.createFileAt(fd, name) }
            return spied
        }
    }

    /// Path components after removing "." and "..", with the /var and /tmp aliases written out.
    /// Pure text: this never touches the filesystem.
    static func components(_ path: String) -> [String] {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part)
        }
        if let first = parts.first, ["var", "tmp", "etc"].contains(first) { parts.insert("private", at: 0) }
        return parts
    }
    static func path(_ parts: [String]) -> String { "/" + parts.joined(separator: "/") }
    /// True when one path is the other or contains it, compared component by component.
    static func overlaps(_ a: [String], _ b: [String]) -> Bool {
        let shorter = a.count <= b.count ? a : b, longer = a.count <= b.count ? b : a
        return Array(longer.prefix(shorter.count)) == shorter
    }
    static func inside(_ child: [String], _ parent: [String]) -> Bool {
        child.count > parent.count && Array(child.prefix(parent.count)) == parent
    }

    /// The real account's protected places, from the password database (never from HOME, which a
    /// test process points elsewhere), plus the source checkout and any extra roots the runner names.
    static func defaultForbidden(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var roots = ["/Applications", "/Library", "/System", "/Users/Shared"]
        if let entry = getpwuid(getuid()) {
            let home = String(cString: entry.pointee.pw_dir)
            roots += [home] + ["Library/Application Support", "Library/Preferences", "Library/Containers", "Library/Group Containers",
                               "Library/Keychains", "Library/Caches", "Projects", "Applications", ".openclaw", ".claude", ".codex", ".grok", ".ssh", ".config"]
                .map { home + "/" + $0 }
        }
        if let source = environment[sourceVariable], source.hasPrefix("/") { roots.append(source) }
        roots += (environment[forbiddenVariable] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        return roots
    }

    /// A validated root, held open. Its methods never create or open anything outside it.
    final class Gate {
        let root: URL
        let parts: [String]
        let token: String
        let descriptor: Int32
        let device: dev_t
        let inode: ino_t
        let opener: Opener

        /// Validates `candidate` before anything else touches it: an absolute, canonical path with no
        /// link anywhere along it, inside an OS temporary folder, overlapping no forbidden root, a
        /// private directory owned by this account, carrying the synthetic marker with `token`, and
        /// (when `fresh`) holding nothing but the marker and its home and temporary folders.
        /// Forbidden roots are compared as text only; none of them is ever opened or inspected.
        init(root candidate: String, token: String, forbidden: [String], fresh: Bool = true, opener: Opener = Opener()) throws {
            func refuse(_ reason: String) -> Refusal { Refusal(reason: "Test storage refused: " + reason + " Nothing was opened outside it and nothing fell back to real storage.") }
            guard candidate.hasPrefix("/"), !token.isEmpty else { throw refuse("no absolute synthetic root or token was given.") }
            let parts = TestIsolation.components(candidate)
            guard TestIsolation.path(parts) == candidate else { throw refuse("the root \(candidate) is not written in canonical form.") }
            guard TestIsolation.temporaryParents.contains(where: { TestIsolation.inside(parts, TestIsolation.components($0)) }) else {
                throw refuse("the root \(candidate) is not inside an OS temporary folder.")
            }
            for protected in forbidden where TestIsolation.overlaps(parts, TestIsolation.components(protected)) {
                throw refuse("the root \(candidate) overlaps protected storage \(protected).")
            }
            // Walk every component from "/" down: each must exist and none may be a link.
            for depth in 1...parts.count {
                let prefix = TestIsolation.path(Array(parts.prefix(depth)))
                guard let value = opener.status(prefix) else { throw refuse("\(prefix) does not exist or can't be read.") }
                guard value.st_mode & S_IFMT != S_IFLNK else { throw refuse("\(prefix) is a symbolic link.") }
                if depth == parts.count {
                    guard value.st_mode & S_IFMT == S_IFDIR, value.st_uid == getuid(), value.st_mode & 0o077 == 0 else {
                        throw refuse("\(prefix) is not a private directory owned by this account.")
                    }
                }
            }
            let fd = opener.openDirectory(candidate)
            guard fd >= 0 else { throw refuse("\(candidate) could not be opened as a directory without following links.") }
            var opened = stat()
            guard fstat(fd, &opened) == 0, let named = opener.status(candidate), named.st_dev == opened.st_dev, named.st_ino == opened.st_ino else {
                close(fd); throw refuse("\(candidate) changed while it was being opened.")
            }
            let markerFD = opener.openFileAt(fd, TestIsolation.markerName)
            guard markerFD >= 0 else { close(fd); throw refuse("\(candidate) has no synthetic marker.") }
            var bytes = [UInt8](repeating: 0, count: 512)
            let count = read(markerFD, &bytes, bytes.count); close(markerFD)
            guard count > 0, String(decoding: bytes.prefix(count), as: UTF8.self) == TestIsolation.marker(token: token) else {
                close(fd); throw refuse("\(candidate) carries a different or damaged synthetic marker.")
            }
            if fresh {
                // A reused root would already hold a library or other places; the runner makes only these.
                let entries = (try? FileManager.default.contentsOfDirectory(atPath: candidate)) ?? ["?"]
                let allowed: Set<String> = [TestIsolation.markerName, Kind.home.rawValue, Kind.temporary.rawValue]
                guard Set(entries).isSubset(of: allowed) else { close(fd); throw refuse("\(candidate) is not fresh: it already holds \(entries.sorted().joined(separator: ", ")).") }
            }
            root = URL(fileURLWithPath: candidate, isDirectory: true); self.parts = parts; self.token = token
            descriptor = fd; device = opened.st_dev; inode = opened.st_ino; self.opener = opener
        }
        deinit { close(descriptor) }

        /// The root path still names the directory that was validated and opened.
        func checkIdentity() throws {
            guard let named = opener.status(root.path), named.st_mode & S_IFMT == S_IFDIR, named.st_dev == device, named.st_ino == inode else {
                throw Refusal(reason: "Test storage refused: \(root.path) was replaced after it was checked. Nothing was opened.")
            }
        }
        /// One place directly under the root, made if missing, relative to the opened root, never
        /// through a link.
        func place(_ kind: Kind) throws -> URL {
            try checkIdentity()
            if opener.makeDirectoryAt(descriptor, kind.rawValue) != 0, errno != EEXIST {
                throw Refusal(reason: "Test storage refused: \(kind.rawValue) could not be made in the synthetic root (errno \(errno)).")
            }
            guard let value = opener.statusAt(descriptor, kind.rawValue), value.st_mode & S_IFMT == S_IFDIR, value.st_uid == getuid() else {
                throw Refusal(reason: "Test storage refused: \(kind.rawValue) in the synthetic root is a link or not a private folder. Nothing was opened through it.")
            }
            return root.appendingPathComponent(kind.rawValue, isDirectory: true)
        }
        /// Admits an explicit destination. It must be inside the root (compared by component, after
        /// the root's identity is checked again), and no part of it below the root may be a link.
        /// Missing parts are allowed: they will be made inside the root.
        func admit(_ url: URL) throws -> URL {
            try checkIdentity()
            let target = TestIsolation.components(url.path)
            guard TestIsolation.inside(target, parts) else {
                throw Refusal(reason: "Test storage refused: \(url.path) is outside this test's synthetic root \(root.path). Nothing was opened there and nothing fell back to real storage.")
            }
            for depth in (parts.count + 1)...target.count {
                let prefix = TestIsolation.path(Array(target.prefix(depth)))
                guard let value = opener.status(prefix) else { break }
                guard value.st_mode & S_IFMT != S_IFLNK else {
                    throw Refusal(reason: "Test storage refused: \(prefix) inside the synthetic root is a symbolic link. Nothing was opened through it.")
                }
            }
            return URL(fileURLWithPath: TestIsolation.path(target), isDirectory: url.hasDirectoryPath)
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var established: Gate?
    /// A test's spy for every call the process gate makes. Set it before the gate is established.
    nonisolated(unsafe) static var spy: ((Attempt) -> Void)?

    /// The process gate, if `gate()` has already run. Never establishes one.
    static var current: Gate? { lock.lock(); defer { lock.unlock() }; return established }

    /// Prints why and ends the process with exit 70. Used only in test builds.
    static func stop(_ reason: String) -> Never {
        let line = "ISOLATION STOP: " + reason + "\n"
        FileHandle.standardError.write(Data(line.utf8)); FileHandle.standardOutput.write(Data(line.utf8))
        exit(stopExit)
    }

    /// Establishes the process gate from the runner's environment, or STOPS. The runner inserts this
    /// as the first line of every suite, before any store, recovery, briefing, setup, preferences
    /// user or helper exists. It also requires the process's home and temporary folders to be inside
    /// the root, because many destinations are derived from them.
    @discardableResult static func gate(environment: [String: String] = ProcessInfo.processInfo.environment) -> Gate {
        lock.lock(); defer { lock.unlock() }
        if let established { return established }
        guard let rootPath = environment[rootVariable], let token = environment[tokenVariable] else {
            stop("this test process has no synthetic storage root (\(rootVariable)). Run it through Scripts/test.swift. Nothing was opened.")
        }
        let opener = Opener().watched(root: { fd in fd >= 0 ? rootPath : nil }) { attempt in TestIsolation.spy?(attempt) }
        let gate: Gate
        do { gate = try Gate(root: rootPath, token: token, forbidden: defaultForbidden(environment), opener: opener) }
        catch { stop(error.localizedDescription) }
        do {
            let home = try gate.place(.home), temporary = try gate.place(.temporary)
            let homes = [FileManager.default.homeDirectoryForCurrentUser.path, NSHomeDirectory(), environment["HOME"] ?? "", environment["CFFIXED_USER_HOME"] ?? ""]
            for value in homes where TestIsolation.components(value) != TestIsolation.components(home.path) {
                throw Refusal(reason: "Test storage refused: the process home \(value.isEmpty ? "(unset)" : value) is not the synthetic home \(home.path).")
            }
            try checkTemporary(gate, temporary: temporary)
        } catch { stop(error.localizedDescription) }
        established = gate
        return gate
    }
    /// The temporary folder, after Run 3 (Nov 30). Prints the three answers, labelled, before deciding;
    /// it never opens or lists the folders the lookups name.
    /// - TMPDIR must be delivered into this process as the synthetic `tmp`. If it is empty or anything
    ///   else, STOP: the private temp folder was not delivered.
    /// - Foundation's lookups (`FileManager.default.temporaryDirectory`, `NSTemporaryDirectory()`) can
    ///   answer the per-user OS temp folder even when TMPDIR is set. In a test build Silkwire never uses
    ///   them: `SilkwireTemporary.directory` is the synthetic `tmp`. A lookup that differs is reported,
    ///   not used.
    /// - One probe file is then created in the synthetic `tmp`, relative to the opened root and without
    ///   following links, and must be found there by path, with the same identity.
    static func checkTemporary(_ gate: Gate, temporary: URL) throws {
        let delivered = getenv("TMPDIR").map { String(cString: $0) } ?? ""
        let lookup = FileManager.default.temporaryDirectory.path, nsLookup = NSTemporaryDirectory()
        print("ISOLATION TEMP getenv(\"TMPDIR\")=\(delivered.isEmpty ? "(empty)" : delivered)")
        print("ISOLATION TEMP FileManager.default.temporaryDirectory=\(lookup)")
        print("ISOLATION TEMP NSTemporaryDirectory()=\(nsLookup)")
        let synthetic = TestIsolation.components(temporary.path)
        guard !delivered.isEmpty else {
            throw Refusal(reason: "Test storage refused: TMPDIR is empty inside this process, so the private temp folder \(temporary.path) was not delivered.")
        }
        guard TestIsolation.components(delivered) == synthetic else {
            throw Refusal(reason: "Test storage refused: TMPDIR is \(delivered), not the synthetic temp folder \(temporary.path).")
        }
        for (label, value) in [("FileManager.default.temporaryDirectory", lookup), ("NSTemporaryDirectory()", nsLookup)] where TestIsolation.components(value) != synthetic {
            print("ISOLATION TEMP \(label) is not the synthetic temp folder; not used in test mode (Silkwire takes \(temporary.path) from the synthetic root).")
        }
        // The probe: made in the synthetic tmp through the opened root, then found there by path.
        try gate.checkIdentity()
        let probeName = "isolation-probe-" + gate.token
        let folder = gate.opener.openDirectory(temporary.path)
        guard folder >= 0 else { throw Refusal(reason: "Test storage refused: the synthetic temp folder \(temporary.path) could not be opened without following links.") }
        defer { close(folder) }
        let probe = gate.opener.createFileAt(folder, probeName)
        guard probe >= 0 else { throw Refusal(reason: "Test storage refused: the probe file could not be made in \(temporary.path) (errno \(errno)).") }
        var made = stat(); let madeOK = fstat(probe, &made) == 0; close(probe)
        let probePath = temporary.appendingPathComponent(probeName).path
        guard madeOK, let found = gate.opener.status(probePath), found.st_dev == made.st_dev, found.st_ino == made.st_ino,
              TestIsolation.inside(TestIsolation.components(probePath), gate.parts) else {
            throw Refusal(reason: "Test storage refused: the probe file did not land at \(probePath) inside the synthetic root.")
        }
        print("ISOLATION TEMP probe landed inside the synthetic root: \(probePath)")
    }
    /// The process gate; establishes it (or STOPS) if the suite's first line didn't.
    static func require() -> Gate { current ?? gate() }
    /// A place under the root, or STOP.
    static func place(_ kind: Kind) -> URL {
        do { return try require().place(kind) } catch { stop(error.localizedDescription) }
    }
    /// An explicit destination inside the root, or STOP.
    static func admit(_ url: URL, _ what: String) -> URL {
        do { return try require().admit(url) } catch { stop(what + ": " + error.localizedDescription) }
    }
    /// `WorkspaceEnvironment.current` and `.stagingSandbox` in a test build.
    static let currentEnvironment = WorkspaceEnvironment(staging: false, library: place(.library))
    static let stagingEnvironment = WorkspaceEnvironment(staging: true, library: place(.stagingLibrary))
    /// Web inspection launches WebKit helpers through launchd, outside this process and its sandbox,
    /// so a test can't confine their storage or network. Tests refuse it before WebKit starts.
    static let webKitRefusal = "Web inspection is unavailable in tests: WebKit's helpers run outside the test process and can't be confined. Nothing was loaded."
}

/// Where Silkwire keeps preferences. The app uses the standard domain. A test build and a throwaway
/// diagnostic run use a private in-memory store, so they never read or write a real preferences file.
enum SilkwireDefaults {
    static let store: UserDefaults = {
        #if SILKWIRE_TEST_HARNESS
        _ = TestIsolation.require()
        return IsolatedDefaults.make()
        #else
        return WorkspaceEnvironment.current.diagnostic ? IsolatedDefaults.make() : .standard
        #endif
    }()
}

/// The temporary folder Silkwire uses. The app uses Foundation's. A test build uses the synthetic
/// root's `tmp`, because Foundation's lookups can answer the shared per-user OS temp folder even when
/// TMPDIR points elsewhere (Run 3, Nov 30).
enum SilkwireTemporary {
    static var directory: URL {
        #if SILKWIRE_TEST_HARNESS
        return TestIsolation.place(.temporary)
        #else
        return FileManager.default.temporaryDirectory
        #endif
    }
}

/// Preferences held only in memory. Every read and write is answered here; nothing reaches the
/// preferences system or a file. Instances made with the same suite name share one store for the
/// life of the process (as two `UserDefaults(suiteName:)` objects would), so a test can reopen it.
final class IsolatedDefaults: UserDefaults {
    private final class Values {
        let lock = NSLock()
        var saved: [String: Any] = [:]
        var registered: [String: Any] = [:]
    }
    private static let suitesLock = NSLock()
    nonisolated(unsafe) private static var suites: [String: Values] = [:]
    private static func values(_ name: String) -> Values {
        suitesLock.lock(); defer { suitesLock.unlock() }
        if let existing = suites[name] { return existing }
        let made = Values(); suites[name] = made; return made
    }
    private let name: String
    private let box: Values
    static func make() -> IsolatedDefaults {
        guard let made = IsolatedDefaults(suiteName: "app.silkwire.isolated-test." + UUID().uuidString) else {
            fatalError("ISOLATION STOP: a private preferences store could not be made.")
        }
        return made
    }
    override init?(suiteName suitename: String?) {
        name = suitename ?? "app.silkwire.isolated-test.default"
        box = IsolatedDefaults.values(name)
        super.init(suiteName: suitename)
    }
    override func object(forKey defaultName: String) -> Any? {
        box.lock.lock(); defer { box.lock.unlock() }
        return box.saved[defaultName] ?? box.registered[defaultName]
    }
    override func value(forKey key: String) -> Any? { object(forKey: key) }
    override func set(_ value: Any?, forKey defaultName: String) {
        willChangeValue(forKey: defaultName)
        box.lock.lock(); box.saved[defaultName] = value; box.lock.unlock()
        didChangeValue(forKey: defaultName)
        // As UserDefaults does after every change. SwiftUI's @AppStorage on this store redraws only
        // on this notice: without it, a drawer's drag saved its width but the drawer didn't move, and
        // a theme click was saved but nothing repainted, in every diagnostic run (Beta 16).
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }
    override func setValue(_ value: Any?, forKey key: String) { set(value, forKey: key) }
    override func removeObject(forKey defaultName: String) { set(nil, forKey: defaultName) }
    override func register(defaults registrationDictionary: [String: Any]) {
        box.lock.lock(); box.registered.merge(registrationDictionary) { $1 }; box.lock.unlock()
    }
    override func dictionaryRepresentation() -> [String: Any] {
        box.lock.lock(); defer { box.lock.unlock() }
        return box.registered.merging(box.saved) { $1 }
    }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func array(forKey defaultName: String) -> [Any]? { object(forKey: defaultName) as? [Any] }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { object(forKey: defaultName) as? [String: Any] }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func stringArray(forKey defaultName: String) -> [String]? { object(forKey: defaultName) as? [String] }
    override func url(forKey defaultName: String) -> URL? {
        if let url = object(forKey: defaultName) as? URL { return url }
        return (object(forKey: defaultName) as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    }
    override func integer(forKey defaultName: String) -> Int { (object(forKey: defaultName) as? NSNumber)?.intValue ?? Int((object(forKey: defaultName) as? String) ?? "") ?? 0 }
    override func float(forKey defaultName: String) -> Float { (object(forKey: defaultName) as? NSNumber)?.floatValue ?? Float((object(forKey: defaultName) as? String) ?? "") ?? 0 }
    override func double(forKey defaultName: String) -> Double { (object(forKey: defaultName) as? NSNumber)?.doubleValue ?? Double((object(forKey: defaultName) as? String) ?? "") ?? 0 }
    override func bool(forKey defaultName: String) -> Bool {
        if let number = object(forKey: defaultName) as? NSNumber { return number.boolValue }
        return ["yes", "true", "1"].contains(((object(forKey: defaultName) as? String) ?? "").lowercased())
    }
    override func set(_ value: Int, forKey defaultName: String) { set(NSNumber(value: value) as Any?, forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(NSNumber(value: value) as Any?, forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(NSNumber(value: value) as Any?, forKey: defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { set(NSNumber(value: value) as Any?, forKey: defaultName) }
    override func set(_ url: URL?, forKey defaultName: String) { set(url as Any?, forKey: defaultName) }
    override func synchronize() -> Bool { true }
    override func persistentDomain(forName domainName: String) -> [String: Any]? {
        let other = IsolatedDefaults.values(domainName)
        other.lock.lock(); defer { other.lock.unlock() }
        return other.saved
    }
    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
        let other = IsolatedDefaults.values(domainName)
        other.lock.lock(); other.saved = domain; other.lock.unlock()
    }
    override func removePersistentDomain(forName domainName: String) {
        let other = IsolatedDefaults.values(domainName)
        other.lock.lock(); other.saved = [:]; other.lock.unlock()
    }
}
