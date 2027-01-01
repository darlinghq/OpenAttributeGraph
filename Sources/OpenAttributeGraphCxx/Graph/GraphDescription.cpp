//
//  GraphDescription.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraphDescription.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>
#include "../Attribute/AttributeSnapshot.hpp"
#include <cstdlib>
#include <cstring>
#include <string>

// Graph.swift: the description of the value of that type at `value`, to be freed. Null for a body without its own.
extern "C" char *OAGSwiftCopyDescription(const void *type, const void *value, bool isBody);

namespace {
void append(CFMutableStringRef text, const char *part) {
    CFStringAppendCString(text, part, kCFStringEncodingUTF8);
}

void append_type(CFMutableStringRef text, const OAG::swift::metadata * _Nullable type) {
    if (type != nullptr) type->append_description(text);
    else append(text, "?");
}

// "536 External<Int> -> Int"
void append_attribute(CFMutableStringRef text, OAGAttribute attribute,
                      const OAG::swift::metadata * _Nullable bodyType,
                      const OAG::swift::metadata * _Nullable valueType) {
    CFStringAppendFormat(text, nullptr, CFSTR("%u "), attribute);
    append_type(text, bodyType);
    append(text, " -> ");
    append_type(text, valueType);
}

// As on macOS: cut after `limit` bytes, at a character boundary, and then the quotes are escaped.
std::string limited(const std::string &text, size_t limit) {
    size_t end = text.size();
    if (end > limit) {
        for (end = limit; end > 0 && (text[end] & 0xc0) == 0x80; --end) {}
    }
    std::string result;
    for (size_t i = 0; i < end; ++i) {
        if (text[i] == '"') result += '\\';
        result += text[i];
    }
    if (end < text.size()) result += "\u2026";
    return result;
}

std::string type_name(const OAG::swift::metadata *type) {
    CFMutableStringRef name = CFStringCreateMutable(CFAllocatorGetDefault(), 0);
    type->append_description(name);
    std::string result(CFStringGetMaximumSizeForEncoding(CFStringGetLength(name), kCFStringEncodingUTF8) + 1, '\0');
    CFStringGetCString(name, result.data(), result.size(), kCFStringEncodingUTF8);
    result.resize(std::strlen(result.c_str()));
    CFRelease(name);
    return result;
}

// The description of the value, or of a body that has its own. False if there is neither.
bool describe(const OAG::swift::metadata *type, const void *value, bool isBody, std::string &result) {
    if (value == nullptr) return false;
    char *text = OAGSwiftCopyDescription(type, value, isBody);
    if (text == nullptr) return false;
    result = text;
    free(text);
    return true;
}
}

std::string OAG::type_description(const swift::metadata *type, size_t limit) {
    return limited(type_name(type), limit);
}

std::string OAG::body_description(const NodeSnapshot &node, size_t limit) {
    std::string result;
    // The body type of an attribute set from outside is not worth showing.
    if ((node.typeFlags & OAGAttributeTypeFlagsExternal) != 0) result = "Set from outside";
    else if (!describe(node.bodyType, node.body, true, result)) result = type_name(node.bodyType);
    return limited(result, limit);
}

bool OAG::value_description(const NodeSnapshot &node, size_t limit, std::string &result) {
    std::string text;
    if (!describe(node.valueType, node.value, false, text)) return false;
    result = limited(text, limit);
    return true;
}

std::string OAG::dot_description(const GraphSnapshot &snapshot, size_t limit) {
    std::string text = "digraph {\n";
    for (const auto &node : snapshot.nodes) {
        const std::string name = "_" + std::to_string(node.id);
        text += "  " + name + "[label=\"" + std::to_string(node.id) + ": " + body_description(node, limit);
        std::string value;
        if (value_description(node, limit, value)) text += " \u2192 " + value;
        text += "\"";
        if (node.updating) text += " fillcolor=cyan";
        const std::string style = node.hasValue ? "bold" : "dashed";
        text += " style=\"" + style + (node.updating ? ",filled\"" : "\"");
        if (node.stale) text += " color=red";
        text += "];\n";
        for (const auto &input : node.inputs) {
            text += "  _" + std::to_string(input.source) + " -> " + name + "[";
            if (input.changed) text += " color=red";
            if (input.through) text += " label=\"@" + std::to_string(input.offset) + "\"";
            text += "];\n";
        }
    }
    for (const auto &indirect : snapshot.indirects) {
        const std::string name = "_" + std::to_string(indirect.id);
        text += "  " + name + "[label=\"" + std::to_string(indirect.id) + "\" shape=box];\n";
        text += "  _" + std::to_string(indirect.source.source) + " -> " + name + "[label=\"@" +
            std::to_string(indirect.source.offset) + "\"];\n";
    }
    return text + "}\n";
}

CFStringRef OAGGraphCopyGraphvizDescription(OAGGraphRef graph, bool include_values) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    const auto snapshot = OAG::snapshot_graph(graph->context.get_graph(), include_values);
    CFMutableStringRef text = CFStringCreateMutable(CFAllocatorGetDefault(), 0);
    append(text, OAG::dot_description(snapshot, OAG::kTruncationLimit).c_str());
    return text;
}

CFStringRef OAGGraphCopyStackDescription(long max_frames) {
    CFMutableStringRef text = CFStringCreateMutable(CFAllocatorGetDefault(), 0);
    const auto rules = OAG::Graph::running_rules();
    // As on macOS, 0 counts as 1 and -1, here any negative number, is all.
    const size_t limit = max_frames == 0 ? 1 : static_cast<size_t>(max_frames);
    for (size_t i = 0; i < rules.size() && i < limit; ++i) {
        const auto frame = OAG::snapshot_frame(rules[i]);
        CFStringAppendFormat(text, nullptr, CFSTR("  #%zu: "), i);
        append_attribute(text, frame.id, frame.bodyType, frame.valueType);
        append(text, "\n");
        // Only the innermost frame lists its inputs.
        if (i != 0 || frame.inputs.empty()) continue;
        append(text, "  reads:\n");
        for (const auto &input : frame.inputs) {
            append(text, "    ");
            append_attribute(text, input.id, input.bodyType, input.valueType);
            append(text, input.changed ? " (changed)\n" : "\n");
        }
    }
    return text;
}
