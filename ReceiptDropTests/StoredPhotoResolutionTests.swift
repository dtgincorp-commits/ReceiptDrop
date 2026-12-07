import XCTest
import UIKit
@testable import ReceiptDrop

/// A receipt photo is stored with enough detail to stay legible — not at
/// the smaller size the AI is sent.
final class StoredPhotoResolutionTests: XCTestCase {
    private func photo(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
            .jpegData(withCompressionQuality: 0.9) { context in
                UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                UIColor.black.setFill(); context.fill(CGRect(x: 10, y: 10, width: width / 3, height: 20))
            }
    }

    private func size(_ data: Data) -> (Int, Int) {
        let image = UIImage(data: data)!
        return (Int(image.size.width * image.scale), Int(image.size.height * image.scale))
    }

    func testALongNarrowReceiptKeepsItsDetail() {
        let stored = ReceiptFileHash.storedRepresentation(of: photo(width: 1000, height: 4000), kind: .image)
        let (w, h) = size(stored)
        XCTAssertEqual(max(w, h), ReceiptFileHash.storedMaxPixel)
        XCTAssertGreaterThanOrEqual(min(w, h), 760, "was 392 px across at the old 1568 limit")
    }

    func testASmallPhotoIsStoredAsIs() {
        let original = photo(width: 1200, height: 900)
        XCTAssertEqual(ReceiptFileHash.storedRepresentation(of: original, kind: .image), original)
    }

    func testTheAIIsStillSentTheSmallerSize() {
        let upload = ClaudeService.downscaledJPEG(from: photo(width: 1000, height: 4000))!
        XCTAssertEqual(max(size(upload).0, size(upload).1), 1568)
    }
}
