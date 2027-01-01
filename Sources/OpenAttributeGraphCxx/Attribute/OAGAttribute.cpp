//
//  OAGAttribute.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraph/OAGComparison.h>
#include <OpenAttributeGraph/OAGSubgraph.h>
#include <OpenAttributeGraphCxx/Attribute/AttributeID.hpp>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>
#include <Utilities/find_in_both.hpp>
#include <algorithm>
#include <cstdlib>
#include <optional>
#include <pthread.h>
#include <unordered_set>
#include <utility>
#include <vector>

const OAGAttribute OAGAttributeNil = OAGAttribute(OAG::AttributeID::Kind::Null);

extern "C" const void *OAGSwiftRuleValueMetadata(long index);
extern "C" const void *OAGSwiftRuleBodyMetadata(long index);
extern "C" uint32_t OAGSwiftRuleFlags(long index);
extern "C" void OAGSwiftUpdateRule(long index, void *body, OAGAttribute attribute);

namespace {
thread_local OAGAttribute updatingAttribute = OAGAttributeNil;
// The rule being updated was evaluated before and is evaluated again because an input of it changed.
thread_local bool updatingAttributeWasStale = false;
}

OAGAttribute OAGGraphGetCurrentAttribute(void) {
    return updatingAttribute;
}

// Used by the Swift side of this library (Graph.swift) when a rule runs through a main thread handler, possibly on
// another thread: makes `attribute` the attribute being updated on the calling thread and returns the previous one.
extern "C" OAGAttribute OAGGraphExchangeUpdatingAttribute(OAGAttribute attribute) {
    const OAGAttribute previous = updatingAttribute;
    updatingAttribute = attribute;
    return previous;
}

// True while a rule that has a value from an earlier evaluation is evaluated again because an input changed. Rules
// read it (with `changed` and `hasValue`) to decide whether to redo their work, including work that depends on state
// the graph does not see, such as the boxes of dynamic properties.
bool OAGGraphCurrentAttributeWasModified(void) {
    return updatingAttributeWasStale;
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
    // The generation of the input that the owner's latest evaluation used: the one it read or asked about, else the one
    // from the start of that run, or from when the record was made.
    uint64_t used = 0;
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
    // The subgraph of the attribute was invalidated: the attribute no longer takes part in subgraph updates.
    bool subgraphInvalid = false;
    // The subgraph of the attribute was released. Attributes outlive their subgraph here, and a rule that still reads
    // one must not be handed the freed subgraph (or a new one allocated at the same address).
    bool subgraphReleased = false;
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
    // The number of bytes an offset attribute covers, 0 if it was created without one.
    uint64_t size = 0;
    // needsEvaluation is set only because something above changed. The rule runs if that changed one of its inputs.
    bool onlyMarked = false;
};

pthread_mutex_t attributeLock = PTHREAD_MUTEX_INITIALIZER;
StoredAttribute *attributes = nullptr;
uint64_t updateCount = 0;
// Attributes are never removed and their ids are consecutive multiples of kAttributeIDStride, so a lookup, which
// every read and write does, is an index into this table. Slot 0 belongs to no attribute.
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

// Called with attributeLock held. What `id` reads through and the offset in it. The parent is nil at the end of the
// chain.
std::pair<OAGAttribute, uint64_t> parent_of_locked(OAGAttribute id) {
    if (const auto *entry = findAttribute(id)) return {entry->parent, entry->offset};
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

// Called with attributeLock held. The attribute that an offset or indirect one stands for, or the attribute itself;
// null if there is no such attribute.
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

// Called with attributeLock held.
ReadKey read_key(OAGAttribute attribute) {
    ReadKey key{attribute, 0, kWhole};
    // An indirect attribute (one with a default source) stands for itself, as its source can change.
    for (auto *entry = findAttribute(attribute);
         entry != nullptr && entry->parent != OAGAttributeNil && entry->defaultSource == OAGAttributeNil;
         entry = findAttribute(entry->parent)) {
        if (key.size == kWhole) key.size = entry->size;
        key.offset += entry->offset;
        key.attribute = entry->parent;
    }
    return key;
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
        // As for the inputs there were when the run started: a later change is one.
        (*cursor)->used = input->generation;
    }
    (*cursor)->readAs = readAs;
    return *cursor;
}

// Called with attributeLock held. A changed input makes every cached rule that
// observed it stale, including rules that depend on those rules transitively.
// `stored`: the source is a rule that stores its own output. It spares an observer that did not add it as an input,
// did not read it in its latest two evaluations, and in the latest one was neither lent it nor told that it changed.
// A value read through another rule's context is that rule's input, so whoever borrowed it is not marked.
void walk_observers(std::vector<OAGAttribute> pending, const StoredAttribute *stored) {
    std::unordered_set<uint64_t> visited;
    while (!pending.empty()) {
        const OAGAttribute id = pending.back();
        pending.pop_back();
        if (!visited.insert(static_cast<uint64_t>(id)).second) continue;
        auto *input = findAttribute(id);
        if (input == nullptr) continue;
        for (auto *observer = input->observers; observer != nullptr; observer = observer->next) {
            auto *rule = findAttribute(observer->owner);
            if (rule == nullptr || rule->updating) continue;
            if (input == stored && !observer->explicitInput && observer->handed != rule->update &&
                observer->known.update != rule->update && observer->readItself < rule->previousUpdate) {
                continue;
            }
            if (!rule->needsEvaluation) rule->onlyMarked = true;
            rule->needsEvaluation = true;
            pending.push_back(rule->id);
        }
    }
}

void invalidateObservers(StoredAttribute *source, bool stored = false) {
    walk_observers({source->id}, stored ? source : nullptr);
}

// Called with attributeLock held. True if the next read of the attribute runs its rule.
bool is_stale_locked(const StoredAttribute *entry) {
    return (!entry->hasValue || entry->needsEvaluation) && entry->ruleIndex != 0 && entry->body != nullptr &&
        !entry->updating;
}

// Called with attributeLock held. A rule gives up its value and produces a new one on the next read. An external
// attribute may have nothing to produce one, so it keeps its value and counts as changed.
TakenValue invalidate_value_locked(StoredAttribute *entry) {
    TakenValue taken;
    if (entry->ruleIndex != 0 && !entry->external) {
        taken = take_value_locked(entry);
        entry->evaluated = false;
    } else {
        ++entry->generation;
        entry->needsEvaluation = entry->external;
        entry->onlyMarked = false;
    }
    invalidateObservers(entry);
    return taken;
}

// Called with attributeLock held. A value set from outside stands: a pending run of an external body, which an
// invalidation asks for, must not replace it.
void keep_set_value(StoredAttribute *entry) {
    if (entry->external && !entry->updating) entry->needsEvaluation = false;
}

// Called with attributeLock held, before a record of an input is deleted.
void forget_input_locked(const ObservedGeneration *observer) {
    auto *owner = findAttribute(observer->owner);
    if (owner == nullptr) return;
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

// Called with attributeLock held, after an evaluation of the rule. A rule that heard of a change of an input and did
// not read it may have given that input up. It is dropped only if it depends on the rule: the two would make each other
// stale for ever. Any other stays, as the rule may act on the change without reading.
void drop_given_up_inputs(StoredAttribute *rule) {
    auto &inputs = rule->inputs;
    inputs.erase(std::remove_if(inputs.begin(), inputs.end(), [rule](const auto &record) {
        auto [input, observer] = record;
        if (observer->explicitInput || observer->heard != rule->update || observer->handed == rule->update) return false;
        if (!depends_on(input, rule)) return false;
        auto **cursor = &input->observers;
        while (*cursor != observer) cursor = &(*cursor)->next;
        *cursor = observer->next;
        delete observer;
        return true;
    }), inputs.end());
}

// Called with attributeLock held. Calls `visit` for each attribute that a read of `attribute` records an input in: the
// dependencies on the way to its source, and the source.
template <class Visit> void for_each_input_locked(OAGAttribute attribute, const Visit &visit) {
    StoredAttribute *entry;
    for (;; attribute = parent_of_locked(attribute).first) {
        entry = findAttribute(attribute);
        if (entry != nullptr && entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
            for_each_input_locked(entry->dependency, visit);
        }
        if (parent_of_locked(attribute).first == OAGAttributeNil) break;
    }
    if (entry != nullptr) visit(entry);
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
                forget_input_locked(observer);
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
    StoredAttribute *before = resolve_locked(indirect->parent);
    std::unordered_set<StoredAttribute *> former;
    for_each_input_locked(indirect->parent, [&](StoredAttribute *entry) { former.insert(entry); });
    indirect->parent = source;
    if (before == nullptr) return;
    StoredAttribute *after = resolve_locked(source);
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
        forget_input_locked(observer);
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
            rule->needsEvaluation = true;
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
    if (updatingAttribute != OAGAttributeNil) return;
    pthread_mutex_lock(&attributeLock);
    const auto *entry = resolve_locked(attribute);
    const OAGGraphRef graph = entry != nullptr ? entry->graph : nullptr;
    pthread_mutex_unlock(&attributeLock);
    if (graph != nullptr && !graph->context.isInvalid()) graph->context.notify_invalidation(attribute);
}

OAGAttribute create_offset_attribute(OAGAttribute attribute, uint64_t offset, std::optional<uint64_t> size,
                                     OAGAttribute defaultSource = OAGAttributeNil) {
    pthread_mutex_lock(&attributeLock);
    if (findAttribute(attribute) == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        return OAGAttributeNil;
    }
    auto *entry = new StoredAttribute{0, nullptr, nullptr, false, 0,
                                      nullptr, nullptr, false, false, attribute, OAGAttributeNil, offset,
                                      0, nullptr, nullptr, nullptr, nullptr, defaultSource};
    entry->size = size.value_or(0);
    registerAttribute(entry);
    pthread_mutex_unlock(&attributeLock);
    return entry->id;
}
}

OAGAttribute OAGGraphCreateOffsetAttribute(OAGAttribute attribute, long offset) {
    return create_offset_attribute(attribute, offset, std::nullopt);
}

OAGAttribute OAGGraphCreateOffsetAttribute2(OAGAttribute attribute, long offset, uint64_t size) {
    return create_offset_attribute(attribute, offset, std::optional(size));
}

namespace {
OAGAttribute create_indirect_attribute(OAGAttribute attribute, std::optional<uint64_t> size) {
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
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraph == nullptr || entry->subgraphInvalid || (entry->flags & flags) == 0) continue;
        if (std::find(subgraphs.begin(), subgraphs.end(), entry->subgraph) == subgraphs.end()) continue;
        if (onlyDirty) {
            const bool isRule = entry->ruleIndex != 0 && entry->body != nullptr;
            if (!isRule || entry->updating || (entry->evaluated && !entry->needsEvaluation)) continue;
        }
        result.push_back(entry->id);
    }
    pthread_mutex_unlock(&attributeLock);
    // The list is newest first; evaluate in creation order, as inputs are created before the rules that read them.
    std::reverse(result.begin(), result.end());
    return result;
}

// One pass over the attributes, however many subgraphs go.
void OAGAttributesInvalidateSubgraphs(const std::vector<OAGSubgraphRef> &subgraphs) {
    if (subgraphs.empty()) return;
    const std::unordered_set<OAGSubgraphRef> doomed(subgraphs.begin(), subgraphs.end());
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (doomed.count(entry->subgraph) != 0) entry->subgraphInvalid = true;
    }
    pthread_mutex_unlock(&attributeLock);
}

void OAGAttributesForgetSubgraph(OAGSubgraphRef subgraph) {
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraph != subgraph) continue;
        entry->subgraph = nullptr;
        entry->subgraphInvalid = true;
        entry->subgraphReleased = true;
    }
    pthread_mutex_unlock(&attributeLock);
}

// Called while the graph is released. Its attributes may outlive it and must not keep the pointer.
void OAGAttributesForgetGraph(OAGGraphRef graph) {
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->graph == graph) entry->graph = nullptr;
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
    const OAGAttributeInfo info = { entry->typeInfo, entry->body != nullptr ? entry->body : entry->storage };
    pthread_mutex_unlock(&attributeLock);
    return info;
}

void OAGGraphMutateAttribute(OAGAttribute attribute,
                            const OAGTypeID type,
                            bool invalidating,
                            const void (*function)(const void * _Nullable context OAG_SWIFT_CONTEXT, void *body) OAG_SWIFT_CC(swift),
                            const void * _Nullable context) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry == nullptr || entry->body == nullptr ||
        reinterpret_cast<OAGTypeID>(entry->bodyType) != type) {
        pthread_mutex_unlock(&attributeLock);
        return;
    }
    // The callback may access other attributes, so release the registry lock.
    pthread_mutex_unlock(&attributeLock);
    function(context, entry->body);
    if (invalidating) {
        pthread_mutex_lock(&attributeLock);
        TakenValue taken = invalidate_value_locked(entry);
        pthread_mutex_unlock(&attributeLock);
        taken.destroy();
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
    bool changed = false;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute1);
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

OAGAttribute OAGGraphCreateAttribute(long index, const void *body, const void * value) {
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
    OAGSubgraphRef subgraph = OAGSubgraphGetCurrent();
    OAGGraphRef graph = subgraph != nullptr ? OAGSubgraphGetGraph(subgraph) : nullptr;
    auto *entry = new StoredAttribute{0, type, storage, value != nullptr, isRule ? index : 0,
                                      bodyStorage, bodyType, false, isRule && bodyStorage != nullptr,
                                      OAGAttributeNil, OAGAttributeNil, 0,
                                      value != nullptr ? 1u : 0u, nullptr, subgraph, graph, nullptr};
    entry->external = isRule && (OAGSwiftRuleFlags(index) & OAGAttributeTypeFlagsExternal) != 0;
    // Its value comes from outside: only a read without a value, or an invalidation, runs its body.
    if (entry->external) {
        entry->needsEvaluation = false;
        entry->evaluated = true;
    }
    pthread_mutex_lock(&attributeLock);
    registerAttribute(entry);
    pthread_mutex_unlock(&attributeLock);
    return entry->id;
}

namespace {
// Who a read without another recorder is for: the rule being updated, unless OAGGraphClearUpdate hid it.
OAGAttribute current_reader() {
    return OAG::Graph::updates_are_hidden() ? OAGAttributeNil : updatingAttribute;
}

OAGValue get_value(OAGAttribute attribute, OAGAttribute readAs, OAGAttribute recorder, OAGValueOptions options,
                   OAGTypeID type);

// Called with attributeLock held. Whether `entry` still depends on what the record stands for. The value of an attribute
// in an invalidated subgraph counts only for a rule that read it in its latest evaluation.
bool is_live_input(const StoredAttribute *entry, const StoredAttribute *input, const ObservedGeneration *observer) {
    return input != entry && (!input->subgraphInvalid || observer->explicitInput || observer->handed == entry->update);
}

// Called with attributeLock held, which it gives up in between, for a rule that is marked as updating. Brings the inputs
// of the rule up to date and tells whether one of them is not the one that the latest evaluation used.
bool used_inputs_changed(StoredAttribute *entry) {
    struct Stale {
        StoredAttribute *input;
        uint64_t used;
    };
    std::vector<Stale> stale;
    for (const auto &[input, observer] : entry->inputs) {
        if (!is_live_input(entry, input, observer)) continue;
        // An input that lost its value gives the rule nothing to compare.
        if (input->generation != observer->used || !input->hasValue) return true;
        if (!is_stale_locked(input)) continue;
        if (input->subgraphInvalid) return true;
        stale.push_back({input, observer->used});
    }
    // In the order in which the rule first read them, up to the first change: the rule may not read the others again.
    for (const auto &[input, used] : stale) {
        pthread_mutex_unlock(&attributeLock);
        get_value(input->id, input->id, OAGAttributeNil, 0, reinterpret_cast<OAGTypeID>(input->type));
        pthread_mutex_lock(&attributeLock);
        if (input->generation != used || !input->hasValue) return true;
    }
    // What ran just now can have changed another input or made one stale again. It did not mark the rule, which is updating.
    return !stale.empty() && std::any_of(entry->inputs.begin(), entry->inputs.end(), [entry](const auto &record) {
        const auto &[input, observer] = record;
        return is_live_input(entry, input, observer) &&
            (input->generation != observer->used || !input->hasValue || is_stale_locked(input));
    });
}

// Reads `attribute` and records it as the input `readAs` of `recorder`; a nil recorder records nothing.
OAGValue get_value(OAGAttribute attribute, OAGAttribute readAs, OAGAttribute recorder, OAGValueOptions options,
                   OAGTypeID type) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    // An indirect attribute with a dependency (OAGGraphSetIndirectDependency, as AnyGesture and AnyView set) is read
    // after the dependency is evaluated: the dependency's rule attaches the child outputs as the attribute's source.
    // Without this the attribute keeps its default source, and an AnyGesture never instantiates its gesture.
    if (entry != nullptr && entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
        const OAGAttribute dependency = entry->dependency;
        auto *dependencyEntry = findAttribute(dependency);
        const OAGTypeID dependencyType = dependencyEntry != nullptr ? reinterpret_cast<OAGTypeID>(dependencyEntry->type) : nullptr;
        pthread_mutex_unlock(&attributeLock);
        get_value(dependency, readAs, recorder, options, dependencyType);
        pthread_mutex_lock(&attributeLock);
        entry = findAttribute(attribute);
    }
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    const uint64_t offset = entry != nullptr ? entry->offset : 0;
    if (parent != OAGAttributeNil) {
        auto *parentEntry = findAttribute(parent);
        const OAGTypeID parentType = parentEntry != nullptr ? reinterpret_cast<OAGTypeID>(parentEntry->type) : nullptr;
        pthread_mutex_unlock(&attributeLock);
        const OAGValue base = get_value(parent, readAs, recorder, options, parentType);
        return {base.value != nullptr ? static_cast<const char *>(base.value) + offset : nullptr, base.flags};
    }
    bool needsUpdate = entry != nullptr && is_stale_locked(entry);
    if (needsUpdate && entry->hasValue && entry->onlyMarked) {
        // It is updating while its inputs are, so that one that reads it gets the present value.
        entry->updating = true;
        needsUpdate = used_inputs_changed(entry) || !entry->hasValue;
        entry->updating = false;
        if (!needsUpdate) entry->needsEvaluation = entry->onlyMarked = false;
    }
    const bool wasStale = needsUpdate && entry->hasValue;
    if (needsUpdate) {
        entry->updating = true;
        entry->onlyMarked = false;
        entry->previousUpdate = entry->update;
        entry->update = ++updateCount;
        entry->needsEvaluation = false;
        // What the run does not read changes nothing until it changes again, also while the rule runs. A read records
        // what it hands out.
        for (const auto &[input, observer] : entry->inputs) observer->used = input->generation;
    }
    pthread_mutex_unlock(&attributeLock);
    if (needsUpdate) {
        const OAGAttribute previous = updatingAttribute;
        const bool previousWasStale = updatingAttributeWasStale;
        updatingAttribute = attribute;
        updatingAttributeWasStale = wasStale;
        {
            const OAG::Graph::UpdateScope scope;
            OAGSwiftUpdateRule(entry->ruleIndex, entry->body, attribute);
        }
        updatingAttribute = previous;
        updatingAttributeWasStale = previousWasStale;
        pthread_mutex_lock(&attributeLock);
        entry->updating = false;
        entry->evaluated = true;
        drop_given_up_inputs(entry);
        pthread_mutex_unlock(&attributeLock);
    }
    pthread_mutex_lock(&attributeLock);
    entry = findAttribute(attribute);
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
                if (owner->updating || recorder == updatingAttribute) observer->readItself = owner->update;
            }
        }
    } else if (value != nullptr && recorder != attribute) {
        if (auto *owner = findAttribute(recorder); owner != nullptr) {
            const size_t records = owner->inputs.size();
            auto *observer = findOrAddObserver(entry, owner, readAs);
            const bool isNew = owner->inputs.size() != records;
            const bool isFirst = std::exchange(observer->handed, owner->update) != owner->update;
            // Whoever is lent a value later than the first one may differ from the one that has the first. An idle owner
            // that had the record did not run with this value: a change since its run has to stay one.
            if (isFirst && (owner->updating || isNew)) observer->used = entry->generation;
            // A recorder that is not running has not seen the value: its next evaluation must still find it changed.
            // One running on another thread counts as running here.
            if (owner->updating || recorder == updatingAttribute) {
                observer->readItself = owner->update;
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

const OAGValue OAGGraphGetValue(OAGAttribute attribute, OAGValueOptions options, OAGTypeID type) {
    return get_value(attribute, attribute, current_reader(), options, type);
}

bool OAGGraphSetValue(OAGAttribute attribute, const void *value, OAGTypeID type) {
    value = address_of_value(value, reinterpret_cast<const OAG::swift::metadata *>(type));
    if (value == nullptr) return false;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const bool isPart = entry != nullptr && entry->parent != OAGAttributeNil;
    if (isPart) {
        // Evaluates the source, which has to have a value for a part of it to be set. Setting is not reading: a rule
        // that sets a part does not depend on it.
        pthread_mutex_unlock(&attributeLock);
        if (get_value(attribute, attribute, OAGAttributeNil, 0, type).value == nullptr) return false;
        pthread_mutex_lock(&attributeLock);
    }
    ValuePlace place = find_value_place(attribute);
    auto *owner = place.owner;
    if (owner == nullptr || (isPart ? !owner->hasValue : reinterpret_cast<OAGTypeID>(owner->type) != type)) {
        pthread_mutex_unlock(&attributeLock);
        return false;
    }
    // Not an assignment from elsewhere, which marks every observer.
    const bool stored = updatingAttribute == attribute;
    if (owner->hasValue && value == place.address) {
        ++owner->generation;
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
    ++owner->generation;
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

const OAGValue OAGGraphGetInputValue(OAGAttribute attribute, OAGAttribute inputAttribute, OAGValueOptions options, const OAGTypeID type) {
    return get_value(inputAttribute, inputAttribute, attribute, options, type);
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
    if (entry != nullptr) {
        if (is_stale_locked(entry)) state |= OAGValueStateDirty;
        if (entry->updating) state |= OAGValueStateUpdating;
        if (entry->hasValue) state |= OAGValueStateValueExists;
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
    auto *entry = findAttribute(attribute);
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    if (parent != OAGAttributeNil) {
        pthread_mutex_unlock(&attributeLock);
        return OAGGraphHasValue(parent);
    }
    const bool hasValue = entry != nullptr && entry->hasValue;
    pthread_mutex_unlock(&attributeLock);
    return hasValue;
}

void OAGGraphUpdateValue(OAGAttribute attribute) {
    // A read that records no input and hands no value out.
    get_value(attribute, attribute, OAGAttributeNil, 0, nullptr);
}

// GUESS: nothing here can fetch a value in the background, so it is computed at once.
void OAGGraphPrefetchValue(OAGAttribute attribute) {
    OAGGraphUpdateValue(attribute);
}

void OAGGraphInvalidateValue(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    // An offset or indirect attribute has no value of its own.
    auto *entry = resolve_locked(attribute);
    if (entry == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        return;
    }
    const OAGAttribute invalidated = entry->id;
    TakenValue taken = invalidate_value_locked(entry);
    pthread_mutex_unlock(&attributeLock);
    taken.destroy();
    notify_invalidation(invalidated);
}

void OAGGraphVerifyType(OAGAttribute attribute, OAGTypeID type) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    // An indirect attribute has the type of its source.
    while (entry != nullptr && entry->defaultSource != OAGAttributeNil) entry = findAttribute(entry->parent);
    // GUESS: an offset attribute records no type, so it passes with any.
    const bool matches = entry != nullptr &&
        (entry->parent != OAGAttributeNil || reinterpret_cast<OAGTypeID>(entry->type) == type);
    pthread_mutex_unlock(&attributeLock);
    if (!matches) OAG::precondition_failure("attribute %u has another type", static_cast<uint32_t>(attribute));
}

OAGGraphRef OAGGraphGetAttributeGraph(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGGraphRef graph = entry != nullptr ? entry->graph : nullptr;
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return graph != nullptr || parent == OAGAttributeNil ? graph : OAGGraphGetAttributeGraph(parent);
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
    // An attribute whose subgraph was released has none, rather than the subgraph of the attribute it belongs to.
    const OAGAttribute parent = entry != nullptr && !entry->subgraphReleased ? entry->parent : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return subgraph != nullptr || parent == OAGAttributeNil ? subgraph : OAGGraphGetAttributeSubgraph2(parent);
}

const void * OAGGraphReadCachedAttribute(long hashValue, OAGTypeID bodyType, const void *bodyPointer, OAGTypeID valueType, OAGCachedValueOptions options, OAGAttribute attribute, bool unknown) {
    // TODO
    return nullptr;
}

const void * _Nullable OAGGraphReadCachedAttributeIfExists(long hashValue, OAGTypeID bodyType, const void *bodyPointer, OAGTypeID valueType, OAGCachedValueOptions options, OAGAttribute attribute, bool unknown) {
    // TODO
    return nullptr;
}

void OAGGraphWithUpdate(
    OAGAttribute attribute,
    void (* callback)(const void *context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
    const void *context
) {
    // TODO
    callback(context);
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
        stale.emplace_back(entry->id, reinterpret_cast<OAGTypeID>(entry->type));
    }
    pthread_mutex_unlock(&attributeLock);
    // A stale input is brought up to date first, without counting as read. That may invalidate other inputs, and may
    // move records to another source, so they are collected again afterwards.
    for (const auto &[id, type] : stale) {
        get_value(id, id, OAGAttributeNil, 0, type);
    }
    bool changed = false;
    pthread_mutex_lock(&attributeLock);
    // Entries are never freed.
    for (const auto &[entry, observer] : inputs_locked(owner, excluded_inputs, count)) {
        if (observer->handed != owner->update) observer->used = entry->generation;
        if (observer->known.observe(entry->generation, owner->update)) {
            observer->heard = owner->update;
            changed = true;
        }
    }
    pthread_mutex_unlock(&attributeLock);
    return changed;
}
