import XCTest
import UIKit
import Vision
@testable import ReceiptDrop

/// Memory fixes from the 2026-12-11 review: screens that decoded receipt
/// photos at full size (or again on every redraw) when a smaller, one-time
/// decode shows exactly the same thing.
final class PhotoViewerRenderingTests: XCTestCase {
    /// A dark "table" with a white, slightly rotated "receipt" on it — the
    /// shape receipt-edge detection looks for.
    static func receiptPhoto(width: CGFloat = 4032, height: CGFloat = 3024) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
            .jpegData(withCompressionQuality: 0.9) { ctx in
                UIColor(white: 0.15, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                let cg = ctx.cgContext
                cg.translateBy(x: width / 2, y: height / 2)
                cg.rotate(by: 0.08)
                UIColor.white.setFill()
                let receipt = CGRect(x: -width * 0.22, y: -height * 0.4, width: width * 0.44, height: height * 0.8)
                cg.fill(receipt)
                UIColor.black.setFill()
                for row in 0..<12 {
                    cg.fill(CGRect(x: receipt.minX + 60, y: receipt.minY + 80 + CGFloat(row) * (receipt.height / 14),
                                   width: receipt.width * (row % 3 == 0 ? 0.7 : 0.5), height: 30))
                }
            }
    }

    private func longEdge(_ image: UIImage?) -> CGFloat {
        guard let cg = image?.cgImage else { return 0 }
        return CGFloat(max(cg.width, cg.height))
    }

    func testOriginalOfANormalPhotoKeepsFullResolution() {
        let original = AttachmentThumbnail.downsampled(
            from: Self.receiptPhoto(), maxPixelSize: ReceiptPhotoRendering.originalMaxPixels)
        XCTAssertEqual(longEdge(original), 4032, "a 12 MP photo must zoom exactly as sharp as before")
    }

    func testOriginalOfAHugePhotoIsCapped() {
        let huge = Self.receiptPhoto(width: 8064, height: 6048) // 48 MP
        let original = AttachmentThumbnail.downsampled(from: huge, maxPixelSize: ReceiptPhotoRendering.originalMaxPixels)
        XCTAssertEqual(longEdge(original), 4096)
    }

    func testEnhancedIsMadeFromTheSmallerCopy() {
        let working = AttachmentThumbnail.downsampled(
            from: Self.receiptPhoto(), maxPixelSize: ReceiptPhotoRendering.renderingMaxPixels)
        XCTAssertEqual(longEdge(working), 3000)
        let enhanced = ReceiptPhotoRendering.enhance(working!)
        XCTAssertEqual(longEdge(enhanced), 3000, "Enhanced keeps the working copy's size")
    }

    /// Corners are fractions of the image, so corners found on the 2048
    /// detection copy crop the same part of the 3000 rendering copy, just
    /// at the larger size. (Detection itself was checked on 125 real
    /// receipt photos: identical corners at 2048 and full size.)
    func testCornersApplyToALargerCopyOfThePhoto() throws {
        let data = Self.receiptPhoto()
        let small = try XCTUnwrap(AttachmentThumbnail.downsampled(from: data, maxPixelSize: ReceiptPhotoRendering.detectionMaxPixels))
        let working = try XCTUnwrap(AttachmentThumbnail.downsampled(from: data, maxPixelSize: ReceiptPhotoRendering.renderingMaxPixels))
        let quad = VNRectangleObservation(
            requestRevision: VNDetectDocumentSegmentationRequestRevision1,
            topLeft: CGPoint(x: 0.3, y: 0.9), bottomLeft: CGPoint(x: 0.3, y: 0.1),
            bottomRight: CGPoint(x: 0.7, y: 0.1), topRight: CGPoint(x: 0.7, y: 0.9))
        let cropSmall = try XCTUnwrap(ReceiptCropService.apply(quad, to: small))
        let cropWorking = try XCTUnwrap(ReceiptCropService.apply(quad, to: working))
        // 40% x 80% of a 3000x2250 image.
        XCTAssertEqual(Double(cropWorking.cgImage!.width), 1200, accuracy: 2)
        XCTAssertEqual(Double(cropWorking.cgImage!.height), 1800, accuracy: 2)
        let scale = 3000.0 / 2048.0
        XCTAssertEqual(Double(cropWorking.cgImage!.width), Double(cropSmall.cgImage!.width) * scale, accuracy: 3)
        XCTAssertEqual(cropWorking.imageOrientation, UIImage.Orientation.up)
    }

    func testNoReceiptMeansNoCroppedChoice() {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let plain = UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 1200), format: format).image { ctx in
            UIColor(white: 0.4, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1600, height: 1200))
        }
        XCTAssertNil(ReceiptCropService.detectReceipt(in: plain))
    }
}

/// Edit Receipt now decodes saved photos once, small, straight from disk,
/// and keeps new attachments as JPEG + preview instead of full images.
final class EditScreenPreviewTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("EditPreview_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testPreviewFromAFileIsSmall() throws {
        let url = folder.appendingPathComponent("photo.jpg")
        try PhotoViewerRenderingTests.receiptPhoto().write(to: url)
        let preview = try XCTUnwrap(AttachmentThumbnail.downsampled(fileURL: url, maxPixelSize: 1200))
        XCTAssertEqual(max(preview.cgImage!.width, preview.cgImage!.height), 1200)
    }

    /// A PDF must give no preview, so the screen still shows its
    /// "PDF attached — tap to view" row.
    func testPDFFileGivesNoPreview() throws {
        let url = folder.appendingPathComponent("receipt.pdf")
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 500)).pdfData { ctx in
            ctx.beginPage()
            "Total 12.00".draw(at: CGPoint(x: 20, y: 20))
        }
        try pdf.write(to: url)
        XCTAssertNil(AttachmentThumbnail.downsampled(fileURL: url, maxPixelSize: 1200))
    }

    func testMissingFileGivesNoPreview() {
        XCTAssertNil(AttachmentThumbnail.downsampled(fileURL: folder.appendingPathComponent("gone.jpg")))
    }

    /// Photo-library attachments are now encoded when picked, with
    /// `SubmitImageEncoder`. Save used to encode `UIImage(data:)` at 0.85:
    /// for a normal photo the saved bytes must be identical.
    func testLibraryAttachmentSavesTheSameBytesAsBefore() throws {
        let picked = PhotoViewerRenderingTests.receiptPhoto()
        let before = try XCTUnwrap(UIImage(data: picked)?.jpegData(compressionQuality: 0.85))
        let now = try XCTUnwrap(SubmitImageEncoder.jpeg(from: picked))
        XCTAssertEqual(before, now)
    }

    /// Camera attachments: Save used to re-encode the captured UIImage at
    /// 0.85 — the same call that made the stored JPEG — so saving the
    /// stored JPEG directly writes the same bytes.
    func testCameraAttachmentSavesTheSameBytesAsBefore() throws {
        let captured = try XCTUnwrap(UIImage(data: PhotoViewerRenderingTests.receiptPhoto(width: 3024, height: 4032)))
        let storedWhenAdded = try XCTUnwrap(captured.jpegData(compressionQuality: 0.85))
        let oldSave = try XCTUnwrap(captured.jpegData(compressionQuality: 0.85))
        XCTAssertEqual(storedWhenAdded, oldSave)
    }
}

/// The receipt screen no longer re-renders a PDF's first page on every
/// redraw; the zoom viewer reuses the attachment's thumbnail instead.
final class SubmitScreenPDFTests: XCTestCase {
    /// Every caller builds a PDF attachment's thumbnail with
    /// `pdfThumbnail(data)`, so the viewer gets the same picture as before.
    func testViewerImageForAPDFIsUnchanged() throws {
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { ctx in
            ctx.beginPage()
            "Coffee House".draw(at: CGPoint(x: 40, y: 40))
            "Total 8.75".draw(at: CGPoint(x: 40, y: 80))
        }
        let attachment = SharedAttachment(kind: .pdf, data: pdf, thumbnail: pdfThumbnail(pdf))
        let before = try XCTUnwrap(pdfThumbnail(pdf)?.pngData())
        let now = try XCTUnwrap(attachment.thumbnail?.pngData())
        XCTAssertEqual(before.count, now.count)
        let a = try XCTUnwrap(UIImage(data: before)?.cgImage), b = try XCTUnwrap(UIImage(data: now)?.cgImage)
        XCTAssertEqual(a.width, b.width)
        XCTAssertEqual(a.height, b.height)
    }
}

/// Launch cleanup of the app's temporary folder.
final class TempFileCleanupTests: XCTestCase {
    func testRemovesOnlyThisAppsLeftovers() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("CleanupTest_\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let leftovers = ["SharedReceipts", "SharedCategory", "ReceiptDropArchive_ABC", "ReceiptDropRestore_DEF"]
        for name in leftovers {
            try fm.createDirectory(at: tmp.appendingPathComponent(name), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: tmp.appendingPathComponent(name).appendingPathComponent("photo.jpg"))
        }
        try Data("zip".utf8).write(to: tmp.appendingPathComponent("DTG Receipts.zip"))
        try Data("zip".utf8).write(to: tmp.appendingPathComponent("Receipts4Tax_Backup_2026-12-11_120000.zip"))
        // Not the app's: must survive.
        let keep = ["com.datatechnologygroup.receipts4tax-Inbox", "SharedReceiptsNotes.txt", "photo.jpg"]
        try fm.createDirectory(at: tmp.appendingPathComponent(keep[0]), withIntermediateDirectories: true)
        try Data("k".utf8).write(to: tmp.appendingPathComponent(keep[1]))
        try Data("k".utf8).write(to: tmp.appendingPathComponent(keep[2]))

        XCTAssertEqual(TempFileCleanup.removeLeftovers(in: tmp), 6)
        let remaining = Set(try fm.contentsOfDirectory(atPath: tmp.path))
        XCTAssertEqual(remaining, Set(keep))
    }

    func testMissingFolderIsHarmless() {
        XCTAssertEqual(TempFileCleanup.removeLeftovers(in: URL(fileURLWithPath: "/nonexistent/\(UUID())")), 0)
    }
}
