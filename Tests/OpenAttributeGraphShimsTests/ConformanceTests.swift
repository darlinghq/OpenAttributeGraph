//
//  ConformanceTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ConformanceTests {
    @Test
    func graphsSubgraphsAndAttributesCompareByIdentity() {
        let graph = Graph()
        let shared = Graph(shared: graph)
        #expect(graph == graph)
        #expect(graph != shared)
        #expect(Set([graph, shared, graph]).count == 2)

        let subgraph = Subgraph(graph: graph)
        let other = Subgraph(graph: graph)
        #expect(subgraph == subgraph)
        #expect(subgraph != other)
        #expect(Set([subgraph, other, subgraph]).count == 2)

        let (first, second) = subgraph.apply { (Attribute(value: 1).identifier, Attribute(value: 1).identifier) }
        #expect(first == AnyAttribute(rawValue: first.rawValue))
        #expect(first != second)
        #expect(Set([first, second, first]).count == 2)
        withExtendedLifetime((graph, shared, subgraph, other)) {}
    }
}
