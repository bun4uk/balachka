import BalachkaCore
import Foundation

/// User preferences, kept in UserDefaults.
@MainActor
final class Settings {
    static let shared = Settings()

    private let defaults = UserDefaults.standard

    private enum Key {
        static let languageMode = "languageMode"
        static let autoLanguage = "autoLanguage"
        static let hotKeyCode = "hotKeyCode"
        static let hotKeyModifiers = "hotKeyModifiers"
        static let microphoneUID = "microphoneUID"
        static let microphoneName = "microphoneName"
        static let interfaceLanguage = "interfaceLanguage"
        static let pastesIntoActiveApp = "pastesIntoActiveApp"
    }

    /// Whether ⌘↩ also pastes the text into the app the user was typing in. Off until asked for: it needs
    /// the Accessibility permission, which dictating alone does not.
    var pastesIntoActiveApp: Bool {
        get { defaults.bool(forKey: Key.pastesIntoActiveApp) }
        set { defaults.set(newValue, forKey: Key.pastesIntoActiveApp) }
    }

    var languageMode: LanguageMode {
        get { defaults.string(forKey: Key.languageMode).flatMap(LanguageMode.init(rawValue:)) ?? .uk }
        set { defaults.set(newValue.rawValue, forKey: Key.languageMode) }
    }

    /// The language the last automatic dictation ended in: the best guess for where the next one starts.
    var autoLanguage: Language {
        get { defaults.string(forKey: Key.autoLanguage).flatMap(Language.init(rawValue:)) ?? .uk }
        set { defaults.set(newValue.rawValue, forKey: Key.autoLanguage) }
    }

    var hotKey: HotKeyCombo {
        get {
            guard defaults.object(forKey: Key.hotKeyCode) != nil else { return .default }
            return HotKeyCombo(
                keyCode: UInt32(defaults.integer(forKey: Key.hotKeyCode)),
                modifiers: UInt32(defaults.integer(forKey: Key.hotKeyModifiers)))
        }
        set {
            defaults.set(Int(newValue.keyCode), forKey: Key.hotKeyCode)
            defaults.set(Int(newValue.modifiers), forKey: Key.hotKeyModifiers)
        }
    }

    /// The microphone to dictate into, as a device UID; nil follows the system's default input.
    /// The name is kept alongside so the menu can still say which device it was while it is unplugged.
    var microphone: (uid: String, name: String)? {
        get {
            guard let uid = defaults.string(forKey: Key.microphoneUID) else { return nil }
            return (uid, defaults.string(forKey: Key.microphoneName) ?? uid)
        }
        set {
            defaults.set(newValue?.uid, forKey: Key.microphoneUID)
            defaults.set(newValue?.name, forKey: Key.microphoneName)
        }
    }

    var interfaceLanguage: InterfaceLanguage {
        get {
            defaults.string(forKey: Key.interfaceLanguage).flatMap(InterfaceLanguage.init(rawValue:))
                ?? .systemPreferred
        }
        set { defaults.set(newValue.rawValue, forKey: Key.interfaceLanguage) }
    }
}
