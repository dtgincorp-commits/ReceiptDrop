import XCTest
import UIKit
import UniformTypeIdentifiers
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

// MARK: F2

final class QueueBackupExclusionTests: XCTestCase {
    private let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!

    func testF2_queuedReceiptsAreExcludedFromBackup() throws {
        let usedBefore = defaults.integer(forKey: AppConstants.DefaultsKeys.freeReceiptsUsed)
        let before = Set(SubmissionStore.loadQueue().map(\.id))
        SubmissionStore.enqueueHeld(data: Data("queued".utf8), category: "SecFix_Q", kind: .pdf)
        let entry = try XCTUnwrap(SubmissionStore.loadQueue().first { !before.contains($0.id) })
        defer {
            SubmissionStore.remove(entry)
            defaults.set(usedBefore, forKey: AppConstants.DefaultsKeys.freeReceiptsUsed)
        }
        let folder = try XCTUnwrap(SubmissionStore.pendingFolderURL())
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertNotNil(SubmissionStore.attachmentData(for: entry), "the queued receipt is still readable")
    }

    /// A phone that queued receipts before this fix: the folder exists
    /// without the flag until the next launch's exclusion pass sets it.
    func testF2_launchPassFlagsAnExistingFolder() throws {
        var folder = try XCTUnwrap(SubmissionStore.pendingFolderURL())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = false
        try folder.setResourceValues(values)
        folder.removeAllCachedResourceValues()

        LocalReceiptStore.excludeReceiptsFromBackup()
        folder.removeAllCachedResourceValues()
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }
}

// MARK: F3

final class PDFRenderScaleTests: XCTestCase {
    private func oldScale(_ s: CGSize) -> CGFloat { min(max(1600 / max(s.width, s.height), 1), 3) }

    func testF3_normalPagesRenderExactlyAsBefore() {
        for size in [CGSize(width: 612, height: 792),     // US Letter
                     CGSize(width: 595, height: 842),     // A4
                     CGSize(width: 226, height: 3000),    // 80 mm e-receipt, very long
                     CGSize(width: 226, height: 14_400),  // longest a PDF page can be
                     CGSize(width: 100, height: 100),     // tiny: 3× upscale
                     CGSize(width: 1191, height: 1684)] { // A2-ish
            XCTAssertEqual(PDFRenderScale.scale(for: size), oldScale(size), accuracy: 0.0001, "\(size)")
        }
    }

    func testF3_oversizedPagesAreCappedAtFourMegapixels() {
        for size in [CGSize(width: 10_000, height: 10_000), CGSize(width: 14_400, height: 14_400),
                     CGSize(width: 2216, height: 3086)] {
            let s = PDFRenderScale.scale(for: size)
            XCTAssertLessThanOrEqual(size.width * s * size.height * s, PDFRenderScale.maxPixels + 1, "\(size)")
        }
    }

    func testF3_degenerateSizesDoNotCrash() {
        XCTAssertEqual(PDFRenderScale.scale(for: .zero), 1)
        XCTAssertEqual(PDFRenderScale.scale(for: CGSize(width: 0, height: 500)), 1)
    }

    @available(iOS 26.0, *)
    func testF3_hostileGiantPageRendersSmall() throws {
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 10_000, height: 10_000)).pdfData { ctx in
            ctx.beginPage()
            ("TOTAL 12.34" as NSString).draw(at: CGPoint(x: 100, y: 100), withAttributes: [.font: UIFont.systemFont(ofSize: 200)])
        }
        let jpeg = try XCTUnwrap(FoundationModelsService.renderPDFPage(pdf, at: 0))
        let size = try XCTUnwrap(UIImage(data: jpeg)).size
        XCTAssertEqual(size.width, 2000, accuracy: 1, "10,000-point page drawn at 2000 px (4 MP), not 10,000")
    }

    @available(iOS 26.0, *)
    func testF3_letterPageStillRendersAt1600() throws {
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { $0.beginPage() }
        let size = try XCTUnwrap(UIImage(data: try XCTUnwrap(FoundationModelsService.renderPDFPage(pdf, at: 0)))).size
        XCTAssertEqual(max(size.width, size.height), 1600, accuracy: 1)
    }
}

// MARK: F4

final class SubmitImageEncoderTests: XCTestCase {
    private func image(_ w: Int, _ h: Int, orientation: Int? = nil, png: Bool = false) -> Data {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            UIColor.black.setFill(); ctx.fill(CGRect(x: 10, y: 10, width: w / 3, height: h / 10))
        }
        let out = NSMutableData()
        let type = (png ? UTType.png : UTType.jpeg).identifier as CFString
        let dest = CGImageDestinationCreateWithData(out, type, 1, nil)!
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if let orientation { props[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, img.cgImage!, props as CFDictionary)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    private func oldLine(_ data: Data) -> Data? { UIImage(data: data)?.jpegData(compressionQuality: 0.85) }

    func testF4_photosUpTo12MPAreByteIdenticalToBefore() throws {
        for (w, h) in [(4032, 3024), (3024, 4032), (1200, 2000), (300, 300)] {
            let data = image(w, h)
            XCTAssertEqual(SubmitImageEncoder.jpeg(from: data), oldLine(data), "\(w)x\(h) must be unchanged")
        }
        let png = image(2000, 1500, png: true)
        XCTAssertEqual(SubmitImageEncoder.jpeg(from: png), oldLine(png), "PNG screenshots unchanged")
    }

    func testF4_hugeImagesAreShrunkWithoutAFullDecode() throws {
        for (w, h) in [(8064, 6048), (8000, 8000)] { // 48 MP iPhone photo; hostile square
            let out = try XCTUnwrap(SubmitImageEncoder.jpeg(from: image(w, h)))
            let size = try XCTUnwrap(UIImage(data: out)).size
            XCTAssertEqual(max(size.width, size.height), CGFloat(SubmitImageEncoder.largeImageLongEdge), "\(w)x\(h)")
            XCTAssertEqual(size.width / size.height, CGFloat(w) / CGFloat(h), accuracy: 0.01, "aspect kept")
        }
    }

    func testF4_rotatedLargePhotoKeepsItsUprightShape() throws {
        // EXIF orientation 6 = shot in portrait, stored landscape.
        let data = image(8064, 6048, orientation: 6)
        let before = try XCTUnwrap(UIImage(data: try XCTUnwrap(oldLine(data)))).size
        let after = try XCTUnwrap(UIImage(data: try XCTUnwrap(SubmitImageEncoder.jpeg(from: data)))).size
        XCTAssertEqual(after.width < after.height, before.width < before.height, "still displays portrait")
    }

    func testF4_unreadableDataFallsBackLikeBefore() {
        XCTAssertNil(SubmitImageEncoder.jpeg(from: Data("not an image".utf8)))
        XCTAssertNil(oldLine(Data("not an image".utf8)))
    }

    /// The whole submit pipeline still saves a 48 MP photo at the stored
    /// size (3072), the same as before.
    func testF4_storedPhotoSizeUnchanged() throws {
        let stored = ReceiptFileHash.storedRepresentation(of: try XCTUnwrap(SubmitImageEncoder.jpeg(from: image(8064, 6048))), kind: .image)
        let size = try XCTUnwrap(UIImage(data: stored)).size
        XCTAssertEqual(max(size.width, size.height), CGFloat(ReceiptFileHash.storedMaxPixel))
    }
}

// MARK: F5

final class ZipBombTests: XCTestCase {
    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("ZipBombTests_\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: work) }

    /// A backup-shaped folder holding one `bytes`-long file, zipped the way
    /// the app zips its own backups.
    private func zip(fileBytes: Data, name: String) throws -> URL {
        let folder = work.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: folder.appendingPathComponent("history.json"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try fileBytes.write(to: folder.appendingPathComponent("payload.bin"))
        let zip = try LocalReceiptStore.zipFolder(at: folder, name: name)
        let moved = work.appendingPathComponent("\(name).zip")
        try FileManager.default.moveItem(at: zip, to: moved)
        return moved
    }

    func testF5_bombIsRefusedBeforeAnythingIsWritten() throws {
        let bomb = try zip(fileBytes: Data(count: 40 * 1024 * 1024), name: "bomb") // 40 MB of zeros
        let out = work.appendingPathComponent("out")
        XCTAssertThrowsError(try MinimalZipReader.extract(zipURL: bomb, to: out)) {
            guard case ZipReaderError.tooLarge = $0 else { return XCTFail("wrong error: \($0)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "nothing extracted")
    }

    func testF5_largeRealisticFileStillRestores() throws {
        // 20 MB of incompressible bytes, like a big scanned PDF or photo.
        var bytes = Data(count: 20 * 1024 * 1024)
        bytes.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let real = try zip(fileBytes: bytes, name: "real")
        let out = work.appendingPathComponent("out")
        XCTAssertNoThrow(try MinimalZipReader.extract(zipURL: real, to: out))
    }

    func testF5_smallCompressibleFilesAreFine() throws {
        // CSV / JSON compress well; under 10 MB they are never ratio-checked.
        let csv = Data(String(repeating: "CITY PARKING,2026-12-01,5.00,,receipt.jpg,2026-12-01\n", count: 50_000).utf8)
        let ok = try zip(fileBytes: csv, name: "csv")
        XCTAssertNoThrow(try MinimalZipReader.extract(zipURL: ok, to: work.appendingPathComponent("out")))
    }
}

// MARK: F5 / restore — the app's own backup still round-trips

extension SecurityFixTests {
    func testRestore_appMadeBackupRoundTrips() async throws {
        let entry = try await SubmissionPipeline().run(data: photo(mark: 7), kind: .image, category: category)
        LocalReceiptStore.drainSpoolIntoDocuments()
        let zip = try ArchiveBackupService.buildArchive(label: "SecFixRoundTrip", entries: [entry], includeEverything: true)
        defer { try? FileManager.default.removeItem(at: zip) }

        // Lose the receipt: record and photo.
        SubmissionStore.removeHistory(entry)
        for url in LocalReceiptStore.allExistingFileURLs(category: category, filename: entry.receiptLink) {
            try FileManager.default.removeItem(at: url)
        }
        XCTAssertNil(LocalReceiptStore.existingFileURL(category: category, filename: entry.receiptLink))

        let summary = try RestoreService.restore(zipURL: zip)
        XCTAssertEqual(summary.receiptsRestored, 1)
        XCTAssertTrue(SubmissionStore.loadHistory().contains { $0.id == entry.id }, "record back")
        XCTAssertNotNil(LocalReceiptStore.existingFileURL(category: category, filename: entry.receiptLink), "photo back")
    }
}

// MARK: F6

final class CategoryNameTests: XCTestCase {
    func testF6_everydayNamesAreAccepted() {
        // The owner's real categories, plus shapes people use.
        for name in ["DTG", "HEATHERWOOD", "INDIA TRIP NOV 2026", "MONICA_AUGUST_2026", "MONTERAS", "SAMPLE CATEGORY",
                     "Food/Meals", "TRAVEL 2026", "✈️ TRIPS", "👨‍👩‍👧 FAMILY", "Café & Bar", "R&D (2026)", "A..B", "Q4 - 2026",
                     "  padded  ", "राशन", "家"] {
            XCTAssertNil(CategoryStore.nameProblem(name), name)
        }
    }

    func testF6_escapingOrHiddenNamesAreRefused() {
        for name in ["..", "../X", "../../Library", "A/../../B", "/etc", ".hidden", ".", "TAB\there",
                     "NEW\nLINE", "NUL\u{0}", "gpj\u{202E}exe", "x\u{2066}y"] {
            XCTAssertNotNil(CategoryStore.nameProblem(name), name.debugDescription)
        }
    }

    func testF6_renameRefusesAnEscapingName() {
        XCTAssertThrowsError(try CategoryRenameService.rename("ANYTHING", to: "../../Library")) {
            guard case CategoryRenameService.RenameError.invalidName = $0 else { return XCTFail("wrong error: \($0)") }
        }
    }

    func testF6_restoreIntoATypedCategoryRefusesAnEscapingName() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("F6_\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("[]".utf8).write(to: folder.appendingPathComponent("history.json"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        let zip = try LocalReceiptStore.zipFolder(at: folder, name: "f6")
        defer { try? FileManager.default.removeItem(at: zip) }
        let before = CategoryStore.shared.categories
        XCTAssertThrowsError(try RestoreService.restore(zipURL: zip, targetCategory: "../ESCAPE"))
        XCTAssertEqual(CategoryStore.shared.categories, before, "no category added")
    }
}

// MARK: F7

final class CSVCarriageReturnTests: XCTestCase {
    private let category = "SecFixCSV_\(UUID().uuidString.prefix(6))"

    override func tearDownWithError() throws {
        let fm = FileManager.default
        for root in [fm.urls(for: .documentDirectory, in: .userDomainMask).first,
                     fm.containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroupID)] {
            if let root { try? fm.removeItem(at: root.appendingPathComponent("Receipts").appendingPathComponent(category)) }
        }
    }

    func testF7_carriageReturnIsQuoted() {
        XCTAssertEqual(LocalReceiptStore.csvField("line1\rline2"), "\"line1\rline2\"")
        XCTAssertEqual(LocalReceiptStore.csvField("plain"), "plain", "ordinary text unchanged")
        XCTAssertEqual(LocalReceiptStore.csvField("a,b"), "\"a,b\"", "commas as before")
        XCTAssertEqual(LocalReceiptStore.csvField("=1+1"), "'=1+1", "formula guard as before")
    }

    func testF7_rowWithCarriageReturnReadsBackIntact() throws {
        try LocalReceiptStore.restoreRow(["Vendor line1\rline2", "2026-12-01", "5.00", "note\rmore", "f.jpg", "2026-12-01"],
                                         category: category)
        let fields = try XCTUnwrap(LocalReceiptStore.rowFields(
            category: category, vendor: "Vendor line1\rline2", workDate: "2026-12-01", amount: "5.00", receiptFilename: "f.jpg"))
        XCTAssertEqual(fields[0], "Vendor line1\rline2")
        XCTAssertEqual(fields[3], "note\rmore")
    }
}

// MARK: F8

final class CachedSubscriptionTests: XCTestCase {
    private let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!
    private let keys = [AppConstants.DefaultsKeys.isSubscribed, AppConstants.DefaultsKeys.subscriptionExpiry,
                        AppConstants.DefaultsKeys.subscriptionGrandfathered, AppConstants.DefaultsKeys.entitlementCheckedAt]
    private var saved: [Any?] = []

    override func setUp() {
        saved = keys.map { defaults.object(forKey: $0) }
        defaults.set(false, forKey: AppConstants.DefaultsKeys.subscriptionGrandfathered)
    }
    override func tearDown() {
        for (k, v) in zip(keys, saved) { v == nil ? defaults.removeObject(forKey: k) : defaults.set(v, forKey: k) }
    }

    private func cache(subscribed: Bool, expiresInDays days: Double?) {
        ReceiptAllowance.updateEntitlementCache(isSubscribed: subscribed,
                                                expiry: days.map { Date(timeIntervalSinceNow: $0 * 86_400) })
    }

    func testF8_activeSubscriptionUnlocks() {
        cache(subscribed: true, expiresInDays: 200)
        XCTAssertTrue(ReceiptAllowance.isUnlimited)
    }

    func testF8_justRenewedButAppNotOpenedStillUnlocks() {
        cache(subscribed: true, expiresInDays: -3) // renewal due 3 days ago, cache not refreshed yet
        XCTAssertTrue(ReceiptAllowance.isUnlimited, "grace period protects paying users")
    }

    func testF8_longExpiredCacheNoLongerUnlocks() {
        cache(subscribed: true, expiresInDays: -400)
        XCTAssertFalse(ReceiptAllowance.isUnlimited)
    }

    func testF8_cacheWithoutExpiryTrustedAsBefore() {
        defaults.set(true, forKey: AppConstants.DefaultsKeys.isSubscribed)
        defaults.removeObject(forKey: AppConstants.DefaultsKeys.subscriptionExpiry)
        XCTAssertTrue(ReceiptAllowance.isUnlimited)
    }

    func testF8_grandfatheredUsersUnaffected() {
        cache(subscribed: false, expiresInDays: nil)
        defaults.set(true, forKey: AppConstants.DefaultsKeys.subscriptionGrandfathered)
        XCTAssertTrue(ReceiptAllowance.isUnlimited)
    }

    func testF8_notSubscribedStaysLocked() {
        cache(subscribed: false, expiresInDays: nil)
        XCTAssertFalse(ReceiptAllowance.isUnlimited)
    }
}

// MARK: F9

final class ExchangeRateBoundsTests: XCTestCase {
    private func rate(_ value: String, to code: String = "USD") throws -> Double {
        try CurrencyConversionService.parseRate(Data(#"{"date":"2026-12-01","rates":{"\#(code)":\#(value)}}"#.utf8), to: code)
    }

    func testF9_realRatesAccepted() throws {
        XCTAssertEqual(try rate("0.01079"), 0.01079)          // INR → USD
        XCTAssertEqual(try rate("0.0000612"), 0.0000612)      // IDR → USD
        XCTAssertEqual(try rate("16342.5", to: "IDR"), 16342.5) // USD → IDR
        XCTAssertEqual(try rate("1.0"), 1.0)
    }

    func testF9_absurdRatesRefused() {
        for bad in ["1e300", "0.0000000001", "2000000", "0", "-1"] {
            XCTAssertThrowsError(try rate(bad), bad)
        }
    }
}

// MARK: F10

final class FreeCountKeychainTests: XCTestCase {
    private let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!
    private let usedKey = AppConstants.DefaultsKeys.freeReceiptsUsed
    private var savedState: [Any?] = []
    private let stateKeys = [AppConstants.DefaultsKeys.freeReceiptsUsed, AppConstants.DefaultsKeys.subscriptionGrandfathered,
                             AppConstants.DefaultsKeys.isSubscribed, AppConstants.DefaultsKeys.subscriptionExpiry,
                             AppConstants.DefaultsKeys.entitlementCheckedAt]
    private var savedKeychain: String?

    override func setUp() {
        savedState = stateKeys.map { defaults.object(forKey: $0) }
        savedKeychain = KeychainHelper.get("freeReceiptsUsed")
        ReceiptAllowance.resetForTesting()
        defaults.set(false, forKey: AppConstants.DefaultsKeys.subscriptionGrandfathered) // a new App Store user
    }

    override func tearDown() {
        for (k, v) in zip(stateKeys, savedState) { v == nil ? defaults.removeObject(forKey: k) : defaults.set(v, forKey: k) }
        if let savedKeychain { KeychainHelper.set(savedKeychain, for: "freeReceiptsUsed") } else { KeychainHelper.delete("freeReceiptsUsed") }
    }

    private var queued: Int { SubmissionStore.loadQueue().count }

    func testF10_countSurvivesDeleteAndReinstall() {
        for _ in 0..<3 { ReceiptAllowance.recordUse() }
        XCTAssertEqual(ReceiptAllowance.used - queued, 3)
        defaults.removeObject(forKey: usedKey) // what deleting the app does to its settings
        XCTAssertEqual(ReceiptAllowance.used - queued, 3, "Keychain still remembers")
    }

    func testF10_upgradingUserKeepsTheirExactCount() {
        // Today's version wrote only to settings.
        defaults.set(7, forKey: usedKey)
        XCTAssertEqual(ReceiptAllowance.used - queued, 7, "no change on upgrade")
        ReceiptAllowance.recordUse()
        XCTAssertEqual(ReceiptAllowance.used - queued, 8)
        XCTAssertEqual(KeychainHelper.get("freeReceiptsUsed"), "8", "now mirrored")
    }

    func testF10_subscribersAndEarlyUsersAreNeverCounted() {
        defaults.set(true, forKey: AppConstants.DefaultsKeys.subscriptionGrandfathered)
        ReceiptAllowance.recordUse()
        XCTAssertNil(KeychainHelper.get("freeReceiptsUsed"))
        XCTAssertTrue(ReceiptAllowance.canAdd(100))
    }

    func testF10_resetClearsBoth() {
        ReceiptAllowance.recordUse()
        ReceiptAllowance.resetForTesting()
        XCTAssertNil(KeychainHelper.get("freeReceiptsUsed"))
        XCTAssertEqual(defaults.integer(forKey: usedKey), 0)
    }
}

// MARK: F11

extension SecurityFixTests {
    /// The two halves, run the way the Restore button runs them, restore
    /// exactly what the one-call version does.
    func testF11_prepareInBackgroundThenApplyRestores() async throws {
        let entry = try await SubmissionPipeline().run(data: photo(mark: 9), kind: .image, category: category)
        LocalReceiptStore.drainSpoolIntoDocuments()
        let zip = try ArchiveBackupService.buildArchive(label: "SecFixF11", entries: [entry], includeEverything: true)
        defer { try? FileManager.default.removeItem(at: zip) }
        SubmissionStore.removeHistory(entry)

        let prepared = try await Task.detached { try RestoreService.prepare(zipURL: zip) }.value
        XCTAssertFalse(SubmissionStore.loadHistory().contains { $0.id == entry.id }, "prepare changes nothing")
        let summary = try await MainActor.run { try RestoreService.apply(prepared) }
        XCTAssertEqual(summary.receiptsRestored, 1)
        XCTAssertTrue(SubmissionStore.loadHistory().contains { $0.id == entry.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.tempRoot.path), "temp files cleaned up")
    }

    func testF11_failedPrepareLeavesNoTempFiles() throws {
        let notABackup = FileManager.default.temporaryDirectory.appendingPathComponent("F11_\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: notABackup, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: notABackup) }
        try Data("x".utf8).write(to: notABackup.appendingPathComponent("readme.txt"))
        let zip = try LocalReceiptStore.zipFolder(at: notABackup, name: "f11")
        defer { try? FileManager.default.removeItem(at: zip) }
        let before = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()).filter { $0.hasPrefix("ReceiptDropRestore_") }.count
        XCTAssertThrowsError(try RestoreService.prepare(zipURL: zip))
        let after = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()).filter { $0.hasPrefix("ReceiptDropRestore_") }.count
        XCTAssertEqual(after, before)
    }
}

// MARK: F12

extension SecurityFixTests {
    /// Atomic writes must not change what is saved, where, or its backup
    /// exclusion — only how it gets there.
    func testF12_savedPhotoIsCompleteAndStillExcludedFromBackup() async throws {
        let data = photo(mark: 11)
        let entry = try await SubmissionPipeline().run(data: data, kind: .image, category: category)
        var url = try XCTUnwrap(LocalReceiptStore.existingFileURL(category: category, filename: entry.receiptLink))
        let onDisk = try Data(contentsOf: url)
        XCTAssertEqual(onDisk, ReceiptFileHash.storedRepresentation(of: data, kind: .image), "exact bytes")
        XCTAssertEqual(ReceiptFileHash.hash(of: onDisk), entry.fileHash, "duplicate-check hash matches the file")
        LocalReceiptStore.excludeReceiptsFromBackup()
        url.removeAllCachedResourceValues()
        // Exclusion is set on the Receipts root folder and covers everything inside it.
        var root = url
        while root.lastPathComponent != "Receipts" { root.deleteLastPathComponent() }
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            .filter { $0.contains(".tmp") || $0.hasPrefix(".dat") }
        XCTAssertTrue(leftovers.isEmpty, "no temporary files left behind: \(leftovers)")
    }
}

extension CategoryNameTests {
    /// An older version allowed any name; importing into such an existing
    /// category must keep working.
    func testF6_restoreIntoAnExistingOddlyNamedCategoryIsAllowed() throws {
        let legacy = ".LEGACY\(UUID().uuidString.prefix(4))"
        CategoryStore.shared.add(legacy)
        defer {
            if let i = CategoryStore.shared.categories.firstIndex(where: { $0.caseInsensitiveCompare(legacy) == .orderedSame }) {
                CategoryStore.shared.remove(at: IndexSet(integer: i))
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("F6b_\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("[]".utf8).write(to: folder.appendingPathComponent("history.json"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        let zip = try LocalReceiptStore.zipFolder(at: folder, name: "f6b")
        defer { try? FileManager.default.removeItem(at: zip) }
        XCTAssertNoThrow(try RestoreService.restore(zipURL: zip, targetCategory: legacy))
    }
}
