import Foundation

/// Finds receipts that look like duplicates of each other. Three independent
/// signals, any one of which is enough to flag a pair — never more than one
/// required:
///
/// 0. Identical `fileHash` — the two entries are literally the same file.
///    No date, amount, or vendor comparison is needed or even consulted;
///    unlike every other signal here, this one can't be fooled by AI
///    misreads because it never looks at anything the AI reported. This is
///    what closes the gap the other two signals structurally can't: a
///    receipt with no printed date gets "defaulted to today" at save time
///    (see `ExtractedReceipt.build`), so the SAME physical receipt scanned
///    twice, weeks apart, produces two different `workDate` values — the
///    confirmed real case was two identical $5700.00 Noom receipts 36 days
///    apart, which the date+amount signal below can't group (different
///    date bucket) and the vendor+nearby-date signal can't reach either
///    (36 days is far outside both `nearbyDateWindow` and `tipDateWindow`,
///    and the amounts are identical, not tip-shaped). Naturally the
///    highest-confidence signal here, since there is nothing left to be
///    wrong about once the bytes match — sorted above `.likely`. Entries
///    with an empty `fileHash` (manual entries, and anything saved before
///    this field existed and not yet backfilled — see
///    `ReceiptHashBackfillService`) are excluded from this signal entirely,
///    since pairing on an empty string would match every such entry against
///    every other one.
/// 1. Same printed date and amount. Deliberately does NOT require vendor to
///    match: vendor is AI-extracted, so the identical physical receipt
///    scanned twice (or re-scanned after switching providers — Claude vs.
///    Gemini vs. Azure routinely disagree on capitalization/suffix for the
///    same business) can produce two different vendor strings. Requiring an
///    exact match there would silently miss exactly the duplicates this
///    exists to catch, so vendor only ranks confidence here, never gates it.
/// 2. Matching vendor and a work date within a few days — with NO
///    requirement that the amount also matches. Two earlier, narrower
///    versions of this signal each required one of (date, amount) to match
///    exactly while letting the other drift; a real receipt (same physical
///    bill, scanned once from a phone screenshot and once from the paper
///    itself) had BOTH fields come out slightly different between the two
///    scans — one day off on the date, and a different total (tax/tip) —
///    which satisfied neither narrower signal. Vendor is the one anchor
///    proven stable enough to gate on here; date and amount are both
///    allowed to disagree. Weaker signal than 1 (a nearby date could
///    genuinely be a separate visit to the same place), so it's labeled
///    distinctly rather than "likely," with the label reflecting exactly
///    which field(s) actually differ.
///
///    One exception widens (never removes) the date part of (2): if the two
///    amounts differ by a plausible tip (see `isTipShaped`), the dates only
///    have to be within the wider `tipDateWindow` rather than
///    `nearbyDateWindow`. That covers the same bill entered twice — once
///    before the tip was written in, once after — where the work date on one
///    copy was read wrong and landed just outside the normal window.
///
///    This exception used to waive the date check entirely, which turned out
///    to be far too loose in the field: two genuinely unrelated Home Depot
///    receipts (Costa Mesa, 2026-07-07, $417.55 and Laguna Niguel,
///    2026-08-19, $333.63 — different stores, different cards, no shared
///    line items) were flagged "One May Include Tip" purely because
///    417.55/333.63 = 1.2515 lands inside `tipRatioRange`. With the date
///    requirement gone, any two same-vendor receipts sitting 10–30% apart
///    paired up at unlimited distance in time — extremely common at a store
///    someone shops at repeatedly. Two independent guards now bound it:
///    the finite `tipDateWindow`, and a vendor-type check (see
///    `tipPlausible`) that suppresses the tip signal entirely at businesses
///    where nobody tips. Vendor name still gates it as before.
///
/// Amount comparisons throughout are numeric, not exact-string — "245.60"
/// and "245.6" are the same amount, but different extraction passes don't
/// always agree on trailing-zero formatting.
///
/// Never deletes anything itself — flags candidates for a human to look at
/// the actual photos and decide, same as the existing submit-time duplicate
/// check (`SubmissionPipeline.run`) treats a match as "stop and ask," not
/// "silently drop."
enum DuplicateDetectionService {
    struct Pair: Identifiable {
        let id: String
        let first: HistoryEntry
        let second: HistoryEntry
        let confidence: Confidence

        enum Confidence: String {
            /// Highest confidence — see Signal 0 in the type comment. Sorts
            /// above every other case, `.likely` included.
            case identicalFile = "Duplicate — Same File"
            case likely = "Likely Duplicate"
            case possibleDifferentVendor = "Possible Duplicate — Different Vendor"
            case possibleDifferentAmount = "Possible Duplicate — Different Amount (check tax/tip)"
            case possibleDifferentDate = "Possible Duplicate — Check the Date"
            case possibleDifferentDateAndAmount = "Possible Duplicate — Check the Date and Amount"
            case possibleTipAdded = "Possible Duplicate — One May Include Tip"
            /// Signal 3: the printed content matches (see `ReceiptFingerprint`)
            /// though the readings differ — with a printed time in common…
            case samePrintedReceipt = "Likely Duplicate — Same Printed Receipt"
            /// …or without one to confirm it.
            case similarPrintedReceipt = "Possible Duplicate — Same Printed Details"
        }
    }

    /// A cluster of mutually-duplicate entries, shown as one card on the
    /// review screen instead of one card per pair. Layered on top of
    /// `findPairs` rather than folded into it — see `findGroups`'s doc
    /// comment for why only `.identicalFile` pairs get merged this way.
    struct Group: Identifiable {
        let id: String
        let entries: [HistoryEntry]
        let confidence: Pair.Confidence
    }

    /// Collapses `findPairs`'s pairwise output into review-screen-ready
    /// groups. This exists because `.identicalFile` is an equivalence
    /// relation and the fuzzy signals are not, and conflating the two would
    /// either flood the review screen with redundant cards or silently merge
    /// unrelated receipts:
    ///
    /// `.identicalFile` means "these bytes are literally the same file," and
    /// "same file" is transitive — if A and B are the same file, and B and C
    /// are the same file, then A and C are unquestionably the same file too
    /// (there's only one file). So N copies of one receipt produce
    /// N*(N-1)/2 pairs from `findPairs`, all of which name the same single
    /// fact ("this file was filed N times"). The real case that motivated
    /// this: one $5700.00 receipt saved three times ("Noom" 2026-08-29,
    /// "Noom" 2026-07-24, and "Armando cabinets" 2026-08-28 — a vendor
    /// misread on the third scan didn't stop the hash from matching)
    /// rendered as three separate "Duplicate — Same File" cards, each
    /// showing two of the three entries, with no card telling the user
    /// there were three total. Four copies would have been six cards, five
    /// copies ten — all describing one decision ("keep one, delete the
    /// rest"), not several. Union-find over the `.identicalFile` pairs'
    /// entry ids merges every pair that shares an entry into one group, and
    /// transitivity is exactly what makes that merge safe: there is no case
    /// where A-identical-to-B and B-identical-to-C but A-not-identical-to-C.
    ///
    /// Every other signal (`.likely` and every `.possible*` case) is
    /// genuinely pairwise and must NOT be merged this way: "A resembles B"
    /// and "B resembles C" does not imply "A resembles C" — A and C might
    /// not resemble each other at all (imagine three separate Costco trips
    /// where A and B happen to share a date+amount by coincidence and B and
    /// C happen to share a different date+amount by a different coincidence;
    /// A and C could be completely unrelated). Merging those would silently
    /// combine unrelated receipts into one card and imply a relationship
    /// between entries that was never actually detected. So every
    /// non-`.identicalFile` pair keeps rendering as its own 2-entry group,
    /// exactly as it does today.
    static func findGroups(in entries: [HistoryEntry]) -> [Group] {
        let pairs = findPairs(in: entries)
        var entryByID: [UUID: HistoryEntry] = [:]
        for entry in entries { entryByID[entry.id] = entry }

        // Union-find over identicalFile pairs only — see the doc comment
        // above for why the merge can't extend to any other signal.
        var parent: [UUID: UUID] = [:]
        func find(_ id: UUID) -> UUID {
            var current = id
            while let next = parent[current], next != current { current = next }
            return current
        }
        func union(_ a: UUID, _ b: UUID) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }

        var identicalPairs: [Pair] = []
        var otherPairs: [Pair] = []
        for pair in pairs {
            if pair.confidence == .identicalFile {
                parent[pair.first.id] = parent[pair.first.id] ?? pair.first.id
                parent[pair.second.id] = parent[pair.second.id] ?? pair.second.id
                union(pair.first.id, pair.second.id)
                identicalPairs.append(pair)
            } else {
                otherPairs.append(pair)
            }
        }

        // Bucket every identicalFile entry id by its union-find root,
        // preserving first-appearance order so the resulting groups don't
        // reshuffle from one call to the next.
        var clusterOrder: [UUID] = []
        var clusters: [UUID: [UUID]] = [:]
        var seen = Set<UUID>()
        for pair in identicalPairs {
            for id in [pair.first.id, pair.second.id] where !seen.contains(id) {
                seen.insert(id)
                let root = find(id)
                if clusters[root] == nil { clusterOrder.append(root) }
                clusters[root, default: []].append(id)
            }
        }

        var groups: [Group] = []
        for root in clusterOrder {
            let ids = clusters[root] ?? []
            // Oldest-timestamp-first so the card's entry order is stable
            // across reloads rather than following whatever order the
            // union-find merge happened to visit them in.
            let members = ids.compactMap { entryByID[$0] }.sorted { $0.timestamp < $1.timestamp }
            groups.append(Group(id: root.uuidString, entries: members, confidence: .identicalFile))
        }
        for pair in otherPairs {
            groups.append(Group(id: pair.id, entries: [pair.first, pair.second], confidence: pair.confidence))
        }

        // Groups the user already said aren't duplicates stay hidden — see
        // `markNotDuplicate`.
        let dismissed = dismissedGroupKeys
        groups.removeAll { dismissed.contains(dismissalKey(for: $0)) }

        // Same stable-sort ordering guarantee as `findPairs`: identicalFile
        // above likely above everything else.
        return groups.sorted { confidenceRank($0.confidence) > confidenceRank($1.confidence) }
    }

    /// Entries with an empty/unreadable work date (the app flags these
    /// elsewhere as "Date unreadable, defaulted to today") can't be keyed by
    /// date, so they're matched on amount alone within this window of each
    /// other's scan time — wide enough to catch "scanned it twice in a row"
    /// without pairing unrelated same-amount receipts scanned weeks apart.
    private static let undatedWindow: TimeInterval = 24 * 60 * 60

    /// How far apart two work dates can be and still trigger Signal 2 — wide
    /// enough to catch an AI defaulting to "today" when the real date was a
    /// day or two earlier, without pairing up unrelated visits weeks apart.
    private static let nearbyDateWindow: TimeInterval = 3 * 24 * 60 * 60

    /// How far apart two work dates can be when the amounts are tip-shaped —
    /// wider than `nearbyDateWindow` because the motivating Water Grill case
    /// had a misread work date landing 4 days apart (one day past the normal
    /// window), but finite, unlike the unbounded waiver this replaced. 14
    /// days leaves comfortable margin over that 4-day case while rejecting
    /// the 43-day Home Depot false positive described in the type comment.
    private static let tipDateWindow: TimeInterval = 14 * 24 * 60 * 60

    /// Ratio band for "these are the same bill, one of them tipped." Covers
    /// the realistic US restaurant range — 10%, 15%, 18%, 20%, 25% all land
    /// inside it, and the 1.30 ceiling absorbs a generous tipper or a tip
    /// calculated on the tax-inclusive total. Deliberately not wider:
    /// past ~30% this starts colliding with genuinely separate visits to the
    /// same restaurant (a $100 dinner and a $140 dinner are 40% apart and
    /// are not the same bill).
    ///
    /// Note this band is narrow in ratio but not remotely rare in practice —
    /// two unrelated Home Depot runs came in at $417.55 and $333.63 (ratio
    /// 1.2515, squarely inside the band). That's why the ratio alone was
    /// never enough to waive the date check, and why `tipPlausible` also has
    /// to agree the vendor is somewhere a tip could exist at all.
    private static let tipRatioRange: ClosedRange<Double> = 1.10...1.30

    /// Vendor types where a tip is simply not part of the transaction, so a
    /// tip-shaped ratio between two receipts there carries no information —
    /// it's just two different-sized shopping trips. Gas, groceries,
    /// hardware, retail, medical, utilities, auto repair and professional
    /// services all bill a fixed amount; the Home Depot false positive that
    /// motivated this was `hardware_home_improvement`. Restaurant, lodging
    /// and entertainment are deliberately absent — tipping is real at all
    /// three.
    private static let nonTippingVendorTypes: Set<VendorType> = [
        .gasStation, .grocery, .hardwareHomeImprovement, .retail,
        .medical, .utilities, .autoRepair, .professionalServices,
    ]

    /// Whether the tip signal is allowed for this pair. Deliberately
    /// asymmetric: it suppresses only when we POSITIVELY know a vendor type
    /// that doesn't tip. `VendorType.from` returns nil for anything
    /// unrecognized — an empty string (manual entries and everything saved
    /// before the field existed), or a user-defined custom type from
    /// `CustomVendorTypeStore` ("Tiki Bar" tips; we can't know) — and nil,
    /// like `.other`, allows the signal. Suppressing on unknown types would
    /// silently switch the tip rule off for the entire pre-existing history,
    /// which is the opposite of the narrowing intended here. Either entry
    /// being a known non-tipping type is enough to suppress.
    private static func tipPlausible(_ a: HistoryEntry, _ b: HistoryEntry) -> Bool {
        for entry in [a, b] {
            if let type = VendorType.from(entry.vendorType), nonTippingVendorTypes.contains(type) {
                return false
            }
        }
        return true
    }

    /// True when the two amounts differ by a plausible tip. Direction is
    /// deliberately NOT constrained to "the later receipt is the larger one":
    /// in the real case this was built for, the *earlier* work date carried
    /// the with-tip total ($342.39 on Jul 26) and the later one the pre-tip
    /// total ($297.39 on Jul 30) — a direction rule would have rejected the
    /// actual duplicate it exists to catch. Ordering of scans and dates is
    /// too unreliable here; the ratio itself is the signal.
    ///
    /// The ratio is only ever half the test — callers must also check the
    /// pair is inside `tipDateWindow` and passes `tipPlausible`, since a
    /// ratio in this band happens routinely between unrelated receipts.
    private static func isTipShaped(_ a: String, _ b: String) -> Bool {
        guard let x = amountValue(a), let y = amountValue(b), x > 0, y > 0 else { return false }
        let ratio = max(x, y) / min(x, y)
        return tipRatioRange.contains(ratio)
    }

    static func findPairs(in entries: [HistoryEntry]) -> [Pair] {
        var dated: [String: [HistoryEntry]] = [:]
        var undated: [HistoryEntry] = []
        for entry in entries {
            if entry.workDate.isEmpty {
                undated.append(entry)
            } else {
                dated[entry.workDate + "|" + normalizedAmountKey(entry.amount), default: []].append(entry)
            }
        }

        var pairs: [Pair] = []

        // Signal 0: identical file hash — see the type comment. Grouped
        // first so every later signal can check `identicalFileKeys` and skip
        // re-emitting a pair this already caught; without that, a pair
        // whose fileHash matches AND whose date/amount happen to match too
        // (an ordinary same-day re-scan) would show up twice in the result.
        // Entries with an empty hash are excluded from the grouping itself
        // (not just skipped post hoc) — an empty string is not a real
        // content identity, and grouping on it would pair every unhashed
        // entry (every manual entry, plus anything not yet backfilled)
        // against every other one.
        var byHash: [String: [HistoryEntry]] = [:]
        for entry in entries where !entry.fileHash.isEmpty {
            byHash[entry.fileHash, default: []].append(entry)
        }
        var identicalFileKeys = Set<String>()
        for group in byHash.values where group.count >= 2 {
            for i in group.indices {
                for j in (i + 1)..<group.count {
                    let a = group[i], b = group[j]
                    pairs.append(Pair(id: "\(a.id)-\(b.id)", first: a, second: b, confidence: .identicalFile))
                    identicalFileKeys.insert(unorderedKey(a.id, b.id))
                }
            }
        }

        // Signal 1: same date + same amount.
        for group in dated.values where group.count >= 2 {
            pairs.append(contentsOf: allPairs(in: group).filter { !identicalFileKeys.contains(unorderedKey($0.first.id, $0.second.id)) })
        }

        let undatedByAmount = Dictionary(grouping: undated) { normalizedAmountKey($0.amount) }
        for group in undatedByAmount.values where group.count >= 2 {
            let sorted = group.sorted { $0.timestamp < $1.timestamp }
            for i in sorted.indices {
                for j in (i + 1)..<sorted.count
                where sorted[j].timestamp.timeIntervalSince(sorted[i].timestamp) <= undatedWindow {
                    guard !identicalFileKeys.contains(unorderedKey(sorted[i].id, sorted[j].id)) else { continue }
                    pairs.append(makePair(sorted[i], sorted[j]))
                }
            }
        }

        // Signal 2: matching vendor + date within a few days, amount free
        // to differ or match. Not bucketed by amount (unlike the two
        // signals this replaced) since amount is no longer a gate — pairwise
        // over every dated entry, which is fine at personal-receipt-history
        // scale (this mirrors Signal 1's existing all-pairs-in-a-group
        // approach; neither has ever needed a size cap in practice).
        let datedWithParsedDate: [(entry: HistoryEntry, date: Date)] = entries.compactMap { entry in
            guard !entry.workDate.isEmpty, let date = parseWorkDate(entry.workDate) else { return nil }
            return (entry, date)
        }
        for i in datedWithParsedDate.indices {
            for j in (i + 1)..<datedWithParsedDate.count {
                let (a, dateA) = datedWithParsedDate[i]
                let (b, dateB) = datedWithParsedDate[j]
                let sameDate = a.workDate == b.workDate
                let sameAmount = normalizedAmountKey(a.amount) == normalizedAmountKey(b.amount)
                if sameDate && sameAmount { continue } // Signal 1 already covers this exact case
                guard !identicalFileKeys.contains(unorderedKey(a.id, b.id)) else { continue } // Signal 0 already covers this pair
                // The date requirement stands as before, with one specific
                // exception: a tip-shaped amount difference at a vendor where
                // tipping actually happens buys a wider date window — enough
                // to catch the same bill re-entered with the tip filled in
                // when the work date on one copy was read wrong (a 4-day gap,
                // one day past the normal window). It buys a WIDER window,
                // not exemption from one: waiving the date check outright
                // paired two unrelated Home Depot receipts 43 days apart.
                // Kept as one merged condition rather than a separate pass so
                // a pair that satisfies both can't be flagged twice.
                let gap = abs(dateA.timeIntervalSince(dateB))
                let datesClose = gap <= nearbyDateWindow
                let tipShaped = isTipShaped(a.amount, b.amount)
                    && gap <= tipDateWindow
                    && tipPlausible(a, b)
                guard datesClose || tipShaped else { continue }
                guard vendorsMatch(a.vendor, b.vendor) else { continue }
                // Tip takes priority over the generic labels — it explains
                // *why* the amounts differ, which is more actionable than
                // just reporting that they do.
                let confidence: Pair.Confidence = tipShaped ? .possibleTipAdded
                    : sameDate ? .possibleDifferentAmount
                    : sameAmount ? .possibleDifferentDate
                    : .possibleDifferentDateAndAmount
                pairs.append(Pair(id: "\(a.id)-\(b.id)", first: a, second: b, confidence: confidence))
            }
        }

        // Signal 3: the same paper saved twice and read differently — the
        // vendor, amount AND date can all disagree (Bombay Club as "Bombay
        // club ₹5,120" and "EGGS KEJRIWAL ₹4,433"; SilkBazaar dated 2026
        // and 1986). Compares what's printed instead: see
        // `ReceiptFingerprint`. Only ADDS pairs no other signal found; it
        // never removes or relabels one, and entries without a fingerprint
        // (manual entries, photos not yet read) are simply not compared.
        let alreadyPaired = Set(pairs.map { unorderedKey($0.first.id, $0.second.id) })
        let printed = entries.filter { $0.hasCurrentFingerprint && !$0.printFingerprint.isEmpty }
        for i in printed.indices {
            for j in (i + 1)..<printed.count {
                let a = printed[i], b = printed[j]
                guard !alreadyPaired.contains(unorderedKey(a.id, b.id)),
                      let match = ReceiptFingerprint.match(a.printFingerprint, b.printFingerprint) else { continue }
                pairs.append(Pair(id: "\(a.id)-\(b.id)", first: a, second: b,
                                  confidence: match == .sameReceipt ? .samePrintedReceipt : .similarPrintedReceipt))
            }
        }

        // Stable sort keeps identicalFile above likely above everything else,
        // without otherwise reordering — Array.sorted is a stable sort in
        // Swift. Rank-based rather than the old two-way boolean comparison
        // since there are now three tiers, not two.
        return pairs.sorted { confidenceRank($0.confidence) > confidenceRank($1.confidence) }
    }

    /// Sort weight for `findPairs`'s final ordering — higher sorts first.
    /// Only the relative order of `.identicalFile` > `.likely` > everything
    /// else matters; every "possible…" case is equally low-confidence, so
    /// they share a rank and keep whatever relative order they were
    /// produced in.
    private static func confidenceRank(_ confidence: Pair.Confidence) -> Int {
        switch confidence {
        case .identicalFile: return 2
        case .likely, .samePrintedReceipt: return 1
        default: return 0
        }
    }

    /// Order-independent key for a pair of entry ids, used to test
    /// membership in `identicalFileKeys` regardless of which entry a later
    /// signal happens to visit first/second.
    private static func unorderedKey(_ a: UUID, _ b: UUID) -> String {
        let (first, second) = a.uuidString < b.uuidString ? (a, b) : (b, a)
        return "\(first)-\(second)"
    }

    private static func allPairs(in group: [HistoryEntry]) -> [Pair] {
        var result: [Pair] = []
        for i in group.indices {
            for j in (i + 1)..<group.count {
                result.append(makePair(group[i], group[j]))
            }
        }
        return result
    }

    private static func makePair(_ a: HistoryEntry, _ b: HistoryEntry) -> Pair {
        // Reuses the fuzzy vendor matcher already built for the bill-eval
        // harness (normalize → prefix → 50% token overlap) — same problem
        // (comparing AI-extracted names that differ only in formatting),
        // no reason to duplicate the logic.
        let confidence: Pair.Confidence = vendorsMatch(a.vendor, b.vendor) ? .likely : .possibleDifferentVendor
        return Pair(id: "\(a.id)-\(b.id)", first: a, second: b, confidence: confidence)
    }

    /// `BillEvalScorer.namesMatch` on the payee alone — see `payeeName`.
    static func vendorsMatch(_ a: String, _ b: String) -> Bool {
        BillEvalScorer.namesMatch(payeeName(a), payeeName(b))
    }

    /// Words naming how a payment was made rather than who it went to.
    /// Bank and card statements put them in front of the real payee
    /// ("ZELLE TO MORALES", "SQ *BLUE BOTTLE", "PAYPAL *ACME"), and
    /// namesMatch's 50% word overlap then counted the shared service word
    /// as half a match: "Zelle to Morales" and "Zelle to Vatale" — two
    /// different people paid a day apart — were flagged as duplicates.
    /// Only unambiguous tokens: "square" and "toast" are left alone because
    /// they're also real business names ("Square One Pizza").
    private static let paymentChannelWords: Set<String> = [
        "zelle", "venmo", "paypal", "cashapp", "sq", "tst",
        "payment", "pmt", "transfer", "sent", "from", "ref", "reference", "memo",
    ]

    /// The vendor with payment-channel words removed ("ZELLE TO MORALES" →
    /// "to morales"; "Cash App" is two words, so it's removed as a pair).
    /// Falls back to the whole name when nothing else is left — a vendor
    /// recorded as just "Zelle" still compares as "Zelle".
    static func payeeName(_ vendor: String) -> String {
        var words = vendor.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        for (first, second) in [("cash", "app"), ("apple", "cash")] {
            if let i = words.indices.dropLast().first(where: { words[$0] == first && words[$0 + 1] == second }) {
                words.removeSubrange(i...(i + 1))
            }
        }
        let payee = words.filter { !paymentChannelWords.contains($0) }
        let meaningful = payee.filter { $0 != "to" && $0 != "for" }
        return meaningful.isEmpty ? vendor : payee.joined(separator: " ")
    }

    // MARK: - "Not a Duplicate"

    /// A user's "these aren't duplicates" decision for one group, keyed by
    /// its entries' ids in sorted order — so the decision survives reloads
    /// and re-sorting, and a group that later gains a new member (a third
    /// copy turns up) gets a new key and is shown again.
    static func dismissalKey(for group: Group) -> String {
        group.entries.map(\.id.uuidString).sorted().joined(separator: "|")
    }

    private static var defaults: UserDefaults { UserDefaults(suiteName: AppConstants.appGroupID)! }

    static var dismissedGroupKeys: Set<String> {
        Set(defaults.stringArray(forKey: AppConstants.DefaultsKeys.dismissedDuplicateGroups) ?? [])
    }

    /// Hides this group from every duplicates list from now on. Stored in
    /// the App Group so the decision holds wherever duplicates are listed.
    static func markNotDuplicate(_ group: Group) {
        var keys = dismissedGroupKeys
        keys.insert(dismissalKey(for: group))
        defaults.set(Array(keys).sorted(), forKey: AppConstants.DefaultsKeys.dismissedDuplicateGroups)
    }

    /// Undoes `markNotDuplicate` — for a mistaken tap. The pair is listed
    /// again the next time duplicates are checked.
    static func unmarkNotDuplicate(key: String) {
        var keys = dismissedGroupKeys
        keys.remove(key)
        defaults.set(Array(keys).sorted(), forKey: AppConstants.DefaultsKeys.dismissedDuplicateGroups)
    }

    /// The receipts behind each "Not a Duplicate" decision, newest first,
    /// for the list that can undo one. Decisions whose receipts were since
    /// deleted (fewer than two left) aren't shown — nothing to bring back.
    static func dismissedGroups(in entries: [HistoryEntry]) -> [(key: String, entries: [HistoryEntry])] {
        let byID = Dictionary(entries.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        return dismissedGroupKeys.compactMap { key -> (key: String, entries: [HistoryEntry])? in
            let found = key.split(separator: "|").compactMap { byID[String($0)] }
            return found.count >= 2 ? (key, found) : nil
        }
        .sorted { ($0.entries.map(\.timestamp).max() ?? .distantPast) > ($1.entries.map(\.timestamp).max() ?? .distantPast) }
    }

    /// Groups/compares amounts by numeric value, not raw text — "245.60"
    /// and "245.6" are the same amount, but different extraction passes
    /// (or a manual edit) don't always agree on trailing-zero formatting.
    /// Falls back to the raw string for anything that isn't a plain number,
    /// so malformed amounts still group with an identical malformed string
    /// rather than silently dropping out of matching entirely.
    ///
    /// Currency symbols, grouping commas and stray spaces are ignored too:
    /// real stored amounts include both "$50.00" and "50.00" (one Zelle
    /// receipt each), and comparing them as raw text kept two same-amount
    /// receipts from ever matching.
    static func normalizedAmountKey(_ raw: String) -> String {
        guard let value = amountValue(raw) else { return raw }
        return String(format: "%.2f", value)
    }

    /// The amount as a number, or nil if it isn't one — "$1,234.50" → 1234.5.
    static func amountValue(_ raw: String) -> Double? {
        let stripped = AppCurrency.stripKnownSymbols(from: raw).trimmingCharacters(in: .whitespaces)
        guard !stripped.isEmpty else { return nil }
        return ReceiptAmountDetector.separatorNormalized(stripped)
    }

    /// Whether two stored amounts are the same amount, however each was
    /// formatted. Used by every duplicate check, so none of them can be
    /// defeated by a "$" or a trailing zero.
    static func sameAmount(_ a: String, _ b: String) -> Bool {
        normalizedAmountKey(a) == normalizedAmountKey(b)
    }

    private static func parseWorkDate(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = AppConstants.sheetDateFormat
        return formatter.date(from: raw)
    }
}
