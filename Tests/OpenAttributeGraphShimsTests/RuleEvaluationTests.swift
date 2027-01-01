//
//  RuleEvaluationTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class Log {
    var previousValues: [Int?] = []
    var attributes: [AnyAttribute] = []
    var threads: [pthread_t] = []
    var evaluations = 0
    var wasModified: [Bool] = []
    var wasModifiedAfterRun: [Bool] = []
}

private struct IncrementRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        log.previousValues.append(hasValue ? value : nil)
        value = source + 1
    }
}

private struct WasModifiedRule: StatefulRule {
    typealias Value = Int

    static var flags: Flags { .mainThread }

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        log.wasModified.append(AnyAttribute.currentWasModified)
        value = source
    }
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

private struct CountingRule: StatefulRule {
    typealias Value = Int

    let log: Log

    mutating func updateValue() {
        log.evaluations += 1
        value = log.evaluations
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct RuleEvaluationTests {
    @Test
    func changedInputKeepsPreviousRuleValue() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(IncrementRule(source: source, log: log))
            #expect(rule.value == 2)

            source.value = 10
            #expect(rule.value == 11)

            // A stateful rule can compare with, or keep, what it produced before its inputs changed.
            #expect(log.previousValues == [nil, 2])
        }
    }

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

    @Test
    func invalidatedExplicitInputMakesRuleStale() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let signal = Attribute(value: ())
            let rule = Attribute(CountingRule(log: log))
            rule.addInput(signal, token: 0)
            #expect(rule.value == 1)
            #expect(rule.value == 1)

            // The rule never reads the signal, but it declared the signal as an input.
            signal.invalidateValue()
            #expect(rule.value == 2)
            #expect(log.evaluations == 2)
        }
    }

    @Test
    func currentWasModifiedIsSetOnlyAfterTheBodyWasMutated() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(WasModifiedRule(source: source, log: log))
            #expect(rule.value == 1)
            #expect(rule.value == 1)
            source.value = 2
            #expect(rule.value == 2)
            rule.identifier.mutateBody(as: WasModifiedRule.self, invalidating: true) { _ in }
            #expect(rule.value == 2)
            source.value = 3
            #expect(rule.value == 3)

            #expect(log.wasModified == [false, false, true, false])
        }
    }

    @Test
    func theThreadOfTheHandlerSeesWhetherTheRuleWasModified() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(WasModifiedRule(source: source, log: log))
            graph.withMainThreadHandler({ run in
                runOnAnotherThread {
                    run()
                    log.wasModifiedAfterRun.append(AnyAttribute.currentWasModified)
                }
            }) {
                #expect(rule.value == 1)
                rule.identifier.mutateBody(as: WasModifiedRule.self, invalidating: true) { _ in }
                #expect(rule.value == 1)
                source.value = 2
                #expect(rule.value == 2)
            }

            #expect(log.wasModified == [false, true, false])
            #expect(!log.wasModifiedAfterRun.isEmpty && !log.wasModifiedAfterRun.contains(true))
        }
    }

    @Test
    func theUpdateFunctionIsMadeOnce() {
        let graph = Graph()
        withExtendedLifetime(graph) {
            Subgraph(graph: graph).apply {
                var made = 0
                let attribute = withUnsafePointer(to: BareBody()) { body in
                    Attribute<Int>(body: body, value: nil, flags: []) {
                        made += 1
                        return { _, _ in withUnsafePointer(to: 3) { Graph.setOutputValue($0) } }
                    }
                }
                #expect(attribute.value == 3)
                attribute.invalidateValue()
                #expect(attribute.value == 3)
                #expect(made == 1)
            }
        }
    }
}

private struct BareBody: _AttributeBody {}
