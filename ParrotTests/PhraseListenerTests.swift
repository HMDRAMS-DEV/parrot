import FluidAudio
import Testing
@testable import Parrot

struct PhraseListenerTests {
    @Test func pipelineActivityTracksSyntheticVADFramesAndTake() async throws {
        var pipeline = PhraseListenerPipeline(pause: .one) { $0.last ?? 0 }
        let n = VadManager.chunkSize
        let initialEnd = 10.0
        let initialTransitions = try await pipeline.feed([Float](repeating: 0.9, count: n), uptime: initialEnd)
        #expect(initialTransitions == [.speaking])
        #expect(pipeline.activity == .speaking)
        let pauseTransitions = try await pipeline.feed([Float](repeating: 0, count: n * 2), uptime: initialEnd + Double(n * 2) / 16_000)
        #expect(pauseTransitions == [.ready])
        #expect(pipeline.activity == .ready)
        let expiryFrames = (PhrasePause.one.expirySeconds * 16_000 + n - 1) / n
        let expiryTransitions = try await pipeline.feed([Float](repeating: 0, count: n * expiryFrames), uptime: initialEnd + Double(n * (2 + expiryFrames)) / 16_000)
        #expect(expiryTransitions == [.quiet])
        #expect(pipeline.activity == .quiet)

        var takePipeline = PhraseListenerPipeline { _ in 0.9 }
        try await takePipeline.feed([Float](repeating: 0.9, count: n), uptime: 20)
        #expect(takePipeline.activity == .speaking)
        _ = try await takePipeline.take(at: 20)
        #expect(takePipeline.activity == .quiet)
    }

    @Test func defaultPipelineKeepsSevenSecondGapAndSplitsAtEight() async throws {
        let n = VadManager.chunkSize
        let sevenSecondFrames = (7 * 16_000) / n
        var pipeline = PhraseListenerPipeline { $0.last ?? 0 }
        let opening = [Float](repeating: 0.9, count: n)
        let gap = [Float](repeating: 0, count: sevenSecondFrames * n)
        let closing = [Float](repeating: 0.8, count: n)
        try await pipeline.feed(opening, uptime: 10)
        try await pipeline.feed(gap, uptime: 10 + Double(gap.count) / 16_000)
        try await pipeline.feed(closing, uptime: 10 + Double(gap.count + closing.count) / 16_000)
        let kept = try #require(await pipeline.take(at: pipeline.latestUptime))
        #expect(kept.contains { $0 > 0.85 })
        #expect(kept.suffix(n / 2).contains { $0 > 0.75 })

        var splitPipeline = PhraseListenerPipeline { $0.last ?? 0 }
        let eightSecondGap = [Float](repeating: 0, count: ((8 * 16_000 + n - 1) / n) * n)
        try await splitPipeline.feed(opening, uptime: 20)
        try await splitPipeline.feed(eightSecondGap, uptime: 20 + Double(eightSecondGap.count) / 16_000)
        try await splitPipeline.feed(closing, uptime: 20 + Double(eightSecondGap.count + closing.count) / 16_000)
        let split = try #require(await splitPipeline.take(at: splitPipeline.latestUptime))
        #expect(split.count < kept.count)
        #expect(split.allSatisfy { $0 < 0.85 })
    }

    @Test func defaultPipelineExpiresAfterExpiryWindowAndTapIsOneShot() async throws {
        let n = VadManager.chunkSize
        var pipeline = PhraseListenerPipeline { $0.last ?? 0 }
        let speech = [Float](repeating: 0.9, count: n)
        try await pipeline.feed(speech, uptime: 30)
        let gap = [Float](repeating: 0, count: ((PhrasePause.default.expirySeconds * 16_000 + n - 1) / n) * n)
        try await pipeline.feed(gap, uptime: 30 + Double(gap.count) / 16_000)
        #expect(try await pipeline.take(at: pipeline.latestUptime) == nil)

        var tapPipeline = PhraseListenerPipeline { _ in 0.9 }
        try await tapPipeline.feed([Float](repeating: 0.9, count: n), uptime: 40)
        let tapped = try #require(await tapPipeline.take(at: 40))
        #expect(tapped.count == n)
        #expect(try await tapPipeline.take(at: 40) == nil)
    }

    @Test func eventBufferCapacityHoldsMultiSecondDirectUSBStream() {
        // Direct USB 48 kHz / 512 frames fires at 93.75 Hz; queue must hold >= 5 seconds.
        #expect(PhraseListener.eventBufferCapacity >= 500)
    }

    @Test func tapIncludesPartialFrameAndExcludesEverythingAfterIt() async throws {
        var pipeline = PhraseListenerPipeline { _ in 0.9 }
        let length = VadManager.chunkSize + 600
        let samples = [Float](repeating: 0.25, count: length) + [Float](repeating: 0.9, count: 200)
        try await pipeline.feed(samples, uptime: 10)
        let phrase = try #require(await pipeline.take(at: 10 - 200.0 / 16_000))
        #expect(phrase.count == length)
        #expect(phrase.allSatisfy { $0 < 0.3 })
        #expect(try await pipeline.take(at: 10) == nil)
    }

    @Test func tapWithinACompletedFrameAlsoCutsAtClickTime() async throws {
        var pipeline = PhraseListenerPipeline { _ in 0.9 }
        let samples = [Float](repeating: 0.2, count: 4_000) + [Float](repeating: 0.9, count: 800)
        try await pipeline.feed(samples, uptime: 10)
        let phrase = try #require(await pipeline.take(at: 9.95))
        #expect(phrase.count == 4_000)
        #expect(phrase.allSatisfy { $0 < 0.3 })
    }

    @Test func shortSpeechAfterPauseSupersedesPreviousPhrase() async throws {
        var pipeline = PhraseListenerPipeline(pause: .one) { $0.last ?? 0 }
        let n = VadManager.chunkSize
        let samples = [Float](repeating: 0.9, count: n) + [Float](repeating: 0, count: 5 * n) + [Float](repeating: 0.7, count: 2_400)
        try await pipeline.feed(samples, uptime: 5)
        let phrase = try #require(await pipeline.take(at: 5))
        #expect(phrase.count == PhraseBuffer.leadInSamples + 2_400)
        #expect(phrase.allSatisfy { $0 < 0.8 })
    }

    @Test func audioGapDropsOldPhrase() async throws {
        var pipeline = PhraseListenerPipeline { _ in 0.9 }
        let n = VadManager.chunkSize
        try await pipeline.feed([Float](repeating: 0.2, count: n), uptime: 5)
        try await pipeline.feed([Float](repeating: 0.3, count: n), uptime: 6)
        let phrase = try await pipeline.take(at: 6)
        #expect(phrase?.count == n)
    }

    @Test func hysteresisKeepsActiveSpeechThroughBriefDipAndPreservesPartialTail() async throws {
        let n = VadManager.chunkSize
        var pipeline = PhraseListenerPipeline(pause: .one) { $0.last ?? 0 }
        // Onset triggers at 0.35 (catching softer opening syllables earlier).
        let onsetTransitions = try await pipeline.feed([Float](repeating: 0.4, count: n), uptime: 10)
        #expect(onsetTransitions == [.speaking])
        // Two frames at 0.30 (< 0.35 onset, >= 0.28 continuation) should stay speech via hysteresis.
        let dipTransitions = try await pipeline.feed([Float](repeating: 0.30, count: n * 2), uptime: 10 + Double(n * 2) / 16_000)
        #expect(dipTransitions.isEmpty)
        #expect(pipeline.activity == .speaking)

        // A short partial tail frame right before tap should be kept while actively speaking
        // without passing a tiny DC-padded slice through VAD (simulated by low score 0.1).
        let tailLen = 800
        let tailEnd = 10 + Double(n * 2 + tailLen) / 16_000
        try await pipeline.feed([Float](repeating: 0.1, count: tailLen), uptime: tailEnd)
        let taken = try #require(await pipeline.take(at: tailEnd))
        #expect(taken.count == n * 3 + tailLen)
    }

    @Test func stalledMicrophoneCannotReplayAudio() async throws {
        var pipeline = PhraseListenerPipeline { _ in 0.9 }
        try await pipeline.feed([Float](repeating: 0.5, count: VadManager.chunkSize), uptime: 1)
        #expect(try await pipeline.take(at: 5) == nil)
    }
}
