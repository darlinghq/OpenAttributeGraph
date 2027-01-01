//
//  GraphUpdateTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private typealias CounterQueryType = Graph.CounterQueryType

private final class Log {
    var runs = 0
    var counters: [UInt64] = []
    var changes: [[Bool]] = []
    var inner: Attribute<Int>?
}

private struct NoticingRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        let asked = Graph.anyInputsChanged(excluding: [])
        let (read, changed) = $source.changedValue()
        log.changes.append([asked, changed])
        value = read
    }
}

private struct BodyRule: Rule {
    let body: () -> Int

    var value: Int { body() }
}

private struct IncrementRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>

    var value: Int { source.value + 1 }
}

private struct UpdatingRule: Rule {
    typealias Value = Int

    let graph: Graph
    let other: Graph
    let log: Log

    var value: Int {
        log.counters = [
            graph.counter(for: .threadUpdating),
            graph.counter(for: .contextThreadUpdating),
            other.counter(for: .contextThreadUpdating),
            Graph.withoutUpdate { graph.counter(for: .threadUpdating) },
        ]
        return 0
    }
}

private struct BackgroundRule: Rule {
    typealias Value = Int

    static var flags: Flags { [] }

    let source: Attribute<Int>

    var value: Int { source.value + 1 }
}

private struct InvalidatingRule: StatefulRule {
    typealias Value = Int

    let graph: Graph
    let log: Log

    mutating func updateValue() {
        value = 1
        graph.invalidateAllValues()
        log.runs = hasValue ? 1 : 0
    }
}

private struct OuterRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log

    var value: Int {
        let value = source.value
        // Evaluates a rule that asks about this one.
        _ = log.inner?.value
        return value
    }
}

private struct Pair {
    var first: Int
    var second: Int
}

private struct PairRule: Rule {
    typealias Value = Pair

    let log: Log

    var value: Pair {
        log.runs += 1
        return Pair(first: 1, second: log.runs)
    }
}

// The only strong reference to a graph, which a test drops.
private final class Host {
    var graph: Graph? = Graph()
}

private final class Releaser {
    let host: Host

    init(host: Host) { self.host = host }

    deinit { host.graph = nil }
}

private struct ReleasingRule: Rule {
    typealias Value = Releaser

    let host: Host

    var value: Releaser { Releaser(host: host) }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct GraphUpdateTests {
    private func withGraph(_ body: (Graph) -> Void) {
        let graph = Graph()
        Subgraph(graph: graph).apply { body(graph) }
        withExtendedLifetime(graph) {}
    }

    @Test
    func invalidatingAnOffsetOrIndirectAttributeRunsItsSourceAgain() {
        withGraph { _ in
            let log = Log()
            let rule = Attribute(PairRule(log: log))
            let second = rule[offset: { .of(&$0.second) }]
            let indirect = IndirectAttribute(source: rule)
            #expect(second.value == 1)
            second.invalidateValue()
            #expect(second.value == 2)
            indirect.identifier.invalidateValue()
            #expect(second.value == 3)
        }
    }

    @Test
    func updatingAndPrefetchingRunAStaleRuleWithoutReadingIt() {
        withGraph { _ in
            let log = Log()
            let rule = Attribute(PairRule(log: log))
            rule.updateValue()
            #expect(log.runs == 1)
            #expect(rule.hasValue)
            rule.updateValue()
            #expect(log.runs == 1)
            rule.invalidateValue()
            IndirectAttribute(source: rule).identifier.prefetchValue()
            #expect(log.runs == 2)
        }
    }

    @Test
    func validatingTheRightTypeSucceeds() {
        withGraph { _ in
            let source = Attribute(value: 1)
            source.validate()
            IndirectAttribute(source: source).projectedValue.validate()
        }
    }

    @Test
    func readsInsideAnUpdateOfARuleAreItsInputs() {
        withGraph { graph in
            let source = Attribute(value: 1)
            let rule = Attribute(PairRule(log: Log()))
            _ = rule.value
            var current: AnyAttribute?
            var updating: UInt64 = 0
            AnyRuleContext(attribute: rule.identifier).update {
                _ = source.value
                current = AnyAttribute.current
                updating = graph.counter(for: .threadUpdating)
            }
            #expect(updating == 1)
            #expect(current == rule.identifier)
            #expect(AnyAttribute.current == nil)
            source.value = 2
            #expect(rule.valueState.contains(.dirty))
        }
    }

    @Test
    func countsNodesSubgraphsUpdatesAndChanges() {
        withGraph { graph in
            let source = Attribute(value: 1)
            let inner = Attribute(IncrementRule(source: source))
            let outer = Attribute(IncrementRule(source: inner))
            #expect(graph.counter(for: .nodes) == 3)
            let child = Subgraph(graph: graph)
            child.apply { _ = Attribute(value: 0) }
            #expect(graph.counter(for: .subgraphs) == 2)
            child.invalidate()
            #expect(graph.counter(for: .subgraphs) == 1)
            #expect(graph.counter(for: .createdSubgraphs) == 2)
            #expect(graph.counter(for: .nodes) == 3)
            #expect(graph.counter(for: .createdNodes) == 4)

            let before = [CounterQueryType.transactions, .updates, .changes].map { graph.counter(for: $0) }
            _ = outer.value
            let after = [CounterQueryType.transactions, .updates, .changes].map { graph.counter(for: $0) }
            #expect(zip(after, before).map { $0 - $1 } == [1, 2, 2])
            source.value = 2
            #expect(graph.counter(for: .changes) == after[2] + 1)
            #expect(graph.counter(for: .graphID) != 0)
            #expect(graph.counter(for: .contextID) != Graph(shared: graph).counter(for: .contextID))
        }
    }

    @Test
    func tellsWhetherTheThreadIsUpdating() {
        withGraph { graph in
            let other = Graph(shared: graph)
            let log = Log()
            let rule = Attribute(UpdatingRule(graph: graph, other: other, log: log))
            #expect(graph.counter(for: .threadUpdating) == 0)
            _ = rule.value
            #expect(log.counters == [1, 1, 0, 1])
            #expect(graph.counter(for: .threadUpdating) == 0)
        }
    }

    @Test
    func countsTheUpdatesPassedToTheMainThreadHandler() {
        withGraph { graph in
            let source = Attribute(value: 1)
            let rule = Attribute(IncrementRule(source: source))
            _ = rule.value
            let background = Attribute(BackgroundRule(source: source))
            graph.withMainThreadHandler({ $0() }) { _ = background.value }
            #expect(graph.mainUpdates == 0)
            source.value = 2
            graph.withMainThreadHandler({ $0() }) { _ = rule.value }
            #expect(graph.mainUpdates == 1)
        }
    }

    @Test
    func keepsInvalidatedAttributesUntilTheDeferringEnds() {
        withGraph { graph in
            let child = Subgraph(graph: graph)
            let attribute = child.apply { Attribute(value: 1) }
            graph.withoutSubgraphInvalidation {
                graph.withoutSubgraphInvalidation { child.invalidate() }
                #expect(attribute.identifier.hasValue)
            }
            #expect(!attribute.identifier.hasValue)
        }
    }

    @Test
    func invalidatingAllValuesLeavesTheRunningRuleItsValue() {
        withGraph { graph in
            let log = Log()
            Attribute(InvalidatingRule(graph: graph, log: log)).updateValue()
            #expect(log.runs == 1)
        }
    }

    @Test
    func aSubgraphUpdateIsOneTransaction() {
        withGraph { graph in
            let subgraph = Subgraph(graph: graph)
            let flags = AnyAttribute.Flags(rawValue: 1)
            subgraph.apply {
                let source = Attribute(value: 1)
                for _ in 0 ..< 2 {
                    Attribute(IncrementRule(source: source)).flags = flags
                }
            }
            let before = graph.counter(for: .transactions)
            subgraph.update(flags: flags)
            #expect(graph.counter(for: .transactions) == before + 1)
        }
    }

    @Test(arguments: [false, true])
    func aCallbackForARuleThatIsNotRunningLeavesTheChangeForIt(asks: Bool) {
        withGraph { _ in
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(NoticingRule(source: source, log: log))
            #expect(rule.value == 1)
            source.value = 2
            AnyRuleContext(attribute: rule.identifier).update {
                if asks {
                    #expect(Graph.anyInputsChanged(excluding: []))
                } else {
                    #expect(source.changedValue().changed)
                }
            }
            #expect(rule.value == 2)
            #expect(log.changes == [[false, true], [true, true]])
        }
    }

    @Test
    func invalidatingAllValuesMarksTheReadersInOtherGraphs() {
        let other = Graph()
        let reading = Subgraph(graph: other)
        withGraph { graph in
            let rule = Attribute(PairRule(log: Log()))
            let source = Attribute(value: 7)
            let reader = reading.apply { Attribute(BodyRule { rule.value.second }) }
            let outside = reading.apply { Attribute(BodyRule { source.value }) }
            #expect(reader.value == 1)
            #expect(outside.value == 7)
            graph.invalidateAllValues()
            #expect(reader.valueState.contains(.dirty))
            #expect(!outside.valueState.contains(.dirty))
            #expect(reader.value == 2)
        }
        withExtendedLifetime((other, reading)) {}
    }

    @Test
    func keepsWhatACallbackInvalidatesUntilItReturns() {
        withGraph { graph in
            let child = Subgraph(graph: graph)
            let attribute = child.apply { Attribute(value: 1) }
            let weakly = WeakAttribute(attribute)
            AnyRuleContext(attribute: attribute.identifier).update {
                child.invalidate()
                #expect(attribute.identifier.hasValue)
            }
            #expect(!attribute.identifier.hasValue)
            #expect(weakly.value == nil)
        }
    }

    @Test
    func aCallbackUnderWithoutUpdateRecordsWhatItReads() {
        withGraph { _ in
            let source = Attribute(value: 1)
            let rule = Attribute(PairRule(log: Log()))
            _ = rule.value
            Graph.withoutUpdate {
                AnyRuleContext(attribute: rule.identifier).update { _ = source.value }
            }
            source.value = 2
            #expect(rule.valueState.contains(.dirty))
        }
    }

    // Nothing was found to call the host on macOS. A callback outside any rule changes nothing about when it is told.
    @Test
    func invalidatingInACallbackOutsideAnyRuleTellsTheHost() {
        withGraph { graph in
            let log = Log()
            let rule = Attribute(PairRule(log: Log()))
            let other = Attribute(PairRule(log: Log()))
            _ = (rule.value, other.value)
            graph.onInvalidation { _ in log.runs += 1 }
            AnyRuleContext(attribute: rule.identifier).update { other.invalidateValue() }
            #expect(log.runs == 1)
        }
    }

    @Test
    func aCallbackForARuleFurtherOutSeesThatItWasModified() {
        withGraph { _ in
            let log = Log()
            let source = Attribute(value: 1)
            let outer = Attribute(OuterRule(source: source, log: log))
            var modified: [Bool] = []
            _ = outer.value
            // Only now: an input that the outer rule already had would run before it.
            log.inner = Attribute(BodyRule {
                AnyRuleContext(attribute: outer.identifier).update {
                    modified.append(AnyAttribute.currentWasModified)
                }
                return 0
            })
            outer.identifier.mutateBody(as: OuterRule.self, invalidating: true) { _ in }
            _ = outer.value
            #expect(modified == [true])
        }
    }

    @Test
    func anEndWithoutABeginHoldsNothing() {
        withGraph { graph in
            let child = Subgraph(graph: graph)
            let attribute = child.apply { Attribute(value: 1) }
            graph.endDeferringSubgraphInvalidation(wasDeferring: false)
            child.invalidate()
            #expect(!attribute.identifier.hasValue)
        }
    }

    @Test
    func aGraphMayBeInvalidatedWhileDeferring() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let attribute = subgraph.apply { Attribute(value: 1) }
        graph.withoutSubgraphInvalidation {
            // The last context of the graph takes what waits with it.
            graph.invalidate()
            #expect(!attribute.identifier.hasValue)
        }
        #expect(!attribute.identifier.hasValue)
        withExtendedLifetime(subgraph) {}
    }

    // What would be told of these is gone with the graph. The address sanitizer sees a use of it.
    @Test
    func aReleasedGraphIsToldNothing() {
        let host = Host()
        let subgraph = Subgraph(graph: host.graph!)
        subgraph.apply {
            let source = Attribute(value: 1)
            let offset = Attribute(value: (1, 2))[offset: { .of(&$0.1) }]
            let indirect = IndirectAttribute(source: source)
            let second = Attribute(value: 2)
            host.graph = nil
            offset.invalidateValue()
            indirect.identifier.invalidateValue()
            indirect.source = second
            #expect(indirect.value == 2)
        }
        withExtendedLifetime(subgraph) {}
    }

    @Test
    func aDeinitializerMayReleaseTheGraphOfAnInvalidatedValue() {
        let host = Host()
        let subgraph = Subgraph(graph: host.graph!)
        subgraph.apply {
            let rule = Attribute(ReleasingRule(host: host))
            _ = rule.value
            rule.identifier.invalidateValue()
            #expect(host.graph == nil)
        }
        withExtendedLifetime(subgraph) {}
    }

    // Elsewhere key 0 is not one a test can use.
    // The address sanitizer's runtime owns key 0, which this writes.
    #if os(Linux)
    @Test(.enabled(if: dlsym(dlopen(nil, RTLD_NOW), "__asan_init") == nil, "Writes pthread key 0"))
    func theCurrentUpdateBeforeTheFirstGraphIsNotReadFromAnotherKey() async {
        await #expect(processExitsWith: .success) {
            // Takes key 0, if it is still free, and puts a value there.
            var key = pthread_key_t()
            pthread_key_create(&key, nil)
            pthread_setspecific(0, UnsafeRawPointer(bitPattern: 16))
            precondition(Graph.clearUpdate() == nil)
        }
    }
    #endif

    #if os(Linux) || os(macOS)
    @Test
    func validatingAnotherTypeAborts() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            withExtendedLifetime(graph) {
                Subgraph(graph: graph).apply {
                    let source = Attribute(value: 1)
                    Attribute<String>(identifier: source.identifier).validate()
                }
            }
        }
    }
    #endif
}
