//
//  GraphUseTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class Log {
    var destroys = 0
    var result = 0
    var destroyedHere: [Bool] = []
    var runs = 0
    var onEquals: (() -> Void)?
}

private struct Probe: StatefulRule, ObservedAttribute {
    typealias Value = Int

    let log: Log
    var onDestroy: () -> Void = {}
    let caller = pthread_self()

    mutating func updateValue() { value = 42 }

    mutating func destroy() {
        log.destroys += 1
        log.destroyedHere.append(pthread_equal(pthread_self(), caller) != 0)
        onDestroy()
    }
}

private struct Reading: Rule {
    typealias Value = Int

    let body: () -> Int

    var value: Int { body() }
}

// Equal hashes, so that only == tells the keys apart.
private struct Keyed: Rule, Hashable {
    let log: Log
    let key: Int

    var value: Int {
        log.runs += 1
        return key
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.log.onEquals?()
        return lhs.key == rhs.key
    }

    func hash(into hasher: inout Hasher) { hasher.combine(0) }
}

private func makeProbe(in subgraph: Subgraph, _ probe: Probe) -> Attribute<Int> {
    subgraph.apply {
        let attribute = Attribute(probe)
        _ = attribute.value
        return attribute
    }
}

// Bounded, so that a failure does not hang the run.
private func wait(_ semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now() + 10) == .success
}

// A use delays the destructions of the graphs its thread has used, and of no other.
@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct GraphUseTests {
    let busyGraph = Graph()
    let graph = Graph()

    @Test
    func aRuleRunningOnAnotherThreadDoesNotDelayAnotherGraph() throws {
        let busy = Subgraph(graph: busyGraph)
        let doomed = Subgraph(graph: graph)
        defer { withExtendedLifetime((busy, doomed)) {} }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let blocker = busy.apply {
            Attribute(Reading {
                started.signal()
                _ = wait(release)
                return 0
            })
        }
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        Thread {
            _ = blocker.value
            finished.signal()
        }.start()
        try #require(wait(started))

        doomed.invalidate()
        #expect(log.destroys == 1)
        #expect(log.destroyedHere == [true])

        release.signal()
        #expect(wait(finished))
        #expect(log.destroys == 1)
    }

    @Test
    func aDestroyRunningOnAnotherThreadDoesNotDelayAnotherGraph() throws {
        let busy = Subgraph(graph: busyGraph)
        let doomed = Subgraph(graph: graph)
        defer { withExtendedLifetime((busy, doomed)) {} }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        _ = makeProbe(in: busy, Probe(log: Log(), onDestroy: {
            started.signal()
            _ = wait(release)
        }))
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        Thread {
            busy.invalidate()
            finished.signal()
        }.start()
        try #require(wait(started))

        doomed.invalidate()
        #expect(log.destroys == 1)
        #expect(log.destroyedHere == [true])

        release.signal()
        #expect(wait(finished))
        #expect(log.destroys == 1)
    }

    @Test
    func aRuleKeepsAnotherGraphItHasRead() throws {
        let reading = Subgraph(graph: busyGraph)
        let doomed = Subgraph(graph: graph)
        defer { withExtendedLifetime((reading, doomed)) {} }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let log = Log()
        let input = makeProbe(in: doomed, Probe(log: log))
        let reader = reading.apply {
            Attribute(Reading {
                let value = input.value
                started.signal()
                _ = wait(release)
                return value
            })
        }
        Thread {
            log.result = reader.value
            finished.signal()
        }.start()
        try #require(wait(started))

        doomed.invalidate()
        #expect(log.destroys == 0)

        release.signal()
        try #require(wait(finished))
        #expect(log.result == 42)
        // By the thread that read it, once its rule ended.
        #expect(log.destroys == 1)
        #expect(log.destroyedHere == [false])
    }

    @Test
    func whatARuleUsesOnTheThreadOfItsHandlerStaysUntilItEnds() {
        let reading = Subgraph(graph: busyGraph)
        let doomed = Subgraph(graph: graph)
        defer { withExtendedLifetime((reading, doomed)) {} }
        let log = Log()
        let input = makeProbe(in: doomed, Probe(log: log))
        var destroysInRule = -1
        let reader = reading.apply {
            Attribute(Reading {
                let value = input.value
                doomed.invalidate()
                destroysInRule = log.destroys
                return value
            })
        }
        busyGraph.withMainThreadHandler({ run in
            runOnAnotherThread(run)
        }) {
            #expect(reader.value == 42)
        }
        #expect(destroysInRule == 0)
        #expect(log.destroys == 1)
    }

    @Test
    func releasingAGraphDestroysWhatStillWaitsForAUseOfIt() {
        var released: Graph? = Graph()
        let doomed = Subgraph(graph: released!)
        defer { withExtendedLifetime(doomed) {} }
        doomed.invalidate()
        let log = Log()
        // Made in an invalidated subgraph outside any use, and never read.
        doomed.apply { _ = Attribute(Probe(log: log)) }
        #expect(log.destroys == 0)

        released = nil
        #expect(log.destroys == 1)
    }

    @Test
    func aRuleKeepsTheGraphOfTheOwnerOfACachedRead() throws {
        let reading = Subgraph(graph: busyGraph)
        let doomed = Subgraph(graph: graph)
        defer { withExtendedLifetime((reading, doomed)) {} }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let log = Log()
        let owner = makeProbe(in: doomed, Probe(log: log))
        let reader = reading.apply {
            Attribute(Reading {
                // Finds nothing, so no attribute of the owner's graph is read.
                let found = Keyed(log: log, key: 1).cachedValueIfExists(owner: owner.identifier)
                started.signal()
                _ = wait(release)
                return found ?? 0
            })
        }
        Thread {
            _ = reader.value
            finished.signal()
        }.start()
        try #require(wait(started))

        doomed.invalidate()
        #expect(log.destroys == 0)

        release.signal()
        try #require(wait(finished))
        #expect(log.destroys == 1)
        #expect(log.destroyedHere == [false])
    }

    @Test
    func whatARuleFoundThroughAWeakReferenceStaysUntilItEnds() throws {
        let reading = Subgraph(graph: busyGraph)
        let doomed = Subgraph(graph: graph)
        defer { withExtendedLifetime((reading, doomed)) {} }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let log = Log()
        let weakInput = WeakAttribute(makeProbe(in: doomed, Probe(log: log)))
        let reader = reading.apply {
            Attribute(Reading {
                guard let input = weakInput.attribute else { return 0 }
                started.signal()
                _ = wait(release)
                return input.value
            })
        }
        Thread {
            log.result = reader.value
            finished.signal()
        }.start()
        try #require(wait(started))

        doomed.invalidate()
        #expect(log.destroys == 0)

        release.signal()
        try #require(wait(finished))
        #expect(log.result == 42)
        #expect(log.destroys == 1)
    }

    @Test
    func aRuleKeepsWhatItsLastEvaluationReadFromItsStart() throws {
        let reading = Subgraph(graph: busyGraph)
        let doomed = Subgraph(graph: graph)
        defer { withExtendedLifetime((reading, doomed)) {} }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let log = Log()
        let input = makeProbe(in: doomed, Probe(log: log))
        let trigger = reading.apply { Attribute(value: 0) }
        let reader = reading.apply {
            Attribute(Reading {
                if trigger.value != 0 {
                    started.signal()
                    _ = wait(release)
                }
                return input.value
            })
        }
        #expect(reader.value == 42)
        trigger.value = 1
        Thread {
            log.result = reader.value
            finished.signal()
        }.start()
        try #require(wait(started))

        doomed.invalidate()
        #expect(log.destroys == 0)

        release.signal()
        try #require(wait(finished))
        #expect(log.result == 42)
        #expect(log.destroys == 1)
    }

    // A child may belong to another graph than the subgraph that is walked.
    @Test
    func walkingASubgraphKeepsWhatItListsInAChildOfAnotherGraph() {
        let parent = Subgraph(graph: busyGraph)
        let child = Subgraph(graph: graph)
        defer { withExtendedLifetime((parent, child)) {} }
        parent.addChild(child)
        let finished = DispatchSemaphore(value: 0)
        let log = Log()
        let flags = AnyAttribute.Flags(rawValue: 1)
        makeProbe(in: child, Probe(log: log)).identifier.flags = flags

        var listed = 0
        parent.forEach(flags) { _ in
            listed += 1
            Thread {
                child.invalidate()
                finished.signal()
            }.start()
            #expect(wait(finished))
            #expect(log.destroys == 0)
        }
        #expect(listed == 1)
        #expect(log.destroyedHere == [true])
    }

    @Test
    func aValueCachedWhileBodiesAreComparedIsShared() {
        let subgraph = Subgraph(graph: graph)
        defer { withExtendedLifetime(subgraph) {} }
        let log = Log()
        let owner = makeProbe(in: subgraph, Probe(log: log))
        #expect(Keyed(log: log, key: 5).cachedValue(owner: owner.identifier) == 5)

        // The second comparison is the one of the search made once the type of the new value is known.
        var comparisons = 0
        log.onEquals = {
            comparisons += 1
            guard comparisons == 2 else { return }
            log.onEquals = nil
            #expect(Keyed(log: log, key: 1).cachedValue(owner: owner.identifier) == 1)
        }
        #expect(Keyed(log: log, key: 1).cachedValue(owner: owner.identifier) == 1)
        #expect(comparisons == 2)
        // Once for each key.
        #expect(log.runs == 2)
    }
}
