import AVFoundation
import Foundation
import Speech

/// macOS's on-device recognizer (SpeechAnalyzer). The language model is a system asset that
/// macOS downloads once and shares across apps.
actor AppleSpeechEngine: TranscriptionEngine {
    private let locale: Locale
    private var ready = false

    init(locale: Locale = .current) {
        self.locale = locale
    }

    func prepare() async throws {
        guard !ready else { return }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw EngineError.unsupportedLanguage(locale.identifier)
        }
        let transcriber = SpeechTranscriber(locale: supported, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        ready = true
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await prepare()
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return "" }
        try Task.checkCancellation()
        guard !samples.isEmpty else { return "" }

        let transcriber = SpeechTranscriber(locale: supported, preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let input = try Self.audioBuffer(samples, format: analyzerFormat) else { return "" }
        let inputs = AsyncStream<AnalyzerInput> { continuation in
            continuation.yield(AnalyzerInput(buffer: input))
            continuation.finish()
        }
        async let text = transcriber.results.reduce(into: "") { text, result in
            text += String(result.text.characters)
        }
        do {
            if let last = try await analyzer.analyzeSequence(inputs) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            try Task.checkCancellation()
            return try await text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    static func audioBuffer(_ samples: [Float], format: AVAudioFormat) throws -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Recorder.sampleRate, channels: 1, interleaved: false),
              let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.floatChannelData?[0].update(from: $0.baseAddress!, count: samples.count) }
        guard sourceFormat != format else { return source }
        guard let converter = AVAudioConverter(from: sourceFormat, to: format) else { return nil }
        let capacity = AVAudioFrameCount(ceil(Double(samples.count) * format.sampleRate / sourceFormat.sampleRate)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            guard !supplied else { status.pointee = .endOfStream; return nil }
            supplied = true
            status.pointee = .haveData
            return source
        }
        if let conversionError { throw conversionError }
        return output
    }
}

enum EngineError: LocalizedError {
    case unsupportedLanguage(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let id): "Apple Speech doesn't support \(id) on this Mac."
        }
    }
}
