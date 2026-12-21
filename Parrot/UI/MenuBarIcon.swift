import AppKit

/// Keep the red call and recording indicators. Last phrase has a distinct shape
/// for each state so the menu bar is readable without relying on color alone.
enum MenuBarIcon {
    static func image(for phase: ParrotStore.Phase, onCall: Bool = false, phrase: PhraseStatus? = nil) -> NSImage {
        let status = phase == .idle && !onCall ? phrase : nil
        let plain = phase == .idle && !onCall && status == nil
        let size = NSSize(width: 20, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let glyph = NSRect(x: 0, y: 1, width: 17, height: 16)
            drawParrot(in: glyph)
            guard !plain else { return true }

            let tint = status == .listening(.quiet) ? nil : status?.color
            (tint ?? NSColor.labelColor).setFill()
            glyph.fill(using: .sourceAtop)
            let dot = NSRect(x: rect.maxX - 8, y: 0, width: 8, height: 8)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver

            if let status {
                drawStatus(status, in: dot)
                return true
            }
            switch phase {
            case .idle:
                let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 1, dy: 1))
                ring.lineWidth = 2
                NSColor.systemRed.setStroke()
                ring.stroke()
            case .recording, .awaitingWords, .hearing:
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: dot).fill()
            case .transcribing:
                let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 1, dy: 1))
                ring.lineWidth = 1.6
                NSColor.labelColor.setStroke()
                ring.stroke()
            }
            return true
        }
        image.isTemplate = plain
        image.accessibilityDescription = status.map { "Parrot, \($0.title)" } ?? "Parrot"
        return image
    }

    private static func drawStatus(_ status: PhraseStatus, in dot: NSRect) {
        status.color.set()
        switch status {
        case .listening(.quiet), .listening(.ready):
            NSBezierPath(ovalIn: dot).fill()
        case .listening(.speaking):
            for offset in [-3.0, 0, 3.0] {
                let height: CGFloat = offset == 0 ? 8 : 4
                let bar = NSRect(x: dot.midX + offset - 1, y: dot.midY - height / 2, width: 2, height: height)
                NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
            }
        case .transcribing:
            let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 2
            ring.stroke()
        case .pasted:
            let check = NSBezierPath()
            check.move(to: NSPoint(x: dot.minX + 1, y: dot.midY))
            check.line(to: NSPoint(x: dot.minX + 3, y: dot.minY + 1.5))
            check.line(to: NSPoint(x: dot.maxX - 1, y: dot.maxY - 1))
            check.lineWidth = 2
            check.lineJoinStyle = .round
            check.lineCapStyle = .round
            check.stroke()
        case .noSpeech, .noWords, .failed, .blocked:
            NSBezierPath(roundedRect: NSRect(x: dot.midX - 1.25, y: 3, width: 2.5, height: 5), xRadius: 1, yRadius: 1).fill()
            NSBezierPath(ovalIn: NSRect(x: dot.midX - 1.2, y: 0, width: 2.4, height: 2.4)).fill()
        }
    }

    /// The parrot from scripts/render-icon.swift, simplified: wings, body, beak, and tail as one
    /// silhouette, with the eye and the beak seam cut out.
    private static func drawParrot(in rect: NSRect) {
        // The icon's parrot spans x 242...782 and y 220...740 on its 1024pt canvas.
        let scale = min(rect.width / 540, rect.height / 520)
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: rect.midX + (x - 512) * scale, y: rect.midY + (y - 480) * scale)
        }
        func slice(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ a: CGFloat, _ b: CGFloat) -> NSBezierPath {
            let path = NSBezierPath()
            path.move(to: point(x, y))
            path.appendArc(withCenter: point(x, y), radius: r * scale, startAngle: a, endAngle: b)
            path.close()
            return path
        }

        NSColor.black.setFill()
        slice(512, 540, 270, 180, 360).fill()
        slice(422, 400, 190, 270, 360).fill()
        NSBezierPath(rect: NSRect(origin: point(422, 400), size: NSSize(width: 180 * scale, height: 250 * scale))).fill()
        slice(512, 650, 90, 0, 180).fill()
        slice(422, 650, 90, 0, 90).fill()
        slice(602, 560, 120, 0, 90).fill()

        let context = NSGraphicsContext.current
        context?.compositingOperation = .clear
        let seam = NSBezierPath()
        seam.move(to: point(602, 560))
        seam.line(to: point(602, 680))
        seam.lineWidth = 1.2
        seam.stroke()
        NSBezierPath(ovalIn: NSRect(origin: point(496, 621), size: NSSize(width: 68 * scale, height: 68 * scale))).fill()
        context?.compositingOperation = .sourceOver
    }
}
