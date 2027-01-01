//
//  AttributeSnapshot.hpp
//  OpenAttributeGraphCxx

#ifndef AttributeSnapshot_hpp
#define AttributeSnapshot_hpp

#include <OpenAttributeGraph/OAGAttribute.h>
#include <string>
#include <vector>

// Plain data taken under the attribute lock: type names and objects are made after it is released.
namespace OAG {
namespace swift {
class metadata;
}

struct InputSnapshot {
    // As the rule read it: maybe an offset or indirect attribute. `node` is its source, whose types these are.
    OAGAttribute id;
    OAGAttribute node;
    // Of `id` in `node`.
    uint64_t offset;
    const swift::metadata * _Nullable bodyType;
    const swift::metadata * _Nullable valueType;
    bool changed;
};

struct FrameSnapshot {
    OAGAttribute id;
    // Graph::id of the rule.
    uint64_t graph;
    const swift::metadata * _Nonnull bodyType;
    const swift::metadata * _Nonnull valueType;
    std::vector<InputSnapshot> inputs;
};

// `rule` is one of Graph::running_rules().
FrameSnapshot snapshot_frame(OAGAttribute rule);

struct EdgeSnapshot {
    // The node whose value is read, and the offset in it.
    OAGAttribute node;
    uint64_t nodeOffset;
    // The attribute read, or the indirect one it was read through, and the offset in that.
    OAGAttribute source;
    uint64_t offset;
    // Read through an offset or indirect attribute.
    bool through;
    bool changed;
};

struct NodeSnapshot {
    OAGAttribute id;
    // Only compared.
    const void * _Nullable subgraph;
    uint8_t state;
    // Of the rule's type, and the bytes that its body and value take.
    uint32_t typeFlags;
    size_t size;
    const swift::metadata * _Nonnull bodyType;
    const swift::metadata * _Nonnull valueType;
    // Copies that the graph snapshot owns. None of a running rule's body, which it may be mutating.
    void * _Nullable body;
    void * _Nullable value;
    bool hasValue;
    bool stale;
    bool updating;
    std::vector<EdgeSnapshot> inputs;
};

struct IndirectSnapshot {
    OAGAttribute id;
    EdgeSnapshot source;
};

struct SubgraphSnapshot {
    // Only compared.
    const void * _Nonnull subgraph;
    uint64_t id;
    uint64_t context;
    std::vector<size_t> nodes;
};

struct GraphSnapshot {
    uint64_t id = 0;
    uint64_t nodeCount = 0, createdNodes = 0, subgraphCount = 0, createdSubgraphs = 0;
    uint64_t transactions = 0, updates = 0, changes = 0;
    // In creation order.
    std::vector<SubgraphSnapshot> subgraphs;
    // By subgraph, newest first in each.
    std::vector<NodeSnapshot> nodes;
    std::vector<IndirectSnapshot> indirects;

    GraphSnapshot() = default;
    GraphSnapshot(GraphSnapshot &&) = default;
    GraphSnapshot(const GraphSnapshot &) = delete;
    // Destroys the copies, which can run any deinitializer.
    ~GraphSnapshot();
};

class Graph;
// The valid subgraphs of the graph, without their nodes (OAGSubgraph.cpp).
std::vector<SubgraphSnapshot> subgraphs_of(const Graph &graph);
// Invalidated attributes are left out. Values are copied only with `values`.
GraphSnapshot snapshot_graph(const Graph &graph, bool values);

// The default of "truncation-limit".
constexpr size_t kTruncationLimit = 1024;
// The "graph/dot" text. It runs Swift code, so no lock may be held.
std::string dot_description(const GraphSnapshot &snapshot, size_t limit);
// Descriptions as both formats show them. The last two run Swift code; the last is false without a value.
std::string type_description(const swift::metadata * _Nonnull type, size_t limit);
std::string body_description(const NodeSnapshot &node, size_t limit);
bool value_description(const NodeSnapshot &node, size_t limit, std::string &result);
} /* OAG */

#endif /* AttributeSnapshot_hpp */
