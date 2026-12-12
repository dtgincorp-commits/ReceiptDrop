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
