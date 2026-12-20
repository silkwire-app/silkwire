import Foundation

/// One budget per original room request, shared by every branch of its background work.
struct BackgroundJobChain: Codable, Equatable {
    static let automaticLimit = 3
    struct Link: Codable, Equatable, Sendable {
        let root: String
        let segment: String
    }
    struct Pause: Codable, Equatable {
        let job: UUID
        let receipt: String
        var at = Date()
    }

    struct Choice: Equatable, Identifiable {
        let id: UUID
        let title: String
    }

    let original: String?
    var segment: String
    var automaticJobs: [UUID] = []
    var pause: Pause?
    var atLimit: Bool { automaticJobs.count >= Self.automaticLimit }

    static func isContinue(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Continue") == .orderedSame
    }
}

extension Conversation {
    func backgroundLink(for request: String) -> BackgroundJobChain.Link {
        var current = request
        var visited = Set<String>()
        while visited.insert(current).inserted {
            if let parent = backgroundJobs?.first(where: { $0.id.uuidString.lowercased() == current }) {
                if let link = parent.continuation { return link }
                current = parent.originRequestID
            } else if let rounds, rounds.messageID != current, rounds.owns(current) {
                current = rounds.messageID
            } else {
                break
            }
        }
        return .init(root: current, segment: current)
    }

    func backgroundLink(for card: BackgroundJobCard) -> BackgroundJobChain.Link {
        card.continuation ?? backgroundLink(for: card.originRequestID)
    }

    func backgroundChain(for link: BackgroundJobChain.Link) -> BackgroundJobChain {
        if let saved = backgroundJobChains?[link.root] { return saved }
        // Older cards had no budget field, but reserved turns still name their host job.
        let cards = Dictionary((backgroundJobs ?? []).map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UUID>()
        let prior = messages.compactMap { message -> UUID? in
            guard message.author == "Silkwire", message.detail == BackgroundJobText.followUpDetail,
                  let request = message.requestId, let card = cards[request],
                  backgroundLink(for: card).root == link.root, seen.insert(card.id).inserted else { return nil }
            return card.id
        }
        return BackgroundJobChain(original: messages.first { $0.requestId == link.root && $0.author == ReplyScroll.userAuthor }
            .map { limitedUTF16($0.text, to: 3000) }, segment: link.root,
            automaticJobs: Array(prior.prefix(BackgroundJobChain.automaticLimit)))
    }

    mutating func saveBackgroundChain(_ chain: BackgroundJobChain, root: String) {
        var chains = backgroundJobChains ?? [:]
        chains[root] = chain
        backgroundJobChains = chains
    }

    var pausedBackgroundJobs: [(root: String, chain: BackgroundJobChain, pause: BackgroundJobChain.Pause)] {
        (backgroundJobChains ?? [:]).compactMap { root, chain in
            chain.pause.map { (root: root, chain: chain, pause: $0) }
        }.sorted {
            if $0.pause.at != $1.pause.at { return $0.pause.at > $1.pause.at }
            return $0.root < $1.root
        }
    }

    var backgroundJobChoices: [BackgroundJobChain.Choice] {
        pausedBackgroundJobs.compactMap { task in
            backgroundJobs?.first { $0.id == task.pause.job }.map { .init(id: $0.id, title: $0.title) }
        }
    }

    func backgroundJobChoices(for message: Message) -> [BackgroundJobChain.Choice] {
        switch message.detail {
        case BackgroundJobText.limitDetail:
            guard let request = message.requestId, request.hasPrefix("paused-"),
                  let id = UUID(uuidString: String(request.dropFirst("paused-".count))) else { return [] }
            return backgroundJobChoices.filter { $0.id == id }
        case BackgroundJobText.chooserDetail:
            return backgroundJobChoices.filter { message.backgroundJobChoices?.contains($0.id) == true }
        default: return []
        }
    }

    func holdsPausedBackgroundWorkspace(_ workspace: UUID) -> Bool {
        (backgroundJobs ?? []).contains { card in
            card.workspaceID == workspace && backgroundJobChains?[backgroundLink(for: card).root]?.pause != nil
        }
    }
}
