import Foundation

/// "Re-process" on a saved receipt: read its photo a second time, on this
/// iPhone, and offer only the fields that came out different. Nothing is
/// changed until the user picks what to use (`LookAgainSheet`).
///
/// The second read is deliberately not a repeat of the first:
/// - Apple's on-device model is asked a narrower question — pick the total
///   from the amounts actually printed (`FoundationModelsService.lookAgain`);
/// - without Apple Intelligence, the receipt's printed text alone decides
///   (labelled Total line, top-of-receipt name, printed date);
/// - either way, the answer passes the same checks as a scan
///   (`ExtractedReceipt.build`), and a date is only offered if it's printed.
///
/// Never uses a cloud provider, whatever is set up in Settings.
struct LookAgainProposal: Equatable {
    enum Field: String, CaseIterable, Identifiable {
        case vendor, amount, date, currency, type
        var id: String { rawValue }
        var title: String {
            switch self {
            case .vendor: return "Vendor"
            case .amount: return "Amount"
            case .date: return "Date"
            case .currency: return "Currency"
            case .type: return "Type"
            }
        }
    }

    struct Change: Equatable, Identifiable {
        let field: Field
        /// Stored form: vendor name, "309.95", "2026-11-20", "INR".
        let old: String
        let new: String
        var id: Field { field }
    }

    var changes: [Change] = []
    /// The checks' doubt about the new reading, if any — shown so a
    /// shaky second read isn't taken on faith.
    var doubt: String = ""
    /// False when Apple Intelligence wasn't available and only the
    /// printed text was used.
    var usedAppleModel = false
    /// Why Apple Intelligence wasn't used, in words for the sheet — nil
    /// when it was. Never an error: the printed-text read still runs.
    var modelNote: String?

    static let printedTextOnly = "so this used the receipt's printed text instead."

    /// The fields where `extracted` differs from `entry`, offering only
    /// values the receipt backs up.
    static func changes(from entry: HistoryEntry, to extracted: ExtractedReceipt,
                        printedDates: [String]) -> [Change] {
        var result: [Change] = []

        let newVendor = extracted.vendor.trimmingCharacters(in: .whitespacesAndNewlines)
        if !newVendor.isEmpty, newVendor.caseInsensitiveCompare(entry.vendor) != .orderedSame {
            result.append(Change(field: .vendor, old: entry.vendor, new: newVendor))
        }

        if let newValue = Double(extracted.amount), newValue > 0,
           newValue != entry.amountValue {
            result.append(Change(field: .amount, old: entry.amount, new: String(format: "%.2f", newValue)))
        }

        // `build` falls back to today when no date is found; only a date
        // that's actually printed is worth offering.
        if printedDates.contains(extracted.workDate), extracted.workDate != entry.workDate {
            result.append(Change(field: .date, old: entry.workDate, new: extracted.workDate))
        }

        let oldCurrency = entry.displayCurrencyCode()
        if !extracted.currency.isEmpty, extracted.currency != oldCurrency,
           extracted.currencyIsPrinted || entry.currencyGuessed {
            result.append(Change(field: .currency, old: oldCurrency, new: extracted.currency))
        }

        // Only fills a missing type ("Kailas Hotels" → restaurant); a type
        // the user chose is theirs.
        if entry.vendorType.isEmpty, !extracted.vendorType.isEmpty {
            result.append(Change(field: .type, old: "", new: extracted.vendorType))
        }
        return result
    }
}

enum LookAgainService {
    enum Outcome: Equatable {
        case proposal(LookAgainProposal)
        /// No photo, or no text could be read from it.
        case unreadable
    }

    static func lookAgain(at entry: HistoryEntry, categoryContext: String) async -> Outcome {
        guard !SubmissionPipeline.isPlaceholderLabel(entry.receiptLink),
              let url = LocalReceiptStore.existingFileURL(category: entry.category, filename: entry.receiptLink)
        else { return .unreadable }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        let isPDF = url.pathExtension.lowercased() == "pdf"
        let text = await ReceiptFieldCandidates.readText(data: data, isPDF: isPDF)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unreadable }
        let layout = await ReceiptFieldCandidates.layoutText(data: data, isPDF: isPDF, flat: text)

        let candidates = ReceiptFieldCandidates(text: text, layoutText: layout)
        var proposal = LookAgainProposal()
        var extracted: ExtractedReceipt?

        proposal.modelNote = "This iPhone can't run Apple Intelligence, \(LookAgainProposal.printedTextOnly)"
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            switch FoundationModelsService.readiness {
            case .ready:
                extracted = try? await FoundationModelsService().lookAgain(
                    ocrText: text, printedAmounts: candidates.amounts, categoryContext: categoryContext,
                    layoutText: layout)
                proposal.usedAppleModel = extracted != nil
                proposal.modelNote = extracted != nil ? nil
                    : "Apple Intelligence couldn't answer this time, \(LookAgainProposal.printedTextOnly)"
            case .appleIntelligenceNotEnabled:
                proposal.modelNote = "Apple Intelligence is off, \(LookAgainProposal.printedTextOnly) For a smarter second read, turn it on in Settings → Apple Intelligence & Siri."
            case .downloading:
                proposal.modelNote = "Apple Intelligence is still downloading, \(LookAgainProposal.printedTextOnly) Try again once it's ready."
            case .deviceNotEligible:
                break
            }
        }
        #endif

        let result = extracted ?? printedTextReading(text, candidates: candidates, layoutText: layout)
        let dayFirst = ReceiptCountryProfile.detect(in: text) != nil
        let printed = ReceiptDateDetector.dates(in: text, dayFirst: dayFirst).map(Self.dayString)
        proposal.changes = LookAgainProposal.changes(from: entry, to: result, printedDates: printed)
        if result.needsReview { proposal.doubt = result.reviewReason }
        return .proposal(proposal)
    }

    /// No model: the receipt's own text, through the same checks.
    static func printedTextReading(_ text: String, candidates: ReceiptFieldCandidates,
                                   layoutText: String? = nil) -> ExtractedReceipt {
        ExtractedReceipt.build(
            vendor: candidates.vendors.first ?? "",
            rawWorkDate: candidates.dates.first ?? "",
            // The candidates already put a country's payable figure first.
            amount: candidates.amounts.first?.value ?? ManualEntryOCRPrefill.likelyGrandTotal(in: text) ?? "",
            comments: "", rawVendorType: "",
            modelReportedLowConfidence: false, modelReason: "",
            sourceText: text, layoutText: layoutText)
    }

    /// Saves the chosen changes the same way Edit does.
    @discardableResult
    static func apply(_ changes: [LookAgainProposal.Change], to entry: HistoryEntry) throws -> HistoryEntry {
        func value(_ field: LookAgainProposal.Field, else current: String) -> String {
            changes.first(where: { $0.field == field })?.new ?? current
        }
        let comments = LocalReceiptStore.comments(
            category: entry.category, vendor: entry.vendor, workDate: entry.workDate,
            amount: entry.amount, receiptFilename: entry.receiptLink)
        let newCurrency = changes.first(where: { $0.field == .currency })?.new
        let newType = changes.first(where: { $0.field == .type })?.new
        return try SubmissionPipeline.updateEntry(
            old: entry, newCategory: entry.category,
            newVendor: value(.vendor, else: entry.vendor),
            newWorkDate: value(.date, else: entry.workDate),
            newAmount: value(.amount, else: entry.amount),
            newComments: comments,
            newVendorType: newType,
            newCurrencyCode: newCurrency)
    }

    private static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = AppConstants.sheetDateFormat
        return formatter.string(from: date)
    }
}
