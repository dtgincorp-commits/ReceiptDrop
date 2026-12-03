import SwiftUI

/// Pairs marked "Not a Duplicate", each with Show Again — so a mistaken
/// tap can be reversed (a SilkBazaar receipt photographed twice was hidden
/// this way). Show Again only forgets the decision; nothing is deleted.
struct DismissedDuplicatesView: View {
    @State private var dismissed: [(key: String, entries: [HistoryEntry])] = []

    var body: some View {
        Group {
            if dismissed.isEmpty {
                ContentUnavailableCompatView(
                    title: "None Hidden",
                    message: "Pairs you mark Not a Duplicate are listed here, so you can show them again.")
            } else {
                List {
                    ForEach(dismissed, id: \.key) { group in
                        Section {
                            ForEach(group.entries) { entry in
                                row(entry)
                            }
                        } footer: {
                            HStack {
                                Spacer()
                                Button("Show Again") { showAgain(group.key) }
                                    .font(.subheadline.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .accessibilityHint("Lists these receipts as possible duplicates again")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Marked Not a Duplicate")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
    }

    private func row(_ entry: HistoryEntry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.vendor.isEmpty ? "No vendor" : entry.vendor)
                    .lineLimit(1)
                Text("\(entry.workDate) · \(entry.category)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(entry.amountValue.map { AppCurrency.format($0, code: entry.displayCurrencyCode()) } ?? "—")
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func load() {
        dismissed = DuplicateDetectionService.dismissedGroups(in: SubmissionStore.loadHistory())
    }

    private func showAgain(_ key: String) {
        DuplicateDetectionService.unmarkNotDuplicate(key: key)
        dismissed.removeAll { $0.key == key }
        // The Receipts screen recounts its duplicates, and the pair is back
        // on the duplicates list.
        NotificationCenter.default.post(name: .receiptDropDidUpdateHistory, object: nil)
    }
}
