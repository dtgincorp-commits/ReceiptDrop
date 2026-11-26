import Foundation

/// Which currency a newly scanned receipt is saved in when the receipt
/// itself doesn't settle it — and whether that's a guess worth asking about.
///
/// The receipt's own text always wins (₹, "Rs.", a GSTIN). Past that, the
/// question is only interesting abroad: at home, a receipt showing "$" or
/// nothing is in the home currency, as it always was. Abroad it could be
/// either — a plain "$" may be an OCR misread of "₹", or a genuine US
/// receipt scanned on a trip — so the app saves its best guess, marks it
/// guessed, and asks.
///
/// "Abroad" comes from the phone's time zone (`TimeZoneCountry`), not GPS:
/// no location permission, works in the share extension, and iOS updates
/// it on landing when "Set Automatically" is on.
///
/// Answering once per trip is enough: the answer is remembered for the
/// country the phone is in, and unclear receipts there use it silently
/// until the time zone moves to another country.
enum TravelCurrency {
    struct Decision: Equatable {
        let code: String
        /// True when the user should be asked to confirm `code`.
        let guessed: Bool
    }

    /// The rule, with every input passed in so it can be tested on its own.
    ///
    /// - `detected`: what the scan found (`ExtractedReceipt.currency`) — the
    ///   receipt's printed text, else the model's answer, else empty.
    /// - `printed`: `detected` came from the printed text, not the model.
    /// - `home`: the user's own currency (`AppCurrency.resolvedCode`).
    /// - `local`: the currency of the country the phone's time zone is in,
    ///   nil when the zone doesn't name one.
    /// - `tripChoice`: what the user already answered for this country.
    static func decide(detected: String, printed: Bool, home: String,
                       local: String?, tripChoice: String?) -> Decision {
        if printed, !detected.isEmpty { return Decision(code: detected, guessed: false) }
        guard let local, local != home else {
            return Decision(code: detected.isEmpty ? home : detected, guessed: false)
        }
        // Abroad from here on.
        if detected == local { return Decision(code: local, guessed: false) }
        if detected.isEmpty {
            if let tripChoice { return Decision(code: tripChoice, guessed: false) }
            return Decision(code: local, guessed: true)
        }
        // The model named a currency that isn't the local one — a US
        // receipt read on a trip to India, or the "$" OCR made of a "₹".
        // Fine if that's what the user already said for this trip.
        if detected == tripChoice { return Decision(code: detected, guessed: false) }
        return Decision(code: detected, guessed: true)
    }

    /// The decision for a receipt scanned right now, here.
    static func decide(for extracted: ExtractedReceipt) -> Decision {
        let country = currentCountry()
        return decide(detected: extracted.currency, printed: extracted.currencyIsPrinted,
                      home: AppCurrency.current.resolvedCode,
                      local: country.flatMap(currency(forCountry:)),
                      tripChoice: country.flatMap(rememberedChoice(forCountry:)))
    }

    /// The two currencies to offer when asking about `entry`: the one it
    /// was saved in and the other likely one — the local currency abroad,
    /// or home when the guess is already local.
    static func choices(for entry: HistoryEntry) -> [String] {
        let home = AppCurrency.current.resolvedCode
        let local = currentCountry().flatMap(currency(forCountry:)) ?? home
        let saved = entry.displayCurrencyCode()
        var result = [saved]
        for code in [local, home] where !result.contains(code) { result.append(code) }
        return Array(result.prefix(2))
    }

    // MARK: - Where the phone is

    static func currentCountry(timeZone: TimeZone = .current) -> String? {
        TimeZoneCountry.countryCode(forZone: timeZone.identifier)
    }

    static func currency(forCountry country: String) -> String? {
        let components = Locale.Components(languageCode: "en", languageRegion: Locale.Region(country))
        return Locale(components: components).currency?.identifier
    }

    /// "India", for the question's wording.
    static func countryName(_ country: String) -> String {
        Locale.current.localizedString(forRegionCode: country) ?? country
    }

    // MARK: - Remembered for this trip

    private static let choiceKey = "travelCurrencyChoice"
    private static var defaults: UserDefaults? { UserDefaults(suiteName: AppConstants.appGroupID) }

    /// Stored as "IN:INR". One trip at a time: landing somewhere else makes
    /// it not apply, and the next answer replaces it.
    static func rememberedChoice(forCountry country: String) -> String? {
        guard let stored = defaults?.string(forKey: choiceKey) else { return nil }
        let parts = stored.split(separator: ":")
        guard parts.count == 2, parts[0] == country else { return nil }
        return String(parts[1])
    }

    static func remember(_ code: String, forCountry country: String) {
        defaults?.set("\(country):\(code)", forKey: choiceKey)
    }

    static func forgetChoice() {
        defaults?.removeObject(forKey: choiceKey)
    }
}
