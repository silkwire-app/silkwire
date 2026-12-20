import AppKit
import Foundation
import SwiftUI
import Vision

// Day dividers, message times and dated search results (day-dividers-1, Dec 7 2026), in the real
// room window (ConversationView with the app's own layout), offscreen. Run with --offscreen.
//
// A disposable room in a disposable library, and a SIMULATED clock: "now" is Dec 7 2026 at 8:00 AM in
// America/Chicago, put into the view's environment. The Mac's clock is never read for any of it.
// Formats follow this Mac's own region settings (the expected strings are made with the same styles).
//
// The room: Eve's kickoff on Dec 5, Jason's "build lock" question on Dec 6 at 11:50 PM, Claude's
// "build lock" answer on Dec 7 at 12:10 AM, with tall filler messages around them, so landing on one
// match puts the other out of view. A second room is open for the site-search check.
//
// Every step is a click on the control a person clicks (found by its accessibility label, clicked
// with mouse-down/up at its centre; the accessibility press only if the click didn't take, logged),
// or typing into the field. Pictures are read back with on-device OCR.
// SILKWIRE_DAY_DIVIDERS_SHOTS=<folder> keeps the PNGs and steps.txt.

nonisolated(unsafe) private var dayDividersFinished = false

private final class DayWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor private final class DayTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { identity ?? ProviderIdentity(id: "synthetic-day-dividers-" + UUID().uuidString, started: false) }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("the day-divider fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct DayDividersShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        // An exit before the last check is a failure, never a silent pass.
        atexit { if !dayDividersFinished { print("FAIL: the suite ended before its last check"); fflush(stdout); _exit(1) } }
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_DAY_DIVIDERS_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("day-dividers-shots-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? FileManager.default.removeItem(at: shots) } }
        var stepLog: [String] = []
        func note(_ line: String) { stepLog.append(line); print("    " + line) }

        func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        // A synchronous main: nothing holds the main actor, so the room's own main-actor tasks (Find's
        // landing after a search result) run whenever the run loop is spun, as in the app.
        func pump(_ seconds: Double = 0.1) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                spin()
                for window in NSApp.windows where window.isVisible { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        @discardableResult func wait(_ seconds: Double = 8, _ done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done(), Date() < end { pump(0.05) }
            return done()
        }

        // MARK: The simulated clock

        guard let central = TimeZone(identifier: "America/Chicago") else { throw nativeFailure("no America/Chicago") }
        var calendar = Calendar.autoupdatingCurrent; calendar.timeZone = central
        func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))! }
        let now = at(7, 8, 0)
        let clock = TranscriptClock(now: { now }, calendar: calendar, locale: .autoupdatingCurrent)
        func formatted(_ date: Date, _ dateStyle: DateFormatter.Style, _ timeStyle: DateFormatter.Style) -> String {
            let f = DateFormatter(); f.locale = .autoupdatingCurrent; f.calendar = calendar; f.timeZone = central; f.dateStyle = dateStyle; f.timeStyle = timeStyle
            return f.string(from: date)
        }
        note("simulated now: \(formatted(now, .full, .long)) (the Mac's clock is not used)")

        // MARK: The disposable library and room

        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("day-dividers-lib-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        func message(_ author: String, _ text: String, _ date: Date) -> Message {
            Message(author: author, text: text, state: author == "Jason" ? "sent" : "completed", createdAt: date)
        }
        let filler = "\nThe release checklist moved one line.\nNothing else changed in this note.\nIt is here to make the room tall."
        let kickoff = message("Eve", "Kickoff: today we start on the staging pipeline.", at(5, 9, 0))
        let question = message("Jason", "Is the build lock still held on staging?", at(6, 23, 50))
        let answer = message("Claude", "The build lock cleared just after midnight; staging is free.", at(7, 0, 10))
        var messages = [kickoff]
        for i in 0..<10 { messages.append(message(i % 2 == 0 ? "Codex" : "Eve", "Dec 5 note \(i)." + filler, at(5, 9, 5 + i * 5))) }
        messages.append(question)
        for i in 0..<9 { messages.append(message(i % 2 == 0 ? "Claude" : "Codex", "Late note \(i)." + filler, at(6, 23, 51 + i))) }
        messages.append(answer)
        for i in 0..<18 { messages.append(message(i % 2 == 0 ? "Codex" : "Eve", "Early note \(i)." + filler, at(7, 0, 11 + i * 25))) }
        var project = Project(); project.name = "Disposable"; project.participants = ["claude", "codex", "eve"]; project.autoPlaceholder = false; project.expanded = true
        var room = Conversation(); room.projectID = project.id; room.title = "Build lock check"; room.recipient = "claude,codex,eve"; room.messages = messages
        var other = Conversation(); other.projectID = project.id; other.title = "Other room"; other.recipient = "claude"
        other.messages = [message("Jason", "A room with nothing about locks.", at(7, 7, 0))]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, other], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in DayTransport() }, environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.disconnect() }
        guard store.storageError == nil else { throw nativeFailure("disposable library: \(store.storageError ?? "")") }
        let stored = (store.savedConversation(room.id)?.messages ?? []).map { "\($0.id)|\($0.createdAt?.timeIntervalSince1970 ?? -1)|\($0.text)" }
        check(stored.count == messages.count, "the disposable room holds its \(messages.count) messages")
        note("disposable library \(root.path)")

        // MARK: Finding, clicking, reading

        func kvc(_ object: NSObject, _ key: String) -> Any? { object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil }
        func nodes(_ window: NSWindow) -> [NSObject] {
            var found: [NSObject] = []
            func walk(_ node: NSObject, _ depth: Int) {
                guard depth < 90 else { return }
                found.append(node)
                for child in (kvc(node, "accessibilityChildren") as? [NSObject]) ?? [] { walk(child, depth + 1) }
            }
            walk(window.contentView ?? window, 0)
            return found
        }
        func strings(_ node: NSObject) -> [String] {
            ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityIdentifier"].compactMap { kvc(node, $0) as? String }.filter { !$0.isEmpty }
        }
        /// What VoiceOver reads for an element: its label, or a static text's value.
        func spoken(_ node: NSObject) -> String? { (kvc(node, "accessibilityLabel") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (kvc(node, "accessibilityValue") as? String) }
        func spokenNode(_ window: NSWindow, _ text: String) -> NSObject? { nodes(window).first { spoken($0) == text } }
        func frame(_ node: NSObject) -> NSRect? { (kvc(node, "accessibilityFrame") as? NSValue)?.rectValue }
        func element(_ window: NSWindow, _ name: String, exact: Bool = true) -> NSObject? {
            let matches = nodes(window).filter { strings($0).contains { exact ? $0 == name : $0.contains(name) } }
            return matches.first { (kvc($0, "accessibilityRole") as? String) == NSAccessibility.Role.button.rawValue } ?? matches.first
        }
        /// The smallest element showing these words (a message's own text, not its whole row).
        func textElement(_ window: NSWindow, _ words: String) -> NSObject? {
            nodes(window).filter { node in strings(node).contains { $0.contains(words) } && (frame(node)?.height ?? 0) > 0 }
                .min { (frame($0)?.height ?? .infinity) < (frame($1)?.height ?? .infinity) }
        }
        func dividers(_ window: NSWindow) -> [(label: String, frame: NSRect)] {
            nodes(window).filter { (kvc($0, "accessibilityIdentifier") as? String) == "day-divider" }
                .compactMap { node in (kvc(node, "accessibilityLabel") as? String).flatMap { label in frame(node).map { (label, $0) } } }
        }
        @discardableResult func click(_ window: NSWindow, _ name: String, exact: Bool = true, step: String, until done: () -> Bool) -> Bool {
            guard let node = element(window, name, exact: exact) else { note("\(step): no control named \u{201C}\(name)\u{201D}"); return false }
            var how = "mouse click"
            if let rect = frame(node), rect.width > 0, rect.height > 0 {
                let point = window.convertPoint(fromScreen: NSPoint(x: rect.midX, y: rect.midY))
                for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) else { continue }
                    NSApp.postEvent(event, atStart: false)
                    pump(type == .mouseMoved ? 0.12 : 0.06)
                }
            } else { how = "no frame" }
            if !(wait(4, done)) {
                how += ", which didn't take; accessibility press"
                _ = node.perform(NSSelectorFromString("accessibilityPerformPress"))
                wait(6, done)
            }
            let ok = done()
            note("\(step): \u{201C}\(name)\u{201D} by \(how) → \(ok ? "took" : "NO EFFECT")")
            return ok
        }
        func field(_ window: NSWindow, _ placeholder: String) -> NSTextField? {
            func fields(_ view: NSView) -> [NSTextField] { if let f = view as? NSTextField { return [f] }; return view.subviews.flatMap(fields) }
            return window.contentView.flatMap { fields($0).first { $0.placeholderString == placeholder && $0.isEditable } }
        }
        /// Clicks into the field and types, replacing what is there, as a person does.
        func typeText(_ window: NSWindow, into placeholder: String, _ text: String, step: String) -> Bool {
            guard let f = field(window, placeholder) else { note("\(step): no field \u{201C}\(placeholder)\u{201D}"); return false }
            let point = f.convert(NSPoint(x: f.bounds.midX, y: f.bounds.midY), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                  context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0) { NSApp.postEvent(event, atStart: false); pump(0.06) }
            }
            var how = "click"
            if f.currentEditor() == nil { _ = window.makeFirstResponder(f); how = "click didn't focus it; focused directly" }
            guard let editor = f.currentEditor() as? NSTextView else { note("\(step): \u{201C}\(placeholder)\u{201D} took no typing"); return false }
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            pump(0.3)
            note("\(step): typed \u{201C}\(text)\u{201D} into \u{201C}\(placeholder)\u{201D} (\(how))")
            return true
        }
        func normalized(_ text: String) -> String { String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        /// Saves the window's picture and returns what OCR reads in it (whole, or in a crop).
        func shot(_ view: NSView, _ name: String, crop: NSRect? = nil) -> String {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "" }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
            var background = SilkwireTheme.windowNSColor.cgColor
            view.effectiveAppearance.performAsCurrentDrawingAppearance { background = SilkwireTheme.windowNSColor.cgColor }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard var image = context.makeImage() else { return "" }
            if !name.isEmpty, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? png.write(to: shots.appendingPathComponent(name + ".png")); note("picture \(name).png")
            }
            if let crop, let window = view.window {
                // crop is in screen points; the image is top-down at the view's backing scale.
                let scale = CGFloat(drawn.width) / view.bounds.width
                let inView = view.convert(window.convertFromScreen(crop), from: nil)
                let top = view.isFlipped ? inView.minY : view.bounds.height - inView.maxY
                if let part = image.cropping(to: CGRect(x: inView.minX * scale, y: top * scale, width: inView.width * scale, height: inView.height * scale)) { image = part }
            }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
        }
        func reads(_ ocr: String, _ phrase: String) -> Bool { normalized(ocr).contains(normalized(phrase)) }

        // MARK: The room window

        SilkwireDefaults.store.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(720.0, forKey: "room.width.v1"); SilkwireDefaults.store.set(720.0, forKey: "silo.width")
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications())
            .environment(\.transcriptClock, clock).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 1400, height: 900)
        let window = DayWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFront(nil) // parked off every screen by AgentTestOffscreen (--offscreen)
        for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.3) }

        /// The transcript's visible part, in screen points: the scroll view holding the room's rows.
        func transcriptVisible() -> NSRect? {
            func scrolls(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? [] + view.subviews.flatMap(scrolls) }
            guard let tallest = scrolls(host).max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return nil }
            let clip = tallest.contentView
            return window.convertToScreen(clip.convert(clip.bounds, to: nil))
        }
        func inView(_ words: String) -> Bool {
            guard let visible = transcriptVisible(), let node = textElement(window, words), let rect = frame(node) else { return false }
            return rect.midY > visible.minY && rect.midY < visible.maxY
        }
        let questionWords = "Is the build lock still held", answerWords = "The build lock cleared just after midnight"
        let siteSearchPlaceholder = "Search rooms, Alexandria, and Forge…"
        let yesterdayFull = formatted(at(6, 0, 0), .full, .none), todayFull = formatted(at(7, 0, 0), .full, .none), dec5Full = formatted(at(5, 0, 0), .full, .none)
        let dec5Short = formatted(at(5, 0, 0), .short, .none)
        let questionTime = formatted(question.createdAt!, .none, .short), answerTime = formatted(answer.createdAt!, .none, .short)
        let questionFull = formatted(question.createdAt!, .full, .short), answerFull = formatted(answer.createdAt!, .full, .short)
        note("expected, from this Mac's formats: \(questionTime) / \(questionFull); \(answerTime) / \(answerFull); older day \(dec5Short)")
        func dividerAbove(_ label: String, _ words: String) -> Bool {
            guard let divider = dividers(window).first(where: { $0.label.hasPrefix(label + ",") }), let node = textElement(window, words), let row = frame(node) else { return false }
            // Screen points grow upward: the divider sits just above the row's text (its avatar line between).
            let gap = divider.frame.minY - row.maxY
            note("\(label) divider bottom \(Int(divider.frame.minY)), \"\(words.prefix(24))…\" text top \(Int(row.maxY)) (gap \(Int(gap)) pt)")
            return gap >= 0 && gap < 80
        }
        func dividerReport(_ step: String) -> [String] {
            let found = dividers(window).sorted { $0.frame.minY > $1.frame.minY }.map(\.label)
            note("\(step) drawn dividers, top to bottom: \(found)")
            return found
        }

        // 1. The room as it opens (newest at the bottom).
        let opened = shot(host, "1-room-opens")
        let openDividers = dividerReport("1")
        check(Set(openDividers).count == openDividers.count, "1 no day has two dividers among the drawn rows (\(openDividers))")
        check(openDividers.contains("Today, " + todayFull) && !openDividers.contains { $0.hasPrefix("Today") && $0 != "Today, " + todayFull },
              "1 the Dec 7 rows are under Today (\(todayFull))")
        check(reads(opened, formatted(at(7, 7, 16), .none, .short)), "1 each message shows its time in the Mac's format (OCR reads \(formatted(at(7, 7, 16), .none, .short)))")

        // 2. Search "build lock": the site search's In this conversation → Find, on the first match.
        print("2. Find: the first build-lock match")
        _ = typeText(window, into: siteSearchPlaceholder, "build lock", step: "2a")
        wait(4) { element(window, "2 matches here", exact: false) != nil }
        _ = shot(host, "2a-search-results-this-room")
        click(window, "2 matches here", exact: false, step: "2b", until: { element(window, "Find in this room") != nil && element(window, "Next match") != nil })
        wait(4) { inView(questionWords) }
        pump(0.6)
        let firstHitLabel = "Match from " + questionFull
        check(spokenNode(window, firstHitLabel) != nil, "2 Find shows the first match's date beside it (VoiceOver: \u{201C}\(firstHitLabel)\u{201D})")
        let first = shot(host, "2b-find-first-match-yesterday")
        check(reads(first, "1 of 2") && reads(first, "Yesterday, " + questionTime), "2 Find reads \u{201C}1 of 2\u{201D} and \u{201C}Yesterday, \(questionTime)\u{201D} (OCR)")
        check(inView(questionWords) && !inView(answerWords), "2 the first match opens Jason's Dec 6 11:50 PM message (in view; Claude's is not)")
        check(dividerAbove("Yesterday", questionWords), "2 that message is under the Yesterday divider (\(yesterdayFull))")
        check(reads(first, "Yesterday"), "2 OCR reads the Yesterday divider")

        // 3. Next match: Claude's Dec 7 12:10 AM answer.
        print("3. Find: the second build-lock match")
        click(window, "Next match", step: "3a", until: { spokenNode(window, "Match from " + answerFull) != nil })
        wait(4) { inView(answerWords) }
        pump(0.6)
        check(spokenNode(window, "Match from " + answerFull) != nil, "3 Find shows the second match's date (VoiceOver: \u{201C}Match from \(answerFull)\u{201D})")
        let second = shot(host, "3-find-second-match-today")
        check(reads(second, "2 of 2") && reads(second, "Today, " + answerTime), "3 Find reads \u{201C}2 of 2\u{201D} and \u{201C}Today, \(answerTime)\u{201D} (OCR)")
        check(inView(answerWords) && !inView(questionWords), "3 the second match opens Claude's Dec 7 12:10 AM message (in view; Jason's is not)")
        check(dividerAbove("Today", answerWords), "3 that message is under the Today divider (\(todayFull))")
        let landedDividers = dividerReport("3")
        check(Set(landedDividers).count == landedDividers.count, "3 still one divider per day among the drawn rows")

        // 4. Hover and VoiceOver: the time shows the short format; the full date and time are its help and label.
        let answerTimeNode = spokenNode(window, answerFull)
        check(answerTimeNode != nil && (kvc(answerTimeNode!, "accessibilityHelp") as? String) == answerFull,
              "4 Claude's time: VoiceOver reads \u{201C}\(answerFull)\u{201D}, and hover shows the same (help)")
        check(reads(second, answerTime), "4 the time itself is drawn short (\(answerTime))")
        if let divider = nodes(window).first(where: { (kvc($0, "accessibilityIdentifier") as? String) == "day-divider" && (kvc($0, "accessibilityLabel") as? String)?.hasPrefix("Today") == true }) {
            check((kvc(divider, "accessibilityHelp") as? String) == todayFull, "4 the Today divider's hover shows the full date (\(todayFull))")
        } else { check(false, "4 the Today divider is in the accessibility tree") }

        // 5. Previous match goes back to Jason's message.
        click(window, "Previous match", step: "5", until: { spokenNode(window, firstHitLabel) != nil })
        wait(4) { inView(questionWords) }
        pump(0.4)
        check(inView(questionWords) && !inView(answerWords), "5 Previous match opens Jason's message again")
        let questionTimeNode = spokenNode(window, questionFull)
        check(questionTimeNode.map { (kvc($0, "accessibilityHelp") as? String) == questionFull } == true, "5 Jason's time: VoiceOver and hover give \u{201C}\(questionFull)\u{201D}")

        // 6. Close Find. (The room goes back to its newest messages, as before this change.)
        click(window, "Close find", step: "6", until: { element(window, "Find in this room") == nil })
        pump(0.6)

        // 7. An older day: its divider uses the Mac's date format.
        print("7. Older day")
        _ = typeText(window, into: siteSearchPlaceholder, "Kickoff", step: "7a")
        wait(4) { element(window, "1 match here", exact: false) != nil }
        click(window, "1 match here", exact: false, step: "7b", until: { spokenNode(window, "Match from " + formatted(kickoff.createdAt!, .full, .short)) != nil })
        wait(4) { inView("Kickoff: today we start") }
        pump(0.6)
        let older = shot(host, "7-older-day-date-format")
        check(dividerAbove(dec5Short, "Kickoff: today we start"), "7 Dec 5's first message is under a \u{201C}\(dec5Short)\u{201D} divider (VoiceOver: \(dec5Short), \(dec5Full))")
        check(reads(older, dec5Short) || reads(older, dec5Short.replacingOccurrences(of: "/", with: "")), "7 OCR reads \(dec5Short)")
        click(window, "Close find", step: "7c", until: { element(window, "Find in this room") == nil })

        // 8. Site search from another room: the room result is dated and opens its own message.
        print("8. Site search from another room")
        // Two rooms side by side need a wider window (each room keeps its width).
        window.setContentSize(NSSize(width: 2300, height: 900)); host.frame = NSRect(x: 0, y: 0, width: 2300, height: 900)
        _ = store.selectConversation(other.id)
        pump(1.0)
        check(store.conversation.id == other.id, "8 the other room is open")
        // Jason's own message in that room is folded to one line; it carries the full date too.
        let otherSaid = other.messages[0], otherFull = formatted(otherSaid.createdAt!, .full, .short), otherTime = formatted(otherSaid.createdAt!, .none, .short)
        let folded = nodes(window).first { (kvc($0, "accessibilityLabel") as? String)?.hasPrefix("Your message: A room with nothing about locks") == true }
        let foldedLabel = folded.flatMap { kvc($0, "accessibilityLabel") as? String } ?? "none"
        let foldedHelp = folded.flatMap { kvc($0, "accessibilityHelp") as? String } ?? "none"
        check(foldedLabel.contains(otherFull), "8 Jason's folded line: VoiceOver reads its full date (\u{201C}\(foldedLabel)\u{201D})")
        check(foldedHelp.hasPrefix(otherFull), "8 and hover shows it (\u{201C}\(foldedHelp)\u{201D})")
        _ = shot(host, "8-other-room-folded-line")
        // Read back just that row and the line above it (small text in a 4600-pixel picture reads poorly).
        let around = folded.flatMap(frame).map { NSRect(x: $0.minX - 10, y: $0.minY - 10, width: $0.width + 20, height: $0.height + 70) }
        let otherRead = shot(host, "", crop: around)
        check(reads(otherRead, otherTime) && reads(otherRead, "Today"), "8 the folded line shows \(otherTime) under Today (OCR of the row: \u{201C}\(otherRead)\u{201D})")
        _ = typeText(window, into: siteSearchPlaceholder, "build lock", step: "8a")
        wait(4) { element(window, "Build lock check", exact: false) != nil }
        pump(0.3)
        let results = shot(host, "8a-site-search-room-result-dated")
        check(element(window, "Build lock check, " + questionFull, exact: false) != nil, "8 the room result carries its message's date (VoiceOver: \u{201C}\(questionFull)\u{201D})")
        check(reads(results, "Yesterday, " + questionTime) && reads(results, "Build lock check"), "8 OCR reads the result's date \u{201C}Yesterday, \(questionTime)\u{201D} beside \u{201C}Build lock check\u{201D}")
        click(window, "Build lock check, " + questionFull, exact: false, step: "8b", until: { store.conversation.id == room.id && spokenNode(window, firstHitLabel) != nil })
        wait(4) { inView(questionWords) }
        pump(0.6)
        let opened8 = shot(host, "8b-result-opens-its-message")
        check(store.conversation.id == room.id && spokenNode(window, firstHitLabel) != nil, "8 the result opens the Build lock check room on its dated match")
        check(inView(questionWords) && !inView(answerWords), "8 landed on the result's own message (Jason's, Dec 6 11:50 PM)")
        check(reads(opened8, "1 of 2") && reads(opened8, "Yesterday, " + questionTime), "8 Find reads \u{201C}1 of 2 · Yesterday, \(questionTime)\u{201D} (OCR)")
        click(window, "Close find", step: "8c", until: { element(window, "Find in this room") == nil })

        // 9. Nothing stored changed: same messages, order, times and text.
        pump(0.5)
        let after = (store.savedConversation(room.id)?.messages ?? []).map { "\($0.id)|\($0.createdAt?.timeIntervalSince1970 ?? -1)|\($0.text)" }
        check(after == stored, "9 the room's stored messages, order and timestamps are unchanged")
        check(store.save(), "9 the room saves")
        if let data = try? Data(contentsOf: root.appendingPathComponent("workspace.json")), let saved = try? JSONDecoder().decode(ConversationWorkspace.self, from: data),
           let savedRoom = saved.conversations.first(where: { $0.id == room.id }) {
            check(savedRoom.messages.map { "\($0.id)|\($0.createdAt?.timeIntervalSince1970 ?? -1)|\($0.text)" } == stored, "9 and so is the saved library file")
        } else { note("9 the library file wasn't read back (saved elsewhere by this store)") }

        window.orderOut(nil)
        try (stepLog.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("steps.txt"), atomically: true, encoding: .utf8)
        print("Shots: " + shots.path)
        dayDividersFinished = true
        print("DayDividersShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
