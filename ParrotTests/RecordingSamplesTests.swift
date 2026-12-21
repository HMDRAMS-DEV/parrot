import AVFoundation
import Foundation
import Testing
@testable import Parrot

struct RecordingSamplesTests {
    @Test @MainActor func interleavedStereoUSBStreamConvertsToMono16k() throws {
        let inputFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let frameCount: AVAudioFrameCount = 4_800
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let interleaved = try #require(buffer.floatChannelData?[0])
        for index in 0..<(Int(frameCount) * 2) { interleaved[index] = 0.25 }

        let samples = Recorder.Samples()
        let converter = try Converter(from: inputFormat) { samples.append($0) }
        converter.convert(buffer)
        let converted = samples.finish()

        #expect((1_200...1_600).contains(converted.count))
        #expect(converted.allSatisfy { $0.isFinite })
        #expect(converted.contains { abs($0 - 0.25) < 0.01 })
    }

    @Test @MainActor func timestampsReferToTheEndOfTheInputBuffer() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        buffer.floatChannelData?[0].update(repeating: 0, count: 4_800)
        let collected = Recorder.Samples()
        let converter = try Converter(from: format) { _, end in collected.append([Float(end)]) }
        converter.convert(buffer, hostTime: AVAudioTime.hostTime(forSeconds: 42))
        let captured = try #require(collected.snapshot().first)
        #expect(abs(captured - 42.1) < 0.0001)
    }

    /// Run with TEST_RUNNER_PARROT_MIC_CHECK=1, a selected USB mic and AirPods as the Mac default.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PARROT_MIC_CHECK"] == "1"))
    @MainActor func selectedMicrophoneStartsQuicklyAndDeliversSamples() async throws {
        try #require(Permissions.microphone == .authorized)
        let uid = try #require(UserDefaults.standard.string(forKey: "input"))
        let input = try #require(AudioInputs.find(uid))

        let recorder = Recorder()
        var opens: [Duration] = []
        var firstBuffers: [Duration] = []
        for run in 0..<3 {
            if run > 0 { try await Task.sleep(for: .milliseconds(300)) }
            let start = ContinuousClock.now
            try await recorder.start(from: input)
            defer { _ = recorder.stop() }
            let opened = ContinuousClock.now - start
            let deadline = ContinuousClock.now + .seconds(2)
            while recorder.snapshot().isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let first = ContinuousClock.now - start
            try #require(!recorder.snapshot().isEmpty, "No audio arrived")
            try await Task.sleep(for: .milliseconds(300))
            let count = recorder.snapshot().count
            #expect((3_000...9_000).contains(count), "Expected 16 kHz mono audio, got \(count) samples")
            print("Mic run \(run + 1): open \(Int(opened / .milliseconds(1))) ms, first buffer \(Int(first / .milliseconds(1))) ms")
            opens.append(opened)
            firstBuffers.append(first)
        }
        #expect(opens.sorted()[1] < .milliseconds(300))
        #expect(firstBuffers.sorted()[1] < .milliseconds(400))
    }

    @Test @MainActor func snapshotsPreserveOrderAndRemainStable() {
        let samples = Recorder.Samples()
        samples.append([0.1, 0.2])
        let first = samples.snapshot()
        samples.append([0.3])
        let second = samples.snapshot()
        samples.append([0.4, 0.5])

        #expect(first == [0.1, 0.2])
        #expect(second == [0.1, 0.2, 0.3])
        #expect(samples.finish() == [0.1, 0.2, 0.3, 0.4, 0.5])
        #expect(first == [0.1, 0.2])
        #expect(second == [0.1, 0.2, 0.3])
    }

    @Test @MainActor func finishWorksWithOrWithoutPriorSnapshot() {
        let withoutSnapshot = Recorder.Samples()
        withoutSnapshot.append([1, 2, 3])
        #expect(withoutSnapshot.finish() == [1, 2, 3])
        #expect(withoutSnapshot.finish().isEmpty)

        let withSnapshot = Recorder.Samples()
        withSnapshot.append([4, 5])
        #expect(withSnapshot.snapshot() == [4, 5])
        withSnapshot.append([6])
        #expect(withSnapshot.finish() == [4, 5, 6])
        #expect(withSnapshot.snapshot().isEmpty)
    }

    @Test @MainActor func separateRecordersKeepLateSamplesIsolated() {
        let previous = Recorder.Samples()
        previous.append([7, 8])
        let next = Recorder.Samples()
        next.append([9])
        previous.append([10])

        #expect(previous.finish() == [7, 8, 10])
        #expect(next.finish() == [9])
    }
}
