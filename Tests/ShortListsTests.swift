import AppKit
import SwiftUI
import Foundation

// Settings › Permissions: web visits, agent tasks and the audit log show five rows at a time. The real
// sections over throwaway records, off every screen, with the real Newer and Older buttons pressed.
// SILKWIRE_SHORT_LISTS_SHOTS=<folder> also receives pictures of the first, a middle and the last page.

@MainActor private final class ListsScreen: ComputerDriving {
    var backendName = "synthetic", lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget() }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("No screen here") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("No screen here") }
}

@main struct ShortListsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited); NSApp.finishLaunching()
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }

        // The page itself.
        var ids = Array(0..<38), page = ListPage<Int>()
        func label(_ recent: Int? = nil, key: String = "") -> String { ListPage<Int>.label(page.rows(in: ids, key: key), of: ids.count, recent: recent) }
        check(label() == "Showing 1–5 of 38" && !page.hasNewer(in: ids) && page.hasOlder(in: ids), "the first page: 1–5 of 38, nothing newer")
        page.older(in: ids); page.older(in: ids)
        check(label() == "Showing 11–15 of 38" && page.hasNewer(in: ids) && page.hasOlder(in: ids), "a middle page goes both ways")
        let reading = Array(ids[page.rows(in: ids)])
        ids.insert(contentsOf: [100, 101], at: 0)
        check(Array(ids[page.rows(in: ids)]) == reading && label() == "Showing 13–17 of 40", "new entries don't move the rows being read; the numbers stay true")
        page.newer(in: ids); page.newer(in: ids); page.newer(in: ids)
        check(page.start(in: ids) == 0 && !page.hasNewer(in: ids), "Newer ends at the newest")
        ids.insert(102, at: 0)
        check(page.start(in: ids) == 0, "the first page follows the newest")
        ids = Array(0..<38); page = ListPage()
        for _ in 0..<20 { page.older(in: ids) }
        check(label() == "Showing 36–38 of 38" && !page.hasOlder(in: ids), "Older ends at the last, shorter page")
        check(page.start(in: ids, key: "eve") == 0 && page.rows(in: Array(0..<3), key: "eve") == 0..<3, "another teammate starts at the first page")
        ids = Array(0..<20)
        check(page.rows(in: ids) == 15..<20, "rows that drop off a full list leave the nearest page")
        ids = []; check(page.rows(in: ids).isEmpty, "an emptied list shows nothing")
        ids = [1]; page = ListPage(); check(label() == "Showing 1 of 1", "a single row")
        check(ListPage<Int>.label(0..<5, of: 200, recent: 200) == "Showing 1–5 of the most recent 200" && ListPage<Int>.label(0..<5, of: 38, recent: 500) == "Showing 1–5 of 38, from the most recent 500", "a list that isn't everything says so")

        // Throwaway records.
        let files = FileManager.default, root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("ShortLists-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true); defer { try? files.removeItem(at: root) }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let now = Date(), seats = ["eve", "claude", "codex"]
        func control(_ name: String, entries: Int, days: Int, tasks: Int) throws -> ComputerControlCenter {
            let folder = root.appendingPathComponent(name), audit = folder.appendingPathComponent("Audit")
            try files.createDirectory(at: audit, withIntermediateDirectories: true)
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
            for day in 0..<days {
                let at = now.addingTimeInterval(Double(-86_400 * day) - 7200)
                var lines = Data()
                for index in (0..<entries).reversed() where index % days == day {
                    lines.append(try encoder.encode(ComputerAuditEntry(id: "e\(index)", at: at.addingTimeInterval(Double(-index)), agent: index % 3 == 0 ? "eve" : "claude", conversationID: "c", action: "shell", summary: "Ran a command, number \(index + 1)", outcome: "done", detail: "exit 0"))); lines.append(10)
                }
                try lines.write(to: audit.appendingPathComponent(formatter.string(from: at) + ".jsonl"))
            }
            let saved = (0..<tasks).map { AgentTask(id: "t\($0)", conversationID: "c", agent: "codex", title: "Task number \($0 + 1)", state: "done", startedAt: now.addingTimeInterval(-600), updatedAt: now, finishedAt: now) }
            try encoder.encode(saved).write(to: folder.appendingPathComponent("tasks.json"))
            return ComputerControlCenter(root: folder, driver: ListsScreen(), live: false, initialIdle: 3600)
        }
        func web(_ name: String, _ count: Int) throws -> WebAccessCenter {
            let folder = root.appendingPathComponent(name)
            let center = WebAccessCenter(directory: folder, sites: [], levels: [:])
            for index in 0..<count { center.recordVisit(agent: index % 2 == 0 ? "eve" : "claude", url: URL(string: "https://site-\(index + 1).example/")!) }
            return center
        }
        let center = try control("many", entries: 38, days: 1, tasks: 13), visits = try web("many-visits", 23)
        check(center.recent.count == 38 && !center.olderAuditOnDisk && center.tasks.count == 13, "the fixture's own records load")
        check(try control("long", entries: 620, days: 2, tasks: 0).olderAuditOnDisk && control("old", entries: 40, days: 10, tasks: 0).olderAuditOnDisk, "more on disk than can be paged to is known, by count and by age")

        // The real sections.
        func settle(_ seconds: Double = 0.15) { let end = Date().addingTimeInterval(seconds); while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
        @MainActor final class Shown {
            let host: NSHostingView<AnyView>, window: NSWindow
            init(_ view: AnyView, dark: Bool, height: CGFloat) {
                let look = NSAppearance(named: dark ? .darkAqua : .aqua)
                host = NSHostingView(rootView: AnyView(VStack(alignment: .leading, spacing: 28) { view }.padding(24).frame(width: 760, alignment: .topLeading).frame(maxHeight: .infinity, alignment: .top).background(SilkwireTheme.canvas).environment(\.colorScheme, dark ? .dark : .light)))
                host.sizingOptions = []; host.appearance = look; host.frame = NSRect(x: 0, y: 0, width: 760, height: height)
                window = NSWindow(contentRect: host.bounds, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = look; window.contentView = host; window.orderFront(nil)
            }
            func children(_ node: NSObject) -> [NSObject] {
                guard node.responds(to: NSSelectorFromString("accessibilityChildren")) else { return [] }
                return (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? []
            }
            func all(_ node: NSObject? = nil) -> [NSObject] { let node = node ?? host; return [node] + children(node).flatMap { all($0) } }
            func text(_ node: NSObject, _ key: String) -> String { node.responds(to: NSSelectorFromString(key)) ? (node.value(forKey: key) as? String) ?? "" : "" }
            var said: [String] { all().flatMap { [text($0, "accessibilityLabel"), text($0, "accessibilityValue")] }.filter { !$0.isEmpty } }
            func button(_ label: String) -> NSObject? { all().first { text($0, "accessibilityLabel") == label && $0.responds(to: NSSelectorFromString("accessibilityPerformPress")) } }
            func enabled(_ label: String) -> Bool { (button(label)?.value(forKey: "accessibilityEnabled") as? Bool) == true }
            func top(_ label: String) -> CGFloat { (button(label)?.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue.minY ?? -1 }
            func close() { window.orderOut(nil); window.contentView = nil; window.close() }
        }
        func press(_ shown: Shown, _ label: String) { guard let node = shown.button(label) else { check(false, "there is a button “\(label)”"); return }; _ = node.perform(NSSelectorFromString("accessibilityPerformPress")); settle() }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_SHORT_LISTS_SHOTS"]
        func shoot(_ shown: Shown, _ name: String, dark: Bool, below: CGFloat = 0) throws {
            let area = NSRect(x: 0, y: below, width: shown.host.bounds.width, height: shown.host.bounds.height - below) // a hosting view is flipped
            guard let shots, let bitmap = shown.host.bitmapImageRepForCachingDisplay(in: area) else { return }
            shown.host.cacheDisplay(in: area, to: bitmap)
            try files.createDirectory(atPath: shots, withIntermediateDirectories: true)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shots).appendingPathComponent((dark ? "midnight-" : "parchment-") + name + ".png"))
        }
        let defaults = SilkwireDefaults.store
        func theme(_ dark: Bool) { defaults.set((dark ? ThemeChoice.midnight : .parchment).rawValue, forKey: ThemeChoice.storageKey); NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }

        for dark in [true, false] {
            theme(dark)
            let web = Shown(AnyView(WebVisitsSection(center: visits)), dark: dark, height: 480); settle(0.5)
            let before = web.top("Older web visits")
            if dark {
                check(web.said.contains("Showing 1–5 of 23") && web.said.filter { $0.contains(".example") }.count == 5 && web.said.contains { $0.contains("site-23.example") }, "web visits: the five newest, and the real total")
                check(!web.enabled("Newer web visits") && web.enabled("Older web visits"), "Newer is gray on the first page")
            }
            try shoot(web, "web-visits-1-first", dark: dark)
            press(web, "Older web visits"); press(web, "Older web visits")
            try shoot(web, "web-visits-2-middle", dark: dark)
            if dark {
                check(web.said.contains("Showing 11–15 of 23") && web.said.contains { $0.contains("site-13.example") }, "Older goes back five at a time")
                visits.recordVisit(agent: "codex", url: URL(string: "https://just-now.example/")!); settle()
                check(web.said.contains { $0.contains("site-13.example") } && web.said.contains { $0.contains("site-9.example") } && web.said.contains("Showing 12–16 of 24") && !web.said.contains { $0.contains("just-now") }, "a visit arriving now leaves page 3 alone")
            }
            while web.enabled("Older web visits") { press(web, "Older web visits") }
            try shoot(web, "web-visits-3-last", dark: dark)
            if dark {
                let last = web.said.filter { $0.contains(".example") }
                check(last.count < 5 && last.contains { $0.contains("site-1.example") } && !web.enabled("Older web visits") && web.enabled("Newer web visits"), "the last page ends at the oldest, and Older is gray (\(last.count) rows)")
                check(before != -1 && abs(web.top("Older web visits") - before) < 1, "a shorter last page doesn't move the buttons or what is under them")
            }
            web.close()

            let computer = Shown(AnyView(ComputerSettingsView(center: center, seats: seats)), dark: dark, height: 2600); settle(0.6)
            if dark {
                check(computer.said.contains("Showing 1–5 of 13") && computer.said.contains { $0.contains("Task number 13") } && !computer.said.contains { $0.contains("Task number 8") }, "agent tasks: the five newest of 13")
                check(computer.said.contains("Showing 1–5 of 38") && computer.button("Show audit folder in Finder") != nil, "audit log: five of 38, and the folder button stays")
            }
            func crop(_ name: String) throws { try shoot(computer, name, dark: dark, below: 1640) }
            try crop("tasks-and-audit-1-first")
            press(computer, "Older agent tasks"); for _ in 0..<3 { press(computer, "Older audit log entries") }
            try crop("tasks-and-audit-2-middle")
            if dark { check(computer.said.contains("Showing 6–10 of 13") && computer.said.contains("Showing 16–20 of 38"), "each list keeps its own page") }
            press(computer, "Older agent tasks"); while computer.enabled("Older audit log entries") { press(computer, "Older audit log entries") }
            try crop("tasks-and-audit-3-last")
            if dark {
                check(computer.said.contains("Showing 11–13 of 13") && computer.said.contains("Showing 36–38 of 38"), "both end at their last row")
                // The teammate filter: the segment itself.
                func segment(_ name: String) -> NSObject? { computer.all().first { (computer.text($0, "accessibilityLabel") == name || computer.text($0, "accessibilityTitle") == name) && ($0.value(forKey: "accessibilityRole") as? String) == "AXRadioButton" } }
                if let eve = segment("Eve") {
                    _ = eve.perform(NSSelectorFromString("accessibilityPerformPress")); settle(0.3)
                    check(computer.said.contains("Showing 1–5 of 13") && computer.said.contains("Showing 11–13 of 13"), "picking Eve goes to the first page of Eve's 13, and leaves the tasks alone")
                } else { check(false, "the teammate filter can be pressed") }
            }
            computer.close()
        }
        // Five or fewer: no buttons, no count.
        let fewVisits = try web("few", 5), fewControl = try control("few-control", entries: 4, days: 1, tasks: 0)
        let few = Shown(AnyView(VStack { WebVisitsSection(center: fewVisits); ComputerSettingsView(center: fewControl, seats: seats) }), dark: false, height: 2600); settle(0.5)
        check(!few.said.contains { $0.hasPrefix("Showing") } && few.button("Older web visits") == nil && few.button("Older audit log entries") == nil, "with five or fewer there are no buttons")
        few.close()
        check(visits.visits.count == 24 && center.recent.count == 38 && center.tasks.count == 13, "nothing was deleted")
        NSApplication.shared.appearance = nil
        print("ShortListsTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
