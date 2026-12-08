import AppKit
import ApplicationServices
import BalachkaCore
import Synchronization

/// The permission macOS asks for before one app may read another's keyboard focus or send it key presses.
@MainActor
enum Accessibility {
    static var isGranted: Bool { AXIsProcessTrusted() }

    /// Shows the system's dialog that leads to the list in System Settings.
    static func ask() {
        // The key is spelled out: the constant is a global variable Swift 6 does not let through.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// The app the dictated text would be pasted into.
struct InsertionTarget: Sendable {
    var pid: pid_t
    var name: String

    init(pid: pid_t, name: String) {
        self.pid = pid
        self.name = name
    }

    /// Nil for Balachka itself and for an app that has quit.
    init?(_ app: NSRunningApplication?) {
        guard let app, !app.isTerminated, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        self.init(pid: app.processIdentifier, name: app.localizedName ?? app.bundleIdentifier ?? "?")
    }
}

/// What an app said about its keyboard focus, and how long it took to say it.
struct FocusProbe: Sendable {
    var element: FocusedElement?
    /// Why there is no element.
    var failure: String?
    var milliseconds: Double

    var verdict: FocusVerdict { InsertionRule.verdict(for: element) }

    /// For the log. Only the kind of element: what a field contains is never read.
    var summary: String {
        var what = failure ?? "no focused element"
        if let element {
            what = [element.role ?? "no role", element.subrole, element.takesText ? "takes text" : nil]
                .compactMap { $0 }.joined(separator: ", ")
        }
        let reading = switch verdict {
        case .text: "a text field"
        case .unknown: "unclear"
        case .notText: "not for text"
        }
        return String(format: "%@: %@ (asked in %.1f ms)", what, reading, milliseconds)
    }

    /// Asks `target` which of its elements has the keyboard. The first question to an app takes tens of
    /// milliseconds, now and then more than fifty, so this is for a background queue, where the wait for
    /// an answer holds nothing up.
    static func of(_ target: InsertionTarget, timeout: Float = 0.5) -> FocusProbe {
        let started = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6 }

        let application = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(application, timeout)
        var focused: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &focused)
        guard error == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return FocusProbe(element: nil, failure: describe(error), milliseconds: elapsed())
        }
        let element = unsafeDowncast(focused, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, timeout)

        func string(_ attribute: String) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
            return value as? String
        }
        var settable: DarwinBoolean = false
        let takesText = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success
            && settable.boolValue
        return FocusProbe(
            element: FocusedElement(role: string(kAXRoleAttribute), subrole: string(kAXSubroleAttribute), takesText: takesText),
            failure: nil, milliseconds: elapsed())
    }

    private static func describe(_ error: AXError) -> String {
        switch error {
        case .success, .noValue: "no focused element"
        case .cannotComplete: "the app did not answer"
        case .apiDisabled: "accessibility is off"
        case .notImplemented, .attributeUnsupported: "the app does not report its focus"
        default: "no focused element (AXError \(error.rawValue))"
        }
    }
}

/// What ⌘↩ needs from the system to paste into another app. The self-test puts stand-ins here, so that a
/// test run never types into whatever happens to be in front.
@MainActor
struct Insertion {
    /// The switch in the menu is on and macOS lets Balachka do it.
    var isAllowed: () -> Bool
    /// The app that gets the keyboard back when the popup closes, unless that is Balachka itself.
    var frontmost: () -> InsertionTarget?
    /// Called off the main thread.
    var focus: @Sendable (InsertionTarget) -> FocusProbe
    /// Whether ↩ is still held down.
    var returnIsDown: () -> Bool
    /// Presses ⌘V for whatever has the keyboard; false if the key press could not be made.
    var paste: () -> Bool

    static let off = Insertion(
        isAllowed: { false },
        frontmost: { nil },
        focus: { _ in FocusProbe(element: nil, failure: nil, milliseconds: 0) },
        returnIsDown: { false },
        paste: { false })

    static func live(_ settings: Settings) -> Insertion {
        Insertion(
            isAllowed: { settings.pastesIntoActiveApp && Accessibility.isGranted },
            frontmost: { InsertionTarget(NSWorkspace.shared.frontmostApplication) },
            focus: { FocusProbe.of($0) },
            returnIsDown: {
                // Return and the keypad's Enter, as the keyboard itself reports them.
                CGEventSource.keyState(.hidSystemState, key: 36) || CGEventSource.keyState(.hidSystemState, key: 76)
            },
            paste: pressPaste)
    }

    private static func pressPaste() -> Bool {
        // The V key by its position, as a person presses it: on a Cyrillic layout the same key pastes.
        let key: CGKeyCode = 9
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }
}

/// Stand-ins for the other app and the keyboard, for the self-test: its ⌘↩ pastes nowhere.
@MainActor
final class PasteStandIn {
    /// The stand-in app's focused element, which the queue the focus is asked on reads.
    private final class Focus: Sendable {
        let element = Mutex<FocusedElement?>(FocusedElement(role: "AXTextArea", takesText: true))
    }

    let appName = "Notes"
    var focused: FocusedElement? {
        get { focus.element.withLock { $0 } }
        set { focus.element.withLock { $0 = newValue } }
    }
    var returnIsDown = false
    private(set) var pastes = 0
    private let focus = Focus()

    var insertion: Insertion {
        Insertion(
            isAllowed: { true },
            frontmost: { [appName] in InsertionTarget(pid: 1, name: appName) },
            focus: { [focus] _ in
                FocusProbe(element: focus.element.withLock { $0 }, failure: nil, milliseconds: 0)
            },
            returnIsDown: { [unowned self] in returnIsDown },
            paste: { [unowned self] in
                pastes += 1
                return true
            })
    }
}
