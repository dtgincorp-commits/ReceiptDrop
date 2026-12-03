import SwiftUI

/// The "Re-process" sheet: reads the receipt a second time on this iPhone,
/// then shows only what came out different — old → new, each with a
/// checkbox — and changes nothing until "Use Selected".
struct LookAgainSheet: View {
    let entry: HistoryEntry
    let categoryContext: String
    let onDone: (_ changed: Bool) -> Void
    /// "Edit Instead" — for when the second read didn't fix it either.
    /// nil when the sheet is opened from Edit itself.
    var onEdit: (() -> Void)? = nil
    /// From Edit: hand the chosen changes back to fill in the form, instead
    /// of saving them here. The user saves (or cancels) in Edit.
    var onUse: (([LookAgainProposal.Change]) -> Void)? = nil

    @State private var outcome: LookAgainService.Outcome?
    @State private var selected: Set<LookAgainProposal.Field> = []
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                switch outcome {
                case nil:
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("Reading the receipt again…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .unreadable:
                    message(icon: "doc.questionmark",
                            title: "Couldn't read this receipt",
                            detail: "No text could be read from the photo. You can still fix it in Edit.")
                case .proposal(let proposal) where proposal.changes.isEmpty:
                    message(icon: "checkmark.seal",
                            title: "Reads the same",
                            detail: [proposal.doubt.isEmpty
                                        ? "A second read found the same vendor, amount, date and currency."
                                        : "A second read found nothing different. Still unsure: \(proposal.doubt)",
                                     proposal.modelNote].compactMap { $0 }.joined(separator: "\n\n"))
                case .proposal(let proposal):
                    changesList(proposal)
                }
            }
            .navigationTitle("Re-process")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onDone(false) }
                }
            }
        }
        .task {
            let result = await LookAgainService.lookAgain(at: entry, categoryContext: categoryContext)
            if case .proposal(let proposal) = result {
                selected = Set(proposal.changes.map(\.field))
            }
            outcome = result
        }
        .presentationDetents([.medium, .large])
    }

    private func changesList(_ proposal: LookAgainProposal) -> some View {
        List {
            Section {
                ForEach(proposal.changes) { change in
                    Button {
                        if selected.contains(change.field) {
                            selected.remove(change.field)
                        } else {
                            selected.insert(change.field)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected.contains(change.field) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selected.contains(change.field) ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(change.field.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    Text(display(change.old, change.field))
                                        .strikethrough()
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "arrow.right")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(display(change.new, change.field))
                                        .fontWeight(.semibold)
                                }
                                .font(.body.monospacedDigit())
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(change.field.title): \(display(change.old, change.field)) to \(display(change.new, change.field))")
                    .accessibilityAddTraits(selected.contains(change.field) ? .isSelected : [])
                }
            } header: {
                Text("Found on a second read")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if !proposal.doubt.isEmpty {
                        Label(proposal.doubt, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    if let note = proposal.modelNote {
                        Label(note, systemImage: "info.circle")
                    }
                    Text(proposal.usedAppleModel
                         ? "Read on this iPhone with Apple Intelligence. Nothing was sent anywhere."
                         : "Read on this iPhone. Nothing was sent anywhere.")
                    if onUse != nil {
                        Text("Fills in the form. Nothing is saved until you tap Save.")
                    }
                }
            }

            if let errorMessage {
                Section { Text(errorMessage).foregroundStyle(.red).font(.caption) }
            }

            Section {
                Button {
                    use(proposal.changes.filter { selected.contains($0.field) })
                } label: {
                    Text(selected.count == proposal.changes.count ? "Use All" : "Use Selected")
                        .bold()
                        .frame(maxWidth: .infinity)
                }
                .disabled(selected.isEmpty)
                if let onEdit {
                    Button("Edit Instead", action: onEdit)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func message(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(title).font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack {
                Button("Done") { onDone(false) }
                    .buttonStyle(.borderedProminent)
                if let onEdit {
                    Button("Edit", action: onEdit)
                        .buttonStyle(.bordered)
                }
            }
            .padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var currentProposal: LookAgainProposal? {
        if case .proposal(let proposal) = outcome { return proposal }
        return nil
    }

    private func use(_ changes: [LookAgainProposal.Change]) {
        if let onUse {
            onUse(changes)
            onDone(false)
            return
        }
        do {
            try LookAgainService.apply(changes, to: entry)
            onDone(true)
        } catch {
            errorMessage = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func display(_ value: String, _ field: LookAgainProposal.Field) -> String {
        switch field {
        case .vendor:
            return value.isEmpty ? "—" : value
        case .amount:
            // In the currency it will be saved in.
            let newCurrency = currentProposal?.changes.first(where: { $0.field == .currency })?.new
            let code = selected.contains(.currency) ? (newCurrency ?? entry.displayCurrencyCode()) : entry.displayCurrencyCode()
            guard let number = Double(value) else { return value.isEmpty ? "—" : value }
            return AppCurrency.format(number, code: code)
        case .date:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = AppConstants.sheetDateFormat
            return formatter.date(from: value)?.formatted(date: .abbreviated, time: .omitted) ?? value
        case .currency:
            return "\(AppCurrency.symbol(forCode: value)) \(value)"
        case .type:
            return value.isEmpty ? "None" : VendorTypeToken.displayName(for: value)
        }
    }
}
