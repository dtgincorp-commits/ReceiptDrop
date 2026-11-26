import QuickLook
import SwiftUI

/// Full-screen preview of a saved receipt file (image or PDF) using iOS's
/// built-in Quick Look, so History rows can open the actual file with zoom,
/// share, and markup already supported for free. Accepts multiple URLs (a
/// primary receipt plus any extra attachments) — QuickLook shows these as a
/// swipeable gallery with a thumbnail strip, with no extra code needed.
struct ReceiptPreviewView: UIViewControllerRepresentable {
    let urls: [URL]

    init(url: URL) { self.urls = [url] }
    init(urls: [URL]) { self.urls = urls }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(urls: urls) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let urls: [URL]
        init(urls: [URL]) { self.urls = urls }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            urls[index] as NSURL
        }
    }
}

extension ReceiptPreviewSheet {
    /// Primary file first, then any extras, skipping any that can't be found
    /// (e.g. moved or deleted outside the app) rather than failing the whole
    /// preview. Shared so every screen that opens a receipt resolves its
    /// files the same way — the Receipts list, Edit, and duplicate review
    /// all need exactly this and had no business each having their own copy.
    static func urls(for entry: HistoryEntry) -> [URL] {
        var urls: [URL] = []
        if let primary = LocalReceiptStore.existingFileURL(category: entry.category, filename: entry.receiptLink) {
            urls.append(primary)
        }
        for extra in entry.extraFiles {
            if let url = LocalReceiptStore.existingFileURL(category: entry.category, filename: extra) {
                urls.append(url)
            }
        }
        return urls
    }
}

/// The user's note on a receipt, in a softly tinted gradient chip so it
/// stands apart from the app's own text around it (the orange review reason,
/// the grey date/amount line). Shared by the Receipts row and the preview
/// bar.
///
/// An HStack rather than a `Label`: inside a List row, `Label` gets the
/// list's icon column — a wide gap before the text.
struct NoteCallout: View {
    let text: String
    var lineLimit = 3

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "quote.opening")
                .font(.caption2.weight(.bold))
                // Same teal as the SAT/SUN badge.
                .foregroundStyle(Theme.weekend)
                .accessibilityHidden(true)
            // Primary, never the gradient: pale amber text fails contrast on
            // a light background. The color lives in the icon and the chip.
            Text(text)
                .foregroundStyle(.primary)
                .lineLimit(lineLimit)
                .multilineTextAlignment(.leading)
        }
        .font(.system(.caption, design: .rounded).weight(.medium))
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(Theme.noteGradient.opacity(0.13), in: shape)
        .overlay(shape.strokeBorder(Theme.skyBlueBright.opacity(0.6), lineWidth: 0.75))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Note: \(text)")
    }
}

/// Wraps the Quick Look preview with a fixed bottom bar that summarizes the
/// receipt (category, vendor, date, amount) and gives an always-visible Done
/// button — Quick Look on its own doesn't reliably show a way out when it's
/// presented in a sheet, which made these previews hard to dismiss.
struct ReceiptPreviewSheet: View {
    let entry: HistoryEntry
    let urls: [URL]
    /// Optional, and opt-in per call site, because `EditReceiptView` itself
    /// presents this same sheet (for the main photo and for attachments) —
    /// offering "Edit" from inside Edit would be recursive nonsense. Left
    /// nil, the summary bar stays exactly what it has always been: inert
    /// text with a Done button, no tap target and no affordance.
    var onEdit: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ReceiptPreviewView(urls: urls)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                // Only the summary text becomes the Edit target — never the
                // whole bar. Done sits right beside it and has to stay an
                // unambiguous, separate hit area.
                if let onEdit {
                    Button(action: onEdit) { summary }
                        // Plain, or the vendor name renders in the accent
                        // tint and reads like a hyperlink instead of the
                        // receipt's own title.
                        .buttonStyle(.plain)
                        // The visible text (category/vendor/date/amount) is
                        // read automatically — nothing there says this block
                        // is tappable or what tapping does, so that's worth
                        // a hint rather than a relabel.
                        .accessibilityHint("Edits this receipt's details")
                } else {
                    summary
                }

                Spacer(minLength: 8)

                Button {
                    dismiss()
                } label: {
                    Text("Done")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.skyBlue)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
    }

    /// The amount in the receipt's own currency; the raw string if it
    /// doesn't parse, rather than a wrong figure.
    private static func amountString(_ entry: HistoryEntry) -> String {
        guard let value = entry.amountValue else { return entry.amount }
        return AppCurrency.format(value, code: entry.displayCurrencyCode())
    }

    /// The category/vendor/date/amount block. Identical either way except
    /// for the trailing chevron, which is only drawn when there's actually
    /// somewhere to go — an affordance with no action behind it is worse
    /// than none at all.
    private var summary: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.category)
                        .font(.caption2.weight(.heavy))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Theme.skyBlueBright)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    Text(entry.vendor.isEmpty ? "Unknown vendor" : entry.vendor)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                HStack(spacing: 10) {
                    if !entry.workDate.isEmpty {
                        Label(entry.workDate, systemImage: "calendar")
                    }
                    if !entry.amount.isEmpty {
                        Label(Self.amountString(entry), systemImage: "banknote")
                            .fontWeight(.semibold)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if !entry.note.isEmpty {
                    NoteCallout(text: entry.note, lineLimit: 2)
                        .padding(.top, 2)
                }
            }

            if onEdit != nil {
                // Purely a visual affordance hint — the tappability itself
                // is carried by the enclosing Button's hint above.
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        // So the gap between the text lines is tappable too, not just the
        // glyphs themselves.
        .contentShape(Rectangle())
    }
}
