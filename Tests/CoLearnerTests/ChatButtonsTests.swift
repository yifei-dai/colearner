import AppKit
import Foundation
import Testing
import WebKit
@testable import CoLearner

/// Choosing which buttons show above the question box (Explain, Visualize, Select area, Screenshot): the saved list,
/// and the shipped chat page with the app side played by the test.
@Suite(.serialized)
@MainActor
struct ChatButtonsTests {
    private func thread(hasDeck: Bool = true, images: [[String: Any]] = []) -> [String: Any] {
        ["hasDeck": hasDeck, "deckTitle": "Kinematics", "deckPath": "/tmp/buttons-deck.pdf", "page": 4, "pageCount": 30,
         "provider": "claude", "pages": [4], "history": [], "conversation": ["id": "buttons-chat"],
         "area": NSNull(), "messages": [], "images": images, "quote": NSNull()]
    }

    private func flag(_ script: String, in web: ChatWebFixture) async throws -> Bool {
        try await web.evaluate(script) as? Bool == true
    }

    /// The buttons on screen, by id, in the row's order.
    private func shown(in web: ChatWebFixture) async throws -> [String] {
        try await web.evaluate("""
            Array.from(document.querySelectorAll('#quick .chip')).filter(c => c.getBoundingClientRect().width > 0).map(c => c.dataset.quick)
            """) as? [String] ?? []
    }

    private func rightClickRow(in web: ChatWebFixture) async throws -> Bool {
        // true when the page took the right-click (no WebKit menu)
        try await flag("""
            !document.querySelector('#quick').dispatchEvent(new MouseEvent('contextmenu', {bubbles: true, cancelable: true}))
            """, in: web)
    }

    @Test func savedListKeepsOnlyRealButtonsInRowOrder() {
        #expect(QuickButtons.hidden(nil) == [])
        #expect(QuickButtons.hidden(["attach", "derive", "explain", "attach"]) == ["explain", "attach"])
        #expect(QuickButtons.changed(nil, "area", visible: false) == ["area"])
        #expect(QuickButtons.changed(["area"], "explain", visible: false) == ["explain", "area"])
        #expect(QuickButtons.changed(["explain", "area"], "area", visible: true) == ["explain"])
        #expect(QuickButtons.changed(["explain"], "explain", visible: false) == ["explain"])
        #expect(QuickButtons.changed(QuickButtons.ids, "visualize", visible: true) == ["explain", "area", "attach"])
        #expect(QuickButtons.changed(["area"], "derive", visible: false) == nil)
    }

    @Test func allFourShowUntilTheAppSaysOtherwise() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())
        #expect(try await shown(in: web) == QuickButtons.ids)

        try await web.call("setButtons", ["hidden": ["area", "attach"]])
        #expect(try await shown(in: web) == ["explain", "visualize"])
        #expect(try await flag("!document.querySelector('#quick').hidden", in: web))

        // every button hidden: the row goes too, and the conversation gets its height
        let log = "document.querySelector('#log').getBoundingClientRect().height"
        let before = try await web.evaluate(log) as? Double ?? 0
        try await web.call("setButtons", ["hidden": QuickButtons.ids])
        #expect(try await shown(in: web) == [])
        #expect(try await flag("document.querySelector('#quick').getBoundingClientRect().height === 0", in: web))
        let after = try await web.evaluate(log) as? Double ?? 0
        #expect(after > before + 20, "before \(before) after \(after)")
        #expect(try await flag("document.querySelector('#btn-send').getBoundingClientRect().bottom <= innerHeight", in: web))

        try await web.call("setButtons", ["hidden": [] as [String]])
        #expect(try await shown(in: web) == QuickButtons.ids)
        // anything else in the list is ignored
        try await web.call("setButtons", ["hidden": ["derive", 3, "visualize"] as [Any]])
        #expect(try await shown(in: web) == ["explain", "area", "attach"])
    }

    @Test func rightClickOnTheRowOpensTheChooserAndAChangePostsAndShowsAtOnce() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())
        #expect(try await flag("document.querySelector('.pop').hidden", in: web))
        #expect(try await rightClickRow(in: web))
        #expect(try await flag("!document.querySelector('.pop').hidden", in: web))
        #expect(try await web.evaluate("document.querySelector('.pop .pop-title').textContent") as? String == "Buttons above the question box")
        #expect(try await web.evaluate("Array.from(document.querySelectorAll('.pop .chk')).map(r => r.textContent)") as? [String]
                == ["Explain this slide", "Visualize this slide", "✂︎ Select area", "📎 Screenshot"])
        #expect(try await flag("Array.from(document.querySelectorAll('.pop input')).every(b => b.type === 'checkbox' && b.checked)", in: web))
        // the chooser sits above the row, inside the window
        #expect(try await flag("""
            (() => { const p = document.querySelector('.pop').getBoundingClientRect(), q = document.querySelector('#quick').getBoundingClientRect();
                     return p.bottom <= q.top && p.top >= 0 && p.left >= 0 && p.right <= innerWidth; })()
            """, in: web))

        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('.pop input[data-quick=\"attach\"]').click(); null;")
        let off = try await web.waitForMessage(type: "setQuickButton")
        #expect(off["button"] as? String == "attach")
        #expect(off["visible"] as? Bool == false)
        #expect(off.count == 3)
        #expect(try await shown(in: web) == ["explain", "visualize", "area"])   // before the app answers
        #expect(try await flag("!document.querySelector('.pop').hidden", in: web))

        // the app's answer keeps the chooser open with the same boxes (keyboard focus stays where it was)
        _ = try await web.evaluate("window.keptBox = document.querySelector('.pop input[data-quick=\"attach\"]'); window.keptBox.focus(); null;")
        try await web.call("setButtons", ["hidden": ["attach"]])
        #expect(try await flag("document.activeElement === window.keptBox && !window.keptBox.checked", in: web))

        web.clearMessages()
        _ = try await web.evaluate("window.keptBox.click(); null;")
        let on = try await web.waitForMessage(type: "setQuickButton")
        #expect(on["button"] as? String == "attach")
        #expect(on["visible"] as? Bool == true)
        #expect(try await shown(in: web) == QuickButtons.ids)

        // the names follow the buttons (an area was selected while the chooser is open)
        try await web.call("setArea", ["page": 4, "thumb": "data:image/png;base64,iVBORw0KGgo="])
        #expect(try await web.evaluate("document.querySelector('.pop .chk').textContent") as? String == "Explain this area")

        _ = try await web.evaluate("Array.from(document.querySelectorAll('.pop button')).find(b => b.textContent === 'Done').click(); null;")
        #expect(try await flag("document.querySelector('.pop').hidden", in: web))
        // choosing never asks a question
        #expect(web.messages.allSatisfy { $0["type"] as? String != "send" })
    }

    @Test func theMenuCommandBringsButtonsBackWhenAllAreHidden() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())
        try await web.call("setButtons", ["hidden": QuickButtons.ids])
        try await web.call("customizeButtons", NSNull())
        #expect(try await flag("!document.querySelector('.pop').hidden", in: web))
        #expect(try await flag("Array.from(document.querySelectorAll('.pop input')).every(b => !b.checked)", in: web))
        // with no row, the chooser sits above the question box
        #expect(try await flag("""
            (() => { const p = document.querySelector('.pop').getBoundingClientRect(), q = document.querySelector('#inputwrap').getBoundingClientRect();
                     return p.bottom <= q.top && p.top >= 0; })()
            """, in: web))
        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('.pop input[data-quick=\"explain\"]').click(); null;")
        let on = try await web.waitForMessage(type: "setQuickButton")
        #expect(on["button"] as? String == "explain")
        #expect(on["visible"] as? Bool == true)
        #expect(try await shown(in: web) == ["explain"])
        // the chooser moved up with the row that came back, and still doesn't cover it
        #expect(try await flag("""
            document.querySelector('.pop').getBoundingClientRect().bottom <= document.querySelector('#quick').getBoundingClientRect().top
            """, in: web))
        // Esc closes it, like the other menus
        _ = try await web.evaluate("document.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true})); null;")
        #expect(try await flag("document.querySelector('.pop').hidden", in: web))
    }

    @Test func aRightClickOnASwitchedOffButtonReachesTheRow() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())
        // While Claude answers, Explain and Visualize are switched off; the pointer goes through them to the row.
        try await web.call("upsertMessage", ["id": "a1", "role": "assistant", "provider": "claude", "text": "…", "status": "streaming", "page": 4])
        try await web.waitFor("document.querySelector('.chip[data-quick=\"explain\"]').disabled")
        #expect(try await web.evaluate("""
            (() => { const r = document.querySelector('.chip[data-quick="explain"]').getBoundingClientRect();
                     return document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2).id; })()
            """) as? String == "quick")
        #expect(try await web.evaluate("""
            (() => { const r = document.querySelector('#btn-area').getBoundingClientRect();
                     return document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2).id; })()
            """) as? String == "btn-area")
    }

    @Test func theConversationKeepsItsQuarterOfTheWindowWithoutTheRow() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        let pictures: [[String: Any]] = (1...8).map { ["id": "p\($0)", "label": "Screenshot \($0)", "thumb": "data:image/png;base64,iVBORw0KGgo="] }
        try await web.call("setThread", thread(images: pictures))
        try await web.waitFor("window.innerHeight === 700 && !document.querySelector('#attachbox').hidden")
        try await web.waitFor("document.querySelector('#log').style.minHeight === '175px'")
        try await web.call("setButtons", ["hidden": QuickButtons.ids])
        try await web.call("setAttachments", ["images": Array(pictures.prefix(7))])   // measured again without the row
        try await Task.sleep(for: .milliseconds(80))
        #expect(try await web.evaluate("document.querySelector('#log').style.minHeight") as? String == "175px")
        #expect(try await flag("document.querySelector('#btn-send').getBoundingClientRect().bottom <= innerHeight", in: web))
    }

    @Test func theAreaHintNamesTheShortcutWhenItsButtonIsHidden() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        var t = thread()
        t["messages"] = [
            ["id": "q1", "role": "user", "text": "What is this?", "page": 4, "areaThumb": "data:image/png;base64,iVBORw0KGgo="],
            ["id": "a1", "role": "assistant", "provider": "claude", "text": "", "status": "error", "error": "It failed.", "page": 4],
        ]
        try await web.call("setThread", t)
        let askAgain = "Array.from(document.querySelectorAll('.retry button')).find(b => b.textContent === 'Ask again').click(); null;"
        _ = try await web.evaluate(askAgain)
        #expect((try await web.evaluate("document.querySelector('#note').textContent") as? String)?.contains("(✂︎ Select area)") == true)
        try await web.call("setButtons", ["hidden": ["area"]])
        _ = try await web.evaluate(askAgain)
        #expect((try await web.evaluate("document.querySelector('#note').textContent") as? String)?.contains("(⇧⌘A)") == true)
    }
}
