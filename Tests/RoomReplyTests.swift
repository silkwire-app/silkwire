import Foundation

@main @MainActor struct RoomReplyTests {
    static func main() throws {
        var checks = 0
        func expect(_ value: Bool, _ name: String) throws {
            guard value else { throw nativeFailure("Failed " + name) }
            print("PASS " + name)
            checks += 1
        }
        let payload = #"<<WORK_PROJECT {"action":"write","path":"a","content":"before >> HIDDEN","expectedSha256":null}>>"#
        let prefix = "The list is ready."
        var stream = RoomReply(), raw = prefix
        _ = stream.update(raw: raw, delta: nil)
        for c in payload {
            raw.append(c)
            _ = stream.update(raw: raw, delta: String(c))
            try expect(stream.visible == prefix, "safe mixed marker character \(raw.count - prefix.count)")
        }
        let suffix = " The next step is pending."
        _ = stream.update(raw: raw + suffix, delta: suffix)
        try expect(stream.visible == prefix + suffix, "both sides survive quoted delimiter")
        try expect(RoomReply.project("Example: \u{60}" + payload + "\u{60} stays.").hasSuffix("stays."), "quoted example keeps explanation")
        try expect(RoomReply.joined(prefix, "[redacted]") == "[redacted]", "explicit redaction wins")
        var partial = Message(author: "Eve", text: prefix, state: "unconfirmed")
        partial.recover(["status": "completed", "text": "Recovered."])
        try expect(partial.text == prefix + "\n\nRecovered.", "recovered answer follows progress")
        partial.recover(["status": "completed", "text": payload])
        try expect(partial.state == "unconfirmed" && !partial.text.contains("HIDDEN"), "recovered command stays hidden and unconfirmed")
        partial.providerFailure = .parse(["remove_content": true], provider: "OpenAI")
        partial.recover(["status": "completed", "text": prefix])
        try expect(partial.text.isEmpty, "recovery cannot reverse provider removal")
        for bad in [payload + payload, prefix + payload, payload + suffix,
                    #"<<WORK_PROJECT {"action":"write","action":"begin"}>>"#,
                    #"<<WORK_PROJECT {"action":"write","\u0061ction":"begin"}>>"#,
                    #"<<WORK_PROJECT {"action":"list",}>>"#] {
            try expect((try? NativeTrustedWorkspaces.parse(bad)) == nil, "ambiguous request rejected")
        }
        let valid = try NativeTrustedWorkspaces.parse(payload)
        try expect(valid?["action"] as? String == "write", "standalone JSON with quoted delimiters parses")
        for reason in ["max_tokens", "model_context_window_exceeded", "pause_turn", "tool_use", "refusal", "future-private-code"] {
            let failure = ProviderTurnFailure.parse(["message": ["stop_reason": reason]], provider: "Anthropic")
            try expect(!failure.summary.contains("private-code") && (failure.kind == .unknown) == reason.hasPrefix("future"), "Anthropic stop category \(checks)")
        }
        print("RoomReplyTests: \(checks) checks")
    }
}
