//
//  Graph+Trace.swift
//  OpenAttributeGraph

public import OpenAttributeGraphCxx

extension Graph {
    /// Hands `value` to the `custom_event` callbacks of the graph's traces.
    public func addTraceEvent<A>(_ event: UnsafePointer<Int8>, value: A) {
        withUnsafePointer(to: value) { __OAGGraphAddTraceEvent(self, event, $0, Metadata(A.self)) }
    }

    public func addTraceEvent<A>(_ event: UnsafePointer<Int8>, context: UnsafePointer<A>) {
        __OAGGraphAddTraceEvent(self, event, context, Metadata(A.self))
    }

    /// Nil, as `OAGGraphCopyTracePath`: no trace is written to a file.
    public static var tracePath: String? { nil }
}
