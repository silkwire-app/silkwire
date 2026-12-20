import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Onboarding polish, pass 1 (Jason's clean-VM walkthrough, Nov 26). Shared pieces for the
// setup window and the install sheet: one primary button, one fold-out for detail, link
// cursors, company logos, and the pure rules (badges, Continue, greeting, picture layout)
// that tests check without drawing anything.

// MARK: - The one primary button (onboarding and install screens only)

/// A deep, saturated purple with white text. Used on the setup window and the install
/// sheet only; the rest of the app keeps its own buttons for now.
enum SetupPrimaryInk {
    static let fill: UInt32 = 0x5B3FD0
    static let hover: UInt32 = 0x4D32BF
    static let pressed: UInt32 = 0x4329AC
    static let text: UInt32 = 0xFFFFFF
    /// Every state keeps white text at 4.5:1 or more (WCAG AA for normal text).
    static var minimumContrast: Double { [fill, hover, pressed].map { TeammateLogo.contrast(text, $0) }.min() ?? 0 }
}

struct SetupPrimaryButtonStyle: ButtonStyle {
    var compact = false
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, compact: compact) }
    private struct Styled: View {
        let configuration: Configuration
        let compact: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: compact ? 8 : 10)
            configuration.label
                .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold))
                .lineLimit(1).fixedSize()
                .padding(.horizontal, compact ? 12 : 16).frame(height: compact ? 30 : 38)
                .background(fill, in: shape)
                .foregroundStyle(enabled ? Color(rgb: SetupPrimaryInk.text) : SetupColors.text2)
                .contentShape(shape)
                .onHover { hovering = $0 && enabled }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
        private var fill: Color {
            guard enabled else { return SetupColors.disabledFill }
            return Color(rgb: configuration.isPressed ? SetupPrimaryInk.pressed : hovering ? SetupPrimaryInk.hover : SetupPrimaryInk.fill)
        }
    }
}

/// The quieter partner (Back, Cancel, Skip): an outlined button with a visible hover.
struct SetupSecondaryButtonStyle: ButtonStyle {
    var compact = false
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, compact: compact) }
    private struct Styled: View {
        let configuration: Configuration
        let compact: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: compact ? 8 : 10)
            configuration.label
                .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold))
                .lineLimit(1).fixedSize()
                .padding(.horizontal, compact ? 12 : 16).frame(height: compact ? 30 : 38)
                .background(hovering || configuration.isPressed ? SetupColors.cardHover : SetupColors.card, in: shape)
                .overlay(shape.stroke(hovering ? SetupColors.text3 : SetupColors.line2))
                .foregroundStyle(SetupColors.text)
                .opacity(enabled ? 1 : 0.45)
                .contentShape(shape)
                .onHover { hovering = $0 && enabled }
        }
    }
}

/// A text link with a hover underline (used for Details, guides and Check again).
struct SetupLinkButtonStyle: ButtonStyle {
    var color: Color? = nil
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, color: color) }
    private struct Styled: View {
        let configuration: Configuration
        let color: Color?
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .foregroundStyle(color ?? SetupColors.accentText)
                .underline(hovering)
                .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
                .contentShape(Rectangle())
                .onHover { hovering = $0 && enabled }
                .linkCursor()
        }
    }
}

extension View {
    /// The pointing-hand cursor while the pointer is over a link.
    func linkCursor() -> some View {
        onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
    }
}

/// The one fold-out used on every setup screen and the install sheet: explanatory detail
/// (plans, paths, terms, guides) is never deleted, only folded away behind this.
struct SetupFoldOut<Content: View, Trailing: View>: View {
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder var content: Content
    /// What sits on the fold-out's own row, at the right (a card's one action).
    @ViewBuilder var trailing: Trailing
    init(_ title: String = "Details", expanded: Binding<Bool>, @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing) {
        self.title = title; _expanded = expanded; self.content = content(); self.trailing = trailing()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).rotationEffect(.degrees(expanded ? 90 : 0))
                        Text(title)
                    }.font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(SetupLinkButtonStyle())
                .accessibilityLabel(title).accessibilityValue(expanded ? "Shown" : "Hidden")
                Spacer(minLength: 8)
                trailing
            }
            if expanded {
                VStack(alignment: .leading, spacing: 7) { content }
                    .font(.system(size: 12)).foregroundStyle(SetupColors.text2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 15)
            }
        }
    }
}

extension SetupFoldOut where Trailing == EmptyView {
    init(_ title: String = "Details", expanded: Binding<Bool>, @ViewBuilder content: () -> Content) {
        self.init(title, expanded: expanded, content: content, trailing: { EmptyView() })
    }
}

// MARK: - Company logos

extension SetupTeammate {
    /// The company's own mark (TeammateLogo, bundled byte for byte from assets/logos).
    var logo: TeammateLogo? {
        switch id {
        case "claude": return .claude
        case "codex": return .openAI
        case "eve": return .openClaw
        case "grok": return .grok
        default: return nil
        }
    }
}

/// Onboarding draws the same avatar as everywhere else (TeammateLogoAvatar, Polish 4): the
/// teammate's own picture, else its company mark. Only a teammate with neither gets the colored
/// letter, in onboarding's own colors.
struct SetupLogo: View {
    let teammate: SetupTeammate
    var size: CGFloat = 36
    @ObservedObject private var pictures = TeammateAvatarPictures.shared
    var body: some View {
        Group {
            if teammate.logo != nil || pictures.picture(teammate.id) != nil {
                TeammateLogoAvatar(agent: teammate.id, name: teammate.name, size: size)
            } else {
                let colors = SetupColors.teammate(teammate.id)
                Text(String(teammate.name.prefix(1))).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(colors.fg)
                    .frame(width: size, height: size).background(colors.bg, in: Circle())
                    .overlay(Circle().stroke(colors.fg.opacity(0.5), lineWidth: 1.5))
            }
        }.accessibilityHidden(true)
    }
}

/// A calm status badge: grey, or green for Ready.
struct SetupBadgeView: View {
    let badge: SetupBadge
    var body: some View {
        Text(badge.ready ? "✓ " + badge.text : badge.text)
            .font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(badge.ready ? SetupColors.successSoft : SetupColors.badgeGrey, in: Capsule())
            .foregroundStyle(badge.ready ? SetupColors.success : SetupColors.text2)
    }
}

/// One teammate on the team step: logo, name, maker and a calm badge. A card without an
/// action (Grok, for now) can't be picked and says so quietly.
struct SetupPickCard: View {
    let teammate: SetupTeammate
    let selected: Bool
    let badge: SetupBadge
    let action: (() -> Void)?
    @State private var hovering = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        let card = VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                SetupLogo(teammate: teammate, size: 38)
                Spacer()
                if action != nil {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.system(size: 18))
                        .foregroundStyle(selected ? SetupColors.accent : hovering ? SetupColors.text3 : SetupColors.line2)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(teammate.name).font(.system(size: 14, weight: .semibold))
                Text(teammate.maker).font(.system(size: 12.5)).foregroundStyle(SetupColors.text2).lineLimit(1)
            }
            SetupBadgeView(badge: badge)
        }
        .padding(12).frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
        .background(selected ? SetupColors.cardSelected : hovering ? SetupColors.cardHover : SetupColors.card, in: shape)
        .overlay(shape.stroke(selected ? SetupColors.accent : hovering ? SetupColors.text3 : SetupColors.line, lineWidth: selected ? 1.5 : 1))
        .contentShape(shape)
        if let action {
            Button(action: action) { card }.buttonStyle(.plain)
                .onHover { hovering = $0 }
                .accessibilityLabel("\(teammate.name), \(teammate.maker), \(badge.text)")
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            card.opacity(0.75)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(teammate.name), \(teammate.maker), \(badge.text). Not available yet.")
        }
    }
}

/// A starting-message suggestion on the Say hello step, with a visible hover.
struct SetupChip: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12.5, weight: .medium)).padding(.horizontal, 11).padding(.vertical, 6)
                .background(hovering ? SetupColors.accent.opacity(0.22) : SetupColors.accentSoft, in: Capsule())
                .foregroundStyle(SetupColors.accentText).contentShape(Capsule())
        }.buttonStyle(.plain).onHover { hovering = $0 }
    }
}

// MARK: - The person's own picture

/// An optional photo of the person, kept only on this Mac in this app's own library
/// (About You/photo.png). It is never sent to a teammate and never written to USER.md.
enum UserPhoto {
    static var url: URL { AgentBriefing.systemFolder.appendingPathComponent("photo.png") }
    static let side: CGFloat = 256
    static func load() -> NSImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return NSImage(data: data)
    }
    /// Saves a square, centred 256-point copy of the chosen picture.
    static func save(from source: URL) throws {
        let accessed = source.startAccessingSecurityScopedResource(); defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        guard let image = NSImage(contentsOf: source), let png = squared(image) else { throw nativeFailure("That file isn't a picture Silkwire can read. Choose a PNG, JPEG or HEIC photo.") }
        try FileManager.default.createDirectory(at: AgentBriefing.systemFolder, withIntermediateDirectories: true)
        try png.write(to: url, options: .atomic)
    }
    static func remove() throws { if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) } }
    static func squared(_ image: NSImage) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let edge = min(cg.width, cg.height)
        guard edge > 0, let crop = cg.cropping(to: CGRect(x: (cg.width - edge) / 2, y: (cg.height - edge) / 2, width: edge, height: edge)) else { return nil }
        let pixels = Int(side)
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(crop, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let out = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:])
    }
    /// Lets the person pick a picture. Nil if they cancelled.
    @MainActor static func choose() -> URL? {
        let panel = NSOpenPanel(); panel.title = "Choose a photo of you"; panel.prompt = "Use this photo"
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.message = "Optional. It stays on this Mac and is only shown to you."
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// The person's avatar: their photo if they chose one, otherwise their first initial.
struct UserAvatar: View {
    let name: String
    var photo: NSImage?
    var size: CGFloat = 30
    var body: some View {
        Group {
            if let photo {
                Image(nsImage: photo).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size).clipShape(Circle())
                    .overlay(Circle().strokeBorder(SetupColors.accent, lineWidth: size > 40 ? 1.5 : 0.7))
            } else {
                Text(SetupCopy.initials(name)).font(.system(size: size * 0.36, weight: .semibold)).foregroundStyle(SetupColors.accentText)
                    .frame(width: size, height: size).background(SetupColors.accentSoft, in: Circle())
                    .overlay(Circle().strokeBorder(SetupColors.accent, lineWidth: size > 40 ? 1.5 : 0.7))
            }
        }.accessibilityHidden(true)
    }
}

/// Jason's About You photo wherever his avatar is drawn. Always the current file on this Mac
/// (change or remove updates old chat rows too). Never sent to a teammate.
struct JasonAvatar: View {
    var size: CGFloat = 26
    @ObservedObject private var setup = SetupModel.shared
    var body: some View {
        UserAvatar(name: setup.displayName, photo: setup.photo, size: size)
    }
}

// MARK: - Pure rules (tests check these)

/// A teammate card's calm badge on the team step. Green only when the tool is installed and
/// the account is signed in; everything else is grey. Orange is kept for real problems.
struct SetupBadge: Equatable {
    let text: String
    let ready: Bool
}

/// The Accounts step's bottom button.
struct SetupContinue: Equatable {
    let enabled: Bool
    let title: String
    /// Shown beside a disabled button, so it never looks broken.
    let reason: String?
}

extension SetupCopy {
    static func teamBadge(_ provider: String, status: SetupAccountStatus) -> SetupBadge {
        let tool = provider == "codex" ? "Codex" : "Claude"
        switch status {
        case .signedIn: return SetupBadge(text: "Ready", ready: true)
        case .notInstalled: return SetupBadge(text: "Set up \(tool) next", ready: false)
        case .checking: return SetupBadge(text: "Checking", ready: false)
        default: return SetupBadge(text: "Sign in next", ready: false)
        }
    }
    static let coming = "Setup isn't available in the app yet"
    static let needsOneReady = "Connect one teammate to continue"

    /// Continue shows how many teammates are ready without choosing a provider.
    static func accountsContinue(picked: [String], ready: Set<String>) -> SetupContinue {
        let now = picked.filter(ready.contains)
        guard !now.isEmpty else { return SetupContinue(enabled: false, title: "Continue", reason: needsOneReady) }
        if now.count == picked.count { return SetupContinue(enabled: true, title: "Continue", reason: nil) }
        return SetupContinue(enabled: true, title: "Continue", reason: "\(now.count) of \(picked.count) connected. You can connect the others later.")
    }
    static func shortName(_ id: String) -> String { SetupTeammate.cards.first { $0.id == id }?.short ?? names[id] ?? id }
    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }

    /// The name a greeting can use for one recipient: a real display name, never an empty
    /// one and never the generic placeholder a fresh library gives OpenClaw.
    static func greetingName(_ display: String?) -> String? {
        guard let name = display?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              name != WorkspacePreferences().localOpenClawDisplayName else { return nil }
        return name
    }
    /// "Hi Claude, I'm John!" in a one-on-one; "Hi team, I'm John!" only for several.
    /// Never "Hi , I'm John!": an unusable recipient name falls back to a plain "Hi".
    static func greeting(name: String, recipients: [String?]) -> String {
        let who: String? = recipients.count > 1 ? "team" : recipients.first.flatMap { greetingName($0) }
        let hi = who.map { "Hi " + $0 } ?? "Hi"
        return name.isEmpty ? hi + "!" : hi + ", I'm \(name)!"
    }
    static func opener(name: String, folder: String?, recipients: [String?]) -> String {
        let hi = greeting(name: name, recipients: recipients)
        let intro = recipients.count > 1
            ? "Let's start with quick intros: tell me your name and one thing you're great at."
            : "Let's start with a quick intro: tell me one thing you're great at."
        if let folder { return "\(hi) \(intro) Then look around \(folder) and tell me, in plain words, what you think we're making." }
        return "\(hi) \(intro) Then help me pick something fun we could make together this week."
    }
    static func tour(folder: String?, several: Bool) -> String {
        if let folder { return "Could you look through \(folder) and give me a short, plain-English tour? What is here, what looks unfinished, and one small thing we could finish together today." }
        return several ? "Could you each tell me, in plain words, what kinds of projects you are best at helping with? Give me one example each."
            : "Could you tell me, in plain words, what kinds of projects you are best at helping with? Give me one example."
    }
    static func brainstorm(several: Bool) -> String {
        several ? "I'd love some ideas. Each of you, suggest one fun thing we could make together this week. Keep it small enough to finish in an afternoon."
            : "I'd love some ideas. Suggest one fun thing we could make together this week. Keep it small enough to finish in an afternoon."
    }
    /// The first initial ("John Smith" → "J"); "?" never shows, the fallback is "Y" for You.
    static func initials(_ name: String) -> String {
        let first = name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() }
        return first ?? "Y"
    }
}

/// Mirror the upper pair across the center. Leave the vertical axis clear for the folder.
enum SetupWebLayout {
    static let radius: CGFloat = 118
    static func seats(count: Int, center c: CGPoint, radius r: CGFloat = radius) -> [CGPoint] {
        guard count > 0 else { return [] }
        if count == 1 { return [CGPoint(x: c.x - r, y: c.y)] }
        let slots = count.isMultiple(of: 2) ? count : count + 1
        let step = 2 * CGFloat.pi / CGFloat(slots)
        let start = -CGFloat.pi / 2 - step / 2
        return (0..<count).map { i in
            let a = start + step * CGFloat(i)
            return CGPoint(x: c.x + cos(a) * r, y: c.y + sin(a) * r)
        }
    }
}

#if SILKWIRE_TEST_HARNESS
/// Tests only: the setup window registers its own actions here, so a test presses exactly
/// what a click on that control would run, and reads what the window shows.
@MainActor final class OnboardingTestDriver {
    struct Reading {
        let step: SetupStep
        /// The small line above the step ("STEP 2 OF 5 · YOUR NAME", "FINISH SETTING UP · …").
        let eyebrow: String
        let primaryTitle: String
        let primaryEnabled: Bool
        let reason: String?
        let secondaryTitles: [String]
        let name: String
        let picks: Set<SetupProvider>
        let states: [SetupProvider: ProviderSetupState]
        let projectName: String
        let purpose: String
        let showsDescription: Bool
        let selectedFolder: URL?
        let problem: String?
        /// teammate-names-1: each Connect card's name field as shown, by key (a seat ID, or
        /// "openrouter" for the OpenRouter teammate its sheet hasn't made yet), the name each
        /// will give, any problem under a field, and the room preview's caption.
        var nameFields: [String: String] = [:]
        var givenNames: [String: String] = [:]
        var nameProblems: [String: String] = [:]
        var caption: String = ""
        var heading: String = ""
    }
    var order: [SetupProvider]?
    var primary: (() -> Void)?
    var back: (() -> Void)?
    var exit: (() -> Void)?
    var setName: ((String) -> Void)?
    var setProjectName: ((String) -> Void)?
    var setPurpose: ((String) -> Void)?
    var show: ((SetupStep) -> Void)?
    var toggle: ((SetupProvider) -> Void)?
    var setUp: ((SetupProvider) -> Void)?
    var cancel: ((SetupProvider) -> Void)?
    var continueChoice: ((SetupProvider) -> Void)?
    var useFolder: ((URL) -> Void)?
    var confirmInstall: (() -> Void)?
    var declineInstall: (() -> Void)?
    /// Types into a Connect card's name field (key as in `Reading.nameFields`).
    var setTeammateName: ((String, String) -> Void)?
    /// The OpenRouter sheet's name field as setup would open it.
    var routerSheetName: (() -> String)?
    /// OpenRouter's sheet closed (as its Save or Cancel does).
    var routerSheetDone: (() -> Void)?
    var read: (() -> Reading)?
    init() {}
}
#endif
