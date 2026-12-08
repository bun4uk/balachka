import BalachkaCore
import Foundation

/// The languages the interface comes in.
enum InterfaceLanguage: String, CaseIterable {
    case uk, en

    /// The language's own name, the same whatever the interface is set to.
    var nativeName: String {
        switch self {
        case .uk: "Українська"
        case .en: "English"
        }
    }

    /// The choice before the user makes one: Ukrainian for anyone who lists it among their languages
    /// (people who dictate in Ukrainian often keep the system itself in English), English otherwise.
    static var systemPreferred: InterfaceLanguage {
        Locale.preferredLanguages.contains { $0.lowercased().hasPrefix("uk") } ? .uk : .en
    }
}

/// Every piece of text the interface shows, in the language chosen in the menu.
///
/// Two languages and a few dozen strings: a table in code keeps both wordings side by side and lets the
/// language change while the app runs, which string catalogs in the bundle would not.
@MainActor
enum Strings {
    static var language = Settings.shared.interfaceLanguage

    private static func pick(_ uk: String, _ en: String) -> String {
        language == .uk ? uk : en
    }

    // MARK: Popup

    static var listening: String { pick("Слухаю…", "Listening…") }
    static var hintRecording: String {
        pick("Відпустіть клавіші, щоб завершити · Esc — скасувати", "Release the keys to finish · Esc to cancel")
    }
    static var hintFinalizing: String { pick("Завершую…", "Finishing…") }
    static var hintEditing: String { pick("⌘↩ — копіювати · Esc — закрити", "⌘↩ to copy · Esc to close") }
    /// The editing hint when ⌘↩ will paste into `app`.
    static func hintEditingPaste(_ app: String) -> String {
        // A long name must not push the rest of the line out of sight.
        let name = app.count > 24 ? String(app.prefix(23)) + "…" : app
        return pick("⌘↩ — вставити в \(name) · Esc — закрити", "⌘↩ to paste into \(name) · Esc to close")
    }
    static var hintMessage: String { pick("Esc — закрити", "Esc to close") }
    static var copy: String { pick("Копіювати", "Copy") }
    static var copyToolTip: String { pick("Копіювати й закрити (⌘↩)", "Copy and close (⌘↩)") }
    /// The Copy button's tooltip while ⌘↩ pastes: the button does not.
    static var copyOnlyToolTip: String { pick("Лише копіювати й закрити", "Copy only and close") }
    static var close: String { pick("Закрити", "Close") }
    static var closeToolTip: String { pick("Закрити (Esc)", "Close (Esc)") }

    // MARK: Dictation language

    static func shortTitle(_ mode: LanguageMode) -> String {
        switch mode {
        case .uk: "UK"
        case .en: "EN"
        case .auto: pick("Авто", "Auto")
        }
    }

    static func menuTitle(_ mode: LanguageMode) -> String {
        switch mode {
        case .uk: pick("Українська", "Ukrainian")
        case .en: pick("Англійська", "English")
        case .auto: pick("Авто (українська + англійська)", "Auto (Ukrainian + English)")
        }
    }

    // MARK: Menu

    static func holdToDictate(_ hotKey: String) -> String {
        pick("Утримуйте \(hotKey), щоб диктувати", "Hold \(hotKey) to dictate")
    }
    static func hotKeyUnavailable(_ hotKey: String) -> String {
        pick("Hotkey \(hotKey) недоступний — змініть його", "Hotkey \(hotKey) is unavailable — change it")
    }
    static func modelNotLoaded(_ reason: String) -> String {
        pick("Модель не завантажено: \(reason)", "The model did not load: \(reason)")
    }
    static var dictationLanguage: String { pick("Мова диктування", "Dictation language") }
    static var microphone: String { pick("Мікрофон", "Microphone") }
    static func systemMicrophone(_ name: String?) -> String {
        let title = pick("Системний", "System default")
        return name.map { "\(title) (\($0))" } ?? title
    }
    static func unavailableMicrophone(_ name: String) -> String {
        pick("\(name) — не підключено", "\(name) — not connected")
    }
    static var interfaceLanguage: String { pick("Мова інтерфейсу", "Interface language") }
    static var changeHotKey: String { pick("Змінити hotkey…", "Change hotkey…") }
    static var pasteIntoActiveApp: String { pick("Вставляти в активний застосунок", "Paste into the active app") }
    static var allowPasting: String {
        pick("Дозволити вставку в Системних параметрах…", "Allow pasting in System Settings…")
    }
    static var launchAtLogin: String { pick("Запускати при вході в систему", "Launch at login") }
    static var quit: String { pick("Вийти з Balachka", "Quit Balachka") }
    static var launchAtLoginFailed: String {
        pick("Не вдалося змінити автозапуск", "Could not change launch at login")
    }

    // MARK: Hotkey recorder

    static var hotKeyWindowTitle: String { pick("Hotkey для диктування", "Dictation hotkey") }
    static var hotKeyPrompt: String {
        pick(
            "Натисніть нову комбінацію клавіш.\nВона має містити ⌃ або ⌘ (або бути клавішею F1–F20).",
            "Press the new key combination.\nIt must include ⌃ or ⌘ (or be one of the keys F1–F20).")
    }
    static func currentHotKey(_ hotKey: String) -> String { pick("Зараз: \(hotKey)", "Now: \(hotKey)") }
    static func hotKeyNotSuitable(_ hotKey: String) -> String {
        pick("\(hotKey) не підходить.", "\(hotKey) cannot be used.")
    }
    static func hotKeyRejected(_ hotKey: String) -> String {
        pick("Комбінацію \(hotKey) не вдалося зареєструвати", "Could not register \(hotKey)")
    }
    static func hotKeyRejectedDetail(kept hotKey: String) -> String {
        pick(
            "Імовірно, її вже використовує система або інша програма. Залишено \(hotKey).",
            "The system or another app is probably using it already. Keeping \(hotKey).")
    }

    // MARK: Messages in the popup

    static func modelLoadFailed(_ reason: String) -> String {
        pick("Не вдалося завантажити модель розпізнавання.\n\(reason)", "Could not load the speech model.\n\(reason)")
    }
    static var microphoneDenied: String {
        pick(
            "Balachka не має доступу до мікрофона. Дозвольте його в Системних параметрах → Приватність і безпека → Мікрофон.",
            "Balachka has no access to the microphone. Allow it in System Settings → Privacy & Security → Microphone.")
    }
    static var openSettings: String { pick("Відкрити параметри", "Open Settings") }
    static func recordingFailed(_ reason: String) -> String {
        pick("Не вдалося почати запис.\n\(reason)", "Could not start recording.\n\(reason)")
    }
}
