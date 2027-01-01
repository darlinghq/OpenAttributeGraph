//
//  OAGAttribute.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraph/OAGComparison.h>
#include <OpenAttributeGraph/OAGSubgraph.h>
#include "AttributeSnapshot.hpp"
#include "AttributeUse.hpp"
#include "../Graph/OAGTree.hpp"
#include <OpenAttributeGraphCxx/Attribute/AttributeID.hpp>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>
#include <Utilities/find_in_both.hpp>
#include <algorithm>
#include <cstdlib>
#include <iterator>
#include <optional>
#include <pthread.h>
#include <tuple>
#include <type_traits>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

const OAGAttribute OAGAttributeNil = OAGAttribute(OAG::AttributeID::Kind::Null);

extern "C" const void *OAGSwiftRuleValueMetadata(long index);
extern "C" const void *OAGSwiftRuleBodyMetadata(long index);
extern "C" uint32_t OAGSwiftRuleFlags(long index);
extern "C" void OAGSwiftUpdateRule(long index, void *body, OAGAttribute attribute);
extern "C" void OAGSwiftDestroyBody(long index, void *body);
extern "C" void OAGSwiftRetainRuleType(long index);
extern "C" void OAGSwiftReleaseRuleType(long index);
extern "C" const void *OAGSwiftMainThreadHandlerGraph();
extern "C" void OAGSwiftRunOnMainThread(void (*function)(const void *context), const void *context);
// Implemented with the subgraphs (OAGSubgraph.cpp).
bool OAGSubgraphIsInvalidated(OAGSubgraphRef subgraph);
OAGGraphRef OAGSubgraphFindGraph(OAGSubgraphRef subgraph, OAG::Graph **data);

namespace {
thread_local OAGAttribute updatingAttribute = OAGAttributeNil;
// The body of the rule being updated was mutated with invalidation before this run.
thread_local bool updatingRunModified = false;
// The current subgraph when that evaluation started, only ever compared; null inside Subgraph.apply.
thread_local const void *updatingSubgraph = nullptr;
// `updatingAttribute` is only that of an OAGGraphWithUpdate callback: no rule is running.
thread_local bool updatingCallbackOnly = false;

// How deep the uses of a thread nest, and the graphs it has used since the outermost one began.
struct ThreadUses {
    uint32_t depth = 0;
    uint32_t count = 0;
    // Room without an allocation for what most uses hold; `more` takes the rest.
    OAG::DestructionQueue *first[2] = {};
    std::vector<OAG::DestructionQueue *> *more = nullptr;

    OAG::DestructionQueue *held(uint32_t i) const {
        return i < std::size(first) ? first[i] : (*more)[i - std::size(first)];
    }
};
// pthread key destructors can use a graph after C++ thread_local destructors ran.
static_assert(std::is_trivially_destructible_v<ThreadUses>);
thread_local ThreadUses ownUses;
// While in a use: `ownUses`, or those of the thread that passed its rule to a main thread handler running it here.
// Apart from them, so that a read outside any use costs one load.
thread_local ThreadUses *activeUses = nullptr;

// For attributes that have no graph.
OAG::DestructionQueue graphlessDestruction;

bool contains(const std::vector<OAG::DestructionQueue *> &queues, const OAG::DestructionQueue *queue) {
    return std::find(queues.begin(), queues.end(), queue) != queues.end();
}

// Called with attributeLock held, for every use of an attribute whose pointers or presence a use has to keep.
void hold_locked(OAG::DestructionQueue *queue) {
    ThreadUses *uses = activeUses;
    if (uses == nullptr) return;
    for (uint32_t i = 0; i < uses->count; ++i) {
        if (uses->held(i) == queue) return;
    }
    if (uses->count < std::size(uses->first)) {
        uses->first[uses->count] = queue;
    } else {
        if (uses->more == nullptr) uses->more = new std::vector<OAG::DestructionQueue *>;
        uses->more->push_back(queue);
    }
    ++uses->count;
    ++queue->holds;
}

// Called with attributeLock held. Gives up what a thread holds, adding it to `used` if given.
void release_held(ThreadUses &uses, std::vector<OAG::DestructionQueue *> *used = nullptr) {
    for (uint32_t i = 0; i < uses.count; ++i) {
        auto *queue = uses.held(i);
        --queue->holds;
        if (used != nullptr && !contains(*used, queue)) used->push_back(queue);
    }
    delete uses.more;
    uses.more = nullptr;
    uses.count = 0;
}
}

OAGAttribute OAGGraphGetCurrentAttribute(void) {
    return updatingAttribute;
}

extern "C" OAGAttribute OAGGraphExchangeUpdatingAttribute(OAGAttribute attribute, const void **subgraph,
                                                          bool *modified) {
    std::swap(updatingSubgraph, *subgraph);
    std::swap(updatingRunModified, *modified);
    return std::exchange(updatingAttribute, attribute);
}

// Used by Subgraph.apply (Subgraph.swift) with null, so that the applied subgraph owns what the body creates even if
// it was already current. Returns the previous value to restore.
extern "C" const void *OAGGraphExchangeUpdatingSubgraph(const void *subgraph) {
    return std::exchange(updatingSubgraph, subgraph);
}

// Used by Graph.swift with a main thread handler, whose thread blocks until the rule has run.
extern "C" void *OAGGraphCurrentThreadUses() {
    return activeUses;
}

extern "C" void *OAGGraphExchangeThreadUses(void *uses) {
    return std::exchange(activeUses, static_cast<ThreadUses *>(uses));
}

// As on macOS, a changed input does not count, nor does a mutation that the run itself makes.
bool OAGGraphCurrentAttributeWasModified(void) {
    return updatingRunModified;
}

namespace {
// The generation of an input when the owner last saw it, the update of that, and the generation the owner had seen
// before that update.
struct Seen {
    uint64_t generation = 0;
    uint64_t update = 0;
    uint64_t previousGeneration = 0;

    // Called once the owner has seen `current` in `ownerUpdate`. Every read in one update gets the same answer:
    // changed since the owner's earlier updates.
    bool observe(uint64_t current, uint64_t ownerUpdate) {
        if (update != ownerUpdate) {
            update = ownerUpdate;
            previousGeneration = generation;
        }
        generation = current;
        return previousGeneration != current;
    }
};

// What a rule read. Offset attributes are told apart by their source and the bytes they cover, not by their id: a rule
// can create a new one for the same member in every update.
struct ReadKey {
    OAGAttribute attribute;
    uint64_t offset;
    // kWhole when the attribute itself was read.
    uint64_t size;

    bool operator==(const ReadKey &other) const {
        return attribute == other.attribute && offset == other.offset && size == other.size;
    }
};
constexpr uint64_t kWhole = UINT64_MAX;

struct ObservedGeneration {
    OAGAttribute owner;
    // What the owner read last: the attribute itself, or one with an offset or an indirect one that leads to it.
    OAGAttribute readAs;
    ReadKey key;
    ObservedGeneration *next;
    // By reading the value, and by reading it or asking OAGGraphAnyInputsChanged, which does not show the value.
    Seen read;
    Seen known;
    // Added with OAGGraphAddInput: an input whether or not the owner reads it.
    bool explicitInput = false;
    // The latest update of the owner in which it read this while running, or was told that there is no value.
    uint64_t readItself = 0;
    // The update of the owner in which a read for it last handed the value out, also while it was not running, and
    // the one in which anyInputsChanged reported a change.
    uint64_t handed = 0;
    uint64_t heard = 0;
    // The latest read that handed the value out was one whose evaluation is not counted in `updates`.
    bool uncounted = false;
    // Added with OAGGraphRegisterDependency: gone after the first evaluation that neither registers nor reads it.
    bool registered = false;
    // The smallest identifier it was read by in the latest update of the owner that read it: where a search puts it.
    OAGAttribute leastReadAs = OAGAttributeNil;
    uint64_t leastUpdate = 0;
    // The generation of the input that the owner's latest evaluation used. 0 is none, as the owner did not run since.
    uint64_t used = 0;
};

// What a cached read looks for. Reads of equal bodies share one attribute.
struct CacheKey {
    OAGSubgraphRef subgraph;
    OAGTypeID bodyType;
    long hash;

    bool operator==(const CacheKey &other) const {
        return subgraph == other.subgraph && bodyType == other.bodyType && hash == other.hash;
    }
};
struct CacheKeyHash {
    size_t operator()(const CacheKey &key) const {
        const size_t types = std::hash<const void *>()(key.subgraph) * 31 + std::hash<const void *>()(key.bodyType);
        return types * 31 + std::hash<long>()(key.hash);
    }
};
struct StoredAttribute {
    OAGAttribute id;
    const OAG::swift::metadata *type;
    void *storage;
    bool hasValue;
    long ruleIndex;
    void *body;
    const OAG::swift::metadata *bodyType;
    bool updating;
    // Rules must evaluate on first read and after inputs change. Their initialized
    // output remains available during evaluation, including when a stateful rule
    // compares with or keeps its previous output.
    bool needsEvaluation;
    OAGAttribute parent;
    OAGAttribute dependency;
    uint64_t offset;
    uint64_t generation;
    ObservedGeneration *observers;
    OAGSubgraphRef subgraph;
    OAGGraphRef graph;
    StoredAttribute *next;
    OAGAttribute defaultSource = OAGAttributeNil;
    // The flags set with OAGGraphSetFlags (SwiftUI marks attributes as transactional, removable, ...).
    uint8_t flags = 0;
    // The rule ran since the attribute was created or its value was last invalidated, whether or not it produced a
    // value. Together with needsEvaluation it tells a subgraph update which flagged attributes still have to run.
    bool evaluated = false;
    // The subgraph of the attribute was invalidated: the attribute no longer takes part in subgraph updates and is
    // destroyed as soon as nothing is in use.
    bool subgraphInvalid = false;
    // `graph` was invalidated or released: the value is not kept when the attribute is destroyed.
    bool graphDestroyed = false;
    // Holds a value set from outside. Its body, if it does anything, runs only without a value or after an invalidation.
    bool external = false;
    // Number of the latest evaluation of the rule, the running one while it is updating.
    uint64_t update = 0;
    // The number of the evaluation before that one.
    uint64_t previousUpdate = 0;
    // The inputs of the rule: each attribute it observes, with its record in that attribute's observers.
    std::vector<std::pair<StoredAttribute *, ObservedGeneration *>> inputs;
    // What OAGGraphGetAttributeInfo hands out; created on first use and kept for the life of the attribute.
    OAGAttributeType *typeInfo = nullptr;
    // The attribute is destroyed with this subgraph (see adopt_locked). Usually `subgraph`; offset and indirect
    // attributes have none and report their source's.
    OAGSubgraphRef ownerSubgraph = nullptr;
    // _destroySelf of the body was called.
    bool selfDestroyed = false;
    // The number of bytes an offset attribute covers, 0 if it was created without one.
    uint64_t size = 0;
    // Everything that depends on the attribute, also through others, is running, or stale and neither cancelled nor
    // settled: walk_observers can stop here.
    bool observersMarked = false;
    // The graph that counts this attribute, null for offset and indirect ones. It outlives `graph`.
    OAG::Graph *data = nullptr;
    // While `updating`: `selfModified` as the run started.
    bool runModified = false;
    // The latest run was cancelled and nothing invalidated the rule since: it runs again only if an input changed.
    bool cancelled = false;
    // The inputs of the rule are being brought up to date before it runs. It cannot be entered again, but it is not
    // running: what is read for it now is new to its run.
    bool refreshing = false;
    // Stale after a subgraph update with a cancel in it: updates and dirty checks leave it until it is marked again.
    bool settled = false;
    // An invalidating mutation of the body that no run has finished since.
    bool selfModified = false;
    // The key of the attribute in cachedAttributes, while it is there.
    std::optional<CacheKey> cacheKey;
    // Where it waits to be destroyed: with `data`, else with the graph of its owner subgraph (see adopt_locked).
    OAG::DestructionQueue *queue = nullptr;
    // needsEvaluation is set only because something above changed. The rule runs if that changed one of its inputs.
    bool onlyMarked = false;
};

pthread_mutex_t attributeLock = PTHREAD_MUTEX_INITIALIZER;
StoredAttribute *attributes = nullptr;
uint64_t updateCount = 0;
// Ids are consecutive multiples of kAttributeIDStride and never reused, so a lookup, which every read and write does,
// is an index into this table. Slot 0 belongs to no attribute, and destroyed ones leave theirs empty.
constexpr uint32_t kAttributeIDStride = 4;
std::vector<StoredAttribute *> attributeTable{nullptr};

StoredAttribute *findAttribute(OAGAttribute id) {
    const size_t value = static_cast<size_t>(id);
    const size_t index = value / kAttributeIDStride;
    if (value % kAttributeIDStride != 0 || index >= attributeTable.size()) return nullptr;
    return attributeTable[index];
}

// Called with attributeLock held. Gives the attribute its id and makes it findable.
void registerAttribute(StoredAttribute *entry) {
    entry->id = static_cast<OAGAttribute>(attributeTable.size() * kAttributeIDStride);
    attributeTable.push_back(entry);
    entry->next = attributes;
    attributes = entry;
}

// The cached attributes, until they are destroyed or their subgraph is released, when its address can be used again.
// Guarded by attributeLock.
using CacheTable = std::unordered_multimap<CacheKey, OAGAttribute, CacheKeyHash>;
CacheTable &cachedAttributes = *new CacheTable;

// Called with attributeLock held.
void uncache_locked(StoredAttribute *entry) {
    if (!entry->cacheKey) return;
    for (auto [it, end] = cachedAttributes.equal_range(*entry->cacheKey); it != end; ++it) {
        if (it->second != entry->id) continue;
        cachedAttributes.erase(it);
        break;
    }
    entry->cacheKey.reset();
}

// Called with attributeLock held, for every new value and every signal.
void count_change_locked(StoredAttribute *entry) {
    ++entry->generation;
    if (entry->data != nullptr) ++entry->data->changes;
}

// A value taken out of an attribute to be destroyed once attributeLock is released: destroying a value can run
// arbitrary deinitializers (releasing a Swift object whose deinit invalidates a subgraph, for one), and those use the
// graph, so they must not run under the lock.
struct TakenValue {
    const OAG::swift::metadata *type = nullptr;
    void *buffer = nullptr;
    void destroy() {
        if (buffer == nullptr) return;
        type->vw_destroy(reinterpret_cast<swift::OpaqueValue *>(buffer));
        free(buffer);
        buffer = nullptr;
    }
};

// What strong reads still get of a destroyed attribute until the graph is destroyed: its last value, or, for an offset
// or indirect one, what it read through.
// A rule destroyed without a value has nothing to keep, so a strong read of it aborts, also when invalidateValue
// dropped the value first. Upstream never destroys attributes and would run the rule.
struct LeftValue {
    TakenValue value;
    OAGGraphRef graph;
    OAGAttribute parent = OAGAttributeNil;
    uint64_t offset = 0;
    uint64_t size = kWhole;
    // It was an indirect attribute.
    bool indirect = false;
    // The deferral it was destroyed in, 0 if in none.
    uint64_t deferral = 0;
};
std::unordered_map<OAGAttribute, LeftValue> &leftValues = *new std::unordered_map<OAGAttribute, LeftValue>;

TakenValue allocate_value(const OAG::swift::metadata *type) {
    const auto *witnesses = type->getValueWitnesses();
    TakenValue value;
    value.type = type;
    if (posix_memalign(&value.buffer, std::max<size_t>(witnesses->getAlignment(), sizeof(void *)),
                       std::max<size_t>(witnesses->getStride(), 1)) != 0) {
        OAG::precondition_failure("attribute value allocation failure");
    }
    return value;
}

TakenValue take_value(const OAG::swift::metadata *type, void *storage) {
    TakenValue taken = allocate_value(type);
    type->vw_initializeWithTake(reinterpret_cast<swift::OpaqueValue *>(taken.buffer),
                                reinterpret_cast<swift::OpaqueValue *>(storage));
    return taken;
}

TakenValue copy_value(const OAG::swift::metadata *type, void *storage) {
    TakenValue copy = allocate_value(type);
    type->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(copy.buffer),
                                reinterpret_cast<swift::OpaqueValue *>(storage));
    return copy;
}

// Called with attributeLock held. Moves the value of the attribute out (the attribute has no value afterwards).
TakenValue take_value_locked(StoredAttribute *entry) {
    if (!entry->hasValue) return {};
    entry->hasValue = false;
    return take_value(entry->type, entry->storage);
}

// Called with attributeLock held. What is left of a destroyed offset or indirect attribute, or null.
const LeftValue *find_left_link(OAGAttribute attribute) {
    const auto left = leftValues.find(attribute);
    return left != leftValues.end() && left->second.parent != OAGAttributeNil ? &left->second : nullptr;
}

// Called with attributeLock held. What `id` reads through, destroyed attributes included, and the offset in it. The
// parent is nil at the end of the chain.
std::pair<OAGAttribute, uint64_t> parent_of_locked(OAGAttribute id) {
    if (const auto *entry = findAttribute(id)) return {entry->parent, entry->offset};
    if (const auto *left = find_left_link(id)) return {left->parent, left->offset};
    return {OAGAttributeNil, 0};
}

// Called with attributeLock held. The end of the chain that `id` reads through, and the offset in it.
std::pair<OAGAttribute, uint64_t> find_source_locked(OAGAttribute id) {
    uint64_t offset = 0;
    for (auto step = parent_of_locked(id); step.first != OAGAttributeNil; step = parent_of_locked(id)) {
        id = step.first;
        offset += step.second;
    }
    return {id, offset};
}

// Called with attributeLock held. The attribute that keeps the record of a read of `id`: the end of the chain, or once
// that is destroyed the last indirect attribute on the way that is left, which may get another source. Null if neither.
StoredAttribute *record_holder_locked(OAGAttribute id) {
    StoredAttribute *holder = nullptr;
    for (; id != OAGAttributeNil; id = parent_of_locked(id).first) {
        auto *entry = findAttribute(id);
        if (entry != nullptr && (entry->parent == OAGAttributeNil || entry->defaultSource != OAGAttributeNil)) {
            holder = entry;
        }
    }
    return holder;
}

// Called with attributeLock held. The attribute that an offset or indirect one stands for, or the attribute itself;
// null if that is destroyed.
StoredAttribute *resolve_locked(OAGAttribute id) {
    return findAttribute(find_source_locked(id).first);
}

// Where the value of an attribute is stored: offset and indirect attributes use the storage of their source.
struct ValuePlace {
    StoredAttribute *owner;
    void *address;
};

// Called with attributeLock held.
ValuePlace find_value_place(OAGAttribute attribute) {
    const auto [source, offset] = find_source_locked(attribute);
    auto *owner = findAttribute(source);
    return {owner, owner != nullptr ? static_cast<char *>(owner->storage) + offset : nullptr};
}

// Called with attributeLock held. True if reading `id` goes through `via`.
bool reads_through_locked(OAGAttribute id, OAGAttribute via) {
    for (; id != via; id = parent_of_locked(id).first) {
        if (id == OAGAttributeNil) return false;
    }
    return true;
}

// Called with attributeLock held. The graph of the attribute whose value `id` reads, destroyed ones included. Nothing if
// there is none, or its graph is destroyed.
std::optional<OAGGraphRef> source_graph_locked(OAGAttribute id) {
    id = find_source_locked(id).first;
    if (const auto *entry = findAttribute(id)) {
        return entry->graphDestroyed ? std::nullopt : std::optional(entry->graph);
    }
    const auto left = leftValues.find(id);
    return left != leftValues.end() ? std::optional(left->second.graph) : std::nullopt;
}

// Called with attributeLock held.
ReadKey read_key(OAGAttribute attribute) {
    ReadKey key{attribute, 0, kWhole};
    for (;;) {
        if (const auto *entry = findAttribute(key.attribute)) {
            // An indirect attribute (one with a default source) stands for itself, as its source can change.
            if (entry->parent == OAGAttributeNil || entry->defaultSource != OAGAttributeNil) return key;
            if (key.size == kWhole) key.size = entry->size;
            key.offset += entry->offset;
            key.attribute = entry->parent;
        } else if (const auto *link = find_left_link(key.attribute)) {
            // A destroyed one cannot get another source.
            if (key.size == kWhole) key.size = link->size;
            key.offset += link->offset;
            key.attribute = link->parent;
        } else {
            return key;
        }
    }
}

// Keeps in `into` the smallest identifier of the later of the two updates.
void note_read_as(ObservedGeneration &into, OAGAttribute readAs, uint64_t update) {
    if (into.leastReadAs == OAGAttributeNil || update > into.leastUpdate ||
        (update == into.leastUpdate && readAs < into.leastReadAs)) {
        into.leastReadAs = readAs;
        into.leastUpdate = update;
    }
}

// Called with attributeLock held, when the rule may no longer be stale, or is settled: nothing above it can stop a walk
// any more. What is above an attribute without the mark has none either, except while that one runs.
void clear_marks_above(StoredAttribute *rule) {
    std::vector<StoredAttribute *> pending{rule};
    while (!pending.empty()) {
        auto *entry = pending.back();
        pending.pop_back();
        for (const auto &record : entry->inputs) {
            if (std::exchange(record.first->observersMarked, false)) pending.push_back(record.first);
        }
    }
}

// Called with attributeLock held, when the attribute has a new observer that is not running.
void clear_marks(StoredAttribute *input) {
    if (std::exchange(input->observersMarked, false)) clear_marks_above(input);
}

// Called with attributeLock held. A record is in the list of its input and in the inputs of its owner. Either can be
// long: many rules read one attribute, and one rule reads many.
ObservedGeneration *findOrAddObserver(StoredAttribute *input, StoredAttribute *owner, OAGAttribute readAs) {
    const ReadKey key = read_key(readAs);
    auto *found = util::find_in_both(
        input->observers, owner->inputs,
        [&](const ObservedGeneration &node) { return node.owner == owner->id && node.key == key; },
        [&](const auto &record) { return record.first == input && record.second->key == key; });
    auto **cursor = &found;
    if (*cursor == nullptr) {
        for (cursor = &input->observers; *cursor != nullptr;) cursor = &(*cursor)->next;
        *cursor = new ObservedGeneration{owner->id, readAs, key, nullptr};
        owner->inputs.emplace_back(input, *cursor);
        if (!owner->updating) clear_marks(input);
    }
    (*cursor)->readAs = readAs;
    note_read_as(**cursor, readAs, owner->update);
    return *cursor;
}

// Called with attributeLock held. Adds what `record` says to `into`, a record of the same member by the same owner.
void merge_record(ObservedGeneration &into, const ObservedGeneration &record) {
    if (record.read.update > into.read.update) into.read = record.read;
    if (record.known.update > into.known.update) into.known = record.known;
    into.explicitInput = into.explicitInput || record.explicitInput;
    into.readItself = std::max(into.readItself, record.readItself);
    into.handed = std::max(into.handed, record.handed);
    into.heard = std::max(into.heard, record.heard);
    // Records that disagree on what the latest run used: no generation matches.
    if (into.used != record.used) into.used = UINT64_MAX;
}

// Called with attributeLock held.
// `unsettle`: false when a rule storing its own output is the cause, which a subgraph update does not come back for.
void mark_stale_locked(StoredAttribute *rule, bool unsettle = true) {
    if (unsettle || !rule->needsEvaluation) rule->settled = false;
    rule->needsEvaluation = true;
    rule->cancelled = false;
}

// Called with attributeLock held. A changed input makes every cached rule that
// observed it stale, including rules that depend on those rules transitively.
// `stored`: the source is a rule that stores its own output. It spares an observer that did not add it as an input,
// did not read it in its latest two evaluations, and in the latest one was neither lent it nor told that it changed.
// A value read through another rule's context is that rule's input, so whoever borrowed it is not marked.
void walk_observers(std::vector<OAGAttribute> pending, StoredAttribute *stored) {
    bool spared = false;
    std::unordered_set<StoredAttribute *> settled;
    while (!pending.empty()) {
        auto *input = findAttribute(pending.back());
        pending.pop_back();
        if (input == nullptr || std::exchange(input->observersMarked, true)) continue;
        for (auto *observer = input->observers; observer != nullptr; observer = observer->next) {
            auto *rule = findAttribute(observer->owner);
            if (rule == nullptr || rule->updating) continue;
            if (input == stored && !observer->explicitInput && observer->handed != rule->update &&
                observer->known.update != rule->update && observer->readItself < rule->previousUpdate) {
                spared = true;
                continue;
            }
            if (!rule->needsEvaluation) rule->onlyMarked = true;
            mark_stale_locked(rule, stored == nullptr);
            if (rule->settled) settled.insert(rule);
            pending.push_back(rule->id);
        }
    }
    if (spared) stored->observersMarked = false;
    // A change from elsewhere has to reach these.
    for (auto *rule : settled) clear_marks_above(rule);
}

void invalidateObservers(StoredAttribute *source, bool stored = false) {
    walk_observers({source->id}, stored ? source : nullptr);
}

// Called with attributeLock held. True if the next read of the attribute runs its rule.
bool is_stale_locked(const StoredAttribute *entry) {
    return (!entry->hasValue || entry->needsEvaluation) && entry->ruleIndex != 0 && entry->body != nullptr &&
        !entry->updating && !entry->refreshing && !entry->selfDestroyed;
}

// Called with attributeLock held. A rule gives up its value and produces a new one on the next read. An external
// attribute may have nothing to produce one, so it keeps its value and counts as changed.
TakenValue invalidate_value_locked(StoredAttribute *entry) {
    TakenValue taken;
    if (entry->ruleIndex != 0 && !entry->external) {
        taken = take_value_locked(entry);
        entry->evaluated = false;
    } else {
        count_change_locked(entry);
        entry->needsEvaluation = entry->external;
        entry->cancelled = entry->settled = false;
        entry->onlyMarked = false;
    }
    invalidateObservers(entry);
    return taken;
}

// Called with attributeLock held, after an invalidating mutation of the body. As on macOS the value stays.
void mark_modified_locked(StoredAttribute *entry) {
    entry->selfModified = true;
    if (entry->external) {
        invalidate_value_locked(entry);
    } else {
        // The run of a rule that mutates its own body is the run that the mutation asks for.
        if (!entry->updating) {
            mark_stale_locked(entry);
            entry->onlyMarked = false;
        }
        invalidateObservers(entry);
    }
}

// Called with attributeLock held. A value set from outside stands: a pending run of an external body, which an
// invalidation asks for, must not replace it.
void keep_set_value(StoredAttribute *entry) {
    if (!entry->external || entry->updating) return;
    entry->needsEvaluation = entry->selfModified = false;
    clear_marks_above(entry);
}

// Called with attributeLock held, before a record of `input` is taken from its owner.
void forget_input_locked(const StoredAttribute *input, const ObservedGeneration *observer) {
    auto *owner = findAttribute(observer->owner);
    if (owner == nullptr) return;
    // A change that the owner has not run for cannot be found without the record: the owner has to run.
    if (input->generation != observer->used || !input->hasValue || (input->ruleIndex != 0 && input->needsEvaluation)) {
        owner->onlyMarked = false;
    }
    auto &inputs = owner->inputs;
    inputs.erase(std::remove_if(inputs.begin(), inputs.end(),
                                [observer](const auto &record) { return record.second == observer; }),
                 inputs.end());
}

// Called with attributeLock held. True if `entry` is `rule` or observes it, also through others.
bool depends_on(StoredAttribute *entry, const StoredAttribute *rule) {
    std::vector<StoredAttribute *> pending{entry};
    std::unordered_set<StoredAttribute *> visited;
    while (!pending.empty()) {
        auto *next = pending.back();
        pending.pop_back();
        if (next == rule) return true;
        if (!visited.insert(next).second) continue;
        // What it was only lent through a context is no value of its own, and no reason to drop an input.
        for (const auto &[input, observer] : next->inputs) {
            if (observer->read.update != 0 || observer->explicitInput) pending.push_back(input);
        }
    }
    return false;
}

// Called with attributeLock held, after an evaluation of the rule. A registration lasts one. A rule that heard of a
// change of an input and did not read it may have given that input up. It is dropped only if it depends on the rule:
// the two would make each other stale for ever. Any other stays, as the rule may act on the change without reading.
void drop_given_up_inputs(StoredAttribute *rule) {
    auto &inputs = rule->inputs;
    inputs.erase(std::remove_if(inputs.begin(), inputs.end(), [rule](const auto &record) {
        auto [input, observer] = record;
        if (observer->explicitInput || observer->handed == rule->update) return false;
        if (!observer->registered && (observer->heard != rule->update || !depends_on(input, rule))) return false;
        auto **cursor = &input->observers;
        while (*cursor != observer) cursor = &(*cursor)->next;
        *cursor = observer->next;
        delete observer;
        return true;
    }), inputs.end());
}

// Called with attributeLock held. Calls `visit` for each attribute that a read of `attribute` records an input in: the
// dependencies on the way to its source, and the source (see record_holder_locked).
template <class Visit> void for_each_input_locked(OAGAttribute attribute, const Visit &visit) {
    StoredAttribute *holder = record_holder_locked(attribute);
    for (;; attribute = parent_of_locked(attribute).first) {
        auto *entry = findAttribute(attribute);
        if (entry != nullptr && entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
            for_each_input_locked(entry->dependency, visit);
        }
        if (parent_of_locked(attribute).first == OAGAttributeNil) break;
    }
    if (holder != nullptr) visit(holder);
}

// Called with attributeLock held. Records an input of `owner`, whatever it reads, where a read of `attribute` would.
void add_input_locked(OAGAttribute attribute, StoredAttribute *owner, OAGAttribute readAs) {
    for_each_input_locked(attribute, [&](StoredAttribute *entry) {
        findOrAddObserver(entry, owner, readAs)->explicitInput = true;
    });
}

// Called with attributeLock held, after `indirect` got another source. `former` are the inputs that reading its old one
// recorded. An added input that reads through `indirect` and no longer reaches one of them leaves it, unless the rule
// was also handed that value: then the record stays as that of a read.
void forget_former_inputs_locked(const StoredAttribute *indirect, const std::unordered_set<StoredAttribute *> &former) {
    for (auto *input : former) {
        for (auto **cursor = &input->observers; *cursor != nullptr;) {
            auto *observer = *cursor;
            bool reached = !observer->explicitInput || !reads_through_locked(observer->key.attribute, indirect->id);
            if (!reached) {
                for_each_input_locked(observer->key.attribute,
                                      [&](const StoredAttribute *entry) { reached = reached || entry == input; });
            }
            if (!reached && observer->handed == 0) {
                *cursor = observer->next;
                forget_input_locked(input, observer);
                delete observer;
                continue;
            }
            if (!reached) observer->explicitInput = false;
            cursor = &observer->next;
        }
    }
}

// Called with attributeLock held. Gives an indirect attribute another source: the rules that read through it are
// stale, and what they read counts as changed.
void set_source_locked(StoredAttribute *indirect, OAGAttribute source) {
    StoredAttribute *before = record_holder_locked(indirect->id);
    std::unordered_set<StoredAttribute *> former;
    for_each_input_locked(indirect->parent, [&](StoredAttribute *entry) { former.insert(entry); });
    indirect->parent = source;
    if (before == nullptr) return;
    StoredAttribute *after = record_holder_locked(indirect->id);
    if (after == nullptr) {
        // Without a new source the records stay on the old one.
        after = before;
        former.erase(before);
    }
    std::vector<ObservedGeneration *> moved;
    for (auto **cursor = &before->observers; *cursor != nullptr;) {
        auto *observer = *cursor;
        // Not readAs: that is only the latest way the input was read, not the one the record stands for.
        if (!reads_through_locked(observer->key.attribute, indirect->id)) {
            cursor = &observer->next;
            continue;
        }
        *cursor = observer->next;
        moved.push_back(observer);
    }
    // Walked together, so that what several of them lead to is visited once.
    std::vector<OAGAttribute> stale;
    for (auto *observer : moved) {
        forget_input_locked(before, observer);
        auto *owner = findAttribute(observer->owner);
        if (owner == nullptr) {
            delete observer;
            continue;
        }
        auto *target = findOrAddObserver(after, owner, observer->readAs);
        ObservedGeneration *next = target->next;
        const bool explicitInput = target->explicitInput || observer->explicitInput;
        const uint64_t handed = std::max(target->handed, observer->handed);
        const uint64_t readItself = std::max(target->readItself, observer->readItself);
        *target = *observer;
        target->next = next;
        target->explicitInput = explicitInput;
        target->handed = handed;
        target->readItself = readItself;
        // No attribute reaches this generation.
        target->read.generation = target->known.generation = UINT64_MAX;
        target->read.previousGeneration = target->known.previousGeneration = UINT64_MAX;
        target->used = UINT64_MAX;
        if (auto *rule = findAttribute(observer->owner); rule != nullptr && !rule->updating) {
            mark_stale_locked(rule);
            rule->onlyMarked = false;
            stale.push_back(rule->id);
        }
        // The new source may bring dependencies, which an added input needs: no read of the owner records them.
        if (observer->explicitInput) add_input_locked(indirect->parent, owner, observer->readAs);
        delete observer;
    }
    forget_former_inputs_locked(indirect, former);
    walk_observers(std::move(stale), nullptr);
}

// Called without attributeLock. Tells the host about an attribute invalidated outside an update. The graph is looked
// up only now: a deinitializer may have released it, which clears the pointer.
void notify_invalidation(OAGAttribute attribute) {
    // GUESS: a callback outside any rule changes nothing here. No trigger of the host was found on macOS.
    // WithoutUpdate hides the running rule, not that it runs.
    const bool inRule = updatingAttribute != OAGAttributeNil || OAG::Graph::updates_are_hidden();
    if (inRule && !updatingCallbackOnly) return;
    pthread_mutex_lock(&attributeLock);
    const auto *entry = resolve_locked(attribute);
    const OAGGraphRef graph = entry != nullptr ? entry->graph : nullptr;
    pthread_mutex_unlock(&attributeLock);
    if (graph != nullptr && !graph->context.isInvalid()) graph->context.notify_invalidation(attribute);
}

// Called with attributeLock held. The number of the deferral that keeps what `id` reads, 0 if none does.
uint64_t deferral_locked(OAGAttribute id) {
    const auto *source = resolve_locked(id);
    if (source == nullptr || source->data == nullptr || !source->data->deferringSubgraphInvalidation) return 0;
    return source->data->deferrals;
}

// Called with attributeLock held. Invalidated, and not kept by a deferral of its graph. Offset and indirect attributes
// have no graph here and never wait, and neither does one whose destroy() ran: it cannot be read back to life.
bool is_due_locked(const StoredAttribute *entry) {
    return entry->subgraphInvalid &&
        (entry->selfDestroyed || entry->data == nullptr || !entry->data->deferringSubgraphInvalidation);
}

// Called with attributeLock held, for a record taken from a destroyed attribute. It moves to a surviving indirect
// attribute that was read through, so that the owner hears of the next source, or else it is deleted.
void keep_on_holder_locked(ObservedGeneration *observer) {
    auto *owner = findAttribute(observer->owner);
    // A destroyed indirect attribute in the key is named as its link does (see destroy_round_locked).
    const ReadKey key = find_left_link(observer->key.attribute) != nullptr ? read_key(observer->readAs) : observer->key;
    auto *holder = owner != nullptr ? record_holder_locked(key.attribute) : nullptr;
    // A holder without a parent is a source that is still there: the destroyed attribute was only a dependency.
    if (holder == nullptr || holder->parent == OAGAttributeNil) {
        delete observer;
        return;
    }
    for (auto *other = holder->observers; other != nullptr; other = other->next) {
        if (other->owner != observer->owner || !(other->key == key)) continue;
        merge_record(*other, *observer);
        delete observer;
        return;
    }
    observer->key = key;
    observer->next = holder->observers;
    holder->observers = observer;
    owner->inputs.emplace_back(holder, observer);
    if (!owner->updating) clear_marks(holder);
}

void destroy_attribute(StoredAttribute *entry) {
    if (entry->body != nullptr) {
        entry->bodyType->vw_destroy(reinterpret_cast<swift::OpaqueValue *>(entry->body));
        free(entry->body);
    }
    if (entry->hasValue) entry->type->vw_destroy(reinterpret_cast<swift::OpaqueValue *>(entry->storage));
    free(entry->storage);
    free(entry->typeInfo);
    if (entry->ruleIndex != 0) OAGSwiftReleaseRuleType(entry->ruleIndex);
    if (entry->data != nullptr) --entry->data->nodes;
    delete entry;
}

// Called with attributeLock held. The queue of the attributes of the graph that wait, or null.
OAG::DestructionQueue *waiting_in_graph_locked(const void *graph) {
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (is_due_locked(entry) && entry->graph == graph) return entry->queue;
    }
    return nullptr;
}

// Called with attributeLock held, which is released while Swift code runs (_destroySelf and deinitializers). Destroys
// what waits in the queues of `round`, or only calls destroy() and leaves the rest for the next round. Entries are only
// removed by the thread that destroys their queue, so the pointers stay valid while the lock is released.
void destroy_round_locked(const std::vector<OAG::DestructionQueue *> &round) {
    const auto is_leaving = [&round](const StoredAttribute *entry) {
        return is_due_locked(entry) && contains(round, entry->queue);
    };
    std::vector<StoredAttribute *> batch;
    // All bodies first, while the values of the invalidated attributes can still be read. One never evaluated cannot
    // be read once its own destroy() has run.
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (!is_leaving(entry) || entry->selfDestroyed || entry->body == nullptr) continue;
        batch.push_back(entry);
    }
    if (!batch.empty()) {
        for (auto *entry : batch) {
            // Set just before the call: until then another destroy() may still evaluate this body.
            entry->selfDestroyed = true;
            pthread_mutex_unlock(&attributeLock);
            OAGSwiftDestroyBody(entry->ruleIndex, entry->body);
            pthread_mutex_lock(&attributeLock);
        }
        return;
    }
    for (auto *queue : round) {
        queue->pending = false;
        if (queue->trees.empty() || queue->graph->deferringSubgraphInvalidation) continue;
        for (uint64_t record : queue->trees) OAGTreeForget(record);
        queue->trees.clear();
    }
    // An indirect attribute that outlives its source reads its original one again, as a detached one does, unless
    // that one reads through it by now: then it stays on the destroyed source.
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->defaultSource == OAGAttributeNil || entry->subgraphInvalid) continue;
        auto *source = findAttribute(entry->parent);
        if (source != nullptr && is_leaving(source) &&
            !reads_through_locked(entry->defaultSource, entry->id)) {
            set_source_locked(entry, entry->defaultSource);
        }
    }
    // A destroyed offset or indirect attribute still reads through to its source. Done while all are findable.
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (!is_leaving(entry) || entry->parent == OAGAttributeNil) continue;
        if (const auto graph = source_graph_locked(entry->id)) {
            const uint64_t size = entry->defaultSource != OAGAttributeNil ? kWhole : entry->size;
            leftValues.emplace(entry->id, LeftValue{{}, *graph, entry->parent, entry->offset, size,
                                                    entry->defaultSource != OAGAttributeNil,
                                                    deferral_locked(entry->id)});
        }
    }
    std::unordered_set<OAGAttribute> removed;
    for (auto **cursor = &attributes; *cursor != nullptr;) {
        auto *entry = *cursor;
        if (!is_leaving(entry)) {
            cursor = &entry->next;
            continue;
        }
        *cursor = entry->next;
        attributeTable[static_cast<size_t>(entry->id) / kAttributeIDStride] = nullptr;
        uncache_locked(entry);
        removed.insert(entry->id);
        batch.push_back(entry);
    }
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        for (auto **cursor = &entry->observers; *cursor != nullptr;) {
            auto *observer = *cursor;
            if (removed.count(observer->owner) == 0) {
                // Not readAs: one record stands for every way a member was read, through surviving offsets too.
                if (removed.count(observer->key.attribute) == 0) {
                    cursor = &observer->next;
                    continue;
                }
                // A destroyed indirect attribute still reads this one: the record now names what that does.
                if (find_left_link(observer->key.attribute) != nullptr &&
                    record_holder_locked(observer->key.attribute) == entry) {
                    const ReadKey key = read_key(observer->readAs);
                    auto *other = entry->observers;
                    while (other != nullptr &&
                           (other == observer || other->owner != observer->owner || !(other->key == key))) {
                        other = other->next;
                    }
                    if (other == nullptr) {
                        observer->key = key;
                        cursor = &observer->next;
                        continue;
                    }
                    merge_record(*other, *observer);
                }
            }
            *cursor = observer->next;
            forget_input_locked(entry, observer);
            delete observer;
        }
    }
    for (auto *entry : batch) {
        while (entry->observers != nullptr) {
            auto *observer = entry->observers;
            entry->observers = observer->next;
            forget_input_locked(entry, observer);
            keep_on_holder_locked(observer);
        }
        // GUESS: SwiftUI may read an old rule after its subgraph is gone, so the last value stays readable.
        if (entry->hasValue && !entry->graphDestroyed) {
            leftValues.emplace(entry->id, LeftValue{{entry->type, entry->storage}, entry->graph});
            entry->storage = nullptr;
            entry->hasValue = false;
        }
    }
    pthread_mutex_unlock(&attributeLock);
    for (auto *entry : batch) destroy_attribute(entry);
    pthread_mutex_lock(&attributeLock);
}

// Called with attributeLock held, on a thread without a use. Gives up what it holds and destroys what waits for no
// other thread, in those graphs and in the ones that destroy() and deinitializers use, which are added to `used`.
// With `handlerGraph`, leaves the attributes of that graph: they are for its handler, which passes `handed`.
void destroy_invalidated_locked(std::vector<OAG::DestructionQueue *> &used, OAGAttribute keep,
                                const void *handlerGraph, const OAG::DestructionQueue *handed = nullptr) {
    ThreadUses &uses = ownUses;
    std::vector<OAG::DestructionQueue *> round;
    const auto leave = [&round](const OAG::DestructionQueue *queue) {
        round.erase(std::remove(round.begin(), round.end(), queue), round.end());
    };
    for (;;) {
        release_held(uses, &used);
        round.clear();
        for (auto *queue : used) {
            if (queue->pending && queue->holds == 0 && !queue->destroying && (!queue->handingOver || queue == handed)) {
                round.push_back(queue);
            }
        }
        // Checked every round: destroy() and deinitializers may invalidate what `keep` reads through.
        for (auto id = keep; id != OAGAttributeNil; id = parent_of_locked(id).first) {
            const auto *entry = findAttribute(id);
            if (entry != nullptr && is_due_locked(entry)) leave(entry->queue);
        }
        if (handlerGraph != nullptr) leave(waiting_in_graph_locked(handlerGraph));
        if (round.empty()) return;
        for (auto *queue : round) queue->destroying = true;
        // What destroy() and deinitializers use stays until the round is over, and they end no outermost use.
        activeUses = &uses;
        ++uses.depth;
        destroy_round_locked(round);
        --uses.depth;
        activeUses = nullptr;
        for (auto *queue : round) queue->destroying = false;
    }
}

struct Handover {
    OAGAttribute keep;
    OAG::DestructionQueue *queue;
};

// Run by the main thread handler.
void destroy_invalidated(const void *context) {
    const auto *handover = static_cast<const Handover *>(context);
    pthread_mutex_lock(&attributeLock);
    // A handler on a thread inside a use of its own leaves it to the end of that use.
    if (activeUses == nullptr) {
        std::vector<OAG::DestructionQueue *> used{handover->queue};
        destroy_invalidated_locked(used, handover->keep, nullptr, handover->queue);
    } else {
        // That use may end before the handler returns, and must not skip the queue then.
        handover->queue->handingOver = false;
        hold_locked(handover->queue);
    }
    pthread_mutex_unlock(&attributeLock);
}

// Called with attributeLock held, for a new attribute and the subgraph current at its creation. Inside a rule, a
// subgraph applied since the evaluation started owns it. Otherwise the rule caches it, so it lives as long as the
// rule, whoever caused the evaluation.
void adopt_locked(StoredAttribute *entry, OAGSubgraphRef current) {
    auto *rule = static_cast<const void *>(current) == updatingSubgraph ? findAttribute(updatingAttribute) : nullptr;
    // A callback of OAGGraphWithUpdate for a rule that is not running: it caches nothing.
    if (rule != nullptr && !rule->updating) rule = nullptr;
    entry->ownerSubgraph = rule != nullptr ? rule->ownerSubgraph : current;
    // One without a graph of its own (offset and indirect ones too) waits with that of its owner, else of its source.
    if (entry->queue == nullptr) {
        OAG::Graph *graph = nullptr;
        if (entry->ownerSubgraph != nullptr) OAGSubgraphFindGraph(entry->ownerSubgraph, &graph);
        const auto *source = graph == nullptr ? resolve_locked(entry->parent) : nullptr;
        entry->queue = graph != nullptr ? &graph->destruction : source != nullptr ? source->queue : &graphlessDestruction;
    }
    hold_locked(entry->queue);
    // An owner that was already invalidated never marks it. The rule's flag also covers a deallocated subgraph.
    if ((rule != nullptr && rule->subgraphInvalid) ||
        (entry->ownerSubgraph != nullptr && OAGSubgraphIsInvalidated(entry->ownerSubgraph))) {
        entry->subgraphInvalid = true;
        entry->queue->pending = true;
    }
}

OAGSubgraphRef required_subgraph() {
    const OAGSubgraphRef current = OAGSubgraphGetCurrent();
    if (current == nullptr) OAG::precondition_failure("attempting to create attribute with no subgraph");
    return current;
}

OAGAttribute create_offset_attribute(OAGAttribute attribute, uint64_t offset, std::optional<uint64_t> size,
                                     OAGAttribute defaultSource = OAGAttributeNil) {
    const OAGSubgraphRef current = OAGSubgraphGetCurrent();
    pthread_mutex_lock(&attributeLock);
    if (findAttribute(attribute) == nullptr && leftValues.count(attribute) == 0) {
        pthread_mutex_unlock(&attributeLock);
        return OAGAttributeNil;
    }
    auto *entry = new StoredAttribute{0, nullptr, nullptr, false, 0,
                                      nullptr, nullptr, false, false, attribute, OAGAttributeNil, offset,
                                      0, nullptr, nullptr, nullptr, nullptr, defaultSource};
    entry->size = size.value_or(0);
    adopt_locked(entry, current);
    registerAttribute(entry);
    // Read before the unlock: once this thread holds nothing, another one may destroy it.
    const OAGAttribute id = entry->id;
    pthread_mutex_unlock(&attributeLock);
    return id;
}
}

void OAGAttributesBeginUse() {
    if (activeUses == nullptr) activeUses = &ownUses;
    ++activeUses->depth;
}

void OAGAttributesEndUse(OAGAttribute keep) {
    ThreadUses &uses = *activeUses;
    if (--uses.depth != 0) return;
    // Only this thread's own get here: borrowed ones are inside the use of their thread.
    activeUses = nullptr;
    if (uses.count == 0) return;
    const void *handlerGraph = OAGSwiftMainThreadHandlerGraph();
    pthread_mutex_lock(&attributeLock);
    // Nothing waits in most graphs: give them up without collecting them.
    bool pending = false;
    for (uint32_t i = 0; i < uses.count; ++i) pending = pending || uses.held(i)->pending;
    if (!pending) {
        release_held(uses);
        pthread_mutex_unlock(&attributeLock);
        return;
    }
    std::vector<OAG::DestructionQueue *> used;
    // Also a destroy() run here may invalidate attributes of the handler's graph.
    destroy_invalidated_locked(used, keep, handlerGraph);
    if (handlerGraph != nullptr) {
        auto *queue = waiting_in_graph_locked(handlerGraph);
        if (queue != nullptr && contains(used, queue) && queue->holds == 0 && !queue->destroying &&
            !queue->handingOver) {
            // Set until the handler returns: it may use the graph before it calls the body, or never call it. What it
            // invalidates after the body waits for the next use.
            queue->handingOver = true;
            pthread_mutex_unlock(&attributeLock);
            const Handover handover{keep, queue};
            OAGSwiftRunOnMainThread(destroy_invalidated, &handover);
            pthread_mutex_lock(&attributeLock);
            queue->handingOver = false;
        }
    }
    pthread_mutex_unlock(&attributeLock);
}

void OAGAttributesUseGraph(OAG::Graph *graph) {
    if (graph == nullptr || activeUses == nullptr) return;
    pthread_mutex_lock(&attributeLock);
    hold_locked(&graph->destruction);
    pthread_mutex_unlock(&attributeLock);
}

bool OAGAttributesBeginDeferral(OAG::Graph &graph) {
    pthread_mutex_lock(&attributeLock);
    const bool wasDeferring = std::exchange(graph.deferringSubgraphInvalidation, true);
    if (!wasDeferring) ++graph.deferrals;
    pthread_mutex_unlock(&attributeLock);
    return wasDeferring;
}

void OAGAttributesEndDeferral(OAG::Graph &graph) {
    // Without a deferral nothing waits for this.
    pthread_mutex_lock(&attributeLock);
    const bool deferring = graph.deferringSubgraphInvalidation;
    pthread_mutex_unlock(&attributeLock);
    if (!deferring) return;
    // Ending the use destroys what waited.
    const OAG::AttributeUse use;
    pthread_mutex_lock(&attributeLock);
    graph.deferringSubgraphInvalidation = false;
    graph.destruction.pending = true;
    hold_locked(&graph.destruction);
    pthread_mutex_unlock(&attributeLock);
}

void OAGAttributesForgetSubgraph(OAGSubgraphRef subgraph) {
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->ownerSubgraph == subgraph) {
            uncache_locked(entry);
            entry->ownerSubgraph = nullptr;
        }
        if (entry->subgraph == subgraph) entry->subgraph = entry->ownerSubgraph;
    }
    pthread_mutex_unlock(&attributeLock);
}

namespace {
void destroy_values(const void *values) {
    for (auto &value : *static_cast<std::vector<TakenValue> *>(const_cast<void *>(values))) value.destroy();
}
}

// The end of the chain of offset and indirect attributes that `attribute` reads through now.
OAGAttribute OAGAttributesSource(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    // GUESS: the source at this call, not the one when the children are listed.
    const OAGAttribute source = find_source_locked(attribute).first;
    pthread_mutex_unlock(&attributeLock);
    return source;
}

// For a subgraph of the graph that was invalidated, inside a use that holds the graph.
void OAGAttributesForgetTree(OAG::Graph *graph, uint64_t record) {
    pthread_mutex_lock(&attributeLock);
    graph->destruction.graph = graph;
    graph->destruction.trees.push_back(record);
    graph->destruction.pending = true;
    pthread_mutex_unlock(&attributeLock);
}

// Called while the graph is being invalidated or released. Frees what is kept for it, the values through its main thread
// handler if it has one. A released graph is forgotten by its attributes, which may outlive it.
// A deinitializer of such a value must not strongly read another destroyed attribute of the graph: that aborts.
void OAGAttributesForgetGraph(OAGGraphRef graph, bool released) {
    std::vector<TakenValue> values;
    // Set if invalidated attributes of the graph still wait, as ones made in an invalidated subgraph outside any use.
    OAG::DestructionQueue *waiting = nullptr;
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->graph != graph) continue;
        if (is_due_locked(entry)) waiting = entry->queue;
        entry->graphDestroyed = true;
        // An invalidated graph is still there, and its handler destroys what is pending.
        if (released) entry->graph = nullptr;
    }
    for (auto left = leftValues.begin(); left != leftValues.end();) {
        if (left->second.graph != graph) {
            ++left;
            continue;
        }
        values.push_back(left->second.value);
        left = leftValues.erase(left);
    }
    pthread_mutex_unlock(&attributeLock);
    if (!values.empty() && OAGSwiftMainThreadHandlerGraph() == graph) OAGSwiftRunOnMainThread(destroy_values, &values);
    // Without a handler, and what a handler did not run.
    destroy_values(&values);
    // No later use may come for this graph. Ending this one destroys what waits.
    const OAG::AttributeUse use;
    // Offset and indirect attributes wait there too, and have no graph here.
    if (!graph->context.isInvalid()) OAGAttributesUseGraph(&graph->context.get_graph());
    if (waiting == nullptr) return;
    pthread_mutex_lock(&attributeLock);
    hold_locked(waiting);
    pthread_mutex_unlock(&attributeLock);
}

// False once the attribute, or a source it reads through, is destroyed.
bool OAGAttributeExists(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    // Held, so that in a rule a strong read can follow.
    while (entry != nullptr) {
        hold_locked(entry->queue);
        if (entry->parent == OAGAttributeNil) break;
        entry = findAttribute(entry->parent);
    }
    pthread_mutex_unlock(&attributeLock);
    return entry != nullptr;
}

OAGAttribute OAGGraphCreateOffsetAttribute(OAGAttribute attribute, long offset) {
    return create_offset_attribute(attribute, offset, std::nullopt);
}

OAGAttribute OAGGraphCreateOffsetAttribute2(OAGAttribute attribute, long offset, uint64_t size) {
    return create_offset_attribute(attribute, offset, std::optional(size));
}

namespace {
OAGAttribute create_indirect_attribute(OAGAttribute attribute, std::optional<uint64_t> size) {
    required_subgraph();
    return create_offset_attribute(attribute, 0, size, attribute);
}
}

OAGAttribute OAGGraphCreateIndirectAttribute(OAGAttribute attribute) {
    return create_indirect_attribute(attribute, std::nullopt);
}

OAGAttribute OAGGraphCreateIndirectAttribute2(OAGAttribute attribute, uint64_t size) {
    return create_indirect_attribute(attribute, std::optional(size));
}

OAGAttribute OAGGraphCreateIndirectAttribute3(OAGAttribute attribute, uint64_t size) {
    return create_indirect_attribute(attribute, std::optional(size));
}

OAGAttributeFlags OAGGraphGetFlags(OAGAttribute attribute) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const uint8_t flags = entry != nullptr ? entry->flags : 0;
    pthread_mutex_unlock(&attributeLock);
    return static_cast<OAGAttributeFlags>(flags);
}

void OAGGraphSetFlags(OAGAttribute attribute, OAGAttributeFlags flags) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry != nullptr) entry->flags = static_cast<uint8_t>(flags);
    pthread_mutex_unlock(&attributeLock);
}

// The attributes that subgraph updates, applies and dirty checks work on (see OAGSubgraph.cpp).
std::vector<OAGAttribute> OAGAttributesOfSubgraphs(const std::vector<OAGSubgraphRef> &subgraphs, OAGAttributeFlags flags,
                                                   bool onlyDirty) {
    std::vector<OAGAttribute> result;
    const std::unordered_set<OAGSubgraphRef> wanted(subgraphs.begin(), subgraphs.end());
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraph == nullptr || entry->subgraphInvalid || (entry->flags & flags) == 0) continue;
        if (wanted.count(entry->subgraph) == 0) continue;
        if (onlyDirty) {
            const bool isRule = entry->ruleIndex != 0 && entry->body != nullptr;
            if (!isRule || entry->updating || entry->refreshing || (entry->evaluated && (!entry->needsEvaluation || entry->settled))) continue;
        }
        // An apply or update keeps what it lists, also if its own callbacks invalidate it.
        hold_locked(entry->queue);
        result.push_back(entry->id);
    }
    pthread_mutex_unlock(&attributeLock);
    // The list is newest first; evaluate in creation order, as inputs are created before the rules that read them.
    std::reverse(result.begin(), result.end());
    return result;
}

// For an attribute that the caller's use keeps.
void OAGAttributesSettle(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    if (auto *entry = findAttribute(attribute)) {
        entry->settled = entry->needsEvaluation;
        if (entry->settled) clear_marks_above(entry);
    }
    pthread_mutex_unlock(&attributeLock);
}

// One pass over the attributes, however many subgraphs go.
void OAGAttributesInvalidateSubgraphs(const std::vector<OAGSubgraphRef> &subgraphs) {
    if (subgraphs.empty()) return;
    const std::unordered_set<OAGSubgraphRef> doomed(subgraphs.begin(), subgraphs.end());
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (doomed.count(entry->ownerSubgraph) == 0) continue;
        entry->subgraphInvalid = true;
        entry->queue->pending = true;
        hold_locked(entry->queue);
    }
    pthread_mutex_unlock(&attributeLock);
}

void OAGGraphAddInput(OAGAttribute attribute1, OAGAttribute attribute2, OAGInputOptions options, long token) {
    const OAG::AttributeID id = OAG::AttributeID(attribute1);
    id.checkIsDirect();
    // The rule depends on the input even if it never reads it (an explicit input is a signal): a change of the
    // input makes the rule stale like a read dependency does.
    pthread_mutex_lock(&attributeLock);
    if (auto *owner = findAttribute(attribute1); owner != nullptr) add_input_locked(attribute2, owner, attribute2);
    pthread_mutex_unlock(&attributeLock);
}

namespace {
// Called with attributeLock held. True if a search passes the invalidated attribute by: unless a rule runs on this
// thread or a deferral keeps it. A use, also the search's own, keeps it but does not count.
bool is_gone_locked(const StoredAttribute *entry) {
    const bool inRule = updatingAttribute != OAGAttributeNil && !updatingCallbackOnly;
    return entry->subgraphInvalid && (entry->selfDestroyed || !(inRule || deferral_locked(entry->id) != 0));
}

// Called with attributeLock held. A destroyed offset or indirect attribute, which a search can use until the deferral
// that it was destroyed in ends.
const LeftValue *deferred_link_locked(OAGAttribute id) {
    const auto *link = find_left_link(id);
    return link != nullptr && link->deferral != 0 && link->deferral == deferral_locked(id) ? link : nullptr;
}

// Called with attributeLock held. True if every offset and indirect attribute from `id` down to `holder` is there.
bool reads_present_locked(OAGAttribute id, OAGAttribute holder) {
    while (id != holder && id != OAGAttributeNil) {
        if (const auto *entry = findAttribute(id)) {
            if (is_gone_locked(entry)) return false;
            id = entry->parent;
        } else if (const auto *link = deferred_link_locked(id)) {
            id = link->parent;
        } else {
            return false;
        }
    }
    return true;
}

// Called with attributeLock held. What a search visits for `id`: offset attributes stand for their source, indirect ones
// for themselves. Stops at the first one on the way that is not there.
OAGAttribute search_start_locked(OAGAttribute id) {
    for (;;) {
        if (const auto *entry = findAttribute(id)) {
            if (entry->parent == OAGAttributeNil || entry->defaultSource != OAGAttributeNil || is_gone_locked(entry)) {
                return id;
            }
            id = entry->parent;
        } else if (const auto *link = deferred_link_locked(id); link != nullptr && !link->indirect) {
            id = link->parent;
        } else {
            return id;
        }
    }
}

// Called with attributeLock held. True if a search can go on from `id`, which search_start_locked or a record named.
bool is_searchable_locked(OAGAttribute id) {
    if (const auto *entry = findAttribute(id)) return !is_gone_locked(entry);
    const auto *link = deferred_link_locked(id);
    return link != nullptr && link->indirect;
}

// Called with attributeLock held. True if the record is an input of its owner now: added as one, or read (or lent) in
// the latest evaluation, or any recorded read while the next one runs.
bool is_current_input(const ObservedGeneration *observer, const StoredAttribute *owner) {
    return observer->explicitInput || owner->updating || observer->known.update == owner->update;
}

// Called with attributeLock held. Appends the neighbors of `id` that were not met before: inputs first, in the order of
// the smallest identifiers they are read by, then outputs, in the order they first read. `graph` keeps the search in one
// graph context; null follows everything, as do attributes without a graph.
void search_expand_locked(OAGAttribute id, OAGSearchOptions options, OAGGraphRef graph,
                          std::vector<OAGAttribute> &queue, std::unordered_set<OAGAttribute> &seen) {
    const auto visit = [&](const StoredAttribute *next) {
        if (graph != nullptr && next->graph != nullptr && next->graph != graph) return;
        if (seen.insert(next->id).second) queue.push_back(next->id);
    };
    // Null for a destroyed indirect attribute that a deferral still lets the search start at.
    const auto *node = findAttribute(id);
    const bool indirect = node == nullptr || node->parent != OAGAttributeNil;
    if (options & OAGSearchOptionsSearchInputs) {
        // A read through an indirect attribute is recorded on its source and takes the indirect one's place.
        std::vector<std::pair<OAGAttribute, const StoredAttribute *>> inputs;
        if (indirect) {
            if (const auto *source = resolve_locked(id)) inputs.emplace_back(source->id, source);
        }
        if (node != nullptr) {
            for (const auto &[input, observer] : node->inputs) {
                if (!is_current_input(observer, node)) continue;
                if (!reads_present_locked(observer->readAs, input->id) &&
                    !reads_present_locked(observer->leastReadAs, input->id)) continue;
                inputs.emplace_back(observer->leastReadAs, input);
            }
        }
        std::sort(inputs.begin(), inputs.end(), [](const auto &lhs, const auto &rhs) {
            return lhs.first != rhs.first ? lhs.first < rhs.first : lhs.second->id < rhs.second->id;
        });
        for (const auto &[readAs, input] : inputs) visit(input);
    }
    if (options & OAGSearchOptionsSearchOutputs) {
        // Reads through an indirect attribute are recorded on its source.
        const auto *holder = indirect ? record_holder_locked(id) : node;
        for (auto *observer = holder->observers; observer != nullptr; observer = observer->next) {
            if (indirect && !reads_through_locked(observer->readAs, id)) continue;
            if (!reads_present_locked(observer->readAs, holder->id) &&
                !reads_present_locked(observer->leastReadAs, holder->id)) continue;
            const auto *owner = findAttribute(observer->owner);
            if (owner != nullptr && is_current_input(observer, owner)) visit(owner);
        }
    }
}
}

// The predicate may use the graph, so the search looks its way on only after each call, keeps identifiers (which are
// never reused) instead of entries and skips what is gone by then (see is_gone_locked).
bool OAGGraphSearch(OAGAttribute attribute,
                    OAGSearchOptions options,
                    const bool (*predicate)(const void * _Nullable context OAG_SWIFT_CONTEXT, OAGAttribute attribute) OAG_SWIFT_CC(swift),
                    const void * _Nullable context) {
    OAG::ClosureFunction<bool, OAGAttribute> body(predicate, context);
    // Called with attributeLock held, which it releases. The use lasts only while the predicate runs, so that it can
    // use what it is given.
    const auto call = [&body](OAGAttribute id) {
        OAGAttributesBeginUse();
        if (const auto *entry = findAttribute(id)) hold_locked(entry->queue);
        pthread_mutex_unlock(&attributeLock);
        const bool stop = body(id);
        OAGAttributesEndUse(OAGAttributeNil);
        return stop;
    };
    pthread_mutex_lock(&attributeLock);
    const OAGAttribute start = search_start_locked(attribute);
    if (!is_searchable_locked(start)) {
        // A destroyed attribute, the source of an offset one included, is reported once and leads nowhere; an identifier
        // that never was one is not reported.
        const bool allocated = start != 0 && start % kAttributeIDStride == 0 &&
            start / kAttributeIDStride < attributeTable.size();
        if (allocated) return call(start);
        pthread_mutex_unlock(&attributeLock);
        return false;
    }
    OAGGraphRef graph = nullptr;
    if (!(options & OAGSearchOptionsTraverseGraphContexts)) {
        const auto *source = resolve_locked(start);
        graph = source != nullptr ? source->graph : nullptr;
    }
    std::vector<OAGAttribute> queue{start};
    std::unordered_set<OAGAttribute> seen{start};
    pthread_mutex_unlock(&attributeLock);

    for (size_t position = 0; position < queue.size(); ++position) {
        const OAGAttribute id = queue[position];
        pthread_mutex_lock(&attributeLock);
        if (!is_searchable_locked(id)) {
            pthread_mutex_unlock(&attributeLock);
            continue;
        }
        // An indirect attribute is only passed through: it is one to start at, or its source is gone.
        const auto *node = findAttribute(id);
        if (node != nullptr && node->parent == OAGAttributeNil) {
            if (call(id)) return true;
            pthread_mutex_lock(&attributeLock);
        }
        if (is_searchable_locked(id)) search_expand_locked(id, options, graph, queue, seen);
        pthread_mutex_unlock(&attributeLock);
    }
    return false;
}

const OAGAttributeInfo OAGGraphGetAttributeInfo(OAGAttribute attribute) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        return { nullptr, nullptr };
    }
    if (entry->typeInfo == nullptr) {
        // The body type is the rule's; an attribute that has no rule is its own body (the value it stores).
        auto *info = static_cast<OAGAttributeType *>(calloc(1, sizeof(OAGAttributeType)));
        info->self_id = reinterpret_cast<OAGTypeID>(entry->bodyType != nullptr ? entry->bodyType : entry->type);
        info->value_id = reinterpret_cast<OAGTypeID>(entry->type);
        entry->typeInfo = info;
    }
    hold_locked(entry->queue);
    const OAGAttributeInfo info = { entry->typeInfo, entry->body != nullptr ? entry->body : entry->storage };
    pthread_mutex_unlock(&attributeLock);
    return info;
}

void OAGGraphMutateAttribute(OAGAttribute attribute,
                            const OAGTypeID type,
                            bool invalidating,
                            const void (*function)(const void * _Nullable context OAG_SWIFT_CONTEXT, void *body) OAG_SWIFT_CC(swift),
                            const void * _Nullable context) {
    const OAG::AttributeUse use;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry == nullptr || entry->body == nullptr ||
        reinterpret_cast<OAGTypeID>(entry->bodyType) != type) {
        pthread_mutex_unlock(&attributeLock);
        return;
    }
    hold_locked(entry->queue);
    // The callback may access other attributes, so release the registry lock.
    pthread_mutex_unlock(&attributeLock);
    function(context, entry->body);
    if (invalidating) {
        pthread_mutex_lock(&attributeLock);
        mark_modified_locked(entry);
        pthread_mutex_unlock(&attributeLock);
        notify_invalidation(attribute);
    }
}

OAGAttribute OAGGraphGetIndirectDependency(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute dependency = entry != nullptr ? entry->dependency : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return dependency;
}

void OAGGraphSetIndirectDependency(OAGAttribute attribute1, OAGAttribute attribute2) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute1);
    if (entry != nullptr) entry->dependency = attribute2;
    pthread_mutex_unlock(&attributeLock);
}

OAGAttribute OAGGraphGetIndirectAttribute(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute source = entry != nullptr ? entry->parent : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return source;
}

void OAGGraphSetIndirectAttribute(OAGAttribute attribute1, OAGAttribute attribute2) {
    // The invalidation callback looks the attribute up.
    const OAG::AttributeUse use;
    bool changed = false;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute1);
    if (entry != nullptr) hold_locked(entry->queue);
    if (entry != nullptr && entry->storage == nullptr) {
        // A detached indirect attribute reads its original source. SwiftUI uses
        // that source for default layout and preference values between children.
        const OAGAttribute source = attribute2 == OAGAttributeNil ? entry->defaultSource : attribute2;
        // A source that reads through the attribute itself would never end.
        if (source != entry->parent && !reads_through_locked(source, attribute1)) {
            set_source_locked(entry, source);
            changed = true;
        }
    }
    pthread_mutex_unlock(&attributeLock);
    if (changed) notify_invalidation(attribute1);
}

namespace {
// The mode that External, the body of an attribute set from outside, declares.
bool is_equal_value(const void *lhs, const void *rhs, OAGTypeID type) {
    return OAGCompareValues(lhs, rhs, type, OAGComparisonOptionsComparisonModeEquatableAlways);
}
}

namespace {
// Swift's address of a value without data, such as Void or a rule without stored properties, is arbitrary and can be
// null. Where the Swift side always passes a value, null therefore stands for such a one.
const void *address_of_value(const void *value, const OAG::swift::metadata *type) {
    if (value != nullptr || type == nullptr || type->getValueWitnesses()->getSize() != 0) return value;
    return reinterpret_cast<const void *>(static_cast<uintptr_t>(type->getValueWitnesses()->getAlignment()));
}
}

void OAGGraphSetIndirectAttribute2(OAGAttribute attribute, OAGAttribute source) {
    OAGGraphSetIndirectAttribute(attribute, source);
}

void OAGGraphResetIndirectAttribute(OAGAttribute attribute) {
    OAGGraphSetIndirectAttribute(attribute, OAGAttributeNil);
}

namespace {
constexpr const char *kNoCacheSubgraph = "no subgraph for a cached value: the owner is destroyed, or none is current";

// `subgraph` is the current one, or the one that keeps a cached attribute, which is then listed under `cacheKey`.
OAGAttribute create_attribute(long index, const void *body, const void *value, OAGSubgraphRef subgraph,
                              const CacheKey *cacheKey = nullptr, OAGAttribute cacheSource = OAGAttributeNil) {
    const bool isRule = (index & 1) != 0;
    auto *type = reinterpret_cast<const OAG::swift::metadata *>(
        isRule ? OAGSwiftRuleValueMetadata(index) : reinterpret_cast<const void *>(index));
    if (type == nullptr) return OAGAttributeNil;
    const auto *witnesses = type->getValueWitnesses();
    const size_t alignment = std::max<size_t>(witnesses->getAlignment(), sizeof(void *));
    const size_t size = std::max<size_t>(witnesses->getStride(), 1);
    void *storage = nullptr;
    if (posix_memalign(&storage, alignment, size) != 0) {
        OAG::precondition_failure("attribute allocation failure");
    }
    if (value != nullptr) {
        type->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(storage),
                                    reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(value)));
    }
    void *bodyStorage = nullptr;
    const OAG::swift::metadata *bodyType = nullptr;
    if (isRule) {
        bodyType = reinterpret_cast<const OAG::swift::metadata *>(OAGSwiftRuleBodyMetadata(index));
        body = address_of_value(body, bodyType);
    }
    if (body != nullptr && bodyType != nullptr) {
        const auto *bodyWitnesses = bodyType->getValueWitnesses();
        const size_t bodyAlignment = std::max<size_t>(bodyWitnesses->getAlignment(), sizeof(void *));
        const size_t bodySize = std::max<size_t>(bodyWitnesses->getStride(), 1);
        if (posix_memalign(&bodyStorage, bodyAlignment, bodySize) != 0) {
            OAG::precondition_failure("attribute body allocation failure");
        }
        bodyType->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(bodyStorage),
                                         reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(body)));
    }
    if (isRule) OAGSwiftRetainRuleType(index);
    auto *entry = new StoredAttribute{0, type, storage, value != nullptr, isRule ? index : 0,
                                      bodyStorage, bodyType, false, isRule && bodyStorage != nullptr,
                                      OAGAttributeNil, OAGAttributeNil, 0,
                                      value != nullptr ? 1u : 0u, nullptr, subgraph, nullptr, nullptr};
    entry->external = isRule && (OAGSwiftRuleFlags(index) & OAGAttributeTypeFlagsExternal) != 0;
    // A value given at creation counts as computed, and one from outside has no rule to run for it: only a read without
    // a value, or an invalidation or a changed input, runs the body.
    if (entry->external || value != nullptr) {
        entry->needsEvaluation = false;
        entry->evaluated = true;
    }
    pthread_mutex_lock(&attributeLock);
    // Its subgraph can be released, also since the lookup, while it still exists: by a running rule, == or other user
    // code. The value then has no subgraph, like the source, is not listed and dies with it.
    const StoredAttribute *released = nullptr;
    if (cacheSource != OAGAttributeNil) {
        const auto *source = findAttribute(cacheSource);
        if (source != nullptr && source->ownerSubgraph == nullptr && source->subgraphInvalid) released = source;
        if (released == nullptr && (source == nullptr || source->ownerSubgraph == nullptr)) {
            OAG::precondition_failure(kNoCacheSubgraph);
        }
    }
    if (released != nullptr) {
        subgraph = entry->subgraph = nullptr;
        // An offset or indirect owner has neither graph nor data: they are its source's.
        const auto graph = source_graph_locked(released->id);
        const auto *source = resolve_locked(released->id);
        entry->graph = graph.value_or(nullptr);
        entry->graphDestroyed = !graph.has_value();
        entry->data = source != nullptr ? source->data : nullptr;
        entry->subgraphInvalid = true;
    } else if (subgraph != nullptr) {
        // Under the lock: a release of the graph marks the subgraph first, or finds the attribute afterwards.
        entry->graph = OAGSubgraphFindGraph(subgraph, &entry->data);
        // Without a graph it is like one whose graph was released after it was made.
        entry->graphDestroyed = entry->graph == nullptr;
    }
    if (entry->data != nullptr) {
        ++entry->data->nodes;
        ++entry->data->createdNodes;
        if (entry->hasValue) ++entry->data->changes;
    }
    // Without a graph of its own, as one a rule creates with no current subgraph, adopt_locked finds it.
    if (entry->data != nullptr) entry->queue = &entry->data->destruction;
    if (released != nullptr) {
        // With the owner, which may wait with a graph that the value does not have.
        entry->queue = released->queue;
        entry->queue->pending = true;
        hold_locked(entry->queue);
    }
    registerAttribute(entry);
    // Not for a released one: a running rule would pass on its own subgraph.
    if (released == nullptr) adopt_locked(entry, subgraph);
    const OAGAttribute id = entry->id;
    // Offset and indirect attributes are not made here, and are not listed in trees.
    if (OAGTreeHasElements() && entry->subgraph != nullptr) {
        OAGTreeAddNode(entry->subgraph, id);
    }
    // Under the lock that registers it, so that no destruction comes between.
    if (cacheKey != nullptr && released == nullptr) {
        entry->cacheKey = *cacheKey;
        cachedAttributes.emplace(*cacheKey, id);
    }
    pthread_mutex_unlock(&attributeLock);
    return id;
}
}

// Cached values do not come here: theirs may be the released subgraph of the owner, which is none.
OAGAttribute OAGGraphCreateAttribute(long index, const void *body, const void * value) {
    return create_attribute(index, body, value, required_subgraph());
}

namespace {
// Who a read without another recorder is for: the rule being updated, unless OAGGraphClearUpdate hid it.
OAGAttribute current_reader() {
    return OAG::Graph::updates_are_hidden() ? OAGAttributeNil : updatingAttribute;
}

// Called with attributeLock held, after a cancelled run. The rule stays stale, and its inputs are as new to its next run
// as they were to this one.
void leave_cancelled_locked(StoredAttribute *rule) {
    rule->needsEvaluation = rule->cancelled = true;
    for (const auto &[input, observer] : rule->inputs) {
        for (Seen *seen : {&observer->read, &observer->known}) {
            if (seen->update == rule->update) seen->generation = seen->previousGeneration;
        }
    }
}

// Defined below, with the inputs it walks.
bool update_inputs_locked(StoredAttribute *rule);
OAGValue get_value(OAGAttribute attribute, OAGAttribute readAs, OAGAttribute recorder, OAGValueOptions options,
                   OAGTypeID type, bool weak, bool refuse = false, bool uncountedRerun = false);

// Called with attributeLock held. Whether `entry` still depends on what the record stands for. The value of an attribute
// in an invalidated subgraph counts only for a rule that read it in its latest evaluation.
bool is_live_input(const StoredAttribute *entry, const StoredAttribute *input, const ObservedGeneration *observer) {
    return input != entry && (!input->subgraphInvalid || observer->explicitInput || observer->handed == entry->update);
}

// Called with attributeLock held, once update_inputs_locked brought the inputs of the latest run up to date. True if one
// of the inputs is not the one that the latest evaluation used. A stale one counts as changed, unread: it is one that the
// run did not read, or that became stale again, and the run evaluates it if it reads it, where a cancel is handled.
bool used_inputs_changed(const StoredAttribute *entry) {
    return std::any_of(entry->inputs.begin(), entry->inputs.end(), [entry](const auto &record) {
        const auto &[input, observer] = record;
        // An input that lost its value gives the rule nothing to compare. A reader of a cached value runs again also
        // when that comes out equal, as measured on macOS.
        return is_live_input(entry, input, observer) &&
            (input->generation != observer->used || !input->hasValue || input->cacheKey || is_stale_locked(input));
    });
}

// Reads `attribute` and records it as the input `readAs` of `recorder`; a nil or destroyed recorder records nothing. A
// weak read of a destroyed attribute gives no value; a strong one is a programming error, unless it may be refused
// (`refuse`, for setting a part and prefetching), which then gives no value either. With `uncountedRerun` an evaluation
// of a rule that has a value is not counted in `updates`.
OAGValue get_value(OAGAttribute attribute, OAGAttribute readAs, OAGAttribute recorder, OAGValueOptions options,
                   OAGTypeID type, bool weak, bool refuse, bool uncountedRerun) {
    // A read of a rule from outside is a transaction, also when the rule is clean.
    std::optional<OAG::Graph::UpdateScope> transaction;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    // An indirect attribute with a dependency evaluates that first: one transaction is for both.
    const StoredAttribute *first = entry != nullptr && entry->storage == nullptr && entry->dependency != OAGAttributeNil
        ? findAttribute(entry->dependency) : entry;
    if (first != nullptr && first->ruleIndex != 0 && !first->external && first->data != nullptr &&
        !first->data->thread_is_updating()) {
        OAG::Graph *data = first->data;
        const OAGGraphRef graph = first->graph;
        // Starting it may run update callbacks, which may invalidate what is being read.
        pthread_mutex_unlock(&attributeLock);
        transaction.emplace(data, graph, true, attribute);
        pthread_mutex_lock(&attributeLock);
        entry = findAttribute(attribute);
    }
    // Identifiers are multiples of four and never reused, so an allocated one that is missing was destroyed.
    // A rule that was destroyed before it produced a value can never produce one, so it reads like a missing one.
    if (entry == nullptr && !weak) {
        if (const auto left = leftValues.find(attribute);
            left != leftValues.end() && left->second.parent == OAGAttributeNil) {
            const auto [leftType, storage] = left->second.value;
            const auto *requested = reinterpret_cast<const OAG::swift::metadata *>(type);
            // Without a type the read only brings the attribute up to date. A type that does not fit falls through to
            // the abort below: a null value would crash the caller later.
            if (requested == nullptr || leftType == requested ||
                requested->getValueWitnesses()->getStride() <= leftType->getValueWitnesses()->getStride()) {
                pthread_mutex_unlock(&attributeLock);
                return {requested != nullptr ? storage : nullptr, static_cast<OAGChangedValueFlags>(0)};
            }
        }
    }
    const bool destroyed = entry != nullptr ? entry->selfDestroyed && !entry->hasValue
                                            : attribute != 0 && attribute % kAttributeIDStride == 0 &&
                                                  attribute / kAttributeIDStride < attributeTable.size();
    if (!weak && destroyed && find_left_link(attribute) == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        if (refuse) return {nullptr, static_cast<OAGChangedValueFlags>(0)};
        OAG::precondition_failure("reading destroyed attribute %u", static_cast<uint32_t>(attribute));
    }
    // An indirect attribute with a dependency (OAGGraphSetIndirectDependency, as AnyGesture and AnyView set) is read
    // after the dependency is evaluated: the dependency's rule attaches the child outputs as the attribute's source.
    // Without this the attribute keeps its default source, and an AnyGesture never instantiates its gesture.
    if (entry != nullptr && entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
        const OAGAttribute dependency = entry->dependency;
        auto *dependencyEntry = findAttribute(dependency);
        const OAGTypeID dependencyType = dependencyEntry != nullptr ? reinterpret_cast<OAGTypeID>(dependencyEntry->type) : nullptr;
        // Keeps what the dependency's rule invalidates, which may be what is being read.
        OAGAttributesBeginUse();
        hold_locked(entry->queue);
        pthread_mutex_unlock(&attributeLock);
        get_value(dependency, readAs, recorder, options, dependencyType, true);
        // Before the lookup and the read below: ending it can run code that takes a value away.
        OAGAttributesEndUse(attribute);
        pthread_mutex_lock(&attributeLock);
        entry = findAttribute(attribute);
    }
    OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    uint64_t offset = entry != nullptr ? entry->offset : 0;
    // A destroyed offset or indirect attribute reads through, without running its dependency. A live source is read, and
    // recorded, like any other.
    if (const auto *link = entry == nullptr && !weak ? find_left_link(attribute) : nullptr) {
        parent = link->parent;
        offset = link->offset;
    }
    if (parent != OAGAttributeNil) {
        auto *parentEntry = findAttribute(parent);
        OAGTypeID parentType = parentEntry != nullptr ? reinterpret_cast<OAGTypeID>(parentEntry->type) : nullptr;
        if (const auto left = leftValues.find(parent); left != leftValues.end()) {
            parentType = reinterpret_cast<OAGTypeID>(left->second.value.type);
        }
        pthread_mutex_unlock(&attributeLock);
        const OAGValue base = get_value(parent, readAs, recorder, options, parentType, weak, refuse);
        // With its source destroyed, no attribute further down records the read.
        pthread_mutex_lock(&attributeLock);
        if (auto *owner = findAttribute(recorder); owner != nullptr) {
            if (auto *holder = findAttribute(attribute); holder != nullptr && record_holder_locked(attribute) == holder) {
                auto *observer = findOrAddObserver(holder, owner, readAs);
                observer->handed = owner->update;
                if (owner->updating) observer->readItself = owner->update;
                observer->known.observe(holder->generation, owner->update);
            }
        }
        pthread_mutex_unlock(&attributeLock);
        return {base.value != nullptr ? static_cast<const char *>(base.value) + offset : nullptr, base.flags};
    }
    bool needsUpdate = entry != nullptr && is_stale_locked(entry);
    while (needsUpdate) {
        OAGAttributesBeginUse();
        hold_locked(entry->queue);
        // The rule may read them again after another thread invalidated them.
        for (const auto &record : entry->inputs) hold_locked(record.first->queue);
        // Without a value it runs whatever its inputs do.
        entry->refreshing = true;
        bool run = !entry->hasValue || update_inputs_locked(entry);
        // Only marked for something above: it runs if that changed one of its inputs.
        // What the refresh ran can have asked for a run of this rule itself, which takes onlyMarked or the value away.
        if (run && entry->hasValue && entry->onlyMarked && !used_inputs_changed(entry)) {
            run = false;
            entry->needsEvaluation = entry->onlyMarked = false;
            // Clean without a run: a later change has to walk up to it again.
            clear_marks_above(entry);
        }
        entry->refreshing = false;
        if (!run) {
            pthread_mutex_unlock(&attributeLock);
            OAGAttributesEndUse(attribute);
            pthread_mutex_lock(&attributeLock);
            entry = findAttribute(attribute);
            needsUpdate = entry != nullptr && !entry->hasValue;
            continue;
        }
        const bool rerun = entry->hasValue;
        const bool modified = entry->selfModified;
        entry->runModified = modified;
        entry->updating = true;
        entry->onlyMarked = false;
        entry->previousUpdate = entry->update;
        entry->update = ++updateCount;
        entry->needsEvaluation = false;
        pthread_mutex_unlock(&attributeLock);
        const OAGAttribute previous = updatingAttribute;
        const bool previousModified = updatingRunModified;
        updatingAttribute = attribute;
        updatingRunModified = modified;
        const void *previousSubgraph = updatingSubgraph;
        updatingSubgraph = OAGSubgraphGetCurrent();
        const bool previousCallbackOnly = std::exchange(updatingCallbackOnly, false);
        bool cancelled;
        {
            OAG::Graph::UpdateScope scope(entry->data, entry->graph);
            scope.catches_cancel = true;
            scope.rule = attribute;
            if (entry->data != nullptr) {
                if (!(uncountedRerun && rerun)) ++entry->data->updates;
                if (entry->graph != nullptr && OAGSwiftMainThreadHandlerGraph() == entry->graph &&
                    (OAGSwiftRuleFlags(entry->ruleIndex) & OAGAttributeTypeFlagsMainThread) != 0) {
                    ++entry->data->mainThreadUpdates;
                }
            }
            OAGSwiftUpdateRule(entry->ruleIndex, entry->body, attribute);
            cancelled = scope.cancelled;
        }
        // A rule that this one runs for is cancelled too.
        if (bool *outer = cancelled ? OAG::Graph::cancel_flag() : nullptr) *outer = true;
        updatingAttribute = previous;
        updatingRunModified = previousModified;
        updatingSubgraph = previousSubgraph;
        updatingCallbackOnly = previousCallbackOnly;
        pthread_mutex_lock(&attributeLock);
        entry->updating = false;
        entry->evaluated = true;
        clear_marks_above(entry);
        if (cancelled) {
            leave_cancelled_locked(entry);
        } else {
            // A cancelled run may not have got to its reads and registrations, so it gives up none.
            drop_given_up_inputs(entry);
            entry->selfModified = false;
        }
        // What it did not read this time changes nothing until it changes again.
        for (const auto &[input, observer] : entry->inputs) {
            if (observer->handed != entry->update) observer->used = input->generation;
        }
        // Ending the use runs destroy() and deinitializers, which may take the value away: evaluate again then, and
        // only then. A run that ended without a value, or an input they changed, could go on for ever.
        const bool hadValue = entry->hasValue;
        pthread_mutex_unlock(&attributeLock);
        OAGAttributesEndUse(attribute);
        pthread_mutex_lock(&attributeLock);
        // Once this thread holds nothing, another one may have destroyed it.
        entry = findAttribute(attribute);
        needsUpdate = entry != nullptr && hadValue && !entry->hasValue;
    }
    // What is handed out stays until the outermost use of this thread ends.
    if (entry != nullptr) hold_locked(entry->queue);
    // Attribute.unsafeBitCast intentionally reads a single-field wrapper using the
    // field's metadata (for example ReferenceDateModifier as Date?). Keep the
    // allocation bound even when the metadata identities differ.
    const auto *requestedType = reinterpret_cast<const OAG::swift::metadata *>(type);
    const bool compatibleType = entry != nullptr && entry->hasValue && entry->type != nullptr && requestedType != nullptr &&
        (entry->type == requestedType ||
         requestedType->getValueWitnesses()->getStride() <= entry->type->getValueWitnesses()->getStride());
    const void *value = compatibleType ? entry->storage : nullptr;
    OAGChangedValueFlags flags = static_cast<OAGChangedValueFlags>(0);
    if (entry != nullptr && value == nullptr && recorder != attribute) {
        // Having no value is news to a recorded recorder too.
        if (auto *owner = findAttribute(recorder); owner != nullptr) {
            for (auto *observer = entry->observers; observer != nullptr; observer = observer->next) {
                if (observer->owner != recorder || !(observer->key == read_key(readAs))) continue;
                observer->handed = owner->update;
                if (owner->updating) observer->readItself = owner->update;
            }
        }
    } else if (value != nullptr && recorder != attribute) {
        if (auto *owner = findAttribute(recorder); owner != nullptr) {
            auto *observer = findOrAddObserver(entry, owner, readAs);
            const bool isFirst = std::exchange(observer->handed, owner->update) != owner->update;
            observer->uncounted = uncountedRerun;
            // Whoever is lent a value later than the first one may differ from the one that has the first.
            if (isFirst) observer->used = entry->generation;
            // A recorder that is not running has not seen the value: its next evaluation must still find it changed.
            // One running on another thread counts as running here.
            if (owner->updating) {
                observer->readItself = owner->update;
                observer->registered = false;
                observer->known.observe(entry->generation, owner->update);
                if (observer->read.observe(entry->generation, owner->update)) flags = OAGChangedValueFlagsChanged;
            } else if (observer->read.generation != entry->generation) {
                flags = OAGChangedValueFlagsChanged;
            }
        }
    }
    pthread_mutex_unlock(&attributeLock);
    return OAGValue { value, flags };
}
}

OAGValue OAGAttributeReadValue(OAGAttribute attribute, OAGValueOptions options, OAGTypeID type, bool weak) {
    return get_value(attribute, attribute, current_reader(), options, type, weak);
}

const OAGValue OAGGraphGetValue(OAGAttribute attribute, OAGValueOptions options, OAGTypeID type) {
    return OAGAttributeReadValue(attribute, options, type, false);
}

bool OAGGraphSetValue(OAGAttribute attribute, const void *value, OAGTypeID type) {
    // Assigning runs deinitializers, which must not destroy what is being written.
    const OAG::AttributeUse use;
    value = address_of_value(value, reinterpret_cast<const OAG::swift::metadata *>(type));
    if (value == nullptr) return false;
    pthread_mutex_lock(&attributeLock);
    const bool isPart = parent_of_locked(attribute).first != OAGAttributeNil;
    if (isPart) {
        // Evaluates the source, which has to have a value for a part of it to be set. Setting is not reading: a rule
        // that sets a part does not depend on it. The read goes through destroyed offsets as a strong one does, and is
        // refused where that one would abort, as a dependency may attach such a source only now.
        pthread_mutex_unlock(&attributeLock);
        if (get_value(attribute, attribute, OAGAttributeNil, 0, type, false, true).value == nullptr) return false;
        pthread_mutex_lock(&attributeLock);
    }
    ValuePlace place = find_value_place(attribute);
    auto *owner = place.owner;
    if (owner != nullptr) hold_locked(owner->queue);
    if (owner == nullptr || (isPart ? !owner->hasValue : reinterpret_cast<OAGTypeID>(owner->type) != type)) {
        pthread_mutex_unlock(&attributeLock);
        return false;
    }
    // Not an assignment from elsewhere, which marks every observer, as is one from a callback of OAGGraphWithUpdate
    // for a rule that is not running.
    const bool stored = owner->updating && updatingAttribute == attribute;
    if (owner->hasValue && value == place.address) {
        count_change_locked(owner);
        invalidateObservers(owner, stored);
        pthread_mutex_unlock(&attributeLock);
        return true;
    }
    auto *metadata = reinterpret_cast<const OAG::swift::metadata *>(type);
    if (owner->hasValue && stored && owner->updating && !isPart) {
        // The output of a running rule, compared as the type of the rule asks.
        const auto mode = OAGSwiftRuleFlags(owner->ruleIndex) & OAGAttributeTypeFlagsComparisonModeMask;
        const bool isPlain = mode == OAGAttributeTypeFlagsComparisonModeBitwise;
        // An == can use the graph: compare a copy without the lock.
        TakenValue current = isPlain ? TakenValue() : copy_value(metadata, place.address);
        const uint64_t generation = owner->generation;
        if (!isPlain) pthread_mutex_unlock(&attributeLock);
        const bool isEqual = OAGCompareValues(isPlain ? place.address : current.buffer, value, type,
                                              static_cast<OAGComparisonOptions>(mode));
        if (!isPlain) {
            current.destroy();
            pthread_mutex_lock(&attributeLock);
        }
        if (isEqual && owner->hasValue && owner->generation == generation) {
            pthread_mutex_unlock(&attributeLock);
            return false;
        }
    } else if (owner->hasValue && !owner->updating) {
        // An == can use the graph, also to change this attribute: compare a copy without the lock.
        TakenValue current = copy_value(metadata, place.address);
        const uint64_t generation = owner->generation;
        pthread_mutex_unlock(&attributeLock);
        const bool isEqual = is_equal_value(current.buffer, value, type);
        current.destroy();
        pthread_mutex_lock(&attributeLock);
        place = find_value_place(attribute);
        // The value can be gone, or the attribute can have another source now.
        if (place.owner != owner || (isPart && !owner->hasValue)) {
            pthread_mutex_unlock(&attributeLock);
            return false;
        }
        if (isEqual && owner->hasValue && owner->generation == generation) {
            keep_set_value(owner);
            pthread_mutex_unlock(&attributeLock);
            return false;
        }
    }
    // Assigning is taking the old value out, copying the new one in and destroying the old one after the unlock.
    TakenValue replaced;
    if (owner->hasValue) replaced = take_value(metadata, place.address);
    metadata->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(place.address),
                                    reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(value)));
    owner->hasValue = true;
    keep_set_value(owner);
    count_change_locked(owner);
    invalidateObservers(owner, stored);
    pthread_mutex_unlock(&attributeLock);
    replaced.destroy();
    // No invalidation callback here: setting an input only dirties the rules that read it. The callback asks the host
    // for a new transaction, and GraphHost itself sets its transaction and transactionSeed attributes at the start of
    // every transaction, so notifying from here made each transaction schedule the next one forever (100% CPU).
    // Hosts that need an update after setValue call graphDidChange themselves (ViewGraph.setSize etc.);
    // invalidateValue and mutateAttribute(invalidating:) still notify.
    return true;
}

// The rule gets an input as by a read, but nothing is evaluated or handed out now.
void OAGGraphRegisterDependency(OAGAttribute attribute) {
    if (updatingAttribute == OAGAttributeNil || updatingAttribute == attribute) {
        OAG::precondition_failure("cannot register a dependency outside an update, or on the attribute being updated");
    }
    // GUESS: where reads are hidden there is no one to register for.
    const OAGAttribute reader = current_reader();
    pthread_mutex_lock(&attributeLock);
    if (auto *owner = findAttribute(reader)) {
        for_each_input_locked(attribute, [&](StoredAttribute *entry) {
            auto *observer = findOrAddObserver(entry, owner, attribute);
            observer->registered = true;
            observer->handed = owner->update;
            // An idle rule has not seen the change: its next run must still find it.
            if (owner->updating) observer->known.observe(entry->generation, owner->update);
        });
    }
    pthread_mutex_unlock(&attributeLock);
}

// Unlike OAGGraphClearUpdate, this also hides which attribute is being updated. The current subgraph stays.
void OAGGraphWithoutUpdate(void (*function)(const void *context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
                           const void *context) {
    const void *update = OAGGraphClearUpdate();
    const OAGAttribute previous = std::exchange(updatingAttribute, OAGAttributeNil);
    function(context);
    updatingAttribute = previous;
    OAGGraphSetUpdate(update);
}

const OAGValue OAGGraphGetInputValue(OAGAttribute attribute, OAGAttribute inputAttribute, OAGValueOptions options, const OAGTypeID type) {
    return get_value(inputAttribute, inputAttribute, attribute, options, type, false);
}

const void * _Nullable OAGGraphGetOutputValue(OAGTypeID type) {
    // The output of the rule being evaluated: its value from the previous evaluation, if it has one.
    if (updatingAttribute == OAGAttributeNil) return nullptr;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(updatingAttribute);
    const void *value = entry != nullptr && entry->hasValue && reinterpret_cast<OAGTypeID>(entry->type) == type
        ? entry->storage : nullptr;
    pthread_mutex_unlock(&attributeLock);
    return value;
}

void OAGGraphSetOutputValue(const void *value, const OAGTypeID type) {
    if (updatingAttribute != OAGAttributeNil) {
        OAGGraphSetValue(updatingAttribute, value, type);
    }
}

// The other states (pending, main references) describe parts of an update that this graph does not have.
static OAGValueState value_state_locked(OAGAttribute attribute) {
    StoredAttribute *entry = nullptr;
    OAGValueState state = OAGValueStateNone;
    // Like a read: an offset or indirect attribute has the value of its source, after its dependency has run.
    OAGAttribute source = attribute;
    for (;; source = parent_of_locked(source).first) {
        entry = findAttribute(source);
        if (entry != nullptr && entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
            const OAGValueState dependency = value_state_locked(entry->dependency);
            if (dependency & OAGValueStateDirty) state |= dependency & (OAGValueStateDirty | OAGValueStateMainThread);
        }
        if (parent_of_locked(source).first == OAGAttributeNil) break;
    }
    // A value kept at the end of a chain, not one asked for by its own id.
    if (entry == nullptr && source != attribute && leftValues.count(source) != 0) state |= OAGValueStateValueExists;
    if (entry != nullptr) {
        if (is_stale_locked(entry)) state |= OAGValueStateDirty;
        if (entry->updating || entry->refreshing) state |= OAGValueStateUpdating;
        if (entry->hasValue) state |= OAGValueStateValueExists;
        if (entry->selfModified) state |= OAGValueStateSelfModified;
        if (entry->ruleIndex != 0 && (OAGSwiftRuleFlags(entry->ruleIndex) & OAGAttributeTypeFlagsMainThread) != 0) {
            state |= OAGValueStateMainThread;
        }
    }
    return state;
}

OAGValueState OAGGraphGetValueState(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    const OAGValueState state = value_state_locked(attribute);
    pthread_mutex_unlock(&attributeLock);
    return state;
}

bool OAGGraphHasValue(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    const OAGAttribute source = find_source_locked(attribute).first;
    const auto *entry = findAttribute(source);
    // A kept value counts for what reads through to it; a destroyed attribute itself has none.
    const bool hasValue = entry != nullptr ? entry->hasValue : source != attribute && leftValues.count(source) != 0;
    pthread_mutex_unlock(&attributeLock);
    return hasValue;
}

void OAGGraphUpdateValue(OAGAttribute attribute) {
    // A read that records no input and hands no value out.
    get_value(attribute, attribute, OAGAttributeNil, 0, nullptr, false);
}

// GUESS: nothing here can fetch a value in the background, so it is computed at once.
void OAGGraphPrefetchValue(OAGAttribute attribute) {
    // A prefetch asks for nothing: what cannot be read is left alone.
    get_value(attribute, attribute, OAGAttributeNil, 0, nullptr, false, true);
}

void OAGGraphInvalidateValue(OAGAttribute attribute) {
    // The invalidation callback looks the attribute up, so it has to outlive the old value's deinitializer.
    const OAG::AttributeUse use;
    pthread_mutex_lock(&attributeLock);
    // An offset or indirect attribute has no value of its own.
    auto *entry = resolve_locked(attribute);
    if (entry == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        return;
    }
    hold_locked(entry->queue);
    const OAGAttribute invalidated = entry->id;
    TakenValue taken = invalidate_value_locked(entry);
    pthread_mutex_unlock(&attributeLock);
    taken.destroy();
    notify_invalidation(invalidated);
}

// The rules of the graph keep their values and are evaluated again on their next read, as measured on macOS. The host
// is not called. A running rule is left alone: macOS aborts there, and in a callback of this graph.
const void OAG::Graph::value_mark_all() const OAG_NOEXCEPT {
    std::vector<OAGAttribute> invalidated;
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->data != this || entry->subgraphInvalid || entry->updating) continue;
        if (entry->ruleIndex == 0 || entry->external) continue;
        mark_stale_locked(entry);
        entry->onlyMarked = false;
        invalidated.push_back(entry->id);
    }
    // One walk for all: one for each would visit a chain of n rules n times.
    walk_observers(std::move(invalidated), nullptr);
    pthread_mutex_unlock(&attributeLock);
}

void OAGGraphVerifyType(OAGAttribute attribute, OAGTypeID type) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    OAGAttribute id = attribute;
    // An indirect attribute has the type of its source.
    while (entry != nullptr && entry->defaultSource != OAGAttributeNil) {
        id = entry->parent;
        entry = findAttribute(id);
    }
    // GUESS: an offset attribute records no type, so it passes with any, and so does a destroyed one still read through.
    const bool matches = entry != nullptr
        ? entry->parent != OAGAttributeNil || reinterpret_cast<OAGTypeID>(entry->type) == type
        : id != attribute && find_left_link(id) != nullptr;
    pthread_mutex_unlock(&attributeLock);
    if (!matches) OAG::precondition_failure("attribute %u has another type", static_cast<uint32_t>(attribute));
}

OAGGraphRef OAGGraphGetAttributeGraph(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    // Offset and indirect attributes have none of their own.
    const OAGAttribute source = find_source_locked(attribute).first;
    OAGGraphRef graph = nullptr;
    if (const auto *entry = findAttribute(source)) {
        graph = entry->graph;
    } else if (const auto left = leftValues.find(source); left != leftValues.end()) {
        graph = left->second.graph;
    }
    pthread_mutex_unlock(&attributeLock);
    return graph;
}

OAGSubgraphRef OAGGraphGetAttributeSubgraph(OAGAttribute attribute) {
    OAGSubgraphRef subgraph = OAGGraphGetAttributeSubgraph2(attribute);
    if (subgraph == nullptr) {
        OAG::precondition_failure("no subgraph");
    }
    return subgraph;
}

_Nullable OAGSubgraphRef OAGGraphGetAttributeSubgraph2(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGSubgraphRef subgraph = entry != nullptr ? entry->subgraph : nullptr;
    OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    // Destroyed links are still read through, and have no subgraph to give.
    while (const auto *left = find_left_link(parent)) parent = left->parent;
    pthread_mutex_unlock(&attributeLock);
    return subgraph != nullptr || parent == OAGAttributeNil ? subgraph : OAGGraphGetAttributeSubgraph2(parent);
}

namespace {
// The subgraph that keeps a cached value of `owner` and takes it along, or null if there is none left: an invalidated
// one still counts until the owner is destroyed. Without an owner it is the current one; in a rule that applied no other
// subgraph it is the rule's, as for what the rule creates. `source` is set to the attribute it comes from, if one does:
// nothing else keeps that subgraph from being released.
OAGSubgraphRef cache_subgraph(OAGAttribute owner, OAGAttribute *source = nullptr) {
    OAGSubgraphRef subgraph = owner == OAGAttributeNil ? OAGSubgraphGetCurrent() : nullptr;
    pthread_mutex_lock(&attributeLock);
    const StoredAttribute *entry = nullptr;
    if (owner != OAGAttributeNil) {
        // The owner's own subgraph, as on Apple platforms: an offset's, not its source's.
        entry = findAttribute(owner);
        // An offset made without a current subgraph has none of its own: then its source's.
        auto id = owner;
        while (entry != nullptr && entry->ownerSubgraph == nullptr && !entry->subgraphInvalid &&
               entry->parent != OAGAttributeNil) {
            // Destroyed links are still read through, and have no subgraph to give.
            do {
                id = parent_of_locked(id).first;
            } while (find_left_link(id) != nullptr);
            entry = findAttribute(id);
        }
    } else if (static_cast<const void *>(subgraph) == updatingSubgraph) {
        entry = findAttribute(updatingAttribute);
        if (entry != nullptr && !entry->updating) entry = nullptr;
    }
    if (entry != nullptr) {
        // Null once the subgraph is released.
        subgraph = entry->ownerSubgraph;
        // User code runs before the owner is looked up again.
        hold_locked(entry->queue);
    }
    if (source != nullptr) *source = entry != nullptr ? entry->id : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return subgraph;
}

// The cached attribute with a body equal to `body`, or nil, and the key it has or would get; the key has no subgraph if
// there is none to look in. == is user code and may use the graph: it gets copies of the bodies, without the lock.
std::pair<CacheKey, OAGAttribute> find_cached_attribute(OAGAttribute owner, OAGTypeID bodyType, long hash,
                                                        const void *body, OAGAttribute *source = nullptr) {
    for (;;) {
        const CacheKey key{cache_subgraph(owner, source), bodyType, hash};
        if (key.subgraph == nullptr) return {key, OAGAttributeNil};
        std::vector<std::pair<OAGAttribute, TakenValue>> candidates;
        pthread_mutex_lock(&attributeLock);
        for (auto [it, end] = cachedAttributes.equal_range(key); it != end; ++it) {
            const auto *entry = findAttribute(it->second);
            candidates.emplace_back(entry->id, copy_value(entry->bodyType, entry->body));
        }
        pthread_mutex_unlock(&attributeLock);
        OAGAttribute found = OAGAttributeNil;
        for (auto &[id, other] : candidates) {
            if (found == OAGAttributeNil && is_equal_value(other.buffer, body, bodyType)) found = id;
            other.destroy();
        }
        // == and the deinitializers can have destroyed it, or cached an equal one: search again.
        if (found != OAGAttributeNil) {
            if (OAGAttributeExists(found)) return {key, found};
            continue;
        }
        pthread_mutex_lock(&attributeLock);
        const auto [first, last] = cachedAttributes.equal_range(key);
        const bool added = std::any_of(first, last, [&candidates](const auto &item) {
            return std::none_of(candidates.begin(), candidates.end(),
                                [&item](const auto &candidate) { return candidate.first == item.second; });
        });
        pthread_mutex_unlock(&attributeLock);
        if (!added) return {key, found};
    }
}

// The reader depends on the value, whoever the owner is.
OAGValue read_cached_attribute(OAGAttribute cached, OAGTypeID valueType,
                               OAGCachedValueOptions options) {
    // GUESS: what option 1 is for. Measured: inside a running rule, evaluations after the first are not counted.
    const bool uncounted = (options & OAGCachedValueOptions_1) != 0 && updatingAttribute != OAGAttributeNil &&
        !updatingCallbackOnly;
    return get_value(cached, cached, current_reader(), 0, valueType, false, false, uncounted);
}
}

const void * OAGGraphReadCachedAttribute(long hashValue, OAGTypeID bodyType, const void *bodyPointer, OAGTypeID valueType,
    OAGCachedValueOptions options, OAGAttribute attribute, OAGChangedValueFlags *changedValueFlags,
    long (*makeIndex)(const void *context OAG_SWIFT_CONTEXT, OAGGraphContextRef _Nullable graphContext) OAG_SWIFT_CC(swift),
    const void *context) {
    const void *body = address_of_value(bodyPointer, reinterpret_cast<const OAG::swift::metadata *>(bodyType));
    long index = 0;
    OAGAttribute cached = OAGAttributeNil;
    while (cached == OAGAttributeNil) {
        OAGAttribute source = OAGAttributeNil;
        const auto [key, found] = find_cached_attribute(attribute, bodyType, hashValue, body, &source);
        // As on Apple platforms. Any other subgraph would share the value with the wrong readers, or keep it for ever.
        if (key.subgraph == nullptr && source == OAGAttributeNil) OAG::precondition_failure(kNoCacheSubgraph);
        cached = found;
        if (cached != OAGAttributeNil) break;
        OAG::Graph *data;
        const OAGGraphRef graph = key.subgraph != nullptr ? OAGSubgraphFindGraph(key.subgraph, &data) : nullptr;
        if (index == 0) {
            // User code, which may ask for this value too: search again.
            index = makeIndex(context, graph != nullptr ? OAGGraphGetGraphContext(graph) : nullptr);
            continue;
        }
        // The subgraph chosen here owns it, not the rule that happens to read first.
        const void *previousSubgraph = std::exchange(updatingSubgraph, nullptr);
        cached = create_attribute(index, body, nullptr, key.subgraph, &key, source);
        updatingSubgraph = previousSubgraph;
    }
    if (index != 0) OAGSwiftReleaseRuleType(index);
    const OAGValue result = read_cached_attribute(cached, valueType, options);
    // None yet: the rule reads itself, or runs for the first time on another thread.
    if (result.value == nullptr) {
        OAG::precondition_failure("cached attribute %u has no value", static_cast<uint32_t>(cached));
    }
    *changedValueFlags = result.flags;
    return result.value;
}

const void * _Nullable OAGGraphReadCachedAttributeIfExists(long hashValue, OAGTypeID bodyType, const void *bodyPointer,
    OAGTypeID valueType, OAGCachedValueOptions options, OAGAttribute attribute, OAGChangedValueFlags *changedValueFlags) {
    const void *body = address_of_value(bodyPointer, reinterpret_cast<const OAG::swift::metadata *>(bodyType));
    const OAGAttribute cached = find_cached_attribute(attribute, bodyType, hashValue, body).second;
    // Also nil where Apple platforms abort: without a subgraph, or before it has its first cached value.
    const OAGValue result = cached != OAGAttributeNil
        ? read_cached_attribute(cached, valueType, options)
        : OAGValue { nullptr, static_cast<OAGChangedValueFlags>(0) };
    *changedValueFlags = result.flags;
    return result.value;
}

void OAGGraphWithUpdate(
    OAGAttribute attribute,
    void (* callback)(const void *context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
    const void *context
) {
    // Keeps the attribute, and what the callback invalidates, until the callback returns.
    const OAG::AttributeUse use;
    const OAGAttribute previous = updatingAttribute;
    const bool previousModified = updatingRunModified;
    // The callback reads and outputs as the attribute. What it creates belongs to the current subgraph, and to the
    // attribute only if that is a running rule (see adopt_locked).
    updatingAttribute = attribute;
    const bool previousCallbackOnly = updatingCallbackOnly;
    updatingCallbackOnly = previous == OAGAttributeNil || previousCallbackOnly;
    pthread_mutex_lock(&attributeLock);
    const auto *entry = resolve_locked(attribute);
    OAG::Graph *data = entry != nullptr ? entry->data : nullptr;
    const OAGGraphRef graph = entry != nullptr ? entry->graph : nullptr;
    updatingRunModified = entry != nullptr && entry->updating && entry->runModified;
    // The attribute itself, and its source, whose graph may differ.
    if (entry != nullptr) hold_locked(entry->queue);
    if (const auto *itself = findAttribute(attribute)) hold_locked(itself->queue);
    pthread_mutex_unlock(&attributeLock);
    {
        // No transaction of its own.
        // Not const: a cancel in the callback may set its flag.
        OAG::Graph::UpdateScope scope(data, graph, false);
        callback(context);
    }
    updatingAttribute = previous;
    updatingRunModified = previousModified;
    updatingCallbackOnly = previousCallbackOnly;
}

namespace {
// Called with attributeLock held. The inputs of `owner` that OAGGraphAnyInputsChanged asks about.
std::vector<std::pair<StoredAttribute *, ObservedGeneration *>> inputs_locked(const StoredAttribute *owner,
                                                                              const OAGAttribute *excluded_inputs,
                                                                              size_t count) {
    std::vector<ReadKey> excluded;
    for (size_t index = 0; index < count; ++index) excluded.push_back(read_key(excluded_inputs[index]));
    std::vector<std::pair<StoredAttribute *, ObservedGeneration *>> inputs;
    for (const auto &[entry, observer] : owner->inputs) {
        // A rule whose indirect input leads back to it has a record of itself, which a later source moves on. It is no
        // change to ask about: every value the rule sets would be one.
        if (entry == owner || entry->subgraphInvalid) continue;
        if (std::find(excluded.begin(), excluded.end(), observer->key) != excluded.end()) continue;
        inputs.emplace_back(entry, observer);
    }
    return inputs;
}

// Called with attributeLock held. True if the next run of `rule` finds an input changed.
// GUESS: inputs that its latest run did not read count too.
bool has_news_locked(const StoredAttribute *rule) {
    for (const auto &[entry, observer] : inputs_locked(rule, nullptr, 0)) {
        if (observer->known.generation != entry->generation) return true;
    }
    return false;
}

// Called with attributeLock held, which it releases to evaluate. Brings all the stale rules that `rule` read in its
// latest run up to date, also those it may not read again. False if the rule is not to run: one of them was cancelled,
// or its own run was and no input has changed.
bool update_inputs_locked(StoredAttribute *rule) {
    // In the order of creation, like a search, not in the order they were read.
    std::vector<std::tuple<OAGAttribute, OAGAttribute, StoredAttribute *, bool>> stale;
    for (const auto &[input, observer] : inputs_locked(rule, nullptr, 0)) {
        if (observer->known.update != rule->update || !is_stale_locked(input)) continue;
        stale.emplace_back(observer->leastReadAs, input->id, input, observer->uncounted);
    }
    std::sort(stale.begin(), stale.end());
    for (const auto &[readAs, id, input, uncounted] : stale) {
        // The run of an earlier one may have invalidated it.
        if (input->subgraphInvalid) continue;
        const auto type = reinterpret_cast<OAGTypeID>(input->type);
        pthread_mutex_unlock(&attributeLock);
        bool cancelled;
        {
            OAG::Graph::UpdateScope scope(rule->data, rule->graph, false);
            scope.catches_cancel = true;
            scope.rule = rule->id;
            get_value(id, id, OAGAttributeNil, 0, type, true, false, uncounted);
            cancelled = scope.cancelled;
        }
        pthread_mutex_lock(&attributeLock);
        if (cancelled) {
            // A rule that this one is read for is cancelled too.
            if (bool *outer = OAG::Graph::cancel_flag()) *outer = true;
            return false;
        }
    }
    if (!rule->cancelled || has_news_locked(rule)) return true;
    // As on macOS, a rule that is cleaned without running is no longer modified either.
    rule->needsEvaluation = rule->cancelled = rule->selfModified = false;
    return false;
}
}

namespace {
// Called with attributeLock held. True if the input changed since the rule saw it; in a run, since its earlier runs.
bool has_changed_locked(const StoredAttribute *rule, const ObservedGeneration *observer, const StoredAttribute *input) {
    const uint64_t seen = rule->updating && observer->known.update == rule->update
        ? observer->known.previousGeneration : observer->known.generation;
    return seen != input->generation;
}

// Called with attributeLock held. As on macOS, an input stays listed until the end of the first run that does not read
// it. While the inputs of a rule are brought up to date, its latest run is still the one before.
bool is_listed_locked(const StoredAttribute *rule, const ObservedGeneration *observer) {
    return observer->explicitInput || observer->known.update >= (rule->updating ? rule->previousUpdate : rule->update);
}

// Called with attributeLock held. Where a graph description starts the edge for a read of `id`: at the first indirect
// attribute on the way to the source, else at the source. With it the offset of the read there.
std::pair<OAGAttribute, uint64_t> find_shown_locked(OAGAttribute id) {
    uint64_t offset = 0;
    for (;;) {
        const auto *entry = findAttribute(id);
        const auto [parent, own] = parent_of_locked(id);
        if (parent == OAGAttributeNil || (entry != nullptr && entry->defaultSource != OAGAttributeNil)) {
            return {id, offset};
        }
        offset += own;
        id = parent;
    }
}
}

OAG::GraphSnapshot::~GraphSnapshot() {
    for (auto &node : nodes) {
        TakenValue{node.bodyType, node.body}.destroy();
        TakenValue{node.valueType, node.value}.destroy();
    }
}

OAG::GraphSnapshot OAG::snapshot_graph(const Graph &graph, bool values) {
    GraphSnapshot snapshot;
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraphInvalid) continue;
        if (entry->parent != OAGAttributeNil) {
            // Offset attributes show only as offsets of edges.
            if (entry->defaultSource == OAGAttributeNil || entry->ownerSubgraph == nullptr) continue;
            OAG::Graph *owner = nullptr;
            OAGSubgraphFindGraph(entry->ownerSubgraph, &owner);
            if (owner != &graph) continue;
            const auto [source, offset] = find_shown_locked(entry->parent);
            snapshot.indirects.push_back({entry->id, {source, 0, source, offset, true, false}});
            continue;
        }
        if (entry->data != &graph) continue;
        const size_t bodySize = entry->bodyType != nullptr ? entry->bodyType->vw_size() : 0;
        NodeSnapshot node{entry->id, entry->subgraph, value_state_locked(entry->id),
                          entry->ruleIndex != 0 ? OAGSwiftRuleFlags(entry->ruleIndex) : 0,
                          bodySize + entry->type->vw_size(),
                          entry->bodyType != nullptr ? entry->bodyType : entry->type, entry->type,
                          nullptr, nullptr, entry->hasValue,
                          is_stale_locked(entry) || entry->updating || entry->refreshing, entry->updating, {}};
        if (entry->body != nullptr && !entry->updating && !entry->selfDestroyed) {
            node.body = copy_value(entry->bodyType, entry->body).buffer;
        }
        if (values && entry->hasValue) node.value = copy_value(entry->type, entry->storage).buffer;
        auto records = inputs_locked(entry, nullptr, 0);
        std::sort(records.begin(), records.end(), [](const auto &lhs, const auto &rhs) {
            return lhs.second->readAs < rhs.second->readAs;
        });
        for (const auto &[input, observer] : records) {
            if (!is_listed_locked(entry, observer)) continue;
            const bool changed = has_changed_locked(entry, observer, input);
            // A record that is not on the holder of what was read is that of an indirect attribute's dependency.
            if (input != record_holder_locked(observer->readAs)) {
                node.inputs.push_back({input->id, 0, input->id, 0, false, changed});
                continue;
            }
            const auto [source, offset] = find_shown_locked(observer->readAs);
            node.inputs.push_back({input->id, find_source_locked(observer->readAs).second, source, offset,
                                   observer->readAs != input->id, changed});
        }
        snapshot.nodes.push_back(std::move(node));
    }
    snapshot.id = graph.id;
    snapshot.nodeCount = graph.nodes;
    snapshot.createdNodes = graph.createdNodes;
    snapshot.subgraphCount = graph.subgraphs;
    snapshot.createdSubgraphs = graph.createdSubgraphs;
    snapshot.transactions = graph.transactions;
    snapshot.updates = graph.updates;
    snapshot.changes = graph.changes;
    snapshot.subgraphs = subgraphs_of(graph);
    pthread_mutex_unlock(&attributeLock);
    // As on macOS, the nodes of a subgraph are together. `attributes` is newest first, which stays within each.
    std::unordered_map<const void *, size_t> positions;
    for (const auto &subgraph : snapshot.subgraphs) positions.emplace(subgraph.subgraph, positions.size());
    const auto position = [&positions](const NodeSnapshot &node) {
        const auto found = positions.find(node.subgraph);
        return found != positions.end() ? found->second : positions.size();
    };
    std::stable_sort(snapshot.nodes.begin(), snapshot.nodes.end(),
                     [&](const auto &lhs, const auto &rhs) { return position(lhs) < position(rhs); });
    for (size_t i = 0; i < snapshot.nodes.size(); ++i) {
        const size_t at = position(snapshot.nodes[i]);
        if (at < snapshot.subgraphs.size()) snapshot.subgraphs[at].nodes.push_back(i);
    }
    return snapshot;
}

OAG::FrameSnapshot OAG::snapshot_frame(OAGAttribute rule) {
    pthread_mutex_lock(&attributeLock);
    // It is running, so the use of its evaluation keeps it.
    const auto *entry = findAttribute(rule);
    FrameSnapshot frame{rule, entry->data != nullptr ? entry->data->id : 0, entry->bodyType, entry->type, {}};
    for (const auto &[input, observer] : inputs_locked(entry, nullptr, 0)) {
        // The dependency of an indirect attribute has a record under the same id.
        if (input != record_holder_locked(observer->readAs)) continue;
        if (!is_listed_locked(entry, observer)) continue;
        const auto [node, offset] = find_source_locked(observer->readAs);
        frame.inputs.push_back({observer->readAs, node, offset, input->bodyType, input->type,
                                has_changed_locked(entry, observer, input)});
    }
    pthread_mutex_unlock(&attributeLock);
    std::sort(frame.inputs.begin(), frame.inputs.end(),
              [](const auto &lhs, const auto &rhs) { return lhs.id < rhs.id; });
    return frame;
}

// The inputs are those the rule read and those of OAGGraphAddInput: a rule whose inputs did not change may skip its
// reads, and still has to hear of the next change. drop_given_up_inputs has the exception.
bool OAGGraphAnyInputsChanged(const OAGAttribute *excluded_inputs, size_t count) {
    const OAGAttribute rule = updatingAttribute;
    std::vector<std::pair<OAGAttribute, OAGTypeID>> stale;
    pthread_mutex_lock(&attributeLock);
    auto *owner = findAttribute(rule);
    if (owner == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        return false;
    }
    for (const auto &[entry, observer] : inputs_locked(owner, excluded_inputs, count)) {
        // A registration does not evaluate, also not here.
        if (observer->registered && !entry->hasValue) continue;
        stale.emplace_back(entry->id, reinterpret_cast<OAGTypeID>(entry->type));
    }
    pthread_mutex_unlock(&attributeLock);
    // A stale input is brought up to date first, without counting as read. That may invalidate other inputs, and may
    // move records to another source, so they are collected again afterwards.
    for (const auto &[id, type] : stale) {
        get_value(id, id, OAGAttributeNil, 0, type, true);
    }
    bool changed = false;
    pthread_mutex_lock(&attributeLock);
    // The rule is running or in OAGGraphWithUpdate, and the use of either keeps `owner`.
    for (const auto &[entry, observer] : inputs_locked(owner, excluded_inputs, count)) {
        // A registered input that never ran has no generation to compare: as on macOS it is news.
        if (observer->registered && !entry->hasValue) {
            changed = true;
        // A rule that is not running has not seen the change: its next evaluation must still find it.
        } else if (!owner->updating) {
            changed = changed || observer->known.generation != entry->generation;
        } else if (observer->known.observe(entry->generation, owner->update)) {
            observer->heard = owner->update;
            changed = true;
        }
    }
    pthread_mutex_unlock(&attributeLock);
    return changed;
}
