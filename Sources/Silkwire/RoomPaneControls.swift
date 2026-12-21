import SwiftUI

/// One recipient chip, the same in every column: the teammate's name (filled when the
/// next message goes to them) and, while they work, their own Stop.
struct RoomRecipientChip: View {
    let agent: String
    let selected: Bool
    /// What this teammate is doing in this room (in chat, queued, replying).
    var status: RoomTeammateStatus = .inChat
    let working: Bool
    let stopping: Bool
    let stoppable: Bool
    let disabled: Bool
    /// Named in VoiceOver for a room beside the open one ("Send to Eve in <room>").
    var roomTitle: String? = nil
    /// focused-update-1: disconnected in this room (a red circle with !), or reconnecting.
    var disconnected = false
    var reconnecting = false
    /// "Reconnect <name>": this teammate only; nobody else and no reply in progress is touched.
    var reconnect: (() -> Void)? = nil
    let toggle: () -> Void
    let stop: () -> Void
    private var name: String { names[agent] ?? agent }
    private var suffix: String { roomTitle.map { " in " + $0 } ?? "" }
    /// Jason, Nov 12: no checkmarks and no "in chat" label. A filled chip means the next message
    /// goes to this teammate; an empty one means it doesn't. The end of the chip keeps one small
    /// slot for this teammate's own red Stop square (or a queued hourglass), so chips sit close
    /// together and never shift when a reply starts. Stop is its own button: stopping never
    /// changes who is selected, and deselecting never stops a reply already running.
    static let slot: CGFloat = 12
    @State private var offerReconnect = false
    var body: some View {
        HStack(spacing: 4) {
            Button(action: toggle) {
                HStack(spacing: 5) {
                    InitialCircle(name: name, size: 18)
                    Text(name).font(.system(size: 11)).lineLimit(1)
                }.fixedSize()
            }.buttonStyle(.plain)
                .accessibilityLabel("Send to \(name)" + suffix)
                .accessibilityValue(selected ? "selected, " + status.rawValue : "not selected, " + status.rawValue)
                .accessibilityAddTraits(selected ? .isSelected : []).disabled(disabled)
            ZStack {
                if working {
                    Button(action: stop) {
                        Image(systemName: stopping ? "hourglass" : "stop.fill").font(.system(size: 9, weight: .bold))
                            .frame(width: Self.slot, height: Self.slot).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(.red).disabled(!stoppable)
                    .help("Stop \(name) only. Anything waiting for \(name) is cancelled; the rest of the team keeps going.")
                    .accessibilityLabel("Stop \(name)" + suffix)
                } else if disconnected {
                    // The red square stays Stop only; a red circle with ! means disconnected here.
                    Button { offerReconnect = true } label: {
                        Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.white, .red)
                            .frame(width: Self.slot, height: Self.slot).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("\(name) is disconnected in this room. Click to reconnect \(name) only; everyone else keeps going.")
                    .accessibilityLabel("\(name) disconnected in " + (roomTitle ?? "this room")).accessibilityHint("Offers Reconnect \(name)")
                    .popover(isPresented: $offerReconnect, arrowEdge: .bottom) {
                        ReconnectOffer(name: name, reconnect: reconnect) { offerReconnect = false }
                    }
                } else if reconnecting {
                    ProgressView().controlSize(.mini).frame(width: Self.slot, height: Self.slot)
                        .help("Reconnecting \(name) only…").accessibilityLabel("Reconnecting \(name)")
                } else if status == .queued {
                    Image(systemName: "hourglass").font(.system(size: 9)).foregroundStyle(.secondary)
                        .help("\(name) is queued in this room.").accessibilityHidden(true)
                }
            }.frame(width: Self.slot, height: Self.slot)
        }
        .padding(.leading, 6).padding(.trailing, 6).padding(.vertical, 4)
        .background(selected ? SilkwireTheme.chipFill(name) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
    }
}

/// focused-update-1: what clicking a red ! circle offers. One teammate only.
struct ReconnectOffer: View {
    let name: String
    var reconnect: (() -> Void)?
    var close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(name) is disconnected in this room").font(.callout)
            Button("Reconnect \(name)") { close(); reconnect?() }.disabled(reconnect == nil)
                .help("Reconnects \(name) only. Everyone else, and any reply in progress, keeps going.")
        }.padding(12).frame(width: 240, alignment: .leading)
    }
}

/// The row at the bottom of every room's writing box: paperclip, emoji, the saved note,
/// context, Team, Pass and Send (or Stop). One view for every column; what differs per
/// room is only the state it is given and the room its buttons act on.
/// The one capacity notice, in full at normal size, directly above Pass and Send. It is laid
/// over the bottom of the writing space and the text is inset by its height, so it takes its
/// room from the text area only: chips, the controls row and the box never move or resize
/// when it appears or goes, at any column width, and no line of the draft is hidden.
struct RoomCapacityNotice: View {
    let waitsLine: String
    var side = false
    var body: some View {
        // The whole sentence, always: the notice takes the height its words need at this width.
        Label(waitsLine, systemImage: "hourglass").font(.system(size: 12)).foregroundStyle(SilkwireTheme.ink)
            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .fixedSize(horizontal: false, vertical: true)
            // Opaque, so draft text scrolling beneath never shows through the words.
            .background(.regularMaterial).background(Color(nsColor: .windowBackgroundColor))
            .overlay(alignment: .top) { Rectangle().fill(SilkwireTheme.line).frame(height: 1) }
            .help(waitsLine).accessibilityLabel(waitsLine).accessibilityIdentifier(side ? "room.pane.waits" : "room.send.waits")
    }
    /// Room left for the draft above the notice: one line of text with its margin.
    static let clearLine: CGFloat = 40
    /// The writing space's height while a notice of this height lies over its bottom: the
    /// saved height, or enough for the whole notice and one line of the draft when the
    /// saved height is smaller than that. With no notice (0), the saved height.
    static func fieldHeight(saved: CGFloat, notice: CGFloat) -> CGFloat { notice > 0 ? max(saved, notice + clearLine) : saved }
}
struct RoomControlsRow: View {
    let state: ConversationStore.RoomPaneState
    let hasInput: Bool
    /// Set for a room beside the open one: names the room in help and VoiceOver.
    var roomTitle: String? = nil
    /// Why Send waits while other rooms use every place: the one capacity notice, in full,
    /// beside Send.
    var waitsLine: String? = nil
    /// What this room says about its own session (RoomStatusNote): connecting, not connected,
    /// a refusal or an error. Replying has its own line at the bottom of the chat.
    var statusNote: String? = nil
    var longMessage = false
    var storageBlocked = false
    var sendReady: Bool
    @Binding var showTeam: Bool
    var teamPanel: () -> AnyView
    var attach: () -> Void
    var emoji: () -> Void
    var info: () -> Void
    var connect: (() -> Void)? = nil
    /// The Esc key for the open room (a room beside it gets Esc from its own writing space).
    var escape: (() -> Void)? = nil
    var stop: () -> Void
    var send: () -> Void
    var sendShortcut: KeyboardShortcut? = nil
    var longOffer: ConversationStore? = nil
    /// Takes Grok off this message's recipients (offered only when the images are over his limit).
    var leaveOutGrok: (() -> Void)? = nil
    /// Makes smaller copies for Grok and shows their size (offered when over his limit).
    var shrinkForGrok: (() -> Void)? = nil

    private var place: String { roomTitle ?? "this chat" }
    private func scoped(_ label: String) -> String { roomTitle.map { label + " in " + $0 } ?? label }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !state.stopArmed, let statusNote {
                Text(statusNote).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Say why Send is dark instead of leaving Jason to guess (Nov 19).
            if !sendReady, hasInput, waitsLine == nil, let reason = state.blocked {
                Text(reason).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .help(reason).accessibilityLabel("Send unavailable: " + reason).accessibilityIdentifier("room.send.blocked")
            }
            if let note = state.attachmentNote {
                Text(note).font(.caption).monospacedDigit().foregroundStyle(state.attachmentOverLimit ? Color.orange : Color.secondary).fixedSize(horizontal: false, vertical: true)
                    .help(state.attachmentOverLimit ? "Grok takes up to 6 images and 2 MB per message. Crop or remove an image, or leave Grok out of this one." : "Images attached to this message")
                    .accessibilityIdentifier("room.attachments.size")
                if state.grokCopiesOffer || (state.attachmentOverLimit && state.targets.contains("grok") && state.targets.count > 1) {
                    PillFlowLayout(spacing: 8) {
                        if state.grokCopiesOffer, let shrinkForGrok {
                            Button("Smaller copies for Grok", action: shrinkForGrok).buttonStyle(.borderless).font(.caption)
                                .help("Make smaller copies for Grok only and show their size before you send. Everyone else gets your originals.")
                                .accessibilityIdentifier("room.attachments.smallerForGrok")
                        }
                        if state.attachmentOverLimit, state.targets.contains("grok"), state.targets.count > 1, let leaveOutGrok {
                            Button("Leave Grok out", action: leaveOutGrok).buttonStyle(.borderless).font(.caption)
                                .help("Send this message to everyone else. Grok stays connected and in the room.")
                                .accessibilityIdentifier("room.attachments.leaveOutGrok")
                        }
                    }
                }
            }
            buttons
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(roomTitle == nil ? "room.controls" : "room.pane.controls")
    }

    private var buttons: some View {
        HStack(spacing: 12) {
            Button(action: attach) { Image(systemName: "paperclip") }.buttonStyle(.borderless)
                .help(roomTitle.map { "Attach images or UTF-8 text files to " + $0 } ?? "Attach images or UTF-8 text files")
                .accessibilityLabel(roomTitle.map { "Attach files to " + $0 } ?? "Attach files").accessibilityIdentifier(roomTitle == nil ? "room.attach" : "room.pane.attach")
                .disabled(state.archived || storageBlocked)
            Button(action: emoji) { Image(systemName: "face.smiling") }.buttonStyle(.borderless)
                .help(roomTitle.map { "Emoji & Symbols, typed into " + $0 } ?? "Emoji & Symbols")
                .accessibilityLabel(scoped("Emoji and Symbols")).accessibilityIdentifier(roomTitle == nil ? "room.emoji" : "room.pane.emoji")
                .disabled(roomTitle != nil && (state.archived || storageBlocked))
            if state.stopArmed { Text("Press Esc again to stop").font(.system(size: 10, weight: .semibold)).foregroundStyle(.red).lineLimit(1).fixedSize() }
            // Routine saves stay quiet (Jason, Nov 11); save failures still arrive through statusNote.
            if let connect, state.needsConnection {
                Button("Connect", action: connect).buttonStyle(.borderless).font(.caption).help("Connect this room's team. Nothing is resent.")
            }
            Button(action: info) { Image(systemName: "info.circle") }
                .buttonStyle(.borderless).help("History supplied to each agent · Project folders").accessibilityLabel(scoped("Room context and folder details"))
            Button { showTeam.toggle() } label: {
                ViewThatFits(in: .horizontal) {
                    Label("Team", systemImage: "slider.horizontal.3").font(.system(size: 11)).lineLimit(1).fixedSize()
                    Image(systemName: "slider.horizontal.3")
                }
            }.buttonStyle(.borderless).help("Team settings for this chat: model, effort and speed").accessibilityLabel("Team settings for " + place)
                .popover(isPresented: $showTeam, arrowEdge: .top) { teamPanel() }
            if longMessage { Text("Long message").font(.caption2).foregroundStyle(.orange).help("Too long to send directly. Send will offer to save it as a file.") }
            Spacer(minLength: 4)
            // Smart button: while the team works, an empty composer offers Stop in Send's place;
            // typing or attaching brings Send back, with a small separate Stop beside it.
            if state.busy && hasInput { Button(action: stop) { Image(systemName: "stop.circle") }.buttonStyle(.borderless).foregroundStyle(.red).disabled(state.stopping).help(roomTitle == nil ? "Stop the team" : "Stop this room's team").accessibilityLabel(roomTitle.map { "Stop " + $0 } ?? "Stop") }
            // Esc asks first. Only this key waits for a second press; clicking Stop is immediate.
            if state.busy, let escape { Button("", action: escape).keyboardShortcut(.escape, modifiers: []).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true) }
            if state.busy && !hasInput {
                Button(action: stop) { Text(state.stopping ? "Stopping…" : "Stop").font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize().foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 7).background(Color.red.opacity(state.stopping ? 0.45 : 0.8), in: RoundedRectangle(cornerRadius: 7)) }.buttonStyle(.plain).disabled(state.stopping)
                    .help(roomTitle == nil ? "Stop the whole team. Start typing to talk to them instead, or stop one teammate from their name above." : "Stop this room's team only. The other rooms keep going.")
                    .accessibilityLabel(roomTitle.map { "Stop " + $0 } ?? "Stop")
            } else {
                sendButton
            }
        }
    }

    @ViewBuilder private var sendButton: some View {
        let button = Button(action: send) { Text("Send").font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize().foregroundStyle(sendReady ? SilkwireTheme.sendInk : Color.secondary).padding(.horizontal, 16).padding(.vertical, 7).background(sendReady ? SilkwireTheme.sendFill : SilkwireTheme.wash(0.065), in: RoundedRectangle(cornerRadius: 7)) }
            .buttonStyle(.plain).disabled(!sendReady).keyboardShortcut(sendShortcut)
            .help(waitsLine ?? (state.busy ? "Send now. Teammates who are free get it right away; the rest as soon as they finish." : (roomTitle.map { "Send to " + $0 } ?? "Send")))
            .accessibilityLabel(roomTitle.map { "Send in " + $0 } ?? "Send")
        if let longOffer { button.modifier(LongMessageOffer(store: longOffer)) } else { button }
    }
}

/// Room wiring step 5: a room beside the open one, fully live (setting
/// "Allow multiple rooms to work simultaneously"). It draws the same row as the open room's writing
/// box; every control here is bound to `room`, the pane's own room ID, never to keyboard
/// focus or to the room open beside it.
struct RoomPaneControls: View {
    @ObservedObject var store: ConversationStore
    let room: UUID
    /// Commits this pane's typing into its own room before an action reads the draft.
    var flush: () -> Void = {}
    /// This room's panels (Team settings, context), kept with the room.
    var ui: RoomUI = RoomUI()
    /// A room with no session of its own (the setting is off): Send moves typing there first.
    var sendResting: (() -> Void)? = nil

    private var state: ConversationStore.RoomPaneState? { store.columnState(room) }
    private var conversation: Conversation? { store.savedConversation(room) }
    private var live: Bool { store.paneStates[room] != nil }
    private var hasInput: Bool {
        guard let conversation else { return false }
        return !conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !conversation.draftAttachments.isEmpty
    }

    var body: some View {
        if let state {
            let title = conversation?.title ?? "this chat"
            RoomControlsRow(state: state, hasInput: hasInput, roomTitle: title,
                            waitsLine: state.waits,
                            statusNote: live ? RoomStatusNote.note(status: state.status, busy: state.busy, connecting: state.connecting, needsConnection: state.needsConnection) : (state.busy ? nil : state.status),
                            storageBlocked: store.storageError != nil,
                            sendReady: state.canSubmit && hasInput,
                            showTeam: Binding(get: { ui.showTeamSettings }, set: { ui.showTeamSettings = $0 }),
                            teamPanel: { AnyView(TeamSettingsPanel(store: store, selected: Binding(get: { ui.teamSettingsAgent }, set: { ui.teamSettingsAgent = $0 }), room: room, close: { ui.showTeamSettings = false; ui.composerFocusRequest = UUID() })) },
                            attach: { let urls = ComposerFocus.chooseFiles(); if !urls.isEmpty { store.addAttachments(urls, to: room) } },
                            emoji: { ComposerFocus.showEmoji(for: room) },
                            info: { ui.showContext.toggle(); ui.showOptions = false },
                            connect: live ? { store.connect(in: room) } : nil,
                            stop: { store.stop(in: room) },
                            send: { flush(); if let sendResting, !live { sendResting() } else { store.send(in: room) } },
                            leaveOutGrok: { store.toggleRecipient("grok", in: room) },
                            shrinkForGrok: { store.prepareGrokCopies(in: room) })
        }
    }

    /// This room's recipient chips, from its own session.
    static func pills(store: ConversationStore, room: UUID) -> ForEach<[String], String, RoomRecipientChip> {
        let state = store.columnState(room)
        let live = store.paneStates[room] != nil
        let title = store.savedConversation(room)?.title ?? "this chat"
        return ForEach(state?.pills ?? [], id: \.self) { agent in
            RoomRecipientChip(agent: agent, selected: state?.targets.contains(agent) == true,
                              status: RoomTeammateStatus.of(agent, messages: store.savedConversation(room)?.messages ?? [], working: state?.working.contains(agent) == true),
                              working: state?.working.contains(agent) == true,
                              stopping: state?.stoppingAgents.contains(agent) == true, stoppable: state?.stoppable.contains(agent) == true,
                              disabled: state?.archived != false || !live, roomTitle: title,
                              disconnected: state?.disconnected.contains(agent) == true, reconnecting: state?.reconnecting.contains(agent) == true,
                              reconnect: { store.retryTeammate(agent, in: room) },
                              toggle: { store.toggleRecipient(agent, in: room) }, stop: { store.stopTeammate(agent, in: room) })
        }
    }
}

/// The one sign that a conversation is going (Jason, Nov 13): Ari turning, then a small avatar
/// for each teammate who is replying (Jason, Dec 19: avatars, never names, at every width).
/// When nobody is replying it is gone, and the column is silent.
/// It takes the width it is offered, never more: as many avatars as fit, then "+2" for the rest,
/// and at the very tightest Ari alone. Hover and VoiceOver always give the full names.
struct RoomReplyingLine: View {
    let busy: Bool
    /// The teammates whose replies are arriving now, as the transcript names them.
    let replying: [String]
    /// This room's Stop was pressed and its replies are being wound down.
    let stopping: Bool
    var reduceMotion: Bool
    /// "Claude is replying", "Claude and Codex are replying", or "Stopping…" after Stop.
    /// Nil when nobody is replying, whatever else the room's status text says: the line
    /// never repeats other status, so a silent column means nobody is replying.
    static func text(busy: Bool, replying who: [String], stopping: Bool) -> String? {
        guard busy else { return nil }
        if stopping { return "Stopping…" }
        switch who.count {
        case 0: return nil
        case 1: return who[0] + " is replying"
        case 2: return who[0] + " and " + who[1] + " are replying"
        default: return who.dropLast().joined(separator: ", ") + " and " + who[who.count - 1] + " are replying"
        }
    }
    /// Show active authors in this column's teammate order, before the pill fits its prefix.
    /// Keep any author no longer in the row at the end. A teammate still waiting for a turn (queued) is not replying yet,
    /// and Jason's own message on its way is never "Jason is replying" (Eve, Nov 14).
    static func replying(in messages: [Message], row: [String] = []) -> [String] {
        let active = messages.suffix(60).filter { ($0.state == "streaming" || $0.state == "sending") && $0.author != ReplyScroll.userAuthor && !ConversationStore.isPassContinuation($0) }.map(\.author)
        guard !active.isEmpty else { return [] }
        var bySeat: [String: String] = [:], order: [String] = []
        for author in active {
            let seat = TeammateAuthors.agent(for: author) ?? author
            if bySeat[seat] == nil { order.append(seat); bySeat[seat] = author }
        }
        return (row + order).compactMap { bySeat.removeValue(forKey: $0) }
    }
    /// What hover and VoiceOver say: every teammate's full current name, as the room shows it, even
    /// while a Stop is being wound down. Nil when the line is gone.
    static func spoken(busy: Bool, replying who: [String], stopping: Bool) -> String? {
        let people = who.map(TeammateAuthors.label)
        guard stopping, !people.isEmpty else { return text(busy: busy, replying: people, stopping: stopping) }
        guard busy else { return nil }
        return "Stopping " + (people.count == 1 ? people[0] : people.dropLast().joined(separator: ", ") + " and " + people[people.count - 1]) + "…"
    }
    /// The row under the chat is always this tall, so the buttons beside the pill stay where they
    /// are when a reply starts or ends.
    static let height: CGFloat = 28
    /// The pill itself: exactly as tall as Last read and Latest (SoftAccentButtonStyle).
    static let pill: CGFloat = 25
    /// The avatars stop just short of the pill's edge, and sit as close to each other.
    static let avatar: CGFloat = 20
    static let gap: CGFloat = (pill - avatar) / 2
    /// Ari is slightly bigger than the avatars. She sits just far enough in for her legs to clear the
    /// pill's round end. Turning, her longest legs reach past the pill's edge by their hair-thin tips,
    /// which the pill cuts off: she is never taller than it.
    static let spider: CGFloat = 22
    static let spiderCenter: CGFloat = 15.5, spiderWidth: CGFloat = 26.5
    private var line: String? { Self.spoken(busy: busy, replying: replying, stopping: stopping) }
    var body: some View {
        if let line {
            HStack(spacing: 0) {
                // One Ari for every width, so it keeps turning while the avatars beside it change.
                WorkingSpider(reduceMotion: reduceMotion, size: Self.spider)
                    .position(x: Self.spiderCenter, y: Self.pill / 2).frame(width: Self.spiderWidth)
                ViewThatFits(in: .horizontal) {
                    ForEach(Array(stride(from: replying.count, to: 0, by: -1)), id: \.self) { count in avatars(count) }
                    Color.clear.frame(width: 2 * Self.spiderCenter - Self.spiderWidth, height: 0)
                }
            }
            .frame(height: Self.pill).clipShape(Capsule())
            .background(SilkwireTheme.canvas.opacity(0.92), in: Capsule())
            .contentShape(Capsule()).help(line)
            .accessibilityElement(children: .ignore).accessibilityLabel(line).accessibilityIdentifier("room.column.replying")
        }
    }
    /// The first `count` teammates' avatars, the same ones as in the teammate row (a picture of
    /// their own included) with the mark drawn larger, then how many more there are.
    private func avatars(_ count: Int) -> some View {
        HStack(spacing: Self.gap) {
            ForEach(replying.prefix(count), id: \.self) { InitialCircle(name: $0, size: Self.avatar, snug: true) }
            if count < replying.count {
                Text("+\(replying.count - count)").font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(.secondary)
                    .padding(.leading, 1.5).padding(.trailing, 5.5)   // clear of the pill's round end
            }
        }.fixedSize().padding(.horizontal, Self.gap)
    }
}

/// The Questions button fades out; its room is given to the replying pill only once it has gone,
/// so a growing pill never shows through it. `fading` runs 1 to 0 with the button's own fade.
struct FadingButtonRoom: ViewModifier, Animatable {
    var fading: CGFloat
    let gone: Bool
    let width: CGFloat
    var animatableData: CGFloat { get { fading } set { fading = newValue } }
    func body(content: Content) -> some View { content.padding(.trailing, gone && fading > 0 ? width : 0) }
}

/// Offered when a message is too long to send directly.
struct LongMessageOffer: ViewModifier {
    @ObservedObject var store: ConversationStore
    func body(content: Content) -> some View {
        content.alert("This message is too long to send directly", isPresented: $store.longMessageOffer) {
            Button("Save & send as file") { store.saveLongMessageAndSend() }
            Button("Go back", role: .cancel) {}
        } message: {
            Text("Silkwire can save it as a file in this room and send your teammates a short note. The file stays on this Mac. Teammates in this room can read it, and what they read goes to their provider.")
        }
    }
}
