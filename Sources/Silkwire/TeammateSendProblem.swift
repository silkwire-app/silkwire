import SwiftUI

/// eve-busy-1: why a message to an OpenClaw teammate (Eve, Hedy) didn't go through, in plain words,
/// with the one thing to do about it. Kept on the reply it belongs to. No message text, key or token.
struct TeammateSendProblem: Codable, Equatable {
    enum Kind: String, Codable {
        /// OpenClaw didn't answer the check in time, twice.
        case busy
        /// There was no connection to send on.
        case notConnected
        /// OpenClaw itself said the session is gone or a different one. A timeout is never this.
        case needsNewSession
        /// Handed over, but the connection went before OpenClaw confirmed it.
        case unconfirmed
        /// OpenClaw answered, but not that this teammate's tools are off.
        case policyNotConfirmed
        case refused, signedOut, unavailable
    }
    enum Action: Equatable { case reconnect, newSession, checkForReply, openSettings, send }

    var kind: Kind
    var name: String
    /// Fixed method and code names, for Details.
    var details: String
    /// True only when Silkwire knows the message never left: the one case that may offer to send it.
    var neverLeft: Bool
    /// The teammate already had the message; what didn't go was the result of a step they asked for.
    var partway: Bool? = nil
    /// Not the user's own message (a teammate's handoff or an automatic round).
    var notYours: Bool? = nil
    /// Set by the one click that sent it.
    var sentAgain: Bool? = nil
    /// Unconfirmed only: the run this message was handed over as, and the session it went to. The
    /// connection remembers just its latest message, so each one keeps its own.
    var runID: String? = nil
    var sessionEpoch: Int? = nil
    /// When "Check for reply" last looked, and whether OpenClaw answered. No finished reply either way.
    var checkedAt: Date? = nil
    var checked: Bool? = nil

    /// Jason says "her" for Eve and Hedy. Anyone else's name isn't a clue.
    private var her: String { ["Eve", "Hedy"].contains(name) ? "her" : "them" }
    private var message: String { notYours == true ? "This message" : "Your message" }
    private func unsent(_ who: String) -> String {
        if partway == true { return "\(name) has your message, but the result meant for \(her) wasn't sent." }
        return neverLeft ? "\(message) wasn't sent to \(who)." : "\(name) didn't get \(message.lowercased())."
    }
    var summary: String {
        var text: String
        switch kind {
        case .busy: text = "OpenClaw was too busy to answer. " + unsent(name)
        case .notConnected: text = "\(name) isn't connected in this room. " + unsent(her)
        case .needsNewSession: text = "\(name) needs a new session in this room. Room history still comes with each message."
        case .unconfirmed: text = "Delivery couldn't be confirmed. \(name) may have received \(message.lowercased())."
        case .policyNotConfirmed: text = "OpenClaw didn't confirm that \(name)'s tools are off. " + unsent(her)
        case .refused: text = "OpenClaw refused the request. " + unsent(name)
        case .signedOut: text = "\(name) is signed out of OpenClaw. " + unsent(her)
        case .unavailable: text = "OpenClaw couldn't take the request just now. " + unsent(name)
        }
        if let checked {
            let at = checkedAt.map { " at " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
            text += (checked ? " Silkwire checked\(at) and found no finished reply." : " OpenClaw didn't answer when Silkwire checked\(at).") + " Nothing was sent again."
        }
        if sentAgain == true { text += " You sent it again below." }
        return text
    }

    /// The one button, for the teammate's state in this room now. Reconnecting never sends anything;
    /// "Send to Eve" appears only afterwards, and only when the message is known not to have left.
    func action(seat: String?) -> Action? {
        guard sentAgain != true, seat != "needsStop" else { return nil }
        let connected = seat == "connected", canSend = neverLeft && partway != true && notYours != true
        switch kind {
        // Stays until her reply to this message is found. Connected, it needs this message's own run.
        case .unconfirmed: return connected && runID == nil ? nil : .checkForReply
        case .refused, .signedOut, .policyNotConfirmed: return connected && canSend ? .send : .openSettings
        case .needsNewSession: return connected ? (canSend ? .send : nil) : .newSession
        case .busy, .notConnected, .unavailable: return connected ? (canSend ? .send : nil) : .reconnect
        }
    }
    func label(_ action: Action) -> String {
        switch action {
        case .reconnect: return "Reconnect \(name)"
        case .newSession: return "New session"
        case .checkForReply: return "Check for reply"
        case .openSettings: return "Open \(name)'s settings"
        case .send: return "Send to \(name)"
        }
    }
    func help(_ action: Action) -> String {
        switch action {
        case .reconnect: return "Reconnects \(name) in this room only. Nothing is sent."
        case .newSession: return "Starts \(name) fresh in this room. Nothing is sent."
        case .checkForReply: return "Looks for \(name)'s reply to this message, reconnecting first if needed. Nothing is sent again."
        case .openSettings: return "Opens \(name)'s page in Settings."
        case .send: return "Sends this message to \(name) only, once."
        }
    }
    /// The word beside the teammate's name.
    var stateLabel: String { kind == .unconfirmed ? "Delivery not confirmed" : partway == true ? "Needs attention" : "Not sent" }

    /// The reason on a finished event, marked when `input`, the message that failed, wasn't the user's own.
    static func fromEvent(_ event: [String: Any], input: Message?) -> Self? {
        guard let object = event["sendProblem"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object),
              var problem = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        if input?.author != ReplyScroll.userAuthor { problem.notYours = true }
        return problem
    }

    /// OpenClaw's own refusal, sorted by its fixed codes.
    static func kind(of failure: OpenClawRPCFailure) -> Kind {
        switch failure.code {
        case "SESSION_CHANGED": return .needsNewSession
        case "NOT_PAIRED", "PAIRING_REQUIRED", "UNAUTHORIZED", "AUTH_TOKEN_MISMATCH", "AUTH_TOKEN_MISSING", "AUTH_DEVICE_TOKEN_MISMATCH", "PROFILE_CHANGED", "PROFILE_BINDING_MISMATCH": return .signedOut
        case "UNAVAILABLE", "RATE_LIMITED": return .unavailable
        default: return .refused
        }
    }
}

extension Message {
    /// What a "recovery" event found about this reply. The store and the room router both use this.
    @MainActor mutating func recover(_ event: [String: Any]) {
        state = event["status"] as? String ?? "unconfirmed"
        if providerFailure?.removePartial == true { text = ""; return }
        if let found = event["text"] as? String, !found.isEmpty {
            let words = RoomReply.project(found)
            text = RoomReply.joined(text, words)
            if words != found { state = "unconfirmed" }
        }
        guard state == "completed" else {
            detail = "No confirmed reply found. Nothing was resent."
            sendProblem?.checked = true; sendProblem?.checkedAt = Date(); return
        }
        sendProblem = nil; detail = "Recovered the original reply."
        // The same quiet receipt as a pass that arrives in time, never a chat message saying PASS.
        if ConversationStore.isPass(text) { text = ConversationStore.passedText; detail = "Passed"; unread = nil }
    }
}

/// What a transport throws when a message didn't go. `closed`: the connection is down, so the room
/// marks the teammate disconnected at once.
struct TeammateSendFailure: LocalizedError {
    let problem: TeammateSendProblem
    let closed: Bool
    var errorDescription: String? { problem.summary }
}

/// How long Silkwire waits for an OpenClaw teammate, in seconds.
struct OpenClawPatience {
    var noticeAfter = 5.0
    /// The whole no-tools check on the connection as it is.
    var firstWait = 30.0
    /// One reconnect and a fresh check, together.
    var secondWait = 30.0
    /// How long the old connection is listened to for a late answer, only to record when it came.
    var lateWatch = 120.0
    /// How long OpenClaw may answer without a trace of a message it never confirmed.
    var confirmWithin = 30.0
    var pollEvery = 5.0
    var replyingReconnects: [Double] = [1, 2, 4, 8, 15, 30]
    var idleReconnects: [Double] = [1, 2, 4, 8, 15, 30, 60]
}

struct SendProblemNote: View {
    let problem: TeammateSendProblem
    let action: TeammateSendProblem.Action?
    var disabled = false
    var perform: (TeammateSendProblem.Action) -> Void = { _ in }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(problem.summary).font(.callout).foregroundStyle(SilkwireTheme.bodyInk).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("message.sendProblem")
            if let action {
                Button(problem.label(action)) { perform(action) }.buttonStyle(SoftAccentButtonStyle(small: true)).tint(SilkwireTheme.accent)
                    .disabled(disabled).help(problem.help(action)).accessibilityIdentifier("message.sendProblem.action")
            }
            DisclosureGroup("Details") { Text(problem.details).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
