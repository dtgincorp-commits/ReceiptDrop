import SwiftUI

/// Asked once, on first launch: the user's own currency. Guessing it from
/// the iPhone's Region alone got it wrong for a tester in India whose
/// iPhone was set to United States, so the guess is only pre-selected.
enum CurrencySetupState {
    private static var defaults: UserDefaults { UserDefaults(suiteName: AppConstants.appGroupID)! }

    static var hasChosen: Bool {
        get { defaults.bool(forKey: AppConstants.DefaultsKeys.hasChosenCurrency) }
        set { defaults.set(newValue, forKey: AppConstants.DefaultsKeys.hasChosenCurrency) }
    }

    /// Someone who already picked a currency in Settings has answered this.
    static var needsAsking: Bool {
        if hasChosen { return false }
        if AppCurrency.current != .auto {
            hasChosen = true
            return false
        }
        return true
    }

    /// The pre-selected answer: the Region's currency when it's one of the
    /// listed ones, otherwise Automatic (which follows the Region).
    static var suggestion: AppCurrency {
        let code = Locale.current.currency?.identifier ?? "USD"
        return AppCurrency(rawValue: code.lowercased()) ?? .auto
    }
}

struct CurrencySetupView: View {
    let onDone: () -> Void
    @State private var choice = CurrencySetupState.suggestion
    @State private var hasReceipts = !SubmissionStore.loadHistory().isEmpty

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(options) { option in
                        Button {
                            choice = option
                        } label: {
                            HStack {
                                Text(label(for: option))
                                    .foregroundStyle(.primary)
                                Spacer()
                                if choice == option {
                                    Image(systemName: "checkmark")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(choice == option ? .isSelected : [])
                    }
                } header: {
                    Text("Totals are shown in this currency")
                } footer: {
                    Text(hasReceipts
                         ? "Receipts you've already saved keep their own currency. You can change this any time in Settings → Home Currency."
                         : "Each receipt keeps the currency printed on it (₹, €, …); totals convert into this one. You can change it any time in Settings → Home Currency.")
                }
            }
            .navigationTitle("Your Currency")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { save() }
                        .bold()
                }
            }
        }
        .interactiveDismissDisabled()
    }

    /// The listed currencies, plus Automatic only when the Region's own
    /// currency isn't one of them (so it can still be chosen).
    private var options: [AppCurrency] {
        let listed = AppCurrency.allCases.filter { $0 != .auto }
        return CurrencySetupState.suggestion == .auto ? [.auto] + listed : listed
    }

    private func label(for option: AppCurrency) -> String {
        guard option == .auto else { return option.displayName }
        let code = Locale.current.currency?.identifier ?? "USD"
        return "\(code) (\(AppCurrency.symbol(forCode: code))) — from your iPhone's Region"
    }

    private func save() {
        // Receipts saved before this keep the currency they were shown in —
        // done before the new choice is stored, so it can't relabel them.
        SubmissionStore.pinMissingCurrencies()
        UserDefaults(suiteName: AppConstants.appGroupID)?
            .set(choice.rawValue, forKey: AppConstants.DefaultsKeys.appCurrency)
        CurrencySetupState.hasChosen = true
        onDone()
    }
}
