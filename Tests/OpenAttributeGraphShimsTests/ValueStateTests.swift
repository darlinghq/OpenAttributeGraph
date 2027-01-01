//
//  ValueStateTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var state: ValueState = []
}

private struct ObservingRule: StatefulRule {
    typealias Value = Int

    static var flags: Flags { [] }

    let source: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.state = AnyAttribute.current!.valueState
        value = source.value
    }
}

// Rules belong to the main thread unless they say otherwise.
private struct DefaultRule: Rule {
    typealias Value = Int

    var value: Int { 1 }
}

private struct Pair {
    var first: Int
    var second: Int
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ValueStateTests {
    private func withSubgraph(_ body: () -> Void) {
        // A subgraph does not keep its graph alive.
        let graph = Graph()
        withExtendedLifetime(graph) { Subgraph(graph: graph).apply(body) }
    }

    @Test
    func aRuleIsDirtyUntilItIsReadAndAfterAChange() {
        withSubgraph {
            let source = Attribute(value: 1)
            let log = Log()
            let rule = Attribute(ObservingRule(source: source, log: log))
            #expect(source.valueState == .valueExists)
            #expect(rule.valueState == .dirty)
            _ = rule.value
            #expect(log.state == .updating)
            #expect(rule.valueState == .valueExists)
            source.value = 2
            #expect(rule.valueState == [.dirty, .valueExists])
            _ = rule.value
            #expect(log.state == [.updating, .valueExists])
            rule.invalidateValue()
            #expect(rule.valueState == .dirty)
        }
    }

    @Test
    func aChangeReachesARuleBehindAnotherOne() {
        withSubgraph {
            let source = Attribute(value: 1)
            let inner = Attribute(ObservingRule(source: source, log: Log()))
            let outer = Attribute(ObservingRule(source: inner, log: Log()))
            _ = outer.value
            source.value = 2
            #expect(outer.valueState == [.dirty, .valueExists])
        }
    }

    // Nothing reads the external attribute: its state alone is asked for.
    @Test
    func aSetExternalValueIsDirtyAgainAfterItsInputChanges() {
        withSubgraph {
            let input = Attribute(value: 1)
            let external = Attribute(value: 3)
            external.addInput(input, token: 0)
            #expect(!external.valueState.contains(.dirty))
            input.value = 2
            #expect(external.valueState.contains(.dirty))
            external.value = 9
            #expect(!external.valueState.contains(.dirty))
            input.value = 3
            #expect(external.valueState.contains(.dirty))
        }
    }

    @Test
    func aRuleIsOfTheMainThreadByDefault() {
        withSubgraph {
            let rule = Attribute(DefaultRule())
            #expect(rule.valueState == [.dirty, .mainThread])
            _ = rule.value
            #expect(rule.valueState == [.valueExists, .mainThread])
        }
    }

    @Test
    func anOffsetAttributeHasTheStateOfItsSource() {
        withSubgraph {
            let source = Attribute(type: Pair.self)
            let offset = source.unsafeOffset(at: 0, as: Int.self)
            #expect(source.valueState == .dirty)
            #expect(offset.valueState == .dirty)
            source.value = Pair(first: 1, second: 2)
            #expect(offset.valueState == .valueExists)
        }
    }

    @Test
    func anIndirectAttributeWaitsForItsDependency() {
        withSubgraph {
            let source = Attribute(value: 1)
            let indirect = IndirectAttribute(source: source)
            #expect(indirect.identifier.valueState == .valueExists)
            indirect.dependency = Attribute(DefaultRule()).identifier
            #expect(indirect.identifier.valueState == [.dirty, .valueExists, .mainThread])
            #expect(indirect.value == 1)
            #expect(indirect.identifier.valueState == .valueExists)
        }
    }
}
