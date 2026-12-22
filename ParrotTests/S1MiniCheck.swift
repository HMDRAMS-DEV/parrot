import Foundation
import Testing
@testable import Parrot

/// Runs S1-mini on the examples from its model card. Downloads the model (630 MB), so it only
/// runs on request:
///
///     TEST_RUNNER_PARROT_S1MINI=1 xcodebuild ... test -only-testing:ParrotTests/S1MiniCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PARROT_S1MINI"] != nil))
struct S1MiniCheck {
    @Test func cleansTheModelCardExamples() async throws {
        let cleaner = S1MiniCleaner()
        let examples = [
            "i think the answer is forty two no sorry forty three",
            "let's meet at half past two tomorrow uh actually make it three fifteen p m",
            "send it to support at superwhisper dot com",
            "hmm im gonna be late um can you uh tell the team to start without me",
            "what is the capital of france",
            "um so i was thinking we could uh ship on friday you know and then like see what people say",
        ]
        for text in examples {
            let start = ContinuousClock.now
            let raw = try await cleaner.clean(text, vocabulary: [])
            let elapsed = ContinuousClock.now - start
            let reference = try await cleaner.clean(text, usingDraft: false)
            #expect(raw == reference, "Speculative output differs for: \(text)")
            let kept = cleaner.isFaithful(raw, to: text) ? "kept" : "rejected"
            print("S1-mini \(elapsed), \(kept): \(text) -> \(raw)")
        }
        #expect(await Cleanup.guarded(examples[0], with: cleaner, vocabulary: []) == "I think the answer is 43.")
    }

    /// Every length of dictation needs differently sized GPU buffers. MLX keeps them for reuse, so
    /// without a cache limit a day of dictation grows Parrot to several GB.
    @Test func memoryStaysFlatAcrossDictations() async throws {
        let cleaner = S1MiniCleaner()
        let words = "um so i was thinking we could uh ship the new build on friday and then see what people say about it before we plan the next one".split(separator: " ")
        _ = try await cleaner.clean("warm up", vocabulary: [])
        let start = Self.footprint()
        var peak = start
        let clock = ContinuousClock.now
        for round in 0..<30 {
            let count = 5 + (round * 37) % 300
            let text = (0..<count).map { String(words[($0 + round) % words.count]) }.joined(separator: " ")
            _ = try await cleaner.clean(text, vocabulary: [])
            peak = max(peak, Self.footprint())
            if round % 10 == 9 { print("S1-mini memory after \(round + 1): \(Self.footprint()) MB") }
        }
        print("S1-mini memory: start \(start) MB, peak \(peak) MB, 30 cleanups in \(ContinuousClock.now - clock)")
        #expect(peak < 1_500, "S1-mini should stay near its 0.6 GB of weights")
    }

    /// The memory Activity Monitor shows for this process, in MB.
    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) / 1_048_576 : 0
    }
}

struct S1MiniAcceptedPrefixTests {
    @Test func emptyDraftAcceptsNothing() {
        let tokens: [Int] = []
        #expect(S1MiniCleaner.acceptedPrefix(draft: tokens[0..<0], predictions: [9], stop: []) == 0)
    }

    @Test func comparesUsingArraySliceIndices() {
        let tokens = [80, 81, 82, 83]
        #expect(S1MiniCleaner.acceptedPrefix(draft: tokens[2...], predictions: [82, 83, 7], stop: []) == 2)
    }

    @Test func matchedDraftExcludesBonusPrediction() {
        let tokens = [4, 5]
        #expect(S1MiniCleaner.acceptedPrefix(draft: tokens[...], predictions: [4, 5, 6], stop: []) == 2)
    }

    @Test func stopsBeforeFirstMismatch() {
        let tokens = [4, 5, 6]
        #expect(S1MiniCleaner.acceptedPrefix(draft: tokens[...], predictions: [4, 9, 6], stop: []) == 1)
    }

    @Test func stopsBeforeEosEvenWhenDraftMatches() {
        let tokens = [4, 5, 6]
        #expect(S1MiniCleaner.acceptedPrefix(draft: tokens[...], predictions: [4, 5, 6], stop: [6]) == 2)
    }
}
