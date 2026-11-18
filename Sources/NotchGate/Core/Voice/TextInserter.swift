import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Types a dictation into whatever has keyboard focus, in any app: the text goes on
/// the clipboard, NotchGate presses ⌘V, and the clipboard gets its old contents back.
@MainActor
enum TextInserter {
    enum Outcome: Equatable {
        case pasted
        /// Left on the clipboard instead of typed, and why.
        case copied(CopyReason)
    }

    enum CopyReason: Equatable {
        /// A password field is focused: dictation is never typed into one.
        case secureInput
        /// Without Accessibility, macOS drops the ⌘V NotchGate would press.
        case accessibilityOff
    }

    enum Plan: Equatable {
        /// Press ⌘V. Put the old clipboard back afterwards only when the text surely landed.
        case paste(restoreClipboard: Bool)
        case copy(CopyReason)
    }

    /// How long the target app gets to read the clipboard before it's restored.
    static let restoreDelay: Duration = .milliseconds(600)
    /// Marks the ⌘V NotchGate presses ("NGVP"), so its own key monitor can tell it from the user's keys.
    private static let pasteMark: Int64 = 0x4E47_5650
    private static let clipboard = ClipboardLoan(pasteboard: .general, restoreDelay: restoreDelay)

    /// Returns once the app the last dictation was pasted into has had its `restoreDelay`
    /// with the clipboard, so the next one can go on it: straight away, unless the two
    /// are that close together.
    static func waitForLastPaste() async {
        await clipboard.waitUntilRead()
    }

    /// Returns as soon as ⌘V is pressed, so the next dictation can start; the clipboard
    /// gets its old contents back `restoreDelay` later.
    static func insert(_ text: String) -> Outcome {
        let focus = AXIsProcessTrusted() ? FocusedElement.current() : .other
        let plan = plan(trusted: AXIsProcessTrusted(), focus: focus, secureInput: IsSecureEventInputEnabled())
        Log.voice.notice("Inserting: \(String(describing: plan), privacy: .public), focus \(String(describing: focus), privacy: .public)")

        switch plan {
        case .copy(let reason):
            clipboard.put(text, restoring: false)
            return .copied(reason)
        case .paste(let restoreClipboard):
            clipboard.put(text, restoring: restoreClipboard)
            pressPaste()
            return .pasted
        }
    }

    /// Types straight into whatever has focus whenever macOS allows it, even when the app
    /// doesn't show its text field to Accessibility (Cursor, VS Code and other Electron
    /// apps often don't). Only a password field gets the clipboard instead.
    static func plan(trusted: Bool, focus: FocusedElement, secureInput: Bool) -> Plan {
        guard trusted else { return .copy(.accessibilityOff) }
        if focus == .secure { return .copy(.secureInput) }
        // Secure keyboard entry is on and the focused field can't be seen: assume a password.
        if secureInput, focus != .text { return .copy(.secureInput) }
        // Where the field couldn't be confirmed, the words also stay on the clipboard in
        // case the paste didn't land.
        return .paste(restoreClipboard: focus == .text)
    }

    // MARK: ⌘V

    private static func pressPaste() {
        for isDown in [true, false] {
            pasteKey(isDown: isDown)?.post(tap: .cghidEventTap)
        }
    }

    /// One half of the ⌘V NotchGate presses, carrying its mark.
    static func pasteKey(isDown: Bool) -> CGEvent? {
        let source = CGEventSource(stateID: .hidSystemState)
        let key = CGKeyCode(KeyboardLayout.keyCode(producing: "v") ?? UInt16(kVK_ANSI_V))
        let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown)
        event?.flags = .maskCommand
        event?.setIntegerValueField(.eventSourceUserData, value: pasteMark)
        return event
    }

    /// Whether a key event is NotchGate's own ⌘V rather than a key the user pressed. Key
    /// monitors see it like any other key (the mark survives the trip through macOS).
    static func isOwnPaste(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == pasteMark
    }
}

/// The clipboard, lent to a dictation for a moment: the text goes on it, the target app
/// reads it, and what the user had there comes back.
///
/// Dictations can follow each other faster than that. What the user had is then kept from
/// the first one until it's back, so a second paste never saves the first one's text as
/// "the user's clipboard".
@MainActor
final class ClipboardLoan {
    /// Tells clipboard managers to skip NotchGate's short-lived entry.
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let pasteboard: NSPasteboard
    private let restoreDelay: Duration
    /// What the user had on the clipboard, still to be put back, and the change count of
    /// the dictation that took its place.
    private var owed: (items: [NSPasteboardItem], ours: Int)?
    private var restoreTask: Task<Void, Never>?
    /// When the last text went on: whoever it was pasted into gets `restoreDelay` to read it.
    private var lastPut: ContinuousClock.Instant?

    init(pasteboard: NSPasteboard, restoreDelay: Duration) {
        self.pasteboard = pasteboard
        self.restoreDelay = restoreDelay
    }

    /// Puts `text` on the clipboard. With `restoring`, what was there before comes back
    /// once the target app has had `restoreDelay` to read it.
    func put(_ text: String, restoring: Bool) {
        restoreTask?.cancel()
        // The last dictation is still there: what the user had is what was saved then.
        let saved = owed.flatMap { $0.ours == pasteboard.changeCount ? $0.items : nil } ?? snapshot()
        owed = nil

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastPut = .now
        guard restoring else { return }
        pasteboard.setData(Data(), forType: Self.transientType)
        owed = (saved, pasteboard.changeCount)
        restoreTask = Task { [weak self, restoreDelay] in
            try? await Task.sleep(for: restoreDelay)
            guard !Task.isCancelled else { return }
            self?.restore()
        }
    }

    /// Returns once the last text has been on the clipboard for `restoreDelay`, long enough
    /// to have been read: until then the next one would be pasted in its place.
    func waitUntilRead() async {
        guard let lastPut else { return }
        let remaining = restoreDelay - (ContinuousClock.now - lastPut)
        if remaining > .zero { try? await Task.sleep(for: remaining) }
    }

    private func restore() {
        guard let owed else { return }
        self.owed = nil
        // Never undo something copied in the meantime.
        guard pasteboard.changeCount == owed.ours else { return }
        pasteboard.clearContents()
        if !owed.items.isEmpty { pasteboard.writeObjects(owed.items) }
    }

    private func snapshot() -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }
}

/// What has keyboard focus right now, according to Accessibility.
enum FocusedElement: Equatable {
    /// A text field, text view, search field or editable web content.
    case text
    /// A password field.
    case secure
    /// Something else, or an app that doesn't say (many Electron apps).
    case other
    /// Nothing has focus.
    case none

    private static let textRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField",
    ]

    static func current() -> FocusedElement {
        let system = AXUIElementCreateSystemWide()
        // An app that's hung shouldn't hold up the paste.
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focused: CFTypeRef?
        switch AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) {
        case .success: break
        case .noValue: return .none
        default: return .other
        }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .other }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)

        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        if subrole as? String == kAXSecureTextFieldSubrole { return .secure }

        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        if let role = role as? String, textRoles.contains(role) { return .text }

        // Editable web content and custom text views expose a selection range.
        var range: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success {
            return .text
        }
        return .other
    }
}

/// Finds the key that types a character in the user's keyboard layout, so ⌘V is
/// pressed correctly on Dvorak, AZERTY and friends.
enum KeyboardLayout {
    static func keyCode(producing character: Character) -> UInt16? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let layoutData = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        let target = String(character)

        return layoutData.withUnsafeBytes { raw -> UInt16? in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for code in UInt16(0)..<128 {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars
                )
                if status == noErr, length > 0, String(utf16CodeUnits: chars, count: length) == target {
                    return code
                }
            }
            return nil
        }
    }
}
