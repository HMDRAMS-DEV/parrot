import FluidAudio
import Foundation

/// Runs only the voice detector while listening. A click and the microphone callbacks
/// share one bounded queue, so a click cannot overtake an in-flight detector result.
@MainActor
final class PhraseListener {
    /// Direct USB mics fire at ~94 Hz (512 frames at 48 kHz = 10.67 ms). Hold ~11 s of
    /// callbacks so brief Core ML or MainActor stalls never drop audio or evict a tap.
    nonisolated static let eventBufferCapacity = 1024

    private enum Event: Sendable {
        case audio([Float], end: TimeInterval)
        case tap(TimeInterval, AsyncStream<[Float]>.Continuation)
        case checkInput(TimeInterval)
    }

    private var session: MicSession?
    private var worker: Task<Void, Never>?
    private var events: AsyncStream<Event>.Continuation?
    private var activityToken: (any NSObjectProtocol)?
    private var cachedVad: VadManager?

    func start(from input: AudioInput, pause: PhrasePause = .default, onReady: @escaping @MainActor () -> Void, onActivity: @escaping @MainActor (PhraseActivity) -> Void = { _ in }, onFailure: @escaping @MainActor (String) -> Void) {
        stop()
        // Prevent macOS App Nap from throttling this LSUIElement app's audio pipeline or icon updates.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Parrot passive speech listening"
        )
        let notifyActivity: @MainActor (PhraseActivity) -> Void = { activity in
            guard !Task.isCancelled else { return }
            onActivity(activity)
        }
        let (stream, events) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(Self.eventBufferCapacity))
        self.events = events
        let existingVad = cachedVad
        worker = Task {
            do {
                let vad: VadManager
                if let existingVad {
                    vad = existingVad
                } else {
                    vad = try await VadManager()
                    cachedVad = vad
                }
                try Task.checkCancellation()
                let opened = try await MicSession.open(from: input, onLost: { _ in events.finish() }, preferDirectUSB: true) { samples, end in
                    events.yield(.audio(samples, end: end))
                }
                guard !Task.isCancelled else { opened.stop(); return }
                session = opened
                // An unplug or a driver stall can end callbacks without a final chunk.
                // Drop the session and its audio even if no device notification arrives.
                let watchdog = Task {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(150))
                        events.yield(.checkInput(ProcessInfo.processInfo.systemUptime))
                    }
                }
                defer { watchdog.cancel() }
                try await Self.listen(stream, vad: vad, pause: pause, onReady: onReady, onActivity: notifyActivity)
                if !Task.isCancelled { onFailure("The microphone disconnected. Check your input and try again.") }
            } catch {
                if !Task.isCancelled { onFailure(error.localizedDescription) }
            }
        }
    }

    func stop() {
        if let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
            self.activityToken = nil
        }
        events?.finish()
        events = nil
        worker?.cancel()
        worker = nil
        session?.stop()
        session = nil
    }

    func take(at uptime: TimeInterval) async -> [Float]? {
        guard let events else { return nil }
        let (stream, response) = AsyncStream<[Float]>.makeStream()
        // Never leave a gesture pending behind a stalled microphone or a dropped event.
        let timeout = Task {
            try? await Task.sleep(for: .milliseconds(500))
            response.finish()
        }
        defer { timeout.cancel() }
        events.yield(.tap(uptime, response))
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    private nonisolated static func listen(_ events: AsyncStream<Event>, vad: VadManager, pause: PhrasePause, onReady: @MainActor () -> Void, onActivity: @MainActor (PhraseActivity) -> Void) async throws {
        let opened = ProcessInfo.processInfo.systemUptime
        var lastInput: TimeInterval?
        var pipeline = PhraseListenerPipeline(vad: vad, pause: pause)
        var request: (time: TimeInterval, reply: AsyncStream<[Float]>.Continuation)?
        defer { request?.reply.finish() }
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case .checkInput(let now):
                if now - (lastInput ?? opened) > 2 { throw RecorderError.stalled }
            case .audio(let samples, let end):
                guard !samples.isEmpty else { continue }
                if lastInput == nil { await onReady() }
                lastInput = end
                let transitions = try await pipeline.feed(samples, uptime: end)
                for activity in transitions {
                    try Task.checkCancellation()
                    await onActivity(activity)
                }
            case .tap(let time, let reply):
                request?.reply.finish()
                request = (time, reply)
            }
            // A slow audio callback may still hold the last syllable. Wait only for the
            // callback covering the click, never for the speaker to pause.
            if let tap = request, pipeline.latestUptime >= tap.time {
                let wasActive = pipeline.activity != .quiet
                if let audio = try await pipeline.take(at: tap.time) { tap.reply.yield(audio) }
                tap.reply.finish()
                request = nil
                if wasActive { await onActivity(.quiet) }
            }
        }
    }
}

/// Owned by the stream's single consumer, away from both the UI and the audio callback.
struct PhraseListenerPipeline {
    private static let speechOnsetThreshold: Float = 0.35
    private static let speechContinuationThreshold: Float = 0.28

    private let vad: VadManager?
    private var state = VadStreamState.initial()
    private let frameScorer: (@Sendable ([Float]) -> Float)?
    private var buffer: PhraseBuffer
    private var pending: [Float] = []
    private var inSpeech = false
    private(set) var latestUptime: TimeInterval = 0
    private(set) var activity: PhraseActivity = .quiet

    init(vad: VadManager, pause: PhrasePause = .default) {
        self.vad = vad
        frameScorer = nil
        buffer = PhraseBuffer(pause: pause)
    }

    init(pause: PhrasePause = .default, frameScorer: @escaping @Sendable ([Float]) -> Float) {
        self.frameScorer = frameScorer
        vad = nil
        buffer = PhraseBuffer(pause: pause)
    }

    @discardableResult
    mutating func feed(_ samples: [Float], uptime: TimeInterval) async throws -> [PhraseActivity] {
        var transitions: [PhraseActivity] = []
        let start = uptime - Double(samples.count) / Recorder.sampleRate
        if latestUptime > 0, start - latestUptime > 0.2 {
            let wasActive = activity != .quiet
            reset()
            if wasActive { transitions.append(.quiet) }
        }
        latestUptime = uptime
        pending.append(contentsOf: samples)
        while pending.count >= VadManager.chunkSize {
            let frame = Array(pending.prefix(VadManager.chunkSize))
            pending.removeFirst(VadManager.chunkSize)
            try await classify(frame)
            if buffer.activity != activity {
                activity = buffer.activity
                transitions.append(activity)
            }
        }
        return transitions
    }

    mutating func take(at uptime: TimeInterval) async throws -> [Float]? {
        defer { reset() }
        guard latestUptime > 0, abs(latestUptime - uptime) <= 1.5 else { return nil }
        // A click can land in the partial frame or in one the detector already finished.
        // Classify only its prefix, then trim any excess from completed frames exactly once.
        let afterTap = max(0, Int(((latestUptime - uptime) * Recorder.sampleRate).rounded()))
        if pending.count > afterTap {
            let partial = Array(pending.dropLast(afterTap))
            if inSpeech && partial.count < VadManager.chunkSize {
                buffer.append(partial, speech: true)
            } else {
                try await classify(partial)
            }
        }
        let trimmed = max(0, afterTap - pending.count)
        return buffer.take(trimmingLast: trimmed)
    }

    private mutating func classify(_ frame: [Float]) async throws {
        let probability: Float
        if let vad {
            let result = try await vad.processStreamingChunk(frame, state: state)
            state = result.state
            probability = result.probability
        } else {
            probability = frameScorer?(frame) ?? 0
        }
        let threshold = inSpeech ? Self.speechContinuationThreshold : Self.speechOnsetThreshold
        let speech = probability >= threshold
        inSpeech = speech
        // Apply the pause threshold once, in PhraseBuffer.
        buffer.append(frame, speech: speech)
    }

    private mutating func reset() {
        buffer.reset()
        pending.removeAll(keepingCapacity: true)
        state = .initial()
        inSpeech = false
        latestUptime = 0
        activity = .quiet
    }
}
