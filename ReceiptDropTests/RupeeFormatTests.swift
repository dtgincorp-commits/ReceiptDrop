import XCTest
@testable import ReceiptDrop

/// Rupees are grouped the Indian way (lakh, crore); other currencies aren't.
final class RupeeFormatTests: XCTestCase {
    func testRupeesUseLakhAndCroreGrouping() {
        XCTAssertEqual(AppCurrency.format(4312489, code: "INR"), "₹43,12,489.00")
        XCTAssertEqual(AppCurrency.format(100000, code: "INR"), "₹1,00,000.00")
        XCTAssertEqual(AppCurrency.format(12345678.9, code: "INR"), "₹1,23,45,678.90")
        XCTAssertEqual(AppCurrency.format(1145, code: "INR"), "₹1,145.00")
        XCTAssertEqual(AppCurrency.format(95, code: "INR"), "₹95.00")
        XCTAssertEqual(AppCurrency.format(4312489, code: "INR", fractionDigits: 0), "₹43,12,489")
    }

    func testDollarsKeepThousandsGrouping() {
        XCTAssertFalse(AppCurrency.format(4312489, code: "USD").contains("43,12"))
        XCTAssertTrue(AppCurrency.format(46215, code: "USD").contains("46,215"))
    }
}
