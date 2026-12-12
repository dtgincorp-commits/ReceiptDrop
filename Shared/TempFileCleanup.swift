import Foundation

/// Removes what the app's own temporary folder still holds from earlier
/// sessions: copies made for sharing receipts, the zip from sharing a whole
/// category, exported archives, and anything a crash left mid-backup or
/// mid-restore. iOS empties this folder eventually, but not on any schedule,
/// and a category zip is as big as all of that category's photos.
///
/// Called once at launch, before anything could be sharing or exporting.
/// Only names this app creates are touched; everything else in the folder
/// (for example copies the system makes for its pickers) is left alone.
enum TempFileCleanup {
    static let folderNames: Set<String> = ["SharedReceipts", "SharedCategory"]
    static let folderPrefixes = ["ReceiptDropArchive_", "ReceiptDropRestore_"]

    @discardableResult
    static func removeLeftovers(in folder: URL = FileManager.default.temporaryDirectory) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return 0 }
        var removed = 0
        for item in items where isLeftover(item.lastPathComponent) {
            if (try? fm.removeItem(at: item)) != nil { removed += 1 }
        }
        return removed
    }

    /// Top-level zips are always this app's: `LocalReceiptStore.zipFolder`
    /// writes every archive, backup and category zip there.
    static func isLeftover(_ name: String) -> Bool {
        folderNames.contains(name)
            || folderPrefixes.contains { name.hasPrefix($0) }
            || name.lowercased().hasSuffix(".zip")
    }
}
