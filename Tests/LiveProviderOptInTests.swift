import Foundation
import Darwin

// Proves the four live-provider suites skip, and start no process, unless
// SILKWIRE_LIVE_PROVIDER_TESTS=1. It compiles the real suite files, then runs
// each one with the opt-in absent or wrong. Two layers keep this test itself
// from ever reaching a provider, even if a gate regresses:
//  - prevention: each suite runs with RLIMIT_NPROC 1, so it cannot fork or spawn;
//  - detection: the kernel reports every fork and exec of the suite (kqueue
//    EVFILT_PROC, armed while the process is still suspended).
// Controls prove both layers work, using /usr/bin/true. No provider tool is run,
// and the opt-in is never set to "1" here.
@main struct LiveProviderOptInTests {
    static let suites = ["ClaudeConcurrencyLiveTests", "ClaudeLongHistoryLiveTests", "NativeProjectReaderLiveTests", "NativeProviderLiveTests"]
    static let optIn = "SILKWIRE_LIVE_PROVIDER_TESTS"
    static var checks = 0, failures = 0
    static func check(_ ok: Bool, _ name: String) {
        checks += 1
        if ok { print("PASS " + name) } else { failures += 1; print("FAIL " + name) }
    }

    struct Run { var status: Int32; var forks: [pid_t]; var execs: Int; var output: String; var seconds: Double }

    /// Starts `arguments` suspended, arms kqueue fork/exec/exit tracking, then resumes it.
    static func tracked(_ arguments: [String], environment: [String: String], log: URL, limitProcesses: Bool, killOnFork: Bool = true) throws -> Run {
        // `ulimit -u 1` sets RLIMIT_NPROC for zsh, and `exec` keeps it for the program.
        // A non-root user always has more than one process, so every fork then fails.
        let argv = limitProcesses ? ["/bin/zsh", "-f", "-c", "ulimit -u 1 || exit 90; exec \"$@\"", "zsh"] + arguments : arguments
        var attributes: posix_spawnattr_t? = nil, actions: posix_spawn_file_actions_t? = nil
        posix_spawnattr_init(&attributes); posix_spawn_file_actions_init(&actions)
        defer { posix_spawnattr_destroy(&attributes); posix_spawn_file_actions_destroy(&actions) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        let cArgs = argv.map { strdup($0) } + [nil], cEnv = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let started = Date()
        let spawned = posix_spawn(&pid, argv[0], &actions, &attributes, cArgs, cEnv)
        guard spawned == 0 else { throw nativeFailure("posix_spawn \(argv[0]) failed: \(spawned)") }
        let queue = kqueue()
        defer { close(queue) }
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ENABLE), fflags: UInt32(NOTE_FORK) | UInt32(NOTE_EXEC) | NOTE_EXIT, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { kill(pid, SIGKILL); throw nativeFailure("kqueue tracking could not be armed") }
        kill(pid, SIGCONT)
        var forks: [pid_t] = [], execs = 0, exited = false
        let deadline = Date().addingTimeInterval(60)
        while !exited {
            guard Date() < deadline else { kill(pid, SIGKILL); throw nativeFailure("\(arguments[0]) did not exit within 60 s") }
            var event = kevent(), wait = timespec(tv_sec: 1, tv_nsec: 0)
            guard kevent(queue, nil, 0, &event, 1, &wait) == 1 else { continue }
            if event.fflags & UInt32(NOTE_FORK) != 0 {
                forks.append(pid_t(event.data))
                if killOnFork { kill(pid, SIGKILL) }   // a forked suite is already a failure; stop it at once
            }
            if event.fflags & UInt32(NOTE_EXEC) != 0 { execs += 1 }
            if event.fflags & NOTE_EXIT != 0 { exited = true }
        }
        var raw: Int32 = 0
        waitpid(pid, &raw, 0)
        let status = raw & 0x7f == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f)
        return Run(status: status, forks: forks, execs: execs, output: (try? String(contentsOf: log, encoding: .utf8)) ?? "", seconds: Date().timeIntervalSince(started))
    }

    static func compile(_ source: URL, into folder: URL, name: String, core: URL) throws -> URL {
        let developer = URL(fileURLWithPath: "/var/db/xcode_select_link").resolvingSymlinksInPath()
        let base = FileManager.default.fileExists(atPath: developer.path) ? developer : URL(fileURLWithPath: "/Library/Developer/CommandLineTools")
        guard let (compiler, sdk) = [("Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc", "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"), ("usr/bin/swiftc", "SDKs/MacOSX.sdk")]
            .map({ (base.appendingPathComponent($0.0).path, base.appendingPathComponent($0.1).path) })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.0) && FileManager.default.fileExists(atPath: $0.1) }) else { throw nativeFailure("Swift compiler unavailable") }
        let fixture = folder.appendingPathComponent(name + ".swift"), executable = folder.appendingPathComponent(name)
        try ("@testable import SilkwireCore\n" + String(contentsOf: source, encoding: .utf8)).write(to: fixture, atomically: true, encoding: .utf8)
        let job = Process()
        job.executableURL = URL(fileURLWithPath: compiler)
        job.arguments = ["-sdk", sdk, "-module-cache-path", core.appendingPathComponent("ModuleCache").path, "-D", "SILKWIRE_TEST_HARNESS", "-Onone", "-parse-as-library", "-swift-version", "5",
                         "-I", core.path, "-L", core.path, "-lSilkwireCore", "-Xlinker", "-rpath", "-Xlinker", core.path, fixture.path, "-o", executable.path]
        let log = folder.appendingPathComponent(name + ".compile.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)
        job.standardOutput = handle; job.standardError = handle
        try job.run(); job.waitUntilExit(); try handle.close()
        guard job.terminationStatus == 0 else { throw nativeFailure("compiling \(name) failed; see \(log.path)") }
        return executable
    }

    /// Source shape: the gate is the first statement of main(), and nothing at file
    /// scope builds a transport, room or process before main() runs.
    static func gateIsFirst(_ text: String) -> Bool {
        let lines = text.components(separatedBy: "\n")
        guard let main = lines.firstIndex(where: { $0.contains("static func main() async throws {") }) else { return false }
        let body = lines[(main + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("//") }
        return body.first == "guard ProcessInfo.processInfo.environment[\"\(optIn)\"] == \"1\" else {"
            && body.dropFirst().first?.hasPrefix("print(\"SKIPPED: ") == true
            && body.dropFirst(2).first == "exit(77)"
    }
    static func fileScopeIsInert(_ text: String) -> Bool {
        // Only declarations may sit at column 0; a top-level `let`/`var` or call would run at load.
        !text.components(separatedBy: "\n").contains { line in
            guard let first = line.first, !first.isWhitespace else { return false }
            return !["import ", "@main ", "@MainActor ", "///", "//", "}", "struct ", "final class ", "class ", "enum ", "private ", "fileprivate ", "extension "].contains { line.hasPrefix($0) }
        }
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let root = URL(fileURLWithPath: files.currentDirectoryPath)
        let core = root.appendingPathComponent("output/tests")
        guard files.fileExists(atPath: core.appendingPathComponent("libSilkwireCore.dylib").path) else { throw nativeFailure("Run through Scripts/test.swift so the test core exists.") }
        let work = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("LiveProviderOptIn-" + UUID().uuidString)
        let home = work.appendingPathComponent("home")
        try files.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // The suite environment never carries the opt-in from the caller's shell.
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: optIn)
        environment["HOME"] = home.path
        environment["PATH"] = "/usr/bin:/bin"

        // Control: the same Foundation Process API the transports use, spawning /usr/bin/true.
        let control = work.appendingPathComponent("SpawnControl.swift")
        try """
        import Foundation
        @main struct SpawnControl { static func main() {
            let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            do { try job.run(); job.waitUntilExit(); print("CONTROL SPAWNED"); exit(0) } catch { print("CONTROL SPAWN REFUSED"); exit(3) }
        } }
        """.write(to: control, atomically: true, encoding: .utf8)
        let controlExe = try compile(control, into: work, name: "SpawnControl", core: core)
        let free = try tracked([controlExe.path], environment: environment, log: work.appendingPathComponent("control-free.log"), limitProcesses: false, killOnFork: false)
        check(free.status == 0 && free.output.contains("CONTROL SPAWNED") && free.forks.count == 1, "detector control: kqueue sees the one fork when a program spawns /usr/bin/true (forks \(free.forks.count), exit \(free.status))")
        let limited = try tracked([controlExe.path], environment: environment, log: work.appendingPathComponent("control-limited.log"), limitProcesses: true)
        check(limited.status == 3 && limited.output.contains("CONTROL SPAWN REFUSED") && limited.forks.isEmpty, "prevention control: with RLIMIT_NPROC 1 the same spawn is refused and nothing forks (exit \(limited.status))")
        guard failures == 0 else {
            print("LiveProviderOptInTests: \(checks) checks, \(failures) failures; controls failed, so the live suites were not run")
            exit(1)
        }

        // Absent, empty, and every near-miss value must skip. "1" is never used here.
        let values: [(String, String?)] = [("absent", nil), ("empty", ""), ("0", "0"), ("true", "true"), ("yes", "yes"), ("\" 1\"", " 1"), ("\"1 \"", "1 "), ("01", "01")]
        for suite in suites {
            let source = root.appendingPathComponent("Tests/\(suite).swift")
            let text = try String(contentsOf: source, encoding: .utf8)
            check(gateIsFirst(text), "\(suite): the opt-in guard is the first statement of main() and exits 77")
            check(fileScopeIsInert(text), "\(suite): nothing at file scope runs before main()")
            let executable = try compile(source, into: work, name: suite, core: core)
            for (label, value) in values {
                var env = environment
                if let value { env[optIn] = value }
                let run = try tracked([executable.path], environment: env, log: work.appendingPathComponent("\(suite)-\(label).log"), limitProcesses: true)
                let line = "SKIPPED: \(suite), live providers not enabled."
                check(run.status == 77, "\(suite) [opt-in \(label)]: exits 77, skipped (got \(run.status))")
                check(run.output.hasPrefix(line) && !run.output.contains("PASS"), "\(suite) [opt-in \(label)]: prints only the skip line")
                check(run.forks.isEmpty && run.execs == 1, "\(suite) [opt-in \(label)]: no process forked or spawned (forks \(run.forks.count); one exec, zsh into the suite)")
                check(run.seconds < 10, "\(suite) [opt-in \(label)]: exits immediately (\(String(format: "%.2f", run.seconds)) s)")
            }
        }
        // The suite wrote nothing into its private HOME: no provider state was created.
        let leftovers = (try? files.contentsOfDirectory(atPath: home.path)) ?? []
        check(leftovers.isEmpty, "the suites' private HOME is still empty (\(leftovers.count) entries)")
        print("LiveProviderOptInTests: \(checks) checks, \(failures) failures; the opt-in was never set to 1 and no provider tool was run")
        if failures > 0 { exit(1) }
    }
}
