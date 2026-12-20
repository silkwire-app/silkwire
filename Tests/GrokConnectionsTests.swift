import Foundation
import AppKit

@main struct GrokConnectionsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let previous = GrokSeat.current; defer { GrokSeat.activate(previous) }
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("GrokConnections-" + UUID().uuidString)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws { guard value else { throw nativeFailure("FAIL " + label) }; checks += 1; print("PASS " + label) }
        for sqlite in [false, true] {
            let root = base.appendingPathComponent(sqlite ? "sqlite" : "json")
            var savedID: String = "", projectID: UUID!, roomID: UUID!
            do {
                let store = ConversationStore(directory: root, sqlite: sqlite)
                var project = Project(); project.name = "Chosen Project"; project.participants = ["claude", "codex"]
                try check(store.createProject(project, reconnect: false), "explicit fixture Project created")
                projectID = project.id; roomID = store.conversation.id
                store.conversation.draft = "Preserved user draft"
                store.conversation.messages = [Message(author: "Claude", text: "Existing teammate history", state: "completed")]
                store.conversation.identities["claude"] = ProviderIdentity(id: UUID().uuidString, started: true)
                let before = store.conversation
                try check(store.createGrokTeammate(name: "Lyra"), "explicit creation saves a user-chosen Grok name")
                try check(!store.createGrokTeammate(name: "Duplicate"), "creation cannot silently replace an existing teammate")
                try check(store.conversation.id == before.id && store.conversation.draft == before.draft && store.projects.first { $0.id == project.id }?.participants == ["claude", "codex"], "teammate creation changes no Project, room or draft")
                try check(store.conversation.identities["grok"] == nil && names["grok"] == "Lyra", "creation starts no provider session or inference")
                try check(store.addGrokToProject(project.id), "membership is a separate explicit action on the chosen Project")
                try check(store.activeProject?.participants == ["claude", "codex", "grok"] && store.conversation.id == roomID && store.conversation.draft == "Preserved user draft", "adding Grok preserves existing teammates, room and draft")
                try check(store.conversation.identities["grok"] == nil && !store.connecting, "membership action does not connect or create a provider session")
                savedID = UUID().uuidString
                store.conversation.identities["grok"] = ProviderIdentity(id: savedID, started: true)
                store.conversation.messages.append(Message(author: "Lyra", text: "Historical Grok reply", state: "completed"))
                try check(store.renameGrokTeammate("Orion"), "renaming is explicit and saves")
                try check(store.conversation.identities["grok"]?.id == savedID && store.conversation.messages.last?.author == "Lyra", "renaming never changes stable identity or historical authors")
                try check(GrokSeat.authorAliases.contains("Lyra") && names["grok"] == "Orion", "old Grok authors remain recognized after rename")
                for bad in ["", "Claude", "Jason", "Silkwire", "bad\nname", String(repeating: "a", count: 41)] { try check(!store.renameGrokTeammate(bad), "invalid/conflicting Grok name rejected") }
                try check(store.save(), "fixture saves")
            }
            let reopened = ConversationStore(directory: root, sqlite: sqlite)
            try check(reopened.storageError == nil && reopened.preferences.grok.created && names["grok"] == "Orion", "named Grok teammate reopens from \(sqlite ? "SQLite" : "JSON")")
            try check(reopened.conversation.id == roomID && reopened.activeProject?.id == projectID && reopened.conversation.identities["grok"]?.id == savedID && reopened.conversation.messages.last?.author == "Lyra", "reopen preserves Project, room, identity and original history")
        }
        let legacy = try JSONDecoder().decode(WorkspacePreferences.self, from: Data("{}".utf8))
        try check(!legacy.grok.created && legacy.grok.name == "Grok", "existing libraries never get an implicit Grok teammate")
        let choices = TeamSettingsCatalog.choices(for: "grok", detail: nil)
        try check(choices.models.isEmpty && !choices.modelsReported && choices.speeds.isEmpty, "Grok never inherits another provider's model catalog (no sample lists exist)")
        // Deliberately no real configuration inspection, helper launch or browser.
        let official = NativeGrokTransport()
        let detail = try await official.connectionDetail()
        try check(!detail.signedIn && detail.models.isEmpty && detail.model.contains("not reported"), "unverified account/model status is never invented")
        try check(GrokConnectionSetup.signInCommand == "grok --no-auto-update login --oauth", "the official sign-in Silkwire runs (grok-parity-1); nothing here runs it")
        official.close()
        print("PASS: \(checks) Grok Connections/membership/name checks")
    }
}
