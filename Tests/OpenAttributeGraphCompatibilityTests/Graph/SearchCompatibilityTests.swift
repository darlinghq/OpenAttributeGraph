//
//  SearchCompatibilityTests.swift
//  OpenAttributeGraphCompatibilityTests

import Testing

private struct SumRule: Rule {
    let inputs: () -> [Attribute<Int>]

    var value: Int {
        inputs().reduce(0) { $0 + $1.wrappedValue }
    }
}

private func make(_ subgraph: Subgraph, _ value: Int) -> Attribute<Int> {
    subgraph.apply { Attribute(value: value) }
}

private func sum(_ subgraph: Subgraph, _ inputs: Attribute<Int>...) -> Attribute<Int> {
    subgraph.apply { Attribute(SumRule { inputs }) }
}

// The attributes the search reports, in order.
private func visited(_ start: AnyAttribute, _ options: SearchOptions, _ body: () -> Void = {}) -> [AnyAttribute] {
    var result: [AnyAttribute] = []
    #expect(!start.breadthFirstSearch(options: options) {
        result.append($0)
        body()
        return false
    })
    return result
}

private let first = AnyAttribute.Flags(rawValue: 1)
private let second = AnyAttribute.Flags(rawValue: 2)

private func children(_ subgraph: Subgraph) -> [ObjectIdentifier] {
    (0 ..< subgraph.childCount).map { ObjectIdentifier(subgraph.child(at: $0, tag: nil)) }
}

private func identifiers(_ subgraphs: Subgraph...) -> [ObjectIdentifier] {
    subgraphs.map(ObjectIdentifier.init)
}

@MainActor
struct SearchCompatibilityTests {
    @Test
    func visitsADiamondBreadthFirstOnce() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let top = make(subgraph, 1)
        let left = sum(subgraph, top)
        let right = sum(subgraph, top)
        let bottom = sum(subgraph, left, right)
        let last = sum(subgraph, bottom)
        // A rule that never ran has read nothing.
        #expect(visited(top.identifier, .searchOutputs) == [top.identifier])
        #expect(last.value == 2)

        let transactions = graph.counter(for: .transactions)
        let ids = [top, left, right, bottom, last].map(\.identifier)
        #expect(visited(ids[0], .searchOutputs) == ids)
        #expect(visited(ids[4], .searchInputs) == [ids[4], ids[3], ids[1], ids[2], ids[0]])
        #expect(visited(ids[1], []) == [ids[1]])
        #expect(visited(ids[1], .traverseGraphContexts) == [ids[1]])
        // Inputs before outputs.
        #expect(visited(ids[1], [.searchInputs, .searchOutputs]) == [ids[1], ids[0], ids[3], ids[2], ids[4]])

        var seen: [AnyAttribute] = []
        #expect(ids[0].breadthFirstSearch(options: .searchOutputs) {
            seen.append($0)
            return $0 == ids[1]
        })
        #expect(seen == [ids[0], ids[1]])
        #expect(graph.counter(for: .transactions) == transactions)
        withExtendedLifetime((graph, subgraph)) {}
    }

    @Test
    func ordersInputsByCreationAndOutputsByFirstRead() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let p = make(subgraph, 1)
        let q = make(subgraph, 2)
        let r = make(subgraph, 3)
        let rpq = sum(subgraph, r, p, q)
        let qrp = sum(subgraph, q, r, p)
        #expect(qrp.value == 6)
        #expect(rpq.value == 6)

        let inputs = [rpq, p, q, r].map(\.identifier)
        let outputs = [p, qrp, rpq].map(\.identifier)
        #expect(visited(rpq.identifier, .searchInputs) == inputs)
        #expect(visited(p.identifier, .searchOutputs) == outputs)

        r.value = 9
        #expect(rpq.value == 12)
        #expect(qrp.value == 12)
        #expect(visited(rpq.identifier, .searchInputs) == inputs)
        #expect(visited(p.identifier, .searchOutputs) == outputs)
        withExtendedLifetime((graph, subgraph)) {}
    }

    @Test
    func leavesTheGraphContextOnlyWhenAskedTo() {
        let graph = Graph()
        let shared = Graph(shared: graph)
        let subgraph = Subgraph(graph: graph)
        let other = Subgraph(graph: shared)
        let source = make(subgraph, 1)
        let same = sum(subgraph, source)
        let far = sum(other, source)
        let back = sum(subgraph, far)
        #expect(same.value == 1)
        #expect(back.value == 1)

        #expect(visited(source.identifier, .searchOutputs) == [source, same].map(\.identifier))
        #expect(
            visited(source.identifier, [.searchOutputs, .traverseGraphContexts]) ==
                [source, same, far, back].map(\.identifier)
        )
        #expect(visited(back.identifier, .searchInputs) == [back.identifier])
        #expect(
            visited(back.identifier, [.searchInputs, .traverseGraphContexts]) ==
                [back, far, source].map(\.identifier)
        )
        withExtendedLifetime((graph, shared, subgraph, other)) {}
    }

    @Test
    func offsetsStandForTheirSourceAndAnIndirectStartIsNotReported() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let source = make(subgraph, 1)
        let part = subgraph.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let indirect = subgraph.apply { IndirectAttribute(source: source) }
        #expect(visited(indirect.identifier, .searchInputs) == [source.identifier])
        #expect(visited(indirect.identifier, .searchOutputs) == [])

        let viaPart = sum(subgraph, part)
        let viaIndirect = sum(subgraph, indirect.projectedValue)
        #expect(viaPart.value == 1)
        #expect(viaIndirect.value == 1)
        let all = [source, viaPart, viaIndirect].map(\.identifier)
        #expect(visited(source.identifier, .searchOutputs) == all)
        #expect(visited(part.identifier, .searchOutputs) == all)
        #expect(visited(viaPart.identifier, .searchInputs) == [viaPart, source].map(\.identifier))
        #expect(visited(viaIndirect.identifier, .searchInputs) == [viaIndirect, source].map(\.identifier))
        #expect(visited(indirect.identifier, []) == [])
        #expect(visited(indirect.identifier, .searchInputs) == [source.identifier])
        #expect(visited(indirect.identifier, .searchOutputs) == [viaIndirect.identifier])
        withExtendedLifetime((graph, subgraph)) {}
    }

    @Test
    func skipsWhatThePredicateInvalidates() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let doomed = Subgraph(graph: graph)
        let source = make(subgraph, 1)
        let reader = sum(doomed, source)
        let outer = sum(subgraph, reader)
        #expect(outer.value == 1)

        // Neither the reader nor what is only reached through it.
        #expect(visited(source.identifier, .searchOutputs) { doomed.invalidate() } == [source.identifier])
        withExtendedLifetime((graph, subgraph, doomed)) {}
    }

    @Test
    func reportsADestroyedStartOnce() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let source = make(subgraph, 1).identifier
        subgraph.invalidate()
        #expect(visited(source, .searchOutputs) == [source])
        withExtendedLifetime((graph, subgraph)) {}
    }

    @Test
    func acceptsCycles() {
        let graph = Graph()
        let a = Subgraph(graph: graph)
        let b = Subgraph(graph: graph)
        let stranger = Subgraph(graph: graph)
        #expect(a.isAncestor(of: a))
        a.addChild(b)
        b.addChild(a)
        #expect(children(a) == identifiers(b))
        #expect(children(b) == identifiers(a))
        #expect(a.parentCount == 1)
        #expect(a.isAncestor(of: b))
        #expect(!a.isAncestor(of: stranger))

        let source = make(a, 1)
        var runs = 0
        let reader = b.apply {
            Attribute(SumRule {
                runs += 1
                return [source]
            })
        }
        #expect(!a.intersects(flags: first))
        reader.flags = first
        #expect(a.intersects(flags: first))
        a.update(flags: first)
        #expect(runs == 1)

        a.invalidate()
        #expect(!a.isValid)
        #expect(!b.isValid)
        withExtendedLifetime((graph, a, b, stranger)) {}
    }

    @Test
    func acceptsASubgraphAsItsOwnChild() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.addChild(subgraph)
        #expect(children(subgraph) == identifiers(subgraph))
        #expect(subgraph.parentCount == 1)
        subgraph.invalidate()
        #expect(!subgraph.isValid)
        withExtendedLifetime(graph) {}
    }

    @Test
    func removeChildMovesTheLastChildIntoTheGap() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let b = Subgraph(graph: graph)
        let c = Subgraph(graph: graph)
        let d = Subgraph(graph: graph)
        parent.addChild(b)
        parent.addChild(c)
        parent.addChild(d)
        parent.removeChild(b)
        #expect(children(parent) == identifiers(d, c))
        #expect(b.parentCount == 0)
        parent.addChild(b)
        #expect(children(parent) == identifiers(d, c, b))

        let stranger = Subgraph(graph: graph)
        parent.removeChild(stranger)
        #expect(children(parent) == identifiers(d, c, b))
        withExtendedLifetime((graph, parent, b, c, d, stranger)) {}
    }

    @Test
    func invalidationTakesChildrenWithOtherParentsToo() {
        let graph = Graph()
        let a = Subgraph(graph: graph)
        let b = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let other = Subgraph(graph: graph)
        a.addChild(child)
        b.addChild(child)
        b.addChild(other)
        a.invalidate()
        #expect(b.isValid)
        #expect(!child.isValid)
        #expect(children(b) == identifiers(other))
        #expect(a.parentCount == 0)

        // An invalidated subgraph is not adopted.
        b.addChild(child)
        #expect(children(b) == identifiers(other))
        other.invalidate()
        #expect(b.childCount == 0)
        withExtendedLifetime((graph, a, b, child, other)) {}
    }

    @Test
    func intersectsTheFlagsOfTheSubgraphAndBelow() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let apart = Subgraph(graph: graph)
        parent.addChild(child)
        #expect(!parent.intersects(flags: first))
        let value = make(child, 1)
        #expect(!parent.intersects(flags: first))

        value.flags = first
        #expect(parent.intersects(flags: first))
        #expect(child.intersects(flags: first))
        #expect(parent.intersects(flags: [first, second]))
        #expect(!parent.intersects(flags: second))
        #expect(!parent.intersects(flags: []))
        #expect(!apart.intersects(flags: first))

        child.invalidate()
        #expect(!child.intersects(flags: first))
        withExtendedLifetime((graph, parent, child, apart)) {}
    }

    // The one that reads through it is invalidated at the first call of each search.
    @Test
    func keepsWhatIsInvalidatedUnderADeferral() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let doomed = Subgraph(graph: graph)
        let source = make(subgraph, 1)
        let reader = sum(doomed, source)
        let outer = sum(subgraph, reader)
        #expect(outer.value == 1)
        let all = [source, reader, outer].map(\.identifier)

        let wasDeferring = graph.beginDeferringSubgraphInvalidation()
        #expect(visited(all[0], .searchOutputs) { if doomed.isValid { doomed.invalidate() } } == all)
        #expect(visited(all[0], .searchOutputs) == all)
        #expect(visited(all[1], .searchInputs) == [all[1], all[0]])
        #expect(visited(all[1], .searchOutputs) == [all[1], all[2]])
        graph.endDeferringSubgraphInvalidation(wasDeferring: wasDeferring)
        #expect(visited(all[0], .searchOutputs) == [all[0]])
        withExtendedLifetime((graph, subgraph, doomed)) {}
    }

    @Test
    func goesNoFurtherFromAStartThatThePredicateInvalidates() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let doomed = Subgraph(graph: graph)
        let source = make(subgraph, 1)
        let reader = sum(doomed, source)
        let outer = sum(subgraph, reader)
        #expect(outer.value == 1)

        #expect(visited(reader.identifier, .searchOutputs) { doomed.invalidate() } == [reader.identifier])
        withExtendedLifetime((graph, subgraph, doomed)) {}
    }

    @Test
    func ordersAReadThroughAnIndirectAttributeByTheIndirectOne() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let p = make(subgraph, 1)
        let q = make(subgraph, 2)
        let indirect = subgraph.apply { IndirectAttribute(source: p) }
        let reader = sum(subgraph, q, indirect.projectedValue)
        #expect(reader.value == 3)

        #expect(visited(reader.identifier, .searchInputs) == [reader, q, p].map(\.identifier))
        withExtendedLifetime((graph, subgraph)) {}
    }

    @Test
    func followsADroppedInputUntilTheNewEvaluation() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let p = make(subgraph, 1)
        let q = make(subgraph, 2)
        let useQ = make(subgraph, 0)
        let reader = subgraph.apply { Attribute(SumRule { useQ.wrappedValue == 0 ? [p] : [q] }) }
        #expect(reader.value == 1)

        useQ.value = 1
        #expect(visited(reader.identifier, .searchInputs) == [reader, p, useQ].map(\.identifier))
        #expect(reader.value == 2)
        #expect(visited(reader.identifier, .searchInputs) == [reader, q, useQ].map(\.identifier))
        #expect(visited(p.identifier, .searchOutputs) == [p.identifier])
        withExtendedLifetime((graph, subgraph)) {}
    }

    @Test
    func passesThroughAnIndirectAttributeWhoseSourceIsGone() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let doomed = Subgraph(graph: graph)
        let source = make(doomed, 1)
        let indirect = subgraph.apply { IndirectAttribute(source: source) }
        let reader = sum(subgraph, indirect.projectedValue)
        #expect(reader.value == 1)
        doomed.invalidate()

        #expect(visited(reader.identifier, .searchInputs) == [reader.identifier])
        #expect(visited(indirect.identifier, .searchOutputs) == [reader.identifier])
        withExtendedLifetime((graph, subgraph, doomed)) {}
    }

    @Test
    func invalidationMovesTheLastChildIntoTheGap() {
        for throughAnotherParent in [false, true] {
            let graph = Graph()
            let parent = Subgraph(graph: graph)
            let other = Subgraph(graph: graph)
            let b = Subgraph(graph: graph)
            let c = Subgraph(graph: graph)
            let d = Subgraph(graph: graph)
            parent.addChild(b)
            parent.addChild(c)
            parent.addChild(d)
            other.addChild(b)
            if throughAnotherParent {
                other.invalidate()
            } else {
                b.invalidate()
            }
            #expect(children(parent) == identifiers(d, c))
            withExtendedLifetime((graph, parent, other, b, c, d)) {}
        }
    }

    @Test
    func removeChildMovesTheTagWithTheChild() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let b = Subgraph(graph: graph)
        let c = Subgraph(graph: graph)
        let d = Subgraph(graph: graph)
        parent.addChild(b, tag: 1)
        parent.addChild(c, tag: 2)
        parent.addChild(d, tag: 3)
        parent.removeChild(b)

        var tags: [UInt8] = []
        for index in 0 ..< parent.childCount {
            var tag: UInt8 = 0
            _ = parent.child(at: index, tag: &tag)
            tags.append(tag)
        }
        #expect(tags == [3, 2])
        withExtendedLifetime((graph, parent, b, c, d)) {}
    }

    @Test
    func countsWhatARuleMakesInAnAppliedSubgraphOnlyThere() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let applied = Subgraph(graph: graph)
        var made: Attribute<Int>?
        let rule = subgraph.apply {
            Attribute(SumRule {
                applied.apply {
                    let new = Attribute(value: 1)
                    new.flags = first
                    made = new
                }
                return []
            })
        }
        #expect(rule.value == 0)

        #expect(!subgraph.intersects(flags: first))
        #expect(applied.intersects(flags: first))
        var listed: [AnyAttribute] = []
        subgraph.forEach(first) { listed.append($0) }
        #expect(listed == [])
        applied.forEach(first) { listed.append($0) }
        #expect(listed == [made?.identifier])
        withExtendedLifetime((graph, subgraph, applied)) {}
    }

    @Test
    func keepsWhatARunningRuleInvalidated() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let doomed = Subgraph(graph: graph)
        let source = make(subgraph, 1)
        let reader = sum(doomed, source)
        let outer = sum(subgraph, reader)
        #expect(outer.value == 1)

        var before: [AnyAttribute] = []
        var after: [AnyAttribute] = []
        let searching = subgraph.apply {
            Attribute(SumRule {
                before = visited(source.identifier, .searchOutputs)
                doomed.invalidate()
                after = visited(source.identifier, .searchOutputs)
                return []
            })
        }
        #expect(searching.value == 0)
        let all = [source, reader, outer].map(\.identifier)
        #expect(before == all)
        #expect(after == all)
        withExtendedLifetime((graph, subgraph, doomed)) {}
    }

    @Test
    func keepsViewsThatAreInvalidatedUnderADeferral() {
        for indirect in [false, true] {
            let graph = Graph()
            let subgraph = Subgraph(graph: graph)
            let doomed = Subgraph(graph: graph)
            let source = make(subgraph, 1)
            let view = doomed.apply {
                indirect ? IndirectAttribute(source: source).projectedValue : source.unsafeOffset(at: 0, as: Int.self)
            }
            let reader = sum(subgraph, view)
            #expect(reader.value == 1)
            let both = [source, reader].map(\.identifier)

            let wasDeferring = graph.beginDeferringSubgraphInvalidation()
            doomed.invalidate()
            #expect(visited(reader.identifier, .searchInputs) == [reader, source].map(\.identifier))
            #expect(visited(source.identifier, .searchOutputs) == both)
            // An indirect attribute to start at is not reported.
            #expect(visited(view.identifier, .searchOutputs) == (indirect ? [reader.identifier] : both))
            graph.endDeferringSubgraphInvalidation(wasDeferring: wasDeferring)
            #expect(visited(reader.identifier, .searchInputs) == [reader.identifier])
            withExtendedLifetime((graph, subgraph, doomed)) {}
        }
    }

    @Test
    func ordersASourceByTheSmallestIdentifierItWasReadBy() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let source = make(subgraph, 1)
        let early = subgraph.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let q = make(subgraph, 2)
        let late = subgraph.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let forward = sum(subgraph, early, q, late)
        let backward = sum(subgraph, late, q, early)
        let only = sum(subgraph, late, q)
        #expect(forward.value == 4)
        #expect(backward.value == 4)
        #expect(only.value == 3)

        #expect(visited(forward.identifier, .searchInputs) == [forward, source, q].map(\.identifier))
        #expect(visited(backward.identifier, .searchInputs) == [backward, source, q].map(\.identifier))
        #expect(visited(only.identifier, .searchInputs) == [only, q, source].map(\.identifier))
        withExtendedLifetime((graph, subgraph)) {}
    }

    @Test
    func visitsASourceReadBothWaysAtTheFirstPlace() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let p = make(subgraph, 1)
        let q = make(subgraph, 2)
        let indirect = subgraph.apply { IndirectAttribute(source: p) }
        let reader = sum(subgraph, p, q, indirect.projectedValue)
        let late = make(subgraph, 3)
        let around = subgraph.apply { IndirectAttribute(source: late) }
        let second = make(subgraph, 4)
        let other = sum(subgraph, around.projectedValue, second, late)
        #expect(reader.value == 4)
        #expect(other.value == 10)

        #expect(visited(reader.identifier, .searchInputs) == [reader, p, q].map(\.identifier))
        #expect(visited(other.identifier, .searchInputs) == [other, late, second].map(\.identifier))
        withExtendedLifetime((graph, subgraph)) {}
    }

    @Test
    func reportsTheDestroyedSourceForAnOffsetStart() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let doomed = Subgraph(graph: graph)
        let source = make(doomed, 1)
        let view = subgraph.apply { source.unsafeOffset(at: 0, as: Int.self) }
        let reader = sum(subgraph, view)
        #expect(reader.value == 1)
        doomed.invalidate()

        #expect(visited(reader.identifier, .searchInputs) == [reader.identifier])
        #expect(visited(view.identifier, .searchOutputs) == [source.identifier])
        withExtendedLifetime((graph, subgraph, doomed)) {}
    }

    @Test
    func passesAnIndirectInputToItsOtherReaders() {
        for sourceGone in [false, true] {
            let graph = Graph()
            let subgraph = Subgraph(graph: graph)
            let doomed = Subgraph(graph: graph)
            let source = make(doomed, 1)
            let indirect = subgraph.apply { IndirectAttribute(source: source) }
            let one = sum(subgraph, indirect.projectedValue)
            let two = sum(subgraph, indirect.projectedValue)
            let direct = sum(subgraph, source)
            #expect(one.value == 1)
            #expect(two.value == 1)
            if sourceGone {
                doomed.invalidate()
            } else {
                #expect(direct.value == 1)
            }

            let expected = sourceGone ? [one, two] : [one, source, two, direct]
            #expect(visited(one.identifier, [.searchInputs, .searchOutputs]) == expected.map(\.identifier))
            withExtendedLifetime((graph, subgraph, doomed)) {}
        }
    }

    @Test
    func countsWhatARuleMakesInTheSubgraphItIsEvaluatedUnder() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let current = Subgraph(graph: graph)
        var made: Attribute<Int>?
        let rule = subgraph.apply {
            Attribute(SumRule {
                let new = Attribute(value: 1)
                new.flags = first
                made = new
                return []
            })
        }
        #expect(current.apply { rule.value } == 0)

        #expect(!subgraph.intersects(flags: first))
        #expect(current.intersects(flags: first))
        var listed: [AnyAttribute] = []
        subgraph.forEach(first) { listed.append($0) }
        #expect(listed == [])
        current.forEach(first) { listed.append($0) }
        #expect(listed == [made?.identifier])
        withExtendedLifetime((graph, subgraph, current)) {}
    }
}
