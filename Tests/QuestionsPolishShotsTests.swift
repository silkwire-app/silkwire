import AppKit
import Foundation
import SwiftUI
import Vision

// Questions polish (Jason, Dec 2): pictures from the app's own views, in Midnight and Parchment,
// with a synthetic library (a made-up "Repair guide" Project; never Jason's data). No provider is
// contacted. Every window is parked off screen by AgentTestOffscreen and drawn from its own views;
// nothing on the real screen is captured. The clock is fixed (\.silkwireFixedNow).
//
// Pictures, per theme:
//   row-question            Eve's message: her words, the question, 3 choices as link lines, Dismiss apart
//   row-question-undo       the same after a click: "Sending to Eve… · Undo", choices and Dismiss off
//   row-question-sending    the answer accepted and on its way: "You answered: 2. Folded sheet · delivering…"
//   row-question-answered   closed: "You answered: Folded sheet"
//   row-numbered-list       Claude's ordinary numbered list: plain text, no links, no Dismiss
//   answer-chip             a choice clicked while the draft had words: "Answer Eve: 2. Folded sheet", Send, Cancel
//   answer-chip-failed      the same chip after its send didn't send: it stays, says so, Send again (fix rounds 1-2)
//   answer-chip-unconfirmed delivery unconfirmed: the answer and its note stay, Close, no resend (fix round 2)
//   room                    the room with 3 open questions: Questions ↑ 3 beside the bottom right; no badge
//   room-jump-1/2/3         after 1, 2, 3 clicks: the question outlined, the draft unchanged
//   room-after-flash        the outline faded
//   room-no-questions       all answered or dismissed: the button is gone
//   rail-workbench-dot      Workbench with a card waiting on Jason (dot) and without (nothing)
//   rail-future             the rail as the app draws it: Future wears the fairy dust (Jason's pick, Dec 3)
//   rail-folio-options      Folio options beside Alexandria: folded sheet; sleeve with a sheet rising
//   (rail pictures also as *-zoom4x.png, the same picture drawn four times larger, for reading)
// Where they go: SILKWIRE_QUESTIONS_SHOTS=<folder>; else, in a sealed run (SILKWIRE_SOURCE_CHECKOUT
// set), <checkout>/output/questions-polish-shots; else a temporary folder removed afterwards.

@MainActor private final class QuestionsShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-questions-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class QuestionsShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Drives Questions ↑ N the way the button does (its action is `stepQuestion()`).
private struct QuestionsProbe: RoomScoped {
    let ui: RoomUI
    let roomMessages: [Message]
}

// MARK: Folio options (screenshots only; the Folio prototype is not touched)

/// Option 1: a folded sheet. One sheet folded once down the middle, standing slightly open.
private struct FolioFoldedSheet: Shape {
    func path(in r: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        var path = Path()
        // Left leaf, the fold, the right leaf (the right leaf turned a little toward us).
        path.move(to: p(0.50, 0.12)); path.addLine(to: p(0.08, 0.20)); path.addLine(to: p(0.08, 0.94)); path.addLine(to: p(0.50, 0.86)); path.closeSubpath()
        path.move(to: p(0.50, 0.12)); path.addLine(to: p(0.92, 0.04)); path.addLine(to: p(0.92, 0.78)); path.addLine(to: p(0.50, 0.86))
        // Two lines of writing on the right leaf.
        path.move(to: p(0.62, 0.32)); path.addLine(to: p(0.80, 0.285))
        path.move(to: p(0.62, 0.48)); path.addLine(to: p(0.80, 0.445))
        return path
    }
}
/// Option 2: a sleeve with a sheet rising out of it.
private struct FolioSleeveSheet: Shape {
    func path(in r: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        var path = Path()
        // The sheet, its top rising above the sleeve, with two lines of writing.
        path.move(to: p(0.24, 0.52)); path.addLine(to: p(0.24, 0.06)); path.addLine(to: p(0.76, 0.06)); path.addLine(to: p(0.76, 0.52))
        path.move(to: p(0.36, 0.20)); path.addLine(to: p(0.64, 0.20))
        path.move(to: p(0.36, 0.32)); path.addLine(to: p(0.64, 0.32))
        // The sleeve: open at the top, a shallow thumb notch in its front edge.
        path.move(to: p(0.06, 0.42)); path.addLine(to: p(0.06, 0.94)); path.addLine(to: p(0.94, 0.94)); path.addLine(to: p(0.94, 0.42))
        path.addLine(to: p(0.62, 0.42)); path.addQuadCurve(to: p(0.38, 0.42), control: p(0.50, 0.56)); path.closeSubpath()
        return path
    }
}
/// A rail button drawn exactly as AlexandriaRail draws its buttons (58 × 54, icon over a 9.5 pt label).
private struct ShotRailButton<Icon: View>: View {
    let title: String
    @ViewBuilder let icon: Icon
    var body: some View {
        VStack(spacing: 4) {
            icon
            Text(title).font(.system(size: 9.5, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(width: 58, height: 54).foregroundStyle(Color.secondary)
    }
}
private struct ShotRail<Content: View>: View {
    let caption: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 8) {
            VStack(spacing: 6) { content; Spacer(minLength: 0) }
                .padding(.top, 12).frame(width: WorkbenchLayout.railWidth, height: 196)
                .background(SilkwireTheme.wash(0.02))
                .overlay(alignment: .leading) { Rectangle().fill(SilkwireTheme.line).frame(width: 1) }
            Text(caption).font(.system(size: 10)).foregroundStyle(SilkwireTheme.inkSoft).multilineTextAlignment(.center).frame(width: 120)
        }
    }
}

@main struct QuestionsPolishShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let environment = ProcessInfo.processInfo.environment
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let files = FileManager.default
        let keep: String? = environment["SILKWIRE_QUESTIONS_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/questions-polish-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("questions-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("QuestionsPolishShots-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        var profile = UserProfile(); profile.preferredName = "Robin"; profile.about = "I run a small bike repair co-op."
        profile.shareIntroduction = true
        try AgentBriefing.save(profile)

        // The synthetic room: three open questions, above and below ordinary replies, and one
        // ordinary numbered list that must stay plain text.
        let fixed = Date(timeIntervalSince1970: 1_795_294_800)
        var project = Project(); project.name = "Repair guide"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false; project.expanded = true
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.roomMembers = ["eve", "claude", "codex"]
        func message(_ author: String, _ text: String, minutes: Double) -> Message {
            var m = Message(author: author, text: text, state: author == ReplyScroll.userAuthor ? "sent" : "completed", createdAt: fixed.addingTimeInterval(-minutes * 60))
            m.unread = nil
            return m
        }
        var eveAsk = message("Eve", "Two wrappers would work for members picking up their bikes.", minutes: 30)
        eveAsk.ask = JasonAsk(question: "Which wrapper should the printed repair guide come in?", choices: ["Plain sleeve", "Folded sheet", "Ring binder with a pocket for the member's receipt and warranty card"])
        let list = message("Claude", "Here's the hand-off, step by step:\n\n1. Print the guide\n2. Fold it once\n3. Hand it over with the bike", minutes: 26)
        var codexAsk = message("Codex", "The booking page can print it too.", minutes: 20)
        codexAsk.ask = JasonAsk(question: "Should the guide list prices?", choices: ["Yes, current prices", "No prices"])
        var claudeAsk = message("Claude", "One more choice before I lay it out.", minutes: 8)
        claudeAsk.ask = JasonAsk(question: "Print in color?", choices: ["Color", "Black and white"])
        team.messages = [message(ReplyScroll.userAuthor, "How should we hand out the repair guide?", minutes: 32), eveAsk, list,
                         message(ReplyScroll.userAuthor, "Good. What about the booking page?", minutes: 22), codexAsk,
                         message("Eve", "I can draft the cover text tonight.", minutes: 15), message("Codex", "Tests for the print view are in.", minutes: 12), claudeAsk,
                         message("Eve", "Cover text is drafted.", minutes: 4)]
        team.draft = "Draft stays put while I look around"
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in QuestionsShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        check(store.openAskCount == 3, "the synthetic room has three open questions")
        QuestionFlash.milliseconds = 700

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey) }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is QuestionsShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The view flattened onto its window's background.
        func flatten(_ view: NSView) -> CGImage? {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return nil }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            var background = SilkwireTheme.windowNSColor.cgColor
            (view.window?.effectiveAppearance ?? view.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (view.window?.backgroundColor ?? SilkwireTheme.windowNSColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()
        }
        func save(_ image: CGImage, _ name: String) {
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
        }
        func read(_ image: CGImage) -> String {
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
        }
        func capture(_ view: NSView, _ name: String, crop: CGRect? = nil) -> String {
            guard var flat = flatten(view) else { return "" }
            if let crop {
                let scale = CGFloat(flat.width) / view.bounds.width
                if let piece = flat.cropping(to: CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale)) { flat = piece }
            }
            save(flat, name)
            return read(flat)
        }
        func mount<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?) -> (QuestionsShotWindow, NSHostingView<AnyView>) {
            let host = NSHostingView(rootView: AnyView(view.environment(\.silkwireFixedNow, fixed)))
            host.appearance = appearance
            host.frame = NSRect(origin: .zero, size: size)
            let window = QuestionsShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.25) }
            return (window, host)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }
        func normalized(_ text: String) -> String { text.replacingOccurrences(of: "•", with: "·") }

        // Line weight: Alexandria's building.columns at the rail's 17 points, drawn 8× and measured
        // across a column at mid height. The fairy dust is drawn at that width (FairyDustRailIcon).
        do {
            let renderer = ImageRenderer(content: Image(systemName: "building.columns").font(.system(size: 17)).foregroundStyle(.black).padding(4).background(Color.white))
            renderer.scale = 16
            if let image = renderer.cgImage, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) {
                let step = image.bitsPerPixel / 8
                var widths: [CGFloat] = []
                for fraction in [0.45, 0.5, 0.55, 0.6] {
                    let y = Int(CGFloat(image.height) * fraction)
                    var run = 0
                    for x in 0..<image.width {
                        let i = y * image.bytesPerRow + x * step
                        if Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2]) < 330 { run += 1 } else if run > 0 { widths.append(CGFloat(run) / 16); run = 0 }
                    }
                }
                widths.sort()
                let median = widths.isEmpty ? 0 : widths[widths.count / 2]
                print("Alexandria column line widths (pt): " + widths.map { String(format: "%.2f", $0) }.joined(separator: ", "))
                check(abs(median - FairyDustRailIcon.lineWidth) <= 0.1, String(format: "the fairy dust's %.2f pt line matches Alexandria's columns (measured %.2f pt)", FairyDustRailIcon.lineWidth, median))
            } else { check(false, "Alexandria's mark could be measured") }
        }

        let noActions = JasonAskChoices.Actions(choose: { _ in }, dismiss: {}, undo: {}, reopen: {})
        var taken: [String] = []
        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(0.6)
            func row(_ name: String, _ message: Message, actions: JasonAskChoices.Actions? = noActions, click: QuestionClicks.Pending? = nil, pending: String? = nil, height: CGFloat = 330) -> String {
                let view = TranscriptMessageRow(message: message, query: "", selectedHit: nil, seat: nil, reduceMotion: true, askActions: actions, click: click, pendingAnswer: pending)
                    .frame(width: 520).padding(20).frame(maxHeight: .infinity, alignment: .top).background(Color(nsColor: SilkwireTheme.windowNSColor))
                let (window, host) = mount(view.silkwireAppearance(), size: NSSize(width: 560, height: height), appearance: appearance)
                let text = normalized(capture(host, "\(theme.name)-\(name)"))
                taken.append("\(theme.name)-\(name)")
                unmount(window)
                return text
            }
            let eve = store.conversation.messages[1]
            // The store names the asker as the row does (SetupModel.label), so the pictures do too.
            let eveLabel = SetupModel.shared.label(for: eve.author)
            var text = row("row-question", eve)
            check(text.contains("Which wrapper") && text.contains("1. Plain sleeve") && text.contains("2. Folded sheet") && text.contains("Dismiss"),
                  "\(theme.name) row-question: the question and its numbered choices inside Eve's message, Dismiss apart (read: \(text))")
            // OCR reads a wrapped line as two pieces: both must be there.
            check(text.contains("3. Ring binder with a pocket") && text.contains("warranty card"), "\(theme.name) row-question: a long choice wraps, never cut off")
            check(!text.contains("Something else") && !text.contains("Questions for you"), "\(theme.name) row-question: no pills, no card, no Something else")
            check(text.contains("Write an answer") && text.contains("Dismiss"), "\(theme.name) row-question: Write an answer and Dismiss, apart from the choices (fix round 1)")
            text = row("row-question-undo", eve, click: QuestionClicks.Pending(ask: eve.id, room: team.id, author: eveLabel, action: .answer(choice: "Folded sheet", number: 2), serial: 1))
            check(text.contains("Sending to \(eveLabel)") && text.contains("Undo"), "\(theme.name) row-question-undo: Sending to <the name the row shows>… · Undo (read: \(text))")
            text = row("row-question-sending", eve, pending: "2. Folded sheet", height: 190)
            check(text.contains("You answered: 2. Folded sheet") && !text.contains("Dismiss"), "\(theme.name) row-question-sending: on its way, nothing left to click (read: \(text))")
            var closed = eve; closed.ask?.answer = "Folded sheet"
            text = row("row-question-answered", closed, height: 190)
            check(text.contains("You answered: Folded sheet") && !text.contains("1. Plain sleeve"), "\(theme.name) row-question-answered: one quiet line (read: \(text))")
            text = row("row-numbered-list", store.conversation.messages[2], height: 260)
            check(text.contains("Fold it once") && !text.contains("Dismiss") && store.conversation.messages[2].ask == nil, "\(theme.name) row-numbered-list: an ordinary numbered list stays plain text (read: \(text))")

            // The answer chip beside a draft.
            do {
                let chip = QuestionClicks.Chip(ask: eve.id, room: team.id, author: eveLabel, choice: "Folded sheet", number: 2)
                let view = AnswerChipView(chip: chip, send: {}, cancel: {}).frame(width: 520).padding(20).background(Color(nsColor: SilkwireTheme.windowNSColor))
                let (window, host) = mount(view.silkwireAppearance(), size: NSSize(width: 560, height: 90), appearance: appearance)
                let text = normalized(capture(host, "\(theme.name)-answer-chip"))
                taken.append("\(theme.name)-answer-chip")
                check(text.contains("Answer \(eveLabel): 2. Folded sheet") && text.contains("Send") && text.contains("Cancel"), "\(theme.name) answer-chip: Answer <the name the row shows>: 2. Folded sheet with Send and Cancel (read: \(text))")
                unmount(window)
            }
            // Fix round 1: a chip whose send failed stays, saying so, with Send again.
            do {
                var chip = QuestionClicks.Chip(ask: eve.id, room: team.id, author: eveLabel, choice: "Folded sheet", number: 2)
                chip.outcome = .notSent
                let view = AnswerChipView(chip: chip, send: {}, cancel: {}).frame(width: 520).padding(20).background(Color(nsColor: SilkwireTheme.windowNSColor))
                let (window, host) = mount(view.silkwireAppearance(), size: NSSize(width: 560, height: 110), appearance: appearance)
                let text = normalized(capture(host, "\(theme.name)-answer-chip-failed"))
                taken.append("\(theme.name)-answer-chip-failed")
                check(text.contains("didn't send") && text.contains("Send again") && text.contains("Cancel"), "\(theme.name) answer-chip-failed: the chip stays, says it didn't send, offers Send again (read: \(text))")
                unmount(window)
            }
            // Fix round 2: delivery unconfirmed: the answer and its note stay, with no resend.
            do {
                var chip = QuestionClicks.Chip(ask: eve.id, room: team.id, author: eveLabel, choice: "Folded sheet", number: 2)
                chip.outcome = .unconfirmed
                let view = AnswerChipView(chip: chip, send: {}, cancel: {}).frame(width: 520).padding(20).background(Color(nsColor: SilkwireTheme.windowNSColor))
                let (window, host) = mount(view.silkwireAppearance(), size: NSSize(width: 560, height: 110), appearance: appearance)
                let text = normalized(capture(host, "\(theme.name)-answer-chip-unconfirmed"))
                taken.append("\(theme.name)-answer-chip-unconfirmed")
                check(text.contains("2. Folded sheet") && text.contains("unconfirmed") && !text.contains("Send") && text.contains("Close"), "\(theme.name) answer-chip-unconfirmed: the answer and its note stay, Close only, no Send (read: \(text))")
                unmount(window)
            }

            // The room: Questions ↑ 3, jumps, the outline, the fade.
            let roomSize = NSSize(width: 1500, height: 900)
            let (roomWindow, roomHost) = mount(ConversationView(store: store, notifications: CompletionNotifications()), size: roomSize, appearance: appearance)
            let draft = store.conversation.draft
            text = normalized(capture(roomHost, "\(theme.name)-room"))
            taken.append("\(theme.name)-room")
            check(text.contains("Questions") && text.contains("3"), "\(theme.name) room: Questions ↑ 3 is shown while questions are open (read: \(text.prefix(400)))")
            check(!text.contains("Questions for you") && !text.contains("Question 1 of"), "\(theme.name) room: no card and no question bar")
            guard let ui = RoomUIBook.mounted?.ui(store.conversation.id) else { check(false, "\(theme.name) room: the room's view state is reachable"); unmount(roomWindow); continue }
            let opened = store.conversation.messages.filter { $0.ask?.isOpen == true }.map(\.id)
            var reached: [UUID] = []
            for n in 1...3 {
                QuestionsProbe(ui: ui, roomMessages: store.conversation.messages).stepQuestion()
                pump(0.6)
                if let target = ui.questionNav.target { reached.append(target) }
                let shot = normalized(capture(roomHost, "\(theme.name)-room-jump-\(n)"))
                taken.append("\(theme.name)-room-jump-\(n)")
                check(ui.questionFlash == ui.questionNav.target && ui.questionFlash != nil, "\(theme.name) jump \(n): the question jumped to is outlined")
                check(shot.contains("Questions"), "\(theme.name) jump \(n): N stays as it was (read: \(shot.suffix(200)))")
                check(store.conversation.draft == draft && store.openAskCount == 3, "\(theme.name) jump \(n): the draft and N are unchanged")
            }
            check(Set(reached) == Set(opened) && reached.count == 3, "\(theme.name) room: three clicks visit the three open questions")
            pump(1.4)
            check(ui.questionFlash == nil, "\(theme.name) room: the outline fades on its own")
            _ = capture(roomHost, "\(theme.name)-room-after-flash"); taken.append("\(theme.name)-room-after-flash")
            for id in opened { store.dismissAsk(id) }
            pump(1.0)
            text = normalized(capture(roomHost, "\(theme.name)-room-no-questions"))
            taken.append("\(theme.name)-room-no-questions")
            check(store.openAskCount == 0 && !text.contains("Questions"), "\(theme.name) room: at zero the button is gone (read: \(text.suffix(200)))")
            check(store.conversation.draft == draft, "\(theme.name) room: answering, dismissing and jumping never touched the draft")
            for id in opened { store.reopenAsk(id) }
            ui.questionNav.end()
            unmount(roomWindow)

            // The rail: Workbench's dot, Future's options, Folio's options.
            func rail<V: View>(_ name: String, _ view: V, size: NSSize) -> String {
                let (window, host) = mount(view.padding(16).background(Color(nsColor: SilkwireTheme.windowNSColor)).silkwireAppearance(), size: size, appearance: appearance)
                let text = normalized(capture(host, "\(theme.name)-\(name)"))
                taken.append("\(theme.name)-\(name)")
                unmount(window)
                let (big, bigHost) = mount(view.padding(16).background(Color(nsColor: SilkwireTheme.windowNSColor)).silkwireAppearance().scaleEffect(4, anchor: .topLeading).frame(width: size.width * 4, height: size.height * 4, alignment: .topLeading),
                                           size: NSSize(width: size.width * 4, height: size.height * 4), appearance: appearance)
                _ = capture(bigHost, "\(theme.name)-\(name)-zoom4x")
                unmount(big)
                return text
            }
            let state = AlexandriaState(defaults: IsolatedDefaults(suiteName: "Silkwire.QuestionsPolishShots." + UUID().uuidString)!)
            text = rail("rail-workbench-dot", HStack(alignment: .top, spacing: 24) {
                ShotRail(caption: "A card waits on you") { AlexandriaRail(state: state, featuresEnabled: true, workbenchYouUp: 3).frame(height: 196) }
                ShotRail(caption: "Nothing waiting") { AlexandriaRail(state: state, featuresEnabled: true, workbenchYouUp: 0).frame(height: 196) }
            }, size: NSSize(width: 300, height: 260))
            check(text.contains("Forge") && !text.contains(" 3 "), "\(theme.name) rail-workbench-dot: no count on Workbench (read: \(text))")
            text = rail("rail-future", HStack(alignment: .top, spacing: 24) {
                ShotRail(caption: "Future: fairy dust") { AlexandriaRail(state: state, featuresEnabled: true).frame(height: 196) }
            }, size: NSSize(width: 160, height: 270))
            check(text.contains("Future") && text.contains("Alexandria") && text.contains("Forge"), "\(theme.name) rail-future: the rail as the app draws it (read: \(text))")
            text = rail("rail-folio-options", HStack(alignment: .top, spacing: 24) {
                ShotRail(caption: "Folded sheet") {
                    ShotRailButton(title: Alexandria.name) { Image(systemName: "building.columns").font(.system(size: 17)) }
                    ShotRailButton(title: "Folio") { FolioFoldedSheet().stroke(style: StrokeStyle(lineWidth: FairyDustRailIcon.lineWidth, lineCap: .round, lineJoin: .round)).frame(width: 18, height: 19) }
                }
                ShotRail(caption: "Sleeve, sheet rising") {
                    ShotRailButton(title: Alexandria.name) { Image(systemName: "building.columns").font(.system(size: 17)) }
                    ShotRailButton(title: "Folio") { FolioSleeveSheet().stroke(style: StrokeStyle(lineWidth: FairyDustRailIcon.lineWidth, lineCap: .round, lineJoin: .round)).frame(width: 18, height: 19) }
                }
            }, size: NSSize(width: 300, height: 260))
            check(text.contains("Folio") && text.contains("Alexandria"), "\(theme.name) rail-folio-options: both options beside Alexandria (read: \(text))")
        }
        NSApplication.shared.appearance = nil
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("QuestionsPolishShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
