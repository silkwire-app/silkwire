import Foundation
import Darwin

// Test isolation regression (Jason, Nov 30). Design: handoffs/openclaw-eve/architecture-discovery-3
// §2: a destination-opener spy and synthetic canary folders, cases (a)–(g), no fallback, and a
// positive control showing every write lands under the fresh marked root.
//
// Synthetic only. The canaries stand in for shared Staging storage, the source checkout and an open
// Project; they live inside this process's own synthetic root. Real protected places are only ever
// compared as text, never opened, listed or inspected. No provider, network, WebKit, Computer
// Control or helper is started. The two child processes are this same test executable: one started
// with a broken root, to prove it STOPS at its first line, and one on its own fresh root, to show
// that a child resolves its private home.
//
// SILKWIRE_ISOLATION_FORCE_FAILURE=1 adds one deliberate failing check, to prove a failure exits
// non-zero through Scripts/test.swift and Scripts/isolated-test.sh.

@main struct TestIsolationTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        // Scripts/test.swift makes TestIsolation.gate() this suite's first line. If it is not already
        // in place, stop here, before the first open.
        guard let gate = TestIsolation.current else {
            print("ABORT the test-isolation gate is not in place, so nothing was opened. Run this suite through Scripts/test.swift.")
            exit(2)
        }
        let environment = ProcessInfo.processInfo.environment
        /// What this process resolves as its home and temporary folders.
        func homes() -> [String: String] {
            ["homeDirectoryForCurrentUser": FileManager.default.homeDirectoryForCurrentUser.path, "NSHomeDirectory": NSHomeDirectory(),
             "HOME": environment["HOME"] ?? "unset", "CFFIXED_USER_HOME": environment["CFFIXED_USER_HOME"] ?? "unset",
             "SilkwireTemporary.directory": SilkwireTemporary.directory.path, "TMPDIR": environment["TMPDIR"] ?? "unset"]
        }
        switch environment["SILKWIRE_ISOLATION_CHILD"] {
        case "stop":
            // Case (a), child half: started with a broken root, the gate line above must already have
            // stopped this process. Reaching here is a failure the parent sees.
            print("CHILD REACHED THE SUITE BODY"); exit(0)
        case "home":
            // Started on its own fresh root: report what this child resolves, then end.
            for (key, value) in homes().sorted(by: { $0.key < $1.key }) { print("CHILD HOME \(key)=\(value)") }
            exit(0)
        default: break
        }

        var passed = 0, failures: [String] = []
        func check(_ value: Bool, _ label: String) {
            if value { passed += 1; print("PASS " + label) } else { failures.append(label); print("FAIL " + label) }
        }
        let files = FileManager.default
        let root = gate.root
        func within(_ path: String, _ parent: String) -> Bool {
            let p = TestIsolation.components(path), q = TestIsolation.components(parent)
            return p == q || TestIsolation.inside(p, q)
        }
        func listing(_ url: URL) -> [String] { ((try? files.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }

        // MARK: 0. The gate is this process's fresh, marked root, under an OS temporary folder.
        let rootParts = TestIsolation.components(root.path)
        check(environment[TestIsolation.rootVariable] == root.path, "the gate holds the root the runner made for this process")
        check(TestIsolation.temporaryParents.contains { TestIsolation.inside(rootParts, TestIsolation.components($0)) }, "the root is inside an OS temporary folder (\(root.path))")
        check((try? String(contentsOf: root.appendingPathComponent(TestIsolation.markerName), encoding: .utf8)) == TestIsolation.marker(token: gate.token),
              "the root carries the synthetic marker with this run's token")
        let protected = TestIsolation.defaultForbidden()
        check(protected.allSatisfy { !TestIsolation.overlaps(rootParts, TestIsolation.components($0)) },
              "the root overlaps none of the \(protected.count) protected places (real Silkwire storage, preferences, Projects, the source checkout)")
        // The suite resolves the private home: every way of asking gives <root>/Home exactly.
        let privateHome = root.appendingPathComponent("Home").path
        let suiteHomes = homes()
        for (key, value) in suiteHomes.sorted(by: { $0.key < $1.key }) { print("SUITE HOME \(key)=\(value)") }
        check(["homeDirectoryForCurrentUser", "NSHomeDirectory", "HOME", "CFFIXED_USER_HOME"].allSatisfy { TestIsolation.components(suiteHomes[$0] ?? "") == TestIsolation.components(privateHome) },
              "the suite resolves its private home \(privateHome) through homeDirectoryForCurrentUser, NSHomeDirectory, HOME and CFFIXED_USER_HOME")
        // Foundation's temp lookups may answer the shared per-user OS folder (Run 3); the gate printed them.
        // Silkwire's own temp folder and the delivered TMPDIR must both be the synthetic tmp.
        let syntheticTemp = root.appendingPathComponent("tmp").path
        check(TestIsolation.components(SilkwireTemporary.directory.path) == TestIsolation.components(syntheticTemp) &&
              TestIsolation.components(suiteHomes["TMPDIR"] ?? "") == TestIsolation.components(syntheticTemp),
              "the suite's temporary folder (SilkwireTemporary and TMPDIR) is the synthetic tmp \(syntheticTemp)")
        check(files.fileExists(atPath: root.appendingPathComponent("tmp/isolation-probe-" + gate.token).path), "the gate's probe file is in the synthetic tmp")

        // MARK: Canaries, and a spy on every call a gate makes.
        let lab = TestIsolation.place(.temporary).appendingPathComponent("isolation-lab", isDirectory: true)
        let canaryRoot = lab.appendingPathComponent("canaries", isDirectory: true)
        let staging = canaryRoot.appendingPathComponent("Silkwire Staging (canary)", isDirectory: true)
        let source = canaryRoot.appendingPathComponent("Source Checkout (canary)", isDirectory: true)
        let project = canaryRoot.appendingPathComponent("Open Project (canary)", isDirectory: true)
        let canaries = [staging, source, project]
        for canary in canaries {
            try files.createDirectory(at: canary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data("untouched\n".utf8).write(to: canary.appendingPathComponent("canary.txt"))
        }
        /// Every entry under the canaries, with size, inode and modification time.
        func snapshot() -> [String] {
            var lines: [String] = []
            for canary in canaries {
                lines.append(canary.lastPathComponent)
                guard let items = files.enumerator(at: canary, includingPropertiesForKeys: nil) else { lines.append("unreadable"); continue }
                for case let item as URL in items {
                    var value = stat()
                    _ = lstat(item.path, &value)
                    lines.append("\(item.path.dropFirst(canary.path.count)) \(value.st_size) \(value.st_ino) \(value.st_mtimespec.tv_sec).\(value.st_mtimespec.tv_nsec)")
                }
            }
            return lines.sorted()
        }
        let canariesBefore = snapshot()
        let forbidden = canaries.map(\.path) + protected
        var attempts: [TestIsolation.Attempt] = []
        var candidate = ""
        let spy = TestIsolation.Opener().watched(root: { _ in candidate }) { attempts.append($0) }
        /// Attempts at any forbidden place: a canary, or a real protected place.
        func forbiddenAttempts() -> [TestIsolation.Attempt] { attempts.filter { attempt in forbidden.contains { within(attempt.path, $0) } } }
        func refusal(_ path: String, token: String = "lab-token", fresh: Bool = true) -> String? {
            candidate = path
            do { _ = try TestIsolation.Gate(root: path, token: token, forbidden: forbidden, fresh: fresh, opener: spy); return nil }
            catch { return error.localizedDescription }
        }
        func makeRoot(_ url: URL, token: String, mode: Int = 0o700, marker: Bool = true) throws {
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            if marker { try Data(TestIsolation.marker(token: token).utf8).write(to: url.appendingPathComponent(TestIsolation.markerName)) }
        }
        try files.createDirectory(at: lab, withIntermediateDirectories: true)
        // The process gate's own calls (its admits below) are watched too.
        TestIsolation.spy = { attempts.append($0) }

        // MARK: (a) The test library's root can't be opened: refused, no fallback, no opens elsewhere.
        attempts = []
        let missing = lab.appendingPathComponent("missing-root").path
        check(refusal(missing)?.contains("does not exist") == true, "(a) a missing root is refused")
        let shared = lab.appendingPathComponent("shared-mode-root")
        try makeRoot(shared, token: "lab-token", mode: 0o755)
        check(refusal(shared.path)?.contains("not a private directory") == true, "(a) a root other accounts can read is refused")
        let unmarked = lab.appendingPathComponent("unmarked-root")
        try makeRoot(unmarked, token: "lab-token", marker: false)
        check(refusal(unmarked.path)?.contains("no synthetic marker") == true, "(a) an unmarked root is refused")
        let otherRun = lab.appendingPathComponent("other-run-root")
        try makeRoot(otherRun, token: "another-run")
        check(refusal(otherRun.path)?.contains("different or damaged synthetic marker") == true, "(a) a root marked by another run is refused")
        let reused = lab.appendingPathComponent("reused-root")
        try makeRoot(reused, token: "lab-token")
        try files.createDirectory(at: reused.appendingPathComponent("Library"), withIntermediateDirectories: true)
        check(refusal(reused.path)?.contains("not fresh") == true, "(a) a root that already holds a library is refused as not fresh")
        let plainFile = lab.appendingPathComponent("file-root")
        try Data("not a folder".utf8).write(to: plainFile)
        check(refusal(plainFile.path) != nil, "(a) a root that is a file is refused")
        let attemptsBeforeOutside = attempts.count
        check(refusal("/Users/Shared/silkwire-not-temporary")?.contains("not inside an OS temporary folder") == true && attempts.count == attemptsBeforeOutside,
              "(a) a root outside the OS temporary folders is refused with no filesystem call at all")
        check(forbiddenAttempts().isEmpty, "(a) no call reached a forbidden place")
        // The same failure in a real process: this executable, started with a missing root, must STOP
        // at its first line (exit 70) before any store, recovery, briefing, setup or helper exists.
        var childEnvironment = environment
        childEnvironment[TestIsolation.rootVariable] = missing
        childEnvironment["SILKWIRE_ISOLATION_CHILD"] = "stop"
        childEnvironment["SILKWIRE_ISOLATION_FORCE_FAILURE"] = nil
        let child = Process(), childOutput = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.environment = childEnvironment
        child.standardOutput = childOutput; child.standardError = childOutput
        let labBeforeChild = listing(lab)
        try child.run(); child.waitUntilExit()
        let childText = String(decoding: childOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        print("CHILD exit \(child.terminationStatus): " + childText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " | "))
        check(child.terminationReason == .exit && child.terminationStatus == TestIsolation.stopExit && childText.contains("ISOLATION STOP") && !childText.contains("CHILD REACHED"),
              "(a) a test process whose root is missing STOPS at its first line (exit 70) and never runs its body")
        check(listing(lab) == labBeforeChild && !files.fileExists(atPath: missing), "(a) the stopped process created nothing, not even its missing root")

        // MARK: The suite's child process resolves a private home too. It gets its own fresh, marked
        // root (this suite's root is no longer fresh), passes the same gate, and reports what it resolves.
        let childRoot = lab.appendingPathComponent("child-root")
        let childToken = UUID().uuidString
        try makeRoot(childRoot, token: childToken)
        for place in ["Home", "tmp"] { try files.createDirectory(at: childRoot.appendingPathComponent(place), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        var homeEnvironment = environment
        homeEnvironment[TestIsolation.rootVariable] = childRoot.path
        homeEnvironment[TestIsolation.tokenVariable] = childToken
        homeEnvironment["HOME"] = childRoot.appendingPathComponent("Home").path
        homeEnvironment["CFFIXED_USER_HOME"] = childRoot.appendingPathComponent("Home").path
        homeEnvironment["TMPDIR"] = childRoot.appendingPathComponent("tmp").path + "/"
        homeEnvironment["SILKWIRE_ISOLATION_CHILD"] = "home"
        homeEnvironment["SILKWIRE_ISOLATION_FORCE_FAILURE"] = nil
        let homeChild = Process(), homeOutput = Pipe()
        homeChild.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        homeChild.environment = homeEnvironment
        homeChild.standardOutput = homeOutput; homeChild.standardError = homeOutput
        try homeChild.run(); homeChild.waitUntilExit()
        let homeText = String(decoding: homeOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        for line in homeText.split(separator: "\n") { print("CHILD " + line) }
        var childHomes: [String: String] = [:]
        for line in homeText.split(separator: "\n") where line.hasPrefix("CHILD HOME ") {
            let pair = line.dropFirst("CHILD HOME ".count).split(separator: "=", maxSplits: 1)
            if pair.count == 2 { childHomes[String(pair[0])] = String(pair[1]) }
        }
        let childHome = childRoot.appendingPathComponent("Home").path
        check(homeChild.terminationReason == .exit && homeChild.terminationStatus == 0 &&
              ["homeDirectoryForCurrentUser", "NSHomeDirectory", "HOME", "CFFIXED_USER_HOME"].allSatisfy { TestIsolation.components(childHomes[$0] ?? "") == TestIsolation.components(childHome) },
              "the suite's child process passes the gate and resolves its private home \(childHome) the same four ways")
        check(TestIsolation.components(childHomes["SilkwireTemporary.directory"] ?? "") == TestIsolation.components(childRoot.appendingPathComponent("tmp").path) &&
              TestIsolation.components(childHomes["TMPDIR"] ?? "") == TestIsolation.components(childRoot.appendingPathComponent("tmp").path),
              "the child's temporary folder (SilkwireTemporary and TMPDIR) is its synthetic tmp")

        // MARK: (b) A direct path to shared storage.
        attempts = []
        check(refusal(staging.path)?.contains("overlaps protected storage") == true, "(b) the shared-storage canary is refused as a root")
        check(refusal(staging.appendingPathComponent("Library").path)?.contains("overlaps protected storage") == true, "(b) a folder inside the shared-storage canary is refused")
        check(refusal(canaryRoot.path)?.contains("overlaps protected storage") == true, "(b) a folder that contains the shared-storage canary is refused")
        check(refusal(WorkspaceEnvironment.liveStagingLibrary.path) != nil, "(b) the real Staging library path is refused (compared as text only)")
        check(attempts.isEmpty, "(b) every shared-storage refusal happened before any filesystem call")
        let admitted = try? gate.admit(WorkspaceEnvironment.liveStagingLibrary)
        check(admitted == nil, "(b) the process gate refuses to admit the real Staging library as a destination")

        // MARK: (c) The source tree or an open Project.
        attempts = []
        check(refusal(source.path)?.contains("overlaps protected storage") == true, "(c) the source-checkout canary is refused")
        check(refusal(project.appendingPathComponent("build").path)?.contains("overlaps protected storage") == true, "(c) a folder inside the open-Project canary is refused")
        if let checkout = environment[TestIsolation.sourceVariable] {
            check(refusal(checkout + "/output/tests/isolation-root") != nil, "(c) a root inside the real source checkout is refused (compared as text only)")
        } else { check(false, "(c) the runner names the source checkout (\(TestIsolation.sourceVariable))") }
        check(attempts.isEmpty, "(c) every source/Project refusal happened before any filesystem call")

        // MARK: (d) An existing symbolic-link alias.
        attempts = []
        let alias = lab.appendingPathComponent("alias-root")
        try files.createSymbolicLink(at: alias, withDestinationURL: staging)
        check(refusal(alias.path)?.contains("symbolic link") == true, "(d) a root that is a link to shared storage is refused")
        let goodTarget = lab.appendingPathComponent("good-target")
        try makeRoot(goodTarget, token: "lab-token")
        let goodAlias = lab.appendingPathComponent("alias-to-good-root")
        try files.createSymbolicLink(at: goodAlias, withDestinationURL: goodTarget)
        check(refusal(goodAlias.path)?.contains("symbolic link") == true, "(d) even a link to a valid marked root is refused")
        check(forbiddenAttempts().isEmpty, "(d) nothing was opened through the alias")
        check((try? gate.admit(alias.appendingPathComponent("Library"))) == nil, "(d) the process gate refuses a destination through the alias")

        // MARK: (e) A linked existing ancestor with a leaf that doesn't exist yet.
        attempts = []
        let linkedDirectory = lab.appendingPathComponent("linked-ancestor")
        try files.createSymbolicLink(at: linkedDirectory, withDestinationURL: staging)
        check(refusal(linkedDirectory.appendingPathComponent("new-root").path)?.contains("symbolic link") == true, "(e) a new root under a linked ancestor is refused")
        check((try? gate.admit(linkedDirectory.appendingPathComponent("new-library/workspace.json"))) == nil, "(e) the process gate refuses a new destination under a linked ancestor")
        check(!files.fileExists(atPath: staging.appendingPathComponent("new-root").path) && !files.fileExists(atPath: staging.appendingPathComponent("new-library").path),
              "(e) nothing was created at the link's target")
        check(forbiddenAttempts().isEmpty, "(e) no call reached the shared-storage canary")

        // MARK: (f) A dangling symbolic link.
        attempts = []
        let dangling = lab.appendingPathComponent("dangling-root")
        try files.createSymbolicLink(atPath: dangling.path, withDestinationPath: staging.appendingPathComponent("never-made").path)
        check(refusal(dangling.path)?.contains("symbolic link") == true, "(f) a dangling link is refused")
        check((try? gate.admit(dangling.appendingPathComponent("workspace.json"))) == nil, "(f) the process gate refuses a destination through a dangling link")
        check(!files.fileExists(atPath: staging.appendingPathComponent("never-made").path), "(f) the dangling link's target was never made")
        check(forbiddenAttempts().isEmpty, "(f) no call reached the shared-storage canary")

        // MARK: (g) A link swapped in between validation and open.
        attempts = []
        let swapped = lab.appendingPathComponent("swap-root")
        try makeRoot(swapped, token: "swap-token")
        try files.createDirectory(at: swapped.appendingPathComponent("Home"), withIntermediateDirectories: false)
        candidate = swapped.path
        var swapGate: TestIsolation.Gate?
        do { swapGate = try TestIsolation.Gate(root: swapped.path, token: "swap-token", forbidden: forbidden, opener: spy) }
        catch { print("NOTE swap root refused: \(error.localizedDescription)") }
        check(swapGate != nil, "(g) control: a fresh, marked, private root is accepted")
        if let swapGate {
            let home = try? swapGate.place(.home)
            check(home?.path == swapped.appendingPathComponent("Home").path, "(g) control: a place inside the accepted root resolves inside it")
            try files.createSymbolicLink(at: swapped.appendingPathComponent("Library"), withDestinationURL: staging)
            check((try? swapGate.place(.library)) == nil, "(g) a place swapped for a link after validation is refused")
            check((try? swapGate.admit(swapped.appendingPathComponent("Library/workspace.json"))) == nil, "(g) a destination through the swapped-in link is refused")
            let moved = lab.appendingPathComponent("swap-root-moved")
            try files.moveItem(at: swapped, to: moved)
            try files.createSymbolicLink(at: swapped, withDestinationURL: staging)
            check((try? swapGate.checkIdentity()) == nil, "(g) the root itself swapped for a link is detected")
            check((try? swapGate.place(.temporary)) == nil && (try? swapGate.admit(swapped.appendingPathComponent("Home/new"))) == nil,
                  "(g) after the root is swapped, nothing is made or admitted through it")
        }
        check(forbiddenAttempts().isEmpty, "(g) no call reached the shared-storage canary")
        check(snapshot() == canariesBefore, "all cases: every canary is exactly as it was (no file opened for writing, created, moved or changed)")

        TestIsolation.spy = nil

        // MARK: No fallback: an explicit diagnostic run's missing or forbidden library never becomes Staging.
        // A synthetic stand-in plays the live Staging library, so not even its path is resolved.
        let live = lab.appendingPathComponent("live-staging-stand-in", isDirectory: true)
        let notInstalled = lab.appendingPathComponent("Work Folder/Silkwire Staging.app"), installed = lab.appendingPathComponent("Applications/Silkwire Staging.app")
        let throwaway = lab.appendingPathComponent("throwaway-library")
        try files.createDirectory(at: throwaway, withIntermediateDirectories: true)
        let both = [LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: throwaway.path]
        let chosen = WorkspaceEnvironment.stagingSelection(variables: both, bundle: notInstalled, installed: installed, live: live)
        check(chosen.diagnostic && within(chosen.library.path, lab.path), "a valid throwaway run uses its throwaway library and is marked diagnostic")
        for (label, variables, bundle) in [("a relative library path", [LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: "relative/library"], notInstalled),
                                           ("only the library switch", [LaunchGuard.throwawaySwitch: throwaway.path], notInstalled),
                                           ("the installed copy", both, installed)] as [(String, [String: String], URL)] {
            let refused = WorkspaceEnvironment.stagingSelection(variables: variables, bundle: bundle, installed: installed, live: live)
            var message = ""
            do { try refused.validateLibrary(refused.library) } catch { message = error.localizedDescription }
            check(refused.library.path == WorkspaceEnvironment.refusedThrowaway.path && refused.library.path != live.path && !refused.diagnostic
                  && message.contains("did not fall back"), "no fallback: a diagnostic request with \(label) gets a library that can never open, not Staging")
        }
        let ordinary = WorkspaceEnvironment.stagingSelection(variables: [:], bundle: installed, installed: installed, live: live)
        check(ordinary.library.path == live.path && !ordinary.diagnostic, "control: with no diagnostic switch the Staging build still opens its live library")
        check(within(WorkspaceEnvironment.current.library.path, root.path) && within(WorkspaceEnvironment.stagingSandbox.library.path, root.path),
              "in a test build, both the current and the default Staging environments are inside the root")

        // MARK: Positive control: every write lands under the fresh marked root.
        let parent = root.deletingLastPathComponent()
        let parentBefore = listing(parent)
        var processAttempts: [TestIsolation.Attempt] = []
        TestIsolation.spy = { processAttempts.append($0) }
        var written: [(String, String)] = []
        let store = ConversationStore(transportFactory: { _, _ in preconditionFailure("No provider in the isolation test") }, sqlite: false)
        check(store.storageError == nil, "a store opened with every default works (\(store.storageError ?? "opened"))")
        store.save()
        written += [("conversation library", store.directory.path), ("Team Workspaces", store.workspaceStorage.path)]
        store.shutdown()
        var profile = UserProfile(); profile.preferredName = "Synthetic Person"
        do { try AgentBriefing.save(profile); written.append(("About You", AgentBriefing.systemFolder.path)) }
        catch { check(false, "About You saves (\(error.localizedDescription))") }
        written.append(("Setup", SetupModel.folder.path))
        let claimsFolder = RepositoryClaims.directory(.stagingSandbox)
        written.append(("Repository Claims", claimsFolder.path))
        do { _ = try RepositoryClaims(root: claimsFolder).transaction { $0.version } }
        catch { print("NOTE Repository Claims transaction: \(error.localizedDescription) (its folder is still checked)") }
        check(HostOwnershipDefault.coordinator === HostExecutionCoordinator.application, "the app-wide ownership registry is this process's private one")
        written.append(("Host Ownership", HostOwnershipDefault.testRegistry.path))
        do { written.append(("provider runtime", try nativeProviderDirectory("IsolationFixture").path)) }
        catch { check(false, "the provider runtime folder is made (\(error.localizedDescription))") }
        written.append(("provider HOME", nativeProviderEnvironment()["HOME"] ?? "(unset)"))
        do { written.append(("temporary workspace", try NativeTemporaryDirectory.createWorkspace().path)) }
        catch { check(false, "a temporary workspace is made (\(error.localizedDescription))") }
        ConnectionLog.record(agent: "claude", event: "isolation-test", detail: "synthetic")
        written.append(("connection log", ConnectionLog.url.path))
        check(files.fileExists(atPath: ConnectionLog.url.path), "the connection log was written")
        for (what, path) in written { check(within(path, root.path), "\(what) is inside the root (\(path))") }
        check(SilkwireDefaults.store is IsolatedDefaults, "preferences use the private in-memory store")
        SilkwireDefaults.store.set("synthetic", forKey: "isolation.test.key")
        check(SilkwireDefaults.store.string(forKey: "isolation.test.key") == "synthetic", "a preference round-trips in the private store")
        var webMessage = ""
        do { _ = try await NativeWebInspector(policy: .init(hosts: ["fixture-1.example.invalid"])).inspect(URL(string: "https://fixture-1.example.invalid/")!, steps: []) }
        catch { webMessage = error.localizedDescription }
        check(webMessage == TestIsolation.webKitRefusal, "web inspection is refused before WebKit starts")
        TestIsolation.spy = nil
        check(!processAttempts.isEmpty && processAttempts.allSatisfy { within($0.path, root.path) },
              "all \(processAttempts.count) calls the process gate made were inside the root")
        let rootEntries = Set(listing(root))
        let expected: Set<String> = [TestIsolation.markerName, "Home", "tmp", "Library", "Staging Library"]
        check(rootEntries.isSubset(of: expected), "the root holds only its marker and known places: \(rootEntries.sorted().joined(separator: ", "))")
        check(listing(parent) == parentBefore, "nothing was created beside the root")
        check(snapshot() == canariesBefore, "the canaries are still untouched after the positive control")

        if environment["SILKWIRE_ISOLATION_FORCE_FAILURE"] == "1" {
            check(false, "forced failure (SILKWIRE_ISOLATION_FORCE_FAILURE=1): this run must exit non-zero")
        }
        print("TestIsolationTests: \(passed + failures.count) checks, \(failures.count) failures; synthetic root \(root.path)")
        if !failures.isEmpty { print("Failed:\n- " + failures.joined(separator: "\n- ")); exit(1) }
    }
}
