import SwiftUI

struct ReportList: View {
    let entries: [ReportLibrary.Entry]
    let selected: String?
    let select: (ReportLibrary.Entry) -> Void
    let open: (ReportLibrary.Entry) -> Void
    let view: (ReportLibrary.Entry) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Name")
                Spacer()
                Text("Kind").frame(width: 63, alignment: .leading)
            }
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 9).padding(.vertical, 5)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        let active = selected == entry.path
                        Button { select(entry) } label: {
                            HStack(spacing: 7) {
                                Image(systemName: icon(entry)).foregroundStyle(SilkwireTheme.accent)
                                    .frame(width: 18)
                                Text(entry.name).lineLimit(1)
                                Spacer()
                                Text(kind(entry)).font(.caption).foregroundStyle(.secondary)
                                    .frame(width: 63, alignment: .leading)
                            }
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .background(active ? SilkwireTheme.accent.opacity(0.18) : index.isMultiple(of: 2) ? SilkwireTheme.wash(0.035) : .clear)
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture(count: 2).onEnded { open(entry) })
                        .accessibilityLabel(entry.name)
                        .accessibilityAddTraits(active ? [.isSelected] : [])
                        .contextMenu {
                            if entry.directory { Button("Open folder") { open(entry) } }
                            else { Button("View file") { view(entry) } }
                        }
                    }
                }
            }
        }.overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(SilkwireTheme.wash(0.14)))
    }

    private func kind(_ entry: ReportLibrary.Entry) -> String {
        if entry.directory { return "Folder" }
        if ReportLibrary.isPage(entry.path) { return "Web page" }
        return "File"
    }

    private func icon(_ entry: ReportLibrary.Entry) -> String {
        if entry.directory { return "folder.fill" }
        if ReportLibrary.isPage(entry.path) { return "doc.richtext" }
        return "doc.text"
    }
}

struct ReportPreview: View {
    let report: ReportSnapshot
    var body: some View {
        ScrollView {
            Text(report.text).font(.system(.callout, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
        .id(report.relativePath)
    }
}
