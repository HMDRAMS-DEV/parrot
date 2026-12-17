import Foundation
import Testing
@testable import Parrot

struct RecordingSamplesTests {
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
