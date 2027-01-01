//
//  SubgraphObserverTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs: [String] = []
}

private final class Token {}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct SubgraphObserverTests {
    @Test
    func observersRunOnceAfterTheSubgraphAndThoseBelowAreInvalid() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        parent.addChild(child)
        let log = Log()
        _ = parent.addObserver { log.runs.append("parent \(parent.isValid)") }
        _ = child.addObserver { log.runs.append("child \(child.isValid)") }
        parent.invalidate()
        parent.invalidate()
        #expect(log.runs.sorted() == ["child false", "parent false"])
        withExtendedLifetime(graph) {}
    }

    @Test
    func anObserverMayRemoveAndAddObservers() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        var second = 0
        let first = subgraph.addObserver {
            log.runs.append("first")
            subgraph.removeObserver(second)
            _ = subgraph.addObserver { log.runs.append("added") }
        }
        second = subgraph.addObserver { log.runs.append("second") }
        #expect(first != second)
        subgraph.invalidate()
        #expect(log.runs == ["first"])
        withExtendedLifetime(graph) {}
    }

    @Test
    func removingOrRunningAnObserverReleasesItsContext() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        weak var removed: Token?
        weak var run: Token?
        weak var late: Token?
        do {
            let token = Token()
            removed = token
            let observerID = subgraph.addObserver { withExtendedLifetime(token) {} }
            subgraph.removeObserver(observerID)
        }
        #expect(removed == nil)
        do {
            let token = Token()
            run = token
            _ = subgraph.addObserver { withExtendedLifetime(token) {} }
        }
        #expect(run != nil)
        subgraph.invalidate()
        #expect(run == nil)
        do {
            let token = Token()
            late = token
            _ = subgraph.addObserver { withExtendedLifetime(token) {} }
        }
        #expect(late == nil)
        withExtendedLifetime(graph) {}
    }

    @Test
    func invalidatingTheGraphInvalidatesItsSubgraphs() {
        let graph = Graph()
        let other = Graph(shared: graph)
        let subgraph = Subgraph(graph: graph)
        let kept = Subgraph(graph: other)
        let log = Log()
        _ = subgraph.addObserver { log.runs.append("subgraph") }
        _ = kept.addObserver { log.runs.append("kept") }
        graph.invalidate()
        #expect(log.runs == ["subgraph"])
        #expect(!subgraph.isValid)
        #expect(kept.isValid)
        withExtendedLifetime(other) {}
    }

    @Test
    func aDeferredInvalidationRunsTheObserversAtOnce() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        _ = subgraph.addObserver { log.runs.append("run") }
        graph.withoutSubgraphInvalidation {
            subgraph.invalidate()
            #expect(log.runs == ["run"])
        }
        #expect(log.runs == ["run"])
        withExtendedLifetime(graph) {}
    }
}
