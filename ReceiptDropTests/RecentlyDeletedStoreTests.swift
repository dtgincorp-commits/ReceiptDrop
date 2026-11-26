import XCTest
@testable import ReceiptDrop

/// Delete → restore must put a receipt back exactly as it was: file, CSV
/// row (Comments included) and history entry with the same id. Runs against
/// the test host's real Documents and App Group history, under a throwaway
/// category, and cleans up after itself.
final class RecentlyDeletedStoreTests: XCTestCase {
    private var category: String!
    private var entry: HistoryEntry!

    override func setUpWithError() throws {
        category = "TrashTest_\(UUID().uuidString.prefix(8))"
        let filename = LocalReceiptStore.fileName(category: category, kind: .pdf)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "receipt bytes".write(to: source, atomically: true, encoding: .utf8)
        try LocalReceiptStore.importFile(from: source, category: category, filename: filename)
        try? FileManager.default.removeItem(at: source)

        entry = HistoryEntry(category: category, vendor: "Hardware, Inc.", workDate: "2026-10-01",
                             amount: "42.50", receiptLink: filename, timestamp: Date())
        try LocalReceiptStore.restoreRow(
            [entry.vendor, entry.workDate, entry.amount, "deck screws", filename, "2026-10-02"],
            category: category)
        SubmissionStore.mergeHistory([entry])
    }

    override func tearDownWithError() throws {
        SubmissionStore.removeHistory(entry)
        RecentlyDeletedStore.permanentlyDelete(RecentlyDeletedStore.items().filter { $0.id == entry.id })
        if let folder = LocalReceiptStore.documentsCategoryFolderURL(category: category) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private var fileExists: Bool {
        LocalReceiptStore.existingFileURL(category: category, filename: entry.receiptLink) != nil
    }

    private var rowFields: [String]? {
        LocalReceiptStore.rowFields(category: category, vendor: entry.vendor, workDate: entry.workDate,
                                    amount: entry.amount, receiptFilename: entry.receiptLink)
    }

    private var inHistory: Bool {
        SubmissionStore.loadHistory().contains { $0.id == entry.id }
    }

    func testMoveToTrashRemovesReceiptButKeepsItRestorable() throws {
        try RecentlyDeletedStore.moveToTrash(entry)

        XCTAssertFalse(fileExists)
        XCTAssertNil(rowFields)
        XCTAssertFalse(inHistory)
        let item = try XCTUnwrap(RecentlyDeletedStore.items().first { $0.id == entry.id })
        XCTAssertEqual(item.storedFiles, [entry.receiptLink])
        let trashed = try XCTUnwrap(RecentlyDeletedStore.fileURL(for: item, filename: entry.receiptLink))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed.path))
    }

    func testRestorePutsEverythingBack() throws {
        try RecentlyDeletedStore.moveToTrash(entry)
        let item = try XCTUnwrap(RecentlyDeletedStore.items().first { $0.id == entry.id })

        let categories = RecentlyDeletedStore.restore([item])

        XCTAssertEqual(categories, [category])
        XCTAssertTrue(fileExists)
        XCTAssertTrue(inHistory)
        XCTAssertEqual(rowFields?[3], "deck screws")
        XCTAssertEqual(rowFields?[5], "2026-10-02")
        XCTAssertFalse(RecentlyDeletedStore.items().contains { $0.id == entry.id })
    }

    func testDeletingCategoryWithReceiptsMovesThemToRecentlyDeleted() throws {
        // The list stores names uppercased, and the Categories screen passes
        // the name exactly as listed.
        CategoryStore.shared.add(category)
        let summary = try CategoryDeleteService.deleteWithReceipts(category.uppercased())

        XCTAssertEqual(summary.receiptsDeleted, 1)
        XCTAssertFalse(inHistory)
        XCTAssertFalse(fileExists)
        XCTAssertTrue(RecentlyDeletedStore.items().contains { $0.id == entry.id })
        XCTAssertFalse(CategoryStore.shared.categories.contains { $0.caseInsensitiveCompare(category) == .orderedSame })
    }

    func testPurgeErasesOnlyExpiredItems() throws {
        try RecentlyDeletedStore.moveToTrash(entry)
        let item = try XCTUnwrap(RecentlyDeletedStore.items().first { $0.id == entry.id })
        let trashed = try XCTUnwrap(RecentlyDeletedStore.fileURL(for: item, filename: entry.receiptLink))

        RecentlyDeletedStore.purgeExpired(now: Date().addingTimeInterval(29 * 86_400))
        XCTAssertTrue(RecentlyDeletedStore.items().contains { $0.id == entry.id })

        RecentlyDeletedStore.purgeExpired(now: Date().addingTimeInterval(31 * 86_400))
        XCTAssertFalse(RecentlyDeletedStore.items().contains { $0.id == entry.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed.path))
    }
}
