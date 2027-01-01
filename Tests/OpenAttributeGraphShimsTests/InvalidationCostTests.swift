//
//  InvalidationCostTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private struct IncrementRule: Rule {
    let source: Attribute<Int>

    var value: Int { source.value + 1 }
}

/// What a change costs may depend on the rules it reaches, not on how many attributes there are. The limits are far from
/// the ratios of a linear search (over 100, 20 and 50), so that a busy machine does not fail them.
@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag), .serialized)
struct InvalidationCostTests {
    private func inSubgraph(_ body: () -> Void) {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) { subgraph.apply(body) }
    }

    /// The shortest of several times that `changes` changes of `source` take. The rules are read after each one,
    /// outside the measured time, so that the next change finds them current.
    private nonisolated func cost(
        of source: Attribute<Int>, changes: Int, reading rules: [Attribute<Int>]
    ) -> Duration {
        let clock = ContinuousClock()
        var next = source.value
        return (0 ..< 5).map { _ in
            var total = Duration.zero
            for _ in 0 ..< changes {
                next += 1
                total += clock.measure { source.value = next }
                for rule in rules { _ = rule.value }
            }
            return total
        }.min()!
    }

    @Test
    func aChangeCostsTheSameInALargeGraph() {
        inSubgraph {
            let source = Attribute(value: 0)
            let rules = (0 ..< 20).map { _ in Attribute(IncrementRule(source: source)) }
            #expect(rules.allSatisfy { $0.value == 1 })
            let small = cost(of: source, changes: 200, reading: rules)
            for index in 0 ..< 40_000 {
                _ = Attribute(value: index)
            }
            let large = cost(of: source, changes: 200, reading: rules)
            print("200 changes: \(small) in a small graph, \(large) with 40000 more attributes")
            #expect(large < small * 10)
            #expect(rules.allSatisfy { $0.value == source.value + 1 })
        }
    }

    @Test
    func aChangeCostsAsMuchPerRuleForManyRules() {
        inSubgraph {
            func costOfReaching(_ count: Int) -> Duration {
                let source = Attribute(value: 0)
                let rules = (0 ..< count).map { _ in Attribute(IncrementRule(source: source)) }
                #expect(rules.allSatisfy { $0.value == 1 })
                // As many rules reached in every measurement, so that a pause weighs the same in each.
                let result = cost(of: source, changes: 8000 / count, reading: rules)
                #expect(rules.allSatisfy { $0.value == source.value + 1 })
                return result
            }
            let few = costOfReaching(200)
            let many = costOfReaching(8000)
            print("8000 rules reached: \(few) with 200 per change, \(many) with 8000 per change")
            #expect(many < few * 8)
        }
    }

    @Test
    func readingAStaleRuleCostsTheSameWithALongChainBehindIt() {
        inSubgraph {
            func costOfReading(behind length: Int) -> Duration {
                let source = Attribute(value: 0)
                let heads = (0 ..< 100).map { _ in Attribute(IncrementRule(source: source)) }
                var chain = [Attribute(TotalRule(sources: heads))]
                for _ in 1 ..< length {
                    chain.append(Attribute(IncrementRule(source: chain.last!)))
                }
                // In the order of creation, so that no read nests deeply.
                for rule in chain { _ = rule.value }
                let clock = ContinuousClock()
                return (1 ... 5).map { change in
                    source.value = change
                    return clock.measure {
                        #expect(heads.allSatisfy { $0.value == change + 1 })
                    }
                }.min()!
            }
            let short = costOfReading(behind: 200)
            let long = costOfReading(behind: 10000)
            print("100 rules read: \(short) with 200 rules behind them, \(long) with 10000")
            #expect(long < short * 8)
        }
    }

    /// Dirty checks and updates look only at the attributes with flags.
    @Test
    func aDirtyCheckCostsTheSameInALargeGraph() {
        let flags = AnyAttribute.Flags(rawValue: 1)
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let rules = subgraph.apply { () -> [Attribute<Int>] in
            let source = Attribute(value: 0)
            return (0 ..< 20).map { _ in Attribute(IncrementRule(source: source)) }
        }
        for rule in rules { rule.flags = flags }
        subgraph.update(flags: flags)
        var dirty = false
        func costOfChecks() -> Duration {
            (0 ..< 5).map { _ in
                ContinuousClock().measure {
                    for _ in 0 ..< 200 { dirty = subgraph.isDirty(flags: flags) || dirty }
                }
            }.min()!
        }
        let small = costOfChecks()
        subgraph.apply {
            for index in 0 ..< 40_000 { _ = Attribute(value: index) }
        }
        let large = costOfChecks()
        print("200 dirty checks: \(small) in a small graph, \(large) with 40000 more attributes")
        #expect(!dirty)
        #expect(large < small * 10)
    }

    /// Two ways lead to the last rule.
    @Test
    func aChangeReachesEveryRuleBehindIt() {
        inSubgraph {
            let source = Attribute(value: 0)
            let left = Attribute(IncrementRule(source: source))
            let right = Attribute(IncrementRule(source: source))
            let leftEnd = Attribute(IncrementRule(source: left))
            let rightEnd = Attribute(IncrementRule(source: right))
            let last = Attribute(SumRule(first: leftEnd, second: rightEnd))
            for value in 1 ... 3 {
                source.value = value
                #expect(last.value == 2 * value + 4)
            }
        }
    }
}

private struct SumRule: Rule {
    let first: Attribute<Int>
    let second: Attribute<Int>

    var value: Int { first.value + second.value }
}

private struct TotalRule: Rule {
    let sources: [Attribute<Int>]

    var value: Int { sources.reduce(0) { $0 + $1.value } }
}
