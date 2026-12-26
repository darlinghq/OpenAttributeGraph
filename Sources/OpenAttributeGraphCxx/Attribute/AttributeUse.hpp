//
//  AttributeUse.hpp
//  OpenAttributeGraphCxx

#ifndef AttributeUse_hpp
#define AttributeUse_hpp

#include <OpenAttributeGraph/OAGAttribute.h>

// Implemented with the attributes (OAGAttribute.cpp).
//
// Attributes of invalidated subgraphs are destroyed only while nothing is in use: running rules and callbacks hold
// pointers into bodies and values. Ending the last use destroys them, unless `keep` is one of them: its value is
// about to be handed to the caller, so they wait for the end of a later use.
void OAGAttributesBeginUse();
void OAGAttributesEndUse(OAGAttribute keep);

namespace OAG {
class Graph;
}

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

#endif /* AttributeUse_hpp */
