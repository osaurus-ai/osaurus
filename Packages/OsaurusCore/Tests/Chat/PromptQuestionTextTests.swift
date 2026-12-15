import Testing

@testable import OsaurusCore

struct PromptQuestionTextTests {
    @Test("a numbered question splits into its lead-in and one line per part")
    func numberedParts() {
        let lines = PromptQuestionText.lines(
            "A few things first:\n1. Which folder?\n2) A PDF or a spreadsheet?\n\n  - Or both  ")
        #expect(
            lines == [
                .init(marker: nil, text: "A few things first:"),
                .init(marker: "1.", text: "Which folder?"),
                .init(marker: "2.", text: "A PDF or a spreadsheet?"),
                .init(marker: "•", text: "Or both"),
            ])
    }

    @Test("a plain question has no list parts")
    func plainQuestion() {
        let lines = PromptQuestionText.lines("What should the report cover? 2024 or all years")
        #expect(lines.allSatisfy { $0.marker == nil })
        #expect(PromptQuestionText.lines("1.5 hours or 2?") == [.init(marker: nil, text: "1.5 hours or 2?")])
    }
}
