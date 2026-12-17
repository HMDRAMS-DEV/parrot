import Foundation
import Testing
@testable import Parrot

struct HistoryTests {
    @Test @MainActor func addKeepsAllTextAndExpiresOnlyTheOldestClip() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let seeded = (0...History.clipLimit).map { item in
            Dictation(date: Date(timeIntervalSince1970: Double(item)), text: "entry \(item)", engine: "parakeetUltra", audio: 1, latency: 0.1)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(seeded).write(to: folder.appending(path: "history.json"))
        try FileManager.default.createDirectory(at: folder.appending(path: "Clips"), withIntermediateDirectories: true)
        let expired = seeded[History.clipLimit - 1]
        try Data([1]).write(to: clip(expired, in: folder))
        let retained = seeded[History.clipLimit - 2]
        try Data([2]).write(to: clip(retained, in: folder))

        let history = History(folder: folder)
        let newest = Dictation(date: .now, text: "new", engine: "parakeetUltra", audio: 1, latency: 0.1)
        history.add(newest, samples: [0, 0.25, -0.25])
        #expect(history.entries.first?.id == newest.id)
        History.flush()
        #expect(FileManager.default.fileExists(atPath: clip(newest, in: folder).path))

        #expect(history.entries.count == History.clipLimit + 2)
        #expect(history.entries.last?.id == seeded.last?.id)
        #expect(!FileManager.default.fileExists(atPath: clip(expired, in: folder).path))
        #expect(FileManager.default.fileExists(atPath: clip(retained, in: folder).path))
        #expect(History(folder: folder).entries == history.entries)
    }

    @Test @MainActor func deleteAndClearKeepDiskInSyncAfterFlush() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = History(folder: folder)
        let entry = Dictation(date: .now, text: "words", engine: "parakeetUltra", audio: 1, latency: 0.1)
        history.add(entry, samples: [0, 0.25, -0.25])
        history.delete(entry)
        History.flush()
        #expect(!FileManager.default.fileExists(atPath: clip(entry, in: folder).path))
        #expect(History(folder: folder).entries.isEmpty)
        history.add(entry, samples: [0, 0.25, -0.25])
        history.clear()
        History.flush()
        #expect(!FileManager.default.fileExists(atPath: clip(entry, in: folder).path))
        #expect(History(folder: folder).entries.isEmpty)
    }

    @Test @MainActor func addToEvalSetWaitsForPendingClipAndClearPreservesEval() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = History(folder: folder)
        let entry = Dictation(date: .now, text: "reference words", engine: "parakeetUltra", audio: 1, latency: 0.1)
        history.add(entry, samples: [0, 0.25, -0.25])
        try history.addToEvalSet(entry)
        let eval = folder.appending(path: "Eval/\(entry.id.uuidString).wav")
        #expect(FileManager.default.fileExists(atPath: eval.path))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Eval/\(entry.id.uuidString).txt").path))

        history.clear()
        History.flush()
        #expect(FileManager.default.fileExists(atPath: eval.path))
        #expect(History(folder: folder).entries.isEmpty)
    }

    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "Parrot-History-\(UUID().uuidString)")
    }

    private func clip(_ entry: Dictation, in folder: URL) -> URL {
        folder.appending(path: "Clips/\(entry.id.uuidString).wav")
    }
}
