import AppKit
import Foundation
import SwiftUI

// tools-for-every-seat-1: Settings › Permissions rows for OpenRouter and remote teammates are real
// controls. Rendered offscreen and pressed through accessibility. Synthetic only.
@main struct GuestSeatSettingsTests {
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


        let hedyConnection = RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.213", user: "openclaw", localPort: 18790, privateKeyPath: "/synthetic/ssh-key", knownHostsPath: "/synthetic/known-hosts")
        let hedy = hedyConnection.agent
        let marieSeat = OpenRouterSeat(name: "Marie", job: "Research", model: "synthetic/guest-model")
        let marie = marieSeat.agent
        RemoteOpenClawCatalog.records = [hedyConnection]
        OpenRouterSeats.activate([marieSeat])
        defer { RemoteOpenClawCatalog.records = []; OpenRouterSeats.activate(nil) }
        let web = WebAccessCenter(directory: nil, sites: ["example.com"], levels: [:])
        let tools = SeatToolsCenter(grants: [:])
        let host = NSHostingView(rootView: Form {
            WebAccessLevelsSection(center: web, seats: [hedy, marie])
            GuestSeatToolsSection(center: tools, seats: [hedy, marie])
            OpenRouterPermissionsSection(seats: [marieSeat], web: web, tools: tools)
        }.formStyle(.grouped).frame(width: 760, height: 1100))
        let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
        let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
        let window = NSWindow(contentRect: NSRect(x: union.minX - 14000, y: union.minY - 14000, width: 760, height: 1100), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        spin(6)
        func control(_ id: String) -> NSObject? {
            guard let root = window.contentView else { return nil }
            return find(root, where: { ax($0, "accessibilityIdentifier") == id })
        }
        func text() -> String { window.contentView.map(visibleText) ?? "" }
        check(!text().contains("rules don't apply") && !text().contains("Not switchable"), "no row says Silkwire's rules don't apply or that it can't be switched")
        check(control("web.level.\(hedy).publicWeb") != nil && control("web.level.\(marie).publicWeb") != nil, "Hedy and Marie each have web access buttons")
        check(control("seat.projectRead.\(hedy).on") != nil && control("seat.builds.\(marie).on") != nil, "Hedy and Marie each have Project files and builds switches")
        check(text().contains("Builds: Off") && text().contains("Computer control: Off") && text().contains("Keychain: Off") && text().contains("Stable library: Off"), "Marie's card starts Off, with Computer control, Keychain and the stable library always Off")

        if let press1 = control("web.level.\(hedy).publicWeb") { press(press1) }
        spin(4)
        check(web.level(for: hedy) == .off && web.pendingWiden?.agent == hedy && text().contains("Let Hedy use Public web?"), "pressing Public web for Hedy asks first and changes nothing yet")
        if let allow = control("web.widen.allow") { press(allow) }
        spin(4)
        check(web.level(for: hedy) == .publicWeb, "Allow gives Hedy Public web")
        if let press2 = control("seat.builds.\(marie).on") { press(press2) }
        spin(4)
        check(!tools.isOn(.builds, agent: marie) && text().contains("Let Marie use Trusted Staging builds?"), "pressing On for Marie's builds asks first")
        if let allow = control("seat.widen.allow") { press(allow) }
        spin(4)
        check(tools.isOn(.builds, agent: marie) && text().contains("Builds: On"), "Allow turns Marie's builds on, and her card shows it")
        if let press3 = control("seat.builds.\(marie).off") { press(press3) }
        spin(4)
        check(!tools.isOn(.builds, agent: marie) && tools.pendingWiden == nil, "Off applies at once, with no question")
        if let press4 = control("web.level.\(hedy).off") { press(press4) }
        spin(4)
        check(web.level(for: hedy) == .off && web.pendingWiden == nil, "Hedy's web Off applies at once")
        window.orderOut(nil)
        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
