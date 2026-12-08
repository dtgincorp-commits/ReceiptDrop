import Foundation

/// Constants shared between the main app and the share extension.
enum AppConstants {
    /// App Group — shares UserDefaults, files, and Keychain items
    /// between the main app and the share extension.
    static let appGroupID = "group.com.datatechnologygroup.receipts4tax"

    /// Custom URL scheme the main app registers (see ReceiptDrop/Info.plist's
    /// CFBundleURLTypes) so the share extension has a way back to it. A
    /// share-extension process has no `UIApplication.shared` and so can't call
    /// `.open(_:)` directly — `extensionContext?.open(_:completionHandler:)`
    /// with this scheme is the sandbox-safe equivalent. Used bare (no host)
    /// for the first-run "set up the app" link, which just needs to bring
    /// the app forward; with a `DeepLinkHost` it also tells `ReceiptDropApp`'s
    /// `onOpenURL` which tab to land on.
    static let urlScheme = "receiptdrop"

    /// Deep-link hosts for `receiptdrop://<host>` — the share extension
    /// opens one of these after a save so the user lands where the
    /// receipt actually went, rather than back in the host app with no
    /// evidence anything happened. Constants rather than literals so the
    /// extension that writes the URL and `ReceiptDropApp` that routes on
    /// it cannot drift apart.
    enum DeepLinkHost {
        static let receipts = "receipts"
        static let pending = "pending"
    }

    /// Claude model used for receipt extraction. Haiku-class is fast and
    /// cheap and is sufficient for reading receipts. Change here if needed.
    static let claudeModel = "claude-haiku-4-5"

    /// OpenAI model used for receipt extraction — cheapest vision-capable
    /// model as of this writing. Change here if needed.
    static let openAIModel = "gpt-5-mini"

    /// Google Gemini model used for receipt extraction — the current
    /// general-availability Flash model. Change here if needed.
    static let geminiModel = "gemini-3.5-flash"

    /// Perplexity model used for receipt extraction — their general-purpose
    /// multimodal Sonar model. Change here if needed.
    static let perplexityModel = "sonar-pro"

    /// Azure AI Document Intelligence model used for receipt/bill extraction
    /// — the prebuilt receipt model (fixed schema, not a chat model, so
    /// there's no "which model" choice the way there is for the others).
    static let azureDocIntelModel = "prebuilt-receipt"
    static let azureDocIntelAPIVersion = "2024-11-30"

    /// Keychain account names (stored in the shared App Group keychain).
    enum KeychainKeys {
        static let anthropicAPIKey = "anthropic-api-key"
        static let openAIAPIKey = "openai-api-key"
        static let geminiAPIKey = "gemini-api-key"
        static let perplexityAPIKey = "perplexity-api-key"
        static let azureDocIntelKey = "azure-docintel-api-key"
        static let azureDocIntelEndpoint = "azure-docintel-endpoint"
    }

    /// UserDefaults (App Group suite) keys.
    enum DefaultsKeys {
        static let categories = "categories"
        static let categoryDescriptions = "categoryDescriptions"
        static let categoriesLeftOutOfTotal = "categoriesLeftOutOfTotal"  // see CategoryStore.leftOutOfTotal
        static let categoriesHiddenFromAll = "categoriesHiddenFromAll"  // see CategoryStore.hiddenFromAll
        static let history = "submissionHistory"
        static let retryQueue = "retryQueue"               // failed submissions awaiting retry
        static let extractionProvider = "extractionProvider"
        static let extractionMode = "extractionMode"
        static let offlineOnly = "offlineOnly"                 // block cloud providers; on-device only
        static let lastBackupDate = "lastBackupDate"
        static let lastExportedCopyLocation = "lastExportedCopyLocation"
        static let lastExportedCopyDate = "lastExportedCopyDate"
        static let lastExportedCopyFilename = "lastExportedCopyFilename"
        static let backupReminderFrequency = "backupReminderFrequency"
        static let hasChosenCurrency = "hasChosenCurrency"  // first-run currency question answered; see CurrencySetupState
        static let hasCompletedAISetup = "hasCompletedAISetup"  // guided Connect-AI wizard shown/skipped
        static let appTextSize = "appTextSize"                  // per-app text size override; see AppTextSize
        static let appAppearance = "appAppearance"              // per-app light/dark override; see AppAppearance
        static let appCurrency = "appCurrency"                  // display currency; see AppCurrency
        static let lastUsedCategory = "lastUsedCategory"        // share extension's default; see LastUsedCategoryStore
        static let hasSeenPhotoPickerTip = "hasSeenPhotoPickerTip"  // one-time multi-select tip; see PhotoPickerTip
        static let dismissedDuplicateGroups = "dismissedDuplicateGroups"  // "Not a Duplicate" decisions; see DuplicateDetectionService

        // MARK: Free tier / subscription — see ReceiptAllowance, SubscriptionService,
        // and SUBSCRIPTION_PLAN.md for the full design.
        static let freeReceiptsUsed = "freeReceiptsUsed"                  // monotonic; never derived from history.count — see ReceiptAllowance
        static let subscriptionGrandfathered = "subscriptionGrandfathered" // resolved once, frozen forever after
        static let isSubscribed = "isSubscribed"                          // cached entitlement snapshot the extension reads
        static let subscriptionExpiry = "subscriptionExpiry"              // paired with isSubscribed; not itself authoritative
        static let entitlementCheckedAt = "entitlementCheckedAt"          // staleness marker; cache is fail-open regardless of age
    }

    /// Date format written to the Work_Date column.
    static let sheetDateFormat = "yyyy-MM-dd"

    /// Default categories on first launch — a real, generically-useful
    /// bucket a brand-new user can file an actual receipt into immediately,
    /// not demo/placeholder data (a prior seed of "SAMPLE CATEGORY" read as
    /// leftover test data rather than something the app was ready for real
    /// use with). Still just a starting point to rename/replace via Manage
    /// Categories. Uppercase to match `CategoryStore.add`'s own convention —
    /// every other category the app ever creates goes through `add`, which
    /// uppercases; this constant is seeded directly instead, so it must
    /// already be uppercase or a restored backup could end up with both the
    /// lowercase-ish and uppercase spellings as separate entries (exactly
    /// what happened with the old "Sample Category" / "SAMPLE CATEGORY"
    /// pair — see `CategoryStore.add` and `bfcac55`).
    static let defaultCategories = ["BUSINESS EXPENSES"]

    /// Whether the "Check a Bill" itemization feature is reachable at all.
    ///
    /// Off for 1.0. The feature works, but not reliably enough on real bills
    /// to put in front of people who did not choose to be testing it — and a
    /// visibly unfinished feature is also a rejection risk under App Review
    /// guideline 2.1. Hiding the entry point is the same remedy
    /// `ExtractionProvider.supportsBillItemization` already applies to Apple
    /// On-Device, just applied to every provider rather than one.
    ///
    /// Deliberately a flag rather than deleting the ~2,400 lines behind it.
    /// The open question is *why* itemization is wrong — a model that cannot
    /// itemize a real restaurant bill, or a prompt and parser that need work
    /// — and `BillEvalHarness` exists to answer exactly that against the
    /// fixtures in `test-receipts/`. Deleting now would throw away both the
    /// feature and the instrument that would tell us whether it is
    /// salvageable. Flip this to `true` to bring it back; nothing else needs
    /// to change.
    ///
    /// The cost of keeping it: the code still compiles, still ships in the
    /// binary, and still has to keep building. That is the price of leaving
    /// the decision open, and it is deliberate — this is not dead code, and
    /// it should not be deleted as such.
    static let billItemizationEnabled = false

    /// Cloud AI providers (Claude, OpenAI, Gemini, Perplexity, Azure) are
    /// switched off for the 1.0 release (decided 2026-12-09): receipts are
    /// read only by Apple Intelligence on the iPhone, and on iPhones without
    /// it the capture form is pre-filled from the printed text for the user
    /// to check. That keeps the promise simple — nothing leaves the phone —
    /// and removes API keys, which most people can't set up anyway.
    ///
    /// While false: the provider is always Apple On-Device whatever was
    /// saved, and Settings and the first-run setup show no cloud options.
    /// Keys a tester already saved stay in the Keychain, unused. The code is
    /// kept, not deleted; flip this to `true` to bring the options back
    /// (and update the privacy policy and App Privacy label first).
    static let cloudAIEnabled = false

    /// Lifetime free allowance before the paywall — see SUBSCRIPTION_PLAN.md.
    /// Does not reset; a user who has ever filed 25 receipts (or was never
    /// grandfathered in) needs a subscription for the 26th, forever.
    static let freeReceiptLimit = 25

    /// The one purchasable product: $7.99/year, auto-renewing, unlimited
    /// receipts. Read `Product.displayPrice` from StoreKit for the paywall
    /// rather than hard-coding "$7.99" anywhere user-facing — this string is
    /// only the App Store Connect product identifier.
    static let proYearlyProductID = "com.datatechnologygroup.receipts4tax.pro.yearly"

    /// Apple's standard EULA, acceptable in place of a custom Terms of Use
    /// per App Review 3.1.2 — see SUBSCRIPTION_PLAN.md.
    static let termsOfUseURL = "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/"

    /// The hosted Receipts4Tax Privacy Policy (PRIVACY.md's text), linked from
    /// the paywall. Required there: a subscription screen without a working
    /// Privacy Policy link is an automatic App Review 3.1.2 rejection. Use the
    /// same URL in App Store Connect's Privacy Policy URL field.
    static let privacyPolicyURL = "https://www.dtgincorp.com/privacy"

    /// Where "Contact Support" in Settings writes to — the same address the
    /// privacy policy's Contact section gives. Email rather than a web page
    /// so it works even when the website doesn't.
    static let supportEmail = "dtgincorp@gmail.com"

    /// The hosted Receipts4Tax support page (common questions + contact),
    /// linked from Settings → Help & Privacy. Use the same URL in App Store
    /// Connect's Support URL field.
    static let supportPageURL = "https://www.dtgincorp.com/receipts4tax-support"

    /// CSV header row, written when a category's local log file is first created.
    /// Currency and the converted amount come last so every reader that
    /// picks columns by position (vendor 0 … receipt file 4) is unaffected.
    /// Converted_Amount is the receipt's amount in Converted_Currency (the
    /// user's home currency), filled in for foreign receipts once converted.
    static let sheetHeader = [
        "Contractor_or_Vendor_Name", "Work_Date", "Amount", "Comments", "Receipt_File", "Scanned_Date", "Currency",
        "Converted_Amount", "Converted_Currency", "Exchange_Rate", "Rate_Date",
    ]

    /// The header before the Currency column existed. Older logs start with
    /// this (or `previousSheetHeaders`' other entry) until `LocalReceiptStore`
    /// next writes to them and upgrades it; their rows are simply short.
    static let legacySheetHeader = Array(sheetHeader.prefix(6))

    /// Every older header a log on disk may still have, newest first.
    static let previousSheetHeaders = [Array(sheetHeader.prefix(9)), Array(sheetHeader.prefix(7)), legacySheetHeader]
}
