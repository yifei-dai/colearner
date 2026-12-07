import AppKit
import Foundation
import Testing
@testable import CoLearner

@Suite(.serialized)
@MainActor
struct ModelPickerTests {
    private func config(fast: Bool, effort: String = "high") -> [String: Any] {
        let efforts = [["id": "medium", "label": "Medium"], ["id": "high", "label": "High"]]
        return [
            "codex": ["models": [["id": "gpt-5.4", "label": "GPT-5.4"]], "model": "gpt-5.4",
                      "efforts": efforts, "effort": effort, "fastMode": fast],
            "claude": ["models": [["id": "opus", "label": "Opus"]], "model": "opus",
                       "efforts": efforts, "effort": effort]
        ]
    }

    private func open(_ provider: String, in web: ChatWebFixture) async throws {
        _ = try await web.evaluate("document.querySelector('.pickbtn.\(provider)').click(); null;")
    }

    @Test func fastModePostsBothStatesAndNativeConfigPreservesFocus() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setProvider", "codex")
        try await web.call("setConfig", config(fast: false))
        try await open("codex", in: web)
        #expect(try await web.evaluate("document.querySelector('#fast-mode').checked") as? Bool == false)
        #expect(try await web.evaluate("document.querySelector('#fast-mode').labels[0].textContent") as? String == "Fast mode")
        #expect(try await web.evaluate("document.querySelector('.pop .pop-hint, .pop [aria-describedby]') === null") as? Bool == true)

        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('#fast-mode').focus(); document.querySelector('#fast-mode').click(); null;")
        let enabled = try await web.waitForMessage(type: "setFastMode")
        #expect(enabled["provider"] as? String == "codex")
        #expect(enabled["enabled"] as? Bool == true)
        #expect(enabled.count == 3)
        try await web.call("setConfig", config(fast: true))
        #expect(try await web.evaluate("document.querySelector('#fast-mode').checked") as? Bool == true)
        #expect(try await web.evaluate("document.querySelector('.pickbtn.codex .pk-fast').textContent") as? String == "Fast")
        #expect(try await web.evaluate("document.activeElement.id") as? String == "fast-mode")
        #expect(try await web.evaluate("document.querySelector('.effort-now').textContent") as? String == "High")

        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('#fast-mode').click(); null;")
        let disabled = try await web.waitForMessage(type: "setFastMode")
        #expect(disabled["provider"] as? String == "codex")
        #expect(disabled["enabled"] as? Bool == false)
        try await web.call("setConfig", config(fast: false))
        #expect(try await web.evaluate("document.querySelector('#fast-mode').checked") as? Bool == false)
        #expect(try await web.evaluate("document.querySelector('.pickbtn.codex .pk-fast') === null") as? Bool == true)
        #expect(try await web.evaluate("document.activeElement.id") as? String == "fast-mode")
        #expect(web.messages.allSatisfy { !["setModel", "setEffort"].contains($0["type"] as? String ?? "") })
    }

    @Test func fastModeSurvivesReopenAndStreamingWhileEffortControlsStillWork() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setProvider", "codex")
        try await web.call("setConfig", config(fast: true))
        try await open("codex", in: web)
        try await open("codex", in: web)
        #expect(try await web.evaluate("document.querySelector('.pop').hidden") as? Bool == true)
        try await open("codex", in: web)
        #expect(try await web.evaluate("document.querySelector('#fast-mode').checked") as? Bool == true)

        try await web.call("upsertMessage", ["id": "answer", "role": "assistant", "provider": "codex", "text": "An answer", "status": "streaming"])
        try await web.call("upsertMessage", ["id": "answer", "role": "assistant", "provider": "codex", "text": "An answer in progress", "status": "streaming"])
        try await web.waitFor("document.querySelector('#log .body').textContent.includes('in progress')")
        try await web.call("setConfig", config(fast: true))
        #expect(try await web.evaluate("document.querySelector('#fast-mode').checked && !document.querySelector('.pop').hidden") as? Bool == true)
        #expect(try await web.evaluate("document.querySelector('.pickbtn.codex .pk-fast').textContent") as? String == "Fast")

        web.clearMessages()
        _ = try await web.evaluate("var range = document.querySelector('.slider input'); range.focus(); range.value = '0'; range.dispatchEvent(new Event('input')); range.dispatchEvent(new Event('change')); null;")
        let effort = try await web.waitForMessage(type: "setEffort")
        #expect(effort["provider"] as? String == "codex")
        #expect(effort["effort"] as? String == "medium")
        try await web.call("setConfig", config(fast: true, effort: "medium"))
        #expect(try await web.evaluate("document.activeElement.type") as? String == "range")
        #expect(try await web.evaluate("document.querySelector('.slider input').value") as? String == "0")
        #expect(try await web.evaluate("document.querySelector('#fast-mode').checked") as? Bool == true)

        // A config refresh must wait until the current slider drag completes.
        _ = try await web.evaluate("window.draggedRange = document.querySelector('.slider input'); window.draggedRange.dispatchEvent(new PointerEvent('pointerdown', {bubbles:true})); null;")
        try await web.call("setConfig", config(fast: false, effort: "medium"))
        #expect(try await web.evaluate("document.querySelector('.slider input') === window.draggedRange") as? Bool == true)
        _ = try await web.evaluate("document.dispatchEvent(new PointerEvent('pointerup', {bubbles:true})); null;")
        #expect(try await web.evaluate("document.querySelector('.slider input') !== window.draggedRange") as? Bool == true)
        #expect(try await web.evaluate("document.querySelector('#fast-mode').checked") as? Bool == false)
        #expect(try await web.evaluate("document.activeElement.type") as? String == "range")
    }

    @Test func claudeMenuDoesNotOfferFastMode() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setProvider", "both")
        try await web.call("setConfig", config(fast: true))
        try await open("claude", in: web)
        #expect(try await web.evaluate("document.querySelector('.pop .pop-hint, .pop [aria-describedby]') === null") as? Bool == true)
        #expect(try await web.evaluate("document.querySelector('#fast-mode') === null") as? Bool == true)
        #expect(try await web.evaluate("document.querySelector('.pickbtn.claude .pk-fast') === null") as? Bool == true)
        #expect(try await web.evaluate("document.querySelectorAll('.pickbtn.codex .pk-fast').length") as? Int == 1)
        try await open("codex", in: web)
        #expect(try await web.evaluate("document.querySelector('#fast-mode').checked") as? Bool == true)
    }

    @Test func fastModeFitsNarrowChatPanel() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        web.webView.frame.size = NSSize(width: 420, height: 700)
        try await web.load()
        try await web.call("setProvider", "both")
        try await web.call("setConfig", config(fast: true))
        try await open("codex", in: web)
        #expect(try await web.evaluate("document.documentElement.scrollWidth <= window.innerWidth") as? Bool == true)
        #expect(try await web.evaluate("Array.from(document.querySelectorAll('.pickbtn, #btn-send, .pop, .fast-mode')).every(e => { const r = e.getBoundingClientRect(); return r.width > 0 && r.left >= 0 && r.right <= window.innerWidth && r.top >= 0 && r.bottom <= window.innerHeight; })") as? Bool == true)
        #expect(try await web.evaluate("document.querySelector('.pop').scrollWidth <= document.querySelector('.pop').clientWidth") as? Bool == true)
        if ProcessInfo.processInfo.environment["COLEARNER_TEST_SNAPSHOTS"] != nil {
            try await web.snapshot(to: URL(fileURLWithPath: "/tmp/colearner-v018-fast-mode.png"))
        }
    }

    // MARK: which models the menu shows by default

    private let listed = ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol",
                          "gpt-6-luna", "gpt-5.6-luna"]

    @Test func theChatGPTMenuStartsFromTheTwoNewestSeries() {
        #expect(ModelCatalog.series("gpt-6.2-sol") == [6, 2])
        #expect(ModelCatalog.series("gpt-6-astra") == [6, 0])
        #expect(ModelCatalog.series("GPT-5.6-Luna") == [5, 6])
        #expect(ModelCatalog.series("gpt-6.10-sol") == [6, 10])
        #expect(ModelCatalog.series("gpt-reserve") == nil)
        #expect(ModelCatalog.series("codex-auto-review") == nil)
        #expect(ModelCatalog.series("opus") == nil)

        #expect(ModelCatalog.recentSeries(listed) == ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol"])
        // the list OpenAI gave an older Codex: 6.1 and 6
        #expect(ModelCatalog.recentSeries(Array(listed.dropFirst(2))) == ["gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna"])
        // a newer series arrives: it shows by itself and the oldest of the two leaves
        #expect(ModelCatalog.recentSeries(["gpt-6.3-sol"] + listed) == ["gpt-6.3-sol", "gpt-6.2-sol", "gpt-6.2-astra"])
        // 6.10 is newer than 6.9 and than 6.2
        #expect(ModelCatalog.recentSeries(["gpt-6.2-sol", "gpt-6.9-sol", "gpt-6.10-sol"]) == ["gpt-6.9-sol", "gpt-6.10-sol"])
        // a name the app can't place is never hidden by default; one series or none shows everything
        #expect(ModelCatalog.recentSeries(listed + ["some-new-kind"]).contains("some-new-kind"))
        #expect(ModelCatalog.recentSeries(["gpt-7-sol", "gpt-7-luna"]) == ["gpt-7-sol", "gpt-7-luna"])
        #expect(ModelCatalog.recentSeries(["opus", "fable", "sonnet", "haiku"]) == ["opus", "fable", "sonnet", "haiku"])
        #expect(ModelCatalog.recentSeries([]) == [])
        #expect(ModelCatalog.recentSeries(listed, keep: 1) == ["gpt-6.2-sol", "gpt-6.2-astra"])
    }

    @Test func tickingAndUntickingKeepOnlyWhatDiffersFromTheDefault() {
        typealias Sets = (shown: Set<String>, hidden: Set<String>)
        var c: Sets = ([], [])
        func hidden(_ id: String, byDefault shown: Bool) -> Bool {
            ModelCatalog.isHidden(id, shown: c.shown, hidden: c.hidden, shownByDefault: shown)
        }
        // untouched: the default decides
        #expect(!hidden("gpt-6.2-sol", byDefault: true) && hidden("gpt-6-luna", byDefault: false))
        // untick a model the menu shows
        c = ModelCatalog.choices(shown: c.shown, hidden: c.hidden, id: "gpt-6.2-astra", hide: true, shownByDefault: true)
        #expect(c.hidden == ["gpt-6.2-astra"] && c.shown.isEmpty && hidden("gpt-6.2-astra", byDefault: true))
        // tick a model of an older series
        c = ModelCatalog.choices(shown: c.shown, hidden: c.hidden, id: "gpt-6-luna", hide: false, shownByDefault: false)
        #expect(c.shown == ["gpt-6-luna"] && c.hidden == ["gpt-6.2-astra"] && !hidden("gpt-6-luna", byDefault: false))
        // back to the default either way: nothing is kept, so the model follows the default again
        c = ModelCatalog.choices(shown: c.shown, hidden: c.hidden, id: "gpt-6.2-astra", hide: false, shownByDefault: true)
        c = ModelCatalog.choices(shown: c.shown, hidden: c.hidden, id: "gpt-6-luna", hide: true, shownByDefault: false)
        #expect(c.shown.isEmpty && c.hidden.isEmpty)
        // a ticked older model stays when its series is no longer among the newest; an unticked one stays hidden
        // when the default would show it
        c = (["gpt-6.1-sol"], ["gpt-6.2-sol"])
        #expect(!hidden("gpt-6.1-sol", byDefault: false) && hidden("gpt-6.2-sol", byDefault: true))
    }

    @Test func oldChoicesCarryOverForClaudeAndAreDroppedForChatGPT() {
        let suite = "colearner-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        // nothing old: nothing written
        ModelCatalog.adoptOldChoices(d)
        #expect(d.persistentDomain(forName: suite)?.isEmpty ?? true)

        d.set(["gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-astra"], forKey: "models.codex.hidden")
        d.set(["haiku"], forKey: "models.claude.hidden")
        ModelCatalog.adoptOldChoices(d)
        #expect(d.object(forKey: "models.codex.hidden") == nil && d.object(forKey: "models.codex.unticked") == nil)
        #expect(d.object(forKey: "models.claude.hidden") == nil)
        #expect(d.stringArray(forKey: "models.claude.unticked") == ["haiku"])
        // choices made after that are kept, at every later launch
        d.set(["gpt-6.2-astra"], forKey: "models.codex.unticked")
        d.set(["gpt-6-luna"], forKey: "models.codex.ticked")
        d.set(["haiku", "sonnet"], forKey: "models.claude.unticked")
        ModelCatalog.adoptOldChoices(d)
        #expect(d.stringArray(forKey: "models.codex.unticked") == ["gpt-6.2-astra"])
        #expect(d.stringArray(forKey: "models.codex.ticked") == ["gpt-6-luna"])
        #expect(d.stringArray(forKey: "models.claude.unticked") == ["haiku", "sonnet"])
        // an old list left behind by an older build never replaces newer choices
        d.set(["opus"], forKey: "models.claude.hidden")
        ModelCatalog.adoptOldChoices(d)
        #expect(d.stringArray(forKey: "models.claude.unticked") == ["haiku", "sonnet"])
    }

    @Test func noModelIsMarkedNew() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setProvider", "codex")
        var c = config(fast: false)
        c["codex"] = ["models": [["id": "gpt-6.2-sol", "label": "GPT-6.2-Sol", "hidden": false, "isNew": true],
                                 ["id": "gpt-6-luna", "label": "GPT-6-Luna", "hidden": true, "isNew": true]],
                      "model": "gpt-6.2-sol", "efforts": [["id": "low", "label": "Low"]], "effort": "low", "fastMode": false]
        try await web.call("setConfig", c)
        try await open("codex", in: web)
        #expect(try await web.evaluate("Array.from(document.querySelectorAll('.pop .opt')).map(b => b.textContent)") as? [String] == ["✓GPT-6.2-Sol"])
        _ = try await web.evaluate("Array.from(document.querySelectorAll('.pop button')).find(b => b.textContent === 'Choose models…').click(); null;")
        #expect(try await web.evaluate("Array.from(document.querySelectorAll('.pop .chk')).map(r => r.textContent)") as? [String] == ["GPT-6.2-Sol", "GPT-6-Luna"])
        #expect(try await web.evaluate("Array.from(document.querySelectorAll('.pop .chk input')).map(b => b.checked)") as? [Bool] == [true, false])
        #expect(try await web.evaluate("document.querySelector('.badge') === null && !document.querySelector('.pop').textContent.includes('New')") as? Bool == true)
    }
}
