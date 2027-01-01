//
//  AttributeNameTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct AttributeNameTests {
    @Test
    func anOptionalAttributeOfAWeakOneIsEmptyOnceItIsGone() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let attribute = subgraph.apply { Attribute(value: 1) }.identifier
        let weak = AnyWeakAttribute(attribute)
        #expect(AnyOptionalAttribute(weak).attribute == attribute)
        subgraph.invalidate()
        #expect(AnyOptionalAttribute(weak).attribute == nil)
        withExtendedLifetime(graph) {}
    }

    @Test
    func theExternalBodyTypeDescribesItself() {
        #expect(_External.comparisonMode == .equatableAlways)
        #expect(_External.flags == [])
        #expect(String(describing: unsafeBitCast((), to: _External.self)) == "Set from outside")
    }

    @Test
    func comparisonPrioritiesAreDistinct() {
        let priorities: [ComparisonPriority] = [.low, .default, .high]
        #expect(Set(priorities.map(\.rawValue)).count == 3)
    }
}
