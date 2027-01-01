//
//  MainThreadHandlerTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class Log {
    var attributes: [AnyAttribute] = []
    var threads: [pthread_t] = []
}

private struct RecordingRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log

    var value: Int {
        log.attributes.append(AnyAttribute.current!)
        return source.value * 2
    }
}

private struct BackgroundRule: Rule {
    typealias Value = Int

    static var flags: Flags { [] }

    let source: Attribute<Int>
    let log: Log

    var value: Int {
        log.attributes.append(AnyAttribute.current!)
        return source.value * 2
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct MainThreadHandlerTests {
    @Test
    func mainThreadRuleRunsThroughHandler() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let source = Attribute(value: 21)
            let rule = Attribute(RecordingRule(source: source, log: log))
            var handled = 0
            graph.withMainThreadHandler({ run in
                handled += 1
                run()
            }) {
                #expect(rule.value == 42)
            }
            #expect(handled == 1)
            #expect(log.attributes == [rule.identifier])
        }
    }

    @Test
    func handlerKeepsUpdateContextOnAnotherThread() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let source = Attribute(value: 4)
            let rule = Attribute(RecordingRule(source: source, log: log))
            let caller = pthread_self()
            let observed = Log()
            graph.withMainThreadHandler({ run in
                runOnAnotherThread {
                    observed.threads.append(pthread_self())
                    run()
                }
            }) {
                #expect(rule.value == 8)
            }
            #expect(observed.threads.count == 1 && pthread_equal(observed.threads[0], caller) == 0)
            // The rule saw itself as the attribute being updated and registered its dependency on the input:
            // changing the input makes the next read evaluate it again.
            #expect(log.attributes == [rule.identifier])
            source.value = 5
            #expect(rule.value == 10)
            #expect(log.attributes == [rule.identifier, rule.identifier])
        }
    }

    @Test
    func handlerIsNotUsedForOtherRules() {
        let graph = Graph()
        let otherGraph = Graph()
        let subgraph = Subgraph(graph: graph)
        defer { withExtendedLifetime(subgraph) {} }
        let otherSubgraph = Subgraph(graph: otherGraph)
        var handled = 0
        subgraph.apply {
            let log = Log()
            let source = Attribute(value: 3)
            let background = Attribute(BackgroundRule(source: source, log: log))
            graph.withMainThreadHandler({ run in
                handled += 1
                run()
            }) {
                #expect(background.value == 6)
            }
        }
        otherSubgraph.apply {
            let log = Log()
            let source = Attribute(value: 3)
            let rule = Attribute(RecordingRule(source: source, log: log))
            graph.withMainThreadHandler({ run in
                handled += 1
                run()
            }) {
                #expect(rule.value == 6)
            }
        }
        #expect(handled == 0)
    }

    @Test
    func handlerEndsWithItsScope() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let source = Attribute(value: 1)
            let outer = Attribute(RecordingRule(source: source, log: log))
            let inner = Attribute(RecordingRule(source: source, log: log))
            let after = Attribute(RecordingRule(source: source, log: log))
            var outerHandled = 0
            var innerHandled = 0
            graph.withMainThreadHandler({ run in
                outerHandled += 1
                run()
            }) {
                graph.withMainThreadHandler({ run in
                    innerHandled += 1
                    run()
                }) {
                    #expect(inner.value == 2)
                }
                #expect(outer.value == 2)
            }
            #expect(after.value == 2)
            #expect(innerHandled == 1)
            #expect(outerHandled == 1)
        }
    }
}
