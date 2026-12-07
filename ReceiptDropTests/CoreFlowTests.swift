import XCTest
import UIKit
@testable import ReceiptDrop

/// The core flow end to end — a photo goes in, is read, and is saved — with
/// a stand-in reader so it runs without Apple Intelligence or a network.
final class CoreFlowTests: XCTestCase {
    private let category = "CoreFlow_\(UUID().uuidString.prefix(6))"

    private struct StubReader: ReceiptExtractor {
        let reading: ExtractedReceipt
        func extract(data: Data, kind: ReceiptKind, categoryContext: String) async throws -> ExtractedReceipt { reading }
        func extract(ocrText: String, categoryContext: String) async throws -> ExtractedReceipt { reading }
    }

    override func setUp() {
        SubmissionPipeline.testExtractor = StubReader(reading: ExtractedReceipt.build(
            vendor: "Corner Cafe", rawWorkDate: "2026-11-20", amount: "12.50",
            comments: "Client coffee", rawVendorType: "restaurant",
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

    private func photo() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 4000), format: format)
            .jpegData(withCompressionQuality: 0.9) { context in
                UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 1200, height: 4000))
                UIColor.black.setFill(); context.fill(CGRect(x: 100, y: 100, width: 600, height: 40))
            }
    }

    func testAPhotoIsReadAndSavedWithItsRecordAndFile() async throws {
        let entry = try await SubmissionPipeline().run(data: photo(), kind: .image, category: category)

        // The record.
        XCTAssertEqual(entry.vendor, "Corner Cafe")
        XCTAssertEqual(entry.amount, "12.50")
        XCTAssertEqual(entry.workDate, "2026-11-20")
        XCTAssertEqual(entry.currencyCode, "USD")
        XCTAssertFalse(entry.fileHash.isEmpty, "hashed for the duplicate check")
        XCTAssertTrue(SubmissionStore.loadHistory().contains { $0.id == entry.id }, "in history")

        // The photo, kept legible (long edge 3072, not the 1568 the AI gets).
        let url = try XCTUnwrap(LocalReceiptStore.existingFileURL(category: category, filename: entry.receiptLink))
        let image = try XCTUnwrap(UIImage(contentsOfFile: url.path))
        XCTAssertEqual(Int(max(image.size.width, image.size.height) * image.scale), ReceiptFileHash.storedMaxPixel)

        // The CSV row the CPA gets.
        let fields = try XCTUnwrap(LocalReceiptStore.rowFields(
            category: category, vendor: "Corner Cafe", workDate: "2026-11-20", amount: "12.50",
            receiptFilename: entry.receiptLink))
        XCTAssertEqual(fields[3], "Client coffee")
        XCTAssertEqual(fields[6], "USD")
    }

    func testTheSamePhotoTwiceIsCaughtAsADuplicate() async throws {
        let data = photo()
        _ = try await SubmissionPipeline().run(data: data, kind: .image, category: category)
        do {
            _ = try await SubmissionPipeline().run(data: data, kind: .image, category: category)
            XCTFail("the second, identical photo should be refused as a duplicate")
        } catch SubmissionError.duplicate {
            // expected
        }
    }
}
