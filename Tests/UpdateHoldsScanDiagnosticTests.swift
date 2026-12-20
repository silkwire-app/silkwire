import Darwin
import Foundation

// Diagnostic only (round 4): how the install workload scan answers for an installer host that
// has exited and started nothing, scanned repeatedly. Run it on a quiet Mac and under load to
// see which verdicts appear, and why. Synthetic: the "installer" is a child of this process.

@main struct UpdateHoldsScanDiagnosticTests {
    static func main() async throws {
        setbuf(stdout, nil)
        let env = ProcessInfo.processInfo.environment
        if let out = env["SILKWIRE_SCAN_DIAG_CHILD"] {
            // The "installer": record lineage and identity, then exit having started nothing.
            let lineage = try StagingInstallWorkload.lineage()
            var marked = lineage
            marked.returnedWatermark = try StagingInstallWorkload.watermark().unique
            let token = try HostProcessToken.read(getpid())
            try JSONEncoder().encode(Record(lineage: marked, host: token)).write(to: URL(fileURLWithPath: out), options: .atomic)
            exit(0)
        }
        let scans = Int(env["SILKWIRE_SCAN_DIAG_SCANS"] ?? "") ?? 40
        let label = env["SILKWIRE_SCAN_DIAG_LABEL"] ?? "unlabelled"
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("scan-diag-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        var childEnv = env; childEnv["SILKWIRE_SCAN_DIAG_CHILD"] = out.path
        child.environment = childEnv
        try child.run(); child.waitUntilExit()
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: out))
        let scope = StagingInstallWorkload.Scope(host: record.host, lineage: record.lineage, tag: UUID().uuidString, hostAlive: false)
        let clock = ContinuousClock()
        var counts: [String: Int] = [:]
        print("label \(label): \(scans) scans of an exited installer host that started nothing")
        for i in 1...scans {
            let started = clock.now
            let verdict = await StagingInstallWorkload().verify(scope)
            let took = clock.now - started
            let kind: String, text: String
            switch verdict {
            case .ended: kind = "ended"; text = ""
            case .survivors(let list): kind = "survivors"; text = list.map(\.text).joined(separator: "; ")
            case .unprovable(let why): kind = "unprovable"; text = why
            }
            counts[kind, default: 0] += 1
            print("scan \(i) \(kind) \(String(format: "%.3f", Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18)) s \(text.prefix(400))")
        }
        print("label \(label) totals: " + counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
    }
    struct Record: Codable { let lineage: StagingInstallWorkload.Lineage; let host: HostProcessToken }
}
