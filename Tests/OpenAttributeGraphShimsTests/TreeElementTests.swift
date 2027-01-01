//
//  TreeElementTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

// What the tree of a subgraph records, as measured on macOS 26.7.3 except where marked GUESS. Apple's public headers
// have nothing that reads it. Recording cannot be turned off again, so each test runs in a process of its own.
#if os(Linux) || os(macOS)

private struct Making: Rule {
    typealias Value = Int

    let made: (Attribute<Int>) -> Void

    var value: Int {
        made(Attribute(value: 0))
        return 0
    }
}

private func makeRecordedSubgraph() -> (Graph, Subgraph) {
    Subgraph.setShouldRecordTree()
    let graph = Graph()
    return (graph, Subgraph(graph: graph))
}

private func flags(_ elements: some Sequence<TreeElement>) -> [UInt32] {
    elements.map(\.flags)
}

// What the children of the element were begun with or are owned by.
private func owners(_ element: TreeElement) -> [AnyAttribute?] {
    element.children.map(\.value)
}

// An element with a child of its own and two nodes, in a subgraph.
private func makeOwner(_ graph: Graph, _ subgraph: Subgraph) -> (TreeElement, Attribute<Int>, Attribute<Int>) {
    subgraph.apply {
        let value = Attribute(value: 0)
        Subgraph.beginTreeElement(value: value, flags: 0)
        let element = subgraph.treeRoot!
        let first = Attribute(value: 1)
        let second = Attribute(value: 2)
        Subgraph.beginTreeElement(value: value, flags: 1)
        Subgraph.endTreeElement(value: value)
        Subgraph.endTreeElement(value: value)
        return (element, first, second)
    }
}

@Suite(.enabled(if: attributeGraphVendor == .oag))
struct TreeElementTests {
    @Test
    func aSubgraphStartsWithAnElement() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            let root = try #require(subgraph.treeRoot)
            #expect(root._value == .nil)
            #expect(root.type == nil)
            #expect(root.flags == 0)
            #expect(root.parent == nil)
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    @Test
    func onlyTheSwiftCallsAskWhetherToRecord() async {
        await #expect(processExitsWith: .success) {
            unsetenv("OAG_TREE")
            let graph = Graph()
            let subgraph = Subgraph(graph: graph)
            #expect(subgraph.treeRoot == nil)
            subgraph.apply {
                let value = Attribute(value: 1)
                Subgraph.beginTreeElement(value: value, flags: 0)
                #expect(subgraph.treeRoot == nil)
                __OAGSubgraphBeginTreeElement(value.identifier, Metadata(Int.self), 3)
                #expect(subgraph.treeRoot?.flags == 3)
                #expect(subgraph.treeRoot?.parent == nil)
            }
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    @Test
    func theCurrentElementIsTheRoot() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            subgraph.apply {
                let value = Attribute(value: 1)
                let other = Attribute(value: "")
                Subgraph.beginTreeElement(value: value, flags: 0xffff_fff1)
                let outer = subgraph.treeRoot
                #expect(outer?._value == value.identifier)
                #expect(outer?.type == Metadata(Int.self))
                #expect(outer?.flags == 0xffff_fff1)
                #expect(outer?.parent?.flags == 0)
                Subgraph.beginTreeElement(value: other, flags: 2)
                #expect(subgraph.treeRoot?.parent?.flags == 0xffff_fff1)
                // The attribute passed to the end is not looked at.
                Subgraph.endTreeElement(value: value)
                #expect(subgraph.treeRoot?.flags == 0xffff_fff1)
                Subgraph.endTreeElement(value: other)
                #expect(subgraph.treeRoot?._value == .nil)
                Subgraph.endTreeElement(value: value)
                #expect(subgraph.treeRoot?._value == .nil)
            }
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    // The exit status is the check.
    @Test
    func nothingHappensWithoutACurrentSubgraph() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            let value = subgraph.apply { Attribute(value: 1) }
            Subgraph.current = nil
            Subgraph.beginTreeElement(value: value, flags: 1)
            Subgraph.endTreeElement(value: value)
            #expect(subgraph.treeRoot?.flags == 0)
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    @Test
    func anInvalidatedSubgraphForgetsItsElements() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            let element = subgraph.apply {
                Subgraph.beginTreeElement(value: Attribute(value: 1), flags: 5)
                return subgraph.treeRoot!
            }
            subgraph.invalidate()
            #expect(subgraph.treeRoot == nil)
            #expect(element._value == .nil)
            #expect(element.type == nil)
            #expect(element.flags == 0)
            #expect(element.parent == nil)
            subgraph.apply {
                Subgraph.beginTreeElement(value: Attribute(value: 2), flags: 6)
                #expect(subgraph.treeRoot == nil)
            }
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    @Test
    func aDeferralKeepsTheElementsAndGoesOnRecording() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            let value = subgraph.apply {
                let value = Attribute(value: 1)
                Subgraph.beginTreeElement(value: value, flags: 5)
                return value
            }
            graph.withoutSubgraphInvalidation {
                subgraph.invalidate()
                #expect(subgraph.treeRoot?.flags == 5)
                subgraph.apply {
                    Subgraph.beginTreeElement(value: value, flags: 6)
                    #expect(subgraph.treeRoot?.flags == 6)
                    #expect(subgraph.treeRoot?.parent?.flags == 5)
                    Subgraph.endTreeElement(value: value)
                    #expect(flags(subgraph.treeRoot!.children) == [6])
                }
                #expect(subgraph.treeRoot?.flags == 5)
            }
            #expect(subgraph.treeRoot == nil)
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    // The record of a released subgraph stays while the deferral lasts, and its address is free for another one.
    @Test
    func aSubgraphAtAReusedAddressStartsItsOwnTree() async {
        await #expect(processExitsWith: .success) {
            Subgraph.setShouldRecordTree()
            let graph = Graph()
            var released: Subgraph? = Subgraph(graph: graph)
            let element = released!.apply {
                Subgraph.beginTreeElement(value: Attribute(value: 1), flags: 5)
                return released!.treeRoot!
            }
            var made: [Subgraph] = []
            graph.withoutSubgraphInvalidation {
                released = nil
                #expect(element.flags == 5)
                // Enough for the allocator to hand out the released address again; only then can this fail.
                made = (0 ..< 1000).map { _ in Subgraph(graph: graph) }
                #expect(made.allSatisfy { $0.treeRoot?.parent == nil && $0.treeRoot?.flags == 0 })
            }
            #expect(element.flags == 0)
            #expect(made.allSatisfy { $0.treeRoot != nil })
            withExtendedLifetime(graph) {}
        }
    }

    @Test
    func childrenAreListedNewestFirst() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            subgraph.apply {
                let value = Attribute(value: 1)
                for number: UInt32 in [1, 2] {
                    Subgraph.beginTreeElement(value: value, flags: number)
                    Subgraph.endTreeElement(value: value)
                }
                let root = subgraph.treeRoot!
                #expect(root.value == nil)
                #expect(flags(root.children) == [2, 1])
                #expect(flags(root.localChildren) == [2, 1])

                // GUESS: also before the first step.
                var later = root.children
                Subgraph.beginTreeElement(value: value, flags: 3)
                #expect(subgraph.treeRoot?.value == value.identifier)
                #expect(later.next()?.flags == 2)
                #expect(later.next()?.flags == 1)
                #expect(later.next() == nil)
                #expect(later.next() == nil)
                #expect(flags(root.children) == [3, 2, 1])
                Subgraph.endTreeElement(value: value)

                // An iterator of a destroyed record lists nothing.
                let kept = root.children
                subgraph.invalidate()
                #expect(flags(kept) == [])
                #expect(flags(root.children) == [])
            }
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    @Test
    func valuesAreListedNewestFirstWithACopyOfTheKey() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            subgraph.apply {
                let value = Attribute(value: 1)
                let text = Attribute(value: "")
                // Outside any element begun here: on the one the subgraph started with.
                Subgraph.addTreeValue(value, forKey: "outside", flags: 0)
                let top = subgraph.treeRoot!
                Subgraph.beginTreeElement(value: value, flags: 0)
                let element = subgraph.treeRoot!
                let key = strdup("key")!
                Subgraph.addTreeValue(value, forKey: key, flags: 0xffff_fff2)
                key.pointee = CChar(UInt8(ascii: "X"))
                free(key)
                Subgraph.addTreeValue(text, forKey: "", flags: 1)
                // GUESS: a later value is not listed.
                var later = element.values
                Subgraph.addTreeValue(text, forKey: "", flags: 1)
                __OAGSubgraphAddTreeValue(.nil, Metadata(Int.self), nil, 2)

                let values = Array(element.values)
                #expect(values.map(\.flags) == [2, 1, 1, 0xffff_fff2])
                #expect(values.map { $0.key.map { String(cString: $0) } } == [nil, "", "", "key"])
                #expect(values.map(\.value) == [.nil, text.identifier, text.identifier, value.identifier])
                #expect(values.last?.type == Metadata(Int.self))
                #expect(values.dropFirst().first?.type == Metadata(String.self))
                #expect(Array(top.values).map(\.flags) == [0])
                #expect(later.next()?.flags == 1)
                #expect(later.next()?.flags == 0xffff_fff2)
                #expect(later.next() == nil)
                #expect(later.next() == nil)

                subgraph.invalidate()
                #expect(Array(element.values).isEmpty)
                #expect(values[3].key == nil)
                #expect(values[3].value == .nil)
                #expect(values[3].type == nil)
                #expect(values[3].flags == 0)
            }
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    @Test
    func nodesAreTheAttributesMadeInTheElementOldestFirst() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            subgraph.apply {
                let before = Attribute(value: 0)
                Subgraph.beginTreeElement(value: before, flags: 0)
                let element = subgraph.treeRoot!
                let first = Attribute(value: 1)
                var inner: Attribute<Int>?
                let rule = Attribute(Making { inner = $0 })
                _ = rule.value
                let offset = first.unsafeOffset(at: 0, as: Int.self)
                let indirect = IndirectAttribute(source: first)
                var later = element.nodes
                let soFar = Array(IteratorSequence(AnyIterator { later.next() }))
                let last = Attribute(value: 2)
                #expect(later.next() == last.identifier)
                #expect(later.next() == nil)
                Subgraph.endTreeElement(value: before)
                let after = Attribute(value: 3)

                let nodes = [first.identifier, rule.identifier, inner!.identifier, last.identifier]
                #expect(Array(element.nodes) == nodes)
                #expect(Array(subgraph.treeRoot!.nodes) == [before.identifier, after.identifier])
                #expect(soFar == Array(nodes.dropLast()))

                // A destroyed attribute stays listed, in the record of another subgraph too.
                let other = Subgraph(graph: graph)
                let gone = other.apply { Attribute(value: 4) }
                let kept = other.treeRoot!
                graph.withoutSubgraphInvalidation {
                    other.invalidate()
                    let more = other.apply { Attribute(value: 5) }
                    #expect(Array(kept.nodes) == [gone.identifier, more.identifier])
                }
                #expect(Array(kept.nodes).isEmpty)
                withExtendedLifetime((offset, indirect, other)) {}
            }
            withExtendedLifetime((graph, subgraph)) {}
        }
    }

    @Test
    func ownedSubgraphsFollowTheOwnChildrenNewestFirst() async {
        await #expect(processExitsWith: .success) {
            let (graph, subgraph) = makeRecordedSubgraph()
            let older = Subgraph(graph: graph)
            let newer = Subgraph(graph: graph)
            let (element, first, second) = makeOwner(graph, subgraph)
            let own = element.children.first { _ in true }!.value
            let before = element.children
            var ended = element.children
            #expect(ended.next()?.value == own)
            #expect(ended.next() == nil)
            newer.setTreeOwner(first.identifier)
            older.setTreeOwner(second.identifier)

            #expect(owners(element) == [own, first.identifier, second.identifier])
            #expect(Array(element.localChildren).map(\.value) == owners(element))
            #expect(newer.treeRoot?.value == first.identifier)
            #expect(newer.treeRoot?.parent == nil)
            #expect(Array(before).map(\.value) == owners(element))
            #expect(ended.next() == nil)

            // A subgraph owned by a node of an owned one.
            let deeper = Subgraph(graph: graph)
            let node = newer.apply { Attribute(value: 3) }
            deeper.setTreeOwner(node.identifier)
            #expect(owners(element.children.first { $0.value == first.identifier }!) == [node.identifier])

            // Not listed while something is open in it, and its owner cannot be set then.
            newer.apply { Subgraph.beginTreeElement(value: first, flags: 2) }
            #expect(owners(element) == [own, second.identifier])
            newer.setTreeOwner(second.identifier)
            #expect(newer.treeRoot?.value == first.identifier)
            newer.apply { Subgraph.endTreeElement(value: first) }
            #expect(newer.treeRoot?.value == first.identifier)
            #expect(owners(element) == [own, first.identifier, second.identifier])

            // Another owner replaces the one before, and nil takes it off the list.
            newer.setTreeOwner(second.identifier)
            #expect(owners(element) == [own, second.identifier, second.identifier])
            newer.setTreeOwner(.nil)
            #expect(owners(element) == [own, second.identifier])
            #expect(newer.treeRoot?.value == nil)
            withExtendedLifetime((graph, subgraph, older, newer)) {}
        }
    }

    @Test
    func theOwnerDecidesWhereASubgraphIsListed() async {
        await #expect(processExitsWith: .success) {
            // Made before recording: its first element is the first one begun in it.
            unsetenv("OAG_TREE")
            let graph = Graph()
            let late = Subgraph(graph: graph)
            Subgraph.setShouldRecordTree()
            let subgraph = Subgraph(graph: graph)
            let other = Graph()
            let foreign = Subgraph(graph: other)
            let (element, first, second) = makeOwner(graph, subgraph)
            let own = element.children.first { _ in true }!.value

            foreign.setTreeOwner(first.identifier)
            #expect(foreign.treeRoot?.value == first.identifier)
            #expect(owners(element) == [own])

            late.apply { Subgraph.beginTreeElement(value: second, flags: 0) }
            #expect(owners(element) == [own, second.identifier])
            late.invalidate()
            #expect(owners(element) == [own])

            let offset = subgraph.apply { first.unsafeOffset(at: 0, as: Int.self) }
            let made = Subgraph(graph: graph, attribute: offset.identifier)
            #expect(owners(element) == [own, offset.identifier])
            let indirect = subgraph.apply { IndirectAttribute(source: offset).identifier }
            // GUESS: through more than one step.
            made.setTreeOwner(indirect)
            #expect(owners(element) == [own, indirect])

            // The node of a subgraph that is gone lists nothing.
            let gone = Subgraph(graph: graph)
            let stale = gone.apply { Attribute(value: 4) }
            gone.invalidate()
            // GUESS: an owner whose subgraph is gone.
            made.setTreeOwner(stale.identifier)
            #expect(made.treeRoot?.value == stale.identifier)
            #expect(owners(element) == [own])

            // Invalidated in a deferral, it leaves at once and cannot come back, while its own tree stays.
            let doomed = Subgraph(graph: graph)
            doomed.setTreeOwner(first.identifier)
            #expect(owners(element) == [own, first.identifier])
            graph.withoutSubgraphInvalidation {
                doomed.invalidate()
                #expect(owners(element) == [own])
                // GUESS: it takes the value and stays off the list.
                doomed.setTreeOwner(second.identifier)
                #expect(doomed.treeRoot?.value == second.identifier)
                #expect(owners(element) == [own])
            }

            // A subgraph may be owned by an attribute of its own.
            let node = made.apply { Attribute(value: 3) }
            made.setTreeOwner(node.identifier)
            #expect(owners(made.treeRoot!) == [node.identifier])

            made.setTreeOwner(first.identifier)
            let root = made.treeRoot!
            subgraph.invalidate()
            #expect(owners(element).isEmpty)
            #expect(root.value == first.identifier)
            withExtendedLifetime((graph, other, late, subgraph, foreign, made)) {}
        }
    }
}
#endif
