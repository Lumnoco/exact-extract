import Foundation
import Testing

@testable import ExactExtractStore

/// Stand-ins for a downscaled JPEG. Content is irrelevant to the store — it
/// hands bytes back exactly as given — but the *sizes* are the point: the
/// thumbnail is what a list selects for every row, the photo is not.
private let thumbnailBytes: [UInt8] = Array(repeating: 0xAB, count: 2_048)
private let photoBytes: [UInt8] = Array(repeating: 0xCD, count: 64_000)

private func bean(_ name: String = "Ethiopia Guji") -> BeanRecord {
    BeanRecord(name: name, roaster: "Some Roaster")
}

@Suite("Bean photos")
struct BeanPhotoTests {

    @Test("A bag with no photo is the normal state, not a missing one")
    func noPhotoIsNormal() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(bean())

        #expect(try await store.beanPhoto(id: id) == nil)
        #expect(try await store.beans().first?.thumbnail == nil)
    }

    @Test("Photo and thumbnail survive storage byte for byte")
    func photoRoundTrips() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(bean())

        try await store.setBeanPhoto(photo: photoBytes, thumbnail: thumbnailBytes, for: id)

        #expect(try await store.beanPhoto(id: id) == photoBytes)
        #expect(try await store.beans().first?.thumbnail == thumbnailBytes)
    }

    @Test("Listing beans carries the thumbnail and never the full photo")
    func listCarriesThumbnailOnly() async throws {
        // The reason the two are separate columns: a list of forty bags must
        // not pull forty full-size images into memory to draw 40pt squares.
        // `BeanRecord` has no photo field at all, so this is enforced by the
        // type rather than by remembering — the test pins the intent.
        let store = try ShotStore(.memory)
        let id = try await store.save(bean())
        try await store.setBeanPhoto(photo: photoBytes, thumbnail: thumbnailBytes, for: id)

        let listed = try #require(try await store.beans().first)
        #expect(listed.thumbnail == thumbnailBytes)
        // Fetching the full image is a deliberate second call.
        #expect(try await store.beanPhoto(id: id) == photoBytes)
    }

    @Test("Clearing a photo clears both halves")
    func clearingRemovesBoth() async throws {
        // A thumbnail without its photo — or the reverse — is a state no
        // reader should have to handle, so they are written together.
        let store = try ShotStore(.memory)
        let id = try await store.save(bean())
        try await store.setBeanPhoto(photo: photoBytes, thumbnail: thumbnailBytes, for: id)

        try await store.setBeanPhoto(photo: nil, thumbnail: nil, for: id)

        #expect(try await store.beanPhoto(id: id) == nil)
        #expect(try await store.beans().first?.thumbnail == nil)
    }

    @Test("Editing a coffee's details does not disturb its photo")
    func savingRecordKeepsPhoto() async throws {
        // `BeanRecord` carries no photo, so a whole-record save must leave the
        // image alone. If `save` ever started writing these columns, renaming a
        // bag would silently delete its picture.
        let store = try ShotStore(.memory)
        let id = try await store.save(bean())
        try await store.setBeanPhoto(photo: photoBytes, thumbnail: thumbnailBytes, for: id)

        var edited = try #require(try await store.bean(id: id))
        edited.name = "Renamed"
        _ = try await store.save(edited)

        #expect(try await store.bean(id: id)?.name == "Renamed")
        #expect(try await store.beanPhoto(id: id) == photoBytes)
        #expect(try await store.bean(id: id)?.thumbnail == thumbnailBytes)
    }

    @Test("An empty photo is distinguishable from no photo")
    func emptyIsNotNil() async throws {
        // Not a distinction anyone will exercise deliberately, but a decoder
        // that produced zero bytes is a bug and "no photo taken" is not, and
        // collapsing them would hide the first behind the second.
        let store = try ShotStore(.memory)
        let id = try await store.save(bean())

        try await store.setBeanPhoto(photo: [], thumbnail: [], for: id)

        #expect(try await store.beanPhoto(id: id) == [])
        #expect(try await store.beanPhoto(id: id) != nil)
    }

    @Test("Deleting a coffee takes its photo with it")
    func deleteRemovesPhoto() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(bean())
        try await store.setBeanPhoto(photo: photoBytes, thumbnail: thumbnailBytes, for: id)

        try await store.deleteBean(id: id)

        #expect(try await store.beanPhoto(id: id) == nil)
        #expect(try await store.beanCount() == 0)
    }
}

@Suite("Schema v5 migration")
struct SchemaV5MigrationTests {

    @Test("A v4 database migrates to v5 and keeps the coffees it already had")
    func migratesFromV4() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        do {
            let store = try ShotStore(.file(url))
            _ = try await store.save(bean("Kenya Nyeri"))
        }
        try SchemaFixture.windBack(url, to: 4)

        let store = try ShotStore(.file(url))
        let listed = try #require(try await store.beans().first)

        #expect(listed.name == "Kenya Nyeri")
        // The column v5 added is null for a row written before it, which is
        // exactly what "no photo" looks like anyway.
        #expect(listed.thumbnail == nil)

        // And the new column works on the migrated row.
        let id = try #require(listed.id)
        try await store.setBeanPhoto(photo: photoBytes, thumbnail: thumbnailBytes, for: id)
        #expect(try await store.beanPhoto(id: id) == photoBytes)
    }

    @Test("A v1 database migrates all the way to v5")
    func migratesFromV1() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        _ = try ShotStore(.file(url))
        try SchemaFixture.windBack(url, to: 1)

        let store = try ShotStore(.file(url))
        let id = try await store.save(bean())
        try await store.setBeanPhoto(photo: photoBytes, thumbnail: thumbnailBytes, for: id)

        #expect(try await store.beanPhoto(id: id) == photoBytes)
    }
}
