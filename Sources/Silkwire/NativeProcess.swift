import Foundation
import Darwin

/// Raw wait status, before legacy normalization merges exit 143 with SIGTERM.
struct NativeProcessTermination: Codable, Equatable {
    enum Kind: String, Codable { case exit, signal, unconfirmed }
    let kind: Kind
    let code: Int32?
    static func observed(status: Int32, confirmed: Bool) -> Self {
        guard confirmed else { return Self(kind: .unconfirmed, code: nil) }
        return status & 0x7f == 0 ? Self(kind: .exit, code: (status >> 8) & 0xff) : Self(kind: .signal, code: status & 0x7f)
    }
}

/// A process has its own POSIX process group from spawn, not a racy post-launch setpgid.
/// stdout/stderr callbacks and onExit run on the main actor; both streams drain first.
@MainActor final class NativeProcess {
    private static var owned: [pid_t: NativeProcess] = [:]
    private(set) var pid: pid_t = 0
    private(set) var isRunning = false
    /// A job's private command: what it started ends with it, not only its own process group.
    private let endsTree: Bool
    private var input: Int32 = -1
    private var killTask: Task<Void, Never>?
    private let writes = DispatchQueue(label: "app.silkwire.process-input." + UUID().uuidString)

    /// `standardSignals`: Builder commands get ordinary Unix pipe semantics (SIGPIPE
    /// unblocked and default), so `producer | head` reports the producer's SIGPIPE
    /// instead of an EPIPE error exit that would read as a failed check.
    init(executable: String, arguments: [String], directory: URL, environment: [String: String], standardSignals: Bool = false, physicalEvidence: HostLocalExecutionEvidence? = nil, sandboxedPrivate: Bool = false, outputBudget: NativeProcessOutputBudget? = nil, onOutputLimit: (() -> Void)? = nil, stdoutOnReader: (@Sendable (Data) -> Void)? = nil, stdout: @escaping (Data) -> Void = { _ in }, stderr: @escaping (Data) -> Void, onTermination: ((NativeProcessTermination) -> Void)? = nil, onExit: @escaping (Int32) -> Void) throws {
        endsTree = physicalEvidence != nil && sandboxedPrivate
        guard executable.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: executable), directory.isFileURL,
              !arguments.contains(where: { $0.contains("\0") }), !environment.contains(where: { $0.key.contains("=") || $0.key.contains("\0") || $0.value.contains("\0") }) else { throw nativeFailure("The external runtime or process configuration is unavailable.") }
        guard !sandboxedPrivate || (executable == "/usr/bin/sandbox-exec" && arguments.first == "-p" && arguments.count >= 3) else {
            throw nativeFailure("Private cleanup requires the host sandbox launcher.")
        }
        var inheritedEnvironment = environment
        if NativeSandboxState.isSandboxed, inheritedEnvironment[HostPrivateProcessInspector.tagKey] == nil {
            inheritedEnvironment[HostPrivateProcessInspector.tagKey] = ProcessInfo.processInfo.environment[HostPrivateProcessInspector.tagKey]
        }
        let launchEnvironment = try physicalEvidence?.launchEnvironment(inheritedEnvironment, sandboxedPrivate: sandboxedPrivate) ?? inheritedEnvironment
        var inPipe = [Int32](repeating: 0, count: 2), outPipe = inPipe, errPipe = inPipe
        guard pipe(&inPipe) == 0 else { throw nativeFailure("Could not open a runtime pipe.") }
        guard pipe(&outPipe) == 0 else { for fd in inPipe { Darwin.close(fd) }; throw nativeFailure("Could not open a runtime pipe.") }
        guard pipe(&errPipe) == 0 else { for fd in inPipe + outPipe { Darwin.close(fd) }; throw nativeFailure("Could not open a runtime pipe.") }
        let allFDs = inPipe + outPipe + errPipe
        for fd in allFDs { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO)
        for fd in allFDs { posix_spawn_file_actions_addclose(&actions, fd) }
        if #available(macOS 26.0, *) { posix_spawn_file_actions_addchdir(&actions, directory.path) }
        else { posix_spawn_file_actions_addchdir_np(&actions, directory.path) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        if standardSignals {
            var none = sigset_t(); sigemptyset(&none); posix_spawnattr_setsigmask(&attributes, &none)
            var defaults = sigset_t(); sigemptyset(&defaults); sigaddset(&defaults, SIGPIPE); posix_spawnattr_setsigdefault(&attributes, &defaults)
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        } else {
            // A closed stdin must report EPIPE, never terminate the host app with SIGPIPE.
            var ignored = sigset_t(); sigemptyset(&ignored); sigaddset(&ignored, SIGPIPE)
            posix_spawnattr_setsigmask(&attributes, &ignored)
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK))
        }
        if physicalEvidence != nil {
            var flags: Int16 = 0
            posix_spawnattr_getflags(&attributes, &flags)
            posix_spawnattr_setflags(&attributes, flags | Int16(POSIX_SPAWN_START_SUSPENDED))
        }
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = launchEnvironment.sorted(by: { $0.key < $1.key }).map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { for item in argv + envp { if let item { free(item) } } }
        var child: pid_t = 0
        let code = argv.withUnsafeBufferPointer { a in envp.withUnsafeBufferPointer { e in posix_spawn(&child, executable, &actions, &attributes, UnsafeMutablePointer(mutating: a.baseAddress!), UnsafeMutablePointer(mutating: e.baseAddress!)) } }
        guard code == 0 else { for fd in allFDs { Darwin.close(fd) }; throw nativeFailure("The external runtime could not launch (\(code)).") }
        if let physicalEvidence {
            do { try physicalEvidence.observeSuspended(pid: child) }
            catch {
                // No user code ran. Reap this exact child; never signal a recycled PID.
                _ = Darwin.kill(child, SIGKILL)
                var status: Int32 = 0
                while waitpid(child, &status, 0) < 0 && errno == EINTR {}
                for fd in allFDs { Darwin.close(fd) }
                throw error
            }
            guard Darwin.kill(child, SIGCONT) == 0 else {
                physicalEvidence.invalidate("Managed worker could not resume after exit-observer registration.")
                _ = Darwin.kill(child, SIGKILL)
                var status: Int32 = 0
                while waitpid(child, &status, 0) < 0 && errno == EINTR {}
                for fd in allFDs { Darwin.close(fd) }
                throw nativeFailure("Managed worker could not resume safely.")
            }
        }
        Darwin.close(inPipe[0]); Darwin.close(outPipe[1]); Darwin.close(errPipe[1])
        input = inPipe[1]; pid = child; isRunning = true
        Self.owned[child] = self
        _ = fcntl(input, F_SETNOSIGPIPE, 1)
        // Nonblocking stdin prevents a stalled runtime from blocking the app's UI.
        _ = fcntl(input, F_SETFL, O_NONBLOCK)
        let drains = DispatchGroup(), drainControl = NativeProcessDrainControl()
        for (fd, callback, isError) in [(outPipe[0], stdout, false), (errPipe[0], stderr, true)] {
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            drains.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                var bytes = [UInt8](repeating: 0, count: 16384)
                while !drainControl.cancelled {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
                    let ready = poll(&descriptor, 1, 100)
                    if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                    if ready < 0 { break }
                    let size = Darwin.read(fd, &bytes, bytes.count)
                    if size > 0 {
                        let reservation = outputBudget?.reserve(size, stderr: isError) ?? .allowed
                        switch reservation {
                        case .allowed:
                            let data = Data(bytes.prefix(size))
                            if !isError, let stdoutOnReader {
                                // The protocol decoder consumes the chunk before the next pipe read.
                                stdoutOnReader(data); outputBudget?.delivered(size)
                            } else {
                                DispatchQueue.main.async { callback(data); outputBudget?.delivered(size) }
                            }
                        case .overflow:
                            DispatchQueue.main.async { onOutputLimit?(); self.terminate() }
                        case .discard: break
                        }
                    }
                    else if size < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    else { break }
                }
                Darwin.close(fd); drains.leave()
            }
        }
        DispatchQueue.global(qos: .utility).async { [self] in
            // Keep the exited leader unreaped while signalling its group. Its PID
            // cannot be recycled underneath a late Stop or the drain callback.
            var info = siginfo_t()
            var waited: Int32
            repeat { waited = waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) } while waited < 0 && errno == EINTR
            if waited == 0 { _ = Darwin.kill(-child, SIGKILL) }
            var drained = drains.wait(timeout: .now() + .milliseconds(100)) == .success
            if !drained {
                if let physicalEvidence {
                    let swept = DispatchSemaphore(value: 0)
                    Task { @MainActor in await physicalEvidence.sweepAfterLeaderExit(); swept.signal() }
                    swept.wait()
                }
                drained = drains.wait(timeout: .now() + 5) == .success
            }
            if !drained { drainControl.cancel(); drains.wait() }
            let observed = waited == 0
            DispatchQueue.main.async {
                if !drained { physicalEvidence?.invalidate("Managed output streams did not join before the drain deadline; ownership stays held.") }
                self.isRunning = false
                if Self.owned[child] === self { Self.owned.removeValue(forKey:child) }
                self.closeInput()
                self.killTask?.cancel(); self.killTask = nil
                var status: Int32 = 0
                if observed {
                    while waitpid(child, &status, 0) < 0 && errno == EINTR {}
                } else { physicalEvidence?.invalidate("Managed child wait identity was lost; group signals and exit proof were refused.") }
                let result: Int32 = !observed || !drained ? -1 : (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                onTermination?(NativeProcessTermination.observed(status: status, confirmed: observed && drained))
                onExit(result)
            }
        }
    }
    func write(_ data: Data) throws {
        guard isRunning, input >= 0 else { throw nativeFailure("The external runtime is disconnected; nothing was resent.") }
        // Files are small bounded protocol frames; use a dedicated serial writer for pipe backpressure.
        // Duplicating protects against a simultaneous close without writing to a recycled descriptor.
        let fd = fcntl(input, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { throw nativeFailure("The external runtime pipe is unavailable.") }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        let processGroup = pid
        writes.async { [weak self] in
            defer { Darwin.close(fd) }
            let complete = data.withUnsafeBytes { buffer -> Bool in
                guard let base = buffer.baseAddress else { return true }
                var offset = 0
                while offset < data.count {
                    let count = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                    if count > 0 { offset += count }
                    else if errno == EINTR { continue }
                    else if errno == EAGAIN || errno == EWOULDBLOCK {
                        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        var ready: Int32
                        repeat { ready = poll(&descriptor, 1, 1000) } while ready < 0 && errno == EINTR
                        guard ready > 0, descriptor.revents & Int16(POLLOUT) != 0 else { return false }
                    } else { return false }
                }
                return true
            }
            // A partial protocol frame is NEVER treated as a successful send. Closing
            // the owned runtime produces an explicit unconfirmed outcome at the boundary.
            if !complete { DispatchQueue.main.async { guard self?.pid == processGroup else { return }; self?.terminate() } }
        }
    }
    func closeInput() {
        guard input >= 0 else { return }
        let fd = input; input = -1
        writes.async { Darwin.close(fd) }
    }
    func terminate() {
        guard isRunning, pid > 0 else { return }
        _ = Darwin.kill(-pid, SIGTERM)
        guard killTask == nil else { return }
        let group = pid
        killTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self?.isRunning == true, self?.pid == group else { return }
            _ = Darwin.kill(-group, SIGKILL)
        }
    }
    /// What `run` throws when its own deadline stopped the process. It carries a flag, so
    /// callers tell a slow command from a failed one without matching message text.
    nonisolated static let timeoutKey = "nativeProcessTimedOut"
    nonisolated static func timeoutFailure() -> NSError {
        NSError(domain: "Silkwire", code: 1, userInfo: [NSLocalizedDescriptionKey: "The external runtime timed out; its process group was stopped. Nothing was resent.", timeoutKey: true])
    }
    nonisolated static func isTimeout(_ error: Error) -> Bool { (error as NSError).userInfo[timeoutKey] as? Bool == true }
    static func shutdownOwnedGroups() {
        // Application termination cannot rely on a two-second Task executing
        // after its event loop has gone away. Never leave an owned command/CLI
        // descendant behind when the host exits. This does not touch Gateway.
        for process in owned.values where process.isRunning {
            process.killTask?.cancel()
            // A build's compiler runs in a group of its own, so the group signal alone leaves it running.
            if process.endsTree { endDescendants(of: process.pid) }
            _ = Darwin.kill(-process.pid, SIGKILL)
            process.closeInput()
        }
    }
    /// Ends everything `root` started, whatever its process group. Each process is paused before its
    /// children are listed, so it can't start another or exit and orphan one while this looks.
    /// Only live children this user owns are touched; `root` itself is left paused for the caller to end.
    static func endDescendants(of root: pid_t) {
        func isChild(_ pid: pid_t, of parent: pid_t) -> Bool {
            var info = proc_bsdinfo(); let size = Int32(MemoryLayout.size(ofValue: info))
            return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_ppid == UInt32(parent) && info.pbi_uid == getuid()
        }
        _ = Darwin.kill(root, SIGSTOP)
        var parents = [root], found: [pid_t] = []
        while let parent = parents.popLast(), found.count < 4096 {
            var children = [pid_t](repeating: 0, count: 1024)
            let count = proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.size))
            for child in children.prefix(max(0, Int(count))) where child > 1 && child != getpid() && !found.contains(child) && isChild(child, of: parent) {
                _ = Darwin.kill(child, SIGSTOP); found.append(child); parents.append(child)
            }
        }
        for pid in found.reversed() { _ = Darwin.kill(pid, SIGKILL) }
    }
    static func run(executable: String, arguments: [String], directory: URL, environment: [String: String], timeoutSeconds: Double = 120, outputLimit: Int = 1_048_576, standardSignals: Bool = false, returnInterruptedResult: Bool = false, physicalEvidence: HostLocalExecutionEvidence? = nil, sandboxedPrivate: Bool = false, beforeLaunch: (@MainActor () throws -> Void)? = nil, boundedIO: Bool = false, onStdout: (@MainActor (Data) -> Void)? = nil) async throws -> NativeProcessResult {
        let run = NativeCapturedProcess()
        run.returnInterruptedResult = returnInterruptedResult
        return try await withTaskCancellationHandler(operation: {
          try await withCheckedThrowingContinuation { continuation in
            run.continuation = continuation
            if Task.isCancelled { run.continuation = nil; continuation.resume(throwing: CancellationError()); return }
            do {
                // Check on the main actor at the actual spawn boundary, after any
                // executor hops. Stop cannot interleave between this and synchronous spawn.
                try beforeLaunch?()
                run.process = try NativeProcess(executable: executable, arguments: arguments, directory: directory, environment: environment, standardSignals: standardSignals, physicalEvidence: physicalEvidence, sandboxedPrivate: sandboxedPrivate, outputBudget: boundedIO ? NativeProcessOutputBudget(stdout: outputLimit, stderr: outputLimit, pending: max(16_384, outputLimit)) : nil, onOutputLimit: { run.truncated = true; run.process?.terminate() }, stdout: { run.append($0, error: false, limit: outputLimit); onStdout?($0) }, stderr: { run.append($0, error: true, limit: outputLimit) }, onExit: { run.finish($0) })
                run.process?.closeInput()
                run.deadline = Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0.01, timeoutSeconds) * 1_000_000_000))
                    guard !Task.isCancelled, run.continuation != nil else { return }
                    run.timedOut = true; run.process?.terminate()
                }
            } catch { run.continuation = nil; continuation.resume(throwing: error) }
          }
        }, onCancel: { Task { @MainActor in run.cancel() } })
    }
}
@MainActor private final class NativeCapturedProcess {
    var process: NativeProcess?
    var returnInterruptedResult = false
    var continuation: CheckedContinuation<NativeProcessResult, Error>?
    var output = Data(), errors = Data(), truncated = false, timedOut = false, cancelled = false
    var deadline: Task<Void, Never>?
    func cancel() { cancelled = true; process?.terminate() }
    func append(_ data: Data, error: Bool, limit: Int) {
        let available = max(0, limit - output.count - errors.count)
        if error { errors.append(data.prefix(available)) } else { output.append(data.prefix(available)) }
        if data.count > available { truncated = true; process?.terminate() }
    }
    func finish(_ code: Int32) {
        deadline?.cancel(); deadline = nil
        guard let continuation else { return }
        self.continuation = nil; process = nil
        if cancelled && !returnInterruptedResult { continuation.resume(throwing: CancellationError()) }
        else if timedOut { continuation.resume(throwing: NativeProcess.timeoutFailure()) }
        else { continuation.resume(returning: NativeProcessResult(exitCode: code, stdout: String(decoding: output, as: UTF8.self), stderr: String(decoding: errors, as: UTF8.self), truncated: truncated)) }
    }
}
func nativeProviderEnvironment(executable: String? = nil) -> [String: String] {
    let original = ProcessInfo.processInfo.environment
    var result = Dictionary(uniqueKeysWithValues: ["USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "SECURITYSESSIONID", "__CF_USER_TEXT_ENCODING"].compactMap { key in original[key].map { (key, $0) } })
    #if SILKWIRE_TEST_HARNESS
    // A helper launched by a test gets the synthetic home, never the account's, both ways.
    result["HOME"] = TestIsolation.place(.home).path
    result["CFFIXED_USER_HOME"] = result["HOME"]
    #else
    result["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
    #endif
    result["PATH"] = ProviderPaths.launchPATH(executable: executable)
    return result
}
func nativeProviderDirectory(_ name: String) throws -> URL {
    #if SILKWIRE_TEST_HARNESS
    // Test builds: inside this process's synthetic root (TestIsolation), or STOP.
    let base = WorkspaceEnvironment.current.library.appendingPathComponent("Runtime")
    let root = TestIsolation.admit(base.appendingPathComponent("Provider Processes/" + name, isDirectory: true), "provider runtime")
    #else
    let base = (WorkspaceEnvironment.current.preview || WorkspaceEnvironment.current.staging) ? WorkspaceEnvironment.current.library.appendingPathComponent("Runtime") : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Silkwire Runtime")
    let root = base.appendingPathComponent("Provider Processes/" + name, isDirectory: true)
    #endif
    guard WorkspaceEnvironment.current.permitsManagedPath(root) else { throw nativeFailure("\(AppEdition.stagingWord)provider storage points outside its private library.") }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return root
}

/// Readers close their own descriptors after cancellation, avoiding a close/read
/// race against a reused FD. Polling bounds cancellation even for detached pipes.
private final class NativeProcessDrainControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
}

/// Opt-in pipe bounds applied on the drain threads BEFORE allocating/enqueuing
/// main-actor callbacks. Existing providers retain their current behavior.
final class NativeProcessOutputBudget: @unchecked Sendable {
    enum Reservation { case allowed, overflow, discard }
    private let lock = NSLock()
    private let stdoutLimit: Int, stderrLimit: Int, pendingLimit: Int
    private var stdoutBytes = 0, stderrBytes = 0, pendingBytes = 0, exceeded = false
    init(stdout: Int, stderr: Int, pending: Int) {
        stdoutLimit = max(1, stdout); stderrLimit = max(1, stderr); pendingLimit = max(1, pending)
    }
    func reserve(_ count: Int, stderr: Bool) -> Reservation {
        lock.lock(); defer { lock.unlock() }
        if exceeded { return .discard }
        let available = stderr ? stderrLimit - stderrBytes : stdoutLimit - stdoutBytes
        guard count <= available, count <= pendingLimit - pendingBytes else { exceeded = true; return .overflow }
        if stderr { stderrBytes += count } else { stdoutBytes += count }
        pendingBytes += count; return .allowed
    }
    func delivered(_ count: Int) { lock.lock(); pendingBytes = max(0, pendingBytes - count); lock.unlock() }
}
