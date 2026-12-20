import AppKit
import SwiftUI

// About, the license window, Help's feedback items, and the beta header button.
// The app sends nothing from any of these. A model line stays hidden while it is empty.
// Jason approves the team wording before a signed release.

struct BuildFacts: Equatable {
    var name: String
    var channel: String
    var version: String
    var build: String
    var commit: String
    var macOS: String

    /// Channel, version, build and short commit. The macOS version is not on this line.
    var identityLine: String { [channel, version, build, commit].filter { !$0.isEmpty }.joined(separator: " · ") }
    /// That line plus the macOS version, and nothing else.
    var copyText: String { identityLine + "\n" + macOS }
    var preRelease: Bool { channel == Self.beta }
    /// The public beta's header button. Staging keeps Trusted Staging and does not show this.
    var offersHeaderFeedback: Bool { channel == Self.beta }

    static let beta = "Beta"
    /// Shown for the stable app and for any bundle that is not Staging, Preview, a test copy, or Silkwire Beta.
    static let releaseName = "Silkwire"

    /// Silkwire Beta is the Beta edition (Info.plist SilkwireEdition = beta, bundle ID app.silkwire.mac).
    /// It is checked first: inside, Beta keeps `staging == true`, so the Staging test below would claim it.
    /// Only the Beta edition, or Beta's own bundle IDs, give "Beta"; every unknown ID is "Silkwire".
    static func isBeta(edition: AppEdition?, bundleID: String?) -> Bool {
        edition == .beta || bundleID == AppEdition.beta.bundleIdentifier || bundleID == AppEdition.beta.updaterTestIdentifier
    }

    static func channel(staging: Bool, preview: Bool, remoteTest: Bool, agentTest: Bool, bundleID: String?, edition: AppEdition? = nil) -> String {
        if isBeta(edition: edition, bundleID: bundleID) { return beta }
        if staging || bundleID == AppEdition.staging.bundleIdentifier || bundleID == AppEdition.staging.updaterTestIdentifier { return "Staging" }
        if preview || bundleID == "app.silkwire.native.preview" { return "Preview" }
        if remoteTest || agentTest || bundleID == "app.silkwire.remote-test" || bundleID == "app.silkwire.verification" { return "Private test" }
        return releaseName
    }

    static func channel(environment: WorkspaceEnvironment, bundleID: String?, edition: AppEdition? = AppEdition.current) -> String {
        channel(staging: environment.staging, preview: environment.preview, remoteTest: environment.remoteTest, agentTest: environment.agentTest, bundleID: bundleID, edition: edition)
    }

    /// Reads only the name, channel, version, build and short commit. Other plist keys are ignored.
    static func read(_ info: [String: String], channel: String, macOS: String) -> BuildFacts {
        let revision = info["SilkwireGitRevision"] ?? ""
        let commit = revision.count > 7 ? String(revision.prefix(7)) : revision
        return BuildFacts(name: "Silkwire", channel: channel, version: info["CFBundleShortVersionString"] ?? "", build: info["CFBundleVersion"] ?? "", commit: commit, macOS: macOS)
    }

    static func current(environment: WorkspaceEnvironment, bundle: Bundle = .main, macOS: String = ProcessInfo.processInfo.operatingSystemVersionString) -> BuildFacts {
        let info = bundle.infoDictionary ?? [:]
        var strings: [String: String] = [:]
        for key in ["CFBundleShortVersionString", "CFBundleVersion", "SilkwireGitRevision"] {
            if let value = info[key] as? String { strings[key] = value }
        }
        return read(strings, channel: channel(environment: environment, bundleID: bundle.bundleIdentifier), macOS: macOS)
    }

    static func appIcon() -> NSImage? {
        guard let icon = NSApp.applicationIconImage, icon.size.width > 1 else { return nil }
        return icon
    }
}

enum BuildLinks {
    static let website = URL(string: "https://silkwire.si")!
    static let source = URL(string: "https://github.com/silkwire-app/silkwire")!
    static let feedback = URL(string: "https://silkwire.si/feedback/")!
    static var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
}

enum FeedbackClipboard {
    @discardableResult static func write(_ facts: BuildFacts, to pasteboard: any NativeTextPasteboard = NSPasteboard.general) -> String {
        let text = facts.copyText
        _ = copyText(text, pasteboard: pasteboard)
        return text
    }
}

struct ReleasePerson: Codable, Equatable, Identifiable {
    var name: String
    var role: String
    var model: String
    var id: String { name }
}

enum ReleaseTeam {
    private struct File: Codable { var people: [ReleasePerson] }
    static func decode(_ data: Data) throws -> [ReleasePerson] {
        let people = try JSONDecoder().decode(File.self, from: data).people
        guard !people.isEmpty, people.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            throw nativeFailure("The team file has no names.")
        }
        return people
    }
    static func load(from url: URL) throws -> [ReleasePerson] { try decode(Data(contentsOf: url)) }
    static func bundled() -> [ReleasePerson] {
        guard let url = Bundle.main.url(forResource: "team", withExtension: "json", subdirectory: "About") else { return [] }
        return (try? load(from: url)) ?? []
    }
}

struct BundledText: Equatable, Identifiable {
    var title: String
    var text: String
    var id: String { title }
}

enum BundledNotices {
    static let required = ["LICENSE", "NOTICE", "OFL.txt"]
    static let sparkleName = "Sparkle-LICENSE"

    static func copyrightLine(_ notice: String) -> String {
        notice.split(separator: "\n", omittingEmptySubsequences: false).lazy.map { String($0).trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("Copyright ") } ?? ""
    }

    static func title(for name: String) -> String {
        switch name {
        case "LICENSE": return "Apache License 2.0"
        case "NOTICE": return "Notice"
        case "OFL.txt": return "Font license"
        case sparkleName: return "Sparkle"
        default: return name
        }
    }

    static func load(directory: URL) throws -> [BundledText] {
        var names = required
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(sparkleName).path) { names.append(sparkleName) }
        return try names.map { name in
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { throw nativeFailure("The app is missing a required license file (\(name)).") }
            let text = try String(contentsOf: url, encoding: .utf8)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw nativeFailure("The app is missing a required license file (\(name)).") }
            return BundledText(title: title(for: name), text: text)
        }
    }

    static func bundled() -> [BundledText] {
        guard let resources = Bundle.main.resourceURL else { return [] }
        return (try? load(directory: resources.appendingPathComponent("Notices"))) ?? []
    }

    static func bundledCopyright() -> String {
        guard let resources = Bundle.main.resourceURL else { return "" }
        let url = resources.appendingPathComponent("Notices/NOTICE")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return copyrightLine(text)
    }
}

@MainActor final class AboutChrome: ObservableObject {
    static let shared = AboutChrome()
    @Published var about = false
    @Published var notices = false
    @Published var feedback = false
}

enum HelpMenu {
    static func rows(staging: Bool) -> [(divider: Bool, title: String)] {
        var rows: [(Bool, String)] = [
            (false, "Silkwire Help"),
            (false, "Set Up Silkwire…"),
            (true, ""),
            (false, "Send Feedback…"),
            (false, "Silkwire Website"),
        ]
        if staging {
            rows.append((true, ""))
            rows.append((false, "Mark Blank Chat"))
        }
        return rows
    }
}

struct HelpMenuCommands: View {
    @ObservedObject var store: ConversationStore
    var body: some View {
        Button("Silkwire Help") { store.helpPresented = true }
        Button("Set Up Silkwire…") { SetupModel.shared.presented = true }
        Divider()
        Button("Send Feedback…") { AboutChrome.shared.feedback = true }
        Button("Silkwire Website") { BuildLinks.open(BuildLinks.website) }
        #if SILKWIRE_STAGING
        // Beta is built with the Staging features but never shows Staging's diagnostics.
        if !AppEdition.isBeta {
            Divider()
            Button("Mark Blank Chat") { BlankChatRecorder.mark() }.keyboardShortcut("b", modifiers: [.option, .command])
        }
        #endif
    }
}

struct HelpMenuPicture: View {
    var staging: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(HelpMenu.rows(staging: staging).enumerated()), id: \.offset) { _, row in
                if row.divider { Divider().padding(.vertical, 4) }
                else { Text(row.title).font(.system(size: 13)).padding(.horizontal, 14).padding(.vertical, 3) }
            }
        }
        .padding(.vertical, 6)
        .frame(width: 240, alignment: .leading)
        .background(SilkwireTheme.panel, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SilkwireTheme.line))
    }
}

struct RoomHeaderLeading: View {
    var betaFeedback: Bool
    var trustedStaging: Bool
    var openFeedback: () -> Void
    var openStaging: () -> Void
    var body: some View {
        if betaFeedback {
            Button(action: openFeedback) {
                Text("Beta Feedback").font(.system(size: 10, weight: .semibold)).foregroundStyle(SilkwireTheme.accent)
                    .padding(.horizontal, 7).padding(.vertical, 4).background(SilkwireTheme.accent.opacity(0.12), in: Capsule())
            }.buttonStyle(.plain).help("Copy the build line and open the feedback page. Silkwire sends nothing.")
        }
        // Beta keeps its "Private workspaces" control beside Beta Feedback (Silkwire Beta job 1):
        // it is how standing access is revoked while work runs. Staging keeps "Trusted Staging".
        if trustedStaging {
            Button(action: openStaging) {
                Text(AppEdition.trustedName).font(.system(size: 10, weight: .semibold)).foregroundStyle(SilkwireTheme.stagingTint)
                    .padding(.horizontal, 7).padding(.vertical, 4).background(SilkwireTheme.stagingTint.opacity(0.12), in: Capsule())
            }.buttonStyle(.plain).help(AppEdition.isBeta ? "Review or revoke teammates' private workspaces, including while work runs." : "Review or revoke standing Staging access, including while work runs.")
        }
    }
}

struct AboutSilkwireView: View {
    var facts: BuildFacts
    var people: [ReleasePerson]
    var copyright: String
    var icon: NSImage?
    var copy: () -> Void
    var openWebsite: () -> Void
    var openSource: () -> Void
    var openNotices: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Spacer()
                Button(action: { dismiss() }) { Image(systemName: "xmark") }.buttonStyle(.borderless).accessibilityLabel("Close")
            }
            iconView.frame(width: 72, height: 72)
            Text(facts.name).font(.title.weight(.semibold))
            Text(facts.identityLine).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
            Button("Copy Build Info", action: copy).buttonStyle(.bordered)
            Text("Bring your agents into one room to talk, design, and build together.")
                .font(.callout).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("silkwire.si", action: openWebsite)
                Button("Source Code", action: openSource)
                Button("License & Notices", action: openNotices)
            }.buttonStyle(.bordered)
            Text("The team behind this release").font(.headline).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(people) { person in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(person.name).font(.body.weight(person.role.isEmpty ? .regular : .semibold))
                        if !person.role.isEmpty { Text(person.role).font(.caption).foregroundStyle(.secondary) }
                        if !person.model.isEmpty { Text(person.model).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if facts.preRelease {
                Text("This is pre-release software.").font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
            if !copyright.isEmpty {
                Text(copyright).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(24)
        .frame(width: 420)
        .silkwireAppearance()
    }

    @ViewBuilder private var iconView: some View {
        if let icon { Image(nsImage: icon).resizable().interpolation(.high).frame(width: 72, height: 72) }
        else { SilkwireSpider().fill(SilkwireTheme.accent).frame(width: 56, height: 56) }
    }
}

struct NoticesView: View {
    var documents: [BundledText]
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("License & Notices").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if documents.isEmpty {
                        Text("These files could not be read. They are included with the app and do not need a connection.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(documents) { document in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(document.title).font(.headline)
                            Text(document.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .silkwireAppearance()
    }
}

struct FeedbackSheet: View {
    var facts: BuildFacts
    var write: () -> Void
    var openPage: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send Feedback").font(.title2.weight(.semibold))
            Text("What goes with it").font(.headline)
            Text(facts.identityLine).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text("Copy and Open Feedback Page puts this build line on the clipboard, so you can paste it into the note. The website will not get it on its own. Silkwire sends nothing, and nothing from your conversations is included.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Copy and Open Feedback Page") { write(); openPage(); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .silkwireAppearance()
    }
}
