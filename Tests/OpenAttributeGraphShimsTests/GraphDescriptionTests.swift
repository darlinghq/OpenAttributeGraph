//
//  GraphDescriptionTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

/// Reads `source`, then calls `body`.
private struct StackStep: Rule {
    let source: Attribute<Int>
    let body: () -> Void

    var value: Int {
        let read = source.value
        body()
        return read
    }
}

private struct StackOuter: Rule {
    static var flags: Flags { [] }

    let inner: Attribute<Int>

    var value: Int { inner.value }
}

private struct StackSelecting: StatefulRule {
    typealias Value = Int

    let first: Attribute<Int>
    let second: Attribute<Int>
    let readsSecond: Attribute<Bool>
    let body: () -> Void

    mutating func updateValue() {
        var sum = first.value
        if readsSecond.value { sum += second.value }
        body()
        value = sum
    }
}

private func line(_ attribute: AnyAttribute, _ types: String) -> String {
    "\(attribute.rawValue) \(types)"
}

/// What `body` writes to the standard output, along with whatever other threads write meanwhile.
private func standardOutput(_ body: () -> Void) -> String {
    let file = tmpfile()!
    defer { fclose(file) }
    fflush(nil)
    let saved = dup(1)
    dup2(fileno(file), 1)
    body()
    fflush(nil)
    dup2(saved, 1)
    close(saved)
    rewind(file)
    var bytes = [UInt8]()
    var byte = fgetc(file)
    while byte != EOF {
        bytes.append(UInt8(byte))
        byte = fgetc(file)
    }
    return String(decoding: bytes, as: UTF8.self)
}

private struct DotSum: Rule {
    let left: Attribute<Int>
    let right: Attribute<Int>

    var value: Int { left.value + right.value }
}

private struct DotStep: StatefulRule {
    typealias Value = Int
    let body: () -> Int

    mutating func updateValue() {
        value = body()
    }
}

private struct DotPair {
    var first: Int
    var second: Int
}

/// Reads `read` and sets `written` when it is described.
private struct DotReading: CustomStringConvertible {
    let read: Attribute<Int>
    let written: Attribute<Int>

    var description: String {
        written.value = read.value + 1
        return "read \(read.value)"
    }
}

private func node(_ attribute: AnyAttribute, _ label: String, _ style: String) -> String {
    "  _\(attribute.rawValue)[label=\"\(attribute.rawValue): \(label)\" \(style)];\n"
}

private func edge(_ from: AnyAttribute, _ to: AnyAttribute, _ options: String = "") -> String {
    "  _\(from.rawValue) -> _\(to.rawValue)[\(options)];\n"
}

#if canImport(Darwin)
private protocol FrameMarker {}

/// Reads `first`, then `second`, and calls `body` before and after.
private struct FrameRule: StatefulRule, FrameMarker {
    typealias Value = Int

    let first: Attribute<Int>
    let second: Attribute<Int>
    let body: () -> Void

    mutating func updateValue() {
        body()
        let sum = first.value + second.value
        body()
        value = sum
    }
}

private struct FramePair {
    var first: Int
    var second: Int
}

private struct FrameThroughOthers: Rule {
    let offset: Attribute<Int>
    let indirect: IndirectAttribute<Int>
    let body: () -> Void

    var value: Int {
        let sum = offset.value + indirect.wrappedValue
        body()
        return sum
    }
}

private func frame(_ index: Int?, graph: Graph? = nil) -> NSDictionary? {
    var options: [String: Any] = ["format": "stack/frame"]
    if let index { options["frame_index"] = index }
    return Graph.description(graph, options: options as NSDictionary) as? NSDictionary
}

private func keys(_ dictionary: NSDictionary?) -> Set<String> {
    Set(dictionary?.allKeys as? [String] ?? [])
}

private func number(_ dictionary: NSDictionary?, _ key: String) -> Int? {
    (dictionary?[key] as? NSNumber)?.intValue
}

private func dot(_ graph: Graph?, _ options: [DescriptionOption: Any]) -> String? {
    var all: [String: Any] = ["format": "graph/dot"]
    for (key, value) in options {
        all[key.rawValue as String] = value
    }
    return Graph.description(graph, options: all as NSDictionary) as? String
}

private func description(_ graph: Graph?, _ options: [String: Any] = [:]) -> NSDictionary? {
    var all = options
    all["format"] = "graph/dict"
    return Graph.description(graph, options: all as NSDictionary) as? NSDictionary
}

private func list(_ dictionary: NSDictionary?, _ key: String) -> [NSDictionary] {
    dictionary?[key] as? [NSDictionary] ?? []
}

private func temporaryFile(_ name: String) -> Data {
    FileManager.default.contents(atPath: (NSTemporaryDirectory() as NSString).appendingPathComponent(name)) ?? Data()
}

private func archivedGraphs(_ json: Data) -> [NSDictionary] {
    list((try? JSONSerialization.jsonObject(with: json)) as? NSDictionary, "graphs")
}

private func inputs(_ dictionary: NSDictionary?) -> [NSDictionary] {
    dictionary?["inputs"] as? [NSDictionary] ?? []
}
#endif

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct GraphDescriptionTests {
    @Test
    func stackDescriptionOutsideAnUpdateIsEmpty() {
        #expect(Graph.stackDescription(maxFrames: 4) == "")
    }

    @Test
    func stackDescriptionListsTheRunningRulesInnermostFirst() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            var texts: [Int: String] = [:]
            var printed = ""
            let input = Attribute(value: 1)
            let inner = Attribute(StackStep(source: input) {
                for limit in [8, 2, 1, 0, -1] {
                    texts[limit] = Graph.stackDescription(maxFrames: limit)
                }
                printed = standardOutput { Graph.printStack(maxFrames: 1) }
            })
            let middle = Attribute(StackOuter(inner: inner))
            let outer = Attribute(StackOuter(inner: middle))
            #expect(outer.value == 1)
            let first = "  #0: \(line(inner.identifier, "StackStep -> Int"))\n" +
                "  reads:\n" +
                "    \(line(input.identifier, "External<Int> -> Int")) (changed)\n"
            let second = "  #1: \(line(middle.identifier, "StackOuter -> Int"))\n"
            let third = "  #2: \(line(outer.identifier, "StackOuter -> Int"))\n"
            #expect(texts[8] == first + second + third)
            #expect(texts[-1] == first + second + third)
            #expect(texts[2] == first + second)
            #expect(texts[1] == first)
            #expect(texts[0] == first)
            #expect(printed.contains(first + "\n"))
            // Now the outer rules have their inputs brought up to date before they run.
            input.value = 2
            #expect(outer.value == 2)
            #expect(texts[8] == first + second + third)
        }
    }

    @Test
    func stackDescriptionMarksChangedInputsAndKeepsThoseOfTheRunBefore() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            var text = ""
            let first = Attribute(value: 1)
            let second = Attribute(value: 2)
            let flag = Attribute(value: true)
            let rule = Attribute(StackSelecting(first: first, second: second, readsSecond: flag) {
                text = Graph.stackDescription(maxFrames: 1)
            })
            func expected(_ inputs: [(AnyAttribute, String, Bool)]) -> String {
                "  #0: \(line(rule.identifier, "StackSelecting -> Int"))\n  reads:\n" +
                    inputs.map { "    \(line($0.0, "External<\($0.1)> -> \($0.1)"))\($0.2 ? " (changed)" : "")\n" }
                    .joined()
            }
            #expect(rule.value == 3)
            #expect(text == expected([
                (first.identifier, "Int", true), (second.identifier, "Int", true), (flag.identifier, "Bool", true),
            ]))
            first.value = 5
            #expect(rule.value == 7)
            #expect(text == expected([
                (first.identifier, "Int", true), (second.identifier, "Int", false), (flag.identifier, "Bool", false),
            ]))
            flag.value = false
            #expect(rule.value == 5)
            #expect(text == expected([
                (first.identifier, "Int", false), (second.identifier, "Int", false), (flag.identifier, "Bool", true),
            ]))
            first.value = 6
            #expect(rule.value == 6)
            #expect(text == expected([(first.identifier, "Int", true), (flag.identifier, "Bool", false)]))
        }
    }

    @Test
    func stackDescriptionUnderAMainThreadHandlerListsTheCallers() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            var text = ""
            let input = Attribute(value: 1)
            let inner = Attribute(StackStep(source: input) {
                text = Graph.stackDescription(maxFrames: -1)
            })
            let outer = Attribute(StackOuter(inner: inner))
            graph.withMainThreadHandler({ run in runOnAnotherThread(run) }) {
                #expect(outer.value == 1)
            }
            #expect(text.hasSuffix("\n  #1: \(line(outer.identifier, "StackOuter -> Int"))\n"))
        }
    }

    @Test
    func graphvizDescriptionOfAnEmptyGraph() {
        #expect(Graph().graphvizDescription(includeValues: true) == "digraph {\n}\n")
    }

    @Test
    func graphvizDescriptionListsNodesNewestFirstWithTheirInputs() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let input = Attribute(value: 1234)
            let other = Attribute(value: 4321)
            let sum = Attribute(DotSum(left: input, right: other))
            #expect(sum.value == 5555)
            let idle = Attribute(DotStep { input.value })
            let pair = Attribute(value: DotPair(first: 11, second: 22))
            let offset = pair[keyPath: \DotPair.second]
            let indirect = IndirectAttribute(source: input)
            let user = Attribute(DotStep { offset.value + indirect.wrappedValue })
            #expect(user.value == 1256)
            let box = indirect.identifier.rawValue
            func expected(changed: Bool, values: [String]) -> String {
                let red = changed ? " color=red" : ""
                let second = MemoryLayout<Int>.stride
                return "digraph {\n" +
                    node(user.identifier, "DotStep" + values[0], "style=\"bold\"" + red) +
                    edge(pair.identifier, user.identifier, " label=\"@\(second)\"") +
                    "  _\(box) -> _\(user.identifier.rawValue)[\(red) label=\"@0\"];\n" +
                    node(pair.identifier, "Set from outside" + values[1], "style=\"bold\"") +
                    node(idle.identifier, "DotStep", "style=\"dashed\" color=red") +
                    node(sum.identifier, "DotSum" + values[2], "style=\"bold\"" + red) +
                    edge(input.identifier, sum.identifier, red) +
                    edge(other.identifier, sum.identifier) +
                    node(other.identifier, "Set from outside" + values[3], "style=\"bold\"") +
                    node(input.identifier, "Set from outside" + values[4], "style=\"bold\"") +
                    "  _\(box)[label=\"\(box)\" shape=box];\n" +
                    "  _\(input.identifier.rawValue) -> _\(box)[label=\"@0\"];\n" +
                    "}\n"
            }
            let none = Array(repeating: "", count: 5)
            #expect(graph.graphvizDescription(includeValues: false) == expected(changed: false, values: none))
            let values = [" → 1256", " → DotPair(first: 11, second: 22)", " → 5555", " → 4321", " → 1234"]
            #expect(graph.graphvizDescription(includeValues: true) == expected(changed: false, values: values))
            input.value = 99
            #expect(graph.graphvizDescription(includeValues: false) == expected(changed: true, values: none))
            let printed = standardOutput { graph.print(includeValues: false) }
            #expect(printed.contains(expected(changed: true, values: none) + "\n"))
            withExtendedLifetime((idle, indirect)) {}
        }
    }

    @Test
    func graphvizDescriptionLeavesOutInvalidatedAttributes() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let input = Attribute(value: 1)
            let child = Subgraph(graph: graph)
            let gone = child.apply { Attribute(value: 2) }
            // The running rule keeps the attribute until its end.
            var inside = ""
            let rule = Attribute(DotStep {
                child.invalidate()
                inside = graph.graphvizDescription(includeValues: false)
                return 1
            })
            _ = rule.value
            let kept = node(input.identifier, "Set from outside", "style=\"bold\"") + "}\n"
            #expect(inside == "digraph {\n" +
                node(rule.identifier, "DotStep", "fillcolor=cyan style=\"dashed,filled\" color=red") + kept)
            #expect(graph.graphvizDescription(includeValues: false) ==
                "digraph {\n" + node(rule.identifier, "DotStep", "style=\"bold\"") + kept)
            withExtendedLifetime(gone) {}
        }
    }

    @Test
    func graphvizDescriptionCutsValuesAtACharacterAndEscapesQuotes() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let long = String(repeating: "x", count: 1023)
            _ = Attribute(value: long + "é").identifier
            _ = Attribute(value: "a \"b\"").identifier
            let text = graph.graphvizDescription(includeValues: true)
            #expect(text.contains(" → \(long)…\" style"))
            #expect(text.contains(" → a \\\"b\\\"\" style"))
        }
    }

    @Test
    func graphvizDescriptionInARuleMarksItAndItsValueDescriptionsAddNoInput() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let read = Attribute(value: 1)
            let written = Attribute(value: 0)
            let reading = Attribute(value: DotReading(read: read, written: written))
            var text = ""
            var runs = 0
            let rule = Attribute(DotStep {
                runs += 1
                text = graph.graphvizDescription(includeValues: true)
                return runs
            })
            #expect(rule.value == 1)
            #expect(text.contains(node(rule.identifier, "DotStep", "fillcolor=cyan style=\"dashed,filled\" color=red")))
            #expect(text.contains(" → read 1\""))
            #expect(written.value == 2)
            read.value = 5
            #expect(rule.value == 1)
            withExtendedLifetime(reading) {}
        }
    }

    @Test
    func graphvizDescriptionInARuleListsNoInputThatItsRunBeforeDidNotRead() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let once = Attribute(value: 1)
            let always = Attribute(value: 1)
            var texts: [String] = []
            let rule = Attribute(DotStep {
                let sum = always.value + (texts.isEmpty ? once.value : 0)
                texts.append(graph.graphvizDescription(includeValues: false))
                return sum
            })
            for run in 1 ... 3 {
                always.value = run
                _ = rule.value
            }
            let start = "  _\(once.identifier.rawValue) -> _\(rule.identifier.rawValue)["
            #expect(texts.map { $0.contains(start) } == [true, true, false])
        }
    }

    #if canImport(Darwin)
    @Test
    func descriptionOptionKeys() {
        #expect(DescriptionOption.includeValues.rawValue as String == "include-values")
        #expect(DescriptionOption.truncationLimit.rawValue as String == "truncation-limit")
        #expect(DescriptionOption.maxFrames.rawValue as String == "max-frames")
    }

    @Test
    func dotFormatTakesValueAndTruncationOptions() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let input = Attribute(value: "abcdefghij")
            let id = input.identifier.rawValue
            func expected(_ label: String) -> String {
                "digraph {\n  _\(id)[label=\"\(id): \(label)\" style=\"bold\"];\n}\n"
            }
            #expect(dot(graph, [:]) == expected("Set from outside"))
            #expect(dot(graph, [.includeValues: true]) == expected("Set from outside → abcdefghij"))
            #expect(dot(graph, [.includeValues: true, .truncationLimit: 4]) == expected("Set … → abcd…"))
            #expect(dot(graph, [.includeValues: true, .truncationLimit: 0]) == expected("… → …"))
            #expect(dot(nil, [:]) == nil)
        }
    }

    @Test
    func dictionaryDescribesNodesEdgesSubgraphsAndTypes() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        subgraph.apply {
            let input = Attribute(value: 1234)
            let pair = Attribute(value: FramePair(first: 11, second: 22))
            let offset = pair[keyPath: \FramePair.second]
            let indirect = IndirectAttribute(source: input)
            let sum = Attribute(DotSum(left: offset, right: indirect.projectedValue))
            #expect(sum.value == 1256)
            let idle = child.apply { Attribute(DotStep { input.value }) }
            input.value = 99

            let top = description(graph, ["include-values": true])
            #expect(keys(top) == ["version", "graphs"])
            #expect(number(top, "version") == 2)
            let entry = list(top, "graphs").first
            #expect(number(entry, "id") == Int(graph.counter(for: .graphID)))
            let counters = entry?["counters"] as? NSDictionary
            #expect(keys(counters) == [
                "nodes", "created_nodes", "subgraphs", "created_subgraphs", "transactions", "updates", "changes",
            ])
            #expect(number(counters, "nodes") == 4)
            #expect(number(counters, "subgraphs") == 2)
            #expect(number(entry, "change_count") == Int(graph.counter(for: .changes)))
            #expect(number(entry, "update_count") == Int(graph.counter(for: .updates)))
            #expect(number(entry, "transaction_count") == Int(graph.counter(for: .transactions)))

            let nodes = list(entry, "nodes")
            #expect(nodes.map { number($0, "id") } ==
                [sum.identifier, pair.identifier, input.identifier, idle.identifier].map { Int($0.rawValue) })
            #expect(nodes.map { number($0, "flags") } == [25, 8, 8, 17])
            #expect(nodes.map { number($0, "type") } == [0, 1, 2, 3])
            #expect(nodes.map { $0["value"] as? String } ==
                ["1256", "FramePair(first: 11, second: 22)", "99", nil])
            #expect(nodes.first?["desc"] as? String == "DotSum")

            let edges = list(entry, "edges")
            #expect(edges.map { number($0, "src") } == [1, 2])
            #expect(edges.map { number($0, "dst") } == [0, 0])
            #expect(edges.map { number($0, "offset") } == [MemoryLayout<Int>.stride, nil])
            #expect(edges.map { number($0, "flags") } == [nil, 8])

            let types = list(entry, "types")
            #expect(types.map { $0["name"] as? String } ==
                ["DotSum", "External<FramePair>", "External<Int>", "DotStep"])
            #expect(types.first?["value"] as? String == "Int")
            #expect(number(types.first, "size") == 16)
            #expect(number(types.first, "flags") == 10)
            #expect(number(types.dropFirst().first, "flags") == 19)

            let subgraphs = list(entry, "subgraphs")
            #expect(subgraphs.map { $0["nodes"] as? [Int] } == [[0, 1, 2], [3]])
            #expect(subgraphs.map { number($0, "context_id") } ==
                Array(repeating: Int(graph.counter(for: .contextID)), count: 2))
            #expect(number(subgraphs.first, "id") ?? .max < number(subgraphs.last, "id") ?? 0)
            #expect(list(description(graph), "graphs").first.map { list($0, "nodes").first?["value"] == nil } == true)
            withExtendedLifetime((idle, indirect)) {}
        }
        withExtendedLifetime(child) {}
    }

    @Test
    func dictionaryListsOtherGraphsOnlyWithAllGraphs() {
        let graph = Graph()
        let other = Graph()
        func ids(_ graph: Graph?, _ options: [String: Any]) -> [Int] {
            list(description(graph, options), "graphs").compactMap { number($0, "id") }
        }
        let own = Int(graph.counter(for: .graphID))
        let second = Int(other.counter(for: .graphID))
        #expect(ids(nil, [:]) == [])
        #expect(ids(graph, [:]) == [own])
        let all = ids(graph, ["all_graphs": true])
        #expect(all.first == own)
        #expect(all.filter { $0 == own }.count == 1)
        #expect(all.contains(second))
        #expect(ids(nil, ["all_graphs": true]).contains(second))
        other.invalidate()
        #expect(!ids(nil, ["all_graphs": true]).contains(second))
    }

    @Test
    func archivesAreGzippedByDefaultAndPlainByName() {
        let graph = Graph()
        let other = Graph()
        let subgraph = Subgraph(graph: graph)
        let attribute = subgraph.apply { Attribute(value: "a \"b\"\nc") }
        let own = Int(graph.counter(for: .graphID))
        let second = Int(other.counter(for: .graphID))
        func value(_ graphs: [NSDictionary]) -> String? {
            let entry = graphs.first { number($0, "id") == own }
            return list(entry, "nodes").first?["value"] as? String
        }

        Graph.archiveJSON(name: nil)
        let compressed = temporaryFile("graph.ag-gzon")
        #expect(compressed.starts(with: [0x1f, 0x8b]))
        if #available(macOS 10.15, iOS 13.0, tvOS 13.0, watchOS 6.0, *) {
            // Between the ten bytes of the gzip header and the eight of its trailer is raw deflate data.
            let json = try? (compressed.dropFirst(10).dropLast(8) as NSData).decompressed(using: .zlib)
            let graphs = archivedGraphs(json.map { $0 as Data } ?? Data())
            #expect(value(graphs) == "a \\\"b\\\"\nc")
            #expect(graphs.contains { number($0, "id") == second })
        }

        "oag_without_values.json".withCString { Graph.archiveJSON(name: $0, excludeValues: true) }
        let graphs = archivedGraphs(temporaryFile("oag_without_values.json"))
        #expect(list(graphs.first { number($0, "id") == own }, "nodes").count == 1)
        #expect(value(graphs) == nil)

        graph.archiveJSON(name: "oag_one_graph")
        let one = archivedGraphs(temporaryFile("oag_one_graph.ag-json"))
        #expect(one.map { number($0, "id") } == [own])
        #expect(value(one) == "a \\\"b\\\"\nc")
        withExtendedLifetime((attribute, other)) {}
    }

    @Test
    func stackFrameDescribesTheRuleAndItsInputs() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            var frames: [NSDictionary?] = []
            let first = Attribute(value: 1)
            let second = Attribute(value: 2)
            let rule = Attribute(FrameRule(first: first, second: second) { frames.append(frame(0, graph: graph)) })
            #expect(rule.value == 3)
            first.value = 5
            #expect(rule.value == 7)
            guard frames.count == 4 else {
                Issue.record("\(frames.count) frames")
                return
            }

            #expect(keys(frames[0]) == ["index", "node-id", "self-type", "value-type"])
            #expect(number(frames[0], "index") == 0)
            #expect(number(frames[0], "node-id") == Int(rule.identifier.rawValue))
            let selfType = frames[0]?["self-type"]
            #expect(selfType as? Any.Type == FrameRule.self)
            #expect(selfType is FrameMarker.Type)
            #expect(frames[0]?["value-type"] as? Any.Type == Int.self)

            let read = inputs(frames[3])
            #expect(read.map { number($0, "id") } ==
                [Int(first.identifier.rawValue), Int(second.identifier.rawValue)])
            #expect(read.map { number($0, "node") } == read.map { number($0, "id") })
            #expect(read.map { $0["changed"] as? Bool } == [true, nil])
            #expect(keys(read.last) == ["id", "node", "self-type", "value-type"])
            #expect(read.first?["self-type"] as? Any.Type == External<Int>.self)
            #expect(read.first?["value-type"] as? Any.Type == Int.self)
        }
    }

    @Test
    func stackFrameNamesTheSourceOfOffsetAndIndirectInputs() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            var description: NSDictionary?
            let pair = Attribute(value: FramePair(first: 1, second: 2))
            let offset = pair[keyPath: \FramePair.second]
            let source = Attribute(value: 3)
            let indirect = IndirectAttribute(source: source)
            let rule = Attribute(FrameThroughOthers(offset: offset, indirect: indirect) { description = frame(0) })
            #expect(rule.value == 5)
            let read = inputs(description)
            #expect(read.map { number($0, "id") } ==
                [Int(offset.identifier.rawValue), Int(indirect.identifier.rawValue)])
            #expect(read.map { number($0, "node") } ==
                [Int(pair.identifier.rawValue), Int(source.identifier.rawValue)])
            #expect(read.map { number($0, "offset") } == [MemoryLayout<Int>.stride, 0])
            withExtendedLifetime(indirect) {}
        }
    }

    @Test
    func stackFrameIsNilOutsideAnUpdateAndEmptyWithoutAFrame() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            #expect(frame(0) == nil)
            var empty: [NSDictionary?] = []
            var hidden: NSDictionary?
            var outer: NSDictionary?
            let input = Attribute(value: 1)
            let inner = Attribute(StackStep(source: input) {
                empty = [frame(nil), frame(-1), frame(2)]
                outer = frame(1)
                hidden = Graph.withoutUpdate { frame(0) }
            })
            let rule = Attribute(StackOuter(inner: inner))
            #expect(rule.value == 1)
            #expect(empty.map { $0?.count } == [0, 0, 0])
            #expect(number(hidden, "node-id") == Int(inner.identifier.rawValue))
            #expect(number(outer, "index") == 1)
            #expect(number(outer, "node-id") == Int(rule.identifier.rawValue))
            input.value = 2
            #expect(rule.value == 2)
            #expect(number(outer, "node-id") == Int(rule.identifier.rawValue))
            #expect(inputs(outer).map { number($0, "id") } == [Int(inner.identifier.rawValue)])
            #expect(keys(inputs(outer).first) == ["id", "node", "self-type", "value-type"])
        }
    }

    @Test
    func stackFrameOfAnotherGraphAborts() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            Subgraph(graph: graph).apply {
                let rule = Attribute(StackStep(source: Attribute(value: 1)) { _ = frame(0, graph: Graph()) })
                _ = rule.value
            }
        }
    }

    @Test
    func anOptionInADictionaryIsItsString() {
        let options = [DescriptionOption.format: "graph/dict"] as NSDictionary
        #expect(options["format"] as? String == "graph/dict")
        #expect(Graph.description(nil, options: options) != nil)
        #expect(options.allKeys.first as? DescriptionOption == .format)
        #expect(("format" as NSString) as Any as? DescriptionOption == .format)
        #expect(NSNumber(value: 5) as Any as? DescriptionOption == nil)
    }
    #endif
}
