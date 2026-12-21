import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum PhraseBlock: Error, Equatable, Sendable {
    case permission, secure, notField, selection, readOnly, changed, timeout, unchanged, writeFailed
}

@MainActor
struct PhraseTarget {
    private static let axTimeout: Float = 0.25
    private static let insertionTimeout: TimeInterval = 8

    let uptime: TimeInterval
    private let pid: pid_t
    private let app: AXUIElement
    private let element: AXUIElement
    private let isCurrent: () -> Bool
    private let plan: PhraseTargetFilter.Plan

    static func at(_ click: PhraseDoubleClick, pid: pid_t,
                   isCurrent: @escaping () -> Bool) -> Result<PhraseTarget, PhraseBlock> {
        guard AXIsProcessTrusted() else { return .failure(.permission) }
        guard isCurrent() else { return .failure(.changed) }
        guard !IsSecureEventInputEnabled() else { return .failure(.secure) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(click.point.x), Float(click.point.y), &hit) == .success,
              let hit, let focused: AXUIElement = attribute(app, kAXFocusedUIElementAttribute as CFString) else {
            return .failure(.notField)
        }
        AXUIElementSetMessagingTimeout(focused, axTimeout)
        guard let role: String = attribute(focused, kAXRoleAttribute as CFString),
              role == kAXTextFieldRole || role == kAXTextAreaRole else { return .failure(.notField) }
        let relation = hitRelation(hit: hit, focused: focused)
        guard relation == .same || relation == .hitIsAncestor else { return .failure(.notField) }
        if relation == .hitIsAncestor && !clickIsWithinFocused(click.point, element: focused) { return .failure(.notField) }
        return makePlan(element: focused).map { plan in
            PhraseTarget(uptime: click.uptime, pid: pid, app: app, element: focused, isCurrent: isCurrent, plan: plan)
        }
    }

    func insert(_ phrase: String) async -> Result<Void, PhraseBlock> {
        let text = PhraseTextInput.prepare(phrase)
        guard !text.isEmpty else { return .failure(.writeFailed) }
        guard uptime.isFinite, (0...Self.insertionTimeout).contains(ProcessInfo.processInfo.systemUptime - uptime) else {
            return .failure(.timeout)
        }
        guard !Task.isCancelled, isCurrent(), AXIsProcessTrusted(), !IsSecureEventInputEnabled(), focusedElementIsCurrent() else {
            return .failure(.changed)
        }
        guard case .success(let freshPlan) = makePlan(element: element), freshPlan == plan else {
            return .failure(.changed)
        }
        // Editors can advertise AXSelectedText as writable and acknowledge a write
        // without inserting anything. Send ordinary text to the verified process once.
        // Check only local cancellation state per chunk so slow AX IPC or DOM re-renders
        // mid-paste cannot abort the second half of the message.
        guard await PhraseTextInput.post(text, to: pid, stillCurrent: {
            self.canContinuePosting
        }) else {
            if ProcessInfo.processInfo.systemUptime - uptime > Self.insertionTimeout { return .failure(.timeout) }
            return .failure(canContinuePosting ? .writeFailed : .changed)
        }

        // Web and native editors can refresh Accessibility asynchronously.
        for delay in [0, 15, 30, 60, 100, 150] {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard canContinuePosting else { return .failure(.changed) }
            if verified(text: text) {
                return .success(())
            }
        }
        if let afterCount: Int = attribute(element, kAXNumberOfCharactersAttribute as CFString),
           afterCount == plan.length, selectedRange(element)?.location == plan.location {
            return .failure(.unchanged)
        }
        return .failure(.writeFailed)
    }

    private var canContinuePosting: Bool {
        !Task.isCancelled && isCurrent() && !IsSecureEventInputEnabled()
    }

    private func verified(text: String) -> Bool {
        if let count: Int = attribute(element, kAXNumberOfCharactersAttribute as CFString) {
            let caret = plan.length == 1 && plan.location == 0 ? selectedRange(element)?.location : nil
            return plan.confirms(inserted: text.utf16.count, count: count, caret: caret)
        }
        guard plan.length == 0 else { return false }
        let value: String? = attribute(element, kAXValueAttribute as CFString)
        return value == text
    }

    private func focusedElementIsCurrent() -> Bool {
        guard let focused: AXUIElement = attribute(app, kAXFocusedUIElementAttribute as CFString) else { return false }
        return CFEqual(focused, element)
    }
}

enum PhraseTargetFilter {
    struct Plan: Equatable {
        let length: Int
        let location: CFIndex?

        func confirms(inserted: Int, count: Int, caret: Int?) -> Bool {
            guard inserted > 0 else { return false }
            if count >= length && count - length >= inserted { return true }
            // Some editors count an implicit newline in a blank paragraph.
            // Accept its removal only with independent evidence of caret movement.
            return length == 1 && location == 0 && count == inserted && caret == inserted
        }
    }

    static func classify(role: String?, enabled: Bool, secure: Bool, characterCount: Int?,
                         selectedRange: CFRange?, selectedTextWritable: Bool,
                         valueWritable: Bool) -> Result<Plan, PhraseBlock> {
        guard role == kAXTextFieldRole || role == kAXTextAreaRole else { return .failure(.notField) }
        guard !secure else { return .failure(.secure) }
        guard enabled, let length = characterCount, length >= 0 else { return .failure(.readOnly) }
        if let range = selectedRange {
            guard range.length == 0, (0...length).contains(range.location) else { return .failure(.selection) }
        } else if length != 0 {
            return .failure(.selection)
        }
        // Either setter signals editability. Neither is used to replace the draft.
        guard selectedTextWritable || valueWritable else { return .failure(.readOnly) }
        return .success(Plan(length: length, location: selectedRange?.location))
    }
}

private func makePlan(element: AXUIElement) -> Result<PhraseTargetFilter.Plan, PhraseBlock> {
    guard let role: String = attribute(element, kAXRoleAttribute as CFString) else { return .failure(.notField) }
    guard role == kAXTextFieldRole || role == kAXTextAreaRole else { return .failure(.notField) }
    let subrole: String? = attribute(element, kAXSubroleAttribute as CFString)
    let protected: Bool = attribute(element, "AXProtectedContent" as CFString) ?? false
    if protected { return .failure(.secure) }
    guard subrole != kAXSecureTextFieldSubrole else { return .failure(.secure) }
    let enabled: Bool = attribute(element, kAXEnabledAttribute as CFString) ?? false
    guard enabled else { return .failure(.readOnly) }
    // Use only offsets for drafts. If the editor doesn't expose a count,
    // an explicit empty value is the only safe fallback.
    var count: Int? = attribute(element, kAXNumberOfCharactersAttribute as CFString)
    if count == nil {
        guard let value: String = attribute(element, kAXValueAttribute as CFString), value.isEmpty else {
            return .failure(.readOnly)
        }
        count = 0
    }
    let selectedWritable = isSettable(element, kAXSelectedTextAttribute as CFString)
    return PhraseTargetFilter.classify(role: role, enabled: enabled, secure: protected || subrole == kAXSecureTextFieldSubrole,
                                       characterCount: count, selectedRange: selectedRange(element),
                                       selectedTextWritable: selectedWritable,
                                       valueWritable: !selectedWritable && isSettable(element, kAXValueAttribute as CFString))
}

private func selectedRange(_ element: AXUIElement) -> CFRange? {
    guard let value: AXValue = attribute(element, kAXSelectedTextRangeAttribute as CFString) else { return nil }
    guard AXValueGetType(value) == .cfRange else { return CFRange(location: -1, length: -1) }
    var range = CFRange()
    guard AXValueGetValue(value, .cfRange, &range) else { return CFRange(location: -1, length: -1) }
    return range
}

private func isSettable(_ element: AXUIElement, _ name: CFString) -> Bool {
    var writable = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(element, name, &writable) == .success && writable.boolValue
}

private enum HitRelation: Equatable { case same, hitIsAncestor, unrelated }
private func hitRelation(hit: AXUIElement, focused: AXUIElement) -> HitRelation {
    if CFEqual(hit, focused) { return .same }
    var current = hit
    for _ in 0..<16 {
        AXUIElementSetMessagingTimeout(current, 0.1)
        guard let parent: AXUIElement = attribute(current, kAXParentAttribute as CFString) else { break }
        if CFEqual(parent, focused) { return .same }
        current = parent
    }
    current = focused
    for _ in 0..<16 {
        AXUIElementSetMessagingTimeout(current, 0.1)
        guard let parent: AXUIElement = attribute(current, kAXParentAttribute as CFString) else { break }
        if CFEqual(parent, hit) { return .hitIsAncestor }
        current = parent
    }
    return .unrelated
}

private func clickIsWithinFocused(_ point: CGPoint, element: AXUIElement) -> Bool {
    guard let position: AXValue = attribute(element, kAXPositionAttribute as CFString),
          let size: AXValue = attribute(element, kAXSizeAttribute as CFString) else { return false }
    var origin = CGPoint.zero
    var bounds = CGSize.zero
    guard AXValueGetType(position) == .cgPoint, AXValueGetValue(position, .cgPoint, &origin),
          AXValueGetType(size) == .cgSize, AXValueGetValue(size, .cgSize, &bounds) else { return false }
    return CGRect(origin: origin, size: bounds).contains(point)
}

private func attribute<T>(_ element: AXUIElement, _ name: CFString) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
    return value as? T
}
