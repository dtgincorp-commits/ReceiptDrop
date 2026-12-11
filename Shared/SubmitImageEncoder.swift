import Foundation
import ImageIO
import UIKit

/// Turns picked or shared image bytes (JPEG, PNG, HEIC…) into the JPEG every
/// submit path saves, without decoding a huge image at full size.
///
/// The old line, `UIImage(data:)?.jpegData(compressionQuality: 0.85)`,
/// decodes every pixel first: 4 bytes a pixel, so a 48 MP photo is ~195 MB
/// and a small hostile PNG can claim far more — past the share extension's
/// ~120 MB memory budget. Images up to `maxFullDecodePixels` (a 12 MP iPhone
/// photo and anything smaller) still go through that exact line, so for them
/// the saved bytes — and the duplicate-check hash — are unchanged. Larger
/// ones are shrunk by ImageIO without a full decode, to a long edge that is
/// still above what is stored (3072) and what is read (1568).
enum SubmitImageEncoder {
    /// 4096 × 3072: a 12 MP iPhone photo (4032 × 3024) fits.
    static let maxFullDecodePixels = 4096 * 3072
    static let largeImageLongEdge = 4096

    static func jpeg(from data: Data) -> Data? {
        if let pixels = pixelCount(of: data), pixels > maxFullDecodePixels {
            return ClaudeService.downscaledJPEG(from: data, maxPixel: largeImageLongEdge)
        }
        return UIImage(data: data)?.jpegData(compressionQuality: 0.85)
    }

    /// Width × height from the file header, without decoding.
    static func pixelCount(of data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return width * height
    }
}
