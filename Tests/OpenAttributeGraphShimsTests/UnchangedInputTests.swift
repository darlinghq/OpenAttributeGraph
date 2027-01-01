//
//  UnchangedInputTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Box {
    var contents = 0
}

private struct BodyRule<Value>: Rule {
    let body: () -> Value

    var value: Value { body() }
}

/// Its value is the number of its runs.
private struct CountingRule<Input>: StatefulRule {
    typealias Value = Int

    @Attribute var input: Input

    mutating func updateValue() {
        _ = input
        value = hasValue ? value + 1 : 1
    }
}

private struct Padded {
    var small: Int8
    var large: Int64
}

private struct Named: Equatable {
    var name: Int
    var note: Int

    static func == (lhs: Named, rhs: Named) -> Bool { lhs.name == rhs.name }
}

private struct AddingRule: Rule {
    @Attribute var input: Int
    var extra: Int

    var value: Int { input + extra }
}

/// Stores its first value and nothing after it.
private struct OnceRule: StatefulRule {
    typealias Value = Int

    @Attribute var input: Int

    mutating func updateValue() {
        let read = input
        if !hasValue { value = read }
    }
}

/// When a rule runs again: only if an input has another value than the one its latest run used. The expected values are
/// those of the same programs on macOS 26.7.3, except where a comment says otherwise.
@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct UnchangedInputTests {
    private func withGraph(_ body: (Graph, Subgraph) -> Void) {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply { body(graph, subgraph) }
        withExtendedLifetime(graph) {}
    }

    /// The runs of a rule that reads one that computes `make(1)`, `make(2)` and `make(3)`.
    private func runs<Value>(behind make: @escaping (Int) -> Value) -> [Int] {
        var runs: [Int] = []
        withGraph { _, _ in
            let source = Attribute(value: 1)
            let middle = Attribute(BodyRule { make(source.value) })
            let count = Attribute(CountingRule(input: middle))
            for value in 1 ... 3 {
                source.value = value
                runs.append(count.value)
            }
        }
        return runs
    }

    @Test
    func onlyADifferentOutputRunsTheRulesBehindIt() {
        let box = Box()
        #expect(runs { $0 / 10 } == [1, 1, 1])
        #expect(runs { $0 } == [1, 2, 3])
        #expect(runs { _ in Double.nan } == [1, 1, 1])
        // The object is the same one, whatever it contains.
        #expect(runs { number -> Box in
            box.contents = number
            return box
        } == [1, 1, 1])
        #expect(runs { _ in Box() } == [1, 2, 3])
        // The parts are compared, not what == says of the whole.
        #expect(runs { Named(name: 1, note: $0) } == [1, 2, 3])
    }

    /// macOS looks at the padding too for the first values of a type that it compares, and no longer after some.
    @Test
    func paddingIsNoDifference() {
        #expect(runs { number -> Padded in
            let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: MemoryLayout<Padded>.size, alignment: 8)
            defer { bytes.deallocate() }
            for index in bytes.indices { bytes[index] = UInt8(number) }
            bytes.storeBytes(of: 1, as: Int8.self)
            bytes.storeBytes(of: 2, toByteOffset: 8, as: Int64.self)
            return bytes.load(as: Padded.self)
        } == [1, 1, 1])
    }

    @Test
    func aRuleThatStoresNothingIsNoChange() {
        withGraph { _, _ in
            let source = Attribute(value: 1)
            let count = Attribute(CountingRule(input: Attribute(OnceRule(input: source))))
            #expect(count.value == 1)
            source.value = 2
            #expect(count.value == 1)
        }
    }

    /// An unread input that changes may run the rule once more here, which macOS does not do.
    @Test
    func theInputsAreThoseOfTheLatestRun() {
        withGraph { _, _ in
            var runs = 0
            let first = Attribute(value: 1)
            let second = Attribute(value: 10)
            let readsFirst = Attribute(value: true)
            let rule = Attribute(BodyRule {
                runs += 1
                return readsFirst.value ? first.value : second.value
            })
            #expect(rule.value == 1)
            second.value = 11
            #expect(rule.value == 1)
            #expect(runs == 1)
            readsFirst.value = false
            #expect(rule.value == 11)
            #expect(runs == 2)
            second.value = 12
            #expect(rule.value == 12)
            readsFirst.value = true
            #expect(rule.value == 1)
            first.value = 2
            #expect(rule.value == 2)
        }
    }

    @Test
    func aChangedBodyRunsWithoutAChangedInput() {
        withGraph { _, _ in
            let source = Attribute(value: 1)
            let middle = Attribute(BodyRule { source.value / 10 })
            let rule = Attribute(AddingRule(input: middle, extra: 0))
            #expect(rule.value == 0)
            rule.mutateBody(as: AddingRule.self, invalidating: true) { $0.extra = 5 }
            // Marks the rule for an input that stays as it is, too.
            source.value = 2
            #expect(rule.value == 5)
        }
    }

    @Test
    func anInvalidatedRuleRunsWithoutAChangedInput() {
        withGraph { _, _ in
            var runs = 0
            let source = Attribute(value: 1)
            let middle = Attribute(BodyRule { source.value / 10 })
            let rule = Attribute(BodyRule { () -> Int in
                runs += 1
                return middle.value
            })
            #expect(rule.value == 0)
            source.value = 2
            #expect(rule.value == 0)
            #expect(runs == 1)
            source.value = 3
            rule.invalidateValue()
            #expect(rule.value == 0)
            #expect(runs == 2)
        }
    }

    @Test
    func anAddedInputThatIsNeverReadRunsTheRule() {
        withGraph { _, _ in
            var runs = 0
            let source = Attribute(value: 1)
            let rule = Attribute(BodyRule { () -> Int in
                runs += 1
                return 5
            })
            _ = rule.value
            rule.addInput(source, options: [], token: 0)
            _ = rule.value
            let before = runs
            source.value = 2
            _ = rule.value
            #expect(runs == before + 1)
            _ = rule.value
            #expect(runs == before + 1)
        }
    }

    @Test
    func aRuleInAMovedSubgraphFollowsItsInput() {
        withGraph { graph, root in
            let child = Subgraph(graph: graph)
            root.addChild(child)
            let source = Attribute(value: 1)
            var rule: Attribute<Int>!
            child.apply { rule = Attribute(BodyRule { source.value }) }
            #expect(rule.value == 1)
            root.removeChild(child)
            source.value = 2
            #expect(rule.value == 2)
            root.addChild(child)
            source.value = 3
            #expect(rule.value == 3)
        }
    }

    @Test
    func aCheckCostsAsMuchPerInputForManyInputs() {
        withGraph { _, _ in
            func costOfChecking(_ count: Int) -> Duration {
                var runs = 0
                let source = Attribute(value: 0)
                let inputs = (0 ..< count).map { _ in Attribute(BodyRule { source.value / 1000 }) }
                let rule = Attribute(BodyRule { () -> Int in
                    runs += 1
                    return inputs.reduce(0) { $0 + $1.value }
                })
                _ = rule.value
                // As many inputs checked in every measurement.
                let duration = ContinuousClock().measure {
                    for number in 1 ... 8000 / count {
                        source.value = number
                        _ = rule.value
                    }
                }
                #expect(runs == 1)
                return duration
            }
            let few = costOfChecking(100)
            let many = costOfChecking(4000)
            print("checking 8000 inputs: \(few) with 100 per rule, \(many) with 4000 per rule")
            #expect(many < few * 8)
        }
    }

    /// The second input makes the first one stale again after that one was found unchanged. Not run on macOS.
    @Test
    func anInputThatIsStaleAgainAfterTheCheckIsNotMissed() {
        withGraph { _, _ in
            let source = Attribute(value: 1)
            let other = Attribute(value: 0)
            let first = Attribute(BodyRule { source.value / 10 + other.value })
            let second = Attribute(BodyRule { () -> Int in
                if source.value == 2 { other.value = 100 }
                return 0
            })
            let rule = Attribute(BodyRule { first.value + second.value })
            #expect(rule.value == 0)
            source.value = 2
            #expect(rule.value == 100)
        }
    }

    @Test
    func aSubgraphUpdateSettlesWithoutRunningTheRule() {
        withGraph { _, root in
            var runs = 0
            let flags = AnyAttribute.Flags(rawValue: 1)
            let source = Attribute(value: 1)
            let middle = Attribute(BodyRule { source.value / 10 })
            let rule = Attribute(BodyRule { () -> Int in
                runs += 1
                return middle.value
            })
            rule.flags = flags
            _ = rule.value
            source.value = 2
            #expect(root.isDirty(flags: flags))
            root.update(flags: flags)
            #expect(!root.isDirty(flags: flags))
            #expect(runs == 1)
        }
    }

    @Test
    func theEndOfALongChainStaysAsItIs() {
        withGraph { _, _ in
            let source = Attribute(value: 0)
            var last = source
            for _ in 0 ..< 2000 {
                let input = last
                last = Attribute(BodyRule { input.value / 2 })
            }
            let count = Attribute(CountingRule(input: last))
            #expect(count.value == 1)
            source.value = 1
            #expect(count.value == 1)
        }
    }

    @Test
    func aFlaggedRuleFoundUnchangedRunsForALaterChange() {
        withGraph { _, root in
            var runs = 0
            let flags = AnyAttribute.Flags(rawValue: 1)
            let source = Attribute(value: 1)
            let middle = Attribute(BodyRule { source.value / 10 })
            let rule = Attribute(BodyRule { () -> Int in
                runs += 1
                return middle.value
            })
            rule.flags = flags
            root.update(flags: flags)
            source.value = 2
            root.update(flags: flags)
            #expect(!root.isDirty(flags: flags))
            #expect(runs == 1)
            source.value = 20
            #expect(root.isDirty(flags: flags))
            root.update(flags: flags)
            #expect(!root.isDirty(flags: flags))
            #expect(runs == 2)
            #expect(rule.value == 2)
        }
    }

    @Test
    func invalidatingAllValuesRunsAMarkedRule() {
        withGraph { graph, _ in
            var runs = 0
            let source = Attribute(value: 1)
            let middle = Attribute(BodyRule { source.value / 10 })
            let rule = Attribute(BodyRule { () -> Int in
                runs += 1
                return middle.value
            })
            #expect(rule.value == 0)
            source.value = 2
            graph.invalidateAllValues()
            #expect(rule.value == 0)
            #expect(runs == 2)
        }
    }

    /// The record of the read goes with the attribute, so the change has to be remembered. Not run on macOS.
    @Test
    func aChangedInputThatIsDestroyedStillRunsTheRule() {
        let graph = Graph()
        let root = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        root.addChild(child)
        let input = child.apply { Attribute(value: 1) }
        let rule = root.apply { Attribute(BodyRule { input.value }) }
        #expect(rule.value == 1)
        input.value = 2
        child.invalidate()
        #expect(rule.value == 2)
        withExtendedLifetime(graph) {}
    }

    /// The rule of the first input invalidates the subgraph of the second one, which the check reads next.
    @Test
    func anInputInvalidatedDuringTheCheckIsStillThereForTheRun() {
        let graph = Graph()
        let root = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        root.addChild(child)
        let source = root.apply { Attribute(value: 1) }
        let second = child.apply { Attribute(BodyRule { source.value }) }
        let first = root.apply {
            Attribute(BodyRule { () -> Int in
                if source.value == 2 { child.invalidate() }
                return source.value / 10
            })
        }
        let rule = root.apply { Attribute(BodyRule { first.value * 100 + second.value }) }
        #expect(rule.value == 1)
        source.value = 2
        #expect(rule.value == 2)
        withExtendedLifetime(graph) {}
    }
}
