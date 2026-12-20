import Foundation
import SwiftUI

/// What one teammate may do in the browser Silkwire runs. A missing level is Off.
/// Widening (Off → Allowed sites, or anything → Public web) waits for a confirm.
/// Narrowing applies at once.
enum AgentWebLevel: String, Codable, CaseIterable, Identifiable, Equatable {
    case off
    case allowed
    case publicWeb
    var id: String { rawValue }
    /// The words on the control and in the confirm. "Allowed sites" is the level the
    /// confirm names; the section around it says the list is the only set of sites.
    var title: String {
        switch self {
        case .off: return "Off"
        case .allowed: return "Allowed sites"
        case .publicWeb: return "Public web"
        }
    }
    var rank: Int {
        switch self {
        case .off: return 0
        case .allowed: return 1
        case .publicWeb: return 2
        }
    }
    /// A saved map wins. A library from before per-agent levels keeps today's grant:
    /// current teammates are Allowed sites when a site list is already saved, and Off
    /// when it isn't. Anyone absent from the saved map is Off, including a teammate added later.
    static func migrated(saved: [String: String]?, sitesEmpty: Bool, seats: [String]) -> [String: String] {
        if let saved { return saved }
        guard !sitesEmpty else { return [:] }
        return Dictionary(uniqueKeysWithValues: seats.map { ($0, AgentWebLevel.allowed.rawValue) })
    }
    static func parsed(_ raw: [String: String]) -> [String: AgentWebLevel] {
        Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in
            AgentWebLevel(rawValue: value).map { (key, $0) }
        })
    }
}

/// A widen that has been asked and not answered. The level stays where it was until Allow.
struct WebWidenConfirm: Equatable, Identifiable {
    var agent: String
    var name: String
    var level: AgentWebLevel
    var id: String { agent }
    /// Names the teammate and the level they would gain.
    var question: String { "Let \(name) use \(level.title)?" }
}

enum WebFenceKind: String, Equatable {
    case formSubmit
    case download
    case signIn
    case purchase
}

/// Public-web fences, and the purchase ask that applies at every level.
enum WebFence {
    static func isPurchase(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        if host == "paypal.com" || host.hasSuffix(".paypal.com") || host == "stripe.com" || host.hasSuffix(".stripe.com") { return true }
        let parts = pathAndQueryNames(url)
        return parts.contains { ["checkout", "cart", "buy", "payment", "payments", "purchase"].contains($0) }
    }
    static func isSignIn(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        if host == "accounts.google.com" || host == "appleid.apple.com" || host.hasSuffix(".appleid.apple.com") { return true }
        return pathAndQueryNames(url).contains { ["login", "signin", "sign-in", "oauth", "authorize", "auth"].contains($0) }
    }
    static func isDownload(mime: String?, disposition: String?, canShow: Bool) -> Bool {
        if disposition?.localizedCaseInsensitiveContains("attachment") == true { return true }
        if !canShow { return true }
        switch mime?.lowercased() {
        case "application/octet-stream", "application/zip", "application/x-apple-diskimage": return true
        default: return false
        }
    }
    /// Action-time ask. Purchases ask at every level that can browse. Forms and sign-ins
    /// ask only on Public web; Allowed sites keeps the hard block for those.
    static func classifyAction(method: String, isForm: Bool, url: URL?, reach: AgentWebLevel) -> WebFenceKind? {
        guard reach != .off, let url else { return nil }
        if isPurchase(url) { return .purchase }
        guard reach == .publicWeb else { return nil }
        if isForm || (method != "GET" && method != "HEAD") { return .formSubmit }
        if isSignIn(url) { return .signIn }
        return nil
    }
    /// Response-time ask. Downloads ask only on Public web.
    static func classifyResponse(mime: String?, disposition: String?, canShow: Bool, reach: AgentWebLevel) -> WebFenceKind? {
        guard reach == .publicWeb, isDownload(mime: mime, disposition: disposition, canShow: canShow) else { return nil }
        return .download
    }
    static func prompt(kind: WebFenceKind, name: String, url: URL) -> String {
        let site = url.host ?? url.absoluteString
        switch kind {
        case .purchase: return "Let \(name) open a cart or checkout page on \(site)? It could lead to spending your money."
        case .formSubmit: return "Let \(name) send a form to \(site)? Silkwire can't tell what the site will do with it."
        case .download: return "Let \(name) open a file \(site) sends as a download? Silkwire's own browser won't save it to this Mac."
        case .signIn: return "Let \(name) open a sign-in page on \(site)? It could lead into an account."
        }
    }
    /// The one web question Always Allow can cover: opening downloads from one exact https site.
    /// Forms, sign-ins and purchases always ask.
    static func offer(_ kind: WebFenceKind, url: URL, agent: String, project: (id: UUID, name: String)?) -> AlwaysAllowOffer? {
        guard kind == .download, let project, url.scheme?.lowercased() == "https", url.user == nil, let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let site = host + (url.port.map { ":\($0)" } ?? "")
        return AlwaysAllowOffer(agent: agent, projectID: project.id, projectName: project.name, kind: .webDownload, target: site, act: "open files \(site) sends as downloads, in Silkwire's own browser")
    }
    /// A new row stores the host. Blank and credentialed text is refused.
    static func normalizedNewSite(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048, !trimmed.contains(where: \.isWhitespace) else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate), url.user == nil, url.password == nil, let host = url.host?.lowercased(), !host.isEmpty, !host.contains(" ") else { return nil }
        return host
    }
    private static func pathAndQueryNames(_ url: URL) -> [String] {
        let path = url.path.lowercased().split(separator: "/").map(String.init)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map { $0.name.lowercased() } ?? []
        return path + query
    }
}

struct WebVisit: Codable, Equatable, Identifiable {
    var id: UUID
    var agent: String
    var site: String
    var at: Date
}

/// The library's allowed-website list, each teammate's level, the visit log, and the
/// one widen confirm. Narrowing writes through. Widening only writes on Allow.
@MainActor final class WebAccessCenter: ObservableObject {
    @Published private(set) var sites: [String]
    @Published private(set) var levels: [String: AgentWebLevel]
    @Published private(set) var visits: [WebVisit]
    @Published var pendingWiden: WebWidenConfirm?
    @Published var pendingFence: WebFencePrompt?
    var onPersist: (([String], [String: String]) -> Void)?
    var onTurnedOff: ((String) -> Void)?
    var nameOf: (String) -> String = { names[$0] ?? $0 }
    /// What the person chose Always Allow for, and a Project's name (AlwaysAllow.swift).
    var alwaysAllow: AlwaysAllowCenter?
    var projectName: ((UUID) -> String?)?
    private let directory: URL?
    private var inspectors: [String: [NativeWebInspector]] = [:]
    private var fenceWait: (UUID, CheckedContinuation<Bool, Never>)?
    static let visitLimit = 200

    init(directory: URL?, sites: [String], levels: [String: String]) {
        self.directory = directory
        self.sites = sites
        self.levels = AgentWebLevel.parsed(levels)
        self.visits = Self.loadVisits(directory)
    }
    func level(for agent: String) -> AgentWebLevel { levels[agent] ?? .off }
    var hostSet: Set<String> { Set(sites.map { $0.lowercased() }) }
    func inspectorPolicy(for agent: String, loopback: Bool = false, fileRoot: URL? = nil) -> NativeWebInspector.Policy {
        NativeWebInspector.Policy(hosts: hostSet, allowLoopbackHTTP: loopback, fileRoot: fileRoot, reach: level(for: agent))
    }
    /// True when the level changed immediately. False when a confirm is waiting, or the level was already there.
    /// Every seat, remote and OpenRouter teammates included (tools-for-every-seat-1): the level
    /// governs Silkwire's own browser, which runs their INSPECT_WEB requests too.
    @discardableResult func requestLevel(_ level: AgentWebLevel, agent: String, name: String) -> Bool {
        let current = self.level(for: agent)
        guard level != current else { return false }
        if level.rank > current.rank {
            pendingWiden = WebWidenConfirm(agent: agent, name: name, level: level)
            return false
        }
        if pendingWiden?.agent == agent { pendingWiden = nil }
        apply(level, agent: agent)
        return true
    }
    func confirmWiden() {
        guard let pending = pendingWiden else { return }
        pendingWiden = nil
        apply(pending.level, agent: pending.agent)
    }
    func cancelWiden() { pendingWiden = nil }
    func addSite(_ raw: String) {
        guard let site = WebFence.normalizedNewSite(raw), !sites.contains(site) else { return }
        sites.append(site)
        persist()
    }
    func removeSite(_ site: String) {
        let next = sites.filter { $0 != site }
        guard next != sites else { return }
        sites = next
        persist()
    }
    /// One site per line. Existing spelling is kept; nothing is lowercased here.
    func replaceSites(_ text: String) {
        var seen = Set<String>()
        var next: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let site = line.trimmingCharacters(in: .whitespaces)
            guard !site.isEmpty, site.count <= 2048, seen.insert(site).inserted else { continue }
            next.append(site)
        }
        guard next != sites else { return }
        sites = next
        persist()
    }
    func track(_ inspector: NativeWebInspector, agent: String) {
        inspectors[agent, default: []].append(inspector)
    }
    func untrack(_ inspector: NativeWebInspector, agent: String) {
        inspectors[agent]?.removeAll { $0 === inspector }
    }
    func recordVisit(agent: String, url: URL) {
        guard let site = url.host, url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http" else { return }
        visits.insert(WebVisit(id: UUID(), agent: agent, site: site, at: Date()), at: 0)
        if visits.count > Self.visitLimit { visits.removeLast(visits.count - Self.visitLimit) }
        saveVisits()
    }
    func answer(_ kind: WebFenceKind, url: URL, agent: String, project: UUID? = nil) async -> Bool {
        // Off in this build (AlwaysAllowKind.inUse): a download always asks, whatever is saved.
        let offer = alwaysAllow?.kinds.contains(.webDownload) != true ? nil : WebFence.offer(kind, url: url, agent: agent, project: project.flatMap { id in projectName?(id).map { (id, $0) } })
        if let offer, alwaysAllow?.allows(offer) == true { return true }
        if fenceWait != nil { return false }
        let id = UUID()
        let prompt = WebFencePrompt(id: id, agent: agent, name: nameOf(agent), kind: kind, url: url, question: WebFence.prompt(kind: kind, name: nameOf(agent), url: url), always: offer)
        pendingFence = prompt
        return await withCheckedContinuation { continuation in
            fenceWait = (id, continuation)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                guard self.fenceWait?.0 == id else { return }
                self.decideFence(false)
            }
        }
    }
    func decideFence(_ allow: Bool, always: Bool = false) {
        if allow, always, fenceWait != nil, let offer = pendingFence?.always { alwaysAllow?.add(offer) }
        pendingFence = nil
        guard let wait = fenceWait else { return }
        fenceWait = nil
        wait.1.resume(returning: allow)
    }
    private func apply(_ level: AgentWebLevel, agent: String) {
        levels[agent] = level
        if level == .off {
            inspectors[agent]?.forEach { $0.stop() }
            inspectors[agent] = []
            onTurnedOff?(agent)
        }
        persist()
    }
    private func persist() {
        onPersist?(sites, Dictionary(uniqueKeysWithValues: levels.map { ($0.key, $0.value.rawValue) }))
    }
    private var visitsFile: URL? { directory?.appendingPathComponent("Web Visits/visits.json") }
    private static func loadVisits(_ directory: URL?) -> [WebVisit] {
        guard let directory, let data = try? Data(contentsOf: directory.appendingPathComponent("Web Visits/visits.json")),
              let saved = try? JSONDecoder().decode([WebVisit].self, from: data) else { return [] }
        return saved
    }
    private func saveVisits() {
        guard let file = visitsFile else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(visits).write(to: file, options: .atomic)
    }
}

struct WebFencePrompt: Equatable, Identifiable {
    var id: UUID
    var agent: String
    var name: String
    var kind: WebFenceKind
    var url: URL
    var question: String
    var always: AlwaysAllowOffer? = nil
    /// The page's address without anything after "?", which can hold private values.
    var address: String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.query = nil; parts?.fragment = nil; parts?.user = nil; parts?.password = nil
        return parts?.string ?? url.host ?? ""
    }
}

/// The ask above the composer. The same decision is on the Permissions page.
struct WebFenceStrip: View {
    @ObservedObject var center: WebAccessCenter
    var body: some View {
        if let pending = center.pendingFence {
            AskLayout(question: pending.question, name: pending.name, detail: pending.address, detailWord: "address", offersAlways: pending.always != nil) { center.decideFence($0, always: $1) }
                .id(pending.id)
            .padding(10)
            .background(SilkwireTheme.wash(0.05), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SilkwireTheme.line))
            .accessibilityIdentifier("web.fence.ask")
        }
    }
}

/// Settings › Permissions. Card headings only: the page title is the card page's.
struct AllowedWebsitesSection: View {
    @ObservedObject var center: WebAccessCenter
    @State private var draft = ""
    @State private var adding = ""
    var body: some View {
        SettingsGroup("Allowed websites", footer: "One site per line, the same for every teammate. This is Silkwire's own private browser. It can't control a browser an outside agent runs on its own.") {
            TextEditor(text: $draft)
                .font(.system(.callout, design: .monospaced))
                .frame(minHeight: 72)
                .accessibilityLabel("Allowed websites, one site per line")
            HStack {
                Button("Save list") { center.replaceSites(draft); draft = center.sites.joined(separator: "\n") }
                    .disabled(draft == center.sites.joined(separator: "\n"))
                TextField("example.com", text: $adding)
                    .accessibilityLabel("Website to add")
                Button("Add") {
                    center.addSite(adding)
                    adding = ""
                    draft = center.sites.joined(separator: "\n")
                }.disabled(WebFence.normalizedNewSite(adding) == nil)
            }
            ForEach(center.sites, id: \.self) { site in
                HStack {
                    Text(site).font(.system(.callout, design: .monospaced))
                    Spacer()
                    Button("Remove") {
                        center.removeSite(site)
                        draft = center.sites.joined(separator: "\n")
                    }.accessibilityLabel("Remove \(site)")
                }
            }
        }
        .onAppear { draft = center.sites.joined(separator: "\n") }
    }
}

/// One web-access level chip. The chosen level is filled purple; the others are outlined.
/// Pressing it is the same `requestLevel` call as before.
private struct WebLevelButton: View {
    let title: String
    let inEffect: Bool
    let label: String
    let identifier: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13.5, weight: inEffect ? .semibold : .regular))
                .foregroundStyle(inEffect ? Color.white : SettingsInk.ink2)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(inEffect ? SettingsInk.permissionFill : Color.clear, in: Capsule())
                .overlay(Capsule().strokeBorder(inEffect ? Color.clear : SettingsInk.line2, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(inEffect ? .isSelected : [])
    }
}

struct WebAccessLevelsSection: View {
    @ObservedObject var center: WebAccessCenter
    var seats: [String]
    var body: some View {
        SettingsGroup("Web access", footer: "Silkwire's own private browser, for every teammate. Remote teammates' own gateways may have web tools of their own; these choices cover what Silkwire runs for them. Off, Allowed sites, or Public web. New teammates start Off. Widening asks first. Narrowing applies at once.") {
            if let pending = center.pendingFence {
                AskLayout(question: pending.question, name: pending.name, detail: pending.address, detailWord: "address", offersAlways: pending.always != nil) { center.decideFence($0, always: $1) }
                    .id(pending.id)
            }
            ForEach(seats, id: \.self) { agent in
                let display = names[agent] ?? agent
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            TeammateLogoAvatar(agent: agent, name: display, size: TeammateLogoAvatar.settingsRow)
                            Text(display).font(.system(size: 14.5, weight: .medium)).foregroundStyle(SilkwireTheme.identity(display))
                            Spacer(minLength: 8)
                            ForEach(AgentWebLevel.allCases, id: \.id) { level in
                                WebLevelButton(
                                    title: level.title,
                                    inEffect: center.level(for: agent) == level,
                                    label: "\(display) web access \(level.title)",
                                    identifier: "web.level.\(agent).\(level.rawValue)",
                                    action: { center.requestLevel(level, agent: agent, name: display) }
                                )
                            }
                        }
                        if center.pendingWiden?.agent == agent, let pending = center.pendingWiden {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(pending.question).font(.callout.weight(.semibold))
                                    .accessibilityIdentifier("web.widen.confirm")
                                    .accessibilityLabel(pending.question)
                                Text("This widens \(pending.name)'s web access to \(pending.level.title). Nothing changes until you allow it.").font(.caption).foregroundStyle(.secondary)
                                HStack {
                                    Button("Allow") { center.confirmWiden() }.accessibilityIdentifier("web.widen.allow")
                                    Button("Cancel") { center.cancelWiden() }.accessibilityIdentifier("web.widen.cancel")
                                }
                            }
                        }
                    }
            }
            if seats.isEmpty { Text("No teammates yet.").foregroundStyle(.secondary) }
        }
    }
}

struct WebVisitsSection: View {
    @ObservedObject var center: WebAccessCenter
    var body: some View {
        SettingsGroup("Web visits") {
            if center.visits.isEmpty { Text("No web visits yet.").foregroundStyle(.secondary) }
            PagedRows(name: "web visits", items: center.visits, recent: center.visits.count >= WebAccessCenter.visitLimit ? center.visits.count : nil) { visit in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(visit.at.formatted(date: .abbreviated, time: .standard)).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
                    Text("\(names[visit.agent] ?? visit.agent) · \(visit.site)").font(.callout).lineLimit(1)
                    Spacer()
                }
            }
            Text("Each visit Silkwire's browser starts is listed here with the teammate, the site and the time.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
