import Foundation

/// A probe never runs a manifest, a package script, a build or a test.
struct BuildCheck: Codable {
    enum Outcome: String, Codable { case pass = "Pass", warning = "Warning", failed = "Failed" }
    struct Item: Codable {
        let action: String
        let title: String
        let outcome: Outcome
        let cause: BlockCause?
        let detail: String
    }
    var items: [Item] = []
    var base: String?
    var failure: BlockReason? {
        guard let item = items.first(where: { $0.outcome == .failed }) else { return nil }
        return BlockReason(item.cause ?? .unknown, item.detail)
    }
    mutating func add(_ action: String, _ title: String, _ message: String) {
        items.append(Item(action: action, title: title, outcome: .pass, cause: nil, detail: message))
    }
    mutating func fail(_ action: String, _ title: String, _ reason: BlockReason, optional: Bool = false) {
        items.append(Item(action: action, title: title, outcome: optional ? .warning : .failed, cause: reason.cause, detail: reason.sentence))
    }
    static func lines(_ receipt: [String: Any]) -> [String] {
        guard let report = receipt["preflight"] as? [String: Any], let checks = report["items"] as? [[String: Any]] else { return [] }
        return ["Pre-build check"] + checks.map { item in
            let cause = (item["cause"] as? String).map { " · " + $0 } ?? ""
            return "\(item["outcome"] ?? "") · \(item["title"] ?? "")\(cause) — \(item["detail"] ?? "")"
        }
    }
    static func reason(_ error: Error, during action: String) -> BlockReason {
        if let issue = error as? BlockReason { return issue }
        if BlockReason.denied(error) || error.localizedDescription == BlockReason.mac.sentence { return .mac }
        if action == "revision" { return .revision }
        if action == "source" {
            if error.localizedDescription.contains("uncommitted") {
                return BlockReason(.rule, "Silkwire needs a clean checkout. Save changes in a commit before checking again.")
            }
            return BlockReason(.unknown, "Silkwire could not read a clean Git source. Check the shared folder and repository path.")
        }
        if action == "workspace" { return BlockReason(.unknown, "Silkwire could not write to the workspace. Check access and available space.") }
        return BlockReason(.unknown, "Silkwire could not complete the \(action) probe. Check the build environment and retry.")
    }

    /// Fixed commands, no evaluation of project-controlled text. Test the checkout
    /// actually selected by Git, including dependencies absent from a clean clone.
    static let tools = #"""
    set -f
    command -v git >/dev/null || { echo Git; exit 10; }
    command -v sh >/dev/null || { echo sh; exit 10; }
    if [ -f Package.swift ]; then swift --version >/dev/null 2>&1 || { echo Swift; exit 11; }; [ -d "$SDKROOT" ] || { echo SDK; exit 11; }; fi
    if [ -f Makefile ]; then command -v make >/dev/null || exit 12; fi
    if [ -f Cargo.toml ]; then command -v cargo >/dev/null || { echo Cargo; exit 13; }; command -v rustc >/dev/null || { echo rustc; exit 13; }; fi
    if [ -f pyproject.toml ] || [ -f requirements.txt ] || [ -f pytest.ini ]; then
        python3 -I -S --version >/dev/null 2>&1 || exit 14
        if [ -f pytest.ini ]; then command -v pytest >/dev/null || { echo pytest; exit 20; }; fi
        if [ -f requirements.txt ]; then
            [ ! -L requirements.txt ] || exit 18
            python3 -I -c '
    import importlib.metadata, re
    with open("requirements.txt", "rb") as f:
        data = f.read(524289)
        if len(data)>524288: raise ValueError()
        for line in data.decode().splitlines():
            name = re.match(r"^\s*([A-Za-z0-9_.][A-Za-z0-9_.-]*)", line)
            if name:
                try: importlib.metadata.version(name.group(1))
                except importlib.metadata.PackageNotFoundError:
                    print(name.group(1) if len(name.group(1)) <= 100 else "")
                    raise SystemExit(20)
    ' 2>/dev/null || { [ "$?" -eq 20 ] && exit 20; exit 18; }
        fi
    fi
    if [ -f package.json ]; then
        node --version >/dev/null 2>&1 || { echo Node; exit 15; }
        command -v npm >/dev/null || { echo npm; exit 15; }
        node --no-addons -e '
        const fs = require("fs");
        if (!fs.lstatSync("package.json").isFile() || fs.statSync("package.json").size > 524288) process.exit(18);
        const m = JSON.parse(fs.readFileSync("package.json", "utf8"));
        const deps = Object.keys({...m.dependencies, ...m.devDependencies});
        const browser = /playwright|puppeteer|cypress/i;
        const uses = deps.some(x => browser.test(x)) || browser.test(JSON.stringify(m.scripts || {}));
        const present = name => /^(@[\w-]+\/)?[\w.-]+$/.test(name) && !name.includes("..") && fs.existsSync("node_modules/" + name + "/package.json");
        const missing = (code, name) => {
            if (name && name.length <= 100) fs.writeSync(1, name);
            process.exit(code);
        };
        if (uses && !deps.some(x => browser.test(x) && present(x))) missing(16, deps.find(x => browser.test(x)));
        const absent = deps.find(x => !present(x));
        if (absent !== undefined) missing(17, absent);
        if (uses) {
            // No project package is imported. Check the runner and a browser
            // visible under the same sandbox, without starting a browser session.
            const runners = ["playwright", "cypress", "puppeteer"];
            const runner = runners.some(x => fs.existsSync("node_modules/.bin/" + x)) || present("puppeteer");
            if (!runner) process.exit(16);
            process.exit(19);
        }
        '
        code=$?
        case "$code" in
            0) ;;
            19) command -v chromium >/dev/null || command -v google-chrome >/dev/null || test -x "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" || exit 19; exit 0 ;;
            *) exit "$code" ;;
        esac
    fi
    for config in playwright.config.ts playwright.config.js playwright.config.mjs cypress.config.js cypress.config.ts; do
        if [ -f "$config" ]; then echo "${config%%.*}"; exit 16; fi
    done
    exit 0
    """#

    mutating func toolsResult(_ code: Int32, output: String = "") {
        let title = "Build and test tools"
        // Only accept a short package or program identifier, never raw probe output.
        let name = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = name.utf8.count <= 100 && name.range(of: #"^(@[A-Za-z0-9_-]+/)?[A-Za-z0-9_][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
            && !name.contains("..") && HostLane.redact(name) == name
        let detail: String
        switch code {
        case 0:
            add("tools", title, "The tools and packages checked in this checkout are available.")
            return
        case 10: detail = "\(safe ? name : "Git or the shell") is unavailable. Commands that need it will fail."
        case 11: detail = "\(safe ? name : "Swift or its SDK") is unavailable. Swift builds and tests may fail."
        case 12: detail = "Make is unavailable. Makefile targets cannot run."
        case 13: detail = "\(safe ? name : "Cargo or Rust") is unavailable. Rust builds and tests may fail."
        case 14: detail = "Python 3 is unavailable. Python scripts and tests cannot run."
        case 15: detail = "\(safe ? name : "Node or npm") is unavailable. JavaScript commands that need it will fail."
        case 16: detail = "The \(safe ? name + " " : "")browser test runner could not be verified. Browser tests may fail."
        case 17: detail = "The JavaScript package \(safe ? name : "declared in package.json") is missing from node_modules. Commands that import it will fail."
        case 19: detail = "No supported browser was found. Browser tests may fail to launch."
        case 20: detail = "The Python package \(safe ? name : "required by this project") is unavailable. Scripts and tests that need it will fail."
        default:
            let problem = code == 18 ? "The package manifest" : "A required build tool"
            fail("tools", title, .init(.unknown, problem + " could not be verified in the isolated checkout. Check project dependencies in the build environment."))
            return
        }
        fail(code == 16 || code == 19 ? "browser" : "tools", title, .init(.unknown, detail), optional: true)
    }
}
