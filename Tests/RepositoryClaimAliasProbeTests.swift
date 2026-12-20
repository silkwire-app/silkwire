import Foundation
import Darwin

@main struct RepositoryClaimAliasProbeTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Silkwire-AliasProbe-" + UUID().uuidString)
        let nested = root.appendingPathComponent("src"), clone = root.appendingPathComponent("clone")
        for path in [nested,clone] {try FileManager.default.createDirectory(at:path,withIntermediateDirectories:true)}
        let claims = RepositoryClaims(root:root.appendingPathComponent("claims"))
        // A clone copies the canonical Git repository, even if the selected
        // source grant was a subfolder. Its own root must not inherit that prefix.
        try claims.alias(clone,source:.init(repository:"synthetic-original",root:root.path,scopeRoot:nested.path,prefix:"src"))
        let values = try claims.transaction {$0.aliasPrefixes ?? [:]}
        let correct = values.values.allSatisfy {$0.isEmpty} && values.count == 1
        print("\(correct ? "PASS" : "FAIL") canonical clone-root mapping from a nested grant: \(values.values.sorted())")
        exit(correct ? 0 : 1)
    }
}
