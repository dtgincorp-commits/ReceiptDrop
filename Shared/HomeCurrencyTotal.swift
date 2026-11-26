import Foundation

/// Receipts added up in the user's home currency — the one number a trip
/// total should be. Receipts already in that currency count at face value;
/// foreign ones count through their stored conversion
/// (`HistoryEntry.convertedAmount`). A foreign receipt not converted yet —
/// offline, a guessed currency, a currency with no published rate — is never
/// added at face value: it's kept apart in `unconverted` so the screen can
/// say "₹1,000 not yet converted" instead of being silently wrong.
struct HomeCurrencyTotal: Equatable {
    var home: String
    var total: Double = 0
    /// Foreign amounts that are in `total`, by currency, in their own
    /// currency — "includes ₹5,144".
    var convertedFrom: [String: Double] = [:]
    /// Foreign amounts left out of `total`, by currency.
    var unconverted: [String: Double] = [:]
    /// True when part of `total` is an estimate (a rate conversion rather
    /// than a charge the user typed in), so the screen marks it "≈".
    var isEstimate = false

    init(home: String) { self.home = home }

    init(_ entries: [HistoryEntry], home: String, fallback: AppCurrency = .current) {
        self.home = home
        for entry in entries {
            guard let original = entry.amountValue else { continue }
            let code = entry.displayCurrencyCode(fallback: fallback)
            if let inHome = entry.amount(in: home, fallback: fallback) {
                total += inHome
                if code != home {
                    convertedFrom[code, default: 0] += original
                    if !entry.convertedIsActual { isEstimate = true }
                }
            } else {
                unconverted[code, default: 0] += original
            }
        }
    }

    /// Currencies largest first, for listing.
    static func sorted(_ amounts: [String: Double]) -> [(code: String, amount: Double)] {
        amounts.map { (code: $0.key, amount: $0.value) }.sorted { $0.amount > $1.amount }
    }
}
