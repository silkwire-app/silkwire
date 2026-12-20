import SwiftUI
import AppKit

/// A card opened as its own page inside the drawer: Back, position and ‹ › on top,
/// the card in the middle, Edit / Park / Send or Copy pinned at the bottom.
struct WorkbenchCardPage: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var presenter: WorkbenchPresenter
    let board: FeatureBoard
    let item: FeatureItem
    var showFutureItem: (UUID) -> Void
    /// Closes the Workbench panel (after Send to puts the prompt in a room's composer).
    var closePanel: () -> Void = {}
    @State private var reporting = false
    @State private var problem = ""
    @State private var actionError: String?
    @State private var evidenceSheet: FeatureEvidenceSelection?
    /// Send to and Assigned lock once the card is sent; Change (after asking) unlocks one here.
    @State private var unlocked: Set<WorkbenchLockedField> = []
    @State private var confirming: WorkbenchLockedField?
    /// A release name being typed ("New release…"), or nil.
    @State private var newRelease: String?
    @FocusState private var titleFocused: Bool
    @Environment(\.openURL) private var openURL

    private var group: [FeatureItem] { board.drawerGroup(of: item.id) ?? [item] }
    private var builder: String { item.owner.map { names[$0] ?? $0 } ?? "The builder" }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ScrollViewReader { proxy in
                ScrollView {
                    // Clear space between sections; each heading sits close to its own content.
                    VStack(alignment: .leading, spacing: WorkbenchCardLayout.sectionGap) {
                        titleBlock.agentTestMark("section.title")
                        WorkbenchStageTrack(stage: item.stageIndex).agentTestMark("section.stages")
                        VStack(alignment: .leading, spacing: 14) {
                            turnBlock
                            cardControls
                        }.agentTestMark("section.status")
                        whatToBuild.agentTestMark("section.whatToBuild")
                        if !item.acceptanceCriteria.isEmpty { checks.id("checks").agentTestMark("section.checks") }
                        screenshots.id("screenshots")
                        decisions
                        linked
                        evidence.agentTestMark("section.evidence")
                    }
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onAppear {
                    guard let anchor = presenter.scrollTo else { return }
                    presenter.scrollTo = nil
                    DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: UnitPoint(x: 0, y: 0.06)) }
                }
            }
            footer
        }
        // Keyboard, only while the card has focus (never while typing in a room):
        // ⌥← back to the list (⌘[ too, via WorkbenchKeys), ⌘↑/⌘↓ previous/next card, ⌘E Edit.
        .onKeyPress(phases: .down) { press in
            let command = press.modifiers.contains(.command), option = press.modifiers.contains(.option)
            // ⌘[ is read by WorkbenchKeys (it works wherever the card's keyboard is); ⌥← stays here.
            if option && press.key == .leftArrow { presenter.openCard = nil; return .handled }
            if command && press.key == .upArrow { step(-1); return .handled }
            if command && press.key == .downArrow { step(1); return .handled }
            if command && press.characters.lowercased() == "e" { presenter.edit(item, store: store); return .handled }
            return .ignored
        }
        .onAppear { titleFocused = true }
        .sheet(item: $evidenceSheet) { selection in FeatureEvidenceSheet(store: store, selection: selection) }
        .alert(confirming.map { WorkbenchCardText.changeTitle($0) } ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { field in
            Button("Change") { change(field) }
            Button("Cancel", role: .cancel) {}
        } message: { field in Text(WorkbenchCardText.changeMessage(field, item: item)) }
    }

    private func step(_ by: Int) {
        guard group.count > 1, let index = group.firstIndex(where: { $0.id == item.id }) else { return }
        presenter.openCard = group[(index + by + group.count) % group.count].id
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 6) {
            Button { presenter.openCard = nil } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                    Text("Forge").font(.wb(14.5, .medium))
                }.foregroundStyle(WB.acc).padding(.horizontal, 6).frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Back to Forge").accessibilityHint("⌘[")
                // No tooltip: it opened over the card's title. The button says where it goes.
            Spacer()
            if group.count > 1, let index = group.firstIndex(where: { $0.id == item.id }) {
                Text("\(index + 1) of \(group.count)").font(.wb(12.5)).foregroundStyle(WB.ink3).padding(.trailing, 2)
                let previous = group[(index - 1 + group.count) % group.count], next = group[(index + 1) % group.count]
                Button { step(-1) } label: { Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold)) }
                    .buttonStyle(WorkbenchButtonStyle(kind: .plain, small: true))
                    .help("Previous (⌘↑)").accessibilityLabel("Previous card: " + previous.title)
                Button { step(1) } label: { Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)) }
                    .buttonStyle(WorkbenchButtonStyle(kind: .plain, small: true))
                    .help("Next (⌘↓)").accessibilityLabel("Next card: " + next.title)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(WB.line).frame(height: 1) }
    }

    // MARK: Title and meta

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.wb(20, .semibold)).foregroundStyle(WB.ink)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .focusable().focused($titleFocused).focusEffectDisabled()
                .accessibilityAddTraits(.isHeader)
            WorkbenchFlow(spacing: 14, lineSpacing: 6) {
                if let release = item.targetRelease { ForgeReleasePill(release: release).agentTestMark("meta.release:" + release) }
                if item.effectivePriority == .high { WorkbenchPriorityTag(priority: .high) }
                else { Text(item.effectivePriority.rawValue + " priority") }
                // Who it's assigned to shows once, under Assigned; in Review the status line names the reviewer.
                if let reviewer = item.reviewer, item.status != .review {
                    HStack(spacing: 6) {
                        WorkbenchAvatar(name: names[reviewer] ?? reviewer, size: 16)
                        Text("Reviewed by " + (names[reviewer] ?? reviewer))
                    }.agentTestMark("meta.reviewer")
                }
                if let origin = board.originRoom(for: item), let room = store.savedConversation(origin) {
                    HStack(spacing: 6) {
                        Text("From")
                        Button(room.title) { _ = store.selectConversation(origin) }
                            .buttonStyle(.plain).foregroundStyle(WB.acc)
                            .help("Open " + room.title).accessibilityLabel("From " + room.title + ", open room")
                    }
                }
            }.font(.wb(12.5)).foregroundStyle(WB.ink2)
        }
    }

    // MARK: Whose turn

    @ViewBuilder private var turnBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            if item.isParked {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "pause.fill").font(.system(size: 13))
                    Text("Parked at " + FeatureItem.stageNames[item.stageIndex] + " · Resume to continue")
                }.font(.wb(14.5, .semibold)).foregroundStyle(WB.ink2)
            } else if item.isInstalled {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: item.isMarkedDone ? "checkmark.circle.fill" : "checkmark.seal").font(.system(size: 13)).padding(.top, 2)
                    Text(WorkbenchCardText.installedLine(item)).fixedSize(horizontal: false, vertical: true)
                }.font(.wb(14.5, .semibold)).foregroundStyle(WB.ok).accessibilityElement(children: .combine)
            } else {
                HStack(alignment: .top, spacing: 9) {
                    if item.jasonIsUp { Image(systemName: "arrow.right").font(.system(size: 14, weight: .semibold)).padding(.top, 2) }
                    else if let up = item.upNext, !up.isEmpty, up != "reviewer" { WorkbenchAvatar(name: WorkbenchDestination.name(up), size: 22) }
                    // Jason's turn names the button or step; anyone else's names what Jason is waiting for.
                    (item.jasonIsUp ? Text("You’re up").fontWeight(.semibold) + Text(" · " + item.nextStep).fontWeight(.medium)
                     : item.nextStep.hasPrefix("Waiting for") ? Text(item.nextStep).fontWeight(.semibold)
                     : Text(WorkbenchUpLabel.text(item)).fontWeight(.semibold) + Text(" · " + item.nextStep).fontWeight(.medium))
                        .fixedSize(horizontal: false, vertical: true).padding(.top, item.jasonIsUp ? 0 : 1)
                }.font(.wb(14.5)).foregroundStyle(WB.acc)
                    .accessibilityElement(children: .combine)
            }
            if let start = item.buildStart {
                Text(item.changedDuringBuild ? "Brief changed during this build · v\(start.version) → v\(item.version)" : "Build started from version \(start.version)")
                    .font(.wb(12.5, item.changedDuringBuild ? .semibold : .regular))
                    .foregroundStyle(item.changedDuringBuild ? WB.warn : WB.ink2)
            }
            ForEach(Array(board.waitingReasons(for: item).enumerated()), id: \.offset) { _, reason in
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(WB.warn).padding(.top, 2)
                    (Text("Blocked:").fontWeight(.semibold).foregroundColor(WB.warn) + Text(" " + reason).foregroundColor(WB.ink))
                        .fixedSize(horizontal: false, vertical: true)
                }.font(.wb(13.5)).accessibilityElement(children: .combine)
            }
            if let waiting = presenter.pendingPrompt(for: item.id) {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil").font(.system(size: 11, weight: .semibold)).foregroundStyle(WB.ink3)
                    Text("Draft in " + WorkbenchDestination.possessive(waiting.to) + " room · v\(waiting.version) · not sent yet")
                    Button("Open") {
                        guard store.conversation.id == waiting.roomID || store.selectConversation(waiting.roomID) else { return }
                        presenter.composerReveal = ComposerReveal(room: waiting.roomID); closePanel()
                    }.buttonStyle(.plain).foregroundStyle(WB.acc).accessibilityLabel("Open the draft in " + WorkbenchDestination.possessive(waiting.to) + " room")
                }.font(.wb(12.5)).foregroundStyle(WB.ink2).accessibilityIdentifier("workbench.card.waitingDraft")
            }
            if let sent = item.sentPrompts?.last {
                HStack(spacing: 6) {
                    Image(systemName: "paperplane").font(.system(size: 11, weight: .semibold)).foregroundStyle(WB.ink3)
                    Text("Sent to " + WorkbenchDestination.possessive(sent.to) + " room · v\(sent.version) · " + WorkbenchText.dayAndTime(sent.at))
                    Button("Open") { presenter.openMessage = FeatureDiscussion(roomID: sent.roomID, messageID: sent.messageID) }
                        .buttonStyle(.plain).foregroundStyle(WB.acc).accessibilityLabel("Open the sent prompt")
                }.font(.wb(12.5)).foregroundStyle(WB.ink2)
                if sent.version < item.version {
                    Text("The brief changed since (now v\(item.version)). Send it again if " + WorkbenchDestination.name(sent.to) + " should build from the new words.")
                        .font(.wb(12.5, .semibold)).foregroundStyle(WB.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
            if item.jasonIsUp && (item.status == .readyToTest || item.status == .done) { jasonActions }
        }
    }

    // MARK: Send to, assign and Ready, right on the card

    private var participants: [String] {
        (try? store.featureRecords(project: board.projectID, room: store.conversation.id))?.context.participants ?? []
    }

    private var cardControls: some View {
        let teammates = WorkbenchDestination.teammates(participants)
        let assignable = item.buildStart == nil && item.work == nil && (item.status == .proposed || item.status == .ready)
        return VStack(alignment: .leading, spacing: 10) {
            WorkbenchFlow(spacing: 12, lineSpacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Send to").font(.wb(12, .semibold)).foregroundStyle(WB.ink3)
                    if isLocked(.sendTo) { lockedValue(WorkbenchCardText.sendToValue(item), field: .sendTo) } else {
                    WorkbenchPopup(label: "Send to", value: WorkbenchCardText.sendToValue(item)) {
                        Button(item.owner.map { "Same as assigned (" + WorkbenchDestination.name($0) + ")" } ?? "Not chosen yet") { setSendTo(nil) }
                        Section("Teammates") {
                            ForEach(teammates, id: \.self) { agent in Button(WorkbenchDestination.name(agent)) { setSendTo(agent) } }
                        }
                        Section("Outside builders") {
                            ForEach(WorkbenchDestination.outside, id: \.id) { builder in Button(builder.name) { setSendTo(builder.id) } }
                        }
                    }.frame(width: 170)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Assigned").font(.wb(12, .semibold)).foregroundStyle(WB.ink3)
                    if isLocked(.assigned) { lockedValue(item.owner.map(WorkbenchDestination.name) ?? "Unassigned", field: .assigned) } else {
                    WorkbenchPopup(label: "Assigned teammate", value: item.owner.map(WorkbenchDestination.name) ?? "Unassigned") {
                        Button("Unassigned") { setOwner(nil) }
                        ForEach(teammates, id: \.self) { agent in Button(WorkbenchDestination.name(agent)) { setOwner(agent) } }
                    }.frame(width: 150).disabled(!assignable)
                        .help(assignable ? "Who builds it" : "Change the builder with Edit once a build has started.")
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Target release").font(.wb(12, .semibold)).foregroundStyle(WB.ink3)
                    if let draft = newRelease {
                        HStack(spacing: 6) {
                            TextField("Beta 16", text: Binding(get: { draft }, set: { newRelease = $0 }))
                                .textFieldStyle(.roundedBorder).frame(width: 120).onSubmit(saveNewRelease)
                                .accessibilityLabel("New target release")
                            Button("Save", action: saveNewRelease).buttonStyle(WorkbenchButtonStyle(kind: .primary, small: true))
                            Button("Cancel") { newRelease = nil }.buttonStyle(WorkbenchButtonStyle(kind: .ghost, small: true))
                        }.frame(minHeight: 34)
                    } else {
                        WorkbenchPopup(label: "Target release", value: item.targetRelease ?? "Later (no release)") {
                            ForEach(releaseChoices, id: \.self) { release in Button(release) { setRelease(release) } }
                            Divider()
                            Button("Later (no release)") { setRelease(nil) }
                            Button("New release…") { newRelease = "" }
                        }.frame(width: 150)
                            .help("The release this feature is planned for. Changing it moves the card; nothing is copied.")
                            .agentTestMark("control.release:" + (item.targetRelease ?? "later"))
                    }
                }
                if item.status == .proposed && !item.isParked {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(" ").font(.wb(12, .semibold))
                        Button(action: setReady) { Image(systemName: "checkmark.circle").font(.system(size: 12, weight: .semibold)); Text("Approve") }
                            .buttonStyle(WorkbenchButtonStyle(kind: item.briefComplete ? .primary : .plain))
                            .help(item.briefComplete ? "Approve moves the card to Ready." : "Approve needs a brief and at least one check.")
                            .accessibilityHint("Moves the card to Ready")
                    }
                }
            }
            if let notice = presenter.sendNotice, notice.card == item.id {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: notice.warning ? "exclamationmark.triangle.fill" : "checkmark.circle").font(.system(size: 12))
                        .foregroundStyle(notice.warning ? WB.warn : WB.ok).padding(.top, 2)
                    Text(notice.text).foregroundStyle(WB.ink).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }.font(.wb(13))
            }
            if let actionError, !(item.jasonIsUp && (item.status == .readyToTest || item.status == .done)) {
                Text(actionError).font(.wb(12.5)).foregroundStyle(WB.warn).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func isLocked(_ field: WorkbenchLockedField) -> Bool { item.isSent && !unlocked.contains(field) }

    /// A locked choice: its value as plain text, and a small Change that asks first.
    private func lockedValue(_ value: String, field: WorkbenchLockedField) -> some View {
        HStack(spacing: 8) {
            Text(value).font(.wb(13.5, .medium)).foregroundStyle(WB.ink).lineLimit(1)
            Button("Change") { confirming = field }.buttonStyle(.plain).font(.wb(12.5)).foregroundStyle(WB.acc)
                .accessibilityLabel("Change " + (field == .sendTo ? "Send to" : "Assigned"))
                .agentTestMark("locked.change." + field.rawValue)
        }.frame(minHeight: 26).agentTestMark("locked." + field.rawValue + ":" + value)
    }

    private func change(_ field: WorkbenchLockedField) {
        let assignable = item.buildStart == nil && item.work == nil && (item.status == .proposed || item.status == .ready)
        if field == .assigned && !assignable { presenter.edit(item, store: store) } else { unlocked.insert(field) }
    }

    private func setSendTo(_ to: String?) {
        guard to != item.sendTo else { return }
        var updated = item; updated.sendTo = to
        save(updated, reason: to.map { "Send to " + WorkbenchDestination.name($0) } ?? "Send to the assigned teammate") {}
    }
    private func setOwner(_ owner: String?) {
        guard owner != item.owner else { return }
        var updated = item; updated.owner = owner
        if owner != nil, updated.reviewer == owner { updated.reviewer = nil }
        save(updated, reason: owner.map { "Assigned to " + WorkbenchDestination.name($0) } ?? "Unassigned") {}
    }
    /// The releases cards in this Project are planned for, and this card's own.
    private var releaseChoices: [String] {
        Array(Set(ForgeRelease.planned(board.items) + [item.targetRelease].compactMap { $0 })).sorted(by: ForgeRelease.precedes)
    }
    private func setRelease(_ release: String?) {
        if let problem = presenter.setRelease(item, to: release, store: store) { actionError = problem } else { actionError = nil; newRelease = nil }
    }
    private func saveNewRelease() {
        guard let draft = newRelease else { return }
        guard let name = ForgeRelease.normalized(draft) else {
            actionError = "Name the release in one line of up to \(ForgeRelease.maximumLength) characters, like “Beta 16”."; return
        }
        setRelease(name)
    }
    private func setReady() {
        var updated = item; updated.status = .ready
        save(updated, reason: "Approved") {}
    }

    /// Why Mark installed can't record this card in the running app, or nil when it can.
    private var wrongBuild: String? {
        guard let reviewed = item.candidateRevision else { return nil }
        do { try FeatureRules.requireRunningBuild(reviewed: reviewed, running: FeaturesService.runningRevision()); return nil }
        catch { return error.localizedDescription }
    }

    @ViewBuilder private var jasonActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let wrongBuild {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(WB.warn).padding(.top, 2)
                    Text(wrongBuild).foregroundStyle(WB.ink).fixedSize(horizontal: false, vertical: true)
                }.font(.wb(13.5)).accessibilityElement(children: .combine)
            }
            HStack(spacing: 8) {
                Button(action: markInstalled) {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)); Text("Mark installed")
                }.buttonStyle(WorkbenchButtonStyle(kind: .primary)).disabled(wrongBuild != nil)
                    .help(wrongBuild ?? ("Confirms the checks and records " + FeaturesService.installedBuildLocation() + ". It doesn’t install anything."))
                Button { reporting.toggle() } label: { Text("It didn’t work…") }
                    .buttonStyle(WorkbenchButtonStyle(kind: .plain))
                    .disabled(item.owner == nil).help(item.owner == nil ? "Assign the builder first." : "Send it back to Building")
            }
            if reporting {
                VStack(alignment: .leading, spacing: 6) {
                    Text("What went wrong?").font(.wb(13, .semibold)).foregroundStyle(WB.ink)
                    TextField("Say what you saw", text: $problem, axis: .vertical).textFieldStyle(.plain).font(.wb(14)).lineLimit(2...6)
                        .padding(.horizontal, 10).padding(.vertical, 7).background(WB.field, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WB.line2))
                    Text("The card goes back to Building with " + builder + " up, and your note shows as the blocker.")
                        .font(.wb(12.5)).foregroundStyle(WB.ink2).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Cancel") { reporting = false }.buttonStyle(WorkbenchButtonStyle(kind: .ghost, small: true))
                        Button("Send back to Building", action: reportProblem).buttonStyle(WorkbenchButtonStyle(kind: .primary, small: true))
                            .disabled(problem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.padding(12).background(WB.raise, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.line))
            }
            if let actionError { Text(actionError).font(.wb(12.5)).foregroundStyle(WB.warn).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func markInstalled() {
        run { service in try service.markInstalled(item.id, expected: board.revision, roomID: store.conversation.id) }
    }

    private func reportProblem() {
        let note = problem
        run { service in try service.sendBack(item.id, note: note, expected: board.revision, roomID: store.conversation.id) }
        if actionError == nil { reporting = false; problem = "" }
    }

    private func run(_ action: (FeaturesService) throws -> FeatureBoard) {
        do {
            guard let service = store.featuresService(project: board.projectID, room: store.conversation.id) else { throw nativeFailure("Forge unavailable.") }
            presenter.board = try action(service)
            actionError = nil
        } catch { actionError = error.localizedDescription }
    }

    private func save(_ updated: FeatureItem, reason: String, then: () -> Void) {
        do {
            guard let service = store.featuresService(project: board.projectID, room: store.conversation.id) else { throw nativeFailure("Forge unavailable.") }
            presenter.board = try service.save(.init(expectedRevision: board.revision, item: updated, reason: reason), actor: ReplyScroll.userAuthor, roomID: store.conversation.id)
            actionError = nil
            then()
        } catch { actionError = error.localizedDescription }
    }

    // MARK: What to build

    private var briefCaption: String { WorkbenchText.briefCaption(board: board, item: item) }

    private var whatToBuild: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("What to build").padding(.bottom, briefCaption.isEmpty ? WorkbenchCardLayout.headingGap : 3)
            if !briefCaption.isEmpty {
                Text(briefCaption).font(.wb(12.5)).foregroundStyle(WB.ink3).padding(.bottom, WorkbenchCardLayout.headingGap + 2)
                    .agentTestMark("brief.caption:" + briefCaption)
            }
            if item.brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No brief yet. Add it with Edit.").font(.wb(15)).foregroundStyle(WB.ink2)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(WorkbenchText.paragraphs(item.briefBody).enumerated()), id: \.offset) { _, paragraph in
                        briefParagraph(paragraph)
                    }
                }.agentTestMark("brief.first:" + (WorkbenchText.paragraphs(item.briefBody).first.map { String($0.prefix(40)) } ?? ""))
            }
            if !item.agentProposal.isEmpty {
                Text("Builder proposal").font(.wb(12.5, .semibold)).foregroundStyle(WB.ink3).padding(.top, 12).padding(.bottom, 4)
                Text(item.agentProposal).font(.wb(14)).foregroundStyle(WB.ink2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func briefParagraph(_ paragraph: String) -> some View {
        if paragraph.contains(Alexandria.linkScheme + "://"),
           let text = try? AttributedString(markdown: paragraph, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)),
           let url = text.runs.first?.link, url.scheme == Alexandria.linkScheme,
           text.runs.allSatisfy({ $0.link == url }) {
            // A reference on its own line is an in-app control, so it also works by keyboard.
            Button { openURL(url) } label: {
                Text(String(text.characters)).font(.wb(15)).foregroundStyle(WB.acc)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .agentTestMark("brief.alexandriaLink")
        } else {
            Text(paragraph).font(.wb(15)).lineSpacing(6.3).foregroundStyle(WB.ink)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    // MARK: Checks

    private var checks: some View {
        let met = item.checkedCriteria?.filter { item.acceptanceCriteria.indices.contains($0) }.count ?? 0
        return VStack(alignment: .leading, spacing: WorkbenchCardLayout.headingGap) {
            HStack(alignment: .firstTextBaseline) {
                sectionTitle("How we’ll know it’s right")
                Spacer()
                Text("\(met) of \(item.acceptanceCriteria.count) met").font(.wb(12.5)).foregroundStyle(WB.ink3)
            }
            ForEach(Array(item.acceptanceCriteria.enumerated()), id: \.offset) { index, criterion in
                let checked = item.checkedCriteria?.contains(index) == true
                Button { setCheck(index) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        WorkbenchCheckbox(checked: checked).padding(.top, 2)
                        Text(criterion).font(.wb(14)).foregroundStyle(checked ? WB.ink2 : WB.ink)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(criterion).accessibilityValue(checked ? "Met" : "Not met yet")
                    .accessibilityAddTraits(.isToggle)
            }
        }
    }

    private func setCheck(_ index: Int) {
        var updated = item
        var checked = Set(item.checkedCriteria ?? [])
        let isChecked = checked.insert(index).inserted
        if !isChecked { checked.remove(index) }
        updated.checkedCriteria = checked.sorted()
        save(updated, reason: isChecked ? "Checked acceptance criterion" : "Cleared acceptance criterion") {}
    }

    // MARK: Screenshots

    /// Jason's reference stays in view; nothing empty is shown once the card is sent. When a
    /// result arrives it sits beside the reference, so what he asked for and what was built compare.
    @ViewBuilder private var screenshots: some View {
        let all = item.screenshots ?? []
        let references = all.filter { !$0.isResult }, results = all.filter(\.isResult)
        if !(references.isEmpty && results.isEmpty && item.isSent) {
            VStack(alignment: .leading, spacing: WorkbenchCardLayout.headingGap + 2) {
                sectionTitle("Screenshots")
                if !references.isEmpty && !results.isEmpty {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            groupTitle("Your reference", symbol: "mappin")
                            thumbnails(references, result: false, columns: 1)
                        }.frame(maxWidth: .infinity, alignment: .topLeading).agentTestMark("shots.reference")
                        VStack(alignment: .leading, spacing: 6) {
                            groupTitle(builder + "’s result", symbol: "checkmark")
                            thumbnails(results, result: true, columns: 1)
                        }.frame(maxWidth: .infinity, alignment: .topLeading).agentTestMark("shots.result")
                    }.agentTestMark("shots.compare")
                } else if !results.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        groupTitle(builder + "’s result", symbol: "checkmark")
                        thumbnails(results, result: true)
                    }.agentTestMark("shots.result")
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        groupTitle("Your reference", symbol: "mappin")
                        if references.isEmpty { emptyShots("No reference yet. Add one with Edit.", symbol: "paperclip").agentTestMark("shots.referenceEmpty") }
                        else { thumbnails(references, result: false).agentTestMark("shots.reference") }
                    }
                }
            }.agentTestMark("section.screenshots")
        }
    }

    private func groupTitle(_ text: String, symbol: String) -> some View {
        HStack(spacing: 6) { Image(systemName: symbol).font(.system(size: 11, weight: .semibold)); Text(text) }
            .font(.wb(13, .semibold)).foregroundStyle(WB.ink2)
    }

    private func emptyShots(_ text: String, symbol: String) -> some View {
        HStack(spacing: 8) { Image(systemName: symbol).font(.system(size: 12)); Text(text).fixedSize(horizontal: false, vertical: true) }
            .font(.wb(12.5)).foregroundStyle(WB.ink2).padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(WB.line2, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }

    private func thumbnails(_ shots: [FeatureScreenshot], result: Bool, columns: Int = 2) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: columns), alignment: .leading, spacing: 10) {
            ForEach(shots) { shot in
                if let service = store.featuresService(project: board.projectID, room: store.conversation.id) {
                    WorkbenchThumbnail(reference: shot, file: service.file, result: result) {
                        presenter.lightbox = .init(projectID: board.projectID, roomID: store.conversation.id, itemID: item.id,
                                                   builder: builder, group: shots, current: shot.id)
                    }
                }
            }
        }
    }

    // MARK: Decisions

    @ViewBuilder private var decisions: some View {
        let saved = WorkbenchDecision.all(item, store: store)
        if !saved.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchCardLayout.headingGap) {
                sectionTitle("Decisions from rooms")
                ForEach(saved) { decision in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(decision.text).font(.wb(14)).lineSpacing(3).foregroundStyle(WB.ink)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "text.bubble").font(.system(size: 11)).padding(.top, 2)
                            WorkbenchFlow(spacing: 4, lineSpacing: 2) {
                                Text(decision.source)
                                if decision.roomID != nil {
                                    Text("·")
                                    Button("Open in room") { presenter.openMessage = decision.link }.buttonStyle(.plain)
                                        .foregroundStyle(WB.acc).underline()
                                }
                            }
                        }.font(.wb(12.5)).foregroundStyle(WB.ink3)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(WB.raise, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.line))
                }
            }
        }
    }

    // MARK: Linked

    /// Only links that exist: a field that would say "None" is left out, and so is the section.
    @ViewBuilder private var linked: some View {
        let future = store.featureFutureItems(project: board.projectID)
        let dependencies = item.dependencies.compactMap { id in board.items.first { $0.id == id } }
        if item.futureItemID != nil || !dependencies.isEmpty {
        VStack(alignment: .leading, spacing: WorkbenchCardLayout.headingGap) {
            sectionTitle("Linked")
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                if let id = item.futureItemID {
                GridRow {
                    Text("Future item").foregroundStyle(WB.ink2)
                    if let index = future.firstIndex(where: { $0.id == id }) {
                        Button("\(index + 1). " + future[index].title) { showFutureItem(id) }.buttonStyle(.plain)
                            .foregroundStyle(WB.acc).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    } else { Text("Linked item unavailable").foregroundStyle(WB.ink) }
                }
                }
                if !dependencies.isEmpty {
                GridRow {
                    Text("Depends on").foregroundStyle(WB.ink2)
                    Group {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(dependencies) { dependency in
                                Button(dependency.title + (dependency.status == .done ? "" : " · " + FeatureItem.stageNames[dependency.stageIndex])) {
                                    presenter.openCard = dependency.id
                                }.buttonStyle(.plain).foregroundStyle(WB.acc).multilineTextAlignment(.leading)
                            }
                        }
                    }
                }
                }
            }.font(.wb(13.5))
        }.agentTestMark("section.linked")
        }
    }

    // MARK: Evidence and history

    private var evidence: some View {
        let open = presenter.evidenceOpen.contains(item.id)
        let last = board.lastActivity(item)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    if open { presenter.evidenceOpen.remove(item.id) } else { presenter.evidenceOpen.insert(item.id) }
                }
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(WB.ink2)
                        .rotationEffect(.degrees(open ? 90 : 0)).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Evidence and history").font(.wb(14, .semibold)).foregroundStyle(WB.ink)
                        Text("Last: " + (last.map { (names[$0.actor] ?? $0.actor) + " · " + $0.reason.lowercasedFirst + " · " + WorkbenchText.when($0.at) } ?? "no recorded activity"))
                            .font(.wb(12.5)).foregroundStyle(WB.ink3).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }.padding(.horizontal, 12).padding(.vertical, 10).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityValue(open ? "Expanded" : "Collapsed")
            if open { evidenceBody.padding(.horizontal, 12).padding(.bottom, 12) }
        }
        .background(WB.raise, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.line))
    }

    private var evidenceBody: some View {
        let records = try? store.featureRecords(project: board.projectID, room: store.conversation.id)
        let lines = (records?.summary(item) ?? []) + [WorkbenchText.installation(item.installation)]
        let history = board.changes.filter { $0.after.id == item.id }.reversed()
        return VStack(alignment: .leading, spacing: 5) {
            if item.work == nil && item.delivery == nil {
                Text("No builds yet. Evidence appears here when a teammate builds from this card.").foregroundStyle(WB.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let good = WorkbenchText.isGoodEvidence(line)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: good ? "checkmark" : "clock").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(good ? WB.ok : WB.ink3).padding(.top, 2)
                    Text(line).foregroundStyle(WB.ink).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            if let delivery = item.delivery {
                Text("Bundle SHA-256 " + delivery.sha256).foregroundStyle(WB.ink2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if let work = item.work { Text("Workspace " + work.workspaceID).foregroundStyle(WB.ink2).textSelection(.enabled) }
            if item.work != nil || item.delivery != nil {
                Button("Show build, test and review evidence") {
                    evidenceSheet = .init(item: item, projectID: board.projectID, roomID: store.conversation.id)
                }.buttonStyle(.plain).foregroundStyle(WB.acc).padding(.top, 2)
            }
            Rectangle().fill(WB.line).frame(height: 1).padding(.vertical, 4)
            ForEach(Array(history.enumerated()), id: \.offset) { _, change in
                HStack(alignment: .top, spacing: 10) {
                    Text(WorkbenchText.when(change.at)).foregroundStyle(WB.ink3).frame(width: 92, alignment: .leading)
                    Text(TeammateAuthors.actorLabel(change.actor) + " · " + change.reason).foregroundStyle(WB.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.font(.wb(13))
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 2) {
            Button { presenter.edit(item, store: store) } label: { Image(systemName: "pencil"); Text("Edit") }
                .buttonStyle(WorkbenchButtonStyle(kind: .ghost)).help("Edit (⌘E)")
            Button { setParked(!item.isParked) } label: {
                Image(systemName: item.isParked ? "play" : "pause"); Text(item.isParked ? "Resume" : "Park")
            }.buttonStyle(WorkbenchButtonStyle(kind: .ghost))
                .help(item.isParked ? "Return at the saved stage" : "Park moves the card to Parked. It doesn’t stop a running job.")
            Spacer(minLength: 0)
            footerStep
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(WB.surf)
        .overlay(alignment: .top) { Rectangle().fill(WB.line).frame(height: 1) }
    }

    /// The bottom bar follows the card's stage: Send (with its note) only before the card is sent,
    /// then one plain next step. It never repeats the status line above (that says who's waiting
    /// on what); it only offers the step.
    @ViewBuilder private var footerStep: some View {
        switch item.nextAction {
        case .send, .copy: sendControls
        case .openRoom(let agent):
            footerButton(item.nextActionLabel ?? "Open", symbol: "arrow.up.right.square", help: "Opens the room with the keyboard in its composer") { openRoom(agent) }
        case .chooseReviewer:
            footerButton("Choose a reviewer", symbol: "person.badge.plus", help: "Opens Edit to choose who reviews the build") { presenter.edit(item, store: store) }
        case .tryIt:
            footerButton("Try it", symbol: "play", help: wrongBuild == nil ? "This build is running now. Forge closes so you can try it." : AppEdition.isBeta ? (wrongBuild ?? "") : "Opens Install in Staging to try the reviewed build.") { tryIt() }
        case .markDone:
            footerButton("Mark Done", symbol: "checkmark.circle", help: "You’re finished with this card. It stays under Installed.") { markDone() }
        case .none: EmptyView()
        }
    }

    private func footerButton(_ label: String, symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol); Text(label).lineLimit(1) }
            .buttonStyle(WorkbenchButtonStyle(kind: .primary)).fixedSize()
            .help(help).accessibilityLabel(label).accessibilityHint(help)
            .agentTestMark("footer.step:" + label)
    }

    @ViewBuilder private var sendControls: some View {
        Group {
            // The main button follows Send to, in one word, with a short note saying what it
            // does and where. Neither one saves the card or starts work.
            if let label = item.sendLabel, let to = item.destination, let note = item.sendNote {
                Text(note).font(.wb(12)).foregroundStyle(WB.ink2).multilineTextAlignment(.trailing)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
                    .accessibilityIdentifier("workbench.card.sendNote").agentTestMark("footer.note:" + note)
                if !WorkbenchDestination.isOutside(to) {
                    Button { presenter.copy(item) } label: { Image(systemName: presenter.copied == item.id ? "checkmark" : "doc.on.doc") }
                        .buttonStyle(WorkbenchButtonStyle(kind: .ghost)).help("Copy the prompt").accessibilityLabel("Copy")
                }
                Button { if presenter.send(item, store: store) { closePanel() } } label: {
                    Image(systemName: WorkbenchDestination.isOutside(to) ? (presenter.copied == item.id ? "checkmark" : "doc.on.doc") : "paperplane")
                    Text(WorkbenchDestination.isOutside(to) && presenter.copied == item.id ? "Copied" : label).lineLimit(1)
                }.buttonStyle(WorkbenchButtonStyle(kind: .primary)).fixedSize()
                    .help(note).accessibilityLabel(label).accessibilityHint(note)
                    .agentTestMark("footer.step:" + label)
            } else {
                Button { presenter.copy(item) } label: {
                    Image(systemName: presenter.copied == item.id ? "checkmark" : "doc.on.doc")
                    Text(presenter.copied == item.id ? "Copied" : "Copy")
                }.buttonStyle(WorkbenchButtonStyle(kind: .ghost)).help("Copy the prompt")
                    .agentTestMark("footer.step:Copy")
            }
        }
    }

    /// Open the teammate's room (the builder's, or the reviewer's) with the keyboard in its composer.
    private func openRoom(_ agent: String) {
        if presenter.openRoom(agent, for: item, store: store) { closePanel() }
    }

    /// Ready for you: the reviewed build is running now, so close Workbench and try it; otherwise
    /// open Install in Staging, where Try This Build installs it.
    private func tryIt() {
        // Beta has no way to install a build by hand: it says why instead.
        if wrongBuild == nil { closePanel() } else if AppEdition.isBeta { store.status = wrongBuild ?? "" } else { store.stagingInstallPresented = true }
    }

    private func markDone() {
        run { service in try service.markDone(item.id, expected: board.revision, roomID: store.conversation.id) }
    }

    private func setParked(_ flag: Bool) {
        guard let service = store.featuresService(project: board.projectID, room: store.conversation.id) else { return }
        do { presenter.board = try service.setParked(flag, id: item.id, expected: board.revision, roomID: store.conversation.id); presenter.error = nil }
        catch { presenter.error = error.localizedDescription }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.wb(14.5, .semibold)).foregroundStyle(WB.ink).accessibilityAddTraits(.isHeader)
    }
}

/// Six 14-point dots with labels; the line up to the current stage is the accent color.
struct WorkbenchStageTrack: View {
    let stage: Int
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(0..<6, id: \.self) { index in
                VStack(spacing: 6) {
                    ZStack {
                        if index == stage { Circle().fill(WB.accSoft).frame(width: 22, height: 22) }
                        Circle().fill(index == stage ? WB.acc : WB.surf).frame(width: 14, height: 14)
                        Circle().strokeBorder(index <= stage ? WB.acc : WB.ink3, lineWidth: 2).frame(width: 14, height: 14)
                    }.frame(width: 22, height: 14)
                    // Each label keeps to its own column with a little air on both sides, wrapping
                    // onto a second line (never into its neighbour) at the narrowest width.
                    Text(FeatureItem.stageNames[index]).font(.wb(11.5, index == stage ? .semibold : .regular))
                        .foregroundStyle(index == stage ? WB.ink : WB.ink3).multilineTextAlignment(.center)
                        .lineLimit(2).minimumScaleFactor(0.9)
                        .fixedSize(horizontal: false, vertical: true)
                        .agentTestMark("stage.label:\(index)")
                        .padding(.horizontal, 3)
                }.frame(maxWidth: .infinity)
            }
        }
        .background(alignment: .topLeading) {
            GeometryReader { geometry in
                let column = geometry.size.width / 6
                Rectangle().fill(WB.line2).frame(width: column * 5, height: 2).offset(x: column / 2, y: 6)
                Rectangle().fill(WB.acc).frame(width: column * CGFloat(stage), height: 2).offset(x: column / 2, y: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stage \(stage + 1) of 6: " + FeatureItem.stageNames[stage])
    }
}

/// A saved screenshot thumbnail with its Reference or Result badge and a caption underneath.
struct WorkbenchThumbnail: View {
    let reference: FeatureScreenshot
    let file: FeatureBoardFile
    let result: Bool
    var open: () -> Void
    @State private var image: NSImage?
    @State private var hovering = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: open) {
                ZStack(alignment: .topLeading) {
                    Color.clear.aspectRatio(16 / 10, contentMode: .fit)
                        .overlay(alignment: .topLeading) {
                            if let image { Image(nsImage: image).resizable().scaledToFill() }
                            else { Image(systemName: "photo").foregroundStyle(WB.ink3).frame(maxWidth: .infinity, maxHeight: .infinity) }
                        }
                        .clipped()
                    WorkbenchBadge(result: result).padding(6)
                }
                .background(WB.surf2)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(hovering ? WB.acc : WB.line2))
                .contentShape(RoundedRectangle(cornerRadius: 9))
            }.buttonStyle(.plain).onHover { hovering = $0 }
                .accessibilityLabel((result ? "Result: " : "Reference: ") + reference.caption)
                .accessibilityHint("Opens the screenshot")
            Text(reference.caption).font(.wb(12)).foregroundStyle(WB.ink2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .task(id: reference.id) {
            let attachment = try? await Task.detached(priority: .utility) { try file.screenshot(reference) }.value
            if !Task.isCancelled, let attachment { image = NSImage(data: attachment.data) }
        }
    }
}

struct WorkbenchBadge: View {
    let result: Bool
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: result ? "checkmark" : "mappin").font(.system(size: 9, weight: .bold))
            Text(result ? "Result" : "Reference")
        }
        .font(.wb(11.5, .semibold)).foregroundStyle(result ? WB.accInk : WB.ink)
        .padding(.leading, 5).padding(.trailing, 7).frame(height: 19)
        .background(result ? WB.accFill : WB.surf, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(result ? WB.accFill : WB.line2))
        .accessibilityHidden(true)
    }
}

/// A decision saved from a room message, or Jason's own decision written on the card.
struct WorkbenchDecision: Identifiable {
    let id: String
    let text: String
    let source: String
    let roomID: UUID?
    let link: FeatureDiscussion?

    @MainActor static func all(_ item: FeatureItem, store: ConversationStore) -> [WorkbenchDecision] {
        var result: [WorkbenchDecision] = item.discussions.compactMap { link in
            guard let room = store.savedConversation(link.roomID),
                  let message = room.messages.first(where: { $0.id == link.messageID }) else { return nil }
            let author = names[message.author.lowercased()] ?? message.author
            let lead = author == ReplyScroll.userAuthor ? "\(UserIdentity.displayPossessive) decision" : "From " + TeammateAuthors.label(author)
            var parts = [lead, room.title]
            if let at = message.createdAt { parts.append(WorkbenchText.dayAndTime(at)) }
            return .init(id: link.roomID.uuidString + link.messageID.uuidString,
                         text: message.text.trimmingCharacters(in: .whitespacesAndNewlines),
                         source: parts.joined(separator: " · "), roomID: room.id, link: link)
        }
        let typed = item.jasonDecision.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty, typed != item.brief.trimmingCharacters(in: .whitespacesAndNewlines), !result.contains(where: { $0.text == typed }) {
            result.append(.init(id: "typed", text: typed, source: "\(UserIdentity.displayPossessive) decision · written on this card", roomID: nil, link: nil))
        }
        return result
    }
}

enum WorkbenchLockedField: String, Identifiable { case sendTo, assigned; var id: String { rawValue } }

enum WorkbenchCardLayout {
    /// Space between the card's sections (title, stages, status, What to build, checks, …).
    static let sectionGap: CGFloat = 28
    /// Space between a section's heading and its content.
    static let headingGap: CGFloat = 8
}

enum WorkbenchCardText {
    static func changeTitle(_ field: WorkbenchLockedField) -> String {
        field == .sendTo ? "Change where this card goes?" : "Change who builds it?"
    }
    static func changeMessage(_ field: WorkbenchLockedField, item: FeatureItem) -> String {
        let name = (item.destination ?? item.owner).map(WorkbenchDestination.name) ?? "The builder"
        return field == .sendTo
            ? name + " already has this card’s prompt. Changing Send to doesn’t take it back; you would send it again from the new place."
            : name + " already has this card. Changing who builds it doesn’t stop work that started; the new builder starts from the card."
    }
    /// The status line for an installed card: where, or Done and when.
    static func installedLine(_ item: FeatureItem) -> String {
        if let done = item.doneAt { return "Done · " + WorkbenchText.dayAndTime(done) }
        return "Installed" + (item.installation.locations.first.map { " in " + $0 } ?? "")
    }
    /// The Send to popup's value: the chosen place, or the assignee it falls back to.
    static func sendToValue(_ item: FeatureItem) -> String {
        if let to = item.sendTo { return WorkbenchDestination.name(to) }
        if let owner = item.owner { return WorkbenchDestination.name(owner) + " (assigned)" }
        return "Not chosen yet"
    }
}

enum WorkbenchText {
    /// "Brief by <who wrote its words> · edited by <who last changed them> <when>", from the
    /// card's history. Only changes to the brief's words count (not the title, status or checks),
    /// and the writer is whoever first put words in it, not whoever created an empty card.
    /// A teammate's card names the teammate; it never says "You asked for". No history, no caption.
    static func briefCaption(board: FeatureBoard, item: FeatureItem) -> String {
        let history = board.changes.filter { $0.after.id == item.id }
        let writes = history.filter { change in
            !change.after.brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (change.before.map { $0.brief != change.after.brief } ?? true)
        }
        func who(_ actor: String) -> String { names[actor.lowercased()] ?? names[actor] ?? actor }
        guard let first = writes.first ?? history.first else { return "" }
        let author = who(first.actor)
        guard writes.count > 1, let edit = writes.last else { return "Brief by " + author }
        let editor = who(edit.actor)
        return "Brief by " + author + " · edited " + (editor == author ? "" : "by " + editor + " ")
            + edit.at.formatted(.dateTime.month(.abbreviated).day()) + " at " + edit.at.formatted(date: .omitted, time: .shortened)
    }
    static func paragraphs(_ text: String) -> [String] {
        text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    static func words(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }
    static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day())
    }
    static func dayAndTime(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day()) + " · " + date.formatted(date: .omitted, time: .shortened)
    }
    static func installation(_ value: FeatureInstallation) -> String {
        switch value.state {
        case .unknown: return "Installation unreported"
        case .notInstalled: return UserIdentity.displaySubject("reported", plain: "reported") + " no installation" + (value.note.isEmpty ? "" : " · " + value.note)
        case .installed: return UserIdentity.displaySubject("reported", plain: "reported") + " installation in " + value.locations.joined(separator: ", ")
        }
    }
    static func isGoodEvidence(_ line: String) -> Bool {
        line.hasPrefix("Verified") || line.contains(" approved this exact revision") || line.hasPrefix("Recorded build and test passed")
            || line.hasPrefix("Finished workspace receipt matches") || line.hasPrefix(UserIdentity.displaySubject("reported", plain: "reported") + " installation in") || line.hasPrefix("Jason reported installation in")
    }
}

extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

/// Wraps its children onto more lines when they don't fit, like the card's meta row.
struct WorkbenchFlow: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { y += line + lineSpacing; x = 0; line = 0 }
            x += size.width + spacing; line = max(line, size.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { y += line + lineSpacing; x = bounds.minX; line = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing; line = max(line, size.height)
        }
    }
}
