import AppKit
import AVFoundation
import BalachkaCore

/// Command-line switches for running the app without a microphone or a human (used to verify the build).
struct LaunchOptions {
    /// Play this audio file instead of opening the microphone.
    var simulatedAudio: URL?
    /// Dictate once at launch for this many seconds (0: the length of the simulated audio).
    var autoDictate: Double?
    /// Write recording.png and editing.png of the popup into this directory during the automatic dictation.
    var snapshotDirectory: URL?
    /// Quit this many seconds after the automatic dictation has finished.
    var quitAfter: Double?
    var modelsDirectory: URL?
    /// After the automatic dictation, drive the popup with synthetic key presses and check what happens;
    /// the exit status says whether everything behaved. Copies go to a private pasteboard, not the clipboard.
    var selfTest = false
    var verbose = false

    init(arguments: [String]) {
        var args = Array(arguments.dropFirst())
        func next() -> String? { args.isEmpty ? nil : args.removeFirst() }
        while let arg = next() {
            switch arg {
            case "--simulate-audio": simulatedAudio = next().map { URL(fileURLWithPath: $0) }
            case "--auto-dictate": autoDictate = next().flatMap(Double.init) ?? 0
            case "--snapshot": snapshotDirectory = next().map { URL(fileURLWithPath: $0) }
            case "--quit-after": quitAfter = next().flatMap(Double.init) ?? 0
            case "--models": modelsDirectory = next().map { URL(fileURLWithPath: $0) }
            case "--self-test": selfTest = true
            case "--verbose": verbose = true
            default: break
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum State: Equatable {
        case idle
        case recording(Int)
        case finalizing(Int)
        case editing
        /// ⌘↩ has been pressed and the text is about to be pasted; the popup is open until ↩ comes up.
        case inserting
        case message
    }

    private let options = LaunchOptions(arguments: CommandLine.arguments)
    private let settings = Settings.shared
    private let panel = PopupPanel()
    private let statusMenu = StatusMenu()
    private let hotKeyRecorder = HotKeyRecorder()
    private var engine: DictationEngine?
    private var hotKey: GlobalHotKey?
    private lazy var pasteboard: NSPasteboard =
        options.selfTest ? NSPasteboard(name: NSPasteboard.Name("app.balachka.selftest")) : .general

    private var state: State = .idle
    private var hotKeyIsDown = false
    private var modelError: String?
    /// The text in front of the words being dictated (what was in the editor, plus a separator).
    private var prefix = ""
    /// ⌘↩ arrived while the last words were still being recognised.
    private var commitWhenFinished = false
    /// Never real in a run without a person: such a run must not type into whatever is in front.
    private lazy var insertion: Insertion =
        options.selfTest || options.simulatedAudio != nil ? .off : .live(settings)
    /// What the app in front last said about its keyboard focus. It is asked in the background: an app's
    /// first answer takes tens of milliseconds, and neither the popup nor ⌘↩ waits for it. (Apps answer the
    /// same whether or not the popup has the keyboard, so the question need not come before the popup.)
    /// Forgotten when the popup loses the keyboard: the user has clicked somewhere else.
    private var focus: (pid: pid_t, probe: FocusProbe)?
    private var focusAskedOf: pid_t?
    private var focusSerial = 0
    private let focusQueue = DispatchQueue(label: "app.balachka.focus", qos: .userInitiated)
    private var insertionSerial = 0
    private var levelTimer: Timer?

    private var pressedAt = 0.0
    private var releasedAt = 0.0
    private var sawFirstText = false

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        configurePanel()
        configureStatusMenu()
        startEngine()
        // The self-test presses the "hotkey" itself; it must not take the real one from a running Balachka.
        if !options.selfTest { registerHotKey(settings.hotKey) }
        refreshStatus()
        log("pasting into the active app: " + (!settings.pastesIntoActiveApp ? "off"
            : Accessibility.isGranted ? "on" : "on, but the Accessibility permission is missing"))
        if settings.pastesIntoActiveApp, !Accessibility.isGranted, !options.selfTest, options.simulatedAudio == nil {
            // Switched on earlier, and the permission is gone (a new build, or taken back in System
            // Settings): say so now rather than let ⌘↩ quietly stop pasting.
            Accessibility.ask()
        }

        if options.simulatedAudio == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            // Ask now, so the first dictation is not interrupted by the system prompt.
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard granted else { return }
                DispatchQueue.main.async { self?.engine?.prepareAudio() }
            }
        }
    }

    private func configurePanel() {
        if options.verbose {
            for (name, label) in [(NSWindow.didBecomeKeyNotification, "became key"), (NSWindow.didResignKeyNotification, "resigned key")] {
                NotificationCenter.default.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.log("popup \(label)") }
                }
            }
        }
        panel.languageMode = settings.languageMode
        panel.onLanguageChange = { [weak self] mode in self?.setLanguage(mode) }
        panel.onCancel = { [weak self] in self?.cancel() }
        panel.onCommit = { [weak self] in self?.commit() }
        panel.onCopy = { [weak self] in self?.copyAndClose() }
        panel.onAction = { [weak self] in self?.openMicrophoneSettings() }

        // Where ⌘↩ would paste depends on which app is in front, and that changes when the user clicks around.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetFocus() }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.askFocus()
                self?.refreshPasteHint()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPasteHint() }
        }
    }

    private func configureStatusMenu() {
        statusMenu.languageMode = settings.languageMode
        statusMenu.microphone = settings.microphone
        statusMenu.onLanguageChange = { [weak self] mode in self?.setLanguage(mode) }
        statusMenu.onMicrophoneChange = { [weak self] device in self?.setMicrophone(device) }
        statusMenu.onInterfaceLanguageChange = { [weak self] language in self?.setInterfaceLanguage(language) }
        statusMenu.onChangeHotKey = { [weak self] in self?.changeHotKey() }
        statusMenu.pastesIntoActiveApp = settings.pastesIntoActiveApp
        statusMenu.onPasteChange = { [weak self] on in self?.setPasting(on) }
        statusMenu.onAllowPasting = { Accessibility.openSettings() }
    }

    private func startEngine() {
        let models = options.modelsDirectory ?? Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")
        let audio: any AudioSource
        if let file = options.simulatedAudio {
            do {
                audio = FileAudioSource(clip: try AudioClip(contentsOf: file))
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                exit(1)
            }
        } else {
            let microphone = MicrophoneSource()
            microphone.selectInput(uid: settings.microphone?.uid)
            audio = microphone
            log("microphone: \(settings.microphone.map { "\($0.name) [\($0.uid)]" } ?? "the system's default input")")
        }
        engine = DictationEngine(
            configuration: .init(
                recognizer: models.appendingPathComponent("en-ru-uk.tzf"),
                vad: models.appendingPathComponent("silero_vad.onnx")),
            audio: audio,
            onEvent: { [weak self] event in
                DispatchQueue.main.async { self?.handle(event) }
            })
    }

    // MARK: - Hotkey

    private func registerHotKey(_ combo: HotKeyCombo) {
        hotKey?.unregister()
        hotKey = nil
        do {
            let hotKey = try GlobalHotKey(combo: combo)
            hotKey.onPress = { [weak self] in self?.hotKeyPressed() }
            hotKey.onRelease = { [weak self] in self?.hotKeyReleased() }
            self.hotKey = hotKey
            log("hotkey \(combo.displayString) registered")
        } catch {
            log("hotkey \(combo.displayString) rejected: \(error)")
        }
        refreshStatus()
    }

    private func changeHotKey() {
        // While choosing, the current combination must reach the recorder instead of starting a dictation.
        hotKey?.unregister()
        hotKey = nil
        hotKeyRecorder.record(current: settings.hotKey) { [weak self] combo in
            guard let self else { return }
            guard let combo else {
                self.registerHotKey(self.settings.hotKey)
                return
            }
            let previous = self.settings.hotKey
            self.registerHotKey(combo)
            if self.hotKey != nil {
                self.settings.hotKey = combo
            } else {
                self.registerHotKey(previous)
                let alert = NSAlert()
                alert.messageText = Strings.hotKeyRejected(combo.displayString)
                alert.informativeText = Strings.hotKeyRejectedDetail(kept: previous.displayString)
                alert.runModal()
            }
        }
    }

    private func refreshStatus() {
        if let modelError {
            statusMenu.status = Strings.modelNotLoaded(modelError)
        } else if let hotKey {
            statusMenu.status = Strings.holdToDictate(hotKey.combo.displayString)
        } else {
            statusMenu.status = Strings.hotKeyUnavailable(settings.hotKey.displayString)
        }
    }

    private func hotKeyPressed() {
        guard !hotKeyIsDown else { return }
        hotKeyIsDown = true
        switch state {
        case .recording, .finalizing:
            // Pressed again before the previous take was final: picked up in `finished`.
            return
        case .inserting:
            return
        case .idle, .message:
            startDictation(continuing: "")
        case .editing:
            startDictation(continuing: panel.text)
        }
    }

    private func hotKeyReleased() {
        hotKeyIsDown = false
        endDictation()
    }

    // MARK: - Dictation

    private func startDictation(continuing existing: String) {
        guard let engine else { return }
        pressedAt = now()
        sawFirstText = false
        commitWhenFinished = false

        if let modelError {
            show(message: Strings.modelLoadFailed(modelError))
            return
        }
        if options.simulatedAudio == nil {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .denied, .restricted:
                show(message: Strings.microphoneDenied, actionTitle: Strings.openSettings)
                return
            default:
                break
            }
        }

        if let last = existing.last, !last.isWhitespace {
            prefix = existing + " "
        } else {
            prefix = existing
        }

        let mode = settings.languageMode
        let generation = engine.begin(options: SessionOptions(
            mode: mode,
            startLanguage: mode == .auto ? settings.autoLanguage : mode.languages[0],
            beam: 4,
            lowCPU: ProcessInfo.processInfo.isLowPowerModeEnabled))
        state = .recording(generation)

        if !panel.isVisible { askFocus() }
        panel.beginRecording(prefix: prefix)
        panel.present()
        log(String(format: "panel shown %.1f ms after the hotkey (key window: %@)",
                   (now() - pressedAt) * 1000, panel.isKeyWindow ? "yes" : "no"))
        statusMenu.isRecording = true
        startLevelTimer()
    }

    private func endDictation() {
        guard case .recording(let generation) = state, let engine else { return }
        releasedAt = now()
        engine.end(generation)
        state = .finalizing(generation)
        panel.beginFinalizing()
        statusMenu.isRecording = false
        stopLevelTimer()
    }

    private var activeGeneration: Int? {
        switch state {
        case .recording(let generation), .finalizing(let generation): generation
        default: nil
        }
    }

    private func handle(_ event: DictationEngine.Event) {
        switch event {
        case .ready(let seconds):
            log(String(format: "models ready in %.0f ms", seconds * 1000))
            if let duration = options.autoDictate { runAutomaticDictation(duration) }

        case .loadFailed(let reason):
            log("models failed to load: \(reason)")
            modelError = reason
            refreshStatus()
            if activeGeneration != nil {
                show(message: Strings.modelLoadFailed(reason))
            }

        case .capturing(let generation, let seconds, let input):
            guard generation == activeGeneration else { return }
            log(String(format: "audio capture running %.0f ms after the hotkey (%@)", seconds * 1000, input))

        case .transcript(let generation, let transcript):
            guard generation == activeGeneration else { return }
            if !sawFirstText, !transcript.isEmpty {
                sawFirstText = true
                log(String(format: "first text %.0f ms after the hotkey", (now() - pressedAt) * 1000))
            }
            panel.showLive(prefix: prefix, transcript: transcript)

        case .statistics(let generation, let statistics):
            guard generation == activeGeneration else { return }
            log(describe(statistics))

        case .finished(let generation, let transcript):
            guard generation == activeGeneration else { return }
            log(String(format: "final text %.0f ms after release: %@", (now() - releasedAt) * 1000, transcript.text))
            if let code = transcript.language, let language = Language(rawValue: code) {
                settings.autoLanguage = language
            }
            finish(with: transcript)

        case .cancelled:
            break

        case .failed(let generation, let reason):
            guard generation == activeGeneration else { return }
            log("dictation failed: \(reason)")
            show(message: Strings.recordingFailed(reason))
        }
    }

    /// One log line about the audio of a take: enough to tell a late microphone from a late recogniser.
    private func describe(_ statistics: CaptureStatistics) -> String {
        func seconds(_ value: Double?) -> String {
            value.map { String(format: "%.2f s", $0) } ?? "never"
        }
        var parts = [
            String(format: "held %.2f s", releasedAt - pressedAt),
            String(format: "audio %.2f s", statistics.duration),
            "first samples " + (statistics.firstSamplesAfter.map { String(format: "%.0f ms after the hotkey", $0 * 1000) } ?? "never"),
            "sound from " + seconds(statistics.soundStart),
            "above -40 dB from " + seconds(statistics.loudStart),
            "peak " + (statistics.peakDecibels.map { String(format: "%.0f dB", $0) } ?? "silence"),
        ]
        if statistics.leadIn > 0 { parts.append("began mid-sound") }
        if let speechStart = statistics.speechStart {
            parts.append(String(format: "first word at %.2f s", speechStart))
        }
        if let firstTextAfter = statistics.firstTextAfter {
            parts.append(String(format: "first text after %.2f s of audio", firstTextAfter))
        }
        if statistics.dropped > 0 { parts.append("\(statistics.dropped) samples dropped") }
        return "take: " + parts.joined(separator: ", ")
    }

    private func finish(with transcript: Transcript) {
        statusMenu.isRecording = false
        stopLevelTimer()
        // Nothing was said: put back exactly what the user had, without the separator.
        let text = transcript.isEmpty ? String(prefix.dropLast(prefix.hasSuffix(" ") ? 1 : 0)) : prefix + transcript.text
        let hadText = !prefix.isEmpty

        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hadText {
            close()
        } else {
            state = .editing
            panel.beginEditing(text: text)
            refreshPasteHint()
            if commitWhenFinished {
                commit()
                return
            }
        }
        // The hotkey went down again while this take was being finalised: carry straight on.
        if hotKeyIsDown {
            startDictation(continuing: state == .editing ? panel.text : "")
        }
    }

    private func cancel() {
        if let generation = activeGeneration {
            engine?.cancel(generation)
        }
        close()
    }

    /// The Copy button: to the clipboard and nowhere else.
    private func copyAndClose() {
        guard state == .editing else { return }
        copyText()
        close()
    }

    private func copyText() {
        pasteboard.clearContents()
        pasteboard.setString(panel.text, forType: .string)
        log("copied \(panel.text.count) characters")
    }

    private func close() {
        state = .idle
        prefix = ""
        commitWhenFinished = false
        forgetFocus()
        statusMenu.isRecording = false
        stopLevelTimer()
        panel.pasteTargetName = nil
        panel.dismiss()
    }

    // MARK: - Pasting into the app the user was in

    /// How long ⌘↩ may stay down before Balachka gives up on pasting.
    private static let longestHold = 3.0
    /// How long the app the user was in may take to be in front again once the popup has closed.
    private static let longestReturn = 0.5
    /// The pause between that app having the keyboard back and ⌘V, for it to settle its focus.
    private static let settleTime = 0.05

    private func setPasting(_ on: Bool) {
        settings.pastesIntoActiveApp = on
        statusMenu.pastesIntoActiveApp = on
        log("pasting into the active app: " + (!on ? "off"
            : Accessibility.isGranted ? "on" : "on, asking for the Accessibility permission"))
        if on, !Accessibility.isGranted { Accessibility.ask() }
        refreshPasteHint()
    }

    /// The app the keyboard goes back to when the popup closes, if Balachka may paste at all.
    private func currentTarget() -> InsertionTarget? {
        guard insertion.isAllowed() else { return nil }
        // Balachka itself is in front only when the popup could not get the keyboard any other way.
        return insertion.frontmost() ?? InsertionTarget(panel.previousApp)
    }

    /// Asks the app in front where its keyboard focus is, unless it has been asked already.
    private func askFocus() {
        guard let target = currentTarget(), focusAskedOf != target.pid else { return }
        focusAskedOf = target.pid
        focus = nil
        focusSerial += 1
        let serial = focusSerial
        let ask = insertion.focus
        focusQueue.async { [weak self] in
            let probe = ask(target)
            DispatchQueue.main.async {
                guard let self, serial == self.focusSerial else { return }
                self.focus = (target.pid, probe)
                self.log("focus: \(target.name), \(probe.summary)")
                self.refreshPasteHint()
            }
        }
    }

    private func forgetFocus() {
        focus = nil
        focusAskedOf = nil
        focusSerial += 1
    }

    /// The app ⌘↩ would paste into right now, or nil when it only copies. An app that has not answered
    /// yet, or has answered nothing clear, is pasted into.
    private func pasteTarget() -> InsertionTarget? {
        guard let target = currentTarget() else { return nil }
        if let focus, focus.pid == target.pid, !InsertionRule.pastes(focus.probe.verdict) { return nil }
        return target
    }

    private func refreshPasteHint() {
        panel.pasteTargetName = state == .editing ? pasteTarget()?.name : nil
    }

    /// ⌘↩: the text goes to the clipboard and, where Balachka may paste, into the app the user was typing in.
    private func commit() {
        switch state {
        case .editing:
            guard !panel.text.isEmpty, let target = pasteTarget() else {
                if let focus, !InsertionRule.pastes(focus.probe.verdict) {
                    log("not pasting: the keyboard in the app in front is on something that takes no text")
                }
                copyAndClose()
                return
            }
            let pressed = now()
            copyText()
            state = .inserting
            panel.freeze()
            insertionSerial += 1
            awaitRelease(serial: insertionSerial, target: target, since: pressed)
        case .finalizing:
            commitWhenFinished = true
        default:
            break
        }
    }

    /// Waits for ↩ to come up before the popup closes. A key that is still down goes on repeating into the
    /// app the keyboard returns to, and ⌘↩ there usually means "send".
    private func awaitRelease(serial: Int, target: InsertionTarget, since pressed: Double) {
        guard serial == insertionSerial, state == .inserting else { return }  // Esc got there first
        let held = now() - pressed
        if insertion.returnIsDown() {
            guard held < Self.longestHold else {
                log(String(format: "not pasted: ↩ was still down after %.0f s; the text is on the clipboard", held))
                state = .editing
                panel.thaw()
                return
            }
            after(0.005) { [weak self] in self?.awaitRelease(serial: serial, target: target, since: pressed) }
            return
        }
        close()
        paste(into: target, held: held, closedAt: now(), frontSince: nil)
    }

    /// Presses ⌘V once the keyboard is back with `target`.
    private func paste(into target: InsertionTarget, held: Double, closedAt: Double, frontSince: Double?) {
        // A dictation that began in the meantime has the popup, and with it the keyboard, back.
        guard state == .idle, !panel.isVisible else {
            log("not pasted: a new dictation began; the text is on the clipboard")
            return
        }
        let time = now()
        guard insertion.frontmost()?.pid == target.pid else {
            guard time - closedAt < Self.longestReturn else {
                log("not pasted: \(target.name) did not come back to the front; the text is on the clipboard")
                return
            }
            after(0.01) { [weak self] in
                self?.paste(into: target, held: held, closedAt: closedAt, frontSince: nil)
            }
            return
        }
        let since = frontSince ?? time
        let remaining = Self.settleTime - (time - since)
        guard remaining <= 0 else {
            after(remaining) { [weak self] in
                self?.paste(into: target, held: held, closedAt: closedAt, frontSince: since)
            }
            return
        }
        if insertion.paste() {
            log(String(format: "pasted into %@: ↩ held %.0f ms, ⌘V %.0f ms after the popup closed",
                       target.name, held * 1000, (time - closedAt) * 1000))
        } else {
            log("not pasted: the key press could not be made; the text is on the clipboard")
        }
    }

    private func show(message: String, actionTitle: String? = nil) {
        state = .message
        statusMenu.isRecording = false
        stopLevelTimer()
        panel.showMessage(message, actionTitle: actionTitle)
        panel.present()
    }

    private func setLanguage(_ mode: LanguageMode) {
        settings.languageMode = mode
        panel.languageMode = mode
        statusMenu.languageMode = mode
    }

    private func setMicrophone(_ device: AudioInputDevice?) {
        settings.microphone = device.map { ($0.uid, $0.name) }
        engine?.selectInput(uid: device?.uid)
        log("microphone: \(device?.summary ?? "the system's default input")")
    }

    private func setInterfaceLanguage(_ language: InterfaceLanguage) {
        settings.interfaceLanguage = language
        applyInterfaceLanguage(language)
    }

    /// Switches every visible text to `language` without remembering the choice.
    private func applyInterfaceLanguage(_ language: InterfaceLanguage) {
        Strings.language = language
        panel.reloadStrings()
        statusMenu.reloadStrings()
        refreshStatus()
    }

    private func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
        close()
    }

    // MARK: - Level meter

    private func startLevelTimer() {
        stopLevelTimer()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let engine = self.engine else { return }
                self.panel.setLevel(engine.level)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
    }

    private func stopLevelTimer() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    // MARK: - Verification helpers

    /// Presses and releases the "hotkey" by itself, for `--auto-dictate`.
    private func runAutomaticDictation(_ requested: Double) {
        var duration = requested
        if duration <= 0, let file = options.simulatedAudio, let clip = try? AudioClip(contentsOf: file) {
            duration = clip.duration + 0.3
        }
        duration = max(duration, 0.2)
        hotKeyPressed()
        after(duration * 0.6) { [weak self] in self?.snapshot("recording") }
        after(duration) { [weak self] in
            guard let self else { return }
            self.hotKeyReleased()
            self.awaitEditing(attempts: 100)
        }
    }

    private func awaitEditing(attempts: Int) {
        if state == .finalizing(activeGeneration ?? -1), attempts > 0 {
            after(0.05) { [weak self] in self?.awaitEditing(attempts: attempts - 1) }
            return
        }
        // One more turn of the run loop so the editor has drawn.
        after(0.15) { [weak self] in
            guard let self else { return }
            self.snapshot("editing")
            self.log("state after dictation: \(self.state), text: \(self.panel.text)")
            if self.options.selfTest {
                Task { await self.runSelfTest() }
            } else if let delay = self.options.quitAfter {
                self.after(delay) { NSApp.terminate(nil) }
            }
        }
    }

    /// Exercises the popup the way a user would, with key events sent through the normal event path.
    private func runSelfTest() async {
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures += 1 }
            FileHandle.standardError.write(Data("[self-test] \(ok ? "ok  " : "FAIL") \(what)\n".utf8))
        }
        func pause(_ seconds: Double) async {
            try? await Task.sleep(for: .seconds(seconds))
        }
        func press(_ keyCode: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) async {
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) {
                // The order NSApplication uses for the key window: key equivalents first, then the responder
                // chain. Delivered to the popup directly, because macOS gives keyboard focus only in response
                // to real user input, which an automated run does not have.
                if !modifiers.contains(.command) || !panel.performKeyEquivalent(with: event) {
                    panel.sendEvent(event)
                }
            }
            await pause(0.1)
        }
        func waitForEditing() async {
            for _ in 0..<200 where state != .editing { await pause(0.05) }
        }

        let original = panel.text
        check(state == .editing, "dictation ended in the editor")
        check(!original.isEmpty, "the editor holds the dictated text")
        check(panel.isVisible, "the popup is on screen")
        FileHandle.standardError.write(Data(
            "[self-test] note the popup \(panel.isKeyWindow ? "has" : "does not have") keyboard focus (not checked: see above)\n".utf8))
        check(panel.firstResponder is NSTextView, "the editor is focused")

        // Both interface languages, switched while the popup is open; the saved choice is left alone.
        let chosenLanguage = Strings.language
        for language in InterfaceLanguage.allCases {
            applyInterfaceLanguage(language)
            for line in statusMenu.outline() {
                FileHandle.standardError.write(Data("[self-test] menu \(language.rawValue) | \(line)\n".utf8))
            }
            let menu = statusMenu.outline().map { $0.trimmingCharacters(in: .whitespaces) }
            let expected = language == .uk
                ? ["Мікрофон", "Мова інтерфейсу", "✓ Українська", "Вийти з Balachka"]
                : ["Microphone", "Interface language", "✓ English", "Quit Balachka"]
            check(expected.allSatisfy(menu.contains), "the menu is in \(language.nativeName)")
            // Ticked or not, as the user left it.
            check(menu.contains { $0.hasSuffix(Strings.pasteIntoActiveApp) }, "the menu has the switch for pasting")
            check(panel.hintText == (language == .uk ? "⌘↩ — копіювати · Esc — закрити" : "⌘↩ to copy · Esc to close"),
                  "the popup is in \(language.nativeName)")
        }
        applyInterfaceLanguage(chosenLanguage)
        check(statusMenu.outline().contains { $0.contains(Strings.systemMicrophone(nil)) },
              "the microphone menu offers the system's default input")

        await press(18, "!", .shift)
        check(panel.text == original + "!", "typing appends at the end")
        await press(6, "z", .command)
        check(panel.text == original, "⌘Z undoes the typing")
        // The A key on a Ukrainian layout reports "ф": the shortcut must still work.
        await press(0, "ф", .command)
        await press(7, "x")
        check(panel.text == "x", "⌘A selects everything, on a Cyrillic layout too")
        await press(6, "я", .command)
        check(panel.text == original, "⌘Z restores the text")

        // Hold the hotkey again: the new words go after what is already there.
        hotKeyPressed()
        await pause(3.5)
        check(state == .recording(activeGeneration ?? -1), "a second press records again")
        check(panel.text.hasPrefix(original + " "), "the existing text stays in front")
        hotKeyReleased()
        await waitForEditing()
        let continued = panel.text
        check(continued.hasPrefix(original + " ") && continued.count > original.count + 3,
              "the second take is appended: …\(continued.suffix(40))")

        await press(36, "\r", .command)
        check(pasteboard.string(forType: .string) == continued, "⌘↩ copies the text")
        check(!panel.isVisible && state == .idle, "⌘↩ closes the popup")

        // Pasting into the app the user was in, with stand-ins for that app and for the keyboard.
        let standIn = PasteStandIn()
        insertion = standIn.insertion
        func dictate() async -> String {
            hotKeyPressed()
            await pause(3.5)
            hotKeyReleased()
            await waitForEditing()
            return panel.text
        }

        var taken = await dictate()
        check(state == .editing && !taken.isEmpty, "another take, with pasting switched on")
        check(panel.hintText == Strings.hintEditingPaste(standIn.appName), "the hint says where ⌘↩ pastes: \(panel.hintText)")
        panel.pressCopyButton()
        await pause(0.2)
        check(pasteboard.string(forType: .string) == taken && !panel.isVisible, "the Copy button copies and closes")
        check(standIn.pastes == 0, "the Copy button pastes nothing")

        taken = await dictate()
        pasteboard.clearContents()
        standIn.returnIsDown = true
        await press(36, "\r", .command)
        await pause(0.2)
        check(pasteboard.string(forType: .string) == taken, "⌘↩ copies at once")
        check(panel.isVisible && standIn.pastes == 0, "nothing is pasted while ↩ is down")
        await press(36, "\r", .command)
        await press(18, "!", .shift)
        check(panel.text == taken && standIn.pastes == 0, "meanwhile the popup takes no keys")
        standIn.returnIsDown = false
        await pause(0.3)
        check(!panel.isVisible && state == .idle, "letting go of ↩ closes the popup")
        check(standIn.pastes == 1, "and the text is pasted once")

        standIn.focused = FocusedElement(role: "AXButton")
        taken = await dictate()
        check(panel.hintText == Strings.hintEditing, "with the other app's focus on a button, the hint says ⌘↩ copies")
        await press(36, "\r", .command)
        await pause(0.3)
        check(pasteboard.string(forType: .string) == taken && !panel.isVisible, "and ⌘↩ copies and closes")
        check(standIn.pastes == 1, "without pasting")
        insertion = .off

        hotKeyPressed()
        await pause(1.0)
        check(panel.isVisible && state == .recording(activeGeneration ?? -1), "the hotkey opens the popup again")
        await press(53, "\u{1B}")
        check(!panel.isVisible && state == .idle, "Esc cancels a recording")
        hotKeyReleased()
        await pause(0.6)
        check(!panel.isVisible && state == .idle, "nothing reopens after a cancelled take")
        check(pasteboard.string(forType: .string) == taken, "a cancelled take copies nothing")

        pasteboard.clearContents()
        FileHandle.standardError.write(Data("[self-test] \(failures == 0 ? "passed" : "\(failures) check(s) failed")\n".utf8))
        exit(failures == 0 ? 0 : 1)
    }

    private func snapshot(_ name: String) {
        guard let directory = options.snapshotDirectory, let png = panel.snapshotPNG() else { return }
        let url = directory.appendingPathComponent("\(name).png")
        try? png.write(to: url)
        log("snapshot \(url.path)")
    }

    private func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { work() }
    }

    private func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1e9
    }

    private func log(_ message: String) {
        guard options.verbose else { return }
        FileHandle.standardError.write(Data("[balachka] \(message)\n".utf8))
    }
}
