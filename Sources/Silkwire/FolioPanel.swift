import SwiftUI

struct FolioPanel: View {
    @ObservedObject var model: FolioModel
    let folders: [ProjectFolder]
    let home: ProjectLocation?
    let homeRefresh: Int
    let library: () throws -> ReportLibrary
    let choose: (ProjectFolder) -> Void
    let locateHome: () -> Void
    let showPermissions: () -> Void
    let attach: (Attachment) throws -> Void
    let openPage: (String, ReportLibrary) throws -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Image(systemName: "doc.on.doc").foregroundStyle(SilkwireTheme.accent)
                Text("Folio").font(.title2.weight(.semibold))
                Spacer()
                PanelCloseButton(label: "Close Folio drawer", action: close)
            }
            if let home, !home.available {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Projects home is unavailable").font(.callout.weight(.semibold))
                    Text(home.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Locate Projects home…", action: locateHome)
                }
            }
            if !folders.isEmpty {
                HStack {
                    Menu("Shared folders") {
                        ForEach(folders) { folder in Button(folder.path) { choose(folder) } }
                    }.fixedSize()
                    Spacer()
                    if model.grant != nil {
                        Button { perform { model.browse(model.directory, library: try library()) } } label: {
                            Image(systemName: "arrow.clockwise")
                        }.accessibilityLabel("Reload folder")
                    }
                }
            }
            if let path = model.absolutePath {
                HStack {
                    Button {
                        perform { model.browse((model.directory as NSString).deletingLastPathComponent, library: try library()) }
                    } label: {
                        Image(systemName: "chevron.left")
                    }.accessibilityLabel("Parent folder").disabled(!model.canGoUp)
                    Text(path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !model.unavailable {
                    ReportList(entries: model.entries, selected: model.selected, select: model.select, open: open, view: view)
                        .frame(minHeight: 120, maxHeight: model.preview == nil ? .infinity : 230)
                }
                if let entry = model.selectedEntry {
                    HStack {
                        if entry.directory { Button("Open folder") { open(entry) } }
                        else {
                            Button("View file") { view(entry) }
                            Button("Attach to draft") { perform {
                                try attach(model.attachment(library: library()))
                                model.notice = "Attached " + entry.name
                            } }
                            if ReportLibrary.isPage(entry.path) {
                                Button("Open in Ariadne") { perform { try openPage(entry.path, library()) } }
                            }
                        }
                    }
                }
                if let report = model.preview {
                    Divider()
                    Text(report.id).font(.callout.weight(.medium))
                    ReportPreview(report: report)
                } else if model.entries.isEmpty && !model.unavailable && model.notice == nil {
                    Text("No visible files in this folder.").font(.callout).foregroundStyle(.secondary)
                }
            } else if folders.isEmpty {
                Text("Share a folder with this project to browse its files in Folio.").foregroundStyle(.secondary)
                Button("Open Permissions…", action: showPermissions)
            } else {
                Text("Choose a shared folder to browse its contents.").foregroundStyle(.secondary)
            }
            if let note = model.notice { Text(note).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            Spacer(minLength: 0)
        }
        .padding(16).panelDrawerChrome()
        .background(PanelEscape(panel: "folio") { event in PanelKeys.handle(event, panel: "folio", close: close) })
    }

    private func perform(_ work: () throws -> Void) {
        do { try work() } catch { model.notice = error.localizedDescription }
    }

    private func open(_ entry: ReportLibrary.Entry) {
        if entry.directory { perform { model.browse(entry.path, library: try library()) } }
        else { view(entry) }
    }

    private func view(_ entry: ReportLibrary.Entry) {
        perform { model.view(entry.path, library: try library()) }
    }
}
