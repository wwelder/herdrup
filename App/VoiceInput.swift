import Accelerate
import AVFoundation
import HerdrKit
import Speech
import SwiftUI

/// On-device voice dictation for a text field.
///
/// Tap the mic to start, speak, tap again to stop. A pause does not end it.
/// Recognition runs ON-DEVICE ONLY (private, offline); where the device/locale cannot do
/// it on-device, dictation reports unavailable rather than silently sending audio to
/// Apple's servers — so the permission promise ("stays on your phone") is always true.
/// The recognized text is exposed as a live transcript; `MicButton` appends it to the
/// bound field so it never erases text already typed.
///
/// Deliberately built on `SFSpeechRecognizer` (works on the iOS 17 floor) rather than
/// iOS 26's `SpeechTranscriber`, so nothing here gates compilation on the Xcode 26 SDK;
/// the newer transcriber is a follow-up once the build runner's Xcode is confirmed.
@MainActor
final class SpeechDictator: ObservableObject {
    /// `finishing`: recording has stopped and a machine is transcribing it (`start(transcribe:)`).
    enum State: Equatable { case idle, requesting, recording, finishing, denied, unavailable }

    @Published private(set) var state: State = .idle
    /// The live transcript of the CURRENT dictation session (partial results → final).
    @Published private(set) var transcript: String = ""
    /// A user-facing note (permission denied, unavailable), surfaced by `MicButton`.
    @Published private(set) var note: String?

    /// Chosen when a session starts (see `DictationLocale`), so a language the user sets
    /// up while the app is running is picked up without a relaunch.
    private var recognizer: SFSpeechRecognizer?
    private let engine = AVAudioEngine()
    /// The recognition request the audio tap feeds. Held in a lock-guarded box because
    /// the tap runs on an audio thread and the request is SWAPPED on every segment roll
    /// (see `rollSegment`) while the engine + tap keep running uninterrupted.
    private let box = RequestBox()
    private var task: SFSpeechRecognitionTask?
    /// Every recognition result of the session, per segment (one per task), folded into a
    /// transcript that never loses dictated text: not when the recognizer restarts its
    /// transcription after a pause, not at a roll, not at stop.
    private var accumulator = TranscriptAccumulator()
    /// What to do after each callback, with the cap on consecutive error-driven rolls.
    private var recovery = DictationRecovery()
    /// Rolls the recognition task over before `SFSpeechRecognizer`'s ~1-minute audio
    /// ceiling, so it never reaches the window where it would drop earlier text.
    private var rollTimer: Timer?
    /// Seconds a single recognition task runs before we roll it over to a fresh one — under
    /// Apple's ~60s ceiling with margin.
    private let segmentSeconds: TimeInterval = 50
    /// The agent session's audio out (`start(agent:)`), nil otherwise.
    private var agentAudio: AsyncStream<Data>.Continuation?
    /// The session a machine transcribes at stop (`start(transcribe:)`), nil otherwise.
    private var machineSession: (recording: PCMRecording, transcribe: @MainActor (Data) async throws -> String)?
    /// That transcription while it is under way (`finishing`), so it can be cancelled.
    private var transcription: Task<Void, Never>?
    /// Bumped on every stop/finalize/roll. An in-flight recognition callback captures its
    /// generation and no-ops if it no longer matches, so a stale callback from a retired
    /// task can't touch a newer one.
    private var generation = 0
    /// Receives the input level (RMS of each tapped buffer) on the main actor while
    /// recording, for the composer's waveform and glow. Measured in the tap that already
    /// feeds recognition, so it costs no second audio path.
    var levelHandler: ((Float) -> Void)? {
        get { levelRelay.handler }
        set { levelRelay.handler = newValue }
    }
    private let levelRelay = VoiceLevelRelay()

    var isRecording: Bool { state == .recording }
    /// Busy from the moment the mic is tapped (permission acquisition) through recording.
    /// Callers gate Send on this so a rapid Send DURING permission acquisition can't clear
    /// the field out from under a session that is about to start (and then have the next
    /// partial restore the just-sent text).
    var isBusy: Bool { state == .recording || state == .requesting || state == .finishing }

    /// Start a dictation session, requesting mic + speech permission on first use.
    func start() {
        // Block re-entry while a start is already in flight or a session is live: a rapid
        // double-tap would otherwise install a SECOND tap on the input node (a crash) and
        // spawn a second recognition task.
        guard !isBusy else { return }
        accumulator.reset()
        recovery = DictationRecovery()
        transcript = ""
        note = nil
        state = .requesting
        requestPermissions { [weak self] granted in
            guard let self else { return }
            // A stop() (or another start) may have superseded this request meanwhile.
            guard self.state == .requesting else { return }
            guard !VoiceCallController.shared.active else { self.state = .idle; return }
            guard granted else {
                self.state = .denied
                self.note = "To dictate, enable Microphone and Speech Recognition for herdrup in Settings."
                return
            }
            do {
                try self.beginSession()
            } catch {
                self.teardown()
                self.state = .unavailable
                self.note = "Couldn't start dictation. Try again."
            }
        }
    }

    /// Start talking to the agent instead: the mic goes to `send` as 16 kHz mono s16le
    /// chunks and the AGENT transcribes (Claude Code's voice, `HerdrClient.streamAgentVoice`),
    /// so nothing is recognized here and `transcript` stays empty. A failure `send` reports
    /// while still recording ends the session with its note.
    func start(agent send: @escaping @MainActor (AsyncStream<Data>) async throws -> Void) {
        startMic(deniedNote: "To talk to the agent, enable Microphone for herdrup in Settings.") {
            try self.beginAgentSession(send)
        }
    }

    /// Record for a machine to transcribe: nothing is recognized on the phone. The mic is
    /// kept as 16 kHz mono s16le, and at stop `transcribe` (`VoiceTranscriber`) turns all of
    /// it into `transcript` while the state is `finishing`.
    func start(transcribe: @escaping @MainActor (Data) async throws -> String) {
        #if DEBUG
        // A recording from a file instead of the mic, so a simulator run can check the path
        // from the mic button to the agent without audio hardware.
        if let path = ProcessInfo.processInfo.environment["HERDR_DEBUG_VOICE_PCM"],
           let pcm = FileManager.default.contents(atPath: path), !isBusy {
            transcript = ""
            note = nil
            machineSession = (PCMRecording(pcm), transcribe)
            state = .recording
            return
        }
        #endif
        startMic(deniedNote: "To dictate, enable Microphone for herdrup in Settings.") {
            let recording = PCMRecording()
            try self.tapPCM { [weak self] chunk in
                if !recording.append(chunk) { Task { @MainActor in self?.stopFull(recording) } }
            }
            self.machineSession = (recording, transcribe)
            self.state = .recording
        }
    }

    /// The recording is full: stop there and say so, rather than record on unheard.
    private func stopFull(_ recording: PCMRecording) {
        guard state == .recording, machineSession?.recording === recording else { return }
        stop()
        note = "Ten minutes is the most one dictation takes, so it stopped there. Tap the mic to carry on."
    }

    /// The mic-only start `start(agent:)` and `start(transcribe:)` share: permission, then `begin`.
    private func startMic(deniedNote: String, begin: @escaping @MainActor () throws -> Void) {
        guard !isBusy else { return }
        transcript = ""
        note = nil
        state = .requesting
        AVAudioApplication.requestRecordPermission { granted in
            Task { @MainActor in
                guard self.state == .requesting else { return }
                guard !VoiceCallController.shared.active else { self.state = .idle; return }
                guard granted else {
                    self.state = .denied
                    self.note = deniedNote
                    return
                }
                do {
                    try begin()
                } catch {
                    self.teardown()
                    self.state = .unavailable
                    self.note = "Couldn't start the mic. Try again."
                }
            }
        }
    }

    /// Stop the current session and finalize; the transcript stays put. A session a machine
    /// transcribes gets its words now.
    func stop() {
        guard state == .recording || state == .requesting else { return }
        generation &+= 1   // invalidate any in-flight callbacks from this session
        finishAudio()
        state = .idle
        guard let (recording, transcribe) = machineSession else { return }
        machineSession = nil
        // ponytail: sent whole after the stop (32 KB a second); stream it while recording
        // if long dictations ever wait too long for their words.
        let pcm = recording.data
        guard pcm.count >= 9_600 else { return }   // under 0.3 s: a tap and a second thought
        state = .finishing
        let session = generation
        transcription = Task { @MainActor in
            var words: String?, failure: String?
            do {
                words = try await transcribe(pcm)
            } catch TransportError.machineCommandFailed(let stderr) {
                failure = stderr
            } catch {
                failure = "Couldn't reach the machine that transcribes voice."
            }
            // Given up on meanwhile (`cancelFinishing`): the words have nowhere to go.
            guard generation == session else { return }
            transcription = nil
            if let words { transcript = words }
            if let failure { note = failure }
            state = .idle
        }
    }

    /// Give up on a transcription a machine is taking too long over (`finishing`): the
    /// attempt is cancelled, which closes its connection (`CitadelTransport.transcribe`),
    /// and the recording is dropped.
    func cancelFinishing() {
        guard state == .finishing else { return }
        generation &+= 1
        transcription?.cancel()
        transcription = nil
        state = .idle
    }

    // MARK: - internals

    private func requestPermissions(_ completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { auth in
            let speechOK = auth == .authorized
            // AVAudioApplication.requestRecordPermission is the iOS 17+ replacement for
            // the deprecated AVAudioSession.requestRecordPermission.
            AVAudioApplication.requestRecordPermission { micOK in
                Task { @MainActor in completion(speechOK && micOK) }
            }
        }
    }

    private func beginSession() throws {
        let choice = DictationLocale.choose()
        recognizer = choice.recognizer
        guard let recognizer else {
            state = .unavailable
            note = choice.unavailableNote
            return
        }

        takeMic()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        // The tap runs for the WHOLE dictation and feeds whatever request is current in
        // the box; only the request + task are swapped on a segment roll, never the engine.
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let box = self.box
        let relay = levelRelay
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            box.append(buffer)
            relay.publish(VoiceLevelRelay.rms(of: buffer))
        }
        // Ready the first request BEFORE the engine runs, so the very first audio buffers
        // have a request to go to (the box is otherwise nil for a beat and drops them).
        state = .recording
        startSegment(recognizer: recognizer)
        engine.prepare()
        try engine.start()

        // Roll the recognition task over before SFSpeechRecognizer's ~1-minute ceiling.
        // segmentSeconds keeps ~10s of margin under it; that margin is a heuristic, so it's
        // tuned conservatively.
        rollTimer = Timer.scheduledTimer(withTimeInterval: segmentSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.rollSegment() }
        }
    }

    /// Begin one recognition segment: a fresh request + task on the already-running engine.
    /// The OUTGOING task is NOT cancelled — `box.set` ends its request so it delivers a full
    /// FINAL result (the tail it was still recognising after the swap), which lands in its
    /// own segment. Cancelling would discard that final and lose the words in it.
    private func startSegment(recognizer: SFSpeechRecognizer) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        box.set(request)   // ends the previous request (it finalizes), routes audio here

        generation &+= 1
        let gen = generation
        accumulator.begin(segment: gen)
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            // Read the result here, on the recognizer's queue, so only plain values hop to the
            // main actor.
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            // Where the words sit in this task's audio: lets the accumulator tell a result
            // that starts after the text shown from one that re-transcribes it.
            let audio = result.flatMap { r in
                TranscriptAccumulator.audio(
                    ofSegments: r.bestTranscription.segments.map { ($0.timestamp, $0.duration) }
                )
            }
            let failed = error != nil
            Task { @MainActor in
                guard let self, self.state == .recording else { return }
                // Apply the result first: a callback can carry the last partial AND the error
                // that ended the task.
                if let text {
                    self.accumulator.result(text, segment: gen, isFinal: isFinal, audio: audio)
                }
                // A task that failed without a final keeps what it showed.
                if failed { self.accumulator.end(segment: gen) }
                self.transcript = self.accumulator.text
                switch self.recovery.after(
                    activeSegment: gen == self.generation, hasResult: text != nil,
                    isFinal: isFinal, failed: failed
                ) {
                case .keepListening:
                    break
                case .nextSegment:
                    // Finalized on a natural pause: keep going (a pause doesn't stop dictation).
                    self.startSegment(recognizer: recognizer)
                case .roll:
                    // Roll on error (routinely the ceiling).
                    self.rollSegment()
                case .stop:
                    self.note = "Dictation stopped. Tap the mic to start again."
                    self.stop()
                }
            }
        }
    }

    /// Roll to a fresh segment before the recognizer's ceiling. The current segment stays
    /// on screen and its task is left to FINALIZE; its final replaces its text in place.
    private func rollSegment() {
        guard state == .recording, let recognizer else { return }
        startSegment(recognizer: recognizer)   // box.set ends the rolled request -> it finalizes
    }

    /// Starts the mic and hands `onChunk` its audio as 16 kHz mono s16le, on the audio thread.
    private func tapPCM(_ onChunk: @escaping @Sendable (Data) -> Void) throws {
        takeMic()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard let pcm = PCM16k(from: format) else { throw CocoaError(.featureUnsupported) }
        let relay = levelRelay
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            relay.publish(VoiceLevelRelay.rms(of: buffer))
            if let chunk = pcm.convert(buffer) { onChunk(chunk) }
        }
        engine.prepare()
        try engine.start()
    }

    private func beginAgentSession(_ send: @escaping @MainActor (AsyncStream<Data>) async throws -> Void) throws {
        let (audio, continuation) = AsyncStream<Data>.makeStream()
        agentAudio = continuation
        try tapPCM { continuation.yield($0) }
        state = .recording
        let gen = generation
        Task { @MainActor in
            var failure: String?
            do { try await send(audio) } catch {
                if case TransportError.machineCommandFailed(let stderr) = error { failure = stderr }
                else { failure = "Lost the agent's voice channel." }
            }
            // Only a session still recording ended on the machine's side; after stop() the
            // channel closing is expected.
            guard self.generation == gen, self.state == .recording else { return }
            self.note = failure
            self.stop()
        }
    }

    private func finishAudio() {
        // The agent's stream ends on a beat of silence, so the last word is never cut.
        agentAudio?.yield(Data(count: 9_600))
        agentAudio?.finish()
        agentAudio = nil
        rollTimer?.invalidate()
        rollTimer = nil
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        // Keep everything on screen, including segments still owed a final.
        accumulator.finish()
        transcript = accumulator.text
        box.set(nil)   // ends the current request
        task?.cancel()
        task = nil
        if Self.micHolders.contains(self) {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            Self.micHolders.remove(self)
        }
    }

    /// The dictators that hold the mic, from taking the audio session to letting it go. Weak,
    /// so one that goes away while recording does not hold it on.
    private static let micHolders = NSHashTable<SpeechDictator>.weakObjects()
    /// Some dictation has the mic: Gram's speaker does not play meanwhile.
    static var micInUse: Bool { !micHolders.allObjects.isEmpty }

    private func takeMic() {
        Self.micHolders.add(self)
        GramReadAloud.shared.micTaken()
    }

    private func teardown() {
        finishAudio()
        machineSession = nil
    }
}

/// Which language dictation listens in.
///
/// `SFSpeechRecognizer()` uses the region format locale alone. That is often not a
/// language the phone can transcribe on-device: an English phone set to an Italian
/// region is "en_IT", and an on-device model exists only for the languages whose
/// Dictation assets are installed. Try, in order, the region locale, the preferred
/// languages, then the keyboards in use, mapping each to a locale the recognizer
/// supports. Take the first that is available and can run on-device. We never fall back
/// to Apple's servers: the permission copy promises speech stays on the phone.
enum DictationLocale {
    struct Choice {
        let recognizer: SFSpeechRecognizer?
        let unavailableNote: String
    }

    @MainActor
    static func choose() -> Choice {
        let supported = SFSpeechRecognizer.supportedLocales()
        var tried = Set<String>()
        var languages: [String] = []
        var installedButBusy = false
        for candidate in candidates() {
            for locale in ranked(candidate, in: supported) where tried.insert(locale.identifier).inserted {
                guard let recognizer = SFSpeechRecognizer(locale: locale),
                      recognizer.supportsOnDeviceRecognition else { continue }
                if recognizer.isAvailable { return Choice(recognizer: recognizer, unavailableNote: "") }
                installedButBusy = true
            }
            if let code = candidate.language.languageCode?.identifier, !languages.contains(code) {
                languages.append(code)
            }
        }
        if installedButBusy {
            return Choice(recognizer: nil, unavailableNote: "Dictation isn't available right now.")
        }
        let names = languages.prefix(2).compactMap { Locale.current.localizedString(forLanguageCode: $0) }
        let language = names.isEmpty ? "your language" : names.joined(separator: " or ")
        return Choice(
            recognizer: nil,
            unavailableNote: "On-device dictation isn't set up for \(language). Turn on Dictation in "
                + "Settings › General › Keyboard, let the language download, then try again.")
    }

    /// Locales to try, most specific first, without duplicates.
    @MainActor
    static func candidates() -> [Locale] {
        var identifiers = [Locale.current.identifier]
        identifiers += Locale.preferredLanguages
        identifiers += UITextInputMode.activeInputModes.compactMap(\.primaryLanguage)
        var seen = Set<String>()
        return identifiers
            .filter { $0 != "dictation" && $0 != "emoji" }
            .compactMap { seen.insert($0).inserted ? Locale(identifier: $0) : nil }
    }

    /// Every supported locale in `wanted`'s language, best first: the same region, then
    /// the phone's own region, then the rest in a stable order. Only some of these have
    /// an on-device model, so the caller tries them in turn.
    static func ranked(_ wanted: Locale, in supported: Set<Locale>) -> [Locale] {
        guard let language = wanted.language.languageCode?.identifier else { return [] }
        func region(_ locale: Locale) -> String? { locale.region?.identifier }
        func rank(_ locale: Locale) -> Int {
            if region(locale) == region(wanted) { return 0 }
            if region(locale) == region(Locale.current) { return 1 }
            return 2
        }
        return supported
            .filter { $0.language.languageCode?.identifier == language }
            .sorted { (rank($0), $0.identifier) < (rank($1), $1.identifier) }
    }
}

/// Converts the mic's buffers to the 16 kHz mono s16le the agent's voice expects. Used only
/// on the audio tap's thread.
final class PCM16k: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let format: AVAudioFormat

    init?(from input: AVAudioFormat) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: format) else { return nil }
        self.format = format
        self.converter = converter
    }

    func reset() { converter.reset() }

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData else { return nil }
        return Data(bytes: samples[0], count: Int(out.frameLength) * 2)
    }
}

/// The mic's 16 kHz PCM for a machine to transcribe (`SpeechDictator.start(transcribe:)`),
/// appended on the audio thread and read once at stop.
private final class PCMRecording: @unchecked Sendable {
    /// Ten minutes, the most a voice host takes (scripts/voice-host/server.py).
    static let maxBytes = 32_000 * 600
    private let lock = NSLock()
    private var bytes: Data
    init(_ bytes: Data = Data()) { self.bytes = bytes.prefix(Self.maxBytes) }
    /// False once it is full: the chunk was not kept.
    func append(_ chunk: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard bytes.count + chunk.count <= Self.maxBytes else { return false }
        bytes.append(chunk)
        return true
    }
    var data: Data {
        lock.lock(); defer { lock.unlock() }
        return bytes
    }
}

/// Thread-safe holder for the current recognition request. The audio tap (an audio thread)
/// appends buffers through this while the main actor SWAPS the request on each segment roll.
/// A single `NSLock` around one reference is enough — append and set never contend for long.
private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    /// Install a new request (or nil to clear); ends the one it replaces so its recognizer
    /// finalizes rather than leaking the audio pipeline.
    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock(); let old = request; request = r; lock.unlock()
        old?.endAudio()
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let r = request; lock.unlock()
        r?.append(buffer)
    }
}

/// A mic button that dictates into a bound text field. The recognized text is APPENDED
/// to whatever is already in the field (captured when recording starts), so dictation
/// never erases what the user typed. Idle shows a mic; recording shows a red stop icon.
/// Recording auto-stops when the app backgrounds, when the enclosing surface goes
/// inactive (a keep-mounted terminal pane that is no longer front — so the mic is never
/// hot behind a hidden pane), or when the button leaves the hierarchy.
struct MicButton: View {
    @Binding var text: String
    /// Idle tint (matches the sibling composer/reply glyphs at each site).
    var tint: Color = Palette.textDim
    /// False when the enclosing surface is backgrounded (e.g. a keep-mounted terminal
    /// pane that is no longer front): recording auto-stops so the mic never runs hidden.
    var isActive: Bool = true
    /// Mirrors the live recording state out to the parent (used to disable the field
    /// while dictating and to suppress the terminal's ctrl-chord interception).
    var recording: Binding<Bool>?
    /// Called when a dictation session begins — e.g. to disarm a pending ctrl chord.
    var onStart: () -> Void = {}
    /// Called when the owner taps the mic to stop, the one stop that means "I'm done":
    /// not leaving the page, the scene going inactive, the parent's stop or the time limit.
    var onStopTapped: () -> Void = {}
    /// Set for an agent with its own voice mode: the mic streams to it and the agent
    /// transcribes into its prompt (`SpeechDictator.start(agent:)`); the field is untouched.
    var agentVoice: (@MainActor (AsyncStream<Data>) async throws -> Void)?
    /// Set where a saved machine transcribes (`VoiceTranscriber`): the mic records, and at
    /// stop the machine's words are appended to the field (`SpeechDictator.start(transcribe:)`).
    var transcribe: (@MainActor (Data) async throws -> String)?
    /// Bumped by the parent to stop recording, e.g. when the owner sends mid-dictation.
    var stopToken: Int = 0
    /// The parent is waiting on the agent to write the last words: a spinner, not the mic.
    var finishing: Bool = false

    @Environment(\.scenePhase) private var scenePhase
    /// The enclosing composer's level meter, when there is one; it drives the waveform
    /// and the glowing border.
    @Environment(VoiceLevelMeter.self) private var meter: VoiceLevelMeter?
    @StateObject private var dictator = SpeechDictator()
    /// The field's content when recording started; the transcript is appended after it.
    @State private var base: String = ""
    @State private var showNote = false
    /// A spinner instead of the mic: the parent's wait for the agent, or a machine transcribing.
    private var isFinishing: Bool { finishing || dictator.state == .finishing }

    var body: some View {
        Button {
            if dictator.isRecording {
                dictator.stop()
                onStopTapped()
            } else if dictator.state == .finishing {
                dictator.cancelFinishing()   // the way out of a machine that never answers
            } else {
                base = text
                onStart()
                let meter = meter
                dictator.levelHandler = { level in meter?.push(level) }
                if let agentVoice {
                    dictator.start(agent: agentVoice)
                } else if let transcribe {
                    dictator.start(transcribe: transcribe)
                } else {
                    dictator.start()
                }
            }
        } label: {
            ZStack {
                if dictator.state == .requesting || isFinishing {
                    ProgressView().controlSize(.small).tint(Palette.textDim)
                        .frame(width: 44, height: 44)
                } else {
                    ComposerActionIcon(
                        image: dictator.isRecording ? Image(systemName: "stop.circle.fill") : Image("ComposerMic"),
                        tint: dictator.isRecording ? Palette.died : tint
                    )
                    .contentTransition(.symbolEffect(.replace))
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: dictator.state)
        }
        .buttonStyle(.plain)
        // An outstanding machine transcription has already released the mic.
        // The spinner must remain tappable to cancel it and unlock the field.
        .disabled((finishing || VoiceCallController.shared.active) &&
                  !dictator.isRecording && dictator.state != .finishing)
        .background { if dictator.isRecording { VoiceRipples() } }
        .accessibilityLabel(finishing ? "Finishing dictation"
                            : dictator.state == .finishing ? "Transcribing. Tap to cancel."
                            : dictator.isRecording ? "Stop dictation" : "Dictate")
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: dictator.isRecording)
        // Live-append the transcript to the bound field as partial results arrive.
        .onChange(of: dictator.transcript) { _, t in
            guard !t.isEmpty else { return }
            text = base.isEmpty ? t : base + " " + t
        }
        // Mirror BUSY (requesting-or-recording), so the parent gates Send from the moment
        // the mic is tapped — not only once recognition is live.
        .onChange(of: dictator.state) { _, state in
            recording?.wrappedValue = dictator.isBusy
            if state == .recording { meter?.begin() } else if state != .requesting { meter?.end() }
        }
        .onChange(of: stopToken) { _, _ in dictator.stop() }
        .onChange(of: isActive) { _, active in if !active { dictator.stop() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { dictator.stop() } }
        .onDisappear {
            dictator.stop()
            dictator.cancelFinishing()   // nowhere left for the words to go
        }
        .onChange(of: dictator.note) { _, n in showNote = n != nil }
        .alert("Dictation", isPresented: $showNote, presenting: dictator.note) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
    }
}

/// Speech to text for the mic on a saved machine: the voice host, the one that has
/// `herdrup-transcribe` (docs/voice.md). The recording goes there over SSH and the words
/// come back for the reply field, so the pane's own machine needs no audio setup.
@MainActor
enum VoiceTranscriber {
    /// `SavedHost.id.uuidString` of the machine that transcribed last. It is asked first.
    static let machineKey = "voice.machine"

    /// Whether there is a machine to ask: the pane's own over SSH, or a saved one.
    static func canAsk(near client: HerdrClient) -> Bool {
        client.isSSHMachine || SavedHostsStore.shared.hosts.contains { FleetClients.shared.client(for: $0) != nil }
    }

    /// What was said in `pcm` (16 kHz mono s16le). Asks the machine that transcribed last,
    /// then the pane's own, then every other saved machine, and remembers the one that answers.
    // ponytail: one after another, so a first use waits out a saved machine that is switched
    // off. Ask them together, or add a Settings picker like Feed's, if that ever bites.
    static func transcribe(_ pcm: Data, near client: HerdrClient) async throws -> String {
        let last = UserDefaults.standard.string(forKey: machineKey)
        var candidates: [(id: String?, client: HerdrClient)] = [(nil, client)]
        for host in SavedHostsStore.shared.hosts {
            guard let saved = FleetClients.shared.client(for: host) else { continue }
            let id = host.id.uuidString
            if id == last { candidates.insert((id, saved), at: 0) } else { candidates.append((id, saved)) }
        }
        var failure: Error?
        for candidate in candidates {
            try Task.checkCancellation()   // given up on: ask no further machine
            do {
                guard let text = try await candidate.client.transcribe(pcm: pcm) else { continue }
                if let id = candidate.id { UserDefaults.standard.set(id, forKey: machineKey) }
                return text
            } catch {
                failure = failure ?? error
            }
        }
        throw failure ?? TransportError.machineCommandFailed(
            stderr: "None of your machines transcribes voice yet. Set one up with scripts/voice-host/install.sh from the herdrup repo.")
    }
}
