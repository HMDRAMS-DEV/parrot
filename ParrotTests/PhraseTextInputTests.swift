import AppKit
import CoreGraphics
import Darwin
import Testing
@testable import Parrot

struct PhraseTextInputTests {
    @Test func prepareReplacesControlsAndLineBreaksOnly() {
        #expect(PhraseTextInput.prepare("Hi\n世界👩🏽‍💻\u{0301}") == "Hi 世界👩🏽‍💻\u{0301}")
    }

    @Test func postCreatesTaggedUnicodePairsForTargetWithoutPosting() {
        let text = "Hello 👩🏽‍💻 — café!!"
        var events: [(CGEvent, pid_t)] = []
        let posted = PhraseTextInput.post(text, to: 42, stillCurrent: { true }) { event, pid in
            events.append((event, pid))
        }

        #expect(posted)
        #expect(events.count == 4)
        #expect(events.allSatisfy { $0.1 == 42 })
        #expect(events.map { $0.0.getIntegerValueField(.eventSourceUserData) }.allSatisfy { $0 == 0x504152524F545048 })
        #expect(events.allSatisfy { $0.0.flags.isEmpty })
        let down = events.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? unicode($0.element.0) : nil }.joined()
        let up = events.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? nil : unicode($0.element.0) }.joined()
        #expect(down == text)
        #expect(up == text)

        let tagged = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        tagged.setIntegerValueField(.eventSourceUserData, value: 0x504152524F545048)
        tagged.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(getpid()))
        let untagged = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        untagged.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(getpid()))
        #expect(PhraseTextInput.isOwnEvent(NSEvent(cgEvent: tagged)!))
        #expect(!PhraseTextInput.isOwnEvent(NSEvent(cgEvent: untagged)!))
    }

    @Test func cancellationStopsBeforeNextPair() {
        var checks = 0
        var eventCount = 0
        let posted = PhraseTextInput.post(String(repeating: "a", count: 21), to: 42, stillCurrent: {
            checks += 1
            return checks == 1
        }) { _, _ in eventCount += 1 }

        #expect(!posted)
        #expect(eventCount == 2)
    }

    @Test func invalidInputAndPidPostNothing() {
        var eventCount = 0
        #expect(!PhraseTextInput.post("x", to: 0, stillCurrent: { true }) { _, _ in eventCount += 1 })
        let oversizedCluster = "a" + String(repeating: "\u{0301}", count: 25)
        #expect(!PhraseTextInput.post(oversizedCluster, to: 42,
                                      stillCurrent: { true }) { _, _ in eventCount += 1 })
        #expect(!PhraseTextInput.post("", to: 42, stillCurrent: { true }) { _, _ in eventCount += 1 })
        #expect(eventCount == 0)
    }

    @Test func postingSanitizesControlsAndPreservesUnicode() {
        let text = "a\nb\u{2028}c e\u{0301} 😀"
        var events: [CGEvent] = []
        #expect(PhraseTextInput.post(text, to: 42, stillCurrent: { true }) { event, _ in events.append(event) })
        let down = events.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? unicode($0.element) : nil }.joined()
        #expect(down == "a b c e\u{0301} 😀")
    }

    @MainActor @Test func asyncPacedPostDeliversLongMultiChunkMessageAndRespectsCancellation() async {
        let longText = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 6) // 270 chars = 14 chunks
        var events: [CGEvent] = []
        let posted = await PhraseTextInput.post(longText, to: 42, chunkDelay: .milliseconds(1), stillCurrent: { true }) { event, _ in
            events.append(event)
        }
        #expect(posted)
        let down = events.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? unicode($0.element) : nil }.joined()
        #expect(down == longText)

        var checks = 0
        var partialEvents = 0
        let cancelled = await PhraseTextInput.post(longText, to: 42, chunkDelay: .milliseconds(1), stillCurrent: {
            checks += 1
            return checks <= 2
        }) { _, _ in partialEvents += 1 }
        #expect(!cancelled)
        #expect(partialEvents == 4)
    }

    private func unicode(_ event: CGEvent) -> String {
        var count = 0
        var buffer = [UniChar](repeating: 0, count: 20)
        event.keyboardGetUnicodeString(maxStringLength: buffer.count, actualStringLength: &count,
                                       unicodeString: &buffer)
        return String(decoding: buffer.prefix(count), as: UTF16.self)
    }
}
