//
//  Graph.swift
//  OpenAttributeGraph
//
//  Audited for 3.2.1
//  Status: WIP

public import OpenAttributeGraphCxx

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// The importer's conformances belong to no module: these give the library its own, which clients of the framework link.
extension Graph: @retroactive Equatable {
    public static func == (lhs: Graph, rhs: Graph) -> Bool {
        lhs === rhs
    }
}

// Core Foundation types are Hashable by identity on Apple platforms only.
#if !canImport(Darwin)
extension Graph: @retroactive Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}
#endif

extension Graph {
    public static func typeIndex(
        ctx: GraphContext,
        body: _AttributeBody.Type,
        valueType: Metadata,
        flags: _AttributeType.Flags,
        update: AttributeUpdateBlock
    ) -> Int {
        retainedTypeIndex(body: body, valueType: valueType, flags: flags, update: update)
    }

    // No rule type depends on a graph, and a subgraph whose graph was released has no context to pass.
    static func retainedTypeIndex(
        body: _AttributeBody.Type,
        valueType: Metadata,
        flags: _AttributeType.Flags,
        update: AttributeUpdateBlock
    ) -> Int {
        let box = GraphRuleType(
            body: body,
            valueType: valueType.rawValue,
            flags: flags,
            update: update()
        )
        return box.retainedIndex()
    }
}

private final class GraphRuleType {
    let body: _AttributeBody.Type
    let valueType: UnsafePointer<_Metadata>
    // The rule's type flags: `.mainThread` rules are evaluated through the graph's main thread handler.
    let flags: _AttributeType.Flags
    let update: (UnsafeMutableRawPointer, AnyAttribute) -> Void

    init(
        body: _AttributeBody.Type,
        valueType: UnsafePointer<_Metadata>,
        flags: _AttributeType.Flags,
        update: @escaping (UnsafeMutableRawPointer, AnyAttribute) -> Void
    ) {
        self.body = body
        self.valueType = valueType
        self.flags = flags
        self.update = update
    }

    // Swift metadata pointers are aligned; bit zero identifies a retained rule type.
    func retainedIndex() -> Int {
        Int(bitPattern: Unmanaged.passRetained(self).toOpaque()) | 1
    }
}

private func graphRuleType(_ index: Int) -> GraphRuleType {
    Unmanaged<GraphRuleType>.fromOpaque(UnsafeRawPointer(bitPattern: index & ~1)!).takeUnretainedValue()
}

// Each attribute holds a reference to its rule type, so the one `typeIndex` returns can be given up after creating.
@_cdecl("OAGSwiftRetainRuleType")
func OAGSwiftRetainRuleType(_ index: Int) {
    _ = Unmanaged.passUnretained(graphRuleType(index)).retain()
}

@_cdecl("OAGSwiftReleaseRuleType")
func OAGSwiftReleaseRuleType(_ index: Int) {
    Unmanaged.passUnretained(graphRuleType(index)).release()
}

@_cdecl("OAGSwiftRuleValueMetadata")
func OAGSwiftRuleValueMetadata(_ index: Int) -> UnsafeRawPointer {
    UnsafeRawPointer(graphRuleType(index).valueType)
}

@_cdecl("OAGSwiftRuleBodyMetadata")
func OAGSwiftRuleBodyMetadata(_ index: Int) -> UnsafeRawPointer {
    UnsafeRawPointer(Metadata(graphRuleType(index).body).rawValue)
}

// For the "self-type" and "value-type" of a frame description.
@_cdecl("OAGSwiftCopyTypeObject")
func OAGSwiftCopyTypeObject(_ type: UnsafeRawPointer) -> UnsafeRawPointer {
    let object = unsafeBitCast(type, to: Any.Type.self) as AnyObject
    return UnsafeRawPointer(Unmanaged.passRetained(object).toOpaque())
}

// For graph descriptions. A body without a description of its own is named by its type.
@_cdecl("OAGSwiftCopyDescription")
func OAGSwiftCopyDescription(
    _ type: UnsafeRawPointer,
    _ value: UnsafeRawPointer,
    _ isBody: Bool
) -> UnsafeMutablePointer<CChar>? {
    func describe<T>(_: T.Type) -> String? {
        if isBody, !((T.self as Any.Type) is any CustomStringConvertible.Type) { return nil }
        let value = value.assumingMemoryBound(to: T.self).pointee
        // What the description reads is no input of a running rule.
        return Graph.withoutUpdate { String(describing: value) }
    }
    return _openExistential(unsafeBitCast(type, to: Any.Type.self), do: describe).map { strdup($0) }
}

// For the "flags" of a type in a graph description.
@_cdecl("OAGSwiftComparisonMode")
func OAGSwiftComparisonMode(_ type: UnsafeRawPointer) -> UInt32 {
    let body = unsafeBitCast(type, to: Any.Type.self) as? any _AttributeBody.Type
    return UInt32(body?.comparisonMode.rawValue ?? 0)
}

@_cdecl("OAGSwiftRuleFlags")
func OAGSwiftRuleFlags(_ index: Int) -> UInt32 {
    graphRuleType(index).flags.rawValue
}

@_cdecl("OAGSwiftUpdateRule")
func OAGSwiftUpdateRule(_ index: Int, _ body: UnsafeMutableRawPointer, _ attribute: UInt32) {
    let rule = graphRuleType(index)
    let attribute = AnyAttribute(rawValue: attribute)
    guard rule.flags.contains(.mainThread),
          let handler = MainThreadHandler.current,
          handler.graph === attribute.graph else {
        rule.update(body, attribute)
        return
    }
    // The handler decides where the closure runs, possibly on another thread. The closure must see the same
    // graph update and the same updating attribute as the rule would have seen here, and what it uses there stays
    // until the rule of this thread ends.
    let update = Graph.clearUpdate()
    let uses = OAGGraphCurrentThreadUses()
    var modified = AnyAttribute.currentWasModified
    handler.run {
        let outerUses = OAGGraphExchangeThreadUses(uses)
        let outerUpdate = Graph.clearUpdate()
        Graph.setUpdate(update)
        var subgraph = Subgraph.current.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
        let outerAttribute = OAGGraphExchangeUpdatingAttribute(attribute, &subgraph, &modified)
        defer {
            _ = OAGGraphExchangeUpdatingAttribute(outerAttribute, &subgraph, &modified)
            Graph.setUpdate(outerUpdate)
            _ = OAGGraphExchangeThreadUses(outerUses)
        }
        rule.update(body, attribute)
    }
}

@_cdecl("OAGSwiftDestroyBody")
func OAGSwiftDestroyBody(_ index: Int, _ body: UnsafeMutableRawPointer) {
    let type = graphRuleType(index).body
    if type._hasDestroySelf {
        type._destroySelf(body)
    }
}

@_cdecl("OAGSwiftMainThreadHandlerGraph")
func OAGSwiftMainThreadHandlerGraph() -> UnsafeRawPointer? {
    MainThreadHandler.current.map { UnsafeRawPointer(Unmanaged.passUnretained($0.graph).toOpaque()) }
}

// Only called when the handler graph above is not nil.
@_cdecl("OAGSwiftRunOnMainThread")
func OAGSwiftRunOnMainThread(_ function: @convention(c) (UnsafeRawPointer) -> Void, _ context: UnsafeRawPointer) {
    MainThreadHandler.current!.run { function(context) }
}


/// The handler installed by `Graph.withMainThreadHandler(_:do:)` on the current thread.
private final class MainThreadHandler {
    let graph: Graph
    let run: (() -> Void) -> Void

    init(graph: Graph, run: @escaping (() -> Void) -> Void) {
        self.graph = graph
        self.run = run
    }

    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()

    static var current: MainThreadHandler? {
        get {
            pthread_getspecific(key).map { Unmanaged<MainThreadHandler>.fromOpaque($0).takeUnretainedValue() }
        }
        set {
            pthread_setspecific(key, newValue.map { Unmanaged.passUnretained($0).toOpaque() })
        }
    }
}

@_silgen_name("OAGGraphExchangeUpdatingAttribute")
private func OAGGraphExchangeUpdatingAttribute(
    _ attribute: AnyAttribute,
    _ subgraph: inout UnsafeRawPointer?,
    _ modified: inout Bool
) -> AnyAttribute

@_silgen_name("OAGGraphCurrentThreadUses")
private func OAGGraphCurrentThreadUses() -> UnsafeMutableRawPointer

@_silgen_name("OAGGraphExchangeThreadUses")
private func OAGGraphExchangeThreadUses(_ uses: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

@_silgen_name("OAGGraphSetInvalidationCallback")
private func OAGGraphSetInvalidationCallback(
    graph: Graph,
    _ callback: @escaping (AnyAttribute) -> Void
)

@_silgen_name("OAGGraphSetUpdateCallback")
private func OAGGraphSetUpdateCallback(
    graph: Graph,
    _ callback: @escaping () -> Void
)

@_silgen_name("OAGGraphWithoutUpdate")
private func OAGGraphWithoutUpdate(_ body: () -> Void)

extension Graph {
    /// Runs `body` with no current attribute: what it reads is no input, and it cannot set the output of a rule.
    public static func withoutUpdate<V>(_ body: () -> V) -> V {
        var result: V?
        OAGGraphWithoutUpdate { result = body() }
        return result!
    }

    public func withoutSubgraphInvalidation<V>(_ body: () -> V) -> V {
        let wasDeferring = beginDeferringSubgraphInvalidation()
        defer { endDeferringSubgraphInvalidation(wasDeferring: wasDeferring) }
        return body()
    }

    /// Runs `body` with `deadline`, in mach time, as the deadline of this graph, then restores the previous one.
    public func withDeadline<V>(
        _ deadline: UInt64,
        _ body: () -> V
    ) -> V {
        let previous = __OAGGraphGetDeadline(self)
        __OAGGraphSetDeadline(self, deadline)
        defer { __OAGGraphSetDeadline(self, previous) }
        return body()
    }

    public func onInvalidation(_ callback: @escaping (AnyAttribute) -> Void) {
        OAGGraphSetInvalidationCallback(graph: self, callback)
    }

    public func onUpdate(_ callback: @escaping () -> Void) {
        OAGGraphSetUpdateCallback(graph: self, callback)
    }

    /// Runs `body` with `handler` installed on the current thread.
    ///
    /// While it is installed, every rule of this graph that is flagged `.mainThread` and evaluated on this thread
    /// is passed to `handler` as a closure instead of being run directly. The handler runs the closure (typically
    /// on the main thread, and before it returns). The `destroy()` and deinitializers of this graph's invalidated
    /// attributes are passed to it the same way.
    public func withMainThreadHandler(_ handler: (() -> Void) -> Void, do body: () -> Void) {
        withoutActuallyEscaping(handler) { handler in
            let installed = MainThreadHandler(graph: self, run: handler)
            let previous = MainThreadHandler.current
            MainThreadHandler.current = installed
            defer { MainThreadHandler.current = previous }
            withExtendedLifetime(installed) { body() }
        }
    }
}

// The C entry point, with each closure as two words. The argument order was measured on macOS.
@_silgen_name("OAGGraphWithMainThreadHandler")
public func OAGGraphWithMainThreadHandler(_ graph: Graph, _ body: () -> Void, _ handler: (() -> Void) -> Void) {
    graph.withMainThreadHandler(handler, do: body)
}

extension Graph {
    @_transparent
    public func startProfiling() {
        __OAGGraphStartProfiling(self)
    }

    @_transparent
    public func stopProfiling() {
        __OAGGraphStopProfiling(self)
    }

    @_transparent
    public func resetProfile() {
        __OAGGraphResetProfile(self)
    }

    public static func startProfiling() {
        __OAGGraphStartProfiling(nil)
    }

    public static func stopProfiling() {
        __OAGGraphStopProfiling(nil)
    }

    public static func resetProfile() {
        __OAGGraphResetProfile(nil)
    }
}

extension Graph {
    @_transparent
    public var mainUpdates: Int { numericCast(counter(for: .mainThreadUpdates)) }
}

extension Graph {
    // NOTE: Currently Swift does not support generic computed variable
    @_silgen_name("OAGGraphGetOutputValue")
    @inline(__always)
    @inlinable
    public static func outputValue<Value>() -> UnsafePointer<Value>?

    @_silgen_name("OAGGraphSetOutputValue")
    @inline(__always)
    @inlinable
    public static func setOutputValue<Value>(_ value: UnsafePointer<Value>)
}

extension Graph {
    @_transparent
    public static func anyInputsChanged(excluding excludedInputs: [AnyAttribute]) -> Bool {
        return __OAGGraphAnyInputsChanged(excludedInputs, excludedInputs.count)
    }
}

import Foundation

private func string(_ text: CFString) -> String {
    #if canImport(ObjectiveC)
    text as NSString as String
    #else
    unsafeBitCast(text, to: NSString.self) as String
    #endif
}

extension Graph {
    /// The attributes of this graph and their inputs in the DOT language.
    public func graphvizDescription(includeValues: Bool) -> String {
        string(__OAGGraphCopyGraphvizDescription(self, includeValues))
    }

    public func print(includeValues: Bool) {
        Swift.print(graphvizDescription(includeValues: includeValues))
    }

    /// The rules that this thread is running, innermost first, with the inputs of the innermost. Empty outside one.
    public static func stackDescription(maxFrames: Int) -> String {
        string(__OAGGraphCopyStackDescription(maxFrames))
    }

    public static func printStack(maxFrames: Int) {
        Swift.print(stackDescription(maxFrames: maxFrames))
    }
}

extension Graph {
    /// Writes the "graph/dict" description of this graph to a JSON file in the temporary directory. Does nothing
    /// without the Objective-C Foundation.
    public func archiveJSON(name: String?) {
        __OAGGraphArchiveGraphJSON(self, (name ?? "graph") + ".ag-json")
    }
}
