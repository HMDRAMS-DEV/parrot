import AppKit

struct PhraseDoubleClick {
    let point: CGPoint
    let uptime: TimeInterval

    static func accepts(count: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        count == 2 && modifiers.intersection([.command, .option, .control, .shift]).isEmpty
    }

    func ended(at point: CGPoint, uptime: TimeInterval) -> Bool {
        (0...0.5).contains(uptime - self.uptime) &&
            hypot(point.x - self.point.x, point.y - self.point.y) <= 6
    }
}

struct PhraseGesture {
    private struct Press {
        let point: CGPoint
        let uptime: TimeInterval
    }

    private var firstClick: Press?
    private var active: Press?
    private var activeIsSecondClick = false

    mutating func down(point: CGPoint, uptime: TimeInterval, count: Int, modifiers: NSEvent.ModifierFlags, interval: TimeInterval) {
        guard uptime.isFinite, PhraseDoubleClick.accepts(count: count, modifiers: modifiers) ||
                (count == 1 && modifiers.intersection([.command, .option, .control, .shift]).isEmpty) else {
            reset()
            return
        }

        if count == 2 {
            firstClick = nil
            active = Press(point: point, uptime: uptime)
            activeIsSecondClick = true
            return
        }

        guard interval.isFinite, interval >= 0 else {
            reset()
            return
        }
        let canPair = firstClick.map {
            uptime >= $0.uptime && uptime - $0.uptime <= interval &&
                hypot(point.x - $0.point.x, point.y - $0.point.y) <= 6
        } ?? false
        active = Press(point: point, uptime: uptime)
        activeIsSecondClick = canPair
        if !canPair { firstClick = nil }
    }

    mutating func up(point: CGPoint, uptime: TimeInterval) -> PhraseDoubleClick? {
        guard uptime.isFinite, let press = active else {
            reset()
            return nil
        }
        active = nil
        guard PhraseDoubleClick(point: press.point, uptime: press.uptime).ended(at: point, uptime: uptime) else {
            firstClick = nil
            activeIsSecondClick = false
            return nil
        }
        if activeIsSecondClick {
            let result = PhraseDoubleClick(point: press.point, uptime: press.uptime)
            firstClick = nil
            activeIsSecondClick = false
            return result
        }
        firstClick = Press(point: press.point, uptime: press.uptime)
        activeIsSecondClick = false
        return nil
    }

    mutating func reset() {
        firstClick = nil
        active = nil
        activeIsSecondClick = false
    }
}
