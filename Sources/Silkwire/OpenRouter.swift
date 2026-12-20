import Foundation

struct OpenRouterSeat: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var job: String
    var model: String
    var searchHold: String?
    /// What this teammate's model accepts as input, as OpenRouter's models list reported it
    /// (openrouter-images-1). Never guessed from the model's name: nil until the list was read.
    var inputs: ModelInputs?
    /// Names this teammate had before a rename (teammate-names-1). Room messages are stored under
    /// the name the teammate had when it wrote them, so these stay its own and no other teammate
    /// may take them. Nil in libraries saved before Beta 15.
    var authorAliases: [String]?
    struct ModelInputs: Codable, Equatable {
        /// The model the list was read for; a different model makes this unknown again.
        var model: String
        var modalities: [String]
        var checkedAt: Date
    }
    /// Whether pictures can go to this teammate's current model.
    var pictures: OpenRouterPictures {
        guard let inputs, inputs.model == model else { return .unchecked }
        return inputs.modalities.contains("image") ? .accepted : .refused
    }
    /// The one status line about chat, in the room, the Teammates list and the setup sheet.
    static let chatStatus = "Chat is on · pay per use. Each reply shows the tokens and cost OpenRouter reports."
    /// The line's old name. The setup sheet and Teammates list (restyled in parallel) still read it.
    static var sendingOff: String { chatStatus }
    var agent: String { "openrouter-" + id.uuidString.lowercased() }
    static func owns(_ agent: String?) -> Bool { agent?.hasPrefix("openrouter-") == true }
}

/// Can an OpenRouter teammate's model see pictures? Read from OpenRouter's models list only.
enum OpenRouterPictures: Equatable { case accepted, refused, unchecked }

struct OpenRouterReceipt: Codable, Equatable {
    var model: String?
    var usage: Usage?
    var promptID: UUID?
    var retryOf: UUID?
    var searchBlock: String?
    static let searched = "Blocked: used web search"
    static let unverified = "Blocked: web search status unavailable"
    var costAndUsage: String { usage?.label ?? "Cost not reported" }
    struct Usage: Codable, Equatable {
        var prompt_tokens: Int?
        var completion_tokens: Int?
        struct ServerTools: Codable, Equatable { var web_search_requests: Int? }
        var server_tool_use: ServerTools?
        var cost: Decimal?
        var label: String {
            var parts: [String] = []
            if let prompt_tokens { parts.append("\(prompt_tokens) input tokens") }
            if let completion_tokens { parts.append("\(completion_tokens) output tokens") }
            if let cost {
                let digits = cost.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).precision(.fractionLength(0...8)))
                parts.append(cost > 0 && digits == "0" ? "<$0.00000001" : "$" + digits)
            } else { parts.append("Cost not reported") }
            return parts.joined(separator: " · ")
        }
    }
}

struct OpenRouterModel: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    struct Architecture: Decodable, Hashable { let input_modalities: [String]?; let output_modalities: [String]? }
    var architecture: Architecture?
    static func directChat(_ id: String) -> Bool {
        // Hosted routers can select other services. Online, search and research endpoints can
        // retrieve web content intrinsically, even when the caller supplies no tools.
        !id.hasPrefix("openrouter/") && !id.hasPrefix("perplexity/sonar")
            && !id.contains(":online") && !id.contains("deep-research") && !id.contains("search-preview")
            && !id.hasSuffix(":batch")
    }
    /// OpenRouter lists "image" among the model's input types.
    var acceptsImages: Bool { architecture?.input_modalities?.contains("image") == true }
    var textChat: Bool {
        architecture?.input_modalities?.contains("text") == true && architecture?.output_modalities?.contains("text") == true && Self.directChat(id)
    }
}

private final class OpenRouterRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor final class OpenRouterClient {
    // Plain chat requests: no web plugin, no tools, no ":online" model (directChat refuses those).
    private struct SetupRequest: Encodable {
        let model: String
        let messages = [["role": "user", "content": "Reply with the word ready."]]
        let max_tokens = 4
    }
    struct ChatLine: Codable, Equatable { let role: String; let content: String }
    /// One line on the wire. Only the last line (the message being answered) can carry
    /// pictures; they ride as standard image parts, base64 data URLs inside this request,
    /// never as text and never hosted anywhere else.
    private struct WireLine: Encodable {
        let line: ChatLine
        let images: [(mime: String, data: Data)]
        enum Keys: String, CodingKey { case role, content }
        func encode(to encoder: Encoder) throws {
            var out = encoder.container(keyedBy: Keys.self)
            try out.encode(line.role, forKey: .role)
            guard !images.isEmpty else { try out.encode(line.content, forKey: .content); return }
            var parts = out.nestedUnkeyedContainer(forKey: .content)
            if !line.content.isEmpty { try parts.encode(["type": "text", "text": line.content]) }
            for image in images {
                try parts.encode(ImagePart(url: "data:" + image.mime + ";base64," + image.data.base64EncodedString()))
            }
        }
        private struct ImagePart: Encodable {
            struct URLValue: Encodable { let url: String }
            let type = "image_url"
            let image_url: URLValue
            init(url: String) { image_url = URLValue(url: url) }
        }
    }
    private struct ChatRequest: Encodable {
        let model: String
        let messages: [WireLine]
        /// Usage accounting: asks OpenRouter to report tokens and cost with the reply.
        struct Accounting: Encodable { let include = true }
        let usage = Accounting()
    }
    struct ChatReply: Equatable {
        var text: String
        var receipt: OpenRouterReceipt
        var finishReason: String?
    }
    /// How a room request ended without a reply.
    enum ChatFailure: Error, Equatable {
        /// OpenRouter answered with an error, or the request never left: no reply exists.
        case notSent(String)
        /// It may have reached OpenRouter (timeout, dropped connection, unreadable answer).
        case unconfirmed(String)
    }
    private struct Catalog: Decodable { var data: [OpenRouterModel] }
    struct CheckResult {
        var model: String?
        var usage: OpenRouterReceipt.Usage?
        var searchCount: Int? { usage?.server_tool_use?.web_search_requests }
        var label: String {
            let searches = searchCount.map { "Web searches: " + String($0) } ?? "Search count not reported"
            return [searches, model ?? "Model not reported", usage?.label ?? "Cost not reported"].joined(separator: " · ")
        }
    }
    struct KeyUsage: Decodable {
        let limit: Decimal?
        let usage: Decimal
        var label: String {
            let ceiling = limit.map { "Limit $" + NSDecimalNumber(decimal: $0).stringValue } ?? "No key limit"
            return ceiling + " · used $" + NSDecimalNumber(decimal: usage).stringValue
        }
    }
    let session: URLSession
    /// How long a room request may take before it counts as unconfirmed.
    var replyTimeout: TimeInterval = 180
    private let redirects = OpenRouterRedirectPolicy()
    let readSecret: (UUID) throws -> String
    let writeSecret: (UUID, String) throws -> Void
    init(session: URLSession, read: @escaping (UUID) throws -> String, write: @escaping (UUID, String) throws -> Void) {
        self.session = session; readSecret = read; writeSecret = write
    }
    convenience init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        func vault(_ id: UUID) -> OpenClawKeychainStore {
            let access = OpenRouterKeychainAccess(bundleIdentifier: Bundle.main.bundleIdentifier,
                                                  preview: WorkspaceEnvironment.current.preview)
            return OpenClawKeychainStore(connectionID: id, service: access.service, authorized: { access.authorized })
        }
        self.init(session: URLSession(configuration: config), read: { id in
            guard let data = try vault(id).loadData(), let key = String(data: data, encoding: .utf8), !key.isEmpty else {
                throw nativeFailure("Enter this teammate’s OpenRouter key in Settings.")
            }
            return key
        }, write: { id, key in try vault(id).saveData(Data(key.utf8)) })
    }
    private func request(_ path: String, key: String) throws -> URLRequest {
        guard !key.isEmpty, !key.contains(where: { $0.isWhitespace || $0.isNewline }) else { throw nativeFailure("Enter a valid OpenRouter key.") }
        var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/" + path)!)
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        return req
    }
    private func check(_ response: URLResponse) throws {
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return
        case 401, 403: throw nativeFailure("OpenRouter rejected this key. Update it in Teammates.")
        case 400, 404, 503: throw nativeFailure("This model is unavailable. Choose another model or try again later.")
        case 402: throw nativeFailure("This OpenRouter account needs more credit.")
        case 429: throw nativeFailure("OpenRouter is busy. Try again in a moment.")
        default: throw nativeFailure("OpenRouter could not complete the request.")
        }
    }
    private func catalog(key: String) async throws -> [OpenRouterModel] {
        let request = try request("models/user", key: key)
        let (data, response) = try await session.data(for: request, delegate: redirects)
        try check(response)
        return try JSONDecoder().decode(Catalog.self, from: data).data
    }
    func models(key: String) async throws -> [OpenRouterModel] {
        try await catalog(key: key).filter {
            $0.textChat && !$0.id.contains(key) && !$0.name.contains(key)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    /// The input types OpenRouter's models list gives for this exact model id, or nil when the
    /// list doesn't include it. A read of the list only: nothing about any room is sent.
    func modelInputs(model: String, key: String) async throws -> [String]? {
        guard let entry = try await catalog(key: key).first(where: { $0.id == model }) else { return nil }
        return entry.architecture?.input_modalities ?? []
    }

    // The only generation endpoint. Its input cannot carry a draft, history or teammate job.
    func checkSetup(model: String, key: String) async throws -> CheckResult {
        guard !model.isEmpty, OpenRouterModel.directChat(model), !model.contains(key) else {
            throw nativeFailure("Choose a direct text chat model in Teammates.")
        }
        var req = try request("chat/completions", key: key)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(SetupRequest(model: model))
        let (data, response) = try await session.data(for: req, delegate: redirects)
        try check(response)
        struct Reply: Decodable {
            struct Choice: Decodable { let finish_reason: String? }
            let choices: [Choice]
            let model: String?
            let usage: OpenRouterReceipt.Usage?
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard let reason = reply.choices.first?.finish_reason, ["stop", "length"].contains(reason) else {
            throw nativeFailure("OpenRouter did not complete the setup check.")
        }
        // Provider text, error payloads and key labels never enter setup state.
        let safeModel = reply.model.flatMap { $0.isEmpty || $0.contains(key) ? nil : $0 }
        return CheckResult(model: safeModel, usage: reply.usage)
    }

    /// The same limits every teammate's pictures have: up to six per message, each at most
    /// 2 MB, 12 MB in all; PNG or JPEG only.
    static let maxImages = 6, maxImageBytes = Attachment.imageByteLimit, maxImageTotal = 12 * 1024 * 1024
    /// The pictures for one request, as private in-memory copies of their bytes, checked
    /// against the limits above and by their own bytes (not their names). Nil with a reason
    /// if any picture can't go; then nothing is sent.
    static func pictureCopies(_ attachments: [Attachment]) -> Result<[(mime: String, data: Data)], ChatFailure> {
        guard attachments.count <= maxImages else { return .failure(.notSent("Send up to \(maxImages) pictures at a time. Nothing was sent.")) }
        var total = 0, out: [(mime: String, data: Data)] = []
        for picture in attachments {
            guard let data = try? picture.readData(), !data.isEmpty else { return .failure(.notSent("Silkwire couldn't read \(picture.name). Nothing was sent.")) }
            total += data.count
            guard data.count <= maxImageBytes, total <= maxImageTotal else { return .failure(.notSent("The pictures are over the 2 MB each, 12 MB total limit. Nothing was sent.")) }
            let png = data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), jpeg = data.starts(with: [0xFF, 0xD8, 0xFF])
            guard png || jpeg else { return .failure(.notSent("\(picture.name) isn't a PNG or JPEG picture. Nothing was sent.")) }
            out.append((png ? "image/png" : "image/jpeg", data))
        }
        return .success(out)
    }

    /// One plain chat request, sent once. Never retried here: a retry is always the person's click.
    /// Pictures go only on the current user message, which can precede tool results.
    func chat(model: String, messages: [ChatLine], images: [Attachment] = [], imageLine: Int? = nil, key: String) async throws(ChatFailure) -> ChatReply {
        guard !model.isEmpty, OpenRouterModel.directChat(model), !model.contains(key) else {
            throw .notSent("Choose a direct text chat model in Teammates.")
        }
        let pictures: [(mime: String, data: Data)]
        switch Self.pictureCopies(images) { case .success(let copies): pictures = copies; case .failure(let why): throw why }
        let inputIndex = imageLine ?? messages.count - 1
        guard pictures.isEmpty || (messages.indices.contains(inputIndex) && messages[inputIndex].role == "user") else { throw .notSent("Silkwire couldn't prepare this turn. Nothing was sent.") }
        let wire = messages.enumerated().map { index, line in
            WireLine(line: line, images: index == inputIndex ? pictures : [])
        }
        var req: URLRequest
        do {
            req = try request("chat/completions", key: key)
            let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
            req.httpBody = try encoder.encode(ChatRequest(model: model, messages: wire))
        } catch { throw .notSent(Self.problem(error)) }
        req.httpMethod = "POST"
        req.timeoutInterval = replyTimeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: req, delegate: redirects) }
        catch { throw Self.transportFailure(error) }
        do { try check(response) } catch { throw .notSent(Self.problem(error)) }
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
                let finish_reason: String?
            }
            struct Failure: Decodable {}
            let choices: [Choice]?
            let model: String?
            let usage: OpenRouterReceipt.Usage?
            let error: Failure?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw .unconfirmed("OpenRouter's answer couldn't be read, so this may or may not have been delivered.")
        }
        // Provider text in errors never reaches the room; only these fixed sentences do.
        if reply.error != nil { throw .notSent("OpenRouter could not complete the request.") }
        let receipt = OpenRouterReceipt(model: reply.model.flatMap { $0.isEmpty || $0.contains(key) ? nil : $0 }, usage: reply.usage)
        let text = (reply.choices?.first?.message?.content ?? "").replacingOccurrences(of: key, with: "[redacted]")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .notSent("The model sent back no text. " + receipt.costAndUsage + ".")
        }
        return ChatReply(text: text, receipt: receipt, finishReason: reply.choices?.first?.finish_reason)
    }
    /// Only failures that happen before anything can reach OpenRouter count as not sent.
    static func transportFailure(_ error: Error) -> ChatFailure {
        let never: Set<URLError.Code> = [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
                                         .internationalRoamingOff, .dataNotAllowed, .badURL, .unsupportedURL,
                                         .appTransportSecurityRequiresSecureConnection]
        if let code = (error as? URLError)?.code, never.contains(code) { return .notSent("Couldn't reach OpenRouter. Nothing was sent.") }
        if (error as? URLError)?.code == .timedOut { return .unconfirmed("OpenRouter didn't answer in time. It may have received this message.") }
        return .unconfirmed("The connection to OpenRouter ended before a reply. It may have received this message.")
    }

    func keyUsage(key: String) async throws -> KeyUsage {
        struct Envelope: Decodable { let data: KeyUsage }
        let req = try request("key", key: key)
        let (data, response) = try await session.data(for: req, delegate: redirects)
        try check(response)
        return try JSONDecoder().decode(Envelope.self, from: data).data
    }

    static func problem(_ error: Error) -> String {
        (error as NSError).domain == "Silkwire" ? error.localizedDescription : "Could not reach OpenRouter or read its response. Try again."
    }
}

extension Conversation {
    func openRouterRetryMessageID(for message: Message) -> UUID? {
        guard OpenRouterSeat.owns(focusedAgent), message.author == ReplyScroll.userAuthor,
              ["failed", "unconfirmed"].contains(message.state) else { return nil }
        return message.id
    }
}

extension ConversationStore {
    func openRouterSeat(_ id: String?) -> OpenRouterSeat? { preferences.openRouterSeats?.first { $0.agent == id } }

    func saveOpenRouterSetup(_ seat: OpenRouterSeat, replacementKey: String, createRoom: Bool) throws {
        try checkOpenRouterName(seat)
        let secret = try replacementKey.isEmpty ? openRouter.readSecret(seat.id) : replacementKey
        guard !secret.isEmpty, !secret.contains(where: { $0.isWhitespace }),
              ![seat.name, seat.job, seat.model].contains(where: { $0.contains(secret) || $0.contains("sk-or-") }) else {
            throw nativeFailure("Keep the OpenRouter key in the API key field.")
        }
        if !replacementKey.isEmpty { try openRouter.writeSecret(seat.id, secret) }
        try saveOpenRouterSeat(seat, createRoom: createRoom)
    }

    /// Can this one-on-one room send its draft to its OpenRouter teammate now?
    func canSendOpenRouter(_ id: UUID) -> Bool {
        guard storageError == nil, openRouterTurns[id] == nil, let room = savedConversation(id), !room.archived,
              let seat = openRouterSeat(room.focusedAgent), room.roomMembers == [seat.agent] else { return false }
        return !room.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// Why the room can't send right now, or nil.
    func openRouterBlockedReason(_ id: UUID) -> String? {
        if openRouterTurns[id] != nil { return "Waiting for the reply. Send again once it arrives." }
        return openRouterNotices[id]
    }

    /// Sends the draft, or with `retrying`, sends one kept message again; only ever on the
    /// person's click. One request per room at a time. The person's message stays in the room
    /// whatever happens: "sending", then "sent" (with the reply after it), "failed" (OpenRouter
    /// said no; nothing was generated) or "unconfirmed" (it may have been received). Nothing is
    /// ever resent by itself.
    func sendOpenRouter(in id: UUID, retrying messageID: UUID? = nil) {
        guard OpenRouterSeat.owns(savedConversation(id)?.focusedAgent) else { return }
        guard openRouterTurns[id] == nil else { openRouterNotices[id] = openRouterBlockedReason(id); return }
        guard storageError == nil, let room = savedConversation(id), !room.archived,
              let seat = openRouterSeat(room.focusedAgent), room.roomMembers == [seat.agent] else { return }
        guard OpenRouterModel.directChat(seat.model) else { openRouterNotices[id] = "Choose a direct text chat model in Teammates."; return }
        // One request per teammate at a time, shared rooms included (openrouter-citizens).
        guard openRouterBusy[seat.agent] == nil else { openRouterNotices[id] = "\(seat.name) is answering in another room. Send again once that reply arrives."; return }
        let input: Message, history: ArraySlice<Message>
        if let messageID {
            guard let row = room.messages.firstIndex(where: { room.openRouterRetryMessageID(for: $0) == messageID }) else { return }
            input = room.messages[row]; history = room.messages[..<row]
        } else {
            guard !room.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            // Pictures may go (openrouter-images-1); text files still can't.
            guard room.draftAttachments.allSatisfy(\.isImage) else { openRouterNotices[id] = OpenRouterTurn.fileRefusalNotice; return }
            input = Message(author: ReplyScroll.userAuthor, text: room.draft, state: "sending",
                            attachments: room.draftAttachments.isEmpty ? nil : room.draftAttachments)
            history = room.messages[...]
        }
        // Only the pictures on this message go, never earlier ones from the room's history.
        let pictures = (input.attachments ?? []).filter(\.isImage)
        let lines = Self.openRouterLines(seat: seat, history: history, input: input.text)
        let key: String
        do { key = try openRouter.readSecret(seat.id) } catch { openRouterNotices[id] = OpenRouterClient.problem(error); return }
        guard !key.isEmpty, !lines.contains(where: { $0.content.contains(key) }) else {
            openRouterNotices[id] = "Remove the OpenRouter key from the message or job."; return
        }
        openRouterNotices[id] = nil
        let inputID = input.id
        updateConversation(id) { room in
            if let row = room.messages.firstIndex(where: { $0.id == inputID }) {
                room.messages[row].state = "sending"; room.messages[row].detail = nil
            } else { room.messages.append(input); room.draft = ""; room.draftAttachments = [] }
        }
        guard save() else {
            updateConversation(id) { $0.messages = room.messages; $0.draft = room.draft; $0.draftAttachments = room.draftAttachments }
            openRouterNotices[id] = "This Mac couldn't save the room, so nothing was sent."
            return
        }
        let started = Date()
        openRouterBusy[seat.agent] = id
        openRouterTurns[id] = Task { [weak self] in
            let outcome: Result<OpenRouterClient.ChatReply, OpenRouterClient.ChatFailure>
            guard let client = self?.openRouter else { return }
            // The model's input types decide whether the pictures go; the text goes either way.
            var delivered: [Attachment] = [], leftOut: String?
            if !pictures.isEmpty, let self {
                let support = await self.openRouterPictures(seat)
                // Pictures go only to the model that was checked; a changed model gets none.
                if support == .accepted, self.openRouterSeat(seat.agent)?.model == seat.model { delivered = pictures }
                else if support == .accepted { leftOut = "\(seat.name)'s model changed while Silkwire checked, so the pictures weren't sent; \(seat.name) got the text." } else { leftOut = OpenRouterCitizen.picturesLeftOut(name: seat.name, support) }
            }
            if Task.isCancelled { outcome = .failure(.unconfirmed("Stopped.")) }
            else {
                do { outcome = .success(try await client.chat(model: seat.model, messages: lines, images: delivered, key: key)) }
                catch { outcome = .failure(error as? OpenRouterClient.ChatFailure ?? OpenRouterClient.transportFailure(error)) }
            }
            if self?.openRouterBusy[seat.agent] == id { self?.openRouterBusy[seat.agent] = nil }
            // Quitting cancels the request: the message stays "sending" on disk, and the next
            // launch marks it unconfirmed ("App closed before confirmation. Nothing was resent.").
            guard let self, !Task.isCancelled else { return }
            updateConversation(id) { room in
                guard let row = room.messages.firstIndex(where: { $0.id == inputID }) else { return }
                switch outcome {
                case .success(let reply):
                    room.messages[row].state = "sent"; room.messages[row].detail = nil
                    var answer = Message(author: seat.agent, text: reply.text, state: "completed")
                    answer.openRouterReceipt = reply.receipt
                    answer.openRouterReceipt?.promptID = inputID
                    answer.startedAt = started; answer.finishedAt = Date()
                    let notes = [leftOut, reply.finishReason == "length" ? "The reply stopped at the model's length limit." : nil].compactMap { $0 }
                    answer.detail = notes.isEmpty ? nil : notes.joined(separator: " ")
                    room.messages.insert(answer, at: row + 1)
                case .failure(.notSent(let why)):
                    room.messages[row].state = "failed"; room.messages[row].detail = why
                case .failure(.unconfirmed(let why)):
                    room.messages[row].state = "unconfirmed"; room.messages[row].detail = why + " Nothing was resent."
                }
            }
            switch outcome {
            case .success: openRouterNotices[id] = nil
            case .failure(.notSent(let why)): openRouterNotices[id] = why + " Your message is kept."
            case .failure(.unconfirmed): openRouterNotices[id] = "Delivery not confirmed. Your message is kept; Retry sends it again."
            }
            openRouterTurns[id] = nil
            save()
        }
    }

    /// The room context for one request: who the teammate is, then this room's delivered
    /// messages and replies (newest kept within a budget), then the message being sent. Nothing
    /// from other rooms, the project, About You or the team brief.
    static func openRouterLines(seat: OpenRouterSeat, history: ArraySlice<Message>, input: String,
                                budget: Int = 48_000) -> [OpenRouterClient.ChatLine] {
        var turns: [OpenRouterClient.ChatLine] = []
        for message in history where !message.text.isEmpty {
            if message.author == ReplyScroll.userAuthor, ["sent", "completed"].contains(message.state) {
                turns.append(.init(role: "user", content: message.text))
            } else if message.author == seat.agent, message.state == "completed" {
                turns.append(.init(role: "assistant", content: message.text))
            }
        }
        var left = budget - input.utf16.count, kept: [OpenRouterClient.ChatLine] = []
        for line in turns.reversed() {
            let size = line.content.utf16.count
            guard size <= left else { break }
            left -= size; kept.insert(line, at: 0)
        }
        let system = OpenRouterClient.ChatLine(role: "system", content: OpenRouterTurn.systemLine(seat))
        return [system] + kept + [.init(role: "user", content: input)]
    }
}
