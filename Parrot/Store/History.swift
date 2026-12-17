import Foundation

struct Dictation: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var date: Date
    var text: String
    /// An `EngineID` raw value. A string, so history survives an engine being removed.
    var engine: String
    /// Length of the recording, in seconds.
    var audio: TimeInterval
    /// Time from releasing Option to having text, in seconds.
    var latency: TimeInterval
    /// What the engine heard, when cleanup changed it.
    var raw: String?

    var engineName: String { EngineID(rawValue: engine)?.name ?? engine }
}

/// Every dictation, newest first, in ~/Library/Application Support/Parrot. Recordings are kept
/// beside it as WAV files for the most recent `clipLimit` dictations, so engines can be compared
/// on real speech.
@MainActor @Observable
final class History {
    nonisolated static let folder = URL.applicationSupportDirectory.appending(path: "Parrot")
    nonisolated static let clips = folder.appending(path: "Clips")
    /// Clips with a matching .txt of the right words. `EngineEval` scores every engine on them.
    nonisolated static let evalSet = folder.appending(path: "Eval")

    static let clipLimit = 300
    private let clips: URL
    private let evalSet: URL
    private let file: URL
    nonisolated private static let writes = DispatchQueue(label: "dev.parrot.history", qos: .utility)

    private(set) var entries: [Dictation] = []

    init(folder: URL = History.folder) {
        clips = folder.appending(path: "Clips")
        evalSet = folder.appending(path: "Eval")
        file = folder.appending(path: "history.json")
        try? FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: file) {
            entries = (try? JSONDecoder().decode([Dictation].self, from: data)) ?? []
        }
    }

    nonisolated static func clip(for entry: Dictation) -> URL {
        // A user can ask to compare or reveal a clip immediately after dictation.
        flush()
        return clip(for: entry.id, in: clips)
    }

    private nonisolated static func clip(for id: UUID, in folder: URL) -> URL {
        folder.appending(path: "\(id.uuidString).wav")
    }

    func add(_ entry: Dictation, samples: [Float]) {
        entries.insert(entry, at: 0)
        // Only one recording crosses the limit. Text history is unlimited.
        let expired = entries.count > Self.clipLimit ? entries[Self.clipLimit].id : nil
        save { [clips] in
            try? WAV.write(samples, to: Self.clip(for: entry.id, in: clips))
            if let expired { try? FileManager.default.removeItem(at: Self.clip(for: expired, in: clips)) }
        }
    }

    func delete(_ entry: Dictation) {
        entries.removeAll { $0.id == entry.id }
        Self.flush()
        try? FileManager.default.removeItem(at: Self.clip(for: entry.id, in: clips))
        save()
    }

    /// Deletes every dictation and recording. The eval set stays.
    func clear() {
        entries = []
        Self.flush()
        try? FileManager.default.removeItem(at: clips)
        try? FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
        save()
    }

    /// Copies the clip into the eval set, with this text as the reference. Fix the .txt by hand
    /// if the transcript was wrong.
    func addToEvalSet(_ entry: Dictation) throws {
        Self.flush()
        try FileManager.default.createDirectory(at: evalSet, withIntermediateDirectories: true)
        let audio = Self.clip(for: entry.id, in: evalSet)
        try? FileManager.default.removeItem(at: audio)
        try FileManager.default.copyItem(at: Self.clip(for: entry.id, in: clips), to: audio)
        try entry.text.write(to: evalSet.appending(path: "\(entry.id.uuidString).txt"), atomically: true, encoding: .utf8)
    }

    /// Waits for queued clip and history writes on graceful quit or explicit file access.
    nonisolated static func flush() { writes.sync {} }

    private func save(writeClip: @escaping @Sendable () -> Void = {}) {
        // Capture the snapshot on the main actor. Serial writes preserve the order of edits.
        Self.writes.async { [entries, file] in
            writeClip()
            guard let data = try? JSONEncoder().encode(entries) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }
}
