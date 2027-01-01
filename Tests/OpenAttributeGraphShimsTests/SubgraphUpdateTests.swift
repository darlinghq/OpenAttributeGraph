//
//  SubgraphUpdateTests.swift
//  OpenAttributeGraphShimsTests
//
//  Copyright (C) 2026 Lubos Dolezel

import OpenAttributeGraphShims
import Testing

private let transactional = AnyAttribute.Flags(rawValue: 1 << 0)
private let removable = AnyAttribute.Flags(rawValue: 1 << 1)

private final class Log {
    var evaluations = 0
}

// A rule that nothing reads and that has an empty value, like an effect that runs a closure when it is evaluated.
private struct EffectRule: StatefulRule {
    typealias Value = Void

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        _ = source
        log.evaluations += 1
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
struct SubgraphUpdateTests {
    @Test
    func updateEvaluatesAFlaggedRuleThatNothingReads() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = subgraph.apply { Attribute(value: 1) }
        let effect = subgraph.apply { Attribute(EffectRule(source: source, log: log)) }
        effect.flags = transactional
        #expect(effect.flags == transactional)
        #expect(subgraph.isDirty(flags: transactional))
        #expect(log.evaluations == 0)

        subgraph.update(flags: transactional)
        #expect(log.evaluations == 1)
        #expect(!subgraph.isDirty(flags: transactional))

        // Up to date: nothing runs until an input changes.
        subgraph.update(flags: transactional)
        #expect(log.evaluations == 1)
        source.value = 2
        #expect(subgraph.isDirty(flags: transactional))
        subgraph.update(flags: transactional)
        #expect(log.evaluations == 2)
        #expect(!subgraph.isDirty(flags: transactional))
    }

    @Test
    func updateReachesAttributesOfChildSubgraphs() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let grandchild = Subgraph(graph: graph)
        defer { withExtendedLifetime((child, grandchild)) {} }
        parent.addChild(child)
        child.addChild(grandchild)
        let log = Log()
        let rule = grandchild.apply { Attribute(CountingRule(log: log)) }
        rule.flags = transactional
        #expect(parent.isDirty(flags: transactional))

        parent.update(flags: transactional)
        #expect(log.evaluations == 1)
        #expect(!parent.isDirty(flags: transactional))
    }

    @Test
    func updateOnlyRunsRulesWithTheRequestedFlags() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let plain = subgraph.apply { Attribute(CountingRule(log: log)) }
        let other = subgraph.apply { Attribute(CountingRule(log: log)) }
        other.flags = removable
        #expect(plain.flags == [])
        #expect(!subgraph.isDirty(flags: transactional))

        subgraph.update(flags: transactional)
        #expect(log.evaluations == 0)
    }

    @Test
    func updateSkipsInvalidatedAndDetachedSubgraphs() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let invalidated = Subgraph(graph: graph)
        let detached = Subgraph(graph: graph)
        parent.addChild(invalidated)
        parent.addChild(detached)
        let log = Log()
        for child in [invalidated, detached] {
            let rule = child.apply { Attribute(CountingRule(log: log)) }
            rule.flags = transactional
        }
        invalidated.invalidate()
        parent.removeChild(detached)
        #expect(!invalidated.isValid)
        #expect(!parent.isDirty(flags: transactional))

        parent.update(flags: transactional)
        #expect(log.evaluations == 0)
    }

    @Test
    func invalidatingAParentInvalidatesItsChildren() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        parent.addChild(child)
        #expect(child.isValid)
        parent.invalidate()
        #expect(!parent.isValid)
        #expect(!child.isValid)
    }

    @Test
    func forEachVisitsTheFlaggedAttributesOfTheSubtree() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        defer { withExtendedLifetime((parent, child)) {} }
        parent.addChild(child)
        let log = Log()
        let inParent = parent.apply { Attribute(CountingRule(log: log)) }
        let inChild = child.apply { Attribute(CountingRule(log: log)) }
        let unflagged = child.apply { Attribute(CountingRule(log: log)) }
        inParent.flags = removable
        inChild.flags = [removable, transactional]

        var visited: [AnyAttribute] = []
        parent.forEach(removable) { visited.append($0) }
        #expect(Set(visited) == [inParent.identifier, inChild.identifier])
        #expect(!visited.contains(unflagged.identifier))
        #expect(log.evaluations == 0)
    }

    @Test
    func forEachVisitsInCreationOrder() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let rules = subgraph.apply { (0 ..< 4).map { _ in Attribute(CountingRule(log: log)) } }
        // The order in which the flags are set does not matter.
        for index in [2, 0, 3, 1] { rules[index].flags = removable }
        func visited() -> [AnyAttribute] {
            var result: [AnyAttribute] = []
            subgraph.forEach(removable) { result.append($0) }
            return result
        }
        #expect(visited() == rules.map(\.identifier))
        rules[1].flags = []
        #expect(visited() == [0, 2, 3].map { rules[$0].identifier })
        rules[1].flags = [removable, transactional]
        #expect(visited() == rules.map(\.identifier))
    }

    @Test
    func attributeInfoNamesTheBodyAndValueTypesAndBody() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        subgraph.apply {
            let rule = Attribute(CountingRule(log: log))
            #expect(rule.identifier._bodyType == CountingRule.self)
            #expect(rule.identifier.valueType == Int.self)
            let body = rule.identifier._bodyPointer.assumingMemoryBound(to: CountingRule.self)
            #expect(body.pointee.log === log)
        }
    }

    @Test
    func aFlaggedValueFromOutsideIsNotDirty() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime(graph) {
            subgraph.apply {
                let constant = Attribute(value: 1)
                constant.flags = transactional
                let input = Attribute(type: Int.self)
                input.flags = transactional
                #expect(!subgraph.isDirty(flags: transactional))
                input.value = 2
                #expect(!subgraph.isDirty(flags: transactional))
            }
        }
    }
}
