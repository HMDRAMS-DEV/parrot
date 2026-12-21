import AppKit
import CoreGraphics
import Darwin

enum PhraseTextInput {
    private static let eventMarker: Int64 = 0x504152524F545048
    private static let maximumUTF16Length = 20

    static func prepare(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                return " "
            default:
                return scalar
            }
        }))
    }

    static func post(_ text: String, to pid: pid_t, stillCurrent: () -> Bool) -> Bool {
        post(text, to: pid, stillCurrent: stillCurrent) { event, target in
            event.postToPid(target)
        }
    }

    /// Paces multi-chunk unicode events slightly so Chromium/Electron/AppKit event queues
    /// do not drop chunks while allowing real user clicks or keystrokes to cancel cleanly.
    @MainActor
    static func post(_ text: String, to pid: pid_t, chunkDelay: Duration = .milliseconds(2),
                     stillCurrent: () -> Bool) async -> Bool {
        await post(text, to: pid, chunkDelay: chunkDelay, stillCurrent: stillCurrent) { event, target in
            event.postToPid(target)
        }
    }

    @MainActor
    static func post(_ text: String, to pid: pid_t, chunkDelay: Duration = .milliseconds(2),
                     stillCurrent: () -> Bool,
                     sink: (CGEvent, pid_t) -> Void) async -> Bool {
        guard let pairs = buildPairs(text, pid: pid) else { return false }
        for (index, (down, up)) in pairs.enumerated() {
            guard stillCurrent() else { return false }
            sink(down, pid)
            sink(up, pid)
            if index + 1 < pairs.count, chunkDelay > .zero {
                try? await Task.sleep(for: chunkDelay)
            }
        }
        return true
    }

    // The sink keeps event creation and chunking testable without posting system events.
    static func post(_ text: String, to pid: pid_t, stillCurrent: () -> Bool,
                     sink: (CGEvent, pid_t) -> Void) -> Bool {
        guard let pairs = buildPairs(text, pid: pid) else { return false }
        for (down, up) in pairs {
            guard stillCurrent() else { return false }
            sink(down, pid)
            sink(up, pid)
        }
        return true
    }

    private static func buildPairs(_ text: String, pid: pid_t) -> [(CGEvent, CGEvent)]? {
        guard pid > 0 else { return nil }
        let prepared = prepare(text)
        guard !prepared.isEmpty, let chunks = makeChunks(prepared) else { return nil }
        var pairs: [(CGEvent, CGEvent)] = []
        pairs.reserveCapacity(chunks.count)
        for chunk in chunks {
            guard let down = makeEvent(chunk, keyDown: true), let up = makeEvent(chunk, keyDown: false) else {
                return nil
            }
            down.flags = []
            up.flags = []
            down.setIntegerValueField(.eventSourceUserData, value: eventMarker)
            up.setIntegerValueField(.eventSourceUserData, value: eventMarker)
            pairs.append((down, up))
        }
        return pairs
    }

    static func isOwnEvent(_ event: NSEvent) -> Bool {
        guard let cgEvent = event.cgEvent else { return false }
        return cgEvent.getIntegerValueField(.eventSourceUserData) == eventMarker
            && cgEvent.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
    }

    private static func makeChunks(_ text: String) -> [String]? {
        var chunks: [String] = []
        var chunk = ""
        var length = 0
        for character in text {
            let characterLength = String(character).utf16.count
            guard characterLength <= maximumUTF16Length else { return nil }
            if length + characterLength > maximumUTF16Length {
                chunks.append(chunk)
                chunk = ""
                length = 0
            }
            chunk.append(character)
            length += characterLength
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }

    private static func makeEvent(_ text: String, keyDown: Bool) -> CGEvent? {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: keyDown) else { return nil }
        let units = Array(text.utf16)
        units.withUnsafeBufferPointer { buffer in
            event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress!)
        }
        return event
    }
}
