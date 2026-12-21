import AppKit
import Testing
@testable import Parrot

@MainActor struct PhraseStatusTests {
    @Test func aTapHasFeedbackEvenWhenItCannotInsert() {
        for reason in [PhraseBlock.permission, .secure, .notField, .selection, .readOnly, .changed, .timeout, .unchanged, .writeFailed] {
            let state = PhraseStatus.blocked(reason)
            #expect(!state.title.isEmpty)
            #expect(!state.note(for: .default).isEmpty)
            #expect(state.title != PhraseStatus.pasted.title)
            #expect(state.title != PhraseStatus.listening(.quiet).title)
        }
    }

    @Test func listeningInstructionsShowTheActualTimeToPaste() {
        for activity in [PhraseActivity.quiet, .ready] {
            let status = PhraseStatus.listening(activity)
            #expect(status.note(for: .one).contains("15 seconds"))
            #expect(status.note(for: .default).contains("15 seconds"))
            #expect(status.note(for: .eight).contains("15 seconds"))
            #expect(status.note(for: .fifteen).contains("15 seconds"))
        }
    }

    @Test func menuBarUsesDifferentAccessibleStatesAndKeepsTheNormalIcon() {
        let states: [PhraseStatus] = [.listening(.quiet), .listening(.speaking), .listening(.ready),
                                      .transcribing, .pasted, .noSpeech, .noWords, .failed, .blocked(.selection)]
        let icons = states.map { MenuBarIcon.image(for: .idle, phrase: $0) }
        #expect(icons.allSatisfy { !$0.isTemplate })
        #expect(Set(icons.compactMap(\.accessibilityDescription)).count == states.count)
        #expect(MenuBarIcon.image(for: .idle).isTemplate)
        #expect(MenuBarIcon.image(for: .idle, onCall: true, phrase: .pasted).accessibilityDescription != icons[4].accessibilityDescription)
    }
}
