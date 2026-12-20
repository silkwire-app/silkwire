import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Combine

/// Lets a test drive a real, mounted Edit sheet the way Jason does: two separate picks, typing a
/// check, Save. Nothing in the app sends these.
enum WorkbenchEditorTestAction {
    case importScreenshots([URL], FeatureScreenshotRole)
    case setCheck(Int, String)
    case setReason(String)
    case save
}
enum WorkbenchEditorTesting {
    @MainActor static let actions = PassthroughSubject<WorkbenchEditorTestAction, Never>()
    /// What the mounted sheet shows after a refusal: the records section open, the field Save
    /// pointed at, and the field that has keyboard focus.
    @MainActor static var recordsOpen = false
    @MainActor static var flagged: WorkbenchRecordsField?
    @MainActor static var focused: WorkbenchRecordsField?
}

/// The Edit work sheet: a large inline title, the content on the left (What to build, checks,
/// screenshots, decisions) and the settings in a quieter column on the right.
/// Shown over the whole window by WorkbenchOverlay; the window is dimmed behind it.
struct FeatureEditor: View {
    @ObservedObject var store: ConversationStore
    let snapshot: FeatureEditorSnapshot
    var saved: () -> Void
    var close: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var item: FeatureItem
    @State private var checks: [String]
    @State private var locations: String
    @State private var reason = "Edited in Forge"
    @State private var error: String?
    private enum ImportKind { case bundle, references, results }
    @State private var importKind = ImportKind.bundle
    @State private var showImporter = false
    @State private var readingBundle = false
    @State private var importingScreenshots = false
    @State private var screenshotErrors: [String] = []
    @State private var preview: FeatureImagePreview?
    @State private var board: FeatureBoard?
    @State private var records: FeatureRecords?
    @State private var confirmingDiscard = false
    @State private var recordsOpen = false
    /// The records field the last refusal was about: outlined, scrolled to and focused.
    @State private var flagged: WorkbenchRecordsField?
    @State private var revealCount = 0
    @FocusState private var recordsFocus: WorkbenchRecordsField?
    @State private var writingDecision = false
    @FocusState private var focusedCheck: Int?
    @FocusState private var stageFocused: Bool
    @FocusState private var priorityFocused: Bool

    init(store: ConversationStore, snapshot: FeatureEditorSnapshot, saved: @escaping () -> Void, close: (() -> Void)? = nil,
         confirmingDiscard: Bool = false) {
        self.store = store; self.snapshot = snapshot; self.saved = saved; self.close = close
        _confirmingDiscard = State(initialValue: confirmingDiscard)
        _item = State(initialValue: snapshot.item)
        _checks = State(initialValue: snapshot.item.acceptanceCriteria.isEmpty ? [""] : snapshot.item.acceptanceCriteria)
        _locations = State(initialValue: snapshot.item.installation.locations.joined(separator: "\n"))
    }

    private var isNew: Bool { snapshot.item.id.isEmpty }
    private var required: Set<WorkbenchRequired> { draft.requiredFields(wasDone: snapshot.item.status == .done) }
    /// The card exactly as Save would send it.
    private var draft: FeatureItem {
        var candidate = item
        candidate.acceptanceCriteria = cleanChecks
        candidate.installation.locations = candidate.installation.state == .installed ? FeatureItem.lines(locations) : []
        return candidate
    }
    private var cleanChecks: [String] {
        checks.map { $0.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    private var isDirty: Bool {
        item != snapshot.item || cleanChecks != snapshot.item.acceptanceCriteria
            || FeatureItem.lines(locations) != snapshot.item.installation.locations
    }
    private var builder: String { item.owner.map { names[$0] ?? $0 } ?? "The builder" }

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { geometry in
                ScrollViewReader { scroller in
                ScrollView {
                    HStack(alignment: .top, spacing: 0) {
                        content.padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 24)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        settings.padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 24)
                            .frame(width: 272, alignment: .topLeading)
                            .frame(minHeight: geometry.size.height, alignment: .top)
                            .background(WB.surf2)
                            .overlay(alignment: .leading) { Rectangle().fill(WB.line).frame(width: 1) }
                    }.frame(minHeight: geometry.size.height, alignment: .top)
                }
                // A refusal about a field in Build records and installation: the section is open
                // (reveal); once it has laid out, scroll to the field and give it focus.
                .onChange(of: revealCount) { _, _ in
                    guard let field = flagged else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        withAnimation(.easeOut(duration: 0.2)) { scroller.scrollTo("records." + field.rawValue, anchor: .center) }
                        recordsFocus = field
                    }
                }
                }
            }
            if let error {
                Text(error).font(.wb(12.5)).foregroundStyle(WB.warn).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 22).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .top) { Rectangle().fill(WB.line).frame(height: 1) }
            }
            footer
        }
        .background(WB.surf)
        .tint(WB.accFill)
        .task { load() }
        .onChange(of: checks) { _, _ in splitCheckLines() }
        .onReceive(WorkbenchEditorTesting.actions) { action in
            switch action {
            case .importScreenshots(let urls, let role): Task { await importScreenshots(urls, role: role) }
            case .setCheck(let index, let text):
                if checks.indices.contains(index) { checks[index] = text } else { checks.append(text) }
            case .setReason(let text): reason = text
            case .save: save()
            }
        }
        .onChange(of: recordsOpen, initial: true) { _, open in WorkbenchEditorTesting.recordsOpen = open }
        .onChange(of: flagged, initial: true) { _, field in WorkbenchEditorTesting.flagged = field }
        .onChange(of: recordsFocus, initial: true) { _, field in WorkbenchEditorTesting.focused = field }
        .sheet(item: $preview) { FeatureImageSheet(preview: $0) }
        .onChange(of: item.owner) { _, owner in
            item.work = nil
            clearCandidate()
            if owner != nil, item.reviewer == owner { item.reviewer = nil }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: importKind == .bundle ? [.item] : [.image],
                      allowsMultipleSelection: importKind != .bundle) { result in
            let kind = importKind
            Task { @MainActor in
                do {
                    let urls = try result.get()
                    switch kind {
                    case .bundle: if let url = urls.first { try await importBundle(url) }
                    case .references: await importScreenshots(urls, role: .reference)
                    case .results: await importScreenshots(urls, role: .result)
                    }
                    if kind == .bundle { error = nil }
                } catch { self.error = error.localizedDescription }
            }
        }
        .background {
            Group {
                Button("Save work", action: save).keyboardShortcut(.return, modifiers: .command)
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            }.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    // MARK: Header and title

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: isNew ? "plus" : "pencil").font(.system(size: 12))
                    Text(isNew ? "Add work" : "Edit work")
                }.font(.wb(12.5)).foregroundStyle(WB.ink3)
                Spacer()
                (Text("*").foregroundColor(WB.warn) + Text(" Required")).font(.wb(12.5)).foregroundStyle(WB.ink3)
                    .accessibilityLabel("Fields marked with an asterisk are required")
                Button(action: cancel) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .medium)).foregroundStyle(WB.ink2).frame(width: 26, height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Close without saving")
            }.padding(.leading, 22).padding(.trailing, 14).padding(.top, 12)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                WorkbenchTitleField(text: $item.title, placeholder: "Name the work")
                RequiredMark()
                Spacer(minLength: 0)
            }
            .padding(.leading, 13).padding(.trailing, 22).padding(.top, 6).padding(.bottom, 14)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(WB.line).frame(height: 1) }
    }

    // MARK: Left column

    private var content: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 0) {
                fieldLabel("What to build", required: required.contains(.brief))
                helper("Write it as the prompt the builder will read. Plain words, one idea per paragraph.")
                WorkbenchGrowingText(label: "What to build", text: $item.description, placeholder: "Describe what the teammate should build",
                                     fontSize: 15, lineHeight: 1.62, minHeight: 220, inset: NSSize(width: 14, height: 12))
                    .workbenchInput()
                let words = WorkbenchText.words(item.description), characters = item.description.count
                let limit = FeatureRules.briefCharacterLimit
                Text((words == 1 ? "1 word" : "\(words) words") + (characters > limit * 8 / 10 ? " · \(characters.formatted()) of \(limit.formatted()) characters" : ""))
                    .font(.wb(12)).foregroundStyle(characters > limit ? WB.warn : WB.ink3)
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 4)
            }
            checksField
            screenshotsField
            decisionsField
            recordsField
        }
    }

    private var checksField: some View {
        VStack(alignment: .leading, spacing: 0) {
            fieldLabel("How we’ll know it’s right", required: true)
            helper("Each check becomes a box on the card. Keep them short and testable.")
            VStack(alignment: .leading, spacing: 6) {
                ForEach(checks.indices, id: \.self) { index in
                    let met = index < snapshot.item.acceptanceCriteria.count && snapshot.item.acceptanceCriteria[index] == checks[index]
                        && snapshot.item.checkedCriteria?.contains(index) == true
                    HStack(spacing: 8) {
                        WorkbenchCheckbox(checked: met).frame(width: 18).help(met ? "Met" : "Not met yet")
                        // Long checks wrap and save whole; Return (or pasted lines) starts the next check.
                        TextField("Write a check", text: $checks[index], axis: .vertical).textFieldStyle(.plain).font(.wb(14))
                            .lineLimit(1...8)
                            .focused($focusedCheck, equals: index)
                            .onSubmit { addCheck(after: index) }
                            .accessibilityLabel("Check \(index + 1)")
                            .padding(.horizontal, 11).padding(.vertical, 8).frame(minHeight: 36).workbenchInput()
                        Button { removeCheck(index) } label: {
                            Image(systemName: "trash").font(.system(size: 12)).foregroundStyle(WB.ink2).frame(width: 28, height: 28).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("Remove check \(index + 1)").disabled(checks.count == 1 && checks[0].isEmpty)
                    }
                }
                Button { addCheck(after: checks.count - 1) } label: {
                    Image(systemName: "plus").font(.system(size: 12, weight: .semibold)); Text("Add a check")
                }.buttonStyle(WorkbenchButtonStyle(kind: .ghost, small: true)).disabled(checks.count >= 20)
            }
        }
    }

    /// A check never holds a line break: pasted or typed lines become checks of their own,
    /// so nothing is cut at a line break when the card is saved.
    private func splitCheckLines() {
        guard let index = checks.firstIndex(where: { $0.contains(where: \.isNewline) }) else { return }
        let parts = checks[index].components(separatedBy: .newlines)
        let first = parts.first ?? ""
        let rest = parts.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let room = max(0, 20 - checks.count)
        guard room > 0 else { checks[index] = parts.joined(separator: " "); return }
        let inserted = rest.isEmpty ? [""] : Array(rest.prefix(room))
        checks[index] = first
        checks.insert(contentsOf: inserted, at: index + 1)
        focusedCheck = min(index + inserted.count, checks.count - 1)
    }

    private func addCheck(after index: Int) {
        guard checks.count < 20 else { return }
        checks.insert("", at: min(index + 1, checks.count))
        focusedCheck = min(index + 1, checks.count - 1)
    }

    private func removeCheck(_ index: Int) {
        guard checks.indices.contains(index) else { return }
        if checks.count == 1 { checks = [""] } else { checks.remove(at: index) }
    }

    private var screenshotsField: some View {
        let all = item.screenshots ?? []
        return VStack(alignment: .leading, spacing: 0) {
            fieldLabel("Screenshots")
            HStack(alignment: .top, spacing: 12) {
                dropArea(title: "Your reference", symbol: "mappin", shots: all.filter { !$0.isResult }, role: .reference) {
                    HStack(spacing: 8) {
                        Image(systemName: "paperclip").font(.system(size: 13))
                        (Text("Drop images here or ") + Text("attach screenshots…").foregroundColor(WB.acc))
                            .fixedSize(horizontal: false, vertical: true)
                    }.contentShape(Rectangle()).onTapGesture { importKind = .references; showImporter = true }
                        .accessibilityElement(children: .ignore).accessibilityLabel("Attach reference screenshots").accessibilityAddTraits(.isButton)
                        .accessibilityAction { importKind = .references; showImporter = true }
                }
                dropArea(title: builder + "’s result", symbol: "checkmark", shots: all.filter(\.isResult), role: .result) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "clock").font(.system(size: 13)).padding(.top, 1)
                        (Text("The builder adds these at Review. You can ") + Text("attach here").foregroundColor(WB.acc) + Text(" too."))
                            .fixedSize(horizontal: false, vertical: true)
                    }.contentShape(Rectangle()).onTapGesture { importKind = .results; showImporter = true }
                        .accessibilityElement(children: .ignore).accessibilityLabel("Attach result screenshots").accessibilityAddTraits(.isButton)
                        .accessibilityAction { importKind = .results; showImporter = true }
                }
            }
            if importingScreenshots { ProgressView("Reading screenshots").controlSize(.small).padding(.top, 8) }
            ForEach(Array(screenshotErrors.enumerated()), id: \.offset) { _, failure in
                Label(failure, systemImage: "exclamationmark.circle").font(.wb(12.5)).foregroundStyle(WB.warn)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
        }
    }

    private func dropArea<Hint: View>(title: String, symbol: String, shots: [FeatureScreenshot], role: FeatureScreenshotRole,
                                      @ViewBuilder hint: () -> Hint) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) { Image(systemName: symbol).font(.system(size: 11, weight: .semibold)); Text(title) }
                .font(.wb(12.5, .semibold)).foregroundStyle(WB.ink)
            VStack(alignment: .leading, spacing: 10) {
                if !shots.isEmpty, let service = store.featuresService(project: snapshot.projectID, room: snapshot.roomID) {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8, alignment: .top), GridItem(.flexible(), spacing: 8, alignment: .top)], alignment: .leading, spacing: 8) {
                        ForEach(shots) { shot in
                            WorkbenchThumbnail(reference: shot, file: service.file, result: role == .result) {
                                do { preview = FeatureImagePreview(attachment: try service.file.screenshot(shot)) }
                                catch { screenshotErrors = [shot.name + " — " + error.localizedDescription] }
                            }
                            .overlay(alignment: .topTrailing) {
                                Button { item.screenshots?.removeAll { $0.id == shot.id } } label: {
                                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(WB.ink)
                                        .frame(width: 22, height: 22).background(WB.surf, in: Circle()).overlay(Circle().strokeBorder(WB.line2))
                                }.buttonStyle(.plain).padding(5).disabled(importingScreenshots)
                                    .accessibilityLabel("Remove " + shot.caption)
                            }
                        }
                    }
                }
                hint().font(.wb(12.5)).foregroundStyle(WB.ink2)
                    .disabled(importingScreenshots || (item.screenshots?.count ?? 0) >= FeatureScreenshot.limit)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(WB.surf, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.line2, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
            .dropDestination(for: URL.self) { urls, _ in
                Task { await importScreenshots(urls, role: role) }
                return !urls.isEmpty
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var decisionsField: some View {
        let linked = WorkbenchDecision.all(item, store: store).filter { $0.link != nil }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Decisions from rooms").font(.wb(14, .semibold)).foregroundStyle(WB.ink)
                Text("Optional").font(.wb(12.5)).foregroundStyle(WB.ink3)
            }.padding(.bottom, 6)
            helper("Decisions saved from room messages. To add one, right-click a message in a room and choose Save to Forge.")
            VStack(alignment: .leading, spacing: 8) {
                ForEach(linked) { decision in
                    decisionBox(source: decision.source, link: decision.link, remove: {
                        if let link = decision.link { item.discussions.removeAll { $0 == link } }
                    }) {
                        Text(decision.text).font(.wb(14)).foregroundStyle(WB.ink).lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            .padding(.horizontal, 11).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                            .workbenchInput()
                    }
                }
                if writingDecision || !item.jasonDecision.isEmpty {
                    decisionBox(source: "\(UserIdentity.displayPossessive) decision · written on this card", link: nil,
                                remove: { item.jasonDecision = ""; writingDecision = false }) {
                        WorkbenchGrowingText(label: "\(UserIdentity.displayPossessive) decision", text: $item.jasonDecision, placeholder: "Write the decision the builder should follow.",
                                             fontSize: 14, lineHeight: 1.5, minHeight: 58, inset: NSSize(width: 11, height: 8))
                            .workbenchInput()
                    }
                } else {
                    Button { writingDecision = true } label: {
                        Image(systemName: "plus").font(.system(size: 12, weight: .semibold)); Text("Write a decision")
                    }.buttonStyle(WorkbenchButtonStyle(kind: .ghost, small: true))
                }
                if let capturedText = snapshot.capturedText, !linked.contains(where: { $0.link?.messageID == snapshot.capturedMessageID }) {
                    Text("Saving links this message: “" + limitedUTF16(capturedText, to: 140) + "”").font(.wb(12.5)).foregroundStyle(WB.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func decisionBox<Body: View>(source: String, link: FeatureDiscussion?, remove: (() -> Void)?, @ViewBuilder body: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            body()
            HStack(spacing: 6) {
                Image(systemName: "text.bubble").font(.system(size: 11))
                Text(source).fixedSize(horizontal: false, vertical: true)
                if let link {
                    Button("Open in room") { WorkbenchPresenter.shared.openMessage = link }.buttonStyle(.plain).foregroundStyle(WB.acc).padding(.leading, 4)
                        .help("Opens the room behind this sheet at the saved message")
                }
                Spacer(minLength: 4)
                if let remove { Button("Remove", action: remove).buttonStyle(WorkbenchButtonStyle(kind: .ghost, small: true)) }
            }.font(.wb(12)).foregroundStyle(WB.ink3)
        }
        .padding(10).background(WB.surf, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.line))
    }

    /// Delivery, task and review links, acceptance and installation: kept from the previous
    /// editor so nothing it could do is lost. Collapsed, below the content.
    private var recordsField: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.15)) { recordsOpen.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).rotationEffect(.degrees(recordsOpen ? 90 : 0))
                    Text("Build records and installation").font(.wb(14, .semibold))
                    if required.contains(.buildRecords) { RequiredMark(); Text("Task and workspace").font(.wb(12.5)).foregroundStyle(WB.ink3) }
                    else { Text("Optional").font(.wb(12.5)).foregroundStyle(WB.ink3) }
                    Spacer()
                }.foregroundStyle(WB.ink).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityValue(recordsOpen ? "Expanded" : "Collapsed")
            if recordsOpen {
                VStack(alignment: .leading, spacing: 12) {
                    helper("Outside deliveries, task, review and build links, and \(UserIdentity.displayPossessiveInline) installation report.")
                    Text("Outside delivery").font(.wb(13.5, .semibold))
                    Button(item.delivery == nil ? "Choose Git bundle…" : "Choose replacement bundle…") {
                        importKind = .bundle
                        showImporter = true
                    }.buttonStyle(WorkbenchButtonStyle(kind: .plain, small: true)).disabled(readingBundle)
                    if readingBundle { ProgressView("Reading bundle fingerprint").controlSize(.small) }
                    if let delivery = item.delivery {
                        Text(delivery.filename + " · " + String(delivery.revision.prefix(12)))
                        Text(records?.deliveryStatus(item) ?? "Received—not yet verified").foregroundStyle(WB.ink2)
                    }
                    if let records {
                        FeatureRecordEditor(item: $item, records: records, origin: board?.originRoom(for: item) ?? snapshot.roomID,
                                            focus: $recordsFocus, flagged: flagged)
                        Button("Refresh Project records", action: load).buttonStyle(WorkbenchButtonStyle(kind: .plain, small: true))
                    }
                    if !item.agentProposal.isEmpty {
                        Button("Use proposal as decision") { item.jasonDecision = item.agentProposal }
                            .buttonStyle(WorkbenchButtonStyle(kind: .plain, small: true))
                    }
                    WorkbenchMultiline(label: "Builder proposal", placeholder: "", text: $item.agentProposal, height: 58)
                    Toggle(UserIdentity.displaySubject("confirms", plain: "confirm") + " the acceptance criteria", isOn: $item.acceptanceConfirmed)
                    WorkbenchMenu("Installation", value: installationLabel) {
                        Button("Unreported") { item.installation.state = .unknown }
                        Button("Not installed") { item.installation.state = .notInstalled }
                        Button("Installed") { item.installation.state = .installed }
                    }.workbenchRecordsField(.installation, focus: $recordsFocus, flagged: flagged)
                    if item.installation.state == .installed {
                        WorkbenchMultiline(label: "Locations · one per line", placeholder: "", text: $locations, height: 58)
                            .workbenchRecordsField(.locations, focus: $recordsFocus, flagged: flagged)
                    }
                    WorkbenchSingleLine(label: "Installation note", placeholder: "", text: $item.installation.note)
                    WorkbenchSingleLine(label: "Change reason", placeholder: "", text: $reason,
                                        focus: $recordsFocus, field: .reason)
                        .workbenchRecordsField(.reason, focus: nil, flagged: flagged)
                }.font(.wb(13.5)).foregroundStyle(WB.ink).padding(.top, 10)
            }
        }
    }

    // MARK: Right column

    private var settings: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 0) {
                fieldLabel("Stage")
                stagePicker
                if item.stageIndex == 5 {
                    Text("Records " + (FeatureItem.lines(locations).first ?? FeaturesService.installedBuildLocation()) + ".")
                        .font(.wb(12.5)).foregroundStyle(WB.ink2).padding(.top, 8)
                }
                if required.contains(.acceptance) {
                    HStack(spacing: 4) {
                        Toggle("I confirm the checks pass", isOn: $item.acceptanceConfirmed).font(.wb(12.5))
                        RequiredMark()
                    }.padding(.top, 8)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                fieldLabel("Assigned teammate", required: required.contains(.assignee))
                HStack(spacing: 8) {
                    if let owner = item.owner { WorkbenchAvatar(name: names[owner] ?? owner, size: 24) }
                    WorkbenchPopup(label: "Assigned teammate", value: item.owner.map { names[$0] ?? $0 } ?? "Unassigned") {
                        Button("Unassigned") { item.owner = nil }
                        ForEach(records?.context.participants ?? [], id: \.self) { agent in
                            Button(names[agent] ?? agent) { item.owner = agent }
                        }
                    }.disabled(item.buildStart != nil)
                        .help(item.buildStart != nil ? "This build belongs to the teammate who took the card." : "")
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                fieldLabel("Send to")
                WorkbenchPopup(label: "Send to", value: WorkbenchCardText.sendToValue(item)) {
                    Button(item.owner.map { "Same as assigned (" + WorkbenchDestination.name($0) + ")" } ?? "Not chosen yet") { item.sendTo = nil }
                    Section("Teammates") {
                        ForEach(WorkbenchDestination.teammates(records?.context.participants ?? []), id: \.self) { agent in
                            Button(WorkbenchDestination.name(agent)) { item.sendTo = agent }
                        }
                    }
                    Section("Outside builders") {
                        ForEach(WorkbenchDestination.outside, id: \.id) { builder in Button(builder.name) { item.sendTo = builder.id } }
                    }
                }
                Text("Where the prompt goes. The card’s main button follows it.").font(.wb(12.5)).foregroundStyle(WB.ink2).padding(.top, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                fieldLabel("Reviewer")
                HStack(spacing: 8) {
                    if let reviewer = item.reviewer { WorkbenchAvatar(name: names[reviewer] ?? reviewer, size: 24) }
                    WorkbenchPopup(label: "Reviewer", value: item.reviewer.map { names[$0] ?? $0 } ?? "Not chosen yet") {
                        Button("Not chosen yet") { item.reviewer = nil }
                        ForEach((records?.context.participants ?? []).filter { $0 != item.owner }, id: \.self) { agent in
                            Button(names[agent] ?? agent) { item.reviewer = agent }
                        }
                    }
                }
                Text("A different teammate from the builder.").font(.wb(12.5)).foregroundStyle(WB.ink2).padding(.top, 6)
            }
            VStack(alignment: .leading, spacing: 0) {
                fieldLabel("Priority")
                prioritySegments
            }
            VStack(alignment: .leading, spacing: 0) {
                fieldLabel("Target release")
                TextField("Later (no release)", text: Binding(get: { item.targetRelease ?? "" }, set: { item.targetRelease = $0.isEmpty ? nil : $0 }))
                    .textFieldStyle(.plain).font(.wb(14)).padding(.horizontal, 11).padding(.vertical, 8).frame(maxWidth: 220)
                    .workbenchInput().accessibilityLabel("Target release")
                Text("The release this feature is planned for, like “Beta 16”. Leave it empty for Later.").font(.wb(12.5)).foregroundStyle(WB.ink2).padding(.top, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("What’s blocking progress?").font(.wb(14, .semibold)).foregroundStyle(WB.ink)
                    Text("Optional").font(.wb(12.5)).foregroundStyle(WB.ink3)
                }.padding(.bottom, 6)
                WorkbenchGrowingText(label: "What’s blocking progress?", text: $item.blocker, placeholder: "Nothing. Leave empty.",
                                     fontSize: 14, lineHeight: 1.5, minHeight: 58, inset: NSSize(width: 11, height: 8))
                    .workbenchInput()
                Text("Shows on the card under whose turn it is.").font(.wb(12.5)).foregroundStyle(WB.ink2).padding(.top, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
            futureField
            dependsField
            VStack(alignment: .leading, spacing: 0) {
                fieldLabel("From")
                let origin = board?.originRoom(for: item) ?? snapshot.roomID
                HStack(spacing: 4) {
                    Text((store.savedConversation(origin)?.title ?? "Room unavailable") + " room ·").foregroundStyle(WB.ink2)
                    Button("Open") { _ = store.selectConversation(origin) }.buttonStyle(.plain).foregroundStyle(WB.acc)
                        .disabled(store.savedConversation(origin) == nil)
                }.font(.wb(13.5))
            }
        }
    }

    private static let stageOwners = ["Assignee", "Assignee", "Assignee", "Reviewer", "You", ""]

    private var stagePicker: some View {
        let current = item.stageIndex
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(0..<6, id: \.self) { index in
                Button { setStage(index) } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            if index == current { Circle().fill(WB.accSoft).frame(width: 20, height: 20) }
                            Circle().fill(index == current ? WB.acc : WB.surf2).frame(width: 14, height: 14)
                            Circle().strokeBorder(index <= current ? WB.acc : WB.ink3, lineWidth: 2).frame(width: 14, height: 14)
                        }.frame(width: 16)
                        Text(FeatureItem.stageNames[index]).font(.wb(13.5, index == current ? .semibold : .regular))
                            .foregroundStyle(index == current ? WB.ink : WB.ink2)
                        Spacer(minLength: 4)
                        Text(Self.stageOwners[index]).font(.wb(12)).foregroundStyle(WB.ink3)
                    }
                    .padding(.leading, 3).padding(.trailing, 8).frame(height: 30)
                    .background(index == current ? WB.surf : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(FeatureItem.stageNames[index] + (Self.stageOwners[index].isEmpty ? "" : ", " + Self.stageOwners[index] + " is up"))
                    .accessibilityAddTraits(index == current ? [.isSelected] : [])
            }
        }
        .background(alignment: .leading) { Rectangle().fill(WB.line2).frame(width: 2).padding(.vertical, 14).padding(.leading, 10) }
        .focusable().focused($stageFocused)
        .onMoveCommand { direction in
            if direction == .up, current > 0 { setStage(current - 1) }
            if direction == .down, current < 5 { setStage(current + 1) }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Stage")
    }

    private func setStage(_ index: Int) {
        let statuses: [FeatureStatus] = [.proposed, .ready, .building, .review, .readyToTest, .done]
        if index == 5 {
            item.status = .done
            item.installation.state = .installed
            if FeatureItem.lines(locations).isEmpty { locations = FeaturesService.installedBuildLocation() }
        } else {
            if item.status == .done && index == 4 && !item.isInstalled { return }
            item.status = statuses[index]
            if item.installation.state == .installed { item.installation.state = .unknown }
        }
    }

    private var prioritySegments: some View {
        let order: [FeaturePriority] = [.low, .normal, .high]
        return HStack(spacing: 2) {
            ForEach(order, id: \.self) { priority in
                let on = item.effectivePriority == priority
                Button { item.priority = priority } label: {
                    Text(priority.rawValue).font(.wb(13.5)).foregroundStyle(on ? WB.ink : WB.ink2)
                        .frame(maxWidth: .infinity).frame(height: 28)
                        .background(on ? WB.surf : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .overlay { if on { RoundedRectangle(cornerRadius: 7).strokeBorder(WB.line2) } }
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(on ? [.isSelected] : [])
            }
        }
        .padding(2).background(WB.surf2, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(WB.line))
        .focusable().focused($priorityFocused)
        .onMoveCommand { direction in
            guard let index = order.firstIndex(of: item.effectivePriority) else { return }
            if direction == .left, index > 0 { item.priority = order[index - 1] }
            if direction == .right, index < 2 { item.priority = order[index + 1] }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Priority")
    }

    private var futureField: some View {
        let future = store.featureFutureItems(project: snapshot.projectID)
        let value = item.futureItemID.map { id in future.firstIndex { $0.id == id }.map { "\($0 + 1). " + future[$0].title } ?? "Linked item unavailable" } ?? "None"
        return VStack(alignment: .leading, spacing: 0) {
            fieldLabel("Linked Future item")
            WorkbenchPopup(label: "Linked Future item", value: value) {
                Button("None") { item.futureItemID = nil }
                ForEach(Array(future.enumerated()), id: \.element.id) { index, choice in
                    Button("\(index + 1). " + choice.title) { item.futureItemID = choice.id }
                }
            }
        }
    }

    private var dependsField: some View {
        let others = (board.map { $0.ordered($0.items) } ?? []).filter { $0.id != item.id }
        let chosen = others.filter { item.dependencies.contains($0.id) }
        let value = chosen.isEmpty ? "None" : chosen.count == 1 ? chosen[0].title : "\(chosen.count) cards"
        return VStack(alignment: .leading, spacing: 0) {
            fieldLabel("Depends on")
            WorkbenchPopup(label: "Depends on", value: value) {
                if others.isEmpty { Text("No other cards") }
                Button("None") { item.dependencies = [] }.disabled(item.dependencies.isEmpty)
                ForEach(others) { dependency in
                    Toggle(dependency.title, isOn: Binding(get: { item.dependencies.contains(dependency.id) }, set: { selected in
                        if selected { item.dependencies.append(dependency.id) }
                        else { item.dependencies.removeAll { $0 == dependency.id } }
                    }))
                }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if confirmingDiscard {
                Text("Discard your changes?").font(.wb(13.5, .medium)).foregroundStyle(WB.ink)
                Spacer()
                Button("Keep editing") { confirmingDiscard = false }.buttonStyle(WorkbenchButtonStyle(kind: .plain))
                Button("Discard") { finish() }.buttonStyle(WorkbenchButtonStyle(kind: .primary))
            } else {
                Text(footerNote).font(.wb(12.5)).foregroundStyle(WB.ink3)
                Spacer()
                Button("Cancel", action: cancel).buttonStyle(WorkbenchButtonStyle(kind: .plain))
                Button(action: save) {
                    Text("Save work"); WorkbenchKey(text: "⌘↩", onAccent: true)
                }.buttonStyle(WorkbenchButtonStyle(kind: .primary))
                    .disabled(readingBundle || importingScreenshots || records == nil)
                    .help("Save work (⌘↩)")
            }
        }
        .padding(.leading, 22).padding(.trailing, 14).padding(.vertical, 10)
        .background(WB.surf)
        .overlay(alignment: .top) { Rectangle().fill(WB.line).frame(height: 1) }
    }

    private var footerNote: String {
        if isDirty { return "Unsaved changes" }
        if isNew { return "New card" }
        guard let change = board?.lastActivity(snapshot.item) else { return "" }
        return "Last edited by " + TeammateAuthors.actorLabel(change.actor) + " · " + WorkbenchText.when(change.at)
    }

    private func cancel() {
        if confirmingDiscard { confirmingDiscard = false; return }
        if isDirty { confirmingDiscard = true } else { finish() }
    }

    private func finish() {
        if let close { close() } else { dismiss() }
    }

    // MARK: Helpers

    private func fieldLabel(_ text: String, required: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(text).font(.wb(14, .semibold)).foregroundStyle(WB.ink)
            if required { RequiredMark() }
        }.padding(.bottom, 6).accessibilityElement(children: .combine)
    }
    private func helper(_ text: String) -> some View {
        Text(text).font(.wb(12.5)).foregroundStyle(WB.ink2).lineSpacing(2).fixedSize(horizontal: false, vertical: true).padding(.bottom, 8)
    }

    private var installationLabel: String {
        switch item.installation.state {
        case .unknown: return "Unreported"
        case .notInstalled: return "Not installed"
        case .installed: return "Installed"
        }
    }

    private func importBundle(_ url: URL) async throws {
        readingBundle = true
        defer { readingBundle = false }
        let delivery = try await Task.detached(priority: .utility) { try FeatureDeliveryIntake.inspect(url) }.value
        if !delivery.matches(item.delivery) {
            item.delivery = delivery
            item.work = nil
            clearCandidate()
            if item.status.current || item.status == .done { item.status = .review }
        }
    }

    private func importScreenshots(_ urls: [URL], role: FeatureScreenshotRole) async {
        guard let file = store.featuresService(project: snapshot.projectID, room: snapshot.roomID)?.file else {
            screenshotErrors = ["Forge unavailable."]; return
        }
        importingScreenshots = true
        defer { importingScreenshots = false }
        let existing = item.screenshots ?? []
        let batch = await Task.detached(priority: .utility) {
            FeatureScreenshotImport.load(urls, into: file, existing: existing, role: role)
        }.value
        item.screenshots = existing + batch.added
        screenshotErrors = batch.failures
    }

    private func clearCandidate() {
        item.candidateRevision = nil
        item.independentReview = nil
        item.buildEvidence = nil
        item.acceptanceConfirmed = false
        if item.status == .readyToTest || item.status == .done { item.status = .review }
    }

    private func load() {
        do {
            guard let service = store.featuresService(project: snapshot.projectID, room: snapshot.roomID) else { throw nativeFailure("Forge unavailable.") }
            board = try service.read()
            records = try store.featureRecords(project: snapshot.projectID, room: snapshot.roomID)
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        do {
            guard store.conversation.projectID == snapshot.projectID,
                  let service = store.featuresService(project: snapshot.projectID, room: snapshot.roomID) else {
                throw nativeFailure("The Project changed. Your draft was kept.")
            }
            var candidate = draft
            candidate.blocker = item.blocker == snapshot.item.blocker ? item.blocker : FeatureItem.lines(item.blocker).joined(separator: "\n")
            // Spaces around a typed release don't count; an empty field is Later.
            if let typed = candidate.targetRelease {
                let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
                candidate.targetRelease = trimmed.isEmpty ? nil : trimmed
            }
            // The same required fields the sheet marks with *, in the same words.
            let missing = candidate.missingRequired(wasDone: snapshot.item.status == .done)
            guard missing.isEmpty else { throw nativeFailure(missing.joined(separator: " ")) }
            _ = try service.save(.init(expectedRevision: snapshot.revision, item: candidate, reason: reason),
                                 actor: ReplyScroll.userAuthor, roomID: snapshot.roomID,
                                 messageID: snapshot.capturedMessageID)
            saved(); finish()
        } catch {
            let message = error.localizedDescription
            self.error = message
            reveal(WorkbenchRecordsField.field(for: message))
        }
    }

    /// Save refused a field inside Build records and installation: open the section, outline the
    /// field, scroll to it and move focus there. Other refusals leave the section as it was.
    private func reveal(_ field: WorkbenchRecordsField?) {
        flagged = field
        guard field != nil else { return }
        if !recordsOpen { withAnimation(.easeOut(duration: 0.15)) { recordsOpen = true } }
        revealCount += 1
    }
}

extension View {
    /// A field in Build records and installation that Save can point at: it can take keyboard
    /// focus (when a focus binding is given) and is outlined in the warning color while flagged.
    func workbenchRecordsField(_ field: WorkbenchRecordsField, focus: FocusState<WorkbenchRecordsField?>.Binding?, flagged: WorkbenchRecordsField?) -> some View {
        modifier(WorkbenchRecordsFieldModifier(field: field, focus: focus, flagged: flagged == field))
    }
}

private struct WorkbenchRecordsFieldModifier: ViewModifier {
    let field: WorkbenchRecordsField
    let focus: FocusState<WorkbenchRecordsField?>.Binding?
    let flagged: Bool

    func body(content: Content) -> some View {
        Group {
            if let focus { content.focusable().focused(focus, equals: field) } else { content }
        }
        .padding(flagged ? 6 : 0)
        .overlay { if flagged { RoundedRectangle(cornerRadius: 10).strokeBorder(WB.warn, lineWidth: 1.5).allowsHitTesting(false) } }
        .id("records." + field.rawValue)
    }
}

extension View {
    /// The mockup's text field: field fill, line2 edge, 8-point corners.
    func workbenchInput() -> some View {
        background(WB.field, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WB.line2).allowsHitTesting(false))
    }
}

/// The sheet's title: 22-point text that looks like a heading until hovered or focused.
/// It takes focus when the sheet opens, with the caret at the end and nothing selected.
struct WorkbenchTitleField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String

    final class Field: NSTextField {
        var onFocus: ((Bool) -> Void)?
        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became, let editor = currentEditor() {
                editor.selectedRange = NSRange(location: (stringValue as NSString).length, length: 0)
                onFocus?(true)
            }
            return became
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // Opening the sheet puts focus on the Title, caret at the end, nothing selected.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: WorkbenchTitleField
        init(_ parent: WorkbenchTitleField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 22, weight: .semibold)
        field.textColor = .labelColor
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.stringValue = text
        field.delegate = context.coordinator
        field.setAccessibilityLabel("Title")
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    /// As wide as its text (or placeholder), so the required mark sits right beside the title.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        let font = nsView.font ?? .systemFont(ofSize: 22, weight: .semibold)
        let shown = text.isEmpty ? placeholder : text
        let needed = ceil((shown as NSString).size(withAttributes: [.font: font]).width) + 14
        return CGSize(width: min(proposal.width ?? needed, max(needed, 120)), height: 30)
    }
}

/// A plain-text field that grows with its text instead of scrolling or cutting off.
/// Return adds a line (WorkbenchTextView), so typing never triggers the sheet's buttons.
struct WorkbenchGrowingText: NSViewRepresentable {
    let label: String
    @Binding var text: String
    var placeholder = ""
    var fontSize: CGFloat = 15
    var lineHeight: CGFloat = 1.6
    var minHeight: CGFloat = 60
    var inset = NSSize(width: 12, height: 10)

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: WorkbenchGrowingText
        init(_ parent: WorkbenchGrowingText) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            (view as? GrowingView)?.refreshPlaceholder()
        }
    }

    final class GrowingView: WorkbenchTextView {
        var placeholder = ""
        var placeholderFont: NSFont = .systemFont(ofSize: 14)
        func refreshPlaceholder() { needsDisplay = true }
        override func draw(_ rect: NSRect) {
            super.draw(rect)
            guard string.isEmpty, !placeholder.isEmpty else { return }
            let origin = NSPoint(x: textContainerInset.width, y: textContainerInset.height)
            (placeholder as NSString).draw(at: origin, withAttributes: [.font: placeholderFont, .foregroundColor: NSColor.placeholderTextColor])
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private var attributes: [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = (fontSize * lineHeight).rounded()
        style.maximumLineHeight = (fontSize * lineHeight).rounded()
        let font = NSFont.systemFont(ofSize: fontSize)
        let offset = ((fontSize * lineHeight) - (font.ascender - font.descender)) / 4
        return [.font: font, .paragraphStyle: style, .foregroundColor: NSColor.labelColor, .baselineOffset: offset]
    }

    func makeNSView(context: Context) -> GrowingView {
        let view = GrowingView(frame: .zero)
        view.identifier = NSUserInterfaceItemIdentifier(label)
        view.setAccessibilityLabel(label)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .systemFont(ofSize: fontSize)
        view.typingAttributes = attributes
        view.defaultParagraphStyle = attributes[.paragraphStyle] as? NSParagraphStyle
        view.insertionPointColor = .labelColor
        view.textContainerInset = inset
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.placeholder = placeholder
        view.placeholderFont = .systemFont(ofSize: fontSize)
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: GrowingView, context: Context) {
        context.coordinator.parent = self
        guard view.string != text else { return }
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        view.refreshPlaceholder()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: GrowingView, context: Context) -> CGSize? {
        let width = max(40, proposal.width ?? 400)
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else { return CGSize(width: width, height: minHeight) }
        container.containerSize = NSSize(width: width - inset.width * 2, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        var used = layout.usedRect(for: container).height
        if nsView.string.hasSuffix("\n") || nsView.string.isEmpty { used = max(used, (fontSize * lineHeight).rounded() * CGFloat(max(1, nsView.string.components(separatedBy: "\n").count))) }
        return CGSize(width: width, height: max(minHeight, ceil(used + inset.height * 2)))
    }
}

/// The required-field mark: an asterisk in the warning color, with words for VoiceOver.
struct RequiredMark: View {
    var body: some View {
        Text("*").font(.wb(14, .semibold)).foregroundStyle(WB.warn).accessibilityLabel("required")
    }
}
