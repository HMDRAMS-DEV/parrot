import AppKit
import Testing
@testable import Parrot

@MainActor
struct PasterTests {
    @Test func pasteReturnsAfterCommandVAndRestoresOriginalLater() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let paster = Paster(board: board)
        var sentPaste = false

        let pasted = paster.paste("dictation", accessibility: true, sendPaste: { sentPaste = true })

        #expect(pasted)
        #expect(sentPaste)
        #expect(board.string(forType: .string) == "dictation")
        paster.restoreIfUnchanged()
        #expect(board.string(forType: .string) == "original")
    }

    @Test func externalCopySurvivesPendingRestore() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let paster = Paster(board: board)
        _ = paster.paste("dictation", accessibility: true) {
            board.clearContents()
            board.setString("external copy", forType: .string)
        }

        paster.restoreIfUnchanged()

        #expect(board.string(forType: .string) == "external copy")
    }

    @Test func permissionDeniedCopySurvivesPendingRestore() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let paster = Paster(board: board)
        _ = paster.paste("first", accessibility: true, sendPaste: {})
        #expect(!paster.paste("copied", accessibility: false, sendPaste: {}))

        paster.restoreIfUnchanged()

        #expect(board.string(forType: .string) == "copied")
    }

    @Test func overlappingPastesRestoreTheClipboardThatPrecededBoth() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let paster = Paster(board: board)
        _ = paster.paste("first", accessibility: true, sendPaste: {})
        _ = paster.paste("second", accessibility: true, sendPaste: {})

        paster.restoreIfUnchanged()

        #expect(board.string(forType: .string) == "original")
    }

    @Test func initiallyEmptyClipboardRemainsDictation() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let paster = Paster(board: board)
        _ = paster.paste("dictation", accessibility: true, sendPaste: {})

        paster.restoreIfUnchanged()

        #expect(board.string(forType: .string) == "dictation")
    }
}
