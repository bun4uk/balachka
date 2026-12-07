import AppKit
import Carbon.HIToolbox

/// A key combination for the global hotkey, in Carbon terms (virtual key code + modifier mask).
struct HotKeyCombo: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    static let `default` = HotKeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | shiftKey))

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    init(event: NSEvent) {
        keyCode = UInt32(event.keyCode)
        var mask = 0
        if event.modifierFlags.contains(.command) { mask |= cmdKey }
        if event.modifierFlags.contains(.option) { mask |= optionKey }
        if event.modifierFlags.contains(.control) { mask |= controlKey }
        if event.modifierFlags.contains(.shift) { mask |= shiftKey }
        modifiers = UInt32(mask)
    }

    private var isFunctionKey: Bool {
        Self.functionKeys.contains(Int(keyCode))
    }

    /// macOS refuses global hotkeys that could be ordinary typing: a key alone, or with only ⌥ and/or ⇧.
    var isRegistrable: Bool {
        isFunctionKey || modifiers & UInt32(cmdKey | controlKey) != 0
    }

    /// For menus, e.g. "⌃⇧Space".
    var displayString: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + Self.keyName(keyCode)
    }

    private static let functionKeys: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]

    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "⎋", kVK_Delete: "⌫",
        kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ANSI_KeypadEnter: "⌤",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19",
        kVK_F20: "F20",
    ]

    /// The key's label on a Latin layout, whatever layout is active (a hotkey is a physical key).
    private static func keyName(_ keyCode: UInt32) -> String {
        if let name = namedKeys[Int(keyCode)] { return name }
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return "key \(keyCode)" }
        let layoutData = unsafeBitCast(property, to: CFData.self) as Data
        var deadKeys: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = layoutData.withUnsafeBytes { bytes in
            UCKeyTranslate(
                bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress,
                UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return "key \(keyCode)" }
        return String(utf16CodeUnits: chars, count: length).uppercased()
    }
}

/// A system-wide hotkey that reports both press and release, registered through Carbon so it needs no
/// Accessibility or Input Monitoring permission. The system swallows the key combination while registered.
@MainActor
final class GlobalHotKey {
    struct RegistrationError: Error {
        var status: OSStatus
    }

    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?

    let combo: HotKeyCombo
    private let id: UInt32
    private var reference: EventHotKeyRef?

    private static var registered: [UInt32: GlobalHotKey] = [:]
    private static var nextID: UInt32 = 1
    private static var handlerInstalled = false
    private static let signature: OSType = 0x424C_4348  // 'BLCH'

    init(combo: HotKeyCombo) throws {
        self.combo = combo
        id = Self.nextID
        Self.nextID += 1
        Self.installHandler()

        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode, combo.modifiers, EventHotKeyID(signature: Self.signature, id: id),
            GetEventDispatcherTarget(), 0, &reference)
        guard status == noErr, let reference else {
            throw RegistrationError(status: status)
        }
        self.reference = reference
        Self.registered[id] = self
    }

    func unregister() {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
        Self.registered[id] = nil
    }

    private static func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr, hotKeyID.signature == GlobalHotKey.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let id = hotKeyID.id
            // Carbon delivers hotkey events on the main thread.
            MainActor.assumeIsolated {
                guard let hotKey = GlobalHotKey.registered[id] else { return }
                if pressed { hotKey.onPress?() } else { hotKey.onRelease?() }
            }
            return noErr
        }, events.count, &events, nil, nil)
    }
}
