import AppKit
import BalachkaCore
import ServiceManagement

/// The menu bar item: the app's only permanent presence on screen.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    var onLanguageChange: ((LanguageMode) -> Void)?
    /// A device to dictate into, or nil to follow the system's default input.
    var onMicrophoneChange: ((AudioInputDevice?) -> Void)?
    var onInterfaceLanguageChange: ((InterfaceLanguage) -> Void)?
    var onChangeHotKey: (() -> Void)?
    /// The switch for pasting into the active app was clicked; the argument is its new position.
    var onPasteChange: ((Bool) -> Void)?
    var onAllowPasting: (() -> Void)?

    /// Whether ⌘↩ pastes into the app the user was typing in.
    var pastesIntoActiveApp = false {
        didSet { refreshPasteItems() }
    }

    /// What the first menu line says, e.g. the hotkey to hold or why dictation is unavailable.
    var status = "" {
        didSet { statusLine.title = status }
    }

    var languageMode: LanguageMode = .uk {
        didSet { refreshLanguageItems() }
    }

    /// The chosen microphone; nil follows the system's default input.
    var microphone: (uid: String, name: String)?

    var isRecording = false {
        didSet {
            guard isRecording != oldValue else { return }
            refreshIcon()
        }
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var languageItems: [LanguageMode: NSMenuItem] = [:]
    private let microphoneMenu = NSMenu()
    private let loginItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let pasteItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// The way to the Accessibility list, shown while pasting is switched on but macOS has not agreed to it.
    private let permissionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        microphoneMenu.autoenablesItems = false
        statusLine.isEnabled = false
        loginItem.action = #selector(toggleLoginItem)
        loginItem.target = self
        pasteItem.action = #selector(togglePaste)
        pasteItem.target = self
        permissionItem.action = #selector(allowPasting)
        permissionItem.target = self
        permissionItem.indentationLevel = 1
        item.menu = menu
        refreshIcon()
        reloadStrings()
    }

    /// Builds the menu in the current interface language.
    func reloadStrings() {
        menu.removeAllItems()
        languageItems.removeAll()

        menu.addItem(statusLine)
        menu.addItem(.separator())

        let languageHeader = NSMenuItem(title: Strings.dictationLanguage, action: nil, keyEquivalent: "")
        languageHeader.isEnabled = false
        menu.addItem(languageHeader)
        for mode in LanguageMode.allCases {
            let entry = NSMenuItem(title: Strings.menuTitle(mode), action: #selector(selectLanguage(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = mode.rawValue
            entry.indentationLevel = 1
            languageItems[mode] = entry
            menu.addItem(entry)
        }
        menu.addItem(.separator())

        let microphoneItem = NSMenuItem(title: Strings.microphone, action: nil, keyEquivalent: "")
        microphoneItem.submenu = microphoneMenu
        menu.addItem(microphoneItem)

        let interfaceItem = NSMenuItem(title: Strings.interfaceLanguage, action: nil, keyEquivalent: "")
        let interfaceMenu = NSMenu()
        for language in InterfaceLanguage.allCases {
            let entry = NSMenuItem(
                title: language.nativeName, action: #selector(selectInterfaceLanguage(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = language.rawValue
            entry.state = language == Strings.language ? .on : .off
            interfaceMenu.addItem(entry)
        }
        interfaceItem.submenu = interfaceMenu
        menu.addItem(interfaceItem)

        let hotKeyItem = NSMenuItem(title: Strings.changeHotKey, action: #selector(changeHotKey), keyEquivalent: "")
        hotKeyItem.target = self
        menu.addItem(hotKeyItem)

        pasteItem.title = Strings.pasteIntoActiveApp
        menu.addItem(pasteItem)
        permissionItem.title = Strings.allowPasting
        menu.addItem(permissionItem)

        loginItem.title = Strings.launchAtLogin
        menu.addItem(loginItem)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: Strings.quit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        refreshLanguageItems()
        refreshMicrophoneItems()
        refreshPasteItems()
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        // The permission is given and taken away in System Settings, behind Balachka's back.
        refreshPasteItems()
        // Microphones come and go; list the ones that are there right now.
        refreshMicrophoneItems()
    }

    /// The menu as indented text, for the self-test.
    func outline() -> [String] {
        func lines(of menu: NSMenu, depth: Int) -> [String] {
            menu.items.flatMap { entry -> [String] in
                if entry.isSeparatorItem || entry.isHidden { return [] }
                let mark = entry.state == .on ? "✓ " : "  "
                let line = String(repeating: "    ", count: depth) + mark + entry.title
                return [line] + (entry.submenu.map { lines(of: $0, depth: depth + 1) } ?? [])
            }
        }
        return lines(of: menu, depth: 0)
    }

    private func refreshIcon() {
        item.button?.image = MenuBarIcon.image(recording: isRecording)
    }

    private func refreshLanguageItems() {
        for (mode, entry) in languageItems {
            entry.state = mode == languageMode ? .on : .off
        }
    }

    private func refreshPasteItems() {
        pasteItem.state = pastesIntoActiveApp ? .on : .off
        permissionItem.isHidden = !pastesIntoActiveApp || Accessibility.isGranted
    }

    private func refreshMicrophoneItems() {
        microphoneMenu.removeAllItems()
        let devices = AudioInputDevices.all()

        let system = NSMenuItem(
            title: Strings.systemMicrophone(AudioInputDevices.systemDefault?.name),
            action: #selector(selectMicrophone(_:)), keyEquivalent: "")
        system.target = self
        system.state = microphone == nil ? .on : .off
        microphoneMenu.addItem(system)
        microphoneMenu.addItem(.separator())

        for device in devices {
            let entry = NSMenuItem(title: device.name, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = device.uid
            entry.state = device.uid == microphone?.uid ? .on : .off
            microphoneMenu.addItem(entry)
        }
        if let microphone, !devices.contains(where: { $0.uid == microphone.uid }) {
            // Still the choice, and used again once it is back; meanwhile the system's default records.
            let missing = NSMenuItem(title: Strings.unavailableMicrophone(microphone.name), action: nil, keyEquivalent: "")
            missing.state = .on
            missing.isEnabled = false
            microphoneMenu.addItem(missing)
        }
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = LanguageMode(rawValue: raw) else { return }
        languageMode = mode
        onLanguageChange?(mode)
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else {
            microphone = nil
            onMicrophoneChange?(nil)
            return
        }
        guard let device = AudioInputDevices.find(uid: uid) else { return }
        microphone = (device.uid, device.name)
        onMicrophoneChange?(device)
    }

    @objc private func selectInterfaceLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let language = InterfaceLanguage(rawValue: raw) else {
            return
        }
        onInterfaceLanguageChange?(language)
    }

    @objc private func changeHotKey() {
        onChangeHotKey?()
    }

    @objc private func togglePaste() {
        pastesIntoActiveApp.toggle()
        onPasteChange?(pastesIntoActiveApp)
    }

    @objc private func allowPasting() {
        onAllowPasting?()
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = Strings.launchAtLoginFailed
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}

/// A small window that waits for the next key combination and reports it.
@MainActor
final class HotKeyRecorder: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var monitor: Any?
    private var completion: ((HotKeyCombo?) -> Void)?
    private let message = NSTextField(wrappingLabelWithString: "")

    /// Calls `completion` with the chosen combination, or nil if the user closed the window.
    func record(current: HotKeyCombo, completion: @escaping (HotKeyCombo?) -> Void) {
        finish(with: nil)
        self.completion = completion

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 120),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = Strings.hotKeyWindowTitle
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating

        message.stringValue = "\(Strings.currentHotKey(current.displayString))\n\n\(Strings.hotKeyPrompt)"
        message.alignment = .center
        message.frame = NSRect(x: 20, y: 16, width: 340, height: 88)
        window.contentView?.addSubview(message)

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.keyCode == 53 {  // Esc
                self.finish(with: nil)
                return nil
            }
            let combo = HotKeyCombo(event: event)
            if combo.isRegistrable {
                self.finish(with: combo)
            } else {
                self.message.stringValue = "\(Strings.hotKeyNotSuitable(combo.displayString))\n\n\(Strings.hotKeyPrompt)"
                NSSound.beep()
            }
            return nil
        }

        self.window = window
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        finish(with: nil, closingWindow: false)
    }

    private func finish(with combo: HotKeyCombo?, closingWindow: Bool = true) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        let window = window
        self.window = nil
        if closingWindow, let window {
            window.delegate = nil
            window.close()
        }
        let completion = completion
        self.completion = nil
        completion?(combo)
    }
}
