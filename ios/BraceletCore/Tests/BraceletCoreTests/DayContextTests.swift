import XCTest
@testable import BraceletCore

final class DayContextTests: XCTestCase {
    func testMarkdownKeepsTextAndBoldButNoLink() {
        let text = "**Gras** [ici](https://evil.example) <https://evil.example/a> https://evil.example/b "
            + "www.evil.example a@evil.example [ref][1] ![img](https://evil.example/i.png) [x](tel:123)\n\n[1]: https://evil.example"
        let result = inlineMarkdown(text)
        for run in result.runs {
            XCTAssertNil(run.link)
            XCTAssertNil(run.imageURL)
        }
        XCTAssertTrue(String(result.characters).contains("ici"))
        XCTAssertTrue(result.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }

    /// Le test ci-dessus n'a de sens que si la syntaxe produit bien un lien sans le nettoyage.
    func testUnfilteredMarkdownWouldHaveALink() throws {
        let raw = try AttributedString(markdown: "[ici](https://evil.example)")
        XCTAssertTrue(raw.runs.contains { $0.link != nil })
    }

    private struct Block: Decodable {
        let points: Lenient<[BlockPoint]>?
        let elements: Lenient<[BlockElement]>?
        let context: Lenient<LossyArray<ContextLink>>?
        let people: Lenient<LossyArray<String>>?
    }

    private func decode(_ json: String) throws -> Block {
        try JSONDecoder().decode(Block.self, from: Data(json.utf8))
    }

    func testMissingFields() throws {
        let block = try decode("{}")
        XCTAssertNil(block.elements)
        XCTAssertNil(block.context)
        XCTAssertNil(block.people)
    }

    func testElementsAndLinks() throws {
        let block = try decode("""
        {"elements":[{"text":"Sujet","time_ms":1000,"links":[
            {"kind":"appel","source":"calls","time_ms":2000,"label":"L","detail":"D"},
            {"kind":"nouveau","source":"inconnue","time_ms":2000,"label":"M"},
            {"source":"calls"}, 3]}],
         "context":[{"kind":"concordant","source":"git","time_ms":1,"label":"C","detail":""}, null],
         "people":["Camille", 4]}
        """)
        let element = try XCTUnwrap(block.elements?.value?.first)
        XCTAssertEqual(element.time, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(element.links.map(\.kind), [.call, .sameMoment])
        XCTAssertEqual(element.links.map(\.sourceName), ["Phone", "Other source"])
        XCTAssertEqual(element.links.map(\.category), [.calls, .other])
        XCTAssertEqual(block.context?.value?.elements.map(\.category), [.work])
        XCTAssertEqual(block.people?.value?.elements, ["Camille"])
    }

    func testPoints() throws {
        let block = try decode("""
        {"points":[{"text":"Rendez-vous ; devis","time_ms":1000,"element_indexes":[2,0],"links":[
            {"kind":"appel","source":"calls","time_ms":2000,"label":"L"}, 3,
            {"kind":"meme_moment","source":"safari","time_ms":2000,"label":"M"},
            {"kind":"nouveau","source":"mail","time_ms":2000,"label":"N"}]},
          {"text":"Autre","time_ms":3000,"element_indexes":[1]}]}
        """)
        let points = BlockPoint.usable(block.points?.value, subjectCount: 3)
        XCTAssertEqual(points.map(\.text), ["Rendez-vous ; devis", "Autre"])
        XCTAssertEqual(points[0].time, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(points[0].links.map(\.kind), [.call])
        XCTAssertTrue(points[1].links.isEmpty)
    }

    /// Absents, illisibles ou incomplets : on revient à l'affichage détaillé.
    func testUnusablePoints() throws {
        for json in ["{}", #"{"points":[]}"#, #"{"points":"?"}"#, #"{"points":[{"time_ms":1}]}"#,
                     #"{"points":[{"text":"a","element_indexes":[0]}]}"#,
                     #"{"points":[{"text":"a","element_indexes":[0,0]}]}"#,
                     #"{"points":[{"text":"a","element_indexes":[0,2]}]}"#] {
            XCTAssertEqual(BlockPoint.usable(try decode(json).points?.value, subjectCount: 2), [], json)
        }
    }

    /// Un sujet illisible : on revient à la liste des sujets plutôt que d'en perdre un.
    func testBrokenElementsFallBack() throws {
        XCTAssertNil(try decode(#"{"elements":[{"text":"a"},{"time_ms":1}]}"#).elements?.value)
        XCTAssertNil(try decode(#"{"elements":"?","context":{},"people":1}"#).elements?.value)
    }
}
