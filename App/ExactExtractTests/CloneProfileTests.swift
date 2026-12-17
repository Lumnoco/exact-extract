import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractStore

/// cloning a recipe for another coffee.
@Suite("Clone a profile", .serialized)
@MainActor
struct CloneProfileTests {

    private static let guji = BeanRecord(id: 1, name: "Ethiopia Guji Hambela", roaster: "Square Mile")
    private static let kiambu = BeanRecord(id: 2, name: "Kenya Kiambu AA", roaster: "Tim Wendelboe")

    @Test("The old coffee's word in the name is swapped for the new one's")
    func namesSwapTheCoffee() {
        #expect(CloneName.suggest(for: "Guji 1:2 bloom", from: Self.guji, to: Self.kiambu)
            == "Kiambu 1:2 bloom")
        #expect(CloneName.suggest(for: "guji lungo", from: Self.guji, to: Self.kiambu)
            == "Kiambu lungo", "matched regardless of case")
    }

    @Test("Without the coffee in the name, the new coffee is added in brackets")
    func namesFallBack() {
        #expect(CloneName.suggest(for: "Morning", from: Self.guji, to: Self.kiambu)
            == "Morning (Kenya Kiambu AA)")
        #expect(CloneName.suggest(for: "Gujiland shot", from: Self.guji, to: Self.kiambu)
            == "Gujiland shot (Kenya Kiambu AA)", "whole words only")
        #expect(CloneName.suggest(for: "Morning", from: Self.guji, to: Self.guji)
            == "Morning copy", "the same coffee is a plain copy")
    }

    private func library() async throws -> (ProfileLibrary, ProfileRecord, Int64) {
        let store = try ShotStore(.memory)
        let library = ProfileLibrary(defaults: isolatedDefaults("clone"))
        await library.attach(store)
        let oldBean = try await store.save(BeanRecord(name: "Ethiopia Guji Hambela"))
        await library.reload()
        let recipe = SlotRecipe(
            name: "Guji 1:2 bloom", brewByWeight: true, weight: 36,
            stages: [BrewStage(time: 25, bar: 9, priority: .pressure)])
        let original = try #require(
            await library.save(
                ProfileRecord(
                    recipe: recipe, beanID: oldBean, dose: 18, grind: GrindSetting(value: 180),
                    grindRPM: 800)))
        library.arm(original)
        return (library, original, oldBean)
    }

    @Test("Clone saves a copy for the new coffee, arms it, and leaves the original alone")
    func cloneArmsTheCopy() async throws {
        let (library, original, oldBean) = try await library()
        let newBean = try #require(await library.addBean(BeanRecord(name: "Kenya Kiambu AA")))

        let copy = try #require(
            await library.clone(original, beanID: newBean, name: "Kiambu 1:2 bloom"))

        #expect(copy.id != original.id)
        #expect(copy.beanID == newBean)
        #expect(copy.name == "Kiambu 1:2 bloom")
        #expect(copy.recipe.stages == original.recipe.stages)
        #expect(copy.recipe.weight == 36)
        #expect(copy.grind.value == 180)
        #expect(copy.grindRPM == 800)
        #expect(copy.dose == 18)
        #expect(library.armedID == copy.id, "a new bag usually means the next shot uses it")

        let untouched = try #require(library.profiles.first { $0.id == original.id })
        #expect(untouched.beanID == oldBean)
        #expect(untouched.name == "Guji 1:2 bloom")
    }

    @Test("A coffee added where it is chosen is in the library at once")
    func addBeanIsListed() async throws {
        let (library, _, _) = try await library()
        let id = try #require(await library.addBean(BeanRecord(name: "Kenya Kiambu AA")))
        #expect(library.beans.contains { $0.id == id && $0.name == "Kenya Kiambu AA" })
    }
}
