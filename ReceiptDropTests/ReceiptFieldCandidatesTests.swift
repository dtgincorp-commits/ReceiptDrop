import XCTest
@testable import ReceiptDrop

/// `ReceiptFieldCandidates` — the "what's printed on the receipt" choices the
/// Edit screen offers as one-tap fixes. Run against OCR-shaped text.
final class ReceiptFieldCandidatesTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func day(_ raw: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: raw)!
    }

    func testRestaurantReceiptPutsGrandTotalFirstThenSubtotalThenTax() {
        let text = """
        THE STEAKHOUSE
        Ribeye Steak            89.00
        House Salad              9.50
        Subtotal                98.50
        Tax                      8.62
        Total                   107.12
        """
        let amounts = ReceiptFieldCandidates.amounts(in: text)
        XCTAssertEqual(amounts.first, .init(value: "107.12", label: "Total"))
        XCTAssertEqual(amounts.map(\.value), ["107.12", "98.50", "8.62", "89.00", "9.50"])
        XCTAssertEqual(amounts[1].label, "Subtotal")
        XCTAssertEqual(amounts[2].label, "Tax")
    }

    /// The Uber case: rupees, GST lines, and OCR putting "Total" on its own
    /// line above the number.
    func testIndianReceiptWithSplitTotalLineAndGST() {
        let text = """
        Uber
        Trip fare
        ₹282.05
        CGST 2.5%
        ₹7.05
        SGST 2.5%
        ₹7.05
        Total
        ₹309.95
        GSTIN 07AAACU1234F1Z5
        """
        let candidates = ReceiptFieldCandidates(text: text, now: day("2026-12-01"), calendar: calendar)
        XCTAssertEqual(candidates.amounts.first, .init(value: "309.95", label: "Total"))
        XCTAssertEqual(candidates.amounts.first(where: { $0.value == "282.05" })?.label, "Trip fare")
        XCTAssertEqual(candidates.currency, "INR")
        // The duplicate ₹7.05 appears once.
        XCTAssertEqual(candidates.amounts.filter { $0.value == "7.05" }.count, 1)
    }

    func testTipSuggestionRowsAreNotOffered() {
        let text = """
        Subtotal   40.00
        Tax         3.50
        Total      43.50
        Suggested tip:
        18%  $7.83  $51.33
        20%  $8.70  $52.20
        """
        let values = ReceiptFieldCandidates.amounts(in: text).map(\.value)
        XCTAssertEqual(values.first, "43.50")
        XCTAssertFalse(values.contains("52.20"))
        XCTAssertFalse(values.contains("8.70"))
    }

    func testLoyaltyLinesAreNotOffered() {
        let text = """
        HOME STORE
        Total   $54.20
        PRO XTRA SPEND 07/08: $1,040.81
        """
        let values = ReceiptFieldCandidates.amounts(in: text).map(\.value)
        XCTAssertEqual(values, ["54.20"])
    }

    func testAmountListIsCapped() {
        let text = (1...12).map { "Item \($0)   \($0).99" }.joined(separator: "\n")
        XCTAssertEqual(ReceiptFieldCandidates.amounts(in: text).count, ReceiptFieldCandidates.maxAmounts)
    }

    func testLabelRanks() {
        XCTAssertEqual(ReceiptFieldCandidates.rank(ofLabel: "Grand Total"), 1)
        XCTAssertEqual(ReceiptFieldCandidates.rank(ofLabel: "Amount Paid"), 1)
        XCTAssertEqual(ReceiptFieldCandidates.rank(ofLabel: "Sub Total"), 2)
        XCTAssertEqual(ReceiptFieldCandidates.rank(ofLabel: "IGST 18%"), 3)
        XCTAssertEqual(ReceiptFieldCandidates.rank(ofLabel: "Masala Dosa"), 4)
    }

    func testLabelFallsBackToPreviousLineOnlyWhenItHasNoAmount() {
        XCTAssertEqual(ReceiptFieldCandidates.label(for: "₹309.95", previous: "Total"), "Total")
        XCTAssertEqual(ReceiptFieldCandidates.label(for: "₹7.05", previous: "₹282.05"), "")
        XCTAssertEqual(ReceiptFieldCandidates.label(for: "Total Rs. 309.95", previous: nil), "Total")
    }

    /// OCR reading labels and numbers as two columns must not pin "TOTAL"
    /// on the subtotal.
    func testColumnWiseOCRLeavesNumbersUnlabeledInsteadOfMislabeled() {
        let text = """
        Riverbend Hardware & Supply
        Subtotal
        Tax (7%)
        TOTAL
        27.74
        1.94
        29.68
        """
        let amounts = ReceiptFieldCandidates.amounts(in: text)
        XCTAssertEqual(amounts.first?.value, "29.68")
        XCTAssertNotEqual(amounts.first(where: { $0.value == "27.74" })?.label, "TOTAL")
    }

    func testReceiptFieldsAreNotVendorChoices() {
        XCTAssertFalse(ReceiptFieldCandidates.looksLikeName("Register: 2"))
        XCTAssertTrue(ReceiptFieldCandidates.looksLikeName("Riverbend Hardware & Supply"))
    }

    func testLongLabelIsClipped() {
        let label = ReceiptFieldCandidates.label(for: "Chicken Tikka Masala Family Size Combo  24.00", previous: nil)
        XCTAssertEqual(label.count, ReceiptFieldCandidates.maxLabelLength)
        XCTAssertTrue(label.hasSuffix("…"))
    }

    func testDatesLeaveOutFutureAndAncientDatesNewestFirst() {
        let text = """
        Order date 11/20/2026
        Visit 11/02/2026
        Next service 03/15/2027
        Since 01/01/1990
        """
        let dates = ReceiptFieldCandidates.dates(in: text, now: day("2026-12-01"), calendar: calendar)
        XCTAssertEqual(dates, ["2026-11-20", "2026-11-02"])
    }

    func testEmptyTextHasNoCandidates() {
        XCTAssertTrue(ReceiptFieldCandidates(text: "", now: day("2026-12-01"), calendar: calendar).isEmpty)
    }

    /// Review messages quote the receipt's own currency, not "$".
    func testReviewReasonUsesReceiptCurrencySymbol() {
        let extracted = ExtractedReceipt.build(
            vendor: "Uber", rawWorkDate: "2026-11-20", amount: "500.00", comments: "",
            rawVendorType: "", modelReportedLowConfidence: false, modelReason: "",
            sourceText: """
            Uber India Systems
            Trip fare ₹282.05
            CGST ₹7.05
            SGST ₹7.05
            Total ₹309.95
            20 Nov 2026
            GSTIN 07AAACU1234F1Z5 Ride receipt for your trip today
            """)
        XCTAssertTrue(extracted.needsReview)
        XCTAssertTrue(extracted.reviewReason.contains("₹"), extracted.reviewReason)
        XCTAssertFalse(extracted.reviewReason.contains("$"), extracted.reviewReason)
    }

    /// Kalyan Silks: the shop's phone number ("0484 2374111,12") and the
    /// paper's heading ("TAX INVOICE", "ORIGINAL COPY") aren't suggestions;
    /// Net Payable ₹11,941 comes first.
    func testKalyanSuggestionsLeaveOutPhoneNumberAndHeadings() {
        let c = ReceiptFieldCandidates(text: IndiaReceiptFixtures.kalyanFlat, layoutText: IndiaReceiptFixtures.kalyanRows)
        XCTAssertEqual(c.amounts.first?.value, "11941.00")
        XCTAssertFalse(c.amounts.contains { $0.value.hasPrefix("2374111") }, "\(c.amounts)")
        XCTAssertFalse(c.vendors.contains { $0.uppercased().contains("INVOICE") || $0.uppercased().contains("COPY") },
                       "\(c.vendors)")
        XCTAssertTrue(ReceiptFieldCandidates.isContactOrReferenceLine("PhoneNo. : 0484 2374111,12"))
        XCTAssertTrue(ReceiptFieldCandidates.isContactOrReferenceLine("Tel: 555-1234"))
        XCTAssertFalse(ReceiptFieldCandidates.isContactOrReferenceLine("Total: 25.00"))
        XCTAssertFalse(ReceiptFieldCandidates.isContactOrReferenceLine("Hotel: 120.00"))
        XCTAssertTrue(ReceiptFieldCandidates.looksLikeName("Kalyan Silks Trichur Pvt Ltd"))
        XCTAssertTrue(ReceiptFieldCandidates.looksLikeName("Invoice Ninja Cafe"))
    }
}
