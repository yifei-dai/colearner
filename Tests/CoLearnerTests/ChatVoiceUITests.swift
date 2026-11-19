import AppKit
import Foundation
import Testing

/// Voice input in the shipped chat page: the microphone button and the words written into the question box. The app
/// side (the microphone and the transcriber) is played by the test: setVoice / voiceText / voiceLevel and the posts.
@Suite(.serialized)
@MainActor
struct ChatVoiceUITests {
    private func thread(hasDeck: Bool = true) -> [String: Any] {
        ["hasDeck": hasDeck, "deckTitle": "Homographies", "deckPath": "/tmp/voice-deck.pdf", "page": 4, "pageCount": 20,
         "provider": "claude", "pages": [], "history": [], "conversation": ["id": "voice-chat"], "area": NSNull(), "messages": []]
    }

    private func voice(_ phase: String, _ session: Int, supported: Bool = true) -> [String: Any] {
        ["supported": supported, "phase": phase, "session": session]
    }

    private func flag(_ script: String, in web: ChatWebFixture) async throws -> Bool {
        try await web.evaluate(script) as? Bool == true
    }

    private func box(_ web: ChatWebFixture) async throws -> String {
        try await web.evaluate("document.querySelector('#input').value") as? String ?? "?"
    }

    private func cursor(_ web: ChatWebFixture) async throws -> [Int] {
        try await web.evaluate("[document.querySelector('#input').selectionStart, document.querySelector('#input').selectionEnd]") as? [Int] ?? []
    }

    /// The box with `text` and the cursor (or a selection) in it, as if typed.
    private func type(_ text: String, cursor: Int? = nil, to end: Int? = nil, in web: ChatWebFixture) async throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed]), as: UTF8.self)
        let at = cursor ?? text.count
        _ = try await web.evaluate("(i => { i.focus(); i.value = \(json); i.setSelectionRange(\(at), \(end ?? at)); })(document.querySelector('#input')); null;")
    }

    private func voicePosts(_ web: ChatWebFixture) -> [String] {
        web.messages.filter { $0["type"] as? String == "voice" }.compactMap { $0["action"] as? String }
    }

    private func started(_ session: Int = 1, in web: ChatWebFixture) async throws {
        try await web.call("setVoice", voice("starting", session))
        try await web.call("setVoice", voice("listening", session))
    }

    @Test func theButtonShowsOnlyWhereTheMacCanListenAndSaysWhatItIsDoing() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())
        // Until the app says this Mac can transcribe speech there is no button, and the box keeps its whole width.
        #expect(try await flag("document.querySelector('#btn-voice').hidden", in: web))
        #expect(try await flag("getComputedStyle(document.querySelector('#input')).paddingRight === '9px'", in: web))

        try await web.call("setVoice", voice("off", 0))
        #expect(try await flag("(b => !b.hidden && !b.disabled && b.getBoundingClientRect().width > 20 && b.getAttribute('aria-pressed') === 'false')(document.querySelector('#btn-voice'))", in: web))
        #expect(try await flag("document.querySelector('#btn-voice').title.startsWith('Voice input')", in: web))
        // In the box's bottom right corner, with the text kept clear of it.
        #expect(try await flag("""
            (() => { const b = document.querySelector('#btn-voice').getBoundingClientRect(), w = document.querySelector('#inputwrap').getBoundingClientRect();
              return b.right <= w.right - 6 && b.bottom <= w.bottom - 6 && b.left > w.right - 44 && b.top >= w.top;
            })()
            """, in: web))
        #expect(try await flag("parseFloat(getComputedStyle(document.querySelector('#input')).paddingRight) >= 40", in: web))

        // A click asks the app to start; the page only shows what the app reports.
        _ = try await web.evaluate("document.querySelector('#btn-voice').click(); null;")
        #expect(voicePosts(web) == ["start"])
        #expect(try await flag("document.querySelector('#btn-voice').getAttribute('aria-pressed') === 'false'", in: web))
        try await web.call("setVoice", voice("starting", 1))
        #expect(try await flag("(b => b.classList.contains('starting') && b.getAttribute('aria-pressed') === 'true')(document.querySelector('#btn-voice'))", in: web))
        try await web.call("setVoice", voice("listening", 1))
        #expect(try await flag("(b => b.classList.contains('listening') && !b.classList.contains('starting') && b.title.startsWith('Listening'))(document.querySelector('#btn-voice'))", in: web))
        #expect(try await flag("document.querySelector('#inputwrap').classList.contains('listening')", in: web))
        #expect(try await web.evaluate("document.querySelector('#input').placeholder") as? String == "Listening… ask about this slide out loud  (Enter to send)")
        #expect(try await web.evaluate("document.activeElement.id") as? String == "input")
        // The ring follows the voice (0 … 1, whatever the app sends).
        try await web.call("voiceLevel", 0.42)
        #expect(try await web.evaluate("document.querySelector('#btn-voice').style.getPropertyValue('--level')") as? String == "0.42")
        try await web.call("voiceLevel", 7)
        #expect(try await web.evaluate("document.querySelector('#btn-voice').style.getPropertyValue('--level')") as? String == "1.00")
        // (Measured without its transition: an offscreen view doesn't advance transitions.)
        let ring = try await web.evaluate("(b => { b.style.transition = 'none'; const s = getComputedStyle(b).boxShadow; b.style.transition = ''; return s; })(document.querySelector('#btn-voice'))") as? String ?? ""
        #expect(ring.contains("5.5px") && !ring.contains("/ 0)"), "a ring of 5.5 px at the loudest, inside the box: \(ring)")

        // A second click asks to stop; while the last words settle it says so, and a click does nothing.
        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('#btn-voice').click(); null;")
        #expect(voicePosts(web) == ["stop"])
        try await web.call("setVoice", voice("finishing", 1))
        #expect(try await flag("(b => b.classList.contains('finishing') && b.getAttribute('aria-pressed') === 'false')(document.querySelector('#btn-voice'))", in: web))
        _ = try await web.evaluate("document.querySelector('#btn-voice').click(); null;")
        #expect(voicePosts(web) == ["stop"])
        try await web.call("setVoice", voice("off", 1))
        #expect(try await flag("(b => !b.classList.contains('finishing') && !b.classList.contains('listening') && b.style.getPropertyValue('--level') === '')(document.querySelector('#btn-voice'))", in: web))
        #expect(try await web.evaluate("document.querySelector('#input').placeholder") as? String == "Ask about this slide…  (Enter to send, Shift+Enter for a new line)")

        // No lecture open: nothing to ask about, so the button is off like Send.
        try await web.call("setThread", thread(hasDeck: false))
        #expect(try await flag("document.querySelector('#btn-voice').disabled", in: web))
        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('#btn-voice').click(); null;")
        #expect(voicePosts(web).isEmpty)
        // A Mac that can't: the button goes again.
        try await web.call("setVoice", voice("off", 1, supported: false))
        #expect(try await flag("document.querySelector('#btn-voice').hidden", in: web))
    }

    @Test func wordsAppearAsTheyAreHeardAndAreRevisedInPlace() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())
        try await started(in: web)

        try await web.call("voiceText", ["session": 1, "text": "Can you"])
        #expect(try await box(web) == "Can you")
        try await web.call("voiceText", ["session": 1, "text": "Can you explain why the home"])
        try await web.call("voiceText", ["session": 1, "text": "Can you explain why the homography matrix has 8 degrees"])
        #expect(try await box(web) == "Can you explain why the homography matrix has 8 degrees")
        #expect(try await cursor(web) == [55, 55])
        // A settled sentence and the next guess, with the transcriber's own spacing tidied.
        try await web.call("voiceText", ["session": 1, "text": "Can you explain why the homography matrix has 8 degrees of freedom?  And how"])
        #expect(try await box(web) == "Can you explain why the homography matrix has 8 degrees of freedom? And how")
        // Words of another session (an older one still settling, or a newer one this page never placed) are dropped.
        try await web.call("voiceText", ["session": 0, "text": "stale"])
        try await web.call("voiceText", ["session": 2, "text": "early"])
        #expect(try await box(web) == "Can you explain why the homography matrix has 8 degrees of freedom? And how")

        // Stopped: the last words still arrive, then the box is plain text with the cursor after it.
        try await web.call("setVoice", voice("finishing", 1))
        try await web.call("voiceText", ["session": 1, "text": "Can you explain why the homography matrix has 8 degrees of freedom? And how does RANSAC choose the inliers?"])
        try await web.call("setVoice", voice("off", 1))
        let said = "Can you explain why the homography matrix has 8 degrees of freedom? And how does RANSAC choose the inliers?"
        #expect(try await box(web) == said)
        #expect(try await cursor(web) == [said.count, said.count])
        try await web.call("voiceText", ["session": 1, "text": "too late"])
        #expect(try await box(web) == said)
        #expect(voicePosts(web).isEmpty)

        // The next session goes on after it, set off by a space.
        try await started(2, in: web)
        try await web.call("voiceText", ["session": 2, "text": " Show me an example."])
        #expect(try await box(web) == said + " Show me an example.")
    }

    @Test func wordsGoWhereTheCursorIsAndKeepTheTextAroundThem() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())
        try await web.call("setVoice", voice("off", 0))

        // In the middle of a sentence: a space on each side, the cursor after the words.
        try await type("Why is important here?", cursor: 7, in: web)
        try await started(1, in: web)
        try await web.call("voiceText", ["session": 1, "text": "the Kalman"])
        #expect(try await box(web) == "Why is the Kalman important here?")
        #expect(try await cursor(web) == [17, 17])
        try await web.call("voiceText", ["session": 1, "text": "the Kalman gain"])
        #expect(try await box(web) == "Why is the Kalman gain important here?")
        #expect(try await cursor(web) == [22, 22])
        // A cursor put somewhere else stays with its text while the words keep changing…
        _ = try await web.evaluate("document.querySelector('#input').setSelectionRange(3, 3); null;")
        try await web.call("voiceText", ["session": 1, "text": "the Kalman gain matrix"])
        #expect(try await box(web) == "Why is the Kalman gain matrix important here?")
        #expect(try await cursor(web) == [3, 3])
        // …also one after the words, which moves along with what follows them.
        _ = try await web.evaluate("(i => i.setSelectionRange(i.value.length, i.value.length))(document.querySelector('#input')); null;")
        try await web.call("voiceText", ["session": 1, "text": "the gain"])
        #expect(try await box(web) == "Why is the gain important here?")
        #expect(try await cursor(web) == [31, 31])
        // Back at the end of the words, it follows them again.
        _ = try await web.evaluate("document.querySelector('#input').setSelectionRange(15, 15); null;")
        try await web.call("voiceText", ["session": 1, "text": "the gain K"])
        #expect(try await cursor(web) == [17, 17])
        try await web.call("setVoice", voice("off", 1))

        // A selection is replaced by the first words, and left alone while nothing has been heard.
        try await type("Explain the first step again", cursor: 12, to: 22, in: web)
        try await started(2, in: web)
        try await web.call("voiceText", ["session": 2, "text": "  "])
        #expect(try await box(web) == "Explain the first step again")
        try await web.call("voiceText", ["session": 2, "text": "second derivation"])
        #expect(try await box(web) == "Explain the second derivation again")
        try await web.call("setVoice", voice("off", 2))

        // After a line break no space is added; started while the box doesn't have the keys, the words go to the end.
        try await type("First line\n", in: web)
        try await started(3, in: web)
        try await web.call("voiceText", ["session": 3, "text": "Second line"])
        #expect(try await box(web) == "First line\nSecond line")
        try await web.call("setVoice", voice("off", 3))
        try await type("Typed before", cursor: 0, in: web)
        _ = try await web.evaluate("document.querySelector('#input').blur(); null;")
        try await started(4, in: web)
        try await web.call("voiceText", ["session": 4, "text": "and said after"])
        #expect(try await box(web) == "Typed before and said after")
    }

    private func emptyBox(_ web: ChatWebFixture) async throws {
        _ = try await web.evaluate("document.querySelector('#input').value = ''; null;")
    }

    private func press(_ key: String, in web: ChatWebFixture) async throws {
        _ = try await web.evaluate("document.querySelector('#input').dispatchEvent(new KeyboardEvent('keydown', {key: '\(key)', bubbles: true, cancelable: true})); null;")
    }

    private func sends(_ web: ChatWebFixture) -> [[String: Any]] {
        web.messages.filter { $0["type"] as? String == "send" }
    }

    @Test func typingTakesTheBoxBack() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())

        // Typing takes the box back: the microphone goes off and nothing more is written.
        try await started(1, in: web)
        try await web.call("voiceText", ["session": 1, "text": "Why is the calm and gain"])
        _ = try await web.evaluate("(i => { i.value = 'Why is the Kalman gain'; i.dispatchEvent(new Event('input', {bubbles: true})); })(document.querySelector('#input')); null;")
        #expect(voicePosts(web) == ["cancel"])
        try await web.call("voiceText", ["session": 1, "text": "Why is the calm and gain small"])
        #expect(try await box(web) == "Why is the Kalman gain")
        try await web.call("setVoice", voice("off", 1))
        // Typing with the microphone off posts nothing.
        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('#input').dispatchEvent(new Event('input', {bubbles: true})); null;")
        #expect(voicePosts(web).isEmpty)

        // Text the app puts in the box (a walkthrough's Ask) ends it too, after what was said.
        try await emptyBox(web)
        try await started(2, in: web)
        try await web.call("voiceText", ["session": 2, "text": "About this part"])
        web.clearMessages()
        try await web.call("insertText", "(from the notes)")
        #expect(voicePosts(web) == ["cancel"])
        #expect(try await box(web) == "About this part\n(from the notes)")
        try await web.call("voiceText", ["session": 2, "text": "About this part of the proof"])
        #expect(try await box(web) == "About this part\n(from the notes)")
        try await web.call("setVoice", voice("off", 2))

        // Esc stops listening and keeps the keys in the box (the last words still settle); the next Esc leaves the box.
        try await emptyBox(web)
        try await started(3, in: web)
        try await web.call("voiceText", ["session": 3, "text": "Half a thought"])
        web.clearMessages()
        try await press("Escape", in: web)
        #expect(voicePosts(web) == ["stop"])
        #expect(try await web.evaluate("document.activeElement.id") as? String == "input")
        try await web.call("setVoice", voice("finishing", 3))
        try await web.call("voiceText", ["session": 3, "text": "Half a thought, finished."])
        try await web.call("setVoice", voice("off", 3))
        #expect(try await box(web) == "Half a thought, finished.")
        #expect(sends(web).isEmpty)
        try await press("Escape", in: web)
        #expect(try await web.evaluate("document.activeElement.id") as? String != "input")
    }

    /// The words on screen trail the voice by about a second and get their punctuation only when a sentence is
    /// settled, so Enter and Send stop the microphone first and ask once the last words are in.
    @Test func enterAndSendAskOnceTheLastWordsAreSettled() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())

        try await started(1, in: web)
        try await web.call("voiceText", ["session": 1, "text": "What does this slide say about"])
        web.clearMessages()
        try await press("Enter", in: web)
        #expect(voicePosts(web) == ["stop"])
        #expect(sends(web).isEmpty)
        #expect(try await box(web) == "What does this slide say about")
        try await press("Enter", in: web)   // an impatient second Enter changes nothing
        #expect(voicePosts(web) == ["stop"] && sends(web).isEmpty)
        try await web.call("setVoice", voice("finishing", 1))
        try await web.call("voiceText", ["session": 1, "text": "What does this slide say about RANSAC?"])
        #expect(sends(web).isEmpty)
        try await web.call("setVoice", voice("off", 1))
        #expect(sends(web).count == 1)
        #expect(sends(web).first?["text"] as? String == "What does this slide say about RANSAC?")
        #expect(try await box(web) == "")
        #expect(voicePosts(web) == ["stop"])
        // Nothing of that session is written into the empty box afterwards, and the next "off" sends nothing.
        try await web.call("voiceText", ["session": 1, "text": "What does this slide say about RANSAC? Late."])
        try await web.call("setVoice", voice("off", 1))
        #expect(try await box(web) == "" && sends(web).count == 1)

        // The Send button does the same, also when the microphone was stopped a moment before.
        try await started(2, in: web)
        try await web.call("voiceText", ["session": 2, "text": "And the next step"])
        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('#btn-voice').click(); null;")
        try await web.call("setVoice", voice("finishing", 2))
        _ = try await web.evaluate("document.querySelector('#btn-send').click(); null;")
        #expect(voicePosts(web) == ["stop"] && sends(web).isEmpty)
        try await web.call("voiceText", ["session": 2, "text": "And the next step?"])
        try await web.call("setVoice", voice("off", 2))
        #expect(sends(web).first?["text"] as? String == "And the next step?")

        // Typing while the last words settle: the question is being changed, so it stays in the box.
        try await started(3, in: web)
        try await web.call("voiceText", ["session": 3, "text": "Why is the calm and gain"])
        web.clearMessages()
        try await press("Enter", in: web)
        try await web.call("setVoice", voice("finishing", 3))
        _ = try await web.evaluate("(i => { i.value = 'Why is the Kalman gain'; i.dispatchEvent(new Event('input', {bubbles: true})); })(document.querySelector('#input')); null;")
        #expect(voicePosts(web) == ["stop", "cancel"])
        try await web.call("setVoice", voice("off", 3))
        #expect(sends(web).isEmpty)
        #expect(try await box(web) == "Why is the Kalman gain")

        // Nothing heard yet (still starting): Enter sends what was typed and the microphone just goes off.
        try await type("Typed question", in: web)
        try await web.call("setVoice", voice("starting", 4))
        web.clearMessages()
        try await press("Enter", in: web)
        #expect(sends(web).first?["text"] as? String == "Typed question")
        #expect(voicePosts(web) == ["cancel"])
        try await web.call("setVoice", voice("off", 4))
        #expect(sends(web).count == 1)

        // A quick button asks its own question at once; what was said stays in the box and still settles there.
        try await emptyBox(web)
        try await started(5, in: web)
        try await web.call("voiceText", ["session": 5, "text": "Half a thought"])
        web.clearMessages()
        _ = try await web.evaluate("document.querySelector('.chip[data-action=explain]').click(); null;")
        #expect(sends(web).first?["display"] as? String == "Explain this slide")
        #expect(voicePosts(web) == ["stop"])
        try await web.call("setVoice", voice("finishing", 5))
        try await web.call("voiceText", ["session": 5, "text": "Half a thought."])
        try await web.call("setVoice", voice("off", 5))
        #expect(try await box(web) == "Half a thought.")
        #expect(sends(web).count == 1)

        // While an assistant is still answering, Enter does nothing, as without the microphone: it keeps listening.
        var busy = thread()
        busy["messages"] = [["id": "q", "role": "user", "page": 4, "text": "Earlier question", "status": "done"],
                            ["id": "a", "role": "assistant", "provider": "claude", "page": 4, "text": "Thinking", "status": "streaming"]]
        try await web.call("setThread", busy)
        try await emptyBox(web)
        try await started(6, in: web)
        try await web.call("voiceText", ["session": 6, "text": "One more thing"])
        web.clearMessages()
        try await press("Enter", in: web)
        #expect(voicePosts(web).isEmpty && sends(web).isEmpty)
        try await web.call("voiceText", ["session": 6, "text": "One more thing about it"])
        #expect(try await box(web) == "One more thing about it")
    }

    /// The button at the chat's usual widths, in a short and a long question, light and dark.
    @Test func theButtonFitsNarrowChatsAndLongQuestions() async throws {
        let web = ChatWebFixture()
        defer { #expect(web.javaScriptErrors.isEmpty); web.close() }
        try await web.load()
        try await web.call("setThread", thread())
        // An offscreen view doesn't advance transitions: without it the pictures show the ring where it ends up.
        _ = try await web.evaluate("document.querySelector('#btn-voice').style.transition = 'none'; null;")
        try await started(1, in: web)
        try await web.call("voiceLevel", 0.6)
        let long = Array(repeating: "Can you explain why the homography matrix has 8 degrees of freedom, and how RANSAC chooses the inliers on this slide?", count: 6).joined(separator: " ")
        for width in [588.0, 420.0, 340.0] {
            web.webView.frame.size.width = width
            try await web.waitFor("window.innerWidth === \(Int(width))")
            for text in ["Can you explain this?", long] {
                try await web.call("voiceText", ["session": 1, "text": text])
                try await Task.sleep(for: .milliseconds(50))
                #expect(try await flag("document.documentElement.scrollWidth <= window.innerWidth", in: web), "page scrolls sideways at \(width)")
                #expect(try await flag("""
                    (() => { const b = document.querySelector('#btn-voice').getBoundingClientRect(), w = document.querySelector('#inputwrap').getBoundingClientRect(),
                               s = document.querySelector('#btn-send').getBoundingClientRect();
                      return b.width >= 26 && b.right <= w.right && b.bottom <= w.bottom && b.top >= w.top && s.top >= w.bottom && s.right <= window.innerWidth;
                    })()
                    """, in: web), "the button leaves the box at \(width)")
                // The words never run under the button: the box's text area ends before it.
                #expect(try await flag("""
                    (() => { const i = document.querySelector('#input'), b = document.querySelector('#btn-voice').getBoundingClientRect(), c = getComputedStyle(i);
                      return i.getBoundingClientRect().right - parseFloat(c.paddingRight) <= b.left + 0.5 && i.scrollWidth <= i.clientWidth + 1;
                    })()
                    """, in: web), "text under the button at \(width)")
            }
            // A long question scrolls in the box (180 px at most) with its newest words in view.
            #expect(try await flag("(i => i.clientHeight <= 181 && i.scrollTop + i.clientHeight >= i.scrollHeight - 2)(document.querySelector('#input'))", in: web))
            if width == 588 { try await snapshot(web, "colearner-voice-listening-588.png") }
        }
        web.webView.frame.size.width = 588
        try await web.waitFor("window.innerWidth === 588")
        try await web.call("voiceText", ["session": 1, "text": "Why does the homography have 8 degrees of freedom?"])
        try await snapshot(web, "colearner-voice-listening-short-588.png")
        try await web.call("setVoice", voice("off", 1))
        try await snapshot(web, "colearner-voice-off-588.png")
        web.webView.appearance = NSAppearance(named: .darkAqua)
        try await started(2, in: web)
        try await web.call("voiceLevel", 0.8)
        try await Task.sleep(for: .milliseconds(150))
        try await snapshot(web, "colearner-voice-listening-dark-588.png")
    }

    /// With COLEARNER_TEST_SNAPSHOTS set, a picture of the page: in that folder when it names one, else in /tmp.
    private func snapshot(_ web: ChatWebFixture, _ name: String) async throws {
        guard let value = ProcessInfo.processInfo.environment["COLEARNER_TEST_SNAPSHOTS"] else { return }
        let folder = value.hasPrefix("/") ? URL(fileURLWithPath: value) : URL(fileURLWithPath: "/tmp")
        try await web.snapshot(to: folder.appendingPathComponent(name))
    }
}
