//
//  ReadRecorderTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var owner = 0
    var child = 0
    var size = 0
    var changed: [Bool] = []
}

private struct BodyRule: Rule {
    let body: () -> Int

    var value: Int { body() }
}

private struct ChangedRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        let (read, changed) = $source.changedValue()
        log.changed.append(changed)
        value = read
    }
}

private struct HiddenOutputRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int

    mutating func updateValue() {
        let read = source
        // Not Graph.withoutUpdate, which also hides the rule whose output this is.
        let update = Graph.clearUpdate()
        value = read
        Graph.setUpdate(update)
    }
}

/// Its first evaluation reads through another rule, which reads the input as this one; later ones read it directly.
private struct LendingRule: StatefulRule {
    typealias Value = Int

    @Attribute var trigger: Int
    @Attribute var input: Int
    let log: Log

    mutating func updateValue() {
        _ = trigger
        if hasValue {
            log.changed.append($input.changedValue().changed)
        } else {
            let lender = attribute.identifier
            let input = $input
            value = Attribute(BodyRule { AnyRuleContext(attribute: lender)[input] }).value
        }
    }
}

private struct Proxy {
    var owner: AnyAttribute
    var size: Attribute<Int>
    var seed: Int
}

/// Like the child rule of GeometryReader: every evaluation hands out a new proxy that reads as this attribute.
private struct OwnerRule: StatefulRule {
    typealias Value = Proxy

    let size: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.owner += 1
        value = Proxy(owner: attribute.identifier, size: size, seed: log.owner)
    }
}

private struct DoubleRule: Rule, Hashable {
    let source: Attribute<Int>

    var value: Int { source.value * 2 }
}

private struct Layout {
    var owner: AnyAttribute
    var child: Attribute<Layout>?
    var leaf: Int
    var seed: Int
}

private struct LayoutRule: StatefulRule {
    typealias Value = Layout

    let child: Attribute<Layout>?
    let source: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.owner += 1
        value = Layout(owner: attribute.identifier, child: child, leaf: child == nil ? source.value : 0, seed: log.owner)
    }
}

/// Like a layout computer: the seed tells a new layout from the one before, and the children are read later, through the context of the rule that made the layout.
private func size(of layout: Layout) -> Int {
    layout.child.map { size(of: AnyRuleContext(attribute: layout.owner)[$0]) } ?? layout.leaf
}

private struct Pair {
    var first: Int
    var second: Int
}

private final class Readers {
    var attributes: [Attribute<Int>] = []
    var lender: Attribute<Int>?
}

/// Reads its readers, which read it, while it runs again: they are handed its old value.
private struct CycleRule: StatefulRule {
    typealias Value = Pair

    @Attribute var source: Int
    let readers: Readers

    mutating func updateValue() {
        let read = source
        if hasValue {
            for reader in readers.attributes { _ = reader.value }
            if let lender = readers.lender {
                _ = lender.value
                _ = AnyRuleContext(attribute: lender.identifier)[attribute]
            }
        }
        value = Pair(first: 0, second: read)
    }
}

private struct AskingRule: StatefulRule {
    typealias Value = Int

    @Attribute var trigger: Int
    @Attribute var input: Pair
    let log: Log

    mutating func updateValue() {
        _ = trigger
        if hasValue { log.changed.append(Graph.anyInputsChanged(excluding: [$trigger.identifier])) }
        value = hasValue && log.changed.last == false ? value : input.second
    }
}

private final class Switches {
    var reads = true
    var writesFromNestedRule = false
    var writesPart = false
}

private struct SwitchedRule: StatefulRule {
    typealias Value = Int

    @Attribute var trigger: Int
    let input: Attribute<Int>
    let switches: Switches
    let log: Log

    mutating func updateValue() {
        log.owner += 1
        _ = trigger
        if switches.reads { _ = input.value }
        value = log.owner
    }
}

/// Declared as in the library: with optimization the C declaration and that one end up in one module, and a call through
/// the C one then passes wrong arguments.
@_silgen_name("OAGGraphGetInputValue")
private func inputValue<Value>(
    _ attribute: AnyAttribute,
    input: AnyAttribute,
    options: OAGValueOptions,
    type: Value.Type
) -> OAGValue

private struct SilentRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let switches: Switches

    mutating func updateValue() {
        let read = source
        if switches.reads { value = read }
    }
}

/// Stores its source as the second field. On request it first assigns the whole value from a nested rule, or writes the
/// field as a part of itself.
private struct WritingRule: StatefulRule {
    typealias Value = Pair

    @Attribute var source: Int
    let switches: Switches

    mutating func updateValue() {
        let read = source
        if switches.writesFromNestedRule {
            let own = attribute
            _ = Attribute(BodyRule {
                own.value = Pair(first: 0, second: 100)
                return 0
            }).value
        }
        if switches.writesPart {
            let part: Attribute<Int> = attribute[offset: { .of(&$0.second) }]
            part.value = 100
        }
        value = Pair(first: 0, second: read)
    }
}

/// How the input changes after its reader has skipped it twice.
private enum Change: CaseIterable {
    case ownStore, storeOfAnAddedInput, assignment, assignmentFromANestedRule, partAssignment, ownPartWrite
    case assignmentInAnUpdate
}

/// Counts the runs in which it was told of a change besides that of its trigger.
private struct ResetRule: StatefulRule {
    typealias Value = Int

    @Attribute var trigger: Int
    let log: Log

    mutating func updateValue() {
        _ = trigger
        if !hasValue || Graph.anyInputsChanged(excluding: [$trigger.identifier]) { log.owner += 1 }
        value = log.owner
    }
}

/// Reads the size through the proxy, as a view body that uses a GeometryProxy does.
private func makeChild(of proxy: Attribute<Proxy>, log: Log) -> Attribute<Int> {
    Attribute(BodyRule {
        log.child += 1
        let current = proxy.value
        return Graph.withoutUpdate { AnyRuleContext(attribute: current.owner)[current.size] }
    })
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ReadRecorderTests {
    @Test
    func theChildOfAProxyUpdatesBecauseItsOwnerDoes() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let size = Attribute(value: 1)
            let proxy = Attribute(OwnerRule(size: size, log: log))
            let child = makeChild(of: proxy, log: log)
            #expect(child.value == 1)

            size.value = 2
            #expect(child.value == 2)
            #expect(child.value == 2)
            #expect(log.owner == 2)
            #expect(log.child == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOwnerThatRanAfterTheInputChangedStaysFresh() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let size = Attribute(BodyRule {
                log.size += 1
                return source.value
            })
            let proxy = Attribute(OwnerRule(size: size, log: log))
            let child = makeChild(of: proxy, log: log)
            #expect(child.value == 1)

            // The owner runs before the child evaluates the size through it, so it never saw the old one.
            source.value = 5
            #expect(child.value == 5)
            #expect(child.value == 5)
            #expect([log.owner, log.child, log.size] == [2, 2, 2])

            _ = proxy.value
            #expect(child.value == 5)
            #expect([log.owner, log.child, log.size] == [2, 2, 2])

            source.value = 7
            #expect(child.value == 7)
            #expect([log.owner, log.child, log.size] == [3, 3, 3])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aChainOfLazyReadsEvaluatesEachRuleOnce() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            var layouts: [Attribute<Layout>] = []
            for _ in 0 ..< 6 {
                layouts.insert(Attribute(LayoutRule(child: layouts.first, source: source, log: log)), at: 0)
            }
            var sizes: [Attribute<Int>] = []
            for layout in layouts {
                let above = sizes.last
                sizes.append(Attribute(BodyRule {
                    log.size += 1
                    _ = above?.value
                    return size(of: layout.value)
                }))
            }
            let display = Attribute(BodyRule {
                log.child += 1
                return sizes.reduce(0) { $0 + $1.value }
            })
            func readAll() {
                _ = display.value
                for index in 0 ..< 6 {
                    _ = layouts[index].value
                    _ = sizes[index].value
                }
            }
            readAll()
            #expect([log.owner, log.size, log.child] == [6, 6, 1])

            // Never marked before: its parents still learn when it went stale.
            layouts[5].invalidateValue()
            #expect(display.value == 6)
            readAll()
            #expect([log.owner, log.size, log.child] == [12, 12, 1])

            source.value = 2
            #expect(display.value == 12)
            readAll()
            #expect([log.owner, log.size, log.child] == [18, 18, 2])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOldValueReadWhileTheInputRunsIsNotKept() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let readers = Readers()
            let source = Attribute(value: 1)
            let input = Attribute(CycleRule(source: source, readers: readers))
            let offset: Attribute<Int> = input[offset: { .of(&$0.second) }]
            let through = IndirectAttribute(source: input)
            readers.attributes = [
                Attribute(BodyRule { input.value.second }),
                Attribute(BodyRule { offset.value }),
                Attribute(BodyRule { through.wrappedValue.second }),
            ]
            #expect(readers.attributes.map(\.value) == [1, 1, 1])

            // A read for a rule that is not running hands the old value out too.
            let lender = Attribute(BodyRule { source.value })
            readers.lender = lender
            #expect(lender.value == 1)

            source.value = 3
            #expect(input.value.second == 3)
            // It was lent the old value of the input, so it has to run again.
            #expect(lender.valueState.contains(.dirty))
            #expect(readers.attributes.map(\.value) == [3, 3, 3])
            #expect(lender.value == 3)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anInputAskedAboutWhileItRunsIsNotKept() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let readers = Readers()
            let source = Attribute(value: 1)
            let input = Attribute(CycleRule(source: source, readers: readers))
            // Changes together with the input, so that the reader runs while the input does.
            readers.attributes = [Attribute(AskingRule(trigger: source, input: input, log: log))]
            #expect(readers.attributes[0].value == 1)

            source.value = 2
            #expect(input.value.second == 2)
            #expect(readers.attributes[0].value == 2)
            #expect(log.changed == [false, true])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadSkippedOnceAndTakenUpAgainIsNotSpared() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let input = Attribute(BodyRule { source.value })
            var kept = 0
            var skips = false
            let rule = Attribute(BodyRule {
                let current = trigger.value
                // Stale only from here on: a stale input would run before the rule.
                if skips { source.value = 2 } else { kept = input.value }
                return kept * 100 + current
            })
            #expect(rule.value == 101)

            skips = true
            trigger.value = 2
            #expect(rule.value == 102)
            skips = false
            #expect(input.value == 2)
            #expect(rule.value == 202)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aLentReadInsideWithoutUpdateIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let input = Attribute(BodyRule { source.value })
            let lender = Attribute(BodyRule { 0 })
            let reader = Attribute(BodyRule {
                log.owner += 1
                return Graph.withoutUpdate { AnyRuleContext(attribute: lender.identifier)[input] }
            })
            #expect(lender.value == 0)
            #expect(reader.value == 1)

            source.value = 2
            #expect(input.value == 2)
            #expect(reader.value == 1)
            #expect(log.owner == 1)
        }
        withExtendedLifetime(graph) {}
    }

    /// The lender never reads the input it lends, and asks about it while the input runs again.
    @Test
    func aLenderThatAsksWhileTheInputRunsIsStillMarked() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let readers = Readers()
            let source = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let input = Attribute(CycleRule(source: source, readers: readers))
            let lender = Attribute(ResetRule(trigger: trigger, log: log))
            #expect(input.value.second == 1)
            let taker = Attribute(BodyRule {
                _ = lender.value
                return AnyRuleContext(attribute: lender.identifier)[input].second
            })
            #expect(taker.value == 1)
            trigger.value = 3
            _ = lender.value

            // The input reads the lender, which is told that nothing but its trigger changed.
            readers.attributes = [lender]
            let before = log.owner
            trigger.value = 2
            source.value = 2
            #expect(input.value.second == 2)
            _ = lender.value
            #expect(log.owner == before + 1)
        }
        withExtendedLifetime(graph) {}
    }

    /// As measured on macOS 26.7.3: a value read through another rule's context is an input of that rule only.
    @Test
    func aLentValueIsAnInputOfTheLenderOnly() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 100)
            let lender = Attribute(BodyRule {
                log.owner += 1
                return 0
            })
            let borrower = Attribute(BodyRule {
                log.child += 1
                return AnyRuleContext(attribute: lender.identifier)[source]
            })
            #expect(lender.value == 0)
            #expect(borrower.value == 100)

            source.value = 200
            #expect(lender.value == 0)
            #expect(borrower.value == 100)
            #expect([log.owner, log.child] == [2, 1])
        }
        withExtendedLifetime(graph) {}
    }

    /// The input reads a rule that was lent the reader: that is no way back to the reader's own value.
    @Test
    func aLentValueIsNoReasonToGiveAnInputUp() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let lender = Attribute(BodyRule { 0 })
            let input = Attribute(BodyRule { source.value + lender.value })
            var kept = 0
            let rule = Attribute(BodyRule {
                log.owner += 1
                if log.owner == 1 {
                    kept = input.value
                } else {
                    _ = Graph.anyInputsChanged(excluding: [])
                }
                return kept
            })
            #expect(rule.value == 1)
            let other = Attribute(BodyRule { AnyRuleContext(attribute: lender.identifier)[rule] })
            #expect(other.value == 1)

            for value in 2 ... 3 {
                source.value = value
                #expect(input.value == value)
                #expect(rule.value == 1)
                #expect(log.owner == value)
            }
        }
        withExtendedLifetime(graph) {}
    }

    /// A store by the input's own rule spares a reader that skipped the input twice. Every other change marks it.
    @Test(arguments: Change.allCases)
    private func onlyItsOwnStoreSparesARuleThatSkippedTheInput(change: Change) {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let switches = Switches()
            let source = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let input = Attribute(WritingRule(source: source, switches: switches))
            let second: Attribute<Int> = input[offset: { .of(&$0.second) }]
            let rule = Attribute(SwitchedRule(trigger: trigger, input: second, switches: switches, log: log))
            if change == .storeOfAnAddedInput { rule.addInput(input, token: 0) }
            #expect(rule.value == 1)

            switches.reads = false
            for value in 2 ... 3 {
                trigger.value = value
                #expect(rule.value == value)
            }
            switch change {
            case .assignment:
                input.value = Pair(first: 0, second: 100)
            case .partAssignment:
                second.value = 100
            case .assignmentInAnUpdate:
                AnyRuleContext(attribute: input.identifier).update {
                    input.value = Pair(first: 0, second: 100)
                }
            default:
                // The change of the trigger, which the rule read first, runs the rule before the input runs.
                source.value = 2
                trigger.value = 4
                #expect(rule.value == 4)
                switches.writesFromNestedRule = change == .assignmentFromANestedRule
                switches.writesPart = change == .ownPartWrite
                _ = input.value
            }
            let marksTwice = [.storeOfAnAddedInput, .assignmentFromANestedRule, .ownPartWrite].contains(change)
            #expect(rule.value == (marksTwice ? 5 : 4))
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aSparedReaderHearsOfTheNextChangeFromOutside() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let switches = Switches()
            let source = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let input = Attribute(WritingRule(source: source, switches: switches))
            let second: Attribute<Int> = input[offset: { .of(&$0.second) }]
            let rule = Attribute(SwitchedRule(trigger: trigger, input: second, switches: switches, log: Log()))
            #expect(rule.value == 1)
            switches.reads = false
            for value in 2 ... 3 {
                trigger.value = value
                #expect(rule.value == value)
            }
            source.value = 2
            trigger.value = 4
            #expect(rule.value == 4)
            // The input's own store spares the reader.
            _ = input.value
            #expect(rule.value == 4)

            input.value = Pair(first: 0, second: 100)
            #expect(rule.value == 5)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadThatFindsNoValueIsHandedToo() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let switches = Switches()
            let source = Attribute(value: 1)
            let input = Attribute(SilentRule(source: source, switches: switches))
            let weakly = WeakAttribute(input)
            let reader = Attribute(BodyRule { weakly.value ?? -1 })
            #expect(reader.value == 1)

            switches.reads = false
            input.invalidateValue()
            #expect(reader.value == -1)

            switches.reads = true
            #expect(input.value == 1)
            #expect(reader.value == 1)
        }
        withExtendedLifetime(graph) {}
    }

    /// The lender is lent an input that has no value: the value that follows is news to it.
    @Test
    func aLentReadThatFindsNoValueIsHandedToTheLender() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let switches = Switches()
            let source = Attribute(value: 1)
            let input = Attribute(SilentRule(source: source, switches: switches))
            let lender = Attribute(BodyRule {
                log.owner += 1
                return log.owner
            })
            let borrower = Attribute(BodyRule {
                _ = lender.value
                // The context's subscripts cannot express a read that may find no value.
                _ = inputValue(lender.identifier, input: input.identifier, options: [], type: Int.self)
                return 0
            })
            #expect(borrower.value == 0)

            switches.reads = false
            input.invalidateValue()
            #expect(borrower.value == 0)
            #expect(log.owner == 2)

            switches.reads = true
            #expect(input.value == 1)
            _ = lender.value
            #expect(log.owner == 3)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleToldThereIsNoValueHearsOfItAfterARunThatSkipsIt() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let switches = Switches()
            let reader = Switches()
            let source = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let input = Attribute(SilentRule(source: source, switches: switches))
            let weakly = WeakAttribute(input)
            let rule = Attribute(BodyRule {
                log.child += 1
                _ = trigger.value
                if reader.reads { _ = weakly.value }
                return log.child
            })
            #expect(rule.value == 1)

            switches.reads = false
            input.invalidateValue()
            #expect(rule.value == 2)
            reader.reads = false
            trigger.value = 2
            #expect(rule.value == 3)

            switches.reads = true
            #expect(input.value == 1)
            #expect(rule.value == 4)
        }
        withExtendedLifetime(graph) {}
    }

    /// `second` turns `indirect` back to `first` while it is read through it: the record of that read stays on `second`,
    /// and the older one on `first` later moves onto it.
    @Test
    func aRecordThatMovesOntoALaterReadKeepsIt() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            enum Step { case reads, readsWhileItTurnsBack, setsSource, skips }

            var step = Step.reads
            var runs = 0
            let source = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let first = Attribute(value: 7)
            let indirect = IndirectAttribute(source: first)
            var turnsBack = false
            let second = Attribute(BodyRule {
                let read = source.value
                if turnsBack { indirect.identifier.source = first.identifier }
                return read
            })
            var kept = 0
            let rule = Attribute(BodyRule {
                runs += 1
                _ = trigger.value
                switch step {
                case .reads:
                    kept = indirect.value
                case .readsWhileItTurnsBack:
                    // Stale only from here on: a stale input would run before the rule.
                    second.invalidateValue()
                    turnsBack = true
                    kept = indirect.value
                    turnsBack = false
                case .setsSource:
                    source.value = 2
                case .skips:
                    break
                }
                return kept
            })
            #expect(rule.value == 7)

            indirect.identifier.source = second.identifier
            step = .readsWhileItTurnsBack
            #expect(rule.value == 1)
            #expect(indirect.identifier.source == first.identifier)

            indirect.identifier.source = second.identifier
            step = .setsSource
            trigger.value = 2
            #expect(rule.value == 1)
            let before = runs

            step = .skips
            #expect(second.value == 2)
            _ = rule.value
            #expect(runs == before + 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadForARuleThatIsNotRunningLeavesTheChangeForIt() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(ChangedRule(source: source, log: log))
            let context = AnyRuleContext(attribute: rule.identifier)
            #expect(rule.value == 1)
            #expect(context.changedValue(of: source).changed == false)

            source.value = 2
            #expect(context.changedValue(of: source).changed == true)
            #expect(rule.value == 2)
            #expect(log.changed == [true, true])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadForAMissingRuleRecordsNothing() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let child = Subgraph(graph: graph)
            let gone = child.apply { Attribute(value: 0) }
            child.invalidate()
            let reader = Attribute(BodyRule {
                AnyRuleContext(attribute: gone.identifier)[source] + AnyRuleContext(attribute: .nil)[source]
            })
            #expect(reader.value == 2)

            source.value = 5
            #expect(reader.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadThroughARunningRuleThatIsNotCurrentCountsAsItsRead() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let trigger = Attribute(value: 1)
            let input = Attribute(value: 1)
            let rule = Attribute(LendingRule(trigger: trigger, input: input, log: log))
            #expect(rule.value == 1)

            trigger.value = 2
            _ = rule.value
            #expect(log.changed == [false])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aCachedReadIsAnInputOfTheReaderNotTheOwner() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let owner = Attribute(BodyRule {
                log.owner += 1
                return log.owner
            })
            let reader = Attribute(BodyRule {
                log.child += 1
                return DoubleRule(source: source).cachedValue(owner: owner.identifier)
            })
            #expect(owner.value == 1)
            #expect(reader.value == 2)

            source.value = 3
            #expect(owner.value == 1)
            #expect(reader.value == 6)
            #expect(log.child == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aCachedReadThatFindsOneIsAnInputOfTheReaderNotTheOwner() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let creator = Attribute(value: 0)
            let owner = Attribute(BodyRule {
                log.owner += 1
                return log.owner
            })
            #expect(DoubleRule(source: source).cachedValue(owner: creator.identifier) == 2)
            let reader = Attribute(BodyRule {
                log.child += 1
                return DoubleRule(source: source).cachedValueIfExists(owner: owner.identifier) ?? -1
            })
            #expect(owner.value == 1)
            #expect(reader.value == 2)

            source.value = 3
            #expect(owner.value == 1)
            #expect(reader.value == 6)
            #expect(log.child == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadInsideWithoutUpdateIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let shown = Attribute(value: 10)
            let hidden = Attribute(value: 1)
            let cached = Attribute(value: 1)
            let weakly = Attribute(value: 100)
            let weakReference = WeakAttribute(weakly)
            let rule = Attribute(BodyRule {
                log.owner += 1
                return shown.value + Graph.withoutUpdate {
                    hidden.value + DoubleRule(source: cached).cachedValue(owner: nil) + (weakReference.value ?? 0)
                }
            })
            #expect(rule.value == 113)

            hidden.value = 2
            cached.value = 3
            weakly.value = 200
            #expect(rule.value == 113)
            #expect(log.owner == 1)

            shown.value = 20
            #expect(rule.value == 228)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aSubgraphUpdateInsideARuleIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let updated = Subgraph(graph: graph)
            let inner = updated.apply { Attribute(BodyRule {
                log.child += 1
                return source.value
            }) }
            inner.flags = AnyAttribute.Flags(rawValue: 1)
            let outer = Attribute(BodyRule {
                log.owner += 1
                Graph.withoutUpdate { updated.update(flags: AnyAttribute.Flags(rawValue: 1)) }
                return log.owner
            })
            #expect(outer.value == 1)
            #expect(log.child == 1)

            source.value = 2
            #expect(outer.value == 1)
            withExtendedLifetime(updated) {}
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadInsideSubgraphApplyIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let applied = Subgraph(graph: graph)
            defer { withExtendedLifetime(applied) {} }
            let rule = Attribute(BodyRule { applied.apply { source.value } })
            #expect(rule.value == 1)

            source.value = 2
            #expect(rule.value == 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleEvaluatedInsideWithoutUpdateStillRecordsItsInputs() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let inner = Attribute(BodyRule { source.value })
            let outer = Attribute(BodyRule { Graph.withoutUpdate { inner.value } })
            #expect(outer.value == 1)

            source.value = 2
            #expect(inner.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOutputSetInAHiddenUpdateIsKept() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let rule = Attribute(HiddenOutputRule(source: source))
            #expect(rule.value == 1)

            source.value = 2
            #expect(rule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }
}
