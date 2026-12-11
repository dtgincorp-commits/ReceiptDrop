import Foundation

/// Thrown by `SubmissionPipeline` when a receipt looks like one already
/// recorded — callers should treat this as "nothing to do" rather than a
/// failure to retry.
enum SubmissionError: LocalizedError {
    /// How sure we are, which is not a detail. An identical file is proof;
    /// matching fields is a guess that a repeat coffee order or a flat fee
    /// charged twice can trip. The UI told the user "matches this category,
    /// date, and amount" for both cases, which was untrue half the time —
    /// and gave the weaker reason for the stronger evidence.
    enum Certainty: Equatable {
        /// Byte-for-byte the same file (`ReceiptFileHash`). Not a guess.
        case identicalFile
        /// Same category, date and amount. Vendor is not compared, so this
        /// has a real false-positive rate.
        case matchingFields
        /// Matching fields, and both receipts show this same payment
        /// reference (`PaymentReference`) — the same payment, not a guess.
        case samePaymentReference(String)
    }

    case duplicate(HistoryEntry, Certainty)

    var errorDescription: String? {
        switch self {
        case .duplicate(let entry, _):
            let vendor = entry.vendor.isEmpty ? "this vendor" : entry.vendor
            return "Already submitted as \(vendor) on \(entry.workDate) for $\(entry.amount)."
        }
    }
}

/// The end-to-end submission: Claude extraction → local save → history entry.
/// Lives in Shared so the share extension runs it for new submissions and the
/// main app reuses it for retries.
///
/// On success it records a `HistoryEntry` and returns it. On failure it throws;
/// callers decide whether to queue the bytes for retry (the extension does).
/// Throws `SubmissionError.duplicate` instead of saving again if a history
/// entry with the same category/date/amount already exists — repeated OCR
/// noise in the vendor name (or a slightly re-encoded image) shouldn't create
/// duplicate files and CSV rows for what's clearly the same receipt.
struct SubmissionPipeline {
    /// Written to the CSV's Receipt_File column (and HistoryEntry.receiptLink)
    /// for entries with no scanned file — lets the row explain itself instead
    /// of just being blank.
    static let manualEntryLabel = "Manual Data Entry"

    /// Same idea as `manualEntryLabel`, for entries submitted via the Live
    /// Text scanner (VisionKit's `DataScannerViewController`) — recognized
    /// text only, no photo was ever taken.
    static let scannedTextLabel = "Scanned Text"

    /// True for either placeholder — used by the UI to know there's no file
    /// to preview.
    static func isPlaceholderLabel(_ label: String) -> Bool {
        label == manualEntryLabel || label == scannedTextLabel
    }

    /// The category/date/amount duplicate check, settled by payment
    /// reference where the receipts carry one. Returns nil when nothing
    /// matches, or when every match is provably a different payment (both
    /// show references, none shared) — two same-day $50 Zelle payments to
    /// different people are not a duplicate. A shared reference upgrades
    /// the guess to `.samePaymentReference`; with no reference to compare,
    /// it stays the `.matchingFields` guess it always was.
    ///
    /// `newReferences` is only called when something already matches, so
    /// the new receipt is OCR'd only for a suspected duplicate — never on
    /// an ordinary save.
    static func fieldMatchDuplicate(category: String, workDate: String, amount: String,
                                    newReferences: () async -> Set<String>)
        async -> (HistoryEntry, SubmissionError.Certainty)? {
        let matches = SubmissionStore.loadHistory().filter {
            $0.category == category && $0.workDate == workDate
                && DuplicateDetectionService.sameAmount($0.amount, amount)
        }
        guard let first = matches.first else { return nil }
        let incoming = await newReferences()
        guard !incoming.isEmpty else { return (first, .matchingFields) }

        var undecided: HistoryEntry?
        for existing in matches {
            switch PaymentReference.compare(incoming, await PaymentReference.read(for: existing)) {
            case .samePayment(let reference): return (existing, .samePaymentReference(reference))
            case .unknown: undecided = undecided ?? existing
            case .differentPayments: continue
            }
        }
        return undecided.map { ($0, .matchingFields) }
    }

    /// Stages reported to the UI so it can show progress.
    enum Stage {
        case reading
        case saving

        var statusText: String {
            switch self {
            case .reading: return "Reading receipt…"
            case .saving: return "Saving…"
            }
        }
    }

    /// Runs the pipeline. `onStage` is invoked on the main actor before each
    /// stage so the caller can drive a progress label.
    ///
    /// `forcedProvider`, when set, bypasses the persisted
    /// `ExtractionSettings.provider`/`assertProviderAllowed()` for this one
    /// call only and extracts with the given provider instead — used by
    /// `ReceiptSubmitView`'s "Use Apple Intelligence" offline fallback,
    /// which needs to retry through the on-device model without touching the
    /// user's actually-configured (and shared, App-Group-persisted) provider
    /// setting. Leave nil for the normal path.
    ///
    /// `allowDuplicate`, when true, skips the category/date/amount match
    /// below entirely. The match has a real false-positive risk — it
    /// doesn't compare vendor, so two genuine receipts (a repeat coffee
    /// order, a flat fee charged twice) on the same day for the same total
    /// look identical to it. Every caller defaults this to false; the only
    /// place it's ever passed `true` is `ReceiptSubmitView`'s "Save Anyway"
    /// button, offered once a duplicate has already been shown to the user
    /// and they've explicitly said this one is real.
    @discardableResult
    func run(data: Data,
             kind: ReceiptKind,
             category: String,
             forcedProvider: ExtractionProvider? = nil,
             allowDuplicate: Bool = false,
             saveLikelyDuplicates: Bool = false,
             onStage: @MainActor (Stage) -> Void = { _ in }) async throws -> HistoryEntry {
        // Every filed receipt passes through here, whatever route it came
        // in by, which makes this the one place that reliably knows what
        // the user actually files under — see LastUsedCategoryStore, which
        // the share extension reads so it can park a receipt without
        // having any UI to ask in.
        LastUsedCategoryStore.record(category)

        await onStage(.reading)

        // Content-identity check FIRST, before extraction even runs — the
        // actual fix for the Noom regression that motivated this field: two
        // scans of the same no-printed-date Noom receipt each got
        // "defaulted to today" 36 days apart, and every existing signal
        // here (category/date/amount) is AI-extracted, so the fabricated
        // dates disagreed and nothing caught it. A file's hash doesn't care
        // what any model reads off it — the same bytes always hash the
        // same. Checking it before `extractWithFallback` also means a
        // re-shared screenshot gets rejected for free instead of costing a
        // full Claude/Azure round-trip first.
        let fileHash = ReceiptFileHash.hashOfStoredRepresentation(of: data, kind: kind)
        if !allowDuplicate, let existing = SubmissionStore.loadHistory().first(where: {
            !$0.fileHash.isEmpty && $0.fileHash == fileHash
        }) {
            throw SubmissionError.duplicate(existing, .identicalFile)
        }

        let categoryContext = CategoryStore.shared.description(for: category)
        let extracted = try await Self.extractWithFallback(data: data, kind: kind, categoryContext: categoryContext, forcedProvider: forcedProvider)

        // The original signal, kept alongside the hash check above rather
        // than replaced by it — this one catches a re-PHOTOGRAPHED receipt
        // (same physical paper, different bytes each time a camera shoots
        // it), which the hash can never see since it only ever compares
        // bytes. The hash is strictly an earlier, additional signal; nothing
        // this used to catch stops being caught.
        if !allowDuplicate, let (existing, certainty) = await Self.fieldMatchDuplicate(
            category: category, workDate: extracted.workDate, amount: extracted.amount,
            newReferences: { await PaymentReference.read(from: data, kind: kind) }) {
            // `saveLikelyDuplicates`: paths with no one to ask (batch share,
            // Save for Later) used to drop the receipt on this guess, losing
            // a genuine second $5.00 parking receipt the same day. The guess
            // is saved instead and surfaces in the Receipts screen's
            // possible-duplicates group; proof (same payment reference)
            // still refuses, like an identical file above.
            if !(saveLikelyDuplicates && certainty == .matchingFields) {
                throw SubmissionError.duplicate(existing, certainty)
            }
        }

        await onStage(.saving)
        let filename = try LocalReceiptStore.save(data: data, category: category, kind: kind)
        let decision = TravelCurrency.decide(for: extracted)
        let currency = decision.code
        try LocalReceiptStore.appendLog(
            vendor: extracted.vendor, workDate: extracted.workDate, amount: extracted.amount,
            comments: extracted.comments, receiptFilename: filename, category: category,
            currency: currency)

        let entry = HistoryEntry(
            category: category,
            vendor: extracted.vendor,
            workDate: extracted.workDate,
            amount: extracted.amount,
            receiptLink: filename,
            timestamp: Date(),
            verificationStatus: extracted.needsReview ? .needsReview : .none,
            reviewReason: extracted.reviewReason,
            vendorType: extracted.vendorType,
            fileHash: fileHash,
            currencyCode: currency,
            currencyGuessed: decision.guessed)
        SubmissionStore.appendHistory(entry)
        return entry
    }

    /// Runs extraction using the currently-selected provider/mode. In
    /// "On-Device OCR Text" mode, images are OCR'd on-device first (free,
    /// no network) and only the recognized text goes to the AI provider —
    /// but if the OCR text is suspiciously short (camera caught nothing
    /// useful) or the resulting extraction comes back flagged `needsReview`,
    /// this automatically retries once with the full image, keeping whichever
    /// result that retry produces. PDFs and "Full Image" mode always send the
    /// full file, unaffected by this fallback.
    ///
    /// `forcedProvider`, when set, resolves the extractor from that provider
    /// instead of `ExtractionSettings.currentExtractor()` — a one-shot
    /// override made by the caller rather than the ambient setting. The
    /// Offline-mode guard still runs against whichever provider is actually
    /// about to be used (the forced one when set, the persisted one
    /// otherwise) via the provider-parameterized `assertProviderAllowed(_:)`
    /// — Offline mode is a user-facing privacy commitment ("nothing leaves
    /// the phone"), and `forcedProvider` accepts any `ExtractionProvider`, so
    /// the check has to hold for whatever's effectively selected rather than
    /// trusting every future caller to only ever force `.appleOnDevice`.
    /// Internal rather than private so `ExtractionEvalHarness` can score the
    /// real extraction path — OCR-first attempt, needs-review retry on the
    /// full image, provider dispatch and all — rather than a reimplementation
    /// of it that could drift. Everything `run` does around this (duplicate
    /// checks, file save, CSV append, history) is deliberately not reachable
    /// from there: an eval must never write a receipt.
    #if DEBUG
    /// See `extractWithFallback`. Tests only.
    static var testExtractor: ReceiptExtractor?
    #endif

    static func extractWithFallback(data: Data, kind: ReceiptKind, categoryContext: String,
                                              forcedProvider: ExtractionProvider? = nil) async throws -> ExtractedReceipt {
        #if DEBUG
        // Tests drive the whole capture → read → save flow with a stand-in
        // reader, without Apple Intelligence or a network. Compiled out of
        // release builds.
        if let stub = testExtractor {
            return try await stub.extract(data: data, kind: kind, categoryContext: categoryContext)
        }
        #endif
        let effectiveProvider = forcedProvider ?? ExtractionSettings.provider
        try ExtractionSettings.assertProviderAllowed(effectiveProvider)
        let extractor = ExtractionSettings.extractor(for: effectiveProvider)
        guard kind == .image, ExtractionSettings.mode == .onDeviceOCR else {
            return try await extractor.extract(data: data, kind: kind, categoryContext: categoryContext)
        }

        let ocrText = (try? await VisionOCRService.recognizeText(in: data)) ?? ""
        guard ocrText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20 else {
            return try await extractor.extract(data: data, kind: kind, categoryContext: categoryContext)
        }

        let fromText = try await extractor.extract(ocrText: ocrText, categoryContext: categoryContext)
        guard fromText.needsReview else { return fromText }

        // The retry is only worth making against a provider that will
        // actually look at the image. Apple On-Device is text-only — its
        // extract(data:) runs Vision OCR and re-enters this same text path —
        // so retrying there is not a second, better-informed attempt. It is
        // the identical attempt with a fresh random sample, and the code
        // below used to keep that sample unconditionally, discarding the
        // first result for no reason. The same photo of one card slip
        // produced $187.91, then $46.94, then $102.31 on consecutive scans;
        // this is where the dice were being rolled twice and the second roll
        // kept.
        guard effectiveProvider.seesTheImage else { return fromText }

        // Keep the retry only if it is actually better. "Second attempt" is
        // not a synonym for "more correct": if the image pass comes back
        // flagged and the text pass was too, there is nothing to choose
        // between them, and preferring the newer one is arbitrary. Prefer an
        // unflagged result; otherwise stay with what we had.
        guard let fromImage = try? await extractor.extract(
            data: data, kind: kind, categoryContext: categoryContext) else { return fromText }
        return fromImage.needsReview ? fromText : fromImage
    }

    /// Records a receipt with no photo/PDF attached — the user typed the
    /// details in by hand. Same duplicate check and CSV/history bookkeeping
    /// as `run`, just skipping Claude extraction and the file save.
    /// `allowDuplicate` — see `run(allowDuplicate:)` above; same bypass,
    /// same default, same "only from an explicit Save Anyway" contract.
    @discardableResult
    static func recordManualEntry(vendor: String, workDate: String, amount: String,
                                  comments: String, category: String,
                                  allowDuplicate: Bool = false) throws -> HistoryEntry {
        if !allowDuplicate, let existing = SubmissionStore.loadHistory().first(where: {
            $0.category == category && $0.workDate == workDate
                && DuplicateDetectionService.sameAmount($0.amount, amount)
        }) {
            throw SubmissionError.duplicate(existing, .matchingFields)
        }

        // Typed by hand next to the setting's symbol, so it's in that
        // currency.
        let currency = Self.stampedCurrency("")
        try LocalReceiptStore.appendLog(
            vendor: vendor, workDate: workDate, amount: amount,
            comments: comments, receiptFilename: Self.manualEntryLabel, category: category,
            currency: currency)

        let entry = HistoryEntry(
            category: category, vendor: vendor, workDate: workDate, amount: amount,
            receiptLink: Self.manualEntryLabel, timestamp: Date(),
            verificationStatus: .verified, currencyCode: currency)
        SubmissionStore.appendHistory(entry)
        return entry
    }

    /// Saves a receipt without running AI extraction — used when no AI
    /// provider is configured (see `ExtractionSettings.aiConfigured`). Unlike
    /// `recordManualEntry`, the photo/PDF itself is still saved; only the
    /// extraction step is skipped, since the user supplies vendor/date/amount
    /// by hand instead. Same duplicate check and CSV/history shape as `run`,
    /// so a receipt saved this way is indistinguishable from an AI-read one
    /// once an AI provider is connected later — nothing to migrate.
    ///
    /// `needsReview`/`reviewReason` let the caller flag an entry it saved
    /// with a placeholder value instead of blocking the save entirely — e.g.
    /// `ReceiptSubmitView.submitManually` filling in "Unknown Vendor" when
    /// OCR prefill couldn't confidently guess one. Defaults preserve the
    /// original behavior (a hand-typed entry is `.verified` — a human already
    /// looked at every field before tapping Submit) for the one other case
    /// that matters: everything really was filled in by hand.
    /// `allowDuplicate` — see `run(allowDuplicate:)` above; same bypass,
    /// same default, same "only from an explicit Save Anyway" contract.
    @discardableResult
    static func saveWithoutExtraction(data: Data, kind: ReceiptKind, category: String,
                                       vendor: String, workDate: String, amount: String,
                                       comments: String,
                                       needsReview: Bool = false, reviewReason: String = "",
                                       allowDuplicate: Bool = false) throws -> HistoryEntry {
        // Same hash-first check as `run` — see the reasoning there. This
        // path also has real file bytes to hash (unlike `recordManualEntry`,
        // which never has a file at all), so it gets the identical earlier,
        // additional signal ahead of the existing category/date/amount check.
        let fileHash = ReceiptFileHash.hashOfStoredRepresentation(of: data, kind: kind)
        if !allowDuplicate, let existing = SubmissionStore.loadHistory().first(where: {
            !$0.fileHash.isEmpty && $0.fileHash == fileHash
        }) {
            throw SubmissionError.duplicate(existing, .identicalFile)
        }
        if !allowDuplicate, let existing = SubmissionStore.loadHistory().first(where: {
            $0.category == category && $0.workDate == workDate
                && DuplicateDetectionService.sameAmount($0.amount, amount)
        }) {
            throw SubmissionError.duplicate(existing, .matchingFields)
        }

        let filename = try LocalReceiptStore.save(data: data, category: category, kind: kind)
        // Same as `recordManualEntry`: the amount was typed by hand.
        let currency = Self.stampedCurrency("")
        try LocalReceiptStore.appendLog(
            vendor: vendor, workDate: workDate, amount: amount,
            comments: comments, receiptFilename: filename, category: category,
            currency: currency)

        let entry = HistoryEntry(
            category: category, vendor: vendor, workDate: workDate, amount: amount,
            receiptLink: filename, timestamp: Date(),
            verificationStatus: needsReview ? .needsReview : .verified,
            reviewReason: reviewReason, fileHash: fileHash, currencyCode: currency)
        SubmissionStore.appendHistory(entry)
        return entry
    }

    /// Records a receipt read via the Live Text scanner — Claude reads text
    /// already recognized on-device (VisionKit), and no photo is saved, same
    /// as `recordManualEntry` but auto-filled by Claude instead of typed in.
    /// `allowDuplicate` — see `run(allowDuplicate:)` above; same bypass,
    /// same default, same "only from an explicit Save Anyway" contract.
    @discardableResult
    func runTextOnly(ocrText: String, category: String,
                     allowDuplicate: Bool = false,
                     onStage: @MainActor (Stage) -> Void = { _ in }) async throws -> HistoryEntry {
        await onStage(.reading)
        try ExtractionSettings.assertProviderAllowed()
        let categoryContext = CategoryStore.shared.description(for: category)
        let extracted = try await ExtractionSettings.currentExtractor().extract(ocrText: ocrText, categoryContext: categoryContext)

        if !allowDuplicate, let (existing, certainty) = await Self.fieldMatchDuplicate(
            category: category, workDate: extracted.workDate, amount: extracted.amount,
            newReferences: { PaymentReference.find(in: ocrText) }) {
            throw SubmissionError.duplicate(existing, certainty)
        }

        let decision = TravelCurrency.decide(for: extracted)
        let currency = decision.code
        try LocalReceiptStore.appendLog(
            vendor: extracted.vendor, workDate: extracted.workDate, amount: extracted.amount,
            comments: extracted.comments, receiptFilename: Self.scannedTextLabel, category: category,
            currency: currency)

        let entry = HistoryEntry(
            category: category, vendor: extracted.vendor, workDate: extracted.workDate,
            amount: extracted.amount, receiptLink: Self.scannedTextLabel, timestamp: Date(),
            verificationStatus: extracted.needsReview ? .needsReview : .none,
            reviewReason: extracted.reviewReason, vendorType: extracted.vendorType,
            currencyCode: currency, currencyGuessed: decision.guessed)
        SubmissionStore.appendHistory(entry)
        return entry
    }

    /// Edits an existing entry in place: rewrites the History entry and its
    /// CSV row with the new field values, and reconciles the underlying file:
    /// a new photo replaces the old one, a category change with no new photo
    /// moves the existing file to the new category's folder, and otherwise
    /// the file (or lack of one, for manual/scanned-text entries) is left as-is.
    @discardableResult
    static func updateEntry(old: HistoryEntry,
                           newCategory: String, newVendor: String, newWorkDate: String,
                           newAmount: String, newComments: String,
                           newVendorType: String? = nil,
                           newNote: String? = nil,
                           newCurrencyCode: String? = nil,
                           newConvertedAmount: String? = nil,
                           newPhoto: (data: Data, kind: ReceiptKind)? = nil,
                           deletePhoto: Bool = false,
                           newExtraPhotos: [(data: Data, kind: ReceiptKind)] = [],
                           removedExtraFiles: [String] = []) throws -> HistoryEntry {
        var finalFilename = old.receiptLink

        if let newPhoto {
            finalFilename = try LocalReceiptStore.save(data: newPhoto.data, category: newCategory, kind: newPhoto.kind)
            if !isPlaceholderLabel(old.receiptLink),
               let oldURL = LocalReceiptStore.existingFileURL(category: old.category, filename: old.receiptLink) {
                try? FileManager.default.removeItem(at: oldURL)
            }
        } else if deletePhoto {
            // Same placeholder a manually-entered receipt gets — the row
            // still reads correctly (vendor/date/amount stand on their own),
            // it just has no photo backing it, same as if it had been typed
            // in rather than scanned.
            if !isPlaceholderLabel(old.receiptLink),
               let oldURL = LocalReceiptStore.existingFileURL(category: old.category, filename: old.receiptLink) {
                try? FileManager.default.removeItem(at: oldURL)
            }
            finalFilename = Self.manualEntryLabel
        } else if !isPlaceholderLabel(old.receiptLink), old.category != newCategory {
            try LocalReceiptStore.moveFile(filename: old.receiptLink, from: old.category, to: newCategory)
        }

        // Extra attachments: drop removed ones, move survivors if the
        // category changed, then save any newly-added photos into place.
        var remainingExtras: [String] = []
        for filename in old.extraFiles {
            if removedExtraFiles.contains(filename) {
                if let url = LocalReceiptStore.existingFileURL(category: old.category, filename: filename) {
                    try? FileManager.default.removeItem(at: url)
                }
                continue
            }
            if old.category != newCategory {
                try LocalReceiptStore.moveFile(filename: filename, from: old.category, to: newCategory)
            }
            remainingExtras.append(filename)
        }
        for extraPhoto in newExtraPhotos {
            let filename = try LocalReceiptStore.save(data: extraPhoto.data, category: newCategory, kind: extraPhoto.kind)
            remainingExtras.append(filename)
        }

        try LocalReceiptStore.removeRow(
            category: old.category, vendor: old.vendor, workDate: old.workDate,
            amount: old.amount, receiptFilename: old.receiptLink)
        // nil (category rename/merge, the submit-time prompts) keeps the
        // receipt's own — still empty for one saved before currencies were.
        let currency = newCurrencyCode ?? old.currencyCode
        let conversion = Self.conversionAfterEdit(
            old: old, newAmount: newAmount, newWorkDate: newWorkDate, newCurrency: currency,
            typedConvertedAmount: newConvertedAmount)
        try LocalReceiptStore.appendLog(
            vendor: newVendor, workDate: newWorkDate, amount: newAmount, comments: newComments,
            receiptFilename: finalFilename, category: newCategory,
            scannedDate: LocalReceiptStore.dateString(old.timestamp), currency: currency,
            convertedAmount: conversion.amount, convertedCode: conversion.code,
            exchangeRate: conversion.rate, rateDate: conversion.rateDate)

        // If the vendor name changed and the caller didn't explicitly pick a
        // new type (i.e. the Type picker was left showing the old value),
        // the stored type is now stale — clear it so it gets picked up by
        // the next "Classify Untyped Receipts" run rather than silently
        // keeping a type that belonged to the old vendor name.
        let vendorChanged = newVendor != old.vendor
        let resolvedVendorType: String
        if let newVendorType {
            resolvedVendorType = (vendorChanged && newVendorType == old.vendorType) ? "" : newVendorType
        } else {
            resolvedVendorType = vendorChanged ? "" : old.vendorType
        }

        // A human just reviewed and saved this entry through Edit — clears
        // any HITL flag and marks it permanently verified, regardless of
        // whether it was flagged going in.
        var updated = HistoryEntry(
            id: old.id, category: newCategory, vendor: newVendor, workDate: newWorkDate,
            amount: newAmount, receiptLink: finalFilename, timestamp: old.timestamp,
            verificationStatus: .verified, extraFiles: remainingExtras, vendorType: resolvedVendorType,
            // nil (category rename/merge, the submit-time prompts) keeps it.
            note: newNote ?? old.note, currencyCode: currency,
            // Choosing a currency in Edit settles it; a rename or merge
            // (nil) leaves a guess a guess.
            currencyGuessed: newCurrencyCode == nil && old.currencyGuessed)
        updated.convertedAmount = conversion.amount
        updated.convertedCode = conversion.code
        updated.convertedIsActual = conversion.isActual
        updated.exchangeRate = conversion.rate
        updated.rateDate = conversion.rateDate
        SubmissionStore.updateHistory(updated)
        return updated
    }

    /// What an edited receipt's conversion becomes. A typed amount is the
    /// user's own (the card charge) and wins; a non-empty one is "actual",
    /// an emptied one drops back to an estimate. Otherwise the old
    /// conversion survives only if nothing it depended on — amount, date,
    /// currency — changed; if something did, it's cleared and
    /// `CurrencyConversionService` works it out again.
    static func conversionAfterEdit(old: HistoryEntry, newAmount: String, newWorkDate: String,
                                    newCurrency: String, typedConvertedAmount: String?)
        -> (amount: String, code: String, isActual: Bool, rate: String, rateDate: String) {
        let home = AppCurrency.current.resolvedCode
        let foreign = !newCurrency.isEmpty && newCurrency != home
        if foreign, let typed = typedConvertedAmount?.trimmingCharacters(in: .whitespaces), !typed.isEmpty,
           let value = DuplicateDetectionService.amountValue(typed) {
            // The rate the card effectively charged — no published date.
            let implied = DuplicateDetectionService.amountValue(newAmount).flatMap { $0 > 0 ? value / $0 : nil }
            return (String(format: "%.2f", value), home, true, implied.map(HistoryEntry.rateString) ?? "", "")
        }
        let unchanged = newAmount == old.amount && newWorkDate == old.workDate && newCurrency == old.currencyCode
        if foreign, unchanged, typedConvertedAmount == nil {
            return (old.convertedAmount, old.convertedCode, old.convertedIsActual, old.exchangeRate, old.rateDate)
        }
        return ("", "", false, "", "")
    }

    /// Settles a receipt's currency after the app asked: sets it, clears
    /// the "guessed" mark, and, with `rememberForTrip`, saves the answer
    /// for the country the phone is in so unclear receipts there stop
    /// asking. A changed currency drops any conversion made for the old one.
    @discardableResult
    static func confirmCurrency(_ entry: HistoryEntry, code: String,
                                rememberForTrip: Bool) -> HistoryEntry {
        var updated = entry
        if code != entry.currencyCode {
            updated.currencyCode = code
            updated.clearConversion()
        }
        updated.currencyGuessed = false
        if rememberForTrip, let country = TravelCurrency.currentCountry() {
            TravelCurrency.remember(code, forCountry: country)
            // Agreeing with the guess settles the trip's other receipts
            // that got the same guess — a batch of unclear receipts shouldn't
            // need confirming one by one. A different answer only changes
            // this receipt; the others may have been guessed for other reasons.
            if code == entry.currencyCode {
                for other in SubmissionStore.loadHistory()
                where other.id != entry.id && other.currencyGuessed && other.currencyCode == code {
                    var settled = other
                    settled.currencyGuessed = false
                    SubmissionStore.updateHistory(settled)
                }
            }
        }
        SubmissionStore.updateHistory(updated)
        try? LocalReceiptStore.updateRowCurrency(
            category: updated.category, vendor: updated.vendor, workDate: updated.workDate,
            amount: updated.amount, receiptFilename: updated.receiptLink,
            currency: updated.currencyCode, convertedAmount: updated.convertedAmount,
            convertedCode: updated.convertedCode, exchangeRate: updated.exchangeRate, rateDate: updated.rateDate)
        return updated
    }

    /// The currency a new receipt is saved in: what the scan found on it, or
    /// the user's own setting when nothing did — so every receipt saved from
    /// now on carries one, and changing the setting later never relabels it.
    static func stampedCurrency(_ detected: String) -> String {
        detected.isEmpty ? AppCurrency.current.resolvedCode : detected
    }

    /// Clears a HITL `.needsReview` flag without touching anything else about
    /// the entry — for the common case where the tester looks at the
    /// extracted vendor/amount/date, decides it's fine, and just wants the
    /// flag dismissed. Deliberately not routed through `updateEntry`: that
    /// function exists for real field edits and does a full CSV row rewrite
    /// (remove + re-append, which also reorders the row to the end of the
    /// file) plus file-move/attachment bookkeeping that a pure status flip
    /// doesn't need. `verificationStatus`/`reviewReason` also aren't CSV
    /// columns at all (see `AppConstants.sheetHeader`) — they only live in
    /// the App Group History store — so updating `SubmissionStore` is the
    /// only persistence this requires.
    ///
    /// A receipt with no amount can't be confirmed — it stays flagged until
    /// an amount (even 0) is entered through Edit. Checked here rather than
    /// only in the UI so every route to "confirmed" (row button, swipe) is
    /// covered: a tax record marked checked with no amount is a gap nobody
    /// goes back to fill.
    @discardableResult
    static func confirmReviewed(_ entry: HistoryEntry) -> HistoryEntry {
        guard entry.hasAmount else { return entry }
        var updated = entry
        updated.verificationStatus = .verified
        updated.reviewReason = ""
        SubmissionStore.updateHistory(updated)
        return updated
    }

    static let missingAmountReviewReason = "No amount entered — add it, or enter 0 if nothing was paid."

    /// Puts the flag back on receipts that were confirmed before
    /// `confirmReviewed` refused to confirm one with no amount. Only
    /// `.verified` entries with an empty amount are touched, so it's a no-op
    /// on every run after the first and cheap enough to call on each reload.
    static func reflagConfirmedEntriesMissingAmount() {
        for entry in SubmissionStore.loadHistory()
        where entry.verificationStatus == .verified && !entry.hasAmount {
            var updated = entry
            updated.verificationStatus = .needsReview
            updated.reviewReason = missingAmountReviewReason
            SubmissionStore.updateHistory(updated)
        }
    }

    /// The inverse of `confirmReviewed`: sets the HITL flag because the *user*
    /// asked to come back to this receipt later, not because a guardrail
    /// doubted it. Same pure status flip, and for the same reasons — see that
    /// function's comment on why this doesn't go through `updateEntry`.
    ///
    /// An automatic reason already on the entry wins and is left untouched.
    /// A receipt flagged "Amount doesn't appear on the receipt" that the user
    /// then also sets aside is still, specifically, a receipt with a bad
    /// amount; replacing that with "You set this aside to review later" would
    /// throw away the one piece of information that says what to actually fix
    /// when they come back. The status is already `.needsReview` in that case,
    /// so the call is a no-op rather than a downgrade.
    ///
    /// `note` is the user's own text (`HistoryEntry.note`), written even when
    /// the reason isn't — it's the user's, so nothing automatic outranks it.
    /// Empty leaves any existing note alone.
    @discardableResult
    static func flagForReview(_ entry: HistoryEntry,
                              reason: String = userFlaggedReviewReason,
                              note: String = "") -> HistoryEntry {
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let alreadyFlagged = entry.verificationStatus == .needsReview && !entry.reviewReason.isEmpty
        if alreadyFlagged, trimmedNote.isEmpty { return entry }
        var updated = entry
        if !alreadyFlagged {
            updated.verificationStatus = .needsReview
            updated.reviewReason = reason
        }
        if !trimmedNote.isEmpty { updated.note = trimmedNote }
        SubmissionStore.updateHistory(updated)
        return updated
    }

    /// Replaces (or, with an empty string, removes) the user's note on any
    /// receipt, leaving its review status alone. Same History-only in-place
    /// write as `confirmReviewed` — the note isn't a CSV column.
    @discardableResult
    static func setNote(_ entry: HistoryEntry, _ note: String) -> HistoryEntry {
        var updated = entry
        updated.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        SubmissionStore.updateHistory(updated)
        return updated
    }
}
