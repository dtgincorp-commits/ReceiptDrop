import XCTest
@testable import ReceiptDrop

/// Travel-aware currency: reading clues an OCR'd receipt keeps when it loses
/// the ₹ sign, asking when a receipt scanned abroad doesn't say, and
/// converting foreign receipts so totals add like with like.
final class TravelCurrencyTests: XCTestCase {

    // MARK: - Clues besides the symbol

    /// Apple's OCR reads "₹295.25" as "$295.25", so on an Indian bill the
    /// tax lines are often what's left to go on.
    func testIndianTaxLinesAndPhoneNumbersMeanRupees() {
        XCTAssertEqual(AppCurrency.detectCode(in: "Trip Charge $295.25\nCGST 2.5% $7.38\nSGST 2.5% $7.38"), "INR")
        XCTAssertEqual(AppCurrency.detectCode(in: "GSTIN: 07AAACB1234F1Z5\nTotal 2309.95"), "INR")
        XCTAssertEqual(AppCurrency.detectCode(in: "Call +91 98100 12345\nTotal $40.00"), "INR")
        XCTAssertEqual(AppCurrency.detectCode(in: "Subtotal 40.00\nHST 13% 5.20"), "CAD")
    }

    /// Australia, Singapore and Canada charge a GST too.
    func testGSTAloneIsNotIndia() {
        XCTAssertNil(AppCurrency.detectCode(in: "Total $40.00 incl. GST"))
    }

    // MARK: - Where the phone is

    func testTimeZoneNamesMapToOneCountry() {
        XCTAssertEqual(TimeZoneCountry.countryCode(forZone: "Asia/Kolkata"), "IN")
        XCTAssertEqual(TimeZoneCountry.countryCode(forZone: "Asia/Calcutta"), "IN")
        // Same hours as New York, different country.
        XCTAssertEqual(TimeZoneCountry.countryCode(forZone: "America/Toronto"), "CA")
        XCTAssertEqual(TimeZoneCountry.countryCode(forZone: "America/New_York"), "US")
        XCTAssertNil(TimeZoneCountry.countryCode(forZone: "GMT"))
    }

    func testCountriesMapToTheirCurrency() {
        XCTAssertEqual(TravelCurrency.currency(forCountry: "IN"), "INR")
        XCTAssertEqual(TravelCurrency.currency(forCountry: "CA"), "CAD")
        XCTAssertEqual(TravelCurrency.currency(forCountry: "FR"), "EUR")
    }

    // MARK: - When to ask

    private func decide(_ detected: String, printed: Bool = false, local: String?,
                        trip: String? = nil) -> TravelCurrency.Decision {
        TravelCurrency.decide(detected: detected, printed: printed, home: "USD", local: local, tripChoice: trip)
    }

    func testPrintedCurrencyIsNeverAskedAbout() {
        XCTAssertEqual(decide("INR", printed: true, local: "INR"), .init(code: "INR", guessed: false))
        XCTAssertEqual(decide("INR", printed: true, local: "USD"), .init(code: "INR", guessed: false))
        XCTAssertEqual(decide("EUR", printed: true, local: "INR"), .init(code: "EUR", guessed: false))
    }

    func testAtHomeNothingIsAsked() {
        XCTAssertEqual(decide("", local: "USD"), .init(code: "USD", guessed: false))
        XCTAssertEqual(decide("USD", local: "USD"), .init(code: "USD", guessed: false))
        // A trip receipt scanned after getting home, read from the image.
        XCTAssertEqual(decide("INR", local: "USD"), .init(code: "INR", guessed: false))
        // A time zone with no country behaves like home.
        XCTAssertEqual(decide("", local: nil), .init(code: "USD", guessed: false))
    }

    func testAbroadAnUnclearReceiptIsGuessedLocalAndAsked() {
        XCTAssertEqual(decide("", local: "INR"), .init(code: "INR", guessed: true))
    }

    func testAbroadTheModelAgreeingWithTheLocalCurrencyIsNotAsked() {
        XCTAssertEqual(decide("INR", local: "INR"), .init(code: "INR", guessed: false))
    }

    /// The Uber case: OCR turned ₹ into $, the model said USD, the phone
    /// is in India — the two disagree, so ask.
    func testAbroadTheModelDisagreeingWithTheLocalCurrencyIsAsked() {
        XCTAssertEqual(decide("USD", local: "INR"), .init(code: "USD", guessed: true))
    }

    func testTheTripAnswerSettlesLaterUnclearReceipts() {
        XCTAssertEqual(decide("", local: "INR", trip: "INR"), .init(code: "INR", guessed: false))
        XCTAssertEqual(decide("", local: "INR", trip: "USD"), .init(code: "USD", guessed: false))
        XCTAssertEqual(decide("USD", local: "INR", trip: "USD"), .init(code: "USD", guessed: false))
        // A model answer the trip choice doesn't cover is still asked.
        XCTAssertEqual(decide("USD", local: "INR", trip: "INR"), .init(code: "USD", guessed: true))
    }

    func testTheTripAnswerIsRememberedPerCountry() {
        defer { TravelCurrency.forgetChoice() }
        TravelCurrency.remember("INR", forCountry: "IN")
        XCTAssertEqual(TravelCurrency.rememberedChoice(forCountry: "IN"), "INR")
        XCTAssertNil(TravelCurrency.rememberedChoice(forCountry: "TH"))
    }

    // MARK: - Totals

    private func entry(_ amount: String, _ currency: String, converted: String = "",
                       to code: String = "", actual: Bool = false, guessed: Bool = false) -> HistoryEntry {
        var entry = HistoryEntry(category: "TRIP", vendor: "V", workDate: LocalReceiptStore.todayString(),
                                 amount: amount, receiptLink: "x.jpg", timestamp: Date(),
                                 currencyCode: currency, currencyGuessed: guessed)
        entry.convertedAmount = converted
        entry.convertedCode = code
        entry.convertedIsActual = actual
        if !converted.isEmpty, !actual {
            entry.exchangeRate = "0.012"
            entry.rateDate = entry.workDate
        }
        return entry
    }

    func testConvertedReceiptsCountAndUnconvertedOnesAreKeptApart() {
        let total = HomeCurrencyTotal([
            entry("100.00", "USD"),
            entry("5120.00", "INR", converted: "61.40", to: "USD"),
            entry("1000.00", "INR"),
            entry("20.00", ""),
        ], home: "USD", fallback: .usd)

        XCTAssertEqual(total.total, 181.40, accuracy: 0.001)
        XCTAssertEqual(total.convertedFrom["INR"] ?? 0, 5120, accuracy: 0.001)
        XCTAssertEqual(total.unconverted["INR"] ?? 0, 1000, accuracy: 0.001)
        XCTAssertTrue(total.isEstimate)
    }

    func testAnActualChargeIsNotAnEstimate() {
        let total = HomeCurrencyTotal([entry("5120.00", "INR", converted: "62.10", to: "USD", actual: true)],
                                      home: "USD", fallback: .usd)
        XCTAssertEqual(total.total, 62.10, accuracy: 0.001)
        XCTAssertFalse(total.isEstimate)
    }

    /// A conversion made when home was another currency doesn't count.
    func testAConversionForAnOldHomeCurrencyIsRedone() {
        let stale = entry("5120.00", "INR", converted: "56.00", to: "EUR")
        XCTAssertNil(stale.amount(in: "USD", fallback: .usd))
        XCTAssertTrue(stale.needsConversion(to: "USD"))
    }

    func testAGuessedCurrencyIsNotConvertedUntilConfirmed() {
        XCTAssertFalse(entry("309.95", "INR", guessed: true).needsConversion(to: "USD"))
        XCTAssertTrue(entry("309.95", "INR").needsConversion(to: "USD"))
        XCTAssertFalse(entry("40.00", "USD").needsConversion(to: "USD"))
    }

    func testInsightsCountConvertedReceiptsInTheTotals() {
        let digest = SpendingInsightsService.buildDigest(from: [
            entry("100.00", "USD"),
            entry("5120.00", "INR", converted: "61.40", to: "USD"),
            entry("1000.00", "INR"),
        ], homeCurrency: "USD")

        XCTAssertEqual(digest.currentMonthTotal, 161.40, accuracy: 0.001)
        XCTAssertEqual(digest.convertedCount, 1)
        XCTAssertEqual(digest.otherCurrencies.first?.label, "INR")
        XCTAssertEqual(digest.otherCurrencies.first?.total ?? 0, 1000, accuracy: 0.001)
    }

    // MARK: - Editing

    func testAnEditKeepsTheConversionOnlyIfNothingItDependsOnChanged() {
        let old = entry("5120.00", "INR", converted: "61.40", to: "USD")
        let kept = SubmissionPipeline.conversionAfterEdit(
            old: old, newAmount: "5120.00", newWorkDate: old.workDate, newCurrency: "INR", typedConvertedAmount: nil)
        XCTAssertEqual(kept.amount, "61.40")

        let cleared = SubmissionPipeline.conversionAfterEdit(
            old: old, newAmount: "5200.00", newWorkDate: old.workDate, newCurrency: "INR", typedConvertedAmount: nil)
        XCTAssertEqual(cleared.amount, "")
    }

    func testATypedChargeWinsAndIsMarkedActual() {
        let old = entry("5120.00", "INR", converted: "61.40", to: "USD")
        let typed = SubmissionPipeline.conversionAfterEdit(
            old: old, newAmount: "5120.00", newWorkDate: old.workDate, newCurrency: "INR",
            typedConvertedAmount: "62.1")
        XCTAssertEqual(typed.amount, "62.10")
        XCTAssertTrue(typed.isActual)
    }

    // MARK: - Rates

    func testParsesTheRateService() throws {
        let json = #"{"amount":1.0,"base":"INR","date":"2026-11-20","rates":{"USD":0.01079}}"#
        XCTAssertEqual(try CurrencyConversionService.parseRate(Data(json.utf8), to: "USD"), 0.01079, accuracy: 1e-9)
        XCTAssertThrowsError(try CurrencyConversionService.parseRate(Data(#"{"message":"not found"}"#.utf8), to: "USD"))
    }

    func testTheSameCurrencyNeedsNoRequest() async throws {
        let rate = try await CurrencyConversionService.rate(from: "USD", to: "USD", on: "2026-11-20")
        XCTAssertEqual(rate.rate, 1)
    }

    // MARK: - Rate kept with the receipt

    /// A Saturday asks for Saturday and gets Friday's rate — the date
    /// saved is the one the service says it published.
    func testTheRateKeepsTheDateItWasPublishedFor() throws {
        let json = #"{"amount":1.0,"base":"INR","date":"2026-11-20","rates":{"USD":0.01079}}"#
        let quote = try CurrencyConversionService.parseQuote(Data(json.utf8), to: "USD")
        XCTAssertEqual(quote, .init(rate: 0.01079, date: "2026-11-20"))
    }

    func testRatesAreWrittenWithoutExponents() {
        XCTAssertEqual(HistoryEntry.rateString(0.01079), "0.01079")
        XCTAssertEqual(HistoryEntry.rateString(83.123456789), "83.1235")
        XCTAssertEqual(HistoryEntry.rateString(0.0000617), "0.0000617")
    }

    /// A typed charge records the rate it implies, and no published date.
    func testATypedChargeRecordsTheRateItImplies() {
        let old = entry("5000.00", "INR", converted: "60.00", to: "USD")
        let typed = SubmissionPipeline.conversionAfterEdit(
            old: old, newAmount: "5000.00", newWorkDate: old.workDate, newCurrency: "INR",
            typedConvertedAmount: "62.50")
        XCTAssertEqual(typed.rate, "0.0125")
        XCTAssertEqual(typed.rateDate, "")
    }

    /// Receipts converted before the rate was kept are converted once more
    /// to record it; a typed charge is left alone.
    func testOldConversionsWithoutARateAreRedoneOnce() {
        var old = entry("5120.00", "INR", converted: "61.40", to: "USD")
        old.exchangeRate = ""
        old.rateDate = ""
        XCTAssertTrue(old.needsConversion(to: "USD"))
        XCTAssertFalse(entry("5120.00", "INR", converted: "61.40", to: "USD").needsConversion(to: "USD"))
        XCTAssertFalse(entry("5120.00", "INR", converted: "62.00", to: "USD", actual: true).needsConversion(to: "USD"))
    }

    // MARK: - Saved state

    private var category: String!

    override func setUpWithError() throws {
        category = "TravelTest_\(UUID().uuidString.prefix(8))"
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

    /// Answering "Which currency is this?" fixes the receipt and its CSV
    /// row in place, Comments untouched.
    func testConfirmingACurrencyUpdatesHistoryAndTheCSVRow() throws {
        try LocalReceiptStore.appendLog(vendor: "Uber", workDate: "2026-11-24", amount: "309.95",
                                        comments: "Ride to Connaught Place", receiptFilename: "u.jpg",
                                        category: category, currency: "USD")
        let saved = HistoryEntry(category: category, vendor: "Uber", workDate: "2026-11-24", amount: "309.95",
                                 receiptLink: "u.jpg", timestamp: Date(), currencyCode: "USD", currencyGuessed: true)
        SubmissionStore.appendHistory(saved)

        SubmissionPipeline.confirmCurrency(saved, code: "INR", rememberForTrip: false)

        let stored = try XCTUnwrap(SubmissionStore.loadHistory().first { $0.id == saved.id })
        XCTAssertEqual(stored.currencyCode, "INR")
        XCTAssertFalse(stored.currencyGuessed)
        let fields = try XCTUnwrap(LocalReceiptStore.rowFields(
            category: category, vendor: "Uber", workDate: "2026-11-24", amount: "309.95", receiptFilename: "u.jpg"))
        XCTAssertEqual(fields[3], "Ride to Connaught Place")
        XCTAssertEqual(fields[6], "INR")
    }

    /// A log written with the 7-column header gets the converted columns'
    /// names the next time a row is updated.
    func testASevenColumnLogGetsTheConvertedHeaders() throws {
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let folder = docs.appendingPathComponent("Receipts").appendingPathComponent(category)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let csvURL = folder.appendingPathComponent("\(category!)_log.csv")
        try (AppConstants.sheetHeader.prefix(7).joined(separator: ",") + "\n"
             + "Bombay Canteen,2026-11-18,5120.00,,b.jpg,2026-11-18,INR\n")
            .write(to: csvURL, atomically: true, encoding: .utf8)

        try LocalReceiptStore.updateRowCurrency(
            category: category, vendor: "Bombay Canteen", workDate: "2026-11-18", amount: "5120.00",
            receiptFilename: "b.jpg", currency: "INR", convertedAmount: "61.40", convertedCode: "USD",
            exchangeRate: "0.01199", rateDate: "2026-11-18")

        let lines = try String(contentsOf: csvURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(String(lines[0]), AppConstants.sheetHeader.joined(separator: ","))
        XCTAssertEqual(String(lines[1]), "Bombay Canteen,2026-11-18,5120.00,,b.jpg,2026-11-18,INR,61.40,USD,0.01199,2026-11-18")
    }

    /// A log from build 3 (nine columns) gets the rate columns too.
    func testANineColumnLogGetsTheRateHeaders() throws {
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let folder = docs.appendingPathComponent("Receipts").appendingPathComponent(category)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let csvURL = folder.appendingPathComponent("\(category!)_log.csv")
        try (AppConstants.sheetHeader.prefix(9).joined(separator: ",") + "\n"
             + "Bombay Canteen,2026-11-18,5120.00,,b.jpg,2026-11-18,INR,61.40,USD\n")
            .write(to: csvURL, atomically: true, encoding: .utf8)

        try LocalReceiptStore.updateRowCurrency(
            category: category, vendor: "Bombay Canteen", workDate: "2026-11-18", amount: "5120.00",
            receiptFilename: "b.jpg", currency: "INR", convertedAmount: "61.40", convertedCode: "USD",
            exchangeRate: "0.01199", rateDate: "2026-11-18")

        let lines = try String(contentsOf: csvURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(String(lines[0]), AppConstants.sheetHeader.joined(separator: ","))
        XCTAssertEqual(String(lines[1]).components(separatedBy: ",").suffix(2), ["0.01199", "2026-11-18"])
    }
}
