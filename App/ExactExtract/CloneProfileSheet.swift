import ExactExtractStore
import SwiftUI

/// Copy a profile for another coffee (owner). A recipe carries one
/// coffee; a new bag gets its own copy of the curve, grind, speed, dose and
/// yield. Pick the coffee here, or add it, name the copy, and it is armed.
/// Nothing is saved until Clone.
struct CloneProfileSheet: View {
    let profile: ProfileRecord
    let library: ProfileLibrary
    /// Called with the saved, armed copy.
    var onCloned: (ProfileRecord) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var beanID: Int64?
    @State private var name: String
    /// Once the name is typed by hand, choosing a coffee stops rewriting it.
    @State private var nameEdited = false
    @State private var adding: BeanRecord?
    @State private var cloning = false

    init(
        profile: ProfileRecord, library: ProfileLibrary,
        onCloned: @escaping (ProfileRecord) -> Void = { _ in }
    ) {
        self.profile = profile
        self.library = library
        self.onCloned = onCloned
        _name = State(initialValue: profile.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Coffee for the copy") {
                    Button {
                        adding = BeanRecord(name: "")
                    } label: {
                        Label("Add coffee", systemImage: "plus")
                    }
                    ForEach(library.beans) { bean in
                        BeanChoiceRow(
                            thumbnail: bean.thumbnail, title: bean.name,
                            subtitle: subtitle(for: bean), isSelected: beanID == bean.id
                        ) { choose(bean.id) }
                    }
                }
                Section("Name") {
                    TextField(
                        "Name",
                        text: Binding(
                            get: { name },
                            set: {
                                name = $0
                                nameEdited = true
                            }))
                }
                Section("Copied as is") {
                    Text(copiedSummary).foregroundStyle(.secondary)
                }
                if let error = library.lastError {
                    Section { Text(error).foregroundStyle(Theme.Role.danger) }
                }
            }
            .navigationTitle("Clone \(profile.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Clone and arm") { Task { await clone() } }
                        .disabled(!canClone)
                }
            }
            .sheet(item: $adding) { bean in
                BeanEditor(bean: bean, store: library.shotStore) { added in
                    Task {
                        if let id = await library.addBean(added) { choose(id) }
                    }
                } onPhotoChange: {}
            }
        }
        // Beans added in History → Beans are not pushed to the library.
        .task { await library.reload() }
    }

    private var canClone: Bool {
        beanID != nil && !name.trimmingCharacters(in: .whitespaces).isEmpty && !cloning
    }

    private func choose(_ id: Int64?) {
        beanID = id
        guard !nameEdited else { return }
        name = CloneName.suggest(
            for: profile.name,
            from: library.beans.first { $0.id == profile.beanID },
            to: library.beans.first { $0.id == id })
    }

    private func clone() async {
        cloning = true
        defer { cloning = false }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard let copy = await library.clone(profile, beanID: beanID, name: trimmed) else { return }
        onCloned(copy)
        dismiss()
    }

    private func subtitle(for bean: BeanRecord) -> String {
        var parts = [bean.roaster].filter { !$0.isEmpty }
        if let age = bean.roastAge() { parts.append(age) }
        if bean.id == profile.beanID { parts.append("the original's coffee") }
        return parts.joined(separator: " · ")
    }

    /// "3 stages · up to 9.0 bar · 180 µm · 800 rpm · 18 g → 36 g · 1:2.0"
    private var copiedSummary: String {
        let stages = profile.recipe.stages
        let peak = stages.map(\.bar).max() ?? 0
        return [
            (stages.count == 1 ? "1 stage" : "\(stages.count) stages")
                + String(format: " · up to %.1f bar", peak),
            profile.grindSummary,
            profile.doseAndYield,
        ].compactMap { $0 }.joined(separator: " · ")
    }
}

/// The copy's suggested name (owner): the old coffee's name swapped
/// for the new one's where the profile name carries it, so "Guji 1:2 bloom"
/// cloned from Ethiopia Guji Hambela to Kenya Kiambu AA is "Kiambu 1:2 bloom".
enum CloneName {

    /// Words shorter than this are not matched: "AA" or "de" in a coffee's
    /// name says nothing about which coffee a profile is named for.
    static let minimumWordLength = 3

    static func suggest(for name: String, from old: BeanRecord?, to new: BeanRecord?) -> String {
        guard let new, new.id != old?.id else { return name + " copy" }
        let newWords = words(new.name)
        if let old, !newWords.isEmpty {
            for (index, word) in words(old.name).enumerated()
            where word.count >= minimumWordLength {
                guard let range = wholeWord(word, in: name) else { continue }
                let replacement = newWords[min(index, newWords.count - 1)]
                return name.replacingCharacters(in: range, with: replacement)
            }
        }
        return "\(name) (\(new.name))"
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// `word` in `text` as a whole word, ignoring case.
    private static func wholeWord(_ word: String, in text: String) -> Range<String.Index>? {
        let pattern = "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b"
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive])
    }
}
