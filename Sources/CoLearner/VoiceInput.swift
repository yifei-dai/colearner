import AppKit
import AVFoundation
import Speech

// Voice input for the chat box: the microphone button (or ⌘D) listens, speech is turned into text on this Mac
// (Apple's SpeechAnalyzer, macOS 26 or later; nothing is sent anywhere), and the words appear in the question box as
// they are heard. The page (chat.js) decides where they go; this file runs the microphone and the transcriber.

/// What the chat box shows of it.
enum VoicePhase: String {
    case off
    /// Asked to start: microphone permission, the speech model (a one-time download per language).
    case starting
    case listening
    /// Stopped: the last words are still being settled.
    case finishing
}

/// The words heard since the microphone went on: the segments the transcriber has settled, and after them its current
/// guess for what is being said (replaced by every new guess, then by the settled segment).
struct VoiceTranscript: Equatable {
    private(set) var settled = ""
    private(set) var tentative = ""

    var text: String { settled + tentative }

    mutating func add(_ segment: String, isFinal: Bool) {
        if isFinal {
            settled += segment
            tentative = ""
        } else {
            tentative = segment
        }
    }
}

/// Which languages voice input offers, and the one it uses.
enum VoiceLanguages {
    struct Choice: Identifiable, Equatable {
        /// A BCP 47 tag ("en-US"); "" = automatic.
        var id: String
        var name: String
    }

    static let defaultsKey = "voiceLanguage"

    /// The language to listen in: the chosen one when the transcriber still supports it, else the first of the Mac's
    /// preferred languages it supports (`equivalent` maps a language to the transcriber's own locale for it, or nil),
    /// else U.S. English.
    static func pick(chosen: String, preferred: [String], equivalent: (String) async -> String?) async -> String? {
        if !chosen.isEmpty, let match = await equivalent(chosen) { return match }
        for language in preferred {
            if let match = await equivalent(language) { return match }
        }
        return await equivalent("en-US")
    }

    /// The menu in Settings: Automatic, then the Mac's preferred languages, then the rest by name.
    static func menu(supported: [String], preferred: [String], automatic: String?, name: (String) -> String) -> [Choice] {
        var seen = Set<String>()
        let all = supported.filter { seen.insert($0).inserted }
        let first = preferred.filter { all.contains($0) }
        let rest = all.filter { !first.contains($0) }.sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
        let auto = Choice(id: "", name: automatic.map { "Automatic (\(name($0)))" } ?? "Automatic")
        return [auto] + (first + rest).map { Choice(id: $0, name: name($0)) }
    }

    static func name(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }

    /// The Settings menu for this Mac. Empty where voice input isn't available.
    static func available() async -> [Choice] {
        guard #available(macOS 26, *), SpeechTranscriber.isAvailable else { return [] }
        let supported = await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
        var preferred: [String] = []
        for language in Locale.preferredLanguages {
            if let match = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language))?.identifier(.bcp47),
               !preferred.contains(match) { preferred.append(match) }
        }
        let automatic = await pick(chosen: "", preferred: Locale.preferredLanguages, equivalent: equivalent)
        return menu(supported: supported, preferred: preferred, automatic: automatic, name: name)
    }

    @available(macOS 26, *)
    static func equivalent(_ language: String) async -> String? {
        await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language))?.identifier(.bcp47)
    }
}

enum VoiceError: Error, Equatable {
    case unavailable
    /// macOS asked just now and the answer was no.
    case microphoneRefused
    /// Refused earlier: macOS doesn't ask again.
    case microphoneDenied
    case noMicrophone
    case noLanguage
    case noModel(String)
    case audioFormat

    /// The line under the chat box.
    var note: String {
        switch self {
        case .unavailable: return "Voice input needs macOS 26 or later on a Mac that can transcribe speech."
        case .microphoneRefused, .microphoneDenied:
            return "Co-learner isn’t allowed to use the microphone. Allow it in System Settings › Privacy & Security › Microphone."
        case .noMicrophone: return "No microphone was found."
        case .noLanguage: return "Voice input doesn’t support this Mac’s languages. Choose one in Settings › Voice input."
        case .noModel(let language): return "The speech model for \(language) isn’t ready yet. Try again in a moment."
        case .audioFormat: return "The microphone’s sound couldn’t be read."
        }
    }
}

/// Where the sound comes from: the microphone, or (debug builds and tests) a recording.
protocol VoiceAudioSource: AnyObject {
    /// Whether macOS has to allow the microphone first.
    var usesMicrophone: Bool { get }
    /// Starts delivering sound. `onBuffer` runs on the source's own thread; `onEnd` (any thread) says the source stopped
    /// by itself and why.
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onEnd: @escaping (String) -> Void) throws
    func stop()
}

/// The Mac's current input device. Started and stopped on the main thread.
final class MicrophoneSource: VoiceAudioSource {
    let usesMicrophone = true
    /// Made when listening starts (macOS has allowed the microphone by then) and let go when it stops.
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var onEnd: ((String) -> Void)?
    private var reopening = false
    private var reopened = 0

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onEnd: @escaping (String) -> Void) throws {
        self.onBuffer = onBuffer
        self.onEnd = onEnd
        do {
            try open()
        } catch {
            stop()
            throw error
        }
    }

    /// A new engine on whatever the input device is now.
    private func open() throws {
        guard let onBuffer else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // No input device: a tap on such a bus raises an Objective-C exception.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceError.noMicrophone }
        // format nil = the bus's own format, whatever the device delivers (the transcriber's format is made from it).
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in onBuffer(buffer) }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.deviceChanged()
        }
    }

    private func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        self.engine = nil
    }

    /// The sound hardware changed and the engine stopped itself: AirPods taking over, a headset switching to its
    /// microphone mode just after the microphone opened, headphones plugged in. Listening goes on with a new engine on
    /// whatever the input is now (a burst of changes counts once); only when that fails does it end, with a line.
    private func deviceChanged() {
        guard engine != nil, !reopening else { return }
        reopening = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.reopening = false
            guard self.onBuffer != nil else { return }   // stopped meanwhile
            self.close()
            self.reopened += 1
            do {
                guard self.reopened <= 8 else { throw VoiceError.noMicrophone }
                try self.open()
            } catch {
                let onEnd = self.onEnd
                self.stop()
                onEnd?("The microphone changed and couldn’t be opened again, so voice input stopped. Click the microphone to go on.")
            }
        }
    }

    func stop() {
        onBuffer = nil
        onEnd = nil
        close()
    }
}

/// From the source's sound to what the transcriber takes: converts each buffer to the transcriber's format (16 kHz
/// mono for the models so far) and measures how loud it is. Used from the source's thread only.
final class VoiceFeeder {
    let target: AVAudioFormat
    private var converter: AVAudioConverter?
    private var lastLevel = Date.distantPast

    init(target: AVAudioFormat) { self.target = target }

    /// A copy of `buffer` in the transcriber's format (the source reuses its buffers); nil when it can't be converted.
    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0, let sound = Self.mono(buffer) else { return nil }
        if converter == nil || converter?.inputFormat != sound.format {
            converter = AVAudioConverter(from: sound.format, to: target)
            converter?.primeMethod = .none   // live input: no priming with frames that are still to come
        }
        guard let converter else { return nil }
        let frames = (Double(sound.frameLength) * target.sampleRate / sound.format.sampleRate).rounded(.up)
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(frames) + 64) else { return nil }
        var given = false
        var failure: NSError?
        let status = converter.convert(to: out, error: &failure) { _, inputStatus in
            // One buffer per call; "no data now" keeps the converter's state for the next one.
            if given { inputStatus.pointee = .noDataNow; return nil }
            given = true
            inputStatus.pointee = .haveData
            return sound
        }
        guard status != .error, failure == nil, out.frameLength > 0 else { return nil }
        return out
    }

    /// The channels of a multi-channel input mixed into one, so a voice on any of them is heard (the second input of
    /// an audio interface; the converter by itself would take the first channel, or nothing of a layout it doesn't
    /// know). Scaled by 1/√channels: a voice on one channel stays loud enough, the same voice on all of them rarely
    /// clips. A one-channel buffer is returned as it is.
    static func mono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let channels = Int(buffer.format.channelCount), n = Int(buffer.frameLength)
        guard channels > 1 else { return buffer }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate, channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength), let mix = out.floatChannelData?[0] else { return nil }
        out.frameLength = buffer.frameLength
        for i in 0..<n { mix[i] = 0 }
        // Interleaved samples sit in one block (channel c at every stride-th place), others in a block per channel.
        let interleaved = buffer.format.isInterleaved, stride = buffer.stride
        for c in 0..<channels {
            let block = interleaved ? 0 : c, first = interleaved ? c : 0, step = interleaved ? stride : 1
            if let p = buffer.floatChannelData?[block] {
                for i in 0..<n { mix[i] += p[first + i * step] }
            } else if let p = buffer.int16ChannelData?[block] {
                for i in 0..<n { mix[i] += Float(p[first + i * step]) / 32768 }
            } else if let p = buffer.int32ChannelData?[block] {
                for i in 0..<n { mix[i] += Float(p[first + i * step]) / 2_147_483_648 }
            } else {
                return nil
            }
        }
        let gain = Float(1 / Double(channels).squareRoot())
        for i in 0..<n { mix[i] = max(-1, min(1, mix[i] * gain)) }
        return out
    }

    /// How loud the buffer is, 0 (silence) … 1 (loud speech), at most 15 times a second (nil in between).
    func level(_ buffer: AVAudioPCMBuffer, now: Date = Date()) -> Double? {
        guard now.timeIntervalSince(lastLevel) >= 1.0 / 15 else { return nil }
        lastLevel = now
        return Self.loudness(buffer)
    }

    /// −50 dB and quieter = 0, −15 dB and louder = 1 (root mean square of the loudest channel).
    static func loudness(_ buffer: AVAudioPCMBuffer) -> Double {
        let n = Int(buffer.frameLength), stride = buffer.stride
        guard n > 0 else { return 0 }
        // Interleaved samples sit in one block (channel c at every stride-th place), others in a block per channel.
        let interleaved = buffer.format.isInterleaved
        var loudest = 0.0
        for c in 0..<min(Int(buffer.format.channelCount), 8) {
            let block = interleaved ? 0 : c, first = interleaved ? c : 0, step = interleaved ? stride : 1
            var sum = 0.0
            if let p = buffer.floatChannelData?[block] {
                for i in 0..<n { let v = Double(p[first + i * step]); sum += v * v }
            } else if let p = buffer.int16ChannelData?[block] {
                for i in 0..<n { let v = Double(p[first + i * step]) / 32768; sum += v * v }
            } else if let p = buffer.int32ChannelData?[block] {
                for i in 0..<n { let v = Double(p[first + i * step]) / 2_147_483_648; sum += v * v }
            }
            loudest = max(loudest, (sum / Double(n)).squareRoot())
        }
        guard loudest > 0 else { return 0 }
        return min(1, max(0, (20 * log10(loudest) + 50) / 35))
    }
}

/// The microphone button's other half: starts and stops listening and reports the phase, the words and the loudness.
@MainActor
final class VoiceInput {
    /// Whether this Mac can do it at all (the button is hidden where it can't).
    static let isSupported: Bool = {
        if #available(macOS 26, *) { return SpeechTranscriber.isAvailable }
        return false
    }()

    private(set) var phase: VoicePhase = .off
    /// Counts the times listening started: the page drops words of a session it no longer writes down.
    private(set) var session = 0
    private(set) var transcript = VoiceTranscript()

    var onPhase: (() -> Void)?
    /// The whole transcript of a session so far.
    var onText: ((Int, String) -> Void)?
    var onLevel: ((Double) -> Void)?
    /// A line under the chat box (error or not).
    var onNote: ((String, Bool) -> Void)?
    /// The microphone was refused earlier: the app offers System Settings.
    var onMicrophoneDenied: (() -> Void)?

    /// Debug builds and tests put a recording here.
    var makeSource: () -> VoiceAudioSource = { MicrophoneSource() }
    /// Listening ends by itself after this long without a new word.
    var silenceLimit: TimeInterval = 60
    /// The language chosen in Settings ("" = automatic).
    var chosenLanguage: () -> String = { UserDefaults.standard.string(forKey: VoiceLanguages.defaultsKey) ?? "" }

    private var starting: Task<Void, Never>?
    private var run: AnyObject?   // a SpeechRun (macOS 26)
    private var silence: Task<Void, Never>?
    private var resignObserver: NSObjectProtocol?

    init() {
        // The microphone is only on while Co-learner is in front.
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .listening, self.listensToMicrophone else { return }
                self.stop(note: "Voice input stopped when you left Co-learner.")
            }
        }
    }

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    private var listensToMicrophone = false

    private func set(_ p: VoicePhase) {
        guard p != phase else { return }
        phase = p
        if p != .listening { silence?.cancel(); silence = nil }
        onPhase?()
    }

    func toggle() {
        if phase == .off { start() } else { stop() }
    }

    func start() {
        guard phase == .off else { return }
        guard #available(macOS 26, *), SpeechTranscriber.isAvailable else {
            onNote?(VoiceError.unavailable.note, true)
            return
        }
        session += 1
        transcript = VoiceTranscript()
        let id = session
        let source = makeSource()
        listensToMicrophone = source.usesMicrophone
        set(.starting)
        starting = Task { [weak self] in
            do {
                if source.usesMicrophone { try await Self.microphoneAccess() }
                try Task.checkCancellation()
                guard let self, self.session == id, self.phase == .starting else { return }
                let chosen = self.chosenLanguage()
                guard let language = await VoiceLanguages.pick(chosen: chosen, preferred: Locale.preferredLanguages,
                                                              equivalent: VoiceLanguages.equivalent) else { throw VoiceError.noLanguage }
                let run = try await SpeechRun.prepare(language: language) { [weak self] note in
                    guard let self, self.session == id, self.phase == .starting else { return }
                    self.onNote?(note, false)
                }
                try Task.checkCancellation()
                guard self.session == id, self.phase == .starting else { return }
                run.onResult = { [weak self, weak run] text, isFinal in
                    guard let self, let run, self.run === run else { return }
                    self.heard(text, isFinal: isFinal, session: id)
                }
                run.onFailure = { [weak self, weak run] error in
                    guard let self, let run, self.run === run else { return }
                    self.fail(error)
                }
                // A slow start (the model's download, macOS's question) and the student is in another app by now: the
                // microphone doesn't open behind their back.
                if source.usesMicrophone, !(await Self.inFront()) {
                    guard self.session == id, self.phase == .starting else { return }
                    self.cancel()
                    self.onNote?("Voice input didn’t start because Co-learner wasn’t in front. Click the microphone again.", false)
                    return
                }
                try Task.checkCancellation()
                guard self.session == id, self.phase == .starting else { return }
                self.run = run
                // The microphone first, the model after: what is said while the model loads waits in the stream.
                try run.listen(to: source, onLevel: { [weak self] level in
                    DispatchQueue.main.async { MainActor.assumeIsolated { if let self, self.run === run, self.phase == .listening { self.onLevel?(level) } } }
                }, onEnd: { [weak self] reason in
                    DispatchQueue.main.async { MainActor.assumeIsolated { if let self, self.run === run { self.stop(note: reason) } } }
                })
                self.set(.listening)
                self.restartSilenceTimer()
                try await run.analyze()
            } catch is CancellationError {
                // stop() or cancel() already tidied up
            } catch {
                // (Ended by the student meanwhile: whatever the interrupted start threw is not news.)
                guard let self, self.session == id, self.phase != .off else { return }
                self.fail(error)
            }
        }
    }

    /// Stops listening and keeps the words: the last ones are settled (a moment), then the phase is `.off`.
    func stop(note: String? = nil) {
        switch phase {
        case .off, .finishing:
            return
        case .starting:
            cancel()
        case .listening:
            guard #available(macOS 26, *), let run = run as? SpeechRun else { cancel(); return }
            set(.finishing)
            Task { [weak self] in
                await run.finish()
                guard let self, self.run === run else { return }
                self.run = nil
                self.set(.off)
            }
        }
        if let note { onNote?(note, false) }
    }

    /// Ends it at once; nothing more is reported for this session (typing in the box or sending the question).
    func cancel() {
        guard phase != .off else { return }
        starting?.cancel()
        starting = nil
        if #available(macOS 26, *), let run = run as? SpeechRun {
            self.run = nil
            run.silence()   // the microphone is off before this returns
            Task { await run.cancel() }
        }
        run = nil
        set(.off)
    }

    private func heard(_ segment: String, isFinal: Bool, session id: Int) {
        guard id == session, phase == .listening || phase == .finishing else { return }
        let before = transcript.text
        transcript.add(segment, isFinal: isFinal)
        guard transcript.text != before else { return }
        onText?(id, transcript.text)
        if phase == .listening { restartSilenceTimer() }
    }

    private func restartSilenceTimer() {
        silence?.cancel()
        let limit = silenceLimit
        silence = Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled, let self, self.phase == .listening else { return }
            self.stop(note: limit >= 60 ? "Voice input stopped after a minute without speech." : "Voice input stopped: no speech.")
        }
    }

    private func fail(_ error: Error) {
        cancel()
        if let e = error as? VoiceError {
            if e == .microphoneDenied, let onMicrophoneDenied { onMicrophoneDenied() } else { onNote?(e.note, true) }
        } else {
            onNote?("Voice input stopped: \(error.localizedDescription)", true)
        }
    }

    /// Whether the app is the active one, giving it two seconds to come back (macOS's microphone question may have
    /// been in front a moment ago).
    private static func inFront() async -> Bool {
        for _ in 0..<20 {
            if NSApp?.isActive == true { return true }
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return false }
        }
        return NSApp?.isActive == true
    }

    /// Allowed already, or macOS asks now (it asks once).
    private static func microphoneAccess() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceError.microphoneRefused }
        default:
            throw VoiceError.microphoneDenied
        }
    }
}

/// One stretch of listening: the transcriber for a language, fed from a source until it is finished or cancelled.
@available(macOS 26, *)
@MainActor
final class SpeechRun {
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>
    private let feed: AsyncStream<AnalyzerInput>.Continuation
    private var source: VoiceAudioSource?
    private var reader: Task<Void, Never>?
    private var ended = false

    /// A piece of text and whether it is settled (see `VoiceTranscript`).
    var onResult: ((String, Bool) -> Void)?
    var onFailure: ((Error) -> Void)?

    private init(transcriber: SpeechTranscriber, format: AVAudioFormat) {
        self.transcriber = transcriber
        self.format = format
        // The model stays loaded for a while after a run, so the next click starts at once.
        analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .lingering))
        (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
    }

    /// The transcriber for `language` (a tag the transcriber supports), with its model on this Mac: the first use of a
    /// language downloads it, and `progress` gets a line to show meanwhile.
    static func prepare(language: String, progress: @escaping (String) -> Void) async throws -> SpeechRun {
        let transcriber = SpeechTranscriber(locale: Locale(identifier: language), transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        let name = VoiceLanguages.name(language)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            let line = { (fraction: Double) in
                "Getting the speech model for \(name), needed once… \(Int((min(1, max(0, fraction)) * 100).rounded())) %"
            }
            progress(line(request.progress.fractionCompleted))
            let ticker = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { progress(line(request.progress.fractionCompleted)) }
                }
            }
            defer { ticker.cancel() }
            try await request.downloadAndInstall()
        }
        // Only an installed model has a format.
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw VoiceError.noModel(name)
        }
        return SpeechRun(transcriber: transcriber, format: format)
    }

    /// The source starts delivering sound into the transcriber's stream.
    func listen(to source: VoiceAudioSource, onLevel: @escaping (Double) -> Void, onEnd: @escaping (String) -> Void) throws {
        let feeder = VoiceFeeder(target: format)
        let feed = self.feed
        var unreadable = 0
        try source.start(onBuffer: { buffer in
            if let level = feeder.level(buffer) { onLevel(level) }
            if let converted = feeder.convert(buffer) {
                feed.yield(AnalyzerInput(buffer: converted))
            } else if buffer.frameLength > 0 {
                unreadable += 1
                if unreadable == 20 { onEnd(VoiceError.audioFormat.note) }
            }
        }, onEnd: onEnd)
        self.source = source
    }

    /// Starts the transcriber on the stream and reports what it hears until the run is finished or cancelled.
    func analyze() async throws {
        let results = transcriber.results
        reader = Task { [weak self] in
            do {
                for try await result in results {
                    guard let self, !Task.isCancelled else { return }
                    self.onResult?(String(result.text.characters), result.isFinal)
                }
            } catch {
                // Cancelling the analyzer (cancel(), or finish() giving up) ends the results by throwing.
                guard let self, !self.ended, !(error is CancellationError) else { return }
                self.onFailure?(error)
            }
        }
        try await analyzer.start(inputSequence: input)
    }

    /// No more sound: the transcriber settles the last words (reported as usual), then the run is over. Given up after
    /// five seconds.
    func finish() async {
        silence()
        let analyzer = self.analyzer
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.ended = true
            await analyzer.cancelAndFinishNow()
        }
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await reader?.value
        watchdog.cancel()
        ended = true
    }

    func cancel() async {
        ended = true
        silence()
        reader?.cancel()
        await analyzer.cancelAndFinishNow()
    }

    /// The source stops and the transcriber gets no more sound.
    func silence() {
        source?.stop()
        source = nil
        feed.finish()
    }
}

#if DEBUG
/// A recording played as if spoken into the microphone, at the speed it was spoken (debug scripts and tests).
final class RecordingSource: VoiceAudioSource {
    let usesMicrophone = false
    let url: URL
    /// 1 = as spoken; larger = faster.
    var speed = 1.0
    private var stopped = false
    private let lock = NSLock()
    private(set) var played = false

    init(url: URL) { self.url = url }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onEnd: @escaping (String) -> Void) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let speed = self.speed
        Thread.detachNewThread { [self] in
            while file.framePosition < file.length {
                lock.lock(); let over = stopped; lock.unlock()
                if over { return }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048),
                      (try? file.read(into: buffer, frameCount: 2048)) != nil, buffer.frameLength > 0 else { break }
                onBuffer(buffer)
                Thread.sleep(forTimeInterval: Double(buffer.frameLength) / format.sampleRate / speed)
            }
            lock.lock(); played = true; lock.unlock()
        }
    }

    var finishedPlaying: Bool { lock.lock(); defer { lock.unlock() }; return played }

    func stop() { lock.lock(); stopped = true; lock.unlock() }
}
#endif
