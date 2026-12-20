import Foundation

/// The text of connections.log lines, kept free of UI frameworks so it can be tested on
/// its own. `ConnectionLog` writes what this produces.
enum ConnectionLogText {
    /// `<UTC> <agent> <event> [room=<id> ]<detail>`. The agent stays the second field, so
    /// Connection history's per-teammate filter is unchanged. Without a room the line is
    /// exactly the old format.
    static func line(agent: String, event: String, room: String? = nil, detail: String, at date: Date = Date()) -> String {
        let clean = String(detail.replacingOccurrences(of: "\n", with: " ").prefix(240))
        let roomField = room.map { "room=" + $0.replacingOccurrences(of: " ", with: "_") + " " } ?? ""
        return "\(ISO8601DateFormatter().string(from: date)) \(agent) \(event) \(roomField)\(clean)\n"
    }

    /// How much of a provider's stderr is kept in memory for one run, only to classify it.
    /// None of it is ever written anywhere.
    static let stderrCaptureBytes = 4096
}

/// What went wrong on a provider's stderr, as one of a FIXED set of labels. The log gets
/// only the label: no word of the stderr text itself, whatever it contains.
enum ProviderStderrCategory {
    /// Every label this can return. Nothing else ever reaches connections.log.
    static let labels: Set<String> = ["none", "sign-in", "forbidden", "rate-limited", "overloaded", "server-error", "network", "config-file", "session", "permission", "out-of-memory", "unrecognized"]
    private static let rules: [(String, [String])] = [
        ("sign-in", [#"\b401\b"#, "unauthori[sz]ed", "authentication_error", "invalid api key", "invalid x-api-key", "oauth token", "token (has )?expired", "not logged in", "/login", "login required", "invalid_grant", "refresh token"]),
        ("forbidden", [#"\b403\b"#, "permission_error", "forbidden"]),
        ("rate-limited", [#"\b429\b"#, "rate_limit", "rate limit", "usage limit", "too many requests"]),
        ("overloaded", [#"\b529\b"#, "overloaded"]),
        ("server-error", [#"\b50[0-4]\b"#, "api_error", "internal server error", "bad gateway", "service unavailable"]),
        ("network", ["econnreset", "enotfound", "etimedout", "econnrefused", "eai_again", "fetch failed", "socket hang up", "getaddrinfo", "network"]),
        ("config-file", [#"\.claude\.json"#, "configuration file", "config file", #"settings\.json"#, "syntaxerror", "unexpected token"]),
        ("session", ["already in use", "no conversation found", "session not found"]),
        ("permission", ["eacces", "eperm", "permission denied", "operation not permitted"]),
        ("out-of-memory", ["heap out of memory", "enomem", "out of memory"])
    ]
    /// The first matching category for Claude Code's stderr, "none" when it was empty.
    static func claude(_ data: Data) -> String {
        let text = String(decoding: data.prefix(ConnectionLogText.stderrCaptureBytes), as: UTF8.self).lowercased()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "none" }
        for (label, patterns) in rules where patterns.contains(where: { text.range(of: $0, options: .regularExpression) != nil }) { return label }
        return "unrecognized"
    }
}
