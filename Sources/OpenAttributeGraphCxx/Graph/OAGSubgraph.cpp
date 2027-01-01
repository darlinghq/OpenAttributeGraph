//
//  OAGSubgraph.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGSubgraph.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraphCxx/Graph/Subgraph.hpp>
#include <OpenAttributeGraph/OAGGraphContext.h>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include <OpenAttributeGraphCxx/Misc/env.hpp>
#include "../Attribute/AttributeSnapshot.hpp"
#include "../Attribute/AttributeUse.hpp"
#include "OAGTree.hpp"
#include <optional>
#include <pthread.h>
#include <dispatch/dispatch.h>
#include <algorithm>
#include <atomic>
#include <unordered_map>
#include <unordered_set>
#include <vector>

// Implemented with the attributes (OAGAttribute.cpp).
std::vector<OAGAttribute> OAGAttributesOfSubgraphs(const std::vector<OAGSubgraphRef> &subgraphs, OAGAttributeFlags flags,
                                                   bool onlyDirty);
void OAGAttributesSettle(OAGAttribute attribute);
void OAGAttributesInvalidateSubgraphs(const std::vector<OAGSubgraphRef> &subgraphs);
void OAGAttributesForgetSubgraph(OAGSubgraphRef subgraph);
void OAGAttributesForgetTree(OAG::Graph *graph, uint64_t record);
OAGAttribute OAGAttributesSource(OAGAttribute attribute);
OAGGraphRef OAGSubgraphFindGraph(OAGSubgraphRef subgraph, OAG::Graph **data);

extern "C" void *swift_retain(void *object);
extern "C" void swift_release(void *object);

namespace {
// The tree of subgraphs. A parent does not own its children: it only lists the ones that were added to it (they are
// kept alive by whoever created them, and leave the lists when they are invalidated or released). As on Apple platforms
// it may have cycles, so every walk visits a subgraph once.
struct SubgraphLinks {
    std::vector<OAGSubgraphRef> children;
    std::vector<OAGSubgraphRef> parents;
    std::vector<uint8_t> childTags;
    bool invalid = false;
    // The graph ref it was created with was released, and its context must not be followed.
    bool graphReleased = false;
    // Of the graph context it was created in. The address of a context can be reused, this cannot.
    OAGUniqueID contextID = 0;
    // Counts the subgraphs ever created: the "id" of graph descriptions.
    uint64_t serial = 0;
    // Kept for the owner of the subgraph.
    uint32_t index = 0;
    // Never freed, unlike the graph object it was created with.
    OAG::Graph *graph = nullptr;
    // In the order they were added.
    std::vector<OAGObserverID> observerIDs;
};

// An observer that neither ran nor was removed. It owns a reference to the closure context, as Swift passes the
// closure unretained.
struct Observer {
    OAGSubgraphRef subgraph;
    OAG::ClosureFunction<void> closure;
};

pthread_mutex_t linksLock = PTHREAD_MUTEX_INITIALIZER;
std::unordered_map<OAGSubgraphRef, SubgraphLinks> links;
std::unordered_map<OAGObserverID, Observer> observers;
uint64_t subgraphSerial = 0;

// Removes the observer and, unless it is gone already, calls it if `run` and releases it. Both without linksLock: the
// closure and the deinitializers of its context may use the graph.
void end_observer(OAGObserverID observerID, bool run) {
    pthread_mutex_lock(&linksLock);
    auto it = observers.find(observerID);
    if (it == observers.end()) {
        pthread_mutex_unlock(&linksLock);
        return;
    }
    const OAG::ClosureFunction<void> closure = it->second.closure;
    auto owner = links.find(it->second.subgraph);
    if (owner != links.end()) {
        auto &ids = owner->second.observerIDs;
        ids.erase(std::remove(ids.begin(), ids.end(), observerID), ids.end());
    }
    observers.erase(it);
    pthread_mutex_unlock(&linksLock);
    if (run) closure();
    if (closure.context() != nullptr) swift_release(const_cast<void *>(closure.context()));
}

// Called with linksLock held.
void unlink_parent_locked(OAGSubgraphRef parent, OAGSubgraphRef child) {
    auto parentIt = links.find(parent);
    if (parentIt != links.end()) {
        auto &children = parentIt->second.children;
        auto &tags = parentIt->second.childTags;
        for (size_t index = 0; index < children.size(); ++index) {
            if (children[index] == child) {
                // As measured: the last child takes the place of the one that leaves.
                children[index] = children.back();
                tags[index] = tags.back();
                children.pop_back();
                tags.pop_back();
                break;
            }
        }
    }
    auto childIt = links.find(child);
    if (childIt != links.end()) {
        auto &parents = childIt->second.parents;
        parents.erase(std::remove(parents.begin(), parents.end(), parent), parents.end());
    }
}

// The subgraph and everything below it that is not invalid, each once. Called with linksLock held.
std::vector<OAGSubgraphRef> subtree_locked(OAGSubgraphRef root) {
    std::vector<OAGSubgraphRef> result;
    std::vector<OAGSubgraphRef> pending{root};
    std::unordered_set<OAGSubgraphRef> visited;
    while (!pending.empty()) {
        OAGSubgraphRef subgraph = pending.back();
        pending.pop_back();
        if (!visited.insert(subgraph).second) continue;
        auto it = links.find(subgraph);
        if (it != links.end() && it->second.invalid) continue;
        result.push_back(subgraph);
        if (it != links.end()) {
            for (OAGSubgraphRef child : it->second.children) pending.push_back(child);
        }
    }
    return result;
}

// Marks the subgraphs that `roots_locked` names and those below them invalid and detaches them. It is called with
// linksLock held, which is kept until all are marked. Safe for a subgraph that is gone.
template <typename Roots>
void invalidate_subtrees(Roots roots_locked) {
    // Attributes are destroyed once the whole subtree is marked.
    const OAG::AttributeUse use;
    std::vector<OAGSubgraphRef> doomed;
    std::vector<OAGObserverID> due;
    std::vector<OAG::Graph *> used;
    std::vector<std::pair<OAG::Graph *, uint64_t>> records;
    pthread_mutex_lock(&linksLock);
    std::vector<OAGSubgraphRef> pending = roots_locked();
    while (!pending.empty()) {
        OAGSubgraphRef subgraph = pending.back();
        pending.pop_back();
        auto it = links.find(subgraph);
        if (it == links.end() || it->second.invalid) continue;
        it->second.invalid = true;
        if (it->second.graph != nullptr) --it->second.graph->subgraphs;
        used.push_back(it->second.graph);
        if (const uint64_t record = OAGTreeInvalidate(subgraph)) records.emplace_back(it->second.graph, record);
        doomed.push_back(subgraph);
        for (OAGSubgraphRef child : it->second.children) pending.push_back(child);
    }
    for (OAGSubgraphRef subgraph : doomed) {
        auto parents = links[subgraph].parents;
        for (OAGSubgraphRef parent : parents) unlink_parent_locked(parent, subgraph);
        links[subgraph].children.clear();
        links[subgraph].childTags.clear();
        const auto &ids = links[subgraph].observerIDs;
        due.insert(due.end(), ids.begin(), ids.end());
    }
    pthread_mutex_unlock(&linksLock);
    for (OAG::Graph *graph : used) OAGAttributesUseGraph(graph);
    OAGAttributesInvalidateSubgraphs(doomed);
    // Their trees are read until the attributes are destroyed.
    for (const auto &[graph, record] : records) OAGAttributesForgetTree(graph, record);
    for (OAGSubgraphRef subgraph : doomed) {
        if (subgraph->subgraph != nullptr) subgraph->subgraph->setInvalid(true);
    }
    // By identifier: an observer may remove others, or release a subgraph of the list.
    for (OAGObserverID observerID : due) end_observer(observerID, true);
}

// An apply or update uses the graph of its subgraph, also when it lists nothing.
void use_graph_of(OAGSubgraphRef subgraph) {
    OAG::Graph *graph;
    OAGSubgraphFindGraph(subgraph, &graph);
    OAGAttributesUseGraph(graph);
}

void invalidate_subtree(OAGSubgraphRef root) {
    invalidate_subtrees([root] { return std::vector<OAGSubgraphRef>{root}; });
}
}

namespace {
CFRuntimeClass &subgraph_type_id() {
    static auto dealloc = [](const void* ptr) {
        OAGSubgraphRef storage = (OAGSubgraphRef)ptr;
        invalidate_subtree(storage);
        // Attributes still waiting to be destroyed must not keep a pointer to it.
        OAGAttributesForgetSubgraph(storage);
        pthread_mutex_lock(&linksLock);
        links.erase(storage);
        pthread_mutex_unlock(&linksLock);
        OAGTreeDetach(storage);
        auto subgraph = storage->subgraph;
        if (subgraph == nullptr) {
            return;
        }
        subgraph->clear_object();
        subgraph->invalidate_and_delete_(false);
    };
    static CFRuntimeClass klass = {
        0,
        "OAGSubgraph",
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

// The subgraphs of a graph context leave with it.
void OAGSubgraphsInvalidateContext(OAGUniqueID contextID) {
    invalidate_subtrees([contextID] {
        std::vector<OAGSubgraphRef> roots;
        for (const auto &[subgraph, link] : links) {
            if (!link.invalid && link.contextID == contextID) roots.push_back(subgraph);
        }
        return roots;
    });
}

void OAGSubgraphsForgetGraph(OAGUniqueID contextID) {
    pthread_mutex_lock(&linksLock);
    for (auto &[subgraph, link] : links) {
        if (link.contextID == contextID) link.graphReleased = true;
    }
    pthread_mutex_unlock(&linksLock);
}

// Takes linksLock like OAGSubgraphIsInvalidated.
std::vector<OAG::SubgraphSnapshot> OAG::subgraphs_of(const Graph &graph) {
    std::vector<SubgraphSnapshot> result;
    pthread_mutex_lock(&linksLock);
    for (const auto &[subgraph, link] : links) {
        if (!link.invalid && link.graph == &graph) result.push_back({subgraph, link.serial, link.contextID, {}});
    }
    pthread_mutex_unlock(&linksLock);
    std::sort(result.begin(), result.end(), [](const auto &lhs, const auto &rhs) { return lhs.id < rhs.id; });
    return result;
}

// The graph ref of the subgraph, or null once that is released, and in `data` the graph object, which is never freed.
// Takes linksLock like OAGSubgraphIsInvalidated.
OAGGraphRef OAGSubgraphFindGraph(OAGSubgraphRef subgraph, OAG::Graph **data) {
    pthread_mutex_lock(&linksLock);
    const auto it = links.find(subgraph);
    const bool released = it == links.end() || it->second.graphReleased;
    *data = it != links.end() ? it->second.graph : nullptr;
    pthread_mutex_unlock(&linksLock);
    return released ? nullptr : OAGGraphContextGetGraph(subgraph->subgraph->get_context());
}

// Takes linksLock, which may be done with attributeLock held and never the other way round.
bool OAGSubgraphIsInvalidated(OAGSubgraphRef subgraph) {
    pthread_mutex_lock(&linksLock);
    auto it = links.find(subgraph);
    const bool invalid = it != links.end() && it->second.invalid;
    pthread_mutex_unlock(&linksLock);
    return invalid;
}

CFTypeID OAGSubgraphGetTypeID() {
    static CFTypeID type = _CFRuntimeRegisterClass(&subgraph_type_id());
    return type;
}

OAGSubgraphRef OAGSubgraphCreate(OAGGraphRef cf_graph) {
    return OAGSubgraphCreate2(cf_graph, OAGAttributeNil);
}

OAGSubgraphRef OAGSubgraphCreate2(OAGGraphRef cf_graph, OAGAttribute attribute) {
    OAG::Graph::Context &context = OAG::Graph::Context::from_cf(cf_graph);
    const CFIndex extraSize = sizeof(OAGSubgraphStorage)-sizeof(CFRuntimeBase);
    #if OAG_TARGET_CPU_WASM32
    // FIXME: extraSize will always be 8 thus it will fail on WASM. Investate later.
    static_assert(extraSize == 8);
    #else
    static_assert(extraSize == sizeof(void *));
    #endif
    OAGSubgraphRef cf_subgrah = (OAGSubgraphRef)_CFRuntimeCreateInstance(kCFAllocatorDefault, OAGSubgraphGetTypeID(), extraSize, nullptr);
    if (cf_subgrah == nullptr) {
        OAG::precondition_failure("memory allocation failure.");
    }
    cf_subgrah->subgraph = new OAG::Subgraph((OAG::SubgraphObject *)cf_subgrah, context, attribute);
    const bool recording = OAGSubgraphShouldRecordTree();
    // Before linksLock, which attributeLock comes before.
    const OAGAttribute source = recording ? OAGAttributesSource(attribute) : OAGAttributeNil;
    pthread_mutex_lock(&linksLock);
    links[cf_subgrah].graph = &context.get_graph();
    links[cf_subgrah].contextID = context.get_id();
    links[cf_subgrah].serial = ++subgraphSerial;
    ++context.get_graph().subgraphs;
    ++context.get_graph().createdSubgraphs;
    if (recording) {
        OAGTreeBeginElement(cf_subgrah, &context.get_graph(), OAGAttributeNil, OAGAttributeNil, nullptr, 0);
        if (attribute != OAGAttributeNil) OAGTreeSetOwner(cf_subgrah, attribute, source);
    }
    pthread_mutex_unlock(&linksLock);
    return cf_subgrah;
}

_Nullable OAGSubgraphRef OAGSubgraphGetCurrent() {
    OAG::Subgraph *subgraph = OAG::Subgraph::get_current();
    if (subgraph == nullptr) {
        return nullptr;
    }
    return subgraph->to_cf();
}

void OAGSubgraphSetCurrent(_Nullable OAGSubgraphRef cf_subgraph) {
    OAG::Subgraph *old_subgraph = OAG::Subgraph::get_current();
    if (cf_subgraph == nullptr) {
        OAG::Subgraph::set_current(nullptr);
    } else {
        OAG::Subgraph *subgraph = cf_subgraph->subgraph;
        OAG::Subgraph::set_current(subgraph);
        if (subgraph != nullptr) {
            CFRetain(cf_subgraph);
        }
    }
    if (old_subgraph != nullptr) {
        OAGSubgraphRef old_cf_Subgraph = old_subgraph->to_cf();
        if (old_cf_Subgraph) {
            CFRelease(old_cf_Subgraph);
        }
    }
}

OAGGraphContextRef OAGSubgraphGetCurrentGraphContext() {
    OAG::Subgraph *subgraph = OAG::Subgraph::get_current();
    if (subgraph == nullptr) {
        return nullptr;
    }
    OAG::Graph *data;
    return OAGSubgraphFindGraph(subgraph->to_cf(), &data) != nullptr ? subgraph->get_context() : nullptr;
}

void OAGSubgraphInvalidate(OAGSubgraphRef cf_subgraph) {
    if (cf_subgraph->subgraph == nullptr) {
        return;
    }
    // Detaches the subgraph and the ones below it from the tree, so that updates and applies skip them.
    invalidate_subtree(cf_subgraph);
    cf_subgraph->subgraph->invalidate_and_delete_(false);
}

bool OAGSubgraphIsValid(OAGSubgraphRef cf_subgraph) {
    if (cf_subgraph->subgraph == nullptr) {
        return false;
    }
    return !cf_subgraph->subgraph->isInvalid();
}

OAGGraphRef OAGSubgraphGetGraph(OAGSubgraphRef cf_subgraph) {
    if (cf_subgraph->subgraph == nullptr) {
        OAG::precondition_failure("accessing invalidated subgraph");
    }
    OAG::Graph *data;
    const OAGGraphRef graph = OAGSubgraphFindGraph(cf_subgraph, &data);
    if (graph == nullptr) {
        OAG::precondition_failure("accessing the released graph of a subgraph");
    }
    return graph;
}

void OAGSubgraphAddChild(OAGSubgraphRef parent, OAGSubgraphRef child) {
    OAGSubgraphAddChild2(parent, child, 0);
}

void OAGSubgraphAddChild2(OAGSubgraphRef parent, OAGSubgraphRef child, uint8_t tag) {
    if (parent == nullptr || child == nullptr) {
        return;
    }
    pthread_mutex_lock(&linksLock);
    auto parentIt = links.find(parent);
    auto childIt = links.find(child);
    if (parentIt != links.end() && childIt != links.end() && !parentIt->second.invalid && !childIt->second.invalid) {
        // The child's parents are searched: they are few, the children of a parent may be many.
        auto &parents = childIt->second.parents;
        if (std::find(parents.begin(), parents.end(), parent) == parents.end()) {
            parentIt->second.children.push_back(child);
            parentIt->second.childTags.push_back(tag);
            parents.push_back(parent);
        }
    }
    pthread_mutex_unlock(&linksLock);
}

void OAGSubgraphRemoveChild(OAGSubgraphRef parent, OAGSubgraphRef child) {
    pthread_mutex_lock(&linksLock);
    unlink_parent_locked(parent, child);
    pthread_mutex_unlock(&linksLock);
}

uint32_t OAGSubgraphGetIndex(OAGSubgraphRef cf_subgraph) {
    pthread_mutex_lock(&linksLock);
    auto it = links.find(cf_subgraph);
    const uint32_t index = it != links.end() ? it->second.index : 0;
    pthread_mutex_unlock(&linksLock);
    return index;
}

void OAGSubgraphSetIndex(OAGSubgraphRef cf_subgraph, uint32_t index) {
    pthread_mutex_lock(&linksLock);
    auto it = links.find(cf_subgraph);
    if (it != links.end()) it->second.index = index;
    pthread_mutex_unlock(&linksLock);
}

OAGSubgraphRef OAGSubgraphGetChild(OAGSubgraphRef cf_subgraph, uint32_t index, uint8_t *_Nullable tag_out) {
    OAGSubgraphRef child = nullptr;
    pthread_mutex_lock(&linksLock);
    auto it = links.find(cf_subgraph);
    if (it != links.end() && index < it->second.children.size()) {
        child = it->second.children[index];
        if (tag_out != nullptr) *tag_out = it->second.childTags[index];
    }
    pthread_mutex_unlock(&linksLock);
    return child;
}

uint32_t OAGSubgraphGetChildCount(OAGSubgraphRef cf_subgraph) {
    pthread_mutex_lock(&linksLock);
    auto it = links.find(cf_subgraph);
    const uint32_t count = it != links.end() ? static_cast<uint32_t>(it->second.children.size()) : 0;
    pthread_mutex_unlock(&linksLock);
    return count;
}

OAGSubgraphRef OAGSubgraphGetParent(OAGSubgraphRef cf_subgraph, int64_t index) {
    OAGSubgraphRef parent = nullptr;
    pthread_mutex_lock(&linksLock);
    auto it = links.find(cf_subgraph);
    if (it != links.end() && index >= 0 && static_cast<size_t>(index) < it->second.parents.size()) {
        parent = it->second.parents[index];
    }
    pthread_mutex_unlock(&linksLock);
    return parent;
}

uint64_t OAGSubgraphGetParentCount(OAGSubgraphRef cf_subgraph) {
    pthread_mutex_lock(&linksLock);
    auto it = links.find(cf_subgraph);
    const uint64_t count = it != links.end() ? it->second.parents.size() : 0;
    pthread_mutex_unlock(&linksLock);
    return count;
}

bool OAGSubgraphIsAncestor(OAGSubgraphRef cf_subgraph, OAGSubgraphRef other) {
    // True if `cf_subgraph` is `other` or lies above it.
    pthread_mutex_lock(&linksLock);
    const auto tree = subtree_locked(cf_subgraph);
    pthread_mutex_unlock(&linksLock);
    return std::find(tree.begin(), tree.end(), other) != tree.end();
}

void OAGSubgraphApply(OAGSubgraphRef cf_subgraph,
                     OAGAttributeFlags flags,
                     const void (*function)(const void * _Nullable context OAG_SWIFT_CONTEXT, OAGAttribute attribute) OAG_SWIFT_CC(swift),
                     const void * _Nullable context) {
    if (cf_subgraph->subgraph == nullptr) {
        return;
    }
    // The attributes of the subgraph and of the subgraphs below it that carry any of the flags. The list is taken
    // first: the callback may create attributes and subgraphs.
    pthread_mutex_lock(&linksLock);
    const auto tree = subtree_locked(cf_subgraph);
    pthread_mutex_unlock(&linksLock);
    OAG::ClosureFunction<void, OAGAttribute> body(function, context);
    const OAG::AttributeUse use;
    use_graph_of(cf_subgraph);
    for (OAGAttribute attribute : OAGAttributesOfSubgraphs(tree, flags, false)) {
        body(attribute);
    }
}

void OAGSubgraphUpdate(OAGSubgraphRef cf_subgraph, OAGAttributeFlags flags) {
    if (cf_subgraph->subgraph == nullptr) {
        return;
    }
    // Evaluates the rules that carry any of the flags, in the subgraph and below it, and that were not evaluated
    // since they were created or since an input changed. Nothing reads them (SwiftUI's transactional attributes run
    // their effects when they are evaluated), and evaluating them may create more of them, so repeat until none is left.
    const OAG::AttributeUse use;
    use_graph_of(cf_subgraph);
    // All its evaluations belong to one transaction, which there is none of if nothing is dirty.
    std::optional<OAG::Graph::UpdateScope> transaction;
    for (int pass = 0; pass < 64; ++pass) {
        pthread_mutex_lock(&linksLock);
        const auto tree = subtree_locked(cf_subgraph);
        pthread_mutex_unlock(&linksLock);
        const auto dirty = OAGAttributesOfSubgraphs(tree, flags, true);
        if (dirty.empty()) {
            return;
        }
        if (!transaction) {
            OAG::Graph *graph;
            const OAGGraphRef ref = OAGSubgraphFindGraph(cf_subgraph, &graph);
            transaction.emplace(graph, ref);
        }
        // Newest first.
        for (auto attribute = dirty.rbegin(); attribute != dirty.rend(); ++attribute) {
            // GUESS: an update inside a rule is no read of that rule, and a cancel in it does not cancel the rule.
            OAG::Graph::UpdateScope visit(nullptr, nullptr, false);
            visit.catches_cancel = true;
            OAGGraphUpdateValue(*attribute);
            // What a cancel left stale is not tried again.
            if (visit.cancelled) OAGAttributesSettle(*attribute);
        }
    }
}

bool OAGSubgraphIsDirty(OAGSubgraphRef cf_subgraph, OAGAttributeFlags flags) {
    if (cf_subgraph->subgraph == nullptr) {
        return false;
    }
    pthread_mutex_lock(&linksLock);
    const auto tree = subtree_locked(cf_subgraph);
    pthread_mutex_unlock(&linksLock);
    return !OAGAttributesOfSubgraphs(tree, flags, true).empty();
}

// Exact, where Apple's framework goes on returning true after the flag was cleared or the child removed.
bool OAGSubgraphIntersects(OAGSubgraphRef cf_subgraph, OAGAttributeFlags flags) {
    pthread_mutex_lock(&linksLock);
    const auto tree = subtree_locked(cf_subgraph);
    pthread_mutex_unlock(&linksLock);
    return !OAGAttributesOfSubgraphs(tree, flags, false).empty();
}

OAGObserverID OAGSubgraphAddObserver(OAGSubgraphRef cf_subgraph,
                                 const void (*function)(const void * _Nullable context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
                                 const void * _Nullable context) {
    const OAGObserverID observerID = static_cast<OAGObserverID>(OAGMakeUniqueID());
    pthread_mutex_lock(&linksLock);
    auto it = links.find(cf_subgraph);
    // GUESS: an observer added to an invalid subgraph never runs.
    if (it != links.end() && !it->second.invalid) {
        if (context != nullptr) swift_retain(const_cast<void *>(context));
        it->second.observerIDs.push_back(observerID);
        observers.emplace(observerID, Observer{cf_subgraph, OAG::ClosureFunction<void>(function, context)});
    }
    pthread_mutex_unlock(&linksLock);
    return observerID;
}

void OAGSubgraphRemoveObserver(OAGSubgraphRef cf_subgraph, OAGObserverID observerID) {
    end_observer(observerID, false);
}

#if !OAG_TARGET_OS_WASI
static std::atomic<bool> should_record_tree;
static dispatch_once_t should_record_tree_once;

void init_should_record_tree(void * _Nullable context) {
    should_record_tree = OAG::get_env("OAG_TREE") != 0;
}
#endif

bool OAGSubgraphShouldRecordTree() {
    #if !OAG_TARGET_OS_WASI
    dispatch_once_f(&should_record_tree_once, NULL, init_should_record_tree);
    return should_record_tree;
    #else
    return false;
    #endif
}

void OAGSubgraphSetShouldRecordTree() {
    #if !OAG_TARGET_OS_WASI
    dispatch_once_f(&should_record_tree_once, NULL, init_should_record_tree);
    should_record_tree = true;
    #endif
}

void OAGSubgraphBeginTreeElement(OAGAttribute attribute, OAGTypeID type, uint32_t flags) {
    const OAGSubgraphRef subgraph = OAGSubgraphGetCurrent();
    if (subgraph == nullptr) return;
    const OAGAttribute source = OAGAttributesSource(attribute);
    // Under linksLock: an invalidation finds the tree made here, or has marked the subgraph, which then gets none.
    pthread_mutex_lock(&linksLock);
    const auto it = links.find(subgraph);
    const OAG::Graph *graph = it != links.end() && !it->second.invalid ? it->second.graph : nullptr;
    OAGTreeBeginElement(subgraph, graph, attribute, source, type, flags);
    pthread_mutex_unlock(&linksLock);
}

void OAGSubgraphSetTreeOwner(OAGSubgraphRef cf_subgraph, OAGAttribute owner) {
    OAGTreeSetOwner(cf_subgraph, owner, OAGAttributesSource(owner));
}

void OAGSubgraphAddTreeValue(OAGAttribute attribute, OAGTypeID type, const char * key, uint32_t flags) {
    OAGTreeAddElementValue(OAGSubgraphGetCurrent(), attribute, type, key, flags);
}

void OAGSubgraphEndTreeElement(OAGAttribute attribute) {
    OAGTreeEndElement(OAGSubgraphGetCurrent());
}

OAGTreeElement OAGSubgraphGetTreeRoot(OAGSubgraphRef cf_subgraph) {
    return OAGTreeGetRoot(cf_subgraph);
}
