import XCTest
@testable import ReceiptDrop

/// Cloud AI switched off for 1.0 (`AppConstants.cloudAIEnabled`): receipts
/// are read only on the iPhone, and older iPhones get a better pre-filled form.
final class AppleOnlyReadingTests: XCTestCase {
    private let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!
    private var savedProvider: Any?

    override func setUp() { savedProvider = defaults.object(forKey: AppConstants.DefaultsKeys.extractionProvider) }
    override func tearDown() { defaults.set(savedProvider, forKey: AppConstants.DefaultsKeys.extractionProvider) }

    func testCloudAIIsOffForThisRelease() {
        XCTAssertFalse(AppConstants.cloudAIEnabled)
    }

    func testAPreviouslyChosenCloudProviderBecomesAppleOnDevice() {
        defaults.set(ExtractionProvider.claude.rawValue, forKey: AppConstants.DefaultsKeys.extractionProvider)
        XCTAssertEqual(ExtractionSettings.provider, .appleOnDevice)
        // The saved choice itself is left alone, not erased.
        XCTAssertEqual(defaults.string(forKey: AppConstants.DefaultsKeys.extractionProvider), "claude")
    }

    func testCloudProvidersAreBlockedEvenIfAskedForDirectly() {
        for provider in ExtractionProvider.allCases where provider != .appleOnDevice {
            XCTAssertThrowsError(try ExtractionSettings.assertProviderAllowed(provider), "\(provider)")
        }
        XCTAssertNoThrow(try ExtractionSettings.assertProviderAllowed(.appleOnDevice))
    }

    /// The older-iPhone form now uses the country-aware reader: on the Kailas
    /// coffee bill it pre-fills the ₹95 actually paid.
    func testTheFormPrefillsTheRupeeAmountPaid() {
        let guesses = ManualEntryOCRPrefill.formGuesses(
            flat: IndiaReceiptFixtures.kailasCoffeeFlat, layout: IndiaReceiptFixtures.kailasCoffeeRows,
            fallbackText: IndiaReceiptFixtures.kailasCoffeeRows)
        XCTAssertEqual(guesses.amount, "95.00")
        XCTAssertFalse((guesses.vendor ?? "").isEmpty)
    }

    func testTheFormFallsBackToTheOlderGuessWhenTheReaderFindsNothing() {
        let guesses = ManualEntryOCRPrefill.formGuesses(flat: "", layout: nil, fallbackText: "TOTAL $12.34")
        XCTAssertEqual(guesses.amount, ManualEntryOCRPrefill.likelyGrandTotal(in: "TOTAL $12.34"))
    }
}
