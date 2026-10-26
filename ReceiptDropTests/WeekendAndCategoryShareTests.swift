import XCTest
@testable import ReceiptDrop

/// The weekend filter's day test, and the whole-category zip: spreadsheet
/// plus every file under the name the spreadsheet refers to.
final class WeekendAndCategoryShareTests: XCTestCase {
    private func entry(workDate: String, category: String = "C", receiptLink: String = "") -> HistoryEntry {
        HistoryEntry(category: category, vendor: "V", workDate: workDate, amount: "1",
                     receiptLink: receiptLink, timestamp: Date())
    }

    func testSaturdayAndSundayAreWeekendsFridayAndMondayAreNot() {
        XCTAssertTrue(ReceiptsView.isWeekend(entry(workDate: "2026-10-24")))   // Saturday
        XCTAssertTrue(ReceiptsView.isWeekend(entry(workDate: "2026-10-25")))   // Sunday
        XCTAssertFalse(ReceiptsView.isWeekend(entry(workDate: "2026-10-23")))  // Friday
        XCTAssertFalse(ReceiptsView.isWeekend(entry(workDate: "2026-10-26")))  // Monday
    }

    func testZipCategoryHoldsSpreadsheetAndFilesUnderTheirStoredNames() throws {
        let category = "ZipTest_\(UUID().uuidString.prefix(8))"
        let filename = LocalReceiptStore.fileName(category: category, kind: .pdf)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "receipt bytes".write(to: source, atomically: true, encoding: .utf8)
        try LocalReceiptStore.importFile(from: source, category: category, filename: filename)
        let saved = entry(workDate: "2026-10-24", category: category, receiptLink: filename)
        try LocalReceiptStore.restoreRow([saved.vendor, saved.workDate, saved.amount, "", filename, "2026-10-24"],
                                         category: category)
        SubmissionStore.mergeHistory([saved])
        defer {
            SubmissionStore.removeHistory(saved)
            try? FileManager.default.removeItem(at: source)
            if let folder = LocalReceiptStore.documentsCategoryFolderURL(category: category) {
                try? FileManager.default.removeItem(at: folder)
            }
        }

        let zip = try ReceiptSharing.zipCategory(category)
        let names = try MinimalZipReader.listEntryNames(zipURL: zip)

        XCTAssertTrue(names.contains { $0.hasSuffix("/\(filename)") }, "\(names)")
        XCTAssertTrue(names.contains { $0.hasSuffix("/\(category).csv") }, "\(names)")
    }
}
