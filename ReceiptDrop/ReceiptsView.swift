import SwiftUI
import UIKit
import VisionKit

/// Wraps a just-captured bill photo for `.sheet(item:)` presentation —
/// guarantees the review sheet always builds from the exact bytes that
/// triggered it. A plain `Data` + separate `Bool` (`.sheet(isPresented:)`)
/// let the sheet's content closure evaluate against a stale/empty snapshot
/// of the data during the rapid capture → dismiss → present chain, which
/// intermittently sent an empty image to the AI provider.
private struct CapturedBill: Identifiable {
    let id = UUID()
    let data: Data
}

/// Submissions, read from App Group storage and grouped into a Year > Month >
/// Day tree so recent activity is easy to scan. The share extension writes
/// entries while the app is backgrounded, so we refresh whenever it foregrounds.
struct ReceiptsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var categoryStore = CategoryStore.shared
    @StateObject private var receiptsNavigator = ReceiptsNavigator.shared
    @State private var entries: [HistoryEntry] = []
    @State private var commentsMap: [String: String] = [:]
    @State private var newReceiptSource: NewReceiptSource?
    /// Set instead of `newReceiptSource` whenever `selectSource(_:)` finds
    /// the free tier exhausted — see its comment. Gating here, before
    /// `NewReceiptView` ever appears, means the user never goes through a
    /// capture flow (camera, scan, AI extraction) only to have the result
    /// thrown away at save time; the wall is hit before any of that work
    /// starts, not after.
    @State private var showPaywall = false
    /// Drives the "Try it with a sample receipt" preview — see
    /// `SampleReceiptDemoView`. Lives here rather than as a `NewReceiptSource`
    /// case: every other case in that enum ends up inside a real
    /// `SharedAttachment`/`ReceiptSubmitView` flow that can save, and this
    /// one deliberately never does.
    @State private var showSampleReceiptDemo = false
    /// IDs (year/month/day) the user has manually collapsed. Everything else
    /// starts expanded.
    @State private var collapsed: Set<AnyHashable> = []
    /// Persists across launches — whether the tree groups by the date the
    /// receipt was scanned or the date printed on the receipt itself.
    @AppStorage("receiptsGroupByWorkDate") private var groupByWorkDate = false
    // Same App Group store + key SettingsView writes, so the summary total
    // below always reflects whatever the user picked.
    @AppStorage(AppConstants.DefaultsKeys.appCurrency, store: UserDefaults(suiteName: AppConstants.appGroupID))
    private var appCurrency: AppCurrency = .auto
    @State private var editingEntry: HistoryEntry?
    /// The receipt being re-read by Look Again.
    @State private var lookAgainEntry: HistoryEntry?
    /// The receipt whose note is being written in the note alert, and
    /// whether saving it also sets the receipt aside (the Review Later swipe)
    /// or only changes the note (the Note swipe, a flagged row's note pill).
    @State private var noteEditingEntry: HistoryEntry?
    /// The receipt "Which currency is this?" is open for — set from a
    /// guessed receipt's "Currency guessed" tag.
    @State private var currencyConfirmEntry: HistoryEntry?
    @State private var noteDraft = ""
    @State private var noteSetsAside = false
    /// Not persisted on purpose: a filter that silently survived a relaunch
    /// would read as receipts having gone missing. The chip under the
    /// category pills says it's on while it is.
    @State private var weekendFilter: WeekendFilter = .all
    /// Select mode: tapping a receipt toggles it instead of opening it, and
    /// the bar at the bottom shares or deletes everything selected.
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var shareBatch: ReceiptShareBatch?
    @State private var nothingToShare = false
    @State private var showRecentlyDeleted = false
    /// What the Undo banner would bring back; nil hides the banner.
    @State private var undoableDeletion: [HistoryEntry]?
    @State private var undoDismissTask: Task<Void, Never>?
    @State private var showCategories = false
    /// Set alongside `showCategories` when reached via "Add Category" (rather
    /// than "Categories") so the sheet opens with the new-category
    /// field ready to type into instead of just the list.
    @State private var focusNewCategoryOnOpen = false
    @State private var showBillCapture = false
    /// Shown instead of the Check a Bill capture screen when no AI provider
    /// is configured — invites the user to connect one rather than letting
    /// them start a capture that would just error at the end.
    @State private var showBillCaptureAIInvite = false
    @State private var capturedBill: CapturedBill?
    /// Bytes from a just-finished capture, held until the `fullScreenCover`
    /// has fully dismissed — presenting the review `.sheet` in the same tick
    /// as the cover's dismissal drops the presentation silently (a sheet
    /// can't reliably present while another presentation is still
    /// transitioning out). Consumed in the cover's `onDismiss`.
    @State private var pendingCapturedBillData: Data?
    /// Same problem in reverse: "Scan a New Bill" from the review sheet
    /// needs the sheet to finish dismissing before the capture
    /// `fullScreenCover` presents. Consumed in the sheet's `onDismiss`.
    @State private var pendingRescan = false
    /// nil shows every category; otherwise the tree only shows this one.
    @State private var filterCategory: String?
    @State private var showTotalCategories = false
    @State private var searchText = ""
    /// Set only after a natural-language search (Return/submit) succeeds in
    /// understanding something — nil means "show the plain instant search
    /// results," not "show nothing."
    @State private var semanticFilter: QueryParseResult?
    @State private var isSemanticSearching = false
    @State private var semanticError: String?
    /// Toggled by the "N receipts need review" banner — shows a flat list of
    /// just those entries instead of the tree, same mechanism as search
    /// results. Replaces per-row pulsing as the primary way of surfacing
    /// this: one calm aggregate call-to-action instead of N animated nags.
    @State private var reviewFilterActive = false
    /// Set by swiping a year header — drives the delete-year confirmation
    /// alert. Same forced-backup-first flow as Settings → Archive & Backup →
    /// Delete Receipts, just reachable without leaving this screen.
    @State private var yearPendingDelete: Int?
    @State private var isDeletingYear = false
    @State private var deleteYearError: String?
    @State private var deleteYearSuccessMessage: String?
    /// Month rows are keyed by their month-start `Date` (see `MonthGroup.id`)
    /// rather than a year/month pair — simpler to carry through the swipe
    /// action and alert, then decomposed into calendar components only where
    /// `ArchiveBackupService.entries(inYear:month:)` actually needs them.
    @State private var monthPendingDelete: Date?
    @State private var isDeletingMonth = false
    @State private var deleteMonthError: String?
    @State private var deleteMonthSuccessMessage: String?
    /// Recomputed on every `reload()`, across the *entire* history — not
    /// scoped to a category or to right-after-a-merge the way the original
    /// duplicate-review flow was. That one-shot version disappeared as soon
    /// as you navigated away, with no way back to it short of re-merging.
    /// This is the durable, always-current replacement.
    @State private var duplicateGroups: [DuplicateDetectionService.Group] = []
    /// Suspected-duplicate groups already shown to be different payments by
    /// their payment references (see `PaymentReference`) — remembered for
    /// the session so they don't flash back into the count on every reload
    /// while the background check re-runs.
    @State private var differentPaymentGroupKeys: Set<String> = []
    @State private var paymentReferenceCheck: Task<Void, Never>?
    /// Receipts parked and not yet read: `waitingLater` are the ones the
    /// share extension held for the deferred run, `waitingSoon` the ones due
    /// on this or the next foreground. Both are invisible on this screen
    /// otherwise — they aren't history entries yet — so without a banner a
    /// user has no way to know anything is in flight.
    @State private var waitingLater = 0
    @State private var waitingSoon = 0

    /// Scales the tree's row insets with the ambient text size. `@ScaledMetric`
    /// reports how far the current size is from the default, so dividing by
    /// the base recovers a plain multiplier we can apply to each row kind's
    /// own inset (see `Row.baseVerticalInset`) rather than needing a separate
    /// `@ScaledMetric` per kind.
    @ScaledMetric(relativeTo: .subheadline) private var rowInsetUnit: CGFloat = 8
    private var rowInsetScale: CGFloat { rowInsetUnit / 8 }

    private var duplicateEntryIDs: Set<UUID> {
        Set(duplicateGroups.flatMap { $0.entries.map(\.id) })
    }

    /// Show-or-hide by the day of the week the money was spent — the
    /// receipt's own date, falling back to its scan date (same
    /// `periodDate` rule search and archiving use).
    enum WeekendFilter: Hashable {
        case all, hideWeekends, weekendsOnly
    }

    /// Saturday or Sunday specifically, in the Gregorian week — not
    /// `Calendar.isDateInWeekend`, which follows the region's weekend
    /// (Friday–Saturday in some).
    static func isWeekend(_ entry: HistoryEntry) -> Bool {
        let weekday = Calendar(identifier: .gregorian).component(.weekday, from: ArchiveBackupService.periodDate(for: entry))
        return weekday == 1 || weekday == 7
    }

    private var filteredEntries: [HistoryEntry] {
        let entries = weekendFilter == .all
            ? self.entries
            : self.entries.filter { Self.isWeekend($0) == (weekendFilter == .weekendsOnly) }
        // Under All, categories set to Hide (see Customize) aren't listed.
        guard let filterCategory else { return entries.filter { !categoryStore.isHiddenFromAll($0.category) } }
        // Case-insensitive on purpose. `CategoryStore.add` uppercases every
        // name it stores, but a receipt's own `category` string is whatever
        // it was when the receipt was saved — and restore writes entries
        // back verbatim while feeding their category names through `add`
        // (see `ReceiptModels.restore` / `restoreManifest`). A backup
        // containing "Sample Category" therefore produces an uppercased
        // "SAMPLE CATEGORY" pill with mixed-case receipts hiding behind it,
        // which an exact `==` here rendered permanently unreachable — the
        // pill showed "No Receipts" while the same receipts were plainly
        // visible under "All".
        return entries.filter { $0.category.caseInsensitiveCompare(filterCategory) == .orderedSame }
    }

    private var needsReviewEntries: [HistoryEntry] {
        filteredEntries.filter { $0.verificationStatus == .needsReview }
    }

    /// Matches vendor, amount, category, or work date against the search
    /// text — composes with the category pill filter (both apply together).
    /// A query like ">80", "<50", or ">=100" switches to a numeric amount
    /// comparison; two joined with "and" (e.g. ">20 and <=25") become a
    /// range — both conditions must hold. Comments aren't searchable: they
    /// live only in the CSV, not in HistoryEntry, so including them would
    /// mean parsing every CSV on every keystroke.
    private var searchResults: [HistoryEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }

        if let typeMatch = VendorTypeQuery.match(query) {
            return filteredEntries.filter { entry in
                typeMatch == .untyped ? entry.vendorType.isEmpty : !entry.vendorType.isEmpty
            }.sorted { $0.timestamp > $1.timestamp }
        }

        if let conditions = Self.parseAmountConditions(query) {
            return filteredEntries.filter { entry in
                guard let amount = entry.amountValue else { return false }
                return conditions.allSatisfy { Self.satisfies(amount: amount, condition: $0) }
            }.sorted { $0.timestamp > $1.timestamp }
        }

        return filteredEntries.filter { entry in
            entry.vendor.lowercased().contains(query)
                || entry.amount.lowercased().contains(query)
                || entry.category.lowercased().contains(query)
                || entry.workDate.lowercased().contains(query)
        }.sorted { $0.timestamp > $1.timestamp }
    }

    enum AmountComparison {
        case greaterThan, greaterThanOrEqual, lessThan, lessThanOrEqual, equal
    }

    static func satisfies(amount: Double, condition: (AmountComparison, Double)) -> Bool {
        switch condition.0 {
        // To the cent: "=20" must match a stored 20.00 however the Double
        // round-trip lands.
        case .equal: return abs(amount - condition.1) < 0.005
        case .greaterThan: return amount > condition.1
        case .greaterThanOrEqual: return amount >= condition.1
        case .lessThan: return amount < condition.1
        case .lessThanOrEqual: return amount <= condition.1
        }
    }

    /// Parses one or two (joined by " and ") comparisons like ">80",
    /// ">= 100 and <= 150", "<50.25" into comparison + threshold pairs, all
    /// of which must hold. Returns nil for anything that isn't this exact
    /// shape, falling back to ordinary substring search.
    static func parseAmountConditions(_ query: String) -> [(AmountComparison, Double)]? {
        let parts = query.components(separatedBy: " and ")
        let conditions = parts.compactMap { parseAmountComparison($0.trimmingCharacters(in: .whitespaces)) }
        guard conditions.count == parts.count, !conditions.isEmpty else { return nil }
        return conditions
    }

    /// Parses a single comparison like ">80", ">= 100", "< $20", "=20".
    /// Two-character operators are checked before single-character ones so
    /// ">=" isn't misread as ">" followed by a stray "=", and "==" isn't
    /// misread as "=" followed by one.
    private static func parseAmountComparison(_ query: String) -> (AmountComparison, Double)? {
        // Strips any supported symbol, not just "$", so ">₹500" works the
        // same as ">$500" — independent of the display currency setting,
        // since a search query's symbol is whatever the user typed.
        let trimmed = AppCurrency.stripKnownSymbols(from: query).trimmingCharacters(in: .whitespaces)
        let operators: [(String, AmountComparison)] = [
            (">=", .greaterThanOrEqual), ("<=", .lessThanOrEqual), ("==", .equal),
            (">", .greaterThan), ("<", .lessThan), ("=", .equal),
        ]
        for (prefix, comparison) in operators where trimmed.hasPrefix(prefix) {
            let numberPart = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if let value = Double(numberPart) { return (comparison, value) }
        }
        return nil
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Which of the three fixed statuses (if any) `searchText` is asking
    /// for — "duplicates", "needs review", "queued". See
    /// `ReceiptStatusQuery` for why this is matched locally rather than
    /// folded into the AI's query schema. Empty outside of an active search,
    /// so it never fires off `reviewFilterActive`'s own banner tap.
    private var searchStatusIntents: Set<ReceiptStatusQuery.Intent> {
        guard isSearching else { return [] }
        return ReceiptStatusQuery.intents(in: searchText)
    }

    /// Results from the AI-understood filter, if one is active — nil means
    /// no semantic filter is in effect (fall back to `searchResults`). The
    /// vendor-type match is a plain local equality check against
    /// HistoryEntry.vendorType, which was classified once at save time (or
    /// via the "Classify Untyped Receipts" backfill) — no AI call needed
    /// here, unlike the old design which had to ask the AI "which of my
    /// vendors are restaurants?" on every search.
    private var semanticResults: [HistoryEntry]? {
        guard let semanticFilter else { return nil }
        return filteredEntries.filter { entry in
            if let vendorType = semanticFilter.vendorType, !vendorType.isEmpty {
                guard entry.vendorType == vendorType else { return false }
            }
            // Date filtering didn't exist here at all until now — every date
            // phrase in every query ("from last month", "2 weeks ago") was
            // parsed away and silently dropped, so the search looked like it
            // had worked while returning the unfiltered set.
            //
            // Matched against `periodDate(for:)` — the receipt's own work
            // date, falling back to its scan date — rather than the raw scan
            // timestamp, and deliberately NOT switched by the
            // `receiptsGroupByWorkDate` toggle. "From last month" is a claim
            // about when the money was spent, which is the work date; if
            // search followed the toggle, the same query would return
            // different sets depending on a display preference, and a
            // receipt scanned in August for a July dinner would vanish from
            // "July" for anyone left on the default grouping. Same rule
            // Archive/Backup already uses to decide which period a receipt
            // belongs to, so a search agrees with what an archive would
            // contain.
            if semanticFilter.dateFrom != nil || semanticFilter.dateTo != nil {
                let date = ArchiveBackupService.periodDate(for: entry)
                if let from = semanticFilter.dateFrom, date < from { return false }
                if let to = semanticFilter.dateTo, date > to { return false }
            }
            // Strict and inclusive ends ("over" vs "at least"), and amounts
            // stored as "$50.00" — see `QueryParseResult.matchesAmount`.
            return semanticFilter.matchesAmount(entry.amount)
        }.sorted { $0.timestamp > $1.timestamp }
    }

    /// What the flat list actually displays, in priority order: the "needs
    /// review" filter (if active, via the banner), then the AI-understood
    /// search filter, then the plain instant search.
    private var effectiveSearchResults: [HistoryEntry] {
        if reviewFilterActive {
            return needsReviewEntries.sorted { $0.timestamp > $1.timestamp }
        }
        return semanticResults ?? searchResults
    }

    /// Parses `searchText` via whichever AI provider is configured. Fired on
    /// search-field submit, not per keystroke, since it's a real network
    /// call. If the AI can't extract anything useful, silently falls back to
    /// the plain instant search rather than showing an empty result set.
    private func runSemanticSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        // A query that's ONLY a status word ("duplicates", "queued
        // receipts") is already fully answered by the matching banner
        // rendered below — sending it to the AI would just spend a network
        // round-trip parsing words that never meant a vendor, amount, or
        // date. A mixed query ("restaurants needing review") still has a
        // non-empty remainder here, so it falls through and runs normally.
        guard !ReceiptStatusQuery.strippingIntents(from: query).isEmpty else { return }
        // Same for "uncategorized"/"categorized": answered locally by
        // `searchResults`, and an AI filter would replace that answer.
        guard VendorTypeQuery.match(query) == nil else { return }
        guard ExtractionSettings.aiConfigured else {
            semanticError = "Smart search needs an AI — connect one in Settings. Plain text search above still works."
            return
        }
        semanticError = nil
        isSemanticSearching = true
        Task {
            do {
                let parsed = try await SemanticSearchService.parseQuery(query)
                await MainActor.run {
                    isSemanticSearching = false
                    semanticFilter = parsed.isEmpty ? nil : parsed
                }
            } catch {
                await MainActor.run {
                    isSemanticSearching = false
                    semanticError = error.localizedDescription
                }
            }
        }
    }

    /// Removable filter chips shown above semantic search results — tapping
    /// a chip's X clears just that part of the filter locally (no new AI
    /// call needed, since the remaining filter is applied the same way).
    /// Fixed stagger between chips in a row's pulse wave — see the comment
    /// on `FilterChipView.pulseDelay` for why this is an offset, not a
    /// different duration.
    private static let chipPulseStagger: Double = 0.25

    /// Index (not delay yet — see `chipPulseStagger`) of each of the three
    /// possible chips by its actual rendered position, not its position in
    /// `semanticChipsRow`'s source. Only one of the three amount branches
    /// there ever renders, so a running count can't be tracked with a plain
    /// `var` inside that function's body — the whole thing is a
    /// `@ViewBuilder`, which transforms every top-level `if`, including
    /// ones with no view in them, so `index += 1` alone doesn't type-check
    /// there. Kept as an ordinary (non-view-building) function instead.
    private func semanticChipIndices(for filter: QueryParseResult) -> (vendorType: Int, amount: Int, date: Int) {
        let hasVendorType = filter.vendorType.map { !$0.isEmpty } ?? false
        let hasAmount = filter.amountMin != nil || filter.amountMax != nil
        var index = 0
        let vendorTypeIndex = index
        if hasVendorType { index += 1 }
        let amountIndex = index
        if hasAmount { index += 1 }
        let dateIndex = index
        return (vendorTypeIndex, amountIndex, dateIndex)
    }

    @ViewBuilder
    private func semanticChipsRow(for filter: QueryParseResult) -> some View {
        // Delay is assigned by rendered position, not source position: the
        // amount chip is one of three mutually-exclusive `if`/`else if`
        // branches below, so only one ever actually appears. Tracking a
        // running index across the branches (rather than hardcoding
        // 0/0.25/0.5 per branch) keeps the wave starting at whichever chip
        // is actually first on screen, e.g. delay 0 on the amount chip and
        // 0.25 on the date chip when the vendor-type chip is absent.
        let (vendorTypeIndex, amountIndex, dateIndex) = semanticChipIndices(for: filter)

        HStack(spacing: 8) {
            if let vendorType = filter.vendorType, !vendorType.isEmpty {
                filterChip(label: VendorTypeToken.displayName(for: vendorType), pulses: true,
                           pulseDelay: Double(vendorTypeIndex) * Self.chipPulseStagger) {
                    semanticFilter = filter.withoutVendorType()
                }
            }
            // One chip for the whole amount condition, worded to match it
            // exactly ("= $20", "over $20", "$20 or more", "$20 – $40") —
            // see `AmountBounds.label`.
            if let label = filter.amountBounds.label {
                filterChip(label: label, pulses: true,
                           pulseDelay: Double(amountIndex) * Self.chipPulseStagger) {
                    semanticFilter = filter.withoutAmount()
                }
            }
            // The date chip the query used to have no way of producing.
            // Removable exactly like the others: clearing it drops only the
            // date half of the filter, no new AI call.
            if let from = filter.dateFrom, let to = filter.dateTo {
                filterChip(label: SearchDateResolver.label(from: from, to: to), pulses: true,
                           pulseDelay: Double(dateIndex) * Self.chipPulseStagger) {
                    semanticFilter = filter.withoutDate()
                }
            }
            Spacer()
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowSeparator(.hidden)
    }

    /// `attention` is for chips whose whole job is to announce "you are in a
    /// subset, here's the way out" via the filled-orange treatment —
    /// currently just the Needs Review filter, since orange means
    /// needs-review elsewhere in this app. `pulses` is the same "you're
    /// filtered" signal without the colour claim, so search's own chips
    /// (vendor type, amount, date) can use it on their existing blue capsule.
    /// Only there while the weekend filter is on — removing the chip is
    /// the quickest way back to every receipt.
    @ViewBuilder
    private var weekendChipRow: some View {
        if weekendFilter != .all {
            filterChip(label: weekendFilter == .weekendsOnly ? "Weekends Only" : "Weekdays Only") {
                weekendFilter = .all
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            .listRowSeparator(.hidden)
        }
    }

    private func filterChip(label: String, attention: Bool = false, pulses: Bool = false, pulseDelay: Double = 0, onRemove: @escaping () -> Void) -> some View {
        FilterChipView(label: label, attention: attention, pulses: pulses, pulseDelay: pulseDelay, onRemove: onRemove)
    }

    // MARK: - Summary header (Oura-inspired: totals before the raw list)

    /// The shown receipts added up in the user's own currency, foreign ones
    /// through their conversion — see `HomeCurrencyTotal`.
    private var summaryTotal: HomeCurrencyTotal {
        HomeCurrencyTotal(totalledEntries, home: appCurrency.resolvedCode, fallback: appCurrency)
    }

    /// The receipts the total adds up: under All, everything except the
    /// categories left out of the total; with a category picked, all of it
    /// (picking a left-out category still shows what it cost).
    private var totalledEntries: [HistoryEntry] {
        guard filterCategory == nil else { return filteredEntries }
        return filteredEntries.filter { !categoryStore.isLeftOutOfTotal($0.category) }
    }

    /// "Hides INDIA TRIP NOV 2026 (41 receipts)" — so receipts never vanish
    /// from All without saying why.
    private var hiddenDetail: String? {
        guard filterCategory == nil else { return nil }
        let hidden = categoryStore.categories.compactMap { name -> (String, Int)? in
            guard categoryStore.isHiddenFromAll(name) else { return nil }
            let count = entries.filter { $0.category.caseInsensitiveCompare(name) == .orderedSame }.count
            return count > 0 ? (name, count) : nil
        }
        guard !hidden.isEmpty else { return nil }
        let count = hidden.reduce(0) { $0 + $1.1 }
        return "Hides \(hidden.map(\.0).joined(separator: ", ")) (\(count) receipt\(count == 1 ? "" : "s"))"
    }

    /// "Leaves out INDIA TRIP NOV 2026 ($1,020)" — so the All total never
    /// drops without saying why. Nil when nothing is left out.
    private var leftOutDetail: String? {
        if let filterCategory {
            if categoryStore.isHiddenFromAll(filterCategory) { return "Hidden under All" }
            return categoryStore.isLeftOutOfTotal(filterCategory) ? "Left out of the All total" : nil
        }
        let leftOut = filteredEntries.filter { categoryStore.isLeftOutOfTotal($0.category) }
        guard !leftOut.isEmpty else { return nil }
        let names = categoryStore.categories.filter { name in
            categoryStore.isLeftOutOfTotal(name)
                && leftOut.contains { $0.category.caseInsensitiveCompare(name) == .orderedSame }
        }
        let amount = HomeCurrencyTotal(leftOut, home: appCurrency.resolvedCode, fallback: appCurrency).total
        return "Leaves out \(names.joined(separator: ", ")) (\(Self.currencyString(amount, currencyCode: appCurrency.resolvedCode)))"
    }

    /// `currencyCode` is `nil` for `.auto`, which leaves the formatter's
    /// locale-derived default in place — the existing behaviour, unchanged.
    /// A non-nil code overrides just the currency shown, independent of the
    /// device's region.
    private static func currencyString(_ value: Double, currencyCode: String?) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.maximumFractionDigits = 0
        if let currencyCode {
            formatter.currencyCode = currencyCode
        }
        return formatter.string(from: NSNumber(value: value)) ?? "$\(Int(value))"
    }

    /// The line under the total saying what's in it and what isn't:
    /// "includes ₹5,144 converted · ₹1,000 not yet converted". Nil when
    /// every receipt is already in the home currency.
    static func summaryDetail(_ summary: HomeCurrencyTotal) -> String? {
        let list: ([String: Double]) -> String = { amounts in
            HomeCurrencyTotal.sorted(amounts)
                .map { currencyString($0.amount, currencyCode: $0.code) }
                .joined(separator: " + ")
        }
        var parts: [String] = []
        if !summary.convertedFrom.isEmpty { parts.append("includes \(list(summary.convertedFrom)) converted") }
        if !summary.unconverted.isEmpty { parts.append("\(list(summary.unconverted)) not yet converted") }
        guard !parts.isEmpty else { return nil }
        let joined = parts.joined(separator: " · ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }

    private func headerNote<Icon: View>(_ text: String, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(alignment: .center, spacing: 5) {
            icon()
                .frame(width: noteIconWidth)
                .accessibilityHidden(true)
            Text(text)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ScaledMetric(relativeTo: .caption) private var noteIconWidth: CGFloat = 18

    @ViewBuilder
    private var summaryHeader: some View {
        let summary = summaryTotal
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // No "≈" even when part of it is a rate conversion: the
                // line below already says what was converted.
                Text(Self.currencyString(summary.total, currencyCode: summary.home))
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                Text("· \(totalledEntries.count) receipt\(totalledEntries.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if filterCategory == nil, categoryStore.categories.count > 1 {
                    Button("Customize") { showTotalCategories = true }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                }
            }
            if let detail = Self.summaryDetail(summary) {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // Icon and text side by side with a small gap (a Label's
            // built-in spacing left a wide hole); icons share one width so
            // both lines' text starts at the same place.
            if let leftOutDetail {
                headerNote(leftOutDetail) { LeftOutMark() }
            }
            if let hiddenDetail {
                headerNote(hiddenDetail) { Image(systemName: "eye.slash").imageScale(.small) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    /// Single calm aggregate call-to-action, replacing per-row pulsing as
    /// the primary way of surfacing receipts needing review — tapping opens
    /// a flat filtered list (same mechanism as search) rather than a chase
    /// of individually-animated rows.
    @ViewBuilder
    private var needsReviewBanner: some View {
        Button {
            reviewFilterActive = true
        } label: {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("\(needsReviewEntries.count) receipt\(needsReviewEntries.count == 1 ? "" : "s") need\(needsReviewEntries.count == 1 ? "s" : "") review")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color.orange.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowSeparator(.hidden)
    }

    /// "4 receipts queued for processing later" — what has been parked but
    /// not yet read.
    ///
    /// Distinguishes the two waits, because they mean different things to
    /// someone deciding whether to act: one resolves by itself in a moment,
    /// the other not until the deferred run (or the grace period, if iOS
    /// never grants a background one). Says "later" rather than
    /// "tonight" deliberately: overnight is when it is *scheduled*, not a
    /// time iOS commits to, and a promise the app cannot keep is worse
    /// than a vaguer one it can. Tapping opens the Pending tab, where
    /// Retry forces either through immediately.
    @ViewBuilder
    private var waitingBanner: some View {
        if waitingLater + waitingSoon > 0 {
            Button {
                receiptsNavigator.showPending()
            } label: {
                HStack {
                    waitingIcons
                    Text(waitingLabel)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background((waitingSoon == 0 ? Color.indigo : Theme.actionBlue).opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            .listRowSeparator(.hidden)
        }
    }

    /// See `QueuedIcons` — shared with the Pending list and the share
    /// extension so the same pair means the same thing everywhere.
    private var waitingIcons: some View {
        QueuedIcons(includesDeferred: waitingLater > 0)
            .foregroundStyle(waitingSoon == 0 ? .indigo : Theme.actionBlue)
    }

    /// One sentence, one number, whatever the mix.
    ///
    /// The two waits were once spelled out separately ("2 queued for
    /// processing, 4 for later"), which made the user parse an arithmetic
    /// problem to learn the only thing the row is for: how much is
    /// outstanding. `QueuedIcons`'s moon carries the when — that is what an
    /// icon is good at — leaving the words to carry the how many.
    private var waitingLabel: String {
        let total = waitingSoon + waitingLater
        return "\(total) receipt\(total == 1 ? "" : "s") queued for processing"
    }

    /// Same layout as `needsReviewBanner`, purple instead of orange so the
    /// two are visually distinct at a glance — always present when
    /// `duplicateGroups` is non-empty, not just right after a merge.
    ///
    /// Counts GROUPS, not raw pairs — the whole reason `findGroups` exists.
    /// Three copies of one identical-file receipt used to produce 3 pairs
    /// (N*(N-1)/2 for N=3), so this banner read "3 possible duplicates
    /// found" for what was actually one receipt filed three times. Counting
    /// groups instead means it now reads "1 possible duplicate found."
    @ViewBuilder
    private var duplicatesBanner: some View {
        NavigationLink {
            DuplicateReviewView(groups: $duplicateGroups)
        } label: {
            HStack {
                Image(systemName: "doc.on.doc.fill")
                    .foregroundStyle(.indigo)
                Text("\(duplicateGroups.count) possible duplicate\(duplicateGroups.count == 1 ? "" : "s") found")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color.indigo.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowSeparator(.hidden)
    }

    /// Main-list-only replacement for stacking `needsReviewBanner`,
    /// `duplicatesBanner` and `waitingBanner` vertically. With all three
    /// showing — the normal case for an active user — the three full-width
    /// cards used to push the first actual receipt roughly two-thirds down
    /// the screen, spending most of the display on the app talking about
    /// receipts instead of showing them. A single row of compact chips
    /// carries the same three counts, the same icons, the same colors and
    /// the same taps, in a fraction of the height.
    ///
    /// Horizontally scrolling rather than truncating: at large Dynamic Type
    /// sizes three chips plus their counts may not fit the width, and a
    /// truncated count ("1…" for "12 review") is actively misleading in a
    /// way a sideways scroll never is. The search-result rendering of these
    /// same three statuses (below) is left as full banners — that is an
    /// answer to a query, not chrome competing with the list for space.
    @ViewBuilder
    private var statusChipsRow: some View {
        if !needsReviewEntries.isEmpty || !duplicateGroups.isEmpty || waitingLater + waitingSoon > 0 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if !needsReviewEntries.isEmpty {
                        needsReviewChip
                    }
                    if !duplicateGroups.isEmpty {
                        duplicatesChip
                    }
                    if waitingLater + waitingSoon > 0 {
                        waitingChip
                    }
                }
                .padding(.horizontal, 16)
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowSeparator(.hidden)
        }
    }

    /// Same icon, color and tap action as `needsReviewBanner`, just laid out
    /// as a chip instead of a full-width card. The 44pt minimum height keeps
    /// the tap target compliant even though the chip itself is visually
    /// short.
    private var needsReviewChip: some View {
        Button {
            reviewFilterActive = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("\(needsReviewEntries.count) review")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Color.orange.opacity(0.12))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(needsReviewEntries.count) receipt\(needsReviewEntries.count == 1 ? "" : "s") need\(needsReviewEntries.count == 1 ? "s" : "") review")
        .accessibilityAddTraits(.isButton)
    }

    /// Same icon, color and destination as `duplicatesBanner` — still a
    /// NavigationLink, not a Button with programmatic navigation, so it
    /// keeps the platform's native push transition and swipe-back gesture.
    private var duplicatesChip: some View {
        NavigationLink {
            DuplicateReviewView(groups: $duplicateGroups)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.doc.fill")
                    .foregroundStyle(.indigo)
                Text("\(duplicateGroups.count) duplicate\(duplicateGroups.count == 1 ? "" : "s")")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Color.indigo.opacity(0.12))
            .clipShape(Capsule())
        }
        .accessibilityLabel("\(duplicateGroups.count) possible duplicate\(duplicateGroups.count == 1 ? "" : "s") found")
    }

    /// Same icons, color and destination as `waitingBanner`.
    private var waitingChip: some View {
        Button {
            receiptsNavigator.showPending()
        } label: {
            HStack(spacing: 6) {
                waitingIcons
                Text("\(waitingSoon + waitingLater) queued")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background((waitingSoon == 0 ? Color.indigo : Theme.actionBlue).opacity(0.12))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(waitingLabel)
        .accessibilityAddTraits(.isButton)
    }

    /// What a status search shows in place of its banner when that status is
    /// currently empty — "Nothing needs review" rather than the generic "No
    /// Matches", since the query was understood, it's just that there's
    /// nothing to report.
    private func statusEmptyMessage(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .listRowSeparator(.hidden)
    }

    /// The "add a receipt" choices, shared by the toolbar "+" and the floating
    /// button so the two can't drift apart.
    @ViewBuilder
    private var newReceiptMenuItems: some View {
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            Button {
                selectSource(.scanDocument)
            } label: {
                Label("Scan Receipt", systemImage: "doc.text.viewfinder")
            }
            Button {
                selectSource(.camera)
            } label: {
                Label("Take Photo", systemImage: "camera")
            }
            // No non-AI fallback makes sense here — raw scanned
            // text with nothing to structure it into fields
            // isn't useful, unlike a photo (which can still be
            // saved and filled in by hand).
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable
                && ExtractionSettings.aiConfigured {
                Button {
                    selectSource(.scanText)
                } label: {
                    Label("Scan Text", systemImage: "text.viewfinder")
                }
            }
        }
        Divider()
        Button {
            selectSource(.library)
        } label: {
            // "Photos", plural, and a stacked symbol: the menu is the only
            // place to signal that several receipts can come in at once,
            // since SwiftUI menu rows render as native UIMenu items and
            // ignore font and colour modifiers entirely — wording and symbol
            // are the only emphasis available here.
            Label("Photo Library (Pick Several)", systemImage: "photo.stack")
        }
        Button {
            selectSource(.file)
        } label: {
            Label("Choose File", systemImage: "folder")
        }
        Button {
            selectSource(.manual)
        } label: {
            Label("Enter Manually", systemImage: "pencil")
        }
        Divider()
        Button {
            focusNewCategoryOnOpen = true
            showCategories = true
        } label: {
            Label("Add Category", systemImage: "folder.badge.plus")
        }
    }

    /// Every case of `newReceiptMenuItems` — including manual entry, which
    /// the plan is explicit still counts — routes through here instead of
    /// setting `newReceiptSource` directly. `SUBSCRIPTION_PLAN.md` requires
    /// the gate to run before any capture UI or AI work starts, so a user
    /// who is out of free receipts sees the paywall instead of the camera,
    /// the document scanner, or a manual-entry form whose result could never
    /// have been saved anyway.
    private func selectSource(_ source: NewReceiptSource) {
        if ReceiptAllowance.canAdd(1) {
            newReceiptSource = source
        } else {
            showPaywall = true
        }
    }

    /// The "+" as WhatsApp draws it: a small filled disc pinned in the header
    /// rather than a floating button. 32pt keeps it in proportion with the
    /// other toolbar glyphs — the toolbar expands the tappable region past the
    /// visible circle, so this stays comfortably above the 44pt minimum
    /// despite the smaller disc.
    private var newReceiptButtonLabel: some View {
        Image(systemName: "plus")
            .font(.system(size: 16, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(Theme.actionBlue, in: Circle())
    }

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    // The single most important screen for a first-time
                    // user: zero receipts, period (not a search or category
                    // filter narrowing an otherwise non-empty list — those
                    // stay plain captions below). Give it a real call to
                    // action instead of leaving the toolbar "+" as the only,
                    // easy-to-miss way in. The button opens the exact same
                    // `newReceiptMenuItems` the toolbar "+" and floating
                    // button already share, so there's one source of truth
                    // for "how to start a new receipt," not a second one.
                    ContentUnavailableCompatView(
                        title: "No Receipts Yet",
                        message: "Receipts you submit will appear here."
                    ) {
                        Menu {
                            newReceiptMenuItems
                        } label: {
                            Label("Scan Your First Receipt", systemImage: "camera.fill")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 12)
                                .background(Theme.actionBlue, in: Capsule())
                        }
                        .padding(.top, 8)

                        // Secondary to the capsule above, but a *button*.
                        // This was plain grey text on the theory that it had
                        // to read as subordinate to scanning and manual entry
                        // (TODO.md item 9) — which is right, and is why it
                        // stays bordered rather than filled. But secondary
                        // and invisible are not the same thing: the author of
                        // this app, who knew the feature existed, opened the
                        // empty state and could not find it. Someone meeting
                        // the app for the first time has no chance, and this
                        // is the one path that works with no camera, no
                        // receipt in hand, and no API key — exactly what a
                        // first-time user (or an App Review tester following
                        // the Beta App Review notes) needs.
                        //
                        // Same remedy as `c053b2e` applied to the `.needsDate`
                        // prompt's escape hatch, for the same reason: button
                        // chrome carries the affordance, type size and colour
                        // carry the hierarchy.
                        //
                        // Only shown while the list is genuinely empty, which
                        // is what makes this "first run" without a separate
                        // flag — once a real receipt exists this button is
                        // gone for good, same as the capsule above it.
                        Button {
                            showSampleReceiptDemo = true
                        } label: {
                            Label("Try a Sample Receipt", systemImage: "doc.text.magnifyingglass")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.skyBlue)
                        .padding(.top, 10)

                        // Says what the sample actually does, because the
                        // button alone can't: it runs the real extraction and
                        // shows the result, and deliberately saves nothing —
                        // see `SampleReceiptDemoView`, which never references
                        // `SubmissionStore` or `LocalReceiptStore` at all.
                        Text("Runs a real scan on a demo receipt. Nothing is saved.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.top, 2)

                        // The empty state renders instead of the List, so
                        // `waitingBanner` never appears here — and this is
                        // exactly the user who most needs it: someone whose
                        // first receipts came in through the share sheet and
                        // haven't been read yet. Without this they meet "No
                        // Receipts Yet" while their receipts sit in the queue.
                        if waitingLater + waitingSoon > 0 {
                            Button {
                                receiptsNavigator.showPending()
                            } label: {
                                HStack(spacing: 6) {
                                    waitingIcons
                                    Text(waitingLabel)
                                }
                                .font(.subheadline.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .tint(waitingSoon == 0 ? .indigo : Theme.actionBlue)
                            .padding(.top, 10)
                        }
                    }
                } else if isSearching || reviewFilterActive {
                    List {
                        categoryPillRow
                        weekendChipRow
                        if reviewFilterActive {
                            filterChip(label: "Needs Review", attention: true, pulses: true) { reviewFilterActive = false }
                                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                                .listRowSeparator(.hidden)
                        }
                        if let semanticFilter, semanticResults != nil {
                            semanticChipsRow(for: semanticFilter)
                        }
                        if isSemanticSearching {
                            HStack {
                                ProgressView()
                                Text("Understanding your search…").foregroundStyle(.secondary)
                            }
                            .listRowSeparator(.hidden)
                        }
                        if let semanticError {
                            Text(semanticError).font(.caption).foregroundStyle(.red)
                                .listRowSeparator(.hidden)
                        }
                        // A query naming one of the three fixed statuses
                        // ("duplicates", "needs review", "queued") gets the
                        // exact same banner the main list already shows for
                        // it, above any ordinary results — see
                        // `ReceiptStatusQuery`. Before this, these words had
                        // no filter to attach to, so the AI parse came back
                        // empty and the screen said "No Matches" for
                        // something the app plainly has an answer for.
                        // Ordered consistently regardless of word order in
                        // the query.
                        if searchStatusIntents.contains(.needsReview) {
                            if !needsReviewEntries.isEmpty {
                                needsReviewBanner
                            } else {
                                statusEmptyMessage("Nothing needs review.")
                            }
                        }
                        if searchStatusIntents.contains(.duplicates) {
                            if !duplicateGroups.isEmpty {
                                duplicatesBanner
                            } else {
                                statusEmptyMessage("No possible duplicates found.")
                            }
                        }
                        if searchStatusIntents.contains(.queued) {
                            if waitingLater + waitingSoon > 0 {
                                waitingBanner
                            } else {
                                statusEmptyMessage("Nothing is queued.")
                            }
                        }
                        // Suppressed once a status intent matched: with a
                        // banner (or the specific message above) already
                        // telling the user what's there — or that nothing
                        // is — "No Matches" directly underneath would
                        // contradict it.
                        if effectiveSearchResults.isEmpty && !isSemanticSearching && searchStatusIntents.isEmpty {
                            ContentUnavailableCompatView(
                                title: "No Matches",
                                message: reviewFilterActive ? "Nothing needs review." : "No receipts match \"\(searchText)\"."
                            )
                            .listRowSeparator(.hidden)
                        } else {
                            ForEach(effectiveSearchResults) { entry in
                                receiptRow(entry)
                                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        if !isSelecting {
                                            Button(role: .destructive) {
                                                delete(entry)
                                            } label: {
                                                Label("Delete", systemImage: "trash")
                                            }
                                            .tint(.red)
                                            Button {
                                                share([entry])
                                            } label: {
                                                Label("Share", systemImage: "square.and.arrow.up")
                                            }
                                            .tint(.indigo)
                                            Button {
                                                promptForNote(entry, settingAside: false)
                                            } label: {
                                                Label("Note", systemImage: "note.text")
                                            }
                                            .tint(.gray)
                                        }
                                    }
                                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                        if !isSelecting {
                                            Button {
                                                editingEntry = entry
                                            } label: {
                                                Label("Edit", systemImage: "pencil")
                                            }
                                            .tint(Theme.skyBlue)
                                            // A second, on-device read of the photo — before
                                            // Review Later, as the try-this-first fix.
                                            if !SubmissionPipeline.isPlaceholderLabel(entry.receiptLink) {
                                                Button {
                                                    lookAgainEntry = entry
                                                } label: {
                                                    Label("Re-process", systemImage: "text.viewfinder")
                                                }
                                                .tint(Theme.lookAgain)
                                            }
                                            // Only surfaced when there's actually a flag to
                                            // dismiss — this is the "the extracted data was
                                            // fine all along" shortcut, not a general-purpose
                                            // action that belongs on every row.
                                            if entry.verificationStatus == .needsReview, !entry.hasAmount {
                                                // confirmReviewed refuses a receipt
                                                // with no amount, so offer the fix
                                                // instead of a Confirm that does nothing.
                                                Button {
                                                    editingEntry = entry
                                                } label: {
                                                    Label("Add Amount", systemImage: "dollarsign.circle")
                                                }
                                                .tint(.orange)
                                            } else if entry.verificationStatus == .needsReview {
                                                Button {
                                                    confirmReviewed(entry)
                                                } label: {
                                                    Label("Confirm", systemImage: "checkmark.circle.fill")
                                                }
                                                .tint(.green)
                                            } else {
                                                // The inverse, and mutually
                                                // exclusive with it: a receipt is
                                                // either already in the review
                                                // pile (offer the way out) or it
                                                // isn't (offer the way in). Never
                                                // both, so the leading swipe stays
                                                // at two buttons.
                                                Button {
                                                    promptForNote(entry, settingAside: true)
                                                } label: {
                                                    Label("Review Later", systemImage: "flag.fill")
                                                }
                                                .tint(.orange)
                                            }
                                        }
                                    }
                            }
                        }
                    }
                    .listStyle(.plain)
                } else if filteredEntries.isEmpty {
                    List {
                        categoryPillRow
                        weekendChipRow
                        ContentUnavailableCompatView(
                            title: "No Receipts",
                            message: weekendFilter == .all
                                ? "No receipts in \(filterCategory ?? "this category") yet."
                                : "No \(weekendFilter == .weekendsOnly ? "weekend" : "weekday") receipts\(filterCategory.map { " in \($0)" } ?? "")."
                        )
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
                } else {
                    List {
                        summaryHeader
                        statusChipsRow
                        categoryPillRow
                        weekendChipRow
                        ForEach(flatRows(from: YearGroup.build(from: filteredEntries, groupByWorkDate: groupByWorkDate))) { row in
                            rowView(for: row)
                                // Scaled, not fixed: `listRowInsets` is the
                                // dominant contributor to row height once the
                                // text itself is small, so a flat value here
                                // caps how much density the small text-size
                                // setting can actually buy — the glyphs
                                // shrink but the padding around them doesn't.
                                // `rowInsetScale` is 1.0 at the default text
                                // size, so this is a no-op there.
                                .listRowInsets(EdgeInsets(
                                    top: row.baseVerticalInset * rowInsetScale,
                                    leading: 16,
                                    bottom: row.baseVerticalInset * rowInsetScale,
                                    trailing: 16))
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    if isSelecting {
                                        EmptyView()
                                    } else if case .entry(let entry) = row.kind {
                                        Button(role: .destructive) {
                                            delete(entry)
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                        .tint(.red)
                                        Button {
                                            share([entry])
                                        } label: {
                                            Label("Share", systemImage: "square.and.arrow.up")
                                        }
                                        .tint(.indigo)
                                        Button {
                                            promptForNote(entry, settingAside: false)
                                        } label: {
                                            Label("Note", systemImage: "note.text")
                                        }
                                        .tint(.gray)
                                    } else if case .year(let year) = row.kind {
                                        Button(role: .destructive) {
                                            yearPendingDelete = year.id
                                        } label: {
                                            Label("Delete Year", systemImage: "trash")
                                        }
                                        .tint(.red)
                                    } else if case .month(let month) = row.kind {
                                        Button(role: .destructive) {
                                            monthPendingDelete = month.id
                                        } label: {
                                            Label("Delete Month", systemImage: "trash")
                                        }
                                        .tint(.red)
                                    }
                                }
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    if !isSelecting, case .entry(let entry) = row.kind {
                                        Button {
                                            editingEntry = entry
                                        } label: {
                                            Label("Edit", systemImage: "pencil")
                                        }
                                        .tint(Theme.skyBlue)
                                        // A second, on-device read of the photo — before
                                        // Review Later, as the try-this-first fix.
                                        if !SubmissionPipeline.isPlaceholderLabel(entry.receiptLink) {
                                            Button {
                                                lookAgainEntry = entry
                                            } label: {
                                                Label("Re-process", systemImage: "text.viewfinder")
                                            }
                                            .tint(Theme.lookAgain)
                                        }
                                        // Same "flag was a false alarm" shortcut as the
                                        // search-results list above — only shown when
                                        // the entry is actually flagged.
                                        if entry.verificationStatus == .needsReview, !entry.hasAmount {
                                            // confirmReviewed refuses a receipt
                                            // with no amount, so offer the fix
                                            // instead of a Confirm that does nothing.
                                            Button {
                                                editingEntry = entry
                                            } label: {
                                                Label("Add Amount", systemImage: "dollarsign.circle")
                                            }
                                            .tint(.orange)
                                        } else if entry.verificationStatus == .needsReview {
                                            Button {
                                                confirmReviewed(entry)
                                            } label: {
                                                Label("Confirm", systemImage: "checkmark.circle.fill")
                                            }
                                            .tint(.green)
                                        } else {
                                            // The inverse, and mutually
                                            // exclusive with it: a receipt is
                                            // either already in the review
                                            // pile (offer the way out) or it
                                            // isn't (offer the way in). Never
                                            // both, so the leading swipe stays
                                            // at two buttons.
                                            Button {
                                                promptForNote(entry, settingAside: true)
                                            } label: {
                                                Label("Review Later", systemImage: "flag.fill")
                                            }
                                            .tint(.orange)
                                        }
                                    }
                                }
                        }
                    }
                    .listStyle(.plain)
                    // Pull-to-refresh is a gesture iOS users try without
                    // being told, and until now nothing happened. `reload()`
                    // is the same refresh the screen already runs on appear
                    // and on returning to the foreground.
                    .refreshable { reload() }
                    // The actual density constraint. `List` enforces a 44pt
                    // minimum row height, which the year/month/day headers
                    // were sitting exactly at — so trimming their
                    // `listRowInsets` alone changed nothing, the rows were
                    // held open by the floor rather than by their padding.
                    // Lowered to 32pt: still a comfortable tap target for
                    // the collapse/expand gesture (Apple's 44pt guidance is
                    // about isolated controls; these are full-width rows),
                    // while letting the trimmed insets actually take effect.
                    // Receipt rows are taller than this on their own, so
                    // they're unaffected.
                    .environment(\.defaultMinListRowHeight, 32 * rowInsetScale)
                }
            }
            .navigationTitle("Receipts")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: ExtractionSettings.aiConfigured ? "Search, or try \"restaurants over $100\"" : "Search receipts")
            .onSubmit(of: .search) { runSemanticSearch() }
            .onChange(of: searchText) { _ in
                semanticFilter = nil
                semanticError = nil
                reviewFilterActive = false
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if isSelecting {
                        Button("Done") {
                            isSelecting = false
                            selectedIDs = []
                        }
                        .bold()
                    } else {
                        Menu {
                            // A Picker instead of two Buttons that each swap a checkmark
                            // Label for a plain Text: SwiftUI already draws the selected
                            // checkmark and reads it out to VoiceOver, and the section
                            // title carries "Group By" so each row only needs to name the
                            // date, which keeps it short enough not to wrap at large text
                            // sizes.
                            Picker("Group By", selection: $groupByWorkDate) {
                                Text("Scan Date").tag(false)
                                Text("Receipt Date").tag(true)
                            }
                            .pickerStyle(.inline)
                            Picker("Weekends", selection: $weekendFilter) {
                                Text("All Days").tag(WeekendFilter.all)
                                Text("Hide Weekends").tag(WeekendFilter.hideWeekends)
                                Text("Weekends Only").tag(WeekendFilter.weekendsOnly)
                            }
                            .pickerStyle(.inline)
                            Divider()
                            Button {
                                collapsed = []
                            } label: {
                                Label("Expand All", systemImage: "chevron.down")
                            }
                            Button {
                                collapseAllToYears()
                            } label: {
                                Label("Collapse All", systemImage: "chevron.right")
                            }
                            Divider()
                            Button {
                                selectedIDs = []
                                isSelecting = true
                            } label: {
                                Label("Select", systemImage: "checkmark.circle")
                            }
                            .disabled(entries.isEmpty)
                            Button {
                                showRecentlyDeleted = true
                            } label: {
                                Label("Recently Deleted", systemImage: "trash")
                            }
                            Divider()
                            Button {
                                focusNewCategoryOnOpen = false
                                showCategories = true
                            } label: {
                                // Short, no ellipsis: the long "Manage Categories…" is what
                                // hyphenated into "Manage Cate-gories" at larger text sizes,
                                // and the "…" was wrong anyway — that glyph means the command
                                // needs more input before acting (e.g. a dialog), but this just
                                // opens a screen and commits nothing. The gear-on-folder icon
                                // already says "manage", so the verb was redundant too.
                                Label("Categories", systemImage: "folder.badge.gearshape")
                            }
                        } label: {
                            Label("View Options", systemImage: "line.3.horizontal")
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    // Hidden entirely for providers whose itemization isn't
                    // good enough to offer (currently Apple On-Device) —
                    // better than letting someone run it and conclude the
                    // feature is broken. See `supportsBillItemization`.
                    //
                    // `billItemizationEnabled` extends that same judgement to
                    // every provider for 1.0: this is the only entry point to
                    // the feature, so gating it here makes `BillCaptureView`,
                    // `BillReviewView` and `BillItemizationService`
                    // unreachable without deleting any of them.
                    if !isSelecting, AppConstants.billItemizationEnabled,
                       ExtractionSettings.provider.supportsBillItemization {
                        Button {
                            if ExtractionSettings.aiConfigured {
                                showBillCapture = true
                            } else {
                                showBillCaptureAIInvite = true
                            }
                        } label: {
                            Image(systemName: "doc.text.magnifyingglass")
                        }
                        .accessibilityLabel("Check a Bill")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    // Hidden while the empty state is on screen. That screen
                    // already shows "Scan Your First Receipt" — which opens
                    // this exact same menu — so keeping the "+" would put two
                    // `Theme.actionBlue` controls on the one screen a
                    // first-time user sees, both doing the identical thing.
                    // `Theme.actionBlue` is reserved for *the* primary action
                    // precisely so it reads as the thing to tap (see
                    // `Theme`), and two of them is one too many. Nothing is
                    // lost: the capsule is larger, labelled, and opens the
                    // same menu.
                    if !entries.isEmpty, !isSelecting {
                        Menu {
                            newReceiptMenuItems
                        } label: {
                            newReceiptButtonLabel
                        }
                        .accessibilityLabel("New Receipt")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if isSelecting {
                        let visibleIDs = Set(visibleEntries.map(\.id))
                        let allSelected = !visibleIDs.isEmpty && visibleIDs.isSubset(of: selectedIDs)
                        Button(allSelected ? "Deselect All" : "Select All") {
                            if allSelected {
                                selectedIDs.subtract(visibleIDs)
                            } else {
                                selectedIDs.formUnion(visibleIDs)
                            }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                // Stacked, not either/or: a delete from Select mode still
                // needs its Undo while the selection bar stays up.
                VStack(spacing: 0) {
                    if let undoableDeletion {
                        undoBanner(count: undoableDeletion.count)
                    }
                    if isSelecting {
                        selectionBar
                    }
                }
            }
        }
        .sheet(item: $newReceiptSource) { source in
            NewReceiptView(source: source, onComplete: reload)
        }
        .sheet(item: $shareBatch) { batch in
            ReceiptShareSheet(urls: batch.urls)
        }
        .sheet(isPresented: $showRecentlyDeleted, onDismiss: reload) {
            NavigationStack {
                RecentlyDeletedView()
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button("Done") { showRecentlyDeleted = false }
                        }
                    }
            }
        }
        .alert(noteSetsAside ? "Review Later" : "Note",
               isPresented: Binding(get: { noteEditingEntry != nil },
                                    set: { if !$0 { noteEditingEntry = nil } }),
               presenting: noteEditingEntry) { entry in
            TextField(noteSetsAside ? "Note (optional)" : "Note", text: $noteDraft)
            Button(noteSetsAside ? "Set Aside" : "Save") {
                saveNote(for: entry)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(noteSetsAside
                 ? "Flags this receipt so it shows up under \"needs review\". Add a note to remind yourself why."
                 : "A reminder for yourself, shown under this receipt. It stays in the app and isn't added to the CSV export.")
        }
        .alert("Nothing to Share", isPresented: $nothingToShare) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("There's no photo or PDF to share — receipts entered by hand don't have one.")
        }
        .fullScreenCover(isPresented: $showPaywall) {
            PaywallView(reason: .outOfFreeReceipts, onFinish: { showPaywall = false })
        }
        .sheet(isPresented: $showSampleReceiptDemo) {
            SampleReceiptDemoView(onDone: { showSampleReceiptDemo = false })
        }
        .fullScreenCover(isPresented: $showBillCapture, onDismiss: {
            // Runs after the cover has fully finished dismissing, so
            // presenting the review sheet here can't collide with that
            // transition still being in flight.
            if let data = pendingCapturedBillData {
                pendingCapturedBillData = nil
                capturedBill = CapturedBill(data: data)
            }
        }) {
            BillCaptureView(
                onCancel: { showBillCapture = false },
                onCaptured: { data in
                    pendingCapturedBillData = data
                    showBillCapture = false
                })
        }
        .sheet(isPresented: $showBillCaptureAIInvite) {
            AIFeatureInviteView(
                title: "Check a Bill needs an AI",
                message: "This reads a bill line-by-line and splits out each item — it needs an AI connected to do that reading. Takes about two minutes to set up.",
                dismiss: { showBillCaptureAIInvite = false })
        }
        .sheet(item: $capturedBill, onDismiss: {
            // Same reasoning as above, in reverse: present the capture
            // cover only once this sheet has fully dismissed.
            if pendingRescan {
                pendingRescan = false
                showBillCapture = true
            }
        }) { bill in
            BillReviewView(
                photoData: bill.data,
                onDone: {
                    capturedBill = nil
                    reload()
                },
                onScanNew: {
                    pendingRescan = true
                    capturedBill = nil
                })
                // Only "Done" or "Scan a New Bill" should close this — an
                // accidental swipe-down was closing it before the user had
                // finished reading.
                .interactiveDismissDisabled(true)
        }
        .sheet(isPresented: $showTotalCategories) {
            TotalCategoriesSheet(categoryStore: categoryStore)
        }
        .sheet(item: $lookAgainEntry) { entry in
            LookAgainSheet(
                entry: entry,
                categoryContext: CategoryStore.shared.description(for: entry.category),
                onDone: { changed in
                    lookAgainEntry = nil
                    if changed { reload() }
                },
                onEdit: {
                    lookAgainEntry = nil
                    // After this sheet has gone, so the two don't collide.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { editingEntry = entry }
                })
        }
        .sheet(item: $editingEntry) { entry in
            EditReceiptView(
                entry: entry,
                onCancel: { editingEntry = nil },
                onComplete: {
                    editingEntry = nil
                    reload()
                })
        }
        .sheet(isPresented: $showCategories, onDismiss: reload) {
            NavigationStack {
                CategoriesView(focusNewCategoryOnAppear: focusNewCategoryOnOpen, onShowReceipts: { category in
                    filterCategory = category
                    showCategories = false
                })
            }
        }
        .onAppear(perform: reload)
        .onChange(of: scenePhase) { if $0 == .active { reload() } }
        .onReceive(NotificationCenter.default.publisher(for: .receiptDropDidUpdateHistory)) { _ in
            reload()
        }
        .sheet(item: $currencyConfirmEntry) { entry in
            CurrencyConfirmSheet(entry: entry, onChoose: { code, remember in
                SubmissionPipeline.confirmCurrency(entry, code: code, rememberForTrip: remember)
                currencyConfirmEntry = nil
                reload()
            }, onDismiss: { currencyConfirmEntry = nil })
        }
        // Picks up a cross-tab filter request from Settings → Categories —
        // see `ReceiptsNavigator`. Cleared immediately after applying so it
        // doesn't reapply on some later, unrelated appearance of this view.
        .onChange(of: receiptsNavigator.pendingCategoryFilter) {
            guard let category = $0 else { return }
            filterCategory = category
            receiptsNavigator.pendingCategoryFilter = nil
        }
        .alert("Delete \(yearPendingDelete.map(String.init) ?? "") Receipts?",
               isPresented: Binding(
                get: { yearPendingDelete != nil },
                set: { if !$0 { yearPendingDelete = nil } }),
               presenting: yearPendingDelete) { year in
            Button("Cancel", role: .cancel) {}
            Button("Back Up, Then Delete", role: .destructive) {
                deleteYear(year)
            }
        } message: { year in
            let count = ArchiveBackupService.entries(inYear: year).count
            Text("A full backup will be made first. Then \(count) receipt\(count == 1 ? "" : "s") from \(String(year)) — including photos — will move to Recently Deleted, where they can be restored for \(RecentlyDeletedStore.retentionDays) days.")
        }
        .alert("Couldn't Delete Year", isPresented: Binding(
            get: { deleteYearError != nil },
            set: { if !$0 { deleteYearError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteYearError ?? "")
        }
        .alert("Year Deleted", isPresented: Binding(
            get: { deleteYearSuccessMessage != nil },
            set: { if !$0 { deleteYearSuccessMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteYearSuccessMessage ?? "")
        }
        .alert("Delete \(monthPendingDelete.map(Self.monthYearLabel) ?? "") Receipts?",
               isPresented: Binding(
                get: { monthPendingDelete != nil },
                set: { if !$0 { monthPendingDelete = nil } }),
               presenting: monthPendingDelete) { monthStart in
            Button("Cancel", role: .cancel) {}
            Button("Back Up, Then Delete", role: .destructive) {
                deleteMonth(monthStart)
            }
        } message: { monthStart in
            let (year, month) = Self.yearMonthComponents(monthStart)
            let count = ArchiveBackupService.entries(inYear: year, month: month).count
            Text("A full backup will be made first. Then \(count) receipt\(count == 1 ? "" : "s") from \(Self.monthYearLabel(monthStart)) — including photos — will move to Recently Deleted, where they can be restored for \(RecentlyDeletedStore.retentionDays) days.")
        }
        .alert("Couldn't Delete Month", isPresented: Binding(
            get: { deleteMonthError != nil },
            set: { if !$0 { deleteMonthError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteMonthError ?? "")
        }
        .alert("Month Deleted", isPresented: Binding(
            get: { deleteMonthSuccessMessage != nil },
            set: { if !$0 { deleteMonthSuccessMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteMonthSuccessMessage ?? "")
        }
    }

    private static func yearMonthComponents(_ date: Date) -> (year: Int, month: Int) {
        let calendar = Calendar.current
        return (calendar.component(.year, from: date), calendar.component(.month, from: date))
    }

    private static func monthYearLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        return formatter.string(from: date)
    }

    /// Mirrors `deleteYear(_:)` exactly, scoped to one month instead of a
    /// whole year — see that function's doc comment for why this isn't
    /// shared with the Settings screen's copy.
    private func deleteMonth(_ monthStart: Date) {
        deleteMonthError = nil
        deleteMonthSuccessMessage = nil
        isDeletingMonth = true
        let (year, month) = Self.yearMonthComponents(monthStart)
        let label = Self.monthYearLabel(monthStart)
        Task {
            do {
                let backupURL = try ArchiveBackupService.buildFullBackup()
                let monthEntries = ArchiveBackupService.entries(inYear: year, month: month)
                for entry in monthEntries {
                    try? RecentlyDeletedStore.moveToTrash(entry)
                }
                await MainActor.run {
                    BackupSettings.lastBackupDate = Date()
                    isDeletingMonth = false
                    reload()
                    deleteMonthSuccessMessage = """
                        Backed up to Files → On My iPhone → Receipts4Tax → Backups → \(backupURL.lastPathComponent)

                        Moved \(monthEntries.count) receipt\(monthEntries.count == 1 ? "" : "s") for \(label) to Recently Deleted.
                        """
                }
            } catch {
                await MainActor.run {
                    isDeletingMonth = false
                    deleteMonthError = "Backup failed, so nothing was deleted: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Same forced-backup-then-delete flow as Settings → Archive & Backup →
    /// Delete Receipts (see `performDeleteYear` there) — kept as a separate
    /// copy rather than a shared helper since the two call sites reload
    /// differently afterward (this screen's own `reload()` vs. that screen's
    /// local `lastBackupDate`/`localBackups` state).
    private func deleteYear(_ year: Int) {
        deleteYearError = nil
        deleteYearSuccessMessage = nil
        isDeletingYear = true
        Task {
            do {
                let backupURL = try ArchiveBackupService.buildFullBackup()
                let yearEntries = ArchiveBackupService.entries(inYear: year)
                for entry in yearEntries {
                    try? RecentlyDeletedStore.moveToTrash(entry)
                }
                await MainActor.run {
                    BackupSettings.lastBackupDate = Date()
                    isDeletingYear = false
                    reload()
                    deleteYearSuccessMessage = """
                        Backed up to Files → On My iPhone → Receipts4Tax → Backups → \(backupURL.lastPathComponent)

                        Moved \(yearEntries.count) receipt\(yearEntries.count == 1 ? "" : "s") for \(year) to Recently Deleted.
                        """
                }
            } catch {
                await MainActor.run {
                    isDeletingYear = false
                    deleteYearError = "Backup failed, so nothing was deleted: \(error.localizedDescription)"
                }
            }
        }
    }

    private func reload() {
        SubmissionPipeline.reflagConfirmedEntriesMissingAmount()
        entries = SubmissionStore.loadHistory()
        // Converts any foreign-currency receipt not yet converted, then
        // posts the update that reloads this list. Nothing to do, no request.
        CurrencyConversionService.convertPendingInBackground()
        // One CSV parse per category, not per row — see commentsByReceipt.
        commentsMap = LocalReceiptStore.commentsByReceipt(
            categories: Array(Set(entries.map(\.category))))
        let suspected = DuplicateDetectionService.findGroups(in: entries).filter {
            !differentPaymentGroupKeys.contains(DuplicateDetectionService.dismissalKey(for: $0))
        }
        duplicateGroups = suspected
        // Settle the suspected pairs by payment reference in the background:
        // reading a photo takes a moment, and only suspected pairs (a handful)
        // are ever read.
        paymentReferenceCheck?.cancel()
        paymentReferenceCheck = Task {
            let settled = await PaymentReference.excludingDifferentPayments(suspected)
            guard !Task.isCancelled else { return }
            let settledKeys = Set(settled.map(DuplicateDetectionService.dismissalKey(for:)))
            await MainActor.run {
                for group in suspected where !settledKeys.contains(DuplicateDetectionService.dismissalKey(for: group)) {
                    differentPaymentGroupKeys.insert(DuplicateDetectionService.dismissalKey(for: group))
                }
                duplicateGroups = settled
            }
        }
        let queued = SubmissionStore.loadQueue().filter(\.isPending)
        // A held entry past its grace period is no longer waiting for the
        // night — the next foreground takes it — so it counts as imminent,
        // which is what the user will actually observe.
        waitingLater = queued.filter { $0.isHeld && !$0.heldLongEnoughToForce }.count
        waitingSoon = queued.count - waitingLater
    }

    /// The AI-written Comments for this entry (its per-receipt summary), or
    /// empty if the CSV row is gone or had no comments.
    private func summary(for entry: HistoryEntry) -> String {
        commentsMap[LocalReceiptStore.commentsKey(
            category: entry.category, vendor: entry.vendor, workDate: entry.workDate,
            amount: entry.amount, receiptFilename: entry.receiptLink)] ?? ""
    }

    /// `categoryFilterRow` wrapped for use as the List's own first row
    /// (rather than a sibling VStack element) — the List needs to be the
    /// single scrollable view directly under the navigation title for
    /// .searchable's pull-down-to-reveal / scroll-to-hide behavior to work;
    /// splitting the pills into a separate VStack sibling broke that.
    private var categoryPillRow: some View {
        categoryFilterRow
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    /// Horizontal row of tappable category pills — tap one to filter the
    /// tree down to just that category, tap "All" (or the same pill again)
    /// to clear the filter. Wrapped in a `ScrollViewReader` so a filter set
    /// from elsewhere (the Categories sheet's Receipts row) scrolls the
    /// newly-selected pill into view instead of leaving it offscreen.
    private var categoryFilterRow: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterPill(label: "All", isSelected: filterCategory == nil) {
                        filterCategory = nil
                    }
                    .id(String?.none as String?)
                    ForEach(categoryStore.categories, id: \.self) { category in
                        filterPill(label: category, isSelected: filterCategory == category,
                                   mode: categoryStore.allViewMode(for: category)) {
                            filterCategory = (filterCategory == category) ? nil : category
                        }
                        .id(String?.some(category))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .onChange(of: filterCategory) { newValue in
                withAnimation {
                    proxy.scrollTo(newValue, anchor: .center)
                }
            }
        }
    }

    private func filterPill(label: String, isSelected: Bool,
                            mode: CategoryStore.AllViewMode = .showAndCount,
                            action: @escaping () -> Void) -> some View {
        let leftOut = mode != .showAndCount
        return Button(action: action) {
            HStack(spacing: 4) {
                if leftOut {
                    mode.mark
                        .accessibilityHidden(true)
                }
                Text(label)
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? Theme.skyBlueBright : Color.gray.opacity(0.15))
            .foregroundStyle(isSelected ? .white : .primary)
            .clipShape(Capsule())
            // Left out of the total: dimmed, so it reads as switched off.
            .opacity(leftOut && !isSelected ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode == .hide ? "\(label), hidden under All"
                            : leftOut ? "\(label), left out of total" : label)
    }

    /// Collapses every month (which also hides the days beneath it) while
    /// leaving Year headers visible and expandable — a compact overview
    /// rather than hiding everything, including the years themselves.
    private func collapseAllToYears() {
        let years = YearGroup.build(from: filteredEntries, groupByWorkDate: groupByWorkDate)
        collapsed = Set(years.flatMap { year in year.months.map { AnyHashable(TreeID.month($0.id)) } })
    }

    /// Runs off the main thread — same reasoning as `DuplicateReviewView
    /// .delete`: `RecentlyDeletedStore.moveToTrash` rewrites the category's CSV
    /// through `NSFileCoordinator`, which can genuinely stall for a few
    /// seconds under contention (e.g. the Files app browsing the same
    /// folder). Calling it synchronously from the swipe action froze the
    /// whole screen for however long that took.
    ///
    /// Deleted receipts go to Recently Deleted, and the Undo banner offers
    /// them straight back for a few seconds.
    private func delete(_ entry: HistoryEntry) {
        delete([entry])
    }

    private func delete(_ toDelete: [HistoryEntry]) {
        Task {
            let deleted = toDelete.filter { (try? RecentlyDeletedStore.moveToTrash($0)) != nil }
            await MainActor.run {
                selectedIDs.subtract(deleted.map(\.id))
                reload()
                if !deleted.isEmpty { offerUndo(for: deleted) }
            }
        }
    }

    private func offerUndo(for deleted: [HistoryEntry]) {
        withAnimation { undoableDeletion = deleted }
        UIAccessibility.post(notification: .announcement,
                             argument: deleted.count == 1 ? "Receipt deleted" : "\(deleted.count) receipts deleted")
        undoDismissTask?.cancel()
        undoDismissTask = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { withAnimation { undoableDeletion = nil } }
        }
    }

    private func undoDeletion() {
        guard let deleted = undoableDeletion else { return }
        undoDismissTask?.cancel()
        withAnimation { undoableDeletion = nil }
        let ids = Set(deleted.map(\.id))
        Task {
            let items = RecentlyDeletedStore.items().filter { ids.contains($0.id) }
            let categories = RecentlyDeletedStore.restore(items)
            await MainActor.run {
                for category in categories { categoryStore.add(category) }
                reload()
            }
        }
    }

    private func share(_ toShare: [HistoryEntry]) {
        let urls = ReceiptSharing.prepareFiles(for: toShare)
        if urls.isEmpty {
            nothingToShare = true
        } else {
            shareBatch = ReceiptShareBatch(urls: urls)
        }
    }

    /// The receipts Select All acts on: whatever the current search or
    /// category filter is showing.
    private var visibleEntries: [HistoryEntry] {
        isSearching || reviewFilterActive ? effectiveSearchResults : filteredEntries
    }

    /// Selected receipts in list order.
    private var selectedEntries: [HistoryEntry] {
        entries.filter { selectedIDs.contains($0.id) }
    }

    @ViewBuilder
    private func receiptRow(_ entry: HistoryEntry) -> some View {
        let isWeekend = Self.isWeekend(entry)
        let row = ReceiptRow(entry: entry, onReview: { editingEntry = entry },
                             onConfirm: { confirmReviewed(entry) },
                             onEdit: { editingEntry = entry },
                             onEditNote: { promptForNote(entry, settingAside: false) },
                             isDuplicate: duplicateEntryIDs.contains(entry.id),
                             weekendDay: isWeekend ? Self.weekdayAbbreviation(entry) : nil,
                             currencyCode: entry.displayCurrencyCode(fallback: appCurrency),
                             homeCurrencyCode: appCurrency.resolvedCode,
                             onConfirmCurrency: { currencyConfirmEntry = entry })
        Group {
            if isSelecting {
                let isSelected = selectedIDs.contains(entry.id)
                Button {
                    if isSelected { selectedIDs.remove(entry.id) } else { selectedIDs.insert(entry.id) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? Theme.actionBlue : Color.secondary)
                            .accessibilityHidden(true)
                        // The row's own taps (preview, Looks Good, …) are off
                        // while selecting — the whole row is the toggle.
                        row.allowsHitTesting(false)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                row
            }
        }
        // A light wash on top of the SAT/SUN badge, so a weekend stands out
        // while scrolling — the badge carries it for anyone who can't see
        // the tint.
        .listRowBackground(isWeekend ? Theme.weekend.opacity(0.12) : nil)
    }

    /// "SAT" or "SUN" for the badge on a weekend receipt.
    static func weekdayAbbreviation(_ entry: HistoryEntry) -> String {
        let weekday = Calendar(identifier: .gregorian).component(.weekday, from: ArchiveBackupService.periodDate(for: entry))
        return weekday == 1 ? "SUN" : "SAT"
    }

    private var selectionBar: some View {
        HStack {
            Button {
                share(selectedEntries)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .disabled(selectedIDs.isEmpty)
            Spacer()
            Text(selectedIDs.isEmpty ? "Select Receipts" : "\(selectedIDs.count) Selected")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button(role: .destructive) {
                delete(selectedEntries)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(selectedIDs.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func undoBanner(count: Int) -> some View {
        HStack {
            Text(count == 1 ? "Receipt deleted" : "\(count) receipts deleted")
                .font(.subheadline)
            Spacer()
            Button("Undo", action: undoDeletion)
                .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Dismisses a `.needsReview` flag in place — for when the tester looks
    /// at the already-extracted vendor/amount/date and decides it was right
    /// all along, so the only thing worth doing is clearing the flag, not
    /// resaving the whole entry through Edit. Unlike `delete`, this never
    /// touches the CSV or filesystem — `SubmissionPipeline.confirmReviewed`
    /// only rewrites the App Group History store, which is fast enough to
    /// call straight from the main thread, no `Task`/off-main hop needed.
    private func confirmReviewed(_ entry: HistoryEntry) {
        SubmissionPipeline.confirmReviewed(entry)
        reload()
    }

    /// Opens the note alert. From the Review Later swipe it's also the way
    /// in to setting a receipt aside (the note is optional, so that's one
    /// extra tap); from anywhere else it only edits the note.
    private func promptForNote(_ entry: HistoryEntry, settingAside: Bool) {
        noteDraft = entry.note
        noteSetsAside = settingAside && entry.verificationStatus != .needsReview
        noteEditingEntry = entry
    }

    /// The mirror of `confirmReviewed`: sets a receipt aside because the user
    /// wants to come back to it, not because anything is known to be wrong
    /// with it. Same in-place status flip, same no-CSV, same main-thread call.
    /// Without `noteSetsAside` only the note changes — including to empty,
    /// which is how a note is removed.
    private func saveNote(for entry: HistoryEntry) {
        if noteSetsAside {
            SubmissionPipeline.flagForReview(entry, note: noteDraft)
        } else {
            SubmissionPipeline.setNote(entry, noteDraft)
        }
        reload()
    }

    /// Flattens the Year > Month > Day > receipt tree into a single list of
    /// rows, skipping children of anything collapsed. Every row shares the
    /// same list-row insets, so headers and receipts all share one left
    /// margin instead of the staircase indent `DisclosureGroup` nesting gives.
    private func flatRows(from years: [YearGroup]) -> [Row] {
        var rows: [Row] = []
        for year in years {
            let yearID = AnyHashable(TreeID.year(year.id))
            rows.append(Row(id: yearID, kind: .year(year)))
            guard !collapsed.contains(yearID) else { continue }
            for month in year.months {
                let monthID = AnyHashable(TreeID.month(month.id))
                rows.append(Row(id: monthID, kind: .month(month)))
                guard !collapsed.contains(monthID) else { continue }
                for day in month.days {
                    let dayID = AnyHashable(TreeID.day(day.id))
                    rows.append(Row(id: dayID, kind: .day(day)))
                    guard !collapsed.contains(dayID) else { continue }
                    for entry in day.entries {
                        rows.append(Row(id: AnyHashable(entry.id), kind: .entry(entry)))
                    }
                }
            }
        }
        return rows
    }

    @ViewBuilder
    private func rowView(for row: Row) -> some View {
        switch row.kind {
        case .year(let year):
            HeaderRow(label: year.label, font: .title3.bold(), level: 0,
                     isExpanded: expandedBinding(for: row.id))
        case .month(let month):
            HeaderRow(label: month.label, font: .headline, level: 1,
                     isExpanded: expandedBinding(for: row.id))
        case .day(let day):
            HeaderRow(label: day.label, font: .subheadline.bold(), level: 2,
                     isExpanded: expandedBinding(for: row.id))
        case .entry(let entry):
            receiptRow(entry)
        }
    }

    private func expandedBinding(for id: AnyHashable) -> Binding<Bool> {
        Binding(
            get: { !collapsed.contains(id) },
            set: { isExpanded in
                if isExpanded { collapsed.remove(id) } else { collapsed.insert(id) }
            })
    }

    /// Header row identity, tagged by tier. A month's id is its first day
    /// at midnight — the very same `Date` as the day group for the 1st —
    /// so untagged, the two rows shared an id: SwiftUI drew the day label
    /// in the month's place ("1st, Tuesday" twice, no month name) and
    /// collapsing either one collapsed both.
    private enum TreeID: Hashable {
        case year(Int)
        case month(Date)
        case day(Date)
    }

    private struct Row: Identifiable {
        let id: AnyHashable
        let kind: Kind
        enum Kind {
            case year(YearGroup)
            case month(MonthGroup)
            case day(DayGroup)
            case entry(HistoryEntry)
        }

        /// Header rows carry their own font and read as structure, not
        /// content, so they get tighter vertical insets than receipt rows —
        /// with the day header (the one repeated most often, once per day
        /// with receipts) tightest of all. Previously every row shared a
        /// flat 8pt top/bottom, which meant three stacked headers
        /// (year → month → day) spent ~48pt of fixed padding before the
        /// first receipt appeared.
        var baseVerticalInset: CGFloat {
            switch kind {
            case .year: return 6
            case .month: return 4
            case .day: return 3
            // A typical receipt row is a single line of text carrying ~28pt
            // of padding around it (this inset top and bottom, plus
            // ReceiptRow's own vertical padding) — two thirds of the row's
            // height was empty space rather than content.
            case .entry: return 5
            }
        }
    }
}

/// A collapsible year/month/day header. `level` steps the label in slightly
/// per depth (year 0, month 1, day 2) while receipt rows stay unindented, so
/// the tree reads top-to-bottom without the badge/vendor line drifting.
private struct HeaderRow: View {
    let label: String
    let font: Font
    let level: Int
    @Binding var isExpanded: Bool

    /// Year stays the colored anchor of the hierarchy; Month goes quieter
    /// and uppercase-tracked (Oura-style micro-label) so it reads as
    /// structure rather than competing with the year for attention. Day
    /// deliberately sits in normal case with no tracking — with the month
    /// name dropped from its label (it's already said one tier up), giving
    /// day the same uppercase-tracked treatment as month made every level
    /// of the tree shout the same way; normal case is what makes the three
    /// tiers read as a hierarchy rather than three repeats of one style.
    private var color: Color { level <= 1 ? Theme.skyBlue : .secondary }

    var body: some View {
        HStack {
            Text(label)
                .font(font)
                .foregroundStyle(color)
                .textCase(level == 1 ? .uppercase : nil)
                .tracking(level == 1 ? 0.6 : 0)
                .padding(.leading, CGFloat(level) * 14)
            Spacer()
            Image(systemName: "chevron.down")
                // .caption2 rather than .caption: the chevron sets the row's
                // minimum height whenever it's taller than the label, which
                // for the day header (.subheadline) it otherwise is — so the
                // smallest, most-repeated header row was being held open by
                // its own disclosure arrow.
                .font(.caption2.weight(.bold))
                .foregroundStyle(color)
                .rotationEffect(.degrees(isExpanded ? 0 : -90))
                // The rotation is how a sighted user reads expanded/collapsed;
                // stated in the row's own accessibility value below instead,
                // so the glyph itself carries no separate announcement.
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
        }
        // Without this, VoiceOver reads the label and the (now-hidden)
        // chevron as two separate elements and exposes neither as
        // activatable — collapsing/expanding was only reachable by sighted
        // tap. Combining makes the whole row one element whose "activate"
        // action fires the same `onTapGesture` above.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Tree grouping

private struct DayGroup: Identifiable {
    let id: Date
    let label: String
    let entries: [HistoryEntry]
}

private struct MonthGroup: Identifiable {
    let id: Date
    let label: String
    let days: [DayGroup]
}

private struct YearGroup: Identifiable {
    let id: Int
    let label: String
    let months: [MonthGroup]

    /// Groups entries by calendar day, then month, then year, each sorted
    /// newest-first, with day labels like "14th, Tuesday" — the month is
    /// left off since the month tier directly above already names it. When
    /// `groupByWorkDate` is true, entries group by the date printed on the
    /// receipt instead of when it was scanned; entries with a missing or
    /// unparseable work date fall back to their scan date so nothing goes
    /// missing from the tree.
    static func build(from entries: [HistoryEntry], groupByWorkDate: Bool) -> [YearGroup] {
        let calendar = Calendar.current
        let monthFormatter = DateFormatter()
        monthFormatter.dateFormat = "MMMM"
        let weekdayFormatter = DateFormatter()
        weekdayFormatter.dateFormat = "EEEE"
        let workDateFormatter = DateFormatter()
        workDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        workDateFormatter.dateFormat = AppConstants.sheetDateFormat

        func groupingDate(for entry: HistoryEntry) -> Date {
            if groupByWorkDate, !entry.workDate.isEmpty,
               let parsed = workDateFormatter.date(from: entry.workDate) {
                return calendar.startOfDay(for: parsed)
            }
            return calendar.startOfDay(for: entry.timestamp)
        }

        let byDay = Dictionary(grouping: entries, by: groupingDate)
        let days: [(date: Date, group: DayGroup)] = byDay.map { date, items in
            let dayNumber = calendar.component(.day, from: date)
            // The month is already the tier directly above this one in the
            // tree ("SEPTEMBER" → "2nd, Wednesday"), so repeating it here
            // was pure noise — "September" said twice in three rows. Day
            // and weekday are what's actually new information at this
            // level.
            let label = "\(dayNumber)\(ordinalSuffix(dayNumber)), \(weekdayFormatter.string(from: date))"
            let sorted = items.sorted { $0.timestamp > $1.timestamp }
            return (date, DayGroup(id: date, label: label, entries: sorted))
        }

        let byMonth = Dictionary(grouping: days) { calendar.dateInterval(of: .month, for: $0.date)?.start ?? $0.date }
        let months: [(date: Date, group: MonthGroup)] = byMonth.map { monthStart, dayEntries in
            let sortedDays = dayEntries.sorted { $0.date > $1.date }.map { $0.group }
            return (monthStart, MonthGroup(id: monthStart, label: monthFormatter.string(from: monthStart), days: sortedDays))
        }

        let byYear = Dictionary(grouping: months) { calendar.component(.year, from: $0.date) }
        let years: [YearGroup] = byYear.map { year, monthEntries in
            let sortedMonths = monthEntries.sorted { $0.date > $1.date }.map { $0.group }
            return YearGroup(id: year, label: String(year), months: sortedMonths)
        }
        return years.sorted { $0.id > $1.id }
    }

    private static func ordinalSuffix(_ day: Int) -> String {
        switch (day % 10, day % 100) {
        case (1, let hundreds) where hundreds != 11: return "st"
        case (2, let hundreds) where hundreds != 12: return "nd"
        case (3, let hundreds) where hundreds != 13: return "rd"
        default: return "th"
        }
    }
}

// MARK: - Filter chip

/// The plain chip and the Needs Review "you're in a subset, here's the way
/// out" chip used to be one function, styled the same low-contrast capsule.
/// A new or busy user tapping into the Needs Review filter had no cue they'd
/// left the main list, and the only exit was a 12pt glyph inside that same
/// quiet capsule — easy to miss, harder to hit. `attention` gets its own
/// struct (not just an `if` inside the old function) because the pulse needs
/// `@State` to drive the animation and `@Environment` to know when not to.
private struct FilterChipView: View {
    let label: String
    /// Filled orange background + white text. Orange is a semantic colour
    /// elsewhere in this app — the needs-review row status icons and banner
    /// — meaning "needs review". Only the Needs Review chip is allowed to
    /// claim it; a date or amount filter chip is not a review state, and
    /// painting it orange would tell the user something false. Kept
    /// separate from `pulses` for exactly that reason.
    var attention: Bool = false
    /// The neutral "this list is filtered, here's the way out" pulse
    /// (`.opacity`/`.scaleEffect`, guarded by Reduce Motion). Safe to reuse
    /// on any chip regardless of its fill colour — unlike `attention`, it
    /// carries no meaning about *why* the list is filtered.
    var pulses: Bool = false
    /// Start offset for the pulse, so chips sharing a row don't breathe in
    /// lockstep. Only the delay varies — the duration below stays 0.9 for
    /// every chip. A fixed duration plus a fixed offset is a permanent
    /// relationship (a wave that always ripples the same way, left to
    /// right); different durations would drift in and out of phase over
    /// time and read as unrelated chips blinking rather than one
    /// filtered-list signal. Don't "fix" this by varying the duration.
    var pulseDelay: Double = 0
    let onRemove: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    var body: some View {
        HStack(spacing: 4) {
            Text(label).font(.caption.weight(.semibold))
            Button(action: onRemove) {
                // Deliberately back to the glyph's own size, not a 44pt hit
                // target: the enlarged frame forced this HStack — and the
                // whole capsule — taller and wider on screen, which is what
                // the user asked to have reverted. The pulse and the orange
                // fill above are what actually solve "I can't find the way
                // out" here; don't re-enlarge this to try to solve it again.
                Image(systemName: "xmark.circle.fill").font(.caption2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(label) filter")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(attention ? Color.orange : Theme.skyBlueBright.opacity(0.15))
        .foregroundStyle(attention ? Color.white : Theme.skyBlue)
        .clipShape(Capsule())
        .opacity(pulses && isPulsing ? 0.6 : 1.0)
        .scaleEffect(pulses && isPulsing ? 1.05 : 1.0)
        .onAppear {
            // Reduce Motion gets the same filled-orange prominence (when
            // `attention` is set) or the same flat capsule (when it isn't)
            // — that's what actually solves "I don't realize I'm in a
            // filtered list" — just without the movement driving it.
            // Shipping a pulse that ignores this setting isn't an option;
            // the animation is an accelerator on top of the styling, not a
            // substitute for it.
            guard pulses, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true).delay(pulseDelay)) {
                isPulsing = true
            }
        }
    }
}

// MARK: - Row

private struct ReceiptRow: View {
    let entry: HistoryEntry
    let onReview: () -> Void
    let onConfirm: () -> Void
    /// Opens Edit for this entry on the parent screen — rows can't present
    /// `EditReceiptView` themselves because `editingEntry`/its sheet live up
    /// on `ReceiptsView`. Same callback-up pattern as `onReview`/`onConfirm`.
    let onEdit: () -> Void
    /// Opens the note alert on the parent — same callback-up pattern.
    let onEditNote: () -> Void
    var isDuplicate: Bool = false
    /// "SAT"/"SUN" when the receipt is dated on a weekend, shown as a badge
    /// beside the category tag; nil on weekdays.
    var weekendDay: String? = nil
    /// The receipt's own currency, or the user's setting for one saved
    /// before currencies were recorded (`HistoryEntry.displayCurrencyCode`),
    /// resolved by `ReceiptsView` because that's where the `@AppStorage`
    /// setting lives. `nil` means the device's own currency.
    var currencyCode: String? = nil
    /// The user's home currency, for the "≈ $61.40" line under a foreign
    /// amount. nil hides it.
    var homeCurrencyCode: String? = nil
    /// Opens "Which currency is this?" for a receipt whose currency was
    /// guessed — same callback-up pattern as `onEditNote`.
    var onConfirmCurrency: () -> Void = {}

    /// "$61.40" for a foreign receipt converted at the rate on its date,
    /// "$61.85 charged" when the user typed in the actual card charge, nil
    /// for a receipt in the home currency or not converted yet.
    private var conversionText: String? {
        guard let home = homeCurrencyCode, entry.hasAmount, currencyCode != home,
              entry.convertedCode == home,
              let value = DuplicateDetectionService.amountValue(entry.convertedAmount) else { return nil }
        let formatted = Self.rowAmountString(String(format: "%.2f", value), currencyCode: home)
        return entry.convertedIsActual ? "\(formatted) charged" : formatted
    }

    /// Sibling to `ReceiptsView.currencyString`, not a reuse of it — that one
    /// rounds to whole dollars for the big header total ("$36,454"); a row
    /// figure needs the cents a receipt actually has, so this fixes both
    /// `minimumFractionDigits` and `maximumFractionDigits` at 2. Both still
    /// go through `NumberFormatter` so grouping separators and the currency
    /// symbol come from the same place the header's do, instead of the
    /// hardcoded "$" this replaces.
    ///
    /// Falls back to the raw stored string, never to "0.00" or a blank cell,
    /// when the string doesn't parse as a number — `entry.amount` is a
    /// free-form `String`, and in a tax app silently showing a wrong figure
    /// is worse than showing an unformatted one.
    private static func rowAmountString(_ raw: String, currencyCode: String?) -> String {
        guard let value = Double(raw) else { return raw }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        if let currencyCode {
            formatter.currencyCode = currencyCode
        }
        return formatter.string(from: NSNumber(value: value)) ?? raw
    }

    @State private var showPreview = false
    /// Set when the user taps the preview's summary bar, and acted on only
    /// once the preview sheet has actually finished dismissing (see the
    /// `onDismiss` below).
    @State private var editAfterPreview = false
    @State private var missingFileAlert = false
    @State private var missingCSVAlert = false

    // Scale with the ambient text-size setting (System default, or the
    // AppTextSize override applied at the TabView root) rather than staying
    // fixed at 6pt regardless — plain Dynamic Type only scales text itself,
    // so without this the row's own chrome would stay exactly as tall at
    // Small as at Large, and the text-size picker would barely change how
    // many receipts fit on screen. At Medium (the default) these evaluate to
    // exactly 6, unchanged from before.
    @ScaledMetric(relativeTo: .subheadline) private var rowSpacing: CGFloat = 4
    @ScaledMetric(relativeTo: .subheadline) private var verticalPadding: CGFloat = 4

    private var isManualEntry: Bool { entry.receiptLink == SubmissionPipeline.manualEntryLabel }
    private var isScannedText: Bool { entry.receiptLink == SubmissionPipeline.scannedTextLabel }
    private var hasPrimaryFile: Bool {
        !entry.receiptLink.isEmpty && !SubmissionPipeline.isPlaceholderLabel(entry.receiptLink)
    }
    /// Whether tapping the row should open a preview at all — true if there's
    /// a real primary file, or (even for manual/scanned-text entries with no
    /// primary photo) if extras were attached after the fact via Edit.
    private var hasFile: Bool { hasPrimaryFile || !entry.extraFiles.isEmpty }

    /// Same three mutually-exclusive cases and paperclip-count logic as
    /// before (manual entries and scanned-text entries count only their
    /// extras; a receipt with a real primary file counts extras + 1) — just
    /// placed inline in the main row instead of claiming a full line of its
    /// own. Icon sizing/color per case is unchanged too, including
    /// `doc.text.magnifyingglass` deliberately having no `.font()` override
    /// (renders at the default, slightly larger icon size).
    @ViewBuilder
    private var sourceIndicator: some View {
        if isManualEntry {
            if !entry.extraFiles.isEmpty {
                Label("\(entry.extraFiles.count)", systemImage: "paperclip")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "pencil")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else if isScannedText {
            if !entry.extraFiles.isEmpty {
                Label("\(entry.extraFiles.count)", systemImage: "paperclip")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "text.viewfinder")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else if hasFile {
            if !entry.extraFiles.isEmpty {
                Label("\(entry.extraFiles.count + 1)", systemImage: "paperclip")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            // Secondary, like the pencil and text.viewfinder markers above.
            // It used to be skyBlue, which made it read as a button of its
            // own — testers tried to tap it separately from the row, and
            // couldn't tell it apart from the Looks Good action below it.
            // It is only a marker ("this receipt has a photo"); the whole row
            // is what opens it.
            Image(systemName: "doc.text.magnifyingglass")
                .foregroundStyle(.secondary)
        }
    }

    /// The tappable pill under a review reason ("Looks Good" / "Add Amount").
    /// See the comments at its call site for why it is drawn by hand on a
    /// .plain button and uses an HStack rather than a Label.
    private func reviewActionPill(_ title: String, systemImage: String, color: Color,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                Text(title)
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(color.opacity(0.18), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: rowSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button {
                    openCategoryCSV()
                } label: {
                    // Back to the accent color per user preference — sharper
                    // corners and tighter padding than the original for a
                    // sleeker, Oura-like tag rather than a soft badge.
                    Text(entry.category)
                        .font(.caption2.weight(.heavy))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Theme.skyBlueBright)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                }
                .buttonStyle(.plain)
                .fixedSize()
                if isDuplicate {
                    // Same visual language as the category tag right next to
                    // it (same font/padding/corner treatment) so it reads as
                    // a sibling badge, not a different kind of UI element —
                    // just a different, alarm-toned color to stand apart.
                    Text("DUP")
                        .font(.caption2.weight(.heavy))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.indigo)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                        .fixedSize()
                }
                if let weekendDay {
                    // Same badge treatment as DUP, in the weekend color.
                    Text(weekendDay)
                        .font(.caption2.weight(.heavy))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Theme.weekend)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                        .fixedSize()
                }
                Text(entry.vendor.isEmpty ? "Unknown vendor" : entry.vendor)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if entry.verificationStatus == .needsReview {
                    // Static, not pulsing — the aggregate "N receipts need
                    // review" banner above the list is now the primary,
                    // calmer way this gets surfaced; this stays as a quiet
                    // per-row marker for browsing the tree directly.
                    Button(action: onReview) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Review flagged receipt")
                } else if entry.verificationStatus == .verified {
                    // Color alone (green) is how this reads to sighted users —
                    // without an explicit label a screen reader gets nothing,
                    // since the glyph itself has no default accessible text.
                    ZStack {
                        Circle().fill(Color.green)
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .black))
                            .foregroundStyle(.black)
                    }
                    .frame(width: 18, height: 18)
                    .accessibilityLabel("Verified")
                }
                // Folded into the main line rather than a line of its own —
                // it's purely an affordance (the whole row is already
                // tappable), not information that needs its own vertical
                // space. This is what actually shrinks row height; the
                // text-size setting alone couldn't, since Dynamic Type only
                // scales text, not a whole extra line.
                sourceIndicator
                if entry.hasAmount {
                    // A tax record is read by its amounts, and a vertical run
                    // of them only scans as a column when every digit lines
                    // up — monospacedDigit() is what keeps a "1" from being
                    // narrower than an "8" from row to row. layoutPriority
                    // and fixedSize make sure it's the vendor name (variable,
                    // less critical) that truncates under width pressure,
                    // never the figure itself.
                    Text(Self.rowAmountString(entry.amount, currencyCode: currencyCode))
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .layoutPriority(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    // Said in words rather than left blank or shown as $0.00:
                    // a blank looks like a layout glitch, and $0.00 reads as
                    // a real, finished amount. The stored value stays empty
                    // — see `HistoryEntry.hasAmount`.
                    Text("No amount")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                        .layoutPriority(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            if entry.currencyGuessed || conversionText != nil {
                HStack(spacing: 8) {
                    if entry.currencyGuessed {
                        Button(action: onConfirmCurrency) {
                            Label("Currency guessed · tap to confirm", systemImage: "questionmark.circle")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.orange.opacity(0.15)))
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                    if let conversionText {
                        Text(conversionText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !entry.note.isEmpty {
                // Its own line in the primary color, set apart from the
                // orange review reason below: that's the app talking, this is
                // the user's own reminder.
                NoteCallout(text: entry.note, lineLimit: 3)
            }
            if entry.verificationStatus == .needsReview, !entry.reviewReason.isEmpty {
                VStack(alignment: .trailing, spacing: 6) {
                    Text("Needs review — \(entry.reviewReason)")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.trailing)
                    // Right where the flag is actually read, not just on a
                    // swipe gesture someone might never discover — this is
                    // the moment they're already deciding whether the flag
                    // is worth acting on.
                    //
                    // Bordered, on its own line, with a plain checkmark. As
                    // green text with a filled check circle beside the
                    // reason, testers read it as the app's verdict ("looks
                    // good") rather than a button — on a row that also says
                    // "Needs review" — and the filled circle is the verified
                    // badge's glyph. A tax record the user believes was
                    // cleared, but wasn't, is the worst way this can fail.
                    //
                    // An HStack, not a Label: inside a List row, Label gets
                    // the list's icon column — a wide gap before the text and
                    // an accent-blue icon that ignores the button's tint.
                    //
                    // The pill is drawn by hand on a .plain button rather than
                    // using .buttonStyle(.bordered): in a List row, a button
                    // with any style but .plain/.borderless can take over the
                    // whole row's tap, and then tapping the row to open the
                    // photo would silently clear the review flag.
                    //
                    // With no amount there is nothing to call good —
                    // confirmReviewed refuses it — so the same spot offers
                    // the fix instead, in the review orange.
                    HStack(spacing: 8) {
                        reviewActionPill(entry.note.isEmpty ? "Add Note" : "Edit Note",
                                         systemImage: "quote.opening", color: .secondary, action: onEditNote)
                        if entry.hasAmount {
                            reviewActionPill("Looks Good", systemImage: "checkmark",
                                             color: .green, action: onConfirm)
                                .accessibilityHint("Clears the review flag")
                        } else {
                            reviewActionPill("Add Amount", systemImage: "dollarsign",
                                             color: .orange, action: onEdit)
                                .accessibilityHint("Opens the receipt to enter its amount")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.vertical, verticalPadding)
        .contentShape(Rectangle())
        .onTapGesture {
            guard hasFile else { return }
            if LocalReceiptStore.existingFileURL(category: entry.category, filename: entry.receiptLink) != nil {
                showPreview = true
            } else {
                missingFileAlert = true
            }
        }
        // Merges the row's internal fragments into one VoiceOver utterance
        // (see `accessibilitySummary`) — this also silences the category
        // tag and flag/confirm buttons as individually-focusable elements,
        // so their actions are re-exposed here as custom actions rather
        // than simply lost. Delete/Edit/Confirm/Review-Later stay reachable
        // as-is: those come from `.swipeActions` on this row's container in
        // `ReceiptsView`, which iOS already surfaces as VoiceOver actions
        // independent of this row's own internal structure.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityAction(named: "Open Category Log") { openCategoryCSV() }
        .accessibilityAction(named: entry.note.isEmpty ? "Add Note" : "Edit Note") { onEditNote() }
        .accessibilityActions {
            if entry.currencyGuessed { Button("Confirm Currency", action: onConfirmCurrency) }
        }
        // `onDismiss`, deliberately — do NOT "simplify" this into calling
        // `onEdit()` straight from the tap. Edit is presented by a different
        // sheet (`.sheet(item: $editingEntry)`) on `ReceiptsView`, and SwiftUI
        // won't reliably present a second sheet while this one is still up:
        // the request is either dropped or fights the dismissal. So the tap
        // only records the intent and dismisses; `onDismiss` fires after the
        // preview is genuinely gone, which is the deterministic moment the
        // Edit sheet is free to present.
        .sheet(isPresented: $showPreview, onDismiss: {
            guard editAfterPreview else { return }
            editAfterPreview = false
            onEdit()
        }) {
            let urls = previewURLs()
            if !urls.isEmpty {
                ReceiptPreviewSheet(entry: entry, urls: urls, onEdit: {
                    editAfterPreview = true
                    showPreview = false
                })
            }
        }
        .alert("File not found", isPresented: $missingFileAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("\(entry.receiptLink) couldn't be located — it may have been moved or deleted in the Files app.")
        }
        .alert("CSV not found", isPresented: $missingCSVAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("No log file yet for \(entry.category) — open the app once to let it save, then try again.")
        }
    }

    /// One sentence covering everything the row's separate fragments (category
    /// tag, DUP badge, vendor, amount, flag) otherwise convey only visually or
    /// through color — combined below via `.accessibilityElement(children:
    /// .combine)` so VoiceOver reads a receipt as a single coherent statement
    /// instead of five disconnected swipes through unrelated-sounding text.
    private var accessibilitySummary: String {
        var parts = [entry.category, entry.vendor.isEmpty ? "Unknown vendor" : entry.vendor]
        // Same formatter as the visual amount, so VoiceOver reads the row
        // consistently with what's on screen instead of the old raw-"$"
        // string ("$1001.00" spoken while the row shows "$1,001.00").
        if entry.hasAmount {
            parts.append(Self.rowAmountString(entry.amount, currencyCode: currencyCode))
        } else {
            parts.append("No amount")
        }
        if let conversionText {
            // Spoken, the estimate still needs saying — there's no
            // second currency on screen to show it's a conversion.
            parts.append(entry.convertedIsActual ? conversionText : "about \(conversionText)")
        }
        if entry.currencyGuessed { parts.append("currency guessed") }
        if isDuplicate { parts.append("possible duplicate") }
        if let weekendDay { parts.append(weekendDay == "SUN" ? "weekend, Sunday" : "weekend, Saturday") }
        if !entry.note.isEmpty { parts.append("note: \(entry.note)") }
        switch entry.verificationStatus {
        case .needsReview:
            parts.append(entry.reviewReason.isEmpty ? "needs review" : "needs review: \(entry.reviewReason)")

        case .verified:
            parts.append("verified")
        case .none:
            break
        }
        return parts.joined(separator: ", ")
    }

    private func previewURLs() -> [URL] { ReceiptPreviewSheet.urls(for: entry) }

    /// Deep-links into the Files app at this category's CSV log using the
    /// `shareddocuments://` scheme (works for files in the app's own visible
    /// Documents directory).
    private func openCategoryCSV() {
        guard let fileURL = LocalReceiptStore.documentsLogFileURL(category: entry.category),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            missingCSVAlert = true
            return
        }
        let urlString = fileURL.absoluteString.replacingOccurrences(of: "file://", with: "shareddocuments://")
        guard let filesURL = URL(string: urlString) else {
            missingCSVAlert = true
            return
        }
        UIApplication.shared.open(filesURL)
    }
}

/// Shown in place of an AI-only feature (currently just Check a Bill) when no
/// provider is configured — invites the user into the Connect AI wizard
/// rather than either hiding the entry point or letting them hit a raw error
/// partway through. Not reused for every AI-only feature (search and
/// classify show an inline message instead, since they have a "keep going
/// without AI" path this feature doesn't).
private struct AIFeatureInviteView: View {
    let title: String
    let message: String
    let dismiss: () -> Void

    @State private var showConnectAI = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button {
                    showConnectAI = true
                } label: {
                    Text("Connect an AI")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal, 40)
                .padding(.top, 8)
                Button("Not Now", action: dismiss)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Spacer()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: dismiss)
                }
            }
        }
        .sheet(isPresented: $showConnectAI) {
            ConnectAIView {
                showConnectAI = false
                dismiss()
            }
        }
    }
}
