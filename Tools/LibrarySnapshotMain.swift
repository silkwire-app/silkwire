import Foundation

/// Tiny local helper for seed-staging.swift, compiled from the same reader as the app.
/// No app runtime, providers, locks, migration or startup writes are linked here.
@main struct LibrarySnapshotMain {
    static func main() {
        do {
            guard CommandLine.arguments.count == 4 else { throw LibraryDatabase.Failure("Expected source library, snapshot output and receipt output.") }
            let snapshot = try LibrarySnapshot.read(library: URL(fileURLWithPath: CommandLine.arguments[1]))
            try snapshot.data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: [.withoutOverwriting])
            let receipt = ["sourceKind": snapshot.sourceKind, "sourceSHA256": snapshot.sourceSHA256]
            try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]).write(to: URL(fileURLWithPath: CommandLine.arguments[3]), options: [.withoutOverwriting])
        } catch {
            fputs("Library snapshot refused: \(error)\n", stderr)
            exit(1)
        }
    }
}
