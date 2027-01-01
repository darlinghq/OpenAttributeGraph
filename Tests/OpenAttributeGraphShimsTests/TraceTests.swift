//
//  TraceTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class TraceLog {
    var calls: [String] = []
    var graphs: [ObjectIdentifier: String] = [:]

    func take() -> [String] {
        defer { calls = [] }
        return calls
    }
}

/// A trace and its context, never freed: a graph may call them until it is released.
private final class Tracer {
    let name: String
    let log: TraceLog
    let trace = UnsafeMutablePointer<OAGTrace>.allocate(capacity: 1)
    /// Run by the next call of that kind.
    var actions: [String: () -> Void] = [:]
    var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    init(_ name: String, _ log: TraceLog) {
        self.name = name
        self.log = log
        var value = OAGTrace()
        value.begin_trace = { Tracer.record($0, "begin", $1) }
        value.end_trace = { Tracer.record($0, "end", $1) }
        value.destroy_graph = { Tracer.record($0, "destroy", $1) }
        value.custom_event = { context, graph, name, value, type in
            let number = type.type == Int.self ? value.load(as: Int.self) : -1
            Tracer.record(context, "custom", graph, " \(String(cString: name)) \(number)")
        }
        value.named_event = { context, graph, id, count, _, _, _ in
            Tracer.record(context, "named", graph, " \(id) \(count)")
        }
        value.events = .named
        trace.initialize(to: value)
        _ = Unmanaged.passRetained(self)
    }

    static func record(_ context: UnsafeMutableRawPointer?, _ call: String, _ graph: Graph, _ detail: String = "") {
        let tracer = Unmanaged<Tracer>.fromOpaque(context!).takeUnretainedValue()
        let graphName = tracer.log.graphs[ObjectIdentifier(graph)].map { " \($0)" } ?? ""
        tracer.log.calls.append("\(tracer.name) \(call)\(detail)\(graphName)")
        tracer.actions.removeValue(forKey: call)?()
    }

    @discardableResult
    func add(to graph: Graph) -> UniqueID {
        graph.addTrace(trace, context: context)
    }

    func set(on graph: Graph) {
        __OAGGraphSetTrace(graph, trace, context)
    }
}

private struct SendingRule: StatefulRule {
    typealias Value = Int

    let graph: Graph

    mutating func updateValue() {
        graph.addTraceEvent("rule", value: 1)
        value = 1
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct TraceTests {
    private let log = TraceLog()

    @Test
    func addedTracesBeginAndEnd() {
        let graph = Graph()
        let shared = Graph(shared: graph)
        let a = Tracer("A", log)
        #expect(!__OAGGraphIsTracingActive(graph))
        let id = a.add(to: graph)
        #expect(__OAGGraphIsTracingActive(shared))
        #expect(!__OAGGraphIsTracingActive(Graph()))
        Graph().removeTrace(traceID: id)
        #expect(log.take() == ["A begin"])
        shared.removeTrace(traceID: id)
        graph.removeTrace(traceID: id)
        #expect(log.take() == ["A end"])
        #expect(!__OAGGraphIsTracingActive(graph))
        #expect(__OAGGraphCopyTracePath(graph) == nil)
    }

    @Test
    func setTraceReplacesOnlyTheSetOne() {
        let graph = Graph()
        let (a, b, c) = (Tracer("A", log), Tracer("B", log), Tracer("C", log))
        let id = a.add(to: graph)
        b.set(on: graph)
        c.set(on: graph)
        __OAGGraphResetTrace(graph)
        graph.removeTrace(traceID: id)
        #expect(log.take() == ["A begin", "B begin", "B end", "C begin", "C end", "A end"])
    }

    @Test
    func invalidationTellsAllBeforeItEndsThem() {
        let graph = Graph()
        Tracer("A", log).add(to: graph)
        Tracer("B", log).set(on: graph)
        graph.invalidate()
        #expect(log.take() == ["A begin", "B begin", "B destroy", "A destroy", "A end", "B end"])
    }

    @Test
    func invalidationOfASharedContext() {
        let graph = Graph()
        let shared = Graph(shared: graph)
        log.graphs = [ObjectIdentifier(graph): "first", ObjectIdentifier(shared): "shared"]
        Tracer("A", log).add(to: graph)
        Tracer("B", log).add(to: shared)
        _ = log.take()
        shared.invalidate()
        #expect(log.take() == ["B destroy shared", "A destroy shared"])
        #expect(__OAGGraphIsTracingActive(graph))
        graph.invalidate()
        #expect(log.take() == ["B destroy first", "A destroy first", "A end first", "B end first"])
    }

    @Test
    func releaseEndsTheTraceWithTheLastContext() {
        var graph: Graph? = Graph()
        var shared: Graph? = Graph(shared: graph!)
        Tracer("A", log).add(to: shared!)
        // Optimized code may release each of them before its nil.
        shared = nil
        graph = nil
        #expect(log.take() == ["A begin", "A destroy", "A destroy", "A end"])
    }

    @Test
    func endMaySetItsTraceAgain() {
        let graph = Graph()
        let (a, b) = (Tracer("A", log), Tracer("B", log))
        a.set(on: graph)
        func again() {
            a.actions["end"] = {
                again()
                a.set(on: graph)
            }
        }
        again()
        _ = log.take()
        __OAGGraphResetTrace(graph)
        #expect(log.take() == ["A end", "A begin"])
        b.set(on: graph)
        #expect(log.take() == ["A end", "A begin", "B begin"])
        a.actions = [:]
    }

    @Test
    func beginAndEndMayChangeTraces() {
        let graph = Graph()
        let (a, b) = (Tracer("A", log), Tracer("B", log))
        var other: UniqueID?
        a.actions["begin"] = { other = b.add(to: graph) }
        let id = a.add(to: graph)
        a.actions["end"] = { graph.removeTrace(traceID: other!) }
        graph.removeTrace(traceID: id)
        #expect(log.take() == ["A begin", "B begin", "A end", "B end"])
    }

    @Test
    func destroyMayInvalidateRemoveAndAdd() {
        let graph = Graph()
        let (a, b, c) = (Tracer("A", log), Tracer("B", log), Tracer("C", log))
        a.add(to: graph)
        let id = b.add(to: graph)
        c.add(to: graph)
        _ = log.take()
        c.actions["destroy"] = {
            graph.removeTrace(traceID: id)
            Tracer("late", log).add(to: graph)
            graph.invalidate()
        }
        graph.invalidate()
        #expect(log.take() == ["C destroy", "B end", "A destroy", "A end", "C end"])
    }

    @Test
    func theLevelSelectsTheEvents() {
        let graph = Graph()
        let a = Tracer("A", log)
        a.add(to: graph)
        _ = log.take()
        for (level, expected) in [(0, []), (1, ["A custom e 3"]), (2, ["A custom e 3", "A named 9 0"])] {
            a.trace.pointee.events = TraceEvents(rawValue: UInt64(level))!
            graph.addTraceEvent("e", value: 3)
            __OAGGraphAddNamedTraceEvent(graph, 9, 0, nil, nil, 0)
            #expect(log.take() == expected)
        }
        // Not copied: what the caller clears is gone.
        a.trace.pointee.custom_event = nil
        a.trace.pointee.named_event = nil
        graph.addTraceEvent("e", value: 3)
        __OAGGraphAddNamedTraceEvent(graph, 9, 0, nil, nil, 0)
        #expect(log.take() == [])
    }

    @Test
    func eventsGoNewestFirstWithTheSendingHandle() {
        let graph = Graph()
        let shared = Graph(shared: graph)
        log.graphs = [ObjectIdentifier(shared): "shared"]
        Tracer("A", log).add(to: graph)
        Tracer("B", log).add(to: shared)
        _ = log.take()
        var number = 4
        withUnsafePointer(to: &number) { shared.addTraceEvent("e", context: $0) }
        #expect(log.take() == ["B custom e 4 shared", "A custom e 4 shared"])
        Graph().addTraceEvent("other", value: 1)
        graph.invalidate()
        _ = log.take()
        graph.addTraceEvent("late", value: 1)
        #expect(log.take() == [])
        shared.addTraceEvent("on", value: 2)
        #expect(log.take() == ["B custom on 2 shared", "A custom on 2 shared"])
    }

    @Test
    func aCallbackMayChangeTracesAndSend() {
        let graph = Graph()
        let (a, b, c) = (Tracer("A", log), Tracer("B", log), Tracer("C", log))
        a.add(to: graph)
        let id = b.add(to: graph)
        c.add(to: graph)
        _ = log.take()
        c.actions["custom"] = {
            graph.removeTrace(traceID: id)
            Tracer("D", log).add(to: graph)
            graph.addTraceEvent("nested", value: 2)
        }
        graph.addTraceEvent("e", value: 1)
        #expect(log.take() == ["C custom e 1", "B end", "D begin", "D custom nested 2", "C custom nested 2",
                               "A custom nested 2", "A custom e 1"])
    }

    @Test
    func aCallbackMayInvalidate() {
        let (a, b) = (Tracer("A", log), Tracer("B", log))
        let other = Graph()
        a.add(to: other)
        b.add(to: other)
        _ = log.take()
        b.actions["custom"] = { other.invalidate() }
        other.addTraceEvent("e", value: 1)
        #expect(log.take() == ["B custom e 1", "B destroy", "A destroy", "A end", "B end"])
    }

    @Test
    func whatACallbackReadsIsNoInput() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let a = Tracer("A", log)
        subgraph.apply {
            let hidden = Attribute(value: 1)
            let rule = Attribute(SendingRule(graph: graph))
            a.add(to: graph)
            a.actions["custom"] = { _ = hidden.value }
            _ = log.take()
            #expect(rule.value == 1)
            hidden.value = 2
            #expect(rule.value == 1)
        }
        #expect(log.take() == ["A custom rule 1"])
    }

    @Test
    func namedEventsAreRegisteredAnew() throws {
        let first = __OAGGraphRegisterNamedTraceEvent("layout", "tests")
        let second = __OAGGraphRegisterNamedTraceEvent("layout", "tests")
        let bare = __OAGGraphRegisterNamedTraceEvent("layout", nil)
        #expect(first != 0)
        #expect(second == first + 1)
        #expect(bare == second + 1)
        #expect(String(cString: try #require(__OAGGraphGetTraceEventName(first))) == "layout")
        #expect(String(cString: try #require(__OAGGraphGetTraceEventSubsystem(first))) == "tests")
        #expect(__OAGGraphGetTraceEventSubsystem(bare) == nil)
        #expect(__OAGGraphGetTraceEventName(0) == nil)
        #expect(__OAGGraphGetTraceEventName(.max) == nil)
    }

    @Test
    func enabledIsTheAnswerOfATrace() {
        let graph = Graph()
        let a = Tracer("A", log)
        #expect(!__OAGGraphTraceEventEnabled(graph, 7))
        a.trace.pointee.named_event_enabled = { _, id in id == 7 }
        a.add(to: graph)
        #expect(__OAGGraphTraceEventEnabled(graph, 7))
        #expect(!__OAGGraphTraceEventEnabled(graph, 8))
        _ = log.take()
        __OAGGraphAddNamedTraceEvent(graph, 8, 0, nil, nil, 0)
        #expect(log.take() == ["A named 8 0"])
        let b = Tracer("B", log)
        b.trace.pointee.named_event_enabled = { _, id in id == 9 }
        b.add(to: graph)
        #expect(__OAGGraphTraceEventEnabled(graph, 7))
        #expect(__OAGGraphTraceEventEnabled(graph, 9))
        b.trace.pointee.events = .custom
        #expect(!__OAGGraphTraceEventEnabled(graph, 9))
    }

    #if os(Linux) || os(macOS)
    @Test
    func settingNoTraceIsAnError() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            __OAGGraphSetTrace(Graph(), nil, nil)
        }
    }
    #endif
}
