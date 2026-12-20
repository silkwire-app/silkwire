import Foundation

/// Credential-free connection plan. Constructing this value neither opens a tunnel
/// nor reads a token/key. The host must separately authorize and own that lifecycle.
struct RemoteOpenClawPlan: Equatable {
    let connectionID: UUID
    let host: String
    let user: String
    let localPort: Int
    static let gatewayPort = 18789

    init(connectionID: UUID, host: String, user: String, localPort: Int) throws {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets.allSatisfy({ part in
            guard let number = UInt8(part) else { return false }
            return String(number) == part
        }), Self.isPrivateAddress(octets),
        user.range(of: "\\A[a-z_][a-z0-9_-]{0,31}\\z", options: .regularExpression) != nil,
        (1024...65535).contains(localPort), localPort != Self.gatewayPort else {
            throw nativeFailure("Invalid remote OpenClaw tunnel settings. Use a home-network or Tailscale IPv4 address and a separate local port.")
        }
        self.connectionID = connectionID; self.host = host; self.user = user; self.localPort = localPort
    }

    private static func isPrivateAddress(_ octets: [Substring]) -> Bool {
        guard octets.count == 4, let first = Int(octets[0]), let second = Int(octets[1]) else { return false }
        return first == 10 || (first == 172 && (16...31).contains(second)) ||
            (first == 192 && second == 168) || (first == 100 && (64...127).contains(second))
    }

    var endpoint: URL { URL(string: "ws://127.0.0.1:\(localPort)")! }

    /// Does not overlap Eve's legacy session namespace or another remote seat/room.
    func sessionKey(conversationID: UUID, epoch: Int = 0) throws -> String {
        guard epoch >= 0 else { throw nativeFailure("Invalid remote conversation epoch.") }
        return "agent:main:subagent:silkwire-staging-remote-\(connectionID.uuidString.lowercased())-\(conversationID.uuidString.lowercased())-e\(epoch)"
    }

    /// Arguments, never a shell string. No remote command, PTY, agent forwarding,
    /// inherited SSH config, password prompt, automatic host trust or shared master.
    /// Both paths refer to separately approved, dedicated tunnel assets.
    func sshArguments(privateKeyPath: String, knownHostsPath: String) throws -> [String] {
        func validPath(_ path: String) -> Bool {
            path.hasPrefix("/") && path != "/" && !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
        guard validPath(privateKeyPath), validPath(knownHostsPath), privateKeyPath != knownHostsPath else {
            throw nativeFailure("Dedicated tunnel key and verified host-key paths are required.")
        }
        // OpenSSH parses -o values as configuration, so quote this filename even
        // though Process supplies arguments without shell interpretation.
        let quotedHosts = "\"" + knownHostsPath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        return ["-F", "/dev/null", "-N", "-T", "-a", "-x",
                "-o", "BatchMode=yes", "-o", "PermitLocalCommand=no", "-o", "GatewayPorts=no", "-o", "IdentitiesOnly=yes",
                "-o", "IdentityAgent=none", "-o", "AddKeysToAgent=no", "-o", "UseKeychain=no",
                "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
                "-o", "UserKnownHostsFile=" + quotedHosts,
                "-o", "GlobalKnownHostsFile=/dev/null",
                "-o", "ControlMaster=no", "-o", "ControlPath=none",
                "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=10",
                "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                "-i", privateKeyPath, "-L", "127.0.0.1:\(localPort):127.0.0.1:\(Self.gatewayPort)",
                "-l", user, "--", host]
    }
}
