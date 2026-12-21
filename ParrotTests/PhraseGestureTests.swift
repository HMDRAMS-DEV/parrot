import AppKit
import Testing
@testable import Parrot

struct PhraseGestureTests {
    @MainActor @Test func appKitDeliversThePressPositionAndClockThroughTheGesture() throws {
        let point = CGPoint(x: 108, y: 260)
        let monitor = PhraseTargetMonitor()
        func mouse(_ type: CGEventType, at time: TimeInterval, count: Int64) throws -> NSEvent {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left))
            event.timestamp = CGEventTimestamp(time * 1_000_000_000)
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: count)
            return try #require(NSEvent(cgEvent: event))
        }
        let time = ProcessInfo.processInfo.systemUptime
        _ = monitor.observe(try mouse(.leftMouseDown, at: time - 0.2, count: 1))
        _ = monitor.observe(try mouse(.leftMouseUp, at: time - 0.17, count: 1))
        _ = monitor.observe(try mouse(.leftMouseDown, at: time, count: 2))
        let tap = try #require(monitor.observe(try mouse(.leftMouseUp, at: time + 0.04, count: 2)))
        #expect(tap.point == point)
        #expect(abs(tap.uptime - time) < 0.00001)
    }

    @Test func recognizesNativeDoubleClickAtSecondDownTime() {
        var gesture = PhraseGesture()
        gesture.down(point: CGPoint(x: 10, y: 10), uptime: 4, count: 2, modifiers: [], interval: 0.5)
        let result = gesture.up(point: CGPoint(x: 16, y: 10), uptime: 4.5)

        #expect(result?.point == CGPoint(x: 10, y: 10))
        #expect(result?.uptime == 4)
    }

    @Test func recognizesTwoSingleClicksWithinIntervalAndDistance() {
        var gesture = PhraseGesture()
        gesture.down(point: .zero, uptime: 1, count: 1, modifiers: [], interval: 0.5)
        #expect(gesture.up(point: CGPoint(x: 2, y: 0), uptime: 1.05) == nil)
        gesture.down(point: CGPoint(x: 6, y: 0), uptime: 1.4, count: 1, modifiers: [], interval: 0.5)
        let result = gesture.up(point: CGPoint(x: 6, y: 0), uptime: 1.45)
        #expect(result?.uptime == 1.4)
    }

    @Test func rejectsOutsideIntervalMovementHoldAndModifiedClicks() {
        var gesture = PhraseGesture()
        gesture.down(point: .zero, uptime: 1, count: 1, modifiers: [], interval: 0.5)
        #expect(gesture.up(point: .zero, uptime: 1.01) == nil)
        gesture.down(point: .zero, uptime: 1.6, count: 1, modifiers: [], interval: 0.5)
        #expect(gesture.up(point: .zero, uptime: 1.61) == nil)

        gesture.down(point: .zero, uptime: 2, count: 2, modifiers: [], interval: 0.5)
        #expect(gesture.up(point: .zero, uptime: 2.51) == nil)
        gesture.down(point: .zero, uptime: 3, count: 2, modifiers: [.command], interval: 0.5)
        #expect(gesture.up(point: .zero, uptime: 3.01) == nil)
    }

    @Test func rejectsTripleClicksOutOfOrderAndResetState() {
        var gesture = PhraseGesture()
        gesture.down(point: .zero, uptime: 1, count: 3, modifiers: [], interval: 0.5)
        #expect(gesture.up(point: .zero, uptime: 1.01) == nil)
        gesture.down(point: .zero, uptime: 2, count: 1, modifiers: [], interval: 0.5)
        #expect(gesture.up(point: .zero, uptime: 1.9) == nil)

        gesture.down(point: .zero, uptime: 3, count: 1, modifiers: [], interval: 0.5)
        #expect(gesture.up(point: .zero, uptime: 3.01) == nil)
        gesture.reset()
        gesture.down(point: .zero, uptime: 3.2, count: 1, modifiers: [], interval: 0.5)
        #expect(gesture.up(point: .zero, uptime: 3.21) == nil)
    }
}
