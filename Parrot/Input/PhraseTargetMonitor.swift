import AppKit

/// Listen passively. The second down cuts off the audio. The corresponding up
/// confirms it wasn't a drag and gives the clicked app time to focus its editor.
@MainActor
final class PhraseTargetMonitor {
    typealias Handler = @MainActor (Result<PhraseTarget, PhraseBlock>) -> Void
    private var monitor: Any?
    private var gesture = PhraseGesture()
    private var generation: UInt64 = 0

    func start(onTap: @escaping Handler) -> Bool {
        stop()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .keyDown, .flagsChanged, .rightMouseDown, .otherMouseDown]
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let click = self.observe(event) else { return }
                self.resolve(click, onTap: onTap)
            }
        }
        return monitor != nil
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        gesture.reset()
        generation &+= 1
    }

    func observe(_ event: NSEvent) -> PhraseDoubleClick? {
        // A new user click or keystroke cancels any insertion still in flight.
        // Parrot's own tagged text events can also reach the global monitor.
        if event.type == .keyDown, PhraseTextInput.isOwnEvent(event) { return nil }
        if event.type != .leftMouseUp { generation &+= 1 }
        switch event.type {
        case .leftMouseDown:
            gesture.down(point: Self.point(event), uptime: event.timestamp, count: event.clickCount,
                         modifiers: event.modifierFlags, interval: NSEvent.doubleClickInterval)
        case .leftMouseUp:
            return gesture.up(point: Self.point(event), uptime: event.timestamp)
        default:
            gesture.reset()
        }
        return nil
    }

    private static func point(_ event: NSEvent) -> CGPoint {
        if let point = event.cgEvent?.location { return point }
        // A global AppKit event without a CGEvent uses bottom-left screen coordinates.
        let point = event.locationInWindow
        return CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
    }

    private func resolve(_ click: PhraseDoubleClick, onTap: @escaping Handler) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else { return }
        let token = generation
        let isCurrent = { [weak self] in
            self?.generation == token && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        let result = PhraseTarget.at(click, pid: pid, isCurrent: isCurrent)
        guard case .failure(.notField) = result else {
            onTap(result)
            return
        }
        // Focus may still be moving from the previous editor at mouse-up.
        Task {
            try? await Task.sleep(for: .milliseconds(45))
            guard isCurrent() else { return }
            onTap(PhraseTarget.at(click, pid: pid, isCurrent: isCurrent))
        }
    }
}
