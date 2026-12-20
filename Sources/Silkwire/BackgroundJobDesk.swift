import Foundation

/// Chat side of background work (contract v1, BackgroundJobHost). It hands a teammate's
/// long step to the host, keeps that conversation's job card in step with the host's
/// snapshots, posts one line for each job however it ends, and drives the verification-only
/// Release action. It runs, stops, releases and owns nothing itself. What the job then means
/// for its teammate is BackgroundJobRule's decision, made from the card saved here.
@MainActor final class BackgroundJobDesk {
    /// Host wiring supplied by the application: the host registered for a conversation
    /// (BackgroundJobHostInjection.host(for:)) and the same fresh scope resolver the
    /// HostJobCommandRouter uses. Neither accepts agent-supplied paths or scopes.
    struct Wiring {
        let host: (UUID) throws -> any BackgroundJobHost
        let scope: HostJobCommandRouter.Scope
        /// Opens this conversation's host if it isn't open yet (BackgroundJobBootstrap.open).
        var open: ((UUID) async throws -> Void)? = nil
        /// Library bootstrap, called once the store has loaded its conversations.
        var attach: ((ConversationStore) async -> Void)? = nil
        /// The D2 registry and trusted-workspace exit verifier the room and Builder share
        /// with the hosts, so foreground and background work use one slot.
        var ownership: HostExecutionCoordinator? = nil
        var verifyForegroundExit: HostExitVerifier? = nil
        /// The router NativeRoom takes (room-host-insertion.patch): same host and scope.
        @MainActor var router: HostJobCommandRouter {
            let host = self.host, open = self.open
            return HostJobCommandRouter(scope: scope, service: { conversationID in
                try await open?(conversationID)
                return try host(conversationID)
            })
        }
    }
    private typealias Prepared = Result<(host: any BackgroundJobHost, scope: BackgroundWorkScope), Error>
    enum Submission { case accepted(BackgroundJobCard), refused(String) }

    private let wiring: Wiring
    private weak var store: ConversationStore?
    private var subscriptions: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Lines inserted but not yet known durable: not acknowledged, and no turn given, meanwhile.
    private var reporting: Set<UUID> = []
    /// Jobs cut off by Silkwire closing that the host is being asked to carry on.
    private var resuming: Set<UUID> = []
    /// Jobs whose Retry is being checked right now.
    private var retrying: Set<UUID> = []
    init(wiring: Wiring, store: ConversationStore) { self.wiring = wiring; self.store = store }
    deinit { for task in subscriptions.values { task.cancel() } }

    /// Saves the card, then awaits the host's durable acceptance (never execution).
    func submit(conversationID: UUID, agent: String, workspaceID: UUID, args requested: [String: Any], originRequestID: String) async -> Submission {
        let args = BackgroundJobRule.withoutAgain(requested)
        // The exact revision comes from the host before anything is saved, so the same build is
        // recognized however it is worded. A host that can't answer is reported on the card below.
        let prepared = await prepare(conversationID: conversationID, agent: agent, workspaceID: workspaceID)
        // From here to the card's insertion nothing awaits: two requests can't both pass this check.
        guard let store, let room = store.savedConversation(conversationID) else { return .refused("No operation ran: this conversation is no longer open.") }
        var link = room.backgroundLink(for: originRequestID)
        var chain = room.backgroundChain(for: link)
        var previous: BackgroundJobChain?
        let input = room.messages.first { $0.requestId == originRequestID && $0.author == ReplyScroll.userAuthor }
        if let input, let job = input.resumesBackgroundJob {
            guard BackgroundJobChain.isContinue(input.text),
                  let paused = room.backgroundJobChains?.first(where: { $0.value.pause?.job == job }),
                  let origin = store.resumableBackgroundJob(job.uuidString.lowercased(), in: conversationID),
                  origin.agent == agent, origin.workspaceID == workspaceID else { return .refused(BackgroundJobText.pausedWorkRefusal) }
            previous = paused.value
            link = .init(root: paused.key, segment: originRequestID)
            chain = .init(original: paused.value.original, segment: originRequestID)
        } else {
            guard chain.segment == link.segment, chain.pause == nil, !room.holdsPausedBackgroundWorkspace(workspaceID) else { return .refused(BackgroundJobText.pausedWorkRefusal) }
        }
        let revision = (try? prepared.get())?.scope.sourceRevision
        if let revision, let same = BackgroundJobRule.repeated(args, revision: revision, in: room), let reason = BackgroundJobRule.repeats(args, revision: revision, in: room) {
            if same.hidden { update(same.id, in: conversationID) { $0.hidden = false } } // Its Retry has to be in reach.
            return .refused(reason)
        }
        var card = BackgroundJobCard(id: UUID(), agent: agent, title: BackgroundJobText.title(args), originRequestID: originRequestID,
                                     work: (try? nativeJSON(args)) ?? "{}", workspaceID: workspaceID, continuation: link)
        card.sourceRevision = revision
        return await start(card, chain: chain, link: link, previous: previous, prepared: prepared, in: conversationID)
    }
    /// Retry on an ended job: the same work, for the same teammate, at the same revision, as one new
    /// job. The press belongs to that job alone, so no message has to be read to know what was asked.
    @discardableResult func retry(_ job: UUID, conversationID: UUID) async -> Submission {
        guard retrying.insert(job).inserted else { return .refused("This job is already being retried.") }
        defer { retrying.remove(job) }
        func refuse(_ reason: String) -> Submission {
            // Said on the job's own card, which may have been hidden, and in the room's status.
            update(job, in: conversationID) { if $0.retriedBy == nil { $0.retryNote = "Not retried: " + reason; $0.hidden = false } }
            if store?.conversation.id == conversationID { store?.status = "Not retried: " + reason }
            store?.saveSoon()
            return .refused(reason)
        }
        guard let first = card(job, in: conversationID) else { return .refused("The saved job is unavailable.") }
        if let room = store?.savedConversation(conversationID), let problem = BackgroundJobRule.retryProblem(first, in: room) { return refuse(problem) }
        let prepared = await prepare(conversationID: conversationID, agent: first.agent, workspaceID: first.workspaceID)
        // Everything is read again here, and nothing awaits before the card and its mark are in.
        guard let store, let room = store.savedConversation(conversationID), let old = card(job, in: conversationID) else { return .refused("The saved job is unavailable.") }
        if let problem = BackgroundJobRule.retryProblem(old, in: room) ?? store.backgroundJobTurnProblem(old, in: conversationID) { return refuse(problem) }
        switch prepared {
        case .failure(let error): return refuse(Self.describe(error))
        case .success(let value):
            guard value.scope.sourceRevision == old.sourceRevision else {
                return refuse("The workspace has moved on to revision \(value.scope.sourceRevision.prefix(7)). Ask \(names[old.agent] ?? old.agent) to run the new one.")
            }
        }
        let root = room.backgroundLink(for: old).root, before = room.backgroundChain(for: room.backgroundLink(for: old))
        // Another job of this task is the one waiting for Continue: starting this one would lose that.
        if let pause = before.pause, pause.job != job { return refuse("A later job of this task is paused. Continue that one first.") }
        if (room.backgroundJobs ?? []).contains(where: { $0.workspaceID == old.workspaceID && room.backgroundLink(for: $0).root != root && room.backgroundJobChains?[room.backgroundLink(for: $0).root]?.pause != nil }) {
            return refuse(BackgroundJobText.pausedWorkRefusal)
        }
        // The person chose to go on, as with Continue: a fresh count of automatic turns.
        let id = UUID(), link = BackgroundJobChain.Link(root: root, segment: "retry-" + id.uuidString.lowercased())
        var card = BackgroundJobCard(id: id, agent: old.agent, title: old.title, originRequestID: old.originRequestID, work: old.work, workspaceID: old.workspaceID, continuation: link)
        card.sourceRevision = old.sourceRevision
        return await start(card, chain: .init(original: before.original, segment: link.segment), link: link, previous: before.pause == nil ? nil : before, prepared: prepared, retrying: job, in: conversationID)
    }
    private func prepare(conversationID: UUID, agent: String, workspaceID: UUID) async -> Prepared {
        do {
            try await wiring.open?(conversationID)
            let host = try wiring.host(conversationID), scope = try await wiring.scope(conversationID, workspaceID, agent)
            guard scope.conversationID == conversationID, scope.workspaceID == workspaceID, scope.agentID == agent else { throw HostExecutionCoordinator.Failure.permissionChanged }
            return .success((host, scope))
        } catch { return .failure(error) }
    }
    /// Saves the card, then hands it to the host. Nothing awaits before the card is in the room.
    private func start(_ card: BackgroundJobCard, chain: BackgroundJobChain, link: BackgroundJobChain.Link, previous: BackgroundJobChain?, prepared: Prepared, retrying old: UUID? = nil, in conversationID: UUID) async -> Submission {
        guard let store else { return .refused("No operation ran: this conversation is no longer open.") }
        func restorePause() {
            guard let previous else { return }
            store.updateConversation(conversationID) { room in
                if room.backgroundJobChains?[link.root]?.segment == link.segment { room.saveBackgroundChain(previous, root: link.root) }
            }
        }
        let saved = card
        store.updateConversation(conversationID) { room in
            room.saveBackgroundChain(chain, root: link.root)
            var cards = room.backgroundJobs ?? []
            // In the same save as the new card, so neither a second press nor a restart starts another.
            if let old, let index = cards.firstIndex(where: { $0.id == old }) { cards[index].retriedBy = saved.id; cards[index].retryNote = nil }
            cards.append(saved)
            var paused = Set((room.backgroundJobChains ?? [:]).values.compactMap { $0.pause?.job })
            if let job = previous?.pause?.job { paused.insert(job) }
            // Keep any result Jason can still Continue, and every unsettled card.
            while cards.count > BackgroundJobText.maximumCards, let old = cards.firstIndex(where: {
                !paused.contains($0.id) && $0.isEnded && !$0.holdsWorkspace && ($0.resultID == nil || $0.resultAcknowledged) && $0.reported != false && $0.turn != .owed
            }) { cards.remove(at: old) }
            room.backgroundJobs = cards
            let retained = Set(cards.map { room.backgroundLink(for: $0).root })
            room.backgroundJobChains = room.backgroundJobChains?.filter { retained.contains($0.key) || $0.value.pause != nil }
        }
        // The card is on disk before the host can accept, so a crash never hides accepted work.
        guard await store.saveDurably() else {
            restorePause()
            update(saved.id, in: conversationID) { $0.phase = .notAccepted; $0.note = "Not started: this conversation couldn't be saved." }
            return .refused("No operation ran: this conversation couldn't be saved.")
        }
        do {
            let (host, scope) = try prepared.get()
            subscribe(host)
            // One step does the whole job. The second is only for carrying it on if Silkwire closes first.
            let accepted = try await host.submit(HostJobRequest(operationID: saved.id, scope: scope, workDescription: saved.title, limits: .init(totalSteps: 2, stepsPerSlice: 1)))
            guard accepted == saved.id else { throw BackgroundWorkError.reconciliationRequired }
            if let snapshot = host.snapshot(saved.id) { apply(snapshot, in: conversationID) }
            else { update(saved.id, in: conversationID) { $0.phase = .queued } }
            // A Stop pressed while the submission was in flight applies now.
            if self.card(saved.id, in: conversationID)?.stopRequested == true { requestStop(saved.id, host: host, conversationID: conversationID) }
            Task { @MainActor [weak self] in await self?.refreshHolds(host, conversationID: conversationID) }
            store.saveSoon()
            return .accepted(self.card(saved.id, in: conversationID) ?? saved)
        } catch {
            restorePause()
            // The teammate is told right here, inside its own turn, so there is no line or turn to add.
            let reason = Self.describe(error)
            let review = (error as? BackgroundWorkError) == .reconciliationRequired
            update(saved.id, in: conversationID) { $0.phase = review ? .needsReview : .notAccepted; $0.note = reason; $0.endedAt = Date(); $0.physicalChecked = true }
            store.saveSoon()
            return .refused((review ? "The work host needs review before this run can be trusted: " : "No operation ran: the work host did not accept this run. ") + reason)
        }
    }
    /// The teammate's workspace is still in use by its work here (or may be, physically).
    func hasWorkInProgress(agent: String, conversationID: UUID, workspaceID: UUID? = nil) -> Bool {
        store?.savedConversation(conversationID)?.backgroundJobs?.contains { $0.agent == agent && (workspaceID == nil || $0.workspaceID == workspaceID) && $0.holdsWorkspace } == true
    }
    /// The teammate's exact WORK_PROJECT JSON for this job: quoted request data the
    /// application host's Plan/Prepare callback may read and must validate. Not a grant.
    func requestedWork(job: UUID, conversationID: UUID) -> String? { card(job, in: conversationID)?.work }
    /// The requester and workspace on the job's card, with its exact request.
    func requestedJob(job: UUID, conversationID: UUID) -> (agent: String, workspaceID: UUID, work: String)? {
        card(job, in: conversationID).map { ($0.agent, $0.workspaceID, $0.work) }
    }
    /// The command bridge refused to plan this job: show its plain reason on the card.
    func noteRefusal(_ job: UUID, conversationID: UUID, reason: String) {
        update(job, in: conversationID) { $0.refusal = limitedUTF16(reason, to: 400) }
        store?.saveSoon()
    }
    /// Card Stop: fence now, then record the durable acknowledgement separately.
    func stop(_ job: UUID, conversationID: UUID) {
        guard let card = card(job, in: conversationID), card.mayStop else { return }
        update(job, in: conversationID) { $0.stopRequested = true }
        store?.saveSoon()
        guard card.phase != .submitting, let host = try? wiring.host(conversationID) else { return } // submit applies it on acceptance
        requestStop(job, host: host, conversationID: conversationID)
    }
    private func requestStop(_ job: UUID, host: any BackgroundJobHost, conversationID: UUID) {
        host.requestStop(job)
        if let snapshot = host.snapshot(job) { apply(snapshot, in: conversationID) }
        Task { @MainActor [weak self] in
            do {
                let acknowledgement = try await host.stop(job)
                self?.update(job, in: conversationID) { $0.stopRecorded = acknowledgement.stopRequested; $0.stopError = nil }
            } catch {
                self?.update(job, in: conversationID) { $0.stopError = "Stop wasn't recorded durably: " + Self.describe(error) }
            }
            if let snapshot = host.snapshot(job) { self?.apply(snapshot, in: conversationID) }
            self?.store?.saveSoon()
        }
    }
    /// Resolve a recovery worker through the host's pending attempt, never through the card.
    func recoveryOperation(for job: UUID, conversationID: UUID) async throws -> UUID {
        try await wiring.open?(conversationID)
        let host = try wiring.host(conversationID)
        guard let snapshot = host.snapshot(job), snapshot.originatingConversationID == conversationID else {
            throw nativeFailure("Owner unverified. The work host has no matching job. Its claim stays held.")
        }
        guard snapshot.state == .needsReview else {
            throw nativeFailure("The work host reports this job is \(snapshot.state.rawValue). Release is available during recovery.")
        }
        guard let operation = snapshot.pendingOperationID else {
            throw nativeFailure("Owner unverified. The work host has no matching attempt. Its claim stays held.")
        }
        return operation
    }
    /// Release: ask the host to verify the physical exit afresh. It may say "retained"
    /// with a reason, which the card shows. Nothing is ever forced.
    func release(_ job: UUID, conversationID: UUID) {
        guard let card = card(job, in: conversationID), card.mayRelease, let operation = card.operationID,
              let host = try? wiring.host(conversationID) else { return }
        update(job, in: conversationID) { $0.releasing = true; $0.releaseNote = "Checking that the work really ended…" }
        Task { @MainActor [weak self] in
            var note: String
            do {
                let check = try await host.checkPhysicalExit(operationID: operation)
                switch try await host.reconcilePhysicalExit(check) {
                case .released(_, let evidence): note = "Released · " + evidence
                case .retained(_, let reason): note = "Still held · " + reason
                }
            } catch { note = "Still held · couldn't verify: " + Self.describe(error) }
            self?.update(job, in: conversationID) { $0.releasing = false; $0.releaseNote = limitedUTF16(note, to: 400) }
            await self?.refreshHolds(host, conversationID: conversationID)
        }
    }
    /// After launch, or once the app has registered hosts: re-attach every card that still needs the
    /// host (running work, a line not posted yet, unacknowledged results, physical holds).
    ///
    /// `hostsOpened` is false for the first look, when the library opens and no host is open yet.
    /// A saved card never keeps saying "Running" from an earlier run (beta job 1, test 10a):
    ///   • On that first look every card that was running or waiting says it is being checked
    ///     (Queued, "Checking this job after Silkwire reopened…"), never Running.
    ///   • After an update (this build moved the library's build record forward), a job the
    ///     earlier build was doing ends "Needs review" and is not started again by the new build.
    ///   • Once hosts are open, a card whose host can't be reached ends "Needs review" with the
    ///     reason; the host's own record still wins if it is reached later (its revision is newer).
    /// None of these posts a line or gives a teammate a turn: nothing is sent again.
    func restore(_ conversations: [Conversation], hostsOpened: Bool = true) {
        let afterUpdate = afterUpdate()
        for room in conversations {
            let cards = (room.backgroundJobs ?? []).filter { !$0.isEnded || $0.reported == false || $0.holdsWorkspace || !$0.physicalChecked || ($0.phase == .completed && !$0.resultAcknowledged) }
            guard !cards.isEmpty else { continue }
            let live = cards.filter { !$0.isEnded && !resuming.contains($0.id) && [.running, .queued, .stopping].contains($0.phase) }
            if afterUpdate {
                for card in live { endForUpdate(card.id, in: room.id) }
            }
            guard let host = try? wiring.host(room.id) else {
                for card in live where !afterUpdate {
                    update(card.id, in: room.id) { card in
                        guard !card.isEnded else { return }
                        if hostsOpened {
                            card.phase = .needsReview; card.endedAt = Date()
                            card.note = "Silkwire reopened but couldn't reach this job's work host, so it can't tell where the job got to. Nothing was started again."
                        } else {
                            card.phase = .queued; card.progress = "Checking this job after Silkwire reopened…"
                        }
                    }
                }
                continue
            }
            subscribe(host)
            for card in cards where !resuming.contains(card.id) {
                let ended = self.card(card.id, in: room.id)?.isEnded ?? card.isEnded
                if !afterUpdate, !ended, !card.stopRequested, card.sourceRevision != nil, host.mayResume(card.id) { carryOn(card.id, host: host, conversationID: room.id); continue }
                if endedForUpdate.contains(card.id) {
                    // The host's record may already say how it ended (it finished before the
                    // update, say); that wins. Its reopen mapping ("needs review", no note) doesn't
                    // replace the card's own reason.
                    if let snapshot = host.snapshot(card.id), [.completed, .failed].contains(snapshot.state) { apply(snapshot, in: room.id) }
                    continue
                }
                if let snapshot = host.snapshot(card.id) { apply(snapshot, in: room.id); continue }
                update(card.id, in: room.id) { card in
                    guard !card.isEnded else { return }
                    if card.phase == .submitting {
                        card.phase = .notAccepted; card.note = "Silkwire closed before the work host accepted this run."
                    } else {
                        card.phase = .unknown; card.note = "The work host has no record of this job."
                    }
                    card.endedAt = Date(); card.reported = false
                }
            }
            reportEnded(host, in: room.id)
            Task { @MainActor [weak self] in await self?.refreshHolds(host, conversationID: room.id) }
        }
        store?.saveSoon()
    }
    /// Silkwire closed while this job waited or ran. The same saved job goes on: its card keeps
    /// waiting, and no line is posted, because it hasn't ended. If it can't, it ended unknown.
    private func carryOn(_ job: UUID, host: any BackgroundJobHost, conversationID: UUID) {
        resuming.insert(job)
        // Waiting to start again is Queued, not Running (it isn't running until the host says so).
        update(job, in: conversationID) { $0.phase = .queued; $0.progress = "Silkwire closed while this ran. It starts again once the old run has ended." }
        Task { @MainActor [weak self] in
            let carried = (try? await host.resumeInterrupted(job)) == true
            guard let self else { return }
            self.resuming.remove(job)
            // A Stop pressed while it was being checked.
            if self.card(job, in: conversationID)?.stopRequested == true { self.requestStop(job, host: host, conversationID: conversationID) }
            if let snapshot = host.snapshot(job) { self.apply(snapshot, in: conversationID) }
            if !carried { self.reportEnded(host, in: conversationID) }
            await self.refreshHolds(host, conversationID: conversationID)
        }
    }
    func close() { for task in subscriptions.values { task.cancel() }; subscriptions = [:] }
    /// This launch is the first of a newer build on this library (LaunchGuard moved its record).
    /// Tests set `updatedThisLaunch` directly.
    var updatedThisLaunch: Bool?
    private func afterUpdate() -> Bool {
        if let updatedThisLaunch { return updatedThisLaunch }
        guard let library = store?.directory else { return LaunchGuard.movedRecordForward }
        let pending = LaunchGuard.updateReviewPending(library)
        #if SILKWIRE_UPDATER_TEST
        UpdaterTestLaunch.reviewDecisions.append(pending)
        #endif
        return pending
    }
    /// A job the earlier build was doing when it closed for the update. The new build never starts
    /// it again: the person looks at it first. The card's line isn't posted and no teammate gets a
    /// turn, so the update sends nothing again.
    private var endedForUpdate: Set<UUID> = []
    private func endForUpdate(_ job: UUID, in conversationID: UUID) {
        endedForUpdate.insert(job)
        update(job, in: conversationID) { card in
            guard !card.isEnded else { return }
            card.phase = .needsReview; card.endedAt = Date()
            card.progress = ""
            card.note = "Silkwire was updated while this job was running, so it stopped and was not started again. Check what it did, then run it again if you need to."
        }
    }

    // MARK: Host events
    private func subscribe(_ host: any BackgroundJobHost) {
        let key = ObjectIdentifier(host)
        guard subscriptions[key] == nil else { return }
        let stream = host.events()
        // Observation never owns the work: ending this loop cancels nothing.
        subscriptions[key] = Task { @MainActor [weak self, weak host] in
            for await event in stream {
                guard let self, let host, !Task.isCancelled else { return }
                // Events may be dropped or repeated: the current snapshot is authoritative.
                let latest = host.snapshot(event.jobID) ?? event
                guard self.card(latest.jobID, in: latest.originatingConversationID) != nil else { continue }
                let wasEnded = self.card(latest.jobID, in: latest.originatingConversationID)?.isEnded == true
                self.apply(latest, in: latest.originatingConversationID)
                // The host republishes every job on each change, and an event can be missed: whatever
                // ended in this room and isn't in its transcript yet is posted now.
                if [.completed, .failed, .needsReview].contains(latest.state) { self.reportEnded(host, in: latest.originatingConversationID) }
                if [.completed, .failed, .needsReview].contains(latest.state), !wasEnded {
                    await self.refreshHolds(host, conversationID: latest.originatingConversationID)
                    // The slot may have changed hands: refresh every conversation's queued cards.
                    for room in self.store?.conversations ?? [] where room.id != latest.originatingConversationID && room.backgroundJobs?.contains(where: { $0.phase == .queued }) == true {
                        await self.refreshHolds(host, conversationID: room.id)
                    }
                }
            }
        }
    }
    private func apply(_ snapshot: HostJobSnapshot, in conversationID: UUID) {
        guard !resuming.contains(snapshot.jobID), let card = card(snapshot.jobID, in: conversationID), snapshot.revision >= card.revision else { return }
        let phase = BackgroundJobCard.Phase(snapshot.state)
        if phase == .failed && !card.isEnded {
            let request = try? JSONSerialization.jsonObject(with: Data(card.work.utf8)) as? [String: Any]
            let command = request?["command"] as? String ?? (request?["checks"] as? [[String: Any]])?.last?["command"] as? String
            store?.blocks.record(.command, agent: card.agent, lane: .background, action: "run", command: command)
        }
        update(snapshot.jobID, in: conversationID) { card in
            // It ended while this build was watching, or while Silkwire was closed: its line is owed.
            if phase.isEndedPhase, !card.isEnded { card.physicalChecked = false; card.endedAt = Date(); card.reported = card.reported ?? false }
            card.phase = phase; card.revision = snapshot.revision
            card.progress = limitedUTF16(snapshot.progress, to: 240); card.note = limitedUTF16(snapshot.note, to: 1000)
            if let operation = snapshot.pendingOperationID { card.operationID = operation }
            card.completionID = snapshot.completionID ?? card.completionID
            if card.startedAt == nil, [.running, .stopping, .completed].contains(phase) { card.startedAt = Date() }
            if phase != .queued { card.waiting = nil }
            if snapshot.resultAcknowledged { card.resultAcknowledged = true }
        }
        store?.saveSoon()
    }
    /// Posts one line for every job in this room that ended, however it ended, and then lets its
    /// teammate have its one turn with it. The line and the card's mark are one save; only once that
    /// save is durable is a result acknowledged or a turn given, so closing at any point repeats nothing.
    private func reportEnded(_ host: any BackgroundJobHost, in id: UUID) {
        guard let store, let room = store.savedConversation(id) else { return }
        let pending = host.pendingResults.filter { $0.scope.conversationID == id }
        for item in pending {
            // One job's event can expose another's result before its own event arrives.
            guard let snapshot = host.snapshot(item.id), snapshot.originatingConversationID == id, snapshot.resultID == item.resultID else { continue }
            apply(snapshot, in: id)
        }
        for job in (store.savedConversation(id) ?? room).backgroundJobs ?? [] {
            let result = pending.first { $0.id == job.id }
            // A pass waits for its result to be in the host's outbox; every other ending is complete as saved.
            guard !reporting.contains(job.id), let card = card(job.id, in: id), card.isEnded,
                  result != nil || card.reported == false && card.phase != .completed else { continue }
            let key = (result?.resultID ?? nil).map { $0.uuidString.lowercased() } ?? "ended-" + card.id.uuidString.lowercased()
            if card.reported == true || store.savedConversation(id)?.messages.contains(where: { $0.author == BackgroundJobText.resultAuthor && $0.requestId == key }) == true {
                // Already in the transcript (on disk): only the acknowledgement was missing.
                update(card.id, in: id) { $0.reported = true }
                if let resultID = result?.resultID { acknowledge(card.id, resultID: resultID, host: host, conversationID: id) }
                continue
            }
            let text = result.map { BackgroundJobText.receipt(card, summary: $0.note.isEmpty ? $0.checkpoint : $0.note) } ?? BackgroundJobText.ended(card)
            var line = Message(author: BackgroundJobText.resultAuthor, text: text, state: "completed", requestId: key,
                               detail: result == nil ? "Background job ended · host evidence" : "Background job result · host evidence")
            line.unread = true
            reporting.insert(card.id)
            store.updateConversation(id) { room in
                room.messages.append(line); room.updatedAt = Date()
                guard let index = room.backgroundJobs?.firstIndex(where: { $0.id == card.id }) else { return }
                room.backgroundJobs![index].resultID = result?.resultID
                room.backgroundJobs![index].reported = true
                room.backgroundJobs![index].turn = card.outcome == .stopped ? BackgroundJobCard.ResultTurn.none : .owed
            }
            Task { @MainActor [weak self, weak store] in
                // Unsaved: stay in `reporting`, so this session never acknowledges it or acts on it.
                guard let self, let store, await store.saveDurably() else { return }
                self.reporting.remove(card.id)
                store.backgroundJobReported(in: id)
                if let resultID = result?.resultID { self.acknowledge(card.id, resultID: resultID, host: host, conversationID: id) }
                await self.refreshHolds(host, conversationID: id)
            }
        }
    }
    private func acknowledge(_ job: UUID, resultID: UUID, host: any BackgroundJobHost, conversationID: UUID) {
        Task { @MainActor [weak self] in
            // A failure leaves the host's result pending; the next poll or launch retries.
            guard (try? await host.acknowledgeResult(job, resultID: resultID)) == true else { return }
            self?.update(job, in: conversationID) { $0.resultAcknowledged = true }
            self?.store?.saveSoon()
        }
    }
    private func refreshHolds(_ host: any BackgroundJobHost, conversationID: UUID) async {
        let everything: [HostHeldPhysicalOperation]
        do { everything = try await host.heldPhysicalOperations() }
        catch { return } // Unknown: cards stay unchecked ("Stopping…"), never "Stopped".
        let held = everything.filter { $0.originatingConversationID == conversationID }
        let cards = store?.savedConversation(conversationID)?.backgroundJobs ?? []
        // A queued job waits for the one slot. Say what holds it when that's known.
        let stuck = everything.first { $0.phase == .uncertain }
        let runningHere = cards.first { [.running, .stopping].contains($0.phase) }
        for card in cards where card.phase == .queued {
            let reason: String?
            if let runningHere { reason = "Waiting for the work slot: \(names[runningHere.agent] ?? runningHere.agent)'s job is running." }
            else if let stuck { reason = "Waiting for the work slot, which earlier work still holds: " + stuck.reason }
            else if !everything.isEmpty { reason = "Waiting for the work slot." }
            else { reason = nil }
            if card.waiting != reason { update(card.id, in: conversationID) { $0.waiting = reason.map { limitedUTF16($0, to: 400) } } }
        }
        for card in cards where card.isEnded || card.physicalHold != nil {
            let hold = card.operationID.flatMap { operation in held.first { $0.operationID == operation } }
            update(card.id, in: conversationID) { card in
                card.physicalChecked = true
                card.physicalHold = hold.map { limitedUTF16($0.reason, to: 400) }
            }
        }
        store?.saveSoon()
    }

    // MARK: Card storage
    private func card(_ job: UUID, in conversationID: UUID) -> BackgroundJobCard? {
        store?.savedConversation(conversationID)?.backgroundJobs?.first { $0.id == job }
    }
    private func update(_ job: UUID, in conversationID: UUID, _ change: (inout BackgroundJobCard) -> Void) {
        store?.updateConversation(conversationID) { room in
            guard let index = room.backgroundJobs?.firstIndex(where: { $0.id == job }) else { return }
            change(&room.backgroundJobs![index])
        }
    }
    static func describe(_ error: Error) -> String {
        switch error {
        case BackgroundWorkError.busy: return "The work queue is full. Try again when a job finishes."
        case BackgroundWorkError.unavailable: return "The work host isn't available for this conversation."
        case BackgroundWorkError.reconciliationRequired: return "This job's identity was already used; it needs review."
        case BackgroundWorkError.invalidInput: return "The work request was invalid."
        case BackgroundWorkError.storage: return "The work host couldn't save its record."
        case HostExecutionCoordinator.Failure.permissionChanged: return "Permissions changed, so the work host refused it."
        case HostExecutionCoordinator.Failure.queueFull: return "Too many jobs are waiting for the work slot."
        default: return NativeBuilder.scrub(error.localizedDescription)
        }
    }
}

private extension BackgroundJobCard.Phase {
    var isEndedPhase: Bool { [.completed, .failed, .needsReview].contains(self) }
}
