import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers

struct FeatureCapture: Identifiable {
    let projectID: UUID
    let roomID: UUID
    let messageID: UUID
    let text: String
    var id: UUID { messageID }

    func snapshot(board: FeatureBoard, item: FeatureItem) -> FeatureEditorSnapshot {
        var candidate = item
        let link = FeatureDiscussion(roomID: roomID, messageID: messageID)
        if !candidate.discussions.contains(link) { candidate.discussions.append(link) }
        return FeatureEditorSnapshot(projectID: projectID, roomID: roomID, revision: board.revision,
                                     item: candidate, capturedText: text, capturedMessageID: messageID)
    }
}

struct FeatureCaptureSheet: View {
    @ObservedObject var store: ConversationStore
    let capture: FeatureCapture
    var saved: () -> Void
    /// Opens the window-wide Edit work sheet with the captured message linked.
    var edit: (FeatureEditorSnapshot) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var board: FeatureBoard?
    @State private var selected = ""
    @State private var error: String?

    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 12) {
                Text("Save to Forge").font(.title2.bold())
                ScrollView { Text(capture.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 145)
                if let board {
                    Picker("Forge item", selection: $selected) {
                        Text("Create a new item").tag("")
                        ForEach(board.ordered(board.items)) { Text($0.title).tag($0.id) }
                    }
                }
                if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Button("Cancel") { dismiss() }
                    Spacer()
                    Button("Continue") {
                        guard let board else { return }
                        edit(capture.snapshot(board: board, item: board.items.first { $0.id == selected } ?? FeatureItem()))
                        dismiss()
                    }.keyboardShortcut(.defaultAction).disabled(board == nil)
                }
            }.padding(20).frame(width: 490)
                .task {
                    do {
                        guard let service = store.featuresService(project: capture.projectID, room: capture.roomID) else {
                            throw nativeFailure("Forge unavailable.")
                        }
                        board = try service.read()
                    } catch { self.error = error.localizedDescription }
                }
        }
    }
}

struct FeatureEditorSnapshot: Identifiable {
    var id: String { projectID.uuidString + ":" + item.id }
    var projectID: UUID
    var roomID: UUID
    var revision: Int
    var item: FeatureItem
    var capturedText: String? = nil
    var capturedMessageID: UUID? = nil
}

struct FeatureImagePreview: Identifiable {
    let id = UUID()
    let attachment: Attachment
}

struct FeatureImageSheet: View {
    let preview: FeatureImagePreview
    @Environment(\.dismiss) private var dismiss
    @State private var actualSize = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(preview.attachment.name).font(.headline)
                Spacer()
                Button(actualSize ? "Fit to window" : "Actual size") { actualSize.toggle() }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let image = NSImage(data: preview.attachment.data) {
                if actualSize {
                    ScrollView([.horizontal, .vertical]) { Image(nsImage: image).fixedSize() }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }.padding(18)
            .frame(width: min(1200, (NSScreen.main?.visibleFrame.width ?? 1240) - 40),
                   height: min(850, (NSScreen.main?.visibleFrame.height ?? 890) - 40))
    }
}

struct FeatureRecordEditor: View {
    @Binding var item: FeatureItem
    let records: FeatureRecords
    let origin: UUID
    /// The Edit sheet's focus for the field Save refused, and which field that is.
    var focus: FocusState<WorkbenchRecordsField?>.Binding? = nil
    var flagged: WorkbenchRecordsField? = nil
    @State private var roomID: UUID?
    @State private var selectedMessage: UUID?

    private var selectedRoom: Conversation? { records.rooms.first { $0.id == (roomID ?? origin) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Existing Project records").font(.headline)
            WorkbenchMenu("Browse room", value: selectedRoom.map { records.roomName($0.id) } ?? "Choose room") {
                ForEach(records.rooms) { room in
                    Button(records.roomName(room.id)) { roomID = room.id; selectedMessage = nil }
                }
            }
            if let selectedRoom {
                if item.owner != nil { workPicker(selectedRoom).workbenchRecordsField(.task, focus: focus, flagged: flagged) }
                else { Text("Assign a teammate to browse their tasks.").foregroundStyle(.secondary) }
                discussionPicker(selectedRoom)
            }
            let revision = records.revision(for: item)
            picker("Candidate revision", selection: Binding(get: { item.candidateRevision }, set: { head in
                resetProof()
                item.candidateRevision = head
            }), choices: revision.map { [$0] } ?? [], empty: "Choose finished receipt")
                .workbenchRecordsField(.candidate, focus: focus, flagged: flagged)
            picker("Independent approval", selection: $item.independentReview,
                   choices: records.approvals(for: item), empty: "No approval selected")
                .workbenchRecordsField(.review, focus: focus, flagged: flagged)
            picker("Build and test", selection: $item.buildEvidence,
                   choices: records.builds(for: item), empty: "Use the workspace receipt")
                .workbenchRecordsField(.build, focus: focus, flagged: flagged)
            if let work = item.work { Text("Linked task room · " + records.roomName(work.roomID)).foregroundStyle(.secondary) }
            ForEach(Array(records.summary(item).enumerated()), id: \.offset) { _, line in Text(line).font(.caption).foregroundStyle(.secondary) }
        }.task { roomID = item.work?.roomID ?? origin }
    }

    private func workPicker(_ room: Conversation) -> some View {
        let choices = (try? records.tasks(in: room.id, owner: item.owner)) ?? []
        return picker("Task and workspace", selection: Binding(get: { item.work }, set: { work in
            item.work = work
            item.candidateRevision = nil
            resetProof()
        }), choices: choices, empty: "Choose existing task")
    }

    private func discussionPicker(_ room: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let messages = Array(room.messages.suffix(60).reversed())
            WorkbenchMenu("Discussion message", value: messages.first { $0.id == selectedMessage }.map(messageLabel) ?? "Choose recent message") {
                Button("None") { selectedMessage = nil }
                ForEach(messages) { message in Button(messageLabel(message)) { selectedMessage = message.id } }
            }
            Button("Link") {
                guard let selectedMessage else { return }
                let link = FeatureDiscussion(roomID: room.id, messageID: selectedMessage)
                if !item.discussions.contains(link) { item.discussions.append(link) }
                self.selectedMessage = nil
            }.disabled(selectedMessage == nil || item.discussions.count >= 20)
            if !item.discussions.isEmpty {
                Menu("\(item.discussions.count) linked") {
                    ForEach(Array(item.discussions.enumerated()), id: \.offset) { index, link in
                        Button("Remove link \(index + 1) · " + records.roomName(link.roomID)) { item.discussions.removeAll { $0 == link } }
                    }
                }
            }
        }
    }

    private func messageLabel(_ message: Message) -> String {
        message.author + " · " + limitedUTF16(message.text.components(separatedBy: .newlines).joined(separator: " "), to: 90)
    }

    private func picker<Value: Hashable>(_ label: String, selection: Binding<Value?>,
                                         choices: [FeatureChoice<Value>], empty: String) -> some View {
        let value = selection.wrappedValue
        let selected = choices.first { $0.id == value }
        return WorkbenchMenu(label, value: selected?.label ?? (value == nil ? empty : "Linked record unavailable")) {
            Button(empty) { selection.wrappedValue = nil }
            ForEach(choices) { choice in Button(choice.label) { selection.wrappedValue = choice.id } }
        }
    }

    private func resetProof() {
        item.independentReview = nil
        item.buildEvidence = nil
        item.acceptanceConfirmed = false
        if item.status == .readyToTest || item.status == .done { item.status = .review }
    }
}

struct FeatureEvidenceSelection: Identifiable {
    var id: String { item.id }
    var item: FeatureItem
    var projectID: UUID
    var roomID: UUID
}

struct FeatureEvidenceSheet: View {
    @ObservedObject var store: ConversationStore
    let selection: FeatureEvidenceSelection
    @Environment(\.dismiss) private var dismiss
    @State private var lines = ["Loading host records…"]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(selection.item.title).font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in Text(line) }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            Button("Close") { dismiss() }
        }.padding(20).frame(width: 570, height: 330).task {
            do { lines = try store.featureRecords(project: selection.projectID, room: selection.roomID).summary(selection.item) }
            catch { lines = [error.localizedDescription] }
        }
    }
}
