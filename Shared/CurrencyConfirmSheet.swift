import SwiftUI

/// "Which currency is this receipt in?" — asked about a receipt whose
/// currency the app had to guess (`HistoryEntry.currencyGuessed`): one that
/// showed only a "$" or no symbol while the phone was abroad. Shown right
/// after a scan, and from a guessed receipt's row in the list. Never blocks
/// a save: the receipt is already saved with the likely answer highlighted,
/// and dismissing leaves it guessed, to confirm later.
///
/// Lives in Shared because `ReceiptSubmitView` (also compiled into the share
/// extension) presents it.
struct CurrencyConfirmSheet: View {
    let entry: HistoryEntry
    /// Called with the chosen ISO code and whether to remember it for the
    /// trip; the presenter saves it (`SubmissionPipeline.confirmCurrency`).
    let onChoose: (_ code: String, _ rememberForTrip: Bool) -> Void
    let onDismiss: () -> Void

    @State private var rememberForTrip = true

    private var choices: [String] { TravelCurrency.choices(for: entry) }
    private var country: String? { TravelCurrency.currentCountry() }
    /// Only abroad is there a trip to remember an answer for.
    private var isAbroad: Bool {
        guard let local = country.flatMap(TravelCurrency.currency(forCountry:)) else { return false }
        return local != AppCurrency.current.resolvedCode
    }

    private var message: String {
        let place = country.map { " You appear to be in \(TravelCurrency.countryName($0))." } ?? ""
        return "It doesn't clearly show one, so Receipts4Tax guessed.\(place)"
    }

    private var amountLine: String {
        let vendor = entry.vendor.isEmpty ? "This receipt" : entry.vendor
        guard entry.hasAmount else { return vendor }
        return "\(vendor) · \(entry.amount)"
    }

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Image(systemName: "dollarsign.arrow.circlepath")
                    .font(.title)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Which currency is this?")
                    .font(.title3.weight(.bold))
                Text(amountLine)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 12) {
                ForEach(Array(choices.enumerated()), id: \.element) { index, code in
                    let label = VStack(spacing: 2) {
                        Text(AppCurrency.symbol(forCode: code))
                            .font(.title2.weight(.bold))
                        Text(code)
                            .font(.caption.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, minHeight: 56)
                    Group {
                        // The saved guess is the highlighted one.
                        if index == 0 {
                            Button { onChoose(code, isAbroad && rememberForTrip) } label: { label }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button { onChoose(code, isAbroad && rememberForTrip) } label: { label }
                                .buttonStyle(.bordered)
                        }
                    }
                    .accessibilityLabel("\(Self.currencyName(code))\(index == 0 ? ", the guess" : "")")
                }
            }

            if isAbroad, let country {
                Toggle("Use for other unclear receipts in \(TravelCurrency.countryName(country))",
                       isOn: $rememberForTrip)
                    .font(.footnote)
            }

            Button("Decide Later", action: onDismiss)
                .font(.footnote)
        }
        .padding(20)
        .presentationDetents([.height(isAbroad ? 390 : 340), .medium])
        .presentationDragIndicator(.visible)
    }

    private static func currencyName(_ code: String) -> String {
        Locale.current.localizedString(forCurrencyCode: code) ?? code
    }
}
