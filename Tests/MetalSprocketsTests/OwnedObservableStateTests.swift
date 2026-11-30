@testable import MetalSprockets
import Observation
import Testing

@MainActor
@Suite("@MSState owning an @Observable model")
struct OwnedObservableStateTests {
    @Observable
    final class Model {
        nonisolated(unsafe) static var initCount = 0
        var count = 0
        init() { Self.initCount += 1 }
    }

    final class Recorder {
        var counts: [Int] = []
        var models: [ObjectIdentifier] = []
    }

    struct Owner: Element {
        @MSState var model = Model()
        let recorder: Recorder
        let generation: Int

        init(recorder: Recorder, generation: Int) {
            self.recorder = recorder
            self.generation = generation
        }

        var body: some Element {
            // swiftlint:disable:next redundant_discardable_let
            let _ = record()
            EmptyElement()
        }

        private func record() {
            recorder.counts.append(model.count)
            recorder.models.append(ObjectIdentifier(model))
        }
    }

    @Test func `the model is created once and survives updates, and its changes re-run the body`() throws {
        Model.initCount = 0
        let recorder = Recorder()
        let system = System()
        try system.update(root: Owner(recorder: recorder, generation: 0))
        try system.update(root: Owner(recorder: recorder, generation: 1))
        #expect(Model.initCount == 1)
        #expect(Set(recorder.models).count == 1)

        let owners = system.nodes.values.compactMap { $0.element as? Owner }
        let model = try #require(owners.first).model
        model.count = 5
        #expect(!system.dirtyIdentifiers.isEmpty)
        try system.update(root: Owner(recorder: recorder, generation: 1))
        #expect(recorder.counts.last == 5)
        #expect(Model.initCount == 1)
    }
}
