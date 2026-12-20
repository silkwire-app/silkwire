import AppKit
import QuartzCore
import SwiftUI

enum SidebarRoomConnection: String {
    case connected, connecting, disconnected, needsStop, off, unchecked

    var label: String {
        switch self {
        case .connected: return "Connected"
        case .connecting: return "Connecting"
        case .disconnected: return "Disconnected"
        case .needsStop: return "Previous reply unconfirmed"
        case .off: return "Off"
        case .unchecked: return "Not checked"
        }
    }
}

struct SidebarRoomStatus: Equatable {
    enum Light: Equatable { case ready, waiting, stalled, problem, inactive, unread, working }

    var light: Light
    var detail: String? = nil
    var question: UUID? = nil
    var unread = false
    /// Replies in the room still marked unread (their U marks): the row's count badge.
    var unreadCount = 0

    /// A room nobody can reach, or with a reply that wasn't confirmed: its mark in red.
    static let problemInk = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(srgbRed: 1.0, green: 0.56, blue: 0.53, alpha: 1) : NSColor(srgbRed: 0.68, green: 0.14, blue: 0.11, alpha: 1)
    })

    var accessibilityStatus: String {
        if let detail, light == .waiting || light == .stalled || light == .problem { return detail }
        let availability = light == .unread ? "Unread reply" : light == .working ? "Working" : light == .ready ? "Ready" : "Inactive or not checked yet"
        return [availability, detail].compactMap { $0 }.joined(separator: ", ")
    }
    /// Sidebar build: what a one-line row says aloud and in its tooltip, now that the badges
    /// carry what the second line did: the status once, then how many replies are unread.
    var rowSpoken: String {
        var parts: [String] = []
        for part in accessibilityStatus.components(separatedBy: ", ") where !parts.contains(part) { parts.append(part) }
        if unreadCount > 0 { parts.removeAll { $0 == "Unread reply" }; parts.append(unreadCount == 1 ? "1 unread reply" : "\(unreadCount) unread replies") }
        return parts.joined(separator: ", ")
    }
}

/// Read-only projection of the room's own connection, progress, and saved transcript.
struct SidebarRoomActivity {
    static let stallAfter: TimeInterval = 5 * 60

    let steady: SidebarRoomStatus
    var stalledAgent: String? = nil
    var lastProgress: Date? = nil

    var firstStall: Date? { lastProgress?.addingTimeInterval(Self.stallAfter) }

    func status(at now: Date) -> SidebarRoomStatus {
        guard let stalledAgent, let lastProgress, now.timeIntervalSince(lastProgress) >= Self.stallAfter else { return steady }
        return SidebarRoomStatus(light: .stalled, detail: "\(stalledAgent) stuck \(Int(now.timeIntervalSince(lastProgress) / 60)) min", unread: steady.unread, unreadCount: steady.unreadCount)
    }
}

extension ConversationStore {
    func sidebarRoomConnection(_ agent: String, in room: UUID) -> SidebarRoomConnection {
        switch roomSeat(agent, in: room)?.state {
        case "connected": return .connected
        case "connecting": return .connecting
        case "needsStop": return .needsStop
        case "unknown": return .unchecked
        default: return sidebarConnectionFailures[room]?[agent] ?? .unchecked
        }
    }

    private func sidebarRoster(_ room: Conversation) -> [String] {
        RoomRecipients.roomParticipants(room, participants: participants(in: room, project: room.projectID.flatMap(savedProject)))
    }

    func sidebarConnectionDetails(_ agent: String, project: UUID) -> [String] {
        conversations.compactMap { entry in
            let room = entry.id == conversation.id ? conversation : entry
            guard room.projectID == project, !room.archived, !isBootstrapRoom(room) else { return nil }
            let connection: SidebarRoomConnection
            if sidebarRoster(room).contains(agent) { connection = sidebarRoomConnection(agent, in: room.id) }
            else if room.removedRoomMembers?.contains(agent) == true { connection = .off }
            else { return nil }
            return connection.label + " in " + room.title
        }
    }

    func sidebarAccountAction(_ agent: String) -> String? {
        switch accountMarker(agent) {
        case .needsSignIn: return "Sign in again"
        case .notSetUp, .notInstalled: return "Not set up"
        case .finishSetup: return "Finish setup"
        default: return nil
        }
    }

    func sidebarRoomActivity(_ entry: Conversation) -> SidebarRoomActivity {
        let room = entry.id == conversation.id ? conversation : entry
        func steady(_ light: SidebarRoomStatus.Light, _ detail: String? = nil, question: UUID? = nil) -> SidebarRoomActivity {
            let count = ReadMarks.unreadCount(room.messages)
            return SidebarRoomActivity(steady: SidebarRoomStatus(light: light, detail: detail, question: question, unread: room.unread || count > 0, unreadCount: count))
        }

        if storageError != nil, sidebarSaveFailureRoom == room.id { return steady(.problem, "Couldn't save") }
        guard !room.archived else { return steady(.inactive) }
        if let approval = computer?.pending.first(where: { UUID(uuidString: $0.conversationID) == room.id }) {
            return steady(.waiting, "Waiting on you: " + (names[approval.agent] ?? approval.agent))
        }
        let roster = sidebarRoster(room)
        let agentNames = names
        // focused-update-1: whole-room status only. One teammate's own connection shows on
        // their chip and in Participants; the row turns red only when nobody here can be reached.
        let connections = roster.map { sidebarRoomConnection($0, in: room.id) }
        if !roster.isEmpty, connections.contains(.disconnected), !connections.contains(.connected), !connections.contains(.connecting) {
            return steady(.problem, "Nobody connected here")
        }
        if connections.contains(.needsStop) { return steady(.problem, "A reply is unconfirmed") }
        if roster.contains(where: { roomSeat($0, in: room.id)?.active == true }) {
            var activity = steady(.working, "Teammate is writing")
            for agent in roster {
                guard let seat = roomSeat(agent, in: room.id), seat.active, let progress = seat.lastEventAt ?? seat.startedAt,
                      activity.lastProgress.map({ progress < $0 }) ?? true else { continue }
                activity.lastProgress = progress; activity.stalledAgent = agentNames[agent] ?? agent
            }
            return activity
        }
        if let question = room.messages.first(where: { $0.ask?.isOpen == true }) { return steady(.waiting, "Waiting on you: " + question.author, question: question.id) }
        if room.unread || ReadMarks.unreadCount(room.messages) > 0 { return steady(.unread, "Unread reply") }
        if let last = room.messages.last, last.providerFailure == nil, let attention = Self.attentionWords(last) { return steady(.inactive, attention) }
        if let question = room.messages.first(where: { $0.ask?.isOpen == true }) {
            return steady(.waiting, "Waiting on you: " + question.author, question: question.id)
        }

        let connected = roster.filter { sidebarRoomConnection($0, in: room.id) == .connected }
        let ready = !connected.isEmpty
        let hasDraft = !room.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !room.draftAttachments.isEmpty
        let detail = hasDraft ? "Draft" : room.unread ? "Replies ready" : nil
        var activity = steady(ready ? .ready : .inactive, detail)
        for agent in connected {
            guard let seat = roomSeat(agent, in: room.id), seat.active,
                  let progress = seat.lastEventAt ?? seat.startedAt,
                  activity.lastProgress.map({ progress < $0 }) ?? true else { continue }
            activity.lastProgress = progress
            activity.stalledAgent = agentNames[agent] ?? agent
        }
        return activity
    }
}

private let roomLightDiameter: CGFloat = 11

struct SidebarRoomLight: View {
    let status: SidebarRoomStatus
    let reduceMotion: Bool
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if (status.light == .waiting || status.light == .working) && !reduceMotion && !systemReduceMotion {
                SidebarRoomPulse(color: color)
                    .frame(width: roomLightDiameter, height: roomLightDiameter)
                    .allowsHitTesting(false)
            } else {
                light
            }
        }.overlay(alignment: .bottomTrailing) {
            if status.unread && status.light != .unread {
                Circle().fill(SilkwireTheme.accent).frame(width: 4, height: 4).offset(x: 3, y: 3)
            }
        }.accessibilityHidden(true)
    }

    private var light: some View {
        Circle().fill(status.light == .inactive ? Color.clear : color)
            .overlay {
                if status.light == .inactive { Circle().strokeBorder(color, lineWidth: 1.5) }
            }
            .frame(width: roomLightDiameter, height: roomLightDiameter)
            .overlay {
                if status.light == .problem {
                    Text("!").font(.system(size: 8, weight: .black)).foregroundStyle(.white)
                }
            }
    }

    private var color: Color {
        let dark = colorScheme == .dark
        switch status.light {
        case .unread: return SilkwireTheme.accent
        case .working: return dark ? Color(red: 0.95, green: 0.69, blue: 0.31) : Color(red: 0.66, green: 0.36, blue: 0.04)
        case .ready, .waiting: return dark ? Color(red: 0.35, green: 0.80, blue: 0.55) : Color(red: 0.08, green: 0.47, blue: 0.25)
        case .stalled: return dark ? Color(red: 0.95, green: 0.69, blue: 0.31) : Color(red: 0.66, green: 0.36, blue: 0.04)
        case .problem: return Color(red: 0.78, green: 0.16, blue: 0.24)
        case .inactive: return dark ? Color(white: 0.56) : Color(white: 0.46)
        }
    }
}

/// Core Animation fades this one layer without scheduling SwiftUI updates for each frame.
private struct SidebarRoomPulse: NSViewRepresentable {
    let color: Color

    func makeNSView(context: Context) -> PulseView {
        PulseView(color: NSColor(color).cgColor)
    }

    func updateNSView(_ view: PulseView, context: Context) {
        view.setColor(NSColor(color).cgColor)
    }

    final class PulseView: NSView {
        private let dot = CALayer()

        init(color: CGColor) {
            super.init(frame: .zero)
            wantsLayer = true
            dot.frame.size = CGSize(width: roomLightDiameter, height: roomLightDiameter)
            dot.cornerRadius = roomLightDiameter / 2
            dot.backgroundColor = color
            layer?.addSublayer(dot)

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 1
            fade.autoreverses = true
            fade.repeatCount = .infinity
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.add(fade, forKey: "sidebar-room-light-opacity")
        }

        required init?(coder: NSCoder) { return nil }

        func setColor(_ color: CGColor) {
            guard dot.backgroundColor != color else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.backgroundColor = color
            CATransaction.commit()
        }
    }
}

extension View {
    /// The pointing hand over a sidebar row. macOS 15 and later: SwiftUI's own link pointer, which
    /// AppKit keeps up to date with the row (the hover push/pop alone left an arrow on screen, Dec 9
    /// and Dec 14 real-pointer checks). macOS 14 keeps the push/pop.
    @ViewBuilder func sidebarLinkPointer() -> some View {
        if #available(macOS 15.0, *) { pointerStyle(.link) } else { linkCursor() }
    }
}

/// Every text size in the sidebar, in one place, so its layout can be checked at larger text (a
/// text-size setting is coming). The app always draws the size written at each call.
enum SidebarText {
    #if SILKWIRE_TEST_HARNESS
    /// Tests only: points added to every sidebar text.
    nonisolated(unsafe) static var extra: CGFloat = 0
    #else
    static let extra: CGFloat = 0
    #endif
}
extension Font {
    static func sidebar(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: size + SidebarText.extra, weight: weight, design: design)
    }
}

/// A teammate's name with their status in words ("Not set up"). The name wins: when both don't
/// fit, the words become a small symbol (the row's hover and VoiceOver still say them), and the
/// name shortens only when there isn't room for the symbol either.
struct SidebarNameAndStatus: View {
    let name: String
    let weight: Font.Weight
    let statuses: [String]

    var body: some View {
        // The first line that fits whole, else the last one, whose name then shortens.
        ViewThatFits(in: .horizontal) {
            if !statuses.isEmpty { line(symbols: false) }
            line(symbols: true)
        }
    }
    private func line(symbols: Bool) -> some View {
        HStack(spacing: symbols ? 4 : 8) {
            Text(name).lineLimit(1).truncationMode(.tail).font(.sidebar(12, weight: weight)).foregroundStyle(SilkwireTheme.identity(name))
            ForEach(statuses, id: \.self) { words in
                if symbols {
                    Image(systemName: Self.symbol(words)).font(.sidebar(10)).foregroundStyle(.secondary).fixedSize()
                        .help(words).accessibilityLabel(words)
                } else {
                    Text(words).lineLimit(1).font(.sidebar(10)).foregroundStyle(.secondary).fixedSize()
                }
            }
        }
    }
    static func symbol(_ words: String) -> String {
        switch words {
        case "Not set up": return "circle.dashed"
        case "Finish setup": return "circle.lefthalf.filled"
        case "Sign in again": return "key"
        case "Archived": return "archivebox"
        default: return "info.circle"
        }
    }
}

/// Beta 14 sidebar (Eve's Dec 7 mockup): one layout before and after a Project exists. The
/// numbers every row shares, so avatars, room titles and the ••• column line up.
enum SidebarLayout {
    /// The sidebar's width: where it opens the first time, and how far it can be dragged. macOS
    /// keeps the width a person leaves it at and uses that from then on.
    static let minimumWidth: CGFloat = 236
    static let openingWidth: CGFloat = 290
    static let maximumWidth: CGFloat = 420
    /// "+ New room" ends this far from the card's edge, in line with the ••• pills below it.
    static let newRoomTrailing: CGFloat = 10
    /// The right-hand column every ••• sits in. Selection and hover stop before it.
    static let menuColumn: CGFloat = 34
    /// Where an agent's avatar and a room's title start inside a card.
    static let rowLead: CGFloat = SidebarSectionTitle.inset + 16
    /// Jason (after the mockup): Agents & Rooms and Collaboration Rooms each keep a minimum
    /// height, even empty, and each grows with its own rows. The sidebar scrolls only once the
    /// rows no longer fit the window.
    static let agentsMinHeight: CGFloat = 148
    static let roomsMinHeight: CGFloat = 148
    /// Sidebar build: every row is one line, always this tall, whatever its state.
    static let agentRowHeight: CGFloat = 34
    static let roomRowHeight: CGFloat = 30
    static let nestedRowHeight: CGFloat = 28
    /// How far a row's selection and hover sit inside the card's border.
    static let highlightInset: CGFloat = 6
    /// More sessions than this under one teammate fold away behind their row's chevron.
    static let nestLimit = 3
}

/// Sidebar build: what a nested session's row says. Its own name ("Codex 2"); a session still
/// carrying one of Silkwire's own titles ("Codex · one on one") is numbered in creation order.
/// Never a date or a draft line.
enum SidebarSessionLabel {
    static let generatedTitles: Set<String> = ["Team conversation", "Get started", "Group chat", "New room"]

    static func isGenerated(_ title: String, name: String) -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || title == name || title.hasSuffix(" · one on one") || generatedTitles.contains(title)
    }
    /// `position`: 1 for the teammate's first session, 2 for the next…
    static func label(_ room: Conversation, name: String, position: Int) -> String {
        let shown = (room.archived ? "Archived · " : "")
        return shown + (isGenerated(room.title, name: name) ? "\(name) \(position)" : room.title)
    }
}

/// Sidebar build: a row's state as small badges on its own line, so a row never grows a second
/// line or changes height. Writing and unread replies; a question waiting on you, a stuck reply
/// and a room nobody can reach get their own small mark.
struct SidebarRowBadges: View {
    let status: SidebarRoomStatus?
    @Environment(\.colorScheme) private var colorScheme

    /// Whether there is any badge to draw. With none, the name gets the space.
    static func any(_ status: SidebarRoomStatus?) -> Bool {
        guard let status else { return false }
        return status.unreadCount > 0 || [.working, .stalled, .waiting, .problem, .unread].contains(status.light)
    }
    var body: some View {
        HStack(spacing: 4) {
            if let status {
                switch status.light {
                case .working: mark("pencil", tint: amber, label: "Writing")
                case .stalled: mark("clock", tint: amber, label: status.detail ?? "Stuck")
                case .waiting: mark("questionmark", tint: SilkwireTheme.questionViolet, label: status.detail ?? "Waiting on you")
                case .problem: mark("exclamationmark", tint: SidebarRoomStatus.problemInk, label: status.detail ?? "Needs attention")
                default: EmptyView()
                }
                if status.unreadCount > 0 || status.light == .unread {
                    Text(status.unreadCount > 0 ? "\(status.unreadCount)" : "1").font(.sidebar(10, weight: .bold)).monospacedDigit()
                        .foregroundStyle(.white).padding(.horizontal, 5).frame(minWidth: 16, minHeight: 16)
                        .background(SilkwireTheme.accent, in: Capsule())
                        .help(status.unreadCount > 1 ? "\(status.unreadCount) unread replies" : "Unread reply")
                        .accessibilityLabel(status.unreadCount > 1 ? "\(status.unreadCount) unread" : "unread")
                }
            }
        }.fixedSize()
    }
    private var amber: Color { colorScheme == .dark ? Color(red: 0.95, green: 0.69, blue: 0.31) : Color(red: 0.66, green: 0.36, blue: 0.04) }
    private func mark(_ symbol: String, tint: Color, label: String) -> some View {
        Image(systemName: symbol).font(.system(size: 8.5, weight: .heavy)).foregroundStyle(tint)
            .frame(width: 16, height: 16).background(tint.opacity(0.18), in: Circle())
            .help(label).accessibilityLabel(label)
    }
}

/// Sidebar build: the selection and hover look of one row. Inset from the card's border by
/// `SidebarLayout.highlightInset`, and wide enough to hold the row's ••• inside it.
struct SidebarRowHighlight: ViewModifier {
    let selected: Bool
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? SilkwireTheme.selectedRow : Color.primary.opacity(hovered ? 0.06 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? SilkwireTheme.selectedEdge : Color.clear, lineWidth: 1).allowsHitTesting(false))
            .onHover { hovered = $0 }
            .padding(.horizontal, SidebarLayout.highlightInset)
    }
}
extension View {
    func sidebarRowHighlight(selected: Bool) -> some View { modifier(SidebarRowHighlight(selected: selected)) }
}

/// The press and keyboard-focus look of a row's main click target, with the pointing hand. The
/// row's highlight (`SidebarRowHighlight`) carries hover and selection.
struct SidebarRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Surface(configuration: configuration) }
    private struct Surface: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .opacity(configuration.isPressed ? 0.72 : 1)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? Color.accentColor : .clear, lineWidth: 2).allowsHitTesting(false))
                .contentShape(Rectangle())
                .sidebarLinkPointer()
        }
    }
}

struct SidebarParticipantRow<Actions: View>: View {
    /// The seat ID: its avatar (own picture, else company mark) is the same one chat draws.
    let agent: String
    let name: String
    let accountAction: String?
    let connections: [String]
    /// focused-update-1: disconnected in the room being written in (a red circle with !).
    var disconnectedHere = false
    var reconnect: (() -> Void)? = nil
    var roomID: UUID? = nil
    var roomTitle: String? = nil
    var selected = false
    /// Beta 16: a click on the name opens the teammate's first session (made on the first click,
    /// reopened after that). A row without a room of its own still has this.
    var openRoom: (() -> Void)? = nil
    /// What a click on the name will do, from the same offer the click uses (Beta 16 fix 1).
    var openHelp: String? = nil
    /// The first session's own status (writing, unread, waiting on an answer), as badges.
    var status: SidebarRoomStatus? = nil
    var archived = false
    var dimmed = false
    var agentTest = false
    /// The room's own commands (Rename, Archive, Export, Delete) for a session row: on the row's
    /// right-click, never in the teammate's ••• (Beta 16). Nil for a teammate with no room here.
    var roomActions: (() -> AnyView)? = nil
    /// Sidebar build: "New chat with <name>" at the top of the •••. Nil hides it.
    var newChat: (() -> Void)? = nil
    /// Opens the ••• with "New chat with <name>" highlighted (the one-teammate choice). Each new
    /// value opens it once.
    var menuRequest = 0
    var newChatHighlighted = false
    var menuClosed: (() -> Void)? = nil
    /// More sessions than fit (`SidebarLayout.nestLimit`): how many, whether they show, and the toggle.
    var nest: (count: Int, open: Bool, toggle: () -> Void)? = nil
    /// The teammate's ••• holds person actions only: Teammate settings… and connection controls.
    @ViewBuilder let actions: (@escaping () -> Void) -> Actions
    @State private var menuOpen = false
    @State private var offerReconnect = false

    var body: some View {
        HStack(spacing: 0) {
            if let nest {
                Button(action: nest.toggle) {
                    Image(systemName: nest.open ? "chevron.down" : "chevron.right").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 16, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain).sidebarLinkPointer()
                .padding(.leading, SidebarLayout.rowLead - SidebarLayout.highlightInset - 20).padding(.trailing, 4)
                .help(nest.open ? "Hide \(name)'s other \(nest.count) chats" : "Show \(name)'s other \(nest.count) chats")
                .accessibilityLabel(nest.open ? "Hide \(name)'s other \(nest.count) chats" : "Show \(name)'s other \(nest.count) chats")
                .accessibilityIdentifier("sidebar.nestToggle." + agent)
            }
            if let openRoom {
                // The name is one click target and the ••• beside it is another: opening the menu
                // never opens or switches a room (Beta 16).
                Button(action: openRoom) { label }
                .buttonStyle(SidebarRowButtonStyle()).opacity(dimmed ? 0.55 : 1)
                .accessibilityLabel([name, archived ? "Archived" : nil, accountAction, disconnectedHere ? "disconnected in this chat" : nil, selected ? "selected" : nil, status?.rowSpoken].compactMap { $0 }.joined(separator: ", "))
                .help(hover(roomID == nil ? (openHelp ?? "Chat with \(name) one on one")
                      : [roomTitle.flatMap { SidebarSessionLabel.isGenerated($0, name: name) ? nil : $0 } ?? name, status?.rowSpoken].compactMap { $0 }.joined(separator: "\n")))
                .accessibilityIdentifier(roomID.map { "sidebar.room." + $0.uuidString } ?? "sidebar.teammate." + agent)
                .contextMenu { rowMenu }
                // Its own click target beside the row, so the row's click still just opens the chat.
                if disconnectedHere { disconnectedMark.padding(.leading, 4) }
            } else {
                label.contextMenu { rowMenu }
                if disconnectedHere { disconnectedMark.padding(.leading, 4) }
            }
            Button { menuOpen.toggle() } label: { SidebarMenuGlyph() }
            .buttonStyle(.plain)
            .sidebarMenuPill()
            // The mouse's own target over the pill. SwiftUI routed a click here to nothing on the
            // open room's highlighted row, so its menu never opened (base too); AppKit hands this
            // view the click directly, on every row. The button stays for keyboard and VoiceOver.
            .overlay(SidebarMenuClickArea(help: "\(name): teammate options") { menuOpen.toggle() })
            .frame(width: SidebarLayout.menuColumn)
            .help("\(name): teammate options")
            .accessibilityLabel("Options for \(name)")
            .accessibilityIdentifier("sidebar.agentMenu." + (roomID?.uuidString ?? agent))
            .popover(isPresented: $menuOpen, arrowEdge: .trailing) { connectionMenu }
            // A session whose teammate is disconnected: reconnect from the row's own popover.
            .popover(isPresented: $offerReconnect, arrowEdge: .trailing) {
                ReconnectOffer(name: name, reconnect: reconnect) { offerReconnect = false }
            }
        }
        .frame(height: SidebarLayout.agentRowHeight)
        .background { if agentTest, let roomID { AgentTestRowProbe(room: roomID, highlighted: selected) } }
        .sidebarRowHighlight(selected: selected)
        .onChange(of: menuRequest) { _, request in if request > 0 { menuOpen = true } }
        .onChange(of: menuOpen) { _, open in if !open { menuClosed?() } }
    }

    /// One line, always: avatar, name, an account note when there is one, then badges.
    private var label: some View {
        HStack(spacing: 8) {
            TeammateLogoAvatar(agent: agent, name: name, size: 24)
            SidebarNameAndStatus(name: name, weight: selected ? .semibold : .medium, statuses: statusWords)
                .frame(maxWidth: .infinity, alignment: .leading)
            if SidebarRowBadges.any(badgeStatus) { SidebarRowBadges(status: badgeStatus) }
        }
        // A badge keeps its distance from the •••; words can come a little closer, so "Your teammate"
        // and "Not set up" both fit at the width the sidebar opens at.
        .padding(.leading, nest == nil ? SidebarLayout.rowLead - SidebarLayout.highlightInset : 0).padding(.trailing, SidebarRowBadges.any(badgeStatus) ? 6 : 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// What the row says beside the name, in words when they fit.
    private var statusWords: [String] { [archived ? "Archived" : nil, accountAction].compactMap { $0 } }
    /// The status first, so hovering its symbol says the words: a button's own hover text covers
    /// any inside it.
    private func hover(_ line: String) -> String { (statusWords + [line]).joined(separator: "\n") }

    /// The badges, less the "!" when the red disconnected mark beside them already says it (and
    /// offers the reconnect): one mark for one problem.
    private var badgeStatus: SidebarRoomStatus? {
        guard disconnectedHere, var shown = status, shown.light == .problem else { return status }
        shown.light = .ready
        return shown
    }

    /// Right-click: a session's own room commands; a teammate with no room here, the person's.
    @ViewBuilder private var rowMenu: some View {
        if let roomActions { roomActions() } else { actions({}) }
    }

    /// Red "!" when the teammate is disconnected in this chat or the room being written in.
    @ViewBuilder private var disconnectedMark: some View {
        Button { offerReconnect = true } label: {
            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.white, .red)
        }
        .buttonStyle(.plain)
        .help("\(name) is disconnected in this room. Click to reconnect \(name) only.")
        .accessibilityLabel("\(name) disconnected in this room")
    }

    private var connectionMenu: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let newChat {
                Button { menuOpen = false; newChat() } label: {
                    Label("New chat with \(name)", systemImage: "plus.bubble").frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(newChatHighlighted ? SilkwireTheme.accent.opacity(0.22) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(newChatHighlighted ? SilkwireTheme.accent : Color.clear, lineWidth: 1.5))
                        .contentShape(Rectangle())
                }.buttonStyle(.borderless)
                .accessibilityIdentifier("sidebar.newChat." + agent)
                .accessibilityAddTraits(newChatHighlighted ? .isSelected : [])
                .padding(.horizontal, -8)
                Divider()
            }
            Text("Room connections").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if connections.isEmpty {
                Text("No active rooms").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(connections.indices, id: \.self) { Text(connections[$0]) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 180).fixedSize(horizontal: false, vertical: true)
            }
            actions { menuOpen = false }.buttonStyle(.borderless)
        }
        .font(.callout)
        .padding(14)
        .frame(width: 251, alignment: .leading)
        .accessibilityIdentifier("sidebar.participant.connections")
    }
}

/// Sidebar build: a second (third…) session with a teammate, nested under their row with a └
/// bracket and named by its room name. One line, the same height always; its own ••• holds the
/// room's commands.
struct SidebarNestedSessionRow: View {
    let roomID: UUID
    let label: String
    let selected: Bool
    var status: SidebarRoomStatus? = nil
    var dimmed = false
    var agentTest = false
    let open: () -> Void
    let roomActions: () -> AnyView

    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 6) {
                    Text("└").font(.sidebar(12, weight: .regular, design: .monospaced)).foregroundStyle(.tertiary).accessibilityHidden(true)
                    Text(label).lineLimit(1).truncationMode(.tail).font(.sidebar(12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? SilkwireTheme.ink : SilkwireTheme.ink.opacity(0.8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if SidebarRowBadges.any(status) { SidebarRowBadges(status: status) }
                }
                // The bracket hangs under the teammate's avatar.
                .padding(.leading, SidebarLayout.rowLead - SidebarLayout.highlightInset + 6).padding(.trailing, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(SidebarRowButtonStyle()).opacity(dimmed ? 0.55 : 1)
            .contextMenu { roomActions() }
            .accessibilityLabel([label, selected ? "selected" : nil, status?.rowSpoken].compactMap { $0 }.joined(separator: ", "))
            .help([label, status?.rowSpoken].compactMap { $0 }.joined(separator: "\n"))
            .accessibilityIdentifier("sidebar.room." + roomID.uuidString)
            Menu { roomActions() } label: { SidebarMenuGlyph() }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .sidebarMenuPill()
                .frame(width: SidebarLayout.menuColumn)
                .help("Chat options").accessibilityLabel("Options for \(label)")
                .accessibilityIdentifier("sidebar.roomMenu." + roomID.uuidString)
        }
        .frame(height: SidebarLayout.nestedRowHeight)
        .background { if agentTest { AgentTestRowProbe(room: roomID, highlighted: selected) } }
        .sidebarRowHighlight(selected: selected)
    }
}

/// "Agents" and "Rooms" in an open Project: real section titles, readable in both themes
/// (Polish 1). They used to be 9 pt tracked capitals in the faintest ink.
struct SidebarSectionTitle: View {
    let title: String
    /// Where section titles, agent avatars and room titles all start inside a Project card.
    static let inset: CGFloat = 30
    var body: some View {
        Text(title).font(.sidebar(12.5, weight: .bold)).foregroundStyle(SilkwireTheme.sectionTitle)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The ••• on a Project, a room and a teammate: the dots alone. `sidebarMenuPill()` draws the one
/// rounded pill behind every ••• (Beta 16): a Menu's borderless style drops a background drawn
/// inside its label, so the pill sits outside, the same for a Menu and for a Button.
struct SidebarMenuGlyph: View {
    var body: some View {
        Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold))
            .foregroundStyle(SilkwireTheme.inkSoft)
    }
}

/// The ••• pill (Polish 1's filled rounded square that brightens under the pointer), for every •••.
struct SidebarMenuPill: ViewModifier {
    static let size = CGSize(width: 26, height: 22)
    static let cornerRadius: CGFloat = 6
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .frame(width: Self.size.width, height: Self.size.height)
            .background(SilkwireTheme.wash(hovered ? 0.14 : 0.07), in: RoundedRectangle(cornerRadius: Self.cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: Self.cornerRadius).strokeBorder(SilkwireTheme.line, lineWidth: hovered ? 1 : 0).allowsHitTesting(false))
            .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius))
            .onHover { hovered = $0 }
    }
}

extension View {
    func sidebarMenuPill() -> some View { modifier(SidebarMenuPill()) }
}

/// A •••'s click target as an AppKit view (Beta 16), like the drawers' resize grip: a press and
/// release inside it runs `action`, wherever the row sits and however it's highlighted. Only the
/// mouse comes here; the SwiftUI button underneath keeps keyboard and VoiceOver.
struct SidebarMenuClickArea: NSViewRepresentable {
    var help: String
    var action: () -> Void
    func makeNSView(context: Context) -> ClickView { let view = ClickView(); view.toolTip = help; return view }
    func updateNSView(_ view: ClickView, context: Context) { view.action = action; view.toolTip = help }
    final class ClickView: NSView {
        var action: (() -> Void)?
        private var pressed = false
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        /// Only a left press is ours (its release follows it here). Hover, the pointer and
        /// right-click see through to SwiftUI, so the pill still brightens under the pointer.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard NSApp.currentEvent?.type == .leftMouseDown else { return nil }
            return super.hitTest(point)
        }
        override func mouseDown(with event: NSEvent) { pressed = true }
        override func mouseUp(with event: NSEvent) {
            defer { pressed = false }
            guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            action?()
        }
    }
}

/// Sidebar build: a Project header's name. One Silkwire made and nobody has named (a fresh
/// library's automatic Project, or setup's folder-free "Chats") reads "My Project" until it is
/// renamed. A Project the person named, "Silkwire" included, always shows its own name.
enum SidebarProjectName {
    static let defaultName = "My Project"
    static func shown(_ project: Project, unusedPlaceholder: Bool) -> String {
        if unusedPlaceholder || (project.autoPlaceholder == true && project.name == "Silkwire") { return defaultName }
        if project.folderFreeChats == true, project.name == "Chats" { return defaultName }
        let name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? defaultName : name
    }
}

/// Collaboration Rooms' + in a Project with only one teammate (item 4).
struct SidebarOneTeammateChoice: Identifiable, Equatable {
    var id: String { project.uuidString + "/" + agent }
    let project: UUID
    let agent: String
    let name: String
}

/// "Another conversation or another teammate?": a room needs a second teammate, so this offers
/// the two real ways on: another chat with the one teammate (it opens their ••• with "New chat
/// with …" highlighted, so the real control shows), or adding a teammate first.
struct SidebarOneTeammateSheet: View {
    static let title = "Another conversation or another teammate?"
    static func anotherChat(_ name: String) -> String { "Another chat with \(name)" }
    static let addLine = "Add a teammate, then choose who joins each room."
    static let addButton = "Add a teammate…"
    let choice: SidebarOneTeammateChoice
    let anotherChat: () -> Void
    let addTeammate: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(Self.title).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Button(Self.anotherChat(choice.name), action: anotherChat).buttonStyle(.borderedProminent).filledControl()
                .accessibilityIdentifier("oneTeammate.anotherChat")
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text(Self.addLine).fixedSize(horizontal: false, vertical: true)
                Button(Self.addButton, action: addTeammate).accessibilityIdentifier("oneTeammate.addTeammate")
            }
            HStack {
                Spacer()
                Button("Close", role: .cancel, action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(26).frame(width: 420, alignment: .leading).accentTint()
    }
}

/// Sidebar build: the sidebar's own sheets and alerts, applied as one modifier.
struct SidebarBuildPresentations: ViewModifier {
    struct Host {
        let choice: Binding<SidebarOneTeammateChoice?>
        let renaming: Binding<Project?>
        let proposedName: Binding<String>
        let ready: Bool
        let anotherChat: (SidebarOneTeammateChoice) -> Void
        let addTeammate: (SidebarOneTeammateChoice) -> Void
        let rename: (Project, String) -> Void
        let roomSetupReady: () -> Void
    }
    let host: Host
    func body(content: Content) -> some View {
        content
            .sheet(item: host.choice) { choice in
                SidebarOneTeammateSheet(choice: choice, anotherChat: { host.anotherChat(choice) },
                                        addTeammate: { host.addTeammate(choice) }, close: { host.choice.wrappedValue = nil })
            }
            .alert("Rename Project", isPresented: Binding(get: { host.renaming.wrappedValue != nil }, set: { if !$0 { host.renaming.wrappedValue = nil } })) {
                TextField("Project name", text: host.proposedName)
                Button("Cancel", role: .cancel) { host.renaming.wrappedValue = nil }
                Button("Save") {
                    if let project = host.renaming.wrappedValue { host.rename(project, host.proposedName.wrappedValue) }
                    host.renaming.wrappedValue = nil
                }
            }
            .onChange(of: host.ready) { _, ready in if ready { host.roomSetupReady() } }
    }
}

/// Sidebar build: the order rows are listed in. Oldest first, in the order they were made;
/// activity, replies, drafts and selection never move a row.
enum SidebarOrder {
    static func byCreation(_ rooms: [Conversation]) -> [Conversation] {
        rooms.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }
    /// The teammates with a session among `rooms`, the one whose first session is oldest first.
    static func sessionAgents(_ rooms: [Conversation]) -> [String] {
        var order: [String] = []
        for room in byCreation(rooms) { if let agent = room.sidebarAgent, !order.contains(agent) { order.append(agent) } }
        return order
    }
}
