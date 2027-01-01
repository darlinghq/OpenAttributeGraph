//
//  CachedValueTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs = 0
    var onEquals: (() -> Void)?
    var onFlags: (() -> Void)?
    var seen: [Int?] = []
}

private struct Doubling: Rule, Hashable {
    let source: Attribute<Int>
    let log: Log
    var key = 0

    var value: Int {
        log.runs += 1
        return source.value * 2
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.log.onEquals?()
        return lhs.source == rhs.source && lhs.key == rhs.key
    }

    func hash(into hasher: inout Hasher) { hasher.combine(source) }
}

// Its type flags are asked for while the attribute for a value is being made.
private struct FlagsRule: Rule, Hashable {
    nonisolated(unsafe) static var log = Log()

    static var flags: Flags {
        let onFlags = log.onFlags
        log.onFlags = nil
        onFlags?()
        return []
    }

    var value: Int {
        Self.log.runs += 1
        return 1
    }
}

private struct SelfReading: Rule, Hashable {
    let source: Attribute<Int>
    let owner: AnyAttribute
    let log: Log

    var value: Int {
        log.seen.append(cachedValueIfExists(owner: owner))
        return source.value
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source }

    func hash(into hasher: inout Hasher) { hasher.combine(source) }
}

private struct Cycle: Rule, Hashable {
    let owner: AnyAttribute

    var value: Int { cachedValue(owner: owner) }
}

private struct Pair {
    var first: Int
    var second: Int
}

private struct BodyRule: Rule {
    let body: () -> Int

    var value: Int { body() }
}

private struct DestroyedRule: Rule, Hashable, ObservedAttribute {
    let log: Log
    let onDestroy: () -> Void

    var value: Int { 1 }

    mutating func destroy() { onDestroy() }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.log === rhs.log }

    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(log)) }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct CachedValueTests {
    // The offset made without a subgraph has its source's, also through a destroyed offset.
    @Test
    func anOwnerOverADestroyedOffsetCachesInItsSourcesSubgraph() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let source = subgraph.apply { Attribute(value: 1) }
        let offset = child.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let owner = offset.unsafeOffset(at: 0, as: Int.self)
        let rule = Doubling(source: source, log: Log())
        child.invalidate()

        #expect(rule.cachedValue(owner: owner.identifier) == 2)
        #expect(rule.cachedValueIfExists(owner: owner.identifier) == 2)
        withExtendedLifetime(graph) {}
    }

    // Apple platforms abort in all these cases but the last.
    @Test
    func ifExistsGivesNilWhenThereIsNothingToFind() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let rule = Doubling(source: subgraph.apply { Attribute(value: 1) }, log: Log())
        let owner = child.apply { Attribute(value: 0) }

        subgraph.apply { #expect(rule.cachedValueIfExists(owner: nil) == nil) }
        #expect(rule.cachedValueIfExists(owner: nil) == nil)
        subgraph.apply { #expect(rule.cachedValue(owner: nil) == 2) }
        child.invalidate()
        // Not the value of the current subgraph in place of the owner's.
        subgraph.apply { #expect(rule.cachedValueIfExists(owner: owner.identifier) == nil) }
        subgraph.apply { #expect(rule.cachedValueIfExists(owner: nil) == 2) }
        withExtendedLifetime(graph) {}
    }

    #if os(Linux) || os(macOS)
    @Test
    func aValueWithoutASubgraphIsRefused() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            let subgraph = Subgraph(graph: graph)
            let source = subgraph.apply { Attribute(value: 1) }
            _ = Doubling(source: source, log: Log()).cachedValue(owner: nil)
            withExtendedLifetime(graph) {}
        }
    }

    @Test
    func aValueForAnInvalidatedOwnerIsRefused() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            let subgraph = Subgraph(graph: graph)
            let child = Subgraph(graph: graph)
            let source = subgraph.apply { Attribute(value: 1) }
            let owner = child.apply { Attribute(value: 0) }
            child.invalidate()
            subgraph.apply {
                _ = Doubling(source: source, log: Log()).cachedValue(owner: owner.identifier)
            }
            withExtendedLifetime(graph) {}
        }
    }

    @Test
    func aRuleThatNeedsItsOwnFirstValueIsRefused() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            let subgraph = Subgraph(graph: graph)
            let owner = subgraph.apply { Attribute(value: 0) }
            _ = Cycle(owner: owner.identifier).cachedValue(owner: owner.identifier)
            withExtendedLifetime(graph) {}
        }
    }
    #endif

    @Test
    func aRuleAskingForItsOwnValueGetsTheOneItHas() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = Log()
        let source = subgraph.apply { Attribute(value: 1) }
        let owner = subgraph.apply { Attribute(value: 0) }
        let rule = SelfReading(source: source, owner: owner.identifier, log: log)
        #expect(rule.cachedValue(owner: owner.identifier) == 1)
        source.value = 2
        #expect(rule.cachedValue(owner: owner.identifier) == 2)
        #expect(log.seen == [nil, 1])
        withExtendedLifetime(graph) {}
    }

    // The invalidated attributes are destroyed inside ==, so the read holds nothing that delays them.
    @Test
    func aSubgraphInvalidatedByAComparisonIsGoneAtOnce() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let log = Log()
        let source = subgraph.apply { Attribute(value: 1) }
        let owner = child.apply { Attribute(value: 0) }
        let weakOwner = WeakAttribute(owner)
        let rule = Doubling(source: source, log: log)
        #expect(rule.cachedValue(owner: owner.identifier) == 2)

        var goneInside = false
        log.onEquals = {
            log.onEquals = nil
            child.invalidate()
            goneInside = weakOwner.attribute == nil && graph.counter(for: .nodes) == 1
        }
        #expect(rule.cachedValueIfExists(owner: owner.identifier) == nil)
        #expect(goneInside)
        withExtendedLifetime(graph) {}
    }

    @Test
    func aValueAskedForWhileItIsMadeIsMadeOnce() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let owner = subgraph.apply { Attribute(value: 0) }
        FlagsRule.log = Log()
        FlagsRule.log.onFlags = {
            #expect(FlagsRule().cachedValue(owner: owner.identifier) == 1)
        }
        #expect(FlagsRule().cachedValue(owner: owner.identifier) == 1)
        #expect(FlagsRule.log.runs == 1)
        #expect(graph.counter(for: .nodes) == 2)
        withExtendedLifetime(graph) {}
    }

    @Test
    func aValueCreatedByARuleBelongsToTheOwnersSubgraph() {
        let graph = Graph()
        let owning = Subgraph(graph: graph)
        let reading = Subgraph(graph: graph)
        let log = Log()
        let source = owning.apply { Attribute(value: 1) }
        let owner = owning.apply { Attribute(value: 0) }
        let rule = Doubling(source: source, log: log)
        let reader = reading.apply { Attribute(BodyRule(body: { rule.cachedValue(owner: owner.identifier) })) }
        // The owner's subgraph is current when the rule starts, which must not make the value the rule's.
        owning.apply { #expect(reader.value == 2) }
        reading.invalidate()
        #expect(rule.cachedValueIfExists(owner: owner.identifier) == 2)
        #expect(log.runs == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func aDestroyedRuleCanStillReadCachedValues() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let log = Log()
        let source = subgraph.apply { Attribute(value: 1) }
        let owner = subgraph.apply { Attribute(value: 0) }
        let childOwner = child.apply { Attribute(value: 0) }
        let rule = Doubling(source: source, log: log)
        var seen: [Int?] = []
        let childIdentifier = childOwner.identifier
        let destroyed = DestroyedRule(log: log) {
            seen.append(rule.cachedValue(owner: owner.identifier))
            seen.append(rule.cachedValueIfExists(owner: childIdentifier))
            // Its own dying subgraph takes the value made now as well.
            seen.append(Doubling(source: source, log: log, key: 1).cachedValue(owner: childIdentifier))
        }
        #expect(destroyed.cachedValue(owner: childOwner.identifier) == 1)
        #expect(rule.cachedValue(owner: childOwner.identifier) == 2)
        child.invalidate()
        #expect(seen == [2, 2, 2])
        #expect(graph.counter(for: .nodes) == 3)
        withExtendedLifetime(graph) {}
    }

    // The value leaves the table when it is destroyed: the lookup after that must not come across it.
    @Test
    func aValueOfAnInvalidatedCurrentSubgraphIsNotFoundAgain() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let log = Log()
        let rule = Doubling(source: subgraph.apply { Attribute(value: 1) }, log: log)
        child.apply {
            #expect(rule.cachedValue(owner: nil) == 2)
            child.invalidate()
            #expect(graph.counter(for: .nodes) == 1)
            #expect(rule.cachedValueIfExists(owner: nil) == nil)
            #expect(rule.cachedValue(owner: nil) == 2)
        }
        #expect(log.runs == 2)
        // The last value goes at the next use of the graph, which an invalidation is.
        Subgraph(graph: graph).invalidate()
        #expect(graph.counter(for: .nodes) == 1)
        withExtendedLifetime(graph) {}
    }

    // Not listed, as there is no subgraph to list it under: every read makes its own.
    @Test
    func anOwnerWhoseSubgraphARuleReleasesStillGetsValues() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        var child: Subgraph? = Subgraph(graph: graph)
        let log = Log()
        let rule = Doubling(source: subgraph.apply { Attribute(value: 1) }, log: log)
        let owner = child!.apply { Attribute(value: 0) }.identifier
        #expect(rule.cachedValue(owner: owner) == 2)
        var seen: [Int?] = []
        let reader = subgraph.apply {
            Attribute(BodyRule(body: {
                child?.invalidate()
                child = nil
                seen.append(rule.cachedValueIfExists(owner: owner))
                seen.append(rule.cachedValue(owner: owner))
                seen.append(rule.cachedValue(owner: owner))
                return 0
            }))
        }
        #expect(reader.value == 0)
        #expect(seen == [nil, 2, 2])
        #expect(log.runs == 3)
        Subgraph(graph: graph).invalidate()
        #expect(graph.counter(for: .nodes) == 2)
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOffsetMadeWithoutASubgraphKeepsTheValueInItsSources() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let log = Log()
        let rule = Doubling(source: subgraph.apply { Attribute(value: 1) }, log: log)
        let pair = child.apply { Attribute(value: Pair(first: 0, second: 0)) }
        #expect(Subgraph.current == nil)
        let part = pair[offset: { .of(&$0.first) }]

        #expect(rule.cachedValue(owner: part.identifier) == 2)
        #expect(rule.cachedValue(owner: pair.identifier) == 2)
        #expect(log.runs == 1)
        child.invalidate()
        #expect(graph.counter(for: .nodes) == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func aValueForAReleasedOffsetOwnerBelongsToTheGraphOfItsSource() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        var child: Subgraph? = Subgraph(graph: graph)
        let log = Log()
        let rule = Doubling(source: subgraph.apply { Attribute(value: 1) }, log: log)
        let pair = subgraph.apply { Attribute(value: Pair(first: 0, second: 0)) }
        let part = child!.apply { pair[offset: { .of(&$0.first) }] }.identifier
        var added: [UInt64] = []
        let reader = subgraph.apply {
            Attribute(BodyRule(body: {
                child?.invalidate()
                child = nil
                let nodes = graph.counter(for: .nodes)
                let updates = graph.counter(for: .updates)
                let value = rule.cachedValue(owner: part)
                added = [graph.counter(for: .nodes) - nodes, graph.counter(for: .updates) - updates]
                return value
            }))
        }
        #expect(reader.value == 2)
        #expect(added == [1, 1])
        withExtendedLifetime(graph) {}
    }

    @Test
    func contextsSharingAGraphKeepTheirValuesApart() {
        let graph = Graph()
        let shared = Graph(shared: graph)
        let first = Subgraph(graph: graph)
        let second = Subgraph(graph: shared)
        let log = Log()
        let source = first.apply { Attribute(value: 1) }
        let rule = Doubling(source: source, log: log)
        first.apply { #expect(rule.cachedValue(owner: nil) == 2) }
        second.apply { #expect(rule.cachedValue(owner: nil) == 2) }
        #expect(log.runs == 2)
        second.invalidate()
        first.apply { #expect(rule.cachedValueIfExists(owner: nil) == 2) }
        #expect(graph.counter(for: .nodes) == 2)
        withExtendedLifetime((graph, shared)) {}
    }

    @Test
    func aSubgraphOfAReleasedGraphStillCaches() {
        var graph: Graph? = Graph()
        let subgraph = Subgraph(graph: graph!)
        graph = nil
        let log = Log()
        subgraph.apply {
            let rule = Doubling(source: Attribute(value: 1), log: log)
            #expect(rule.cachedValue(owner: nil) == 2)
            #expect(rule.cachedValue(owner: nil) == 2)
        }
        #expect(log.runs == 1)
        subgraph.invalidate()
    }
}
