import XCTest
@testable import ReceiptDrop

/// A backup zip from someone else is untrusted: its receipt list's category
/// and file names become folder and file paths during Restore. A name that
/// climbs out with ".." must be refused before anything on the phone
/// changes, while names users can really create (including "Food/Meals")
/// must still restore.
final class RestoreSafetyTests: XCTestCase {
    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreSafetyTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDir)
    }

    func testNamesThatStayInsideAreAccepted() {
        for name in ["DTG", "Food/Meals", "receipt_2026-12-01_ab12.jpg", "A..B", "..hidden", "", "Manual Data Entry"] {
            XCTAssertTrue(RestoreService.isSafePathComponent(name), name)
        }
    }

    func testNamesThatEscapeAreRejected() {
        for name in ["..", "../Library", "../../Library/Preferences", "DTG/../../x", "/etc", "a/..", "x\0y"] {
            XCTAssertFalse(RestoreService.isSafePathComponent(name), name)
        }
    }

    func testValidateRejectsEscapingCategory() throws {
        let (history, manifest) = try writeBackup(category: "../../Library", filename: "r.jpg")
        XCTAssertThrowsError(try RestoreService.validateNames(historyURL: history, manifestURL: manifest)) {
            guard case RestoreError.unsafeBackup = $0 else { return XCTFail("wrong error: \($0)") }
        }
    }

    func testValidateRejectsEscapingFilename() throws {
        let (history, manifest) = try writeBackup(category: "DTG", filename: "../../../Library/x.plist")
        XCTAssertThrowsError(try RestoreService.validateNames(historyURL: history, manifestURL: manifest))
    }

    func testValidateRejectsEscapingExtraFile() throws {
        let (history, manifest) = try writeBackup(category: "DTG", filename: "r.jpg", extraFiles: ["../x.jpg"])
        XCTAssertThrowsError(try RestoreService.validateNames(historyURL: history, manifestURL: manifest))
    }

    func testValidateRejectsEscapingManifestCategory() throws {
        let (history, manifest) = try writeBackup(category: "DTG", filename: "r.jpg", manifestCategories: ["../evil"])
        XCTAssertThrowsError(try RestoreService.validateNames(historyURL: history, manifestURL: manifest))
    }

    func testValidateAcceptsRealBackupNames() throws {
        let (history, manifest) = try writeBackup(category: "Food/Meals", filename: "receipt_1.jpg",
                                                  extraFiles: ["receipt_1_2.pdf"], manifestCategories: ["Food/Meals", "DTG"])
        XCTAssertNoThrow(try RestoreService.validateNames(historyURL: history, manifestURL: manifest))
    }

    /// End to end: a tampered zip is refused and leaves history and the
    /// category list exactly as they were.
    func testTamperedZipChangesNothing() throws {
        let folder = workDir.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = "RESTORESAFETY\(UUID().uuidString.prefix(6))"
        _ = try writeBackup(category: "../\(marker)", filename: "r.jpg", manifestCategories: [marker], in: folder)
        let zip = try LocalReceiptStore.zipFolder(at: folder, name: "tampered")
        defer { try? FileManager.default.removeItem(at: zip) }

        let historyBefore = SubmissionStore.loadHistory().map(\.id)
        let categoriesBefore = CategoryStore.shared.categories

        XCTAssertThrowsError(try RestoreService.restore(zipURL: zip)) {
            guard case RestoreError.unsafeBackup = $0 else { return XCTFail("wrong error: \($0)") }
        }
        XCTAssertEqual(SubmissionStore.loadHistory().map(\.id), historyBefore)
        XCTAssertEqual(CategoryStore.shared.categories, categoriesBefore)
    }

    @discardableResult
    private func writeBackup(category: String, filename: String, extraFiles: [String] = [],
                             manifestCategories: [String] = [], in folder: URL? = nil) throws -> (URL, URL) {
        let dir = folder ?? workDir!
        var entry = HistoryEntry(category: category, vendor: "Test Vendor", workDate: "2026-12-01",
                                 amount: "10.00", receiptLink: filename, timestamp: Date())
        entry.extraFiles = extraFiles
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let historyURL = dir.appendingPathComponent("history.json")
        try encoder.encode([entry]).write(to: historyURL)
        let manifestURL = dir.appendingPathComponent("manifest.json")
        try JSONSerialization.data(withJSONObject: ["categories": manifestCategories]).write(to: manifestURL)
        return (historyURL, manifestURL)
    }
}
