import Foundation
import Testing
@testable import Parrot

struct StartupTests {
    @Test @MainActor func concurrentRequestsShareSpeechEngineLoad() async throws {
        let store = ParrotStore()
        let fake = FakeEngine()
        let first = store.loadTask(for: .apple) { _ in fake }
        let secondEngine = try await store.engine(.apple)

        let firstEngine = try await first.value
        #expect(store.engineStates[.apple] == .ready)

        #expect(await fake.preparations == 1)
        #expect(firstEngine as AnyObject === secondEngine as AnyObject)
    }
}

private actor FakeEngine: TranscriptionEngine {
    private(set) var preparations = 0

    func prepare() async throws {
        preparations += 1
    }

    func transcribe(_ samples: [Float]) async throws -> String { "" }
}
