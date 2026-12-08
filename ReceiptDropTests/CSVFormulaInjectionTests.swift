import XCTest
@testable import ReceiptDrop

/// Text that would run as a formula when the CSV is opened in Excel,
/// Numbers or Google Sheets is written with a leading apostrophe, and the
/// app reads it back unchanged. Plain (negative) numbers stay numbers.
final class CSVFormulaInjectionTests: XCTestCase {
    private let category = "CSVGuard_\(UUID().uuidString.prefix(6))"

    override func tearDownWithError() throws {
        let fm = FileManager.default
        for root in [fm.urls(for: .documentDirectory, in: .userDomainMask).first,
                     fm.containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroupID)] {
            if let root { try? fm.removeItem(at: root.appendingPathComponent("Receipts").appendingPathComponent(category)) }
        }
    }

    func testFormulaTextIsNeutralisedAndReadBackUnchanged() throws {
        let vendor = "=HYPERLINK(\"http://evil.example\",\"Click\")"
        let comment = "@SUM(A1:A9)"
        try LocalReceiptStore.appendLog(vendor: vendor, workDate: "2026-12-08", amount: "-12.50",
                                        comments: comment, receiptFilename: "x.jpg",
                                        category: category, currency: "USD")
        let csv = try XCTUnwrap(LocalReceiptStore.existingFileURL(category: category, filename: "\(category)_log.csv")).path
        let raw = try String(contentsOfFile: csv, encoding: .utf8)
        XCTAssertTrue(raw.contains("\"'=HYPERLINK("), raw)
        XCTAssertTrue(raw.contains(",'@SUM(A1:A9),"), raw)
        XCTAssertTrue(raw.contains(",-12.50,"), "a negative amount stays a number: \(raw)")

        let fields = try XCTUnwrap(LocalReceiptStore.rowFields(
            category: category, vendor: vendor, workDate: "2026-12-08", amount: "-12.50", receiptFilename: "x.jpg"))
        XCTAssertEqual(fields[0], vendor)
        XCTAssertEqual(fields[3], comment)
    }

    func testOrdinaryTextIsUntouched() {
        XCTAssertEqual(LocalReceiptStore.formulaSafe("Home Depot"), "Home Depot")
        XCTAssertEqual(LocalReceiptStore.formulaSafe("-5.00"), "-5.00")
        XCTAssertEqual(LocalReceiptStore.formulaSafe("+91 98100 12345"), "'+91 98100 12345")
        XCTAssertEqual(LocalReceiptStore.withoutFormulaGuard("'+91 98100 12345"), "+91 98100 12345")
        XCTAssertEqual(LocalReceiptStore.withoutFormulaGuard("'twas a cafe"), "'twas a cafe")
    }
}

/// Settings' Contact Support link opens a mail to the policy's address.
final class SupportLinkTests: XCTestCase {
    func testSupportLinkIsAMailWithTheVersion() throws {
        let url = try XCTUnwrap(SettingsView.supportMailURL)
        XCTAssertEqual(url.scheme, "mailto")
        XCTAssertTrue(url.absoluteString.hasPrefix("mailto:\(AppConstants.supportEmail)?subject="), url.absoluteString)
        XCTAssertTrue(url.absoluteString.contains("Receipts4Tax"))
    }

    func testHelpLinkPointsAtTheHostedSupportPage() throws {
        let url = try XCTUnwrap(URL(string: AppConstants.supportPageURL))
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "www.dtgincorp.com")
        XCTAssertEqual(url.path, "/receipts4tax-support")
    }
}
