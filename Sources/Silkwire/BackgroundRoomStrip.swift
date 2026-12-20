import SwiftUI

/// Staging setting "Let one other room keep working": while a room left with replies in
/// flight keeps working, the room on screen shows which one, with that room's own Stop.
/// Stop here never touches the room on screen, and Stop on screen never touches this one.
struct BackgroundRoomStrip: View {
    let activity: ConversationStore.BackgroundRoomActivity
    let reduceMotion: Bool
    let open: () -> Void
    let stop: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            if activity.stopping { Image(systemName: "stop.circle").foregroundStyle(.secondary) }
            else if reduceMotion { Image(systemName: "ellipsis.circle").foregroundStyle(.secondary) }
            else { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 2) {
                Text("“\(activity.title)” is still working in the background")
                    .font(.callout).lineLimit(1).truncationMode(.middle)
                Text(activity.stopping ? "Stopping that room's replies…" : activity.status)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Button("Open", action: open).buttonStyle(.borderless)
                .help("Go to that conversation. Its replies keep arriving; nothing is restarted or resent.")
            Button(action: stop) { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(.bordered).controlSize(.small).disabled(activity.stopping)
                .help("Stop only that room's replies. This conversation keeps going.")
                .accessibilityLabel("Stop the replies in \(activity.title)")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(SilkwireTheme.wash(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SilkwireTheme.line))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("room.background.working")
    }
}
