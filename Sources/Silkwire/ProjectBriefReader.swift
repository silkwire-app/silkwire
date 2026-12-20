import SwiftUI

/// Sidebar fix 2 (Jason, Dec 4): a Project's brief, to read. It opens from the Project's "···" menu in
/// the sidebar (it was the room top bar's pin). Reading only: no editor opens and no room changes. To
/// change the brief, use Edit Project….
struct ProjectBriefReader: View {
    let project: Project
    @Environment(\.dismiss) private var dismiss

    static func text(_ project: Project) -> String? {
        let brief = project.brief?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return brief.isEmpty ? nil : brief
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ProjectIcon(project: project, size: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Project Brief").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Text(project.name).font(.headline).foregroundStyle(SilkwireTheme.project(project.color))
                }
            }
            ScrollView {
                if let brief = Self.text(project) {
                    Text(brief).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("This Project has no brief yet. Add one with Edit Project….").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Text("Supplied to each selected agent on every turn.").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(22)
        .frame(width: 440, height: 320)
        .accessibilityIdentifier("project.brief.reader")
    }
}
