import SwiftUI

/// The one folder a new project needs: where its rooms deliver files (first-project-folder-1).
/// It works without a Projects home: Choose folder… opens the macOS picker with New Folder on,
/// so the person can pick a dedicated folder or make one there, without Settings or Finder.
/// Picking registers nothing and shares nothing; that happens only at Create, and the folder is
/// never a read grant. Canceling the picker leaves the form as it was.
struct ProjectDestinationPicker: View {
    let home: ProjectLocation?
    let projectName: String
    let environment: WorkspaceEnvironment
    @Binding var choice: ProjectFolderChoice?
    @Binding var problem: String?
    /// The store's view of the choice (already registered, overlapping, the Projects home itself).
    var check: (ProjectFolderChoice) -> String? = { _ in nil }

    static let pickerTitle = "Choose a folder for this project"
    static let pickerMessage = "Choose a folder just for this project, or click New Folder to make one. Your home folder and all of Documents can’t be used."

    var body: some View {
        // Drawn like onboarding's Projects folder row (round 2): folder tile, name and path,
        // setup buttons, on an emphasized card that marks the one required choice.
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProjectSheet.label("Where to save finished files")
                Text("Required").font(.system(size: 11, weight: .semibold)).foregroundStyle(SetupColors.accentText)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(SetupColors.accentSoft, in: Capsule())
                Spacer()
            }
            ProjectSheet.note("Pick a folder just for this project. Teammates save the files they finish here. It isn’t shared with them for reading.")
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: choice == nil ? "folder.badge.questionmark" : "folder.fill").foregroundStyle(SetupColors.folder)
                    .frame(width: 36, height: 36).background(SetupColors.folderSoft, in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if let path = choice?.path {
                        Text(URL(fileURLWithPath: path).lastPathComponent).font(.system(size: 14, weight: .semibold))
                        Text(path).font(.system(size: 12.5)).foregroundStyle(SetupColors.text2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        if case .create = choice { ProjectSheet.note("Silkwire creates this folder when you click Create Project.") }
                    } else {
                        Text("Not chosen").font(.system(size: 14, weight: .semibold))
                        Text("Choose a folder, or make one with New Folder in the picker.").font(.system(size: 12.5)).foregroundStyle(SetupColors.text2)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button("Choose folder…") { chooseFolder() }
                    .buttonStyle(SetupSecondaryButtonStyle(compact: true))
                    .help("Pick an existing folder, or make one with New Folder in the picker.")
                if home?.available == true {
                    Button("Create in Projects home") { createInHome() }
                        .buttonStyle(SetupSecondaryButtonStyle(compact: true))
                        .disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help(home.map { "Makes a folder named after the project in \($0.path)" } ?? "")
                }
            }
            if let problem { ProjectSheet.problem(problem) }
        }
        .modifier(ProjectSheetCard(emphasized: choice == nil))
    }

    func chooseFolder() {
        guard let outcome = Self.chooseFolder(home: home, environment: environment, check: check) else { return }
        switch outcome {
        case .success(let picked): choice = picked; problem = nil
        case .failure(let refusal): problem = refusal.message
        }
    }

    func createInHome() {
        guard let home else { return }
        let next = ProjectFolderChoice.create(home: home, name: projectName)
        if let refusal = next.path == nil ? "Enter a project name that can be used as a folder name." : check(next) { problem = refusal; return }
        choice = next
        problem = nil
    }

    struct Refusal: Error { let message: String }

    /// nil when the person canceled the picker: nothing changes then.
    @MainActor static func chooseFolder(home: ProjectLocation?, environment: WorkspaceEnvironment,
                                        check: (ProjectFolderChoice) -> String?) -> Result<ProjectFolderChoice, Refusal>? {
        let documents = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)
        let start = home.flatMap { $0.available ? $0.url : nil } ?? documents
        guard let url = ProjectLocation.pick(title: pickerTitle, message: pickerMessage, start: start, canCreate: true) else { return nil }
        do {
            let picked = ProjectFolderChoice.existing(try .choose(url, environment: environment))
            if let refusal = check(picked) { return .failure(Refusal(message: refusal)) }
            return .success(picked)
        } catch { return .failure(Refusal(message: error.localizedDescription)) }
    }
}

struct ProjectLocationPermissions: View {
    @ObservedObject var store: ConversationStore
    @State private var refresh = 0

    var body: some View {
        Group {
            ProjectsHomeSettings(store: store, refresh: refresh)
            TeammateReadSettings(store: store, refresh: refresh)
        }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in refresh += 1 }
    }
}

struct ProjectsHomeSettings: View {
    @ObservedObject var store: ConversationStore
    @State private var problem: String?
    let refresh: Int

    var body: some View {
        let home = store.preferences.projectsHome
        let available = home?.available == true
        SettingsGroup("Projects home") {
            SettingsControlRow(title: home?.name ?? "Choose a home for your projects",
                               detail: "Give each project its own folder. You decide what goes inside.") {
                Button(home == nil ? "Choose Projects home…" : available ? "Change Projects home…" : "Locate Projects home…") {
                    guard let url = ProjectLocation.pick(title: "Choose Projects home",
                                                          message: "Choose or name a dedicated folder for your projects.",
                                                          start: available ? home?.url : nil, canCreate: home == nil || available) else { return }
                    do { try store.setProjectsHome(.choose(url, environment: store.environment)); problem = nil }
                    catch { problem = error.localizedDescription }
                }.disabled(store.storageError != nil)
            }
            if let home {
                Text(home.path).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if !available { Text("Projects home is unavailable at its last known path.").font(.callout).foregroundStyle(.orange) }
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.orange) }
        }
    }
}

struct TeammateReadSettings: View {
    @ObservedObject var store: ConversationStore
    let refresh: Int
    @State private var pending: ProjectLocation?
    @State private var pendingProject: Project?
    @State private var problem: String?

    var body: some View {
        SettingsGroup("What teammates can read") {
            if let project = store.activeProject {
                SettingsControlRow(title: project.name,
                                   detail: "Read grants apply to this project’s teammates with file tools.") {
                    Button("Share a folder…") { pick(project) }
                        .disabled(project.connectedFolders.count >= 8 || !store.canChangeConversation || store.storageError != nil)
                }
                if project.connectedFolders.isEmpty {
                    Text("No folders are shared with this project.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(project.connectedFolders) { folder in
                    let readable = (try? nativeResolveProjectFolder(folder)).map(store.environment.permitsReading) == true
                    SettingsControlRow(title: folder.name,
                                       detail: readable ? folder.path : folder.path + " · saved grant, folder unavailable") {
                        Button("Revoke read access") {
                            var updated = project
                            updated.folders = project.connectedFolders.filter { $0.id != folder.id }
                            updated.folderPath = nil
                            updated.folderBookmark = nil
                            problem = store.updateProject(updated) ? nil : "Couldn’t revoke access. Finish any active replies and try again."
                        }.disabled(!store.canChangeConversation || store.storageError != nil)
                    }
                }
                if !project.connectedFolders.isEmpty {
                    Text(NativeScopedRoot.readExclusions).font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text("Select a project to see its read grants.").font(.callout)
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.orange) }
        }
        .alert("Allow read access?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button("Not now", role: .cancel) { pending = nil }
            Button("Allow") { share() }
        } message: {
            if let location = pending, let project = pendingProject {
                Text("Allow teammates in \(project.name) to read eligible files in \(location.path) and its subfolders?")
            }
        }
    }

    private func pick(_ project: Project) {
        let home = store.preferences.projectsHome
        guard let url = ProjectLocation.pick(title: "Share a folder with \(project.name)",
                                              message: "Choose the folder to offer for read access.",
                                              start: home.flatMap { $0.available ? $0.url : nil }, canCreate: false) else { return }
        do { pending = try .choose(url, environment: store.environment); pendingProject = project; problem = nil }
        catch { problem = error.localizedDescription }
    }

    private func share() {
        guard let pending, let pendingProject, let project = store.projects.first(where: { $0.id == pendingProject.id }) else { return }
        defer { self.pending = nil }
        do {
            guard !project.connectedFolders.contains(where: { ProjectLocation.normalizedPath($0.path) == pending.path }) else {
                throw nativeFailure("This folder is already shared with \(project.name).")
            }
            var updated = project
            updated.folders = project.connectedFolders + [try pending.makeReadGrant()]
            updated.folderPath = nil
            updated.folderBookmark = nil
            guard store.updateProject(updated) else { throw nativeFailure("Couldn’t save the read grant for “\(pending.path)”. " + (store.storageError ?? "Finish any active replies and try again.")) }
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
