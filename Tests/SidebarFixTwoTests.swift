import AppKit
import Foundation

// Sidebar fix 2 (Jason's corrections, Dec 4; reviewer Codex). The rules, without windows:
//   1. Ari walks along the divider: random distances, short pauses, turns in place before walking
//      back, always faces the way she moves (never moonwalks), stays inside the sidebar with a
//      margin, also while the sidebar is resized mid-walk.
//      Ari turn fix (Jason, Dec 3): her turn is 7834c6b's: instant, a whole mirror image, no squeeze.
//   3/4. The room top bar's "…⌄" menu and pin are gone. Their commands: Project Brief in the Project's
//      "···"; Rename, Archive, Export Markdown and Delete on the room itself. "Install in Staging…" is
//      gone with the menu (Jason, Dec 3 addendum); the installer is kept. Export acts on the room
//      chosen, not the open one.
// The real app view (right-click, the "···" menu, pictures, the clip) is SidebarFixTwoShotsTests.

@MainActor private final class FixTwoTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-fix-two-" + UUID().uuidString); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("no providers") }
}

/// Repeatable random numbers (SplitMix64).
struct FixTwoRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@main struct SidebarFixTwoTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        let ariSource = try String(contentsOfFile: "Sources/Silkwire/AriOnWire.swift", encoding: .utf8)
        let strollSource = try String(contentsOfFile: "Sources/Silkwire/AriDividerStroll.swift", encoding: .utf8)

        // MARK: 1. Ari walks along the divider
        print("== 1. Ari on the divider")
        for finish in [AriWalkModel.Finish.midnight, .graphite] {
            let mark = AriMarkLayout(kind: .strand, finish: finish, violet: finish == .midnight, small: true)
            let scale = Double(AriSidebar.ariWidth / (mark.model.right - mark.model.left))
            let inset = AriSidebar.strollInset(mark: mark)
            let margin = CGFloat(AriDividerStroll.margin)
            // Three widths she meets while walking: the narrow sidebar (as drawn), the widest, one between.
            let widths: [CGFloat] = [255.5, 350, 300]
            for seed: UInt64 in [1, 7, 42] {
                let label = "\(finish) seed \(seed)"
                var random = FixTwoRandom(state: seed)
                let walker = AriWalker(); walker.cadence = AriSidebar.strollCadence
                var t = 1_000.0
                let stroll = AriDividerStroll(now: t)
                var width = widths[0]
                var last = stroll.position, lastFacing = stroll.heading
                var moonwalks = 0, turnsSeen = 0, outside = 0, resizesMidWalk = 0, frames = 0
                var between = 0, turnedBeforeWalk = true, turnedOnTheSpot = true, stepAfterTurn: [Double] = []
                var turnedAt: Double?
                var restStarted: Double?, rests: [Double] = []
                var headingBeforeRest = stroll.heading
                while t < 1_000 + 240 {
                    t += 1.0 / 60; frames += 1
                    // The sidebar is dragged now and then, often in the middle of a walk.
                    if frames % 157 == 0 { let next = widths[(widths.firstIndex(of: width)! + 1) % widths.count]; if !stroll.isResting { resizesMidWalk += 1 }; width = next }
                    if stroll.restIsOver(at: t) { stroll.wake() }
                    walker.advance(to: t, model: mark.model, reduceMotion: false)
                    let travel = Double(AriSidebar.strollTravel(width: width, mark: mark))
                    stroll.step(now: t, walker: walker, model: mark.model, scale: scale, travel: travel, using: &random)
                    let facing = stroll.heading
                    if abs(abs(facing) - 1) > 1e-9 { between += 1 }             // drawn part-way round
                    let moved = stroll.position - last
                    if facing != lastFacing {                                    // she turned this frame
                        turnsSeen += 1; turnedAt = t
                        if abs(moved) > 1e-9 { turnedOnTheSpot = false }         // stepped as she turned
                    } else if abs(moved) > 1e-9, let turned = turnedAt { stepAfterTurn.append(t - turned); turnedAt = nil }
                    if abs(moved) > 1e-9 {
                        if (moved > 0) != (facing > 0) { moonwalks += 1 }       // moving one way, facing the other
                    }
                    // Every new walk the other way began with a turn.
                    if stroll.isResting { if restStarted == nil { restStarted = t; headingBeforeRest = stroll.heading } }
                    else if let started = restStarted { rests.append(t - started); restStarted = nil
                        // A walk the other way: she turned on this very frame, where she stood.
                        if case .walking = stroll.phase, stroll.heading != headingBeforeRest, stroll.turns.last != t { turnedBeforeWalk = false }
                    }
                    let frame = AriSidebar.strollPlacement(width: width, lineY: 64, position: stroll.position, mark: mark)
                    if frame.minX + inset < margin - 0.01 || frame.maxX - inset > width - margin + 0.01 { outside += 1 }
                    last = stroll.position; lastFacing = facing
                }
                let lengths = stroll.walks.map { abs($0.to - $0.from) }
                let shortest = lengths.min() ?? 0, longest = lengths.max() ?? 0
                check(stroll.walks.count >= 8, "\(label): she walks again and again over four minutes (\(stroll.walks.count) walks)")
                check(longest > shortest * 2 && Set(lengths.map { Int($0 * 100) }).count >= 5, "\(label): her walks are random distances (\(String(format: "%.2f", shortest))–\(String(format: "%.2f", longest)) of her travel)")
                check(moonwalks == 0, "\(label): she always faces the way she moves; never moonwalks (\(moonwalks) frames otherwise)")
                check(turnsSeen >= 2 && turnsSeen == stroll.turns.count && turnedBeforeWalk && turnedOnTheSpot
                      && stepAfterTurn.count == turnsSeen && stepAfterTurn.allSatisfy { $0 > 0 },
                      "\(label): to go back she turns first, on the spot, and is drawn facing the new way before her first step (\(turnsSeen) turns; first step \(String(format: "%.3f", stepAfterTurn.min() ?? 0))–\(String(format: "%.3f", stepAfterTurn.max() ?? 0)) s after)")
                check(between == 0, "\(label): her turn takes no time, as in 7834c6b: never drawn part-way round, no squeeze (\(between) frames in between)")
                let restsBetween = rests.dropFirst()
                check(!restsBetween.isEmpty && restsBetween.allSatisfy { $0 >= AriDividerStroll.restRange.lowerBound - 0.05 && $0 <= AriDividerStroll.restRange.upperBound + 2 },
                      "\(label): short pauses between walks (\(String(format: "%.1f", restsBetween.min() ?? 0))–\(String(format: "%.1f", restsBetween.max() ?? 0)) s)")
                check(outside == 0 && resizesMidWalk >= 3, "\(label): inside the sidebar with a \(Int(margin)) pt margin in every frame, through \(resizesMidWalk) resizes mid-walk")
            }
            let turnTest = AriDividerStroll(now: 0)
            check(turnTest.heading == -1, "\(finish): she starts facing left, as drawn")
            let centred = AriSidebar.strollPlacement(width: 300, lineY: 64, position: 0.5, mark: mark), still = AriSidebar.dividerPlacement(width: 300, lineY: 64, mark: mark)
            check(abs(centred.midX - still.midX) < 0.001 && abs(centred.minY - still.minY) < 0.001, "\(finish): halfway along she is exactly where Reduce Motion keeps her: centred, feet on the line")
            let tiny = AriSidebar.strollPlacement(width: 60, lineY: 64, position: 0.9, mark: mark)
            check(abs(tiny.midX - 30) < 0.001, "\(finish): with no room to walk she stays centred")
        }
        check(!strollSource.contains("moonwalking") && !strollSource.contains("moonwalkOdds"),
              "the divider walk has no moonwalk")
        guard let divStart = ariSource.range(of: "struct AriOnDivider: View {"), let divEnd = ariSource.range(of: "extension AriSidebar {", range: divStart.upperBound..<ariSource.endIndex) else { throw nativeFailure("AriOnDivider not found") }
        let divider = String(ariSource[divStart.lowerBound..<divEnd.lowerBound])
        check(divider.contains("private var still: Bool { reduceMotion || systemReduceMotion }") && divider.contains("if still {\n                    place = AriSidebar.dividerPlacement(width: size.width")
              && divider.contains("paused: still || !animating"), "Reduce Motion (the app's or the Mac's): she stands still, centred, and her clock is paused")
        check(app.contains("AriOnDivider(lineY: sidebarDividerY, reduceMotion: store.preferences.reduceMotion)"), "the sidebar follows the app's Reduce Motion setting")
        check(divider.contains("strand: false") && !divider.contains("drawWire") && !divider.contains("wordLayout"), "no second line under her: the divider is her wire")

        // Ari turn fix (Jason, Dec 3): the turn is 7834c6b's. That build's wire Ari (AriStroll and
        // AriOnWire, still in this tree byte for byte) turns by changing her heading in AriStroll.turn and
        // drawing her mirrored, whole, about her middle on the next frame: it takes no time.
        print("== Ari's turn, as in 7834c6b")
        guard let wireStart = ariSource.range(of: "struct AriOnWire: View {"), let wireEnd = ariSource.range(of: "/// Jason's Easter egg", range: wireStart.upperBound..<ariSource.endIndex),
              let strollStart = ariSource.range(of: "final class AriStroll {"), let strollEnd = ariSource.range(of: "struct AriOnWire: View {") else { throw nativeFailure("7834c6b's AriStroll/AriOnWire not found") }
        let oldWire = String(ariSource[wireStart.lowerBound..<wireEnd.lowerBound]), oldStroll = String(ariSource[strollStart.lowerBound..<strollEnd.lowerBound])
        let oldTurnIsInstant = oldWire.contains("if stroll.mirrored { ari.scaleBy(x: -1, y: 1) }") && !oldStroll.lowercased().contains("duration") && !oldWire.lowercased().contains("duration")
        var oldRandom = FixTwoRandom(state: 3)
        let old = AriStroll(using: &oldRandom)
        var oldTurns = 0
        for _ in 0..<200 {
            let before = old.mirrored
            old.turn(using: &oldRandom)                                // 7834c6b: the turn is this one call, no clock
            if old.mirrored != before { oldTurns += 1 }
        }
        let turn7834c6b = 0.0                                          // seconds: measured above, nothing in between
        check(oldTurnIsInstant && oldTurns > 10, "7834c6b's turn: one call flips her, drawn mirrored whole on the next frame, no timing (\(oldTurns) turns in 200 calls)")
        check(AriDividerStroll.turnDuration == turn7834c6b, "the turn's duration matches 7834c6b's: \(AriDividerStroll.turnDuration) s = \(turn7834c6b) s")
        check(divider.contains("if facing > 0 { ari.scaleBy(x: -1, y: 1) }") && !divider.contains("max(0.2") && !strollSource.contains("0.55") && !strollSource.contains("cos(.pi"),
              "she's drawn while turning as in 7834c6b: mirrored whole about her middle; the half-second squeeze to a fifth of her width is gone")

        // MARK: 2. The rail's border
        print("== 2. Border before the Alexandria column")
        let alexandria = try String(contentsOfFile: "Sources/Silkwire/AlexandriaView.swift", encoding: .utf8)
        check(alexandria.contains(".overlay(alignment: .leading) { Rectangle().fill(SilkwireTheme.line).frame(width: 1).ignoresSafeArea(.container, edges: .top) }"),
              "the rail's left border runs up through the title-bar strip (checked in the pixels in SidebarFixTwoShotsTests)")

        // MARK: 3/4. The top bar's menu and pin, and where their commands went
        print("== 3/4. Top bar")
        guard let headerStart = app.range(of: "private var conversationHeader: some View {"), let headerEnd = app.range(of: "// Site-wide search:", range: headerStart.upperBound..<app.endIndex) else { throw nativeFailure("header not found") }
        let header = String(app[headerStart.lowerBound..<headerEnd.lowerBound])
        check(!header.contains("Menu {") && !header.contains("Image(systemName: \"ellipsis\")") && !app.contains("Room actions and export"), "the room top bar has no \"…⌄\" menu")
        check(!header.contains("Image(systemName: \"pin\")") && !app.contains("showBrief") && !app.contains("Show Project brief"), "the room top bar has no pin")
        check(RoomAction.menu == [.rename, .archive, .exportMarkdown, .deletePermanently] && RoomAction.allCases.count == 4, "a room's menu: Rename, Archive, Export Markdown, Delete permanently")
        // Jason's decision (Dec 3 addendum): "Install in Staging…" goes with the "…⌄" menu and is added
        // nowhere else (no app, Project or room menu). The installer behind it stays.
        let sourceFolder = URL(fileURLWithPath: "Sources/Silkwire", isDirectory: true)
        var entries: [String] = []
        for file in try FileManager.default.contentsOfDirectory(at: sourceFolder, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.components(separatedBy: "\n") where line.contains("Install in Staging…") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                entries.append(file.lastPathComponent + ": " + line.trimmingCharacters(in: .whitespaces))
            }
        }
        check(entries.isEmpty, "no menu entry \"Install in Staging…\" anywhere in the app, in any build (\(entries))")
        // Update window 1: the Update sheet is the new window; the older installer stays, reached by
        // Advanced › Choose app… in Staging only.
        check(app.contains(".sheet(isPresented: $store.stagingChooseAppPresented) { if store.environment.staging { StagingInstallView(store: store) } }") && FileManager.default.fileExists(atPath: "Sources/Silkwire/StagingInstallView.swift"),
              "the installer is kept: its sheet (Choose app…) and StagingInstallView are still there")
        check(RoomAction.exportMarkdown.title(archived: false) == "Export Markdown…" && RoomAction.archive.title(archived: true) == "Restore room" && RoomAction.deletePermanently.title(archived: false) == "Delete permanently…",
              "the commands keep their names")
        check(app.contains(".contextMenu { conversationActions(room) }") && app.contains("store.exportConversation(room.id)") && app.contains("deleteID = room.id; confirmingDeletion = true"),
              "right-click a room: its commands act on that room")
        check(RoomAction.deleteTitle("Pricing page") == "Permanently delete “Pricing page”?" && app.contains("RoomAction.deleteTitle(deleteID.flatMap { store.savedConversation($0)?.title }"),
              "Delete permanently still asks first, and names the room")
        guard let menuStart = app.range(of: "Button(\"New room\") { openNewConversation(in: project) }"), let menuEnd = app.range(of: "SidebarMenuGlyph()", range: menuStart.upperBound..<app.endIndex) else { throw nativeFailure("Project menu not found") }
        let projectMenu = String(app[menuStart.lowerBound..<menuEnd.lowerBound])
        check(projectMenu.contains("Button(\"Project Brief\") { readingBrief = project }") && projectMenu.contains("Button(\"Edit Project…\")"), "Project Brief is in the Project's \"···\" menu, beside New room and Edit Project…")
        check(app.contains(".sheet(item: $readingBrief) { project in ProjectBriefReader(project: project) }"), "it opens that Project's brief to read, not the editor")
        var withBrief = Project(); withBrief.name = "Bike co-op"; withBrief.brief = "  Repair nights on Tuesdays.  "
        var noBrief = Project(); noBrief.brief = "   "
        check(ProjectBriefReader.text(withBrief) == "Repair nights on Tuesdays." && ProjectBriefReader.text(noBrief) == nil, "the reader shows the brief, or says there's none yet")

        // Export acts on the room chosen, with another open.
        print("== Export")
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SidebarFixTwo-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        var project = Project(); project.name = "Booking app"; project.participants = ["claude"]; project.autoPlaceholder = false
        var roomA = Conversation(); roomA.projectID = project.id; roomA.title = "Collaboration"; roomA.roomMembers = ["claude"]
        roomA.messages = [Message(author: "Claude", text: "Room A says the slot holds for ten minutes.", state: "completed", createdAt: Date())]
        var roomB = Conversation(); roomB.projectID = project.id; roomB.title = "Pricing page"; roomB.roomMembers = ["claude"]
        roomB.messages = [Message(author: "Claude", text: "Room B says the monthly plan is the default.", state: "completed", createdAt: Date())]
        var preferences = WorkspacePreferences(); preferences.backgroundRoom = false
        var workspace = ConversationWorkspace(activeID: roomA.id, conversations: [roomA, roomB], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in FixTwoTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open") }
        store.usageAttemptedForTesting(at: Date())
        var suggested: [String] = []
        let exports = base.appendingPathComponent("Exports"); try files.createDirectory(at: exports, withIntermediateDirectories: true)
        ConversationStore.exportDestinationForTesting = { name in suggested.append(name); return exports.appendingPathComponent(name) }
        defer { ConversationStore.exportDestinationForTesting = nil }
        check(store.conversation.id == roomA.id, "Room A is open")
        store.exportConversation(roomB.id)
        let exported = (try? String(contentsOf: exports.appendingPathComponent("Pricing page.md"), encoding: .utf8)) ?? ""
        check(suggested == ["Pricing page.md"] && exported.hasPrefix("# Pricing page") && exported.contains("Room B says the monthly plan") && !exported.contains("Room A says"),
              "with Room A open, exporting Room B writes Room B (\(suggested))")
        check(store.conversation.id == roomA.id, "exporting Room B leaves Room A open")
        store.exportConversation()
        let open = (try? String(contentsOf: exports.appendingPathComponent("Collaboration.md"), encoding: .utf8)) ?? ""
        check(open.contains("Room A says") && !open.contains("Room B says"), "with no room named, Export writes the open room, as before")

        print("SidebarFixTwoTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
