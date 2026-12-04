import XCTest
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import ReceiptDrop

/// When Apple's model won't read a receipt (its safety filter misfired on a
/// handwritten delivery challan, Dec 2026), the receipt is still saved —
/// read from its printed text and flagged — instead of failing with
/// "Apple Intelligence isn't available".
final class ModelDeclinedTests: XCTestCase {
    func testADeclinedReceiptIsReadFromItsTextAndFlagged() throws {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *) else { throw XCTSkip("needs iOS 26") }
        let text = "DELIVERY CHALLAN\nNeeshi Jewells\nDate 29/11/26\nGSTIN\nTotal\n12,500.00"
        let declined = LanguageModelSession.GenerationError.guardrailViolation(.init(debugDescription: "unsafe"))
        let reason = FoundationModelsService.declineReason(declined)
        XCTAssertTrue(reason.contains("safety filter"), reason)
        XCTAssertFalse(reason.contains("isn't available"))

        let reading = FoundationModelsService.printedTextReading(ocrText: text, layoutText: nil, reason: reason)
        XCTAssertTrue(reading.needsReview)
        XCTAssertTrue(reading.reviewReason.contains("safety filter"), reading.reviewReason)
        XCTAssertEqual(reading.amount, "12500.00")

        let other = FoundationModelsService.declineReason(CocoaError(.featureUnsupported))
        XCTAssertTrue(other.contains("couldn't read this receipt"), other)
        #else
        throw XCTSkip("FoundationModels not in this SDK")
        #endif
    }
}
