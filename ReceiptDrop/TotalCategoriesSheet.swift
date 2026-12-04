import SwiftUI

/// "Customize": how each category appears under All — shown and counted in
/// the total, shown but not counted, or hidden. One list, so it's plain
/// what All includes (a long-press on a scrolling pill was easy to land on
/// the wrong category). Tapping a category's pill always shows it in full.
struct TotalCategoriesSheet: View {
    @ObservedObject var categoryStore: CategoryStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(categoryStore.categories, id: \.self) { category in
                        row(category)
                    }
                } footer: {
                    Text("For the All view: Count shows a category's receipts and adds them to the total. Don't Count shows them but leaves them out of the total. Hidden leaves them out of both. Tapping a category's pill always shows all its receipts and its own total.")
                }
            }
            .environment(\.defaultMinListRowHeight, 38)
            .navigationTitle("Show/Hide Categories")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Name on the left, the choice on the right as a small menu — a
    /// menu-style Picker ignored the smaller font, so at large text sizes
    /// the choice wrapped under longer names (HEATHERWOOD).
    private func row(_ category: String) -> some View {
        let mode = categoryStore.allViewMode(for: category)
        return HStack(spacing: 8) {
            Text(category)
                .font(.subheadline)
                .foregroundStyle(mode == .showAndCount ? .primary : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 4)
            Menu {
                Picker(selection: Binding(
                    get: { mode },
                    set: { categoryStore.setAllViewMode($0, for: category) })
                ) {
                    ForEach(CategoryStore.AllViewMode.allCases) { option in
                        Label { Text(option.title) } icon: { option.image }.tag(option)
                    }
                } label: {
                    EmptyView()
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 4) {
                    mode.mark
                    Text(mode.shortTitle)
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                }
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .fixedSize()
            }
            .accessibilityLabel("\(category): \(mode.title)")
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 14))
    }
}
