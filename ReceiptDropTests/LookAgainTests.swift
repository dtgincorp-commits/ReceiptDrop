import XCTest
@testable import ReceiptDrop

/// "Look Again": which differences are offered, and saving the chosen ones.
final class LookAgainTests: XCTestCase {
    private var category: String!

    override func setUpWithError() throws {
        category = "LookAgainTest_\(UUID().uuidString.prefix(8))"
    }

    override func tearDownWithError() throws {
        for stored in SubmissionStore.loadHistory() where stored.category == category {
            SubmissionStore.removeHistory(stored)
        }
        let fm = FileManager.default
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: docs.appendingPathComponent("Receipts").appendingPathComponent(category))
        }
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroupID) {
            try? fm.removeItem(at: group.appendingPathComponent("Receipts").appendingPathComponent(category))
        }
    }

    private let uberText = """
    Uber
    Trip fare
    ₹282.05
    CGST 2.5%
    ₹7.05
    SGST 2.5%
    ₹7.05
    Total
    ₹309.95
    20 Nov 2026
    GSTIN 07AAACU1234F1Z5 Thanks for riding with Uber today
    """

    private func entry(vendor: String = "Neeraj", amount: String = "7.05", date: String = "2026-11-20",
                       currency: String = "USD", guessed: Bool = false) -> HistoryEntry {
        HistoryEntry(category: category, vendor: vendor, workDate: date, amount: amount,
                     receiptLink: "u.jpg", timestamp: Date(), currencyCode: currency, currencyGuessed: guessed)
    }

    /// The Uber receipt read wrong the first time: the printed text alone
    /// fixes amount, vendor and currency, and leaves the right date alone.
    func testPrintedTextReadingFixesTheUberReceipt() {
        let candidates = ReceiptFieldCandidates(text: uberText)
        let reading = LookAgainService.printedTextReading(uberText, candidates: candidates)
        let changes = LookAgainProposal.changes(from: entry(), to: reading, printedDates: ["2026-11-20"])
        XCTAssertEqual(changes.first { $0.field == .amount }?.new, "309.95")
        XCTAssertEqual(changes.first { $0.field == .currency }?.new, "INR")
        XCTAssertEqual(changes.first { $0.field == .vendor }?.new, "Uber")
        XCTAssertNil(changes.first { $0.field == .date })
    }

    func testNothingOfferedWhenTheSecondReadAgrees() {
        let reading = ExtractedReceipt.build(
            vendor: "Uber", rawWorkDate: "2026-11-20", amount: "309.95", comments: "", rawVendorType: "",
            modelReportedLowConfidence: false, modelReason: "", sourceText: uberText)
        let changes = LookAgainProposal.changes(
            from: entry(vendor: "uber", amount: "309.95", currency: "INR"), to: reading, printedDates: ["2026-11-20"])
        XCTAssertEqual(changes, [])
    }

    /// `build` puts today in when no date is found; that's not a fix.
    func testADateNotPrintedIsNeverOffered() {
        let reading = ExtractedReceipt.build(
            vendor: "Uber", rawWorkDate: "", amount: "309.95", comments: "", rawVendorType: "",
            modelReportedLowConfidence: false, modelReason: "", sourceText: uberText)
        let changes = LookAgainProposal.changes(from: entry(date: "2026-11-18"), to: reading, printedDates: ["2026-11-20"])
        XCTAssertTrue(changes.allSatisfy { $0.field != .date || $0.new == "2026-11-20" })
    }

    /// A model's currency guess with nothing printed doesn't overrule a
    /// currency the user already settled.
    func testUnprintedCurrencyOnlyReplacesAGuess() {
        let text = "Corner Cafe\nTotal 12.50\n11/20/2026\nThank you for visiting our cafe"
        let reading = ExtractedReceipt.build(
            vendor: "Corner Cafe", rawWorkDate: "11/20/2026", amount: "12.50", comments: "", rawVendorType: "",
            modelReportedLowConfidence: false, modelReason: "", sourceText: text, modelCurrency: "EUR")
        XCTAssertFalse(reading.currencyIsPrinted)
        let settled = entry(vendor: "Corner Cafe", amount: "12.50", currency: "USD")
        XCTAssertNil(LookAgainProposal.changes(from: settled, to: reading, printedDates: []).first { $0.field == .currency })
        let guessed = entry(vendor: "Corner Cafe", amount: "12.50", currency: "USD", guessed: true)
        XCTAssertEqual(LookAgainProposal.changes(from: guessed, to: reading, printedDates: [])
            .first { $0.field == .currency }?.new, "EUR")
    }

    /// Kailas coffee bill: Re-process offers ₹95 and fills the missing
    /// type (a "Hotel" in India is a restaurant), but never replaces a type
    /// the user chose.
    func testReprocessFixesTheKailasCoffeeBillAndFillsAMissingType() {
        let text = IndiaReceiptFixtures.kailasCoffeeFlat
        let rows = IndiaReceiptFixtures.kailasCoffeeRows
        var saved = HistoryEntry(category: category, vendor: "KAILAS HOTELS PVT. LTD.", workDate: "2026-11-27",
                                 amount: "90.0", receiptLink: "k.jpg", timestamp: Date(), currencyCode: "INR")
        let model = ExtractedReceipt.build(
            vendor: "KAILAS HOTELS PVT. LTD.", rawWorkDate: "27/11/2026", amount: "90.00", comments: "",
            rawVendorType: "", modelReportedLowConfidence: false, modelReason: "",
            sourceText: text, modelCurrency: "INR", layoutText: rows)
        let changes = LookAgainProposal.changes(from: saved, to: model, printedDates: ["2026-11-27"])
        XCTAssertEqual(changes.first { $0.field == .amount }?.new, "95.00")
        XCTAssertEqual(changes.first { $0.field == .type }?.new, "restaurant")
        XCTAssertNil(changes.first { $0.field == .date })

        saved.vendorType = "travel"
        XCTAssertNil(LookAgainProposal.changes(from: saved, to: model, printedDates: []).first { $0.field == .type })
    }

    /// Only the chosen fields are saved; Comments survive.
    func testApplyingSavesOnlyTheChosenFields() throws {
        try LocalReceiptStore.appendLog(vendor: "Neeraj", workDate: "2026-11-20", amount: "7.05",
                                        comments: "Airport ride", receiptFilename: "u.jpg",
                                        category: category, currency: "USD")
        let saved = entry()
        SubmissionStore.appendHistory(saved)

        try LookAgainService.apply([
            .init(field: .amount, old: "7.05", new: "309.95"),
            .init(field: .currency, old: "USD", new: "INR"),
        ], to: saved)

        let stored = try XCTUnwrap(SubmissionStore.loadHistory().first { $0.category == category })
        XCTAssertEqual(stored.amount, "309.95")
        XCTAssertEqual(stored.currencyCode, "INR")
        XCTAssertEqual(stored.vendor, "Neeraj")
        let fields = try XCTUnwrap(LocalReceiptStore.rowFields(
            category: category, vendor: "Neeraj", workDate: "2026-11-20", amount: "309.95", receiptFilename: "u.jpg"))
        XCTAssertEqual(fields[3], "Airport ride")
        XCTAssertEqual(fields[6], "INR")
    }
}
