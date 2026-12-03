import Foundation

/// Reads each receipt's photo on this iPhone for its printed-content
/// fingerprint (`ReceiptFingerprint`), for the "same paper saved twice"
/// duplicate check. Runs quietly on foreground like
/// `ReceiptHashBackfillService`: the first run reads every photo once
/// (about a third of a second each); after that only new or replaced
/// photos. Nothing leaves the phone, and a receipt's own fields are never
/// touched — only its fingerprint.
enum ReceiptFingerprintBackfillService {
    @MainActor private static var isRunning = false

    /// Saved in small batches so a long first run shows progress in the
    /// duplicate check, and an interrupted one keeps what it read.
    private static let batchSize = 10

    @MainActor
    static func runOnForeground() {
        guard !isRunning else { return }
        isRunning = true
        Task.detached(priority: .utility) {
            let read = await backfill()
            await MainActor.run {
                isRunning = false
                // The duplicate check runs when the Receipts list loads; tell
                // it there's something new to compare, or the pairs only
                // appear the next time the list happens to reload.
                if read > 0 {
                    NotificationCenter.default.post(name: .receiptDropDidUpdateHistory, object: nil)
                }
            }
        }
    }

    @discardableResult
    static func backfill() async -> Int {
        let pending = SubmissionStore.loadHistory().filter { entry in
            !entry.hasCurrentFingerprint
                && !entry.receiptLink.isEmpty
                && !SubmissionPipeline.isPlaceholderLabel(entry.receiptLink)
        }
        var batch: [UUID: (tokens: [String], source: String)] = [:]
        var total = 0
        for entry in pending {
            guard let url = LocalReceiptStore.existingFileURL(category: entry.category, filename: entry.receiptLink),
                  let data = try? Data(contentsOf: url) else { continue }
            let text = await ReceiptFieldCandidates.readText(data: data, isPDF: url.pathExtension.lowercased() == "pdf")
            // Recorded even when empty, so an unreadable photo isn't read
            // again on every launch.
            batch[entry.id] = (ReceiptFingerprint.tokens(in: text), entry.receiptLink)
            if batch.count >= batchSize {
                total += SubmissionStore.setPrintFingerprints(batch)
                batch = [:]
            }
        }
        total += SubmissionStore.setPrintFingerprints(batch)
        return total
    }
}
