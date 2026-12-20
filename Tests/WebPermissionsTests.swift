import AppKit
import Darwin
import Foundation
import Network
import Security
import SwiftUI

// Web permissions (Jason, Nov 30): widening asks and names the teammate; Cancel leaves the
// old level; narrowing applies with no confirm. Section headings stay smaller than the
// page title another build adds. Synthetic only: no network, no install.
@main struct WebPermissionsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name))
        }
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) } }
        func ax(_ node: NSObject, _ key: String) -> String? {
            guard node.responds(to: NSSelectorFromString(key)) else { return nil }
            return node.value(forKey: key) as? String
        }
        func spoken(_ element: Any) -> String? {
            let object = element as AnyObject
            guard let node = element as? NSObject else { return nil }
            let bits: [String?] = [
                object.accessibilityLabel?() ?? nil,
                object.accessibilityTitle?() ?? nil,
                ax(node, "accessibilityLabel"),
                ax(node, "accessibilityTitle"),
                ax(node, "accessibilityValue"),
                ax(node, "accessibilityIdentifier"),
            ]
            let text = bits.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            return text.isEmpty ? nil : text
        }
        func children(_ node: NSObject) -> [NSObject] {
            let object = node as AnyObject
            if let kids = (object.accessibilityChildren?() ?? nil) as? [NSObject] { return kids }
            guard node.responds(to: NSSelectorFromString("accessibilityChildren")) else { return [] }
            return (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? []
        }
        func walk(_ node: NSObject, _ visit: (NSObject) -> Void) {
            visit(node)
            for child in children(node) { walk(child, visit) }
        }
        func find(_ root: NSObject, where match: (NSObject) -> Bool) -> NSObject? {
            if match(root) { return root }
            for child in children(root) { if let found = find(child, where: match) { return found } }
            return nil
        }
        func press(_ node: NSObject) { _ = node.perform(NSSelectorFromString("accessibilityPerformPress")) }
        func visibleText(_ root: NSView) -> String {
            var parts: [String] = []
            walk(root) { node in if let text = spoken(node) { parts.append(text) } }
            func views(_ view: NSView) {
                if let button = view as? NSButton, !button.title.isEmpty { parts.append(button.title) }
                if let field = view as? NSTextField, !field.stringValue.isEmpty { parts.append(field.stringValue) }
                view.subviews.forEach(views)
            }
            views(root)
            return parts.joined(separator: "\n")
        }

        // MARK: Levels, confirm, list, fences
        let legacy = AgentWebLevel.migrated(saved: nil, sitesEmpty: false, seats: ["claude", "codex"])
        check(legacy["claude"] == AgentWebLevel.allowed.rawValue && legacy["codex"] == AgentWebLevel.allowed.rawValue, "a saved site list keeps current teammates on Allowed sites")
        check(AgentWebLevel.migrated(saved: nil, sitesEmpty: true, seats: ["claude"]).isEmpty, "no saved sites: nobody is granted web")
        let explicit = AgentWebLevel.migrated(saved: ["claude": "publicWeb"], sitesEmpty: false, seats: ["claude", "codex"])
        let center = WebAccessCenter(directory: nil, sites: ["Mixed.example.invalid", "other.example.invalid"], levels: explicit)
        check(center.level(for: "claude") == .publicWeb && center.level(for: "codex") == .off && center.level(for: "ada") == .off, "a new teammate starts Off, and an unlisted teammate stays Off")
        check(center.sites == ["Mixed.example.invalid", "other.example.invalid"], "existing saved sites keep their spelling and order")
        var persisted: [String]?
        center.onPersist = { sites, _ in persisted = sites }
        center.replaceSites("Mixed.example.invalid\nother.example.invalid\n")
        check(persisted == nil, "saving the same lines does not rewrite the list")
        center.addSite("HTTPS://Added.Example/docs")
        check(persisted == ["Mixed.example.invalid", "other.example.invalid", "added.example"], "add stores the host and leaves earlier lines alone")
        center.removeSite("other.example.invalid")
        check(persisted == ["Mixed.example.invalid", "added.example"], "remove drops that site only")
        check(WebFence.normalizedNewSite("not a host") == nil && WebFence.normalizedNewSite("https://user:secret@example.com") == nil, "a blank-word line and a URL with a password are refused")

        let choice = WebAccessCenter(directory: nil, sites: ["example.com"], levels: [:])
        check(choice.requestLevel(.allowed, agent: "claude", name: "Claude") == false && choice.pendingWiden?.question == "Let Claude use Allowed sites?" && choice.level(for: "claude") == .off, "Off to Allowed sites asks and names Claude, and does not change the level yet")
        choice.cancelWiden()
        check(choice.pendingWiden == nil && choice.level(for: "claude") == .off, "cancel leaves Off")
        check(choice.requestLevel(.publicWeb, agent: "claude", name: "Claude") == false && choice.pendingWiden?.question == "Let Claude use Public web?" && choice.level(for: "claude") == .off, "Off to Public web asks and names Claude and the new level")
        choice.confirmWiden()
        check(choice.level(for: "claude") == .publicWeb && choice.pendingWiden == nil, "allow applies Public web")
        check(choice.requestLevel(.allowed, agent: "claude", name: "Claude") && choice.pendingWiden == nil && choice.level(for: "claude") == .allowed, "Public web to Allowed sites does not ask")
        check(choice.requestLevel(.off, agent: "claude", name: "Claude") && choice.pendingWiden == nil && choice.level(for: "claude") == .off, "Allowed sites to Off does not ask")
        check(choice.requestLevel(.allowed, agent: "codex", name: "Codex") == false && choice.level(for: "claude") == .off && choice.pendingWiden?.name == "Codex", "a widen for Codex does not change Claude")
        choice.cancelWiden()

        let inspector = NativeWebInspector(policy: choice.inspectorPolicy(for: "claude"))
        choice.track(inspector, agent: "claude")
        _ = choice.requestLevel(.allowed, agent: "claude", name: "Claude")
        choice.confirmWiden()
        check(choice.requestLevel(.off, agent: "claude", name: "Claude") && inspector.stopped, "turning web Off stops the visit that is open")

        let allowed = NativeWebInspector.Policy(hosts: ["one.example"], reach: .allowed)
        let pub = NativeWebInspector.Policy(hosts: [], reach: .publicWeb)
        let off = NativeWebInspector.Policy(reach: .off)
        check((try? NativeWebInspector.validate("https://one.example/a", policy: allowed)) != nil, "Allowed sites accepts a listed host")
        check((try? NativeWebInspector.validate("https://two.example/", policy: allowed)) == nil, "Allowed sites blocks a redirect off the list")
        check((try? NativeWebInspector.validate("https://two.example/docs", policy: pub)) != nil, "Public web accepts another https site")
        check((try? NativeWebInspector.validate("http://two.example/", policy: pub)) == nil && (try? NativeWebInspector.validate("https://user:pw@two.example/", policy: pub)) == nil, "Public web stays on https with no password in the URL")
        check((try? NativeWebInspector.validate("https://one.example/", policy: off)) == nil, "Off accepts no site")
        check((try? NativeWebInspector.validate("http://127.0.0.1/", policy: .init(hosts: ["127.0.0.1"], allowLoopbackHTTP: true))) != nil, "the synthetic loopback fixture still validates")
        let purchase = URL(string: "https://shop.example/checkout")!
        let comment = URL(string: "https://one.example/comment")!
        check(WebFence.classifyAction(method: "GET", isForm: false, url: purchase, reach: .allowed) == .purchase, "a purchase asks even on Allowed sites")
        check(WebFence.classifyAction(method: "GET", isForm: false, url: purchase, reach: .publicWeb) == .purchase, "a purchase asks on Public web")
        check(WebFence.classifyAction(method: "POST", isForm: true, url: comment, reach: .allowed) == nil, "Allowed sites still hard-blocks a form instead of treating it as an ask")
        check(WebFence.classifyAction(method: "POST", isForm: true, url: comment, reach: .publicWeb) == .formSubmit, "Public web asks before a form submit")
        check(WebFence.classifyAction(method: "GET", isForm: false, url: URL(string: "https://accounts.google.com/signin")!, reach: .publicWeb) == .signIn, "Public web asks before a sign-in")
        check(WebFence.classifyResponse(mime: "application/zip", disposition: nil, canShow: true, reach: .publicWeb) == .download, "Public web asks before a download")
        check(WebFence.classifyResponse(mime: "application/zip", disposition: nil, canShow: true, reach: .allowed) == nil, "Allowed sites does not turn a download into a public-web ask")
        check(NativeWebInspector.guardScript.contains("form submit") && !NativeWebInspector.publicWebGuardScript.contains("preventDefault"), "Allowed sites still blocks a form in the page; Public web lets that navigation reach the ask")
        check(!WebFence.isPurchase(URL(string: "https://example.com/cartoon")!), "cartoon is not a cart")
        check(WebFence.prompt(kind: .purchase, name: "Claude", url: purchase) == "Let Claude open a cart or checkout page on shop.example? It could lead to spending your money.", "the purchase ask names the teammate")
        let log = WebAccessCenter(directory: nil, sites: [], levels: [:])
        log.recordVisit(agent: "claude", url: URL(string: "https://one.example/docs")!)
        log.recordVisit(agent: "claude", url: URL(string: "about:blank")!)
        check(log.visits.count == 1 && log.visits[0].agent == "claude" && log.visits[0].site == "one.example", "a visit log records the teammate and the site, and skips about:blank")

        let round = try JSONDecoder().decode(WorkspacePreferences.self, from: JSONSerialization.data(withJSONObject: ["webInspectionSites": ["Mixed.example.invalid", "other.example.invalid"]]))
        check(round.webInspectionSites == ["Mixed.example.invalid", "other.example.invalid"] && round.agentWebLevels == nil, "a list saved before this change still has no per-teammate map")
        var roundEdit = round
        roundEdit.agentWebLevels = ["claude": "off"]
        let encoded = try JSONDecoder().decode(WorkspacePreferences.self, from: JSONEncoder().encode(roundEdit))
        check(encoded.webInspectionSites == round.webInspectionSites && encoded.agentWebLevels == ["claude": "off"], "saving a level keeps the site list exactly")
        let freshJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(WorkspacePreferences())) as? [String: Any]
        check(freshJSON?["agentWebLevels"] == nil, "a new library omits the level map until it is saved")

        let page = try String(contentsOfFile: "Sources/Silkwire/AgentWebAccess.swift", encoding: .utf8)
        check(page.contains("SettingsGroup(\"Allowed websites\"") && page.contains("SettingsGroup(\"Web access\"") && page.contains("SettingsGroup(\"Web visits\")"), "new headings are card headings, the same kind as Ask me first")
        check(!page.contains("size: 26") && !page.contains(".largeTitle") && !page.contains("navigationTitle"), "this page adds no page title")
        let settings = try String(contentsOfFile: "Sources/Silkwire/MemorySettings.swift", encoding: .utf8)
        check(!settings.contains("Text(\"Permissions\")"), "Permissions does not get a second title from this change")
        check((try? NativeWebInspector.validate("https://127.0.0.1:9/", policy: .init(reach: .publicWeb))) == nil, "Public web still refuses a loopback port unless a synthetic test asks")

        // MARK: An open visit, then Off
        let openPage = """
        <!doctype html><html><head><title>Open visit</title><link rel="icon" href="data:,"></head><body>
        <p id="status">open</p>
        <img src="/opened" alt="">
        <script>setTimeout(function () { location.href = "/next"; }, 4000);</script>
        </body></html>
        """
        let openSite = try RecordingHTTP(page: openPage)
        let openCenter = WebAccessCenter(directory: nil, sites: ["127.0.0.1"], levels: ["claude": "allowed"])
        let openURL = URL(string: "http://127.0.0.1:\(openSite.port)/")!
        let openInspector = NativeWebInspector(policy: openCenter.inspectorPolicy(for: "claude", loopback: true))
        openInspector.livePolicy = { openCenter.inspectorPolicy(for: "claude", loopback: true) }
        openCenter.track(openInspector, agent: "claude")
        let openVisit = Task { @MainActor in try await openInspector.inspect(openURL, steps: [["wait": 5000]]) }
        var openSeen = false
        for _ in 0..<160 {
            if openSite.requests.contains(where: { $0.hasPrefix("GET /opened ") }) { openSeen = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        if !openSeen { print("open requests: \(openSite.requests)") }
        check(openSeen, "an inspector is open on an allowed site")
        try await Task.sleep(for: .milliseconds(200))
        let openBefore = openSite.requests
        check(openCenter.requestLevel(.off, agent: "claude", name: "Claude") && openInspector.stopped && openCenter.level(for: "claude") == .off, "setting that teammate to Off stops the open visit")
        _ = try? await openVisit.value
        var nextRefused = false
        do { _ = try await openInspector.inspect(URL(string: "http://127.0.0.1:\(openSite.port)/next")!, steps: []) }
        catch { nextRefused = error.localizedDescription.contains("turned off") || error.localizedDescription.contains("Web access is off") }
        try await Task.sleep(for: .milliseconds(600))
        check(nextRefused && !openSite.requests.contains { $0.contains("/next") } && openSite.requests == openBefore, "the next navigation is refused and nothing more loads")

        // MARK: Open asks, on a page that records every request
        let askPage = """
        <!doctype html><html><head><title>Ask recorder</title><link rel="icon" href="data:,"></head><body>
        <form id="inquiry" method="post" action="/submit"><input id="name" name="name" value="Synthetic"><button id="submit" type="submit">Send</button></form>
        </body></html>
        """
        let askSite = try RecordingHTTPS(page: askPage)
        let askURL = URL(string: "https://127.0.0.1:\(askSite.port)/")!
        let askCenter = WebAccessCenter(directory: nil, sites: ["listed.example.invalid"], levels: ["claude": "allowed"])
        askCenter.nameOf = { $0 == "claude" ? "Claude" : $0 }
        func askPolicy() -> NativeWebInspector.Policy {
            var policy = askCenter.inspectorPolicy(for: "claude")
            policy.allowLoopbackHTTPS = true
            return policy
        }
        func attemptAskVisit() async -> String {
            let inspector = NativeWebInspector(policy: askPolicy())
            inspector.livePolicy = { askPolicy() }
            inspector.loopbackTrust = { _ in true }
            do { _ = try await inspector.inspect(askURL, steps: []); return "loaded" }
            catch { return error.localizedDescription }
        }
        check(askCenter.requestLevel(.publicWeb, agent: "claude", name: "Claude") == false && askCenter.pendingWiden?.question == "Let Claude use Public web?" && askCenter.level(for: "claude") == .allowed, "Let Claude use Public web? is open and Claude is still on Allowed sites")
        let whileOpen = await attemptAskVisit()
        if !whileOpen.contains("Only approved sites") { print("while confirm open: \(whileOpen)") }
        check(whileOpen.contains("Only approved sites") && askSite.requests.isEmpty, "while that confirm is open, an off-list visit is refused and the page receives nothing")
        askCenter.cancelWiden()
        let afterCancel = await attemptAskVisit()
        if !afterCancel.contains("Only approved sites") { print("after cancel: \(afterCancel)") }
        check(askCenter.pendingWiden == nil && askCenter.level(for: "claude") == .allowed && afterCancel.contains("Only approved sites") && askSite.requests.isEmpty, "after Cancel, the off-list visit is still refused")
        check(askCenter.requestLevel(.publicWeb, agent: "claude", name: "Claude") == false, "Public web asks again")
        askCenter.confirmWiden()
        check(askCenter.level(for: "claude") == .publicWeb && askCenter.pendingWiden == nil && askSite.requests.isEmpty, "only Allow changes the level, and allowing Public web alone sends nothing")
        let formInspector = NativeWebInspector(policy: askPolicy())
        formInspector.livePolicy = { askPolicy() }
        formInspector.loopbackTrust = { _ in true }
        formInspector.ask = { kind, url in await askCenter.answer(kind, url: url, agent: "claude") }
        let formVisit = Task { @MainActor in try await formInspector.inspect(askURL, steps: [["click": "#submit"]]) }
        var formLoaded = false
        for _ in 0..<160 {
            if askSite.requests.contains(where: { $0.hasPrefix("GET / ") }) { formLoaded = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        if !formLoaded { print("form load requests: \(askSite.requests)") }
        check(formLoaded && !askSite.requests.contains { $0.hasPrefix("POST ") || $0.contains("/submit") }, "the page loads, and allowing Public web alone never sends a form")
        var formAsk: WebFencePrompt?
        for _ in 0..<200 {
            if let pending = askCenter.pendingFence { formAsk = pending; break }
            if formVisit.isCancelled { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let duringAsk = askSite.requests
        if formAsk == nil { print("form ask missing; requests: \(duringAsk)") }
        check(formAsk?.kind == .formSubmit && formAsk?.question == "Let Claude send a form to 127.0.0.1? Silkwire can't tell what the site will do with it." && !duringAsk.contains { $0.hasPrefix("POST ") || $0.contains("/submit") }, "while the form ask is open, the page receives no form")
        askCenter.decideFence(false)
        _ = try? await formVisit.value
        try await Task.sleep(for: .milliseconds(400))
        check(askCenter.pendingFence == nil && askSite.requests == duringAsk && !askSite.requests.contains { $0.hasPrefix("POST ") || $0.contains("/submit") }, "after Cancel, the page still receives no form")

        // MARK: The control on screen
        let ui = WebAccessCenter(directory: nil, sites: ["example.com"], levels: [:])
        let host = NSHostingView(rootView: Form {
            AllowedWebsitesSection(center: ui)
            WebAccessLevelsSection(center: ui, seats: ["claude"])
            WebVisitsSection(center: ui)
        }.formStyle(.grouped).frame(width: 720, height: 640))
        let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
        let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
        let window = NSWindow(contentRect: NSRect(x: union.minX - 14000, y: union.minY - 14000, width: 720, height: 640), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        spin(6)
        func control(_ id: String) -> NSObject? {
            guard let root = window.contentView else { return nil }
            return find(root, where: { ax($0, "accessibilityIdentifier") == id })
        }
        func label(_ phrase: String) -> NSObject? {
            guard let root = window.contentView else { return nil }
            if visibleText(root).contains(phrase) {
                return find(root, where: { spoken($0)?.contains(phrase) == true }) ?? root
            }
            return nil
        }
        guard let widen = control("web.level.claude.allowed") ?? label("Claude web access Allowed sites") else {
            check(false, "the Allowed sites control for Claude is on the page")
            var seen: [String] = []
            if let root = window.contentView { walk(root) { node in if let label = ax(node, "accessibilityLabel") ?? ax(node, "accessibilityIdentifier"), seen.count < 40 { seen.append(label) } } }
            print("AX sample: " + seen.joined(separator: " | "))
            print("\(checks - failures)/\(checks) checks passed")
            if failures > 0 { throw NSError(domain: "WebPermissionsTests", code: 1) }
            return
        }
        press(widen)
        spin(8)
        let asked = label("Let Claude use Allowed sites?")
        if asked == nil, let root = window.contentView { print("AX after widen:\n" + String(visibleText(root).prefix(2500))) }
        check(asked != nil && ui.pendingWiden?.question == "Let Claude use Allowed sites?" && ui.level(for: "claude") == .off, "widening on the page asks and names Claude, and the level stays Off")
        guard let cancel = control("web.widen.cancel") ?? label("Cancel") else {
            check(false, "cancel is on the confirm")
            print("\(checks - failures)/\(checks) checks passed")
            if failures > 0 { throw NSError(domain: "WebPermissionsTests", code: 1) }
            return
        }
        press(cancel)
        spin(6)
        check(ui.pendingWiden == nil && ui.level(for: "claude") == .off && label("Let Claude use Allowed sites?") == nil, "cancel on the page leaves Off and takes the confirm away")
        guard let toPublic = control("web.level.claude.publicWeb") ?? label("Claude web access Public web") else {
            check(false, "the Public web control for Claude is on the page")
            print("\(checks - failures)/\(checks) checks passed")
            if failures > 0 { throw NSError(domain: "WebPermissionsTests", code: 1) }
            return
        }
        press(toPublic)
        spin(6)
        if label("Let Claude use Public web?") == nil, let root = window.contentView { print("AX after public:\n" + String(visibleText(root).prefix(2500))) }
        check(label("Let Claude use Public web?") != nil && ui.level(for: "claude") == .off, "Off to Public web asks and names Claude and Public web")
        guard let allow = control("web.widen.allow") else {
            check(false, "allow is on the confirm")
            print("\(checks - failures)/\(checks) checks passed")
            if failures > 0 { throw NSError(domain: "WebPermissionsTests", code: 1) }
            return
        }
        press(allow)
        spin(4)
        check(ui.level(for: "claude") == .publicWeb && ui.pendingWiden == nil, "allow on the page sets Public web")
        guard let narrow = control("web.level.claude.allowed") else {
            check(false, "Allowed sites is still on the page")
            print("\(checks - failures)/\(checks) checks passed")
            if failures > 0 { throw NSError(domain: "WebPermissionsTests", code: 1) }
            return
        }
        press(narrow)
        spin(6)
        check(ui.level(for: "claude") == .allowed && ui.pendingWiden == nil && label("Let Claude use Allowed sites?") == nil, "narrowing on the page does not ask")
        guard let turnOff = control("web.level.claude.off") else {
            check(false, "Off is on the page")
            print("\(checks - failures)/\(checks) checks passed")
            if failures > 0 { throw NSError(domain: "WebPermissionsTests", code: 1) }
            return
        }
        press(turnOff)
        spin(4)
        check(ui.level(for: "claude") == .off && ui.pendingWiden == nil, "Public-or-Allowed down to Off does not ask")

        if let folder = ProcessInfo.processInfo.environment["SILKWIRE_WEB_PERMISSION_SHOTS"] {
            let shots = URL(fileURLWithPath: folder, isDirectory: true)
            try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
            ui.addSite("example.com")
            _ = ui.requestLevel(.publicWeb, agent: "claude", name: "Claude")
            spin(4)
            func png(_ name: String, _ appearance: NSAppearance.Name) {
                host.appearance = NSAppearance(named: appearance)
                host.layoutSubtreeIfNeeded()
                host.display()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name))
            }
            png("web-permissions-confirm-light.png", .aqua)
            png("web-permissions-confirm-dark.png", .darkAqua)
            ui.cancelWiden()
            spin(2)
            png("web-permissions-light.png", .aqua)
            png("web-permissions-dark.png", .darkAqua)
        }
        window.orderOut(nil)
        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { throw NSError(domain: "WebPermissionsTests", code: 1) }
    }
}

/// Records every request line. Serves one page for `GET /`.
final class RecordingHTTP: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    let port: UInt16
    private let listener: Int32
    var requests: [String] { lock.lock(); defer { lock.unlock() }; return log }
    init(page: String) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw nativeFailure("socket") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw nativeFailure("bind") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        listener = fd
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                var buffer = [UInt8](repeating: 0, count: 65536)
                let count = read(client, &buffer, buffer.count)
                let request = count > 0 ? String(decoding: buffer.prefix(count), as: UTF8.self) : ""
                let line = request.components(separatedBy: "\r\n").first ?? ""
                self?.lock.lock(); self?.log.append(line); self?.lock.unlock()
                let isPage = line.hasPrefix("GET / ") || line.hasPrefix("GET /index.html ")
                let body = Data((isPage ? page : "not found").utf8)
                let header = "HTTP/1.1 \(isPage ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                let reply = Data(header.utf8) + body
                _ = reply.withUnsafeBytes { write(client, $0.baseAddress, reply.count) }
                close(client)
            }
        }
    }
    deinit { close(listener) }
}

/// HTTPS on 127.0.0.1 only. The certificate lives in the test's temporary directory.
final class RecordingHTTPS: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let directory: URL
    private var keychain: SecKeychain?
    var requests: [String] { lock.lock(); defer { lock.unlock() }; return log }
    init(page: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("silkwire-web-ask-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pem = directory.appendingPathComponent("cert.pem").path
        let key = directory.appendingPathComponent("key.pem").path
        let p12 = directory.appendingPathComponent("cert.p12").path
        func openssl(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw nativeFailure("openssl") }
        }
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-keyout", key, "-out", pem, "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1"])
        try openssl(["pkcs12", "-export", "-inkey", key, "-in", pem, "-out", p12, "-passout", "pass:synthetic"])
        SecKeychainSetUserInteractionAllowed(false)
        let keychainURL = directory.appendingPathComponent("synthetic.keychain")
        var created: SecKeychain?
        let password = "synthetic"
        let status: OSStatus = password.withCString { bytes in
            SecKeychainCreate(keychainURL.path, UInt32(strlen(bytes)), bytes, false, nil, &created)
        }
        guard status == errSecSuccess, let created else { throw nativeFailure("keychain") }
        keychain = created
        let data = try Data(contentsOf: URL(fileURLWithPath: p12))
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password, kSecImportExportKeychain as String: created] as CFDictionary
        guard SecPKCS12Import(data as CFData, options, &items) == errSecSuccess,
              let imported = items as? [[String: Any]],
              let identity = imported.first?[kSecImportItemIdentity as String] else { throw nativeFailure("identity") }
        let secIdentity = identity as! SecIdentity
        guard let local = sec_identity_create(secIdentity) else { throw nativeFailure("local identity") }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        var startError: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let error): startError = error; ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let line = text.components(separatedBy: "\r\n").first ?? ""
                self?.lock.lock(); self?.log.append(line); self?.lock.unlock()
                let isPage = line.hasPrefix("GET / ") || line.hasPrefix("GET /index.html ")
                let body = isPage ? page : "not found"
                let status = isPage ? "200 OK" : "404 Not Found"
                let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, startError == nil, let port = listener.port else { throw startError ?? nativeFailure("listener") }
        self.port = port.rawValue
    }
    deinit {
        listener.cancel()
        if let keychain { SecKeychainDelete(keychain) }
        try? FileManager.default.removeItem(at: directory)
    }
}
