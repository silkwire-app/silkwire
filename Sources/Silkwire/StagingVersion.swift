import Foundation

/// Date-based version labels (Jason's choice): the day and time a build was made,
/// to the second, e.g. 2026.10.26.171458. A build's name comes only from the build
/// itself, so it doesn't change with what else is listed, and later builds sort later.
/// Builds made before builds recorded their time show as "Earlier build" with their code.
enum StagingVersion {
    static func day(_ date: Date) -> String {
        let format = DateFormatter(); format.locale = Locale(identifier: "en_US_POSIX"); format.dateFormat = "yyyy.MM.dd"
        return format.string(from: date)
    }
    static func name(_ date: Date) -> String {
        let format = DateFormatter(); format.locale = Locale(identifier: "en_US_POSIX"); format.dateFormat = "yyyy.MM.dd.HHmmss"
        return format.string(from: date)
    }
    /// Labels keyed by each build's content fingerprint, so an installed copy, its
    /// candidate and its backup all share one label. Two different builds from the very
    /// same second are told apart by their own fingerprints, in any list order.
    static func labels(_ identities: [StagingInstaller.Identity]) -> [String: String] {
        var labels: [String: String] = [:], sameSecond: [String: Set<String>] = [:]
        let dated = identities.compactMap { identity in identity.builtAt.map { (identity, $0) } }.sorted { $0.1 < $1.1 }
        for (identity, builtAt) in dated { sameSecond[name(builtAt), default: []].insert(identity.manifestSHA256) }
        for (identity, builtAt) in dated where labels[identity.manifestSHA256] == nil {
            let base = name(builtAt)
            labels[identity.manifestSHA256] = sameSecond[base]?.count == 1 ? base : base + "-" + identity.manifestSHA256.prefix(4)
        }
        return labels
    }
    static func label(_ identity: StagingInstaller.Identity, in labels: [String: String]) -> String {
        labels[identity.manifestSHA256] ?? "Earlier build \(identity.shortRevision)"
    }
    static func builtText(_ identity: StagingInstaller.Identity) -> String? {
        identity.builtAt.map { "built " + $0.formatted(date: .abbreviated, time: .shortened) }
    }
}
