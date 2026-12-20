import SwiftUI

/// No network or Keychain operation happens on appearance, Save, or selection.
/// `only == nil` shows just "Add a remote teammate"; an agent id shows that teammate's card.
struct RemoteOpenClawConnectionsView: View {
    @ObservedObject var store: ConversationStore
    var only: String? = nil
    /// Settings › Teammates shows the account parts only; room membership lives in the Team panel.
    var inSettings = false
    @State private var name = ""
    @State private var host = ""
    @State private var user = "openclaw"
    @State private var port = "18790"
    @State private var key = ""
    @State private var hosts = ""
    @State private var error = ""
    @State private var personalEndpoint = ""
    var body: some View {
        if let only {
            ForEach(RemoteOpenClawCatalog.records.filter { $0.agent == only }) { connection in
                RemoteOpenClawConnectionCard(store: store, connection: connection, inSettings: inSettings)
            }
        } else {
            DisclosureGroup("Add a remote teammate") {
                VStack(spacing: 8) {
                    TextField("Teammate name", text: $name)
                    if !store.environment.remoteTest {
                        TextField("Managed Tailscale Serve HTTPS address", text: $personalEndpoint)
                    } else {
                    TextField("Home-network or Tailscale IPv4 address", text: $host)
                    TextField("SSH user", text: $user)
                    TextField("Local tunnel port (separate from the local OpenClaw’s 18789)", text: $port)
                    TextField("Approved SSH private-key path", text: $key)
                    TextField("Verified known-hosts file path", text: $hosts)
                    }
                    Text("Saving doesn’t connect. Each teammate gets its own sign-in and private conversation.").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    Button(store.environment.remoteTest ? "Save connection and create private conversation" : "Save connection") {
                        do {
                            guard let number = Int(port) else { throw nativeFailure("Enter a valid local port.") }
                            var value = RemoteOpenClawConnection(name: name, host: host, user: user, localPort: number, privateKeyPath: key, knownHostsPath: hosts)
                            if !store.environment.remoteTest {
                                value.host = ""; value.user = ""; value.localPort = 0; value.privateKeyPath = ""; value.knownHostsPath = ""
                                value.personalEndpoint = try RemoteOpenClawPersonalEndpoint(personalEndpoint).url.absoluteString
                            }
                            try store.addRemoteConnection(value); error = ""; name = ""; port = String(number + 1)
                        } catch { self.error = error.localizedDescription }
                    }.disabled(!store.everyRoomIdle)
                    if !error.isEmpty { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                }.textFieldStyle(.roundedBorder).padding(.top, 8)
            }.padding(14).background(SilkwireTheme.wash(0.025), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

private struct RemoteOpenClawConnectionCard: View {
    @ObservedObject var store: ConversationStore
    let connection: RemoteOpenClawConnection
    var inSettings = false
    @State private var gatewayToken = ""
    @State private var consent = false
    @State private var confirmingRemove = false
    @State private var error = ""
    @State private var personalAddress = ""
    @State private var approvePersonalAddress = false
    private var personalSignIn: Bool { connection.personalEndpoint != nil }
    private var connected: Bool { store.seats[connection.agent]?.state == "connected" }
    private var inFlight: Bool { store.seats[connection.agent]?.state == "connecting" }
    private var inRoom: Bool { store.roomParticipants.contains(connection.agent) }
    private var verifiedProfileName: String? { (try? RemoteOpenClawRuntimes.runtime(connection, privateTest: store.environment.remoteTest))?.verifiedProfileName }
    private var savedDeviceCredential: Bool {
        (try? RemoteOpenClawRuntimes.runtime(connection, privateTest: store.environment.remoteTest).hasSavedDeviceCredential) == true
    }
    /// The full approval wording stays available under Details; the visible label keeps every consequence in plain words.
    private var fullApproval: String {
        personalSignIn ? "I approve this live Tailscale connection and Keychain access for this app’s device identity and verified profile binding." : "I approve this live connection, use of the Gateway token, and Keychain access for its device identity and issued device token."
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(connected ? Color.green : Color.secondary.opacity(0.45)).frame(width: 8, height: 8)
                Text(connection.name).font(.headline).lineLimit(1)
                Text("OpenClaw").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text(inFlight ? "Connecting…" : connected ? "Connected" : "Not connected").font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            if let message = store.seats[connection.agent]?.message, !message.isEmpty, message != "Not connected" {
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if !connected, let runtime = try? RemoteOpenClawRuntimes.runtime(connection, privateTest: store.environment.remoteTest) {
                Text(runtime.savedSignIn.label).font(.caption).foregroundStyle(.secondary)
            }
            if !connected && store.seats[connection.agent]?.message.contains("AUTH_TOKEN_MISMATCH") == true {
                Text("\(connection.name)’s Gateway rejected this token. Replace it with the current Gateway token, then reconnect. No chat message was sent.").font(.caption).foregroundStyle(.orange)
            }
            if !personalSignIn {
                SecureField("Gateway token for first pairing (leave blank after pairing)", text: $gatewayToken)
                    .textFieldStyle(.roundedBorder).disabled(!consent)
                if savedDeviceCredential {
                    Label("Paired with a saved device token.", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                } else if !gatewayToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Label("Token entered for pairing.", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle(personalSignIn ? "Allow this connection and keep its sign-in in Keychain" : "Allow this connection, use the Gateway token, and keep its sign-in in Keychain", isOn: $consent).font(.callout)
                    .help(fullApproval)
                Text(inSettings ? "Sends the conversation of each room \(connection.name) is in, including earlier history, to \(connection.name)’s Mac, where it’s kept. No shared memory, Project files or host tools." : "Sends this room’s conversation, including earlier history, to \(connection.name)’s Mac, where it’s kept. No shared memory, Project files or host tools.").font(.caption).foregroundStyle(.secondary)
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(SilkwireTheme.wash(0.03), in: RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 8) {
                Button(inFlight ? "Connecting…" : connected ? "Connected" : (store.conversation.identities[connection.agent] == nil ? "Connect" : "Reconnect")) {
                    do {
                        let runtime = try RemoteOpenClawRuntimes.runtime(connection, privateTest: store.environment.remoteTest)
                        try store.openRemoteConversation(runtime, gatewayToken: gatewayToken)
                        error = ""
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).filledControl()
                .disabled(inFlight || connected || !consent || !store.canChangeConversation || (!store.environment.remoteTest && !inRoom))
                if !store.environment.remoteTest && !inSettings {
                    Button(inRoom ? "Remove from this room" : "Add to this room") {
                        do { try store.setRemoteRoomMember(connection.agent, included: !inRoom); error = "" }
                        catch { self.error = error.localizedDescription }
                    }.disabled(!store.canChangeConversation || (store.conversation.focusedAgent != nil && store.conversation.focusedAgent != connection.agent))
                }
                Spacer()
                Button("Disconnect and lock") {
                    store.lockRemoteConnection(connection)
                    gatewayToken = ""; consent = false
                }.disabled(store.busy || store.connecting)
                .help("Disconnects and locks the saved sign-in. You’ll need to allow the connection again.")
                Button("Remove…", role: .destructive) { confirmingRemove = true }
                    .disabled(!store.everyRoomIdle)
                    .help("Remove this connection from Silkwire")
            }
            .alert("Remove \(connection.name)?", isPresented: $confirmingRemove) {
                Button("Remove", role: .destructive) {
                    do { try store.removeRemoteConnection(connection); gatewayToken = ""; consent = false; error = "" }
                    catch { self.error = error.localizedDescription }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the connection from Silkwire and from every room’s recipients. Past messages stay in their rooms. \(connection.name) itself, its Mac and its account aren’t changed.")
            }
            if !consent && !connected { Text("Turn on Allow to connect.").font(.caption).foregroundStyle(.secondary) }
            else if !store.environment.remoteTest && !inRoom { Text(inSettings ? "Add \(connection.name) to a room from its Team panel, then connect." : "Add \(connection.name) to this room to connect here.").font(.caption).foregroundStyle(.secondary) }
            if !connected && !error.isEmpty { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            DisclosureGroup("Details") {
                VStack(alignment: .leading, spacing: 6) {
                    if connected || inFlight {
                        Button("Reconnect \(connection.name) only") {
                            store.reconnectMember(connection.agent, forceConnectedRemote: true)
                        }
                        .disabled(!store.canForceRemoteRecovery(connection.agent))
                    }
                    if let endpoint = connection.personalEndpoint {
                        Text("Personal sign-in through Tailscale · " + endpoint).textSelection(.enabled)
                        Text("Your Tailscale identity authenticates this connection. Gateway tokens are not sent. Your signed device and separate conversation are retained.")
                        if let verifiedProfileName {
                            Label("Personal identity verified: " + verifiedProfileName, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else { Text("Personal identity has not been checked on this connection.") }
                    } else {
                        Text("\(connection.user)@\(connection.host) · local port \(connection.localPort)")
                        Text("SSH key: " + connection.privateKeyPath).textSelection(.enabled)
                        Text("Host keys: " + connection.knownHostsPath).textSelection(.enabled)
                        Text("The Gateway token is used in memory for pairing. Only this connection’s device identity and issued device token are saved in Keychain.")
                    }
                    Text("Allow means: " + fullApproval)
                    Text("Requested permission: operator.sessions.write. A different person, authentication method, or permission set stops the connection.")
                    if connected { Text("Granted: operator.sessions.write · signed device connection").foregroundStyle(.green) }
                    if !connected { Text("If pairing is required, approve only the request ID shown here on the remote Mac, then reconnect.") }
                    if !personalSignIn {
                        DisclosureGroup("Set up personal sign-in with Tailscale Serve") {
                            VStack(alignment: .leading, spacing: 8) {
                                TextField("Managed Serve HTTPS address", text: $personalAddress).textFieldStyle(.roundedBorder)
                                Toggle("I verified this is the same Gateway’s managed Serve address.", isOn: $approvePersonalAddress)
                                Text("Saving closes this app’s connections. It preserves the signed device and conversation, and does not connect or change the remote Mac.")
                                Button("Save personal sign-in address") {
                                    do {
                                        try store.configureRemotePersonalSignIn(connection, address: personalAddress)
                                        gatewayToken = ""; consent = false; error = ""
                                    } catch { self.error = error.localizedDescription }
                                }.disabled(!approvePersonalAddress || !store.everyRoomIdle)
                            }.padding(.top, 8)
                        }
                    }
                }.font(.caption).foregroundStyle(.secondary).padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
            }.font(.callout)
        }.padding(14).background(SilkwireTheme.wash(0.025), in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: savedDeviceCredential) { _, saved in if saved { gatewayToken = "" } }
        .onDisappear { gatewayToken = "" }
    }
}

extension ConversationStore {
    func configureRemotePersonalSignIn(_ connection: RemoteOpenClawConnection, address: String) throws {
        guard environment.remoteConnectionsEnabled, everyRoomIdle else { throw nativeFailure("Wait for the private conversations to finish before changing sign-in.") }
        _ = try RemoteOpenClawPersonalEndpoint(address)
        guard save() else { throw nativeFailure("Could not save the private conversation.") }
        disconnect()
        try RemoteOpenClawCatalog.enablePersonalSignIn(id: connection.id, endpoint: address, in: directory)
        RemoteOpenClawRuntimes.forgetRuntime(connection.id, privateTest: environment.remoteTest)
        status = "Personal sign-in address saved. Review and approve the live connection when the remote Gateway is ready."
    }
    /// Removes a connection from Silkwire: disconnects and locks it, takes it out of every
    /// room's recipients, then forgets the record. Past messages stay in their rooms; the
    /// remote agent, its Mac and its account are untouched.
    func removeRemoteConnection(_ connection: RemoteOpenClawConnection) throws {
        guard environment.remoteConnectionsEnabled, everyRoomIdle else { throw nativeFailure("Wait for every conversation to finish before removing a connection.") }
        let agent = connection.agent
        // All or nothing (Codex): remember every room's recipients first, so any failure puts
        // them back and the connection stays exactly as it was.
        let rooms = Set(conversations.map(\.id)).union([conversation.id])
        let before = rooms.compactMap { id in savedConversation(id).map { (id, $0.remoteParticipants, $0.recipient) } }
        func restore() { for (id, members, recipient) in before { updateConversation(id) { $0.remoteParticipants = members; $0.recipient = recipient } } }
        for id in rooms {
            updateConversation(id) { room in
                if let members = room.remoteParticipants {
                    let kept = members.filter { $0 != agent }
                    room.remoteParticipants = kept.isEmpty ? nil : kept
                }
                if room.recipient == agent { room.recipient = "team" }
            }
        }
        guard save() else {
            restore()
            throw nativeFailure("Couldn't save the rooms, so nothing was removed. \(connection.name) is still in its rooms.")
        }
        do { try RemoteOpenClawCatalog.remove(id: connection.id, from: directory) } catch {
            restore()
            // The rooms were already saved without this teammate. Say so honestly if putting
            // them back on disk fails too (Codex): it's still listed, but not in its rooms.
            guard save() else {
                throw nativeFailure("Couldn't finish removing \(connection.name), and couldn't put the rooms back either. \(connection.name) is still listed but may be missing from some rooms; use Add to this room to restore it.")
            }
            throw nativeFailure("Couldn't update the connection list, so nothing was removed. \(connection.name) is still in its rooms.")
        }
        // Only once both are saved: disconnect, lock and forget it.
        lockRemoteConnection(connection)
        RemoteOpenClawRuntimes.forgetRuntime(connection.id, privateTest: environment.remoteTest)
        seats.removeValue(forKey: agent)
        connectionDetails.removeAll { $0.agent == agent }
        status = connection.name + " was removed from Silkwire. Past messages are kept."
    }
    func addRemoteConnection(_ connection: RemoteOpenClawConnection) throws {
        guard environment.remoteConnectionsEnabled, everyRoomIdle else { throw nativeFailure("Remote setup is available in \(AppEdition.appWord) while idle.") }
        try RemoteOpenClawCatalog.add(connection, to: directory)
        seats[connection.agent] = Seat()
        if !environment.remoteTest {
            status = "Connection saved. Add this teammate to individual rooms in Connections."
            return
        }
        var project = Project(); project.name = connection.name + " · private test"; project.participants = [connection.agent]
        guard createProject(project, conversationTitle: connection.name + " · connection test", reconnect: false) else { throw nativeFailure("Connection saved; the private conversation could not be created.") }
        conversation.focusedAgent = connection.agent; conversation.recipient = connection.agent
        conversation.markSession(with: connection.agent)
        guard save() else { throw nativeFailure("The private conversation could not be saved.") }
        status = "Connection settings saved. Approve the live test in Connections when ready."
    }
    func openRemoteConversation(_ runtime: RemoteOpenClawRuntime, gatewayToken: String?) throws {
        let connection = runtime.connection
        if connecting || seats[connection.agent]?.state == "connecting" { return }
        guard environment.remoteConnectionsEnabled, canChangeConversation else { throw nativeFailure("Wait for the current conversation to finish.") }
        if environment.remoteTest {
            guard let target = conversations.first(where: { $0.focusedAgent == connection.agent && !$0.archived }) else {
                throw nativeFailure("Create a separate conversation for this connection first.")
            }
            if target.id != conversation.id, !selectConversation(target.id, reconnect: false) {
                throw nativeFailure("Could not open the remote conversation.")
            }
        }
        guard roomParticipants.contains(connection.agent) else { throw nativeFailure("Add this teammate to this room first.") }
        guard hasDisconnectedSeat(connection.agent, in: conversation.id) else { return }
        runtime.authorize(gatewayToken: gatewayToken)
        retryTeammate(connection.agent, in: conversation.id)
    }
}
