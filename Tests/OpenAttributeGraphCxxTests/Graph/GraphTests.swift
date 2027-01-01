//
//  GraphTests.swift
//  OpenAttributeGraphCxxTests

import OpenAttributeGraphCxx_Private.Graph
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

struct GraphTests {
    /// Leaves freed blocks filled with ones, which the next graphs then reuse. Swift cannot import the C++ class of a
    /// graph, which is not copyable, so every small size is covered.
    private func dirtyHeap() {
        for size in stride(from: 16, through: 512, by: 16) {
            let blocks = (0 ..< 64).map { _ in malloc(size)! }
            for block in blocks {
                memset(block, 0xFF, size)
            }
            for block in blocks {
                free(block)
            }
        }
    }

    @Test
    func countersOfANewGraphAreZero() {
        let queries: [Graph.CounterQueryType] = [
            .nodes, .transactions, .updates, .changes,
            .contextNeedsUpdate, .needsUpdate, .mainThreadUpdates,
        ]
        for _ in 0 ..< 16 {
            dirtyHeap()
            let graph = Graph()
            #expect(queries.map { graph.counter(for: $0) } == queries.map { _ in 0 })
            #expect(graph.counter(for: .contextID) != 0)
            #expect(graph.counter(for: .graphID) != 0)
        }
    }
}
