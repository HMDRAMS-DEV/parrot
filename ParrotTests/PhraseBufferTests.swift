import Testing
@testable import Parrot

struct PhraseBufferTests {
    @Test func activityTracksSpeechPauseAndReset() {
        var buffer = PhraseBuffer()
        #expect(buffer.activity == .quiet)
        buffer.append([0.5, 0.5], speech: true)
        #expect(buffer.activity == .speaking)
        buffer.append(Array(repeating: 0, count: PhraseBuffer.activityPauseSamples), speech: false)
        #expect(buffer.activity == .ready)
        _ = buffer.take()
        #expect(buffer.activity == .quiet)
    }

    @Test func activityExpiresAndIgnoresSilenceWithoutSpeech() {
        var buffer = PhraseBuffer(pause: .one)
        buffer.append(Array(repeating: 0, count: PhrasePause.one.expirySeconds * PhraseBuffer.sampleRate), speech: false)
        #expect(buffer.activity == .quiet)
        buffer.append([0.5], speech: true)
        buffer.append(Array(repeating: 0, count: PhrasePause.one.expirySeconds * PhraseBuffer.sampleRate), speech: false)
        #expect(buffer.activity == .quiet)
    }

    @Test func takesSpeechOnceAndTrimsTail() {
        var buffer = PhraseBuffer()
        buffer.append(Array(repeating: 0.5, count: 100), speech: true)
        buffer.append(Array(repeating: 0.25, count: 40), speech: false)
        let phrase = buffer.take(trimmingLast: 10)
        #expect(phrase?.count == 130)
        #expect(phrase?.last ?? 0 > 0.24)
        #expect(buffer.take() == nil)
    }

    @Test func pauseKeepsTheEndOfAWordWithoutAddingASecondOfSilence() {
        var buffer = PhraseBuffer(pause: .one)
        buffer.append([0.6], speech: true)
        buffer.append(Array(repeating: 0.1, count: 16_000), speech: false)
        #expect(buffer.take(trimmingLast: 800)?.count == 1 + PhraseBuffer.tailSamples)
    }

    @Test func fiveSecondPauseKeepsThreeToFourSecondPausesTogetherAndSplitsAtFive() {
        var buffer = PhraseBuffer(pause: .five)
        buffer.append([0.6], speech: true)
        buffer.append(Array(repeating: 0, count: 4 * 16_000), speech: false)
        buffer.append([0.7], speech: true)
        #expect(buffer.take()?.count == 2 + 4 * 16_000)

        buffer.append([0.6], speech: true)
        buffer.append(Array(repeating: 0, count: 5 * 16_000), speech: false)
        buffer.append([0.7], speech: true)
        #expect(buffer.take()?.count == PhraseBuffer.leadInSamples + 1)
    }

    @Test func pauseBoundaryAndLegacyThresholdAreExact() {
        var boundary = PhraseBuffer(pause: .three)
        boundary.append([0.6], speech: true)
        boundary.append(Array(repeating: 0, count: 3 * 16_000 - 1), speech: false)
        boundary.append([0.7], speech: true)
        #expect(boundary.take()?.count == 2 + 3 * 16_000 - 1)

        var legacy = PhraseBuffer(pause: .one)
        legacy.append([0.6], speech: true)
        legacy.append(Array(repeating: 0, count: 16_000), speech: false)
        legacy.append([0.7], speech: true)
        #expect(legacy.take()?.count == PhraseBuffer.leadInSamples + 1)
    }

    @Test func fifteenSecondPauseAndBoundedRingRemainSupported() {
        var buffer = PhraseBuffer(pause: .fifteen)
        buffer.append([0.6], speech: true)
        buffer.append(Array(repeating: 0, count: 14 * 16_000), speech: false)
        buffer.append([0.7], speech: true)
        #expect(buffer.take()?.count == 2 + 14 * 16_000)

        var bounded = PhraseBuffer(pause: .fifteen)
        bounded.append(Array(repeating: 0.1, count: PhraseBuffer.capacity + 10), speech: true)
        #expect(bounded.take()?.count == PhraseBuffer.capacity)
    }

    @Test func defaultExpiryUsesFifteenSecondWindow() {
        var buffer = PhraseBuffer()
        buffer.append([0.4], speech: true)
        buffer.append(Array(repeating: 0, count: 15 * PhraseBuffer.sampleRate), speech: false)
        #expect(buffer.take() == nil)
    }

    @Test func silenceAloneNeverYieldsAudioAndShortPausesStayTogether() {
        var buffer = PhraseBuffer()
        buffer.append(Array(repeating: 0.1, count: 16_000), speech: false)
        #expect(buffer.take() == nil)
        buffer.append([0.7], speech: true)
        buffer.append(Array(repeating: 0, count: 8_000), speech: false)
        buffer.append([0.3], speech: true)
        #expect(buffer.take()?.count == 8_002)
    }

    @Test func newPhraseKeepsOnlyLeadInAfterDelimiter() {
        var buffer = PhraseBuffer(pause: .one)
        buffer.append(Array(repeating: 0.1, count: 100), speech: true)
        buffer.append(Array(repeating: 0.2, count: PhraseBuffer.sampleRate), speech: false)
        buffer.append(Array(repeating: 0.8, count: 50), speech: true)
        let phrase = buffer.take()
        #expect(phrase?.count == PhraseBuffer.leadInSamples + 50)
        #expect(phrase?.last ?? 0 > 0.79)
    }

    @Test func expiresDuringLongSilenceAndStartsFresh() {
        var buffer = PhraseBuffer(pause: .one)
        buffer.append([0.4, 0.4], speech: true)
        buffer.append(Array(repeating: 0, count: PhrasePause.one.expirySeconds * PhraseBuffer.sampleRate), speech: false)
        #expect(buffer.take() == nil)
        buffer.append([0.7], speech: true)
        #expect(buffer.take()?.count == 1)
    }

    @Test func retainsSixtySecondPhraseWithoutWrapping() {
        var buffer = PhraseBuffer()
        let sixtySeconds = 60 * PhraseBuffer.sampleRate
        buffer.append(Array(repeating: 0.5, count: sixtySeconds), speech: true)
        let phrase = buffer.take()
        #expect(phrase?.count == sixtySeconds)
    }

    @Test func defaultPauseKeepsSevenSecondThinkingPauseAndFifteenSecondWindow() {
        var buffer = PhraseBuffer()
        buffer.append([0.6], speech: true)
        buffer.append(Array(repeating: 0, count: 7 * PhraseBuffer.sampleRate), speech: false)
        buffer.append([0.7], speech: true)
        #expect(buffer.take()?.count == 2 + 7 * PhraseBuffer.sampleRate)

        buffer.append([0.4], speech: true)
        buffer.append(Array(repeating: 0, count: 14 * PhraseBuffer.sampleRate), speech: false)
        #expect(buffer.take() != nil)
    }

    @Test func capsAtTwoMinutesAndHandlesRingWrap() {
        var buffer = PhraseBuffer()
        buffer.append(Array(repeating: 0.1, count: PhraseBuffer.capacity - 3), speech: true)
        buffer.append([0.7, 0.8, 0.9, 1], speech: true)
        let phrase = buffer.take()
        #expect(phrase?.count == PhraseBuffer.capacity)
        #expect(phrase?.suffix(4).first ?? 0 > 0.69)
    }

    @Test func emptyAndExcessiveTrimReturnNilAndReset() {
        var buffer = PhraseBuffer()
        #expect(buffer.take() == nil)
        buffer.append(Array(repeating: 0, count: 2_000), speech: false)
        #expect(buffer.take() == nil)
        buffer.append([0.5, 0.5], speech: true)
        #expect(buffer.take(trimmingLast: 10) == nil)
        #expect(buffer.take() == nil)
    }

    @Test func trimCannotReturnOnlyLeadIn() {
        var buffer = PhraseBuffer()
        buffer.append(Array(repeating: 0, count: PhraseBuffer.leadInSamples), speech: false)
        buffer.append([0.8, 0.8], speech: true)
        #expect(buffer.take(trimmingLast: 2) == nil)
    }
}
