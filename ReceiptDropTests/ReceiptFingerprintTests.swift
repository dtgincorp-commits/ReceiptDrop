import XCTest
@testable import ReceiptDrop

/// The "same paper saved twice" duplicate check, pinned on real photos.
final class ReceiptFingerprintTests: XCTestCase {
    private typealias F = IndiaReceiptFixtures

    private func entry(_ vendor: String, _ amount: String, _ date: String, text: String?,
                       file: String = UUID().uuidString + ".jpg") -> HistoryEntry {
        var entry = HistoryEntry(category: "Trip", vendor: vendor, workDate: date, amount: amount,
                                 receiptLink: file, timestamp: Date())
        if let text {
            entry.printFingerprint = ReceiptFingerprint.tokens(in: text)
            entry.printFingerprintSource = file
        }
        return entry
    }

    func testTokensAreTimesFiguresAndCodesWhateverTheyreCalled() {
        let tokens = ReceiptFingerprint.tokens(in: "Bill No : 6612\nTime : 04:16 PM\nGSTIN : 07AQHPB7955J2ZI\nKEEMA PAV 649.00\nDate 18-11-2026\n2026")
        XCTAssertTrue(tokens.contains("c:6612"))
        XCTAssertTrue(tokens.contains("t:16:16"))
        XCTAssertTrue(tokens.contains("c:07AQHPB7955J2ZI"))
        XCTAssertTrue(tokens.contains("m:649.00"))
        XCTAssertFalse(tokens.contains("c:18112026"), "a date isn't a code")
        XCTAssertFalse(tokens.contains("c:2026"), "a year isn't a code")
    }

    /// Bombay Club bill 6612, photographed on 18 and 26 Nov and saved as
    /// "Bombay club ₹5,120" and "EGGS KEJRIWAL ₹4,433": vendor and amount
    /// differ, so no other signal pairs them.
    func testTheSameBillReadTwoWaysIsALikelyDuplicate() {
        let a = entry("Bombay club", "5120.0", "2026-11-18", text: F.bombayClubPhotoA)
        let b = entry("EGGS KEJRIWAL", "4433.0", "2026-11-18", text: F.bombayClubPhotoB)
        XCTAssertEqual(ReceiptFingerprint.match(a.printFingerprint, b.printFingerprint), .sameReceipt)
        let pairs = DuplicateDetectionService.findPairs(in: [a, b])
        XCTAssertEqual(pairs.map(\.confidence), [.samePrintedReceipt])
    }

    /// SilkBazaar receipt 11925, one copy dated 1986 by a misread: no
    /// printed time, so it's offered as possible, not likely.
    func testTheSameHandwrittenReceiptWithDatesFortyYearsApart() {
        let a = entry("SilkBazaar", "4500.0", "2026-11-27", text: F.silkBazaarPhotoA)
        let b = entry("SilkBazaar", "4500.0", "1986-11-27", text: F.silkBazaarPhotoB)
        XCTAssertEqual(DuplicateDetectionService.findPairs(in: [a, b]).map(\.confidence), [.similarPrintedReceipt])
    }

    /// Two different bills from the same hotel the same day share its
    /// GSTIN, address and phone — not enough.
    func testDifferentBillsFromTheSameShopAreNotMatched() {
        XCTAssertNil(ReceiptFingerprint.match(ReceiptFingerprint.tokens(in: F.kailasFlat),
                                              ReceiptFingerprint.tokens(in: F.kailasCoffeeFlat)))
        XCTAssertNil(ReceiptFingerprint.match(ReceiptFingerprint.tokens(in: F.bombayClubPhotoA),
                                              ReceiptFingerprint.tokens(in: F.kalyanFlat)))
    }

    /// Only adds: a pair another signal already found keeps its label, and
    /// entries without a fingerprint are left out.
    func testItOnlyAddsPairs() {
        let a = entry("Bombay Club", "5120.0", "2026-11-18", text: F.bombayClubPhotoA)
        let b = entry("Bombay Club", "5120.0", "2026-11-18", text: F.bombayClubPhotoB)
        XCTAssertEqual(DuplicateDetectionService.findPairs(in: [a, b]).map(\.confidence), [.likely])

        let unread = entry("EGGS KEJRIWAL", "4433.0", "2026-11-18", text: nil)
        XCTAssertEqual(DuplicateDetectionService.findPairs(in: [a, unread]).count, 0)
    }

    /// A replaced photo's old fingerprint no longer counts.
    func testAReplacedPhotoNeedsReadingAgain() {
        let old = entry("Bombay club", "5120.0", "2026-11-18", text: F.bombayClubPhotoA)
        let b = entry("EGGS KEJRIWAL", "4433.0", "2026-11-18", text: F.bombayClubPhotoB)
        XCTAssertTrue(old.hasCurrentFingerprint)
        // Same entry after Replace Photo: new filename, the old fingerprint carried over.
        var a = HistoryEntry(id: old.id, category: old.category, vendor: old.vendor, workDate: old.workDate,
                             amount: old.amount, receiptLink: "new-photo.jpg", timestamp: old.timestamp)
        a.printFingerprint = old.printFingerprint
        a.printFingerprintSource = old.printFingerprintSource
        XCTAssertFalse(a.hasCurrentFingerprint)
        XCTAssertEqual(DuplicateDetectionService.findPairs(in: [a, b]).count, 0)
    }

    /// History saved before the field existed still loads; the fingerprint
    /// round-trips.
    func testOldHistoryDecodesAndFingerprintsRoundTrip() throws {
        let old = #"{"category":"Trip","vendor":"X","workDate":"2026-11-18","amount":"1.00","receiptLink":"x.jpg","timestamp":0}"#
        let decoded = try JSONDecoder().decode(HistoryEntry.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.printFingerprint, [])
        XCTAssertFalse(decoded.hasCurrentFingerprint)

        let a = entry("Bombay club", "5120.0", "2026-11-18", text: F.bombayClubPhotoA)
        let again = try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(again.printFingerprint, a.printFingerprint)
        XCTAssertTrue(again.hasCurrentFingerprint)
        XCTAssertEqual(a.withCategory("Other").printFingerprint, a.printFingerprint)
    }
}

/// "Not a Duplicate" can be undone.
final class DismissedDuplicateTests: XCTestCase {
    func testAHiddenPairCanBeShownAgain() {
        let a = HistoryEntry(category: "T", vendor: "SilkBazaar", workDate: "2026-11-27", amount: "4500",
                             receiptLink: "a.jpg", timestamp: Date())
        let b = HistoryEntry(category: "T", vendor: "SilkBazaar", workDate: "2026-11-27", amount: "4500",
                             receiptLink: "b.jpg", timestamp: Date())
        let group = try! XCTUnwrap(DuplicateDetectionService.findGroups(in: [a, b]).first)
        let key = DuplicateDetectionService.dismissalKey(for: group)
        defer { DuplicateDetectionService.unmarkNotDuplicate(key: key) }

        DuplicateDetectionService.markNotDuplicate(group)
        XCTAssertEqual(DuplicateDetectionService.dismissedGroups(in: [a, b]).map(\.key), [key])
        // Only one receipt left: nothing to bring back, so it isn't listed.
        XCTAssertTrue(DuplicateDetectionService.dismissedGroups(in: [a]).isEmpty)

        DuplicateDetectionService.unmarkNotDuplicate(key: key)
        XCTAssertFalse(DuplicateDetectionService.dismissedGroupKeys.contains(key))
        XCTAssertTrue(DuplicateDetectionService.dismissedGroups(in: [a, b]).isEmpty)
    }
}
