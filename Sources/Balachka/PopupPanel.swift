import AppKit
import BalachkaCore

/// The small floating window: the live transcript while dictating, a plain text editor afterwards.
///
/// It is a non-activating panel: it takes the keyboard without making Balachka the active app, so when
/// it closes, focus is back where the user was typing.
@MainActor
final class PopupPanel: NSPanel, NSTextViewDelegate {
    enum Mode: Equatable {
        case recording, finalizing, editing, message
    }

    var onCancel: (() -> Void)?
    /// ⌘↩: the text is done with. It is copied and, where Balachka may, pasted where the user was typing.
    var onCommit: (() -> Void)?
    /// The Copy button: to the clipboard and nowhere else.
    var onCopy: (() -> Void)?
    /// The button shown with a message.
    var onAction: (() -> Void)?
    var onLanguageChange: ((LanguageMode) -> Void)?

    private(set) var mode: Mode = .editing

    /// The app ⌘↩ will paste into, named in the hint under the text; nil while ⌘↩ only copies.
    var pasteTargetName: String? {
        didSet {
            guard pasteTargetName != oldValue, mode == .editing else { return }
            localizeMode()
            relayout()
        }
    }

    /// The app that was in front when the popup opened.
    private(set) var previousApp: NSRunningApplication?
    private var activatedFallback = false
    /// ⌘↩ has been pressed and the text is on its way out: until the popup closes nothing can change it.
    private var isFrozen = false

    @MainActor private enum Metrics {
        static let width: CGFloat = 540
        static let padding: CGFloat = 14
        static let indicatorSize: CGFloat = 10
        static let indicatorGap: CGFloat = 10
        static let barHeight: CGFloat = 24
        static let barGap: CGFloat = 10
        static let bottomPadding: CGFloat = 11
        static let maxTextHeight: CGFloat = 230
        static let cornerRadius: CGFloat = 14
        static let textInset: CGFloat = 2
        static let font = NSFont.systemFont(ofSize: 15)
    }

    private let effectView = NSVisualEffectView()
    private let scrollView = NSScrollView()
    private let textView = NSTextView(usingTextLayoutManager: false)
    private let placeholder = NSTextField(labelWithString: "")
    private let indicator = LevelDot()
    private let hint = NSTextField(labelWithString: "")
    private let languageControl = NSSegmentedControl(
        labels: LanguageMode.allCases.map { Strings.shortTitle($0) }, trackingMode: .selectOne, target: nil, action: nil)
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private let closeButton = NSButton(title: "", target: nil, action: nil)

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Metrics.width, height: 90),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        buildContent()
        apply(mode: .editing)
        relayout()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // MARK: - Public interface

    /// The text as it stands, including the user's edits.
    var text: String { textView.string }

    var languageMode: LanguageMode {
        get { LanguageMode.allCases[max(0, languageControl.selectedSegment)] }
        set { languageControl.selectedSegment = LanguageMode.allCases.firstIndex(of: newValue) ?? 0 }
    }

    /// Puts the panel on screen and gives it the keyboard.
    func present() {
        if !isVisible {
            positionOnActiveScreen()
            activatedFallback = false
            previousApp = NSWorkspace.shared.frontmostApplication
        }
        orderFrontRegardless()
        makeKey()

        // Normally the panel is key by now without Balachka being active. Should the system not have
        // handed over the keyboard, activate the app the ordinary way instead of leaving a dead editor.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.isVisible, !self.isKeyWindow else { return }
            self.activatedFallback = true
            NSApp.activate(ignoringOtherApps: true)
            self.makeKeyAndOrderFront(nil)
        }
    }

    func dismiss() {
        orderOut(nil)
        indicator.style = .hidden
        if activatedFallback, NSApp.isActive, let previousApp, previousApp != .current {
            // Balachka had to become the active app: give focus back to where the user was.
            previousApp.activate()
        }
        activatedFallback = false
        previousApp = nil
        isFrozen = false
    }

    /// Stops the editor taking keys, between ⌘↩ and the popup closing. Esc still gets through.
    func freeze() {
        isFrozen = true
        textView.isEditable = false
        makeFirstResponder(nil)
    }

    /// Back to editing after `freeze`, when the popup stays open after all.
    func thaw() {
        guard isFrozen else { return }
        isFrozen = false
        textView.isEditable = mode == .editing
        if mode == .editing { makeFirstResponder(textView) }
    }

    /// Clicks the Copy button, for the self-test.
    func pressCopyButton() {
        actionButton.performClick(nil)
    }

    /// Dictation started: `prefix` is the text already there, shown unchanged in front of the new words.
    func beginRecording(prefix: String) {
        apply(mode: .recording)
        setText(NSAttributedString(string: prefix, attributes: attributes(.labelColor)))
    }

    /// The live transcript: settled words in the normal colour, words that may still change dimmer.
    func showLive(prefix: String, transcript: Transcript) {
        let text = NSMutableAttributedString(
            string: prefix + transcript.committed, attributes: attributes(.labelColor))
        text.append(NSAttributedString(string: transcript.open, attributes: attributes(.secondaryLabelColor)))
        text.append(NSAttributedString(string: transcript.tail, attributes: attributes(.tertiaryLabelColor)))
        setText(text)
    }

    func beginFinalizing() {
        apply(mode: .finalizing)
    }

    /// Dictation is over: hand the text to the user.
    func beginEditing(text: String) {
        apply(mode: .editing)
        setText(NSAttributedString(string: text, attributes: attributes(.labelColor)))
        textView.typingAttributes = attributes(.labelColor)
        textView.undoManager?.removeAllActions()
        makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    func showMessage(_ message: String, actionTitle: String? = nil) {
        apply(mode: .message)
        actionButton.title = actionTitle ?? ""
        actionButton.isHidden = actionTitle == nil
        setText(NSAttributedString(string: message, attributes: attributes(.secondaryLabelColor)))
    }

    func setLevel(_ level: Float) {
        indicator.level = level
    }

    /// Puts every fixed text into the current interface language. A message already on screen keeps its wording.
    func reloadStrings() {
        localizeControls()
        localizeMode()
        relayout()
    }

    /// The line under the text, for the self-test.
    var hintText: String { hint.stringValue }

    /// The panel's content as a PNG, on a plain background (the blur behind it is not captured).
    func snapshotPNG() -> Data? {
        guard let view = contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return nil
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.lockFocus()
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: view.bounds, xRadius: Metrics.cornerRadius, yRadius: Metrics.cornerRadius).fill()
        rep.draw(in: view.bounds)
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {  // Esc, when the text view is not first responder
            onCancel?()
        } else if mode == .editing, !isFrozen {
            super.keyDown(with: event)
        }
        // While listening there is nothing to type into: a stray key is dropped rather than answered
        // with the system beep, which would end up in the recording. The same after ⌘↩, when ↩ may
        // still be down and repeating.
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // A text view would otherwise treat Esc as "show completions".
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        return false
    }

    /// Balachka has no menu bar of its own and is never the active app, so the standard editing shortcuts,
    /// which normally come from the Edit menu, are dispatched here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // After ⌘↩ the keys may still be down: their repeats, and any other shortcut, are swallowed.
        if isFrozen { return true }

        if flags == .command, event.keyCode == 36 || event.keyCode == 76 {  // ⌘↩
            if !event.isARepeat { onCommit?() }
            return true
        }
        guard flags == .command || flags == [.command, .shift] else {
            return super.performKeyEquivalent(with: event)
        }
        let action: Selector? = switch (Self.commandLetter(of: event), flags.contains(.shift)) {
        case ("c", false): #selector(NSText.copy(_:))
        case ("x", false): #selector(NSText.cut(_:))
        case ("v", false): #selector(NSText.paste(_:))
        case ("a", false): #selector(NSText.selectAll(_:))
        case ("z", false): Selector(("undo:"))
        case ("z", true): Selector(("redo:"))
        default: nil
        }
        guard let action else { return super.performKeyEquivalent(with: event) }
        // Straight up this panel's own responder chain (the editor, then the window for undo), rather than
        // through NSApp, whose idea of the key window does not matter here.
        _ = firstResponder?.tryToPerform(action, with: self)
        return true
    }

    /// The Latin letter of a ⌘ shortcut. On a Cyrillic layout the event carries the Cyrillic character,
    /// so fall back to the key's position.
    private static func commandLetter(of event: NSEvent) -> String? {
        let known: Set<String> = ["c", "x", "v", "a", "z"]
        if let typed = event.charactersIgnoringModifiers?.lowercased(), known.contains(typed) {
            return typed
        }
        return [8: "c", 7: "x", 9: "v", 0: "a", 6: "z"][event.keyCode]
    }

    // MARK: - Content

    private func buildContent() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: Metrics.width, height: 90))
        contentView = content

        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.maskImage = Self.roundedMask(radius: Metrics.cornerRadius)
        effectView.frame = content.bounds
        effectView.autoresizingMask = [.width, .height]
        content.addSubview(effectView)

        textView.delegate = self
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = Metrics.font
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: Metrics.textInset)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false

        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        content.addSubview(scrollView)

        placeholder.font = Metrics.font
        placeholder.textColor = .tertiaryLabelColor
        content.addSubview(placeholder)

        content.addSubview(indicator)

        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        content.addSubview(hint)

        languageControl.controlSize = .small
        languageControl.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        languageControl.target = self
        languageControl.action = #selector(languageChanged)
        languageControl.selectedSegment = 0
        languageControl.sizeToFit()
        content.addSubview(languageControl)

        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .small
        actionButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        actionButton.target = self
        actionButton.action = #selector(actionPressed)
        content.addSubview(actionButton)

        closeButton.imagePosition = .imageOnly
        closeButton.isBordered = false
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        content.addSubview(closeButton)
        localizeControls()
    }

    /// Texts that do not depend on the mode.
    private func localizeControls() {
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: Strings.close)
        closeButton.toolTip = Strings.closeToolTip
        for (index, mode) in LanguageMode.allCases.enumerated() {
            languageControl.setLabel(Strings.shortTitle(mode), forSegment: index)
        }
        languageControl.sizeToFit()
    }

    /// Texts of the current mode.
    private func localizeMode() {
        switch mode {
        case .recording:
            placeholder.stringValue = Strings.listening
            hint.stringValue = Strings.hintRecording
        case .finalizing:
            placeholder.stringValue = Strings.listening
            hint.stringValue = Strings.hintFinalizing
        case .editing:
            placeholder.stringValue = ""
            actionButton.title = Strings.copy
            actionButton.toolTip = pasteTargetName == nil ? Strings.copyToolTip : Strings.copyOnlyToolTip
            hint.stringValue = pasteTargetName.map(Strings.hintEditingPaste) ?? Strings.hintEditing
        case .message:
            placeholder.stringValue = ""
            actionButton.toolTip = nil
            hint.stringValue = Strings.hintMessage
        }
    }

    private func apply(mode: Mode) {
        self.mode = mode
        isFrozen = false
        let editing = mode == .editing
        textView.isEditable = editing
        textView.isSelectable = editing || mode == .message
        languageControl.isEnabled = editing || mode == .message
        actionButton.isHidden = !editing

        switch mode {
        case .recording: indicator.style = .live
        case .finalizing: indicator.style = .busy
        case .editing, .message: indicator.style = .hidden
        }
        localizeMode()
        if !editing, firstResponder === textView { makeFirstResponder(nil) }
    }

    private func attributes(_ color: NSColor) -> [NSAttributedString.Key: Any] {
        [.font: Metrics.font, .foregroundColor: color]
    }

    private func setText(_ text: NSAttributedString) {
        textView.textStorage?.setAttributedString(text)
        relayout()
        if mode != .editing { textView.scrollToEndOfDocument(nil) }
    }

    func textDidChange(_ notification: Notification) {
        relayout()
    }

    /// Sizes the panel to its text. The bottom edge stays put, so the panel grows upwards.
    private func relayout() {
        let showsIndicator = mode == .recording || mode == .finalizing
        let textX = Metrics.padding + (showsIndicator ? Metrics.indicatorSize + Metrics.indicatorGap : 0)
        let textWidth = Metrics.width - textX - Metrics.padding

        let lineHeight = textView.layoutManager?.defaultLineHeight(for: Metrics.font) ?? 18
        scrollView.frame.size.width = textWidth
        textView.frame.size.width = textWidth
        var contentHeight = lineHeight
        if let layoutManager = textView.layoutManager, let container = textView.textContainer {
            container.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: container)
            contentHeight = max(lineHeight, ceil(layoutManager.usedRect(for: container).height))
        }
        let textHeight = min(contentHeight + 2 * Metrics.textInset, Metrics.maxTextHeight)

        let barY = Metrics.bottomPadding
        let textY = barY + Metrics.barHeight + Metrics.barGap
        let height = textY + textHeight + Metrics.padding
        if abs(frame.height - height) > 0.5 {
            setFrame(NSRect(x: frame.minX, y: frame.minY, width: Metrics.width, height: height), display: true)
            invalidateShadow()
        }

        scrollView.frame = NSRect(x: textX, y: textY, width: textWidth, height: textHeight)
        let firstLineMidY = textY + textHeight - Metrics.textInset - lineHeight / 2
        indicator.frame = NSRect(
            x: Metrics.padding, y: firstLineMidY - Metrics.indicatorSize / 2,
            width: Metrics.indicatorSize, height: Metrics.indicatorSize)
        placeholder.sizeToFit()
        placeholder.frame.origin = NSPoint(x: textX, y: firstLineMidY - placeholder.frame.height / 2)
        placeholder.isHidden = !textView.string.isEmpty || placeholder.stringValue.isEmpty

        let closeSize: CGFloat = 20
        closeButton.frame = NSRect(
            x: Metrics.width - Metrics.padding - closeSize + 3, y: barY + (Metrics.barHeight - closeSize) / 2,
            width: closeSize, height: closeSize)
        languageControl.frame.origin = NSPoint(
            x: Metrics.padding - 2, y: barY + (Metrics.barHeight - languageControl.frame.height) / 2)

        var hintMaxX = closeButton.frame.minX - 8
        if !actionButton.isHidden {
            actionButton.sizeToFit()
            actionButton.frame.origin = NSPoint(
                x: closeButton.frame.minX - 6 - actionButton.frame.width,
                y: barY + (Metrics.barHeight - actionButton.frame.height) / 2)
            hintMaxX = actionButton.frame.minX - 10
        }
        let hintX = languageControl.frame.maxX + 12
        hint.sizeToFit()
        hint.frame = NSRect(
            x: hintX, y: barY + (Metrics.barHeight - hint.frame.height) / 2,
            width: max(0, hintMaxX - hintX), height: hint.frame.height)
    }

    /// Bottom centre of the screen the pointer is on, clear of the Dock.
    private func positionOnActiveScreen() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else {
            return
        }
        let visible = screen.visibleFrame
        setFrameOrigin(NSPoint(
            x: (visible.midX - Metrics.width / 2).rounded(),
            y: (visible.minY + max(72, visible.height * 0.12)).rounded()))
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    // MARK: - Actions

    @objc private func languageChanged() {
        onLanguageChange?(languageMode)
    }

    @objc private func actionPressed() {
        if mode == .message { onAction?() } else { onCopy?() }
    }

    @objc private func closePressed() {
        onCancel?()
    }
}

/// The dot in front of the text: red and breathing with the voice while listening, grey while finishing.
@MainActor
final class LevelDot: NSView {
    enum Style {
        case hidden, live, busy
    }

    var style: Style = .hidden {
        didSet {
            guard style != oldValue else { return }
            refresh()
        }
    }

    /// Input level, 0...1.
    var level: Float = 0 {
        didSet {
            guard style == .live else { return }
            // Speech peaks sit well below full scale; lift them so the dot visibly reacts.
            let boosted = CGFloat(min(1, max(0, level) * 3.5))
            smoothed += (boosted - smoothed) * (boosted > smoothed ? 0.6 : 0.25)
            applyScale(1 + smoothed * 0.8)
        }
    }

    private var smoothed: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width / 2
    }

    private func refresh() {
        guard let layer else { return }
        layer.removeAnimation(forKey: "pulse")
        smoothed = 0
        applyScale(1)
        isHidden = style == .hidden
        switch style {
        case .hidden:
            break
        case .live:
            layer.backgroundColor = NSColor.systemRed.cgColor
            layer.opacity = 1
        case .busy:
            layer.backgroundColor = NSColor.secondaryLabelColor.cgColor
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.25
            pulse.duration = 0.45
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            layer.add(pulse, forKey: "pulse")
        }
    }

    private func applyScale(_ scale: CGFloat) {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Scale around the centre: a layer-backed view's anchor point is its origin.
        let offsetX = bounds.width * (1 - scale) / 2
        let offsetY = bounds.height * (1 - scale) / 2
        layer.setAffineTransform(CGAffineTransform(translationX: offsetX, y: offsetY).scaledBy(x: scale, y: scale))
        CATransaction.commit()
    }
}
