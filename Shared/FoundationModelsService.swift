import Foundation
import Vision
#if canImport(UIKit)
import UIKit
#endif
import PDFKit
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Apple on-device (Foundation Models) extraction backend
//
// Reads a receipt entirely on-device with Apple Intelligence — no API key,
// no network. It conforms to the same `ReceiptExtractor` protocol as
// ClaudeService/OpenAIService/GeminiService, so nothing downstream (the
// pipeline, HITL flagging, history) changes when this backend is selected.
//
// Architecture: the receipt image/PDF is OCR'd on-device with Vision (the app
// already ships `VisionOCRService`), then the recognized text is handed to the
// on-device language model, which returns structured fields via *guided
// generation* (@Generable) — Apple's equivalent of Claude's forced tool call.
//
// iOS 27 multimodal: on iOS 27+ (when the on-device model reports the
// `.vision` capability) the receipt image is attached directly to the prompt
// via `Attachment`, skipping OCR entirely — the model sees the real two-column
// layout instead of flattened text, which fixes merged line items and
// misfiled totals. The OCR-text path below remains as the iOS 26 fallback
// (and the safety net if the image read fails for any reason).
//
// This file compiles behind `canImport(FoundationModels)` so the project still
// builds on toolchains without the framework; on those, selecting the provider
// throws a clear "unavailable" error instead of failing to compile.

enum FoundationModelsError: LocalizedError {
    case frameworkUnavailable
    case modelUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .frameworkUnavailable:
            return "Apple On-Device extraction needs iOS 26+ and a build with the Foundation Models framework."
        case .modelUnavailable(let detail):
            return "Apple Intelligence isn't available: \(detail). Enable Apple Intelligence in Settings, or pick a different provider."
        }
    }
}

#if canImport(FoundationModels)

/// The structured result the on-device model must produce. Mirrors the
/// `record_receipt` tool schema used by the cloud providers. Kept all-strings
/// (plus the two confidence flags) so it maps 1:1 onto `ExtractedReceipt.build`.
@available(iOS 26.0, *)
@Generable
struct ReceiptDraft {
    // Hardened after a NAAN AND KABOB card slip came back as "CRE" and, on
    // two later runs of the same photo, "Sul" — fragments of CREDIT VOUCHER
    // and Sub(total) belonging to a second receipt intruding at the left
    // edge of the frame. The model was not reading the receipt's structure
    // at all; it was picking large, high-contrast tokens. This guide was one
    // sentence while the amount guide beside it had been hardened three
    // times, and that asymmetry was the whole difference: nothing here told
    // it where a business name lives or what one is not.
    @Guide(description: "The business or contractor name, normally printed at the very TOP of the receipt, above the address. It is a real business name — a proper noun, usually two or more words or a recognisable brand. NEVER use payment or processing text such as 'CREDIT CARD', 'VISA SALE', 'CREDIT VOUCHER', 'MERCHANT', 'APPROVAL', 'CHIP READ', 'SUBTOTAL' or 'TOTAL', and never a truncated fragment of a word. If more than one receipt appears in the image, use the one that is fully visible and in focus. Empty string if no business name is clearly readable — never guess, and never fall back to whatever text is largest.")
    var vendor: String

    // Deliberately asks for the raw printed date rather than yyyy-MM-dd (the
    // format every other provider is asked for). Making this small on-device
    // model both find *and* reformat the date is two tasks: when it couldn't
    // do the conversion it copied the yyyy-MM-dd date it could see — today's,
    // from the prompt preamble — producing a well-formed but wrong date that
    // passed every downstream check silently. `ClaudeService.flexibleDate`
    // normalizes whatever comes back here, deterministically. See
    // `ExtractionPrompt.preamble(categoryContext:modelNormalizesDate:)`.
    @Guide(description: "The primary date on the receipt, copied exactly as printed (e.g. \"07/24/26\", \"8/8/26 2:29 PM\", \"March 3, 2026\" — whatever format is shown, do not convert or reformat it yourself). Empty string if none is clearly shown — never guess or invent one, and never use today's date.")
    var workDate: String

    // The gratuity-guidelines clause is not hypothetical: a card slip whose
    // TOTAL AMOUNT line was left blank (tip never filled in) came back with
    // $13.48 — the 15% suggestion printed at the foot of the slip — while
    // the correct figure, PRE-TIP AMT $89.93, sat three lines above it. A
    // blank total is precisely when the model starts shopping for a nearby
    // number, so that is the case worth naming explicitly.
    @Guide(description: "The GRAND TOTAL at the very bottom of the receipt — the final amount owed, appearing AFTER the subtotal and tax lines, usually labeled 'Total', 'Grand Total', or 'Amount Due'. NEVER use an individual line-item food or drink price, no matter how large. NEVER use a figure from a tip or gratuity suggestion table (lines like '15% = $13.48' or '20% = $17.98') — those are suggestions, not the amount owed. If the total line is printed but left blank because no tip was written in, use the pre-tip amount instead (a line labelled 'PRE-TIP AMT', 'Subtotal' plus tax, or similar). Plain number, no currency symbol, formatted like 1234.56. Empty string if the bottom-of-receipt total is not found — never guess or invent an amount, and never copy the format example above as if it were a real figure.")
    var amount: String

    @Guide(description: "A short, specific note about what was purchased or the receipt's purpose.")
    var comments: String

    @Guide(description: "Exactly one vendor-type token from the allowed list given in the prompt, or an empty string if none clearly fits. Do not invent new tokens.")
    var vendorType: String

    @Guide(description: "true if you are not confident the extracted values are correct (noisy text, ambiguous total, unclear date).")
    var lowConfidence: Bool

    // Left generic ("ambiguous total, unclear date") this produced exactly
    // that generic phrase back — the model had nothing telling it what a
    // useful reason looks like, so it echoed the category name instead of
    // describing the receipt in front of it. Naming the shape of a good
    // answer (point at the actual conflicting numbers/dates) is what gets a
    // specific one back.
    @Guide(description: "If lowConfidence is true, name the specific thing on THIS receipt that's ambiguous — e.g. \"total shows $84.50 but the tip line above it is blank\" or \"two dates printed, 08/09/26 and 09/08/26\" — not a generic label like \"ambiguous total\" or \"unclear date\". Otherwise an empty string.")
    var reviewReason: String

    @Guide(description: "The ISO 4217 code of the currency the total is in, e.g. USD, INR, EUR, GBP, judged from the currency symbol or word printed on the receipt (₹, Rs., €, £) or, when the text shows only a dollar sign or no symbol, from Indian tax lines (GST, CGST, SGST) or a country in the address or phone number. The text comes from OCR, which often misreads ₹ as a dollar sign or the digit 2. Empty string if you can't tell.")
    var currency: String
}

/// The focused answer "Re-process" asks for — see
/// `FoundationModelsService.lookAgain`.
@available(iOS 26.0, *)
@Generable
struct LookAgainDraft {
    @Guide(description: "The grand total actually paid, copied exactly from the list of printed amounts given in the prompt, as a plain number like 309.95. Empty string if none of them is the total.")
    var grandTotal: String

    @Guide(description: "The business name printed near the top of the receipt, such as a store, restaurant or company. Never a person's name from a payment line, a card network, or words like TOTAL or RECEIPT. Empty string if none is clearly printed.")
    var businessName: String

    @Guide(description: "The purchase date, copied exactly as printed. Empty string if none is printed. Never today's date.")
    var purchaseDate: String

    @Guide(description: "The ISO 4217 code of the currency the total is in, e.g. USD, INR, EUR, GBP, from the symbol or word printed (₹, Rs., €, £), or from Indian tax lines (GST, CGST, SGST) or the address or phone number when only a dollar sign or nothing is shown. OCR often misreads ₹ as a dollar sign or the digit 2. Empty string if you can't tell.")
    var currency: String
}

/// One line item for on-device bill itemization ("Check a Bill"). Mirrors
/// the item schema the cloud providers use in `BillItemizationService`.
@available(iOS 26.0, *)
@Generable
struct BillItemDraft {
    @Guide(description: "The item name as printed.")
    var name: String

    @Guide(description: "Whole-number quantity as a string, e.g. \"1\", \"2\". Use \"1\" if none shown.")
    var quantity: String

    @Guide(description: "This line's printed total price, plain number string, no currency symbol — the price for the whole line, already reflecting quantity, not a per-unit price.")
    var price: String
}

/// Items-only result for on-device bill itemization. Totals (subtotal, tax,
/// grand total) are extracted separately via BillTotalsParser — asking the
/// model to find "the grand total" on a complex receipt causes it to confuse
/// line-item prices with totals. Separating the two concerns fixes that.
@available(iOS 26.0, *)
@Generable
struct BillItemsDraft {
    @Guide(description: "Vendor/business name. Empty string if not present.")
    var vendor: String

    @Guide(description: "Every individual purchased line item (food, drink, product) printed on the bill, in printed order. Do NOT include subtotal, tax, service charge, tip, or total rows — only purchased items.")
    var items: [BillItemDraft]

    @Guide(description: "Count of lines that were present but genuinely illegible and omitted from items, as a string. \"0\" if none.")
    var unreadableLineCount: String
}

/// Binary item/skip label for each candidate line. The model only classifies
/// text that deterministic extraction already found — zero hallucination risk.
@available(iOS 26.0, *)
@Generable
struct ReceiptLineClassification {
    @Guide(description: "Exactly one label per input line, in the same order. 'item' = a specific purchased product or service with its own individual price. 'skip' = anything else: subtotals, discount subtotals, taxes, tip suggestions (e.g. '20% is $X'), service charges, timestamps, payment methods, room charges, coupon lines, or any receipt metadata that is not a purchased item.")
    var labels: [String]
}

/// On-device receipt extractor backed by Apple's Foundation Models framework.
@available(iOS 26.0, *)
struct FoundationModelsService: ReceiptExtractor {

    /// Cap on how many PDF pages get OCR'd. A multi-page invoice needs its
    /// later pages (the grand total is often on page 2), but a 40-page bank
    /// statement shared by mistake must not be walked page-by-page inside a
    /// share extension's time and memory budget — five pages is enough for
    /// the former without risking the latter.
    private static let maxOCRPages = 5

    /// Image/PDF entry point. Whatever comes in, Vision reads it and the
    /// model only ever sees the recognized text.
    ///
    /// On-device extraction is OCR-only. FoundationModels takes no image
    /// input: as of the iOS 26.5 SDK the framework exposes no attachment
    /// type for prompts and no vision capability to query, so there is
    /// nothing to fall back *from*. Restoring a multimodal path means
    /// writing it against whatever Apple actually ships, not restoring
    /// this one.
    func extract(data: Data, kind: ReceiptKind, categoryContext: String = "") async throws -> ExtractedReceipt {
        switch kind {
        case .image:
            let ocrText = (try? await VisionOCRService.recognizeText(in: data)) ?? ""
            // A receipt from a country with its own notes is read row by row
            // too, so "GRAND TOT:" and its number stay together.
            let layoutText = ReceiptCountryProfile.detect(in: ocrText) != nil
                ? await VisionLayoutService.rowText(in: data) : nil
            return try await extract(ocrText: ocrText, categoryContext: categoryContext, layoutText: layoutText)

        case .pdf:
            guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
                // Fall back to an empty read → HITL flags it for manual review
                // rather than throwing the submission away.
                return try await extract(ocrText: "", categoryContext: categoryContext)
            }

            // Render and OCR one page at a time so only one page's pixels
            // are ever resident at once — rendering all pages up front is
            // exactly the kind of peak-memory spike that jetsams a share
            // extension. A page that fails to render or OCRs to nothing is
            // skipped rather than treated as fatal: a scanned invoice with
            // one blank page should still extract from the pages that do
            // have text on them.
            var pageTexts: [String] = []
            let pageCount = min(doc.pageCount, Self.maxOCRPages)
            for index in 0..<pageCount {
                var rendered: Data?
                autoreleasepool {
                    rendered = Self.renderPDFPage(data, at: index)
                }
                guard let rendered else { continue }
                let text = (try? await VisionOCRService.recognizeText(in: rendered)) ?? ""
                if !text.isEmpty {
                    pageTexts.append(text)
                }
            }

            guard !pageTexts.isEmpty else {
                // Every page failed to render or yielded no text → same
                // HITL fallback as the "couldn't open the document" case.
                return try await extract(ocrText: "", categoryContext: categoryContext)
            }
            return try await extract(ocrText: pageTexts.joined(separator: "\n"), categoryContext: categoryContext)
        }
    }

    /// Text entry point — used directly by the Live Text "Scan Text" flow,
    /// and by `extract(data:kind:)` above once Vision has read the image.
    func extract(ocrText: String, categoryContext: String = "") async throws -> ExtractedReceipt {
        try await extract(ocrText: ocrText, categoryContext: categoryContext, layoutText: nil)
    }

    /// `layoutText`: the same receipt read row by row, when it was.
    func extract(ocrText: String, categoryContext: String,
                 layoutText: String?) async throws -> ExtractedReceipt {
        try Self.ensureModelAvailable()
        let profile = ReceiptCountryProfile.detect(in: ocrText)

        let vocabulary = VendorTypeToken.allValidValues.joined(separator: ", ")
        let preamble = ExtractionPrompt.preamble(categoryContext: categoryContext, modelNormalizesDate: false)

        let instructions = """
        You extract structured data from noisy, on-device-OCR text of a receipt, \
        invoice, or bill. Return only what the text supports; never invent values. \
        Allowed vendor-type tokens: \(vocabulary). \
        On restaurant and bar receipts, ordered items (food, drinks) appear first, \
        each with an individual price; the subtotal, tax, optional service charge, \
        and GRAND TOTAL appear at the very bottom — often after a blank line or \
        dashed separator. Some receipts have a mid-receipt 'NOTE:' section listing \
        corrections or additions; those are still line items, not totals. The \
        'amount' field must always be the bottom-of-receipt grand total — never an \
        individual item price, no matter how large.
        """ + (profile.map { " " + $0.modelNotes } ?? "")

        // Row-by-row text when there is some: one printed line per line, so
        // each total sits beside its label.
        let prompt = """
        \(preamble)

        Here is text recognized from a photo of a receipt via on-device OCR\(layoutText == nil ? "" : ", one printed row per line"). It \
        may contain recognition noise (misread characters, garbled spacing). \
        Extract the receipt's details.

        ---
        \(layoutText ?? ocrText)
        ---
        """

        let session = LanguageModelSession(instructions: instructions)
        let draft: ReceiptDraft
        do {
            let response = try await session.respond(to: prompt, generating: ReceiptDraft.self)
            draft = response.content
        } catch {
            // The model is available (checked above) but wouldn't or couldn't
            // answer for this receipt. Its safety filter misfires on some
            // ordinary bills — a handwritten jewellery delivery challan came
            // back "Detected content likely to be unsafe" (Dec 2026) — and
            // reporting that as "Apple Intelligence isn't available" failed
            // the receipt and told the user to change a setting that was
            // already on. Read it from the printed text instead, flagged so
            // the user checks it.
            return Self.printedTextReading(ocrText: ocrText, layoutText: layoutText,
                                           reason: Self.declineReason(error))
        }

        // Hand off to the same model-agnostic HITL safety net every provider
        // uses — it re-checks empty vendor/amount and implausible dates.
        return ExtractedReceipt.build(
            vendor: draft.vendor.trimmingCharacters(in: .whitespacesAndNewlines),
            rawWorkDate: draft.workDate.trimmingCharacters(in: .whitespacesAndNewlines),
            amount: draft.amount.trimmingCharacters(in: .whitespacesAndNewlines),
            comments: draft.comments.trimmingCharacters(in: .whitespacesAndNewlines),
            rawVendorType: draft.vendorType,
            modelReportedLowConfidence: draft.lowConfidence,
            modelReason: draft.reviewReason, sourceText: ocrText,
            modelCurrency: draft.currency, layoutText: layoutText)
    }

    // MARK: - Look Again

    /// The receipt read without the model: its printed text through the
    /// same candidates and checks Re-process uses, always flagged for review.
    static func printedTextReading(ocrText: String, layoutText: String?, reason: String) -> ExtractedReceipt {
        let candidates = ReceiptFieldCandidates(text: ocrText, layoutText: layoutText)
        return ExtractedReceipt.build(
            vendor: candidates.vendors.first ?? "",
            rawWorkDate: candidates.dates.first ?? "",
            amount: candidates.amounts.first?.value ?? ManualEntryOCRPrefill.likelyGrandTotal(in: ocrText) ?? "",
            comments: "", rawVendorType: "",
            modelReportedLowConfidence: true, modelReason: reason,
            sourceText: ocrText, layoutText: layoutText)
    }

    /// Why the model didn't read this receipt, in words for the review note.
    static func declineReason(_ error: Error) -> String {
        if let generation = error as? LanguageModelSession.GenerationError,
           case .guardrailViolation = generation {
            return "Apple Intelligence's safety filter declined this receipt (it sometimes misfires on ordinary bills), so it was read from the printed text — please check the amount, date and vendor"
        }
        return "Apple Intelligence couldn't read this receipt this time, so it was read from the printed text — please check the amount, date and vendor"
    }

    /// A second, narrower read for "Re-process": instead of "read this
    /// receipt", the model gets the amounts actually printed on it — each
    /// with the words beside it — and picks the one that was paid, plus the
    /// business name, date and currency. Choosing from a short list is a far
    /// easier job for a small model than finding a total in noisy text, and
    /// it can't invent a number that isn't there. The answer then goes
    /// through the same `ExtractedReceipt.build` checks as a scan.
    func lookAgain(ocrText: String, printedAmounts: [ReceiptFieldCandidates.Amount],
                   categoryContext: String = "", layoutText: String? = nil) async throws -> ExtractedReceipt {
        let profile = ReceiptCountryProfile.detect(in: ocrText)
        try Self.ensureModelAvailable()

        let amountList = printedAmounts.isEmpty
            ? "(none could be picked out — find the grand total in the text)"
            : printedAmounts.map { "- \($0.value)\($0.label.isEmpty ? "" : "  (\($0.label))")" }
                .joined(separator: "\n")

        let instructions = """
        You double-check a receipt that was already read once and may have been \
        read wrong. Be careful and literal. Return only what the text supports.
        """ + (profile.map { " " + $0.modelNotes } ?? "")
        let prompt = """
        \(ExtractionPrompt.preamble(categoryContext: categoryContext, modelNormalizesDate: false))

        Amounts printed on this receipt, with the words next to each:
        \(amountList)

        Which of these is the grand total that was actually paid? It is usually \
        labelled Total, Grand Total, Amount Paid or Net Payable and comes after \
        the subtotal and tax lines. Never pick a tax line (GST, CGST, SGST, VAT), \
        a subtotal, a single item or a tip suggestion.

        Receipt text (from OCR, may contain misread characters\(layoutText == nil ? "" : "; one printed row per line")):
        ---
        \(layoutText ?? ocrText)
        ---
        """

        let session = LanguageModelSession(instructions: instructions)
        let draft: LookAgainDraft
        do {
            draft = try await session.respond(to: prompt, generating: LookAgainDraft.self).content
        } catch {
            throw FoundationModelsError.modelUnavailable(error.localizedDescription)
        }
        return ExtractedReceipt.build(
            vendor: draft.businessName.trimmingCharacters(in: .whitespacesAndNewlines),
            rawWorkDate: draft.purchaseDate.trimmingCharacters(in: .whitespacesAndNewlines),
            amount: draft.grandTotal.trimmingCharacters(in: .whitespacesAndNewlines),
            comments: "", rawVendorType: "",
            modelReportedLowConfidence: false, modelReason: "",
            sourceText: ocrText, modelCurrency: draft.currency, layoutText: layoutText)
    }

    // MARK: - Bill itemization ("Check a Bill")

    /// Bill itemization for "Check a Bill" — deterministic extraction:
    ///
    /// Items come directly from RecognizeDocumentsRequest table cells (left = name,
    /// right = price). Zero hallucination risk because the small on-device model is
    /// NOT used for item enumeration — it has a 4,096-token context window and no
    /// receipt-specific training, causing hallucination on complex receipts.
    ///
    /// Vendor name is the only scalar delegated to the on-device model, which
    /// handles single-value extraction reliably.
    ///
    /// NOTE: Private Cloud Compute (Apple server-side AI, 32K context, stronger
    /// reasoning) is wired in as Tier 1 but disabled until the
    /// com.apple.developer.private-cloud-compute entitlement is provisioned.
    /// Instantiating PrivateCloudComputeLanguageModel without that entitlement
    /// crashes the process — it does not throw a catchable Swift error.
    static func itemizeBill(data: Data) async throws -> ExtractedBill {
        try ensureModelAvailable()

        // Tier 1: RecognizeDocumentsRequest — understands formal document tables.
        // Returns paired (name, price) rows when Vision detects a structured table.
        let structuredRows = (try? await VisionLayoutService.recognizeRows(in: data)) ?? []
        let hasStructuredItems = structuredRows.contains { !$0.leftText.isEmpty && !$0.rightText.isEmpty }

        let rows: [VisionLayoutService.LayoutRow]
        if hasStructuredItems {
            rows = structuredRows
        } else {
            // Tier 2 (bounding-box) and Tier 3 (flat OCR text) run in parallel.
            //
            // Tier 2: groups VNRecognizeTextRequest observations by Y-coordinate
            // into visual rows and pairs names with trailing prices. Best for
            // thermal-printer receipts where name and price are separate observations.
            //
            // Tier 3: applies the price-suffix regex directly to flat OCR text,
            // one line at a time. Works universally — Apple Store receipts, printed
            // email receipts, any format where name+price are one merged observation.
            //
            // We use whichever tier finds more item rows (both leftText and rightText
            // populated), since a receipt format that defeats one will often work for
            // the other.
            async let tier2Task = VisionLayoutService.recognizeRowsViaRawOCR(in: data)
            async let tier3Task = VisionOCRService.recognizeText(in: data)

            let bbRows = (try? await tier2Task) ?? []
            let ocrText = (try? await tier3Task) ?? ""
            let ocrRows = VisionLayoutService.recognizeRowsFromOCRText(ocrText)

            let bbItemCount = bbRows.filter { !$0.leftText.isEmpty && !$0.rightText.isEmpty }.count
            let ocrItemCount = ocrRows.filter { !$0.leftText.isEmpty && !$0.rightText.isEmpty }.count

            rows = ocrItemCount > bbItemCount ? ocrRows : bbRows
        }

        let layoutText = VisionLayoutService.layoutString(from: rows)

        // Use layoutText for totals — each row is already "Label    Amount" on one
        // line so BillTotalsParser can pair the keyword with its trailing number.
        let totals = BillTotalsParser.extractTotals(from: layoutText)

        return try await itemizeBillDeterministically(
            rows: rows, layoutText: layoutText, totals: totals)
    }

    /// Final classification pass: the on-device model sees each candidate line
    /// we already extracted and answers one binary question — "item or skip?" —
    /// with no ability to invent new lines. Handles semantic edge cases that no
    /// keyword list can anticipate: discount subtotals ("Disc Sub Total"), tip
    /// suggestion lines ("20% is $16.60"), timestamps paired with totals ("3:03
    /// PM"), room charges, military discounts, etc.
    ///
    /// Failure mode: if the model call fails, all candidates are returned
    /// unchanged — better to show a false positive than silently drop real items.
    private static func filterCandidatesViaModel(
        _ candidates: [(name: String, quantity: String, price: String)]
    ) async -> [(name: String, quantity: String, price: String)] {
        guard !candidates.isEmpty else { return candidates }

        let lineList = candidates.enumerated()
            .map { "\($0.offset + 1). \($0.element.name)    \($0.element.price)" }
            .joined(separator: "\n")

        let session = LanguageModelSession(instructions: """
            You classify lines from a restaurant or retail receipt. For each \
            numbered line, output 'item' if it is a specific purchased product \
            or service with its own individual price. Output 'skip' for anything \
            else: subtotals, discount subtotals, taxes, tip/gratuity suggestions, \
            service charges, timestamps, payment method lines, room charges, \
            discount lines, coupons, or any other receipt metadata. Return exactly \
            one label per line in the same order.
            """)

        guard let response = try? await session.respond(
            to: "Classify these \(candidates.count) receipt lines:\n\(lineList)",
            generating: ReceiptLineClassification.self
        ) else {
            return candidates
        }

        let labels = response.content.labels
        return candidates.enumerated().compactMap { i, candidate in
            guard i < labels.count else { return candidate }
            return labels[i].lowercased().trimmingCharacters(in: .whitespaces) == "item" ? candidate : nil
        }
    }

    private static func itemizeBillDeterministically(
        rows: [VisionLayoutService.LayoutRow],
        layoutText: String,
        totals: BillTotalsParser.Totals
    ) async throws -> ExtractedBill {
        // Fast deterministic pre-filter — catches obvious non-items without a
        // model call. The model filter below handles semantic edge cases.
        let skipPrefixes = [
            "subtotal", "sub total", "tax", "service", "gratuity", "tip",
            "total", "grand total", "amount due", "change", "cash",
            "credit", "visa", "mastercard", "amex", "balance due",
            "thank", "welcome", "order", "server", "table", "guests",
            "check #", "receipt", "date", "time",
            "disc",         // "Disc Sub Total", "Discount"
            "discount",
            "room",         // "Room Charge", "Room Number"
            "coupon", "promo", "reward", "military", "senior", "adjustment",
            "please", "print", "sign", "authorization", "approved",
            "payment", "card", "discover", "aid ",
        ]
        // Substring markers: a line containing any of these is a total-section row
        // regardless of what comes before it (e.g. "Disc Sub Total", "Your Subtotal").
        let totalSubstrings = ["subtotal", "sub total", "sub-total"]

        let candidates: [(name: String, quantity: String, price: String)] = rows.compactMap { row in
            guard !row.leftText.isEmpty, !row.rightText.isEmpty else { return nil }
            let nameLower = row.leftText.lowercased().trimmingCharacters(in: .whitespaces)

            // Prefix skip
            guard !skipPrefixes.contains(where: { nameLower.hasPrefix($0) }) else { return nil }
            // Substring skip (catches "Disc Sub Total", "Happy Hour Sub Total", etc.)
            guard !totalSubstrings.contains(where: { nameLower.contains($0) }) else { return nil }
            // Merged total line: dollar amount embedded in the name
            guard row.leftText.range(of: #"\$\d"#, options: .regularExpression) == nil else { return nil }
            // Timestamp in name: "3:03 PM", "6:03 PM", etc.
            guard row.leftText.range(of: #"^\d{1,2}:\d{2}"#, options: .regularExpression) == nil else { return nil }
            // Tip/percentage suggestion: "20% is", "15% tip", "18%", etc.
            guard row.leftText.range(of: #"^\d+(\.\d+)?\s*%"#, options: .regularExpression) == nil else { return nil }

            let price = AppCurrency.stripKnownSymbols(
                from: row.rightText.trimmingCharacters(in: .whitespaces)
            ).trimmingCharacters(in: .whitespaces)
            guard Double(price) != nil else { return nil }
            return (name: row.leftText.trimmingCharacters(in: .whitespacesAndNewlines),
                    quantity: "1",
                    price: price)
        }

        // Model classification — the semantic safety net. Classifies each candidate
        // as "item" or "skip" without being able to invent new entries.
        let finalItems = await filterCandidatesViaModel(candidates)

        // Vendor name: small model handles a single scalar from the top of
        // the receipt reliably.
        let vendor: String
        if !layoutText.isEmpty {
            let topLines = layoutText.components(separatedBy: "\n").prefix(6).joined(separator: "\n")
            let session = LanguageModelSession(instructions: "Extract the restaurant or store name from the top of this receipt text. Reply with only the business name, nothing else.")
            let resp = try? await session.respond(to: topLines)
            vendor = resp?.content.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        } else {
            vendor = ""
        }

        let unreadable = finalItems.isEmpty && !layoutText.isEmpty ? "1" : "0"
        return ExtractedBill.build(
            vendor: vendor,
            rawItems: finalItems,
            subtotal: totals.subtotal, tax: totals.tax,
            serviceCharge: totals.serviceCharge, total: totals.total,
            unreadableLineCount: unreadable)
    }

    // MARK: - Availability

    /// `SystemLanguageModel.availability` collapses to `.available` /
    /// `.unavailable(reason)`, but callers care about a real third state:
    /// a capable, enabled iPhone whose multi-GB model just hasn't finished
    /// downloading yet looks identical to a phone that can never run it if
    /// all you check is a Bool. This distinguishes "works here, not yet" from
    /// "will never work here" so the UI can say so instead of silently
    /// falling back to OCR-only extraction with no explanation.
    ///
    /// `.appleIntelligenceNotEnabled` gets its own case rather than being
    /// folded into a generic "not eligible" bucket, because it's a distinct
    /// "one-tap fix" state: a capable device where the user just hasn't
    /// flipped the system switch, as opposed to hardware/OS that can never
    /// run this at all. TODO.md item 6 surfaces this case with a prompt to
    /// turn Apple Intelligence on.
    enum ModelReadinessStatus {
        case ready
        /// Device is eligible and Apple Intelligence is on, but the
        /// on-device model itself isn't ready yet — in practice this means
        /// it's still downloading over Wi-Fi.
        case downloading
        /// Hardware/OS can never run the model here (or a future
        /// availability reason this file doesn't recognize yet, treated
        /// conservatively the same way). Nothing to offer — hide the option,
        /// exactly like before this case was split out.
        case deviceNotEligible
        /// The device COULD run the model — Apple Intelligence itself is
        /// just off system-wide. Unlike `deviceNotEligible`, this is worth
        /// surfacing with a prompt, since turning it on is a single Settings
        /// toggle away.
        case appleIntelligenceNotEnabled
    }

    /// The current readiness, distinguishing "downloading" from the two
    /// flavors of "not eligible" — see `ModelReadinessStatus`.
    static var readiness: ModelReadinessStatus {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .ready
        case .unavailable(.modelNotReady):
            return .downloading
        case .unavailable(.appleIntelligenceNotEnabled):
            return .appleIntelligenceNotEnabled
        case .unavailable:
            // Covers `.deviceNotEligible` and any reason this file doesn't
            // recognize yet — both mean "nothing to fix from here."
            return .deviceNotEligible
        @unknown default:
            // An availability case added after this file was written —
            // treat conservatively as "not eligible" (hide the option)
            // rather than claim readiness we can't back up.
            return .deviceNotEligible
        }
    }

    /// Whether the on-device model is usable right now (device eligible +
    /// Apple Intelligence enabled + model downloaded). Existing callers that
    /// only need a yes/no answer keep using this; UI that wants to explain
    /// *why not* should use `readiness` instead.
    static var isModelReady: Bool {
        if case .ready = readiness { return true }
        return false
    }

    private static func ensureModelAvailable() throws {
        switch SystemLanguageModel.default.availability {
        case .available:
            return
        case .unavailable(let reason):
            throw FoundationModelsError.modelUnavailable(String(describing: reason))
        @unknown default:
            throw FoundationModelsError.modelUnavailable("unknown status")
        }
    }

    // MARK: - PDF → image

    /// Longest edge, in pixels, of a rendered PDF page. ~200dpi on a US
    /// Letter page — comfortably enough for Vision to read 9pt invoice
    /// text, and small enough that the bitmap can't jetsam a share
    /// extension.
    private static let maxRenderedPageEdge: CGFloat = PDFRenderScale.targetLongEdge

    /// Renders one page of a PDF to JPEG data, sized so its longest edge is
    /// capped at `maxRenderedPageEdge` rather than a fixed multiplier of the
    /// page's point size. The previous implementation hand-rolled a "2x"
    /// scale but built `UIGraphicsImageRenderer` with no explicit format, so
    /// UIKit filled in the format's `scale` from the screen (3x on most
    /// current iPhones) and multiplied on top of that 2x — a US Letter page
    /// rasterized to ~17 megapixels and a ~70MB bitmap, which a share
    /// extension's ~120MB budget could not survive. Forcing `format.scale =
    /// 1` below and driving the pixel size from this cap instead fixes that
    /// at the source.
    static func renderPDFPage(_ data: Data, at index: Int) -> Data? {
        #if canImport(UIKit)
        guard let doc = PDFDocument(data: data), index >= 0, index < doc.pageCount,
              let page = doc.page(at: index) else { return nil }
        let pageRect = page.bounds(for: .mediaBox)
        let longEdge = max(pageRect.width, pageRect.height)
        guard longEdge > 0 else { return nil }
        // [1, 3]× toward 1600 px for a normal page, but never a bitmap over
        // 4 MP — a hostile page size can't exhaust memory. See PDFRenderScale.
        let scale = PDFRenderScale.scale(for: pageRect.size)
        let size = CGSize(width: pageRect.width * scale, height: pageRect.height * scale)

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            UIColor.white.set()
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: scale, y: -scale)
            page.draw(with: .mediaBox, to: ctx.cgContext)
        }
        // JPEG rather than PNG: a photographic scan compresses far smaller
        // as JPEG, and OCR accuracy is unaffected at this quality level —
        // the second large allocation `.pngData()` made on top of the
        // bitmap was itself part of what jetsammed the extension.
        return image.jpegData(compressionQuality: 0.85)
        #else
        return nil
        #endif
    }
}

// MARK: - On-device search query parsing

/// The structured search filter the on-device model produces. Uses a -1
/// sentinel for "no bound" rather than optionals, so it maps cleanly onto
/// `QueryParseResult` (which does use optionals) without depending on optional
/// support in guided generation.
@available(iOS 26.0, *)
@Generable
struct QueryFilterDraft {
    @Guide(description: "The business/vendor type the query is asking about, taken from the allowed list in the prompt. Empty string if the query mentions no business type — do not force one.")
    var vendorType: String

    @Guide(description: "Minimum amount if the query implies a lower bound (e.g. 'over 100', 'at least 50'). Use -1 if none.")
    var amountMin: Double

    @Guide(description: "Maximum amount if the query implies an upper bound (e.g. 'under 20', 'below 50'). Use -1 if none.")
    var amountMax: Double

    // The date half is a descriptor, not actual dates: the on-device model
    // doesn't know today's date and is poor at date arithmetic, so it names
    // the period and `SearchDateResolver` does the calendar work in Swift.
    @Guide(description: "The time period the query names, as one of the descriptor tokens listed in the instructions. Use \"none\" if the query names no time period.")
    var dateRangeKind: String

    @Guide(description: "Number of days for the last_n_days descriptor (e.g. '2 weeks ago' -> 14). Use -1 for every other descriptor.")
    var dateCount: Int

    @Guide(description: "Month number 1-12 for the named_month descriptor. Use -1 otherwise.")
    var dateMonth: Int

    @Guide(description: "Four-digit year for specific_year, or for named_month when the query states one. Use -1 otherwise.")
    var dateYear: Int
}

@available(iOS 26.0, *)
extension SemanticSearchService {
    /// Parses a free-form receipt search phrase into a structured filter,
    /// entirely on-device with Apple Intelligence — no API key. Mirrors the
    /// cloud parsers (`parseQueryViaClaude`/`Gemini`) but via guided generation.
    static func parseQueryOnDevice(_ text: String) async throws -> QueryParseResult {
        switch SystemLanguageModel.default.availability {
        case .available:
            break
        case .unavailable(let reason):
            throw FoundationModelsError.modelUnavailable(String(describing: reason))
        @unknown default:
            throw FoundationModelsError.modelUnavailable("unknown status")
        }

        let vocabulary = VendorTypeToken.allValidValues.joined(separator: ", ")
        let instructions = """
        You turn a natural-language receipt search phrase into a structured \
        filter. Allowed vendor-type tokens: \(vocabulary). Map any mentioned \
        business type onto the closest token; leave it empty if none is \
        mentioned. Never invent tokens.

        "other" is one of those tokens because it is a real business \
        category — a business that fits none of the other listed types. It \
        does NOT mean "unspecified" or "any". If the query names no business \
        type at all, vendorType must be EMPTY, never "other". Examples: \
        "anything from 2 weeks ago" -> vendorType empty, NOT "other". \
        "receipts over 50" -> vendorType empty. "the notary place" -> \
        vendorType "other".

        Amount bounds are usually one-sided, not an exact range. "Over X", \
        "more than X", "above X", and "at least X" mean amountMin = X and \
        amountMax = -1 — do NOT also set amountMax to X. "Under X", "below \
        X", and "less than X" mean amountMax = X and amountMin = -1 — do NOT \
        also set amountMin to X. Only set both amountMin and amountMax when \
        the query describes a closed range, such as "between X and Y" or \
        "from X to Y". Always convert spelled-out number words to digits \
        before using them (e.g. "hundred" -> 100, "fifty" -> 50, "two \
        hundred" -> 200). Examples: "over hundred dollars" -> amountMin \
        100, amountMax -1. "under fifty" -> amountMax 50, amountMin -1. \
        "between 20 and 40" -> amountMin 20, amountMax 40.

        \(SearchDateResolver.promptGuidance) Use -1 for date_count, \
        date_month, and date_year wherever the descriptor does not need \
        them, and put the descriptor token in dateRangeKind, the day count \
        in dateCount, the month number in dateMonth, and the year in \
        dateYear.
        """
        let prompt = "Parse this receipt search query: \"\(text)\""

        let session = LanguageModelSession(instructions: instructions)
        let draft: QueryFilterDraft
        do {
            draft = try await session.respond(to: prompt, generating: QueryFilterDraft.self).content
        } catch {
            throw SemanticSearchError.parsing(error.localizedDescription)
        }

        // An invented descriptor token used to be coerced straight to `.none`
        // here, which silently deleted the date half of the query and handed
        // back a full, unfiltered history wearing a filter chip. The token is
        // carried up instead so `SemanticSearchService.finalize` can decide —
        // it has the query text, and a deterministic reading of it, which
        // this function does not.
        let token = SearchDateResolver.kind(forToken: draft.dateRangeKind)
        let descriptor = QueryDateDescriptor(
            kind: token.kind,
            count: draft.dateCount > 0 ? draft.dateCount : nil,
            month: draft.dateMonth > 0 ? draft.dateMonth : nil,
            year: draft.dateYear > 0 ? draft.dateYear : nil)
        let dates = SearchDateResolver.resolve(descriptor)

        return QueryParseResult(
            vendorType: VendorTypeToken.resolve(draft.vendorType),
            amountMin: draft.amountMin < 0 ? nil : draft.amountMin,
            amountMax: draft.amountMax < 0 ? nil : draft.amountMax,
            dateFrom: dates?.from, dateTo: dates?.to,
            unrecognizedDateToken: token.unrecognized)
    }
}

// MARK: - On-device vendor-type classification ("Classify Untyped Receipts")

/// One type per vendor, same order as the input list — mirrors the cloud
/// providers' `vendor_types` array in `VendorTypeClassificationService`.
@available(iOS 26.0, *)
@Generable
struct VendorClassificationDraft {
    @Guide(description: "One vendor-type token per vendor, in the same order as the numbered list, from the allowed list given in the instructions.")
    var vendorTypes: [String]
}

@available(iOS 26.0, *)
extension VendorTypeClassificationService {
    /// On-device counterpart to `classify(vendorNames:)`'s cloud paths — used
    /// instead of silently sending vendor names to a cloud provider when
    /// Apple On-Device is selected (or Offline Mode requires it).
    static func classifyOnDevice(_ vendorNames: [String]) async throws -> [String: String] {
        switch SystemLanguageModel.default.availability {
        case .available:
            break
        case .unavailable(let reason):
            throw FoundationModelsError.modelUnavailable(String(describing: reason))
        @unknown default:
            throw FoundationModelsError.modelUnavailable("unknown status")
        }

        let vocabulary = VendorTypeToken.allValidValues.joined(separator: ", ")
        let instructions = """
        You classify business names by type. Allowed vendor-type tokens: \
        \(vocabulary). Map each name onto the closest token based on what the \
        name itself suggests; use "other" only if truly nothing fits. Never \
        invent new tokens. Return exactly one token per name, in the same order \
        as the numbered list.
        """

        let session = LanguageModelSession(instructions: instructions)
        let draft: VendorClassificationDraft
        do {
            draft = try await session.respond(to: prompt(for: vendorNames), generating: VendorClassificationDraft.self).content
        } catch {
            throw VendorTypeClassificationError.api(error.localizedDescription)
        }

        return zip(vendorNames, with: draft.vendorTypes)
    }
}

#endif
