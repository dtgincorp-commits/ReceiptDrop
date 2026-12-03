import SwiftUI

/// "Edit Total": which categories the All total adds up. One checklist,
/// so it's plain what counts — a long-press on a scrolling pill was easy
/// to land on the wrong category.
struct TotalCategoriesSheet: View {
    @ObservedObject var categoryStore: CategoryStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(categoryStore.categories, id: \.self) { category in
                        let counted = !categoryStore.isLeftOutOfTotal(category)
                        Button {
                            categoryStore.setLeftOutOfTotal(counted, for: category)
                        } label: {
                            HStack {
                                Text(category)
                                    .foregroundStyle(counted ? .primary : .secondary)
                                Spacer()
                                Image(systemName: counted ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(counted ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(counted ? .isSelected : [])
                        .accessibilityHint(counted ? "Counted in the total" : "Left out of the total")
                    }
                } footer: {
                    Text("Unticked categories still show under All; only the total leaves them out. Tapping a category's pill still shows its own total.")
                }
            }
            .navigationTitle("Count in Total")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
