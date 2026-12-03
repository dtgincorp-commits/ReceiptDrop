import XCTest
@testable import ReceiptDrop

/// The India receipt notes, pinned on the six Nov 2026 receipts the app read
/// wrong — each test names the receipt and what went wrong.
final class ReceiptCountryProfileTests: XCTestCase {
    private let india = ReceiptCountryProfile.india
    private typealias F = IndiaReceiptFixtures

    private func paid(_ rows: String, _ flat: String, model: Double? = nil) -> Double? {
        india.payable(rows: rows, flat: flat, modelAmount: model)?.value
    }

    func testIndianReceiptsAreRecognisedFromTheirOwnText() {
        for text in [F.kailasFlat, F.bombayClubFlat, F.anardanaFlat, F.silkBazaarFlat, F.apolloFlat, F.kalyanFlat,
                     F.patanjaliFlat] {
            XCTAssertEqual(ReceiptCountryProfile.detect(in: text)?.country, "IN")
        }
        XCTAssertNil(ReceiptCountryProfile.detect(in: "SAFEWAY\nSubtotal 12.00\nTax 1.00\nTotal $13.00"))
    }

    /// Read ₹1,090 (the subtotal): "GRAND TOT: ₹1145" came out as "71145".
    func testKailasGrandTotalWithTheRupeeSignMisreadAsSeven() {
        let reading = india.payable(rows: F.kailasRows, flat: F.kailasFlat, modelAmount: 1090)
        XCTAssertEqual(reading?.value, 1145)
        XCTAssertEqual(reading?.addsUp, true)
    }

    /// Read ₹4,433 ("Bill Total", before GST and service charge).
    func testBombayClubPayableAmountNotBillTotal() {
        XCTAssertEqual(paid(F.bombayClubRows, F.bombayClubFlat, model: 4433), 5120)
    }

    /// Read ₹3,030 ("Sub Total"); "PAY: 3182" has no decimals.
    func testAnardanaWholeRupeePay() {
        XCTAssertEqual(paid(F.anardanaRows, F.anardanaFlat, model: 3030), 3182)
    }

    /// Read ₹14,500 off a handwritten "4500/"; the printed TOTAL says 4500.
    func testSilkBazaarHandwrittenTotal() {
        XCTAssertEqual(paid(F.silkBazaarRows, F.silkBazaarFlat, model: 14500), 4500)
    }

    /// Saved as ₹90 (the coffee). GRAND TOT ₹95 = ₹90 + ₹4.50 GST, rounded,
    /// and OCR read it as "795" with GRAND and TOT on separate lines.
    func testKailasCoffeeRoundedGrandTotal() {
        XCTAssertEqual(paid(F.kailasCoffeeRows, F.kailasCoffeeFlat, model: 90), 95)
        XCTAssertEqual(scan("90", flat: F.kailasCoffeeFlat, rows: F.kailasCoffeeRows).amount, "95.00")
    }

    /// Read ₹190.48 — the taxable value; + ₹9.52 GST = ₹200.00 paid.
    func testApolloTaxableValuePlusGST() {
        XCTAssertEqual(paid(F.apolloRows, F.apolloFlat, model: 190.48), 200)
    }

    /// Read ₹12,000 — the cash handed over (₹59 came back). Not ₹12,570
    /// either: that's the MRP, and ₹629 was saved.
    func testKalyanCashLessRefundAndMRPLessSaved() {
        XCTAssertEqual(paid(F.kalyanRows, F.kalyanFlat, model: 12000), 11941)
    }

    /// Saved as ₹500 — the cash tendered. TOTAL ₹415 (taxable 381.60 + GST
    /// 33.40), ₹85 returned; flat OCR put "415.00" beside "Cash".
    func testPatanjaliTenderedLessReturn() {
        XCTAssertEqual(paid(F.patanjaliRows, F.patanjaliFlat, model: 500), 415)
        let scanned = scan("500", vendor: "Patanjali", flat: F.patanjaliFlat, rows: F.patanjaliRows)
        XCTAssertEqual(scanned.amount, "415.00")
        XCTAssertFalse(scanned.reviewReason.contains("Amount"), scanned.reviewReason)
        XCTAssertEqual(Double(scan("415", flat: F.patanjaliFlat, rows: F.patanjaliRows).amount), 415)
    }

    /// ASI monument ticket: "Total::- Rs. 25" — Rs. instead of ₹, whole
    /// rupees, no GST. The entry fee (20) is not the total.
    func testASITicketWholeRupeeTotal() {
        XCTAssertEqual(ReceiptCountryProfile.detect(in: F.asiTicketFlat)?.country, "IN")
        XCTAssertEqual(paid(F.asiTicketRows, F.asiTicketFlat, model: 20), 25)
        XCTAssertEqual(scan("20", flat: F.asiTicketFlat, rows: F.asiTicketRows).amount, "25.00")
        XCTAssertEqual(scan("", flat: F.asiTicketFlat, rows: F.asiTicketRows).amount, "25.00")
    }

    /// On the iPhone, OCR read the crumpled Kalyan bill a little differently
    /// and the refund/saved figures didn't land beside their labels, so
    /// Re-process offered nothing (and the user picked "TOTALS 11372.86",
    /// the taxable value). The GST summary row still adds up to 11,941.
    func testKalyanFromTheGSTSummaryWhenRefundAndSavedLinesAreUnreadable() {
        let unreadable = ["refund", "saved", "paid", "cash", "total amount"]
        func scramble(_ text: String) -> String {
            text.components(separatedBy: "\n")
                .filter { line in !unreadable.contains { line.lowercased().contains($0) } }
                .joined(separator: "\n")
        }
        XCTAssertEqual(paid(scramble(F.kalyanRows), scramble(F.kalyanFlat), model: 11372.86), 11941)
        XCTAssertEqual(scan("11372.86", flat: scramble(F.kalyanFlat), rows: scramble(F.kalyanRows)).amount, "11941.00")
    }

    func testFiguresIncludeWholeRupeesAndSkipRatesAndDates() {
        XCTAssertEqual(ReceiptCountryProfile.lastFigure(in: "PAY: 3182"), 3182)
        XCTAssertEqual(ReceiptCountryProfile.lastFigure(in: "Payable Amt :  5120. 0"), 5120)
        XCTAssertEqual(ReceiptCountryProfile.lastFigure(in: "CGST @2.5  75.75"), 75.75)
        XCTAssertEqual(ReceiptCountryProfile.lastFigure(in: "Round Off:  -0,12"), -0.12)
        XCTAssertEqual(ReceiptCountryProfile.lastFigure(in: "SGST@2.5 :  4,433.00"), 4433)
        XCTAssertNil(ReceiptCountryProfile.lastFigure(in: "Gst5%"))
    }

    func testAHotelIsARestaurant() {
        XCTAssertEqual(india.vendorTypeHint(forVendor: "KAILAS HOTELS PVT. LTD."), "restaurant")
        XCTAssertEqual(india.vendorTypeHint(forVendor: "APOLLO PHARMACIES LTD"), "medical")
        XCTAssertNil(india.vendorTypeHint(forVendor: "SilkBazaar"))
    }

    // MARK: - Through the scan's checks (what the model said, then the fix)

    private func scan(_ model: String, date: String = "", vendor: String = "X",
                      flat: String, rows: String) -> ExtractedReceipt {
        ExtractedReceipt.build(vendor: vendor, rawWorkDate: date, amount: model, comments: "",
                               rawVendorType: "", modelReportedLowConfidence: false, modelReason: "",
                               sourceText: flat, modelCurrency: "INR", layoutText: rows)
    }

    func testTheScanCorrectsEachIndianReceiptTheModelGotWrong() {
        XCTAssertEqual(scan("1090", flat: F.kailasFlat, rows: F.kailasRows).amount, "1145.00")
        XCTAssertEqual(scan("4433", flat: F.bombayClubFlat, rows: F.bombayClubRows).amount, "5120.00")
        XCTAssertEqual(scan("3030", flat: F.anardanaFlat, rows: F.anardanaRows).amount, "3182.00")
        XCTAssertEqual(scan("14500", flat: F.silkBazaarFlat, rows: F.silkBazaarRows).amount, "4500.00")
        XCTAssertEqual(scan("190.48", flat: F.apolloFlat, rows: F.apolloRows).amount, "200.00")
        XCTAssertEqual(scan("12000", flat: F.kalyanFlat, rows: F.kalyanRows).amount, "11941.00")
    }

    /// When the taxes add up to the corrected figure there's nothing left
    /// to ask about the amount.
    func testACorrectionTheTaxesConfirmIsNotQuestioned() {
        let anardana = scan("3030", date: "2026-11-16", vendor: "Anardana", flat: F.anardanaFlat, rows: F.anardanaRows)
        XCTAssertFalse(anardana.reviewReason.contains("Amount"), anardana.reviewReason)
    }

    func testARightAnswerIsLeftAlone() {
        XCTAssertEqual(scan("5120.00", flat: F.bombayClubFlat, rows: F.bombayClubRows).amount, "5120.00")
    }

    func testKailasHotelsIsFiledAsARestaurant() {
        XCTAssertEqual(scan("1145", vendor: "KAILAS HOTELS PVT. LTD.", flat: F.kailasFlat, rows: F.kailasRows).vendorType,
                       "restaurant")
    }

    // MARK: - Dates are day first in India

    func testAnIndianModelDateIsReadDayFirst() {
        XCTAssertEqual(ExtractedReceipt.dayFirstToISO("27/11/26"), "2026-11-27")
        XCTAssertEqual(ExtractedReceipt.dayFirstToISO("05-11-2026"), "2026-11-05")
        XCTAssertEqual(ExtractedReceipt.dayFirstToISO("5.11.26"), "2026-11-05")
        XCTAssertNil(ExtractedReceipt.dayFirstToISO("Nov 5, 2026"))
    }

    /// "05/11/2026" on an Indian receipt is 5 November, not May 11.
    func testAnAmbiguousPrintedDateIsDayFirstOnAnIndianReceipt() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let indian = ReceiptDateDetector.dates(in: "GSTIN 07AAACU1234F1Z5\nDate: 05/11/2026", dayFirst: true)
        XCTAssertEqual(indian.first.map { calendar.component(.month, from: $0) }, 11)
        let american = ReceiptDateDetector.dates(in: "Date: 05/11/2026")
        XCTAssertEqual(american.first.map { calendar.component(.month, from: $0) }, 5)
    }

    /// SilkBazaar: the handwritten "27/11/26" came out of OCR as "27/11/86"
    /// and was saved as 1986. A 40-year-old date is never a purchase date.
    func testAnImpossiblyOldDateIsNeverSaved() {
        let silk = scan("4500", date: "27/11/86", vendor: "SilkBazaar", flat: F.silkBazaarFlat, rows: F.silkBazaarRows)
        XCTAssertFalse(silk.workDate.hasPrefix("1986"), silk.workDate)
        XCTAssertTrue(silk.needsReview)
    }
}
