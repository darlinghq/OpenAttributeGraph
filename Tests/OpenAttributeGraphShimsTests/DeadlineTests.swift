//
//  DeadlineTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private struct BodyRule: Rule {
    let body: () -> Bool

    var value: Bool { body() }
}

/// What a rule of `graph` is told about the deadline.
private func passedInRule(of graph: Graph) -> Bool {
    let subgraph = Subgraph(graph: graph)
    let value = subgraph.apply { Attribute(BodyRule { __OAGGraphHasDeadlinePassed() }).value }
    withExtendedLifetime(subgraph) {}
    return value
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct DeadlineTests {
    @Test
    func withDeadlineReplacesAndRestores() {
        let graph = Graph()
        #expect(__OAGGraphGetDeadline(graph) == .max)
        let result = graph.withDeadline(1000) {
            #expect(__OAGGraphGetDeadline(graph) == 1000)
            // A later one replaces it too.
            graph.withDeadline(2000) { #expect(__OAGGraphGetDeadline(graph) == 2000) }
            #expect(__OAGGraphGetDeadline(graph) == 1000)
            __OAGGraphSetDeadline(graph, 3000)
            #expect(__OAGGraphGetDeadline(graph) == 3000)
            return 7
        }
        #expect(result == 7)
        #expect(__OAGGraphGetDeadline(graph) == .max)
        graph.withDeadline(1) { graph.invalidate() }
        #expect(__OAGGraphGetDeadline(graph) == .max)
    }

    @Test
    func aDeadlinePassesOnlyInsideAnUpdate() {
        let graph = Graph()
        #expect(!passedInRule(of: graph))
        for (deadline, passed) in [(UInt64(0), true), (1, true), (1 << 62, false), (.max, false)] {
            __OAGGraphSetDeadline(graph, deadline)
            #expect(!__OAGGraphHasDeadlinePassed())
            #expect(passedInRule(of: graph) == passed)
        }
    }

    @Test
    func sharedHandlesKeepTheirOwnDeadlinesAndRulesSeeTheEarliest() {
        let graph = Graph()
        let shared = Graph(shared: graph)
        let other = Graph()
        __OAGGraphSetDeadline(shared, 1)
        #expect(__OAGGraphGetDeadline(graph) == .max)
        #expect(passedInRule(of: graph))
        #expect(!passedInRule(of: other))
        __OAGGraphSetDeadline(graph, 1 << 62)
        #expect(passedInRule(of: graph))
        // The other way round: neither the first nor the last handle decides.
        __OAGGraphSetDeadline(shared, 1 << 62)
        #expect(!passedInRule(of: graph))
        __OAGGraphSetDeadline(graph, 1)
        #expect(passedInRule(of: graph))
        withExtendedLifetime(shared) {}
    }
}
