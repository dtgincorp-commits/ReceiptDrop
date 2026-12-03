import XCTest
@testable import ReceiptDrop

/// Receipts saved without a currency get the one they've been shown in,
/// so changing the home currency later can't relabel $13.09 as ₹13.09.
final class CurrencyPinTests: XCTestCase {
    private let category = "CurrencyPin_\(UUID().uuidString.prefix(6))"

    override func tearDown() {
        for entry in SubmissionStore.loadHistory() where entry.category == category {
            SubmissionStore.removeHistory(entry)
        }
    }

    func testOldReceiptsKeepTheCurrencyTheyWereShownIn() throws {
        // Saved the old way, straight into history with no currency.
        var old = HistoryEntry(category: category, vendor: "Chipotle", workDate: "2026-10-30", amount: "13.09",
                               receiptLink: "c.jpg", timestamp: Date())
        old.currencyCode = ""
        let india = HistoryEntry(category: category, vendor: "Patanjali", workDate: "2026-12-01", amount: "415",
                                 receiptLink: "p.jpg", timestamp: Date(), currencyCode: "INR")
        var items = SubmissionStore.loadHistory()
        items.insert(contentsOf: [old, india], at: 0)
        UserDefaults(suiteName: AppConstants.appGroupID)!
            .set(try JSONEncoder().encode(items), forKey: AppConstants.DefaultsKeys.history)

        XCTAssertGreaterThanOrEqual(SubmissionStore.pinMissingCurrencies(to: "USD"), 1)
        let saved = SubmissionStore.loadHistory().filter { $0.category == category }
        XCTAssertEqual(saved.first { $0.vendor == "Chipotle" }?.currencyCode, "USD")
        XCTAssertEqual(saved.first { $0.vendor == "Patanjali" }?.currencyCode, "INR", "a saved currency is never changed")

        // Now the home currency changes: the old receipt stays in dollars.
        XCTAssertEqual(saved.first { $0.vendor == "Chipotle" }?.displayCurrencyCode(fallback: .inr), "USD")
        XCTAssertEqual(SubmissionStore.pinMissingCurrencies(to: "INR"), 0, "nothing left to fill")
    }

    func testANewReceiptIsAlwaysSavedWithACurrency() {
        var entry = HistoryEntry(category: category, vendor: "Cafe", workDate: "2026-12-03", amount: "4.50",
                                 receiptLink: "x.jpg", timestamp: Date())
        entry.currencyCode = ""
        SubmissionStore.appendHistory(entry)
        let saved = SubmissionStore.loadHistory().first { $0.category == category }
        XCTAssertEqual(saved?.currencyCode, AppCurrency.current.resolvedCode)
    }
}
