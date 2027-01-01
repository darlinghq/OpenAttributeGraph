//
//  UpdateCancellationTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs: [String: Int] = [:]
    var seen: [String] = []

    func run(_ label: String) -> Int {
        runs[label, default: 0] += 1
        return runs[label]!
    }
}

/// A stateful rule whose body is a closure that gets the number of the run, from 1.
private struct Step: StatefulRule {
    typealias Value = Int

    let label: String
    let log: Log
    let body: (Step, Int) -> Void

    mutating func updateValue() {
        body(self, log.run(label))
    }

    func store(_ new: Int) { value = new }
}

private func rule(_ log: Log, _ label: String, _ body: @escaping (Step, Int) -> Void) -> Attribute<Int> {
    Attribute(Step(label: label, log: log, body: body))
}

/// Stores 100 plus its input, and then cancels in the runs that `cancels` names.
private func canceller(
    _ log: Log,
    _ label: String,
    _ input: Attribute<Int>,
    cancels: @escaping (Int) -> Bool = { $0 == 2 }
) -> Attribute<Int> {
    rule(log, label) { step, n in
        log.seen.append("\(label) starts \(__OAGGraphUpdateWasCancelled())")
        step.store(100 + input.value)
        if cancels(n) { __OAGGraphCancelUpdate() }
    }
}

private func isDirty(_ attribute: Attribute<Int>) -> Bool {
    attribute.valueState.contains(.dirty)
}

/// An external attribute that reads nothing, and cancels in its first run.
private struct CancellingBody: _AttributeBody {
    let log: Log
    var cancels = 1

    static func _update(_ body: UnsafeMutableRawPointer, attribute _: AnyAttribute) {
        let this = body.assumingMemoryBound(to: CancellingBody.self).pointee
        let n = this.log.run("external")
        withUnsafePointer(to: n) { Graph.setOutputValue($0) }
        if n == this.cancels { __OAGGraphCancelUpdate() }
    }
}

/// A graph and an applied subgraph.
private func scene(_ body: (Graph, Subgraph, Log) -> Void) {
    let graph = Graph()
    let subgraph = Subgraph(graph: graph)
    subgraph.apply { body(graph, subgraph, Log()) }
    withExtendedLifetime((graph, subgraph)) {}
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct UpdateCancellationTests {
    @Test
    func aCancelledRunKeepsItsStoresAndItsNews() {
        scene { _, _, log in
            let before = Attribute(value: 1)
            let after = Attribute(value: 1)
            let asked = Attribute(value: 1)
            let a = rule(log, "a") { step, n in
                let first = before.changedValue()
                step.store(first.value)
                if n == 2 { __OAGGraphCancelUpdate() }
                let second = after.changedValue()
                let any = Graph.anyInputsChanged(excluding: [before.identifier, after.identifier])
                log.seen.append("\(first.changed) \(second.changed) \(any)")
                step.store(first.value + second.value + asked.value)
            }
            #expect(a.value == 3)
            before.value = 2
            after.value = 2
            asked.value = 2
            #expect(a.value == 6)
            #expect(isDirty(a))
            #expect(a.value == 6)
            #expect(!isDirty(a))
            #expect(log.runs["a"] == 3)
            #expect(log.seen == ["true true false", "true true true", "true true true"])
        }
    }

    @Test
    func aFirstRunMayBeCancelled() {
        scene { _, _, log in
            let a = canceller(log, "a", Attribute(value: 1), cancels: { $0 == 1 })
            #expect(a.value == 101)
            #expect(isDirty(a))
            #expect(a.value == 101)
            #expect(!isDirty(a))
            #expect(log.runs["a"] == 2)
            #expect(log.seen == ["a starts false", "a starts false"])
        }
    }

    @Test
    func anInputCancelledInARunningRuleCancelsIt() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            let first = canceller(log, "first", input, cancels: { $0 == 1 })
            let second = canceller(log, "second", input, cancels: { _ in false })
            let outer = rule(log, "outer") { step, _ in
                let sum = first.value
                log.seen.append("outer \(__OAGGraphUpdateWasCancelled())")
                step.store(sum + second.value)
                log.seen.append("outer \(__OAGGraphUpdateWasCancelled())")
            }
            #expect(outer.value == 202)
            #expect(log.seen == ["first starts false", "outer true", "second starts false", "outer true"])
            #expect(isDirty(outer))
            #expect(isDirty(first))
            #expect(!isDirty(second))
        }
    }

    // The latest run did not read the input, so only anyInputsChanged brings it up to date.
    @Test
    func anInputCancelledByAnyInputsChangedCancelsTheRule() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            let inner = canceller(log, "inner", input)
            let trigger = Attribute(value: 1)
            let outer = rule(log, "outer") { step, n in
                let value = trigger.value
                if n == 1 { step.store(value + inner.value) }
                if n == 3 {
                    let changed = Graph.anyInputsChanged(excluding: [])
                    log.seen.append("outer \(changed) \(__OAGGraphUpdateWasCancelled())")
                }
            }
            #expect(outer.value == 102)
            trigger.value = 2
            _ = outer.value
            trigger.value = 3
            inner.identifier.invalidateValue()
            _ = outer.value
            #expect(log.seen.suffix(2) == ["inner starts false", "outer true true"])
            #expect(isDirty(outer))
        }
    }

    @Test
    func aCancelInACallbackCancelsTheRunningRule() {
        scene { _, _, log in
            let other = Attribute(value: 7)
            let a = rule(log, "a") { step, n in
                if n == 1 {
                    AnyRuleContext(attribute: other.identifier).update { __OAGGraphCancelUpdate() }
                    log.seen.append("\(__OAGGraphUpdateWasCancelled())")
                }
                step.store(n)
            }
            #expect(a.value == 1)
            #expect(isDirty(a))
            #expect(log.seen == ["true"])
        }
    }

    @Test
    func aCallbackOutsideAnyRuleIsAnUpdate() {
        scene { _, _, log in
            let a = canceller(log, "a", Attribute(value: 1), cancels: { _ in false })
            #expect(a.value == 101)
            var seen: [Bool] = []
            AnyRuleContext(attribute: a.identifier).update {
                seen.append(__OAGGraphUpdateWasCancelled())
                __OAGGraphCancelUpdate()
                seen.append(__OAGGraphUpdateWasCancelled())
            }
            AnyRuleContext(attribute: a.identifier).update { seen.append(__OAGGraphUpdateWasCancelled()) }
            #expect(seen == [false, true, false])
            #expect(!isDirty(a))
        }
    }

    @Test
    func cancelIfNeededCancelsPastTheDeadline() {
        scene { graph, _, log in
            let input = Attribute(value: 0)
            let a = rule(log, "a") { step, n in
                let base = input.value
                log.seen.append("\(__OAGGraphCancelUpdateIfNeeded()) \(__OAGGraphUpdateWasCancelled())")
                if n == 2 {
                    __OAGGraphCancelUpdate()
                    log.seen.append("\(__OAGGraphCancelUpdateIfNeeded())")
                }
                step.store(base + n)
            }
            #expect(graph.withDeadline(1) { a.value } == 1)
            #expect(isDirty(a))
            #expect(a.value == 2)
            #expect(log.seen == ["true true", "false false", "true"])
        }
    }

    @Test
    func theBodyAsksWhetherItsUpdateWasCancelled() {
        scene { _, _, log in
            let a = rule(log, "a") { step, _ in
                log.seen.append("\(step.updateWasCancelled)")
                __OAGGraphCancelUpdate()
                log.seen.append("\(step.updateWasCancelled)")
                step.store(1)
            }
            #expect(a.value == 1)
            #expect(log.seen == ["false", "true"])
        }
    }

    @Test
    func aMainThreadHandlerOnAnotherThreadCancelsTheRule() {
        scene { graph, _, log in
            let a = canceller(log, "a", Attribute(value: 1), cancels: { $0 == 1 })
            graph.withMainThreadHandler({ work in
                runOnAnotherThread(work)
            }, do: { #expect(a.value == 101) })
            #expect(isDirty(a))
        }
    }

    @Test
    func anotherThreadReadsTheOldOrStoredValueDuringACancelledRun() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            let a = rule(log, "a") { step, n in
                step.store(100 + input.value)
                if n == 2 {
                    __OAGGraphCancelUpdate()
                    let me = AnyAttribute.current!.unsafeCast(to: Int.self)
                    runOnAnotherThread { log.seen.append("\(me.value)") }
                }
            }
            #expect(a.value == 101)
            input.value = 2
            #expect(a.value == 102)
            #expect(log.seen == ["102"])
            #expect(isDirty(a))
        }
    }

    @Test
    func aCancelledRunMayInvalidateItsOwnSubgraph() {
        scene { graph, _, log in
            let doomed = Subgraph(graph: graph)
            let a = doomed.apply {
                rule(log, "a") { step, _ in
                    step.store(1)
                    doomed.invalidate()
                    __OAGGraphCancelUpdate()
                }
            }
            #expect(a.value == 1)
            #expect(log.runs["a"] == 1)
            withExtendedLifetime(doomed) {}
        }
    }

    @Test
    func aSourceMovedInACancelledRunIsStillNews() {
        scene { _, _, log in
            let first = Attribute(value: 1)
            let second = Attribute(value: 2)
            let indirect = IndirectAttribute(source: first)
            let a = rule(log, "a") { step, n in
                log.seen.append("\(indirect.attribute.changedValue().changed)")
                if n == 2 {
                    indirect.source = second
                    log.seen.append("\(indirect.attribute.changedValue().changed)")
                    __OAGGraphCancelUpdate()
                }
                step.store(n)
            }
            #expect(a.value == 1)
            first.value = 3
            #expect(a.value == 2)
            #expect(a.value == 3)
            #expect(log.seen.last == "true")
        }
    }

    @Test(arguments: [0, 1, 2])
    func theCallsAbortOutsideAnUpdate(_ call: Int) async {
        await #expect(processExitsWith: .failure) { [call] in
            switch call {
            case 0: __OAGGraphCancelUpdate()
            case 1: _ = __OAGGraphCancelUpdateIfNeeded()
            default: _ = __OAGGraphUpdateWasCancelled()
            }
        }
    }

    @Test
    func theCallsAbortOnAThreadThatRunsNoUpdate() async {
        await #expect(processExitsWith: .failure) {
            scene { _, _, log in
                let a = rule(log, "a") { step, _ in
                    runOnAnotherThread { __OAGGraphCancelUpdate() }
                    step.store(1)
                }
                _ = a.value
            }
        }
    }

    @Test
    func aCancelledInputKeepsTheRuleFromRunning() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            let first = canceller(log, "first", input)
            let second = canceller(log, "second", input, cancels: { _ in false })
            let outer = rule(log, "outer") { step, _ in step.store(first.value + second.value) }
            #expect(outer.value == 202)
            input.value = 2
            #expect(outer.value == 202)
            #expect(log.runs == ["first": 2, "second": 1, "outer": 1])
            #expect(isDirty(outer) && isDirty(first) && isDirty(second))
            #expect(!outer.valueState.contains(.updating))
            #expect(outer.value == 204)
            #expect(log.runs == ["first": 3, "second": 2, "outer": 2])
        }
    }

    @Test
    func aCancelReachesThroughRulesThatDoNotRun() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            let b = canceller(log, "b", input)
            let x = rule(log, "x") { step, _ in step.store(b.value) }
            let y = rule(log, "y") { step, _ in step.store(x.value) }
            #expect(y.value == 101)
            input.value = 2
            #expect(y.value == 101)
            #expect(log.runs == ["b": 2, "x": 1, "y": 1])
        }
    }

    @Test
    func aCancelInASkippedInputCancelsTheRunningReader() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            let b = canceller(log, "b", input)
            let mid = rule(log, "mid") { step, _ in step.store(b.value) }
            #expect(mid.value == 101)
            input.value = 2
            let outer = rule(log, "outer") { step, _ in
                step.store(mid.value)
                log.seen.append("outer \(__OAGGraphUpdateWasCancelled())")
            }
            #expect(outer.value == 101)
            #expect(log.seen.last == "outer true")
            #expect(log.runs["mid"] == 1)
        }
    }

    @Test
    func aCancelledRuleWithoutNewsIsNotRunAgain() {
        scene { graph, _, log in
            let input = Attribute(value: 1)
            let a = canceller(log, "a", input)
            #expect(a.value == 101)
            graph.invalidateAllValues()
            #expect(a.value == 101)
            #expect(isDirty(a))
            #expect(a.value == 101)
            #expect(!isDirty(a))
            #expect(log.runs["a"] == 2)
            // What makes it stale again is no matter of news.
            graph.invalidateAllValues()
            #expect(a.value == 101)
            #expect(log.runs["a"] == 3)
        }
    }

    @Test
    func anInvalidatedExternalAttributeRunsAfterACancel() {
        scene { _, _, log in
            let attribute: Attribute<Int> = withUnsafePointer(to: CancellingBody(log: log)) { body in
                Attribute(body: body, value: nil, flags: .external) { CancellingBody._update }
            }
            #expect(attribute.value == 1)
            attribute.invalidateValue()
            #expect(attribute.value == 2)
        }
    }

    // Also inputs that the rule then does not read again.
    @Test(arguments: [false, true])
    func allInputsOfTheLatestRunAreBroughtUpToDateFirst(_ flagIsARule: Bool) {
        scene { _, _, log in
            let gate = Attribute(value: 1)
            let flag = flagIsARule ? rule(log, "flag") { step, _ in step.store(gate.value) } : gate
            let input = Attribute(value: 1)
            let a = canceller(log, "a", input, cancels: { _ in false })
            let outer = rule(log, "outer") { step, _ in step.store(flag.value == 1 ? a.value : 0) }
            #expect(outer.value == 101)
            gate.value = 0
            input.value = 2
            #expect(outer.value == 0)
            #expect(log.runs["a"] == 2)
        }
    }

    @Test
    func anInputThatACancelledRunDidNotReadIsNoNews() {
        scene { graph, _, log in
            let input = Attribute(value: 1)
            let once = Attribute(value: 1)
            let a = rule(log, "a") { step, n in
                step.store(n == 1 ? input.value + once.value : input.value)
                if n == 2 { __OAGGraphCancelUpdate() }
            }
            #expect(a.value == 2)
            graph.invalidateAllValues()
            #expect(a.value == 1)
            #expect(isDirty(a))
            #expect(a.value == 1)
            #expect(!isDirty(a))
            #expect(log.runs["a"] == 2)
        }
    }

    // macOS keeps an invalidated value, so it would run `old` first. Here the value is gone.
    @Test
    func aRuleWithoutAValueRunsBeforeItsOldInputs() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            let old = canceller(log, "old", input, cancels: { _ in false })
            let a = rule(log, "a") { step, n in step.store(n == 1 ? old.value : 0) }
            #expect(a.value == 101)
            input.value = 2
            a.invalidateValue()
            #expect(a.value == 0)
            #expect(log.runs == ["old": 1, "a": 2])
        }
    }

    @Test
    func aMarkedRuleWhoseInputCancelsIsCheckedAgain() {
        scene { _, _, log in
            let input = Attribute(value: 10)
            let a = rule(log, "a") { step, n in
                step.store(input.value / 10)
                if n == 2 { __OAGGraphCancelUpdate() }
            }
            let outer = rule(log, "outer") { step, _ in step.store(a.value) }
            #expect(outer.value == 1)
            input.value = 11
            #expect(outer.value == 1)
            #expect(isDirty(outer))
            #expect(outer.value == 1)
            #expect(!isDirty(outer))
            #expect(log.runs["outer"] == 1)
            input.value = 20
            #expect(outer.value == 2)
            #expect(log.runs["outer"] == 2)
        }
    }

    @Test
    func anInputNotReadInTheLatestRunIsNotEvaluatedEarly() {
        scene { _, _, log in
            let gate = Attribute(value: 1)
            let input = Attribute(value: 1)
            let a = canceller(log, "a", input, cancels: { _ in false })
            let outer = rule(log, "outer") { step, _ in step.store(gate.value == 1 ? a.value : 0) }
            #expect(outer.value == 101)
            gate.value = 0
            #expect(outer.value == 0)
            input.value = 2
            #expect(outer.value == 0)
            #expect(log.runs["a"] == 1)
        }
    }

    @Test
    func aRuleWhoseValueIsTakenWhileAnInputCancelsIsEvaluated() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            var outer: Attribute<Int>!
            let inner = rule(log, "inner") { step, n in
                step.store(100 + input.value)
                if n == 2 {
                    outer.invalidateValue()
                    __OAGGraphCancelUpdate()
                }
            }
            outer = rule(log, "outer") { step, _ in step.store(inner.value) }
            #expect(outer.value == 101)
            input.value = 2
            #expect(outer.value == 102)
            #expect(log.runs == ["inner": 3, "outer": 2])
        }
    }

    @Test
    func anInputThatReadsTheRuleEarlyGetsItsOldValue() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            var outer: Attribute<Int>?
            let inner = rule(log, "inner") { step, _ in
                let value = input.value
                if value == 2, let outer { log.seen.append("\(outer.value) \(outer.valueState.contains(.updating))") }
                step.store(100 + value)
            }
            let reader = rule(log, "outer") { step, _ in step.store(inner.value) }
            #expect(reader.value == 101)
            outer = reader
            input.value = 2
            #expect(reader.value == 102)
            #expect(log.seen == ["101 true"])
            #expect(log.runs["outer"] == 2)
        }
    }

    // macOS aborts when a rule sets a value that has readers, so this is OAG's own behaviour. The rule
    // has no news when the set comes.
    @Test
    func aValueSetWhileInputsRunIsNotLost() {
        scene { graph, _, log in
            let ext = Attribute(value: 1)
            let input = Attribute(value: 1)
            let a = rule(log, "a") { step, _ in step.store(10 * ext.value) }
            let b = rule(log, "b") { step, n in
                let value = input.value
                if n == 1 { step.store(value) } else if n == 3 { runOnAnotherThread { ext.value = 9 } }
            }
            let outer = rule(log, "outer") { step, n in
                step.store(a.value + b.value)
                if n == 2 {
                    runOnAnotherThread { input.value = 3 }
                    __OAGGraphCancelUpdate()
                }
            }
            #expect(outer.value == 11)
            // A changed input would be news to the cancelled run, and an unchanged one does not run it.
            graph.invalidateAllValues()
            #expect(outer.value == 11)
            #expect(outer.value == 91)
        }
    }

    @Test
    func inputsAreBroughtUpToDateInTheOrderOfCreation() {
        scene { _, _, log in
            let input = Attribute(value: 1)
            let made = ["first", "second", "third"].map { label in
                canceller(log, label, input, cancels: { _ in false })
            }
            let outer = rule(log, "outer") { step, _ in step.store(made[1].value + made[2].value + made[0].value) }
            #expect(outer.value == 303)
            input.value = 2
            log.seen = []
            #expect(outer.value == 306)
            #expect(log.seen == ["first starts false", "second starts false", "third starts false"])
        }
    }

    @Test
    func whatAnInputReadsForTheRuleIsNewToItsRun() {
        scene { _, _, log in
            let ext = Attribute(value: 1)
            let input = Attribute(value: 1)
            var outer: Attribute<Int>?
            let b = rule(log, "b") { step, _ in
                step.store(input.value)
                if let outer { _ = AnyRuleContext(attribute: outer.identifier)[ext] }
            }
            let reader = rule(log, "outer") { step, _ in
                _ = b.value
                let (value, changed) = ext.changedValue()
                log.seen.append("\(changed)")
                step.store(value)
            }
            #expect(reader.value == 1)
            outer = reader
            ext.value = 2
            input.value = 2
            #expect(reader.value == 2)
            #expect(log.seen == ["true", "true"])
        }
    }

    @Test
    func anInputInvalidatedByAnEarlierOneIsNotRun() {
        scene { graph, _, log in
            let input = Attribute(value: 1)
            let child = Subgraph(graph: graph)
            var gone = false
            let host = rule(log, "host") { step, n in
                step.store(input.value)
                if n == 2 {
                    gone = true
                    child.invalidate()
                }
            }
            let c = child.apply { rule(log, "c") { step, _ in step.store(100 + input.value) } }
            let outer = rule(log, "outer") { step, _ in
                let value = host.value
                step.store(gone ? value : value + c.value)
            }
            #expect(outer.value == 102)
            input.value = 2
            #expect(outer.value == 2)
            #expect(log.runs["c"] == 1)
            withExtendedLifetime(child) {}
        }
    }

    // GUESS: not measured. As while it runs, a rule waiting for its inputs is not dirty to an update.
    @Test
    func aRuleWaitingForItsInputsIsNotDirty() {
        scene { _, subgraph, log in
            let flags = AnyAttribute.Flags(rawValue: 1)
            let input = Attribute(value: 1)
            let inner = rule(log, "inner") { step, n in
                step.store(input.value)
                if n == 2 { log.seen.append("\(subgraph.isDirty(flags: flags))") }
            }
            let outer = rule(log, "outer") { step, _ in step.store(inner.value) }
            outer.flags = flags
            #expect(outer.value == 1)
            input.value = 2
            #expect(outer.value == 2)
            #expect(log.seen == ["false"])
        }
    }

    @Test
    func aSubgraphUpdateVisitsNewestFirstAndDoesNotRetry() {
        scene { _, subgraph, log in
            let flags = AnyAttribute.Flags(rawValue: 1)
            let input = Attribute(value: 1)
            func ordered(_ label: String, cancels: Bool) -> Attribute<Int> {
                rule(log, label) { step, n in
                    log.seen.append(label)
                    step.store(100 + input.value)
                    if cancels && n > 1 { __OAGGraphCancelUpdate() }
                }
            }
            let all = [ordered("a", cancels: false), ordered("b", cancels: true), ordered("c", cancels: false)]
            for attribute in all {
                attribute.flags = flags
                _ = attribute.value
            }
            input.value = 2
            log.seen = []
            subgraph.update(flags: flags)
            #expect(log.seen == ["c", "b", "a"])
            #expect(!subgraph.isDirty(flags: flags))
            subgraph.update(flags: flags)
            #expect(log.seen == ["c", "b", "a"])
            #expect(isDirty(all[1]))
        }
    }

    @Test
    func aSubgraphUpdateLeavesTheReadersOfACancelledRule() {
        scene { graph, subgraph, log in
            let flags = AnyAttribute.Flags(rawValue: 1)
            let input = Attribute(value: 1)
            let b = canceller(log, "b", input)
            let x = rule(log, "x") { step, _ in step.store(b.value) }
            let y = rule(log, "y") { step, _ in step.store(x.value) }
            let c = canceller(log, "c", input, cancels: { _ in false })
            for attribute in [b, x, y, c] {
                attribute.flags = flags
                _ = attribute.value
            }
            input.value = 2
            subgraph.update(flags: flags)
            #expect(log.runs == ["b": 3, "x": 2, "y": 1, "c": 2])
            #expect(isDirty(y) && !isDirty(x) && !isDirty(b))
            #expect(!subgraph.isDirty(flags: flags))
            input.value = 3
            #expect(subgraph.isDirty(flags: flags))
            subgraph.update(flags: flags)
            #expect(log.runs == ["b": 4, "x": 3, "y": 2, "c": 3])
        }
    }

    @Test
    func aRuleStaleAgainAfterACleanRunIsDirty() {
        scene { _, subgraph, log in
            let flags = AnyAttribute.Flags(rawValue: 1)
            let input = Attribute(value: 1)
            let extra = rule(log, "extra") { step, _ in step.store(input.value) }
            let a = canceller(log, "a", input)
            a.identifier.addInput(extra.identifier, token: 0)
            a.flags = flags
            _ = (extra.value, a.value)
            input.value = 2
            subgraph.update(flags: flags)
            #expect(isDirty(a) && !subgraph.isDirty(flags: flags))
            #expect(a.value == 102)
            #expect(!isDirty(a))
            _ = extra.value
            #expect(isDirty(a) && subgraph.isDirty(flags: flags))
        }
    }

    @Test
    func invalidatingAllValuesMakesWhatAnUpdateLeftDirtyAgain() {
        scene { graph, subgraph, log in
            let flags = AnyAttribute.Flags(rawValue: 1)
            let a = canceller(log, "a", Attribute(value: 1), cancels: { $0 == 1 })
            a.flags = flags
            subgraph.update(flags: flags)
            #expect(!subgraph.isDirty(flags: flags))
            #expect(isDirty(a))
            graph.invalidateAllValues()
            #expect(subgraph.isDirty(flags: flags))
        }
    }

    // GUESS: not measured.
    @Test
    func aCancelInASubgraphUpdateInsideARuleStaysInTheUpdate() {
        scene { graph, _, log in
            let flags = AnyAttribute.Flags(rawValue: 1)
            let inner = Subgraph(graph: graph)
            let a = inner.apply { canceller(log, "a", Attribute(value: 1), cancels: { _ in true }) }
            a.flags = flags
            let outer = rule(log, "outer") { step, _ in
                inner.update(flags: flags)
                step.store(__OAGGraphUpdateWasCancelled() ? 1 : 0)
            }
            #expect(outer.value == 0)
            #expect(!isDirty(outer))
            #expect(log.runs["a"] == 1)
            withExtendedLifetime(inner) {}
        }
    }

    // What an update gave up on stays so through a rule's own store, not through a set. macOS aborts on a set in a rule.
    @Test
    func aSubgraphUpdateRunsAgainWhatALaterRuleMadeStale() {
        scene { _, subgraph, log in
            let flags = AnyAttribute.Flags(rawValue: 1)
            let input = Attribute(value: 1)
            let ext = Attribute(value: 1)
            let setter = rule(log, "setter") { step, _ in
                let value = input.value
                runOnAnotherThread { ext.value = value }
                step.store(0)
            }
            let x = canceller(log, "x", input)
            let reader = rule(log, "reader") { step, _ in
                log.seen.append("reader \(ext.value)")
                step.store(ext.value)
            }
            for attribute in [setter, x, reader] {
                attribute.flags = flags
                _ = attribute.value
            }
            input.value = 2
            ext.value = 0
            log.seen = []
            subgraph.update(flags: flags)
            #expect(log.seen == ["reader 0", "x starts false", "reader 2"])
            #expect(!subgraph.isDirty(flags: flags))
        }
    }

    @Test
    func anInvalidatedExternalAttributeIsDirtyAfterACancelInAnUpdate() {
        scene { _, subgraph, log in
            let flags = AnyAttribute.Flags(rawValue: 1)
            let attribute: Attribute<Int> = withUnsafePointer(to: CancellingBody(log: log, cancels: 2)) { body in
                Attribute(body: body, value: nil, flags: .external) { CancellingBody._update }
            }
            attribute.flags = flags
            #expect(attribute.value == 1)
            attribute.invalidateValue()
            subgraph.update(flags: flags)
            #expect(!subgraph.isDirty(flags: flags))
            attribute.invalidateValue()
            #expect(subgraph.isDirty(flags: flags))
        }
    }
}
