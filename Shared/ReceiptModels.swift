import Foundation

/// The kind of receipt file we handle. Kept in Shared (not the extension's
/// SharedAttachment) so the submission pipeline, Drive upload, and Claude
/// extraction — all in Shared — can reason about the file without importing
/// UIKit or the extension's view types.
enum ReceiptKind: String, Codable {
    case image
    case pdf

    /// File extension used when naming the uploaded Drive file / queued file.
    var fileExtension: String { self == .image ? "jpg" : "pdf" }

    /// MIME type sent to Drive and as the Claude content-block media_type.
    /// Image attachments are always re-encoded to JPEG before submission,
    /// so this is safe to hard-code.
    var mimeType: String { self == .image ? "image/jpeg" : "application/pdf" }
}

/// The fixed business-type vocabulary used for vendor classification, shared
/// by every call site that needs it: receipt extraction (classify once at
/// save time), the search query parser (map a phrase like "restaurants" onto
/// the same token), and the one-time backfill for pre-existing receipts.
/// Deliberately a single source of truth — schema `enum` arrays for all
/// three AI providers, in both extraction and search, are built from
/// `VendorType.allCases` rather than retyped as prose in six separate
/// prompts, so the vocabulary can't silently drift between call sites.
///
/// Near-synonym categories are deliberately merged into one bucket (e.g.
/// hardware store and home improvement store share one case) — if the
/// vocabulary offered both, a vendor like Home Depot could be filed under
/// either one, and a search for one term would silently miss receipts
/// classified under the other. One bucket per real-world concept avoids that.
enum VendorType: String, CaseIterable, Codable {
    case restaurant
    case gasStation = "gas_station"
    case grocery
    case hardwareHomeImprovement = "hardware_home_improvement"
    case retail
    case autoRepair = "auto_repair"
    case lodging
    case medical
    case professionalServices = "professional_services"
    case entertainment
    case utilities
    case other

    var displayName: String {
        switch self {
        case .restaurant: return "Restaurant"
        case .gasStation: return "Gas Station"
        case .grocery: return "Grocery"
        case .hardwareHomeImprovement: return "Hardware / Home Improvement"
        case .retail: return "Retail"
        case .autoRepair: return "Auto Repair"
        case .lodging: return "Lodging"
        case .medical: return "Medical"
        case .professionalServices: return "Professional Services"
        case .entertainment: return "Entertainment"
        case .utilities: return "Utilities"
        case .other: return "Other"
        }
    }

    static var allRawValues: [String] { allCases.map(\.rawValue) }

    /// nil for anything not exactly matching a known token — callers should
    /// treat that as "unrecognized," not silently coerce to `.other`.
    static func from(_ raw: String?) -> VendorType? {
        guard let raw else { return nil }
        return VendorType(rawValue: raw.lowercased().trimmingCharacters(in: .whitespaces))
    }
}

/// User-added vendor types beyond the fixed built-in vocabulary (e.g. "Tiki
/// Bar") — deliberately human-curated, not AI-invented: the user types it
/// once via Edit Receipt's "Add Custom Type…", it's saved here, and every
/// future receipt (and search) can reuse that exact same token. This is the
/// same reasoning that makes user-added Categories safe (CategoryStore) —
/// a small, deliberately-grown list stays consistent, whereas letting the
/// model freely invent new labels per receipt was the exact problem the
/// fixed VendorType vocabulary was built to avoid.
enum CustomVendorTypeStore {
    private static let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!
    private static let key = "customVendorTypes"

    static var customTypes: [String] {
        get { defaults.stringArray(forKey: key) ?? [] }
        set { defaults.set(newValue, forKey: key) }
    }

    /// Adds a new custom type if it's non-empty and doesn't collide
    /// (case-insensitively) with a built-in type or an existing custom one.
    /// Returns the canonical stored string to select immediately — either
    /// the newly-added one, or the existing match if it already existed.
    @discardableResult
    static func add(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if VendorType.allRawValues.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return nil
        }
        if let existing = customTypes.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return existing
        }
        var updated = customTypes
        updated.append(trimmed)
        customTypes = updated
        return trimmed
    }

    /// Removes a custom type from the pickable list. Any receipt already
    /// tagged with it keeps that string as-is (same behavior as deleting a
    /// Category) — it just stops being offered for future receipts.
    static func remove(at offsets: IndexSet) {
        var updated = customTypes
        updated.remove(atOffsets: offsets)
        customTypes = updated
    }
}

/// Resolves a vendor-type token against *everything* currently valid — the
/// fixed `VendorType` vocabulary plus whatever custom types the user has
/// added — used everywhere a model's output (extraction, search-query
/// parsing, backfill classification) needs validating against the full set,
/// not just the built-in enum. Kept separate from `VendorType` itself since
/// custom types have no corresponding enum case (Swift enums are static).
enum VendorTypeToken {
    /// Every string an AI schema `enum` should currently allow.
    static var allValidValues: [String] { VendorType.allRawValues + CustomVendorTypeStore.customTypes }

    /// The canonical stored form of `raw` if it matches a built-in or custom
    /// type (case-insensitive), or nil if it matches neither.
    static func resolve(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let builtin = VendorType(rawValue: trimmed.lowercased()) { return builtin.rawValue }
        return CustomVendorTypeStore.customTypes.first { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// Display label for any valid vendor-type token, built-in or custom.
    static func displayName(for raw: String) -> String {
        if let builtin = VendorType(rawValue: raw) { return builtin.displayName }
        return raw
    }
}

/// Structured data Claude reads off a receipt. All fields are strings so they
/// round-trip cleanly into a spreadsheet row.
struct ExtractedReceipt {
    let vendor: String
    let workDate: String   // normalized to yyyy-MM-dd
    let amount: String     // plain number, no currency symbol
    let comments: String
    /// A `VendorType` raw value, or empty string if the model couldn't
    /// confidently place it (treated the same as "unclassified" —
    /// searchable later via the backfill action, never blocks saving).
    let vendorType: String
    /// True if the extraction backend reported low confidence, or a heuristic
    /// safety net (empty vendor/amount, unparseable date) caught a likely-bad
    /// read. Model-agnostic by design: whatever fills these in — Claude today,
    /// an on-device model later — the HITL flow downstream is the same.
    let needsReview: Bool
    let reviewReason: String
    /// ISO 4217 code the receipt is in ("INR"), or empty when nothing on it
    /// said — the save path then stamps the user's own currency instead.
    var currency: String = ""
    /// True when `currency` came from the receipt's own text (a ₹, "Rs.",
    /// a GSTIN) rather than the model's opinion — settled, so the travel
    /// check (`TravelCurrency`) never asks about it.
    var currencyIsPrinted: Bool = false

    /// How old a date has to be before it is treated as impossible rather
    /// than merely surprising — the second, harder tier above the existing
    /// 15-month "please confirm" flag.
    ///
    /// The two tiers answer different questions. 15 months asks "are you
    /// sure?", because legitimately old receipts genuinely exist: amending a
    /// prior year's return, a reimbursement filed late, a box of paper
    /// finally being scanned. Those must keep saving with their real date,
    /// which is why that tier stays flag-only and why this threshold has to
    /// sit far enough above it to never catch one.
    ///
    /// Ten years clears that bar with room to spare. The longest ordinary
    /// reason to hold a receipt at all is the 7-year record-retention
    /// window, and amended returns close after 3; nothing older than a
    /// decade is an expense anyone is filing. A date past it is not a stale
    /// receipt, it is a different kind of date that happened to be printed
    /// on the page — a date of birth, a "member since", an archival
    /// reference — and storing it would put the expense in a tax year that
    /// may predate the business.
    static let absurdlyOldYears = 10

    /// The bare minimum `sourceText` needs before the "no date printed
    /// anywhere" rejection inside `build` even considers acting on a
    /// zero-dates detector result — see that rejection for the real
    /// discriminator, which is *not* length.
    ///
    /// An earlier version of this rule used a much larger length (200
    /// characters) as the *entire* test for "trust an empty detector result
    /// as a genuine absence." That was wrong: it conflated two situations no
    /// length check can tell apart —
    ///
    ///   (a) the text has no date-like string at all (the North Coast
    ///       Brewing case — a plain restaurant receipt, no date anywhere).
    ///   (b) the text has a date-like string, but every one found was
    ///       excluded as a non-transaction date (a DOB, a due date, ...) —
    ///       exactly the case the `namesNonTransactionDate` fix in b711974
    ///       exists for, and a realistic-length medical bill (400+
    ///       characters, well past the old 200-character bar) hits it
    ///       constantly.
    ///
    /// `ReceiptDateDetector.containsExcludedNonTransactionDate` now answers
    /// that question directly, so length no longer has to serve as a proxy
    /// for the (a)-vs-(b) call. All that's left for a length check to guard
    /// against is `sourceText` that's essentially garbage or empty — a
    /// failed OCR pass, a render failure that fell back to `""` — where
    /// "zero dates, nothing excluded either" is uninformative because there
    /// was barely any text to look at in the first place.
    ///
    /// 60 characters is the actual floor, not a round number picked in the
    /// abstract: it's the shortest a single recognizable receipt line runs
    /// (a vendor name plus one printed total, e.g. "NORTH COAST BREWING CO
    /// — TOTAL $75.64" territory) and it sits deliberately above the
    /// synthetic short strings this app's own pre-existing amount/date
    /// cross-check tests already use to mean "too little text to judge
    /// either way" for their own, unrelated checks (a bare `"Total
    /// $245.60"` fragment, a one-line `"no currency-shaped text here at
    /// all"` stand-in). Those fixtures predate this rule and were never
    /// meant to exercise it; a floor below their length would incorrectly
    /// start treating them as full documents. Below 60, `sourceText` reads
    /// as a fragment rather than a document regardless of what it contains.
    static let minimumSourceTextLengthForNoDateRejection = 60

    /// Whether a vendor name appears where a business name is actually
    /// printed: at the top of the receipt, above the address.
    ///
    /// A generalisation of the hand-written jargon list below, and a better
    /// test than the two obvious ones. "Is it a noun?" fails — Manager, Sub,
    /// Credit and Total are all nouns, and those were the actual wrong
    /// answers. "Is it a proper noun rather than a common word?" fails the
    /// other way — Apple, Target, Shell and Chase are real vendors and
    /// ordinary words. Position separates them cleanly: a business name is
    /// at the top, receipt furniture is not.
    ///
    /// Same shape as the amount cross-check — is this actually printed where
    /// it should be? — and, like it, returns true (no objection) whenever
    /// there is not enough text to judge, so a provider that supplies no OCR
    /// text is unaffected.
    static func appearsNearTheTop(_ vendor: String, of sourceText: String?) -> Bool {
        guard let sourceText,
              sourceText.trimmingCharacters(in: .whitespacesAndNewlines).count
                >= minimumSourceTextLengthForNoDateRejection
        else { return true }

        let lines = sourceText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count > topLinesForVendor else { return true }

        // Generous: the top eighth of the receipt, and never fewer than six
        // lines. A name can sit under a logo, a phone number or a store
        // number, and OCR on a crumpled slip reorders more than you would
        // like. This is meant to catch text from the middle and bottom, not
        // to police the exact line.
        let window = max(topLinesForVendor, lines.count / 8)
        let top = lines.prefix(window).joined(separator: " ").lowercased()
        let needle = vendor.lowercased().trimmingCharacters(in: .whitespaces)

        // Matched on the first significant word rather than the whole
        // string, since the model routinely returns a tidied-up form
        // ("Naan and Kabob" for "NAAN AND KABOB LLC") that no longer matches
        // the printed text verbatim.
        guard let firstWord = needle.split(separator: " ").first(where: { $0.count >= 3 })
        else { return true }
        return top.contains(firstWord)
    }

    /// Floor for the top-of-receipt window — see `appearsNearTheTop`.
    static let topLinesForVendor = 6

    /// Stricter test used only when vetting a REPLACEMENT vendor: rejects a
    /// candidate containing any receipt word at all, not just one that is
    /// entirely receipt furniture.
    ///
    /// Needed because the looser test deliberately leaves multi-word answers
    /// alone — a real business can be called "Total Fitness" — and that
    /// permissiveness is fine for judging what the model said, but not for
    /// choosing what to store instead. "Sub  Tax  Tota", a column fragment
    /// from a second receipt in frame, passed the loose test and would have
    /// been written into a tax record as the vendor.
    ///
    /// The asymmetry is deliberate. Rejecting a legitimate candidate here
    /// costs nothing but keeping the model's answer, flagged; accepting a
    /// bad one silently stores nonsense.
    static func containsAnyReceiptWord(_ vendor: String) -> Bool {
        let words = vendor
            .lowercased()
            .replacingOccurrences(of: "[^a-z ]", with: " ", options: .regularExpression)
            .split(separator: " ")
            .map(String.init)
        // Set membership only — deliberately NOT looksLikeReceiptJargon,
        // whose "a single word of three letters or fewer is a fragment" rule
        // is right for a whole answer and wrong for a word inside one. It
        // rejected "NAAN AND KABOB LLC" on the strength of "and" and "llc".
        return words.contains { receiptWords.contains($0) }
    }

    /// Whether a vendor string is receipt furniture rather than a business
    /// name — payment-processing words, or a fragment too short to be one.
    ///
    /// Deliberately a small, literal list rather than anything clever. It has
    /// to be wrong in only one direction: a real business called "Total
    /// Fitness" must not be rejected, so matching is whole-string, not
    /// substring, and multi-word names are left alone entirely.
    static func looksLikeReceiptJargon(_ vendor: String) -> Bool {
        let normalized = vendor
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[^a-z ]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !normalized.isEmpty else { return false }

        // "CRE", "Sul" — no business name is three letters of one word. A
        // multi-word answer is left alone whatever it says: brevity is only
        // suspicious when there is nothing else to go on.
        let words = normalized.split(separator: " ")
        if words.count == 1 && normalized.count <= 3 { return true }

        return receiptWords.contains(normalized)
    }

    /// Words and phrases that are receipt furniture rather than business
    /// names. Whole-string matched by `looksLikeReceiptJargon`, word-by-word
    /// by `containsAnyReceiptWord`.
    private static let receiptWords: Set<String> = [
            "credit card", "credit voucher", "debit card", "visa sale", "visa",
            "mastercard", "amex", "american express", "discover",
            "merchant", "merchant copy", "customer copy", "cardholder",
            "approval", "approval code", "auth code", "chip read", "contactless",
            "subtotal", "sub total", "total", "grand total", "amount due",
            "sales tax", "tax", "tip", "gratuity", "change due", "cash",
            "receipt", "invoice", "order", "thank you", "sale", "refund",
            "prime checking", "checking", "savings", "transaction",
            // Staff and table furniture, from the itemized restaurant slip
            // behind the card slip: "Manager: THU" came back as the vendor
            // on a fourth scan of the same photo.
            "manager", "server", "cashier", "host", "hostess", "waiter",
            "table", "guest", "guests", "check", "bar", "dine in", "take out",
            // Column-header fragments off a second receipt in frame, which
            // arrive truncated: "Sub  Tax  Tota".
            "sub", "tota", "subt", "amt", "qty",
    ]

    /// Today, in the sheet's date format — what an absurd or unreadable date
    /// falls back to.
    static func todayString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = AppConstants.sheetDateFormat
        return formatter.string(from: Date())
    }

    /// A human-scale description of how far back `parsed` is ("57 years",
    /// "16 months"), so a review reason can be proportional to what was
    /// actually found instead of saying "over a year old" about a
    /// half-century discrepancy. Coarse by design — the reader needs the
    /// order of magnitude, not a day count.
    static func approximateAge(of parsed: Date, asOf now: Date = Date(),
                               calendar: Calendar = .current) -> String {
        let from = calendar.startOfDay(for: parsed)
        let to = calendar.startOfDay(for: now)
        let components = calendar.dateComponents([.year, .month], from: from, to: to)
        let years = max(components.year ?? 0, 0)
        if years >= 2 { return "\(years) years" }
        let months = max((years * 12) + (components.month ?? 0), 0)
        if months >= 2 { return "\(months) months" }
        return months == 1 ? "1 month" : "less than a month"
    }

    /// Heuristic safety net shared by every `ReceiptExtractor` — independent
    /// of whatever confidence the model itself reports, catches empty
    /// vendor/amount, an unparseable date (which `ClaudeService.normalizeDate`
    /// silently defaults to today), or an implausible-but-well-formed date.
    /// Keeping this in one place means Claude, OpenAI, and Gemini all get
    /// identical HITL flagging behavior.
    ///
    /// `sourceText`, when available (the OCR'd receipt text), is cross-checked
    /// against the model's reported date via `ReceiptDateDetector` — a
    /// deterministic second opinion that catches a model reporting a date
    /// that doesn't actually appear on the receipt (confirmed real failure:
    /// a model that correctly wrote "Ordered at 8/8/26" into Comments while
    /// reporting a *different* date as workDate — it recognized the date
    /// fine, it just populated the wrong field). `nil` (full-image paths that
    /// never OCR) skips this check entirely — behavior identical to before.
    ///
    /// Dates get two plausibility tiers, not one. Anything older than 15
    /// months is flagged but kept ("please confirm") — old receipts are
    /// unusual, not impossible. Anything older than `absurdlyOldYears` is
    /// *discarded*: at that distance the value is not a stale receipt date
    /// but a different kind of date entirely, and the presence cross-check
    /// above cannot catch it, because such a date genuinely is printed on
    /// the page (see `ReceiptDateDetector.namesNonTransactionDate`, which
    /// attacks the same failure from the other side by never reporting a
    /// labelled non-transaction date in the first place).
    ///
    /// A third, independent failure the presence cross-check *can* catch:
    /// `sourceText` substantial enough to trust (see
    /// `minimumSourceTextLengthForNoDateRejection`) but containing zero
    /// detected dates at all — the receipt has no date printed anywhere,
    /// and the model invented one rather than returning the empty string
    /// the prompt explicitly allows for this case (confirmed real failure:
    /// a $950.09 North Coast Brewing receipt with no date anywhere came
    /// back with `work_date` 2026-08-08 anyway). Discarded the same way as
    /// the absurd-date tier above.
    /// "$1,234.50" → "1234.50"; anything already a plain number, or not a
    /// number at all, is returned unchanged.
    static func plainAmount(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains(where: { !$0.isNumber && $0 != "." && $0 != "-" }),
              let value = DuplicateDetectionService.amountValue(trimmed) else { return raw }
        return String(format: "%.2f", value)
    }

    static func build(vendor: String, rawWorkDate: String, amount: String, comments: String,
                      rawVendorType: String, modelReportedLowConfidence: Bool, modelReason: String,
                      sourceText: String? = nil, modelCurrency: String = "",
                      layoutText: String? = nil) -> ExtractedReceipt {
        // A model sometimes writes the amount as money ("$50.00", "1,234.50").
        // Taken as-is, that failed every `Double(amount)` below — flagged
        // "Amount missing or unreadable" though it was read fine — and was
        // stored with the "$", leaving the receipt out of totals and amount
        // searches. Plain numbers ("245.6") pass through untouched.
        let amount = Self.plainAmount(amount)
        // The symbol the review reasons below quote amounts with — the
        // receipt's own currency, so a rupee receipt isn't questioned in "$".
        let currencyCode = Self.resolveCurrency(modelCurrency: modelCurrency, sourceText: sourceText)
        let money = currencyCode.isEmpty ? AppCurrency.current.symbol : AppCurrency.symbol(forCode: currencyCode)
        // What's known about receipts from this receipt's country (India:
        // where the amount paid is, day-first dates) — see
        // `ReceiptCountryProfile`. `layoutText` is the same receipt read row
        // by row, label and number together.
        let profile = (sourceText ?? layoutText).flatMap(ReceiptCountryProfile.detect(in:))
        let dayFirst = profile != nil
        var needsReview = modelReportedLowConfidence
        var reason = modelReason
        var resolvedVendor = vendor
        var resolvedAmount = amount
        if vendor.isEmpty {
            needsReview = true
            if reason.isEmpty { reason = "Vendor name missing" }
        } else if looksLikeReceiptJargon(vendor) {
            // Same precedence as the date branches below: deterministic text
            // beats model inference, and a name the model plainly did not
            // read off the top of the receipt is worse than no name at all,
            // because it looks plausible in a tax record and never gets a
            // second glance.
            //
            // Real cases, all from one photo of a NAAN AND KABOB card slip:
            // "CRE" (from CREDIT VOUCHER) and, on two later runs, "Sul"
            // (from Sub-total) — both belonging to a second receipt at the
            // edge of the frame.
            //
            // ManualEntryOCRPrefill.likelyVendorLine is the right substitute
            // precisely because it is conservative: it prefers a printed
            // email domain, rejects digit-heavy lines and addresses, and
            // returns nil rather than guess. When it does answer, it has
            // earned it — and its answer is checked against the same jargon
            // test, so one heuristic cannot hand another its own mistake.
            needsReview = true
            // Every candidate, not just the first. On a photo containing two
            // receipts, OCR can return the intruding one's lines first, so
            // the single best guess was "Manager" — itself jargon — and a
            // caller with nothing else on offer kept "CRE". That is how a
            // guardrail written to replace CRE left it in place on a receipt
            // whose actual name, NAAN AND KABOB LLC, was three lines away.
            //
            // The substitute must clear the same bar as the answer it
            // replaces. Measured the hard way: substituting on a weaker test
            // turned a CORRECT "Felipe Monteras Tree Trimming" into "Q Need
            // help?", and produced "All set!" and "< Inbox" on two others —
            // chat and mail chrome that these candidates happily include,
            // and that the jargon list knows nothing about.
            if let sourceText,
               let better = ManualEntryOCRPrefill.vendorCandidates(in: sourceText).first(where: {
                   // All three, and each earns its place: the first rules
                   // out fragments ("THU", "CRE"), the second column
                   // headers and staff lines ("Sub Tax Tota", "Manager"),
                   // the third anything from the body of the receipt.
                   !looksLikeReceiptJargon($0)
                       && !containsAnyReceiptWord($0)
                       && appearsNearTheTop($0, of: sourceText)
               }) {
                resolvedVendor = better
                if reason.isEmpty {
                    reason = "Vendor read as \"\(better)\" from the receipt itself, not \"\(vendor)\" — please confirm."
                }
            } else if reason.isEmpty {
                // Nothing better to offer, so the model's answer stands —
                // but flagged, which is the whole point. Never silently
                // replaced by a blank: the user can still see what was read
                // and correct it.
                reason = "\"\(vendor)\" doesn't look like a business name — please check it."
            }
        } else if !appearsNearTheTop(vendor, of: sourceText) {
            // Flag only, never substitute. A vendor printed somewhere other
            // than the top is suspicious, but it is a much weaker signal
            // than outright jargon: emailed receipts, payment-app
            // screenshots and invoices routinely put the business name
            // below a header, and on those the deterministic reader has
            // nothing better to offer — it returns the app's own chrome.
            // Replacing a plausible name on this signal alone lost a
            // correct answer in testing.
            needsReview = true
            if reason.isEmpty {
                reason = "\"\(vendor)\" isn't printed at the top of this receipt — please check it."
            }
        }
        if amount.isEmpty || Double(amount) == nil || Double(amount) == 0 {
            needsReview = true
            if reason.isEmpty { reason = "Amount missing or unreadable" }
        } else if let sourceText, let amountValue = Double(amount) {
            // Cross-check against what's actually printed — a model asked
            // for a grand total that's blank on the receipt (tip line never
            // filled in, no total written) can fabricate a plausible-looking
            // number rather than returning empty, the same failure mode
            // ReceiptDateDetector catches for dates. Confirmed real case: a
            // receipt with a blank TOTAL AMOUNT line and only "$66.23"
            // printed came back with $142.51 saved.
            //
            // Unlike the date check, this never auto-corrects: a receipt has
            // many numbers (line items, subtotal, tax, tip, card digits),
            // so guessing which one is "the" total risks writing a
            // different wrong figure into a tax record. Flag only.
            //
            // An empty detector result used to skip this check entirely, on
            // the reasoning that "no amounts found" means the format wasn't
            // recognized rather than that the model invented one. That left
            // the guardrail switched off in exactly the case where invention
            // is most likely — an image with no amount anywhere on it.
            //
            // Found by photographing the document-scanner screen itself: the
            // model returned $142.51, which is not a coincidence and was not
            // free invention. It was the literal example value from this
            // app's own prompt ("e.g. 142.51", FoundationModelsService's
            // amount @Guide), echoed back because there was nothing to read.
            // Almost certainly the same cause as the original $142.51 case
            // AMOUNT_GUARDRAIL_PLAN.md records. The prompt no longer uses a
            // memorable number, and this no longer stays silent.
            let printed = ReceiptAmountDetector.amounts(in: sourceText)
            let normalizedAmount = String(format: "%.2f", amountValue)
            //
            // Gated on the same length rule the date guardrail uses: an
            // empty `sourceText`, or a fragment of one, means OCR failed or
            // the render did — not that the image had no amount on it.
            // Flagging that would mark every receipt from a provider that
            // supplies no text, and every bad photo, for review.
            if printed.isEmpty,
               sourceText.trimmingCharacters(in: .whitespacesAndNewlines).count
                >= minimumSourceTextLengthForNoDateRejection {
                needsReview = true
                if reason.isEmpty {
                    // The leading "No amount could be found" is matched by
                    // `ReceiptSubmitView.noAmountFoundMarker` to raise the
                    // blocking `.needsAmount` prompt with the field left
                    // empty rather than seeded — this is the strongest of
                    // the amount guardrails (see that constant's comment):
                    // an image with zero currency-shaped text on it at all
                    // cannot have produced this figure by misreading a real
                    // line, only by inventing one. Keep the wording's lead
                    // in sync with that marker if either changes.
                    reason = "No amount could be found on this image — please check \(money)\(amount)."
                }
            } else if !printed.isEmpty, !printed.contains(normalizedAmount) {
                needsReview = true

                // The model's figure is provably not on this receipt, so
                // there is no case for keeping it over one that is. This is
                // narrower than "guess the total", which the comment above
                // rightly rejects: the substitute must be a figure the
                // detector actually found printed, and it only ever replaces
                // an answer already shown to be absent.
                //
                // The evidence for allowing it at all: on one NAAN AND KABOB
                // card slip, Apple On-Device produced $13.48 (a gratuity
                // suggestion), then $100.41, $134.48, $187.91, $46.94,
                // $102.31 and $46 (a SEQ number) across seven scans, while
                // ManualEntryOCRPrefill read $89.93 correctly every time
                // from the same OCR text. Claude, which sees the image, also
                // read $89.93 first time.
                //
                // Still flagged, always: this improves the stored figure, it
                // does not verify it.
                if let candidate = ManualEntryOCRPrefill.likelyGrandTotal(in: sourceText),
                   let candidateValue = Double(candidate),
                   printed.contains(String(format: "%.2f", candidateValue)),
                   candidateValue != amountValue {
                    resolvedAmount = candidate
                    if reason.isEmpty {
                        reason = "Amount read as \(money)\(candidate) from the receipt — \(money)\(amount) isn't printed on it. Please confirm."
                    }
                } else if reason.isEmpty {
                    reason = "Amount \(money)\(amount) isn't printed on this receipt — please check it."
                }
            } else if !printed.isEmpty,
                      let candidate = ManualEntryOCRPrefill.likelyGrandTotal(in: sourceText),
                      let candidateValue = Double(candidate),
                      abs(candidateValue - amountValue) >= 0.005 {
                // The model's figure IS printed — it just may not be the
                // total. This is the gratuity-table case: on a card slip
                // whose TOTAL AMOUNT line is blank, "15% = $13.48" is
                // printed, so the not-printed check above passes it
                // silently, and $13.48 lands in a tax record as the cost of
                // dinner.
                //
                // Flag always, but only sometimes silent: a genuine total
                // can never be smaller than a line item that belongs to it,
                // so when the labeled total EXCEEDS the model's figure, the
                // model has picked a line item and the total line is simply
                // the better answer — this is the multi-page-invoice case,
                // where "master bedroom light $63" sits ahead of "Total
                // $1001" and the model latched onto the first line item on
                // page 1 instead. Substitute there.
                //
                // The reverse — a labeled total SMALLER than the model's
                // figure — is the card-slip case this branch's original
                // comment protects: a printed "TOTAL 46.94" with a
                // handwritten tip added on top, where the model's $56.94 is
                // the truer number and the "total" line is stale. That
                // direction keeps flag-only behaviour, unchanged. The
                // asymmetry is deliberate, not an oversight — do not
                // collapse the two branches back into one.
                needsReview = true

                // A printed gratuity-guideline table breaks the
                // larger/smaller asymmetry above outright: every row in it —
                // 15%, 18%, 20%, 30% — is by construction LARGER than the
                // real total, so "substitute only when the candidate is
                // larger" never fires for the very case it needs to.
                // Confirmed real case: a Masala Bae receipt printed
                // "Total $47.39" alongside a 15/18/20/30% tip table, the
                // model reported the 30% row's $61.61, and because 47.39 is
                // smaller than 61.61 the ordinary rule below kept the
                // suggestion and only flagged it.
                //
                // Only qualifies when the model's own figure appears
                // EXCLUSIVELY on gratuity-suggestion lines — never on any
                // other line of the receipt — so a figure that happens to
                // also be a genuine, smaller-than-usual total (or that
                // coincides with a tip-table number by chance) doesn't get
                // silently overridden by this narrower rule; it falls
                // through to the ordinary larger/smaller handling instead.
                var onGratuityLines = Set<String>()
                var onOtherLines = Set<String>()
                for line in sourceText.components(separatedBy: .newlines) {
                    let lineAmounts = ReceiptAmountDetector.amounts(in: line)
                    if ManualEntryOCRPrefill.isGratuitySuggestionLine(line) {
                        onGratuityLines.formUnion(lineAmounts)
                    } else {
                        onOtherLines.formUnion(lineAmounts)
                    }
                }
                let modelFigureIsOnlyAGratuitySuggestion = onGratuityLines.contains(normalizedAmount)
                    && !onOtherLines.contains(normalizedAmount)

                // Second, layout-independent way to reach the same
                // conclusion when the line-shape check above can't: a
                // photographed receipt's tip table is often read by Vision
                // column-wise ("Tip / 15% / 18% / 20% / 30% / Amount /
                // $7.11 / ... / Total / $54.50 / ... / $61.61"), so no line
                // ever carries both a percent and a dollar figure and
                // `modelFigureIsOnlyAGratuitySuggestion` above stays false
                // even though the receipt plainly has a suggestion table.
                // Real case: a Masala Bae photo OCR'd exactly that way, with
                // "Total $47.39" printed earlier and the model reporting the
                // table's $61.61. On a receipt that prints a tip table at
                // all, every suggested total is by construction larger than
                // what was actually charged — so a model figure ABOVE the
                // labeled total on such a receipt is a suggestion even when
                // the row pairing that would prove it directly has been
                // destroyed by column-wise OCR. The direction is the tell.
                // Deliberately one-sided: this says nothing about a model
                // figure BELOW the total, which still falls through to the
                // ordinary larger/smaller handling further down.
                let modelFigureLooksLikeATableSuggestion = modelFigureIsOnlyAGratuitySuggestion
                    || (ManualEntryOCRPrefill.hasGratuitySuggestionTable(in: sourceText) && amountValue > candidateValue)

                // The one case the smaller-Total direction below must not
                // protect: the model's figure printed only on item lines. A
                // total is never smaller than one of its own items, so the
                // Total line wins. Real case: a Thai Cafe check where OCR
                // read "$16.20" as "516.20" on the Cashew Chicken line, and
                // the model reported it, over a printed "Total $33.57".
                // Same "exclusively" test as the gratuity rows above, so a
                // figure that also appears on a VISA or tip line — the
                // handwritten-tip charge this direction exists for — is
                // never overridden.
                var linesCarryingTheModelFigure: [String] = []
                for line in sourceText.components(separatedBy: .newlines)
                    where ReceiptAmountDetector.amounts(in: line).contains(normalizedAmount) {
                    linesCarryingTheModelFigure.append(line)
                }
                let modelFigureIsOnlyALineItem = !linesCarryingTheModelFigure.isEmpty
                    && linesCarryingTheModelFigure.allSatisfy(ManualEntryOCRPrefill.isLineItemLine)

                // `likelyGrandTotal` answers from a labeled Total line when it
                // finds one, and otherwise falls back to the largest number
                // on the receipt. That fallback is only a guess — good enough
                // to replace a tip suggestion (it already excludes the
                // suggestion lines), but not to overwrite any other figure
                // that is itself printed: on a column-wise-OCR'd Thai Cafe
                // check it was a misread "$16.20" → "516.20", and it replaced
                // the model's correct $19.91. So the larger-figure and
                // line-item rules need a labeled Total; without one, flag.
                let candidateIsALabeledTotal = !BillTotalsParser.extractTotals(from: sourceText).total.isEmpty

                if modelFigureLooksLikeATableSuggestion {
                    // Substitute regardless of which is larger — unlike the
                    // branch below, a tip suggestion is never a truer number
                    // than the printed total, no matter its size.
                    resolvedAmount = candidate
                    if reason.isEmpty {
                        reason = "Amount read as \(money)\(candidate) from the receipt's Total line — \(money)\(amount) is a tip suggestion, not what was charged. Please confirm."
                    }
                } else if !candidateIsALabeledTotal {
                    if reason.isEmpty {
                        reason = "Amount \(money)\(amount) is printed here, but no Total line could be read to confirm it — please check it."
                    }
                } else if candidateValue > amountValue || modelFigureIsOnlyALineItem {
                    resolvedAmount = candidate
                    if reason.isEmpty {
                        reason = "Amount read as \(money)\(candidate) from the receipt's Total line — \(money)\(amount) looks like a line item. Please confirm."
                    }
                } else if reason.isEmpty {
                    reason = "Amount \(money)\(amount) is printed here, but \(money)\(candidate) looks like the total — please check which is right."
                }
            }

            // Arithmetic check on whatever amount survived the above. When
            // the misread lands on the Total line itself, the model and the
            // Total line agree and nothing above objects — only the sum shows
            // it. Real case: a "$" read as "5" turns "$33.57" into "533.57".
            //
            // Upward only, and generous: a second tax line, a service charge
            // or a tip written into the Total all legitimately push the total
            // past subtotal + tax, so only a figure half as large again gets
            // flagged. Skipped unless both a subtotal and a tax line were
            // read. Flag only — the sum can't say which of the lines is wrong.
            let totals = BillTotalsParser.extractTotals(from: sourceText)
            if let resolvedValue = Double(resolvedAmount),
               let subtotal = Double(totals.subtotal),
               let tax = Double(totals.tax) {
                let expected = subtotal + tax + (Double(totals.serviceCharge) ?? 0)
                if expected > 0, resolvedValue > expected * 1.5 {
                    needsReview = true
                    if reason.isEmpty {
                        reason = "Amount \(money)\(resolvedAmount) is far more than this receipt's subtotal plus tax (\(money)\(String(format: "%.2f", expected))) — please check it."
                    }
                }
            }
        }
        // The country's own rules for where the amount paid is printed
        // outrank the general checks above, which were written for US
        // receipts: on an Indian bill "Bill Total" and "Sub Total" come
        // before GST, the paid figure is often whole rupees, and "₹" is
        // misread as a digit.
        if let profile,
           let paid = profile.payable(rows: layoutText, flat: sourceText ?? "",
                                      modelAmount: Double(resolvedAmount)) {
            let current = Double(resolvedAmount)
            if current.map({ abs($0 - paid.value) > 0.005 }) ?? true {
                let figure = String(format: "%.2f", paid.value)
                let note = "Amount read as \(money)\(figure) from the receipt's \(paid.source.isEmpty ? "total" : paid.source) line\(current.map { ", not \(money)\(String(format: "%.2f", $0))" } ?? "")."
                resolvedAmount = figure
                // An amount doubt from the general checks no longer applies.
                if reason.hasPrefix("Amount") || reason.hasPrefix("No amount") { reason = "" }
                if paid.addsUp {
                    // Taxes add up to it: settled, but say what changed.
                    if !needsReview || reason.isEmpty { needsReview = modelReportedLowConfidence }
                } else {
                    needsReview = true
                    reason = reason.isEmpty ? "\(note) Please confirm." : "\(note) · \(reason)"
                }
            } else if paid.addsUp, reason.hasPrefix("Amount") || reason.hasPrefix("No amount") {
                // The model was right and the taxes prove it.
                reason = ""
                needsReview = modelReportedLowConfidence
            }
        }

        // Accept any format receipts actually use (M/d/yy, MM/dd/yyyy, …), not
        // just yyyy-MM-dd — otherwise a correctly-read date in the receipt's
        // own format would be treated as "unreadable" and dropped for today.
        // A day-first country's "27/11/26" is turned round first.
        let rawWorkDate = dayFirst ? Self.dayFirstToISO(rawWorkDate) ?? rawWorkDate : rawWorkDate
        var resolvedWorkDate = ClaudeService.normalizeDate(rawWorkDate)
        if let parsed = ClaudeService.flexibleDate(rawWorkDate) {
            // Well-formed but implausible: a model working from noisy OCR
            // text (no visual layout to anchor on) can hallucinate a
            // plausible-looking date rather than admitting none was found —
            // this catches that even though it passes the parse check above.
            let calendar = Calendar.current
            let now = Date()
            // Set when the date is thrown away entirely (see the absurd tier
            // below). The printed-text cross-check underneath is then moot —
            // there is no longer a model-reported date to cross-check, and
            // running it would "correct" the discarded value straight back in.
            var dateRejected = false
            if parsed > calendar.date(byAdding: .day, value: 1, to: now)! {
                needsReview = true
                if reason.isEmpty { reason = "Date is in the future" }
            } else if parsed < calendar.date(byAdding: .year, value: -absurdlyOldYears, to: now)! {
                // Tier 2 — absurd, not merely stale. Reject the date rather
                // than store it. See `absurdlyOldYears` for the threshold's
                // rationale; the confirmed case was a medical bill with no
                // transaction date printed at all, whose patient date of
                // birth (01/30/1969) was read as the work date, flagged, and
                // saved anyway.
                //
                // Rejecting means "this receipt has no date", which is a
                // state the app already knows how to handle: the reason ends
                // in the same "defaulted to today" suffix
                // `ReceiptSubmitView.finishAfterSave` and
                // `ScannedTextSubmitView` match on to raise their date
                // prompt, so this routes into that existing ask-the-user flow
                // with no new plumbing. Appended rather than assigned, so an
                // earlier reason (a missing vendor, the model's own
                // low-confidence note) survives while the suffix stays last.
                needsReview = true
                dateRejected = true
                resolvedWorkDate = todayString()
                let rejection = "Date \(ClaudeService.normalizeDate(rawWorkDate)) is \(approximateAge(of: parsed, asOf: now, calendar: calendar)) old — that isn't a purchase date, so it was ignored and defaulted to today"
                reason = reason.isEmpty ? rejection : "\(reason) · \(rejection)"
            } else if parsed < calendar.date(byAdding: .month, value: -15, to: now)! {
                needsReview = true
                // Say how old, not just "old" — "over a year" reads the same
                // for a 16-month-old receipt (routine, probably fine) and a
                // 9-year-old one (something is wrong), and the user is being
                // asked to judge exactly that difference.
                if reason.isEmpty {
                    reason = "Date \(ClaudeService.normalizeDate(rawWorkDate)) is \(approximateAge(of: parsed, asOf: now, calendar: calendar)) old — please confirm"
                }
            }

            if let sourceText, !dateRejected {
                let printed = ReceiptDateDetector.dates(in: sourceText, dayFirst: dayFirst)
                let parsedDay = calendar.startOfDay(for: parsed)
                // Empty means either "no date-like string is printed here at
                // all" or "one was printed but excluded as a non-transaction
                // date" — two situations that call for opposite treatment,
                // which is why this branch checks
                // `containsExcludedNonTransactionDate` before deciding
                // anything from an empty `printed`. Acting on emptiness
                // alone would punish correct reads on unusual receipts
                // (the historical reasoning here) *and* re-break the
                // DOB/due-date fix below it if a length threshold were used
                // as a substitute discriminator — length cannot tell the
                // two situations apart, only content can.
                if !printed.isEmpty && !printed.contains(parsedDay) {
                    needsReview = true
                    if printed.count == 1 {
                        // Unambiguous: the receipt shows exactly one date
                        // and it isn't the one the model reported.
                        // Deterministic text beats model inference here —
                        // take the printed date. Still flagged, so the
                        // correction is visible, but the *stored* value is
                        // right even if the user never looks.
                        let formatter = DateFormatter()
                        formatter.locale = Locale(identifier: "en_US_POSIX")
                        formatter.dateFormat = AppConstants.sheetDateFormat
                        resolvedWorkDate = formatter.string(from: printed[0])
                        if reason.isEmpty {
                            reason = "Date corrected to \(resolvedWorkDate) — the receipt shows that, not \(rawWorkDate). Please confirm."
                        }
                    } else if reason.isEmpty {
                        // Genuine ambiguity (multiple dates on the receipt,
                        // model's answer matches none) — flag, don't guess.
                        reason = "Date \(rawWorkDate) doesn't appear on this receipt. Please confirm."
                    }
                } else if printed.isEmpty
                    && !ReceiptDateDetector.containsExcludedNonTransactionDate(in: sourceText)
                    && sourceText.trimmingCharacters(in: .whitespacesAndNewlines).count
                        >= minimumSourceTextLengthForNoDateRejection {
                    // The North Coast Brewing case: a real, plausible,
                    // well-formed date with nothing behind it — no
                    // date-like string anywhere in the text, excluded or
                    // otherwise — so the receipt genuinely has no date
                    // printed, and the model filled in a blank rather than
                    // admitting that (the prompt explicitly allows an empty
                    // answer for exactly this situation). Every existing
                    // guard above passed it: the date parses, isn't in the
                    // future, isn't absurdly old.
                    //
                    // The `containsExcludedNonTransactionDate` check just
                    // above is what makes this safe to apply at realistic
                    // OCR lengths: a medical bill whose only date-like text
                    // is a guarantor's DOB or a due date takes the *other*
                    // branch (unflagged, model's date kept), no matter how
                    // long the surrounding text runs — see
                    // `minimumSourceTextLengthForNoDateRejection` for why
                    // length itself no longer does that discrimination.
                    //
                    // Treated exactly like the tier-2 absurd rejection
                    // above, reusing its shape rather than inventing new
                    // plumbing: reject rather than store, default to
                    // today, and end the reason in the same
                    // "defaulted to today" suffix `ReceiptSubmitView
                    // .finishAfterSave` and `ScannedTextSubmitView` match
                    // on to raise their date prompt — so this routes into
                    // the existing ask-the-user flow instead of a new one.
                    needsReview = true
                    resolvedWorkDate = todayString()
                    let rejection = "Date \(ClaudeService.normalizeDate(rawWorkDate)) isn't printed anywhere on this receipt, so it was ignored and defaulted to today"
                    reason = reason.isEmpty ? rejection : "\(reason) · \(rejection)"
                }
            }
        } else {
            needsReview = true
            // The model gave nothing usable. Before falling back to today,
            // ask the deterministic detector what is actually printed — the
            // same precedence the corrected-date branch above already
            // applies ("deterministic text beats model inference"), just
            // extended to the case where the model offered no inference at
            // all. It was never consulted here, so a date the app could see
            // was thrown away in favour of today's.
            //
            // Measured: on the 15 fixture receipts, Apple On-Device produced
            // no usable date 8 times out of 12, every one of which landed
            // here.
            //
            // Only an unambiguous single date is taken, exactly as above.
            // Several printed dates with no model answer to arbitrate is
            // genuine ambiguity, and guessing between them would write a
            // confident wrong date into a tax record — the failure this
            // whole function exists to prevent.
            var recovered = false
            if let sourceText,
               !ReceiptDateDetector.containsExcludedNonTransactionDate(in: sourceText) {
                // The first date in the text, not the only one. Requiring
                // exactly one made this dead code: real receipts carry
                // several date-shaped strings (card expiry, "valid until",
                // times misread as dates), so on the fixture set it never
                // fired once and all 8 failures still stored today.
                //
                // Taking the first is defensible where correcting a wrong
                // answer would not be. The alternative here is not the
                // model's date — there isn't one — it is *today's*, which is
                // certainly wrong. The first date printed is where the
                // transaction date lives on almost every receipt, and the
                // result is flagged either way, so the user still confirms.
                // Only a date that could be a purchase date: OCR reads a
                // handwritten "27/11/26" as "27/11/86" and that is not a
                // 40-year-old receipt (SilkBazaar, Nov 2026).
                let calendar = Calendar.current
                let earliest = calendar.date(byAdding: .year, value: -absurdlyOldYears, to: Date())!
                let latest = calendar.date(byAdding: .day, value: 1, to: Date())!
                let printed = ReceiptDateDetector.dates(in: sourceText, dayFirst: dayFirst)
                    .filter { $0 >= earliest && $0 <= latest }
                if let first = printed.first {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = AppConstants.sheetDateFormat
                    resolvedWorkDate = formatter.string(from: first)
                    recovered = true
                    if reason.isEmpty {
                        reason = "Date read as \(resolvedWorkDate) from the receipt itself — please confirm."
                    }
                }
            }

            // Include the actual string the AI returned (when there was one)
            // so a future "why didn't this parse?" is answerable by reading
            // the review reason instead of re-scanning and guessing. Both
            // branches end in "defaulted to today" — callers that need to
            // detect this case (the "set the date" prompt) match on that
            // suffix rather than the exact string, so this stays compatible.
            // A recovered date deliberately does NOT end that way: the app
            // now has a real answer, so the prompt asking the user to supply
            // one would be asking for something it already has. It stays
            // flagged either way.
            if reason.isEmpty && !recovered {
                reason = rawWorkDate.isEmpty
                    ? "Date unreadable, defaulted to today"
                    : "Couldn't parse date: \"\(rawWorkDate)\" — defaulted to today"
            }
        }
        // Only ever store a recognized token (built-in or custom) or empty —
        // never let a model's free-text deviation into the vocabulary
        // silently corrupt it.
        var resolvedVendorType = VendorTypeToken.resolve(rawVendorType) ?? ""
        // "Kailas Hotels" is a restaurant in India; the model left it blank.
        if resolvedVendorType.isEmpty, let hint = profile?.vendorTypeHint(forVendor: resolvedVendor) {
            resolvedVendorType = hint
        }
        return ExtractedReceipt(
            vendor: resolvedVendor,
            workDate: resolvedWorkDate,
            amount: resolvedAmount,
            comments: comments,
            vendorType: resolvedVendorType,
            needsReview: needsReview,
            reviewReason: reason,
            currency: currencyCode,
            currencyIsPrinted: sourceText.flatMap(AppCurrency.detectCode(in:)) != nil)
    }

    /// "27/11/26", "27-11-2026", "5.11.26" → "2026-11-27" for a country
    /// that writes the day first; nil for anything else.
    static func dayFirstToISO(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let match = trimmed.range(of: #"^(\d{1,2})[/.\-](\d{1,2})[/.\-](\d{4}|\d{2})"#,
                                        options: .regularExpression) else { return nil }
        let parts = trimmed[match].split(whereSeparator: { "/.-".contains($0) }).compactMap { Int($0) }
        guard parts.count == 3, (1...31).contains(parts[0]), (1...12).contains(parts[1]) else { return nil }
        // Two digits: this century unless that's in the future ("86" is
        // 1986, which the age check then rejects rather than storing 2086).
        let thisYear = Calendar.current.component(.year, from: Date())
        let year = parts[2] >= 100 ? parts[2] : (2000 + parts[2] > thisYear + 1 ? 1900 + parts[2] : 2000 + parts[2])
        return String(format: "%04d-%02d-%02d", year, parts[1], parts[0])
    }

    /// The printed text wins over the model when it names a currency
    /// outright (₹, "Rs.", €): a model asked about a receipt with a "$"-free
    /// total can still default to USD, but "Rs. 5,120.00" can't be misread.
    /// The model's answer covers what text can't — a photo sent with no OCR
    /// text, or a receipt whose only clue is a "$" and an address.
    static func resolveCurrency(modelCurrency: String, sourceText: String?) -> String {
        if let sourceText, let printed = AppCurrency.detectCode(in: sourceText) { return printed }
        return AppCurrency.normalizedCode(modelCurrency) ?? ""
    }
}

/// Shared prompt preamble every `ReceiptExtractor` prepends to its request —
/// keeping this in one place means Claude/OpenAI/Gemini give the model
/// identical grounding. Two things an LLM has no way to know on its own:
/// today's date (so it can judge "is this date plausible?" instead of
/// guessing blind) and what this category is actually for (so it can write
/// better Comments and sanity-check whether the receipt looks like it
/// belongs), if the user bothered to write one.
enum ExtractionPrompt {
    /// `modelNormalizesDate` controls who converts the receipt's printed date
    /// into `yyyy-MM-dd`. The cloud models (Claude/OpenAI/Gemini/Perplexity)
    /// do it themselves reliably, so they get today's date for plausibility
    /// grounding plus an explicit format instruction.
    ///
    /// Apple's small on-device model passes `false`, for a confirmed reason:
    /// asking it to both *find* the date and *reformat* it is two tasks, and
    /// when it couldn't manage the conversion it fell back to copying the one
    /// correctly-formatted yyyy-MM-dd string in its context — today's date,
    /// handed to it by this very preamble. That produced a well-formed but
    /// wrong date that passed every downstream plausibility check silently
    /// (real case: a receipt printed "Ordered: 8/8/26 2:29 PM" saved as
    /// today's date, while the model's own Comments correctly quoted
    /// "8/8/26"). So for that model this omits today's date entirely — no
    /// copyable target — and asks only for the date exactly as printed,
    /// leaving normalization to `ClaudeService.flexibleDate`, which handles
    /// the receipt formats deterministically.
    static func preamble(categoryContext: String, modelNormalizesDate: Bool = true) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = AppConstants.sheetDateFormat

        let dateGrounding = modelNormalizesDate
            ? "Today's date is \(formatter.string(from: Date())), given only so you can judge whether a date you find is plausible — never output today's date as the receipt's date unless the receipt itself clearly shows that date. "
            : ""
        let formatInstruction = modelNormalizesDate
            ? "Output it as yyyy-MM-dd, expanding a 2-digit year to 20YY (so 3/20/24 becomes 2024-03-20). "
            : "Copy the date exactly as it is printed on the receipt — do not convert, reformat, or reorder it, and never substitute a date from anywhere else. "

        var lines = [dateGrounding + "The transaction date can appear near the top (often beside a check or order number) or in the payment / card-approval block near the bottom — check both. Look for labels like \"Date\", \"Ordered\", \"Order Date\", \"Transaction Date\", \"Sale Date\", or \"Served\" (e.g. a line like \"Date: 3/20/24\" or \"Ordered: 8/8/26\"). " + formatInstruction + "Only if there is genuinely no date anywhere, return an empty string — never guess or invent one. Some documents, especially medical and utility bills, print dates that are not the transaction date: a date of birth, a due date, an expiry, a statement or coverage period. Never report one of those as the date; if the only dates on the page are labelled that way, the correct answer is an empty string."]
        if !categoryContext.isEmpty {
            lines.append("This receipt is being filed under a category described by the user as: \"\(categoryContext)\". Use this to write more specific Comments, and lower your confidence if the receipt looks unrelated to this description.")
        }
        return lines.joined(separator: " ")
    }
}

/// A backend that can turn a receipt (image/PDF bytes, or text already OCR'd
/// on-device) into structured fields. `ClaudeService` was the first and only
/// implementation; `OpenAIService`/`GeminiService` conform the same way, and
/// a future on-device Apple Intelligence backend would too — nothing
/// downstream (HITL flagging, HistoryEntry, the pipeline) needs to change
/// when the engine changes, since they all speak `ExtractedReceipt`.
protocol ReceiptExtractor {
    /// `categoryContext` is the user-written description of the category
    /// this receipt is being filed under (e.g. "Expenses for my IT company",
    /// "Rental property — Monteras St"), if one was set — gives the model
    /// real signal for writing better Comments and judging whether a receipt
    /// looks like it belongs. Empty string if the category has no description.
    func extract(data: Data, kind: ReceiptKind, categoryContext: String) async throws -> ExtractedReceipt
    func extract(ocrText: String, categoryContext: String) async throws -> ExtractedReceipt
}

/// Which AI backend performs extraction. Stored in App Group UserDefaults so
/// the share extension honors the same choice as the main app.
enum ExtractionProvider: String, Codable, CaseIterable, Identifiable {
    case claude
    case openAI
    case gemini
    case perplexity
    case azureDocumentIntelligence
    case appleOnDevice

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .openAI: return "OpenAI"
        case .gemini: return "Google Gemini"
        case .perplexity: return "Perplexity"
        case .azureDocumentIntelligence: return "Microsoft Document Intelligence"
        case .appleOnDevice: return "Apple On-Device"
        }
    }

    /// Apple On-Device requires iOS 26 + the Foundation Models framework.
    /// Selectable on iOS 26+; whether the model is actually ready on this
    /// specific device (eligible hardware + Apple Intelligence enabled) is
    /// checked at extraction time, surfacing a clear error if not.
    var isAvailable: Bool {
        guard self == .appleOnDevice else { return true }
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// Whether this provider produces bill itemization good enough to put in
    /// front of a user. Every provider *can* run `BillItemizationService`,
    /// but Apple's small on-device model isn't accurate enough on real bills
    /// to be worth offering — it has a 4,096-token context and no
    /// receipt-specific training, so complex multi-item bills come back
    /// unreliable (the same limitation documented in
    /// `FoundationModelsService.itemizeBill`). Rather than let someone hit
    /// that and conclude the feature is broken, the Check a Bill entry point
    /// is hidden entirely while this provider is selected.
    ///
    /// Deliberately keyed off the provider, not the device: a recent iPhone
    /// that *can* run Apple On-Device hits the same accuracy problem, and an
    /// older iPhone can't select it in the first place.
    var supportsBillItemization: Bool {
        self != .appleOnDevice
    }

    /// Whether this provider actually looks at the image, or only ever sees
    /// on-device OCR text.
    ///
    /// Apple On-Device is text-only: `FoundationModelsService.extract(data:)`
    /// runs Vision OCR and hands the result to the same text path
    /// `extract(ocrText:)` uses. So "send the full image instead" is not a
    /// different attempt for it — it is the identical attempt with a fresh
    /// random sample, which is why the same photo produced $187.91, then
    /// $46.94, then $102.31 on consecutive scans.
    ///
    /// `SubmissionPipeline.extractWithFallback` uses this to decide whether
    /// its full-image retry means anything. Azure Document Intelligence reads
    /// the document directly; the cloud LLMs are all vision models.
    var seesTheImage: Bool {
        self != .appleOnDevice
    }
}

/// Whether extraction sends the full image/PDF, or on-device OCR text only
/// (cheaper/faster, with an automatic full-image retry if the result looks
/// unreliable — see `SubmissionPipeline`).
enum ExtractionMode: String, Codable, CaseIterable, Identifiable {
    case fullImage
    case onDeviceOCR

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fullImage: return "Full Image"
        case .onDeviceOCR: return "On-Device OCR Text"
        }
    }
}

/// Raised when Offline mode is on but a network-dependent provider is chosen.
enum OfflineModeError: LocalizedError {
    case cloudProviderBlocked(ExtractionProvider)

    var errorDescription: String? {
        switch self {
        case .cloudProviderBlocked(let provider):
            return "Offline mode is on, so \(provider.displayName) (which needs the internet) is blocked. Switch the AI Provider to Apple On-Device in Settings, or turn off Offline mode."
        }
    }
}

/// Classifies an extraction failure as "the AI genuinely couldn't be
/// reached, but nothing is wrong with the receipt itself" vs. a real
/// failure worth queuing for retry.
///
/// This distinction matters because `ReceiptSubmitView` has a perfectly
/// good deterministic fallback (Vision OCR + `ManualEntryOCRPrefill`)
/// sitting unused — when the only problem is connectivity, the user should
/// be offered that path immediately instead of having the receipt dumped
/// into the Retry Queue with nothing extracted.
///
/// Deliberately narrow. Two categories count:
///   - `OfflineModeError.cloudProviderBlocked` — Offline mode is on and the
///     selected provider needs the network. This isn't even a network
///     *attempt*, just a local guard, but it's the same situation from the
///     user's point of view: "AI is unreachable right now, the receipt is
///     fine."
///   - A `URLError` in the "not connected" family: `.notConnectedToInternet`,
///     `.networkConnectionLost`, `.cannotFindHost`, `.cannotConnectToHost`,
///     `.timedOut`, `.dataNotAllowed`, `.internationalRoamingOff`. These are
///     all "the request never got a response from the provider" — no signal
///     at all about whether the receipt, the API key, or the request itself
///     was valid.
///
/// Deliberately NOT included: any error that reached the provider and got
/// an answer back, even an unhappy one. A bad/expired API key, a 429 rate
/// limit, a 500 from the provider, a malformed-response parse failure —
/// these all mean the network worked and something else is actually wrong,
/// so "just try again on-device" would silently hide a problem (like an
/// expired key) that the user needs to see and fix. Those still queue.
enum ExtractionFailureClass {
    case connectivity
    case other

    static func classify(_ error: Error) -> ExtractionFailureClass {
        if case OfflineModeError.cloudProviderBlocked = error {
            return .connectivity
        }
        if let urlError = error as? URLError {
            let connectivityCodes: Set<URLError.Code> = [
                .notConnectedToInternet,
                .networkConnectionLost,
                .cannotFindHost,
                .cannotConnectToHost,
                .timedOut,
                .dataNotAllowed,
                .internationalRoamingOff,
            ]
            if connectivityCodes.contains(urlError.code) {
                return .connectivity
            }
        }
        return .other
    }
}

/// Reads/writes the extraction provider + mode from App Group UserDefaults
/// (not `@AppStorage`, which defaults to `UserDefaults.standard` — the share
/// extension runs in a different sandbox and wouldn't see the same value).
enum ExtractionSettings {
    private static let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!

    static var provider: ExtractionProvider {
        get {
            // Apple On-Device is the default: on capable hardware it works with
            // zero setup (no key, no signup, real AI reading the receipt). Every
            // other provider bills per-user and requires a key before it's
            // actually usable, so defaulting to one of them would just show a
            // "configured" provider that isn't — the honest fallback for
            // incapable devices is the OCR-prefill path, not another provider
            // pretending to be ready.
            // Cloud providers switched off (see `AppConstants.cloudAIEnabled`):
            // Apple On-Device whatever was saved, so a tester who had picked
            // Claude is moved over without their setting being erased.
            guard AppConstants.cloudAIEnabled else { return .appleOnDevice }
            guard let raw = defaults.string(forKey: AppConstants.DefaultsKeys.extractionProvider),
                  let value = ExtractionProvider(rawValue: raw) else { return .appleOnDevice }
            return value
        }
        set { defaults.set(newValue.rawValue, forKey: AppConstants.DefaultsKeys.extractionProvider) }
    }

    static var mode: ExtractionMode {
        get {
            guard let raw = defaults.string(forKey: AppConstants.DefaultsKeys.extractionMode),
                  let value = ExtractionMode(rawValue: raw) else { return .fullImage }
            return value
        }
        set { defaults.set(newValue.rawValue, forKey: AppConstants.DefaultsKeys.extractionMode) }
    }

    /// When true, the app refuses the cloud providers (Claude/OpenAI/Gemini)
    /// and works only with Apple's on-device model — nothing leaves the phone.
    /// Stored in the App Group so the share extension honors it too.
    static var offlineOnly: Bool {
        get { defaults.bool(forKey: AppConstants.DefaultsKeys.offlineOnly) }
        set { defaults.set(newValue, forKey: AppConstants.DefaultsKeys.offlineOnly) }
    }

    /// Throws if Offline mode is on but `provider` is a cloud provider —
    /// parameterized so a caller that's about to run extraction with some
    /// provider *other* than the persisted `ExtractionSettings.provider`
    /// (e.g. a one-shot `forcedProvider` override) can still have the
    /// Offline mode guarantee enforced against what it's actually about to
    /// use, not what happens to be saved in settings. Offline mode is a
    /// user-facing privacy commitment ("nothing leaves the phone"), so this
    /// must hold for the effective provider on every call path, not just the
    /// persisted one — the invariant needs to be structural, not something
    /// every future caller has to remember to check themselves.
    static func assertProviderAllowed(_ provider: ExtractionProvider) throws {
        if (offlineOnly || !AppConstants.cloudAIEnabled) && provider != .appleOnDevice {
            throw OfflineModeError.cloudProviderBlocked(provider)
        }
    }

    /// Throws if Offline mode is on but the currently *selected* provider is
    /// a cloud provider. Call at the start of any extraction or search so
    /// the block is enforced everywhere (main app *and* share extension),
    /// not just hidden in the UI.
    static func assertProviderAllowed() throws {
        try assertProviderAllowed(provider)
    }

    /// True when the currently selected provider can actually run right now —
    /// either it needs no key (Apple On-Device, and only when the model is
    /// actually ready on this device) or its key/credentials are saved.
    /// Lives here (not just in the app target) because the capture fallback
    /// in `ReceiptSubmitView`/`SubmissionPipeline` needs it too, and those
    /// compile into the share extension as well.
    static var aiConfigured: Bool {
        switch provider {
        case .appleOnDevice:
            return appleOnDeviceReady
        case .claude:
            return KeychainHelper.get(AppConstants.KeychainKeys.anthropicAPIKey) != nil
        case .openAI:
            return KeychainHelper.get(AppConstants.KeychainKeys.openAIAPIKey) != nil
        case .gemini:
            return KeychainHelper.get(AppConstants.KeychainKeys.geminiAPIKey) != nil
        case .perplexity:
            return KeychainHelper.get(AppConstants.KeychainKeys.perplexityAPIKey) != nil
        case .azureDocumentIntelligence:
            return KeychainHelper.get(AppConstants.KeychainKeys.azureDocIntelKey) != nil
                && KeychainHelper.get(AppConstants.KeychainKeys.azureDocIntelEndpoint) != nil
        }
    }

    /// Whether Apple's on-device model is usable on this device *right now*,
    /// independent of whether it's the currently-configured provider. Mirrors
    /// the availability dance `aiConfigured` does for the `.appleOnDevice`
    /// case, but exposed standalone so callers can ask "could I fall back to
    /// on-device AI?" without switching `provider` first — e.g.
    /// `ReceiptSubmitView` offering it as a one-shot override when the
    /// user's actually-configured provider (Claude, Gemini, ...) can't be
    /// reached. `SystemLanguageModel.default.availability` reflects device
    /// eligibility + Apple Intelligence being enabled + the model being
    /// downloaded, none of which this app can query cheaply outside
    /// `FoundationModelsService`, so the check has to be gated the same way
    /// that file is (iOS 26+ and the framework actually importable — the
    /// share extension and older toolchains still need to compile this).
    static var appleOnDeviceReady: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) { return FoundationModelsService.isModelReady }
        #endif
        return false
    }

    /// The extractor instance for a given provider — factored out of
    /// `currentExtractor()` so a caller can resolve the extractor for a
    /// provider *other* than the persisted setting (a one-shot override)
    /// without touching `provider` itself, which is a shared App Group
    /// setting the share extension also reads.
    static func extractor(for provider: ExtractionProvider) -> ReceiptExtractor {
        switch provider {
        case .claude: return ClaudeService()
        case .openAI: return OpenAIService()
        case .gemini: return GeminiService()
        case .perplexity: return PerplexityService()
        case .azureDocumentIntelligence: return AzureDocumentIntelligenceService()
        case .appleOnDevice:
            #if canImport(FoundationModels)
            if #available(iOS 26.0, *) { return FoundationModelsService() }
            #endif
            return GeminiService() // fallback on older OS / toolchains
        }
    }

    /// The extractor instance for the currently selected provider.
    static func currentExtractor() -> ReceiptExtractor {
        extractor(for: provider)
    }
}

// MARK: - Archive & Backup

enum BackupReminderFrequency: String, Codable, CaseIterable, Identifiable {
    case off, weekly, monthly

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .off: return "Off"
        case .weekly: return "Weekly"
        case .monthly: return "Monthly"
        }
    }
    var intervalDays: Int? {
        switch self {
        case .off: return nil
        case .weekly: return 7
        case .monthly: return 30
        }
    }
}

/// Backup stamp + reminder preference, in App Group defaults.
enum BackupSettings {
    private static let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!

    static var lastBackupDate: Date? {
        get { defaults.object(forKey: AppConstants.DefaultsKeys.lastBackupDate) as? Date }
        set { defaults.set(newValue, forKey: AppConstants.DefaultsKeys.lastBackupDate) }
    }

    /// Where the user last exported a *copy* of a backup to, via the
    /// document-picker export flow (e.g. "iCloud Drive") — as opposed to
    /// `lastBackupDate`, which is when the app last built its own zip on
    /// this phone. These are deliberately separate facts: building a backup
    /// doesn't mean anyone copied it anywhere else, and having exported a
    /// copy once doesn't mean today's backup is the one that got copied.
    /// Collapsing them into a single "backed up" flag would silently claim
    /// an off-device copy exists when only an on-phone zip does, which is
    /// exactly the confusion this feature exists to resolve — see the
    /// share-sheet blind spot documented on `LocalReceiptStore`.
    static var lastExportedCopyLocation: String? {
        get { defaults.string(forKey: AppConstants.DefaultsKeys.lastExportedCopyLocation) }
        set { defaults.set(newValue, forKey: AppConstants.DefaultsKeys.lastExportedCopyLocation) }
    }

    /// When the copy described by `lastExportedCopyLocation` was made. Kept
    /// as its own timestamp rather than reusing `lastBackupDate` — the copy
    /// can happen well after (or well before, if the user re-exports an
    /// older on-phone backup) the backup it was made from.
    static var lastExportedCopyDate: Date? {
        get { defaults.object(forKey: AppConstants.DefaultsKeys.lastExportedCopyDate) as? Date }
        set { defaults.set(newValue, forKey: AppConstants.DefaultsKeys.lastExportedCopyDate) }
    }

    /// The filename of the copy described by `lastExportedCopyLocation` —
    /// "iCloud Drive" alone doesn't help someone find one zip among several
    /// they may have exported there over time.
    static var lastExportedCopyFilename: String? {
        get { defaults.string(forKey: AppConstants.DefaultsKeys.lastExportedCopyFilename) }
        set { defaults.set(newValue, forKey: AppConstants.DefaultsKeys.lastExportedCopyFilename) }
    }

    static var reminderFrequency: BackupReminderFrequency {
        get {
            // Defaults to Weekly, not Off — `AutoBackupService` relies on
            // this being on so backups actually happen without anyone
            // having to find and flip the setting first (see the 2025
            // restore incident this was built to prevent). Still
            // one-line-overridable from Settings for anyone who wants Off.
            guard let raw = defaults.string(forKey: AppConstants.DefaultsKeys.backupReminderFrequency),
                  let value = BackupReminderFrequency(rawValue: raw) else { return .weekly }
            return value
        }
        set { defaults.set(newValue.rawValue, forKey: AppConstants.DefaultsKeys.backupReminderFrequency) }
    }


    /// True if a *reminder alert* is due: frequency isn't Off, at least one
    /// backup has ever been made (no nagging a user who's never backed up
    /// once — that's a decision to surface once, on the Archive & Backup
    /// screen itself, not a repeated interruption), and enough days have
    /// passed.
    static func isReminderDue() -> Bool {
        guard let days = reminderFrequency.intervalDays, let lastBackupDate else { return false }
        return Date().timeIntervalSince(lastBackupDate) >= Double(days) * 86400
    }

    /// True if an *automatic, silent* backup should run (see
    /// `AutoBackupService`). Deliberately looser than `isReminderDue()` in
    /// exactly one case: a user who has never backed up.
    ///
    /// The "never nag someone who's never backed up" rule above is right for
    /// an alert, but applying it to the silent backup created a trap — with
    /// no `lastBackupDate`, no auto-backup ran, which meant `lastBackupDate`
    /// stayed nil forever. Auto-backup could never bootstrap itself, so
    /// anyone who didn't manually find "Backup Now" had *zero* backups
    /// indefinitely, while receipts are (by default) excluded from iCloud —
    /// i.e. a lost phone lost everything. Nothing is nagged here because
    /// there's no UI at all, so the reasoning simply doesn't transfer.
    ///
    /// Still gated on actually having receipts, preserving the original
    /// intent of not spending a backup slot on an empty app.
    static func isAutoBackupDue() -> Bool {
        guard reminderFrequency.intervalDays != nil else { return false }
        guard lastBackupDate != nil else { return !SubmissionStore.loadHistory().isEmpty }
        return isReminderDue()
    }
}

enum ArchiveBackupError: LocalizedError {
    case noReceipts

    var errorDescription: String? {
        "No receipts found for that period."
    }
}

/// Builds Archive (period-scoped) and Backup (everything) zip exports.
/// "Period" is defined by each receipt's work date, falling back to its scan
/// date when the work date is missing/unparseable — mirroring the Receipts
/// screen's own grouping logic, so an archive matches what you'd see there.
enum ArchiveBackupService {
    static func periodDate(for entry: HistoryEntry) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = AppConstants.sheetDateFormat
        if !entry.workDate.isEmpty, let parsed = formatter.date(from: entry.workDate) {
            return parsed
        }
        return entry.timestamp
    }

    static func availableYears() -> [Int] {
        let years = SubmissionStore.loadHistory().map { Calendar.current.component(.year, from: periodDate(for: $0)) }
        return Array(Set(years)).sorted(by: >)
    }

    static func availableMonths(inYear year: Int) -> [Int] {
        let months = entries(inYear: year).map { Calendar.current.component(.month, from: periodDate(for: $0)) }
        return Array(Set(months)).sorted()
    }

    static func entries(inYear year: Int) -> [HistoryEntry] {
        SubmissionStore.loadHistory().filter { Calendar.current.component(.year, from: periodDate(for: $0)) == year }
    }

    static func entries(inYear year: Int, month: Int) -> [HistoryEntry] {
        SubmissionStore.loadHistory().filter {
            let date = periodDate(for: $0)
            let calendar = Calendar.current
            return calendar.component(.year, from: date) == year && calendar.component(.month, from: date) == month
        }
    }

    static func entries(from start: Date, to end: Date) -> [HistoryEntry] {
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: start)
        let endOfDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end)) ?? end
        return SubmissionStore.loadHistory().filter {
            let date = periodDate(for: $0)
            return date >= startOfDay && date < endOfDay
        }
    }

    /// Builds a period archive: per-category folders (hard-linked photos +
    /// extras, never copies — zero extra disk space) plus a CSV filtered
    /// from the real on-disk logs so Comments survive. `includeEverything`
    /// (used by `buildFullBackup`) also writes manifest.json + history.json
    /// at the zip root — never Keychain/API keys, which must never leave
    /// the device in a file that could be AirDropped or emailed.
    static func buildArchive(label: String, entries: [HistoryEntry], includeEverything: Bool = false) throws -> URL {
        guard !entries.isEmpty else { throw ArchiveBackupError.noReceipts }

        // The label-named folder goes *inside* a throwaway UUID parent:
        // `.forUploading` zips include the zipped folder itself as the zip's
        // top-level entry, so this is the name users see when they unzip the
        // backup in the Files app (and the folder Restore expects to find).
        let tempParent = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReceiptDropArchive_\(UUID().uuidString)", isDirectory: true)
        let tempRoot = tempParent.appendingPathComponent(label, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempParent) }

        let byCategory = Dictionary(grouping: entries, by: { $0.category })
        for (category, categoryEntries) in byCategory {
            let categoryFolder = tempRoot.appendingPathComponent(category, isDirectory: true)
            try FileManager.default.createDirectory(at: categoryFolder, withIntermediateDirectories: true)

            for entry in categoryEntries {
                for filename in [entry.receiptLink] + entry.extraFiles {
                    guard !filename.isEmpty, !SubmissionPipeline.isPlaceholderLabel(filename),
                          let source = LocalReceiptStore.existingFileURL(category: category, filename: filename) else { continue }
                    let dest = categoryFolder.appendingPathComponent(filename)
                    guard !FileManager.default.fileExists(atPath: dest.path) else { continue }
                    // Hard link (zero extra bytes on APFS); fall back to a
                    // copy if linking fails for any reason.
                    if (try? FileManager.default.linkItem(at: source, to: dest)) == nil {
                        try? FileManager.default.copyItem(at: source, to: dest)
                    }
                }
            }

            let csvContent = LocalReceiptStore.filteredCSV(category: category, entries: categoryEntries)
            try csvContent.write(to: categoryFolder.appendingPathComponent("\(category)_log.csv"), atomically: true, encoding: .utf8)
        }

        if includeEverything {
            let manifest: [String: Any] = [
                "categories": CategoryStore.shared.categories,
                "categoryDescriptions": CategoryStore.shared.descriptions,
                "extractionProvider": ExtractionSettings.provider.rawValue,
                "extractionMode": ExtractionSettings.mode.rawValue,
                "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
                "backupDate": ISO8601DateFormatter().string(from: Date()),
            ]
            if let manifestData = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) {
                try manifestData.write(to: tempRoot.appendingPathComponent("manifest.json"))
            }
            let historyEncoder = JSONEncoder()
            historyEncoder.dateEncodingStrategy = .iso8601
            historyEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let historyData = try? historyEncoder.encode(SubmissionStore.loadHistory()) {
                try historyData.write(to: tempRoot.appendingPathComponent("history.json"))
            }
        }

        return try LocalReceiptStore.zipFolder(at: tempRoot, name: label)
    }

    /// Everything: all receipts, drained first so nothing the share
    /// extension wrote since the app was last opened gets missed. Moves the
    /// finished zip into the on-device backup library (Documents/Backups)
    /// rather than leaving it in tmp — that's what lets Restore list past
    /// backups by date instead of requiring the document picker every time.
    /// Prunes to the 3 most recent afterward, since each retained backup
    /// costs roughly the full size of your photos.
    @discardableResult
    static func buildFullBackup() throws -> URL {
        LocalReceiptStore.drainSpoolIntoDocuments()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let label = "Receipts4Tax_Backup_\(formatter.string(from: Date()))"
        let tempZipURL = try buildArchive(label: label, entries: SubmissionStore.loadHistory(), includeEverything: true)

        guard let backupsFolder = LocalReceiptStore.backupsFolderURL() else {
            return tempZipURL
        }
        let finalURL = backupsFolder.appendingPathComponent(tempZipURL.lastPathComponent)
        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.moveItem(at: tempZipURL, to: finalURL)
        LocalReceiptStore.pruneBackups(keeping: 3)
        return finalURL
    }
}

enum RestoreError: LocalizedError {
    case notAFullBackup
    /// A category or file name in the backup would point outside the
    /// receipts folders — the zip was altered, not made by this app.
    case unsafeBackup
    /// The new category typed for "import into one category".
    case invalidCategoryName(String)

    var errorDescription: String? {
        switch self {
        case .invalidCategoryName(let problem):
            return problem
        case .notAFullBackup:
            return "This is an Archive export, not a full backup — Restore needs a zip made with \"Backup Now\"."
        case .unsafeBackup:
            return "This backup has been altered and can't be restored. Nothing on this iPhone was changed."
        }
    }
}

struct RestoreSummary {
    var receiptsRestored = 0
    var receiptsSkipped = 0
    /// Suspected duplicates found across every category this restore
    /// touched (whichever categories the restored receipts actually landed
    /// in — the original ones, or the single target category) — not just
    /// among the newly-restored entries, since a duplicate could be one
    /// already on this phone matching one just restored. Never
    /// auto-resolved — see `DuplicateReviewView`. Groups, not raw pairs —
    /// see `DuplicateDetectionService.findGroups`.
    var duplicateGroups: [DuplicateDetectionService.Group] = []
    /// Photos reattached to receipts that were already in the list — the
    /// device-restore case, where iCloud brought back the ledger (App Group
    /// history isn't excluded from backup) but not the (deliberately
    /// excluded) image files. Distinct from `receiptsRestored`, which only
    /// counts entries new to history.
    var photosReattached = 0
    /// Category names newly created by this restore — from the backup's
    /// manifest, or backfilled from the restored entries themselves when the
    /// manifest didn't list one. Worth surfacing on its own: a category can
    /// appear here with zero of its receipts actually landing in
    /// `receiptsRestored` (every entry that would have used it turned out to
    /// already be present), which would otherwise look like nothing happened
    /// even though a new, empty category now sits in the list with no
    /// explanation for why.
    var categoriesAdded: [String] = []
}

/// Restores a full backup zip (from `ArchiveBackupService.buildFullBackup`).
/// Strictly additive: never overwrites or deletes anything already on this
/// phone — only adds what's missing, matched by `HistoryEntry.id`. Safe to
/// run on the same zip twice (second run reports everything as skipped) and
/// safe to run into a phone that already has receipts (a merge, not a wipe).
enum RestoreService {
    /// Cheap pre-check ("does this zip even have the files Restore needs?")
    /// so a picked file can be rejected the instant it's chosen, with the
    /// exact same message `restore(zipURL:)` would eventually throw — rather
    /// than only discovering the problem after the user has also chosen a
    /// target category and tapped Restore. Reads only the zip's central
    /// directory (via `MinimalZipReader.listEntryNames`), never extracts or
    /// decompresses anything.
    static func isFullBackup(zipURL: URL) -> Bool {
        guard let names = try? MinimalZipReader.listEntryNames(zipURL: zipURL) else { return false }
        // `.forUploading` zips wrap everything in one label-named folder, so
        // these files sit one path segment down rather than at the zip
        // root — matched the same way `restore(zipURL:)` itself accepts
        // either layout.
        let hasHistory = names.contains { $0 == "history.json" || $0.hasSuffix("/history.json") }
        let hasManifest = names.contains { $0 == "manifest.json" || $0.hasSuffix("/manifest.json") }
        return hasHistory && hasManifest
    }

    /// A backup unzipped and checked, waiting to be applied. Owns its
    /// temporary folder: `apply` removes it, and so does `discard`.
    struct PreparedRestore {
        let tempRoot: URL
        let historyURL: URL
        let manifestURL: URL
        let contentRoot: URL
        func discard() { try? FileManager.default.removeItem(at: tempRoot) }
    }

    /// `targetCategory`, if given, redirects every restored receipt into
    /// that one category regardless of what category it was under on the
    /// source phone — useful for importing another iPhone's backup as a
    /// visibly separate batch (e.g. two phones both having a "DTG" category
    /// that mean different things) rather than silently merging into
    /// same-named categories here. `nil` keeps today's behavior: each
    /// receipt stays under its original category name, creating any that
    /// don't already exist on this phone.
    /// One call, both halves — for callers already off the main thread, and
    /// for tests. The app's Restore button runs `prepare` in the background
    /// and `apply` on the main thread (`SettingsView.restore(from:)`).
    static func restore(zipURL: URL, targetCategory: String? = nil) throws -> RestoreSummary {
        let prepared = try prepare(zipURL: zipURL, targetCategory: targetCategory)
        return try apply(prepared, targetCategory: targetCategory)
    }

    /// The slow half — unzip and check — touches nothing the app shows, so
    /// it can run off the main thread; a big backup no longer freezes the
    /// screen. Throws before anything on the phone has changed.
    static func prepare(zipURL: URL, targetCategory: String? = nil) throws -> PreparedRestore {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReceiptDropRestore_\(UUID().uuidString)", isDirectory: true)
        do {
            try MinimalZipReader.extract(zipURL: zipURL, to: tempRoot)

            // `.forUploading`-created zips contain the zipped folder itself as
            // their top-level entry, so the backup's files usually sit one
            // directory down from the extraction root. Accept either layout:
            // top-level, or nested in a single subfolder.
            var contentRoot = tempRoot
            if !FileManager.default.fileExists(atPath: contentRoot.appendingPathComponent("history.json").path) {
                let children = (try? FileManager.default.contentsOfDirectory(
                    at: contentRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
                let subdirs = children.filter {
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                }
                if subdirs.count == 1 { contentRoot = subdirs[0] }
            }

            let historyURL = contentRoot.appendingPathComponent("history.json")
            let manifestURL = contentRoot.appendingPathComponent("manifest.json")
            guard FileManager.default.fileExists(atPath: historyURL.path),
                  FileManager.default.fileExists(atPath: manifestURL.path) else {
                throw RestoreError.notAFullBackup
            }

            // The receipt list's category and file names become folder and file
            // paths below. A backup from someone else could be hand-edited so a
            // name like "../../Library" writes outside the receipts folders, or
            // copies the app's own files into Files. Checked before anything is
            // changed, so a rejected backup leaves the phone untouched.
            try validateNames(historyURL: historyURL, manifestURL: manifestURL)
            return PreparedRestore(tempRoot: tempRoot, historyURL: historyURL,
                                   manifestURL: manifestURL, contentRoot: contentRoot)
        } catch {
            try? FileManager.default.removeItem(at: tempRoot)
            throw error
        }
    }

    /// The quick half: merges records and categories (which the screen
    /// observes) and copies files. Run on the main thread.
    static func apply(_ prepared: PreparedRestore, targetCategory: String? = nil) throws -> RestoreSummary {
        defer { prepared.discard() }
        // A new category typed for "import into one category" must be a
        // safe name; picking an existing one is always allowed, whatever an
        // older version let it be called. Checked before anything changes.
        if let targetCategory,
           !CategoryStore.shared.categories.contains(where: { $0.caseInsensitiveCompare(targetCategory) == .orderedSame }),
           let problem = CategoryStore.nameProblem(targetCategory) {
            throw RestoreError.invalidCategoryName(problem)
        }
        let historyURL = prepared.historyURL
        let manifestURL = prepared.manifestURL
        let contentRoot = prepared.contentRoot

        // Importing into one target category shouldn't also silently create
        // every category name the source phone happened to have — only the
        // one category actually being used should show up here.
        var categoriesAdded: [String] = []
        if targetCategory == nil {
            categoriesAdded += restoreManifest(at: manifestURL, isFreshInstall: SubmissionStore.loadHistory().isEmpty)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var backupEntries = try decoder.decode([HistoryEntry].self, from: Data(contentsOf: historyURL))

        // The file/CSV each entry needs to pull from inside the extracted
        // zip lives under its *original* category folder — remembered here
        // before any remap below, since `entry.category` itself is about to
        // become the (possibly different) destination category.
        let sourceCategories = Dictionary(uniqueKeysWithValues: backupEntries.map { ($0.id, $0.category) })

        if let targetCategory {
            CategoryStore.shared.add(targetCategory)
            backupEntries = backupEntries.map { $0.withCategory(targetCategory) }
        }

        // Backfill the category list from the entries themselves, not just
        // the manifest. `restoreManifest` covers the normal case, but it's
        // skipped entirely for a targeted import, and a hand-edited or
        // older-format zip can carry entries whose category never appears in
        // `manifest["categories"]` at all. Either way the receipts would
        // land in history with no matching filter pill — visible under "All"
        // and nowhere else. `add` is a no-op for anything already present
        // (case-insensitively), so this only ever fills real gaps.
        for category in Set(backupEntries.map(\.category)) where !category.isEmpty {
            if CategoryStore.shared.add(category) { categoriesAdded.append(category) }
        }

        let existingEntries = SubmissionStore.loadHistory()
        let existingByID = Dictionary(uniqueKeysWithValues: existingEntries.map { ($0.id, $0) })
        let existingIDs = Set(existingByID.keys)
        let newEntries = backupEntries.filter { !existingIDs.contains($0.id) }

        // Copy files for EVERY entry in the backup, not just new ones — an
        // entry can already be in history (its metadata rode along in an
        // iCloud device backup, since only the receipt image folders are
        // excluded from that, not the App Group history list) while its
        // photo is still missing (the excluded folder came back empty).
        // `importFile` no-ops when the destination already exists, so this
        // is safe: receipts that still have their photo are untouched, and
        // this only ever fills in what's actually missing.
        //
        // For an entry that already exists on this phone, which filenames
        // count as "still missing, please restore" comes from the LIVE
        // entry, not the backup's own copy of it. A backup taken before the
        // user deliberately deleted a photo (EditReceiptView's Delete
        // Photo, or removing an extra attachment) still has the real
        // filename in its snapshot — `mergeHistory` never overwrites an
        // existing entry, so the deletion stays correct in the visible
        // list, but without this the file itself would get silently copied
        // back onto disk as an orphan nothing points to, and
        // `photosReattached` would claim a recovery that didn't actually
        // happen from the user's point of view.
        var photosReattached = 0
        for entry in backupEntries {
            let sourceCategory = sourceCategories[entry.id] ?? entry.category
            let liveEntry = existingByID[entry.id]
            let isReattach = liveEntry != nil
            let expectedFilenames = liveEntry.map { [$0.receiptLink] + $0.extraFiles } ?? ([entry.receiptLink] + entry.extraFiles)
            // Destination category comes from the LIVE entry too, not the
            // backup's snapshot — same reasoning as `expectedFilenames`
            // above. A receipt renamed/merged into a different category
            // *after* the backup was taken still says the OLD category in
            // that snapshot; using it here would silently copy the file
            // into a folder the entry no longer lives in, creating an
            // orphaned duplicate with the same filename — which then
            // collides the next time something tries to move a real file
            // into that category (`moveFile`'s destination check fails on
            // "an item with the same name already exists").
            let destinationCategory = liveEntry?.category ?? entry.category
            for filename in expectedFilenames {
                guard !filename.isEmpty, !SubmissionPipeline.isPlaceholderLabel(filename) else { continue }
                let sourceURL = contentRoot.appendingPathComponent(sourceCategory).appendingPathComponent(filename)
                guard FileManager.default.fileExists(atPath: sourceURL.path) else { continue }
                let copied = (try? LocalReceiptStore.importFile(from: sourceURL, category: destinationCategory, filename: filename)) ?? false
                if copied && isReattach { photosReattached += 1 }
            }
        }

        for sourceCategory in Set(sourceCategories.values) {
            let backupCSVURL = contentRoot.appendingPathComponent(sourceCategory).appendingPathComponent("\(sourceCategory)_log.csv")
            guard let backupCSVText = try? String(contentsOf: backupCSVURL, encoding: .utf8) else { continue }
            try? LocalReceiptStore.mergeCSVRows(category: targetCategory ?? sourceCategory, csvText: backupCSVText)
        }

        let restoredCount = SubmissionStore.mergeHistory(backupEntries)

        // Scan every category this restore actually touched — not just the
        // newly-restored entries — since a duplicate could be an entry
        // already on this phone matching one just restored.
        let touchedCategories = Set(backupEntries.map(\.category))
        let duplicateGroups = touchedCategories.flatMap { category in
            DuplicateDetectionService.findGroups(in: SubmissionStore.loadHistory().filter { $0.category == category })
        }

        return RestoreSummary(
            receiptsRestored: restoredCount, receiptsSkipped: backupEntries.count - restoredCount,
            duplicateGroups: duplicateGroups, photosReattached: photosReattached,
            categoriesAdded: categoriesAdded)
    }

    /// True when `name`, appended to a receipts folder, stays inside it: not
    /// absolute, no ".." step, no NUL. A "/" inside is allowed — users can
    /// name a category "Food/Meals", which has always meant a subfolder, and
    /// a real backup of that must still restore. Empty passes — callers
    /// skip empty names already.
    static func isSafePathComponent(_ name: String) -> Bool {
        !name.hasPrefix("/") && !name.contains("\0")
            && !name.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    /// Throws `.unsafeBackup` if any category or file name in the backup's
    /// history or manifest could reach outside the receipts folders.
    static func validateNames(historyURL: URL, manifestURL: URL) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entries = try decoder.decode([HistoryEntry].self, from: Data(contentsOf: historyURL))
        var names = entries.flatMap { [$0.category, $0.receiptLink] + $0.extraFiles }
        if let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            names += manifest["categories"] as? [String] ?? []
            names += (manifest["categoryDescriptions"] as? [String: String])?.keys.map { $0 } ?? []
        }
        guard names.allSatisfy(isSafePathComponent) else { throw RestoreError.unsafeBackup }
    }

    /// Categories/descriptions merge in regardless (additive, never clobbers
    /// an existing description). Extraction provider/mode are only applied
    /// on a fresh install — restoring into an already-configured phone
    /// should never silently change live settings. Returns the category
    /// names actually newly created (not already present, case-insensitively)
    /// so the caller can tell the user a category appeared, rather than it
    /// showing up in the list with no explanation — this matters especially
    /// when that category ends up with zero receipts actually restored into
    /// it (e.g. every entry that would have used it was already present).
    private static func restoreManifest(at url: URL, isFreshInstall: Bool) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }

        var added: [String] = []
        if let categories = manifest["categories"] as? [String] {
            for category in categories where CategoryStore.shared.add(category) {
                added.append(category)
            }
        }
        if let descriptions = manifest["categoryDescriptions"] as? [String: String] {
            for (category, description) in descriptions
            where CategoryStore.shared.description(for: category).isEmpty {
                CategoryStore.shared.setDescription(description, for: category)
            }
        }
        guard isFreshInstall else { return added }
        if let providerRaw = manifest["extractionProvider"] as? String,
           let provider = ExtractionProvider(rawValue: providerRaw), provider.isAvailable {
            ExtractionSettings.provider = provider
        }
        if let modeRaw = manifest["extractionMode"] as? String,
           let mode = ExtractionMode(rawValue: modeRaw) {
            ExtractionSettings.mode = mode
        }
        return added
    }
}

/// Human-in-the-loop status of a saved receipt, surfaced in the Receipts list.
enum VerificationStatus: String, Codable {
    case none         // no review needed, never flagged
    case needsReview  // low confidence, heuristic trigger, or the user's own
                      // "come back to this" flag — unreviewed either way
    case verified     // a human has saved this entry via Edit
}

/// The `reviewReason` written when the *user* asks for a receipt to be set
/// aside, rather than a guardrail flagging it.
///
/// Phrased in the first person, unlike every automatic reason ("Date is over
/// a year old…", "Amount doesn't appear on the receipt"), because the
/// Receipts list shows the reason verbatim under the row and the two kinds
/// need to be told apart at a glance: one is the app reporting a doubt, the
/// other is the user's own note to self. A distinct `VerificationStatus`
/// case was the alternative and was rejected — every consumer of
/// `.needsReview` (the banner count, the filter chip, the Confirm swipe,
/// `SubmissionPipeline.updateEntry`'s clear-on-save) wants to treat the two
/// identically, so a second case would mean auditing all of them to say
/// "or this one too".
let userFlaggedReviewReason = "You set this aside to review later"

/// A successful submission, appended to the App Group history (newest first).
struct HistoryEntry: Codable, Identifiable {
    var id = UUID()
    let category: String
    let vendor: String
    let workDate: String
    let amount: String
    let receiptLink: String
    let timestamp: Date
    var verificationStatus: VerificationStatus = .none
    var reviewReason: String = ""
    /// The user's own free-text reminder on any receipt ("ask Sam if this
    /// was the client lunch"). Private: History-only like `reviewReason`,
    /// never written to the CSV, unlike Comments, which is the AI summary
    /// that goes to the accountant. Independent of the review flag. It can
    /// be written when setting a receipt aside, but confirming the receipt
    /// leaves the note alone.
    var note: String = ""
    /// ISO 4217 code of the currency this receipt was paid in ("INR").
    /// Empty for receipts saved before this field existed — those show in
    /// the user's Currency setting, exactly as they always did; see
    /// `displayCurrencyCode`. Also written to the CSV's Currency column, so
    /// the export says which amounts aren't dollars.
    var currencyCode: String = ""
    /// True when `currencyCode` is the app's best guess rather than
    /// something the receipt or the user said — a receipt with only a "$"
    /// (or no symbol) scanned abroad. The row shows "Currency guessed" until
    /// the user confirms it, and it isn't converted for totals until then,
    /// so a wrong guess can't quietly inflate one. See `TravelCurrency`.
    var currencyGuessed: Bool = false
    /// This receipt's amount in the user's home currency (`convertedCode`),
    /// for totals that would otherwise add rupees to dollars. Empty when
    /// the receipt is already in the home currency, or not converted yet.
    /// Worked out once, at the rate on the receipt's date
    /// (`CurrencyConversionService`), so totals don't drift as rates move.
    var convertedAmount: String = ""
    /// The currency `convertedAmount` is in. A conversion made for an old
    /// home currency (the user changed the setting) is stale and redone.
    var convertedCode: String = ""
    /// True when the user typed `convertedAmount` in themselves — what the
    /// card actually charged, fees and all — rather than the estimate.
    /// Never overwritten by a fresh estimate.
    var convertedIsActual: Bool = false
    /// The rate `convertedAmount` was worked out at: how many `convertedCode`
    /// one unit of `currencyCode` bought ("0.01079" for INR → USD). For a
    /// charge the user typed in, the rate that charge implies.
    var exchangeRate: String = ""
    /// The date of the published rate used (yyyy-MM-dd). Usually the
    /// receipt's date; the Friday before for a weekend receipt (the ECB
    /// publishes on working days); today when the receipt's date had no
    /// rate. Empty for a typed-in charge — no published rate was used.
    var rateDate: String = ""
    /// Extra photos/PDFs attached after the fact (e.g. a second page or a
    /// warranty slip), beyond the primary `receiptLink`. Purely supplemental —
    /// never sent to Claude, never written to the CSV. Filenames live in the
    /// same category folder as the primary file.
    var extraFiles: [String] = []
    /// A `VendorType` raw value, classified once at save time (or later via
    /// the backfill action) and never re-derived at search time. Empty
    /// string means unclassified — manual entries, entries from before this
    /// field existed, or anything the model couldn't confidently place.
    var vendorType: String = ""
    /// SHA-256 (lowercase hex) of the file's stored bytes — see
    /// `ReceiptFileHash` for exactly what's hashed and why. Empty means
    /// "not yet hashed": manual entries with no underlying file
    /// (`SubmissionPipeline.manualEntryLabel`/`scannedTextLabel`), or any
    /// receipt saved before this field existed and not yet swept up by
    /// `ReceiptHashBackfillService`. Deliberately NOT added to
    /// `AppConstants.sheetHeader` — the CSV is the tax export, and a content
    /// hash isn't tax data any more than `verificationStatus`/`reviewReason`
    /// are (both of which stay History-only for the same reason); it only
    /// needs to exist where `DuplicateDetectionService` and
    /// `SubmissionPipeline`'s submit-time check can see it.
    var fileHash: String = ""

    /// What's printed on the receipt, for spotting the same paper saved
    /// twice with different readings — see `ReceiptFingerprint`. Read in
    /// the background from the photo; `printFingerprintSource` is the
    /// filename it was read from, so a replaced photo is read again.
    var printFingerprint: [String] = []
    var printFingerprintSource: String = ""
    var hasCurrentFingerprint: Bool { !printFingerprintSource.isEmpty && printFingerprintSource == receiptLink }

    /// False when no amount was ever entered — distinct from an entered
    /// "0", which is a real value (a free or fully refunded purchase). An
    /// empty amount is deliberately never stored as 0: that would read as
    /// a finished record and vanish from the accountant's export as $0.
    /// Such a receipt can be saved (never block the save) but not confirmed
    /// — see `SubmissionPipeline.confirmReviewed`.
    var hasAmount: Bool { !amount.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The amount as a number, however it was stored — real history holds
    /// both "50.00" and "$50.00". Every total, chart and amount search reads
    /// this rather than `Double(amount)`, which silently dropped the second.
    var amountValue: Double? { DuplicateDetectionService.amountValue(amount) }

    /// The currency to show this receipt's amount in: its own, or — for a
    /// receipt from before currencies were recorded — the user's setting.
    func displayCurrencyCode(fallback: AppCurrency = .current) -> String {
        currencyCode.isEmpty ? fallback.resolvedCode : currencyCode
    }

    /// This receipt's amount in `home`, for a total in that currency: the
    /// amount itself when it's already in `home`, the conversion when one
    /// was made to `home`, otherwise nil — not convertible yet, and kept
    /// out of the total rather than added at face value.
    func amount(in home: String, fallback: AppCurrency = .current) -> Double? {
        if displayCurrencyCode(fallback: fallback) == home { return amountValue }
        guard convertedCode == home else { return nil }
        return DuplicateDetectionService.amountValue(convertedAmount)
    }

    /// True for a receipt in a foreign currency that has an amount, a
    /// settled currency, and no conversion to `home` yet.
    func needsConversion(to home: String) -> Bool {
        !currencyCode.isEmpty && currencyCode != home && !currencyGuessed
            && amountValue != nil
            // Converted before the rate was kept: redone once to record it.
            && (convertedCode != home || (!convertedIsActual && exchangeRate.isEmpty))
    }

    /// The four conversion columns of its CSV row, in header order.
    var conversionColumns: [String] { [convertedAmount, convertedCode, exchangeRate, rateDate] }

    /// Drops the conversion — for a change it depended on (currency).
    mutating func clearConversion() {
        convertedAmount = ""
        convertedCode = ""
        convertedIsActual = false
        exchangeRate = ""
        rateDate = ""
    }

    /// A rate as text: up to 6 significant digits, never in exponent form
    /// ("0.01079", "83.2", "0.0000617").
    static func rateString(_ rate: Double) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.usesSignificantDigits = true
        formatter.maximumSignificantDigits = 6
        formatter.usesGroupingSeparator = false
        return formatter.string(from: NSNumber(value: rate)) ?? String(rate)
    }

    /// The same receipt filed under another category, every other field kept.
    func withCategory(_ newCategory: String) -> HistoryEntry {
        var copy = HistoryEntry(id: id, category: newCategory, vendor: vendor, workDate: workDate,
                                amount: amount, receiptLink: receiptLink, timestamp: timestamp)
        copy.verificationStatus = verificationStatus
        copy.reviewReason = reviewReason
        copy.note = note
        copy.currencyCode = currencyCode
        copy.currencyGuessed = currencyGuessed
        copy.convertedAmount = convertedAmount
        copy.convertedCode = convertedCode
        copy.convertedIsActual = convertedIsActual
        copy.exchangeRate = exchangeRate
        copy.rateDate = rateDate
        copy.extraFiles = extraFiles
        copy.vendorType = vendorType
        copy.fileHash = fileHash
        copy.printFingerprint = printFingerprint
        copy.printFingerprintSource = printFingerprintSource
        return copy
    }

    init(id: UUID = UUID(), category: String, vendor: String, workDate: String, amount: String,
         receiptLink: String, timestamp: Date,
         verificationStatus: VerificationStatus = .none, reviewReason: String = "",
         extraFiles: [String] = [], vendorType: String = "", fileHash: String = "",
         note: String = "", currencyCode: String = "", currencyGuessed: Bool = false) {
        self.id = id
        self.category = category
        self.vendor = vendor
        self.workDate = workDate
        self.amount = amount
        self.receiptLink = receiptLink
        self.timestamp = timestamp
        self.verificationStatus = verificationStatus
        self.reviewReason = reviewReason
        self.extraFiles = extraFiles
        self.vendorType = vendorType
        self.fileHash = fileHash
        self.note = note
        self.currencyCode = currencyCode
        self.currencyGuessed = currencyGuessed
    }

    // Custom Decodable so history persisted before these fields existed
    // (App Group UserDefaults) still decodes, defaulting to `.none`/empty.
    private enum CodingKeys: String, CodingKey {
        case id, category, vendor, workDate, amount, receiptLink, timestamp
        case verificationStatus, reviewReason, extraFiles, vendorType, fileHash, note, currencyCode
        case currencyGuessed, convertedAmount, convertedCode, convertedIsActual, exchangeRate, rateDate
        case printFingerprint, printFingerprintSource
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        category = try container.decode(String.self, forKey: .category)
        vendor = try container.decode(String.self, forKey: .vendor)
        workDate = try container.decode(String.self, forKey: .workDate)
        amount = try container.decode(String.self, forKey: .amount)
        receiptLink = try container.decode(String.self, forKey: .receiptLink)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        verificationStatus = try container.decodeIfPresent(VerificationStatus.self, forKey: .verificationStatus) ?? .none
        reviewReason = try container.decodeIfPresent(String.self, forKey: .reviewReason) ?? ""
        extraFiles = try container.decodeIfPresent([String].self, forKey: .extraFiles) ?? []
        vendorType = try container.decodeIfPresent(String.self, forKey: .vendorType) ?? ""
        fileHash = try container.decodeIfPresent(String.self, forKey: .fileHash) ?? ""
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
        currencyCode = try container.decodeIfPresent(String.self, forKey: .currencyCode) ?? ""
        currencyGuessed = try container.decodeIfPresent(Bool.self, forKey: .currencyGuessed) ?? false
        convertedAmount = try container.decodeIfPresent(String.self, forKey: .convertedAmount) ?? ""
        convertedCode = try container.decodeIfPresent(String.self, forKey: .convertedCode) ?? ""
        convertedIsActual = try container.decodeIfPresent(Bool.self, forKey: .convertedIsActual) ?? false
        exchangeRate = try container.decodeIfPresent(String.self, forKey: .exchangeRate) ?? ""
        rateDate = try container.decodeIfPresent(String.self, forKey: .rateDate) ?? ""
        printFingerprint = try container.decodeIfPresent([String].self, forKey: .printFingerprint) ?? []
        printFingerprintSource = try container.decodeIfPresent(String.self, forKey: .printFingerprintSource) ?? ""
    }
}

/// A submission whose bytes are parked in the App Group container
/// (<container>/PendingReceipts) for the main app to run through
/// `SubmissionPipeline` later — either because it already failed once
/// (`isPending == false`, `error` explains why, shown in the Retry Queue's
/// "Why it failed" section) or because it hasn't been attempted yet
/// (`isPending == true` — e.g. a multi-photo share extension batch, which
/// can't safely run the AI round-trip inside the extension's short process
/// lifetime; see `SubmissionStore.enqueuePending` and
/// `PendingSubmissionProcessor`). Keeping these distinct means an unstarted
/// batch item never gets mislabeled as a failure in the UI.
struct QueueEntry: Codable, Identifiable {
    var id = UUID()
    let category: String
    let filename: String   // file under <container>/PendingReceipts
    let kind: ReceiptKind
    let error: String
    let timestamp: Date
    var isPending: Bool = false
    /// Pending, but deliberately deferred: parked by the share extension's
    /// "Save for Later" so it is read overnight rather than the next time the
    /// app opens. Only meaningful alongside `isPending` — a genuine failure
    /// is never held.
    ///
    /// A held entry is still processed on foreground once
    /// `heldGracePeriod` has passed, because iOS decides whether background
    /// work runs at all: the user may never charge overnight, may force-quit
    /// the app (which stops background tasks entirely), or the system may
    /// simply not grant time for days. Without the grace period, "later"
    /// could mean never.
    var isHeld: Bool = false

    /// How long a held entry waits for a background run before the app gives
    /// up and reads it on the next foreground instead.
    static let heldGracePeriod: TimeInterval = 24 * 60 * 60

    /// True when a held entry has waited long enough that it should be
    /// processed on foreground regardless of the overnight schedule.
    var heldLongEnoughToForce: Bool {
        isHeld && Date().timeIntervalSince(timestamp) >= Self.heldGracePeriod
    }

    init(id: UUID = UUID(), category: String, filename: String, kind: ReceiptKind,
         error: String, timestamp: Date, isPending: Bool = false, isHeld: Bool = false) {
        self.id = id
        self.category = category
        self.filename = filename
        self.kind = kind
        self.error = error
        self.timestamp = timestamp
        self.isPending = isPending
        self.isHeld = isHeld
    }

    // Custom Decodable so queue entries persisted before `isPending` existed
    // (App Group UserDefaults) still decode, defaulting to `false` — i.e.
    // "genuine failure", which is what every existing entry actually is.
    private enum CodingKeys: String, CodingKey {
        case id, category, filename, kind, error, timestamp, isPending, isHeld
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        category = try container.decode(String.self, forKey: .category)
        filename = try container.decode(String.self, forKey: .filename)
        kind = try container.decode(ReceiptKind.self, forKey: .kind)
        error = try container.decode(String.self, forKey: .error)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        isPending = try container.decodeIfPresent(Bool.self, forKey: .isPending) ?? false
        // Same reasoning as `isPending` above: entries persisted before this
        // field existed were never held, and defaulting to false keeps them
        // processing on foreground exactly as they did before.
        isHeld = try container.decodeIfPresent(Bool.self, forKey: .isHeld) ?? false
    }
}

/// One-time (re-runnable) maintenance action: classifies every history entry
/// still missing a `vendorType` — manual entries (never touched by any AI),
/// receipts saved before this field existed, or entries whose vendor was
/// renamed since (which resets the type, see `SubmissionPipeline.updateEntry`).
/// Safe to run anytime; only entries still empty get touched, and unique
/// vendor names are classified once each even if they appear on many receipts.
enum VendorTypeBackfillService {
    @discardableResult
    static func classifyUnclassified() async throws -> Int {
        let history = SubmissionStore.loadHistory()
        let unclassifiedVendors = Array(Set(
            history.filter { $0.vendorType.isEmpty && !$0.vendor.isEmpty }.map(\.vendor)))
        guard !unclassifiedVendors.isEmpty else { return 0 }

        let classifications = try await VendorTypeClassificationService.classify(vendorNames: unclassifiedVendors)
        guard !classifications.isEmpty else { return 0 }

        var updates: [HistoryEntry] = []
        for entry in history where entry.vendorType.isEmpty {
            guard let type = classifications[entry.vendor] else { continue }
            var updated = entry
            updated.vendorType = type
            updates.append(updated)
        }
        return SubmissionStore.updateHistoryEntries(updates)
    }
}

/// Extracts the summary totals from a receipt's OCR/layout text by scanning
/// for labeled keyword lines (Subtotal, Tax, Total, etc.). Deterministic and
/// more reliable than asking a language model to find "the grand total" on a
/// complex receipt where line-item prices are easily confused with totals.
enum BillTotalsParser {
    struct Totals {
        var subtotal: String = ""
        var tax: String = ""
        var serviceCharge: String = ""
        var total: String = ""
    }

    static func extractTotals(from text: String) -> Totals {
        var result = Totals()
        for line in text.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            let lower = t.lowercased()
            if result.subtotal.isEmpty,
               lower.hasPrefix("subtotal") || lower.hasPrefix("sub total") {
                result.subtotal = trailingAmount(t) ?? ""
            } else if result.tax.isEmpty,
                      lower.hasPrefix("tax") || lower.hasPrefix("sales tax") || lower.hasPrefix("state tax") {
                result.tax = trailingAmount(t) ?? ""
            } else if result.serviceCharge.isEmpty,
                      lower.hasPrefix("service") || lower.hasPrefix("gratuity") || lower.hasPrefix("grat") {
                result.serviceCharge = trailingAmount(t) ?? ""
            }
            // Keep overwriting so the LAST "Total" line wins — the grand total
            // is always the last occurrence on a restaurant check.
            if lower.hasPrefix("total") || lower.hasPrefix("grand total") ||
               lower.hasPrefix("total due") || lower.hasPrefix("amount due") ||
               lower.hasPrefix("balance due") {
                if let amt = trailingAmount(t) { result.total = amt }
            }
        }
        return result
    }

    /// Extracts the rightmost dollar amount from a line, e.g. "Total    142.51" → "142.51".
    private static func trailingAmount(_ line: String) -> String? {
        let pattern = #"(?:^|\s)\$?\s*(\d{1,6}(?:\.\d{1,2})?)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        let val = String(line[range])
        return val.isEmpty ? nil : val
    }
}
