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
        #expect(outer.identifier.subgraph2 === live)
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
}
