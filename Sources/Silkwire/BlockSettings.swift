import SwiftUI

struct BlockSettings: View {
    @ObservedObject var list: BlockList
    @State private var clearing = false
    var body: some View {
        HStack {
            Text("Counts include repeated attempts. Expand a cause to see the steps or mark a fix.")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Clear list…") { clearing = true }.disabled(list.history.entries.isEmpty && list.problem == nil)
        }
        .alert("Clear all blocks and fix dates?", isPresented: $clearing) {
            Button("Cancel", role: .cancel) {}
            Button("Clear list", role: .destructive) { list.clear() }
        }
        if let problem = list.problem { Text(problem).foregroundStyle(.orange) }
        if list.history.entries.isEmpty { Text("No blocks recorded in this library.") }
        ForEach(BlockCause.allCases, id: \.self) { cause in
            let entries = list.entries(cause)
            if let last = entries.last {
                BlockGroup(list: list, cause: cause, entries: entries, last: last)
            }
        }
    }
}

private struct BlockGroup: View {
    @ObservedObject var list: BlockList
    let cause: BlockCause
    let entries: [BlockList.Entry]
    let last: BlockList.Entry
    @State private var expanded = false
    @State private var build = ""
    var body: some View {
        SettingsCard {
            SettingsCardRow(divider: expanded) {
                DisclosureGroup(isExpanded: $expanded) {
                    HStack {
                        TextField("Build number", text: $build).frame(width: 160)
                        Button("Mark fixed") { list.mark(cause, build: build); build = "" }
                            .disabled(build.range(of: #"^[a-zA-Z0-9._-]{1,24}$"#, options: .regularExpression) == nil || NativeBuilder.scrub(build) != build)
                    }.padding(.top, 8)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(cause.rawValue).font(.headline)
                            Text("\(entries.count) total").foregroundStyle(.secondary)
                            if let fix = list.history.fixes[cause.rawValue] {
                                Text("\(entries.count - fix.count) since fix in \(fix.build)").bold().foregroundStyle(SilkwireTheme.accent)
                            }
                            Spacer()
                            Text(last.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                        }
                        Text(last.reason).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if expanded {
                LazyVStack(spacing: 0) {
                    ForEach(entries.reversed()) { item in
                        SettingsCardRow(divider: item.id != entries.first?.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text([item.date.formatted(), names[item.agent] ?? item.agent, item.lane.rawValue, item.action, item.target].joined(separator: " · ")).foregroundStyle(.secondary)
                                Text(item.reason)
                            }.textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}

extension ConversationStore {
    var checkFolders: [ProjectFolder] {
        guard let project = activeProject, trustsStaging(project) else { return [] }
        return project.connectedFolders.filter { $0.builderAllowed == true }
    }
    func checkBuild(folder: ProjectFolder, path: String, revision: String, optionalTool: String) async {
        guard !checkingBuild else { return }
        checkingBuild = true
        defer { checkingBuild = false }
        let room = conversation.id, project = activeProject?.id
        var result = BuildCheck()
        let storage = workspaceStorage.appendingPathComponent("Checks")
        do {
            func granted() throws -> URL {
                guard self.conversation.id == room, self.activeProject?.id == project,
                      self.checkFolders.contains(folder), self.workspaceSandbox.permitsManagedPath(storage),
                      !self.workspaceSandbox.permits(storage) else { throw BlockReason.off(.workspace) }
                let url = try nativeResolveProjectFolder(folder)
                guard self.workspaceSandbox.permitsReading(url) else { throw BlockReason.off(.workspace) }
                return try NativeScopedRoot(url).directoryURL(path)
            }
            let source = try granted()
            let builder = NativeBuilder(onReceipt: { _ in }, storageRoot: storage, ownership: HostOwnershipDefault.coordinator,
                                        conversationID: room, authorizeSource: { candidate in
                guard try granted() == candidate else { throw HostExecutionCoordinator.Failure.permissionChanged }
                return .init(executionRoot: candidate, conflictRoot: candidate)
            })
            result = await builder.checkOnly(source: source, revision: revision.isEmpty ? nil : revision, optionalTool: optionalTool)
        } catch { result.fail("source", "Source", BuildCheck.reason(error, during: "source")) }
        for item in result.items where item.outcome != .pass {
            blocks.record(.init(item.cause ?? .unknown, item.detail), agent: "Jason", lane: .check,
                          action: item.action, path: folder.path)
        }
        lastBuildCheck = (folder.id, path, revision, optionalTool, result)
    }
}

struct BuildCheckSettings: View {
    @ObservedObject var store: ConversationStore
    @State private var selected: UUID?
    @State private var path = ""
    @State private var revision = ""
    @State private var optionalTool = ""
    var body: some View {
        let folders = store.checkFolders
        let folder = folders.first { $0.id == selected } ?? folders.first
        if let folder {
            SettingsCard {
                SettingsCardRow {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Shared source", selection: Binding(get: { folder.id }, set: { selected = $0 })) {
                            ForEach(folders) { item in Text(item.name).tag(item.id) }
                        }
                        Text(folder.path).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        TextField("Relative repository path (leave blank for the shared root)", text: $path)
                        HStack {
                            TextField("Starting revision (defaults to HEAD)", text: $revision)
                            TextField("Optional program name", text: $optionalTool)
                        }
                    }
                }
                SettingsCardRow(divider: false) {
                    HStack {
                        Text("Uses a disposable checkout. No build or project changes.").foregroundStyle(.secondary)
                        Spacer()
                        Button(store.checkingBuild ? "Checking…" : "Run check") {
                            Task { await store.checkBuild(folder: folder, path: path, revision: revision, optionalTool: optionalTool) }
                        }.buttonStyle(.borderedProminent).filledControl()
                    }
                }
            }.disabled(store.checkingBuild)
            if let (id, subpath, base, tool, result) = store.lastBuildCheck, id == folder.id,
               path == subpath, revision == base, tool == optionalTool, !store.checkingBuild {
                SettingsCard {
                    ForEach(Array(result.items.enumerated()), id: \.offset) { index, item in
                        SettingsCardRow(divider: index != result.items.count - 1) {
                            HStack(alignment: .top, spacing: 14) {
                                Label(item.outcome.rawValue, systemImage: item.outcome == .pass ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(item.outcome == .pass ? Color.green : (item.outcome == .failed ? .red : .orange))
                                    .frame(width: 90, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title + (item.cause.map { " · " + $0.rawValue } ?? "")).bold()
                                    Text(item.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            }
        } else {
            Text("The current Project has no shared Builder source. Jason can choose one in Project settings.")
        }
    }
}
