//
//  ExplicitInputTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var evaluations = 0
    var changed: [Bool] = []
}

private struct CountingRule: StatefulRule {
    typealias Value = Int

    let log: Log

    mutating func updateValue() {
        log.evaluations += 1
        value = log.evaluations
    }
}

private struct ReadingRule: StatefulRule {
    typealias Value = Int

    let log: Log
    let source: Attribute<Int>

    mutating func updateValue() {
        _ = source.value
        log.evaluations += 1
        value = log.evaluations
    }
}

private struct AskingRule: StatefulRule {
    typealias Value = Int

    let log: Log
    let trigger: Attribute<Int>

    mutating func updateValue() {
        log.changed.append(Graph.anyInputsChanged(excluding: [trigger.identifier]))
        _ = trigger.value
        log.evaluations += 1
        value = log.evaluations
    }
}

private struct Pair {
    var first: Int
    var second: Int
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ExplicitInputTests {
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
    func anInputAddedAfterItChangedStillMakesTheRuleStale() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let signal = Attribute(value: 1)
            // Stays stale: it is not read again after the signal changes.
            let other = Attribute(ReadingRule(log: Log(), source: signal))
            _ = other.value
            signal.value = 2
            let rule = Attribute(CountingRule(log: Log()))
            #expect(rule.value == 1)
            rule.addInput(signal, token: 0)
            #expect(rule.value == 1)

            signal.value = 3
            #expect(rule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func addedOffsetAndIndirectInputsMakeTheRuleStale() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let pair = Attribute(value: Pair(first: 1, second: 2))
            let source = Attribute(value: 1)
            let offsetRule = Attribute(CountingRule(log: Log()))
            offsetRule.addInput(pair[offset: { .of(&$0.second) }], token: 0)
            let indirectRule = Attribute(CountingRule(log: Log()))
            indirectRule.addInput(IndirectAttribute(source: source).identifier, token: 0)
            #expect(offsetRule.value == 1)
            #expect(indirectRule.value == 1)

            pair.value = Pair(first: 1, second: 3)
            source.value = 2
            #expect(offsetRule.value == 2)
            #expect(indirectRule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anAddedIndirectInputBringsItsDependency() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let dependency = Attribute(value: 1)
            let indirect = IndirectAttribute(source: Attribute(value: 1))
            indirect.identifier.indirectDependency = dependency.identifier
            let rule = Attribute(CountingRule(log: Log()))
            rule.addInput(indirect.identifier, token: 0)
            #expect(rule.value == 1)

            dependency.value = 2
            #expect(rule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anAddedInputTakesTheDependencyOfItsNewSource() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let dependency = Attribute(value: 1)
            let source = IndirectAttribute(source: Attribute(value: 1))
            source.identifier.indirectDependency = dependency.identifier
            let indirect = IndirectAttribute(source: Attribute(value: 1))
            let rule = Attribute(CountingRule(log: Log()))
            rule.addInput(indirect.identifier, token: 0)
            #expect(rule.value == 1)

            indirect.identifier.source = source.identifier
            #expect(rule.value == 2)
            dependency.value = 2
            #expect(rule.value == 3)
        }
        withExtendedLifetime(graph) {}
    }

    // The first source has a dependency, the second has none.
    @Test
    func aNewSourceEndsTheDependenciesOfTheOldOne() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let dependency = Attribute(value: 1)
            let source = IndirectAttribute(source: Attribute(value: 1))
            source.identifier.indirectDependency = dependency.identifier
            let other = Attribute(value: 1)
            let indirect = IndirectAttribute(source: source.projectedValue)
            let log = Log()
            let rule = Attribute(CountingRule(log: log))
            rule.addInput(indirect.identifier, token: 0)
            #expect(rule.value == 1)

            for value in 2 ... 4 {
                indirect.identifier.source = other.identifier
                _ = rule.value
                let runs = log.evaluations
                dependency.value = value
                _ = rule.value
                #expect(log.evaluations == runs)
                indirect.identifier.source = source.identifier
                _ = rule.value
            }
            let runs = log.evaluations
            dependency.value = 5
            _ = rule.value
            #expect(log.evaluations == runs + 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aDependencyOfTheOldSourceStaysIfItIsStillReached() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let shared = Attribute(value: 1)
            let source = IndirectAttribute(source: Attribute(value: 1))
            source.identifier.indirectDependency = shared.identifier
            let indirect = IndirectAttribute(source: source.projectedValue)
            indirect.identifier.indirectDependency = shared.identifier
            let log = Log()
            let rule = Attribute(CountingRule(log: log))
            rule.addInput(indirect.identifier, token: 0)
            #expect(rule.value == 1)
            indirect.identifier.source = Attribute(value: 1).identifier
            #expect(rule.value == 2)
            shared.value = 2
            #expect(rule.value == 3)
        }
        withExtendedLifetime(graph) {}
    }

    // The indirect input leads to the rule by its dependency, then by its source.
    @Test
    func aRuleIsNoInputOfItself() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            for bySource in [false, true] {
                let trigger = Attribute(value: 0)
                let indirect = IndirectAttribute(source: Attribute(value: 1))
                let log = Log()
                let rule = Attribute(AskingRule(log: log, trigger: trigger))
                if !bySource { indirect.identifier.indirectDependency = rule.identifier }
                rule.addInput(indirect.identifier, token: 0)
                #expect(rule.value == 1)
                if bySource { indirect.identifier.source = rule.identifier }

                for value in 1 ... 2 {
                    trigger.value = value
                    #expect(rule.value == value + 1)
                }
                #expect(log.changed.dropFirst() == [false, false])
            }
        }
        withExtendedLifetime(graph) {}
    }

    // While the source is the rule itself, its own record is the only one of the input.
    @Test(arguments: [false, true])
    func anInputThatLedBackToTheRuleFollowsTheNextSource(reads: Bool) {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let indirect = IndirectAttribute(source: Attribute(value: 1))
            let next = Attribute(value: 1)
            let log = Log()
            let rule = reads
                ? Attribute(ReadingRule(log: log, source: indirect.projectedValue))
                : Attribute(CountingRule(log: log))
            if !reads { rule.addInput(indirect.identifier, token: 0) }
            #expect(rule.value == 1)
            indirect.identifier.source = rule.identifier
            #expect(rule.value == 2)
            indirect.identifier.source = next.identifier
            #expect(rule.value == 3)

            next.value = 2
            #expect(rule.value == 4)
        }
        withExtendedLifetime(graph) {}
    }
}
