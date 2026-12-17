import FluidAudio
import Foundation
import Testing
@testable import Parrot

/// Compares a long final transcription with exact-window reuse from recording-time previews.
/// Opt in with TEST_RUNNER_PARROT_DICTATION_CHECK=1. Uses only the local eval set and models.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PARROT_DICTATION_CHECK"] != nil))
struct DictationCheck {
    @Test func reusedFinalMatchesPlainTranscription() async throws {
        try #require(EngineID.parakeetUltra.isDownloaded && S1MiniCleaner.isDownloaded, "Local Parakeet Ultra and S1-mini models are required")
        let files = try FileManager.default.contentsOfDirectory(at: History.evalSet, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }.sorted { $0.path < $1.path }
        var samples: [Float] = []
        for file in files where samples.count < 30 * 16_000 {
            samples.append(contentsOf: try WAV.read(file))
        }
        samples = Array(samples.prefix(45 * 16_000))
        try #require(samples.count >= 30 * 16_000, "Local eval clips must total at least 30 seconds")

        let engine = ParakeetEngine(version: .ultra)
        let cleaner = S1MiniCleaner()
        let short = Array(samples.prefix(2 * 16_000))
        try await engine.prepare()
        let warm = try await engine.transcribe(short)
        _ = try await cleaner.clean(warm, usingDraft: false)
        _ = try await cleaner.clean(warm, vocabulary: [])

        let plainStart = ContinuousClock.now
        let plain = try await engine.transcribe(samples)
        let plainSeconds = (ContinuousClock.now - plainStart) / .seconds(1)
        let plainClean = try await cleaner.clean(plain, usingDraft: false).trimmingCharacters(in: .whitespacesAndNewlines)
        let plainTotal = (ContinuousClock.now - plainStart) / .seconds(1)

        let reuse = BatchWindowReuseContext(maximumEntries: 32)
        for seconds in stride(from: 16, through: samples.count / 16_000, by: 12) {
            let prefix = Array(samples.prefix(seconds * 16_000))
            _ = try await engine.transcribe(prefix, reuse: reuse, preview: true)
        }
        let before = await reuse.statistics()
        let reusedStart = ContinuousClock.now
        let reused = try await engine.transcribe(samples, reuse: reuse)
        let reusedSeconds = (ContinuousClock.now - reusedStart) / .seconds(1)
        let reusedClean = try await cleaner.clean(reused, vocabulary: []).trimmingCharacters(in: .whitespacesAndNewlines)
        let reusedTotal = (ContinuousClock.now - reusedStart) / .seconds(1)
        let stats = await reuse.statistics()
        let rawMatches = plain == reused
        let cleanMatches = plainClean == reusedClean
        print("ASR \(plainSeconds)s vs \(reusedSeconds)s, with cleanup \(plainTotal)s vs \(reusedTotal)s, final cache hits \(stats.hits - before.hits)")
        #expect(rawMatches)
        #expect(cleanMatches)
    }
}
