//
//  OAGGraph.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include <OpenAttributeGraphCxx/Data/ClosureFunction.hpp>
#include "../Attribute/AttributeUse.hpp"
#include <new>
#include <pthread.h>

// Implemented with the subgraphs (OAGSubgraph.cpp).
void OAGSubgraphsInvalidateContext(OAGUniqueID contextID);
void OAGSubgraphsForgetGraph(OAGUniqueID contextID);
// Implemented with the attributes (OAGAttribute.cpp).
void OAGAttributesForgetGraph(OAGGraphRef graph, bool released);
// Implemented with the traces (OAGGraphTracing.cpp).
void OAGTracesCloseContext(OAGGraphRef graph);

OAGGraphRef OAGGraphCreate() {
    return OAGGraphCreateShared(nullptr);
}

OAGGraphRef OAGGraphCreateShared(OAGGraphRef storage) {
    const CFIndex extraSize = sizeof(OAGGraphStorage)-sizeof(CFRuntimeBase);
    OAGGraphRef instance = (OAGGraphRef)_CFRuntimeCreateInstance(kCFAllocatorDefault, OAGGraphGetTypeID(), extraSize, nullptr);
    if (instance == nullptr) {
        OAG::precondition_failure("memory allocation failure.");
    }
    OAG::Graph *graph = nullptr;
    if (storage == nullptr) {
        graph = new OAG::Graph();
    } else {
        if (storage->context.isInvalid()) {
            OAG::precondition_failure("invalidated graph");
        }
        graph = &storage->context.get_graph();
        //  [graph+0x10c] += 1
    }
    new (&instance->context) OAG::Graph::Context(*graph);
    
    //  [graph+0x10c] -= 1
//    if ([graph+0x10c] == 0) {
//        delete graph
//    }
    return instance;
}

namespace {
CFRuntimeClass &graph_type_id() {
    static auto dealloc = [](const void* ptr) {
        OAGGraphRef storage = (OAGGraphRef)ptr;
        if (!storage->context.isInvalid()) OAGTracesCloseContext(storage);
        // Before any value is destroyed: a deinitializer may create an attribute in a subgraph that lives on.
        OAGSubgraphsForgetGraph(storage->context.get_id());
        // Also for an invalidated graph: values of attributes created in its subgraphs afterwards are kept for it.
        OAGAttributesForgetGraph(storage, true);
        // The deinitializer of a value may have invalidated it.
        if (storage->context.isInvalid()) {
            return;
        }
        OAG::Graph &graph = storage->context.get_graph();
        storage->context.~Context();
        // What a deferral kept goes with the graph, not with one of its contexts.
        if (!graph.has_contexts()) OAGAttributesEndDeferral(graph);
    };
    static CFRuntimeClass klass = {
        0,
        "OAGGraphStorage",
        NULL,   // init
        NULL,   // copy
        dealloc,
        NULL,
        NULL,
        NULL,
        NULL,
        NULL,
        NULL,
        0,
    };
    return klass;
}
}

CFTypeID OAGGraphGetTypeID() {
    static CFTypeID type = _CFRuntimeRegisterClass(&graph_type_id());
    return type;
}

void OAGGraphStartProfiling(_Nullable OAGGraphRef graph) {
    if (!graph) {
        OAG::Graph::all_start_profiling(1);
        return;
    }
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.get_graph().start_profiling(1);
}

void OAGGraphStopProfiling(_Nullable OAGGraphRef graph) {
    if (!graph) {
        OAG::Graph::all_stop_profiling();
        return;
    }
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.get_graph().stop_profiling();
}

void OAGGraphResetProfile(_Nullable OAGGraphRef graph) {
    // TODO
}

const void * _Nullable OAGGraphGetContext(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return graph->context.get_context();
}

void OAGGraphSetContext(OAGGraphRef graph, const void * _Nullable context) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.set_context(context);
}

OAGGraphContextRef OAGGraphGetGraphContext(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return reinterpret_cast<OAGGraphContextRef>(graph);
}

void OAGGraphInvalidate(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        return;
    }
    OAGTracesCloseContext(graph);
    // A trace callback may have invalidated the graph.
    if (graph->context.isInvalid()) {
        return;
    }
    OAGSubgraphsInvalidateContext(graph->context.get_id());
    // An observer may have invalidated the graph already.
    if (graph->context.isInvalid()) {
        return;
    }
    OAGAttributesForgetGraph(graph, false);
    // And the deinitializer of a value.
    if (graph->context.isInvalid()) {
        return;
    }
    OAG::Graph &data = graph->context.get_graph();
    graph->context.~Context();
    graph->context.setInvalid(true);
    if (!data.has_contexts()) OAGAttributesEndDeferral(data);
}

void OAGGraphInvalidateAllValues(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.get_graph().value_mark_all();
}



void OAGGraphSetInvalidationCallback(OAGGraphRef graph,
                                    const void (*_Nullable function)(const void * _Nullable context OAG_SWIFT_CONTEXT, OAGAttribute) OAG_SWIFT_CC(swift),
                                    const void * _Nullable context) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.set_invalidation_callback(OAG::ClosureFunction<void, OAGAttribute>(function, context));
}

void OAGGraphSetUpdateCallback(OAGGraphRef graph,
                               const void (*_Nullable function)(const void * _Nullable context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
                               const void * _Nullable context) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.set_update_callback(OAG::ClosureFunction<void>(function, context));
}

uint64_t OAGGraphGetCounter(OAGGraphRef graph, OAGGraphCounterQueryType query) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    OAG::Graph::Context& context = graph->context;
    const OAG::Graph &data = context.get_graph();
    switch (query) {
        case OAGGraphCounterQueryTypeNodes:
            return data.nodes;
        case OAGGraphCounterQueryTypeTransactions:
            return data.transactions;
        case OAGGraphCounterQueryTypeUpdates:
            return data.updates;
        case OAGGraphCounterQueryTypeChanges:
            return data.changes;
        case OAGGraphCounterQueryTypeContextID:
            return context.get_id();
        case OAGGraphCounterQueryTypeGraphID:
            return data.id;
        case OAGGraphCounterQueryTypeContextThreadUpdating:
            return context.thread_is_updating();
        case OAGGraphCounterQueryTypeThreadUpdating:
            return data.thread_is_updating();
        case OAGGraphCounterQueryTypeContextNeedsUpdate:
            return context.needs_update();
        case OAGGraphCounterQueryTypeNeedsUpdate:
            return data.needsUpdate;
        case OAGGraphCounterQueryTypeMainThreadUpdates:
            return data.mainThreadUpdates;
        case OAGGraphCounterQueryTypeCreatedNodes:
            return data.createdNodes;
        case OAGGraphCounterQueryTypeSubgraphs:
            return data.subgraphs;
        case OAGGraphCounterQueryTypeCreatedSubgraphs:
            return data.createdSubgraphs;
        default:
            return 0;
    }
}

void OAGGraphSetUpdate(const void * _Nullable value) {
    pthread_setspecific(OAG::Graph::current_key(), value);
}

const void * _Nullable OAGGraphClearUpdate(void) {
    void * value = pthread_getspecific(OAG::Graph::current_key());
    const bool isHidden = (uint64_t)value & 0x1;
    if (value != nullptr && !isHidden) {
        pthread_setspecific(OAG::Graph::current_key(), (void *)((uint64_t)value | 0x1));
    }
    return value;
}

void OAGGraphSetNeedsUpdate(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.set_needs_update();
}

// Also for an invalidated graph: Graph.withDeadline restores after its body invalidated it.
void OAGGraphSetDeadline(OAGGraphRef graph, uint64_t deadline) {
    graph->context.set_deadline(deadline);
}

uint64_t OAGGraphGetDeadline(OAGGraphRef graph) {
    return graph->context.get_deadline();
}

bool OAGGraphHasDeadlinePassed() {
    return OAG::Graph::deadline_passed();
}

namespace {
bool &cancel_flag() {
    bool *flag = OAG::Graph::cancel_flag();
    if (flag == nullptr) OAG::precondition_failure("no update is running on this thread");
    return *flag;
}
}

void OAGGraphCancelUpdate() {
    cancel_flag() = true;
}

bool OAGGraphCancelUpdateIfNeeded() {
    bool &cancelled = cancel_flag();
    cancelled = cancelled || OAG::Graph::deadline_passed();
    return cancelled;
}

bool OAGGraphUpdateWasCancelled() {
    return cancel_flag();
}

// A subgraph invalidated while deferring is detached at once, and its attributes are destroyed at the end.
bool OAGGraphBeginDeferringSubgraphInvalidation(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return OAGAttributesBeginDeferral(graph->context.get_graph());
}

// The graph may have been invalidated since the matching begin.
void OAGGraphEndDeferringSubgraphInvalidation(OAGGraphRef graph, bool was_deferring) {
    if (!was_deferring) OAGAttributesEndDeferral(graph->context.get_graph());
}

#if OAG_TARGET_OS_DARWIN
malloc_zone_t *OAGGraphExternalMallocZone(void) {
    return malloc_default_zone();
}

malloc_zone_t *OAGGraphVMRegionMallocZone(void) {
    return malloc_default_zone();
}

const void *OAGMallocZoneGetCurrentSwiftMetadata(void) {
    return nullptr;
}
#endif
