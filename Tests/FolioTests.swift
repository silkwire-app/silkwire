import Foundation

@main struct FolioTests {
    @MainActor static func main() throws {
        let fm = FileManager.default
        let fixture = SilkwireTemporary.directory.appendingPathComponent("Folio-" + UUID().uuidString)
        let folder = fixture.appendingPathComponent("Field Notes")
        let denied = folder.appendingPathComponent("Unreadable")
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        defer { chmod(denied.path, 0o700); try? fm.removeItem(at: fixture) }
        let env = WorkspaceEnvironment(staging: true, library: fixture.appendingPathComponent("Library"))
        func grant(_ url: URL) throws -> ProjectFolder {
            ProjectFolder(name: url.lastPathComponent, path: url.standardizedFileURL.resolvingSymlinksInPath().path,
                          bookmark: try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
        }
        let authorized = try grant(folder)
        let lib = ReportLibrary(grant: authorized, environment: env)
        func check(_ test: Bool, _ label: String) throws {
            guard test else { throw nativeFailure("FAIL " + label) }
            print("PASS " + label)
        }
        func refusal(_ reason: String? = nil, _ work: () throws -> Void) throws {
            do { try work() }
            catch {
                try check(reason.map { error.localizedDescription.contains($0) } ?? true, "Refused: " + error.localizedDescription)
                return
            }
            throw nativeFailure("Unexpectedly allowed operation")
        }
        func write(_ name: String, _ size: Int) throws {
            try Data(repeating: 65, count: size).write(to: folder.appendingPathComponent(name))
        }
        let model = FolioModel()
        var project = Project()
        project.folders = [authorized]
        try write("small.md", 7)
        model.sync(project, environment: env, saved: FolioStart(authorized))
        try check(model.entries.contains { $0.name == "small.md" }, "Bookmarked folder lists small file")
        try write("later.md", 8)
        model.browse("", library: lib)
        try check(model.entries.contains { $0.name == "later.md" }, "Reload finds new file")
        try check(chmod(denied.path, 0) == 0, "Created unreadable subfolder")
        model.browse("Unreadable", library: lib)
        try check(model.notice != nil && model.entries.contains { $0.name == "small.md" }, "Unreadable folder preserves siblings")
        func usable() throws {
            model.view("small.md", library: lib)
            try check(try model.attachment(library: lib).byteCount == 7, "Neighboring small file remains usable")
        }
        try write("boundary.txt", 1_000_000)
        try check(try lib.read("boundary.txt").bytes.count == 1_000_000, "Preview at exact byte limit")
        try write("boundary.txt", 1_000_001)
        try refusal("1,000,000") { _ = try lib.read("boundary.txt") }
        try usable()
        try write("boundary.txt", 10_000_000)
        model.view("boundary.txt", library: lib)
        try refusal("12,000") { _ = try model.attachment(library: lib) }
        try usable()
        try write("boundary.txt", 10_000_001)
        model.view("boundary.txt", library: lib)
        try refusal("10,000,000") { _ = try model.attachment(library: lib) }
        try usable()
        try write("boundary.txt", 12_000)
        model.view("boundary.txt", library: lib)
        try check(try model.attachment(library: lib).byteCount == 12_000, "Attach at exact character limit")
        try write("boundary.txt", 12_001)
        try refusal("12,000") { _ = try model.attachment(library: lib) }
        try usable()
        try write(".env", 1)
        let outside = fixture.appendingPathComponent("outside.md")
        try Data("fixture".utf8).write(to: outside)
        for (name, target) in [("outside.md", outside), ("hidden.md", folder.appendingPathComponent(".env"))] {
            try fm.createSymbolicLink(at: folder.appendingPathComponent(name), withDestinationURL: target)
            try refusal { _ = try lib.read(name) }
            try refusal { _ = try lib.read(name, attaching: true) }
            try check(!(try lib.entries(in: "").rows.contains { $0.name == name }), "Link omitted from listing")
        }
        try refusal { _ = try lib.read(".env") }
        let linked = fixture.appendingPathComponent("LinkedRoot")
        try fm.createSymbolicLink(at: linked, withDestinationURL: folder)
        let linkLibrary = ReportLibrary(grant: try grant(linked), environment: env)
        if (try? linkLibrary.entries(in: "")) == nil {
            try refusal { _ = try linkLibrary.read("small.md") }
        } else {
            try check(try linkLibrary.read("small.md").bytes.count == 7, "Resolved linked root consistently readable")
        }
        project.folders = []
        model.sync(project, environment: env)
        try check(model.entries.isEmpty && model.preview == nil && model.grant == nil, "Revocation clears Folio")
    }
}
