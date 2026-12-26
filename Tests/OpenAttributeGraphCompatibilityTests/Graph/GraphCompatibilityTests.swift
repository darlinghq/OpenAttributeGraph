//
//  GraphCompatibilityTests.swift
//  OpenAttributeGraphCompatibilityTests

import Foundation
import Testing

private final class Log {
    var events: [String] = []
}

private struct BodyRule: Rule {
    let body: () -> Int

    var value: Int { body() }
}

private struct DestroyedRule: Rule, ObservedAttribute {
    let log: Log

    var value: Int { 0 }

    mutating func destroy() { log.events.append("destroy") }
}

private struct KeepingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.events.append(hasValue ? "again" : "first")
        value = source.value
    }
}

private func observed(in subgraph: Subgraph, _ log: Log) {
    subgraph.apply { _ = Attribute(DestroyedRule(log: log)).value }
}

private func flags(_ graph: Graph, _ shared: Graph) -> [UInt64] {
    [graph, shared].flatMap { [$0.counter(for: .needsUpdate), $0.counter(for: .contextNeedsUpdate)] }
}

@MainActor
struct GraphCompatibilityTests {
    @Test
    func graphCreate() throws {
        _ = Graph()
    }

    @Test
    func graphCreateShared() throws {
        let graph = Graph()
        _ = Graph(shared: graph)
        _ = Graph(shared: nil)
    }

    #if canImport(Darwin)
    @Test(.disabled(if: !compatibilityTestEnabled, "Not implemented on OAG"))
    func graphArchiveJSON() throws {
        struct Graphs: Codable {
            var version: Int
            var graphs: [Graph]
            struct Graph: Codable {}
        }
        let name = "empty_graph.json"
        name.withCString { Graph.archiveJSON(name: $0) }
        let url = if #available(macOS 13.0, iOS 16.0, tvOS 16.0, watchOS 9.0, *) {
            URL(filePath: NSTemporaryDirectory().appending(name))
        } else {
            URL(fileURLWithPath: NSTemporaryDirectory().appending(name))
        }
        let data = try Data(contentsOf: url)
        let graphs = try JSONDecoder().decode(Graphs.self, from: data)
        #expect(graphs.version == 2)
    }

    @Test(.disabled(if: !compatibilityTestEnabled, "Not implemented on OAG"))
    func graphDescriptionDict() throws {
        let description = try #require(Graph.description(
            nil,
            options: [
                DescriptionOption.format: Graph.descriptionFormatDictionary
            ] as NSDictionary
        ))
        let dic = description as! [String: AnyHashable]
        #expect(dic["version"] as? UInt32 == 2)
        #expect((dic["graphs"] as? NSArray)?.count == 0)
    }

    @Test(.disabled(if: !compatibilityTestEnabled, "Not implemented on OAG"))
    func graphDescriptionDot() throws {
        let options = NSMutableDictionary()
        options[DescriptionOption.format] = Graph.descriptionFormatDot
        #expect(Graph.description(nil, options: options) == nil)
        let graph = Graph()
        let description = try #require(Graph.description(graph, options: options))
        let dotGraph = description as! String
        let expectedEmptyDotGraph = #"""
        digraph {
        }

        """#
        #expect(dotGraph == expectedEmptyDotGraph)
    }

    @Test
    func graphCallback() {
        let graph = Graph()
        graph.onUpdate {
            print("Update")
        }
        graph.onInvalidation { attr in
            print("Invalidate \(attr)")
        }
    }

    @Test
    func counter() {
        let graph = Graph()
        #expect(graph.mainUpdates == 0)
    }
    #endif

    @Test
    func beginDeferringSubgraphInvalidation() {
        let graph = Graph()

        let wasDeferring1 = graph.beginDeferringSubgraphInvalidation()
        #expect(wasDeferring1 == false)

        let wasDeferring2 = graph.beginDeferringSubgraphInvalidation()
        #expect(wasDeferring2 == true)

        graph.endDeferringSubgraphInvalidation(wasDeferring: wasDeferring2)
        graph.endDeferringSubgraphInvalidation(wasDeferring: wasDeferring1)
    }

    @Test
    func aRequestedUpdateIsServedByTheNextTransactionOfASharingContext() {
        let log = Log()
        let graph = Graph()
        let shared = Graph(shared: graph)
        graph.onUpdate { log.events.append("graph") }
        shared.onUpdate { log.events.append("shared") }
        let subgraph = Subgraph(graph: shared)
        let rule = subgraph.apply { Attribute(BodyRule { 0 }) }
        _ = rule.value

        graph.setNeedsUpdate()
        #expect(log.events == [])
        #expect(flags(graph, shared) == [1, 1, 1, 0])
        _ = rule.value
        #expect(log.events == ["graph"])
        #expect(flags(graph, shared) == [0, 0, 0, 0])
    }

    @Test(arguments: [false, true])
    func deferringIsAFlag(wasDeferring: Bool) {
        let log = Log()
        let graph = Graph()
        let first = Subgraph(graph: graph)
        let second = Subgraph(graph: graph)
        observed(in: first, log)
        observed(in: second, log)
        #expect(graph.beginDeferringSubgraphInvalidation() == false)
        #expect(graph.beginDeferringSubgraphInvalidation() == true)

        first.invalidate()
        #expect(log.events.count == 0)
        graph.endDeferringSubgraphInvalidation(wasDeferring: wasDeferring)
        #expect(log.events.count == (wasDeferring ? 0 : 1))
        second.invalidate()
        #expect(log.events.count == (wasDeferring ? 0 : 2))
        graph.endDeferringSubgraphInvalidation(wasDeferring: !wasDeferring)
        #expect(log.events.count == 2)
    }

    @Test(arguments: [false, true])
    func onlyTheDeferringGraphWaits(sharesGraph: Bool) {
        let log = Log()
        let deferring = Graph()
        let graph = sharesGraph ? Graph(shared: deferring) : Graph()
        let subgraph = Subgraph(graph: graph)
        observed(in: subgraph, log)
        let wasDeferring = deferring.beginDeferringSubgraphInvalidation()
        subgraph.invalidate()
        #expect(log.events.count == (sharesGraph ? 0 : 1))
        deferring.endDeferringSubgraphInvalidation(wasDeferring: wasDeferring)
        #expect(log.events.count == 1)
    }

    #if canImport(Darwin)
    @Test(arguments: [false, true])
    func aReleasedGraphDestroysWhatWaitedUnlessShared(sharesGraph: Bool) {
        let log = Log()
        let survivor = Graph()
        autoreleasepool {
            let graph = sharesGraph ? Graph(shared: survivor) : Graph()
            let subgraph = Subgraph(graph: graph)
            observed(in: subgraph, log)
            _ = graph.beginDeferringSubgraphInvalidation()
            subgraph.invalidate()
            #expect(log.events.count == 0)
        }
        #expect(log.events.count == (sharesGraph ? 0 : 1))
        withExtendedLifetime(survivor) {}
    }
    #endif

    @Test
    func invalidatingAllValuesKeepsValuesAndDirtiesRules() {
        let log = Log()
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let source = subgraph.apply { Attribute(value: 1) }
        let rule = subgraph.apply { Attribute(KeepingRule(source: source, log: log)) }
        source.value = 5
        #expect(rule.value == 5)

        graph.invalidateAllValues()
        #expect(source.identifier.hasValue)
        #expect(!source.identifier.valueState.contains(.dirty))
        #expect(rule.identifier.hasValue)
        #expect(rule.identifier.valueState.contains(.dirty))
        #expect(rule.value == 5)
        #expect(log.events == ["first", "again"])
    }

    @Test
    func countsTransactionsUpdatesAndChanges() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let flags = AnyAttribute.Flags(rawValue: 1)
        let source = subgraph.apply { Attribute(value: 1) }
        let rule = subgraph.apply { Attribute(BodyRule { source.value }) }
        rule.identifier.flags = flags
        func expect(_ counts: [UInt64], sourceLocation: SourceLocation = #_sourceLocation) {
            let queries: [Graph.CounterQueryType] = [.transactions, .updates, .changes]
            #expect(queries.map { graph.counter(for: $0) } == counts, sourceLocation: sourceLocation)
        }

        expect([0, 0, 1])
        _ = rule.value
        expect([1, 1, 2])
        _ = rule.value
        expect([2, 1, 2])
        AnyRuleContext(attribute: rule.identifier).update { _ = source.value }
        subgraph.update(flags: flags)
        expect([2, 1, 2])
        source.value = 2
        expect([2, 1, 3])
        subgraph.update(flags: flags)
        expect([3, 2, 4])
        source.value = 2
        expect([3, 2, 4])
    }

    @Test
    func aCallbackGivesARuleItsReadsButNotWhatItCreates() {
        let log = Log()
        let graph = Graph()
        let ruleSubgraph = Subgraph(graph: graph)
        let callerSubgraph = Subgraph(graph: graph)
        let source = callerSubgraph.apply { Attribute(value: 1) }
        let rule = ruleSubgraph.apply {
            Attribute(BodyRule {
                log.events.append("run")
                return 0
            })
        }
        _ = rule.value

        callerSubgraph.apply {
            AnyRuleContext(attribute: rule.identifier).update {
                #expect(Subgraph.current === callerSubgraph)
                _ = source.value
                _ = Attribute(DestroyedRule(log: log)).value
            }
        }
        source.value = 2
        #expect(rule.identifier.valueState.contains(.dirty))
        _ = rule.value
        #expect(log.events == ["run", "run"])
        ruleSubgraph.invalidate()
        #expect(log.events == ["run", "run"])
        callerSubgraph.invalidate()
        #expect(log.events == ["run", "run", "destroy"])
    }
}
