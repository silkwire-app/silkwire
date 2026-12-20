import SwiftUI
import AppKit

/// Jason's "Install in Staging": identify a candidate, back up, install, confirm the
/// installed version, and restore a matched recovery point with one click.
struct StagingInstallView: View {
    @ObservedObject var store: ConversationStore
    @Environment(\.dismiss) private var dismiss
    struct Candidate: Identifiable {
        var id: String { identity.path }
        let identity: StagingInstaller.Identity
        let provenance: StagingInstaller.Provenance?
        /// The finished workspace's own summary, shown as "What's new".
        var whatsNew: String? = nil
    }
    private var installer: StagingInstaller { .forWorkspace(store.environment.library) }
    @State private var installed: StagingInstaller.Identity?
    @State private var candidates: [Candidate] = []
    @State private var backups: [StagingInstaller.Backup] = []
    @State private var selected: Candidate?
    @State private var working = false
    @State private var message = ""
    @State private var result: [String: Any]?
    @State private var showOlder = false
    @State private var loaded = false
    @State private var showAdvanced = false
    /// Set by Cancel while the install waits for running work; withdraws the request.
    @State private var cancelRequested = false
    @State private var waitingForLane = false
    /// Why an earlier install still holds the exclusive lane, from recovery.
    @State private var laneHeld = ""
    /// What holds the update up, checked before anything starts (UpdateBlockerCheck).
    @State private var blockerPanel: UpdateBlockerPanel?
    @State private var pendingProceed: (@MainActor () -> Void)?
    private var lane: StagingInstallLane { .application }
    /// Only app-and-library backups (with a recovery point) whose app verifies belong under Roll Back.
    private var rollbackBackups: [StagingInstaller.Backup] { backups.filter { $0.hasRecoveryPoint && $0.identity?.signatureValid == true } }
    private var versionLabels: [String: String] { StagingVersion.labels((installed.map { [$0] } ?? []) + candidates.map(\.identity) + backups.compactMap(\.identity)) }

    /// The chosen build as it is now. A rebuild at the same path must not keep offering
    /// the old identity, which the installer would refuse; one that's gone is dropped.
    /// `checked` belongs to `checkedPath`, the selection when Refresh began: a build
    /// chosen while Refresh was running is left alone.
    static func reselected(_ chosen: Candidate?, discovered: [Candidate], checkedPath: String?, checked: StagingInstaller.Identity?) -> Candidate? {
        guard let chosen else { return nil }
        if let fresh = discovered.first(where: { $0.id == chosen.id }) { return fresh }
        guard chosen.identity.path == checkedPath else { return chosen }
        guard chosen.provenance == nil, let checked else { return nil }
        return chosen.identity == checked ? chosen : Candidate(identity: checked, provenance: nil)
    }
    // One calm line first; the technical evidence lives under Advanced.
    @ViewBuilder private var headline: some View {
        if !loaded {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking for updates…").foregroundStyle(.secondary) }
        } else {
            // Update window 1: this sheet no longer offers builds. Updates come only from the Update
            // window's approved, checksum-verified loading-dock promotion; here a bundle is picked by hand.
            Text("Choose a Staging app under Advanced to install it by hand.").font(.callout).foregroundStyle(.secondary)
        }
        Text("Installs at \(installer.target.path). Silkwire backs up the current app and library before updating. Roll Back first shows the messages that would leave the app, and keeps the newer library.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if let latest = rollbackBackups.first(where: { $0.identity?.manifestSHA256 != installed?.manifestSHA256 }) {
            Button("Roll Back to Previous Build") { recover(latest) }.disabled(working || store.environment.agentTest)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Text("Silkwire Staging Updates").font(.title2.weight(.semibold)); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            headline
            // Versions, fingerprints, older builds and backups: still here, one click away.
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) { VStack(alignment: .leading, spacing: 14) {
            GroupBox("Installed now") {
                if let installed {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Running " + StagingVersion.label(installed, in: versionLabels)).font(.headline)
                        if let built = StagingVersion.builtText(installed) { Text(built).font(.caption).foregroundStyle(.secondary) }
                        DisclosureGroup("Details") { identityRows(installed) }.font(.caption)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                } else { Text(loaded ? "No Silkwire Staging app is installed at \(installer.target.path)." : "Checking…").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
            }
            GroupBox("Available updates") {
                VStack(alignment: .leading, spacing: 8) {
                    if candidates.isEmpty && loaded { Text("Choose a built Staging app to install it by hand.").font(.caption).foregroundStyle(.secondary) }
                    ForEach(Array(candidates.enumerated()).filter { showOlder || $0.offset < 3 }.map(\.element)) { candidate in
                        Button { selected = candidate } label: {
                            HStack {
                                Image(systemName: selected?.id == candidate.id ? "largecircle.fill.circle" : "circle")
                                Text(StagingVersion.label(candidate.identity, in: versionLabels)).font(.system(.body, design: .monospaced))
                                if candidate.id == candidates.first?.id { Text("Newest").font(.caption.weight(.semibold)).foregroundStyle(SilkwireTheme.stagingTint) }
                                if candidate.identity.manifestSHA256 == installed?.manifestSHA256 { Text("Installed").font(.caption).foregroundStyle(.secondary) }
                                Text(candidate.provenance.map { (names[$0.owner] ?? $0.owner) + (StagingVersion.builtText(candidate.identity).map { " · " + $0 } ?? "") } ?? URL(fileURLWithPath: candidate.identity.path).deletingLastPathComponent().lastPathComponent).foregroundStyle(.secondary)
                                Spacer()
                            }
                        }.buttonStyle(.plain)
                    }
                    if candidates.count > 3 { Button(showOlder ? "Hide older builds" : "Older builds (\(candidates.count - 3))") { showOlder.toggle() }.buttonStyle(.borderless).font(.caption) }
                    HStack { Button("Choose app…") { choose() }; Button("Refresh") { refresh() }; Spacer() }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let selected {
                GroupBox("Selected candidate") {
                    VStack(alignment: .leading, spacing: 6) {
                        identityRows(selected.identity)
                        if let provenance = selected.provenance {
                            Text("Workspace \(provenance.receiptID) · \(names[provenance.owner] ?? provenance.owner) · \(provenance.status)" + (provenance.headCommit.map { " · head \($0.prefix(12))" } ?? "")).font(.caption)
                            Label(provenance.detail, systemImage: provenance.builtFromHead == true ? "checkmark.seal" : "exclamationmark.triangle").font(.caption).foregroundStyle(provenance.builtFromHead == true ? Color.secondary : Color.orange)
                        }
                        if !selected.identity.signatureValid { Label("Code signature does not verify; it cannot be installed.", systemImage: "xmark.octagon").foregroundStyle(.red).font(.caption) }
                        Button("Try This Build") { install(selected) }.buttonStyle(.borderedProminent).disabled(working || store.environment.agentTest || !selected.identity.signatureValid || (store.environment.staging && !installer.isInstalledCopy(Bundle.main.bundleURL)))
                        if store.environment.staging && !installer.isInstalledCopy(Bundle.main.bundleURL) { Text("This Staging app isn't the copy in your Applications folder, so it can't update itself.").font(.caption).foregroundStyle(.orange) }
                    }
                }
            }
            if !rollbackBackups.isEmpty {
                GroupBox("Backups") {
                    ScrollView { VStack(alignment: .leading, spacing: 6) {
                        ForEach(rollbackBackups) { backup in
                            HStack {
                                Text(backup.identity?.shortRevision ?? "unreadable").font(.system(.caption, design: .monospaced))
                                Text(backup.path.deletingLastPathComponent().lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button("Roll Back") { recover(backup) }.disabled(working || backup.identity == nil || store.environment.agentTest)
                            }
                        }
                    } }.frame(maxHeight: 120)
                }
            }
            } }
            if let panel = blockerPanel { blockerBox(panel) }
            if working && loaded { HStack { ProgressView().controlSize(.small); if waitingForLane { Button("Cancel") { cancelRequested = true } } } }
            if loaded, !working, installer.hasInterruptedOperation { Text("An earlier Staging install or rollback was interrupted. The next install or rollback first puts back the app (and library) that were in place before it.").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if loaded, !working, !laneHeld.isEmpty { Text(laneHeld).font(.caption).foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled).foregroundStyle(result == nil ? Color.orange : Color.primary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(22).frame(width: 640)
        .onAppear { refresh() }
    }
    /// Whether a build's update helper understands `--checked`: its app says so in Info.plist
    /// (`SilkwireUpdateBlockerCheck`, set by Scripts/build.swift for Staging builds).
    static func helperKnowsChecks(_ helper: URL) -> Bool {
        let info = helper.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        guard let data = FileManager.default.contents(atPath: info.path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return (plist["SilkwireUpdateBlockerCheck"] as? Int) == 1
    }
    /// Each blocker by owner and task, whether it is still running, and only the buttons its
    /// evidence allows. Shown before the update starts.
    @ViewBuilder private func blockerBox(_ panel: UpdateBlockerPanel) -> some View {
        GroupBox("Before updating") {
            VStack(alignment: .leading, spacing: 8) {
                Text(panel.heading).font(.headline).fixedSize(horizontal: false, vertical: true)
                ForEach(panel.blockers, id: \.operationID) { blocker in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(blocker.title) — \(blocker.status)").font(.callout.weight(.medium))
                        Text(blocker.reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let note = panel.footnote { Text(note).font(.caption).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    ForEach(panel.actions, id: \.self) { action in
                        Button(action.rawValue) { decide(action) }.disabled(working)
                    }
                    Button("Cancel update") { blockerPanel = nil; pendingProceed = nil; message = "Update cancelled. Nothing was installed." }.disabled(working)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    /// Runs the blocker check first; `proceed` starts the update only once nothing blocks it,
    /// or once the person chooses Wait (the lane then waits, naming what it waits for).
    private func precheck(_ proceed: @escaping @MainActor () -> Void) {
        working = true; message = "Checking what could hold up the update…"; blockerPanel = nil
        Task { @MainActor in
            let blockers: [UpdateBlocker]
            // An interrupted install runs through its own recovery first; one lock deadline.
            do { blockers = try await HostRegistryLock.$deadline.withValue(RegistryLockDeadline()) { try await StagingUpdateGate.blockers(lane) } }
            catch { working = false; message = "Silkwire couldn't check its running work, so the update did not start. " + StagingInstallLane.describe(error); return }
            working = false; message = ""
            if blockers.isEmpty { proceed() } else { pendingProceed = proceed; blockerPanel = UpdateBlockerPanel(blockers: blockers, canStop: true) }
        }
    }
    private func decide(_ action: UpdateBlocker.Action) {
        guard let panel = blockerPanel, let proceed = pendingProceed else { return }
        let storage = lane.coordinator.storage, coordinator = lane.coordinator
        working = true
        Task { @MainActor in
            defer { working = false }
            switch action {
            case .wait:
                blockerPanel = nil; pendingProceed = nil; working = false; proceed(); return
            case .checkAgain:
                let remaining = (try? await StagingUpdateGate.blockers(lane)) ?? panel.blockers
                if remaining.isEmpty { blockerPanel = nil; pendingProceed = nil; working = false; proceed(); return }
                blockerPanel = UpdateBlockerPanel(blockers: remaining, canStop: true)
            case .clearAndContinue:
                let remaining = (try? await UpdateBlockerCheck.clearProvenStopped(storage)) ?? panel.blockers
                if remaining.isEmpty { blockerPanel = nil; pendingProceed = nil; working = false; proceed(); return }
                blockerPanel = UpdateBlockerPanel(blockers: remaining, canStop: true)
            case .stopAndContinue:
                var problems: [String] = []
                for blocker in panel.running {
                    message = "Stopping \(blocker.title) and waiting until its exit is confirmed…"
                    switch await coordinator.stopAndConfirm(blocker.operationID) {
                    case .exited: break
                    case .unconfirmed(let why): problems.append("\(blocker.title) stopped, but its exit wasn't confirmed: \(why)")
                    case .notOurs: problems.append("\(blocker.title) isn't running in this window, so it can't be stopped from here.")
                    case .timedOut: problems.append("\(blocker.title) hasn't confirmed that it exited yet.")
                    }
                }
                let remaining = (try? await UpdateBlockerCheck.clearProvenStopped(storage)) ?? panel.blockers
                if problems.isEmpty, remaining.isEmpty { message = ""; blockerPanel = nil; pendingProceed = nil; working = false; proceed(); return }
                message = (problems + ["The update did not start."]).joined(separator: " ")
                blockerPanel = remaining.isEmpty ? nil : UpdateBlockerPanel(blockers: remaining, canStop: true)
                if remaining.isEmpty { pendingProceed = nil }
            }
        }
    }
    @ViewBuilder private func identityRows(_ identity: StagingInstaller.Identity) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Revision \(identity.revision)").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Text("Source \(identity.sourceStatus)" + (identity.sourceDigest.isEmpty ? "" : " · digest \(identity.sourceDigest.prefix(16))…")).font(.caption)
            Text("Executable SHA-256 \(identity.executableSHA256.prefix(16))… · \(identity.fileCount) files · signature \(identity.signatureValid ? "verified" : "INVALID")").font(.caption).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func refresh() {
        let installer = installer
        working = true
        Task { @MainActor in
            let held = await lane.recoverInterrupted().compactMap { if case .retained(let id, let reason) = $0 { return lane.holdText(id) ?? reason }; return nil }
            laneHeld = held.isEmpty ? "" : held.joined(separator: " ") + " New work waits until then."
            if !held.isEmpty { lane.keepRecovering() }
        }
        let chosenPath = selected?.identity.path
        let chosenByHand = candidates.map(\.identity.path)
        Task.detached(priority: .userInitiated) {
            let current = installer.installed(), backups = installer.listBackups()
            let rechecked = chosenPath.flatMap { try? StagingInstaller.identify(URL(fileURLWithPath: $0)) }
            // Never scans team workspaces, handoffs or the loading dock: only bundles chosen by hand.
            let found: [Candidate] = chosenByHand.compactMap { path in (try? StagingInstaller.identify(URL(fileURLWithPath: path))).map { Candidate(identity: $0, provenance: nil) } }
            func builtAt(_ candidate: Candidate) -> Date { ((try? FileManager.default.attributesOfItem(atPath: candidate.identity.path))?[.modificationDate] as? Date) ?? .distantPast }
            // A build that fails its signature check can't be installed, so it isn't offered.
            let discovered = found.filter(\.identity.signatureValid).sorted { builtAt($0) > builtAt($1) }
            await MainActor.run {
                installed = current; self.backups = backups; candidates = discovered; working = false; loaded = true
                selected = Self.reselected(selected, discovered: discovered, checkedPath: chosenPath, checked: rechecked)
            }
        }
    }
    private func choose() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.canChooseFiles = true; panel.allowedContentTypes = [.applicationBundle]; panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { let candidate = Candidate(identity: try StagingInstaller.identify(url), provenance: nil); candidates.append(candidate); selected = candidate; message = ""; result = nil }
        catch { message = error.localizedDescription; result = nil }
    }
    private func install(_ candidate: Candidate) {
        guard !store.environment.agentTest else { return }
        precheck { performInstall(candidate) }
    }
    private func performInstall(_ candidate: Candidate) {
        if store.environment.staging { handOff(action: "install", app: URL(fileURLWithPath: candidate.identity.path), identity: candidate.identity); return }
        let installer = installer
        working = true; message = "Backing up and installing…"; result = nil
        Task { @MainActor in
            do {
                let source = URL(fileURLWithPath: candidate.identity.path)
                let receipt = try await runExclusive(.install) { try installer.install(candidate: source, reviewed: candidate.identity) }
                let confirmed = receipt["installed"] as? [String: Any]
                result = receipt; working = false
                message = "Installed and verified revision \(confirmed?["revision"] as? String ?? "?") (executable SHA-256 \((confirmed?["executableSHA256"] as? String ?? "").prefix(16))…, matches the candidate). Previous app kept at \(receipt["backup"] as? String ?? "— (none was installed)"). Receipt: \(receipt["receiptPath"] as? String ?? "")"
                refresh()
            } catch { working = false; result = nil; message = StagingInstallLane.describe(error); refresh() }
        }
    }
    private func recover(_ backup: StagingInstaller.Backup) {
        guard backup.identity != nil, !store.environment.agentTest else { return }
        precheck { performRecover(backup) }
    }
    private func performRecover(_ backup: StagingInstaller.Backup) {
        guard let identity = backup.identity else { return }
        let installer = installer
        let version = StagingVersion.label(identity, in: versionLabels)
        // Both libraries are read in full, which takes minutes on a large one, so never on the main thread.
        working = true; message = "Checking which messages would leave the app. This can take a few minutes…"; result = nil
        Task { @MainActor in
            let review: StagingInstaller.LibraryRecoveryReview
            do { review = try await Task.detached(priority: .userInitiated) { try installer.reviewLibraryRecovery(backup: backup) }.value }
            catch { working = false; message = error.localizedDescription; return }
            working = false; message = ""
            guard RollbackReviewAlert.ask(review, version: version) else { message = "You kept the current library. Nothing was changed."; return }
            goBack(to: backup, identity: identity, version: version, review: review)
        }
    }
    private func goBack(to backup: StagingInstaller.Backup, identity: StagingInstaller.Identity, version: String, review: StagingInstaller.LibraryRecoveryReview) {
        let installer = installer
        if store.environment.staging {
            handOff(action: "restore", app: backup.path, identity: identity, libraryApproval: review.fingerprint)
            return
        }
        working = true; message = "Restoring backup…"; result = nil
        Task { @MainActor in
            do {
                let receipt = try await runExclusive(.rollback) { try installer.recover(backup: backup, reviewed: identity, libraryApproval: review.fingerprint, askAgain: { RollbackReviewAlert.askFromInstaller($0, version: version) }) }
                result = receipt; working = false; message = "Restored revision \(identity.revision) and verified it. The replaced app was kept at \(receipt["retainedPrevious"] as? String ?? "— (none)")."; refresh()
            } catch { working = false; result = nil; message = StagingInstallLane.describe(error); refresh() }
        }
    }
    /// The installer call runs only inside the coordinator's exclusive lane: it waits for
    /// running jobs (Cancel withdraws), and new work waits while it runs.
    private func runExclusive(_ action: StagingInstallLane.Action, _ body: @escaping @Sendable () throws -> [String: Any]) async throws -> [String: Any] {
        cancelRequested = false; waitingForLane = true
        defer { waitingForLane = false }
        let box = try await lane.run(action, requester: store.conversation.id, resource: installer.applications,
                                     mayOperate: { !cancelRequested }, status: { text in
                                         message = text
                                         if text.hasPrefix("Running the Staging") { waitingForLane = false }
                                     }) { ReceiptBox(value: try body()) }
        return box.value
    }
    /// Staging cannot replace itself while open, so the helper installs after we exit.
    /// The helper first takes the exclusive lane under an operation we name; only once
    /// it HOLDS the lane (every running job has finished and none can start) do we save
    /// and quit. Until then running work continues, and Cancel withdraws the request.
    private func handOff(action: String, app: URL, identity: StagingInstaller.Identity, libraryApproval: String? = nil) {
        guard installer.isInstalledCopy(Bundle.main.bundleURL), !store.environment.agentTest, !working else { return }
        // The helper lives outside the app being replaced and waits for our exit.
        let helper = (action == "install" ? app : Bundle.main.bundleURL).appendingPathComponent("Contents/Helpers/silkwire-staging-installer")
        let operation = UUID()
        let job = Process(); job.executableURL = helper
        job.arguments = ["after-exit-" + action, String(getpid()), app.path, identity.manifestSHA256, "--exclusive-operation", operation.uuidString]
            // Only a helper that knows the blocker check accepts this; an older helper would
            // print usage (exit 2) and this app would say it can't update safely.
            + (StagingInstallView.helperKnowsChecks(helper) ? ["--checked"] : [])
        var environment = ProcessInfo.processInfo.environment
        environment["SILKWIRE_LIBRARY_RESTORE_APPROVAL"] = libraryApproval
        #if SILKWIRE_UPDATER_TEST
        if let fixture = StagingInstaller.testInstallContext {
            environment["SILKWIRE_TEST_INSTALL_ROOT"] = fixture.applications.deletingLastPathComponent().path
        }
        #endif
        job.environment = environment
        do {
            guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw nativeFailure("This build has no update helper. Use the delivered Try This Build app after quitting Staging.") }
            try job.run()
        } catch { message = error.localizedDescription; return }
        working = true; waitingForLane = true; cancelRequested = false; result = nil
        message = "Waiting for running Silkwire work to finish before updating. Running work is never stopped for an update."
        Task { @MainActor in
            defer { waitingForLane = false }
            while true {
                if !job.isRunning {
                    working = false
                    message = job.terminationStatus == 2
                        ? "That build's update helper predates exclusive installs, so it cannot update safely while work may run. Nothing was installed; use the delivered Try This Build app."
                        : "The update helper stopped before it could start (exit \(job.terminationStatus)). Nothing was installed."
                    return
                }
                if cancelRequested {
                    job.terminate(); working = false; message = "Update cancelled. Nothing was installed."; return
                }
                if let state = try? await lane.coordinator.admissionState() {
                    if state.exclusiveHeld?.operationID == operation { break }
                    if let text = StagingInstallLane.waitingText(state, for: operation, action: action == "install" ? "update" : "rollback") { message = text }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            // The helper holds the lane: nothing runs and nothing new can start.
            // Say we're leaving before saving, so a helper that stops now can reopen us. If
            // it has already gone, stay open: nobody would be left to finish this.
            guard StagingHandoff.acknowledge(operation), job.isRunning else {
                StagingHandoff.clear(operation); job.terminate(); working = false
                message = "The update stopped before Staging closed. Nothing was installed."; return
            }
            message = "Saving and quitting so the update can install…"
            store.composerFlush?(); store.shutdown()
            guard store.storageError == nil else {
                StagingHandoff.revoke(operation); job.terminate(); working = false
                message = (store.storageError ?? "Could not save Staging.") + " The update was cancelled; nothing was installed."; return
            }
            await StagingQuit.quit { store.stagingInstallPresented = false }
        }
    }
}

/// Carries an installer receipt across the lane's joined task.
private struct ReceiptBox: @unchecked Sendable { let value: [String: Any] }
