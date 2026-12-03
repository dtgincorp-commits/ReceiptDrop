import Foundation

/// What's printed on a receipt, reduced to the parts that identify one
/// piece of paper: the printed times, the money figures, and the long
/// numbers and codes (bill / invoice / order numbers whatever they're
/// labelled, GSTINs, barcodes, phone numbers). Labels are ignored on
/// purpose — "Bill No", "Invoice #", "Order Details" or nothing at all.
///
/// Two entries whose fingerprints share most of their figures and codes are
/// the same paper saved twice, even when the vendor, amount or date was read
/// differently each time. Found on the user's own 116 receipts (Dec 2026):
/// the Bombay Club bill saved as "Bombay club ₹5,120" and as "EGGS KEJRIWAL
/// ₹4,433" (same Bill No 6612, 4:16 PM, 11 items); SilkBazaar receipt 11925
/// dated 2026 and 1986; one Home Depot receipt as $333.63 and $333.00; one
/// Floor & Decor order on two dates. All five shared ≥ 50% of their figures
/// and codes; the most similar unrelated pair (two Chipotle visits — same
/// store zip, phone and card) shared 36%.
enum ReceiptFingerprint {
    /// Share of figures and codes two receipts must have in common.
    static let minimumOverlap = 0.5
    /// And at least this many of them, so two tiny receipts sharing a phone
    /// number and an amount don't count.
    static let minimumShared = 4

    static func tokens(in text: String) -> [String] {
        var tokens = Set<String>()
        for match in matches(timePattern, in: text) {
            guard var hour = Int(match[1]), let minute = match[safe: 2] else { continue }
            if let ampm = match[safe: 3], !ampm.isEmpty {
                hour = hour % 12 + (ampm.lowercased() == "pm" ? 12 : 0)
            }
            let time = String(format: "%02d:%@", hour, minute)
            if time != "00:00" { tokens.insert("t:" + time) }
        }
        for match in matches(moneyPattern, in: text) {
            guard let value = Double(match[1].replacingOccurrences(of: ",", with: "") + "." + match[2]),
                  value >= 1 else { continue }
            tokens.insert("m:" + String(format: "%.2f", value))
        }
        for match in matches(codePattern, in: text) {
            let raw = match[0]
            // A date ("27/11/2026", "2026-11-27"), not a code.
            if raw.range(of: #"^\d{1,4}[/\-]\d{1,2}[/\-]\d{2,4}$"#, options: .regularExpression) != nil { continue }
            let code = raw.filter { $0.isLetter || $0.isNumber }.uppercased()
            guard code.count >= 4, code.filter(\.isNumber).count >= 4 else { continue }
            // A year on its own.
            if code.range(of: #"^(19|20)\d\d$"#, options: .regularExpression) != nil { continue }
            tokens.insert("c:" + code)
        }
        return tokens.sorted()
    }

    enum Match: Equatable {
        /// Most figures and codes, and a printed time, are the same.
        case sameReceipt
        /// Most figures and codes are the same, but no printed time to
        /// confirm it — a contractor's invoice template can look like this.
        case similarReceipt
    }

    static func match(_ a: [String], _ b: [String]) -> Match? {
        let identifying = { (tokens: [String]) in Set(tokens.filter { !$0.hasPrefix("t:") }) }
        let ia = identifying(a), ib = identifying(b)
        let shared = ia.intersection(ib).count
        let union = ia.union(ib).count
        guard union > 0, shared >= minimumShared, Double(shared) / Double(union) >= minimumOverlap else { return nil }
        let times = { (tokens: [String]) in Set(tokens.filter { $0.hasPrefix("t:") }) }
        return times(a).isDisjoint(with: times(b)) ? .similarReceipt : .sameReceipt
    }

    // MARK: - Patterns

    private static let timePattern = #"(?<!\d)([01]?\d|2[0-3])[:.]([0-5]\d)(?::[0-5]\d)?\s*([AaPp][Mm])?(?!\d)"#
    private static let moneyPattern = #"(?<![\d.,])(\d{1,3}(?:,\d{2,3})*|\d+)[.,](\d{2})(?![\d%])"#
    private static let codePattern = #"[A-Za-z0-9][A-Za-z0-9/\-]{3,}"#

    /// Capture groups of every match; group 0 is the whole match, and an
    /// unmatched optional group is "".
    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { result in
            (0..<result.numberOfRanges).map { index in
                Range(result.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }
}

private extension Array where Element == String {
    subscript(safe index: Int) -> String? { indices.contains(index) ? self[index] : nil }
}
