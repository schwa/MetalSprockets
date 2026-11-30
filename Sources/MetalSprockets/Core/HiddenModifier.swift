internal struct HiddenModifier <Content>: Element, BodylessElement, BodylessContentElement where Content: Element {
    var content: Content
    var isHidden: Bool

    func skipsWorkload(_ node: Node) -> Bool {
        isHidden
    }

    nonisolated func requiresSetup(comparedTo old: Self) -> Bool {
        // Toggling the flag doesn't require re-running setup; we keep the
        // pipeline state and other setup-phase resources intact so toggling
        // is cheap.
        false
    }
}

public extension Element {
    /// Hides this element's subtree: it stays set up but encodes no work.
    ///
    /// When `isHidden` is `true`, neither this element nor any of its descendants
    /// have their workload phase run (no draws, dispatches, or blits). The setup
    /// phase still runs, so pipeline states and other setup resources stay
    /// available. A change to the flag is cheap and does not cause a rebuild.
    /// Like SwiftUI's `hidden()`, the element keeps its place in the tree.
    ///
    /// Useful for debug toggles, A/B comparisons, and effect bypass switches
    /// where you want to keep everything warm but temporarily suppress output.
    ///
    /// ```swift
    /// MyExpensiveEffect()
    ///     .hidden(!showEffect)
    /// ```
    ///
    /// If you want to remove an element from the tree entirely (triggering
    /// teardown of its resources), use a plain `if`/`ConditionalContent` instead.
    ///
    /// - Parameter isHidden: Whether the subtree's workload phase is skipped. Defaults to `true`.
    func hidden(_ isHidden: Bool = true) -> some Element {
        HiddenModifier(content: self, isHidden: isHidden)
    }
}
