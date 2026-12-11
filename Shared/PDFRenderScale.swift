import CoreGraphics

/// How much to scale a PDF page when drawing it for text recognition.
/// Shared by `FoundationModelsService.renderPDFPage` and
/// `ReceiptFieldCandidates`, so the two can't drift apart.
enum PDFRenderScale {
    /// The long edge a normal page is drawn at — enough for Vision to read
    /// 9 pt invoice text.
    static let targetLongEdge: CGFloat = 1600
    /// Hard ceiling on the bitmap: 4 MP is 16 MB, safe in the share
    /// extension's ~120 MB. A page's own point size comes from the file, and
    /// a hostile PDF can declare 14,400 × 14,400 points — 830 MB at scale 1.
    static let maxPixels: CGFloat = 4_000_000

    /// Scale for a page of `size` points. Normal pages are unchanged from
    /// before: [1, 3]× toward `targetLongEdge`, never shrunk below natural
    /// size, so a long, narrow e-receipt stays legible. Only a page whose
    /// bitmap would pass `maxPixels` is scaled down to fit it.
    static func scale(for size: CGSize) -> CGFloat {
        let longEdge = max(size.width, size.height)
        guard longEdge > 0, size.width > 0, size.height > 0 else { return 1 }
        let scale = min(max(targetLongEdge / longEdge, 1), 3)
        let area = size.width * size.height
        guard area * scale * scale > maxPixels else { return scale }
        return (maxPixels / area).squareRoot()
    }
}
