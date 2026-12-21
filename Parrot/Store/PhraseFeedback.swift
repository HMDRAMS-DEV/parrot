import Foundation

struct PhraseFeedback {
    private(set) var startedAt: ContinuousClock.Instant?
    private(set) var result: PhraseStatus?
    private(set) var resultAt: ContinuousClock.Instant?
    private(set) var expiresAt: ContinuousClock.Instant?

    private static let minimumTranscribingDuration: Duration = .milliseconds(350)

    mutating func start(at now: ContinuousClock.Instant) {
        startedAt = now
        result = nil
        resultAt = nil
        expiresAt = nil
    }

    mutating func finish(_ result: PhraseStatus, at now: ContinuousClock.Instant) {
        let visibleAt = startedAt.map { max(now, $0.advanced(by: Self.minimumTranscribingDuration)) } ?? now
        let duration: Duration = result == .pasted ? .seconds(1.5) : .seconds(4)
        self.result = result
        resultAt = visibleAt
        expiresAt = visibleAt.advanced(by: duration)
        startedAt = nil
    }

    mutating func clear() {
        startedAt = nil
        result = nil
        resultAt = nil
        expiresAt = nil
    }

    func status(at now: ContinuousClock.Instant) -> PhraseStatus? {
        guard let result, let resultAt, let expiresAt else {
            return startedAt == nil ? nil : .transcribing
        }
        guard now >= resultAt else { return .transcribing }
        guard now < expiresAt else { return nil }
        return result
    }

    func nextChange(after now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard let resultAt, let expiresAt else { return nil }
        if now < resultAt { return resultAt }
        if now < expiresAt { return expiresAt }
        return nil
    }
}
