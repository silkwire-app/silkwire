import Foundation

// Fresh install (Jason's MacBook, Nov 14): a new library starts with a placeholder "Silkwire"
// Project holding every teammate. After setup creates the person's own Project, that
// placeholder goes away, but only if nobody ever used it.
@main struct PlaceholderProjectTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        var placeholder = Project(); placeholder.name = "Silkwire"; placeholder.autoPlaceholder = true
        // Codex's review: a Project the person made themselves is never mistaken for the
        // placeholder, even with the same name, the default team and nothing in it.
        var lookalike = Project(); lookalike.name = "Silkwire"
        var lookalikeRoom = Conversation(); lookalikeRoom.projectID = lookalike.id
        check(!ConversationStore.isUnusedPlaceholder(lookalike, rooms: [lookalikeRoom]), "a user-made empty 'Silkwire' Project with the default team is kept")
        let storeSource = (try? String(contentsOfFile: "Sources/Silkwire/ConversationStore.swift", encoding: .utf8)) ?? ""
        check(storeSource.contains("project.name = \"Silkwire\"; project.autoPlaceholder = true"), "only the fresh-library placeholder is marked as automatic")
        check(storeSource.contains("proposal.autoPlaceholder = Self.placeholderMark(after: proposal, old:"), "every Project edit decides the automatic mark through one rule")
        // Codex's review of cd2d862: Set up later, then edit the Project without choosing
        // teammates, then reopen: still nobody on it, no recipients.
        var renamedOnly = placeholder; renamedOnly.name = "My ideas"; renamedOnly.icon = "planet"; renamedOnly.brief = "Sketches"
        renamedOnly.autoPlaceholder = ConversationStore.placeholderMark(after: renamedOnly, old: placeholder)
        check(renamedOnly.autoPlaceholder == true && ConversationStore.liveTeam(renamedOnly).isEmpty, "a name, icon or brief edit keeps the placeholder bare: no teammate wakes up")
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(renamedOnly))
        check(ConversationStore.liveTeam(reopened).isEmpty, "after saving and reopening, the edited placeholder still has no recipients")
        var picked = placeholder; picked.autoPlaceholder = nil; picked.participants = ["claude"]
        picked.autoPlaceholder = ConversationStore.placeholderMark(after: picked, old: placeholder)
        check(picked.autoPlaceholder == nil && ConversationStore.liveTeam(picked) == ["claude"], "choosing a teammate in the editor makes exactly that teammate live")
        var allThree = placeholder; allThree.autoPlaceholder = nil
        allThree.autoPlaceholder = ConversationStore.placeholderMark(after: allThree, old: placeholder)
        check(ConversationStore.liveTeam(allThree) == Project().participants, "ticking all three on purpose gives all three")
        // Codex's review of d9cc793: an icon- or colour-only change makes the starter Project
        // the person's, so setup keeps it, yet it still has nobody on it.
        var iconOnly = placeholder; iconOnly.icon = "planet"
        iconOnly.autoPlaceholder = ConversationStore.placeholderMark(after: iconOnly, old: placeholder)
        check(!ConversationStore.isUnusedPlaceholder(iconOnly, rooms: []) && ConversationStore.liveTeam(iconOnly).isEmpty, "an icon-only change keeps the Project (never retired) and its team empty")
        var colourOnly = placeholder; colourOnly.color = "mint"
        colourOnly.autoPlaceholder = ConversationStore.placeholderMark(after: colourOnly, old: placeholder)
        check(!ConversationStore.isUnusedPlaceholder(colourOnly, rooms: []) && ConversationStore.liveTeam(colourOnly).isEmpty, "a colour-only change keeps the Project and its team empty")
        var ownEdit = lookalike; ownEdit.name = "Renamed"
        check(ConversationStore.placeholderMark(after: ownEdit, old: lookalike) == nil, "a person's own Project never gains the automatic mark")
        let editorSource = (try? String(contentsOfFile: "Sources/Silkwire/WorkspacePanels.swift", encoding: .utf8)) ?? ""
        check(editorSource.contains("ConversationStore.liveTeam(project).contains(agent)") && editorSource.contains("project.autoPlaceholder = nil"), "the Project editor shows the live team and only a team choice clears the mark")
        let appSource = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        check(appSource.contains("!ConversationStore.isUnusedPlaceholder(project, rooms: store.conversations)"), "the sidebar never shows the untouched placeholder (before setup or after Set up later)")
        var emptyRoom = Conversation(); emptyRoom.projectID = placeholder.id
        check(ConversationStore.isUnusedPlaceholder(placeholder, rooms: [emptyRoom]), "an untouched placeholder with an empty room is retired")
        // Codex's review: a bare start, not a hidden team. The placeholder has nobody on it,
        // so after Set up later no unchosen teammate connects, receives or shows as a recipient.
        check(ConversationStore.liveTeam(placeholder).isEmpty, "the automatic placeholder has no live teammates")
        check(ConversationStore.liveTeam(lookalike) == lookalike.participants, "a person's own Project keeps its whole team")
        var chosen = placeholder; chosen.autoPlaceholder = nil; chosen.participants = ConversationStore.liveTeam(placeholder) + ["codex"]
        check(ConversationStore.liveTeam(chosen) == ["codex"], "adding a teammate to the placeholder from Connections gives exactly that one teammate")
        let liveSource = (try? String(contentsOfFile: "Sources/Silkwire/ConversationStore.swift", encoding: .utf8)) ?? ""
        check(!liveSource.contains("?.participants ?? [\"eve\", \"claude\", \"codex\"]") && liveSource.components(separatedBy: ".map(Self.liveTeam)").count - 1 == 4, "every room roster (active room, previous room, background rooms) goes through the live team")
        check(ConversationStore.isUnusedPlaceholder(placeholder, rooms: []), "an untouched placeholder with no rooms is retired")

        var renamed = placeholder; renamed.name = "My Silkwire work"
        check(!ConversationStore.isUnusedPlaceholder(renamed, rooms: [emptyRoom]), "a renamed Project is kept")
        var trimmed = placeholder; trimmed.participants = ["claude"]
        check(!ConversationStore.isUnusedPlaceholder(trimmed, rooms: [emptyRoom]), "a Project whose team was changed is kept")
        var briefed = placeholder; briefed.brief = "Our app"
        check(!ConversationStore.isUnusedPlaceholder(briefed, rooms: [emptyRoom]), "a Project with a brief is kept")
        var noted = placeholder; noted.memory = [MemoryNote(kind: "decision", text: "keep me", author: "Claude")]
        check(!ConversationStore.isUnusedPlaceholder(noted, rooms: [emptyRoom]), "a Project with saved notes is kept")

        let onboarding = (try? String(contentsOfFile: "Sources/Silkwire/Onboarding.swift", encoding: .utf8)) ?? ""
        check(onboarding.contains("store.retireUnusedPlaceholder(keeping: project.id)"), "setup retires the placeholder after creating the person's Project")
        // Redesign 4: Add to Project lives in Settings › Projects; Install for me on the teammate's page.
        let projectsSettings = (try? String(contentsOfFile: "Sources/Silkwire/ProjectsSettingsSections.swift", encoding: .utf8)) ?? ""
        let teammatePage = (try? String(contentsOfFile: "Sources/Silkwire/TeammatePage.swift", encoding: .utf8)) ?? ""
        check(projectsSettings.contains("Add teammate to Project…") && teammatePage.contains("Install for me…"), "Settings offers Add teammate to Project and Install for me")
        let claude = (try? String(contentsOfFile: "Sources/Silkwire/NativeClaudeTransport.swift", encoding: .utf8)) ?? ""
        check(!claude.isEmpty && !claude.contains("alongside Jason, Eve and Codex"), "Claude's opening instructions name no fixed team")

        // MacBook pass 2 (Nov 15): no error banner for a teammate-less Project, no Claude Code label without Claude Code
        let store = (try? String(contentsOfFile: "Sources/Silkwire/ConversationStore.swift", encoding: .utf8)) ?? ""
        check(store.contains("guard !roomParticipants.isEmpty else { status = Self.noTeammatesStatus; return }"), "a Project with no teammates doesn't ask the room to connect (no 'Invalid room' banner)")
        check(!ConversationStore.noTeammatesStatus.lowercased().contains("invalid") && ConversationStore.noTeammatesStatus.contains("No teammates yet"), "the empty-team status is plain and friendly")
        let studio = (try? String(contentsOfFile: "Sources/Silkwire/StudioControls.swift", encoding: .utf8)) ?? ""
        let revisionSource = (try? String(contentsOfFile: "Sources/Silkwire/RevisionStatus.swift", encoding: .utf8)) ?? ""
        if let guardRange = revisionSource.range(of: "guard await developerGitInstalled() else"), let gitRange = revisionSource.range(of: "executable: \"/usr/bin/git\"") {
            check(guardRange.lowerBound < gitRange.lowerBound && revisionSource.contains("/usr/bin/xcode-select"), "a fresh Mac without developer tools never runs the git stub (no install popup) when a room connects")
        } else { check(false, "a fresh Mac without developer tools never runs the git stub (no install popup) when a room connects") }
        check(SourceRevision.gitMissing.contains("nothing needed"), "the skipped revision read says plainly that nothing is needed")
        check(!studio.contains("\"Shown in Claude Code\"") && studio.contains("UsageRow.rows(store.usageBook"), "the usage corner never says 'Shown in Claude Code'; since sidebar-usage-1 (Dec 2) its rows are by provider, always shown")

        // MacBook pass 3 (Nov 15): Codex quit with 'code 1' and Silkwire threw its reason away.
        // Codex's reviews: report only a fixed category, never Codex's own words.
        func category(_ s: String) -> String { NativeCodexRPC.diagnosticCategory(from: Data(s.utf8)) ?? "" }
        let configLeak = category("ERROR failed to parse config.toml {\"password\":\"two word secret\"}")
        check(configLeak == "Codex couldn't read its settings (configuration error)." && !configLeak.contains("secret") && !configLeak.contains("word"), "a settings error becomes a fixed category; a multi-word password never appears")
        let basic = category("ERROR Authorization: Basic dXNlcjpwYXNz")
        check(!basic.contains("dXNl") && !basic.contains("Basic") && basic.hasPrefix("Codex "), "an encoded credential never appears; unknown errors get the generic category")
        check(category("error: unexpected argument '--listen' found") == "Codex didn't accept Silkwire's launch options (possibly a different Codex version).", "a launch-option mismatch is named plainly")
        check(category("Error: not logged in. PIN 4821").contains("isn't signed in") && !category("Error: not logged in. PIN 4821").contains("4821"), "sign-in errors are named; short numbers like PINs never appear")
        check(NativeCodexRPC.diagnosticCategory(from: Data()) == nil && NativeCodexRPC.diagnosticCategory(from: Data("  \n".utf8)) == nil, "no error output means no made-up reason")
        let codexTransport = (try? String(contentsOfFile: "Sources/Silkwire/NativeCodexTransport.swift", encoding: .utf8)) ?? ""
        check(codexTransport.contains("ConnectionLog.record(agent: \"codex\", event: \"codex-error\"") && codexTransport.contains("self?.captureStderr($0)"), "when Codex stops, its reason is written to Connection history")

        print(failures == 0 ? "PASS: \(checks) placeholder checks" : "FAIL: \(checks - failures)/\(checks) placeholder checks")
        if failures > 0 { exit(1) }
    }
}
