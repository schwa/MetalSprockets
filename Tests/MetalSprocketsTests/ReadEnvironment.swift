@testable import MetalSprockets

/// Test helper: builds content from one environment value read with `@MSEnvironment`.
struct ReadEnvironment<Value, Content: Element>: Element {
    @MSEnvironment var value: Value
    let content: (Value) throws -> Content

    init(_ keyPath: KeyPath<MSEnvironmentValues, Value>, @ElementBuilder content: @escaping (Value) throws -> Content) {
        _value = MSEnvironment(keyPath)
        self.content = content
    }

    var body: some Element {
        get throws {
            try content(value)
        }
    }
}
