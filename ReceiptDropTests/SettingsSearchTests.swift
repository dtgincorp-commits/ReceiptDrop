import XCTest
@testable import ReceiptDrop

/// Settings search finds rows by their name and by everyday words.
final class SettingsSearchTests: XCTestCase {
    private func find(_ query: String) -> [SettingsSearchRow] { SettingsSearchRow.matching(query) }

    func testFindsRowsByTitle() {
        XCTAssertEqual(find("categories"), [.categories])
        XCTAssertEqual(find("RESTORE purch"), [.restore])
    }

    func testFindsRowsByEverydayWords() {
        XCTAssertEqual(find("dark"), [.appearance])
        XCTAssertEqual(find("rupee"), [.currency])
        XCTAssertEqual(find("trash"), [.recentlyDeleted])
        XCTAssertTrue(find("cancel").contains(.manageSubscription))
        XCTAssertTrue(find("backup").contains(.backup))
        XCTAssertTrue(find("email").contains(.contact))
    }

    func testEveryWordMustMatch() {
        XCTAssertEqual(find("dark mode"), [.appearance])
        XCTAssertEqual(find("dark rupee"), [])
    }

    func testEmptyOrUnknownQueryFindsNothing() {
        XCTAssertEqual(find(""), [])
        XCTAssertEqual(find("   "), [])
        XCTAssertEqual(find("zzzz"), [])
    }

    func testOnlyOffersRowsTheUserHas() {
        let freeUserRows = SettingsSearchRow.allCases.filter { $0 != .manageSubscription }
        XCTAssertFalse(SettingsSearchRow.matching("subscription", in: freeUserRows).contains(.manageSubscription))
        XCTAssertTrue(SettingsSearchRow.matching("subscription", in: freeUserRows).contains(.subscribe))
    }
}
