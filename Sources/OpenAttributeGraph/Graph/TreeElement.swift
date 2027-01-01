//
//  TreeElement.swift
//  OpenAttributeGraph

public import OpenAttributeGraphCxx

extension TreeElement {
    /// The attribute the element was begun with, or was given as its owner.
    public var value: AnyAttribute? {
        let value = _value
        return value == .nil ? nil : value
    }

    /// The same children as ``children``, listed through the other exported function.
    public var localChildren: LocalChildren {
        LocalChildren(base: children)
    }

    public struct LocalChildren: Sequence, IteratorProtocol {
        public var base: TreeElementChildIterator

        public mutating func next() -> TreeElement? {
            base._nextLocal()
        }
    }
}

extension TreeElementChildIterator: @retroactive Sequence, @retroactive IteratorProtocol {}
extension TreeElementValueIterator: @retroactive Sequence, @retroactive IteratorProtocol {}

extension TreeElementNodeIterator: @retroactive Sequence, @retroactive IteratorProtocol {
    public mutating func next() -> AnyAttribute? {
        let node = _next()
        return node == .nil ? nil : node
    }
}
