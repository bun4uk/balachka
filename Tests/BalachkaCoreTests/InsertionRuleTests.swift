import Testing
@testable import BalachkaCore

@Suite struct InsertionRuleTests {
    @Test func textFieldsTakeAPaste() {
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"] {
            #expect(InsertionRule.verdict(for: FocusedElement(role: role)) == .text)
        }
    }

    @Test func anythingThatLetsItsSelectionBeReplacedIsText() {
        // A web page's editable area often reports a role that says nothing, or a control's.
        #expect(InsertionRule.verdict(for: FocusedElement(role: "AXGroup", takesText: true)) == .text)
        #expect(InsertionRule.verdict(for: FocusedElement(role: nil, takesText: true)) == .text)
        #expect(InsertionRule.verdict(for: FocusedElement(role: "AXButton", takesText: true)) == .text)
    }

    @Test func controlsDoNot() {
        for role in ["AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuItem", "AXSlider", "AXLink", "AXImage"] {
            let verdict = InsertionRule.verdict(for: FocusedElement(role: role))
            #expect(verdict == .notText)
            #expect(!InsertionRule.pastes(verdict))
        }
    }

    @Test func whatIsNotClearIsPastedAnyway() {
        let unclear: [FocusedElement?] = [
            nil,  // the app did not answer, or has no focused element
            FocusedElement(role: nil),
            FocusedElement(role: "AXWebArea"),
            FocusedElement(role: "AXGroup"),
            FocusedElement(role: "AXTable"),
            FocusedElement(role: "AXOutline"),
            FocusedElement(role: "AXScrollArea"),
            FocusedElement(role: "AXWindow"),
            FocusedElement(role: "AXSomethingNew"),
        ]
        for element in unclear {
            let verdict = InsertionRule.verdict(for: element)
            #expect(verdict == .unknown)
            #expect(InsertionRule.pastes(verdict))
        }
        #expect(InsertionRule.pastes(.text))
    }
}
