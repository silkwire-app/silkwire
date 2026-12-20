import Foundation

@main struct RemoteOpenClawTests {
    static func main() throws {
        var failures = 0, count = 0
        func check(_ value: Bool, _ name: String) {
            count += 1
            if value { print("PASS " + name) } else { failures += 1; print("FAIL " + name) }
        }
        func rejects(_ body: () throws -> Void) -> Bool {
            do { try body(); return false } catch { return true }
        }
        // Fictional addresses exercise network-range validation only; no socket or SSH is opened.
        let sourceRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let connectionView = try String(contentsOf: sourceRoot.appendingPathComponent("Sources/Silkwire/RemoteOpenClawConnectionsView.swift"), encoding: .utf8)
        check(connectionView.contains("@State private var host = \"\""), "remote connection form starts without a preset host")
        let id = UUID(), room = UUID()
        let plan = try RemoteOpenClawPlan(connectionID: id, host: "100.64.0.42", user: "openclaw", localPort: 28789)
        check(plan.endpoint.absoluteString == "ws://127.0.0.1:28789", "only loopback is exposed locally, on a separate port")
        for host in ["127.0.0.1", "192.0.2.9", "172.15.0.2", "172.32.0.2", "169.254.0.2", "100.63.255.1", "100.128.0.1", "100.64.0.999", "0100.64.0.42", "100.64.0.42\n", "-oProxyCommand=bad", "example.com", "100.64.0.42:22"] {
            check(rejects { _ = try RemoteOpenClawPlan(connectionID: id, host: host, user: "openclaw", localPort: 28789) }, "reject invalid or public host: " + host.debugDescription)
        }
        for host in ["100.64.0.42", "100.127.255.42", "10.23.42.11", "172.16.42.11", "172.31.42.11", "192.168.42.11"] {
            check(!rejects { _ = try RemoteOpenClawPlan(connectionID: id, host: host, user: "openclaw", localPort: 18790) }, "accept home-network or Tailscale host: " + host)
        }
        for user in ["-root", "root@host", "openclaw\n", "a b", "", "$(bad)"] {
            check(rejects { _ = try RemoteOpenClawPlan(connectionID: id, host: plan.host, user: user, localPort: 28789) }, "reject unsafe SSH user: " + user.debugDescription)
        }
        for port in [-1, 0, 22, 1023, 18789, 65536] {
            check(rejects { _ = try RemoteOpenClawPlan(connectionID: id, host: plan.host, user: plan.user, localPort: port) }, "reject invalid or Eve-colliding port \(port)")
        }
        let key = "/private/synthetic/key", hosts = "/private/synthetic/known hosts"
        let args = try plan.sshArguments(privateKeyPath: key, knownHostsPath: hosts)
        check(args.contains("127.0.0.1:28789:127.0.0.1:18789"), "forward target remains remote loopback")
        check(args.contains("StrictHostKeyChecking=yes") && args.contains("UpdateHostKeys=no"), "no automatic host trust")
        check(args.contains("UserKnownHostsFile=\"/private/synthetic/known hosts\""), "space-containing known-host path is quoted for OpenSSH")
        check(args.contains("IdentitiesOnly=yes") && args.contains("IdentityAgent=none"), "no inherited agent identities")
        check(args.contains("BatchMode=yes") && args.contains("ExitOnForwardFailure=yes"), "no password prompt and fail on occupied port")
        check(Array(args.prefix(2)) == ["-F", "/dev/null"] && args.contains("ControlPath=none"), "no inherited config or shared SSH master")
        check(Array(args.suffix(4)) == ["-l", "openclaw", "--", plan.host], "destination is an argument, not a shell command")
        check(args.contains("-N") && args.contains("-T") && args.contains("-a"), "no remote shell, PTY or agent forwarding")
        check(rejects { _ = try plan.sshArguments(privateKeyPath: "relative", knownHostsPath: hosts) }, "reject relative key path")
        check(rejects { _ = try plan.sshArguments(privateKeyPath: key, knownHostsPath: "/tmp/x\nBadOption yes") }, "reject configuration newline injection")
        check(rejects { _ = try plan.sshArguments(privateKeyPath: key, knownHostsPath: key) }, "key and host trust are separate files")
        let session = try plan.sessionKey(conversationID: room)
        let otherRoom = try plan.sessionKey(conversationID: UUID())
        let otherPlan = try RemoteOpenClawPlan(connectionID: UUID(), host: plan.host, user: plan.user, localPort: 28790)
        let otherSeat = try otherPlan.sessionKey(conversationID: room)
        let nextEpoch = try plan.sessionKey(conversationID: room, epoch: 1)
        check(Set([session, otherRoom, otherSeat, nextEpoch]).count == 4, "remote seats, rooms and reset epochs have separate sessions")
        check(session.hasPrefix("agent:main:subagent:silkwire-staging-remote-"), "private remote staging session namespace")
        check(rejects { _ = try plan.sessionKey(conversationID: room, epoch: -1) }, "reject negative epoch")
        let originalCatalog = RemoteOpenClawCatalog.records
        defer { RemoteOpenClawCatalog.records = originalCatalog }
        let first = RemoteOpenClawConnection(name: "Hedy", host: plan.host, user: plan.user, localPort: 18790, privateKeyPath: key, knownHostsPath: hosts)
        let second = RemoteOpenClawConnection(name: "Another remote", host: "10.23.42.12", user: "user", localPort: 18791, privateKeyPath: key, knownHostsPath: hosts)
        check(!rejects { try RemoteOpenClawCatalog.validate([first, second]) }, "second remote is only another Connections record")
        var collision = second; collision.localPort = first.localPort
        check(rejects { try RemoteOpenClawCatalog.validate([first, collision]) }, "two remote records cannot claim the same local port")
        RemoteOpenClawCatalog.records = [first, second]
        check(agents.contains(first.agent) && agents.contains(second.agent) && names[first.agent] == "Hedy" && names["eve"] == "Eve", "catalog adds distinct remote seats without renaming Eve")
        let catalogRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("synthetic-connections-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: catalogRoot, withIntermediateDirectories: true)
        RemoteOpenClawCatalog.records = []
        try RemoteOpenClawCatalog.add(first, to: catalogRoot)
        try RemoteOpenClawCatalog.add(second, to: catalogRoot)
        RemoteOpenClawCatalog.records = []
        try RemoteOpenClawCatalog.load(from: catalogRoot)
        check(RemoteOpenClawCatalog.records == [first, second], "connection settings and seat identities survive a reload")
        let catalog = try String(contentsOf: catalogRoot.appendingPathComponent("remote-openclaw-connections.json"), encoding: .utf8)
        check(!catalog.contains("deviceToken") && !catalog.contains("synthetic-not-a-credential"), "saved settings contain paths but no device or Gateway credentials")
        let endpoint = try RemoteOpenClawPersonalEndpoint(" https://MINI.synthetic.ts.net:443/ \n")
        check(endpoint.url.absoluteString == "wss://mini.synthetic.ts.net/", "managed Serve HTTPS address becomes a canonical WSS origin")
        for input in ["http://mini.synthetic.ts.net", "ws://mini.synthetic.ts.net", "wss://127.0.0.1", "wss://mini.example.com", "wss://synthetic.ts.net", "wss://mini.synthetic.ts.net.evil.com", "wss://user:fixture@example.com", "wss://mini.synthetic.ts.net:18789", "wss://mini.synthetic.ts.net/path", "wss://mini.synthetic.ts.net?token=x", "wss://mini.synthetic.ts.net#token", "wss://mini.synthetic.ts.net%2f.evil.com", "wss://mini..ts.net", "wss://-mini.synthetic.ts.net", "wss://mini.synthetic.ts.net\n.evil.com"] {
            check(rejects { _ = try RemoteOpenClawPersonalEndpoint(input) }, "reject unsafe or non-Serve endpoint: " + input.debugDescription)
        }
        try RemoteOpenClawCatalog.enablePersonalSignIn(id: first.id, endpoint: "https://mini.synthetic.ts.net", in: catalogRoot)
        let personal = RemoteOpenClawCatalog.records[0]
        let personalSession = try personal.plan.sessionKey(conversationID: room), originalSession = try first.plan.sessionKey(conversationID: room)
        check(personal.agent == first.agent && personal.binding == first.binding && personal.id == first.id && personalSession == originalSession, "personal sign-in preserves the seat, signed identity binding and private conversation")
        check(try personal.endpoint == endpoint.url, "personal record routes directly to its verified Serve origin")
        RemoteOpenClawCatalog.records = []
        try RemoteOpenClawCatalog.load(from: catalogRoot)
        check(RemoteOpenClawCatalog.records == [personal, second], "personal endpoint survives reload without changing other remotes")
        check(rejects { try RemoteOpenClawCatalog.enablePersonalSignIn(id: first.id, endpoint: "https://other.synthetic.ts.net", in: catalogRoot) }, "saved personal endpoint cannot silently switch to another Gateway")
        let legacy = try JSONDecoder().decode(RemoteOpenClawConnection.self, from: JSONEncoder().encode(first))
        check(legacy.personalEndpoint == nil && legacy == first, "legacy SSH records remain readable without personal sign-in fields")
        print("RemoteOpenClawTests: \(count) checks, \(failures) failures; no network or credentials used")
        if failures > 0 { exit(1) }
    }
}
