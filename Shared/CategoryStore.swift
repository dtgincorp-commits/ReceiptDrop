import Foundation

/// User-editable category list, stored in App Group UserDefaults so the
/// share extension sees edits made in the main app's Settings screen.
final class CategoryStore: ObservableObject {
    static let shared = CategoryStore()

    @Published private(set) var categories: [String]
    /// User-written description of what each category is for (e.g. "DTG:
    /// expenses for my IT company"), keyed by category name. Fed into the
    /// extraction prompt as `categoryContext` so the model has real signal
    /// for judging whether a receipt looks like it belongs and for writing
    /// better Comments. Categories with no description simply aren't present
    /// in this dictionary.
    @Published private(set) var descriptions: [String: String]
    /// Categories left out of the All total (a vacation kept alongside
    /// work receipts). Their receipts still show under All; only the total
    /// skips them, and says so. Stored uppercased.
    @Published private(set) var leftOutOfTotal: Set<String>
    /// Categories whose receipts don't show under All at all (and so aren't
    /// in its total either). Tapping the category's pill still shows them.
    /// Stored uppercased.
    @Published private(set) var hiddenFromAll: Set<String>

    private let defaults: UserDefaults

    private init() {
        // Force-unwrap is intentional: a nil suite means the App Group
        // entitlement is misconfigured, which we want to surface loudly.
        let defaults = UserDefaults(suiteName: AppConstants.appGroupID)!
        let savedCategories = defaults.stringArray(forKey: AppConstants.DefaultsKeys.categories)
        let resolvedCategories = (savedCategories?.isEmpty == false) ? savedCategories! : AppConstants.defaultCategories
        self.defaults = defaults
        categories = resolvedCategories
        descriptions = (defaults.dictionary(forKey: AppConstants.DefaultsKeys.categoryDescriptions) as? [String: String]) ?? [:]
        leftOutOfTotal = Set(defaults.stringArray(forKey: AppConstants.DefaultsKeys.categoriesLeftOutOfTotal) ?? [])
        hiddenFromAll = Set(defaults.stringArray(forKey: AppConstants.DefaultsKeys.categoriesHiddenFromAll) ?? [])
        if savedCategories?.isEmpty != false {
            defaults.set(resolvedCategories, forKey: AppConstants.DefaultsKeys.categories)
        }
    }

    /// Returns whether `name` was actually added — `false` for an empty name
    /// or one that already exists (case-insensitively). Restore and other
    /// bulk callers rely on that being a silent no-op rather than an error
    /// (re-adding an already-present category on every restore is normal,
    /// expected behavior, not something to surface); the interactive "Add
    /// Category" UI is the one place the return value matters, so it can
    /// show "already exists" instead of silently clearing the text field as
    /// if the category had been created.
    /// Why a name someone typed can't be a category, or nil when it can.
    /// A category name becomes a folder name, so it must not climb out of
    /// the Receipts folder ("..", a leading "/"), hide itself (a leading
    /// "."), or carry invisible characters — control codes, or the
    /// right-to-left overrides that make "gpj.exe" display as "exe.jpg".
    /// "Food/Meals" and emoji stay allowed, as before. Checked where a
    /// person types a name; `add` itself stays permissive so Restore can
    /// bring back whatever an older backup holds (Restore has its own
    /// path check, `RestoreService.isSafePathComponent`).
    static func nameProblem(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if name.hasPrefix(".") || name.hasPrefix("/") {
            return "A category name can't start with \".\" or \"/\"."
        }
        if name.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
            return "A category name can't contain \"..\" between slashes."
        }
        let invisible = name.unicodeScalars.contains {
            $0.properties.generalCategory == .control
                || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
        }
        if invisible { return "A category name can't contain hidden characters." }
        return nil
    }

    @discardableResult
    func add(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        // Case-insensitive on purpose: `trimmed` is always uppercase, but
        // existing entries aren't guaranteed to be — the hardcoded
        // `AppConstants.defaultCategories` seed ("Sample Category") never
        // goes through this uppercasing, so a case-sensitive check here let
        // restore (which calls `add` for every category in a backup's
        // manifest) silently create a second "SAMPLE CATEGORY" duplicate.
        guard !trimmed.isEmpty,
              !categories.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame })
        else { return false }
        categories.append(trimmed)
        persist()
        return true
    }

    func remove(at offsets: IndexSet) {
        for index in offsets {
            descriptions.removeValue(forKey: categories[index])
            leftOutOfTotal.remove(categories[index].uppercased())
            hiddenFromAll.remove(categories[index].uppercased())
        }
        persistLeftOutOfTotal()
        categories.remove(atOffsets: offsets)
        persist()
        persistDescriptions()
    }

    /// Removes one category by name — used by category-merge cleanup, where
    /// the caller has a name, not an index into the live `categories` array.
    func remove(named name: String) {
        guard let index = categories.firstIndex(of: name) else { return }
        remove(at: IndexSet(integer: index))
    }

    func description(for category: String) -> String {
        descriptions[category] ?? ""
    }

    func setDescription(_ text: String, for category: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            descriptions.removeValue(forKey: category)
        } else {
            descriptions[category] = trimmed
        }
        persistDescriptions()
    }

    /// Case-insensitive, like the category filter: a receipt's own category
    /// string may differ in case from the stored name.
    func isLeftOutOfTotal(_ category: String) -> Bool {
        leftOutOfTotal.contains(category.uppercased())
    }

    func setLeftOutOfTotal(_ leftOut: Bool, for category: String) {
        if leftOut {
            leftOutOfTotal.insert(category.uppercased())
        } else {
            leftOutOfTotal.remove(category.uppercased())
            hiddenFromAll.remove(category.uppercased())  // counted means shown
        }
        persistLeftOutOfTotal()
    }

    private func persistLeftOutOfTotal() {
        defaults.set(leftOutOfTotal.sorted(), forKey: AppConstants.DefaultsKeys.categoriesLeftOutOfTotal)
        defaults.set(hiddenFromAll.sorted(), forKey: AppConstants.DefaultsKeys.categoriesHiddenFromAll)
    }

    /// How a category appears under All.
    enum AllViewMode: String, CaseIterable, Identifiable {
        case showAndCount, showOnly, hide
        var id: String { rawValue }
        var title: String {
            switch self {
            case .showAndCount: return "Show and Count"
            case .showOnly: return "Show, Don't Count"
            case .hide: return "Hide"
            }
        }
        var systemImage: String {
            switch self {
            case .showAndCount: return "checkmark.circle"
            case .showOnly: return "minus.circle"
            case .hide: return "eye.slash"
            }
        }
    }

    func isHiddenFromAll(_ category: String) -> Bool {
        hiddenFromAll.contains(category.uppercased())
    }

    func allViewMode(for category: String) -> AllViewMode {
        if isHiddenFromAll(category) { return .hide }
        return isLeftOutOfTotal(category) ? .showOnly : .showAndCount
    }

    func setAllViewMode(_ mode: AllViewMode, for category: String) {
        let key = category.uppercased()
        switch mode {
        case .showAndCount:
            hiddenFromAll.remove(key); leftOutOfTotal.remove(key)
        case .showOnly:
            hiddenFromAll.remove(key); leftOutOfTotal.insert(key)
        case .hide:
            hiddenFromAll.insert(key); leftOutOfTotal.insert(key)
        }
        persistLeftOutOfTotal()
    }

    private func persist() {
        defaults.set(categories, forKey: AppConstants.DefaultsKeys.categories)
    }

    private func persistDescriptions() {
        defaults.set(descriptions, forKey: AppConstants.DefaultsKeys.categoryDescriptions)
    }
}
