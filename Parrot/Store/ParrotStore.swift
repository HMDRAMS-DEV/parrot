import AppKit
import FluidAudio
import Observation

/// Runs dictation: Option tap starts recording, the next tap stops it, transcribes with the
/// chosen engine, pastes the text, and adds it to history.
@MainActor @Observable
final class ParrotStore {
    enum Phase: Equatable {
        case idle
        case recording(since: Date)
        /// Heard the wake word on its own, waiting for what comes next.
        case awaitingWords(since: Date)
        /// Heard the wake word while the speaker is still talking. Ends when they pause.
        case hearing(since: Date)
        case transcribing
    }

    enum HandsFree: Equatable {
        case off
        case loading
        case listening
        /// The chosen microphone isn't connected. Parrot never falls back to another one.
        case waitingForMic
        /// The screen is locked or asleep.
        case paused
        case failed(String)
    }

    enum CallState: Equatable {
        case off
        case recording(since: Date)
        /// Transcribing what's left after the call ended.
        case finishing
        case summarizing
    }

    enum EngineState: Equatable {
        case loading
        case ready
        case failed(String)
    }

    private(set) var phase = Phase.idle {
        didSet {
            if lastPhraseOn, (phase == .idle) != (oldValue == .idle) { updateListener() }
        }
    }
    /// A model picked in the popover that isn't on this Mac yet. Parrot asks before downloading it.
    enum PendingDownload: Equatable {
        case engine(EngineID)
        case cleaner(CleanerID)

        var name: String {
            switch self {
            case .engine(let id): id.name
            case .cleaner(let id): id.name
            }
        }
    }

    private(set) var engineStates: [EngineID: EngineState] = [:]
    /// How far each loading engine has come, 0 to 1, when it can tell.
    private(set) var engineProgress: [EngineID: Double] = [:]
    /// S1-mini's load. Apple's model needs none.
    private(set) var cleanerState: EngineState?
    /// How far S1-mini's download has come, 0 to 1.
    private(set) var cleanerProgress: Double?
    var pendingDownload: PendingDownload?
    /// The last problem worth showing, cleared by the next successful dictation.
    private(set) var notice: String?
    private(set) var accessibility = Permissions.accessibility

    @ObservationIgnored private(set) lazy var history = History()
    let vocabulary = Vocabulary()
    @ObservationIgnored private(set) lazy var calls = Calls()
    let meetings = Meetings()
    private(set) var callState = CallState.off {
        didSet {
            if lastPhraseOn, (callState == .off) != (oldValue == .off) { updateListener() }
        }
    }
    /// Utterances from the current call still waiting to be transcribed.
    private(set) var callBacklog = 0
    /// The call being recorded, then the last one recorded.
    private(set) var call: Call?
    /// The call that just finished, so the Calls window can open on its notes and summary.
    private(set) var callToShow: Call.ID?
    /// Calls whose summary is being written.
    private(set) var summarizing: Set<UUID> = []
    private var cachedInputs: [AudioInput]?
    // An immediate Option tap or meeting action still resolves the selected mic during discovery.
    var inputs: [AudioInput] { cachedInputs ?? AudioInputs.all() }
    private(set) var handsFree = HandsFree.off
    private let defaults: UserDefaults
    private enum ListeningMode { case off, wakeWord, lastPhrase }
    private var listeningMode: ListeningMode {
        didSet {
            defaults.set(listeningMode == .wakeWord, forKey: Keys.handsFree)
            defaults.set(listeningMode == .lastPhrase, forKey: Keys.lastPhrase)
            updateListener()
        }
    }

    /// The microphone for both modes. nil is the system default.
    var inputUID: String? {
        didSet {
            defaults.set(inputUID, forKey: Keys.input)
            updateListener()
        }
    }

    /// The silence interval used to finish a phrase in Paste last phrase mode.
    var phrasePause: PhrasePause {
        didSet {
            guard phrasePause != oldValue else { return }
            defaults.set(phrasePause.rawValue, forKey: Keys.phrasePause)
            if lastPhraseOn {
                stopPhraseListener()
                updateListener()
            }
        }
    }

    /// Listen all the time for the wake word.
    var handsFreeOn: Bool {
        get { listeningMode == .wakeWord }
        set { listeningMode = newValue ? .wakeWord : .off }
    }

    var lastPhraseOn: Bool {
        get { listeningMode == .lastPhrase }
        set { listeningMode = newValue ? .lastPhrase : .off }
    }

    var listeningForPhrase: Bool { lastPhraseOn && handsFree == .listening }
    private var phraseActivity: PhraseActivity = .quiet
    private var phraseFeedback: PhraseStatus?
    var phraseStatus: PhraseStatus? {
        guard listeningForPhrase else { return nil }
        return phraseFeedback ?? .listening(phraseActivity)
    }

    /// The word that starts hands-free dictation, as the user typed it.
    var wakeWord: String {
        didSet { defaults.set(wakeWord, forKey: Keys.wakeWord) }
    }

    /// The wake word as Parrot hears it, for showing: "Hey jarvis!" is "Jarvis".
    var wakeWordName: String {
        (WakeWord.normalized(wakeWord) ?? WakeWord.standard).capitalized
    }

    /// Tidy punctuation and drop filler words with a small local model before pasting.
    var cleanupOn: Bool {
        didSet {
            defaults.set(cleanupOn, forKey: Keys.cleanup)
            warmCleaner()
        }
    }

    var cleanerID: CleanerID {
        didSet {
            defaults.set(cleanerID.rawValue, forKey: Keys.cleaner)
            warmCleaner()
        }
    }

    var engineID: EngineID {
        didSet {
            if engineID != oldValue {
                endPreview()
                if lastPhraseOn { stopPhraseListener() }
            }
            defaults.set(engineID.rawValue, forKey: Keys.engine)
            warm(engineID)
            if lastPhraseOn { updateListener() }
        }
    }

    @ObservationIgnored private let recorder = Recorder()
    @ObservationIgnored private var preview: (reuse: BatchWindowReuseContext, task: Task<Void, Never>)?
    @ObservationIgnored private var engines: [EngineID: any TranscriptionEngine] = [:]
    @ObservationIgnored private var loads: [EngineID: Task<any TranscriptionEngine, any Error>] = [:]
    @ObservationIgnored private lazy var monitor = OptionTapMonitor { [weak self] in self?.toggle() }
    @ObservationIgnored private let listener = WakeListener()
    @ObservationIgnored private let phraseListener = PhraseListener()
    @ObservationIgnored private let phraseTargetMonitor = PhraseTargetMonitor()
    @ObservationIgnored private var phraseTask: Task<Void, Never>?
    @ObservationIgnored private var phraseInput: AudioInput?
    @ObservationIgnored private var feedbackTimer: Task<Void, Never>?
    @ObservationIgnored private var feedbackTiming = PhraseFeedback()
    @ObservationIgnored private var screen = ScreenState()
    @ObservationIgnored private var started = false
    /// The microphone is opening for a dictation. Taps meanwhile are ignored.
    @ObservationIgnored private var opening = false
    @ObservationIgnored private var awaitingTimeout: Task<Void, Never>?
    /// The utterance being checked for the wake word before it ends, by its start time.
    /// `settled` once it woke Parrot, clearly didn't, or ended. `heard` is what followed the wake
    /// word once it woke Parrot.
    @ObservationIgnored private var early: (start: Date, settled: Bool, checking: Bool, heard: String?)?
    /// The utterance that woke Parrot early, then was cancelled. Its ending is ignored.
    @ObservationIgnored private var cancelledStart: Date?
    @ObservationIgnored private let capture = CallCapture()
    /// Opens the Calls window. Set by the menu bar, which has the openWindow action.
    @ObservationIgnored var openCallsWindow: (() -> Void)?
    @ObservationIgnored private var callWork: [Task<Void, Never>] = []
    /// When either side of the call last said something, and when its meeting is scheduled to end.
    @ObservationIgnored private var lastHeard = Date.now
    @ObservationIgnored private var callEnds: Date?
    @ObservationIgnored private var callWatch: Task<Void, Never>?
    @ObservationIgnored private let appleCleaner = AppleCleaner()
    @ObservationIgnored private let s1Mini = S1MiniCleaner()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        engineID = defaults.string(forKey: Keys.engine).flatMap(EngineID.init) ?? .default
        inputUID = defaults.string(forKey: Keys.input)
        phrasePause = PhrasePause(rawValue: defaults.integer(forKey: Keys.phrasePause)) ?? .default
        listeningMode = defaults.bool(forKey: Keys.lastPhrase) ? .lastPhrase : (defaults.bool(forKey: Keys.handsFree) ? .wakeWord : .off)
        wakeWord = defaults.string(forKey: Keys.wakeWord) ?? WakeWord.standard
        cleanupOn = defaults.object(forKey: Keys.cleanup) as? Bool ?? true
        cleanerID = defaults.string(forKey: Keys.cleaner).flatMap(CleanerID.init) ?? .default

        // Overlap Core ML and Core Audio setup with SwiftUI launch. start() consumes the
        // same load when the menu appears, including any error or download in progress.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        _ = loadTask(for: engineID)
        warmCleaner()
        Task.detached(priority: .userInitiated) { [weak self] in
            AudioInputs.onChange { [weak self] in
                guard let self else { return }
                self.cachedInputs = AudioInputs.all()
                self.updateListener()
            }
            let devices = AudioInputs.all()
            await self?.finishDiscovery(devices)
        }
    }

    private func finishDiscovery(_ devices: [AudioInput]) {
        // A device change or a microphone failure may have already supplied a newer list.
        guard cachedInputs == nil else { return }
        cachedInputs = devices
        updateListener()
    }

    /// The chosen microphone, if it's plugged in.
    var input: AudioInput? {
        inputUID.flatMap { uid in inputs.first { $0.uid == uid } }
    }

    /// Called once the menu bar item appears.
    func start() {
        // Unit tests run inside the app and shouldn't listen to the keyboard or load models.
        guard !started, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        started = true
        monitor.start()
        warm(engineID)
        watchScreen()
        if cachedInputs != nil { updateListener() }
        meetings.onTakeNotes = { [weak self] in self?.takeNotes($0) }
        meetings.start()
        if !Permissions.accessibility { Permissions.promptForAccessibility() }
        // Accessibility is granted in System Settings with no callback, so check back now and then.
        Task {
            while true {
                let trusted = Permissions.accessibility
                // Monitors installed before the grant can stay deaf to other apps, so start over.
                if trusted && !accessibility { monitor.restart() }
                if trusted != accessibility {
                    accessibility = trusted
                    if lastPhraseOn { updateListener() }
                }
                try? await Task.sleep(for: .seconds(accessibility ? 30 : 2))
            }
        }
    }

    func toggle() {
        switch phase {
        case .idle:
            if listeningForPhrase, phraseTask != nil {
                return
            }
            if listeningForPhrase, phraseActivity != .quiet {
                pasteLastPhraseByOption()
            } else {
                Task { await startRecording() }
            }
        case .recording: Task { await finishRecording() }
        case .awaitingWords, .hearing: cancel()
        case .transcribing: break
        }
    }

    /// Stops without transcribing.
    func cancel() {
        switch phase {
        case .recording:
            endPreview()
            _ = recorder.stop()
        case .awaitingWords: awaitingTimeout?.cancel()
        case .hearing: cancelledStart = early?.start
        default: return
        }
        phase = .idle
        Sound.cancel.play()
    }

    private func startRecording() async {
        switch Permissions.microphone {
        case .notDetermined:
            if await Permissions.requestMicrophone() { await startRecording() }
            return
        case .denied, .restricted:
            notice = "Parrot needs the microphone. Turn it on in System Settings."
            Permissions.openMicrophoneSettings()
            return
        default:
            break
        }
        guard !opening else { return }
        opening = true
        if lastPhraseOn { updateListener() }
        defer {
            opening = false
            if lastPhraseOn, phase == .idle { updateListener() }
        }
        do {
            try await recorder.start(from: input)
            // Hands-free may have woken while the microphone opened.
            guard phase == .idle else {
                _ = recorder.stop()
                return
            }
            phase = .recording(since: .now)
            Sound.start.play()
            beginPreview()
        } catch {
            notice = error.localizedDescription
        }
    }

    /// FluidAudio decodes clips longer than 15 seconds in overlapping windows. Cache
    /// finished windows while the user is talking. Bound work to the first three minutes.
    private func beginPreview() {
        guard callState == .off, let engine = engines[engineID] as? ParakeetEngine else { return }
        let reuse = BatchWindowReuseContext(maximumEntries: 32)
        let start = ContinuousClock.now
        let task = Task(priority: .utility) { [weak self] in
            for second in stride(from: 16, through: 180, by: 12) {
                do {
                    try await Task.sleep(until: start + .seconds(second), clock: .continuous)
                    guard !Task.isCancelled, let self, case .recording = self.phase else { return }
                    guard ContinuousClock.now - start < .seconds(180) else { return }
                    let audio = self.recorder.snapshot()
                    guard audio.count > Int(15 * Recorder.sampleRate) else { continue }
                    _ = try await engine.transcribe(audio, reuse: reuse, preview: true)
                } catch {
                    // Cancellation or a failed preview never prevents the full final pass.
                    return
                }
            }
        }
        preview = (reuse, task)
    }

    @discardableResult
    private func endPreview() -> BatchWindowReuseContext? {
        defer { preview = nil }
        preview?.task.cancel()
        return preview?.reuse
    }

    private func finishRecording() async {
        guard case .recording(let since) = phase else { return }
        let samples = recorder.stop()
        let reuse = endPreview()
        Sound.stop.play()
        let audio = Double(samples.count) / Recorder.sampleRate
        // Shorter than this is a double tap, not speech.
        guard audio >= 0.3 else {
            phase = .idle
            return
        }
        phase = .transcribing
        defer { phase = .idle }

        let id = engineID
        let clock = ContinuousClock.now
        do {
            let selected = try await engine(id)
            let text: String
            if let reuse, let parakeet = selected as? ParakeetEngine {
                text = try await parakeet.transcribe(samples, reuse: reuse)
            } else {
                text = try await selected.transcribe(samples)
            }
            await deliver(text.trimmingCharacters(in: .whitespacesAndNewlines), samples: samples, since: since, engine: id, startedWork: clock)
        } catch {
            notice = "\(id.name) failed: \(error.localizedDescription)"
        }
    }

    private func deliver(_ heard: String, samples: [Float], since: Date, engine id: EngineID, startedWork: ContinuousClock.Instant) async {
        guard !heard.isEmpty else {
            notice = "Parrot didn't hear any words."
            return
        }
        let text = await polish(heard)
        let latency = (ContinuousClock.now - startedWork) / .seconds(1)
        let audio = Double(samples.count) / Recorder.sampleRate
        notice = Paster.paste(text) ? nil : "Copied. Give Parrot Accessibility access to paste for you."
        history.add(Dictation(date: since, text: text, engine: id.rawValue, audio: audio, latency: latency, raw: text == heard ? nil : heard), samples: samples)
    }

    /// Custom vocabulary, then cleanup if it's on. S1-mini takes no spelling hints, so the
    /// vocabulary goes in again after it.
    private func polish(_ heard: String) async -> String {
        let terms = vocabulary.terms
        let text = Vocabulary.apply(terms, to: heard)
        guard cleanupOn, let cleaner = readyCleaner else { return text }
        return Vocabulary.apply(terms, to: await Cleanup.guarded(text, with: cleaner, vocabulary: terms.map(\.text)))
    }

    /// The chosen cleaner, unless it can't run yet. A dictation doesn't wait on S1-mini's download.
    private var readyCleaner: (any Cleaner)? {
        switch cleanerID {
        case .apple: AppleCleaner.isAvailable ? appleCleaner : nil
        case .s1Mini: cleanerState == .ready ? s1Mini : nil
        }
    }

    /// Loads S1-mini in the background once cleanup with it is chosen.
    private func warmCleaner() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, cleanupOn, cleanerID == .s1Mini, cleanerState != .loading, cleanerState != .ready else { return }
        cleanerState = .loading
        let load = Task.detached(priority: .utility) { [s1Mini, weak self] in
            _ = try await s1Mini.load { [weak self] fraction in
                Task { @MainActor [weak self] in
                    if self?.cleanerState == .loading { self?.cleanerProgress = fraction }
                }
            }
        }
        Task {
            do {
                try await load.value
                cleanerState = .ready
            } catch {
                cleanerState = .failed(error.localizedDescription)
            }
            cleanerProgress = nil
        }
    }

    /// Picks the model the popover asked about, which starts its download.
    func confirmDownload() {
        switch pendingDownload {
        case .engine(let id):
            engineID = id
        case .cleaner(let id):
            // Pick the model first, so turning cleanup on warms the right one.
            cleanerID = id
            cleanupOn = true
        case nil:
            break
        }
        pendingDownload = nil
    }

    // MARK: Hands-free

    /// Starts or stops listening to match the setting, the microphone, and the screen.
    private func updateListener() {
        guard started else { return }
        // A mode or microphone change discards the wake word that was in progress.
        early = nil
        if case .hearing = phase { phase = .idle }
        if !handsFreeOn, case .awaitingWords = phase {
            awaitingTimeout?.cancel()
            phase = .idle
        }
        if !lastPhraseOn { stopPhraseListener() }
        if !handsFreeOn { listener.stop() }
        guard listeningMode != .off else { handsFree = .off; return }
        guard !screen.away, !lastPhraseOn || (phase == .idle && !opening && callState == .off) else {
            pauseListening(.paused)
            return
        }
        // Hands-free needs a chosen microphone. Listening on the built-in mic all day by accident
        // would be a surprise, so an unplugged mic means wait, not fall back.
        guard let input else {
            pauseListening(.waitingForMic)
            return
        }
        guard Permissions.microphone == .authorized else {
            if Permissions.microphone == .notDetermined {
                pauseListening(.loading)
                Task {
                    _ = await Permissions.requestMicrophone()
                    updateListener()
                }
            } else {
                pauseListening(.failed("Allow microphone access in System Settings."))
            }
            return
        }
        if lastPhraseOn {
            updatePhraseListener(from: input)
            return
        }
        handsFree = .loading
        listener.start(from: input) { [weak self] partial in
            self?.heardPartial(partial)
        } onUtterance: { [weak self] utterance in
            self?.heard(utterance)
        } onFailure: { [weak self] message in
            guard let self, handsFreeOn else { return }
            listener.stop()
            cachedInputs = AudioInputs.all()
            if input.uid == inputUID, inputs.contains(input) {
                handsFree = .failed(message)
            } else {
                updateListener()
            }
        }
        // The detector loads within a second or two. It reports failure through the callback.
        Task {
            try? await Task.sleep(for: .seconds(1))
            if handsFreeOn, handsFree == .loading { handsFree = .listening }
        }
    }

    private func pauseListening(_ state: HandsFree) {
        listener.stop()
        stopPhraseListener()
        handsFree = state
    }

    private func updatePhraseListener(from input: AudioInput) {
        guard accessibility else {
            pauseListening(.failed("Allow Accessibility in System Settings."))
            return
        }
        guard phraseInput != input else { return }
        stopPhraseListener()
        guard engineStates[engineID] == .ready else {
            if case .failed(let error) = engineStates[engineID] { handsFree = .failed(error) }
            else { handsFree = .loading }
            return
        }
        guard phraseTargetMonitor.start(onTap: { [weak self] target in self?.handlePhraseTap(target) }) else {
            handsFree = .failed("Couldn’t detect double-clicks. Turn this mode off and on to retry.")
            return
        }
        phraseInput = input
        handsFree = .loading
        phraseListener.start(from: input, pause: phrasePause) { [weak self] in
            if !Task.isCancelled { self?.handsFree = .listening }
        } onActivity: { [weak self] activity in
            guard let self else { return }
            phraseActivity = activity
            if activity == .speaking, phraseTask == nil, phraseFeedback != .transcribing { clearPhraseFeedback() }
        } onFailure: { [weak self] message in
            self?.pauseListening(.failed(message))
        }
    }

    private func stopPhraseListener() {
        phraseTask?.cancel()
        phraseTask = nil
        clearPhraseFeedback()
        phraseActivity = .quiet
        phraseInput = nil
        phraseListener.stop()
        phraseTargetMonitor.stop()
    }

    private func clearPhraseFeedback() {
        feedbackTimer?.cancel()
        feedbackTimer = nil
        feedbackTiming.clear()
        phraseFeedback = nil
    }

    private func showPhraseFeedback(_ status: PhraseStatus) {
        feedbackTimer?.cancel()
        let now = ContinuousClock.now
        feedbackTiming.finish(status, at: now)
        phraseFeedback = feedbackTiming.status(at: now)
        // Let even very fast transcriptions register in the menu bar. Insertion and
        // handling the next double-click never wait for this display timer.
        feedbackTimer = Task { [weak self, timing = feedbackTiming] in
            var instant = now
            while let next = timing.nextChange(after: instant) {
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                instant = .now
                self?.phraseFeedback = timing.status(at: instant)
            }
        }
    }

    /// Manual Option-tap paste while passive listening is active: stops the current buffered
    /// phrase, transcribes it, runs cleanup/vocabulary, and pastes via Cmd+V in any focused app.
    private func pasteLastPhraseByOption() {
        guard listeningForPhrase, phraseTask == nil else { return }
        guard let engine = engines[engineID] else {
            showPhraseFeedback(.failed)
            return
        }
        let tapUptime = ProcessInfo.processInfo.systemUptime
        let id = engineID
        clearPhraseFeedback()
        phraseTask = Task {
            defer { if !Task.isCancelled { phraseTask = nil } }
            guard !Task.isCancelled else { return }
            let audio = await phraseListener.take(at: tapUptime)
            guard !Task.isCancelled, listeningForPhrase else { return }
            guard let audio else {
                showPhraseFeedback(.noSpeech)
                return
            }
            Sound.stop.play()
            feedbackTiming.start(at: .now)
            phraseFeedback = .transcribing
            let clock = ContinuousClock.now
            let since = Date.now.addingTimeInterval(-Double(audio.count) / Recorder.sampleRate)
            do {
                let text = try await engine.transcribe(audio)
                guard !Task.isCancelled, listeningForPhrase else { return }
                let heard = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !heard.isEmpty else {
                    showPhraseFeedback(.noWords)
                    return
                }
                await deliver(heard, samples: audio, since: since, engine: id, startedWork: clock)
                guard !Task.isCancelled, listeningForPhrase else { return }
                showPhraseFeedback(.pasted)
            } catch {
                if !Task.isCancelled { showPhraseFeedback(.failed) }
            }
        }
    }

    /// This path never calls deliver(), which writes a clip, history and the pasteboard.
    private func handlePhraseTap(_ result: Result<PhraseTarget, PhraseBlock>) {
        guard listeningForPhrase, phraseTask == nil else { return }
        switch result {
        case .failure(let reason):
            // Ordinary double-clicks outside text fields shouldn't flash a warning all day.
            if reason != .notField || phraseActivity != .quiet {
                showPhraseFeedback(.blocked(reason))
            }
        case .success(let target):
            guard let engine = engines[engineID] else {
                showPhraseFeedback(.failed)
                return
            }
            clearPhraseFeedback()
            phraseTask = Task {
                defer { if !Task.isCancelled { phraseTask = nil } }
                guard !Task.isCancelled else { return }
                let audio = await phraseListener.take(at: target.uptime)
                guard !Task.isCancelled, listeningForPhrase else { return }
                guard let audio else {
                    showPhraseFeedback(.noSpeech)
                    return
                }
                feedbackTiming.start(at: .now)
                phraseFeedback = .transcribing
                do {
                    let text = try await engine.transcribe(audio)
                    guard !Task.isCancelled, listeningForPhrase else { return }
                    let applied = Vocabulary.apply(vocabulary.terms, to: text.trimmingCharacters(in: .whitespacesAndNewlines))
                    guard !applied.isEmpty else {
                        showPhraseFeedback(.noWords)
                        return
                    }
                    let insertion = await target.insert(applied)
                    guard !Task.isCancelled, listeningForPhrase else { return }
                    switch insertion {
                    case .success:
                        notice = nil
                        showPhraseFeedback(.pasted)
                    case .failure(let reason):
                        showPhraseFeedback(.blocked(reason))
                    }
                } catch {
                    if !Task.isCancelled { showPhraseFeedback(.failed) }
                }
            }
        }
    }

    /// Checks the start of an utterance while it's still going, so the start sound plays as soon
    /// as the wake word is said instead of after the pause.
    private func heardPartial(_ partial: WakeListener.Utterance) {
        guard handsFreeOn, phase == .idle else { return }
        if early?.start != partial.startedAt { early = (partial.startedAt, false, false, nil) }
        guard let current = early, !current.settled, !current.checking else { return }
        early?.checking = true
        Task {
            let text = (try? await engine(engineID).transcribe(partial.samples)) ?? ""
            // The utterance may have ended, or another begun, while this ran.
            guard early?.start == partial.startedAt, early?.settled == false else { return }
            early?.checking = false
            if let rest = WakeWord.match(text, word: wakeWord), phase == .idle {
                early?.settled = true
                early?.heard = rest
                phase = .hearing(since: .now)
                Sound.start.play()
            } else if WordErrorRate.words(text).count >= 2 {
                // It started with other words, so it isn't for Parrot.
                early?.settled = true
            }
        }
    }

    private func heard(_ utterance: WakeListener.Utterance) {
        guard handsFreeOn else { return }
        handsFree = .listening
        var wokeEarly = false
        if case .hearing = phase, early?.start == utterance.startedAt { wokeEarly = true }
        if early?.start == utterance.startedAt { early?.settled = true }
        if cancelledStart == utterance.startedAt {
            cancelledStart = nil
            return
        }
        switch phase {
        case .hearing:
            guard wokeEarly else { return }
            Task { await transcribeHandsFree(utterance, heardStart: early?.heard ?? "") }
        case .idle:
            Task { await checkForWakeWord(utterance) }
        case .awaitingWords(let since):
            // Skip anything that began before the wake word was confirmed, like Parrot's own coo.
            guard utterance.startedAt > since.addingTimeInterval(0.3) else { return }
            awaitingTimeout?.cancel()
            Task { await transcribeHandsFree(utterance) }
        case .recording, .transcribing:
            break
        }
    }

    /// Transcribes only the first couple of seconds, which is enough to hear the wake word. Most
    /// utterances aren't meant for Parrot, so this keeps the work small.
    private func checkForWakeWord(_ utterance: WakeListener.Utterance) async {
        guard handsFreeOn else { return }
        let id = engineID
        let clock = ContinuousClock.now
        let head = Array(utterance.samples.prefix(Int(2.5 * Recorder.sampleRate)))
        guard let text = try? await engine(id).transcribe(head) else { return }
        guard handsFreeOn else { return }
        let match = WakeWord.match(text, word: wakeWord)
        if head.count == utterance.samples.count { WakeLog.add(text, triggered: match != nil) }
        guard let rest = match, phase == .idle else { return }
        if head.count != utterance.samples.count || engineID != id {
            await transcribeHandsFree(utterance, heardStart: rest)
        } else if rest.isEmpty {
            awaitWords(playSound: true)
        } else {
            // The wake check already transcribed the entire utterance.
            phase = .transcribing
            defer { phase = .idle }
            Sound.stop.play()
            await deliver(rest, samples: utterance.samples, since: utterance.startedAt, engine: id, startedWork: clock)
        }
    }

    /// The wake word was said on its own. Wait a few seconds for what comes next.
    private func awaitWords(playSound: Bool) {
        phase = .awaitingWords(since: .now)
        if playSound { Sound.start.play() }
        awaitingTimeout = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, case .awaitingWords = phase else { return }
            phase = .idle
            Sound.cancel.play()
        }
    }

    /// - Parameter heardStart: what followed the wake word at the utterance's start. nil when the
    ///   wake word came in an earlier utterance, said on its own.
    private func transcribeHandsFree(_ utterance: WakeListener.Utterance, heardStart: String? = nil) async {
        phase = .transcribing
        let id = engineID
        let clock = ContinuousClock.now
        do {
            var text = try await engine(id).transcribe(utterance.samples).trimmingCharacters(in: .whitespacesAndNewlines)
            guard handsFreeOn else { phase = .idle; return }
            if let heardStart {
                // The start already matched, so keep the dictation even if the whole utterance
                // hears the wake word differently. Long ones often do.
                text = WakeWord.rest(of: text, heardStart: heardStart, word: wakeWord)
            }
            guard !text.isEmpty else {
                // The wake word said on its own: wait for the words. The start sound already
                // played if it woke Parrot before the pause.
                if heardStart != nil { awaitWords(playSound: early?.start != utterance.startedAt || early?.heard == nil) } else { phase = .idle }
                return
            }
            defer { phase = .idle }
            Sound.stop.play()
            await deliver(text, samples: utterance.samples, since: utterance.startedAt, engine: id, startedWork: clock)
        } catch {
            phase = .idle
            notice = "\(id.name) failed: \(error.localizedDescription)"
        }
    }

    // Waking the display at the lock screen must not reopen the microphone.
    struct ScreenState {
        var sleeping = false
        var locked = false
        var inactive = false
        var away: Bool { sleeping || locked || inactive }
    }

    private func watchScreen() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let events: [(NotificationCenter, Notification.Name, WritableKeyPath<ScreenState, Bool> & Sendable, Bool)] = [
            (workspace, NSWorkspace.screensDidSleepNotification, \.sleeping, true),
            (workspace, NSWorkspace.screensDidWakeNotification, \.sleeping, false),
            (workspace, NSWorkspace.sessionDidResignActiveNotification, \.inactive, true),
            (workspace, NSWorkspace.sessionDidBecomeActiveNotification, \.inactive, false),
            (distributed, Notification.Name("com.apple.screenIsLocked"), \.locked, true),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"), \.locked, false),
        ]
        for (center, name, key, value) in events {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let wasAway = self.screen.away
                    self.screen[keyPath: key] = value
                    if self.screen.away != wasAway { self.updateListener() }
                }
            }
        }
    }

    // MARK: Calls

    /// Joins a meeting and records it, from its reminder or the menu.
    func takeNotes(_ meeting: Meeting) {
        NSWorkspace.shared.open(meeting.link)
        startCall(meeting: meeting)
    }

    /// Records both sides of a call and transcribes it as it goes. Uses the chosen microphone if
    /// it's connected, otherwise the system default.
    func startCall(meeting: Meeting? = nil) {
        guard callState == .off else { return }
        guard Permissions.microphone == .authorized else {
            Task {
                if await Permissions.requestMicrophone() {
                    startCall(meeting: meeting)
                } else {
                    failed(meeting, "Parrot needs the microphone to record your side of a call.")
                }
            }
            return
        }
        let call = Call(started: .now, meeting: meeting?.title)
        self.call = call
        do {
            try capture.start(mic: input) { [weak self] speaker, utterance in
                self?.transcribe(utterance, from: speaker)
            } onFailure: { [weak self] message in
                self?.notice = "Call recording: \(message)"
            }
        } catch {
            self.call = nil
            failed(meeting, error.localizedDescription)
            return
        }
        endPreview()
        calls.save(call)
        callState = .recording(since: call.started)
        notice = nil
        lastHeard = .now
        callEnds = meeting?.end
        // Notes starting from a reminder should be unmistakable: the sound says Parrot is listening
        // now, and the Calls window shows the lines as they're written.
        if meeting != nil {
            Sound.start.play()
            callToShow = call.id
            openCallsWindow?()
        }
        callWatch = Task {
            while !Task.isCancelled, case .recording = callState {
                if Self.callIsOver(scheduledEnd: callEnds, lastHeard: lastHeard, now: .now) { stopCall() }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// Says why call notes didn't start. A reminder was clicked, so silence would read as Parrot
    /// ignoring it.
    private func failed(_ meeting: Meeting?, _ message: String) {
        notice = message
        guard meeting != nil else { return }
        Notify.now(title: "Call notes didn't start", body: message)
    }

    /// A call stops itself once its meeting is over and both sides have been quiet for 2 minutes,
    /// and any call after 15 quiet minutes, so a forgotten recording ends.
    nonisolated static func callIsOver(scheduledEnd: Date?, lastHeard: Date, now: Date) -> Bool {
        let quiet = now.timeIntervalSince(lastHeard)
        if let scheduledEnd, now.timeIntervalSince(scheduledEnd) >= 0, quiet >= 120 { return true }
        return quiet >= 15 * 60
    }

    func stopCall() {
        guard case .recording = callState else { return }
        callState = .finishing
        callWatch?.cancel()
        callWatch = nil
        Task {
            await capture.stop()
            for work in callWork { await work.value }
            callWork = []
            guard var call else { return }
            call.ended = .now
            call.removeEcho()
            self.call = call
            calls.save(call)
            callState = .summarizing
            await summarize(call)
            callState = .off
            // Show the notes and summary once the call is over, even if summarizing failed and
            // only the transcript is there.
            callToShow = call.id
            openCallsWindow?()
            NSApp.activate()
        }
    }

    /// Writes or rewrites a call's summary.
    func summarize(_ call: Call) async {
        summarizing.insert(call.id)
        defer { summarizing.remove(call.id) }
        do {
            var call = call
            call.summary = try await Summarizer.summarize(call)
            calls.save(call)
            if self.call?.id == call.id { self.call = call }
        } catch {
            notice = "Couldn't summarize the call: \(error.localizedDescription) The transcript is saved."
        }
    }

    private func transcribe(_ utterance: WakeListener.Utterance, from speaker: Call.Speaker) {
        lastHeard = .now
        callBacklog += 1
        let id = engineID
        callWork.append(Task {
            defer { callBacklog -= 1 }
            guard let heard = try? await engine(id).transcribe(utterance.samples) else { return }
            let text = Vocabulary.apply(vocabulary.terms, to: heard.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !text.isEmpty, call != nil else { return }
            call?.insert(Call.Line(speaker: speaker, at: utterance.startedAt, text: text))
            // Save now and then, so a crash doesn't lose the whole call.
            if let call, call.lines.count % 10 == 0 { calls.save(call) }
        })
    }

    // MARK: Engines

    /// The engine, loaded. Loads it on first use and shares that load with anyone else waiting.
    func engine(_ id: EngineID) async throws -> any TranscriptionEngine {
        if let ready = engines[id] {
            // Returns at once unless the vocabulary changed since the last call.
            await ready.useVocabulary(vocabulary.terms)
            return ready
        }
        let task = loadTask(for: id)
        defer { engineProgress[id] = nil }
        do {
            let engine = try await task.value
            engines[id] = engine
            engineStates[id] = .ready
            await engine.useVocabulary(vocabulary.terms)
            return engine
        } catch {
            loads[id] = nil
            engineStates[id] = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Reuses an in-flight load started during launch or by the first dictation.
    func loadTask(
        for id: EngineID,
        make: @escaping @Sendable (EngineID) -> any TranscriptionEngine = { $0.make() }
    ) -> Task<any TranscriptionEngine, any Error> {
        if let task = loads[id] { return task }
        engineStates[id] = .loading
        let task = Task.detached(priority: .userInitiated) { [weak self] () throws -> any TranscriptionEngine in
            let engine = make(id)
            try await engine.prepare { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.engineStates[id] == .loading else { return }
                    self.engineProgress[id] = fraction
                }
            }
            return engine
        }
        loads[id] = task
        return task
    }

    /// Unloads a model and deletes its download to free memory and disk. The model in use and one
    /// that's still loading stay, since deleting them would only start the download again.
    func deleteModel(_ id: EngineID) throws {
        guard id != engineID, engineStates[id] != .loading, let folder = id.downloadFolder else { return }
        engines[id] = nil
        loads[id] = nil
        engineStates[id] = nil
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    /// Loads the engine in the background, so the first dictation doesn't wait on a download.
    func warm(_ id: EngineID) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        Task {
            _ = try? await engine(id)
            if id == engineID, lastPhraseOn { updateListener() }
        }
    }

    /// Runs one past recording through an engine, for side-by-side comparison.
    func rerun(_ entry: Dictation, with id: EngineID) async throws -> (text: String, seconds: Double) {
        let samples = try WAV.read(History.clip(for: entry))
        let engine = try await engine(id)
        let clock = ContinuousClock.now
        let text = try await engine.transcribe(samples)
        return (text, (ContinuousClock.now - clock) / .seconds(1))
    }
}

/// Short utterances heard while listening hands-free, and whether they woke Parrot. Saying "Oy"
/// and reading what the model wrote shows which spellings to add to `WakeWord`. Keeps the last
/// 300 lines, in wake-log.txt next to the history.
enum WakeLog {
    nonisolated static let file = History.folder.appending(path: "wake-log.txt")

    static func add(_ text: String, triggered: Bool) {
        let line = "\(Date.now.formatted(.iso8601))\t\(triggered ? "WOKE" : "-")\t\(text)"
        let lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").suffix(299).map(String.init) + [line]
        try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}

enum Keys {
    static let engine = "engine"
    static let input = "input"
    static let handsFree = "handsFree"
    static let lastPhrase = "lastPhrase"
    static let phrasePause = "phrasePause"
    static let cleanup = "cleanup"
    static let cleaner = "cleaner"
    static let wakeWord = "wakeWord"
    static let meetings = "meetings"
    static let meetingCalendar = "meetingCalendar"
}

/// Short sounds for start, stop, and cancel: deep parrot calls for start and cancel, a soft
/// abstract chirp for stop. Made with ElevenLabs sound effects; see scripts/make-sounds.sh.
enum Sound: String {
    case start, stop, cancel

    @MainActor private static var loaded: [Sound: NSSound] = [:]

    @MainActor func play() {
        let sound = Self.loaded[self] ?? Bundle.main.url(forResource: rawValue, withExtension: "wav").flatMap { NSSound(contentsOf: $0, byReference: true) }
        Self.loaded[self] = sound
        sound?.stop()
        sound?.play()
    }
}
