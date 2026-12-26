//
//  SubgraphTreeTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private let marked = AnyAttribute.Flags(rawValue: 1 << 2)

// The index, which the public headers of Apple's framework do not declare, and where this library differs from it or
// that was not measured.
@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct SubgraphTreeTests {
    @Test
    func keepsTheIndex() {
        let graph = Graph()
        let first = Subgraph(graph: graph)
        let second = Subgraph(graph: graph)
        #expect(first.index == 0)
        first.index = 7
        second.addChild(first)
        #expect(first.index == 7)
        #expect(second.index == 0)
        first.index = .max
        #expect(first.index == .max)
        withExtendedLifetime(graph) {}
    }

    @Test
    func intersectsOnlyWhatIsFlaggedNow() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        parent.addChild(child)
        let attribute = child.apply { Attribute(value: 1) }
        attribute.flags = marked
        #expect(parent.intersects(flags: marked))

        attribute.flags = []
        #expect(!parent.intersects(flags: marked))
        attribute.flags = marked
        parent.removeChild(child)
        #expect(!parent.intersects(flags: marked))
        #expect(child.intersects(flags: marked))
        withExtendedLifetime((graph, child)) {}
    }

    // Apple's framework ends the process in the first and the last case.
    @Test
    func ignoresARepeatedChildAndAnInvalidParent() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        parent.addChild(child, tag: 1)
        parent.addChild(child, tag: 2)
        #expect(parent.childCount == 1)
        #expect(child.parentCount == 1)

        parent.invalidate()
        parent.addChild(child)
        #expect(parent.childCount == 0)
        withExtendedLifetime((graph, parent, child)) {}
    }

    // Apple's framework ends the process.
    @Test
    func acceptsAChildOfAnotherGraph() {
        let graph = Graph()
        let other = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: other)
        parent.addChild(child)
        #expect(parent.childCount == 1)
        parent.invalidate()
        #expect(!child.isValid)
        withExtendedLifetime((graph, other, parent, child)) {}
    }

    @Test
    func visitsEachSubgraphOfACycleOnce() {
        let graph = Graph()
        let a = Subgraph(graph: graph)
        let b = Subgraph(graph: graph)
        a.addChild(b)
        b.addChild(a)
        b.addChild(b)
        let first = a.apply { Attribute(value: 1) }
        let second = b.apply { Attribute(value: 2) }
        first.flags = marked
        second.flags = marked

        var result: [AnyAttribute] = []
        a.forEach(marked) { result.append($0) }
        #expect(result == [first.identifier, second.identifier])
        a.invalidate()
        withExtendedLifetime((graph, a, b)) {}
    }

    @Test
    func releasingACycleInvalidatesIt() {
        let graph = Graph()
        var invalidated = 0
        do {
            let a = Subgraph(graph: graph)
            let b = Subgraph(graph: graph)
            a.addChild(b)
            b.addChild(a)
            a.addChild(a)
            _ = a.addObserver { invalidated += 1 }
            _ = b.addObserver { invalidated += 1 }
            // Neither may be released before both observers are there.
            withExtendedLifetime((a, b)) {}
        }
        #expect(invalidated == 2)
        withExtendedLifetime(graph) {}
    }
}
