//
//  Graph.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Graph/Subgraph.hpp>
#include <OpenAttributeGraph/OAGGraphDescription.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#if OAG_TARGET_OS_DARWIN
#include <mach/mach_time.h>
#else
#include <time.h>
#endif

pthread_key_t OAG::Graph::_current_update_key;

// Both keys, on first use: an update or a lookup of the current subgraph can come before the first graph, and a key
// that was not created is key 0, which belongs to someone else.
void OAG::Graph::make_keys() OAG_NOEXCEPT {
    // libdispatch is not supported on WASI
    // Tracked via https://github.com/swiftwasm/swift/issues/5565
    #if !OAG_TARGET_OS_WASI
    static dispatch_once_t make_keys;
    dispatch_once_f(&make_keys, nullptr, [](void * _Nullable context){
        pthread_key_create(&_current_update_key, nullptr);
        OAG::Subgraph::make_current_subgraph_key();
    });
    #endif
}

OAG::Graph::Graph() OAG_NOEXCEPT {
    make_keys();
    // TODO
}

namespace {
void *frame_of(void *value) {
    return reinterpret_cast<void *>(reinterpret_cast<uintptr_t>(value) & ~static_cast<uintptr_t>(1));
}

uint64_t now() {
#if OAG_TARGET_OS_DARWIN
    return mach_absolute_time();
#else
    // GUESS: the clock where there is no mach time, in nanoseconds.
    timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return static_cast<uint64_t>(time.tv_sec) * 1000000000 + time.tv_nsec;
#endif
}
}

// Without a graph too: an evaluation under a hidden update records its own inputs.
OAG::Graph::UpdateScope::UpdateScope(Graph *graph, OAGGraphRef ref, bool counts, OAGAttribute keep) OAG_NOEXCEPT :
_graph(graph),
_context(ref != nullptr ? &ref->context : nullptr),
_previous(pthread_getspecific(current_key())) {
    const bool starts = counts && graph != nullptr && !graph->thread_is_updating();
    if (starts) ++graph->transactions;
    pthread_setspecific(current_key(), this);
    // Once the thread counts as updating, so that a read in a callback starts no transaction of its own.
    if (starts) graph->deliver_needs_update(keep);
}

OAG::Graph::UpdateScope::~UpdateScope() OAG_NOEXCEPT {
    pthread_setspecific(current_key(), _previous);
}

bool OAG::Graph::deadline_passed() OAG_NOEXCEPT {
    auto *scope = static_cast<const UpdateScope *>(frame_of(pthread_getspecific(current_key())));
    return scope != nullptr && scope->_graph != nullptr && now() >= scope->_graph->earliest_deadline();
}

bool *OAG::Graph::cancel_flag() OAG_NOEXCEPT {
    auto *innermost = static_cast<UpdateScope *>(frame_of(pthread_getspecific(current_key())));
    for (auto *scope = innermost; scope != nullptr; scope = static_cast<UpdateScope *>(frame_of(scope->_previous))) {
        if (scope->catches_cancel) return &scope->cancelled;
    }
    return innermost != nullptr ? &innermost->cancelled : nullptr;
}

std::vector<OAGAttribute> OAG::Graph::running_rules() {
    std::vector<OAGAttribute> rules;
    for (void *value = pthread_getspecific(current_key()); value != nullptr;) {
        auto *scope = static_cast<const UpdateScope *>(frame_of(value));
        if (scope->rule != OAGAttributeNil) rules.push_back(scope->rule);
        value = scope->_previous;
    }
    return rules;
}

bool OAG::Graph::updates_are_hidden() OAG_NOEXCEPT {
    void *value = pthread_getspecific(current_key());
    return value != frame_of(value);
}

void OAG::Graph::all_start_profiling(uint32_t) OAG_NOEXCEPT {
    // TODO
}
void OAG::Graph::all_stop_profiling() OAG_NOEXCEPT {
    // TODO
}
void OAG::Graph::start_profiling(uint32_t) OAG_NOEXCEPT {
    // TODO
}
void OAG::Graph::stop_profiling() OAG_NOEXCEPT {
    // TODO
}

// GUESS: hiding the updates changes what reads record, not whether the thread is updating.
const bool OAG::Graph::thread_is_updating() const OAG_NOEXCEPT {
    for (void *value = pthread_getspecific(current_key()); value != nullptr;) {
        auto *scope = static_cast<const UpdateScope *>(frame_of(value));
        if (scope->_graph == this) return true;
        value = scope->_previous;
    }
    return false;
}

const bool OAG::Graph::is_context_updating(const OAG::Graph::Context &context) const OAG_NOEXCEPT {
    for (void *value = pthread_getspecific(current_key()); value != nullptr;) {
        auto *scope = static_cast<const UpdateScope *>(frame_of(value));
        if (scope->_context == &context) return true;
        value = scope->_previous;
    }
    return false;
}
