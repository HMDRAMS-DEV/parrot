import Foundation
import HuggingFace
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

/// S1-mini by Superwhisper: Qwen3 0.6B trained only to clean dictation. Beyond punctuation and
/// fillers, it resolves self-corrections ("forty two no sorry forty three" becomes "43") and
/// writes numbers, dates, and emails. Runs on the GPU with MLX, 8-bit weights from
/// mlx-community, downloaded to ~/Library/Application Support/Parrot/Models on first use.
actor S1MiniCleaner: Cleaner {
    static let repo = "mlx-community/S1-mini-MLX-8bit"
    static let folder = URL.applicationSupportDirectory.appending(path: "Parrot/Models")

    // The model card asks for this exact prompt and a control line before the transcript.
    private static let instructions = "You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, structure, and context settings; clean the transcript to match those settings and output only the cleaned text."
    private static let control = "[Styling: semi-formal] [Structure: prose] [Context: general]"

    /// Freed GPU memory MLX may keep for reuse.
    private static let cacheLimit = 128 * 1_048_576

    private var loading: Task<ModelContainer, any Error>?

    /// Whether picking it needs a download first.
    static var isDownloaded: Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: "models--" + repo.replacingOccurrences(of: "/", with: "--")).path)
    }

    /// Downloads the model if needed and loads it. Safe to call again. `progress` reports the
    /// download, 0 to 1, to the first caller only.
    func load(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> ModelContainer {
        let task = loading ?? Task {
            // MLX keeps every freed buffer by default, and each length of dictation needs new
            // sizes, so Parrot grew to several GB in a day.
            Memory.cacheLimit = Self.cacheLimit
            let hub = HubClient(cache: HubCache(cacheDirectory: Self.folder))
            return try await loadModelContainer(from: HubDownloader(hub: hub), using: TokenizerLoader(), id: Self.repo) { progress($0.fractionCompleted) }
        }
        loading = task
        do {
            return try await task.value
        } catch {
            loading = nil
            throw error
        }
    }

    func clean(_ text: String, vocabulary: [String]) async throws -> String {
        try await clean(text, usingDraft: true)
    }

    func clean(_ text: String, usingDraft: Bool) async throws -> String {
        let model = try await load()
        let draft = await model.encode(text)
        let limit = draft.count * 13 / 10 + 32
        let input = UserInput(
            chat: [.system(Self.instructions), .user(Self.control + "\n" + text)],
            additionalContext: ["enable_thinking": false])
        let prepared = try await model.prepare(input: input)
        if usingDraft, let output = try await Self.verifyDraft(
            draft, prompt: prepared.text.tokens.asArray(Int.self), model: model, limit: limit
        ) {
            return output
        }

        // Keep normal greedy generation for models that cannot rewind their cache.
        var output = ""
        for await generation in try await model.generate(input: prepared, parameters: GenerateParameters(maxTokens: limit, temperature: 0)) {
            if case .chunk(let chunk) = generation { output += chunk }
        }
        return output
    }

    /// Most of the cleaned text is already in the transcript. Have S1-mini verify up to
    /// 16 tokens at once, discarding all predictions beyond its first edit.
    private static func verifyDraft(_ draft: [Int], prompt: [Int], model: ModelContainer, limit: Int) async throws -> String? {
        try await model.perform { context -> String? in
            guard context.model is Qwen3Model, var last = prompt.last else { return nil }
            let cache = try makePromptCache(model: context.model, parameters: nil)
            guard canTrimPromptCache(cache) else { return nil }
            let tokenizer = context.tokenizer
            var stop = context.configuration.eosTokenIds
            stop.formUnion(context.configuration.extraEOSTokens.compactMap(tokenizer.convertTokenToId))
            stop.formUnion([tokenizer.eosTokenId, tokenizer.unknownTokenId].compactMap { $0 })

            // Prefill all but one token. Each pass consumes the previous prediction and
            // proposes the next stretch of the raw transcript to the same causal model.
            for start in stride(from: 0, to: prompt.count - 1, by: 512) {
                let end = min(start + 512, prompt.count - 1)
                let chunk = MLXArray(prompt[start..<end].map(Int32.init), [1, end - start])
                _ = context.model(chunk, cache: cache)
                eval(cache)
            }
            var cursor = 0
            var output: [Int] = []
            while output.count < limit {
                try Task.checkCancellation()
                let count = min(16, draft.count - cursor, limit - output.count - 1)
                let block = draft[cursor..<(cursor + count)]
                let input = MLXArray(([last] + block).map(Int32.init), [1, count + 1])
                let predictions = context.model(input, cache: cache).argMax(axis: -1).asArray(Int.self)

                // Only take the exact greedy match, then the model's correction (or bonus).
                guard predictions.count == count + 1 else { return nil }
                let accepted = acceptedPrefix(draft: block, predictions: predictions, stop: stop)
                output.append(contentsOf: predictions.prefix(accepted))
                cursor += accepted
                last = predictions[accepted]
                if stop.contains(last) { break }
                output.append(last)
                let rejected = count - accepted
                if rejected > 0, trimPromptCache(cache, numTokens: rejected) != rejected {
                    return nil
                }
                // Rejoin after punctuation or a deletion. This only changes the next
                // proposal. Every emitted token must still come from the model.
                if let match = draft[cursor..<min(cursor + 12, draft.count)].firstIndex(of: last) {
                    cursor = match + 1
                }
            }
            return tokenizer.decode(tokenIds: output, skipSpecialTokens: true)
        }
    }

    static func acceptedPrefix(draft: ArraySlice<Int>, predictions: [Int], stop: Set<Int>) -> Int {
        var count = 0
        for (proposed, predicted) in zip(draft, predictions) {
            guard proposed == predicted, !stop.contains(predicted) else { break }
            count += 1
        }
        return count
    }

    nonisolated func isFaithful(_ cleaned: String, to original: String) -> Bool {
        Cleanup.addsNoWords(cleaned, to: original)
    }
}

// mlx-swift-lm ships these two bridges as macros, which Xcode makes you trust before building.

private struct HubDownloader: MLXLMCommon.Downloader {
    let hub: HubClient

    func download(id: String, revision: String?, matching patterns: [String], useLatest: Bool, progressHandler: @Sendable @escaping (Progress) -> Void) async throws -> URL {
        guard let repo = Repo.ID(rawValue: id) else { throw CocoaError(.fileNoSuchFile) }
        return try await hub.downloadSnapshot(of: repo, revision: revision ?? "main", matching: patterns) { @MainActor progress in
            progressHandler(progress)
        }
    }
}

private struct TokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
