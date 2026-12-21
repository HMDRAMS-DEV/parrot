import AppKit

/// A visible result for each phase of a gesture. Never holds speech or field contents.
enum PhraseStatus: Equatable {
    case listening(PhraseActivity)
    case transcribing, pasted, noSpeech, noWords, failed
    case blocked(PhraseBlock)

    var title: String {
        switch self {
        case .listening(.quiet): "Waiting for speech"
        case .listening(.speaking): "Hearing speech"
        case .listening(.ready): "Ready to paste"
        case .transcribing: "Transcribing…"
        case .pasted: "Pasted"
        case .noSpeech: "No recent speech"
        case .noWords: "No words recognized"
        case .failed: "Transcription failed"
        case .blocked(.permission): "Allow Accessibility"
        case .blocked(.secure): "Protected field"
        case .blocked(.notField): "No text field found"
        case .blocked(.selection): "Text selected"
        case .blocked(.readOnly): "Can’t edit this field"
        case .blocked(.changed): "Field changed"
        case .blocked(.timeout): "Paste timed out"
        case .blocked(.unchanged): "Field unchanged"
        case .blocked(.writeFailed): "Paste unconfirmed"
        }
    }

    func note(for pause: PhrasePause) -> String {
        switch self {
        case .listening(.quiet):
            "Speak, then tap ⌥ or double-click in a text field within \(pause.expirySeconds) seconds."
        case .listening(.speaking):
            "Tap ⌥ or double-click in a text field to paste what you’ve said so far."
        case .listening(.ready):
            "Tap ⌥ or double-click in a text field now. Your phrase clears after \(pause.expirySeconds) seconds of silence."
        case .transcribing:
            "Keep the cursor in the same field while Parrot transcribes on this Mac."
        case .pasted:
            "Your words were inserted at the cursor. Nothing went into History."
        case .noSpeech:
            "Check the microphone above. Double-click while the parrot is green."
        case .noWords, .failed:
            "Check your microphone, speak again and double-click when the parrot turns green."
        case .blocked(.permission):
            "Allow Parrot in System Settings under Privacy & Security › Accessibility."
        case .blocked(.secure):
            "Parrot skips passwords and other protected fields."
        case .blocked(.notField):
            "Double-click where you would type, inside the text field."
        case .blocked(.selection):
            "Parrot won’t replace a selection. Double-click in a blank part of the field."
        case .blocked(.readOnly):
            "Try an empty text field that allows typing."
        case .blocked(.changed):
            "The cursor or field changed. Keep it in place until Parrot finishes."
        case .blocked(.timeout):
            "Parrot took too long to insert safely. Try a shorter phrase."
        case .blocked(.unchanged):
            "Parrot heard you, but this field didn’t take the text. Try the Option key to dictate here."
        case .blocked(.writeFailed):
            "Check the field before trying again. Parrot couldn’t verify the paste."
        }
    }

    var color: NSColor {
        switch self {
        case .listening(.quiet): .systemBlue
        case .listening(.speaking), .listening(.ready), .pasted: .systemGreen
        case .transcribing: .systemPurple
        case .noSpeech, .noWords, .failed, .blocked: .systemOrange
        }
    }

    var symbol: String {
        switch self {
        case .listening(.quiet): "mic"
        case .listening(.speaking): "waveform"
        case .listening(.ready): "arrow.down.to.line"
        case .transcribing: "ellipsis.circle"
        case .pasted: "checkmark.circle.fill"
        case .noSpeech, .noWords, .failed, .blocked: "exclamationmark.triangle.fill"
        }
    }
}
