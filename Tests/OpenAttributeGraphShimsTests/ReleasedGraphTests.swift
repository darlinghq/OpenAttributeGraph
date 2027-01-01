//
//  ReleasedGraphTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private let flagged = AnyAttribute.Flags(rawValue: 1 << 0)

// The only strong reference to a graph, which a test drops.
private final class Host {
    var graph: Graph? = Graph()
}

private final class Token {
    let onDeinit: () -> Void

    init(onDeinit: @escaping () -> Void) { self.onDeinit = onDeinit }

    deinit { onDeinit() }
}

private struct Reading: Rule {
    typealias Value = Int

    let body: () -> Int

    var value: Int { body() }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ReleasedGraphTests {
    // Needs the address sanitizer to fail: the context of the subgraph was that of the freed graph.
    @Test
    func aSubgraphOfAReleasedGraphStaysUsable() {
        var graph: Graph? = Graph()
        let subgraph = Subgraph(graph: graph!)
        defer { withExtendedLifetime(subgraph) {} }
        graph = nil

        var runs = 0
        let (source, rule) = subgraph.apply {
            let source = Attribute(value: 1)
            let rule = Attribute(
                Reading {
                    runs += 1
                    return source.value
                }
            )
            rule.flags = flagged
            return (source, rule)
        }
        subgraph.update(flags: flagged)
        #expect(runs == 1)
        #expect(rule.value == 1)
        source.value = 2
        var applied = 0
        subgraph.forEach(flagged) { _ in applied += 1 }
        #expect(applied == 1)
        subgraph.update(flags: flagged)
        #expect(runs == 2)
        rule.invalidateValue()
        #expect(rule.value == 2)
        subgraph.invalidate()
    }

    // Needs the address sanitizer to fail: the deinitializer runs after the release has passed over the attributes.
    @Test
    func anAttributeMadeWhileItsGraphIsReleasedDoesNotPointAtIt() {
        let host = Host()
        let doomed = Subgraph(graph: host.graph!)
        let survivor = Subgraph(graph: host.graph!)
        defer { withExtendedLifetime((doomed, survivor)) {} }
        var made: Attribute<Int>?
        var token: Token? = Token {
            made = survivor.apply { Attribute(Reading { 1 }) }
        }
        _ = doomed.apply { Attribute(value: token!) }
        token = nil
        // The value is kept until the graph goes.
        doomed.invalidate()
        #expect(made == nil)
        host.graph = nil

        #expect(made?.value == 1)
        made?.invalidateValue()
        #expect(made?.value == 1)
    }

    #if os(Linux) || os(macOS)
    @Test
    func theGraphOfASubgraphOfAReleasedGraphIsRefused() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            var graph: Graph? = Graph()
            let subgraph = Subgraph(graph: graph!)
            graph = nil
            // The result has to be used, or nothing asks for it.
            fputs("\(subgraph.graph)", stderr)
        }
    }
    #endif
}
