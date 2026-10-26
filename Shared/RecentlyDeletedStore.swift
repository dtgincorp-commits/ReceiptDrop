import Foundation

/// A receipt the user deleted that can still be brought back — everything a
/// restore needs to put it back exactly as it was: the history entry (id,
/// review status, hash and all), the full CSV row (Comments and scan date
/// live only there), and which of its files were kept.
struct DeletedReceipt: Codable, Identifiable {
    var id: UUID { entry.id }
    let entry: HistoryEntry
    /// The CSV row as it stood at deletion, or nil if there wasn't one
    /// (a drifted log). Restore falls back to rebuilding it from `entry`.
    let csvFields: [String]?
    /// Filenames (primary and extras) moved into this receipt's trash
    /// folder. A file that was already missing at deletion isn't listed.
    let storedFiles: [String]
    let deletedAt: Date

    var expiresAt: Date {
        Calendar.current.date(byAdding: .day, value: RecentlyDeletedStore.retentionDays, to: deletedAt) ?? deletedAt
    }
}

/// "Recently Deleted", the same idea as in Photos: deleting a receipt moves
/// it here instead of erasing it, and it stays restorable for
/// `retentionDays` before `purgeExpired` erases it for good.
///
/// Lives in Application Support, not Documents — anything under Documents
/// shows up in the Files app and would read as the receipt still being
/// there. Each receipt gets its own folder (named by its history id) for
/// its files; one `index.json` lists them all. Main-app only, like every
/// delete path that feeds it.
enum RecentlyDeletedStore {
    static let retentionDays = 30
    private static let dirName = "RecentlyDeleted"
    private static let indexName = "index.json"
    /// Month/year deletes trash one receipt after another while the
    /// Recently Deleted screen may be restoring — every read-modify-write
    /// of the index goes through this.
    private static let lock = NSLock()

    // MARK: - Reading

    /// Newest deletion first.
    static func items() -> [DeletedReceipt] {
        lock.lock(); defer { lock.unlock() }
        return loadIndex().sorted { $0.deletedAt > $1.deletedAt }
    }

    /// Where a trashed receipt's file sits, for a thumbnail or preview.
    static func fileURL(for item: DeletedReceipt, filename: String) -> URL? {
        itemFolderURL(item.id)?.appendingPathComponent(filename)
    }

    // MARK: - Delete

    /// Takes the receipt out of the app — history, CSV row and files —
    /// keeping a copy here first. The files are moved before anything else
    /// is touched, so a failure part-way leaves the receipt where it was
    /// rather than half-deleted.
    static func moveToTrash(_ entry: HistoryEntry) throws {
        guard let folder = itemFolderURL(entry.id) else { throw LocalStoreError.appGroupUnavailable }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        excludeFromBackup()

        let csvFields = LocalReceiptStore.rowFields(
            category: entry.category, vendor: entry.vendor, workDate: entry.workDate,
            amount: entry.amount, receiptFilename: entry.receiptLink)

        var stored: [String] = []
        var leftoverCopies: [URL] = []
        do {
            for filename in filenames(of: entry) {
                // Every copy (see `LocalReceiptStore.allExistingFileURLs`):
                // one is kept here, the others are removed once the move is
                // committed, or a spool copy would drain the receipt's
                // photo back into the category.
                let copies = LocalReceiptStore.allExistingFileURLs(category: entry.category, filename: filename)
                guard let first = copies.first else { continue }
                try fm.moveItem(at: first, to: folder.appendingPathComponent(filename))
                stored.append(filename)
                leftoverCopies.append(contentsOf: copies.dropFirst())
            }
        } catch {
            // Put back what already moved, so nothing is lost.
            for filename in stored {
                try? LocalReceiptStore.importFile(
                    from: folder.appendingPathComponent(filename), category: entry.category, filename: filename)
            }
            try? fm.removeItem(at: folder)
            throw error
        }

        let item = DeletedReceipt(entry: entry, csvFields: csvFields, storedFiles: stored, deletedAt: Date())
        lock.lock()
        var index = loadIndex()
        index.removeAll { $0.id == item.id }
        index.append(item)
        let saved = saveIndex(index)
        lock.unlock()
        guard saved else {
            for filename in stored {
                try? LocalReceiptStore.importFile(
                    from: folder.appendingPathComponent(filename), category: entry.category, filename: filename)
            }
            try? fm.removeItem(at: folder)
            throw CocoaError(.fileWriteUnknown)
        }

        for url in leftoverCopies { try? fm.removeItem(at: url) }
        SubmissionStore.removeHistory(entry)
        try? LocalReceiptStore.removeRow(
            category: entry.category, vendor: entry.vendor, workDate: entry.workDate,
            amount: entry.amount, receiptFilename: entry.receiptLink)
    }

    // MARK: - Restore

    /// Puts each receipt back: files into its category folder, its CSV row,
    /// and its history entry with the same id. Returns the categories the
    /// restored receipts belong to — the caller re-adds any that were
    /// deleted along with them (`CategoryStore` is main-thread state, so
    /// this doesn't touch it).
    @discardableResult
    static func restore(_ items: [DeletedReceipt]) -> Set<String> {
        var categories: Set<String> = []
        var restoredIDs: Set<UUID> = []
        for item in items {
            let entry = item.entry
            guard let folder = itemFolderURL(item.id) else { continue }
            var filesOK = true
            for filename in item.storedFiles {
                let source = folder.appendingPathComponent(filename)
                do {
                    try LocalReceiptStore.importFile(from: source, category: entry.category, filename: filename)
                } catch {
                    filesOK = false
                }
            }
            // A file that couldn't go back keeps the whole receipt in
            // Recently Deleted, so the user can try again rather than end
            // up with a receipt whose photo is gone.
            guard filesOK else { continue }

            let fields = item.csvFields ?? [
                entry.vendor, entry.workDate, entry.amount, "",
                entry.receiptLink, LocalReceiptStore.dateString(entry.timestamp),
            ]
            try? LocalReceiptStore.restoreRow(fields, category: entry.category)
            SubmissionStore.mergeHistory([entry])
            try? FileManager.default.removeItem(at: folder)
            categories.insert(entry.category)
            restoredIDs.insert(item.id)
        }
        removeFromIndex(restoredIDs)
        return categories
    }

    // MARK: - Erase

    /// Erases receipts for good — the only way out of Recently Deleted
    /// besides restoring or expiring.
    static func permanentlyDelete(_ items: [DeletedReceipt]) {
        for item in items {
            if let folder = itemFolderURL(item.id) {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        removeFromIndex(Set(items.map(\.id)))
    }

    /// Erases everything deleted more than `retentionDays` ago. Cheap when
    /// there's nothing to do, so it's run on every foreground.
    static func purgeExpired(now: Date = Date()) {
        let expired = items().filter { $0.expiresAt <= now }
        guard !expired.isEmpty else { return }
        permanentlyDelete(expired)
    }

    // MARK: - Storage

    private static func filenames(of entry: HistoryEntry) -> [String] {
        var names: [String] = []
        if !entry.receiptLink.isEmpty, !SubmissionPipeline.isPlaceholderLabel(entry.receiptLink) {
            names.append(entry.receiptLink)
        }
        names.append(contentsOf: entry.extraFiles)
        return names
    }

    private static func rootURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(dirName, isDirectory: true)
    }

    private static func itemFolderURL(_ id: UUID) -> URL? {
        rootURL()?.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Same fixed privacy stance as `LocalReceiptStore.excludeReceiptsFromBackup`:
    /// receipt images don't ride along in iCloud device backups, deleted or not.
    private static func excludeFromBackup() {
        guard var root = rootURL() else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    private static func removeFromIndex(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var index = loadIndex()
        index.removeAll { ids.contains($0.id) }
        saveIndex(index)
    }

    /// Callers hold `lock`.
    private static func loadIndex() -> [DeletedReceipt] {
        guard let url = rootURL()?.appendingPathComponent(indexName),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([DeletedReceipt].self, from: data)) ?? []
    }

    /// Callers hold `lock`.
    @discardableResult
    private static func saveIndex(_ index: [DeletedReceipt]) -> Bool {
        guard let root = rootURL(),
              let data = try? JSONEncoder().encode(index) else { return false }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (try? data.write(to: root.appendingPathComponent(indexName), options: .atomic)) != nil
    }
}
