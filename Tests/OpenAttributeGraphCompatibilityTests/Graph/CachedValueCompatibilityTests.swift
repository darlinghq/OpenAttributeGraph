//
//  CachedValueCompatibilityTests.swift
//  OpenAttributeGraphCompatibilityTests

import Testing

private final class Log {
    var runs = 0
    var reads = 0
}

private struct Doubling: Rule, Hashable {
    let source: Attribute<Int>
    let log: Log
    var key = 0

    var value: Int {
        log.runs += 1
        return source.value * 2
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source && lhs.key == rhs.key }

    // The same for every key: only == tells them apart.
    func hash(into hasher: inout Hasher) { hasher.combine(source) }
}

private struct Parity: Rule, Hashable {
    let source: Attribute<Int>
    let log: Log

    var value: Int {
        log.runs += 1
        return source.value % 2
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source }

    func hash(into hasher: inout Hasher) { hasher.combine(source) }
}

private struct Pair {
    var first: Int
    var second: Int
}

private struct BodyRule: Rule {
    let body: () -> Int

    var value: Int { body() }
}

private func make(_ subgraph: Subgraph, _ value: Int) -> Attribute<Int> {
    subgraph.apply { Attribute(value: value) }
}

private func make(_ subgraph: Subgraph, rule: @escaping () -> Int) -> Attribute<Int> {
    subgraph.apply { Attribute(BodyRule(body: rule)) }
}

@MainActor
struct CachedValueCompatibilityTests {
    @Test
    func equalRulesShareOneValuePerSubgraph() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let owner = make(subgraph, 0)
        let other = make(subgraph, 0)
        let childOwner = make(child, 0)
        let rule = Doubling(source: source, log: log)

        #expect(rule.cachedValue(owner: owner.identifier) == 2)
        #expect(Doubling(source: source, log: log).cachedValue(owner: owner.identifier) == 2)
        #expect(rule.cachedValue(owner: other.identifier) == 2)
        #expect(log.runs == 1)
        #expect(graph.counter(for: .nodes) == 5)

        #expect(Doubling(source: source, log: log, key: 1).cachedValue(owner: owner.identifier) == 2)
        #expect(Parity(source: source, log: log).cachedValue(owner: owner.identifier) == 1)
        #expect(rule.cachedValue(owner: childOwner.identifier) == 2)
        #expect(log.runs == 4)
        #expect(graph.counter(for: .nodes) == 8)

        child.invalidate()
        #expect(graph.counter(for: .nodes) == 6)
        #expect(rule.cachedValueIfExists(owner: owner.identifier) == 2)
        #expect(log.runs == 4)
        withExtendedLifetime(graph) {}
    }

    @Test
    func everyReadFromOutsideIsATransactionAndAStaleValueIsEvaluated() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let owner = make(subgraph, 0)
        let rule = Doubling(source: source, log: log)
        func counts() -> [UInt64] {
            [graph.counter(for: .transactions), graph.counter(for: .updates)]
        }

        #expect(rule.cachedValue(owner: owner.identifier) == 2)
        #expect(counts() == [1, 1])
        #expect(rule.cachedValue(owner: owner.identifier) == 2)
        #expect(counts() == [2, 1])
        source.value = 5
        #expect(rule.cachedValueIfExists(owner: owner.identifier) == 10)
        #expect(counts() == [3, 2])
        #expect(rule.cachedValue(owner: owner.identifier) == 10)
        #expect(counts() == [4, 2])
        #expect(log.runs == 2)

        graph.invalidateAllValues()
        #expect(rule.cachedValue(owner: owner.identifier) == 10)
        #expect(log.runs == 3)
        // Nil for a missing key, as there is some cached value by now.
        #expect(Doubling(source: source, log: log, key: 1).cachedValueIfExists(owner: owner.identifier) == nil)
        #expect(log.runs == 3)
        withExtendedLifetime(graph) {}
    }

    @Test
    func valuesThatAreNoLongerReadAreKept() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let owner = make(subgraph, 0)
        for key in 0 ..< 200 {
            _ = Doubling(source: source, log: log, key: key).cachedValue(owner: owner.identifier)
        }
        #expect(log.runs == 200)
        #expect(graph.counter(for: .nodes) == 202)
        #expect(Doubling(source: source, log: log, key: 0).cachedValueIfExists(owner: owner.identifier) == 2)
        #expect(Doubling(source: source, log: log, key: 199).cachedValueIfExists(owner: owner.identifier) == 2)
        #expect(log.runs == 200)
        withExtendedLifetime(graph) {}
    }

    @Test
    func withoutAnOwnerTheCurrentSubgraphKeepsTheValue() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let owner = make(subgraph, 0)
        let rule = Doubling(source: source, log: log)
        subgraph.apply {
            #expect(rule.cachedValue(owner: nil) == 2)
        }
        #expect(rule.cachedValueIfExists(owner: owner.identifier) == 2)
        #expect(log.runs == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleReadWithoutACurrentSubgraphNeedsNoOwner() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let reader = make(subgraph) { Doubling(source: source, log: log).cachedValue(owner: nil) }

        #expect(Subgraph.current == nil)
        #expect(reader.value == 2)
        source.value = 5
        #expect(reader.value == 10)
        #expect(log.runs == 2)
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleDependsOnTheCachedValueItReads() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let owner = make(subgraph, 0)
        let reader = make(subgraph) {
            log.reads += 1
            return Parity(source: source, log: log).cachedValue(owner: owner.identifier)
        }
        #expect(reader.value == 1)

        source.value = 3
        #expect(reader.identifier.valueState.contains(.dirty))
        // The reader runs again although the cached value comes out equal.
        #expect(reader.value == 1)
        #expect(log.runs == 2)
        #expect(log.reads == 2)
        source.value = 4
        #expect(reader.value == 0)
        #expect(log.reads == 3)
        withExtendedLifetime(graph) {}
    }

    @Test(arguments: [false, true])
    func theReaderDependsOnTheValueWhateverTheOwnerIs(ownerEvaluated: Bool) {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let ownerLog = Log()
        let source = make(subgraph, 1)
        let owner = make(subgraph) {
            ownerLog.runs += 1
            return 0
        }
        if ownerEvaluated { _ = owner.value }
        let reader = make(subgraph) {
            log.reads += 1
            return Doubling(source: source, log: log).cachedValue(owner: owner.identifier)
        }
        #expect(reader.value == 2)

        source.value = 3
        #expect(reader.identifier.valueState.contains(.dirty))
        // One that never ran is dirty anyway.
        if ownerEvaluated { #expect(!owner.identifier.valueState.contains(.dirty)) }
        #expect(reader.value == 6)
        #expect(log.reads == 2)
        #expect(ownerLog.runs == (ownerEvaluated ? 1 : 0))
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadFromOutsideIsNoInputOfARuleOwner() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let owner = make(subgraph) { 0 }
        _ = owner.value
        #expect(Doubling(source: source, log: log).cachedValue(owner: owner.identifier) == 2)
        source.value = 3
        #expect(!owner.identifier.valueState.contains(.dirty))
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleReadingItsOwnCachedValueDependsOnIt() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let reader = make(subgraph) {
            Doubling(source: source, log: log).cachedValue(owner: AnyAttribute.current)
        }
        #expect(reader.value == 2)
        source.value = 3
        #expect(reader.identifier.valueState.contains(.dirty))
        #expect(reader.value == 6)
        withExtendedLifetime(graph) {}
    }

    // When the invalidated values are destroyed is not asserted: that differs from Apple platforms.
    @Test
    func anOwnerInvalidatedInTheRunningRuleStillCaches() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let childOwner = make(child, 0).identifier
        let rule = Doubling(source: source, log: log)
        #expect(rule.cachedValue(owner: childOwner) == 2)
        var seen: [Int?] = []
        var added: UInt64 = 0
        let reader = make(subgraph) {
            child.invalidate()
            seen.append(rule.cachedValue(owner: childOwner))
            let nodes = graph.counter(for: .nodes)
            let new = Doubling(source: source, log: log, key: 1)
            seen.append(new.cachedValue(owner: childOwner))
            seen.append(new.cachedValueIfExists(owner: childOwner))
            added = graph.counter(for: .nodes) - nodes
            return 0
        }
        #expect(reader.value == 0)
        #expect(seen == [2, 2, 2])
        #expect(added == 1)
        #expect(log.runs == 2)
        withExtendedLifetime(graph) {}
    }

    @Test
    func underADeferralAnInvalidatedOwnerStillGivesItsValue() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let source = make(subgraph, 1)
        let childOwner = make(child, 0).identifier
        weak var held: Log?
        do {
            let log = Log()
            held = log
            #expect(Doubling(source: source, log: log).cachedValue(owner: childOwner) == 2)
        }

        let wasDeferring = graph.beginDeferringSubgraphInvalidation()
        child.invalidate()
        if let log = held {
            let rule = Doubling(source: source, log: log)
            #expect(rule.cachedValueIfExists(owner: childOwner) == 2)
            #expect(rule.cachedValue(owner: childOwner) == 2)
            #expect(log.runs == 1)
        }
        #expect(held != nil)
        graph.endDeferringSubgraphInvalidation(wasDeferring: wasDeferring)

        #expect(held == nil)
        #expect(graph.counter(for: .nodes) == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOffsetOwnerKeepsTheValueInItsOwnSubgraph() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let partSubgraph = Subgraph(graph: graph)
        let pairSubgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let pair = pairSubgraph.apply { Attribute(value: Pair(first: 0, second: 0)) }
        let part = partSubgraph.apply { pair[offset: { .of(&$0.first) }] }.identifier
        let neighbour = make(partSubgraph, 0)
        let rule = Doubling(source: source, log: log)

        #expect(rule.cachedValue(owner: part) == 2)
        #expect(rule.cachedValue(owner: neighbour.identifier) == 2)
        #expect(log.runs == 1)
        #expect(rule.cachedValue(owner: pair.identifier) == 2)
        #expect(log.runs == 2)

        pairSubgraph.invalidate()
        #expect(rule.cachedValue(owner: part) == 2)
        withExtendedLifetime(graph) {}
    }

    // Whether the value that existed is evaluated again is not asserted: that differs from Apple platforms.
    @Test
    func anOwnerWhoseSubgraphTheRunningRuleReleasesStillCaches() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        var child: Subgraph? = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let childOwner = make(child!, 0).identifier
        let rule = Doubling(source: source, log: log)
        #expect(rule.cachedValue(owner: childOwner) == 2)
        var seen: [Int] = []
        var added: UInt64 = 0
        let reader = make(subgraph) {
            child?.invalidate()
            child = nil
            seen.append(rule.cachedValue(owner: childOwner))
            let nodes = graph.counter(for: .nodes)
            seen.append(Doubling(source: source, log: log, key: 1).cachedValue(owner: childOwner))
            added = graph.counter(for: .nodes) - nodes
            return 0
        }
        #expect(reader.value == 0)
        #expect(seen == [2, 2])
        #expect(added == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func theOwnersSubgraphKeepsTheValueAndReleasesTheBody() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let reading = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let source = make(subgraph, 1)
        let childOwner = make(child, 0)
        weak var held: Log?
        do {
            let log = Log()
            held = log
            let reader = make(reading) { Doubling(source: source, log: log).cachedValue(owner: childOwner.identifier) }
            #expect(reader.value == 2)
        }
        reading.invalidate()
        #expect(held != nil)
        #expect(graph.counter(for: .nodes) == 3)

        child.invalidate()
        #expect(held == nil)
        #expect(graph.counter(for: .nodes) == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReaderStaysCleanWhenTheOwnersSubgraphGoes() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let childOwner = make(child, 0)
        let reader = make(subgraph) {
            log.reads += 1
            return log.reads > 1 ? -1 : Doubling(source: source, log: log).cachedValue(owner: childOwner.identifier)
        }
        #expect(reader.value == 2)

        child.invalidate()
        #expect(!reader.identifier.valueState.contains(.dirty))
        #expect(reader.value == 2)
        #expect(log.reads == 1)
        withExtendedLifetime(graph) {}
    }

    // Option 1 does not count the evaluations after the first that a running rule asks for.
    @Test(arguments: [(0, [2, 4, 6]), (1, [2, 3, 4])] as [(UInt32, [UInt64])])
    func updatesCountedForAReadByARule(option: UInt32, updates: [UInt64]) {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = make(subgraph, 1)
        let owner = make(subgraph, 0)
        let reader = make(subgraph) {
            Doubling(source: source, log: log).cachedValue(options: .init(rawValue: option), owner: owner.identifier)
        }
        for (value, expected) in zip([1, 5, 6], updates) {
            source.value = value
            #expect(reader.value == value * 2)
            #expect(graph.counter(for: .updates) == expected)
        }
        withExtendedLifetime(graph) {}
    }
}
