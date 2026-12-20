import Foundation

/// A projection, never a copy of a provider payload. Only recognized categories and
/// guidance are published. Unknown strings (including embedded secrets) stay private.
struct ProviderTurnFailure: Error, Equatable, Codable {
    enum Kind: String, Codable { case refusal, unknown, incomplete }
    let provider: String
    let kind: Kind
    let category: String
    let reason: String
    let guidance: String?
    let removePartial: Bool
    var summary: String {
        if kind == .incomplete { return "\(provider) stopped this reply because \(reason). The reply is incomplete. Nothing was resent." }
        let opening = kind == .refusal ? "\(provider) declined this reply: \(reason)." : "\(provider) ended this reply for an unrecognized reason."
        return opening + (guidance.map { " " + $0 } ?? "") + " Nothing was resent."
    }
    var details: String { "Reason: \(reason)\nCategory: \(category)" }
    static func parse(_ payload: [String: Any], provider: String) -> Self {
        // Inspect only error metadata, never request/content/data/log fields.
        var nodes = [payload]
        for key in ["error", "turn", "event", "message"] {
            if let node = payload[key] as? [String: Any] { nodes.append(node); if let error = node["error"] as? [String: Any] { nodes.append(error) } }
        }
        let categories = nodes.flatMap { node in ["category", "code", "type", "stop_reason", "stopReason"].compactMap { node[$0] as? String } }
        let descriptions = nodes.compactMap { $0["message"] as? String }
        let known: [(String, String)] = [("misalignmentPolicyViolation", "potentially unintended activity"), ("content_policy_violation", "content policy restriction"), ("content_filter", "content policy restriction"), ("safety", "safety restriction"), ("refusal", "provider policy restriction"), ("refused", "provider policy restriction"), ("safety_violation", "safety restriction")]
        let match = known.first { item in categories.contains(item.0) }
            ?? (descriptions.contains { $0.contains("blocked by our safety systems") && $0.contains("potentially unintended activity") } ? known[0] : nil)
        let remove = nodes.contains { $0["remove_content"] as? Bool == true || $0["removeContent"] as? Bool == true || $0["discard_partial"] as? Bool == true || $0["display_allowed"] as? Bool == false }
        let stops: [(String, String)] = [
            ("repetition", "the output was repeating"), ("repetitive_output", "the output was repeating"),
            ("length", "it reached the output limit"), ("max_tokens", "it reached the output limit"),
            ("model_context_window_exceeded", "the conversation reached the context limit"),
            ("pause_turn", "the provider paused the turn"), ("aborted", "the run was interrupted"),
            ("toolUse", "a tool was requested"), ("tool_use", "a tool was requested"),
            ("rate_limit_exceeded", "the rate limit was reached"), ("timeout", "the request timed out")
        ]
        let repetition = provider == "OpenClaw" && nodes.contains { node in
            ["errorMessage", "message", "error"].contains { key in
                guard let value = node[key] as? String else { return false }
                return value.hasPrefix("Repetitive output stopped") || value == "[Repetitive output stopped]"
            }
        }
        let sandbox = categories.contains { ["sandbox_denied","sandbox_violation","sandbox_restriction","sandbox_blocked"].contains($0.lowercased()) }
            || nodes.contains { node in
                ["errorMessage","message","error"].contains { key in
                    guard let value = node[key] as? String else { return false }
                    return value.range(of: #"(?i)\bsandbox (?:denied|blocked|restriction|violation)|(?:denied|blocked) by (?:the |provider )?sandbox\b|\bsandbox(?: policy)? (?:does not allow|prohibits)\b"#, options: .regularExpression) != nil
                }
            }
        if sandbox {
            return Self(provider: provider, kind: .refusal, category: "sandbox", reason: "the provider sandbox denied access", guidance: "Use an allowed tool or review the provider settings.", removePartial: remove)
        }
        if match == nil, let stop = repetition ? stops.first : stops.first(where: { categories.contains($0.0) }) {
            return Self(provider: provider, kind: .incomplete, category: stop.0, reason: stop.1, guidance: nil, removePartial: remove)
        }
        let supplied = nodes.compactMap { $0["guidance"] as? String }
        let guidance = ["Please rephrase your request.", "Please contact support.", "Review the provider’s usage policies."].filter { supplied.contains($0) }.joined(separator: " ")
        return Self(provider: provider, kind: match == nil ? .unknown : .refusal, category: match?.0 ?? "unrecognized", reason: match?.1 ?? "Not safely identified", guidance: guidance.isEmpty ? nil : guidance, removePartial: remove)
    }
}
