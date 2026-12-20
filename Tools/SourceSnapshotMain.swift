import Foundation

@main struct SourceSnapshotMain {
    static func main() throws {
        guard CommandLine.arguments.count == 5 else { throw SourceSnapshot.failure() }
        let args = CommandLine.arguments
        let (archive, manifest) = try SourceSnapshot.create(root: URL(fileURLWithPath: args[1]), revision: args[2], expectedDigest: args[3])
        let directory = URL(fileURLWithPath: args[4])
        try archive.write(to: directory.appendingPathComponent("source.snapshot.json"), options: .atomic)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(manifest).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
    }
}
