//
//  SubgraphReleaseTests.swift
//  OpenAttributeGraphShimsTests
//
//  Copyright (C) 2026 Lubos Dolezel

import OpenAttributeGraphShims
import Testing

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct SubgraphReleaseTests {
    /// Makes an attribute in a subgraph of its own that is invalidated and released before this returns.
    private func attributeOfReleasedSubgraph(in graph: Graph) -> AnyAttribute {
        let subgraph = Subgraph(graph: graph)
        let attribute = subgraph.apply { Attribute(value: 7) }
        #expect(attribute.identifier.subgraphOrNil === subgraph)
        subgraph.invalidate()
        return attribute.identifier
    }

    @Test
    func anAttributeThatOutlivesItsSubgraphHasNoSubgraph() {
        let graph = Graph()
        defer { withExtendedLifetime(graph) {} }
        let attribute = attributeOfReleasedSubgraph(in: graph)
        #expect(attribute.subgraphOrNil == nil)
        // Its value can still be read.
        #expect(Attribute<Int>(identifier: attribute).value == 7)
    }

    @Test
    func aTypedAttributeHasTheSameOptionalSubgraph() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let attribute = subgraph.apply { Attribute(value: 7) }
        #expect(attribute.subgraphOrNil === subgraph)
        let released = attributeOfReleasedSubgraph(in: graph)
        #expect(Attribute<Int>(identifier: released).subgraphOrNil == nil)
    }

    @Test
    func aLaterSubgraphDoesNotClaimTheAttribute() {
        let graph = Graph()
        let attribute = attributeOfReleasedSubgraph(in: graph)
        // New subgraphs may be allocated where the released one was.
        let later = (0 ..< 8).map { _ in Subgraph(graph: graph) }
        #expect(attribute.subgraphOrNil == nil)
        #expect(later.allSatisfy { $0.isValid })
    }

    @Test
    func anAttributeOfAnAttributeOfAReleasedSubgraphHasNoSubgraph() {
        let graph = Graph()
        let base = attributeOfReleasedSubgraph(in: graph)
        let root = Subgraph(graph: graph)
        defer { withExtendedLifetime(root) {} }
        let child = root.apply { base.create(offset: 0) }
        #expect(child.subgraphOrNil == nil)
    }
}
