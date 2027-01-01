//
//  AttributeUse.hpp
//  OpenAttributeGraphCxx

#ifndef AttributeUse_hpp
#define AttributeUse_hpp

#include <OpenAttributeGraph/OAGAttribute.h>

// Implemented with the attributes (OAGAttribute.cpp).
//
// Running rules and callbacks hold pointers into bodies and values. A use of a thread therefore holds each graph the
// thread uses until its outermost use ends, and attributes of invalidated subgraphs are destroyed while no thread holds
// their graph, on a thread that held it. Ending the outermost use destroys them, unless `keep` is one of them: its
// value is about to be handed to the caller, so they wait for the end of a later use.
void OAGAttributesBeginUse();
void OAGAttributesEndUse(OAGAttribute keep);

namespace OAG {
class Graph;
}

// For what uses a graph also when it reaches none of its attributes: applying, updating or invalidating a subgraph.
// Holds the graph until the outermost use of this thread ends. A null graph is ignored.
void OAGAttributesUseGraph(OAG::Graph *graph);

// Deferral is a flag of the graph, not a use: it delays the destruction of that graph's attributes only. Begin returns
// whether it was already deferring; end destroys what waited.
bool OAGAttributesBeginDeferral(OAG::Graph &graph);
void OAGAttributesEndDeferral(OAG::Graph &graph);

namespace OAG {
struct AttributeUse {
    AttributeUse() { OAGAttributesBeginUse(); }
    ~AttributeUse() { OAGAttributesEndUse(OAGAttributeNil); }
    AttributeUse(const AttributeUse &) = delete;
    AttributeUse &operator=(const AttributeUse &) = delete;
};
}

// Used by the Swift side of this library (Graph.swift) when a rule runs through a main thread handler, possibly on
// another thread: makes `attribute` the attribute being updated on the calling thread and returns the previous one,
// and swaps `subgraph` and `modified` with what is recorded for it.
extern "C" OAGAttribute OAGGraphExchangeUpdatingAttribute(OAGAttribute attribute, const void **subgraph,
                                                          bool *modified);

#endif /* AttributeUse_hpp */
