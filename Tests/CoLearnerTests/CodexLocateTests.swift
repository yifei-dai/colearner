import Foundation
import Testing
@testable import CoLearner

/// Which Codex the app runs: the newest copy on the Mac, wherever it is. OpenAI's model list depends on the client's
/// version, so an older copy picked first shows an outdated model menu (GPT-6.1 at the top when GPT-6.2 was out).
@Suite(.serialized)
struct CodexLocateTests {
    private func numbers(_ printed: String) -> [Int] { CodexBackend.parseVersion(printed)?.numbers ?? [] }

    @Test func versionsReadAsPrintedAndOrderLikeReleases() {
        #expect(CodexBackend.parseVersion("codex-cli 0.163.0\n")?.text == "0.163.0")
        #expect(CodexBackend.parseVersion("codex-cli 0.174.0-alpha.17")?.text == "0.174.0-alpha.17")
        #expect(CodexBackend.parseVersion("codex-cli 0.171.0-alpha.13.2")?.text == "0.171.0-alpha.13.2")
        #expect(CodexBackend.parseVersion("command not found") == nil)
        #expect(CodexBackend.parseVersion("") == nil)
        let ordered = ["0.42.0", "0.163.0", "0.171.0-alpha.13.2", "0.174.0-alpha.17", "0.174.0-alpha.18", "0.174.0-beta.1",
                       "0.174.0-rc.1", "0.174.0", "0.174.1-alpha.1", "0.174.1", "1.0.0"]
        for (older, newer) in zip(ordered, ordered.dropFirst()) {
            #expect(numbers(older).lexicographicallyPrecedes(numbers(newer)), "\(older) < \(newer)")
            #expect(!numbers(newer).lexicographicallyPrecedes(numbers(older)), "\(newer) > \(older)")
        }
    }

    @Test func theNewestCopyWinsWhereverItIs() {
        func found(_ path: String, _ version: String) -> CodexBackend.Found {
            CodexBackend.Found(url: URL(fileURLWithPath: path), version: numbers(version), text: version)
        }
        let app = found("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex", "0.174.0-alpha.17")
        let npm = found("/Users/me/.nvm/versions/node/v23.11.0/lib/node_modules/@openai/codex/x/codex", "0.163.0")
        let brew = found("/opt/homebrew/bin/codex", "0.170.2")
        #expect(CodexBackend.newest([npm, app, brew]) == app)
        #expect(CodexBackend.newest([app, brew, npm]) == app)
        // an npm copy updated past the app's wins in turn
        let npmNew = found(npm.url.path, "0.175.0")
        #expect(CodexBackend.newest([app, npmNew, brew]) == npmNew)
        // the same version twice: the one listed first
        let twin = found("/opt/homebrew/bin/codex", "0.174.0-alpha.17")
        #expect(CodexBackend.newest([app, twin]) == app)
        #expect(CodexBackend.newest([]) == nil)
    }

    @Test func theChatGPTAppsCopyAndEveryNodeVersionAreLookedAt() {
        let home = URL(fileURLWithPath: "/Users/me")
        let paths = CodexBackend.installPaths(home: home, nodeVersions: ["v23.11.0", "v22.20.0"]).map(\.path)
        #expect(paths.contains("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"))
        #expect(paths.contains("/Users/me/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"))
        for v in ["v22.20.0", "v23.11.0"] {
            #expect(paths.contains("/Users/me/.nvm/versions/node/\(v)/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex"))
        }
        #expect(paths.contains("/opt/homebrew/bin/codex") && paths.contains("/usr/local/bin/codex"))
        #expect(Set(paths).count == paths.count)
    }

    /// With real files: each copy is asked for its version, and the newest one is run.
    @Test func copiesOnDiskAreAskedForTheirVersion() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("colearner-codex-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func tool(_ name: String, prints: String, executable: Bool = true) throws -> URL {
            let u = dir.appendingPathComponent(name)
            try "#!/bin/sh\necho '\(prints)'\n".write(to: u, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: u.path)
            return u
        }
        let old = try tool("codex-npm", prints: "codex-cli 0.163.0")
        let new = try tool("codex-app", prints: "codex-cli 0.174.0-alpha.17")
        let broken = try tool("codex-broken", prints: "something went wrong")
        let notRunnable = try tool("codex-newer-but-not-executable", prints: "codex-cli 9.0.0", executable: false)
        let missing = dir.appendingPathComponent("codex-missing")
        let best = CodexBackend.newest(at: [old, missing, broken, notRunnable, new])
        #expect(best?.url == new)
        #expect(best?.text == "0.174.0-alpha.17")
        #expect(CodexBackend.newest(at: [old, missing])?.url == old)
        #expect(CodexBackend.newest(at: [missing, broken, notRunnable]) == nil)
    }

    /// Opt-in, on this Mac with its real Codex copies and login (asks OpenAI for the model list; no model is called):
    /// `COLEARNER_LIVE_CODEX=1 scripts/test.sh --filter liveCodexIsTheNewestCopyAndListsItsModels`
    @Test(.enabled(if: ProcessInfo.processInfo.environment["COLEARNER_LIVE_CODEX"] == "1"))
    func liveCodexIsTheNewestCopyAndListsItsModels() throws {
        let found = try #require(CodexBackend.located())
        print("LIVE codex:", found.text, "at", found.url.path)
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let nodes = (try? fm.contentsOfDirectory(atPath: home.appendingPathComponent(".nvm/versions/node").path)) ?? []
        for u in CodexBackend.installPaths(home: home, nodeVersions: nodes) where fm.isExecutableFile(atPath: u.path) {
            let other = try #require(CodexBackend.newest(at: [u]))
            print("LIVE copy:", other.text, "at", u.path)
            #expect(!found.version.lexicographicallyPrecedes(other.version), "\(u.path) is newer than the copy the app picked")
        }
        let models = ModelCatalog.fetchCodex(found.url)
        print("LIVE models:", models.map { "\($0.label) [\($0.efforts.joined(separator: " "))]" }.joined(separator: " | "))
        #expect(!models.isEmpty)
        let menu = ModelCatalog.recentSeries(models.map(\.id))
        print("LIVE menu by default:", models.filter { menu.contains($0.id) }.map(\.label).joined(separator: " | "))
        // The Usage menu asks the same copy for the plan's limits.
        let usage = UsageFetcher.codex(bin: found.url, env: ToolLocator.environment(addingDirsOf: [found.url]))
        print("LIVE usage:", usage.windows.map { "\($0.label) \(Int($0.percent))%" }.joined(separator: ", "), usage.error ?? "")
        #expect(usage.error == nil && !usage.windows.isEmpty)
    }
}
