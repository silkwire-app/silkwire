import Foundation
@main struct MemoryArchiveRoutingTests {
    @MainActor static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-review-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(directory: root)
        guard case .saved = store.saveLibraryPage(id: UUID(), section: "shared", title: "Memory / Knowledge / archive", body: "ARCHIVE-SENTINEL zephyr archived decision", baseRevision: nil, author: "Jason") else { throw nativeFailure("Fixture save failed") }
        let query = "zephyr"
        let payload = store.memoryCapsule(query: query)
        print("ARCHIVE | source-only saved decision reaches store payload: \(payload.contains("ARCHIVE-SENTINEL"))")
        if !payload.contains("ARCHIVE-SENTINEL") { exit(1) }
    }
}
