import AppKit
import Testing
@testable import Parrot

struct PhraseTargetTests {
    @Test func permitsEmptyWritableFieldsWithOrWithoutSelectionMetadata() {
        #expect(classify(role: "AXTextField", count: 0, range: nil, selectedWritable: false, valueWritable: true) == .success(.init(length: 0, location: nil)))
        #expect(classify(role: "AXTextArea", count: 0, range: CFRange(location: 0, length: 0), selectedWritable: true, valueWritable: false) == .success(.init(length: 0, location: 0)))
    }

    @Test func permitsOnlyWritableCollapsedCaretInNonemptyFields() {
        #expect(classify(role: "AXTextArea", count: 42, range: CFRange(location: 18, length: 0), selectedWritable: true, valueWritable: true) == .success(.init(length: 42, location: 18)))
        #expect(classify(role: "AXTextArea", count: 42, range: nil, selectedWritable: true, valueWritable: true) == .failure(.selection))
        #expect(classify(role: "AXTextArea", count: 42, range: CFRange(location: 18, length: 1), selectedWritable: true, valueWritable: true) == .failure(.selection))
        #expect(classify(role: "AXTextArea", count: 42, range: CFRange(location: 18, length: 0), selectedWritable: false, valueWritable: true) == .success(.init(length: 42, location: 18)))
        #expect(classify(role: "AXTextArea", count: 42, range: CFRange(location: 18, length: 0), selectedWritable: false, valueWritable: false) == .failure(.readOnly))
        #expect(classify(role: "AXTextArea", count: 42, range: CFRange(location: 43, length: 0), selectedWritable: true, valueWritable: true) == .failure(.selection))
    }

    @Test func rejectsUnsafeOrUnclassifiedTargets() {
        #expect(classify(role: "AXButton", count: 0, range: nil, selectedWritable: false, valueWritable: true) == .failure(.notField))
        #expect(PhraseTargetFilter.classify(role: "AXTextField", enabled: false, secure: false, characterCount: 0, selectedRange: nil, selectedTextWritable: false, valueWritable: true) == .failure(.readOnly))
        #expect(PhraseTargetFilter.classify(role: "AXTextField", enabled: true, secure: true, characterCount: 0, selectedRange: nil, selectedTextWritable: false, valueWritable: true) == .failure(.secure))
        #expect(classify(role: "AXTextField", count: nil, range: nil, selectedWritable: false, valueWritable: true) == .failure(.readOnly))
        #expect(classify(role: "AXTextField", count: -1, range: nil, selectedWritable: true, valueWritable: true) == .failure(.readOnly))
        #expect(classify(role: "AXTextField", count: 0, range: CFRange(location: 1, length: 0), selectedWritable: true, valueWritable: true) == .failure(.selection))
        #expect(classify(role: "AXTextField", count: 0, range: CFRange(location: 0, length: 0), selectedWritable: false, valueWritable: true) == .success(.init(length: 0, location: 0)))
    }

    @Test func codexCaretWithOneReportedCharacterKeepsTheDraft() {
        let actual = classify(role: "AXTextArea", count: 1, range: CFRange(location: 1, length: 0), selectedWritable: true, valueWritable: true)
        #expect(actual == .success(.init(length: 1, location: 1)))
    }

    @Test func editorsCanReportAnExtraNewlineWithoutKeepingItAfterTyping() {
        let blank = PhraseTargetFilter.Plan(length: 1, location: 0)
        #expect(blank.confirms(inserted: 4, count: 5, caret: 4))
        #expect(blank.confirms(inserted: 4, count: 4, caret: 4))
        #expect(!blank.confirms(inserted: 4, count: 1, caret: 0))
        #expect(!blank.confirms(inserted: 4, count: 3, caret: 2))
        let draft = PhraseTargetFilter.Plan(length: 42, location: 18)
        #expect(!draft.confirms(inserted: 4, count: 42, caret: 18))
        #expect(!draft.confirms(inserted: 4, count: 45, caret: 21))
        #expect(draft.confirms(inserted: 4, count: 46, caret: nil))
    }

    @Test func onlyUnmodifiedSecondClickCountsAndRejectsDragsAndHolds() {
        #expect(PhraseDoubleClick.accepts(count: 2, modifiers: []))
        #expect(PhraseDoubleClick.accepts(count: 2, modifiers: [.capsLock]))
        #expect(!PhraseDoubleClick.accepts(count: 1, modifiers: []))
        #expect(!PhraseDoubleClick.accepts(count: 3, modifiers: []))
        #expect(!PhraseDoubleClick.accepts(count: 2, modifiers: [.command]))
        #expect(!PhraseDoubleClick.accepts(count: 2, modifiers: [.option]))
        let click = PhraseDoubleClick(point: .zero, uptime: 1)
        #expect(click.ended(at: CGPoint(x: 1, y: 1), uptime: 1.05))
        #expect(!click.ended(at: CGPoint(x: 12, y: 0), uptime: 1.05))
        #expect(!click.ended(at: .zero, uptime: 1.8))
    }

    private func classify(role: String, count: Int?, range: CFRange?, selectedWritable: Bool, valueWritable: Bool) -> Result<PhraseTargetFilter.Plan, PhraseBlock> {
        PhraseTargetFilter.classify(role: role, enabled: true, secure: false, characterCount: count, selectedRange: range,
                                    selectedTextWritable: selectedWritable, valueWritable: valueWritable)
    }
}
