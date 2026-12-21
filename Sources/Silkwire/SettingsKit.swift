import SwiftUI

// Settings redesign 4: the small shared pieces of Settings and the Team panel, drawn the same
// way everywhere so a marker's shape always tells its scope:
// square = the account (every room), round = status in one room. Words always go with them.

enum SettingsInk {
    private static func pick(dark: UInt32, light: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255, alpha: 1)
        })
    }
    static let ok = pick(dark: 0x5fd393, light: 0x1b6e3e)
    static let warn = pick(dark: 0xf2b25c, light: 0x8a5300)
    static let error = pick(dark: 0xff8f86, light: 0xad241b)
    @ThemeColor(\.secondaryInk, light: 0x635a51) static var off
    static let busy = pick(dark: 0x93b3ff, light: 0x2c58a8)
    static let danger = error
    /// Primary buttons and permission chips always use white labels.
    @ThemeColor(\.dark.primaryFill, light: 0x8a4416) static var primaryFill
    @ThemeColor(\.dark.permissionFill, light: 0x8f41fa) static var permissionFill
    @ThemeColor(\.dark.link, light: 0x8a4416) static var link
    @ThemeColor(\.card, light: 0xfcf9f3) static var card
    @ThemeColor(\.dark.controlCard, light: 0xf1eadd) static var cardRaised
    @ThemeColor(\.border, light: 0xddd2bf) static var line
    @ThemeColor(\.dark.lineStrong, light: 0xc9bba3) static var line2
    @ThemeColor(\.dark.field, light: 0xffffff) static var field
    @ThemeColor(\.surface, light: 0xf5f0e6) static var page
    @ThemeColor(\.sidebar, light: 0xede6d9) static var side
    @ThemeColor(\.dark.ink2, light: 0x4c443d) static var ink2
    @ThemeColor(\.secondaryInk, light: 0x635a51) static var ink3
    /// Settings' sidebar group names: the same as ink3 unless the lighter section titles are chosen.
    @ThemeColor(\.dark.sectionTitle, light: 0x635a51) static var sectionTitle
    @ThemeColor(\.selectedRow, light: 0xeadccd) static var selected
    @ThemeColor(\.dark.selectedEdge, light: 0xb98a63) static var selectedEdge
    /// Dark windows use the palette base. Light windows keep the system background.
    static var windowNSColor: NSColor {
        let base = AppearanceFollow.shared.darkPalette.surface
        return NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua { return base.nsColor() }
            var color = NSColor.windowBackgroundColor
            appearance.performAsCurrentDrawingAppearance { color = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .windowBackgroundColor }
            return color
        }
    }

    static func tone(_ tone: StatusTone) -> Color {
        switch tone { case .ok: return ok; case .warn: return warn; case .error: return error; case .off: return off; case .busy: return busy }
    }
}

/// Midnight: a grouped Settings page sits on the palette's base, not the system's charcoal.
/// (The system still draws each grouped section as a faint white wash over that base: #19181f.)
/// Parchment and Light keep the system's grouped look untouched.
private struct MidnightSettingsPage: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        // Keep the Form's structural identity when appearance changes. About You keeps
        // its sharing undo switch in page-local state until the person leaves the page.
        content
            .scrollContentBackground(scheme == .dark ? .hidden : .automatic)
            .background(scheme == .dark ? SettingsInk.page : Color.clear)
    }
}
extension View {
    func midnightSettingsPage() -> some View { modifier(MidnightSettingsPage()) }
}

/// Square marker: the account. Same in every room.
struct AccountMarkerView: View {
    let marker: TeammateAccountMarker
    var showsText = true
    var font: Font = .body
    private var symbol: String {
        switch marker {
        case .signedIn: return "person.crop.square.fill"
        case .needsSignIn, .notInstalled: return "xmark.square.fill"
        case .couldNotCheck, .otherAccountType, .needsMacApproval, .noSavedSignIn: return "exclamationmark.square.fill"
        case .notSetUp, .finishSetup: return "square.dashed"
        case .notChecked, .checking: return "questionmark.square"
        }
    }
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(SettingsInk.tone(marker.tone)).accessibilityHidden(true)
            if showsText { Text(marker.label).font(font) }
        }.accessibilityElement(children: .ignore).accessibilityLabel("Account: " + marker.label)
    }
}

/// Round marker: one room's status.
struct RoomMarkerView: View {
    let marker: TeammateRoomMarker?
    var text: String
    var font: Font = .body
    private var symbol: String { Self.symbol(for: marker) }
    static func symbol(for marker: TeammateRoomMarker?) -> String {
        switch marker {
        case .ready: return "circle.fill"
        case .replying: return "ellipsis.circle"
        case .connecting: return "circle.dotted"
        case .quiet, .unconfirmed: return "exclamationmark.circle.fill"
        case .off: return "circle.dashed"
        case .notConnected, nil: return "circle"
        }
    }
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(SettingsInk.tone(marker?.tone ?? .off)).accessibilityHidden(true)
            Text(text).font(font)
        }.accessibilityElement(children: .ignore).accessibilityLabel("Room status: " + text)
    }
}

/// The scope chip next to a section title: what a setting touches.
struct ScopeChip: View {
    enum Kind { case everyRoom, thisRoom, appWide, thisMac }
    let text: String
    var kind: Kind = .everyRoom
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: kind == .thisRoom ? "square" : kind == .thisMac ? "desktopcomputer" : "square.grid.2x2").font(.system(size: 11, weight: .medium))
            Text(text)
        }
        .font(.system(size: 12.5)).foregroundStyle(SettingsInk.ink2)
        .padding(.horizontal, 9).padding(.vertical, 3.5)
        .overlay(Capsule().strokeBorder(SettingsInk.line2, style: StrokeStyle(lineWidth: 1, dash: kind == .thisRoom ? [3, 2.5] : [])))
        .background(kind == .thisRoom ? Color.clear : SettingsInk.cardRaised.opacity(0.6), in: Capsule())
        .accessibilityElement(children: .ignore).accessibilityLabel("Scope: " + text)
    }
}



/// A section title with its scope chip.
/// A Settings page's own title, on its own line above the first section (Polish 1, Nov 30).
/// Every page uses the Teammates title's size and weight, so the title is always clearly larger
/// than the bold section headings below it. Only Permissions has a subtitle.
///
/// Above a grouped Form (`formColumn`), the title sits in the Form's own column: macOS centers
/// grouped sections in a column at most 704 pt wide with at least 20 pt either side, and starts
/// their headings 10 pt in (measured at 900, 1184 and 1500 pt windows). The Teammates page,
/// which is not a Form, keeps its own 28 pt inset.
struct SettingsPageTitle: View {
    let title: String
    var subtitle: String? = nil
    var formColumn = true
    /// Polish 2: inside a card page the page's own padding places the title, so none is added here.
    var padded = true
    static let font = Font.system(size: 26, weight: .bold)
    /// The Teammates page's insets (its scroll content's padding), also the top inset here.
    static let leading: CGFloat = 28
    static let top: CGFloat = 22
    static let formColumnWidth: CGFloat = 704
    static let formMargin: CGFloat = 20
    static let formHeadingInset: CGFloat = 10
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Self.font).accessibilityAddTraits(.isHeader)
            if let subtitle {
                Text(subtitle).font(.system(size: 14.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, padded && formColumn ? Self.formHeadingInset : 0)
        .frame(maxWidth: padded && formColumn ? Self.formColumnWidth : .infinity)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, !padded ? 0 : formColumn ? Self.formMargin : Self.leading)
        .padding(.top, padded ? Self.top : 0)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.pageTitle")
    }
}

struct SettingsSectionTitle: View {
    let title: String
    var scope: String?
    var kind: ScopeChip.Kind = .everyRoom
    var trailing: AnyView? = nil
    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if let scope { ScopeChip(text: scope, kind: kind) }
            Spacer(minLength: 0)
            if let trailing { trailing }
        }
    }
}

/// A rounded card whose rows are split by hairlines.
struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsInk.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(SettingsInk.line, lineWidth: 1))
    }
}

struct SettingsCardRow<Content: View>: View {
    var divider = true
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content.padding(.horizontal, 18).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
            if divider { Rectangle().fill(SettingsInk.line).frame(height: 1) }
        }
    }
}

// MARK: Card pages (Polish 2)

/// Polish 2 (Jason, Nov 30): every Settings page except Teammates and Permissions is laid out
/// like Teammates: the page's own full-size title, then titled cards of rows, on the page color.
/// Same margins as Teammates (28 pt sides, 22 pt top), more room between sections.
enum SettingsPageMetrics {
    static let side: CGFloat = 28
    static let top: CGFloat = 22
    static let bottom: CGFloat = 36
    /// Between one section (title + card) and the next. Teammates' own stack is 18 pt plus 6.
    static let betweenSections: CGFloat = 28
    /// From a section title to its card (Teammates' value).
    static let titleToCard: CGFloat = 10
    static let rowTitle = Font.system(size: 15)
    static let rowDetail = Font.system(size: 13)
    /// A one-line text box (a name, a time zone) is this wide at most, from the row's left edge.
    static let shortFieldWidth: CGFloat = 360
    /// The widest any row's right-hand control (a slider, a picker) gets.
    static let controlWidth: CGFloat = 280
}

/// A Settings page: title inside the page, then its sections, scrolling together.
struct SettingsCardPage<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    /// Permissions keeps the system switch (one accessibility switch per row, the same binding).
    /// Other pages draw the shared Settings switch.
    var systemToggles = false
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsPageMetrics.betweenSections) {
                SettingsPageTitle(title: title, subtitle: subtitle, formColumn: false, padded: false)
                    .padding(.bottom, -6)
                content
            }
            .padding(.horizontal, SettingsPageMetrics.side)
            .padding(.top, SettingsPageMetrics.top)
            .padding(.bottom, SettingsPageMetrics.bottom)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SettingsPageToggles(system: systemToggles))
        }
        .background(SettingsInk.page).tint(systemToggles ? SettingsInk.permissionFill : SilkwireTheme.accent)
            .environment(\.filledControlTint, systemToggles ? nil : SilkwireTheme.filledControl)
    }
}

/// Applies the page's switch style. A separate modifier so the system-toggle branch
/// does not have to name a generic ToggleStyle.
private struct SettingsPageToggles: ViewModifier {
    var system: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if system { content } else { content.toggleStyle(SettingsSwitchStyle()) }
    }
}

/// One titled section: its title, then a card whose rows are split by hairlines. Each child view
/// of `content` (after `ForEach`, `if` and `Group` are flattened) is one row, as in a Form section.
struct SettingsGroup<Content: View>: View {
    var title: String?
    var scope: String? = nil
    var kind: ScopeChip.Kind = .everyRoom
    /// A quiet line under the card, like a Form section's footer.
    var footer: String? = nil
    @ViewBuilder var content: Content
    init(_ title: String?, scope: String? = nil, kind: ScopeChip.Kind = .everyRoom, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.scope = scope; self.kind = kind; self.footer = footer; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPageMetrics.titleToCard) {
            if let title { SettingsSectionTitle(title: title, scope: scope, kind: kind) }
            SettingsCard { _VariadicView.Tree(SettingsRows()) { content } }
            if let footer {
                Text(footer).font(SettingsPageMetrics.rowDetail).foregroundStyle(SettingsInk.ink2)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 2)
            }
        }
    }
}

/// Lays a section's children out as card rows with a hairline between each (none after the last).
struct SettingsRows: _VariadicView_UnaryViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children) { child in SettingsCardRow(divider: child.id != last) { child } }
        }
    }
}

/// A row's name and, under it, what it does: the left side of every labelled row.
struct SettingsRowText: View {
    let title: String
    var detail: String? = nil
    var detailInk: Color = SettingsInk.ink2
    /// On when a control beside it already carries the same name for VoiceOver.
    var titleHiddenFromAccessibility = false
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(SettingsPageMetrics.rowTitle).fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(titleHiddenFromAccessibility)
            if let detail, !detail.isEmpty {
                Text(detail).font(SettingsPageMetrics.rowDetail).foregroundStyle(detailInk).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A labelled row with a control on the right (a button, a picker, a slider).
struct SettingsControlRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var control: Control
    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            SettingsRowText(title: title, detail: detail)
            Spacer(minLength: 16)
            control
        }
    }
}

/// A switch row: the name and what it does on the left, the switch on the right, centred on both.
/// The switch is the same `Toggle` with the same binding and its name as its label.
struct SettingsToggleRow: View {
    let title: String
    var detail: String? = nil
    @Binding var isOn: Bool
    init(_ title: String, detail: String? = nil, isOn: Binding<Bool>) { self.title = title; self.detail = detail; _isOn = isOn }
    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            SettingsRowText(title: title, detail: detail, titleHiddenFromAccessibility: true)
            Spacer(minLength: 16)
            Toggle(isOn: $isOn) { Text(title) }.toggleStyle(SettingsSwitchStyle(showsLabel: false))
        }
    }
}

/// Button looks from the mockup: bordered (default), primary (filled), quiet link, danger.
struct SettingsButtonStyle: ButtonStyle {
    enum Kind { case normal, primary, danger, link }
    var kind: Kind = .normal
    var small = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(.system(size: small ? 13 : 13.5, weight: kind == .primary ? .medium : .regular))
            .foregroundStyle(kind == .primary ? Color.white : kind == .danger ? SettingsInk.danger : kind == .link ? SettingsInk.link : Color.primary)
            .padding(.horizontal, kind == .link ? 4 : (small ? 9 : 12)).padding(.vertical, small ? 4 : 6)
        return label
            .background(kind == .link ? Color.clear : kind == .primary ? SettingsInk.primaryFill : SettingsInk.cardRaised, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(kind == .primary || kind == .link ? Color.clear : SettingsInk.line2, lineWidth: 1))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Switches use the palette’s primary fill in every window.
struct SettingsSwitchStyle: ToggleStyle {
    /// Off when the row draws the name itself (`SettingsToggleRow`); VoiceOver still gets it.
    var showsLabel = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            if showsLabel {
                configuration.label
                Spacer(minLength: 12)
            }
            Button { configuration.isOn.toggle() } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule().fill(configuration.isOn ? SettingsInk.primaryFill : SettingsInk.cardRaised)
                        .overlay(Capsule().strokeBorder(configuration.isOn ? SettingsInk.primaryFill : SettingsInk.line2, lineWidth: 1))
                    Circle().fill(configuration.isOn ? Color.white : SettingsInk.ink3).frame(width: 20, height: 20).padding(2.5)
                }.frame(width: 44, height: 25)
            }
            .buttonStyle(.plain).opacity(enabled ? 1 : 0.5)
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(configuration.isOn ? "On" : "Off")
        }
        // The drawn knob has no text of its own. Expose one native, labelled toggle
        // with the same binding so VoiceOver receives both the name and the action.
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

extension View {
    func settingsButton(_ kind: SettingsButtonStyle.Kind = .normal, small: Bool = false) -> some View { buttonStyle(SettingsButtonStyle(kind: kind, small: small)) }
}

/// The letter avatar: initial in the teammate's color. Drawn only when a teammate has neither its
/// own picture nor a company mark (TeammateLogoAvatar). No corner badge (Polish 4).
struct TeammateAvatar: View {
    let name: String
    var size: CGFloat = 40
    /// A larger letter in the same circle (the replying pill).
    var snug = false
    var body: some View {
        Text(String(name.prefix(1)).uppercased())
            .font(.system(size: size * (snug ? 0.55 : 0.42), weight: .semibold)).foregroundStyle(Color.primary)
            .frame(width: size, height: size)
            .background(SilkwireTheme.identity(name).opacity(0.24), in: Circle())
            .overlay(Circle().strokeBorder(SilkwireTheme.identity(name).opacity(0.75), lineWidth: size > 50 ? 2.5 : 1.5))
            .accessibilityHidden(true)
    }
}

// MARK: - Clock

/// The time that views counting minutes draw with ("No new output for 12 min", "Checked 5 min
/// ago"). In the app it is nil: the live clock, read again every 30 seconds. A picture suite sets
/// one fixed date, so a slow run can't turn "12 min" into "13 min" between two checks (Polish 4).
private struct SilkwireFixedNowKey: EnvironmentKey { static let defaultValue: Date? = nil }
extension EnvironmentValues {
    var silkwireFixedNow: Date? {
        get { self[SilkwireFixedNowKey.self] }
        set { self[SilkwireFixedNowKey.self] = newValue }
    }
}

/// Live: a TimelineView that redraws every 30 seconds. Fixed (`\.silkwireFixedNow` set): that date.
struct SilkwireClock<Content: View>: View {
    @Environment(\.silkwireFixedNow) private var fixed
    @ViewBuilder let content: (Date) -> Content
    var body: some View {
        if let fixed { content(fixed) }
        else { TimelineView(.periodic(from: .now, by: 30)) { timeline in content(timeline.date) } }
    }
}
