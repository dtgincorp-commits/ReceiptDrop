import XCTest
@testable import ReceiptDrop

/// Leaving a category out of the All total: remembered, case-insensitive,
/// and undone cleanly.
final class CategoryTotalTests: XCTestCase {
    private let store = CategoryStore.shared
    private let category = "TOTALTEST_\(UUID().uuidString.prefix(6))"

    override func tearDown() {
        store.setLeftOutOfTotal(false, for: category)
        store.remove(named: category)
    }

    func testLeavingOutAndIncludingAgain() {
        store.add(category)
        XCTAssertFalse(store.isLeftOutOfTotal(category))
        store.setLeftOutOfTotal(true, for: category)
        XCTAssertTrue(store.isLeftOutOfTotal(category.lowercased()), "receipts may carry the name in another case")
        let saved = UserDefaults(suiteName: AppConstants.appGroupID)?
            .stringArray(forKey: AppConstants.DefaultsKeys.categoriesLeftOutOfTotal) ?? []
        XCTAssertTrue(saved.contains(category))
        store.setLeftOutOfTotal(false, for: category)
        XCTAssertFalse(store.isLeftOutOfTotal(category))
    }

    func testDeletingACategoryForgetsTheSetting() {
        store.add(category)
        store.setLeftOutOfTotal(true, for: category)
        store.remove(named: category)
        XCTAssertFalse(store.isLeftOutOfTotal(category))
    }

    func testThreeWaysToShowACategoryUnderAll() {
        store.add(category)
        XCTAssertEqual(store.allViewMode(for: category), .showAndCount)
        store.setAllViewMode(.showOnly, for: category)
        XCTAssertTrue(store.isLeftOutOfTotal(category))
        XCTAssertFalse(store.isHiddenFromAll(category))
        store.setAllViewMode(.hide, for: category)
        XCTAssertTrue(store.isHiddenFromAll(category.lowercased()))
        XCTAssertTrue(store.isLeftOutOfTotal(category), "hidden is never counted")
        store.setAllViewMode(.showAndCount, for: category)
        XCTAssertFalse(store.isHiddenFromAll(category))
        XCTAssertFalse(store.isLeftOutOfTotal(category))

        store.setAllViewMode(.hide, for: category)
        store.remove(named: category)
        XCTAssertFalse(store.isHiddenFromAll(category))
    }
}
