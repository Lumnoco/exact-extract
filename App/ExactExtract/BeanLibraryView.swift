import ExactExtractStore
import PhotosUI
import SwiftUI

/// The bean library — list, add, edit, delete.
///
/// A library rather than a free-text field on each shot, because the whole
/// point of the bean, dose and rating schema's `bean_id` is that correcting a bag's roast date fixes
/// every shot pulled from it. Typing "Ethiopia Guji" thirty times would give
/// thirty coffees that no fit can group.
struct BeanLibraryView: View {

    let store: ShotStore?

    @State private var beans: [BeanRecord] = []
    @State private var editing: BeanRecord?
    @State private var pendingDelete: BeanRecord?
    @State private var loadError: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if store == nil {
                    ContentUnavailableView(
                        "Library unavailable",
                        systemImage: "externaldrive.badge.xmark",
                        description: Text("The shot database could not be opened."))
                } else if beans.isEmpty {
                    ContentUnavailableView {
                        Label("No coffees yet", systemImage: "bag")
                    } description: {
                        Text("Add a bag to start attributing shots to it.")
                    } actions: {
                        Button("Add coffee") { editing = BeanRecord(name: "") }
                    }
                } else {
                    list
                }
            }
            .navigationTitle("Coffees")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editing = BeanRecord(name: "")
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                    .disabled(store == nil)
                }
            }
            .task { await reload() }
            .sheet(item: $editing) { bean in
                BeanEditor(bean: bean, store: store) { edited in
                    Task { await save(edited) }
                } onPhotoChange: {
                    Task { await reload() }
                }
            }
            // A confirmation rather than a swipe that just happens, because
            // the consequence is not obvious: the shots survive, but they stop
            // being attributable to a coffee, and no undo puts that back.
            .confirmationDialog(
                pendingDelete.map { "Delete \($0.name)?" } ?? "",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let bean = pendingDelete { Task { await delete(bean) } }
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: {
                Text(
                    "Shots pulled from this coffee keep every measurement, but "
                        + "lose the attribution — they will show no coffee name. "
                        + "This cannot be undone.")
            }
        }
    }

    private var list: some View {
        List {
            if let loadError {
                Text(loadError).font(.caption).foregroundStyle(.red)
            }
            ForEach(beans) { bean in
                Button {
                    editing = bean
                } label: {
                    BeanRow(bean: bean)
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button("Delete", role: .destructive) { pendingDelete = bean }
                }
            }
        }
    }

    private func reload() async {
        guard let store else { return }
        do {
            beans = try await store.beans()
            loadError = nil
        } catch {
            loadError = String(describing: error)
        }
    }

    private func save(_ bean: BeanRecord) async {
        guard let store else { return }
        do {
            _ = try await store.save(bean)
            await reload()
        } catch {
            loadError = String(describing: error)
        }
    }

    private func delete(_ bean: BeanRecord) async {
        pendingDelete = nil
        guard let store, let id = bean.id else { return }
        do {
            try await store.deleteBean(id: id)
            await reload()
        } catch {
            loadError = String(describing: error)
        }
    }
}

private struct BeanRow: View {
    let bean: BeanRecord

    var body: some View {
        HStack(spacing: 12) {
            // A consistent left column, image or not — a list where some rows
            // have a picture and others collapse is harder to scan, and
            // scanning is the whole reason the picture is here.
            BeanThumbnail(thumbnail: bean.thumbnail)
            details
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(bean.name).font(.subheadline.weight(.medium))
            let details = [bean.roaster, bean.origin, bean.process]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            if !details.isEmpty {
                Text(details).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                if let level = bean.roastLevel {
                    Label(level.label, systemImage: "flame")
                }
                // Days off roast rather than the date: it is the number that
                // actually explains why a shot tasted different, and the store
                // already computes it on calendar days.
                if let days = bean.daysOffRoast(at: Date()) {
                    Label("\(days)d off roast", systemImage: "calendar")
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Add or edit one coffee.
struct BeanEditor: View {

    @State var bean: BeanRecord
    let store: ShotStore?
    let onSave: (BeanRecord) -> Void
    let onPhotoChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var hasRoastDate: Bool
    @State private var pickedItem: PhotosPickerItem?
    @State private var showingCamera = false
    @State private var photoError: String?

    init(
        bean: BeanRecord,
        store: ShotStore?,
        onSave: @escaping (BeanRecord) -> Void,
        onPhotoChange: @escaping () -> Void
    ) {
        _bean = State(initialValue: bean)
        _hasRoastDate = State(initialValue: bean.roastedOn != nil)
        self.store = store
        self.onSave = onSave
        self.onPhotoChange = onPhotoChange
    }

    private var canSave: Bool {
        !bean.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A photo is attached to a *saved* coffee, so a brand-new one has to be
    /// saved first. Rather than silently disabling the buttons, the section
    /// says why — an inert control with no explanation reads as a bug.
    private var canAttachPhoto: Bool { bean.id != nil && store != nil }

    @ViewBuilder
    private var photoSection: some View {
        Section {
            HStack(spacing: 14) {
                BeanThumbnail(thumbnail: bean.thumbnail, size: 64)
                VStack(alignment: .leading, spacing: 8) {
                    if canAttachPhoto {
                        HStack(spacing: 12) {
                            if CameraPicker.isAvailable {
                                Button {
                                    showingCamera = true
                                } label: {
                                    Label("Camera", systemImage: "camera")
                                }
                                .buttonStyle(.bordered)
                            }
                            PhotosPicker(selection: $pickedItem, matching: .images) {
                                Label("Library", systemImage: "photo")
                            }
                            .buttonStyle(.bordered)
                        }
                        if bean.thumbnail != nil {
                            Button("Remove photo", role: .destructive) {
                                Task { await clearPhoto() }
                            }
                            .font(.caption)
                        }
                    } else {
                        Text("Save this coffee first, then add a photo.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let photoError {
                Text(photoError).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Photo")
        } footer: {
            Text(
                "A picture of the bag, so you can pick it out by sight rather than "
                    + "by name. Stored in your archive on this device, downscaled.")
        }
    }

    private func store(_ image: UIImage) async {
        guard let store, let id = bean.id else { return }
        guard let encoded = BeanPhoto.encode(image) else {
            photoError = "That image could not be encoded."
            return
        }
        do {
            try await store.setBeanPhoto(
                photo: encoded.photo, thumbnail: encoded.thumbnail, for: id)
            bean.thumbnail = encoded.thumbnail
            photoError = nil
            onPhotoChange()
        } catch {
            photoError = String(describing: error)
        }
    }

    private func clearPhoto() async {
        guard let store, let id = bean.id else { return }
        do {
            try await store.setBeanPhoto(photo: nil, thumbnail: nil, for: id)
            bean.thumbnail = nil
            onPhotoChange()
        } catch {
            photoError = String(describing: error)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $bean.name)
                    TextField("Roaster", text: $bean.roaster)
                } footer: {
                    Text("Name is the only thing required.")
                }

                Section("Origin") {
                    TextField("Origin", text: $bean.origin)
                    TextField("Process", text: $bean.process)
                    Picker("Roast", selection: $bean.roastLevel) {
                        Text("Not set").tag(RoastLevel?.none)
                        ForEach(RoastLevel.allCases, id: \.self) { level in
                            Text(level.label).tag(RoastLevel?.some(level))
                        }
                    }
                }

                Section {
                    Toggle("Roast date known", isOn: $hasRoastDate)
                    if hasRoastDate {
                        DatePicker(
                            "Roasted",
                            selection: Binding(
                                get: { bean.roastedOn ?? Date() },
                                set: { bean.roastedOn = $0 }),
                            in: ...Date(),
                            displayedComponents: .date)
                    }
                } footer: {
                    // Degassing is a real confound in any fit over this archive
                    // — the same bean at 3 and 20 days off roast behaves
                    // differently — so this is worth asking for, and worth
                    // leaving genuinely optional.
                    Text(
                        "Used for days off roast. Leave off if you do not know it "
                            + "— a guessed date is worse than none.")
                }

                photoSection

                Section("Notes") {
                    TextField("Notes", text: $bean.notes, axis: .vertical)
                        .lineLimit(3...6)
                }
            }
            .sheet(isPresented: $showingCamera) {
                CameraPicker { image in Task { await store(image) } }
                    .ignoresSafeArea()
            }
            .onChange(of: pickedItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                        let image = UIImage(data: data)
                    {
                        await store(image)
                    } else {
                        photoError = "That image could not be read."
                    }
                    pickedItem = nil
                }
            }
            .navigationTitle(bean.id == nil ? "Add coffee" : "Edit coffee")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if !hasRoastDate { bean.roastedOn = nil }
                        bean.name = bean.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(bean)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}
