import SwiftUI

/// focused-update-1, part 5: a message says which names it didn't reach and why, with a
/// one-click send to each one who can be reached from this room now. Nothing fails silently.
struct MissedHandoffsLine: View {
    let missed: [MissedHandoff]
    var ready: Set<String> = []
    var send: ((String) -> Void)? = nil

    static func summary(_ missed: [MissedHandoff]) -> String {
        "Didn't reach " + missed.filter { $0.sent != true }.map { "\($0.name) (\($0.reason))" }.joined(separator: " · ")
    }
    var body: some View {
        let open = missed.filter { $0.sent != true }
        VStack(alignment: .leading, spacing: 3) {
            Label(Self.summary(missed), systemImage: "exclamationmark.bubble")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled).accessibilityIdentifier("message.missedHandoffs")
            if let send {
                PillFlowLayout(spacing: 8) {
                    ForEach(open.filter(\.sendable), id: \.seat) { item in
                        Button("Send to \(item.name)") { send(item.seat) }
                            .buttonStyle(.link).font(.caption).disabled(!ready.contains(item.seat))
                            .help(ready.contains(item.seat) ? "Send this on to \(item.name) only, in this room." : "Available once \(item.name) is connected in this room and the room is quiet.")
                    }
                }
            }
        }
    }
}
