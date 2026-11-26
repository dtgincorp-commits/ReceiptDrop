import SwiftUI

/// Lists what `RecentlyDeletedStore` is holding: swipe right to restore a
/// receipt, swipe left to erase it for good, or do either to all of them
/// from the menu. Reached from Receipts → View Options and from Settings.
struct RecentlyDeletedView: View {
    @State private var items: [DeletedReceipt] = []
    @State private var pendingErase: [DeletedReceipt]?
    @State private var previewURLs: [URL]?
    @AppStorage(AppConstants.DefaultsKeys.appCurrency, store: UserDefaults(suiteName: AppConstants.appGroupID))
    private var appCurrency: AppCurrency = .auto

    var body: some View {
        Group {
            if items.isEmpty {
                ContentUnavailableCompatView(
                    title: "No Recently Deleted Receipts",
                    message: "Deleted receipts stay here for \(RecentlyDeletedStore.retentionDays) days, then they're erased for good.")
            } else {
                List {
                    Section {
                        ForEach(items) { item in
                            Button {
                                let urls = item.storedFiles.compactMap { RecentlyDeletedStore.fileURL(for: item, filename: $0) }
                                if !urls.isEmpty { previewURLs = urls }
                            } label: {
                                DeletedReceiptRow(item: item, currencyCode: item.entry.displayCurrencyCode(fallback: appCurrency))
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    restore([item])
                                } label: {
                                    Label("Restore", systemImage: "arrow.uturn.backward")
                                }
                                .tint(Theme.skyBlue)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingErase = [item]
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                .tint(.red)
                            }
                        }
                    } footer: {
                        Text("Receipts are erased for good \(RecentlyDeletedStore.retentionDays) days after they're deleted. Swipe right to restore one, or left to erase it now.")
                    }
                }
            }
        }
        .navigationTitle("Recently Deleted")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !items.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            restore(items)
                        } label: {
                            Label("Restore All", systemImage: "arrow.uturn.backward")
                        }
                        Button(role: .destructive) {
                            pendingErase = items
                        } label: {
                            Label("Delete All", systemImage: "trash")
                        }
                    } label: {
                        Label("Actions", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .confirmationDialog(
            eraseTitle,
            isPresented: Binding(get: { pendingErase != nil }, set: { if !$0 { pendingErase = nil } }),
            titleVisibility: .visible,
            presenting: pendingErase
        ) { toErase in
            Button(toErase.count == 1 ? "Delete Receipt" : "Delete \(toErase.count) Receipts", role: .destructive) {
                RecentlyDeletedStore.permanentlyDelete(toErase)
                reload()
            }
        } message: { _ in
            Text("This can't be undone.")
        }
        .sheet(isPresented: Binding(get: { previewURLs != nil }, set: { if !$0 { previewURLs = nil } })) {
            if let previewURLs {
                ReceiptPreviewView(urls: previewURLs)
            }
        }
        .onAppear(perform: reload)
    }

    private var eraseTitle: String {
        let count = pendingErase?.count ?? 0
        return count == 1 ? "Erase this receipt for good?" : "Erase \(count) receipts for good?"
    }

    private func reload() {
        items = RecentlyDeletedStore.items()
    }

    private func restore(_ toRestore: [DeletedReceipt]) {
        Task {
            let categories = RecentlyDeletedStore.restore(toRestore)
            await MainActor.run {
                // A receipt deleted along with its category brings the
                // category back too; `add` ignores any that still exist.
                for category in categories { CategoryStore.shared.add(category) }
                Haptics.success()
                NotificationCenter.default.post(name: .receiptDropDidUpdateHistory, object: nil)
                reload()
            }
        }
    }
}

private struct DeletedReceiptRow: View {
    let item: DeletedReceipt
    let currencyCode: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.entry.vendor.isEmpty ? "Receipt" : item.entry.vendor)
                    .font(.body)
                Text([item.entry.category, item.entry.workDate].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(amountString)
                    .font(.body.monospacedDigit())
                Text(daysLeftString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var amountString: String {
        guard let value = Double(item.entry.amount) else { return item.entry.amount }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        if let currencyCode { formatter.currencyCode = currencyCode }
        return formatter.string(from: NSNumber(value: value)) ?? item.entry.amount
    }

    private var daysLeftString: String {
        let days = Calendar.current.dateComponents([.day], from: Date(), to: item.expiresAt).day ?? 0
        switch days {
        case ..<1: return "Erased today"
        case 1: return "1 day left"
        default: return "\(days) days left"
        }
    }
}
