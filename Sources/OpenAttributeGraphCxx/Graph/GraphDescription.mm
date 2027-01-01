//
//  GraphDescription.mm
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraphDescription.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include "../Attribute/AttributeSnapshot.hpp"

#if OAG_OBJC_FOUNDATION

#include <Foundation/Foundation.h>
#include <algorithm>
#include <unordered_map>

const CFStringRef OAGDescriptionFormat = CFSTR("format");
const CFStringRef OAGDescriptionIncludeValues = CFSTR("include-values");
const CFStringRef OAGDescriptionTruncationLimit = CFSTR("truncation-limit");
const CFStringRef OAGDescriptionMaxFrames = CFSTR("max-frames");

// Graph.swift: the metatype as a retained object.
extern "C" const void *OAGSwiftCopyTypeObject(const void *type);
// Graph.swift: the raw value of the comparison mode of a body type.
extern "C" uint32_t OAGSwiftComparisonMode(const void *type);

namespace {
::id _Nullable type_object(const OAG::swift::metadata * _Nullable type) {
    return type != nullptr ? CFBridgingRelease(OAGSwiftCopyTypeObject(type)) : nil;
}

// "stack/frame": nil outside an update, and empty without a frame at "frame_index".
NSDictionary * _Nullable frame_description(const OAG::Graph * _Nullable graph, NSDictionary *options) {
    const auto rules = OAG::Graph::running_rules();
    if (rules.empty()) return nil;
    NSNumber *number = options[@"frame_index"];
    if (number == nil || number.integerValue < 0 || number.unsignedIntegerValue >= rules.size()) return @{};
    const auto frame = OAG::snapshot_frame(rules[number.unsignedIntegerValue]);
    if (graph != nullptr && graph->id != frame.graph) OAG::precondition_failure("frame of another graph");

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"index"] = @(number.longLongValue);
    result[@"node-id"] = @(static_cast<long long>(frame.id));
    result[@"self-type"] = type_object(frame.bodyType);
    result[@"value-type"] = type_object(frame.valueType);
    NSMutableArray *inputs = [NSMutableArray array];
    for (const auto &input : frame.inputs) {
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"id"] = @(static_cast<long long>(input.id));
        entry[@"node"] = @(static_cast<long long>(input.node));
        if (input.id != input.node) entry[@"offset"] = @(static_cast<long long>(input.offset));
        entry[@"self-type"] = type_object(input.bodyType);
        entry[@"value-type"] = type_object(input.valueType);
        if (input.changed) entry[@"changed"] = @YES;
        [inputs addObject:entry];
    }
    if (inputs.count != 0) result[@"inputs"] = inputs;
    return result;
}

size_t truncation_limit(NSDictionary *options) {
    NSNumber *number = options[(__bridge NSString *)OAGDescriptionTruncationLimit];
    return number != nil ? number.unsignedIntegerValue : OAG::kTruncationLimit;
}

bool includes_values(NSDictionary *options) {
    return [options[(__bridge NSString *)OAGDescriptionIncludeValues] boolValue];
}

NSNumber *integer(uint64_t value) {
    return @(static_cast<long long>(value));
}

NSString *text_object(const std::string &text) {
    return [NSString stringWithUTF8String:text.c_str()] ?: @"?";
}

// One entry of "graphs", in the layout measured on macOS. The keys for numbers that are not counted here (memory,
// maxima, type ids) are left out.
NSMutableDictionary *graph_dictionary(const OAG::GraphSnapshot &snapshot, size_t limit) {
    NSMutableArray *nodes = [NSMutableArray array];
    NSMutableArray *types = [NSMutableArray array];
    std::vector<std::pair<const void *, const void *>> typeKeys;
    std::unordered_map<OAGAttribute, size_t> indices;
    for (const auto &node : snapshot.nodes) {
        indices.emplace(node.id, indices.size());
        const std::pair<const void *, const void *> key{node.bodyType, node.valueType};
        const size_t type = std::find(typeKeys.begin(), typeKeys.end(), key) - typeKeys.begin();
        if (type == typeKeys.size()) {
            typeKeys.push_back(key);
            [types addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                @"name": text_object(OAG::type_description(node.bodyType, limit)),
                @"value": text_object(OAG::type_description(node.valueType, limit)),
                @"size": integer(node.size),
                @"flags": integer(node.typeFlags | OAGSwiftComparisonMode(node.bodyType)),
            }]];
        }
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"id"] = integer(node.id);
        entry[@"type"] = integer(type);
        entry[@"desc"] = text_object(OAG::body_description(node, limit));
        // The value state. macOS also sets its "pending" and "requires main thread" bits.
        entry[@"flags"] = integer(node.state);
        std::string value;
        if (OAG::value_description(node, limit, value)) entry[@"value"] = text_object(value);
        [nodes addObject:entry];
    }
    NSMutableArray *edges = [NSMutableArray array];
    for (size_t dst = 0; dst < snapshot.nodes.size(); ++dst) {
        for (const auto &input : snapshot.nodes[dst].inputs) {
            // An input in another graph has no index here.
            const auto src = indices.find(input.node);
            if (src == indices.end()) continue;
            NSMutableDictionary *edge = [NSMutableDictionary dictionary];
            edge[@"src"] = integer(src->second);
            edge[@"dst"] = integer(dst);
            if (input.nodeOffset != 0) edge[@"offset"] = integer(input.nodeOffset);
            // 8 is the bit of a changed input. macOS sets others too, whose meaning was not measured.
            if (input.changed) edge[@"flags"] = @8LL;
            [edges addObject:edge];
        }
    }
    NSMutableArray *subgraphs = [NSMutableArray array];
    for (const auto &subgraph : snapshot.subgraphs) {
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"id"] = integer(subgraph.id);
        entry[@"context_id"] = integer(subgraph.context);
        NSMutableArray *members = [NSMutableArray array];
        for (const size_t index : subgraph.nodes) [members addObject:integer(index)];
        if (members.count != 0) entry[@"nodes"] = members;
        [subgraphs addObject:entry];
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithDictionary:@{
        @"id": integer(snapshot.id),
        @"transaction_count": integer(snapshot.transactions),
        @"update_count": integer(snapshot.updates),
        @"change_count": integer(snapshot.changes),
        @"nodes": nodes,
        @"edges": edges,
        @"subgraphs": subgraphs,
        @"types": types,
    }];
    result[@"counters"] = [NSMutableDictionary dictionaryWithDictionary:@{
        @"nodes": integer(snapshot.nodeCount),
        @"created_nodes": integer(snapshot.createdNodes),
        @"subgraphs": integer(snapshot.subgraphCount),
        @"created_subgraphs": integer(snapshot.createdSubgraphs),
        @"transactions": integer(snapshot.transactions),
        @"updates": integer(snapshot.updates),
        @"changes": integer(snapshot.changes),
    }];
    return result;
}

// "graph/dict": the given graph, and with "all_graphs" every other one too, newest first.
NSMutableDictionary *dictionary_description(const OAG::Graph * _Nullable graph, NSDictionary *options) {
    std::vector<const OAG::Graph *> wanted;
    if (graph != nullptr) wanted.push_back(graph);
    if ([options[(__bridge NSString *)OAGDescriptionAllGraphs] boolValue]) {
        for (const auto *other : OAG::Graph::live_graphs()) {
            if (other != graph) wanted.push_back(other);
        }
    }
    NSMutableArray *graphs = [NSMutableArray array];
    for (const auto *each : wanted) {
        const auto snapshot = OAG::snapshot_graph(*each, includes_values(options));
        [graphs addObject:graph_dictionary(snapshot, truncation_limit(options))];
    }
    return [NSMutableDictionary dictionaryWithDictionary:@{@"version": @2, @"graphs": graphs}];
}
}

CFTypeRef OAG::Graph::description(const Graph * _Nullable graph, NSDictionary* dic) {
    if ([dic[(__bridge NSString *)OAGDescriptionFormat] isEqual:@"stack/frame"]) {
        NSDictionary *frame = frame_description(graph, dic);
        return frame != nil ? CFAutorelease(CFBridgingRetain(frame)) : NULL;
    }
    if ([dic[(__bridge NSString *)OAGDescriptionFormat] isEqual:(__bridge NSString *)OAGDescriptionFormatDot]) {
        if (graph == nullptr) return NULL;
        const auto snapshot = OAG::snapshot_graph(*graph, includes_values(dic));
        const auto text = OAG::dot_description(snapshot, truncation_limit(dic));
        return CFAutorelease(CFBridgingRetain([NSMutableString stringWithUTF8String:text.c_str()]));
    }
    if ([dic[(__bridge NSString *)OAGDescriptionFormat] isEqual:(__bridge NSString *)OAGDescriptionFormatDictionary]) {
        return CFAutorelease(CFBridgingRetain(dictionary_description(graph, dic)));
    }
    return NULL;
}

#endif /* OAG_OBJC_FOUNDATION */

CFTypeRef OAGGraphDescription(OAGGraphRef graph, CFDictionaryRef options) {
    #if OAG_OBJC_FOUNDATION
    if (graph == nullptr) {
        return OAG::Graph::description(nullptr, (__bridge NSDictionary*)options);
    }
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return OAG::Graph::description(&graph->context.get_graph(), (__bridge NSDictionary*)options);
    #else
    return nullptr;
    #endif
}

void OAGGraphArchiveGraphJSON(OAGGraphRef graph, char const *name) {
    #if OAG_OBJC_FOUNDATION
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    OAG::Graph::write_to_file(&graph->context.get_graph(), name, 0);
    #endif
}

void OAGGraphArchiveJSON(char const * _Nullable name) {
    #if OAG_OBJC_FOUNDATION
    OAG::Graph::write_to_file(nullptr, name, 0);
    #endif
}

void OAGGraphArchiveJSON2(char const * _Nullable name, bool exclude_values) {
    #if OAG_OBJC_FOUNDATION
    OAG::Graph::write_to_file(nullptr, name, exclude_values);
    #endif
}
