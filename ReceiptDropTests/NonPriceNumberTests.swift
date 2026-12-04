import XCTest
@testable import ReceiptDrop

/// Numbers that look like money but aren't: ticket numbers, dates, clock
/// times, phone numbers. Text extracts are the on-device OCR of Indian
/// tickets photographed for Wikimedia Commons (CC BY-SA; see the file
/// names there: "Kochin metro entrance ticket", "Parking Ticket, KG
/// Cinemas, Coimbatore", "Delhi Metro Museum QR ticket", "Kollam prepaid
/// autorickshaw receipt, Dec 2018", "Uttarakhand Roadways bus ticket"),
/// plus two of the app owner's own receipts.
final class NonPriceNumberTests: XCTestCase {
    private func firstAmount(_ text: String) -> String? {
        ReceiptFieldCandidates(text: text).amounts.first?.value
    }

    /// Kochi Metro: the ticket number "6541.10.113.146" was offered as
    /// ₹65,411,011,314.
    func testATicketNumberWithDotsIsNotAPrice() {
        let text = "KOCHI METRO\nDate/Time\nPrice\nTicket No\n: 28/11/2017 15:52:33\n: Rs.40.00\n: 6541.10.113.146"
        XCTAssertEqual(firstAmount(text), "40.00")
    }

    /// KG Cinemas parking: the date "08.05.22" was offered as 80,522.
    func testADottedDateIsNotAPrice() {
        let text = "NG CIMENAS\nB. NO: 000096\nCAR\nAMT\n08.05.22/14 :15:03\n30.00"
        XCTAssertEqual(firstAmount(text), "30.00")
    }

    /// Delhi Metro Museum: "12.25 PM" (valid till) was offered as 12.25.
    func testAClockTimeIsNotAPrice() {
        let text = "Delhi Metro Museum\nTicket Amount:\nTicket Date:\nIssued At:\nValid TIll:\n2026-09-19\n11:25 AM\n12.25 PM"
        XCTAssertNil(ReceiptFieldCandidates(text: text).amounts.first { $0.value == "12.25" })
    }

    /// Kollam prepaid auto: a helpline list "1099,0474-2745298" was 1,099.04.
    func testAPhoneNumberIsNotAPrice() {
        let text = "If any complaints, please contact\n1099,0474-2745298, 9497930863\nKSRIC STAND JN.\n· 27"
        XCTAssertNil(ReceiptFieldCandidates(text: text).amounts.first { $0.value == "1099.04" })
    }

    /// Taj (owner's receipt): "₹16,267.00" was also read "16.267.00" — a
    /// comma read as a dot — and offered as ₹16,26,700.
    func testAThousandsCommaReadAsADotIsNotAHugePrice() {
        let text = "Total\n16,267.00\n16.267.00\nGSTIN 32AAACT1234F1Z5"
        XCTAssertEqual(firstAmount(text), "16267.00")
    }

    /// MEETHI (owner's receipt): "2 × 1900.00 = 3800.00" read as one glued
    /// token "1900.003800.00" is two prices, and they stay suggestions.
    func testTwoGluedPricesAreKept() {
        let cleaned = ReceiptFieldCandidates.withoutNonPrices("2 1900.003800.00")
        XCTAssertTrue(cleaned.contains("1900.003800.00"), cleaned)
        XCTAssertEqual(ReceiptFieldCandidates.withoutNonPrices("Qty 1: 25.00"), "Qty 1: 25.00")
    }

    /// Uttarakhand Roadways and Delhi Metro: a clock time with something
    /// after it ("05:18:54 TKT#67", "12.25 PM") was taken as today's date,
    /// and newest-first ordering put today ahead of the printed date.
    func testAClockTimeIsNeverTodaysDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = calendar.startOfDay(for: Date())
        for text in ["31/03/18\n05:18:54 TKT#67\n05: 17 UP 02-ORDINARY",
                     "Ticket Date:\nIssued At:\n2026-09-19\n11:25 AM\n12.25 PM"] {
            let dates = ReceiptDateDetector.dates(in: text)
            XCTAssertFalse(dates.contains { calendar.isDate($0, inSameDayAs: today) }, text)
            XCTAssertFalse(dates.isEmpty, text)
        }
    }

    /// An Indian ticket with no GST and no "Total": its labelled price.
    func testAnIndianTicketsLabelledPrice() {
        let rows = "KOCHI METRO\nDate/Time : 28/11/2017 15:52:33\nPrice : Rs.40.00\nTicket No : 6541.10.113.146"
        XCTAssertEqual(ReceiptCountryProfile.india.payable(rows: rows, flat: rows, modelAmount: nil)?.value, 40)
    }
}
