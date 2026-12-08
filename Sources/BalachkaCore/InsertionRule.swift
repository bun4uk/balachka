import Foundation

/// What another app reports about the element that has its keyboard focus.
public struct FocusedElement: Equatable, Sendable {
    /// The accessibility role, such as "AXTextArea" or "AXButton".
    public var role: String?
    public var subrole: String?
    /// Whether the element lets its selected text be replaced, which is what typing into it amounts to.
    public var takesText: Bool

    public init(role: String?, subrole: String? = nil, takesText: Bool = false) {
        self.role = role
        self.subrole = subrole
        self.takesText = takesText
    }
}

/// Whether text can be pasted where the keyboard focus is.
public enum FocusVerdict: Equatable, Sendable {
    /// A text field.
    case text
    /// The app did not say, or said something that settles nothing.
    case unknown
    /// A control that takes no text: a button, a menu, a slider.
    case notText
}

/// Decides whether ⌘↩ pastes the dictated text or only copies it.
///
/// The rule is lenient on purpose. Many apps (web pages, Electron) describe their text fields poorly or not
/// at all, and a paste that finds no field does nothing, while a paste that was skipped although the cursor
/// stood in a field looks like a broken feature. So only a clear "this is not for text" stops the paste.
public enum InsertionRule {
    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    private static let controlRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenu", "AXMenuItem",
        "AXMenuBar", "AXMenuBarItem", "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXColorWell",
        "AXImage", "AXLink", "AXScrollBar", "AXSplitter", "AXProgressIndicator", "AXTabGroup", "AXToolbar",
    ]

    /// `element` is nil when the app named no focused element or did not answer.
    public static func verdict(for element: FocusedElement?) -> FocusVerdict {
        guard let element else { return .unknown }
        if element.takesText { return .text }
        guard let role = element.role else { return .unknown }
        if textRoles.contains(role) { return .text }
        if controlRoles.contains(role) { return .notText }
        // Lists, tables, web areas, groups: some take a paste (a spreadsheet's cells), some ignore it.
        return .unknown
    }

    public static func pastes(_ verdict: FocusVerdict) -> Bool {
        verdict != .notText
    }
}
