import Foundation
import Network
import Darwin

private final class RemoteTunnelProbeState: @unchecked Sendable {
    // Accessed only on the NWConnection probe queue.
    var settled = false
}

@MainActor protocol OpenClawTunnel: AnyObject {
    func start() async throws
    func healthy() async -> Bool
    func stop()
}

/// Owns exactly one SSH process. Never sends commands to the remote host, uses
/// another app's tunnel, touches an SSH agent, or prints SSH's diagnostic stream.
@MainActor final class RemoteOpenClawTunnel: OpenClawTunnel {
    let plan: RemoteOpenClawPlan
    let privateKeyPath: String, knownHostsPath: String
    private(set) var process: Process?
    private var retiring: [Process] = []
    private var starting: Task<Void, Error>?
    private var generation = UUID()
    private let launch: ([String]) throws -> Process
    private let probe: (Int) async -> Bool
    private let portAvailable: (Int) -> Bool
    private let listenerOwned: (Process, Int) async -> Bool
    init(plan: RemoteOpenClawPlan, privateKeyPath: String, knownHostsPath: String,
         launch: (([String]) throws -> Process)? = nil, probe: ((Int) async -> Bool)? = nil, portAvailable: ((Int) -> Bool)? = nil, listenerOwned: ((Process, Int) async -> Bool)? = nil) {
        self.plan = plan; self.privateKeyPath = privateKeyPath; self.knownHostsPath = knownHostsPath
        self.launch = launch ?? { arguments in
            let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh"); task.arguments = arguments
            task.standardInput = FileHandle.nullDevice; task.standardOutput = FileHandle.nullDevice; task.standardError = FileHandle.nullDevice
            // No inherited askpass, SSH agent, injected shell hooks or OpenClaw env.
            task.environment = ["PATH": "/usr/bin:/bin", "LANG": "C"]
            do { try task.run() } catch { throw nativeFailure("ssh.start: PROCESS_LAUNCH_FAILED.") }
            return task
        }
        self.probe = probe ?? Self.loopbackReachable
        self.portAvailable = portAvailable ?? Self.canBind
        self.listenerOwned = listenerOwned ?? { process, port in await Self.ownsListener(pid: process.processIdentifier, port: port) }
    }
    func start() async throws {
        if let starting { return try await starting.value }
        let token = generation
        let task = Task { @MainActor in
            let healthy = await self.healthy()
            guard self.generation == token, !Task.isCancelled else { throw CancellationError() }
            if healthy { return }
            self.stopProcess()
            for _ in 0..<30 {
                self.retiring.removeAll { !$0.isRunning }
                if self.retiring.isEmpty { break }
                try await Task.sleep(for: .milliseconds(100))
                guard self.generation == token else { throw CancellationError() }
            }
            guard self.retiring.isEmpty else { throw nativeFailure("ssh.stop: PROCESS_EXIT_UNCONFIRMED.") }
            guard self.portAvailable(self.plan.localPort) else { throw nativeFailure("ssh.start: LOCAL_PORT_IN_USE. Choose another port in Connections.") }
            let process = try self.launch(self.plan.sshArguments(privateKeyPath: self.privateKeyPath, knownHostsPath: self.knownHostsPath))
            self.process = process
            do {
                // Verify the listener belongs to this child, not just that some
                // process opened the port while SSH was authenticating.
                for _ in 0..<100 {
                    try await Task.sleep(for: .milliseconds(100))
                    guard self.generation == token, !Task.isCancelled else { throw CancellationError() }
                    guard process.isRunning else { throw nativeFailure("ssh.start: PROCESS_EXIT_\(process.terminationStatus). Check the key, verified host key, address and port.") }
                    if await self.listenerOwned(process, self.plan.localPort), await self.probe(self.plan.localPort), process.isRunning {
                        guard self.generation == token, !Task.isCancelled else { throw CancellationError() }
                        return
                    }
                }
                throw nativeFailure("ssh.health: TUNNEL_TIMEOUT.")
            } catch { if self.process === process { self.stopProcess() }; throw error }
        }
        starting = task
        defer { if generation == token { starting = nil } }
        try await task.value
    }
    func healthy() async -> Bool {
        guard let current = process, current.isRunning else { return false }
        guard await listenerOwned(current, plan.localPort) else { return false }
        let reachable = await probe(plan.localPort)
        return process === current && current.isRunning && reachable
    }
    private func stopProcess() {
        guard let owned = process else { return }; process = nil
        guard owned.isRunning else { return }
        retiring.append(owned)
        owned.terminate()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            // Process retains its own child identity until Foundation reaps it.
            if owned.isRunning { kill(owned.processIdentifier, SIGKILL) }
        }
    }
    func stop() { generation = UUID(); starting?.cancel(); starting = nil; stopProcess() }
    static func ownsListener(pid: Int32, port: Int) async -> Bool {
        // Machine-readable fields for this exact child and port only. No process
        // arguments, other sockets, SSH stderr, configuration or credentials.
        guard pid > 0 else { return false }
        guard let result = try? await NativeProcess.run(executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-a", "-p", String(pid), "-iTCP:\(port)", "-sTCP:LISTEN", "-Fn"],
            directory: URL(fileURLWithPath: "/"), environment: ["PATH": "/usr/bin:/bin:/usr/sbin", "LANG": "C"], timeoutSeconds: 2, outputLimit: 4096),
              result.exitCode == 0, !result.truncated else { return false }
        let fields = result.stdout.split(separator: "\n")
        return fields.contains(Substring("p\(pid)")) && fields.contains(Substring("n127.0.0.1:\(port)"))
    }
    static func canBind(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }; defer { Darwin.close(fd) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { pointer in pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        } }
    }
    static func loopbackReachable(_ port: Int) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: UInt16(port)) else { return false }
        return await withCheckedContinuation { continuation in
            let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            let queue = DispatchQueue(label: "app.silkwire.remote-tunnel-probe")
            // Every callback and timeout runs on this one queue.
            let state = RemoteTunnelProbeState()
            @Sendable func finish(_ result: Bool) {
                guard !state.settled else { return }; state.settled = true
                connection.stateUpdateHandler = nil; connection.cancel(); continuation.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                switch state { case .ready: finish(true); case .failed, .cancelled: finish(false); default: break }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.4) { finish(false) }
        }
    }
}
