import FluidAudio
import Foundation
import Testing
@testable import Parrot

/// Opt in with TEST_RUNNER_PARROT_PHRASE_CHECK=1. Uses only synthesized speech,
/// never the microphone, the user's dictations, or another app's text fields.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PARROT_PHRASE_CHECK"] == "1"))
struct PhraseCheck {
    @Test func onlyThePhraseUpToTheClickReachesTheRecognizer() async throws {
        let earlier = try speech("The purple elephant is swimming.")
        let firstWanted = try speech("Bring the red folder to the meeting.")
        let secondWanted = try speech("Please leave it by the front door.")
        let later = try speech("Bananas and carrots go in the basket.")
        let rate = PhraseBuffer.sampleRate
        let prefix = earlier
            + [Float](repeating: 0, count: 9 * rate)
            + firstWanted
            + [Float](repeating: 0, count: 3 * rate)
            + secondWanted
        let audio = prefix + later.prefix(1_200)
        let tap = Double(prefix.count) / Recorder.sampleRate
        let vad = try await VadManager()
        let engine = EngineID.parakeetUltra.make()
        try await engine.prepare()
        var times: [Int] = []
        var detection: [Int] = []
        var pipeline = PhraseListenerPipeline(vad: vad)
        for _ in 0..<7 {
            let began = ContinuousClock.now
            for i in stride(from: 0, to: audio.count, by: 800) {
                let end = min(audio.count, i + 800)
                try await pipeline.feed(Array(audio[i..<end]), uptime: Double(end) / Recorder.sampleRate)
            }
            let clicked = ContinuousClock.now
            let clip = try #require(await pipeline.take(at: tap))
            let text = try await engine.transcribe(clip).lowercased()
            times.append(Int((ContinuousClock.now - clicked) / .milliseconds(1)))
            detection.append(Int((clicked - began) / .milliseconds(1)))
            #expect(text.contains("red folder") && text.contains("meeting"))
            #expect(text.contains("front door"))
            #expect(!text.contains("elephant") && !text.contains("banana"))
            #expect(clip.count < firstWanted.count + secondWanted.count + 5 * rate)
            #expect(try await pipeline.take(at: tap) == nil)
        }
        print("Phrase benchmark: audio \(Int(tap * 1000)) ms, wanted \((firstWanted.count + secondWanted.count) / 16) ms, detector ms \(detection), tap to transcript ms \(times), median \(times.sorted()[3]) ms")
    }

    private func speech(_ text: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appending(path: "ParrotPhraseCheck.aiff")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-o", url.path, text]
        try say.run()
        say.waitUntilExit()
        let samples = try WAV.read(url)
        let first = try #require(samples.firstIndex { abs($0) > 0.005 })
        let last = try #require(samples.lastIndex { abs($0) > 0.005 })
        return Array(samples[first...last])
    }
}
