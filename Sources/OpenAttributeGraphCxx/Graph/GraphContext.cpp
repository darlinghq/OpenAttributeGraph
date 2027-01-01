//
//  GraphContext.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include "../Attribute/AttributeUse.hpp"
#include <algorithm>
#include <pthread.h>

extern "C" void *swift_retain(void *object);
extern "C" void swift_release(void *object);

namespace {
// Guards the context lists of all graphs and, against a delivery, their update callbacks.
pthread_mutex_t contextsLock = PTHREAD_MUTEX_INITIALIZER;
// Those with a context. Guarded by contextsLock.
std::vector<const OAG::Graph *> &liveGraphs = *new std::vector<const OAG::Graph *>;
}

OAG::Graph::Context &OAG::Graph::Context::from_cf(OAGGraphRef storage) OAG_NOEXCEPT {
    if (storage->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return storage->context;
}

OAG::Graph::Context::Context(OAG::Graph &graph) OAG_NOEXCEPT :
_graph(&graph),
_context(nullptr),
_id(OAGMakeUniqueID()),
_invalidation_callback(nullptr),
_update_callback(nullptr),
_needsUpdate(0),
_deadline(UINT64_MAX),
_isInvalid(false),
_isClosing(false) {
    pthread_mutex_lock(&contextsLock);
    if (graph._contexts.empty()) liveGraphs.push_back(&graph);
    graph._contexts.push_back(this);
    pthread_mutex_unlock(&contextsLock);
}

OAG::Graph::Context::~Context() OAG_NOEXCEPT {
    pthread_mutex_lock(&contextsLock);
    auto &contexts = _graph->_contexts;
    contexts.erase(std::remove(contexts.begin(), contexts.end(), this), contexts.end());
    if (contexts.empty()) liveGraphs.erase(std::remove(liveGraphs.begin(), liveGraphs.end(), _graph), liveGraphs.end());
    if (needs_update()) {
        _graph->needsUpdate = std::any_of(contexts.begin(), contexts.end(), [](auto *c) { return c->needs_update(); });
    }
    pthread_mutex_unlock(&contextsLock);
    const void *invalidation = _invalidation_callback.context();
    const void *update = _update_callback.context();
    _invalidation_callback = nullptr;
    _update_callback = nullptr;
    if (invalidation != nullptr) swift_release(const_cast<void *>(invalidation));
    if (update != nullptr) swift_release(const_cast<void *>(update));
}

void OAG::Graph::Context::set_invalidation_callback(
    ClosureFunction<void, OAGAttribute> callback) OAG_NOEXCEPT {
    if (callback.context() != nullptr) {
        swift_retain(const_cast<void *>(callback.context()));
    }
    const void *old = _invalidation_callback.context();
    _invalidation_callback = callback;
    if (old != nullptr) swift_release(const_cast<void *>(old));
}

void OAG::Graph::Context::set_update_callback(ClosureFunction<void> callback) OAG_NOEXCEPT {
    if (callback.context() != nullptr) {
        swift_retain(const_cast<void *>(callback.context()));
    }
    pthread_mutex_lock(&contextsLock);
    const void *old = _update_callback.context();
    _update_callback = callback;
    pthread_mutex_unlock(&contextsLock);
    if (old != nullptr) swift_release(const_cast<void *>(old));
}

void OAG::Graph::Context::set_needs_update() OAG_NOEXCEPT {
    // Under the lock: a context that leaves computes the flag of the graph from those of the others.
    pthread_mutex_lock(&contextsLock);
    _needsUpdate = 1;
    _graph->needsUpdate = true;
    pthread_mutex_unlock(&contextsLock);
}

std::vector<const OAG::Graph *> OAG::Graph::live_graphs() {
    pthread_mutex_lock(&contextsLock);
    auto result = liveGraphs;
    pthread_mutex_unlock(&contextsLock);
    std::sort(result.begin(), result.end(), [](const auto *lhs, const auto *rhs) { return lhs->id > rhs->id; });
    return result;
}

bool OAG::Graph::has_contexts() const OAG_NOEXCEPT {
    pthread_mutex_lock(&contextsLock);
    const bool result = !_contexts.empty();
    pthread_mutex_unlock(&contextsLock);
    return result;
}

// Under the lock: has_open_contexts reads the flags of all contexts of the graph.
void OAG::Graph::Context::set_closing() OAG_NOEXCEPT {
    pthread_mutex_lock(&contextsLock);
    _isClosing = true;
    pthread_mutex_unlock(&contextsLock);
}

bool OAG::Graph::has_open_contexts() const OAG_NOEXCEPT {
    pthread_mutex_lock(&contextsLock);
    const bool result = std::any_of(_contexts.begin(), _contexts.end(), [](auto *c) { return !c->is_closing(); });
    pthread_mutex_unlock(&contextsLock);
    return result;
}

// Of the handles that share a graph, the earliest deadline counts.
uint64_t OAG::Graph::earliest_deadline() const OAG_NOEXCEPT {
    uint64_t result = UINT64_MAX;
    pthread_mutex_lock(&contextsLock);
    for (const Context *context : _contexts) result = std::min(result, context->get_deadline());
    pthread_mutex_unlock(&contextsLock);
    return result;
}

// A transaction of any context of the graph serves the requests of all of them.
void OAG::Graph::deliver_needs_update(OAGAttribute keep) OAG_NOEXCEPT {
    if (!needsUpdate.exchange(false)) return;
    // Copied and retained first: a callback may replace itself or invalidate its context.
    std::vector<std::pair<OAGUniqueID, ClosureFunction<void>>> due;
    pthread_mutex_lock(&contextsLock);
    for (Context *context : _contexts) {
        if (context->_needsUpdate.exchange(0) == 0 || !context->_update_callback) continue;
        if (const void *kept = context->_update_callback.context()) swift_retain(const_cast<void *>(kept));
        due.emplace_back(context->_id, context->_update_callback);
    }
    pthread_mutex_unlock(&contextsLock);
    OAGAttributesBeginUse();
    // What they read is no input of the rule whose read of another graph may have started this transaction.
    const void *subgraph = nullptr;
    bool modified = false;
    const OAGAttribute outer = OAGGraphExchangeUpdatingAttribute(OAGAttributeNil, &subgraph, &modified);
    for (const auto &[id, callback] : due) {
        // An earlier callback may have destroyed the context. By identifier: its address can be reused.
        pthread_mutex_lock(&contextsLock);
        const bool shares = std::any_of(_contexts.begin(), _contexts.end(), [id](auto *c) { return c->_id == id; });
        pthread_mutex_unlock(&contextsLock);
        if (shares) callback();
        if (const void *kept = callback.context()) swift_release(const_cast<void *>(kept));
    }
    OAGGraphExchangeUpdatingAttribute(outer, &subgraph, &modified);
    OAGAttributesEndUse(keep);
}

const bool OAG::Graph::Context::thread_is_updating() const OAG_NOEXCEPT {
    return _graph->thread_is_updating() && _graph->is_context_updating(*this);
}
