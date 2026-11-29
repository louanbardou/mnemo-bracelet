import XCTest
@testable import BraceletCore

final class TextBlockTests: XCTestCase {
    func testParagraphsHeadingsAndLists() {
        let text = "Réponse **courte**.\nsuite\n\n**Appels**\n- le premier\n  qui continue\n* le second\n\n## Tâches\n1. une\n2) deux\nconclusion"
        XCTAssertEqual(textBlocks(text), [
            .paragraph("Réponse **courte**.\nsuite"), .heading("Appels"),
            .item(marker: "•", text: "le premier qui continue"), .item(marker: "•", text: "le second"),
            .heading("Tâches"), .item(marker: "1.", text: "une"), .item(marker: "2)", text: "deux"),
            .paragraph("conclusion")])
    }

    func testPlainSentencesAreNotMistaken() {
        XCTAssertEqual(textBlocks("**Jeudi** à 14 h, puis **vendredi**"), [.paragraph("**Jeudi** à 14 h, puis **vendredi**")])
        XCTAssertEqual(textBlocks("2026. Une année\n-5 degrés"), [.paragraph("2026. Une année\n-5 degrés")])
        XCTAssertEqual(textBlocks("  \n\n"), [])
    }

    func testLinesSurviveAndLinksDoNot() {
        let out = inlineMarkdownLines("[a](https://example.invalid)\nb")
        XCTAssertEqual(String(out.characters), "a\nb")
        XCTAssertTrue(out.runs.allSatisfy { $0.link == nil })
    }
}
