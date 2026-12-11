import Foundation

/// Reads and writes the submission history and retry queue, both persisted in
/// App Group storage so the share extension can write them while the main app
/// is backgrounded, and the main app can read them when it foregrounds.
///
/// - History lives as a Codable array in App Group defaults (newest first,
///   capped at ~200 entries).
/// - Failed submissions park their bytes as a file in the App Group container
///   plus a Codable queue entry in defaults, so the main app can retry them.
enum SubmissionStore {
    private static let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!
    // Was 200 — silently dropped older receipts from history (and therefore
    // from Rebuild Log and any future backup/export), well within realistic
    // usage. 10,000 costs a few MB of UserDefaults, which is fine.
    private static let historyLimit = 10_000
    private static let pendingDirName = "PendingReceipts"

    // MARK: - History

    static func loadHistory() -> [HistoryEntry] {
        decode([HistoryEntry].self, key: AppConstants.DefaultsKeys.history) ?? []
    }

    /// The single chokepoint every ingest path converges on — share sheet,
    /// photo library, camera, document scan, Live Text, Files import, manual
    /// entry, and batch submit all end up calling this exact function (see
    /// `SubmissionPipeline.run`/`recordManualEntry`/`saveWithoutExtraction`/
    /// `runTextOnly`). That makes it the one place `ReceiptAllowance.recordUse()`
    /// needs to be called from to gate the free tier — every other path is
    /// reachable through here, so there is nothing else to hook.
    ///
    /// `mergeHistory` below is the deliberate exception — see its own
    /// comment for why Restore must not call `recordUse()`.
    static func appendHistory(_ entry: HistoryEntry) {
        var entry = entry
        // Every receipt carries its own currency, so changing the home
        // currency (or the iPhone's Region) later never relabels it — see
        // `pinMissingCurrencies`.
        if entry.currencyCode.isEmpty { entry.currencyCode = AppCurrency.current.resolvedCode }
        var items = loadHistory()
        items.insert(entry, at: 0)
        if items.count > historyLimit { items = Array(items.prefix(historyLimit)) }
        encode(items, key: AppConstants.DefaultsKeys.history)
        ReceiptAllowance.recordUse()
    }

    static func removeHistory(_ entry: HistoryEntry) {
        var items = loadHistory()
        items.removeAll { $0.id == entry.id }
        encode(items, key: AppConstants.DefaultsKeys.history)
    }

    /// Merges `entries` into history: skips any whose id already exists,
    /// inserts the rest, and re-sorts newest-first. Used by Restore, which
    /// needs to merge a whole backup's entries at once without disturbing
    /// the overall newest-first order the way repeated `appendHistory` calls
    /// would. Returns the count actually added (for a user-facing summary).
    ///
    /// Deliberately does NOT call `ReceiptAllowance.recordUse()` the way
    /// `appendHistory` does. This is Restore replaying the user's own
    /// backup, not new scanning — a user reinstalling and restoring a
    /// 400-receipt backup must land back where they were, not get instantly
    /// walled by a counter that just charged them for their own history.
    @discardableResult
    static func mergeHistory(_ entries: [HistoryEntry]) -> Int {
        var items = loadHistory()
        let existingIDs = Set(items.map { $0.id })
        let newOnes = entries.filter { !existingIDs.contains($0.id) }
        items.append(contentsOf: newOnes)
        items.sort { $0.timestamp > $1.timestamp }
        if items.count > historyLimit { items = Array(items.prefix(historyLimit)) }
        encode(items, key: AppConstants.DefaultsKeys.history)
        return newOnes.count
    }

    /// Replaces an existing entry (matched by id) with an edited version.
    static func updateHistory(_ entry: HistoryEntry) {
        var items = loadHistory()
        guard let index = items.firstIndex(where: { $0.id == entry.id }) else { return }
        items[index] = entry
        encode(items, key: AppConstants.DefaultsKeys.history)
    }

    /// Saves the currency on receipts that have none — receipts from before
    /// every receipt carried one. They were shown in the home currency, so
    /// that's what they get (USD for a US iPhone): without it, picking ₹ in
    /// Settings or moving the iPhone's Region to India showed a $13.09
    /// Chipotle receipt as ₹13.09 and added dollars to rupees in the total.
    /// Only fills empty currencies; never changes one already saved. Runs
    /// on foreground and is a no-op once every receipt has one.
    @discardableResult
    static func pinMissingCurrencies(to code: String = AppCurrency.current.resolvedCode) -> Int {
        var items = loadHistory()
        var count = 0
        for index in items.indices where items[index].currencyCode.isEmpty {
            items[index].currencyCode = code
            count += 1
        }
        if count > 0 { encode(items, key: AppConstants.DefaultsKeys.history) }
        return count
    }

    /// Sets only the printed-content fingerprint on each entry, on the
    /// history as it is NOW — the fingerprint sweep reads photos for a
    /// while, and writing back whole entries it loaded earlier would undo
    /// an edit made in the meantime. Skipped when the photo was replaced
    /// since it was read.
    @discardableResult
    static func setPrintFingerprints(_ fingerprints: [UUID: (tokens: [String], source: String)]) -> Int {
        guard !fingerprints.isEmpty else { return 0 }
        var items = loadHistory()
        var count = 0
        for index in items.indices {
            guard let read = fingerprints[items[index].id], items[index].receiptLink == read.source else { continue }
            items[index].printFingerprint = read.tokens
            items[index].printFingerprintSource = read.source
            count += 1
        }
        if count > 0 { encode(items, key: AppConstants.DefaultsKeys.history) }
        return count
    }

    /// Replaces multiple entries at once (matched by id), re-encoding the
    /// whole history array only once regardless of how many changed — used
    /// by the vendor-type backfill, which may touch many entries in one run;
    /// calling `updateHistory` in a loop would reload/re-save on every entry.
    @discardableResult
    static func updateHistoryEntries(_ updates: [HistoryEntry]) -> Int {
        guard !updates.isEmpty else { return 0 }
        var items = loadHistory()
        let updatesByID = Dictionary(uniqueKeysWithValues: updates.map { ($0.id, $0) })
        var count = 0
        for index in items.indices {
            if let replacement = updatesByID[items[index].id] {
                items[index] = replacement
                count += 1
            }
        }
        encode(items, key: AppConstants.DefaultsKeys.history)
        return count
    }

    // MARK: - Retry queue

    static func loadQueue() -> [QueueEntry] {
        decode([QueueEntry].self, key: AppConstants.DefaultsKeys.retryQueue) ?? []
    }

    /// Persist the attachment bytes to disk and record a queue entry for a
    /// submission that was actually attempted and failed (network error, API
    /// error, etc.) — `error` is shown to the user as the reason.
    static func enqueue(data: Data, category: String, kind: ReceiptKind, error: String) {
        let filename = parkFile(data: data, kind: kind)
        var items = loadQueue()
        items.insert(
            QueueEntry(category: category, filename: filename, kind: kind,
                       error: error, timestamp: Date()),
            at: 0)
        encode(items, key: AppConstants.DefaultsKeys.retryQueue)
    }

    /// Persist the attachment bytes to disk and record a *pending* queue
    /// entry — for a submission that hasn't been attempted yet, not one that
    /// failed. Built for the share extension's multi-photo batch path: the
    /// extension can't safely run `SubmissionPipeline`'s AI round-trip
    /// itself (see the plan doc's "critical constraint" section — the
    /// extension process can be killed right after it calls
    /// `completeRequest`), so it parks the bytes here instead and the main
    /// app runs them through the pipeline on next launch/foreground via
    /// `PendingSubmissionProcessor`, exactly like any other queued retry.
    ///
    /// Deliberately a separate function from `enqueue` rather than
    /// `enqueue(..., error: "")` or some neutral placeholder string —
    /// `error` is user-facing text explaining a real failure, and an
    /// untried item isn't one. `QueueEntry.isPending` is the actual signal
    /// the Retry Queue UI uses to tell the two apart.
    static func enqueuePending(data: Data, category: String, kind: ReceiptKind) {
        let filename = parkFile(data: data, kind: kind)
        var items = loadQueue()
        items.insert(
            QueueEntry(category: category, filename: filename, kind: kind,
                       error: "", timestamp: Date(), isPending: true),
            at: 0)
        encode(items, key: AppConstants.DefaultsKeys.retryQueue)
    }

    /// Parks a receipt the user asked to deal with later, rather than now.
    ///
    /// Identical to `enqueuePending` except that the entry is marked held, so
    /// `PendingSubmissionProcessor` leaves it alone on foreground and the
    /// overnight background task picks it up instead. The bytes are written
    /// exactly the same way — "later" must not mean "less durable".
    static func enqueueHeld(data: Data, category: String, kind: ReceiptKind) {
        let filename = parkFile(data: data, kind: kind)
        var items = loadQueue()
        items.insert(
            QueueEntry(category: category, filename: filename, kind: kind,
                       error: "", timestamp: Date(), isPending: true, isHeld: true),
            at: 0)
        encode(items, key: AppConstants.DefaultsKeys.retryQueue)
    }

    /// Writes `data` into the App Group's PendingReceipts folder under a
    /// fresh UUID filename, shared by `enqueue` and `enqueuePending`.
    private static func parkFile(data: Data, kind: ReceiptKind) -> String {
        let filename = "\(UUID().uuidString).\(kind.fileExtension)"
        if let url = fileURL(for: filename) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Every time, not just at launch: the share extension parks
            // receipts here too, and the folder can be recreated mid-session.
            excludeFolderFromBackup()
            try? data.write(to: url, options: .atomic) // never a half-written file
        }
        return filename
    }

    /// Queued receipts are full photos waiting to be read; like saved ones
    /// (`LocalReceiptStore.excludeReceiptsFromBackup`) they stay out of
    /// iCloud and device backups, as the App Store listing promises.
    /// Flagging the folder covers every file in it, existing ones included.
    @discardableResult
    static func excludeFolderFromBackup() -> Bool {
        guard var folder = pendingFolderURL() else { return false }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        return (try? folder.setResourceValues(values)) != nil
    }

    /// Remove a queue entry and delete its parked file.
    static func remove(_ entry: QueueEntry) {
        if let url = fileURL(for: entry.filename) {
            try? FileManager.default.removeItem(at: url)
        }
        var items = loadQueue()
        items.removeAll { $0.id == entry.id }
        encode(items, key: AppConstants.DefaultsKeys.retryQueue)
    }

    static func attachmentData(for entry: QueueEntry) -> Data? {
        guard let url = fileURL(for: entry.filename) else { return nil }
        return try? Data(contentsOf: url)
    }

    // MARK: - Paths

    private static func fileURL(for filename: String) -> URL? {
        pendingFolderURL()?.appendingPathComponent(filename)
    }

    static func pendingFolderURL() -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppConstants.appGroupID)?
            .appendingPathComponent(pendingDirName, isDirectory: true)
    }

    // MARK: - Codable helpers

    private static func decode<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func encode<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
