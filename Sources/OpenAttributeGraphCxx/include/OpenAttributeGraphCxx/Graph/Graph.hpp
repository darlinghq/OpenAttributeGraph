//
//  Graph.hpp
//  OpenAttributeGraphCxx


#ifndef Graph_hpp
#define Graph_hpp

#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraph/OAGBase.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraph/OAGUniqueID.h>
#include <OpenAttributeGraph/Private/CFRuntime.h>
#include <OpenAttributeGraphCxx/Data/ClosureFunction.hpp>
#include <atomic>
#include <vector>

OAG_ASSUME_NONNULL_BEGIN

#if OAG_OBJC_FOUNDATION
@class NSDictionary;
#endif /* OAG_OBJC_FOUNDATION */

namespace OAG {
// The invalidated attributes of one graph that wait to be destroyed. Guarded by the attribute lock. Graphs are never
// freed, so a use may hold it after the graph is released.
struct DestructionQueue {
    // Threads that have used the graph in a use that has not ended yet.
    uint32_t holds = 0;
    bool pending = false;
    // One thread is destroying, or has passed it to a main thread handler.
    bool destroying = false;
    bool handingOver = false;
    // Records of subgraph trees that go with the attributes, and the graph whose deferral keeps them.
    std::vector<uint64_t> trees;
    const class Graph * _Nullable graph = nullptr;
};

class Graph final {
public:
    class Context final {
    private:
        friend class Graph;
        Graph * _Nullable _graph;
        const void * _Nullable _context;
        OAGUniqueID _id;
        ClosureFunction<void, OAGAttribute> _invalidation_callback;
        ClosureFunction<void> _update_callback;
        // An update was asked for and no transaction of the graph has started since.
        std::atomic<uint64_t> _needsUpdate;
        // In mach time; UINT64_MAX is none.
        std::atomic<uint64_t> _deadline;
        bool _isInvalid;
        // Set once, when invalidation or release starts.
        bool _isClosing;
    public:
        static Context &from_cf(OAGGraphRef graph) OAG_NOEXCEPT;
        Context(Graph &graph) OAG_NOEXCEPT;
        ~Context() OAG_NOEXCEPT;
        
        const bool thread_is_updating() const OAG_NOEXCEPT;

        OAGUniqueID get_id() const OAG_NOEXCEPT {
            return _id;
        }

        void set_needs_update() OAG_NOEXCEPT;

        bool needs_update() const OAG_NOEXCEPT {
            return _needsUpdate != 0;
        }

        uint64_t get_deadline() const OAG_NOEXCEPT {
            return _deadline;
        }

        void set_deadline(uint64_t deadline) OAG_NOEXCEPT {
            _deadline = deadline;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        const bool has_graph() const OAG_NOEXCEPT {
            return _graph != nullptr;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        const Graph &get_graph() const OAG_NOEXCEPT {
            return *_graph;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        Graph &get_graph() OAG_NOEXCEPT {
            return *_graph;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        const void * _Nullable get_context() const OAG_NOEXCEPT {
            return _context;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        void set_context(const void * _Nullable context) OAG_NOEXCEPT {
            _context = context;
        }
        
        void set_invalidation_callback(ClosureFunction<void, OAGAttribute> invalidation_callback) OAG_NOEXCEPT;
        
        void set_update_callback(ClosureFunction<void> update_callback) OAG_NOEXCEPT;

        OAG_INLINE
        void notify_invalidation(OAGAttribute attribute) const OAG_NOEXCEPT {
            if (_invalidation_callback) _invalidation_callback(attribute);
        }
        
        OAG_INLINE OAG_CONSTEXPR
        const bool isInvalid() const OAG_NOEXCEPT {
            return _isInvalid;
        }
        
        OAG_INLINE OAG_CONSTEXPR
        void setInvalid(bool invalid) OAG_NOEXCEPT {
            _isInvalid = invalid;
        }

        bool is_closing() const OAG_NOEXCEPT {
            return _isClosing;
        }

        void set_closing() OAG_NOEXCEPT;
    };
    #if OAG_TARGET_CPU_WASM32
    static_assert(sizeof(Context) == 0x38);
    #else
    static_assert(sizeof(Context) == 0x50);
    #endif
private:
    static pthread_key_t _current_update_key;
    // The contexts that share this graph.
    std::vector<Context *> _contexts;
public:
    // A rule evaluation, subgraph update or update callback on this thread, linked to the outer one.
    // OAGGraphClearUpdate sets the low bit of the thread's pointer to hide them from reads; they still count as updating.
    class UpdateScope final {
    public:
        // `ref` is null once released. With `counts` false, the scope starts no transaction. `keep` is what the caller
        // reads, which an update callback may invalidate.
        UpdateScope(Graph * _Nullable graph, OAGGraphRef _Nullable ref, bool counts = true,
                    OAGAttribute keep = OAGAttributeNil) OAG_NOEXCEPT;
        ~UpdateScope() OAG_NOEXCEPT;
        UpdateScope(const UpdateScope &) = delete;
        UpdateScope &operator=(const UpdateScope &) = delete;
        // Set for a rule run: a cancel inside is its own. A callback or a transaction passes it to the run around it.
        bool catches_cancel = false;
        bool cancelled = false;
        // The rule that the scope runs, nil for any other scope.
        OAGAttribute rule = OAGAttributeNil;
    private:
        friend class Graph;
        const Graph * _Nullable _graph;
        const Context * _Nullable _context;
        void * _Nullable _previous;
    };

    const OAGUniqueID id = OAGMakeUniqueID();
    std::atomic<uint64_t> nodes{0};
    std::atomic<uint64_t> createdNodes{0};
    std::atomic<uint64_t> subgraphs{0};
    std::atomic<uint64_t> createdSubgraphs{0};
    // Rule reads and subgraph updates with something to do, on a thread that was not already updating the graph.
    std::atomic<uint64_t> transactions{0};
    std::atomic<uint64_t> updates{0};
    std::atomic<uint64_t> changes{0};
    std::atomic<uint64_t> mainThreadUpdates{0};
    // True while a context of this graph needs an update.
    std::atomic<bool> needsUpdate{false};
    // Only used by the attributes, under their lock.
    bool deferringSubgraphInvalidation = false;
    // The number of the latest such deferral.
    uint64_t deferrals = 0;
    DestructionQueue destruction;

    bool has_contexts() const OAG_NOEXCEPT;
    // One that is not being invalidated or released.
    bool has_open_contexts() const OAG_NOEXCEPT;
    uint64_t earliest_deadline() const OAG_NOEXCEPT;
    // False outside an update.
    static bool deadline_passed() OAG_NOEXCEPT;
    // What a cancel on this thread sets: the flag of the innermost rule run, else of the innermost update. Null outside.
    static bool * _Nullable cancel_flag() OAG_NOEXCEPT;
    // The graphs that have a context, newest first (GraphContext.cpp).
    static std::vector<const Graph *> live_graphs();
    // The rules that this thread is running, innermost first, hidden ones too.
    static std::vector<OAGAttribute> running_rules();

    #if OAG_OBJC_FOUNDATION
    static CFTypeRef description(const Graph * _Nullable graph, NSDictionary* dic);
    #endif /* OAG_OBJC_FOUNDATION */
    
    // MARK: - pthread related
    
    static void make_keys() OAG_NOEXCEPT;

    // Runs the update callbacks of the contexts that asked for an update, under a use that keeps `keep`.
    void deliver_needs_update(OAGAttribute keep) OAG_NOEXCEPT;

    OAG_INLINE
    const static pthread_key_t& current_key() OAG_NOEXCEPT {
        make_keys();
        return _current_update_key;
    }

    // True while OAGGraphClearUpdate hides the innermost update of this thread.
    static bool updates_are_hidden() OAG_NOEXCEPT;
    
    Graph() OAG_NOEXCEPT;
    
    const void value_mark_all() const OAG_NOEXCEPT;
    
    static void trace_assertion_failure(bool, const char *, ...) OAG_NOEXCEPT;

    static void all_start_profiling(uint32_t) OAG_NOEXCEPT;
    static void all_stop_profiling() OAG_NOEXCEPT;
    void start_profiling(uint32_t) OAG_NOEXCEPT;
    void stop_profiling() OAG_NOEXCEPT;

    #if OAG_OBJC_FOUNDATION
    static void write_to_file(const Graph * _Nullable, const char * _Nullable, uint8_t) OAG_NOEXCEPT;
    #endif

    const bool thread_is_updating() const OAG_NOEXCEPT;
    const bool is_context_updating(const OAG::Graph::Context&) const OAG_NOEXCEPT;
}; /* Graph */
} /* OAG */

struct OAGGraphStorage {
    CFRuntimeBase base;
    OAG::Graph::Context context;
};

struct OAGGraphContextStorage {
    OAG::Graph::Context context;
};

OAG_ASSUME_NONNULL_END

#endif /* Graph_hpp */
