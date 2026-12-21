import Testing
@testable import Parrot

struct PhraseFeedbackTests {
    private let origin = ContinuousClock.Instant.now

    @Test func preservesTranscribingForMinimumThenShowsPastedResult() {
        var feedback = PhraseFeedback()
        feedback.start(at: origin)
        feedback.finish(.pasted, at: origin.advanced(by: .milliseconds(100)))

        #expect(feedback.status(at: origin) == .transcribing)
        #expect(feedback.nextChange(after: origin) == origin.advanced(by: .milliseconds(350)))
        #expect(feedback.status(at: origin.advanced(by: .milliseconds(349))) == .transcribing)
        #expect(feedback.status(at: origin.advanced(by: .milliseconds(350))) == .pasted)
        #expect(feedback.nextChange(after: origin.advanced(by: .milliseconds(350))) == origin.advanced(by: .milliseconds(1_850)))
        #expect(feedback.status(at: origin.advanced(by: .milliseconds(1_849))) == .pasted)
        #expect(feedback.status(at: origin.advanced(by: .milliseconds(1_850))) == nil)
    }

    @Test func resultDurationStartsWhenTranscriptionFinishesAfterMinimum() {
        var feedback = PhraseFeedback()
        feedback.start(at: origin)
        let finished = origin.advanced(by: .seconds(2))
        feedback.finish(.failed, at: finished)

        #expect(feedback.status(at: finished) == .failed)
        #expect(feedback.nextChange(after: finished) == finished.advanced(by: .seconds(4)))
        #expect(feedback.status(at: finished.advanced(by: .seconds(4))) == nil)
    }

    @Test func finishWithoutStartIsImmediateAndReplacesDisplayedResult() {
        var feedback = PhraseFeedback()
        feedback.start(at: origin)
        feedback.finish(.pasted, at: origin.advanced(by: .seconds(1)))
        let immediate = origin.advanced(by: .seconds(1.1))

        feedback.finish(.noSpeech, at: immediate)

        #expect(feedback.status(at: immediate) == .noSpeech)
        #expect(feedback.nextChange(after: immediate) == immediate.advanced(by: .seconds(4)))
    }

    @Test func newStartAndClearCancelPendingFeedback() {
        var feedback = PhraseFeedback()
        feedback.start(at: origin)
        feedback.finish(.pasted, at: origin.advanced(by: .milliseconds(100)))

        let nextTap = origin.advanced(by: .milliseconds(200))
        feedback.start(at: nextTap)
        #expect(feedback.status(at: nextTap) == .transcribing)
        #expect(feedback.nextChange(after: nextTap) == nil)
        #expect(feedback.status(at: origin.advanced(by: .seconds(3))) == .transcribing)

        feedback.clear()
        #expect(feedback.status(at: origin.advanced(by: .seconds(3))) == nil)
        #expect(feedback.nextChange(after: origin.advanced(by: .seconds(3))) == nil)
    }
}
