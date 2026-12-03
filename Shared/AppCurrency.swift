import Foundation

/// User-selectable *display* currency — purely cosmetic. It changes the
/// symbol shown next to amount fields and the summary total's formatting;
/// it does not convert between currencies, does not touch what's stored
/// (`HistoryEntry.amount` stays a plain "342.39" string forever), and has
/// nothing to do with `ReceiptAmountDetector`'s parsing, which must work the
/// same regardless of this setting — see that file's header comment for why.
///
/// Foundation-only (no `SwiftUI` import) for the same reason as
/// `AppTextSize`: this type is compiled into the share extension too.
enum AppCurrency: String, CaseIterable, Identifiable {
    case auto, usd, eur, gbp, inr, cad, aud, jpy

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Automatic"
        case .usd: return "US Dollar ($)"
        case .eur: return "Euro (€)"
        case .gbp: return "British Pound (£)"
        case .inr: return "Indian Rupee (₹)"
        case .cad: return "Canadian Dollar (CA$)"
        case .aud: return "Australian Dollar (A$)"
        case .jpy: return "Japanese Yen (¥)"
        }
    }

    /// Hardcoded per case rather than looked up from `currencyCode` via
    /// `Locale` — a fixed symbol is predictable no matter what region the
    /// device happens to be set to, which matters for `.auto` where we fall
    /// back to the device's own currency symbol below.
    var symbol: String {
        switch self {
        case .auto: return Locale.current.currencySymbol ?? "$"
        case .usd: return "$"
        case .eur: return "€"
        case .gbp: return "£"
        case .inr: return "₹"
        case .cad: return "CA$"
        case .aud: return "A$"
        case .jpy: return "¥"
        }
    }

    /// `nil` for `.auto` — leaves `NumberFormatter.currencyCode` at its
    /// default so it keeps following the device's region, same as today.
    var currencyCode: String? {
        self == .auto ? nil : rawValue.uppercased()
    }

    /// Every symbol any case above can render, for stripping a currency
    /// prefix before parsing a number — used by `ReceiptAmountDetector`,
    /// `FoundationModelsService`, and `ReceiptsView`'s search-query parser
    /// so all three recognize the same set instead of each hardcoding "$".
    /// Independent of the user's selected `AppCurrency`: a receipt or query
    /// can carry a symbol that has nothing to do with the display setting.
    private static let knownSymbols: [String] = ["$", "€", "£", "₹", "¥"]

    static func stripKnownSymbols(from text: String) -> String {
        var result = text
        for symbol in knownSymbols {
            result = result.replacingOccurrences(of: symbol, with: "")
        }
        return result
    }

    // MARK: - Per-receipt currency

    /// What every AI provider is told about the `currency` field — one copy
    /// so they can't drift. The OCR warning is there because, in On-Device
    /// OCR mode, the model never sees the image: Apple's OCR turned an Uber
    /// receipt's "₹295.25" into "$295.25", and a model handed that text
    /// reasonably answered USD.
    static let modelInstructions = """
        The ISO 4217 code of the currency the total is in, e.g. USD, INR, EUR, GBP. Judge it from the \
        currency symbol or word printed on the receipt (₹, Rs., €, £). For a plain "$" or no symbol, \
        judge from other clues: Indian tax lines (GST, CGST, SGST, IGST, GSTIN), or the country in the \
        address or phone number. If you're reading OCR text rather than the image, know that OCR often \
        misreads ₹ as "$" or "2". Empty string if you can't tell.
        """

    /// The ISO code this setting means right now: the fixed code for an
    /// explicit choice, or the device region's currency for `.auto`. What a
    /// new receipt is stamped with when nothing on it says otherwise.
    var resolvedCode: String {
        currencyCode ?? Locale.current.currency?.identifier ?? "USD"
    }

    /// The user's current setting, read from the same App Group store the
    /// `@AppStorage` properties use — for code with no view to hang one on
    /// (the save pipeline, Insights' formatting).
    static var current: AppCurrency {
        let raw = UserDefaults(suiteName: AppConstants.appGroupID)?.string(forKey: AppConstants.DefaultsKeys.appCurrency)
        return raw.flatMap(AppCurrency.init(rawValue:)) ?? .auto
    }

    /// The currencies offered in pickers, as ISO codes — the explicit cases
    /// above, in the same order.
    static let pickerCodes: [String] = allCases.compactMap(\.currencyCode)

    /// The symbol for any ISO code ("INR" → "₹"), falling back to the code
    /// itself for one the system doesn't know.
    static func symbol(forCode code: String) -> String {
        if let known = AppCurrency(rawValue: code.lowercased()), known != .auto { return known.symbol }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        return formatter.currencySymbol ?? code
    }

    /// An amount formatted in a given currency. `code` nil or empty uses the
    /// device's own currency, the same default `.auto` has always had.
    static func format(_ value: Double, code: String?, fractionDigits: Int = 2) -> String {
        let formatter = currencyFormatter(code: code)
        formatter.minimumFractionDigits = fractionDigits
        formatter.maximumFractionDigits = fractionDigits
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.\(fractionDigits)f", value)
    }

    /// A currency formatter for `code` (nil or empty: the device's own
    /// currency). Rupees are grouped the Indian way — ₹43,12,489, ₹1,00,000
    /// (lakh), ₹1,00,00,000 (crore) — whatever the iPhone's region, as
    /// Indian receipts, banks and newspapers write them; every other
    /// currency keeps the iPhone's own style ($46,215).
    static func currencyFormatter(code: String?) -> NumberFormatter {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        if let code, !code.isEmpty { formatter.currencyCode = code }
        let effective = (code?.isEmpty == false ? code : nil) ?? Locale.current.currency?.identifier
        if effective?.uppercased() == "INR" {
            formatter.locale = Locale(identifier: "en_IN")
            formatter.currencyCode = "INR"
        }
        return formatter
    }

    /// A model's or OCR's answer turned into an ISO code, or nil when it
    /// isn't one. Takes the code itself in any case, or a symbol or word a
    /// model might write instead ("₹", "Rs.", "rupees").
    static func normalizedCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let upper = trimmed.uppercased()
        if Locale.commonISOCurrencyCodes.contains(upper) { return upper }
        switch trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) {
        case "₹", "rs", "rupee", "rupees": return "INR"
        case "€", "euro", "euros": return "EUR"
        case "£", "pound", "pounds": return "GBP"
        case "¥", "yen": return "JPY"
        case "ca$", "c$": return "CAD"
        case "a$", "au$": return "AUD"
        case "us$": return "USD"
        default: return nil
        }
    }

    /// The currency a receipt's printed text shows, when it shows one
    /// unambiguously — ₹ or "Rs." is rupees whoever printed it. A bare "$" is
    /// deliberately not an answer: it's US, Canadian, Australian and more,
    /// so that case is left to the model (which can read the address) or the
    /// user's setting.
    ///
    /// Counts every signal and takes the most frequent, so one stray "€" in
    /// a footer can't outvote a receipt full of "Rs." lines.
    ///
    /// Besides symbols, it counts things only one country prints: India's
    /// GST lines (CGST/SGST/IGST, a GSTIN, HSN/SAC codes) and +91 phone
    /// numbers, Canada's HST/QST. These matter because Apple's OCR reads the
    /// ₹ sign as "$" or "2" — an Uber receipt showing "₹295.25" came through
    /// as "$295.25" — so on an Indian bill the symbol is often the one clue
    /// that's lost. "GST" alone isn't counted: Australia, Singapore and
    /// Canada charge one too.
    static func detectCode(in text: String) -> String? {
        let patterns: [(code: String, pattern: String)] = [
            ("INR", #"₹|\bRs\.?\s?\d|\bINR\b|\brupees?\b|\b[CSIU]GST\b|\bUTGST\b|\bGSTIN\b|\bHSN\b|\bSAC\s*(?:code|:)|\+91[\s-]?\d"#),
            ("EUR", #"€|\bEUR\b"#),
            ("GBP", #"£|\bGBP\b"#),
            ("JPY", #"¥|\bJPY\b|円"#),
            ("CAD", #"\bCA?\$|\bCAD\b|\bHST\b|\bQST\b"#),
            ("AUD", #"\bA\$|\bAUD\b"#),
            ("USD", #"\bUS\$|\bUSD\b"#),
        ]
        let range = NSRange(text.startIndex..., in: text)
        var best: (code: String, count: Int)?
        for (code, pattern) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            let count = regex.numberOfMatches(in: text, range: range)
            if count > 0, count > (best?.count ?? 0) { best = (code, count) }
        }
        return best?.code
    }
}
