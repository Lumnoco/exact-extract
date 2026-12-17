import ExactExtractStore
import SwiftUI

/// Choosing which coffee a shot was pulled from.
///
/// A sheet rather than a `Picker`, for one reason: a picker's menu is a list of
/// **names**, and names are the thing you are worst at recalling about a bag of
/// coffee. "Which of these three is it" is a visual question — you know the bag
/// by its label — so the chooser shows the photo at a size you can actually
/// recognise, with the name as the caption rather than the whole affordance.
///
/// Text search is still here, because it is the right tool once the library is
/// long and you *do* remember the name. The two are complementary: the photos
/// make a short library instant, the search makes a long one tractable.
struct BeanPickerView: View {

    let beans: [BeanRecord]
    @Binding var selection: Int64?
    /// Adds a coffee and returns its id. When set, the picker offers "Add
    /// coffee" and selects the new bag, so a coffee can be added where it is
    /// being chosen rather than only in History → Beans.
    var addBean: ((BeanRecord) async -> Int64?)? = nil
    /// For the coffee editor's photo handling.
    var store: ShotStore? = nil
    @State private var adding: BeanRecord?

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [BeanRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return beans }
        return beans.filter { bean in
            [bean.name, bean.roaster, bean.origin, bean.process]
                .contains { $0.localizedCaseInsensitiveContains(trimmed) }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if addBean != nil {
                        Button {
                            adding = BeanRecord(name: "")
                        } label: {
                            Label("Add coffee", systemImage: "plus")
                        }
                    }
                    row(
                        thumbnail: nil, title: "No coffee", subtitle: "Leave this shot unattributed",
                        isSelected: selection == nil
                    ) {
                        selection = nil
                        dismiss()
                    }
                }

                Section {
                    if filtered.isEmpty {
                        Text(beans.isEmpty ? "No coffees in your library yet." : "No matches.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(filtered) { bean in
                        row(
                            thumbnail: bean.thumbnail,
                            title: bean.name,
                            subtitle: subtitle(for: bean),
                            isSelected: selection == bean.id
                        ) {
                            selection = bean.id
                            dismiss()
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Name, roaster or origin")
            .sheet(item: $adding) { bean in
                BeanEditor(bean: bean, store: store) { added in
                    Task {
                        if let id = await addBean?(added) {
                            selection = id
                            dismiss()
                        }
                    }
                } onPhotoChange: {}
            }
            .navigationTitle("Coffee")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func subtitle(for bean: BeanRecord) -> String {
        var parts = [bean.roaster, bean.origin].filter { !$0.isEmpty }
        if let days = bean.daysOffRoast(at: Date()) {
            parts.append("\(days)d off roast")
        }
        return parts.joined(separator: " · ")
    }

    private func row(
        thumbnail: [UInt8]?,
        title: String,
        subtitle: String,
        isSelected: Bool,
        select: @escaping () -> Void
    ) -> some View {
        BeanChoiceRow(
            thumbnail: thumbnail, title: title, subtitle: subtitle, isSelected: isSelected,
            select: select)
    }
}

/// One coffee to choose, photo first: you know a bag by its label. Shared by
/// the picker and the clone sheet.
struct BeanChoiceRow: View {
    let thumbnail: [UInt8]?
    let title: String
    let subtitle: String
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 14) {
                // Larger than the library list's 44pt. This is the screen where
                // recognition is the task, so the picture gets the space.
                BeanThumbnail(thumbnail: thumbnail, size: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
