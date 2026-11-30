@testable import MetalSprockets
import Testing

@Suite
@MainActor
struct ForEachRangeTests {
    struct Leaf: Element, BodylessElement {
        typealias Body = Never
        var value: Int
    }

    struct Root: Element {
        var count: Int
        var body: some Element {
            ForEach(0..<count) { index in
                Leaf(value: index)
            }
        }
    }

    @Test
    func `a constant range creates one child per index, identified by the index`() throws {
        let system = System()
        try system.update(root: Root(count: 3))
        let leaves = system.orderedIdentifiers.compactMap { system.nodes[$0]?.element as? Leaf }
        #expect(leaves.map(\.value) == [0, 1, 2])
        let ids = system.orderedIdentifiers.filter { system.nodes[$0]?.element is Leaf }.compactMap(\.atoms.last?.explicitID)
        #expect(ids == [0, 1, 2].map(AnyElementID.init))
    }
}
