import XCTest
import UIKit
@testable import ReceiptDrop

/// Fixes from the 2026-12-11 red-team review (`docs/SECURITY.md`). Each
/// test names its finding. Runs against the app's real stores under a
/// throwaway category, cleaned up afterwards.
final class SecurityFixTests: XCTestCase {
    private let category = "SecFix_\(UUID().uuidString.prefix(6))"

    private struct StubReader: ReceiptExtractor {
        let reading: ExtractedReceipt
        func extract(data: Data, kind: ReceiptKind, categoryContext: String) async throws -> ExtractedReceipt { reading }
        func extract(ocrText: String, categoryContext: String) async throws -> ExtractedReceipt { reading }
    }

    override func setUp() {
        // Every photo "reads" as the same $5.00 on the same day — the case
        // that used to drop the second receipt.
        SubmissionPipeline.testExtractor = StubReader(reading: ExtractedReceipt.build(
            vendor: "City Parking", rawWorkDate: "2026-12-01", amount: "5.00",
            comments: "", rawVendorType: "parking",
            modelReportedLowConfidence: false, modelReason: "", modelCurrency: "USD"))
    }

    override func tearDownWithError() throws {
        SubmissionPipeline.testExtractor = nil
        for stored in SubmissionStore.loadHistory() where stored.category == category {
            SubmissionStore.removeHistory(stored)
        }
        let fm = FileManager.default
        for root in [fm.urls(for: .documentDirectory, in: .userDomainMask).first,
                     fm.containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroupID)] {
            if let root { try? fm.removeItem(at: root.appendingPathComponent("Receipts").appendingPathComponent(category)) }
        }
    }

    /// A distinct photo per `mark`, so file hashes differ.
    func photo(mark: Int, size: CGSize = CGSize(width: 1200, height: 2000)) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill(); ctx.fill(CGRect(x: 100, y: 100 + mark * 60, width: 600, height: 40))
        }
    }

    private var saved: [HistoryEntry] { SubmissionStore.loadHistory().filter { $0.category == category } }

    // MARK: F1

    func testF1_batchKeepsADifferentReceiptWithTheSameDateAndAmount() async {
        await BatchSubmissionRunner.process(SharedAttachment(kind: .image, data: photo(mark: 1), thumbnail: nil), category: category)
        await BatchSubmissionRunner.process(SharedAttachment(kind: .image, data: photo(mark: 2), thumbnail: nil), category: category)
        XCTAssertEqual(saved.count, 2, "the second $5.00 receipt must be saved, not dropped")
        XCTAssertFalse(DuplicateDetectionService.findGroups(in: saved).isEmpty,
                       "and shown to the user as a possible duplicate")
    }

    func testF1_batchStillSkipsTheIdenticalFile() async {
        let data = photo(mark: 1)
        await BatchSubmissionRunner.process(SharedAttachment(kind: .image, data: data, thumbnail: nil), category: category)
        await BatchSubmissionRunner.process(SharedAttachment(kind: .image, data: data, thumbnail: nil), category: category)
        XCTAssertEqual(saved.count, 1, "byte-identical file is proof — still skipped")
    }

    func testF1_interactiveSaveStillAsksFirst() async throws {
        _ = try await SubmissionPipeline().run(data: photo(mark: 1), kind: .image, category: category)
        do {
            _ = try await SubmissionPipeline().run(data: photo(mark: 2), kind: .image, category: category)
            XCTFail("one-at-a-time save must still stop and offer Save Anyway")
        } catch SubmissionError.duplicate(_, .matchingFields) {
            // expected — unchanged behaviour
        }
        XCTAssertEqual(saved.count, 1)
    }
}
