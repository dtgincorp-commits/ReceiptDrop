import SwiftUI
import UIKit

/// Gathers receipts' photos/PDFs for the system share sheet (Messages, Mail,
/// WhatsApp, AirDrop, …). Photos only — no summary text or CSV, by design.
///
/// The files are copied to a temp folder under readable names ("Home Depot
/// 2026-10-01.jpg") rather than shared from where they live: the stored
/// names are timestamps plus random bits, which is what the recipient
/// would otherwise see as the attachment name in Mail or WhatsApp.
enum ReceiptSharing {
    /// Every existing file (primary first, then extras) of every entry, in
    /// order. Manual and scanned-text entries with no attachments add
    /// nothing, so an empty result means there's nothing to share.
    static func prepareFiles(for entries: [HistoryEntry]) -> [URL] {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory
            .appendingPathComponent("SharedReceipts", isDirectory: true)
        // Only the latest share's copies are kept — the previous batch has
        // already been handed off by the time another share starts.
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)

        var urls: [URL] = []
        var usedNames: Set<String> = []
        for entry in entries {
            for filename in filenames(of: entry) {
                guard let source = LocalReceiptStore.existingFileURL(category: entry.category, filename: filename) else { continue }
                let name = uniqueName(base: baseName(for: entry), ext: source.pathExtension, used: &usedNames)
                let dest = folder.appendingPathComponent(name)
                if (try? fm.copyItem(at: source, to: dest)) != nil {
                    urls.append(dest)
                }
            }
        }
        return urls
    }

    /// Primary file first, then extras. Placeholder labels (manual entry,
    /// scanned text) aren't files.
    private static func filenames(of entry: HistoryEntry) -> [String] {
        var names = entry.extraFiles
        if !entry.receiptLink.isEmpty, !SubmissionPipeline.isPlaceholderLabel(entry.receiptLink) {
            names.insert(entry.receiptLink, at: 0)
        }
        return names
    }

    /// How many files `prepareFiles` would hand over for `entries`.
    static func fileCount(for entries: [HistoryEntry]) -> Int {
        entries.reduce(0) { count, entry in
            count + filenames(of: entry).filter {
                LocalReceiptStore.existingFileURL(category: entry.category, filename: $0) != nil
            }.count
        }
    }

    // MARK: - Whole category

    /// Every receipt in `category`, oldest first. Case-insensitive, like the
    /// category pill filter — a receipt's own category string can differ
    /// in case from the list entry (see `CategoryStore.add`).
    static func entries(inCategory category: String) -> [HistoryEntry] {
        SubmissionStore.loadHistory()
            .filter { $0.category.caseInsensitiveCompare(category) == .orderedSame }
            .sorted { ArchiveBackupService.periodDate(for: $0) < ArchiveBackupService.periodDate(for: $1) }
    }

    /// One zip holding the category's spreadsheet plus every photo/PDF.
    /// Files keep their stored names here, unlike `prepareFiles`, because
    /// the spreadsheet's Receipt_File column refers to them by those names
    /// — renaming them would break the link between a row and its photo.
    static func zipCategory(_ category: String) throws -> URL {
        let entries = entries(inCategory: category)
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("SharedCategory", isDirectory: true)
        try? fm.removeItem(at: staging)
        let folderName = "\(cleanedFilename(category)) Receipts"
        let folder = staging.appendingPathComponent(folderName, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        for entry in entries {
            for filename in filenames(of: entry) {
                guard let source = LocalReceiptStore.existingFileURL(category: entry.category, filename: filename) else { continue }
                let dest = folder.appendingPathComponent(filename)
                if !fm.fileExists(atPath: dest.path) { try? fm.copyItem(at: source, to: dest) }
            }
        }

        // One CSV even when receipts carry case variants of the category
        // name (each variant's rows come from its own log): header once,
        // then every variant's rows.
        var csv = ""
        for variant in Set(entries.map(\.category)).sorted() {
            let part = LocalReceiptStore.filteredCSV(category: variant, entries: entries.filter { $0.category == variant })
            if csv.isEmpty {
                csv = part
            } else {
                csv += part.split(separator: "\n", omittingEmptySubsequences: true).dropFirst()
                    .map { $0 + "\n" }.joined()
            }
        }
        try csv.write(to: folder.appendingPathComponent("\(cleanedFilename(category)).csv"), atomically: true, encoding: .utf8)

        return try LocalReceiptStore.zipFolder(at: folder, name: folderName)
    }

    /// "/" and ":" can't appear in a filename (dates are often 10/01/2026).
    private static func cleanedFilename(_ raw: String) -> String {
        raw.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
    }

    private static func baseName(for entry: HistoryEntry) -> String {
        let parts = [entry.vendor, entry.workDate]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let raw = parts.isEmpty ? "Receipt" : parts.joined(separator: " ")
        return String(cleanedFilename(raw).prefix(80))
    }

    /// "Name.jpg", then "Name 2.jpg", "Name 3.jpg" — for extra pages and
    /// for two receipts from the same vendor on the same day.
    private static func uniqueName(base: String, ext: String, used: inout Set<String>) -> String {
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var name = base + suffix
        var counter = 2
        while used.contains(name.lowercased()) {
            name = "\(base) \(counter)\(suffix)"
            counter += 1
        }
        used.insert(name.lowercased())
        return name
    }
}

/// Lets `.sheet(item:)` present the share sheet for a prepared batch.
struct ReceiptShareBatch: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// The system share sheet for a batch of receipt files.
struct ReceiptShareSheet: UIViewControllerRepresentable {
    let urls: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// The whole-category share flow, shared by the Categories list (long-press
/// menu) and a category's detail screen: set `category` and this asks
/// photos-or-zip, prepares the files off the main thread, and opens the
/// share sheet.
struct CategoryShareModifier: ViewModifier {
    @Binding var category: String?
    @State private var shareBatch: ReceiptShareBatch?
    @State private var isPreparing = false
    @State private var shareError: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Share \(category ?? "")",
                isPresented: Binding(get: { category != nil }, set: { if !$0 { category = nil } }),
                titleVisibility: .visible,
                presenting: category
            ) { name in
                let entries = ReceiptSharing.entries(inCategory: name)
                let fileCount = ReceiptSharing.fileCount(for: entries)
                if fileCount > 0 {
                    Button(fileCount == 1 ? "1 Photo" : "\(fileCount) Photos") { share(name, asZip: false) }
                }
                if !entries.isEmpty {
                    Button("Zip File (Photos + Spreadsheet)") { share(name, asZip: true) }
                }
            } message: { name in
                let count = ReceiptSharing.entries(inCategory: name).count
                Text(count == 0
                     ? "There are no receipts in \(name) yet."
                     : "Send all \(count) receipt\(count == 1 ? "" : "s") in \(name) with Messages, Mail, WhatsApp, AirDrop and more. A zip file is easier to send when there are many.")
            }
            .overlay {
                if isPreparing {
                    ProgressView("Preparing…")
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .sheet(item: $shareBatch) { batch in
                ReceiptShareSheet(urls: batch.urls)
            }
            .alert("Couldn't Share", isPresented: Binding(get: { shareError != nil }, set: { if !$0 { shareError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(shareError ?? "")
            }
    }

    /// Copying or zipping a big category takes a moment, so it runs off
    /// the main thread behind the "Preparing…" overlay.
    private func share(_ name: String, asZip: Bool) {
        isPreparing = true
        Task.detached {
            let result: Result<[URL], Error>
            do {
                result = .success(asZip
                    ? [try ReceiptSharing.zipCategory(name)]
                    : ReceiptSharing.prepareFiles(for: ReceiptSharing.entries(inCategory: name)))
            } catch {
                result = .failure(error)
            }
            await MainActor.run {
                isPreparing = false
                switch result {
                case .success(let urls) where !urls.isEmpty:
                    shareBatch = ReceiptShareBatch(urls: urls)
                case .success:
                    shareError = "There's no photo or PDF to share in \(name)."
                case .failure(let error):
                    shareError = error.localizedDescription
                }
            }
        }
    }
}

extension View {
    func categoryShare(_ category: Binding<String?>) -> some View {
        modifier(CategoryShareModifier(category: category))
    }
}
