import Foundation
#if canImport(UIKit)
import PDFKit
import UIKit
#endif

/// What is actually printed on a receipt, offered as one-tap choices on the
/// Edit screen — "₹309.95 · Total", "₹27.90 · CGST" — so fixing a misread
/// field is a tap instead of typing, and nothing is guessed: every choice
/// is text on the receipt.
///
/// Built from the receipt's OCR text with the same detectors the scan's own
/// checks use (`ReceiptAmountDetector`, `ReceiptDateDetector`,
/// `ManualEntryOCRPrefill`), all on device. Pure `String ->` so it's tested
/// against realistic OCR text without Vision (`ReceiptFieldCandidatesTests`).
struct ReceiptFieldCandidates: Equatable {
    struct Amount: Equatable, Hashable {
        /// Two decimals, no symbol — the same form `HistoryEntry.amount` uses.
        let value: String
        /// The words printed beside it ("Total", "CGST 9%"), or "" if none.
        let label: String
    }

    var amounts: [Amount] = []
    /// yyyy-MM-dd, the form `HistoryEntry.workDate` uses.
    var dates: [String] = []
    var vendors: [String] = []
    /// The currency the receipt's own text shows (₹, "Rs.", a GSTIN …).
    var currency: String?

    static let maxAmounts = 6
    static let maxDates = 3
    static let maxVendors = 3
    /// A label longer than this is cut — chips have to fit a phone.
    static let maxLabelLength = 22

    var isEmpty: Bool { amounts.isEmpty && dates.isEmpty && vendors.isEmpty && currency == nil }

    init() {}

    /// `layoutText`: the receipt read row by row, when there is one.
    init(text: String, layoutText: String? = nil, now: Date = Date(), calendar: Calendar = .current) {
        let profile = ReceiptCountryProfile.detect(in: text)
        amounts = Self.amounts(in: Self.withoutNonPrices(text))
        // The country's own reading of the amount paid comes first: an
        // Indian "PAY: 3182" has no decimals, so the general reader above
        // never sees it.
        if let profile, let paid = profile.payable(rows: layoutText, flat: text, modelAmount: nil) {
            let value = String(format: "%.2f", paid.value)
            amounts.removeAll { $0.value == value }
            amounts.insert(Amount(value: value, label: Self.clipped(paid.source)), at: 0)
            amounts = Array(amounts.prefix(Self.maxAmounts))
        }
        dates = Self.dates(in: text, now: now, calendar: calendar, dayFirst: profile != nil)
        vendors = Array(ManualEntryOCRPrefill.vendorCandidates(in: text)
            .filter(Self.looksLikeName).prefix(Self.maxVendors))
        currency = AppCurrency.detectCode(in: text)
    }

    // MARK: - Amounts

    /// The text with things that look like money but never are blanked out:
    /// ticket and reference numbers with several dots ("6541.10.113.146",
    /// read as ₹65,411,011,314 on a Kochi Metro ticket), dates
    /// ("08.05.22", read as 80,522), clock times ("12.25 PM") and phone
    /// numbers ("1099,0474-2745298" — a Kollam helpline). Lines keep their
    /// place, so labels still sit beside their amounts.
    static func withoutNonPrices(_ text: String) -> String {
        let patterns = [
            // 6541.10.113.146, and "16.267.00" (₹16,267.00 with its comma
            // read as a dot, else taken as 16,26,700 — Taj, Nov 2026) — but
            // not two prices OCR glued together, "1900.003800.00"
            // (2 × 1900.00 = 3800.00 on one MEETHI line): there the middle
            // part is 4+ digits, never a 3-digit thousands group.
            #"(?<![\d.])(?!\d+\.\d{2}\d{2,}\.\d{2}(?![\d.]))\d+(?:\.\d+){2,}"#,
            #"(?<!\d)\d{1,4}([./-])\d{1,2}\1\d{2,4}(?:/\d{1,2})?(?!\d)"#,  // 08.05.22, 31/03/18, 2026-09-19
            #"(?i)(?<![\d.])\d{1,2}:\d{2}(?::\d{2})?(?![\d.])(?:\s*[ap]\.?\s?m\.?)?"#, // 14:15:03, 11:25 AM (not "Qty 1: 25.00")
            #"(?i)\d{1,2}\.\d{2}\s*[ap]\.?\s?m\.?\b"#,                 // 12.25 PM
            #"[\d,]*\d{3,5}-\d{6,8}"#,                                    // 0474-2745298
        ]
        return patterns.reduce(text) {
            $0.replacingOccurrences(of: $1, with: " ", options: .regularExpression)
        }
    }

    /// Most likely first: the grand total, then other total-like lines,
    /// subtotal, taxes, and anything else largest first. Tip-suggestion
    /// rows and loyalty/statement lines are left out — they're printed, but
    /// never what was paid.
    static func amounts(in text: String) -> [Amount] {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let onContactLines = Set(lines.filter(isContactOrReferenceLine).flatMap(ReceiptAmountDetector.amounts(in:)))
        let grandTotal = ManualEntryOCRPrefill.likelyGrandTotal(in: text)
            .flatMap(Double.init).map { String(format: "%.2f", $0) }
            .flatMap { onContactLines.contains($0) ? nil : $0 }

        var best: [String: (amount: Amount, rank: Int)] = [:]
        for (index, line) in lines.enumerated() {
            if ManualEntryOCRPrefill.isGratuitySuggestionLine(line)
                || ManualEntryOCRPrefill.isStatementContextLine(line)
                || isContactOrReferenceLine(line) { continue }
            let found = ReceiptAmountDetector.amounts(in: line)
            guard !found.isEmpty else { continue }
            let label = Self.label(for: line, previous: index > 0 ? lines[index - 1] : nil,
                                   next: index + 1 < lines.count ? lines[index + 1] : nil)
            for value in found where (Double(value) ?? 0) > 0 {
                let isGrandTotal = value == grandTotal
                let rank = isGrandTotal ? 0 : Self.rank(ofLabel: label)
                if let existing = best[value], existing.rank <= rank { continue }
                best[value] = (Amount(value: value, label: isGrandTotal && label.isEmpty ? "Likely total" : label), rank)
            }
        }
        // The grand total can come from a line the loop skipped (OCR split
        // "Total" and its number apart); it still belongs first.
        if let grandTotal, best[grandTotal] == nil {
            best[grandTotal] = (Amount(value: grandTotal, label: "Total"), 0)
        }
        return best.values
            .sorted {
                if $0.rank != $1.rank { return $0.rank < $1.rank }
                return (Double($0.amount.value) ?? 0) > (Double($1.amount.value) ?? 0)
            }
            .prefix(maxAmounts)
            .map(\.amount)
    }

    /// The words on the amount's own line. If the line is only a number,
    /// OCR split it from its label — "Total" then "₹309.95" — and the line
    /// before is borrowed, but only when labels and numbers alternate. When
    /// the next line is another bare number, OCR read the receipt column
    /// by column ("Subtotal / Tax / TOTAL / 27.74 / 1.94 / 29.68") and the
    /// line before belongs to some other number: better no label than the
    /// wrong one.
    static func label(for line: String, previous: String?, next: String? = nil) -> String {
        let own = words(of: line)
        if !own.isEmpty { return clipped(own) }
        if let next, !ReceiptAmountDetector.amounts(in: next).isEmpty, words(of: next).isEmpty { return "" }
        if let previous, ReceiptAmountDetector.amounts(in: previous).isEmpty {
            return clipped(words(of: previous))
        }
        return ""
    }

    private static func words(of line: String) -> String {
        let stripped = line.replacingOccurrences(
            of: #"[$€£₹¥]\s*\d+(?:[.,]\d{2,3})*(?:[.,]\d{1,2})?|\d+(?:[.,]\d{2,3})*[.,]\d{1,2}"#,
            with: " ", options: .regularExpression)
        let cleaned = AppCurrency.stripKnownSymbols(from: stripped)
            .replacingOccurrences(of: #"\b(?:Rs|INR|USD)\.?(?=\s|$)"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "%")).inverted)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        // A label is words, not leftover digits or a lone letter.
        return cleaned.filter(\.isLetter).count >= 2 ? cleaned : ""
    }

    static func clipped(_ label: String) -> String {
        label.count <= maxLabelLength ? label : String(label.prefix(maxLabelLength - 1)) + "…"
    }

    /// 1 total-like, 2 subtotal, 3 tax, 4 anything else.
    static func rank(ofLabel label: String) -> Int {
        let lower = label.lowercased()
        if lower.contains("subtotal") || lower.contains("sub total") || lower.contains("sub-total") { return 2 }
        let totalWords = ["total", "amount due", "balance due", "amount paid", "paid", "payable",
                          "to pay", "net amount", "charged", "fare"]
        if totalWords.contains(where: { lower.contains($0) }) { return 1 }
        if lower.range(of: #"\b(?:tax|vat|hst|gst|cgst|sgst|igst|utgst|cess)\b"#, options: .regularExpression) != nil {
            return 3
        }
        return 4
    }

    /// A phone number, GST/licence number or bill number — "PhoneNo. :
    /// 0484 2374111,12" is not ₹2,374,111.12 (Kalyan Silks).
    static func isContactOrReferenceLine(_ line: String) -> Bool {
        line.range(of: #"(?i)\b(?:ph(?:one)?\s*(?:no)?|mob(?:ile)?|tel|fax|whatsapp|gstin?|fssai|cin|pan|invoice\s*no|bill\s*no|order\s*no)\b\.?\s*[:#-]"#,
                   options: .regularExpression) != nil
    }

    /// "Register: 2", "Cashier: J.M." are receipt fields, not businesses;
    /// "TAX INVOICE" and "ORIGINAL COPY" are the paper's heading.
    static func looksLikeName(_ candidate: String) -> Bool {
        guard !candidate.contains(":"), candidate.filter(\.isLetter).count >= 2 else { return false }
        let heading = #"(?i)^\W*(?:(?:tax|retail|gst|sales|cash)\s+)?(?:invoice|receipt|bill|memo|cash\s+memo)(?:\s+cum\s+\w+)?\W*$|^\W*(?:original|duplicate|customer|merchant)(?:\s+(?:copy|for\s+recipient))?\W*$"#
        return candidate.range(of: heading, options: .regularExpression) == nil
    }

    // MARK: - Dates

    /// Printed dates that could be a purchase date — not in the future,
    /// not absurdly old — newest first.
    static func dates(in text: String, now: Date, calendar: Calendar, dayFirst: Bool = false) -> [String] {
        let today = calendar.startOfDay(for: now)
        let oldest = calendar.date(byAdding: .year, value: -ExtractedReceipt.absurdlyOldYears, to: today) ?? .distantPast
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return ReceiptDateDetector.dates(in: text, dayFirst: dayFirst)
            .filter { $0 <= today && $0 >= oldest }
            .sorted(by: >)
            .prefix(maxDates)
            .map { formatter.string(from: $0) }
    }
}

#if canImport(UIKit)
extension ReceiptFieldCandidates {
    /// Reads a saved receipt file again, on device, for its candidates.
    /// A PDF with real text uses that text; a scanned PDF has its first
    /// pages OCR'd like a photo. nil when nothing could be read.
    static func read(fileURL: URL) async -> ReceiptFieldCandidates? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let isPDF = fileURL.pathExtension.lowercased() == "pdf"
        return await read(data: data, isPDF: isPDF)
    }

    static func read(data: Data, isPDF: Bool) async -> ReceiptFieldCandidates? {
        let text = await readText(data: data, isPDF: isPDF)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let layout = await layoutText(data: data, isPDF: isPDF, flat: text)
        let candidates = ReceiptFieldCandidates(text: text, layoutText: layout)
        return candidates.isEmpty ? nil : candidates
    }

    /// The receipt's text, read on device: a PDF's own text when it has
    /// some, otherwise Vision OCR of the photo or the PDF's first pages.
    static func readText(fileURL: URL) async -> String {
        guard let data = try? Data(contentsOf: fileURL) else { return "" }
        return await readText(data: data, isPDF: fileURL.pathExtension.lowercased() == "pdf")
    }

    static func readText(data: Data, isPDF: Bool) async -> String {
        isPDF ? await pdfText(data) : ((try? await VisionOCRService.recognizeText(in: data)) ?? "")
    }

    /// Row-by-row text, read only for a receipt from a country whose
    /// notes need it (see `ReceiptCountryProfile`), and only for photos.
    static func layoutText(data: Data, isPDF: Bool, flat: String) async -> String? {
        guard !isPDF, ReceiptCountryProfile.detect(in: flat) != nil else { return nil }
        return await VisionLayoutService.rowText(in: data)
    }

    private static let maxPDFPages = 3

    private static func pdfText(_ data: Data) async -> String {
        guard let doc = PDFDocument(data: data), doc.pageCount > 0 else { return "" }
        if let embedded = doc.string, embedded.filter(\.isLetter).count > 20 { return embedded }
        var texts: [String] = []
        for index in 0..<min(doc.pageCount, maxPDFPages) {
            guard let page = doc.page(at: index), let jpeg = render(page) else { continue }
            if let text = try? await VisionOCRService.recognizeText(in: jpeg), !text.isEmpty {
                texts.append(text)
            }
        }
        return texts.joined(separator: "\n")
    }

    /// Longest edge 1600 px at scale 1 — enough for OCR without a large
    /// bitmap (the same cap the scan path uses).
    private static func render(_ page: PDFPage) -> Data? {
        let rect = page.bounds(for: .mediaBox)
        let longEdge = max(rect.width, rect.height)
        guard longEdge > 0 else { return nil }
        let scale = PDFRenderScale.scale(for: rect.size)
        let size = CGSize(width: rect.width * scale, height: rect.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.white.set()
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: scale, y: -scale)
            page.draw(with: .mediaBox, to: ctx.cgContext)
        }
        return image.jpegData(compressionQuality: 0.85)
    }
}
#endif
