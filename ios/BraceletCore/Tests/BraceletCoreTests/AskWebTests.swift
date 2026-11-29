import BraceletCore
import XCTest

final class AskWebTests: XCTestCase {
    private func object(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    func testBodyWithoutWebIsUnchanged() throws {
        XCTAssertEqual(try object(AskWeb.body(question: "Quand ?", web: false)), ["question": "Quand ?"])
    }

    func testBodyWithWebSendsABoolean() throws {
        let data = try AskWeb.body(question: "Quand ?", web: true)
        XCTAssertEqual(try object(data), ["question": "Quand ?", "web": true])
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"web\":true"))
    }

    func testWebSourceMark() {
        XCTAssertEqual(AskWeb.sourceText("[web] Titre https://example.invalid"), "Titre https://example.invalid")
        XCTAssertNil(AskWeb.sourceText("[calendar] Camille: démo"))
        XCTAssertNil(AskWeb.sourceText("on a dit [web] au milieu"))
        XCTAssertNil(AskWeb.sourceText("[web]sans espace"))
    }

    func testTimeoutCoversASlowWebSearch() {
        XCTAssertGreaterThanOrEqual(AskWeb.timeout, 210)
    }
}
