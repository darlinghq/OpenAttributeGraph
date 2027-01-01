//
//  Subgraph.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraphCxx/Graph/Subgraph.hpp>
#include <OpenAttributeGraph/OAGSubgraph.h>

pthread_key_t OAG::Subgraph::_current_subgraph_key;

OAG::Subgraph* OAG::Subgraph::from_cf(OAGSubgraphRef storage) OAG_NOEXCEPT {
    return storage->subgraph;
}

void OAG::Subgraph::clear_object() const OAG_NOEXCEPT {
    // TODO
}

void OAG::Subgraph::invalidate_and_delete_(bool) const OAG_NOEXCEPT {
    // TODO
}

void OAG::Subgraph::apply(OAGAttributeFlags flags, OAG::ClosureFunction<void, OAGAttribute> body) const OAG_NOEXCEPT {
    // TODO
}

OAG::Subgraph::Subgraph(OAG::SubgraphObject* cf_subgraph, OAG::Graph::Context& context, OAG::AttributeID):
_cf_subgraph((OAGSubgraphRef)cf_subgraph), // FIXME
_context((OAGGraphContextStorage &)context),
_isInvalid(false) {
    // TODO
}
