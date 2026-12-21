import AVFoundation
import Testing
@testable import Parrot

struct AppleSpeechInputTests {
    @Test func convertsSyntheticSamplesToAnalyzerFormatInMemory() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false))
        let samples = [Float](repeating: 0.5, count: 1_600)
        let buffer = try #require(try AppleSpeechEngine.audioBuffer(samples, format: format))
        #expect(buffer.format == format)
        #expect(abs(Int(buffer.frameLength) - 4_800) <= 1)
        let channel = try #require(buffer.int16ChannelData?[0])
        #expect(abs(Int(channel[2_400]) - 16_384) < 16)
    }
}
