import SwiftUI

/// Every row on the Settings page, with the words people might type to find
/// it — the way iOS Settings finds "Dark Mode" under Display & Brightness.
/// `SettingsView.row(_:)` draws each one, on the page and in search results.
enum SettingsSearchRow: String, CaseIterable, Identifiable {
    case categories, backup, recentlyDeleted, notDuplicate, classify
    case currency, textSize, appearance
    case help, contact, privacy
    case plan, subscribe, manageSubscription, restore, reading, storage, aboutData

    var id: String { rawValue }

    var title: String {
        switch self {
        case .categories: return "Categories"
        case .backup: return "Archive & Backup"
        case .recentlyDeleted: return "Recently Deleted"
        case .notDuplicate: return "Marked Not a Duplicate"
        case .classify: return "Classify Untyped Receipts"
        case .currency: return "Home Currency"
        case .textSize: return "Text Size"
        case .appearance: return "Appearance"
        case .help: return "Help & FAQ"
        case .contact: return "Contact Support"
        case .privacy: return "Privacy Policy"
        case .plan: return "Plan"
        case .subscribe: return "Subscribe — Unlimited Receipts"
        case .manageSubscription: return "Manage Subscription"
        case .restore: return "Restore Purchases"
        case .reading: return "Receipt Reading"
        case .storage: return "Storage"
        case .aboutData: return "About Your Data"
        }
    }

    /// Other words that should find this row. Lowercase.
    var keywords: [String] {
        switch self {
        case .categories: return ["folders", "organize", "rename", "category"]
        case .backup: return ["archive", "export", "zip", "restore", "icloud", "save", "copy", "lost phone", "csv"]
        case .recentlyDeleted: return ["trash", "bin", "undelete", "deleted", "recover"]
        case .notDuplicate: return ["duplicates", "dismissed", "hidden", "warning"]
        case .classify: return ["vendor type", "business type", "classify"]
        case .currency: return ["currency", "money", "dollar", "rupee", "euro", "pound", "yen", "exchange rate", "conversion"]
        case .textSize: return ["font", "bigger", "larger", "smaller", "accessibility", "text"]
        case .appearance: return ["dark mode", "light mode", "theme", "night", "colour", "color"]
        case .help: return ["faq", "support", "questions", "how to"]
        case .contact: return ["email", "support", "feedback", "bug", "problem"]
        case .privacy: return ["privacy", "policy", "data", "gdpr", "dpdp"]
        case .plan: return ["subscription", "pro", "free", "receipts left", "limit"]
        case .subscribe: return ["subscription", "buy", "purchase", "upgrade", "pro", "unlimited", "price"]
        case .manageSubscription: return ["subscription", "cancel", "renew", "billing"]
        case .restore: return ["purchases", "subscription", "restore", "new phone"]
        case .reading: return ["apple intelligence", "ai", "ocr", "scan", "read", "extraction"]
        case .storage: return ["iphone", "files", "location", "where", "stored"]
        case .aboutData: return ["privacy", "data", "backup", "info", "where"]
        }
    }

    var systemImage: String {
        switch self {
        case .categories: return "folder.fill"
        case .backup: return "archivebox.fill"
        case .recentlyDeleted: return "trash.fill"
        case .notDuplicate: return "eye.slash.fill"
        case .classify: return "tag.fill"
        case .currency: return "dollarsign"
        case .textSize: return "textformat.size"
        case .appearance: return "circle.lefthalf.filled"
        case .help: return "questionmark"
        case .contact: return "envelope.fill"
        case .privacy: return "hand.raised.fill"
        case .plan: return "person.crop.circle.fill"
        case .subscribe: return "infinity"
        case .manageSubscription: return "creditcard.fill"
        case .restore: return "arrow.clockwise"
        case .reading: return "text.viewfinder"
        case .storage: return "internaldrive.fill"
        case .aboutData: return "info"
        }
    }

    var tint: Color {
        switch self {
        case .categories, .textSize, .help, .subscribe, .manageSubscription, .aboutData: return .blue
        case .backup: return .orange
        case .recentlyDeleted: return .red
        case .classify: return .purple
        case .currency: return .green
        case .appearance, .reading: return .indigo
        case .contact: return .teal
        case .notDuplicate, .privacy, .plan, .restore, .storage: return .gray
        }
    }

    /// Opens outside the app (web page, Mail, App Store account page).
    var isExternal: Bool {
        [.help, .contact, .privacy, .manageSubscription].contains(self)
    }

    var label: SettingsRowLabel {
        SettingsRowLabel(title, systemImage: systemImage, tint: tint, external: isExternal,
                         titleColor: self == .subscribe ? Theme.actionBlue : Color.primary)
    }

    /// Rows whose title or keywords contain every word typed, in page order.
    /// Case- and accent-insensitive; "dark" finds Appearance, "rupee" finds
    /// Home Currency, "trash" finds Recently Deleted.
    static func matching(_ query: String, in rows: [SettingsSearchRow] = allCases) -> [SettingsSearchRow] {
        let words = query.split(whereSeparator: \.isWhitespace).map { fold(String($0)) }
        guard !words.isEmpty else { return [] }
        return rows.filter { row in
            let haystack = fold(([row.title] + row.keywords).joined(separator: " "))
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
