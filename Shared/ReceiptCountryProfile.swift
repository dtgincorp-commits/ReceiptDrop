import Foundation

/// What's different about receipts from a particular country — the words
/// for "the amount you paid", the tax lines, how totals are printed —
/// written down once so every scan of such a receipt can use it.
///
/// The country comes from the receipt itself (a GSTIN, "CGST", ₹, a +91
/// number), not from where the phone is: an Indian receipt scanned back
/// home is still an Indian receipt.
///
/// These notes are curated, not learned on the phone: each rule here was
/// found on real receipts that were read wrong, and is pinned by a test
/// (`ReceiptCountryProfileTests`) so a later change can't quietly undo it.
/// A phone learning from its own handful of receipts would as easily learn
/// a mistake. New countries are added the same way: collect receipts read
/// wrong, write down why, add a profile and its tests.
///
/// India (found on the November 2026 trip, six receipts read wrong):
/// - The amount paid comes LAST and has its own words: "Payable Amt",
///   "Net Payable", "PAY:", "GRAND TOT", "Total Invoice Value". "Bill
///   Total" and "Sub Total" come BEFORE GST and service charge (Bombay
///   Club: Bill Total 4,433, paid 5,120); "Total Amount" beside "You have
///   Saved" is the MRP before a discount; "Cash", "Customer Paid" and
///   "Tendered" are the money handed over (Kalyan Silks: cash 12,000,
///   refund 59, paid 11,941; Patanjali: tendered 500, return 85, paid 415).
/// - Totals are often whole rupees after a "Round Off" line ("PAY: 3182",
///   "₹1145") — no decimals, which the general amount reader ignores
///   because on a US receipt a bare number is usually a bill or table number.
/// - Apple's OCR reads ₹ as "7" or "2" ("₹1145" → "71145") and splits
///   "5120.00" into "5120. 0"; it also often reads labels and numbers as two
///   separate columns, so the scan reads Indian receipts row by row too
///   (`layoutText`).
/// - GST is split CGST + SGST (same state) or IGST (between states), with
///   an optional service charge and cess: paid = taxable value + those ±
///   round off. That sum checks which printed figure is the total, and a
///   model that stopped at the taxable value (Apollo: ₹190.48 + GST ₹9.52 =
///   ₹200.00) is caught by it.
/// - Dates are day first (27/11/2026, 18-11-2026, 26-NOV-2026).
/// - A "Hotel" is usually a restaurant (Kailas Hotels).
struct ReceiptCountryProfile: Equatable {
    /// ISO 3166 country code.
    let country: String
    let currency: String
    /// Words on the line of the amount actually paid. "pay" is matched only
    /// as "PAY:", never inside "payment".
    let payableLabels: [String]
    /// Words beside a figure taken off another: a refund of change, a
    /// discount, the "You have Saved" of an MRP bill.
    let deductionLabels: [String]
    /// Tax and charge lines between the taxable value and the amount paid.
    let taxLabels: [String]
    let taxTotalLabels: [String]
    /// The figure before tax.
    let baseLabels: [String]
    let roundOffLabels: [String]
    /// Digits OCR makes of the currency symbol right before a number.
    let symbolMisreads: [Character]
    /// Vendor-name words that mean a vendor type here (lowercased).
    let vendorTypeHints: [String: String]
    /// Told to the on-device model along with the receipt text.
    let modelNotes: String

    static let india = ReceiptCountryProfile(
        country: "IN",
        currency: "INR",
        payableLabels: ["net payable", "payable amt", "payable amount", "amount payable", "total payable",
                        "grand total", "grand tot", "total invoice value", "invoice value", "amount to pay"],
        deductionLabels: ["refund", "change", "return", "saved", "discount", "disc."],
        taxLabels: ["cgst", "sgst", "igst", "utgst", "cess", "service charge", "s.charge", "s charge"],
        taxTotalLabels: ["total tax", "total gst", "tot tax", "tax amt"],
        baseLabels: ["sub total", "subtotal", "bill total", "taxable amt", "taxable value"],
        roundOffLabels: ["round off", "roundoff", "round-off"],
        symbolMisreads: ["7", "2"],
        vendorTypeHints: ["hotel": "restaurant", "hotels": "restaurant", "dhaba": "restaurant",
                          "restaurant": "restaurant", "cafe": "restaurant", "pharmacy": "medical",
                          "pharmacies": "medical", "chemist": "medical", "chemists": "medical"],
        modelNotes: """
        This is an Indian receipt (amounts in rupees, ₹). The amount paid is the LAST total, labelled \
        Payable Amt, Net Payable, PAY, Grand Total, GRAND TOT or Total Invoice Value, and is often a whole \
        number after a Round Off line. Bill Total and Sub Total are before GST and service charge; Total \
        Amount next to You have Saved is the price before a discount; Cash, Customer Paid and Tendered are \
        the money handed over, and Return, Refund or Change is what came back — none of these is the amount \
        paid (Tendered 500, Return 85 means 415 was paid). GST is split into CGST and SGST (or IGST); \
        the amount paid includes them. Dates are written day first: 27/11/26 is 27 November 2026. \
        On-device OCR often reads ₹ as 7 or 2 in front of a number.
        """)

    static let all: [ReceiptCountryProfile] = [.india]

    /// The country this receipt text is from, when it clearly says.
    static func detect(in text: String) -> ReceiptCountryProfile? {
        AppCurrency.detectCode(in: text) == "INR" ? .india : nil
    }

    // MARK: - The amount paid

    struct Reading: Equatable {
        let value: Double
        /// Which line it came from, for the review message: "Payable Amt".
        let source: String
        /// True when taxable value + taxes ± round off came to the same
        /// figure, so it needn't be questioned.
        let addsUp: Bool
    }

    /// The amount actually paid, from what's printed. `rows` is the receipt
    /// read row by row (label and number together), `flat` the plain OCR
    /// text; rows are tried first. `modelAmount` is what the model said,
    /// for the "stopped at the taxable value" check.
    func payable(rows: String?, flat: String, modelAmount: Double?) -> Reading? {
        let texts = [rows, flat].compactMap { $0 }.filter { !$0.isEmpty }
        for text in texts {
            if let labelled = labelledPayable(in: text) { return labelled }
        }
        if let summed = gstSummaryTotal(texts: texts) { return summed }
        if let net = lessDeduction(rows: rows, flat: flat) { return net }
        if let modelAmount, let withTax = taxablePlusTax(modelAmount, texts: texts) { return withTax }
        for text in texts {
            if let plain = plainTotal(in: text) { return plain }
        }
        for text in texts {
            if let price = labelledPrice(in: text) { return price }
        }
        return nil
    }

    /// A ticket or simple bill with no GST and no "Total": its labelled
    /// price — "Price : Rs.40.00" (Kochi Metro), "Ticket Amount: ₹10",
    /// "AMT ₹30.00", "Fare". Tried last, so it never overrides the rules
    /// above. Read from rows, where the label and its number share a line.
    private func labelledPrice(in text: String) -> Reading? {
        let lower = text.lowercased()
        guard !taxLabels.contains(where: { lower.contains($0) }) else { return nil }
        let label = #"(?i)\b(price|ticket amount|ticket amt|fare|amt|amount)\b\s*[:=-]?"#
        for line in Self.lines(text).reversed() {
            let l = line.lowercased()
            guard l.range(of: label, options: .regularExpression) != nil,
                  !["sub", "tax", "qty", "km", "saved", "disc", "words"].contains(where: { l.contains($0) }),
                  let at = line.range(of: label, options: .regularExpression) else { continue }
            // "Rs.40.00" → "40.00": the figure reader skips a number glued
            // to a dot, so drop the "Rs." first.
            let after = line[at.upperBound...].replacingOccurrences(
                of: #"(?i)\brs\.?"#, with: " ", options: .regularExpression)
            if let value = Self.lastFigure(in: after), value > 0 {
                return Reading(value: value, source: Self.label(of: line), addsUp: false)
            }
        }
        return nil
    }

    /// The last payable-labelled figure, checked against the tax sum, which
    /// also undoes a ₹ misread ("71145" → 1145).
    private func labelledPayable(in text: String) -> Reading? {
        let lines = Self.lines(text)
        var found: [(value: Double, label: String)] = []
        for line in lines where isPayableLabel(line) {
            if let value = Self.lastFigure(in: Self.afterLabel(line)) {
                found.append((value, Self.label(of: line)))
            }
        }
        guard let last = found.last else { return nil }
        guard let expected = expectedPayable(in: text) else {
            return Reading(value: last.value, source: last.label, addsUp: false)
        }
        if let agreeing = found.last(where: { abs($0.value - expected) <= 1.01 }) {
            return Reading(value: agreeing.value, source: agreeing.label, addsUp: true)
        }
        if let repaired = repairedSymbolMisread(last.value, expected: expected) {
            return Reading(value: repaired, source: last.label, addsUp: true)
        }
        return Reading(value: last.value, source: last.label, addsUp: false)
    }

    /// The GST summary row — "TOTAL 381.60 16.70 16.70 33.40" (taxable,
    /// CGST, SGST, tax) — adds up to the amount paid, and that amount is
    /// printed elsewhere, often rounded to the rupee (Kalyan Silks: 11372.86
    /// + 284.32 + 284.32 = 11941.50, paid 11,941.00). Needs no labels, so it
    /// survives a stamp over "Net Payable" and OCR moving numbers around.
    private func gstSummaryTotal(texts: [String]) -> Reading? {
        var printed = Set<Double>()
        var rows: [[Double]] = []
        for text in texts {
            for line in Self.lines(text) {
                printed.formUnion(ReceiptAmountDetector.amounts(in: line).compactMap(Double.init))
                if line.filter(\.isLetter).isEmpty, let whole = Self.lastFigure(in: line), whole > 0 {
                    printed.insert(whole)
                }
                // Taxable value first, then the tax columns, all in paise.
                let values = Self.figures(in: line, withDecimals: true)
                if values.count >= 3, let base = values.first, values.allSatisfy({ $0 <= base }) {
                    rows.append(values)
                }
            }
        }
        var found: [Double] = []
        for row in rows {
            guard let base = row.first, base > 0 else { continue }
            let taxes = Array(row.dropFirst())
            // Either the tax columns (CGST + SGST [+ IGST]) or the last
            // "tax amount" column alone; each must be a small share of the base.
            var sums: [Double] = []
            if taxes.count >= 2 { sums.append(taxes.dropLast().reduce(0, +)) }
            if let last = taxes.last { sums.append(last) }
            for tax in Set(sums) where tax > 0 && tax <= base * 0.30 {
                let total = base + tax
                let matches = printed.filter { abs($0 - total) < 1.0 && $0 > base }
                // A whole rupee after round off is what was paid.
                if let paid = matches.first(where: { $0 == $0.rounded() }) ?? matches.min(by: {
                    abs($0 - total) < abs($1 - total)
                }) {
                    found.append(paid)
                }
            }
        }
        guard let paid = found.max() else { return nil }
        return Reading(value: paid, source: "taxable value plus GST", addsUp: true)
    }

    /// A figure taken off another, where the result is printed too: cash
    /// 12,000 less a 59 refund, or MRP 12,570 less 629 saved — both 11,941
    /// on the Kalyan Silks bill. The deducted figure must sit on (or just
    /// under) a refund/saved/discount line, because OCR may pair a label
    /// with the wrong number but rarely moves a number more than a line.
    private func lessDeduction(rows: String?, flat: String) -> Reading? {
        var deductions = Set<Double>()
        var printed = Set<Double>()
        for text in [rows, flat].compactMap({ $0 }) {
            let lines = Self.lines(text)
            for (index, line) in lines.enumerated() {
                printed.formUnion(ReceiptAmountDetector.amounts(in: line).compactMap(Double.init))
                guard deductionLabels.contains(where: { line.lowercased().contains($0) }) else { continue }
                for nearby in lines[index..<min(index + 2, lines.count)] {
                    deductions.formUnion(ReceiptAmountDetector.amounts(in: nearby).compactMap(Double.init))
                }
            }
        }
        var results: [Double] = []
        for deduction in deductions where deduction > 0 {
            for whole in printed where deduction < whole * 0.5 {
                let net = whole - deduction
                if printed.contains(where: { abs($0 - net) <= 0.011 }) { results.append(net) }
            }
        }
        guard let paid = results.max() else { return nil }
        return Reading(value: paid, source: "total less refund or discount", addsUp: true)
    }

    /// The model stopped at the taxable value: that plus a printed tax
    /// figure is another printed figure — the amount paid.
    private func taxablePlusTax(_ amount: Double, texts: [String]) -> Reading? {
        var printed = Set<Double>()
        var taxes = Set<Double>()
        var hasRoundOff = false
        for text in texts {
            let lines = Self.lines(text)
            for (index, line) in lines.enumerated() {
                let lower = line.lowercased()
                printed.formUnion(ReceiptAmountDetector.amounts(in: line).compactMap(Double.init))
                // A whole-rupee total on a line of its own ("3182", or
                // "795" for a ₹95 whose ₹ was read as 7).
                if line.filter(\.isLetter).isEmpty, let whole = Self.lastFigure(in: line), whole > 0 {
                    printed.insert(whole)
                    if let repaired = withoutMisreadSymbol(whole) { printed.insert(repaired) }
                }
                if roundOffLabels.contains(where: { lower.contains($0) }) { hasRoundOff = true }
                guard (taxLabels + taxTotalLabels).contains(where: { lower.contains($0) }) else { continue }
                // The tax figure is on the label's line or, when OCR split
                // them, the line after.
                let own = ReceiptAmountDetector.amounts(in: line).compactMap(Double.init)
                taxes.formUnion(own)
                if own.isEmpty, index + 1 < lines.count {
                    taxes.formUnion(ReceiptAmountDetector.amounts(in: lines[index + 1]).compactMap(Double.init))
                }
            }
        }
        let candidates = printed.union(taxes).filter { $0 > 0 && $0 < amount * 0.35 }
        let totals = candidates.compactMap { tax -> Double? in
            let sum = amount + tax
            if let exact = printed.first(where: { abs($0 - sum) <= 0.011 }) { return exact }
            // Billed in whole rupees after a Round Off line: ₹90 + ₹4.50
            // GST is paid as ₹95.
            let rounded = sum.rounded()
            if hasRoundOff, abs(rounded - sum) > 0.001, printed.contains(rounded) { return rounded }
            return nil
        }
        guard let paid = totals.max() else { return nil }
        return Reading(value: paid, source: "taxable value plus GST", addsUp: true)
    }

    /// 795 → 95 when the first digit is a misread ₹.
    private func withoutMisreadSymbol(_ value: Double) -> Double? {
        let digits = String(Int(value.rounded()))
        guard value == value.rounded(), let first = digits.first, symbolMisreads.contains(first),
              digits.count > 1, let trimmed = Double(digits.dropFirst()), trimmed > 0 else { return nil }
        return trimmed
    }

    /// A simple bill with no GST lines: its "TOTAL" figure (handwritten
    /// shop bills — SilkBazaar).
    private func plainTotal(in text: String) -> Reading? {
        let lower = text.lowercased()
        guard !taxLabels.contains(where: { lower.contains($0) }) else { return nil }
        let lines = Self.lines(text).filter { line in
            let l = line.lowercased()
            return l.range(of: #"\btotal\b"#, options: .regularExpression) != nil
                && !["qty", "items", "sub", "bill total"].contains(where: { l.contains($0) })
        }
        guard let value = lines.compactMap({ Self.lastFigure(in: Self.afterWord("total", in: $0)) }).last
        else { return nil }
        return Reading(value: value, source: "Total", addsUp: false)
    }

    /// Taxable value (or subtotal) + tax total (or the tax lines) ± round
    /// off. nil unless a base and some tax were read.
    func expectedPayable(in text: String) -> Double? {
        var base: Double?
        var taxTotal: Double?
        var taxes: [Double] = []
        for line in Self.lines(text) {
            let lower = line.lowercased()
            let isBase = baseLabels.contains(where: { lower.contains($0) })
                || lower.range(of: #"\bb[i1l]{3}\s*total"#, options: .regularExpression) != nil
            if base == nil, isBase, let value = Self.lastFigure(in: Self.afterLabel(line)) {
                base = value
            } else if taxTotalLabels.contains(where: { lower.contains($0) }),
                      let value = Self.lastFigure(in: Self.afterLabel(line)) {
                taxTotal = value
            } else if taxLabels.contains(where: { lower.contains($0) }),
                      let value = Self.lastFigure(in: Self.afterLabel(line)) {
                taxes.append(value)
            }
        }
        guard let base, base > 0 else { return nil }
        guard let tax = taxTotal ?? (taxes.isEmpty ? nil : taxes.reduce(0, +)), tax > 0 else { return nil }
        // Round off is printed with or without its sign; the payable is
        // the whole rupee nearest base + tax, or base + tax itself.
        return base + tax
    }

    func isPayableLabel(_ line: String) -> Bool {
        let lower = line.lowercased()
        return payableLabels.contains(where: { lower.contains($0) })
            || lower.range(of: #"(^|\s)pay\s*:"#, options: .regularExpression) != nil
    }

    /// "₹1145" read as "71145": drop a leading misread digit when that
    /// makes the figure add up.
    private func repairedSymbolMisread(_ value: Double, expected: Double) -> Double? {
        let digits = String(Int(value.rounded()))
        guard let first = digits.first, symbolMisreads.contains(first), digits.count > 1,
              let trimmed = Double(digits.dropFirst()), abs(trimmed - expected) <= 1.01 else { return nil }
        return trimmed
    }

    // MARK: - Reading figures

    private static func lines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// What follows the label: after the last ":", or the whole line.
    private static func afterLabel(_ line: String) -> String {
        guard let colon = line.lastIndex(of: ":") else { return line }
        let rest = String(line[line.index(after: colon)...])
        return rest.contains(where: \.isNumber) ? rest : line
    }

    private static func afterWord(_ word: String, in line: String) -> String {
        guard let range = line.range(of: word, options: [.caseInsensitive, .backwards]) else { return line }
        return String(line[range.upperBound...])
    }

    /// The label words of a line, for messages: "Payable Amt".
    private static func label(of line: String) -> String {
        let words = line.prefix(while: { $0 != ":" && !$0.isNumber && $0 != "₹" })
        return words.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
    }

    /// The last money figure in `text`, whole rupees allowed: "3182",
    /// "₹1145", "5120. 0", "4,433.00", "-0.12". Rates like "@2.5" and
    /// percentages are skipped.
    static func lastFigure(in text: String) -> Double? {
        figures(in: text).last
    }

    /// Every money-like figure on a line, left to right; `withDecimals`
    /// keeps only those printed with paise ("284.32", not a "1,000" qty).
    static func figures(in text: String, withDecimals: Bool = false) -> [Double] {
        let pattern = #"(?<![@\d.,])(-\s?)?[₹]?\s?(\d{1,3}(?:,\d{2})*,\d{3}|\d+)(?:[.,]\s?(\d{1,2}))?(?![\d%])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let whole = Range(match.range(at: 2), in: text) else { return nil }
            // "2026" in a date, "04:27" in a time: not money.
            let after = Range(match.range, in: text).map { text[$0.upperBound...] } ?? ""
            if after.hasPrefix(":") || after.hasPrefix("/") || after.hasPrefix("-") { return nil }
            var number = text[whole].replacingOccurrences(of: ",", with: "")
            let fraction = Range(match.range(at: 3), in: text)
            if withDecimals, fraction == nil { return nil }
            if let fraction { number += "." + text[fraction] }
            guard var value = Double(number) else { return nil }
            if match.range(at: 1).location != NSNotFound { value = -value }
            return value
        }
    }

    // MARK: - Vendor type

    /// A vendor type the vendor's own name implies here ("Kailas Hotels" →
    /// restaurant), or nil.
    func vendorTypeHint(forVendor vendor: String) -> String? {
        let words = vendor.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        return words.lazy.compactMap { self.vendorTypeHints[$0] }.first
    }
}
