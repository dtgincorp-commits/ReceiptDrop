import XCTest
@testable import ReceiptDrop

/// Per-receipt currency: reading it off a receipt, stamping it on save,
/// writing it to the CSV, and keeping totals from adding rupees to dollars.
final class ReceiptCurrencyTests: XCTestCase {

    // MARK: - Reading the currency off the receipt

    func testRupeeSignsAndRsAreDetectedAsINR() {
        XCTAssertEqual(AppCurrency.detectCode(in: "Bombay Canteen\nTotal ₹5,120.00"), "INR")
        XCTAssertEqual(AppCurrency.detectCode(in: "Sub Total Rs. 2,900.00\nGrand Total Rs.3,030"), "INR")
        XCTAssertEqual(AppCurrency.detectCode(in: "Amount payable INR 3030.00"), "INR")
    }

    /// "$" alone is several countries' dollar — left to the model or the
    /// user's setting rather than guessed as US.
    func testABareDollarSignIsNotAnAnswer() {
        XCTAssertNil(AppCurrency.detectCode(in: "COSTCO GAS\nTotal $86.27"))
        XCTAssertNil(AppCurrency.detectCode(in: "no money here"))
    }

    func testOtherUnambiguousCurrenciesAreDetected() {
        XCTAssertEqual(AppCurrency.detectCode(in: "Gesamt 12,50 €"), "EUR")
        XCTAssertEqual(AppCurrency.detectCode(in: "Total £8.40"), "GBP")
        XCTAssertEqual(AppCurrency.detectCode(in: "Total CA$14.00"), "CAD")
    }

    /// A word ending in "rs" before a number ("Mrs. 5", "Hrs 2") isn't rupees.
    func testRsInsideAWordIsNotRupees() {
        XCTAssertNil(AppCurrency.detectCode(in: "Mrs. 5 Main St\nHrs 2"))
    }

    /// One stray symbol mustn't outvote a receipt full of another currency.
    func testTheMostFrequentCurrencyWins() {
        let text = "Rs. 100.00\nRs. 200.00\nRs. 300.00\nCard issued in € zone"
        XCTAssertEqual(AppCurrency.detectCode(in: text), "INR")
    }

    func testModelAnswersAreNormalizedToCodes() {
        XCTAssertEqual(AppCurrency.normalizedCode("inr"), "INR")
        XCTAssertEqual(AppCurrency.normalizedCode(" ₹ "), "INR")
        XCTAssertEqual(AppCurrency.normalizedCode("Rs."), "INR")
        XCTAssertEqual(AppCurrency.normalizedCode("EUR"), "EUR")
        XCTAssertNil(AppCurrency.normalizedCode(""))
        XCTAssertNil(AppCurrency.normalizedCode("dollars-ish"))
    }

    // MARK: - Which answer wins

    func testPrintedCurrencyBeatsTheModel() {
        XCTAssertEqual(ExtractedReceipt.resolveCurrency(modelCurrency: "USD", sourceText: "Total Rs. 5,120.00"), "INR")
    }

    func testModelAnswerIsUsedWhenTheTextDoesNotSay() {
        XCTAssertEqual(ExtractedReceipt.resolveCurrency(modelCurrency: "INR", sourceText: nil), "INR")
        XCTAssertEqual(ExtractedReceipt.resolveCurrency(modelCurrency: "inr", sourceText: "Total $40.00"), "INR")
    }

    func testNothingKnownLeavesItEmptyForTheSaveToStamp() {
        XCTAssertEqual(ExtractedReceipt.resolveCurrency(modelCurrency: "", sourceText: "Total $40.00"), "")
        XCTAssertEqual(SubmissionPipeline.stampedCurrency(""), AppCurrency.current.resolvedCode)
        XCTAssertEqual(SubmissionPipeline.stampedCurrency("INR"), "INR")
    }

    func testBuildCarriesTheCurrencyThrough() {
        let receipt = ExtractedReceipt.build(
            vendor: "Bombay Canteen", rawWorkDate: "2026-11-18", amount: "5120.00", comments: "",
            rawVendorType: "restaurant", modelReportedLowConfidence: false, modelReason: "",
            modelCurrency: "INR")
        XCTAssertEqual(receipt.currency, "INR")
    }

    // MARK: - Stored receipts

    func testOldHistoryWithoutACurrencyStillDecodesAndFallsBack() throws {
        let json = #"{"category":"C","vendor":"V","workDate":"2026-01-01","amount":"5.00","receiptLink":"x.jpg","timestamp":0}"#
        let entry = try JSONDecoder().decode(HistoryEntry.self, from: Data(json.utf8))
        XCTAssertEqual(entry.currencyCode, "")
        XCTAssertEqual(entry.displayCurrencyCode(fallback: .gbp), "GBP")
    }

    func testAReceiptKeepsItsOwnCurrencyWhateverTheSetting() throws {
        let entry = HistoryEntry(category: "C", vendor: "V", workDate: "2026-11-18", amount: "5120.00",
                                 receiptLink: "x.jpg", timestamp: Date(), currencyCode: "INR")
        XCTAssertEqual(entry.displayCurrencyCode(fallback: .usd), "INR")
        let decoded = try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(decoded.currencyCode, "INR")
    }

    // MARK: - Insights

    private func entry(_ amount: String, _ currency: String) -> HistoryEntry {
        HistoryEntry(category: "TRIP", vendor: "V", workDate: LocalReceiptStore.todayString(), amount: amount,
                     receiptLink: "x.jpg", timestamp: Date(), currencyCode: currency)
    }

    func testInsightsTotalsOnlyAddUpTheHomeCurrency() {
        let digest = SpendingInsightsService.buildDigest(from: [
            entry("100.00", "USD"), entry("5120.00", "INR"), entry("3030.00", "INR"), entry("20.00", ""),
        ], homeCurrency: "USD")

        XCTAssertEqual(digest.currentMonthTotal, 120.00, accuracy: 0.001)
        XCTAssertEqual(digest.otherCurrencies.count, 1)
        XCTAssertEqual(digest.otherCurrencies.first?.label, "INR")
        XCTAssertEqual(digest.otherCurrencies.first?.total ?? 0, 8150.00, accuracy: 0.001)
        XCTAssertEqual(digest.otherCurrencies.first?.count, 2)
    }

    // MARK: - CSV

    private var category: String!

    override func setUpWithError() throws {
        category = "CurrencyTest_\(UUID().uuidString.prefix(8))"
    }

    override func tearDownWithError() throws {
        let fm = FileManager.default
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: docs.appendingPathComponent("Receipts").appendingPathComponent(category))
        }
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroupID) {
            try? fm.removeItem(at: group.appendingPathComponent("Receipts").appendingPathComponent(category))
        }
    }

    func testAppendLogWritesTheCurrencyAsTheLastColumn() throws {
        try LocalReceiptStore.appendLog(vendor: "Bombay Canteen", workDate: "2026-11-18", amount: "5120.00",
                                        comments: "", receiptFilename: "a.jpg", category: category,
                                        currency: "INR")
        let fields = try XCTUnwrap(LocalReceiptStore.rowFields(
            category: category, vendor: "Bombay Canteen", workDate: "2026-11-18",
            amount: "5120.00", receiptFilename: "a.jpg"))
        XCTAssertEqual(fields.count, AppConstants.sheetHeader.count)
        XCTAssertEqual(AppConstants.sheetHeader[6], "Currency")
        XCTAssertEqual(fields[6], "INR")
        // Converted later, once a rate is fetched.
        XCTAssertEqual(fields[7], "")
        XCTAssertEqual(fields[8], "")
        XCTAssertEqual(AppConstants.sheetHeader[9], "Exchange_Rate")
        XCTAssertEqual(fields[9], "")
        XCTAssertEqual(fields[10], "")
    }

    /// An existing log keeps its rows but gets the Currency header the
    /// moment a row with a currency is added to it.
    func testALegacyLogGetsTheCurrencyHeaderWhenARowIsAdded() throws {
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let folder = docs.appendingPathComponent("Receipts").appendingPathComponent(category)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let csvURL = folder.appendingPathComponent("\(category!)_log.csv")
        let legacy = AppConstants.legacySheetHeader.joined(separator: ",") + "\n"
            + "Old Vendor,2026-01-01,10.00,,old.jpg,2026-01-01\n"
        try legacy.write(to: csvURL, atomically: true, encoding: .utf8)

        try LocalReceiptStore.mergeCSVRows(
            category: category,
            csvText: AppConstants.sheetHeader.joined(separator: ",") + "\n"
                + "New Vendor,2026-11-18,5120.00,,new.jpg,2026-11-18,INR\n")

        let lines = try String(contentsOf: csvURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(String(lines[0]), AppConstants.sheetHeader.joined(separator: ","))
        XCTAssertEqual(String(lines[1]), "Old Vendor,2026-01-01,10.00,,old.jpg,2026-01-01")
        XCTAssertEqual(String(lines[2]), "New Vendor,2026-11-18,5120.00,,new.jpg,2026-11-18,INR")
    }
}
