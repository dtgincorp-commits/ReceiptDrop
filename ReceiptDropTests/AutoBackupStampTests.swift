import XCTest
@testable import ReceiptDrop

/// A backup that fails must not count as done, or the next attempt waits a
/// full week with nothing saved.
final class AutoBackupStampTests: XCTestCase {
    private var saved: Date?

    override func setUp() { saved = BackupSettings.lastBackupDate }
    override func tearDown() { BackupSettings.lastBackupDate = saved }

    private struct DiskFull: Error {}
    private let earlier = Date(timeIntervalSince1970: 1_700_000_000)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testAFailedBackupLeavesTheLastDateAloneSoItRetries() {
        BackupSettings.lastBackupDate = earlier
        let stamped = AutoBackupService.runBackup(build: { throw DiskFull() }, now: now)
        XCTAssertFalse(stamped)
        XCTAssertEqual(BackupSettings.lastBackupDate, earlier)
    }

    func testAFailedFirstBackupStaysUnstamped() {
        BackupSettings.lastBackupDate = nil
        AutoBackupService.runBackup(build: { throw DiskFull() }, now: now)
        XCTAssertNil(BackupSettings.lastBackupDate)
    }

    func testASuccessfulBackupIsStamped() {
        BackupSettings.lastBackupDate = earlier
        let stamped = AutoBackupService.runBackup(build: { URL(fileURLWithPath: "/tmp/x.zip") }, now: now)
        XCTAssertTrue(stamped)
        XCTAssertEqual(BackupSettings.lastBackupDate, now)
    }

    func testNoReceiptsCountsAsDoneSoItDoesNotRetryEveryOpen() {
        BackupSettings.lastBackupDate = earlier
        AutoBackupService.runBackup(build: { throw ArchiveBackupError.noReceipts }, now: now)
        XCTAssertEqual(BackupSettings.lastBackupDate, now)
    }
}
