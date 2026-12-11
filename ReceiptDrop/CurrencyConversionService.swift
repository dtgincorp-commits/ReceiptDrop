import Foundation

/// Converts foreign-currency receipts into the user's home currency so
/// totals can add them up — ₹5,120 counted as ≈ $61.40, not as 5,120 dollars.
///
/// Each receipt is converted once, at the rate on its own date, and the
/// result is stored on it (`HistoryEntry.convertedAmount`). A total therefore
/// never moves because rates did, and a March dinner stays at March's rate.
///
/// Rates are the European Central Bank's daily reference rates, served by
/// Frankfurter (frankfurter.dev): free, no account or key. The request holds
/// only a date and two currency codes, never anything from the receipt. A
/// weekend or holiday date gets the last published rate before it.
///
/// These are estimates: a card charges its own rate plus fees, often 1–3%
/// more. The Edit screen lets the user type the real charge, which is kept
/// (`convertedIsActual`) and never replaced by an estimate.
///
/// Offline, or for a currency the ECB doesn't publish (AED, for one), the
/// receipt stays unconverted and totals show it separately, "not yet
/// converted", rather than guessing. The next pass tries again.
enum CurrencyConversionService {
    enum RateError: Error { case unavailable }

    /// A published rate and the day it was published for — which can be
    /// earlier than the day asked about (a weekend asks for Saturday and
    /// gets Friday's), and is today's when the asked-for day had none.
    struct ExchangeRate: Equatable {
        let rate: Double
        /// yyyy-MM-dd.
        let date: String
    }

    // MARK: - Converting receipts

    /// Converts every receipt that needs it and saves the results. Returns
    /// how many were converted. Safe to call often (on launch, on returning
    /// to the app, after a save): with nothing to do it makes no requests.
    @discardableResult
    static func convertPending() async -> Int {
        guard let gate = await Gate.shared.enter() else { return 0 }
        let converted = await convertPendingNow()
        await Gate.shared.leave(gate)
        return converted
    }

    /// `convertPending` without waiting, telling the screens to reload when
    /// it changed anything. What the app calls on foreground and on each
    /// Receipts reload — the second is how a just-saved receipt, or one
    /// whose currency was just confirmed, gets its conversion within a
    /// moment rather than at the next launch.
    static func convertPendingInBackground() {
        Task {
            guard await convertPending() > 0 else { return }
            await MainActor.run {
                NotificationCenter.default.post(name: .receiptDropDidUpdateHistory, object: nil)
            }
        }
    }

    private static func convertPendingNow() async -> Int {
        let home = AppCurrency.current.resolvedCode
        let pending = SubmissionStore.loadHistory().filter { $0.needsConversion(to: home) }
        guard !pending.isEmpty else { return 0 }

        var converted = 0
        var rates: [String: ExchangeRate] = [:]
        for entry in pending {
            guard let amount = entry.amountValue else { continue }
            let key = rateKey(from: entry.currencyCode, to: home, on: entry.workDate)
            let rate: ExchangeRate
            if let known = rates[key] {
                rate = known
            } else if await Gate.shared.recentlyFailed(key) {
                continue
            } else if let fetched = try? await self.rate(from: entry.currencyCode, to: home, on: entry.workDate) {
                rates[key] = fetched
                rate = fetched
            } else {
                await Gate.shared.markFailed(key)
                continue
            }
            // Re-read: the user may have edited this receipt while the rate
            // was being fetched, and their edit wins.
            guard var current = SubmissionStore.loadHistory().first(where: { $0.id == entry.id }),
                  current.needsConversion(to: home),
                  current.amount == entry.amount, current.currencyCode == entry.currencyCode,
                  current.workDate == entry.workDate else { continue }
            current.convertedAmount = String(format: "%.2f", amount * rate.rate)
            current.convertedCode = home
            current.convertedIsActual = false
            current.exchangeRate = HistoryEntry.rateString(rate.rate)
            current.rateDate = rate.date
            SubmissionStore.updateHistory(current)
            try? LocalReceiptStore.updateRowCurrency(
                category: current.category, vendor: current.vendor, workDate: current.workDate,
                amount: current.amount, receiptFilename: current.receiptLink,
                currency: current.currencyCode, convertedAmount: current.convertedAmount,
                convertedCode: current.convertedCode, exchangeRate: current.exchangeRate,
                rateDate: current.rateDate)
            converted += 1
        }
        return converted
    }

    /// One pass at a time — overlapping passes (launch and foreground
    /// arriving together) would fetch the same rates twice.
    private actor Gate {
        static let shared = Gate()
        private var running: UUID?
        func enter() -> UUID? {
            guard running == nil else { return nil }
            let token = UUID()
            running = token
            return token
        }
        func leave(_ token: UUID) { if running == token { running = nil } }

        /// Rates that just failed (offline, or a currency the ECB doesn't
        /// publish) aren't retried on every reload — only after a pause.
        private var failedAt: [String: Date] = [:]
        private let retryAfter: TimeInterval = 10 * 60
        func recentlyFailed(_ key: String) -> Bool {
            failedAt[key].map { Date().timeIntervalSince($0) < retryAfter } ?? false
        }
        func markFailed(_ key: String) { failedAt[key] = Date() }
    }

    // MARK: - Rates

    /// How many `to` one `from` bought on `date` (yyyy-MM-dd). Cached for
    /// good once fetched: a past day's reference rate never changes.
    static func rate(from: String, to: String, on date: String,
                     session: URLSession = .shared) async throws -> ExchangeRate {
        if from == to { return ExchangeRate(rate: 1, date: date) }
        let key = rateKey(from: from, to: to, on: date)
        if let cached = cachedRates[key] { return cached }

        // A date in the future (a clock or a misread) has no rate yet; the
        // latest one is the closest there is. Same for a date the service
        // doesn't have.
        let today = LocalReceiptStore.todayString()
        let path = isValidDate(date) && date <= today ? date : "latest"
        var rate = try? await fetch(from: from, to: to, path: path, session: session)
        if rate == nil, path != "latest" {
            rate = try? await fetch(from: from, to: to, path: "latest", session: session)
            // Not cached: it's today's rate standing in for that date.
            if let rate { return rate }
        }
        guard let rate else { throw RateError.unavailable }
        if path != "latest" { cacheRate(rate, for: key) }
        return rate
    }

    private static func fetch(from: String, to: String, path: String,
                              session: URLSession) async throws -> ExchangeRate {
        var components = URLComponents(string: "https://api.frankfurter.dev/v1/\(path)")!
        components.queryItems = [URLQueryItem(name: "base", value: from),
                                 URLQueryItem(name: "symbols", value: to)]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 15
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RateError.unavailable }
        return try parseQuote(data, to: to)
    }

    /// The `to` rate out of a Frankfurter response:
    /// `{"amount":1.0,"base":"INR","date":"2026-11-20","rates":{"USD":0.01079}}`.
    static func parseRate(_ data: Data, to: String) throws -> Double {
        try parseQuote(data, to: to).rate
    }

    /// The rate and its publication date out of the same response.
    static func parseQuote(_ data: Data, to: String) throws -> ExchangeRate {
        struct Response: Decodable { let date: String?; let rates: [String: Double] }
        let response = try JSONDecoder().decode(Response.self, from: data)
        // Real ECB pairs run from ~0.00006 (rupiah → dollar) to ~16,000
        // (dollar → rupiah). Anything outside this window is a broken or
        // tampered response, not a rate — refusing it leaves the receipt
        // unconverted (shown as such) instead of inflating totals.
        guard let rate = response.rates[to], rate.isFinite, rate >= 1e-6, rate <= 1e6 else {
            throw RateError.unavailable
        }
        return ExchangeRate(rate: rate, date: response.date ?? LocalReceiptStore.todayString())
    }

    private static func isValidDate(_ date: String) -> Bool {
        date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    // MARK: - Cache

    /// Stored as "rate@date" per key ("0.01079@2026-11-20"). The earlier
    /// cache ("exchangeRateCache") held the rate alone, without the date it
    /// was published for, so it's left unread.
    private static let cacheKey = "exchangeRateCache.v2"

    private static func rateKey(from: String, to: String, on date: String) -> String {
        "\(from)>\(to)@\(date)"
    }

    private static var storedRates: [String: String] {
        UserDefaults(suiteName: AppConstants.appGroupID)?.dictionary(forKey: cacheKey) as? [String: String] ?? [:]
    }

    private static var cachedRates: [String: ExchangeRate] {
        storedRates.compactMapValues { stored in
            let parts = stored.split(separator: "@")
            guard parts.count == 2, let rate = Double(parts[0]) else { return nil }
            return ExchangeRate(rate: rate, date: String(parts[1]))
        }
    }

    private static func cacheRate(_ rate: ExchangeRate, for key: String) {
        guard let defaults = UserDefaults(suiteName: AppConstants.appGroupID) else { return }
        var all = storedRates
        all[key] = "\(rate.rate)@\(rate.date)"
        defaults.set(all, forKey: cacheKey)
    }
}
