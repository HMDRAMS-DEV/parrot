enum PhraseActivity: Sendable, Equatable {
    case quiet, speaking, ready
}

enum PhrasePause: Int, CaseIterable, Sendable {
    case one = 1, three = 3, five = 5, eight = 8, fifteen = 15

    static let `default` = PhrasePause.eight

    var expirySeconds: Int { max(15, rawValue) }
}

/// A bounded, single-owner buffer for the latest VAD-positive phrase.
/// Input and output are 16 kHz mono Float samples. Audio is stored as Int16 to keep
/// the 120-second rolling window below 4 MB.
struct PhraseBuffer {
    static let sampleRate = 16_000
    static let capacity = 120 * sampleRate
    static let leadInSamples = sampleRate
    static let tailSamples = sampleRate / 5
    static let activityPauseSamples = sampleRate / 3

    private let phraseSilenceSamples: Int
    private let expirySilenceSamples: Int

    private var ring = [Int16](repeating: 0, count: capacity)
    private var start = 0
    private var count = 0
    private var silenceCount = 0
    private var leadInCount = 0
    // Before speech, keep enough pre-roll for soft opening syllables.
    private var leadIn: [Float] = []

    init(pause: PhrasePause = .default) {
        phraseSilenceSamples = pause.rawValue * Self.sampleRate
        expirySilenceSamples = pause.expirySeconds * Self.sampleRate
    }

    var activity: PhraseActivity {
        guard count > leadInCount else { return .quiet }
        return silenceCount >= Self.activityPauseSamples ? .ready : .speaking
    }

    mutating func append(_ samples: [Float], speech: Bool) {
        guard !samples.isEmpty else { return }
        if !speech {
            if count > 0 {
                silenceCount += samples.count
                if silenceCount >= expirySilenceSamples {
                    reset()
                }
            }
            let keep = max(0, Self.leadInSamples - samples.count)
            leadIn.removeFirst(max(0, leadIn.count - keep))
            leadIn.append(contentsOf: samples.suffix(Self.leadInSamples))
            guard count > 0 else { return }
        } else {
            if silenceCount >= phraseSilenceSamples {
                clearPhrase()
            }
            if count == 0 {
                leadInCount = leadIn.count
                for sample in leadIn { push(sample) }
            }
            leadIn.removeAll(keepingCapacity: true)
            silenceCount = 0
        }
        for sample in samples { push(sample) }
    }

    /// Returns the current phrase once. `trimmingLast` removes samples after a tap's
    /// precise cutoff, including the callback delay, without exposing later audio.
    mutating func take(trimmingLast: Int = 0) -> [Float]? {
        defer { reset() }
        let outputCount = count - max(0, trimmingLast, silenceCount - Self.tailSamples)
        guard outputCount > leadInCount else { return nil }
        return (0..<outputCount).map { index in
            Float(ring[(start + index) % ring.count]) / Float(Int16.max)
        }
    }

    mutating func reset() {
        leadIn = []
        clearPhrase()
    }

    private mutating func clearPhrase() {
        // Once wrapped, count == ring.count. Otherwise the occupied prefix starts at zero.
        if count > 0 {
            ring.withUnsafeMutableBufferPointer { $0.baseAddress?.update(repeating: 0, count: count) }
        }
        start = 0
        count = 0
        silenceCount = 0
        leadInCount = 0
    }

    private mutating func push(_ sample: Float) {
        let level = sample.isFinite ? min(1, max(-1, sample)) : 0
        let scaled = Int16((level * Float(Int16.max)).rounded())
        if count < ring.count {
            ring[count] = scaled
            count += 1
        } else {
            ring[start] = scaled
            start = (start + 1) % ring.count
            if leadInCount > 0 { leadInCount -= 1 }
        }
    }
}
