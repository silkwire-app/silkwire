import Foundation
import SwiftUI

/// The only kinds of action Always Allow could ever cover (Jason, Dec 11), and in this build none is
/// in use: see `inUse`. Anything else on the ask-first
/// list always asks: passwords and keys, purchases, messages, the stable app, deleting, GitHub
/// merges and deletions, publishing, and the person's own rules. A saved entry of any other kind
/// means nothing: `AlwaysAllowCenter.allows` is only ever asked about these.
enum AlwaysAllowKind: String, CaseIterable {
    /// Restart (or reload) one exactly named service on one server.
    case restartService = "restart-service"
    /// Open a file one site sends as a download, in Silkwire's own private browser.
    case webDownload = "web-download"

    /// What Always Allow covers now: nothing, so every question has two answers and a saved entry is
    /// ignored. A restart can't be in it: the saved target doesn't tell a person's own service from a
    /// system one of the same name, and "staging" in a name doesn't prove a restart is safe. A
    /// download can't until its question has been tested from a real page.
    static let inUse: Set<AlwaysAllowKind> = []
}

/// What the Always Allow button would save: one teammate, one project, one kind, one target.
struct AlwaysAllowOffer: Equatable {
    var agent: String
    var projectID: UUID
    var projectName: String
    var kind: AlwaysAllowKind
    /// Compared exactly. For a restart: the verb, tool, service and server.
    var target: String
    /// Completes "Let Eve …", for Settings.
    var act: String
}

/// One saved Always Allow, in this library's settings.
struct AlwaysAllowed: Codable, Equatable, Identifiable {
    var id = UUID()
    var agent: String
    var projectID: UUID
    var projectName: String
    var kind: String
    var target: String
    var act: String
    var at = Date()
}

/// Every Always Allow in this library. It is read at the moment of each decision, so Remove takes
/// effect at once.
@MainActor final class AlwaysAllowCenter: ObservableObject {
    @Published private(set) var entries: [AlwaysAllowed]
    var onPersist: (([AlwaysAllowed]) -> Void)?
    /// The kinds this center acts on. The app never names any; tests do, to keep the rest of this honest.
    let kinds: Set<AlwaysAllowKind>
    init(_ saved: [AlwaysAllowed] = [], using kinds: Set<AlwaysAllowKind> = AlwaysAllowKind.inUse) { entries = saved; self.kinds = kinds }
    /// The decision. A kind that isn't in use is never allowed, whatever is saved.
    func allows(_ offer: AlwaysAllowOffer) -> Bool {
        kinds.contains(offer.kind) && entries.contains { AlwaysAllowKind(rawValue: $0.kind) == offer.kind && $0.agent == offer.agent && $0.projectID == offer.projectID && $0.target == offer.target }
    }
    func add(_ offer: AlwaysAllowOffer) {
        guard kinds.contains(offer.kind), !allows(offer) else { return }
        entries.append(AlwaysAllowed(agent: offer.agent, projectID: offer.projectID, projectName: offer.projectName, kind: offer.kind.rawValue, target: offer.target, act: offer.act))
        onPersist?(entries)
    }
    func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
        onPersist?(entries)
    }
}

/// A command that does exactly one thing: restart one named test service on one server, through the
/// agents' own key. Every character and option has to be one listed here; anything else, however
/// harmless it looks, is not this, and the question offers only Deny and Allow Once.
struct ServiceRestart: Equatable {
    var verb: String      // restart, reload
    var tool: String      // systemctl, service, pm2, supervisorctl, docker
    var service: String
    var server: String    // user@host, with :port when given
    var target: String { [verb, tool, service, server].joined(separator: " ") }
    var act: String { "\(verb) the service “\(service)” on \(server)" }

    static func parse(_ command: String, agentKey: String?) -> ServiceRestart? {
        guard let agentKey, var words = plainWords(command), words.first == "ssh" else { return nil }
        words.removeFirst()
        var port: String?, usesKey = false
        while let option = words.first, option.hasPrefix("-") {
            words.removeFirst()
            switch option {
            case "-T", "-q": continue
            case "-i":
                guard let key = words.first, ComputerRequest.expand(key) == agentKey, !usesKey else { return nil }
                usesKey = true; words.removeFirst()
            case "-p":
                guard let value = words.first, matches(value, "[0-9]{1,5}"), port == nil else { return nil }
                port = value; words.removeFirst()
            case "-o":
                guard let value = words.first, matches(value, "BatchMode=yes|ConnectTimeout=[0-9]{1,3}|IdentitiesOnly=yes") else { return nil }
                words.removeFirst()
            default: return nil
            }
        }
        guard usesKey, let host = words.first, matches(host, "[A-Za-z0-9_][A-Za-z0-9_.-]*@[A-Za-z0-9][A-Za-z0-9.-]*") else { return nil }
        // ssh joins the rest with spaces and the server's shell splits it again.
        guard var remote = plainWords(words.dropFirst().joined(separator: " ")) else { return nil }
        if remote.first == "sudo" { remote.removeFirst(); if remote.first == "-n" { remote.removeFirst() } }
        guard let tool = remote.first else { return nil }
        remote.removeFirst()
        let verb: String, service: String
        switch tool {
        case "systemctl":
            if remote.first == "--user" { remote.removeFirst() }
            guard remote.count == 2 else { return nil }; (verb, service) = (remote[0], remote[1])
        case "service":
            guard remote.count == 2 else { return nil }; (verb, service) = (remote[1], remote[0])
        case "pm2", "supervisorctl", "docker":
            guard remote.count == 2 else { return nil }; (verb, service) = (remote[0], remote[1])
            // A dot could make this a file pm2 would run, not a service it knows.
            if tool == "pm2", service.contains(".") { return nil }
        default: return nil
        }
        guard ["restart", "reload"].contains(verb), verb == "restart" || ["systemctl", "service", "pm2"].contains(tool),
              matches(service, "[A-Za-z][A-Za-z0-9_.@-]{0,80}"), service.lowercased() != "all" else { return nil }
        let server = host + (port.map { ":" + $0 } ?? "")
        // Only a service whose own name says it is a test one: a test server can share a machine, and
        // a web server or a database, with the real site. Production and databases always ask.
        func names(_ words: String, in text: String) -> Bool { text.range(of: "(?i)(^|[^a-z])(\(words))([^a-z]|$)", options: .regularExpression) != nil }
        guard names("test|testing|staging|stage|dev|development|preview|sandbox|demo", in: service), !names("prod|production|live", in: service + " " + server),
              service.range(of: "(?i)(postgres|mysql|maria|mongo|redis|sql|database|(^|[^a-z])db([^a-z]|$))", options: .regularExpression) == nil else { return nil }
        return ServiceRestart(verb: verb, tool: tool, service: service, server: server)
    }
    private static func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: "^(" + pattern + ")$", options: .regularExpression) != nil && !text.contains("\n") }
    /// Words of a command with no shell syntax in it at all beyond plain quotes, or nil.
    private static func plainWords(_ text: String) -> [String]? {
        var words: [String] = [], word = "", inside = false, quote: Character?
        for character in text.trimmingCharacters(in: .whitespaces) {
            guard character.isASCII, character.isLetter || character.isNumber || " ._@:/=-+'\"~".contains(character) else { return nil }
            if let open = quote { if character == open { quote = nil } else { word.append(character) }; continue }
            switch character {
            case "'", "\"": quote = character; inside = true
            case " ": if inside { words.append(word) }; word = ""; inside = false
            default: word.append(character); inside = true
            }
        }
        guard quote == nil else { return nil }
        if inside { words.append(word) }
        return words.isEmpty ? nil : words
    }
}

/// The three answers, wherever Silkwire asks about a teammate's action.
enum AskWords {
    static let deny = "Deny", once = "Allow Once", always = "Always Allow"
    static func small(name: String, always: Bool) -> String {
        "Allow this request one time." + (always ? " Always Allow is for future jobs by \(name) in this project. You can change this in Settings." : "")
    }
}

/// The buttons, in Jason's order. Always Allow is there only when the question offers it.
struct AskButtons: View {
    var offersAlways: Bool
    var answer: (_ allow: Bool, _ always: Bool) -> Void
    var body: some View {
        HStack(spacing: 8) {
            Button(AskWords.deny) { answer(false, false) }.accessibilityIdentifier("ask.deny")
            Button(AskWords.once) { answer(true, false) }.buttonStyle(.borderedProminent).tint(.orange).accessibilityIdentifier("ask.once")
            if offersAlways { Button(AskWords.always) { answer(true, true) }.accessibilityIdentifier("ask.always") }
        }.fixedSize()
    }
}

/// How every question about a teammate's action looks: the sentence, what the answers cover, the
/// command folded away (closed until asked for), then the buttons.
struct AskLayout: View {
    var question: String
    var name: String
    var detail = ""
    var detailWord = "command"
    var offersAlways: Bool
    var answer: (_ allow: Bool, _ always: Bool) -> Void
    @State private var showing = false
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange).padding(.top, 1).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(question).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Text(AskWords.small(name: name, always: offersAlways)).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !detail.isEmpty {
                    Button { showing.toggle() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showing ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
                            Text((showing ? "Hide " : "Show ") + detailWord)
                        }.font(.system(size: 11)).foregroundStyle(.secondary).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("ask.detail")
                    if showing {
                        Text(detail).font(.system(size: 10.5, design: .monospaced)).textSelection(.enabled).lineLimit(12).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(6).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                AskButtons(offersAlways: offersAlways, answer: answer).padding(.top, 3)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 4)
    }
}

struct AskQuestionView: View {
    let approval: ComputerApproval
    let center: ComputerControlCenter
    var body: some View {
        AskLayout(question: approval.question, name: names[approval.agent] ?? approval.agent, detail: approval.detail, detailWord: approval.isCommand ? "command" : "details",
                  offersAlways: approval.always != nil) { allow, always in center.resolve(approval.id, allow: allow, always: always) }
    }
}

/// Settings › Permissions: every Always Allow, each with Remove.
struct AlwaysAllowedSection: View {
    @ObservedObject var center: AlwaysAllowCenter
    /// Nothing can be added and nothing is saved: there is nothing to show.
    static func shows(_ center: AlwaysAllowCenter) -> Bool { !center.kinds.isEmpty || !center.entries.isEmpty }
    var body: some View {
        if Self.shows(center) { list }
    }
    private var list: some View {
        SettingsGroup("Always allowed", footer: "Things you chose Always Allow for: one teammate, one project, one thing. Remove takes effect at once, and Silkwire asks again. Passwords, purchases, messages, deleting, the stable app, GitHub merges and publishing can never be on this list.") {
            if center.entries.isEmpty { Text("Nothing is always allowed.").foregroundStyle(.secondary) }
            ForEach(center.entries) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(names[entry.agent] ?? entry.agent) may \(entry.act)").font(.callout)
                        Text("In \(entry.projectName) · since \(entry.at.formatted(date: .abbreviated, time: .shortened))" + (AlwaysAllowKind(rawValue: entry.kind).map(center.kinds.contains) == true ? "" : " · not used: this always asks")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Remove") { center.remove(entry.id) }
                        .accessibilityLabel("Remove: \(names[entry.agent] ?? entry.agent) may \(entry.act) in \(entry.projectName)")
                        .accessibilityIdentifier("always.remove." + entry.id.uuidString)
                }
            }
        }
    }
}
