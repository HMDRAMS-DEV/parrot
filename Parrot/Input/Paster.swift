import AppKit
import ApplicationServices
import AVFoundation

/// Puts text into whatever field has focus, then restores the prior clipboard after the target has
/// had time to read it.
@MainActor
final class Paster {
    private static let shared = Paster(board: .general)
    private let board: NSPasteboard
    private var pending: (changeCount: Int, items: [NSPasteboardItem])?
    private var restore: Task<Void, Never>?

    init(board: NSPasteboard) {
        self.board = board
    }

    /// Returns false when it could only copy, because Parrot lacks Accessibility access.
    static func paste(_ text: String) -> Bool {
        shared.paste(text, accessibility: Permissions.accessibility, sendPaste: pressCommandV)
    }

    func paste(_ text: String, accessibility: Bool, sendPaste: () -> Void) -> Bool {
        restore?.cancel()
        // A second dictation can arrive before the first restoration. Keep the original
        // clipboard unless someone else copied something in between.
        let saved: [NSPasteboardItem]
        if !accessibility {
            saved = []
        } else if let pending, pending.changeCount == board.changeCount {
            saved = pending.items
        } else {
            saved = Self.snapshot(board)
        }
        pending = nil
        board.clearContents()
        board.setString(text, forType: .string)
        // Clipboard managers skip items marked transient, so dictation doesn't flood their history.
        board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        guard accessibility else { return false }
        pending = (board.changeCount, saved)
        sendPaste()

        // Give the target time to read the board without blocking the next Option tap.
        restore = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.restoreIfUnchanged()
        }
        return true
    }

    func restoreIfUnchanged() {
        defer { pending = nil }
        guard let pending, board.changeCount == pending.changeCount, !pending.items.isEmpty else { return }
        board.clearContents()
        board.writeObjects(pending.items)
    }

    private static func pressCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let v: CGKeyCode = 9
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }

    private static func snapshot(_ board: NSPasteboard) -> [NSPasteboardItem] {
        (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }
}

@MainActor
enum Permissions {
    static var accessibility: Bool { AXIsProcessTrusted() }

    static var microphone: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    /// Shows the system prompt that sends people to Privacy & Security, once per launch at most.
    static func promptForAccessibility() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    static func openMicrophoneSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    static func requestMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }
}
