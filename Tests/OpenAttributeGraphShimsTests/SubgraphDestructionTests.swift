//
//  SubgraphDestructionTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private let flagged = AnyAttribute.Flags(rawValue: 1 << 0)

private final class Token {
    let number: Int
    let onDeinit: () -> Void

    init(_ number: Int = 0, onDeinit: @escaping () -> Void = {}) {
        self.number = number
        self.onDeinit = onDeinit
    }

    deinit { onDeinit() }
}

private final class Log {
    var destroys = 0
    weak var body: Token?
    weak var value: Token?
}

// A rule whose body and value each hold an object, with hooks to run while it is evaluated or destroyed.
private struct Probe: StatefulRule, ObservedAttribute {
    typealias Value = Token

    let log: Log
    var held = Token()
    var onUpdate: () -> Void = {}
    var onDestroy: () -> Void = {}
    var onValueDeinit: () -> Void = {}

    mutating func updateValue() {
        onUpdate()
        let token = Token(42, onDeinit: onValueDeinit)
        log.value = token
        value = token
    }

    mutating func destroy() {
        log.destroys += 1
        onDestroy()
    }
}

private final class Parts {
    var attributes: [Attribute<Int>]

    init(_ attributes: [Attribute<Int>]) { self.attributes = attributes }
}

private struct UnflaggedProbe: StatefulRule {
    typealias Value = Int

    static var _hasDestroySelf: Bool { false }
    static func _destroySelf(_: UnsafeMutableRawPointer) {
        Issue.record("_destroySelf called for a type without one")
    }

    mutating func updateValue() { value = 0 }
}

private struct Reading: Rule {
    typealias Value = Int

    let body: () -> Int

    var value: Int { body() }
}

private struct Pair {
    var first: Int
    var second: Token
}

// Creates and evaluates a probe without keeping a reference to its objects.
private func makeProbe(in subgraph: Subgraph, _ probe: Probe) -> Attribute<Token> {
    subgraph.apply {
        let attribute = Attribute(probe)
        probe.log.body = probe.held
        _ = attribute.value.number
        return attribute
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct SubgraphDestructionTests {
    let graph = Graph()

    private func makeSubgraph() -> Subgraph { Subgraph(graph: graph) }

    @Test
    func invalidateDestroysOnceAndFreesBodyAndValue() {
        let subgraph = makeSubgraph()
        let log = Log()
        let attribute = makeProbe(in: subgraph, Probe(log: log))
        _ = subgraph.apply { Attribute(UnflaggedProbe()).value }
        #expect(log.body != nil && log.value != nil)

        subgraph.invalidate()
        #expect(log.destroys == 1)
        #expect(log.body == nil && log.value != nil)
        #expect(!attribute.hasValue)
        subgraph.invalidate()
        #expect(log.destroys == 1)
        graph.invalidate()
        #expect(log.value == nil)
    }

    @Test
    func invalidatingAParentDestroysTheChild() {
        let parent = makeSubgraph()
        let child = makeSubgraph()
        parent.addChild(child)
        let log = Log()
        _ = makeProbe(in: child, Probe(log: log))

        parent.invalidate()
        #expect(log.destroys == 1)
        #expect(log.body == nil && log.value != nil)
        graph.invalidate()
        #expect(log.value == nil)
    }

    @Test
    func releasingASubgraphDestroysItsAttributes() {
        let log = Log()
        do {
            let subgraph = makeSubgraph()
            _ = makeProbe(in: subgraph, Probe(log: log))
            #expect(log.destroys == 0)
        }
        #expect(log.destroys == 1)
        #expect(log.body == nil && log.value != nil)
        graph.invalidate()
        #expect(log.value == nil)
    }

    @Test
    func aRuleThatInvalidatesItsSubgraphFinishesBeforeItIsDestroyed() {
        let doomed = makeSubgraph()
        let live = makeSubgraph()
        defer { withExtendedLifetime((doomed, live)) {} }
        let log = Log()
        let source = doomed.apply { Attribute(value: 5) }
        let rule = doomed.apply {
            Attribute(Reading {
                doomed.invalidate()
                return source.value
            })
        }
        _ = makeProbe(in: doomed, Probe(log: log))
        let outer = live.apply {
            Attribute(Reading {
                let value = rule.value
                #expect(log.destroys == 0)
                return value
            })
        }
        #expect(outer.value == 5)
        #expect(log.destroys == 1)
        #expect(AnyWeakAttribute(rule.identifier).attribute == nil)
    }

    // The value is still being handed to the caller, so the next evaluation destroys.
    @Test
    func aDirectReadOfASelfInvalidatingRuleReturnsItsValue() {
        let doomed = makeSubgraph()
        let live = makeSubgraph()
        let log = Log()
        let probe = doomed.apply { Attribute(Probe(log: log, onUpdate: { doomed.invalidate() })) }
        #expect(probe.value.number == 42)
        #expect(log.destroys == 0)

        #expect(live.apply { Attribute(Reading { 1 }).value } == 1)
        #expect(log.destroys == 1)
        #expect(log.value != nil)
        graph.invalidate()
        #expect(log.value == nil)
    }

    @Test
    func invalidationInsideForEachIsDeferred() {
        let subgraph = makeSubgraph()
        let log = Log()
        let attribute = makeProbe(in: subgraph, Probe(log: log))
        attribute.flags = flagged
        var visited = 0
        subgraph.forEach(flagged) { _ in
            visited += 1
            subgraph.invalidate()
            #expect(log.destroys == 0)
        }
        #expect(visited == 1)
        #expect(log.destroys == 1)
    }

    @Test
    func invalidationInsideMutateBodyIsDeferred() {
        let subgraph = makeSubgraph()
        let log = Log()
        let attribute = makeProbe(in: subgraph, Probe(log: log))
        attribute.mutateBody(as: Probe.self, invalidating: true) { body in
            subgraph.invalidate()
            #expect(log.destroys == 0)
            #expect(body.held.number == 0)
        }
        #expect(log.destroys == 1)
    }

    @Test
    func updateDestroysAfterAllItsRulesRan() {
        let doomed = makeSubgraph()
        let updated = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        var destroysSeen: [Int] = []
        updated.apply {
            let invalidating = Attribute(Reading { doomed.invalidate(); return 0 })
            invalidating.flags = flagged
            let observing = Attribute(Reading { destroysSeen.append(log.destroys); return 0 })
            observing.flags = flagged
        }
        updated.update(flags: flagged)
        #expect(destroysSeen == [0])
        #expect(log.destroys == 1)
    }

    @Test
    func destroyCanReadAttributesOfItsSubgraph() {
        let subgraph = makeSubgraph()
        var read: [Int] = []
        let older = subgraph.apply { Attribute(value: 9) }
        var newer: Attribute<Token>?
        _ = makeProbe(in: subgraph, Probe(log: Log(), onDestroy: { read.append(older.value + newer!.value.number) }))
        newer = makeProbe(in: subgraph, Probe(log: Log()))
        subgraph.invalidate()
        #expect(read == [51])
    }

    @Test
    func destroyAndDeinitMayInvalidateOtherSubgraphs() {
        let first = makeSubgraph()
        let second = makeSubgraph()
        let third = makeSubgraph()
        let logs = [Log(), Log(), Log()]
        var bodyAliveAfterInvalidating = false
        _ = makeProbe(in: first, Probe(log: logs[0], onDestroy: {
            second.invalidate()
            bodyAliveAfterInvalidating = logs[0].body != nil
        }))
        _ = makeProbe(in: second, Probe(log: logs[1], held: Token(onDeinit: { third.invalidate() })))
        _ = makeProbe(in: third, Probe(log: logs[2]))

        first.invalidate()
        #expect(bodyAliveAfterInvalidating)
        #expect(logs.map(\.destroys) == [1, 1, 1])
        #expect(logs.allSatisfy { $0.body == nil && $0.value != nil })
        graph.invalidate()
        #expect(logs.allSatisfy { $0.value == nil })
    }

    @Test
    func aSurvivingInputCanBeSetAfterItsReaderIsDestroyed() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let source = live.apply { Attribute(value: 1) }
        let reader = doomed.apply { Attribute(Reading { source.value }) }
        #expect(reader.value == 1)
        doomed.invalidate()
        source.value = 2
        #expect(source.value == 2)
    }

    @Test
    func weakAttributesAreNilAfterDestruction() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let doomed = makeSubgraph()
        let kept = live.apply { Attribute(value: 1) }
        let gone = doomed.apply { Attribute(value: 2) }
        let weakKept = WeakAttribute(kept)
        let weakGone = WeakAttribute(gone)
        #expect(weakGone.wrappedValue == 2)

        doomed.invalidate()
        #expect(weakGone.attribute == nil)
        #expect(weakGone.wrappedValue == nil)
        #expect(weakKept.attribute == kept)
        #expect(weakKept.wrappedValue == 1)
        #expect(WeakAttribute<Int>().attribute == nil)
    }

    @Test
    func offsetAttributesGoWithTheSubgraphTheyWereCreatedIn() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let doomed = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 3, second: Token())) }
        let part = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        #expect(part.value == 3)

        doomed.invalidate()
        #expect(AnyWeakAttribute(part.identifier).attribute == nil)
        #expect(whole.value.first == 3)
    }

    @Test
    func anIndirectAttributeFallsBackWhenItsSourceIsDestroyed() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let indirect = live.apply { IndirectAttribute(source: Attribute(value: 7)) }
        indirect.source = doomed.apply { Attribute(value: 41) }
        #expect(indirect.value == 41)

        doomed.invalidate()
        #expect(indirect.value == 7)
    }

    // The dependency's rule runs inside the read; what it invalidates must outlast the read.
    @Test(arguments: [true, false])
    func aDependencyThatInvalidatesWhatIsBeingRead(invalidatesSource: Bool) {
        let live = makeSubgraph()
        let sourceSubgraph = makeSubgraph()
        let indirectSubgraph = makeSubgraph()
        defer { withExtendedLifetime((live, sourceSubgraph, indirectSubgraph)) {} }
        let log = Log()
        let source = makeProbe(in: sourceSubgraph, Probe(log: log))
        let indirect = indirectSubgraph.apply { IndirectAttribute(source: source) }
        indirect.dependency = live.apply {
            Attribute(Reading {
                (invalidatesSource ? sourceSubgraph : indirectSubgraph).invalidate()
                return 0
            }).identifier
        }
        #expect(indirect.value.number == 42)
        #expect(log.destroys == 0)
        // What waited for the read is destroyed when a later use ends.
        sourceSubgraph.invalidate()
        makeSubgraph().invalidate()
        #expect(log.destroys == 1)
    }

    // What the dependency's rule invalidated is destroyed before the source is read, not while its value is handed out.
    @Test
    func aValueReadThroughADependencyIsNotTakenAway() {
        let live = makeSubgraph()
        let sourceSubgraph = makeSubgraph()
        let other = makeSubgraph()
        defer { withExtendedLifetime((live, sourceSubgraph, other)) {} }
        let source = makeProbe(in: sourceSubgraph, Probe(log: Log()))
        _ = makeProbe(in: other, Probe(log: Log(), onDestroy: { source.invalidateValue() }))
        let indirect = live.apply { IndirectAttribute(source: source) }
        indirect.dependency = live.apply {
            Attribute(Reading {
                other.invalidate()
                return 0
            }).identifier
        }
        #expect(indirect.value.number == 42)
    }

    @Test
    func aDependencyKeepsASourceReadThroughADestroyedOffset() {
        let live = makeSubgraph()
        let offsetSubgraph = makeSubgraph()
        let sourceSubgraph = makeSubgraph()
        defer { withExtendedLifetime((live, offsetSubgraph, sourceSubgraph)) {} }
        let source = sourceSubgraph.apply { Attribute(Reading { 5 }) }
        let offset = offsetSubgraph.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let indirect = live.apply { IndirectAttribute(source: offset) }
        offsetSubgraph.invalidate()
        indirect.dependency = live.apply {
            Attribute(Reading {
                sourceSubgraph.invalidate()
                return 0
            }).identifier
        }
        #expect(indirect.value == 5)
    }

    @Test
    func anIndirectAttributeOverADestroyedOffsetPassesTheTypeCheck() {
        let live = makeSubgraph()
        let offsetSubgraph = makeSubgraph()
        defer { withExtendedLifetime((live, offsetSubgraph)) {} }
        let source = live.apply { Attribute(value: 5) }
        let offset = offsetSubgraph.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let indirect = live.apply { IndirectAttribute(source: offset) }
        offsetSubgraph.invalidate()
        #expect(indirect.value == 5)
        Attribute<Int>(identifier: indirect.identifier).validate()
    }

    @Test
    func anOffsetOverADestroyedOffsetHasTheSubgraphOfItsSource() {
        let live = makeSubgraph()
        let offsetSubgraph = makeSubgraph()
        defer { withExtendedLifetime((live, offsetSubgraph)) {} }
        let source = live.apply { Attribute(value: 5) }
        let offset = offsetSubgraph.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let outer = live.apply { offset.unsafeOffset(at: 0, as: Int.self) }
        offsetSubgraph.invalidate()
        #expect(outer.identifier.subgraphOrNil === live)
    }

    // destroy() runs as the use of the read ends and takes the new value away.
    @Test
    func aValueTakenAsItsReadEndsIsEvaluatedAgain() {
        let live = makeSubgraph()
        let other = makeSubgraph()
        defer { withExtendedLifetime((live, other)) {} }
        var rule: Attribute<Int>?
        var runs = 0
        _ = makeProbe(in: other, Probe(log: Log(), onDestroy: { rule?.invalidateValue() }))
        let attribute = live.apply {
            Attribute(Reading {
                runs += 1
                other.invalidate()
                return 42
            })
        }
        rule = attribute
        #expect(attribute.value == 42)
        #expect(runs == 2)
    }

    // The dependency attaches a source destroyed without a value only while the part is being set.
    @Test
    func settingAPartOfASourceDestroyedWithoutAValueIsRefused() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let gone = doomed.apply { Attribute(Reading { 1 }) }
        doomed.invalidate()
        let indirect = live.apply { IndirectAttribute(source: Attribute(value: 1)) }
        indirect.dependency = live.apply {
            Attribute(Reading {
                indirect.source = gone
                return 0
            }).identifier
        }
        #expect(!indirect.attribute.setValue(5))
    }

    // destroy() of the replaced child changes an input of the rule: the read returns, and the next one brings it in.
    @Test
    func anInputChangedByDestroyIsLeftForTheNextRead() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let count = live.apply { Attribute(value: 0) }
        var child: Subgraph?
        var runs = 0
        var destroys = 0
        let rule = live.apply {
            Attribute(Reading {
                runs += 1
                // Bounded, so that a failure does not hang.
                if runs < 5 {
                    child?.invalidate()
                    let next = makeSubgraph()
                    child = next
                    next.apply {
                        _ = Attribute(Probe(log: Log(), onDestroy: {
                            destroys += 1
                            count.value = destroys
                        }))
                    }
                }
                return count.value
            })
        }
        #expect(rule.value == 0)
        count.value = 10
        #expect(rule.value == 10)
        #expect(runs == 2)
        #expect(rule.value == 1)
        #expect(runs == 3)
    }

    @Test
    func prefetchingWhatCannotBeReadDoesNothing() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let gone = doomed.apply { Attribute(Reading { 1 }) }
        doomed.invalidate()
        gone.prefetchValue()

        var runs = 0
        let source = live.apply { Attribute(value: 1) }
        let rule = live.apply {
            Attribute(Reading {
                runs += 1
                return source.value
            })
        }
        rule.prefetchValue()
        #expect(runs == 1)
        source.value = 2
        rule.prefetchValue()
        #expect(runs == 2)
    }

    @Test
    func destructionThatCascadesIntoTheHandlersGraphGoesThroughIt() {
        let handled = makeSubgraph()
        let otherGraph = Graph()
        let unhandled = Subgraph(graph: otherGraph)
        defer { withExtendedLifetime((handled, unhandled)) {} }
        var inHandler = false
        var destroyedInHandler: [Bool] = []
        _ = makeProbe(in: handled, Probe(log: Log(), onDestroy: { destroyedInHandler.append(inHandler) }))
        _ = makeProbe(in: unhandled, Probe(log: Log(), onDestroy: { handled.invalidate() }))
        graph.withMainThreadHandler({ run in
            inHandler = true
            run()
            inHandler = false
        }) {
            unhandled.invalidate()
        }
        #expect(destroyedInHandler == [true])
    }

    @Test
    func aDeinitializerRunningDuringAnAssignmentIsDeferred() {
        let subgraph = makeSubgraph()
        defer { withExtendedLifetime(subgraph) {} }
        let log = Log()
        _ = makeProbe(in: subgraph, Probe(log: log))
        var destroysDuringAssignment = -1
        let whole = subgraph.apply {
            Attribute(value: Pair(first: 0, second: Token(onDeinit: {
                subgraph.invalidate()
                destroysDuringAssignment = log.destroys
            })))
        }
        let part = subgraph.apply { whole.unsafeOffset(at: MemoryLayout<Pair>.offset(of: \.second)!, as: Token.self) }
        #expect(part.setValue(Token(8)))
        #expect(destroysDuringAssignment == 0)
        #expect(log.destroys == 1)
    }

    @Test
    func theInvalidationCallbackStillFindsTheAttribute() {
        let subgraph = makeSubgraph()
        let attribute = makeProbe(in: subgraph, Probe(log: Log(), onValueDeinit: { subgraph.invalidate() }))
        var found: [Bool] = []
        graph.onInvalidation { found.append(AnyWeakAttribute($0).attribute != nil) }
        attribute.invalidateValue()
        #expect(found == [true])
        #expect(AnyWeakAttribute(attribute.identifier).attribute == nil)
    }

    // A rule on another thread keeps everything alive until it ends.
    @Test
    func anEvaluationStartedDuringDestructionDefersTheRest() throws {
        let doomed = makeSubgraph()
        let live = makeSubgraph()
        defer { withExtendedLifetime((doomed, live)) {} }
        let log = Log()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let blocker = live.apply {
            Attribute(Reading {
                started.signal()
                release.wait()
                return 0
            })
        }
        _ = makeProbe(in: doomed, Probe(log: log, onDestroy: {
            Thread {
                _ = blocker.value
                finished.signal()
            }.start()
            started.wait()
        }))
        doomed.invalidate()
        // Without it no thread was started and the wait below would never return.
        try #require(log.destroys == 1)
        #expect(log.value != nil)

        #expect(log.body != nil)

        release.signal()
        finished.wait()
        #expect(log.body == nil && log.value != nil)
        #expect(log.destroys == 1)
        graph.invalidate()
        #expect(log.value == nil)
    }

    @Test
    func attributesCreatedForAnInvalidatedSubgraphAreDestroyed() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let doomed = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        doomed.invalidate()
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        let part = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }

        #expect(live.apply { Attribute(Reading { 1 }).value } == 1)
        #expect(log.destroys == 1)
        #expect(log.body == nil && log.value != nil)
        #expect(AnyWeakAttribute(part.identifier).attribute == nil)
        // Still alive here, so it was not its release that destroyed them.
        #expect(!doomed.isValid)
        graph.invalidate()
        #expect(log.value == nil)
    }

    @Test
    func anAttributeCreatedByARuleAfterItInvalidatedItsSubgraphIsDestroyed() {
        let doomed = makeSubgraph()
        let live = makeSubgraph()
        let log = Log()
        let rule = doomed.apply {
            Attribute(Reading {
                doomed.invalidate()
                _ = makeProbe(in: doomed, Probe(log: log))
                return 1
            })
        }
        #expect(rule.value == 1)
        #expect(live.apply { Attribute(Reading { 1 }).value } == 1)
        #expect(log.destroys == 1)
        #expect(!doomed.isValid)
    }

    @Test
    func aReleasedSubgraphIsForgottenByWhatWaitsToBeDestroyed() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let graph = graph
        var forgotten = false
        let rule = live.apply {
            Attribute(Reading {
                var attribute: Attribute<Int>
                do {
                    let released = Subgraph(graph: graph)
                    attribute = released.apply { Attribute(value: 1) }
                }
                forgotten = attribute.identifier.subgraphOrNil == nil
                return 0
            })
        }
        #expect(rule.value == 0)
        #expect(forgotten)
    }

    @Test
    func anOffsetMadeByARuleThatReleasedItsSubgraphIsDestroyed() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        var owner: Subgraph? = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var part: Attribute<Int>?
        let rule = owner!.apply {
            Attribute(Reading {
                owner = nil
                part = whole.unsafeOffset(at: 0, as: Int.self)
                return 0
            })
        }
        #expect(rule.value == 0)
        #expect(live.apply { Attribute(Reading { 1 }).value } == 1)
        #expect(AnyWeakAttribute(part!.identifier).attribute == nil)
    }

    // destroy() of what the read's own destruction round destroys invalidates what is being read.
    @Test
    func aCascadeKeepsTheValueBeingReturned() {
        let read = makeSubgraph()
        defer { withExtendedLifetime(read) {} }
        let other = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: other, Probe(log: Log(), onDestroy: { read.invalidate() }))
        let attribute = read.apply { Attribute(Probe(log: log, onUpdate: { other.invalidate() })) }
        #expect(attribute.value.number == 42)
        #expect(log.destroys == 0 && log.value != nil)
    }

    @Test
    func aCascadeKeepsTheValueReadThroughAnIndirectAttribute() {
        let live = makeSubgraph()
        let read = makeSubgraph()
        let other = makeSubgraph()
        defer { withExtendedLifetime((live, read, other)) {} }
        let log = Log()
        let source = makeProbe(in: read, Probe(log: log))
        _ = makeProbe(in: other, Probe(log: Log(), onDestroy: { read.invalidate() }))
        let indirect = live.apply { IndirectAttribute(source: source) }
        indirect.dependency = live.apply {
            Attribute(Reading {
                other.invalidate()
                return 0
            }).identifier
        }
        #expect(indirect.value.number == 42)
        #expect(log.destroys == 0 && log.value != nil)
    }

    @Test
    func aDestroyedRuleIsNotEvaluatedAgain() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let source = live.apply { Attribute(value: 1) }
        let unread = doomed.apply { Attribute(Reading { 7 }) }
        var newer: Attribute<Token>?
        var stale: Attribute<Int>?
        var seen: [Int?] = []
        _ = makeProbe(in: doomed, Probe(log: Log(), onDestroy: {
            // `unread` is destroyed after this, the two others were destroyed before it.
            seen = [unread.value, stale!.value, WeakAttribute(newer!).wrappedValue?.number]
        }))
        var updates = 0
        newer = makeProbe(in: doomed, Probe(log: Log(), onUpdate: { updates += 1 }))
        stale = doomed.apply { Attribute(Reading { source.value }) }
        #expect(stale!.value == 1)
        source.value = 2
        newer!.invalidateValue()

        doomed.invalidate()
        #expect(seen == [7, 1, nil])
        #expect(updates == 1)
    }

    @Test
    func anOffsetMadeByARuleLivesAsLongAsTheRule() {
        let live = makeSubgraph()
        let reader = makeSubgraph()
        defer { withExtendedLifetime((live, reader)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 3, second: Token())) }
        var part: Attribute<Int>?
        let rule = live.apply {
            Attribute(Reading {
                part = part ?? whole.unsafeOffset(at: 0, as: Int.self)
                return part!.value
            })
        }
        #expect(reader.apply { rule.value } == 3)
        reader.invalidate()
        // A strong read of a destroyed attribute still gives its last value.
        #expect(AnyWeakAttribute(part!.identifier).attribute != nil)
        rule.invalidateValue()
        #expect(rule.value == 3)
    }

    @Test
    func aWeakOffsetOfADestroyedSourceIsNil() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let doomed = makeSubgraph()
        let whole = doomed.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let part = live.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        let weakPart = WeakAttribute(part)
        #expect(weakPart.wrappedValue == 1)

        doomed.invalidate()
        #expect(weakPart.attribute == nil)
        #expect(weakPart.wrappedValue == nil)
        #expect(!part.setValue(2))
    }

    @Test
    func destructionRunsThroughTheMainThreadHandlerOfItsGraph() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let input = live.apply { Attribute(value: 1) }
        let caller = pthread_self()
        var onCaller: [Bool] = []
        let record = { onCaller.append(pthread_equal(pthread_self(), caller) != 0) }
        _ = makeProbe(in: doomed, Probe(
            log: Log(),
            held: Token(onDeinit: record),
            onDestroy: {
                _ = input.value
                record()
            },
            onValueDeinit: record
        ))
        let rule = live.apply { Attribute(Reading { doomed.invalidate(); return 1 }) }
        var handled = 0
        graph.withMainThreadHandler({ run in
            handled += 1
            // Needs the attribute lock, so it must not be held here.
            _ = input.value
            runOnAnotherThread(run)
        }) {
            _ = rule.value
        }
        #expect(onCaller == [false, false])
        // Once for the rule and once for the destruction.
        #expect(handled == 2)

        let other = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: other, Probe(log: log))
        Graph().withMainThreadHandler({ run in
            handled += 1
            run()
        }) {
            other.invalidate()
        }
        #expect(log.destroys == 1)
        #expect(handled == 2)

        // A callback inside destroy() ends a use of its own, which must not enter the handler again.
        let last = makeSubgraph()
        _ = makeProbe(in: last, Probe(log: log, onDestroy: { live.forEach(flagged) { _ in } }))
        graph.withMainThreadHandler({ run in
            handled += 1
            run()
        }) {
            last.invalidate()
        }
        #expect(log.destroys == 2)
        #expect(handled == 3)

        // The first probe's value was kept, and goes with the graph.
        graph.withMainThreadHandler({ run in
            handled += 1
            runOnAnotherThread(run)
        }) {
            graph.invalidate()
        }
        #expect(onCaller == [false, false, false])
    }

    @Test
    func theUpdateBlockIsReleasedWithTheAttribute() {
        let subgraph = makeSubgraph()
        weak var held: Token?
        var values: [Int] = []
        do {
            let token = Token(3)
            held = token
            let reading = Reading { 3 }
            let attribute = subgraph.apply {
                withUnsafePointer(to: reading) { body in
                    Attribute<Int>(body: body, value: nil) {
                        let update = Reading._update
                        return { body, attribute in
                            _ = token.number
                            update(body, attribute)
                        }
                    }
                }
            }
            values.append(attribute.value)
        }
        #expect(values == [3])
        #expect(held != nil)

        subgraph.invalidate()
        #expect(held == nil)
    }

    #if os(Linux) || os(macOS)
    @Test
    func aStrongReadOfARuleDestroyedWithoutAValueAbortsAfterwards() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            // A subgraph does not keep its graph alive.
            let graph = Graph()
            withExtendedLifetime(graph) {
                let doomed = Subgraph(graph: graph)
                let unread = doomed.apply { Attribute(Reading { 1 }) }
                doomed.invalidate()
                // The value has to be used, or nothing loads it.
                fputs("\(unread.value)", stderr)
            }
        }
    }
    #endif

    @Test
    func aStrongReadOfADestroyedAttributeGivesItsLastValue() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let gone = doomed.apply { Attribute(value: 5) }
        let reader = live.apply { Attribute(Reading { gone.value }) }
        #expect(reader.value == 5)
        doomed.invalidate()
        reader.invalidateValue()
        #expect(reader.value == 5)
        #expect(gone.changedValue() == (5, false))
    }

    @Test
    func aDestroyedRuleKeepsItsLastValueAndDoesNotRunAgain() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let source = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var runs = 0
        let rule = doomed.apply {
            Attribute(Reading {
                runs += 1
                return source.value.first
            })
        }
        let pair = doomed.apply { Attribute(value: Pair(first: 7, second: Token())) }
        let part = live.apply { pair.unsafeOffset(at: 0, as: Int.self) }
        #expect(rule.value == 1)
        source.value = Pair(first: 2, second: Token())
        doomed.invalidate()
        #expect(rule.value == 1)
        #expect(runs == 1)
        #expect(part.value == 7)
        #expect(AnyWeakAttribute(rule.identifier).attribute == nil)
    }

    @Test
    func aKeptValueIsReleasedWithItsGraph() {
        weak var held: Token?
        do {
            let graph = Graph()
            let subgraph = Subgraph(graph: graph)
            withExtendedLifetime((graph, subgraph)) {
                let token = Token()
                held = token
                _ = subgraph.apply { Attribute(value: token) }
                subgraph.invalidate()
            }
            #expect(held != nil)
        }
        #expect(held == nil)
    }

    @Test
    func aMemberReadThroughALiveAndADestroyedOffsetStaysAnInput() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let kept = live.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        let gone = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        let parts = Parts([kept, gone])
        let rule = live.apply { Attribute(Reading { parts.attributes.reduce(0) { $0 + $1.value } }) }
        #expect(rule.value == 2)
        parts.attributes = [kept]
        doomed.invalidate()
        whole.value = Pair(first: 5, second: Token())
        #expect(rule.value == 5)
    }

    @Test
    func aDestroyedOffsetOrIndirectAttributeReadsItsLiveSource() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let part = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        let indirect = doomed.apply { IndirectAttribute(source: part) }
        var changes: [Bool] = []
        let reader = live.apply {
            Attribute(Reading {
                let (value, changed) = part.changedValue()
                changes.append(changed)
                return value
            })
        }
        #expect(reader.value == 1)
        doomed.invalidate()
        reader.invalidateValue()
        #expect(reader.value == 1)
        whole.value = Pair(first: 2, second: Token())
        #expect(reader.value == 2)
        #expect(changes == [true, false, true])
        #expect(indirect.value == 2)
        #expect(AnyWeakAttribute(part.identifier).attribute == nil)
    }

    @Test
    func offsetAndIndirectAttributesReadThroughADestroyedOffset() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let gone = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        let before = live.apply { gone.unsafeOffset(at: 0, as: Int.self) }
        let indirect = live.apply { IndirectAttribute(source: gone) }
        let rule = live.apply { Attribute(Reading { before.value + indirect.value }) }
        #expect(rule.value == 2)
        doomed.invalidate()
        let after = live.apply { gone.unsafeOffset(at: 0, as: Int.self) }
        whole.value = Pair(first: 2, second: Token())
        #expect(rule.value == 4)
        #expect(after.value == 2)
    }

    @Test
    func aDestroyedOffsetStillNamesTheMemberToExclude() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let part = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        var changes: [Bool] = []
        let rule = live.apply {
            Attribute(Reading {
                changes.append(Graph.anyInputsChanged(excluding: [part.identifier]))
                return part.value
            })
        }
        #expect(rule.value == 1)
        doomed.invalidate()
        whole.value = Pair(first: 2, second: Token())
        #expect(rule.value == 2)
        #expect(changes.last == false)
    }

    @Test
    func aValueKeptAfterItsGraphWasInvalidatedIsReleasedWithTheGraph() {
        weak var held: Token?
        do {
            let graph = Graph()
            let subgraph = Subgraph(graph: graph)
            withExtendedLifetime((graph, subgraph)) {
                graph.invalidate()
                let token = Token()
                held = token
                _ = subgraph.apply { Attribute(value: token) }
                // The end of an evaluation destroys what was created in the invalidated subgraph.
                let other = makeSubgraph()
                _ = other.apply { Attribute(Reading { 1 }).value }
            }
            #expect(held != nil)
        }
        #expect(held == nil)
    }

    @Test
    func anIndirectAttributeRefusesASourceThatReadsItThroughADestroyedOffset() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let source = live.apply { Attribute(value: 1) }
        let indirect = live.apply { IndirectAttribute(source: source) }
        let gone = doomed.apply { indirect.attribute.unsafeOffset(at: 0, as: Int.self) }
        doomed.invalidate()
        indirect.source = gone
        #expect(indirect.source.identifier == source.identifier)
        source.value = 2
        #expect(indirect.value == 2)
    }

    @Test
    func retargetingAnIndirectAttributeThatReadsThroughADestroyedOffsetReachesItsReaders() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let source = live.apply { Attribute(value: 1) }
        let other = live.apply { Attribute(value: 5) }
        let gone = doomed.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let indirect = live.apply { IndirectAttribute(source: gone) }
        let reader = live.apply { Attribute(Reading { indirect.value }) }
        doomed.invalidate()
        #expect(reader.value == 1)
        indirect.source = other
        #expect(reader.value == 5)
    }

    @Test
    func aReaderOfADestroyedIndirectAttributeStillHearsItsSource() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let source = live.apply { Attribute(value: 1) }
        let indirect = doomed.apply { IndirectAttribute(source: source) }
        let reader = live.apply { Attribute(Reading { indirect.value }) }
        let both = live.apply { Attribute(Reading { source.value + indirect.value }) }
        var runs = 0
        let added = live.apply {
            Attribute(Reading {
                runs += 1
                return 0
            })
        }
        _ = added.value
        added.addInput(indirect.identifier, token: 0)
        _ = added.value
        #expect(reader.value == 1)
        #expect(both.value == 2)
        let before = runs
        doomed.invalidate()
        source.value = 2
        #expect(reader.value == 2)
        #expect(both.value == 4)
        _ = added.value
        #expect(runs == before + 1)
    }

    @Test
    func aPartThroughADestroyedOffsetCanBeSetAndKnowsItsGraph() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let gone = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        let part = live.apply { gone.unsafeOffset(at: 0, as: Int.self) }
        doomed.invalidate()
        #expect(part.hasValue)
        #expect(part.valueState.contains(.valueExists))
        #expect(part.graph === graph)
        #expect(part.setValue(9))
        #expect(whole.value.first == 9)
        #expect(part.value == 9)
    }

    @Test
    func invalidatingThroughADestroyedOffsetRunsTheSourceAgain() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        var runs = 0
        let source = live.apply {
            Attribute(Reading {
                runs += 1
                return runs
            })
        }
        let gone = doomed.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let part = live.apply { gone.unsafeOffset(at: 0, as: Int.self) }
        #expect(part.value == 1)
        doomed.invalidate()
        part.invalidateValue()
        #expect(part.value == 2)
    }

    @Test
    func aPartOfAKeptValueHasAValueAndCannotBeSet() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let kept = doomed.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let gone = doomed.apply { kept.unsafeOffset(at: 0, as: Int.self) }
        let part = live.apply { gone.unsafeOffset(at: 0, as: Int.self) }
        doomed.invalidate()
        #expect(part.hasValue)
        #expect(part.valueState.contains(.valueExists))
        #expect(part.graph === graph)
        #expect(!part.setValue(9))
        #expect(part.value == 1)
        #expect(!kept.hasValue)
    }

    @Test
    func settingAnIndirectAttributeLetsItsDependencyReplaceADestroyedSource() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let target = live.apply { Attribute(value: 1) }
        let unread = doomed.apply { Attribute(Reading { 7 }) }
        let indirect = live.apply { IndirectAttribute(source: unread) }
        indirect.dependency = live.apply {
            Attribute(Reading {
                indirect.source = target
                return 0
            }).identifier
        }
        doomed.invalidate()
        #expect(indirect.attribute.setValue(9))
        #expect(target.value == 9)
    }

    @Test
    func anIndirectAttributeWhoseOriginalSourceReadsItDoesNotFallBack() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let source = live.apply { Attribute(value: 1) }
        let other = live.apply { IndirectAttribute(source: source) }
        let indirect = live.apply { IndirectAttribute(source: other.attribute) }
        indirect.source = doomed.apply { Attribute(value: 41) }
        other.source = indirect.attribute
        #expect(other.value == 41)
        doomed.invalidate()
        #expect(indirect.value == 41)
        #expect(other.value == 41)
    }

    // What containers do: a rule makes a child subgraph and builds in it.
    @Test
    func whatARuleBuildsInAnAppliedSubgraphGoesWithIt() {
        let live = makeSubgraph()
        let child = makeSubgraph()
        defer { withExtendedLifetime((live, child)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var made: [AnyWeakAttribute] = []
        let container = live.apply {
            Attribute(Reading {
                child.apply {
                    made.append(AnyWeakAttribute(whole.unsafeOffset(at: 0, as: Int.self).identifier))
                    made.append(AnyWeakAttribute(IndirectAttribute(source: whole).identifier))
                    made.append(AnyWeakAttribute(Attribute(value: 2).identifier))
                }
                return 0
            })
        }
        #expect(container.value == 0)
        #expect(made.map { $0.attribute != nil } == [true, true, true])

        child.invalidate()
        #expect(made.map { $0.attribute != nil } == [false, false, false])
    }

    @Test
    func whatADoomedRuleBuildsInALiveSubgraphSurvivesIt() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let doomed = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var made: [AnyWeakAttribute] = []
        let rule = doomed.apply {
            Attribute(Reading {
                live.apply {
                    made.append(AnyWeakAttribute(whole.unsafeOffset(at: 0, as: Int.self).identifier))
                    made.append(AnyWeakAttribute(IndirectAttribute(source: whole).identifier))
                    made.append(AnyWeakAttribute(Attribute(value: 2).identifier))
                }
                return 0
            })
        }
        #expect(rule.value == 0)

        doomed.invalidate()
        #expect(made.map { $0.attribute != nil } == [true, true, true])
    }

    // A shared frame of a matched geometry effect: the first view makes it, in the scope's subgraph, for all of them.
    @Test(arguments: [true, false])
    func whatARuleBuildsInTheAppliedCurrentSubgraphSurvivesTheRule(nested: Bool) {
        let scope = makeSubgraph()
        let other = makeSubgraph()
        defer { withExtendedLifetime(other) {} }
        let child = makeSubgraph()
        var frame: Attribute<Int>?
        let rule = child.apply {
            Attribute(Reading {
                if nested {
                    other.apply { scope.apply { frame = Attribute(value: 3) } }
                } else {
                    scope.apply { frame = Attribute(value: 3) }
                }
                return 0
            })
        }
        #expect(scope.apply { rule.value } == 0)

        child.invalidate()
        #expect(AnyWeakAttribute(frame!.identifier).attribute != nil)
        #expect(frame!.value == 3)
        scope.invalidate()
        #expect(AnyWeakAttribute(frame!.identifier).attribute == nil)
    }

    @Test
    func anApplyLeavesTheRuleTheOwnerOfWhatFollows() {
        let live = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let doomed = makeSubgraph()
        var cached: Attribute<Int>?
        let rule = doomed.apply {
            Attribute(Reading {
                live.apply {}
                cached = Attribute(value: 3)
                return 0
            })
        }
        #expect(live.apply { rule.value } == 0)

        doomed.invalidate()
        #expect(AnyWeakAttribute(cached!.identifier).attribute == nil)
    }

    @Test
    func aSurvivorOfADeallocatedSubgraphReportsItsOwner() {
        let owner = makeSubgraph()
        var cached: Attribute<Int>?
        do {
            let reader = makeSubgraph()
            defer { withExtendedLifetime(reader) {} }
            let rule = owner.apply {
                Attribute(Reading {
                    cached = Attribute(value: 3)
                    return 0
                })
            }
            #expect(reader.apply { rule.value } == 0)
            #expect(cached!.subgraph === reader)
        }
        #expect(AnyWeakAttribute(cached!.identifier).attribute != nil)
        #expect(cached!.value == 3)
        #expect(cached!.subgraph === owner)
    }

    @Test
    func whatARuleCachesLivesAsLongAsTheRule() {
        let live = makeSubgraph()
        let reader = makeSubgraph()
        defer { withExtendedLifetime(live) {} }
        let whole = live.apply { Attribute(value: Pair(first: 3, second: Token())) }
        var value: Attribute<Int>?
        var inner: Attribute<Int>?
        var part: Attribute<Int>?
        let rule = live.apply {
            Attribute(Reading {
                value = Attribute(value: 4)
                inner = Attribute(Reading {
                    part = whole.unsafeOffset(at: 0, as: Int.self)
                    return 5
                })
                return 0
            })
        }
        #expect(reader.apply { rule.value } == 0)
        #expect(reader.apply { inner!.value } == 5)

        reader.invalidate()
        let cached = [value!.identifier, inner!.identifier, part!.identifier]
        #expect(cached.map { AnyWeakAttribute($0).attribute != nil } == [true, true, true])
        #expect(value!.value == 4)
        #expect(inner!.value == 5)
        #expect(part!.value == 3)
    }

    // The nested evaluation must not leave the applied subgraph taken for the one the outer rule started in.
    @Test
    func aRuleReadInAnAppliedSubgraphLeavesItTheOwnerOfWhatFollows() {
        let live = makeSubgraph()
        let child = makeSubgraph()
        defer { withExtendedLifetime((live, child)) {} }
        let constant = live.apply { Attribute(Reading { 1 }) }
        var made: Attribute<Int>?
        let rule = live.apply {
            Attribute(Reading {
                child.apply {
                    _ = constant.value
                    made = Attribute(value: 2)
                }
                return 0
            })
        }
        #expect(child.apply { rule.value } == 0)

        child.invalidate()
        #expect(AnyWeakAttribute(made!.identifier).attribute == nil)
    }

    @Test(arguments: [true, false])
    func ownershipFollowsTheRuleRunThroughAHandler(onAnotherThread: Bool) {
        let live = makeSubgraph()
        let other = makeSubgraph()
        let child = makeSubgraph()
        defer { withExtendedLifetime((live, other, child)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var cached: Attribute<Int>?
        var built: AnyWeakAttribute?
        let rule = live.apply {
            Attribute(Reading {
                cached = whole.unsafeOffset(at: 0, as: Int.self)
                built = child.apply { AnyWeakAttribute(Attribute(value: 2).identifier) }
                return 0
            })
        }
        graph.withMainThreadHandler({ run in
            guard onAnotherThread else {
                // The handler's own apply is not one of the rule.
                other.apply { run() }
                return
            }
            runOnAnotherThread(run)
        }) {
            #expect(rule.value == 0)
        }
        other.invalidate()
        child.invalidate()
        #expect(AnyWeakAttribute(cached!.identifier).attribute != nil)
        #expect(cached!.value == 1)
        #expect(built!.attribute == nil)
    }

    // A handler may hop to a thread that is partway through another rule, which has to keep its owner afterwards.
    @Test
    func aRuleThatRunsAnotherRulesBodyKeepsItsOwner() {
        let live = makeSubgraph()
        let reader = makeSubgraph()
        defer { withExtendedLifetime((live, reader)) {} }
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let handled = live.apply { Attribute(Reading { 2 }) }
        let posted = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        var job: (() -> Void)?
        var part: Attribute<Int>?
        let host = live.apply {
            Attribute(Reading {
                posted.wait()
                job!()
                job = nil
                done.signal()
                part = whole.unsafeOffset(at: 0, as: Int.self)
                return 0
            })
        }
        Thread {
            _ = reader.apply { host.value }
            finished.signal()
        }.start()
        graph.withMainThreadHandler({ run in
            withoutActuallyEscaping(run) { run in
                job = run
                posted.signal()
                done.wait()
            }
        }) {
            #expect(handled.value == 2)
        }
        finished.wait()
        reader.invalidate()
        #expect(AnyWeakAttribute(part!.identifier).attribute != nil)
    }

    @Test
    func aHandlerThatUsesTheGraphFirstIsEnteredOnce() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        var entered = 0
        var destroysBeforeTheBody: Int?
        graph.withMainThreadHandler({ run in
            entered += 1
            // Ends a use of its own. Bounded, so that a failure does not overflow the stack.
            if entered == 1 {
                live.forEach(flagged) { _ in }
                destroysBeforeTheBody = log.destroys
            }
            run()
        }) {
            doomed.invalidate()
        }
        #expect(entered == 1)
        #expect(destroysBeforeTheBody == 0)
        #expect(log.destroys == 1)
    }

    @Test
    func aHandlerThatDoesNotRunTheBodyLeavesTheRestToALaterUse() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        graph.withMainThreadHandler({ _ in }) {
            doomed.invalidate()
        }
        #expect(log.destroys == 0)
        live.forEach(flagged) { _ in }
        #expect(log.destroys == 1)
    }

    // Never evaluated, so there is no value a strong read of it could give.
    @Test
    func aDestroyedDependencyIsSkipped() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        defer { withExtendedLifetime((live, doomed)) {} }
        let indirect = live.apply { IndirectAttribute(source: Attribute(value: 7)) }
        indirect.dependency = doomed.apply { Attribute(Reading { 0 }).identifier }
        doomed.invalidate()
        #expect(indirect.value == 7)
    }

    #if os(Linux) || os(macOS)
    @Test
    func aStrongReadOfARuleDestroyedWithoutAValueAborts() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            withExtendedLifetime(graph) {
                let doomed = Subgraph(graph: graph)
                var newer: Attribute<Int>?
                // The value has to be used, or nothing loads it.
                _ = makeProbe(in: doomed, Probe(log: Log(), onDestroy: { fputs("\(newer!.value)", stderr) }))
                newer = doomed.apply { Attribute(Reading { 1 }) }
                doomed.invalidate()
            }
        }
    }
    #endif
}
