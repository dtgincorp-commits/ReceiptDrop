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
                    Text("Show, Don't Count lists the receipts but leaves them out of the total. Hide leaves them out of both. Tapping a category's pill still shows all its receipts and its own total.")
                }
            }
            .navigationTitle("Under All")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ category: String) -> some View {
        let mode = categoryStore.allViewMode(for: category)
        return Picker(selection: Binding(
            get: { mode },
            set: { categoryStore.setAllViewMode($0, for: category) })
        ) {
            ForEach(CategoryStore.AllViewMode.allCases) { option in
                Label(option.title, systemImage: option.systemImage).tag(option)
            }
        } label: {
            Text(category)
                .foregroundStyle(mode == .showAndCount ? .primary : .secondary)
        }
        .pickerStyle(.menu)
    }
}
