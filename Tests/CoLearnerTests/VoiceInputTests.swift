import AVFoundation
import Foundation
import Testing
@testable import CoLearner

/// Voice input's own pieces: the transcript, the language choice, the sound on its way to the transcriber. The chat
/// page's side is in ChatVoiceUITests. Nothing here opens the microphone.
@MainActor
struct VoiceInputTests {
    @Test func aTranscriptIsItsSettledSegmentsAndTheCurrentGuess() {
        var t = VoiceTranscript()
        #expect(t.text == "")
        t.add("Can", isFinal: false)
        t.add("Can you explain", isFinal: false)
        #expect(t.text == "Can you explain")
        // The settled segment replaces the guesses for it.
        t.add("Can you explain this slide?", isFinal: true)
        #expect(t.text == "Can you explain this slide?")
        #expect(t.tentative == "")
        // The next segment brings its own leading space; its guesses come after what is settled.
        t.add(" And", isFinal: false)
        t.add(" And the next", isFinal: false)
        #expect(t.text == "Can you explain this slide? And the next")
        t.add(" And the next one.", isFinal: true)
        #expect(t.text == "Can you explain this slide? And the next one.")
        #expect(t.settled == t.text)
    }

    @Test func theLanguageIsTheChosenOneElseTheMacsFirstSupportedOne() async {
        let supported = ["en-US": "en-US", "en_US": "en-US", "zh-Hans-US": "zh-CN", "zh-CN": "zh-CN", "fr-FR": "fr-FR"]
        let equivalent: (String) async -> String? = { supported[$0] }
        #expect(await VoiceLanguages.pick(chosen: "", preferred: ["en-US", "zh-Hans-US"], equivalent: equivalent) == "en-US")
        #expect(await VoiceLanguages.pick(chosen: "", preferred: ["zh-Hans-US", "en-US"], equivalent: equivalent) == "zh-CN")
        #expect(await VoiceLanguages.pick(chosen: "zh-CN", preferred: ["en-US"], equivalent: equivalent) == "zh-CN")
        // A choice the transcriber no longer supports, or languages it never did: the next best, U.S. English at last.
        #expect(await VoiceLanguages.pick(chosen: "tlh", preferred: ["sw-KE", "fr-FR"], equivalent: equivalent) == "fr-FR")
        #expect(await VoiceLanguages.pick(chosen: "", preferred: ["sw-KE"], equivalent: equivalent) == "en-US")
        #expect(await VoiceLanguages.pick(chosen: "", preferred: ["sw-KE"], equivalent: { _ in nil }) == nil)
    }

    @Test func theLanguageMenuStartsWithAutomaticAndTheMacsLanguages() {
        let names = ["en-US": "English (United States)", "zh-CN": "Chinese (China mainland)", "fr-FR": "French (France)",
                     "de-DE": "German (Germany)", "en-GB": "English (United Kingdom)"]
        let menu = VoiceLanguages.menu(supported: ["fr-FR", "en-GB", "zh-CN", "de-DE", "en-US", "fr-FR"], preferred: ["en-US", "zh-CN", "ja-JP"],
                                       automatic: "en-US") { names[$0] ?? $0 }
        #expect(menu.map(\.id) == ["", "en-US", "zh-CN", "en-GB", "fr-FR", "de-DE"])
        #expect(menu.first?.name == "Automatic (English (United States))")
        #expect(menu[2].name == "Chinese (China mainland)")
        #expect(VoiceLanguages.menu(supported: [], preferred: [], automatic: nil) { $0 }.map(\.name) == ["Automatic"])
    }

    /// `seconds` of a sine at `amplitude` (0 … 1).
    private func tone(_ format: AVAudioFormat, seconds: Double, amplitude: Double, hertz: Double = 440) -> AVAudioPCMBuffer {
        let n = AVAudioFrameCount(format.sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buffer.frameLength = n
        for c in 0..<Int(format.channelCount) {
            for i in 0..<Int(n) {
                let v = amplitude * sin(2 * .pi * hertz * Double(i) / format.sampleRate)
                if let p = buffer.floatChannelData { p[c][i] = Float(v) }
                else if let p = buffer.int16ChannelData { p[c][i] = Int16(v * 32767) }
            }
        }
        return buffer
    }

    @Test func soundIsConvertedToTheTranscribersFormat() throws {
        // What the transcribers so far ask for, and what a Mac's microphone delivers.
        let target = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true))
        let microphone = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let feeder = VoiceFeeder(target: target)
        var seconds = [0, 0], peak = 0
        for i in 0..<20 {   // two seconds, 100 ms at a time: the converter keeps its state between buffers
            let out = try #require(feeder.convert(tone(microphone, seconds: 0.1, amplitude: 0.5)))
            #expect(out.format == target)
            seconds[i / 10] += Int(out.frameLength)
            let samples = try #require(out.int16ChannelData)[0]
            for i in 0..<Int(out.frameLength) { peak = max(peak, abs(Int(samples[i]))) }
        }
        // The resampler holds back its filter's length once (about 16 ms), not with every buffer.
        #expect(seconds[0] > 15600 && seconds[0] <= 16000, "the first second: \(seconds[0]) frames")
        #expect(abs(seconds[1] - 16000) <= 100, "a second of sound stays a second: \(seconds[1]) frames")
        #expect(seconds[0] + seconds[1] <= 32000 && seconds[0] + seconds[1] > 31600, "no sound is made up or lost: \(seconds)")
        // The same tone on both channels at half scale, mixed with 1/√2: about 0.71 of full scale, not clipped.
        #expect(peak > 21000 && peak < 25000, "two channels at half scale mix to 0.71: \(peak)")

        // Another device mid-session (a headset at 24 kHz mono): converted all the same.
        let headset = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let out = try #require(feeder.convert(tone(headset, seconds: 0.5, amplitude: 0.25)))
        #expect(Int(out.frameLength) > 7600 && Int(out.frameLength) <= 8000, "\(out.frameLength) frames")
        // Sound already in the transcriber's format is copied (the source reuses its buffers).
        let same = tone(target, seconds: 0.1, amplitude: 0.5)
        let copy = try #require(VoiceFeeder(target: target).convert(same))
        #expect(copy !== same && copy.frameLength == same.frameLength)
        // Nothing to convert.
        let empty = try #require(AVAudioPCMBuffer(pcmFormat: microphone, frameCapacity: 16))
        #expect(feeder.convert(empty) == nil)
    }

    /// The loudest sample of converted sound (16-bit).
    private func peak(_ buffer: AVAudioPCMBuffer) -> Int {
        guard let samples = buffer.int16ChannelData?[0] else { return -1 }
        return (0..<Int(buffer.frameLength)).map { abs(Int(samples[$0])) }.max() ?? 0
    }

    /// A voice on the second input of a two-channel device (or on any channel of a larger one) still reaches the
    /// transcriber and the level ring: the channels are mixed here, not the first one taken.
    @Test func aVoiceOnAnyChannelIsHeard() throws {
        let target = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true))
        let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let second = tone(stereo, seconds: 0.2, amplitude: 0.5)
        let left = try #require(second.floatChannelData)[0]
        for i in 0..<Int(second.frameLength) { left[i] = 0 }   // the first channel is silent
        let out = try #require(VoiceFeeder(target: target).convert(second))
        #expect(peak(out) > 4000, "the second channel's voice is in the mix: \(peak(out))")
        #expect(VoiceFeeder.loudness(second) > 0.8)

        // Four discrete inputs (an audio interface), the voice on the third.
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        let four = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, interleaved: false, channelLayout: layout)
        let quad = tone(four, seconds: 0.2, amplitude: 0.5)
        let channels = try #require(quad.floatChannelData)
        for c in [0, 1, 3] { for i in 0..<Int(quad.frameLength) { channels[c][i] = 0 } }
        let feeder = VoiceFeeder(target: target)
        let mixed = try #require(feeder.convert(quad))
        #expect(mixed.frameLength > 2800, "\(mixed.frameLength) frames")
        #expect(peak(mixed) > 4000, "the third channel's voice is in the mix: \(peak(mixed))")
        // The same voice on both channels of a stereo microphone doesn't clip in the mix.
        let both = try #require(VoiceFeeder.mono(tone(stereo, seconds: 0.1, amplitude: 0.5)))
        let loudest = (0..<Int(both.frameLength)).map { abs(try! #require(both.floatChannelData)[0][$0]) }.max() ?? 0
        #expect(both.format.channelCount == 1 && loudest > 0.6 && loudest < 0.75, "\(loudest)")
        // One channel is passed on as it is.
        let single = tone(try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)), seconds: 0.05, amplitude: 0.3)
        #expect(VoiceFeeder.mono(single) === single)
        #expect(VoiceFeeder.loudness(quad) > 0.8)

        // Interleaved 16-bit stereo (some USB microphones): the loudest channel counts, read at its own places.
        let packed = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 2, interleaved: true))
        let usb = try #require(AVAudioPCMBuffer(pcmFormat: packed, frameCapacity: 4410))
        usb.frameLength = 4410
        let samples = try #require(usb.int16ChannelData)[0]
        for i in 0..<4410 { samples[2 * i] = 0; samples[2 * i + 1] = Int16(16000 * sin(2 * .pi * 440 * Double(i) / 44100)) }
        #expect(VoiceFeeder.loudness(usb) > 0.8)
        #expect(peak(try #require(VoiceFeeder(target: target).convert(usb))) > 4000)
    }

    @Test func loudnessGoesFromSilenceToSpeech() throws {
        let float = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let int16 = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true))
        #expect(VoiceFeeder.loudness(tone(float, seconds: 0.05, amplitude: 0)) == 0)
        #expect(VoiceFeeder.loudness(tone(float, seconds: 0.05, amplitude: 0.001)) == 0)            // room noise
        let quiet = VoiceFeeder.loudness(tone(float, seconds: 0.05, amplitude: 0.02))                // soft speech
        let normal = VoiceFeeder.loudness(tone(float, seconds: 0.05, amplitude: 0.1))
        #expect(quiet > 0.2 && quiet < normal && normal < 1)
        #expect(VoiceFeeder.loudness(tone(float, seconds: 0.05, amplitude: 0.9)) == 1)
        #expect(abs(VoiceFeeder.loudness(tone(int16, seconds: 0.05, amplitude: 0.1)) - normal) < 0.02)   // same in either sample type

        // Reported at most 15 times a second, however often sound arrives.
        let feeder = VoiceFeeder(target: int16)
        let start = Date()
        let buffer = tone(float, seconds: 0.01, amplitude: 0.1)
        #expect(feeder.level(buffer, now: start) != nil)
        #expect(feeder.level(buffer, now: start.addingTimeInterval(0.02)) == nil)
        #expect(feeder.level(buffer, now: start.addingTimeInterval(0.08)) != nil)
    }

    @Test func everyProblemHasALineForTheChatBox() {
        for e in [VoiceError.unavailable, .microphoneRefused, .microphoneDenied, .noMicrophone, .noLanguage, .noModel("English"), .audioFormat] {
            #expect(e.note.count > 15 && e.note.hasSuffix("."))
        }
        #expect(VoiceError.microphoneDenied.note.contains("Privacy & Security › Microphone"))
        #expect(VoiceError.microphoneRefused.note == VoiceError.microphoneDenied.note)
        #expect(VoiceError.noModel("Chinese").note.contains("Chinese"))
    }

    // MARK: the real transcriber, on a recording (opt-in: COLEARNER_LIVE_VOICE=1)

    nonisolated private static let live = ProcessInfo.processInfo.environment["COLEARNER_LIVE_VOICE"] != nil

    /// A question spoken by the Mac's own voice into a file (no sound is played).
    private func recording(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("colearner-voice-\(UUID().uuidString).aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-o", url.path, text]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path))
        return url
    }

    private func wait(_ what: String, seconds: Double = 30, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { Issue.record("timed out waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The whole way from sound to the words the page gets, with a recording where the microphone would be: live
    /// guesses while it plays, the settled text after Stop, in U.S. English whatever the Mac's language.
    @Test(.enabled(if: live)) func liveARecordedQuestionIsWrittenDownWhileItIsSpoken() async throws {
        let url = try recording("Why does this matrix have eight degrees of freedom? Please show me a short example on this slide.")
        defer { try? FileManager.default.removeItem(at: url) }
        let voice = VoiceInput()
        let source = RecordingSource(url: url)
        voice.makeSource = { source }
        voice.chosenLanguage = { "en-US" }
        var phases: [VoicePhase] = [], texts: [(Int, String)] = [], notes: [String] = [], levels: [Double] = []
        voice.onPhase = { phases.append(voice.phase) }
        voice.onText = { texts.append(($0, $1)) }
        voice.onNote = { text, _ in notes.append(text) }
        voice.onLevel = { levels.append($0) }
        #expect(VoiceInput.isSupported)

        voice.start()
        #expect(voice.phase == .starting && voice.session == 1)
        try await wait("listening") { voice.phase == .listening }
        try await wait("the recording to play") { source.finishedPlaying }
        let whilePlaying = texts.count
        #expect(whilePlaying >= 3, "words should arrive while the question is spoken: \(texts.map(\.1))")
        voice.stop()
        #expect(voice.phase == .finishing)
        try await wait("the last words") { voice.phase == .off }

        #expect(phases == [.starting, .listening, .finishing, .off])
        #expect(notes.isEmpty, "\(notes)")
        #expect(texts.allSatisfy { $0.0 == 1 })
        let said = try #require(texts.last?.1)
        #expect(said == voice.transcript.text && voice.transcript.tentative.isEmpty)
        let words = said.lowercased()
        #expect(words.contains("degrees of freedom") && words.contains("example") && words.contains("slide"), "heard: \(said)")
        #expect(said.contains("?"), "settled text is punctuated: \(said)")
        #expect(levels.contains { $0 > 0.3 } && levels.allSatisfy { $0 >= 0 && $0 <= 1 }, "\(levels.count) levels")

        // The next click starts a new session with an empty transcript.
        let again = RecordingSource(url: url)
        voice.makeSource = { again }
        voice.start()
        #expect(voice.session == 2 && voice.transcript.text.isEmpty)
        try await wait("the second session's first words") { texts.contains { $0.0 == 2 } }
        // Typing or sending ends it at once, and nothing more is reported.
        voice.cancel()
        #expect(voice.phase == .off)
        let count = texts.count
        try await Task.sleep(for: .seconds(1.5))
        #expect(texts.count == count)
    }

    /// What Settings offers on this Mac: Automatic (naming the language it means) first, U.S. English among the rest.
    @Test(.enabled(if: live)) func liveTheSettingsMenuListsThisMacsLanguages() async throws {
        let menu = await VoiceLanguages.available()
        #expect(menu.first?.id == "" && menu.first?.name.hasPrefix("Automatic (") == true, "\(menu.prefix(3))")
        #expect(menu.contains { $0.id == "en-US" } && menu.count > 5)
        #expect(Set(menu.map(\.id)).count == menu.count)
    }

    /// Left on with nobody talking, it stops by itself and says so.
    @Test(.enabled(if: live)) func liveItStopsAfterSilence() async throws {
        let url = try recording("One short question.")
        defer { try? FileManager.default.removeItem(at: url) }
        let voice = VoiceInput()
        voice.makeSource = { RecordingSource(url: url) }
        voice.chosenLanguage = { "en-US" }
        voice.silenceLimit = 3
        var notes: [String] = [], last = ""
        voice.onNote = { text, _ in notes.append(text) }
        voice.onText = { last = $1 }
        voice.start()
        try await wait("listening") { voice.phase == .listening }
        try await wait("it to stop by itself", seconds: 20) { voice.phase == .off }
        #expect(notes == ["Voice input stopped: no speech."])
        #expect(last.lowercased().contains("short question"), "heard: \(last)")
    }

    /// A source that can't start (no input device): a line under the box, and the button is off again.
    @Test(.enabled(if: live)) func liveAMissingMicrophoneIsReported() async throws {
        final class NoDevice: VoiceAudioSource {
            let usesMicrophone = false
            func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onEnd: @escaping (String) -> Void) throws { throw VoiceError.noMicrophone }
            func stop() {}
        }
        let voice = VoiceInput()
        voice.makeSource = { NoDevice() }
        voice.chosenLanguage = { "en-US" }
        var notes: [String] = []
        voice.onNote = { text, error in notes.append((error ? "error: " : "") + text) }
        voice.start()
        try await wait("the failure") { voice.phase == .off }
        #expect(notes == ["error: No microphone was found."])
        // And a click during starting cancels without a note.
        voice.makeSource = { NoDevice() }
        notes = []
        voice.start()
        voice.stop()
        #expect(voice.phase == .off)
        try await Task.sleep(for: .milliseconds(500))
        #expect(notes.isEmpty)
    }
}
