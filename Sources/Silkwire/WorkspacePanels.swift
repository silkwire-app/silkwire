import SwiftUI

struct ProjectEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var project: Project
    @State private var conversationName = ""
    @State private var appliedStarterTeam = false
    @State private var destinationChoice: ProjectFolderChoice?
    @State private var folderProblem: String?
    @State private var destinationProblem: String?
    var isNew: Bool
    /// Tests drive the sheet as a person would (first-project-folder-1). Set before mounting.
    static var testDriver: ProjectEditorTestDriver?
    @ObservedObject var store: ConversationStore
    @FocusState private var focus: Field?
    private enum Field: Hashable { case name, room, brief, sharedFolder(UUID) }
    /// Tests and the private test copy size the sheet as on a smaller screen (a MacBook's
    /// visible height); nil in the app, which uses the real screen.
    static var visibleScreenHeight: CGFloat?
    /// Tests learn where the sheet drew its parts (window points, top-left origin): "sheet", "fields" (the
    /// scrolling form), "name", "cancel", "primary" and "reason". Nil in the app.
    static var testFrames: ((String, CGRect) -> Void)?
    private var sheetHeight: CGFloat {
        min(isNew ? 860 : 820, (Self.visibleScreenHeight ?? NSScreen.main?.visibleFrame.height ?? 900) - 100)
    }
    var body: some View {
        // Drawn like onboarding (round 2): its serif title, card fields and surfaces, the setup
        // buttons, and the theme's focus ring and glow. The user's icon and color stay in the title.
        VStack(spacing: 0) { ScrollView { VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) { ProjectIcon(project: project, size: 34); ProjectSheet.title(isNew ? "Create Project" : "Project Settings"); Spacer() }
            VStack(alignment: .leading, spacing: 8) {
                ProjectSheet.label("Project name")
                TextField("Project name", text: $project.name).focused($focus, equals: .name)
                    .modifier(ProjectSheetField(focused: focus == .name)).accessibilityLabel("Project name")
                    .modifier(ReportFrame(key: "name"))
            }
            if isNew {
                VStack(alignment: .leading, spacing: 8) {
                    ProjectSheet.label("First room")
                    TextField("Room name", text: $conversationName).focused($focus, equals: .room)
                        .modifier(ProjectSheetField(focused: focus == .room)).accessibilityLabel("First room")
                }
            }
            ProjectDestinationPicker(home: store.preferences.projectsHome, projectName: project.name,
                                     environment: store.environment, choice: $destinationChoice,
                                     problem: $destinationProblem, check: destinationCheck)
            if let folderProblem { ProjectSheet.problem(folderProblem) }
            HStack(spacing: 24) {
                Picker("Icon", selection: $project.icon) {
                    Text("Spider").tag("spider"); Text("Rocket").tag("rocket"); Text("Planet").tag("planet"); Text("Folder").tag("folder"); Text("Star").tag("star")
                }.fixedSize()
                Picker("Color", selection: $project.color) { Text("Violet").tag("violet"); Text("Mint").tag("mint"); Text("Peach").tag("peach"); Text("Blue").tag("blue"); Text("Silver").tag("silver") }.fixedSize()
                Spacer()
            }.foregroundStyle(SetupColors.text)
            VStack(alignment: .leading, spacing: 10) {
                ProjectSheet.label("Participants")
                ProjectSheet.note("You are always here. Choose who can receive new messages in this Project.")
                let choices = store.projectEditorTeammates(project, isNew: isNew)
                ForEach(choices, id: \.self) { agent in
                    let display = names[agent] ?? agent
                    // Ticks show who is really on the Project: nobody yet for a fresh library's placeholder.
                    Toggle(isOn: Binding(get: { ConversationStore.liveTeam(project).contains(agent) || store.projectTeammateTicked(agent, in: project) }, set: { enabled in
                        let wasPlaceholder = project.autoPlaceholder == true
                        // Append or remove this one person. Never rebuild the saved team from the
                        // names on screen: a teammate the list skipped would be dropped.
                        store.setProjectTeammate(agent, included: enabled, on: &project)
                        if wasPlaceholder && enabled && !OpenRouterSeat.owns(agent) { project.autoPlaceholder = nil }
                    })) { HStack { InitialCircle(name: display); Text(display).foregroundStyle(SilkwireTheme.identity(display)) } }.toggleStyle(.checkbox)
                }
            }.modifier(ProjectSheetCard())
            VStack(alignment: .leading, spacing: 8) {
                Picker("Reply order", selection: Binding(get: { project.replyOrder ?? "rotating" }, set: { project.replyOrder = $0 })) {
                    ForEach(ReplyOrdering.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }.fixedSize().foregroundStyle(SetupColors.text)
                ProjectSheet.note("Rotating changes the first speaker each turn. Random shuffles once per turn; order stays fixed while replies run.")
            }
            VStack(alignment: .leading, spacing: 12) {
                Toggle("\(AppEdition.trustedName): let the team edit, build and test", isOn: Binding(get: { store.trustsStaging(project) }, set: { project.trustedStaging = $0 })).toggleStyle(.checkbox)
                    .foregroundStyle(SetupColors.text)
                ProjectSheet.note("Allow this Project’s teammates to read, edit, build, test and copy \(AppEdition.stagingWord)data for diagnostics in private workspaces. This choice is remembered across rooms and restarts. Installation, original libraries, account changes, pushes and publishing need separate approval.")
                if !isNew, let saved = store.projects.first(where: { $0.id == project.id }), store.trustsStaging(saved) {
                    Button("Revoke standing access now") {
                        project.trustedStaging = false
                        Task { await store.revokeStagingAccess(project.id) }
                    }.buttonStyle(SetupSecondaryButtonStyle(compact: true)).help("Stops active and queued \(AppEdition.stagingWork) immediately, then saves the revocation.")
                }
                if store.environment.stagingChrome {
                    Button("Recover exact installed \(AppEdition.stagingWord)source") { Task { await store.useInstalledStagingSource() } }
                        .buttonStyle(SetupSecondaryButtonStyle(compact: true)).disabled(!store.canChangeConversation)
                }
            }.modifier(ProjectSheetCard())
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ProjectSheet.label("Folders to share with teammates (optional)")
                    Spacer()
                    Button("Share a folder…") { chooseFolder() }.buttonStyle(SetupSecondaryButtonStyle(compact: true)).disabled(project.connectedFolders.count >= 8)
                }
                ProjectSheet.note("Not needed to create a project. A shared folder lets this project’s teammates read eligible files in it and its subfolders. It’s separate from where finished files are saved, above.")
                ForEach(project.connectedFolders) { folder in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            TextField("Folder name", text: Binding(get: { project.connectedFolders.first { $0.id == folder.id }?.name ?? "" }, set: { value in editFolder(folder.id) { $0.name = limitedUTF16(value, to: 80) } }))
                                .focused($focus, equals: .sharedFolder(folder.id)).modifier(ProjectSheetField(focused: focus == .sharedFolder(folder.id), radius: 8))
                            Button("Remove") { project.folders = project.connectedFolders.filter { $0.id != folder.id }; project.folderPath = nil; project.folderBookmark = nil }
                                .buttonStyle(SetupSecondaryButtonStyle(compact: true))
                        }
                        Toggle("Allow private editing, builds, tests and Git bundle imports", isOn: Binding(get: { project.connectedFolders.first { $0.id == folder.id }?.builderAllowed == true }, set: { enabled in editFolder(folder.id) { $0.builderAllowed = enabled } })).toggleStyle(.checkbox).font(.caption)
                            .foregroundStyle(SetupColors.text)
                            .disabled(!store.environment.permitsReading(URL(fileURLWithPath: folder.path)))
                        if !store.environment.permitsReading(URL(fileURLWithPath: folder.path)) { ProjectSheet.note("This folder is unavailable or protected. Choose an ordinary Project folder.") }
                        Text(folder.path).font(.system(size: 11.5)).foregroundStyle(SetupColors.text3).textSelection(.enabled)
                        ProjectSheet.note("All Project agents can read allowed files.")
                    }.padding(12).background(SetupColors.cardHover, in: RoundedRectangle(cornerRadius: 10))
                }
                if project.connectedFolders.isEmpty { ProjectSheet.note("No folders shared. Provider sign-in does not grant file access.") }
                Text("Reference reads exclude hidden files, secrets, dependencies, build output, links and binaries. \(AppEdition.trustedName) adds private editing/build/test workspaces and local Git bundle imports from folders you enable. Originals stay unchanged. Removing a grant stops future operations, not content already supplied.")
                    .font(.system(size: 11.5)).foregroundStyle(SetupColors.text3).fixedSize(horizontal: false, vertical: true)
            }.modifier(ProjectSheetCard())
            VStack(alignment: .leading, spacing: 8) {
                ProjectSheet.label("Project brief")
                ProjectSheet.note("Approved direction, current task, open questions. Saved here and supplied to each selected agent on every turn, separate from recent history.")
                TextEditor(text: Binding(get: { project.brief ?? "" }, set: { project.brief = limitedUTF16($0, to: 2000) }))
                    .font(.system(size: 14)).scrollContentBackground(.hidden).focused($focus, equals: .brief)
                    .padding(8).frame(height: 110)
                    .background(SetupColors.card, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(SetupColors.line2))
                    .overlay { if focus == .brief { RoundedRectangle(cornerRadius: 10).strokeBorder(WB.focus, lineWidth: 2).padding(-2).modifier(ThemeGlow(color: WB.focus)).allowsHitTesting(false) } }
                    .accessibilityLabel("Project brief")
                Text("\(project.brief?.utf16.count ?? 0) / 2,000 characters").font(.system(size: 11.5)).foregroundStyle(SetupColors.text3)
            }
        }.padding(.horizontal, 32).padding(.top, 28).padding(.bottom, 20) }.modifier(ReportFrame(key: "fields"))
            Rectangle().fill(SetupColors.line).frame(height: 1)
            // Pinned below the form, as onboarding's footer is: the buttons and why Create is off
            // are always in view, however far the fields are scrolled.
            HStack(spacing: 10) {
                Spacer()
                // Why the button is off, said beside it (first-project-folder-1).
                if let blockReason {
                    Text(blockReason).font(.system(size: 12.5)).foregroundStyle(SetupColors.text2).lineLimit(2).multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("create-project-reason").modifier(ReportFrame(key: "reason"))
                }
                Button("Cancel") { dismiss() }.buttonStyle(SetupSecondaryButtonStyle()).keyboardShortcut(.cancelAction).modifier(ReportFrame(key: "cancel"))
                Button(isNew ? "Create Project" : "Save", action: saveProject)
                    .buttonStyle(SetupPrimaryButtonStyle())
                    .disabled(blockReason != nil)
                    .keyboardShortcut(.defaultAction).modifier(ReportFrame(key: "primary"))
            }.frame(height: 68).padding(.horizontal, 24)
        }.frame(width: 610, height: sheetHeight).modifier(ReportFrame(key: "sheet"))
            .background(SetupColors.window)
            .foregroundStyle(SetupColors.text)
            .tint(SetupColors.accent)
            .silkwireAppearance()
            .onAppear {
                if let driver = Self.testDriver { register(driver) }
                if let destination = project.destination, destinationChoice == nil { destinationChoice = .existing(destination) }
                guard isNew, !appliedStarterTeam else { return }
                appliedStarterTeam = true
                let team = store.newProjectTeammates
                if !team.isEmpty { project.participants = team }
            }
    }
    /// The first thing stopping Create or Save, in the order a person fills the sheet; nil when ready.
    private var blockReason: String? {
        if !store.canChangeConversation { return "Finish or stop the current reply first." }
        if project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a project name." }
        if isNew && conversationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Name the first room." }
        if isNew && destinationChoice == nil { return "Choose where to save finished files." }
        if project.participants.isEmpty { return "Choose at least one participant." }
        if (project.brief?.utf16.count ?? 0) > 2000 { return "Shorten the project brief to 2,000 characters." }
        if !validFolderGrant(project) { return "A shared folder needs attention. Remove it and share it again." }
        return nil
    }
    private func destinationCheck(_ choice: ProjectFolderChoice) -> String? {
        choice.problem(existing: store.projects.filter { $0.id != project.id }, projectsHome: store.preferences.projectsHome)
    }
    private func register(_ driver: ProjectEditorTestDriver) {
        driver.setName = { project.name = $0 }
        driver.setRoom = { conversationName = $0 }
        driver.chooseFolder = {
            guard let outcome = ProjectDestinationPicker.chooseFolder(home: store.preferences.projectsHome, environment: store.environment, check: destinationCheck) else { return }
            switch outcome {
            case .success(let picked): destinationChoice = picked; destinationProblem = nil
            case .failure(let refusal): destinationProblem = refusal.message
            }
        }
        driver.submit = { if blockReason == nil { saveProject() } }
        driver.cancel = { dismiss() }
        driver.edit = { change in change(&project) }
        driver.project = { project }
        driver.read = {
            ProjectEditorTestDriver.Reading(name: project.name, room: conversationName, folder: destinationChoice?.path,
                                            enabled: blockReason == nil, reason: blockReason,
                                            problem: destinationProblem ?? folderProblem, sharedFolders: project.connectedFolders.count,
                                            trustedStaging: project.trustedStaging == true)
        }
    }
    private func saveProject() {
        project.name = String(project.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        do {
            if let choice = destinationChoice, choice != project.destination.map(ProjectFolderChoice.existing) {
                let location = try store.registerProjectFolder(choice, for: project.id)
                project.destination = location
                destinationChoice = .existing(location)
            }
            let title = String(conversationName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
            let saved = isNew ? store.createProject(project, conversationTitle: title) : store.updateProject(project)
            if saved { dismiss() }
            else { folderProblem = store.storageError ?? "Couldn’t save this project. Finish any active replies and try again." }
        } catch { folderProblem = error.localizedDescription }
    }

    private func editFolder(_ id: UUID, _ change: (inout ProjectFolder) -> Void) {
        var folders = project.connectedFolders
        if let i = folders.firstIndex(where: { $0.id == id }) { change(&folders[i]) }
        project.folders = folders; project.folderPath = nil; project.folderBookmark = nil
    }
    private func chooseFolder() {
        let panel = NSOpenPanel(); panel.title = "Share a Project folder read-only"; panel.prompt = "Choose folder"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        if let home = store.preferences.projectsHome, home.available { panel.directoryURL = home.url }
        panel.message = "Choose a named read-only root. All agents in this Project share read-only access. No editing or access above/beside it."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard canonical.path != "/" else { store.status = "Choose a specific Project folder, not the whole disk."; return }
        guard store.environment.permitsReading(canonical) else { store.status = "That folder is protected or unavailable. Choose a specific ordinary folder for this Project."; return }
        do {
            let bookmark = try canonical.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil)
            guard !project.connectedFolders.contains(where: { $0.path == canonical.path }) else { store.status = "That folder is already connected."; return }
            var folders = project.connectedFolders
            let suggested = limitedUTF16(canonical.lastPathComponent, to: 80)
            folders.append(ProjectFolder(name: suggested, path: canonical.path, bookmark: bookmark))
            project.folders = folders; project.folderPath = nil; project.folderBookmark = nil
        } catch { store.status = "Could not retain this folder’s read-only grant. \(error.localizedDescription)" }
    }

}
/// Tells a test where a part of the sheet is drawn (ProjectEditor.testFrames); nothing in the app.
private struct ReportFrame: ViewModifier {
    let key: String
    @ViewBuilder func body(content: Content) -> some View {
        if let report = ProjectEditor.testFrames {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { report(key, $0) }
        } else { content }
    }
}
@MainActor final class ProjectEditorTestDriver {
    struct Reading: Equatable {
        let name: String
        let room: String
        let folder: String?
        let enabled: Bool
        let reason: String?
        let problem: String?
        let sharedFolders: Int
        let trustedStaging: Bool
    }
    var setName: ((String) -> Void)?
    var setRoom: ((String) -> Void)?
    var chooseFolder: (() -> Void)?
    var submit: (() -> Void)?
    var cancel: (() -> Void)?
    /// Any edit a person could make in the sheet (icon, color, brief, team…), applied to its draft.
    var edit: ((( inout Project) -> Void) -> Void)?
    /// The sheet's draft as it stands.
    var project: (() -> Project)?
    var read: (() -> Reading)?
}
struct NativeSettingsView: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var notifications: CompletionNotifications
    var body: some View {
        // Settings can open before the notice is answered (⌘,): it asks the same question first,
        // so nothing in Settings checks or connects an account until then.
        if store.nameNoticeHeld { BetaNameNoticeView(store: store).padding(30).silkwireAppearance() }
        else { UnifiedSettingsView(store: store, notifications: notifications).silkwireAppearance() }
    }
}
struct NativeHelpView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack { SilkwireSpider().fill(SilkwireTheme.accent).frame(width: 34, height: 34); Text("Silkwire Help").font(.title2.weight(.semibold)); Spacer() }
            Text("Projects keep related rooms and participants together. Each room keeps its own history, draft and agent sessions.")
            Grid(alignment: .leading, horizontalSpacing: 30, verticalSpacing: 10) {
                row("⌘N", "New room in the current Project")
                row("⌘F", "Find in the current room")
                row("⌃⌘S", "Hide or show the sidebar")
                row("⌘,", "Settings")
                row("⌘↩", "Send")
                row("Esc", "Stop the active reply and remaining queue")
            }
            Divider()
            Text("Connection recovery").font(.headline)
            Text("Use the ··· menu beside an agent in the sidebar to connect, disconnect or stop a previous reply. Connect checks the saved session without resending your message or restarting healthy teammates.")
            Text("Teammates in Settings (⌘,) shows sign-ins, account and provider details, and app-default models. History and drafts stay saved when a connection closes; nothing replays automatically.").font(.callout).foregroundStyle(.secondary)
            Text("Search opens beside the room title with ⌘F. Room options contains auto-scroll; Resume appears when following is paused. The ⓘ beside Saved on this Mac opens per-agent history counts and shared-folder details inside the room.").font(.callout).foregroundStyle(.secondary)
            Text("One room works at a time. Finish or Stop its reply before switching. Export saves the selected room as Markdown.").font(.callout).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(28).frame(width: 520)
    }
    private func row(_ key: String, _ description: String) -> some View { GridRow { Text(key).font(.system(.body, design: .monospaced)).foregroundStyle(SilkwireTheme.accent); Text(description) } }
}

struct BuilderView: View {
    @ObservedObject var store: ConversationStore
    @Environment(\.dismiss) private var dismiss
    @State private var folderID: UUID?
    @State private var task = ""
    @State private var build = ""
    @State private var test = ""
    @State private var edit = true
    private var sources: [ProjectFolder] { (store.activeProject?.connectedFolders ?? []).filter { $0.builderAllowed == true } }
    private var source: ProjectFolder? { sources.first { $0.id == folderID } ?? sources.first }
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            HStack { Text("Builder · Codex").font(.title2.weight(.semibold)); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            Text("A concrete task, an isolated workspace, and evidence returned to this room. You approve integration after reviewing the diff; nothing merges, pushes or deploys automatically.").font(.callout).foregroundStyle(.secondary)
            if sources.isEmpty { Text("Enable Codex Builder editing & execution for an App Source folder in Project settings first. Reading remains shared with the Project team.").foregroundStyle(.orange) }
            else {
                Picker("App Source", selection: Binding(get: { source?.id ?? UUID() }, set: { folderID = $0 })) { ForEach(sources) { folder in Text(folder.name).tag(folder.id) } }
                if let source { Text(source.path).font(.caption).textSelection(.enabled) }
                Text("Task").font(.headline)
                TextEditor(text: Binding(get: { task }, set: { task = limitedUTF16($0, to: 24000) })).font(.callout).frame(height: 100).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(SilkwireTheme.wash(0.16)))
                Toggle("Let Codex edit in the isolated workspace", isOn: $edit).toggleStyle(.checkbox)
                TextField("Exact build command", text: $build).textFieldStyle(.roundedBorder)
                TextField("Exact test command", text: $test).textFieldStyle(.roundedBorder)
                Text("Start authorizes this task and these local commands in a private copy of committed source. A clean Git source is required. Network and writes outside the run are blocked; no installs or deployment. Provide at least one build or test command; a blank step is not run.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    if store.builderRunning { ProgressView().controlSize(.small); Button("Stop Builder") { store.stopBuilder() }.tint(.red) }
                    else { Button("Start isolated build") { if let source { store.startBuilder(folder: source, task: task, build: build, test: test, edit: edit) } }.buttonStyle(.borderedProminent).filledControl().disabled(!store.canChangeConversation || task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (build.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && test.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || build.utf16.count > 4000 || test.utf16.count > 4000) }
                    Spacer(); Text(store.builderStatus).font(.caption).foregroundStyle(.secondary)
                }
            }
            if !store.builderWorktree.isEmpty { HStack { Text(store.builderWorktree).font(.caption2).textSelection(.enabled); Spacer(); Button("Show workspace") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: store.builderWorktree) } } }
            if !store.builderOutput.isEmpty { Divider(); Text(store.builderOutput).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }.padding(24) }.frame(width: 760, height: min(820, (NSScreen.main?.visibleFrame.height ?? 950) - 100)).accentTint()
        .onAppear { task = limitedUTF16(store.builderTaskDraft.isEmpty ? store.conversation.draft : store.builderTaskDraft, to: 24000) }
    }
}

