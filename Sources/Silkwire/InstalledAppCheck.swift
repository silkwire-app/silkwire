import Foundation
import Darwin
import Security

/// COMPUTER checkApp: what is installed, without opening it. Reads the app's Info.plist and checks
/// its signature from outside. It never launches or changes the app, and never looks at its library.
/// A teammate names "stable" or "staging"; the places are fixed here.
enum InstalledAppCheck {
    static let choices = ["stable", "staging", "beta"]
    static func places(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: [URL]] {
        let shared = URL(fileURLWithPath: "/Applications"), own = home.appendingPathComponent("Applications")
        let stable = ["Silkwire"] + AskFirstPolicy.stableNames
        return ["staging": [shared.appendingPathComponent("Silkwire Staging.app")],
                // Silkwire Beta (app.silkwire.mac), under its current name.
                "beta": [shared.appendingPathComponent(AppEdition.beta.defaultDisplayName + ".app")],
                "stable": [own, shared].flatMap { folder in stable.map { folder.appendingPathComponent($0 + ".app") } }]
    }
    static func run(_ choice: String, places: [String: [URL]]) -> [String: Any] {
        let found = (places[choice] ?? []).compactMap(describe)
        return found.isEmpty ? ["app": choice, "installed": false] : ["app": choice, "installed": true, "apps": found]
    }
    private static func describe(_ app: URL) -> [String: Any]? {
        var info = stat()
        guard lstat(app.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        let name = app.deletingPathExtension().lastPathComponent
        let fd = open(app.path + "/Contents/Info.plist", O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return ["name": name, "signature": "unreadable"] }
        defer { close(fd) }
        var file = stat(), bytes = [UInt8](repeating: 0, count: 1 << 20)
        guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG, case let count = Darwin.read(fd, &bytes, bytes.count), count > 0,
              let plist = try? PropertyListSerialization.propertyList(from: Data(bytes.prefix(count)), format: nil) as? [String: Any] else { return ["name": name, "signature": "unreadable"] }
        func value(_ key: String, _ allowed: String) -> String {
            guard let text = plist[key] as? String, text.range(of: "^" + allowed + "$", options: .regularExpression) != nil else { return "unknown" }
            return text
        }
        return ["name": name, "version": value("CFBundleShortVersionString", "[0-9A-Za-z.+ -]{1,40}"), "build": value("CFBundleVersion", "[0-9A-Za-z.+-]{1,40}"),
                "revision": value("SilkwireGitRevision", "[0-9a-f]{7,40}"), "signature": signature(app)]
    }
    private static func signature(_ app: URL) -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return "unreadable" }
        let status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate), nil)
        if status == errSecCSUnsigned { return "not signed" }
        guard status == errSecSuccess else { return "not valid: the app was changed or damaged after it was signed" }
        var details: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess, let details = details as? [String: Any] else { return "valid" }
        let team = details[kSecCodeInfoTeamIdentifier as String] as? String
        return team == nil ? "valid, signed on a Mac without a developer identity (ad hoc)" : "valid, signed by a registered developer"
    }
}
