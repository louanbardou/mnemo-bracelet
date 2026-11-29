import XCTest
@testable import BraceletCore

final class MuseSendTests: XCTestCase {
    private let suite = "MuseSendTests"
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testSameUnconfirmedTextKeepsItsIDEvenAfterRelaunch() {
        let first = MusePendingSend(defaults: defaults).clientID(for: "Bonjour")
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(MusePendingSend(defaults: defaults).clientID(for: "Bonjour"), first)
    }

    func testEditedTextGetsANewID() {
        let pending = MusePendingSend(defaults: defaults)
        let first = pending.clientID(for: "Bonjour")
        let second = pending.clientID(for: "Bonjour !")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(pending.clientID(for: "Bonjour !"), second)
        // Même affichage, octets différents : c'est un autre texte pour le serveur.
        XCTAssertNotEqual(pending.clientID(for: "caf\u{E9}"), pending.clientID(for: "cafe\u{301}"))
    }

    func testConfirmedSendIsForgotten() {
        let pending = MusePendingSend(defaults: defaults)
        let first = pending.clientID(for: "Bonjour")
        pending.confirm("un autre")
        XCTAssertEqual(pending.clientID(for: "Bonjour"), first)
        pending.confirm(first)
        XCTAssertNotEqual(pending.clientID(for: "Bonjour"), first)
    }

    func testRequestIsVerbatimExceptOuterWhitespace() {
        XCTAssertEqual(MusePendingSend.request(from: " \n Un  deux\n\ttrois **x** 👍  \n"), "Un  deux\n\ttrois **x** 👍")
    }

    func testLengthLimits() {
        XCTAssertFalse(MusePendingSend.isSendable(""))
        XCTAssertTrue(MusePendingSend.isSendable(String(repeating: "a", count: 2000)))
        XCTAssertFalse(MusePendingSend.isSendable(String(repeating: "a", count: 2001)))
        // Un seul caractère affiché, plusieurs points de code.
        XCTAssertFalse(MusePendingSend.isSendable(String(repeating: "👨‍👩‍👧", count: 500)))
    }
}
