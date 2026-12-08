import Foundation

/// What to tell someone whose iPhone can't run Apple Intelligence at all
/// (older hardware, or iOS before 26) — as opposed to one where it is just
/// switched off or still downloading, which `FoundationModelsService.readiness`
/// already distinguishes. With cloud AI switched off
/// (`AppConstants.cloudAIEnabled`), these iPhones get the capture form
/// pre-filled from the printed text, so the app says so plainly, once at
/// first run and permanently in Settings — informative, never a nag.
enum AppleIntelligenceSupport {
    /// True when this iPhone can never run Apple's on-device model.
    static var deviceCannotRun: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if case .deviceNotEligible = FoundationModelsService.readiness { return true }
            return false
        }
        #endif
        return true
    }

    static let notSupportedTitle = "This iPhone doesn't support Apple Intelligence"

    static let notSupportedDetail = "Receipts4Tax fills in each receipt's amount, vendor and date from its printed text for you to check before saving. On iPhone 15 Pro or newer, with the latest iOS and Apple Intelligence turned on, receipts are read automatically."
}
