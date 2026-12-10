import ael
import ael.impl
import ael.ref
import ext

ael.Component("keyspace") {
    runtime = "in_process_c_module"
    title = "Keyspace, robj lifecycle, expiration, eviction, lazyfree, and defrag (keyspace)"
    statement = "Manages Redis databases, generic key commands, reference-counted robj encoding and LRU/LFU tracking, lazy and active TTL expiration, maxmemory eviction pools, BIO-backed lazy deallocation, active jemalloc defragmentation, and keyspace notifications."
    implements = [ref.interface("keyspace_db_api")]
    consumes = [ref.interface("bio_job_queue_api"), ref.interface("zmalloc_allocator_api"), ref.interface("dict_and_sds_api")]
    satisfies = [ref.requirement("bounded_memory_keyspace_management")]
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("maxmemory_and_client_buffer_bounds_enforced")
        ref.invariant("robj_refcount_and_cow_lru_safety")
        ref.invariant("replica_expiry_master_driven_unless_writable")
        ref.invariant("eviction_bounded_and_replica_safe")
        ref.invariant("active_defrag_paused_during_fork")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Accesses server.db arrays, maxmemory config, and propagation hooks via server.h."
        }
        ael.Use(ref.component("platform")) {
            via = [ref.interface("zmalloc_allocator_api")]
            purpose = "Uses atomicvar.h for lazyfree pending object counters and zmalloc/zmalloc_no_tcache for memory accounting and active defrag."
        }
        ael.Use(ref.component("containers")) {
            via = [ref.interface("dict_and_sds_api")]
            purpose = "Stores keyspace entries, TTLs, and writable-replica shadow sets in dict/sds/rax/quicklist containers."
        }
        ael.Use(ref.component("bio")) {
            via = [ref.interface("bio_job_queue_api")]
            purpose = "Offloads large object, database, and cluster slot frees to BIO_LAZY_FREE and awaits completion during eviction."
        }
        ael.Use(ref.component("cluster")) {
            purpose = "Maintains slot-to-key radix trees during key mutations, defragmentation, and slot flushing via cluster.h."
        }
        ael.Use(ref.component("scripting")) {
            purpose = "Clears and inspects Redis Functions state during FLUSHALL/MEMORY USAGE and respects script eviction state via functions.h and script.h."
        }
        ael.Use(ref.component("observability")) {
            purpose = "Samples latency events for key expiration, eviction, and active defrag cycles via latency.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Keyspace management never depends on standalone client CLI tools."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Keyspace management never depends on offline simulation utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Keyspace management never depends on external sample modules."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Keyspace storage and eviction stay independent of Sentinel monitoring."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Runtime keyspace operations never invoke offline RDB verification."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Runtime keyspace operations never invoke offline AOF repair."
        }
    ]
}

ael.Interface("keyspace_db_api") {
    mechanism = "api"
    compatibility = "internal server C API declared in server.h and implemented across db.c, object.c, expire.c, evict.c, lazyfree.c, defrag.c, notify.c"
    title = "Database keyspace, object lifecycle, expiration, eviction, and defrag API"
    statement = "Exposes lookupKey/setKey/dbDelete, robj refcount/encoding management, active/lazy TTL expiration, performEvictions, BIO lazyfree offload, incremental jemalloc defrag, and keyspace event dispatch."
    preserves = [
        ref.invariant("robj_refcount_and_cow_lru_safety")
        ref.invariant("replica_expiry_master_driven_unless_writable")
        ref.invariant("eviction_bounded_and_replica_safe")
    ]
}

ext.RedisConfig(ref.component("keyspace"), "maxmemory") {
    config_name = "maxmemory"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "0"
    title = "Keyspace memory cap in bytes (maxmemory)"
    statement = "Sets the maximum logical memory (excluding replica output buffers and AOF buffers) before performEvictions reclaims keys or rejects CMD_DENYOOM writes with OOM; 0 disables the cap."
}

ext.RedisConfig(ref.component("keyspace"), "maxmemory_policy") {
    config_name = "maxmemory-policy"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    values = [
        "noeviction"
        "volatile-lru"
        "volatile-lfu"
        "volatile-random"
        "volatile-ttl"
        "allkeys-lru"
        "allkeys-lfu"
        "allkeys-random"
    ]
    default = "noeviction"
    title = "Key eviction policy under maxmemory (maxmemory-policy)"
    statement = "Selects whether breaching maxmemory rejects writes (noeviction) or evicts keys from db->dict (allkeys-*) or db->expires (volatile-*) by sampled LRU, LFU, shortest TTL, or random selection."
}

ext.RedisConfig(ref.component("keyspace"), "replica_ignore_maxmemory") {
    config_name = "replica-ignore-maxmemory"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "Disable local eviction on replicas (replica-ignore-maxmemory)"
    statement = "When yes, replicas skip performEvictions so primary-replicated DELs remain the sole eviction authority and replica datasets never diverge from their primary."
}

ext.RedisConfig(ref.component("keyspace"), "lazyfree_lazy_eviction") {
    config_name = "lazyfree-lazy-eviction"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
    title = "Asynchronous BIO reclamation on maxmemory eviction (lazyfree-lazy-eviction)"
    statement = "When yes, performEvictions calls dbAsyncDelete to offload large evicted values to BIO_LAZY_FREE instead of synchronously freeing them on the main thread."
}

ext.RedisConfig(ref.component("keyspace"), "active_expire_effort") {
    config_name = "active-expire-effort"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "1"
    title = "Active TTL expiration aggressiveness (active-expire-effort)"
    statement = "Integer 1..10 scaling activeExpireCycle keys-per-loop, fast/slow CPU time budgets, and acceptable stale-key percentage (10% down to 1%)."
}

ext.RedisConfig(ref.component("keyspace"), "activedefrag") {
    config_name = "activedefrag"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
    title = "Enable incremental jemalloc active defragmentation (activedefrag)"
    statement = "Enables serverCron incremental activeDefragCycle scanning and je_get_defrag_hint() + zmalloc_no_tcache() pointer relocation when built with vendored jemalloc."
}

ext.RedisConfig(ref.component("keyspace"), "notify_keyspace_events") {
    config_name = "notify-keyspace-events"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = ""
    title = "Pub/Sub keyspace and keyevent notification flags (notify-keyspace-events)"
    statement = "Bitmask string selecting which mutation, expiry, eviction, and keymiss events publish to __keyspace@<db>__:* and __keyevent@<db>__:* Pub/Sub channels (module subscribers always receive callbacks)."
}

ael.Invariant("robj_refcount_and_cow_lru_safety") {
    category = "safety"
    title = "robj refcounts protect shared/static lifetimes and active forks suppress LRU/LFU writes"
    statement = "incrRefCount and decrRefCount leave OBJ_SHARED_REFCOUNT untouched and panic on OBJ_STATIC_REFCOUNT retention or refcount <= 0; lookupKey skips robj->lru/LFU updates whenever hasActiveChildProcess() is true so read traffic does not trigger copy-on-write page faults."
    scope = [ref.component("keyspace")]
    assumes = [ref.assumption("fork_copy_on_write_semantics")]
}

ael.Invariant("replica_expiry_master_driven_unless_writable") {
    category = "consistency"
    title = "Replicas defer TTL deletions to primary DELs except on writable-replica local mutations"
    statement = "On replicas, expireIfNeeded never deletes expired keys during read commands or master-replicated commands (hiding logically expired keys from client reads) and deletes locally only for LOOKUP_WRITE or keys created locally and tracked in slaveKeysWithExpire; activeExpireCycle and expireIfNeeded also suspend expiration while clients are paused."
    scope = [ref.component("keyspace")]
}

ael.Invariant("eviction_bounded_and_replica_safe") {
    category = "safety"
    title = "Eviction honors safety guards, tenacity time budgets, and BIO lazyfree drain before OOM"
    statement = "performEvictions skips eviction during loading, timed-out scripts, client pause, pending propagation, or replicas with replica-ignore-maxmemory=yes; otherwise it bounds each call by maxmemory-eviction-tenacity (continuing via evictionTimeProc), briefly awaits pending BIO_LAZY_FREE jobs before failing, and returns EVICT_FAIL when policy is noeviction or no evictable keys remain."
    scope = [ref.component("keyspace")]
}

ael.Invariant("active_defrag_paused_during_fork") {
    category = "safety"
    title = "Active jemalloc defragmentation suspends immediately while any fork child runs"
    statement = "When activedefrag=yes, activeDefragCycle checks hasActiveChildProcess() before scanning or relocating allocations via je_get_defrag_hint() + zmalloc_no_tcache() so defragmentation never dirties copy-on-write pages during BGSAVE or BGREWRITEAOF."
    scope = [ref.component("keyspace")]
    when = [ael.ConfigGate { config = ref.component("keyspace").config("activedefrag"), any_of = ["yes"] }]
    assumes = [ref.assumption("jemalloc_frag_hint_for_defrag"), ref.assumption("fork_copy_on_write_semantics")]
}

ext.RedisState(ref.component("keyspace"), "db_keyspace_tables") {
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "evictable_keyspace"
    cow_impact = "high_write_amplification"
    fork_isolation_note = "lookupKey suppresses robj LRU/LFU field writes whenever hasActiveChildProcess() is true, dictDisableResize() raises the dict expansion threshold to 5x, and activeDefragCycle pauses completely while a BGSAVE/BGREWRITEAOF child runs so server.db[i].dict and server.db[i].expires avoid COW amplification."
    consistency = "linearizable on single-threaded main loop"
    title = "Per-database keyspace and expiration dictionaries (server.db[i].dict, expires)"
    statement = "Authoritative array of per-DB hash tables mapping SDS keys to reference-counted robj values and millisecond Unix expiration timestamps, plus defrag_later queues."
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("robj_refcount_and_cow_lru_safety")
        ref.invariant("replica_expiry_master_driven_unless_writable")
    ]
}

ext.RedisState(ref.component("keyspace"), "slave_expire_shadow") {
    form = "cache"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    derived_from = ref.component("keyspace").state("db_keyspace_tables")
    invalidation = "Entries are pruned incrementally by expireSlaveKeys() as DB bitmap bits expire or disappear, and flushed entirely by flushSlaveKeysWithExpireList() on DB flush or full resync."
    title = "Writable-replica local expiration shadow table (slaveKeysWithExpire)"
    statement = "Lazily allocated dict mapping SDS key names to a 64-bit DB-ID bitmap for keys given TTLs directly on a writable replica so expireSlaveKeys() can reclaim them independently of the primary."
    preserves = [ref.invariant("replica_expiry_master_driven_unless_writable")]
}

ext.RedisState(ref.component("keyspace"), "eviction_cycle_state") {
    form = "pool"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    phases = ["within_limit", "evicting_async", "oom_exhausted"]
    transitions = [
        ael.Transition {
            from = "within_limit"
            to = "evicting_async"
            via = [ref.component("keyspace").operation("perform_evictions")]
            condition = "used memory exceeded maxmemory and eviction_time_limit_us expired; evictionTimeProc scheduled"
        }
        ael.Transition {
            from = "evicting_async"
            to = "within_limit"
            via = [ref.component("keyspace").operation("perform_evictions")]
            condition = "getMaxmemoryState returned C_OK after freeing sufficient memory (EVICT_OK)"
        }
        ael.Transition {
            from = "within_limit"
            to = "oom_exhausted"
            via = [ref.component("keyspace").operation("perform_evictions")]
            condition = "over maxmemory under noeviction or no evictable keys left even after brief BIO_LAZY_FREE wait (EVICT_FAIL)"
        }
        ael.Transition {
            from = "evicting_async"
            to = "oom_exhausted"
            via = [ref.component("keyspace").operation("perform_evictions")]
            condition = "background evictionTimeProc exhausted evictable keys while still over maxmemory (EVICT_FAIL)"
        }
        ael.Transition {
            from = "oom_exhausted"
            to = "within_limit"
            via = [ref.component("keyspace").operation("perform_evictions")]
            condition = "memory dropped below maxmemory via DEL, expiration, BIO lazyfree completion, or CONFIG SET maxmemory"
        }
    ]
    title = "Eviction candidate pool and timer state (EvictionPoolLRU, isEvictionProcRunning)"
    statement = "Holds the 16-slot sorted eviction candidate pool populated across DBs and tracks whether an incremental evictionTimeProc timer is active."
    preserves = [ref.invariant("eviction_bounded_and_replica_safe")]
}

ext.RedisState(ref.component("keyspace"), "lazyfree_pending_counters") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    title = "Atomic BIO lazyfree pending and reclaimed counters (lazyfree_objects, lazyfreed_objects)"
    statement = "Lock-free atomic counters incremented by the main thread on BIO_LAZY_FREE submission and updated by the BIO worker as deferred object/DB/index frees complete."
}

ext.RedisOp(ref.component("keyspace"), "lookup_and_lazy_expire") {
    interface = ref.interface("keyspace_db_api")
    exec_context = "main_thread"
    title = "Look up key, enforce lazy TTL expiration, and update LRU/LFU safely"
    statement = "Finds a key in db->dict, invokes expireIfNeeded (deleting and propagating expired keys on primaries or writable-replica LOOKUP_WRITE while only hiding expired keys on replica reads), updates robj LRU/LFU only when no fork child is active and LOOKUP_NOTOUCH is unset, and fires keymiss notifications."
    reads = [ref.component("keyspace").state("db_keyspace_tables")]
    writes = [ref.component("keyspace").state("db_keyspace_tables")]
    effects = { forbids = ["io", "blocking"] }
    pre = ["LOOKUP_WRITE is passed only for CMD_WRITE or CMD_MODULE commands (asserted in lookupKey)."]
    preserves = [
        ref.invariant("robj_refcount_and_cow_lru_safety")
        ref.invariant("replica_expiry_master_driven_unless_writable")
    ]
}

ext.RedisOp(ref.component("keyspace"), "manage_robj_lifecycle") {
    interface = ref.interface("keyspace_db_api")
    exec_context = "main_or_fork_child"
    cow_safe = True
    title = "Create, refcount, dismiss, and destroy typed robj values"
    statement = "Allocates robj values (packing <= 44-byte strings into single-chunk 64-byte EMBSTR allocations and reusing immutable shared small integers), updates reference counts safely, frees type-specific encodings when refcount hits 1, and dismisses cold pages via MADV_DONTNEED in fork children."
    calls = [
        ref.component("platform").operation("alloc_tracked")
        ref.component("platform").operation("free_tracked")
    ]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    preserves = [ref.invariant("robj_refcount_and_cow_lru_safety")]
}

ext.RedisOp(ref.component("keyspace"), "active_expire_cycle") {
    interface = ref.interface("keyspace_db_api")
    exec_context = "main_thread"
    title = "Sweep expired keys incrementally on primary and writable-replica shadow tables"
    statement = "Runs time-bounded slow (serverCron) and fast (beforeSleep) probabilistic bucket sweeps over db->expires scaled by active-expire-effort, propagating synthesized DELs outside MULTI, and runs expireSlaveKeys() over slaveKeysWithExpire for writable replicas."
    reads = [
        ref.component("keyspace").state("db_keyspace_tables")
        ref.component("keyspace").state("slave_expire_shadow")
    ]
    writes = [
        ref.component("keyspace").state("db_keyspace_tables")
        ref.component("keyspace").state("slave_expire_shadow")
    ]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    pre = ["server.also_propagate.numops == 0 before entering cron sweep; returns immediately while clients are paused."]
    preserves = [ref.invariant("replica_expiry_master_driven_unless_writable")]
}

ext.RedisOp(ref.component("keyspace"), "perform_evictions") {
    interface = ref.interface("keyspace_db_api")
    exec_context = "main_thread"
    title = "Enforce maxmemory via sampled eviction pools and tenacity-bounded loops"
    statement = "Evaluates getMaxmemoryState (excluding replica output and AOF buffers), populates the 16-entry EvictionPoolLRU or random samples across DBs, deletes keys synchronously or via dbAsyncDelete, emits evicted notifications and propagates DELs, schedules evictionTimeProc if tenacity expires, and briefly awaits BIO_LAZY_FREE before returning EVICT_FAIL."
    calls = [ref.component("keyspace").operation("free_obj_async")]
    reads = [
        ref.component("keyspace").state("db_keyspace_tables")
        ref.component("keyspace").state("eviction_cycle_state")
    ]
    writes = [
        ref.component("keyspace").state("db_keyspace_tables")
        ref.component("keyspace").state("eviction_cycle_state")
    ]
    effects = ["allocates", "blocking"]
    errors = {
        EVICT_FAIL = "Over maxmemory under noeviction or no evictable keys remain; caller rejects CMD_DENYOOM write commands with OOM."
        EVICT_RUNNING = "Still over maxmemory when eviction_time_limit_us expired; incremental evictionTimeProc continues freeing."
    }
    preserves = [
        ref.invariant("maxmemory_and_client_buffer_bounds_enforced")
        ref.invariant("eviction_bounded_and_replica_safe")
    ]
}

ext.RedisOp(ref.component("keyspace"), "free_obj_async") {
    interface = ref.interface("keyspace_db_api")
    exec_context = "main_thread"
    handoff_to = "bio_worker"
    handoff_channel = "bioCreateLazyFreeJob(lazyfreeFreeObject / lazyfreeFreeDatabase) -> BIO_LAZY_FREE queue + atomic lazyfree_objects"
    title = "Offload large object and DB deallocations to BIO_LAZY_FREE"
    statement = "Estimates free effort via lazyfreeGetFreeEffort; when effort exceeds LAZYFREE_THRESHOLD (64) and refcount == 1 (or on whole-DB swap in emptyDbAsync), increments atomic lazyfree_objects and submits the destructor to BIO_LAZY_FREE; smaller or shared objects free synchronously via decrRefCount."
    calls = [ref.component("bio").operation("submit_job")]
    writes = [ref.component("keyspace").state("lazyfree_pending_counters")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    post = ["Unlinked objects are unreachable from db->dict before the BIO worker runs decrRefCount/dictRelease."]
}

ext.RedisOp(ref.component("keyspace"), "active_defrag_step") {
    interface = ref.interface("keyspace_db_api")
    exec_context = "main_thread"
    title = "Incrementally relocate fragmented jemalloc allocations when no fork child runs"
    statement = "Measures jemalloc active/allocated fragmentation, computes an adaptive CPU budget (active-defrag-cycle-min..max), incrementally scans db->dict and defrag_later big keys via dictScan, and reallocates hinted pointers via je_get_defrag_hint() + zmalloc_no_tcache() while immediately yielding if any fork child is active."
    calls = [
        ref.component("platform").operation("alloc_tracked")
        ref.component("platform").operation("free_tracked")
    ]
    reads = [ref.component("keyspace").state("db_keyspace_tables")]
    writes = [ref.component("keyspace").state("db_keyspace_tables")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    when = [ael.ConfigGate { config = ref.component("keyspace").config("activedefrag"), any_of = ["yes"] }]
    preserves = [ref.invariant("active_defrag_paused_during_fork")]
}

ael.Flow("maxmemory_eviction_and_lazyfree_pipeline") {
    mode = "pipeline"
    trigger = ref.component("keyspace").operation("perform_evictions")
    title = "Maxmemory eviction and BIO lazy-reclamation pipeline"
    statement = "Before executing CMD_DENYOOM writes over maxmemory, performEvictions selects victims from the sampled eviction pool, unlinks them from server.db, and when lazyfree-lazy-eviction=yes hands large values to BIO_LAZY_FREE so main-thread latency stays bounded."
    steps = [
        ael.Step(ref.component("keyspace").operation("perform_evictions")) {
            action = "Sample candidate keys across DBs into EvictionPoolLRU, unlink selected victims, notify/propagate DELs, and cap latency by maxmemory-eviction-tenacity."
        }
        ael.Step(ref.component("keyspace").operation("free_obj_async")) {
            action = "When lazyfree-lazy-eviction=yes and free effort > 64 with refcount == 1, increment lazyfree_objects and enqueue BIO_LAZY_FREE job."
        }
        ael.Step(ref.component("bio").operation("submit_job")) {
            action = "Append lazyfreeFreeObject onto the dedicated BIO_LAZY_FREE FIFO worker queue."
        }
    ]
    preserves = [
        ref.invariant("maxmemory_and_client_buffer_bounds_enforced")
        ref.invariant("eviction_bounded_and_replica_safe")
    ]
}

ael.Decision("sampled_eviction_pool_over_global_lru_list") {
    title = "Use 24-bit per-robj LRU/LFU metadata and a 16-slot sampled eviction pool"
    statement = "Approximate LRU, LFU, and volatile-TTL eviction populate a 16-entry EvictionPoolLRU via maxmemory-samples random dict probes rather than maintaining an exact global doubly-linked eviction list."
    rationale = "Avoids 16 bytes of prev/next pointers per key and avoids mutating global linked-list pointers on every read (which would destroy cache locality and amplify copy-on-write faults during forks) while matching near-exact LRU/LFU hit rates."
    motivated_by = [ref.requirement("bounded_memory_keyspace_management"), ref.invariant("robj_refcount_and_cow_lru_safety")]
    governs = [
        ref.component("keyspace")
        ref.component("keyspace").state("eviction_cycle_state")
        ref.component("keyspace").operation("perform_evictions")
    ]
    rejected_alternatives = {
        exact_global_lru_linked_list = "Adds two pointers per key, mutates shared list links on every read, and triggers severe COW page faults during background snapshots."
    }
}

ael.Decision("thresholded_bio_lazyfree_reclamation") {
    title = "Offload deletions to BIO_LAZY_FREE only above LAZYFREE_THRESHOLD (64) or on DB swap"
    statement = "freeObjAsync checks lazyfreeGetFreeEffort > 64 and refcount == 1 before submitting to BIO_LAZY_FREE; smaller or shared objects free synchronously, while emptyDbAsync swaps whole dict pointers and hands the old tables to BIO."
    rationale = "Small single-allocation objects cost more to lock, enqueue, and hand off across threads than to zfree immediately, whereas large collections or FLUSHDB ASYNC would otherwise block the single-threaded event loop for tens of milliseconds."
    motivated_by = [ref.requirement("non_blocking_background_io"), ref.requirement("bounded_memory_keyspace_management")]
    governs = [ref.component("keyspace").operation("free_obj_async")]
    rejected_alternatives = {
        offload_all_deletions_to_bio = "Mutex contention and per-key job allocation on every string deletion degrade throughput on small-key workloads."
    }
}

impl.Bind(ref.component("keyspace")) {
    owns = [
        impl.glob("src/db.c")
        impl.glob("src/object.c")
        impl.glob("src/expire.c")
        impl.glob("src/evict.c")
        impl.glob("src/lazyfree.c")
        impl.glob("src/defrag.c")
        impl.glob("src/notify.c")
    ]
}

impl.Bind(ref.interface("keyspace_db_api")) {
    code = [
        impl.symbol("setKey", file = "src/db.c")
        impl.symbol("notifyKeyspaceEvent", file = "src/notify.c")
    ]
}

impl.Bind(ref.component("keyspace").state("db_keyspace_tables")) {
    code = [impl.symbol("dbAdd", file = "src/db.c")]
}

impl.Bind(ref.component("keyspace").state("slave_expire_shadow")) {
    code = [impl.symbol("slaveKeysWithExpire", file = "src/expire.c")]
}

impl.Bind(ref.component("keyspace").state("eviction_cycle_state")) {
    code = [impl.symbol("evictionPoolPopulate", file = "src/evict.c")]
}

impl.Bind(ref.component("keyspace").state("lazyfree_pending_counters")) {
    code = [impl.symbol("lazyfree_objects", file = "src/lazyfree.c")]
}

impl.Bind(ref.component("keyspace").operation("lookup_and_lazy_expire")) {
    code = [
        impl.symbol("lookupKey", file = "src/db.c")
        impl.symbol("notifyKeyspaceEvent", file = "src/notify.c")
    ]
    verified_by = [
        impl.file("tests/unit/keyspace.tcl", purpose = "Exercises DB lookup, RENAME, COPY, SWAPDB, DEL, and generic keyspace operations.")
        impl.file("tests/unit/expire.tcl", purpose = "Verifies lazy TTL expiration on access and extended EXPIRE NX/XX/GT/LT flags.")
        impl.file("tests/integration/replication-3.tcl", purpose = "Verifies replicas hide expired keys on reads without premature local deletion.")
        impl.file("tests/unit/pubsub.tcl", purpose = "Verifies __keyspace__ and __keyevent__ Pub/Sub notification delivery.")
        impl.file("tests/unit/moduleapi/keyspace_events.tcl", purpose = "Verifies module keyspace notification callbacks.")
    ]
}

impl.Bind(ref.component("keyspace").operation("manage_robj_lifecycle")) {
    code = [impl.symbol("decrRefCount", file = "src/object.c")]
    verified_by = [
        impl.file("tests/unit/keyspace.tcl", purpose = "Exercises object encodings, refcount-safe operations, and OBJECT/MEMORY introspection.")
        impl.file("tests/unit/introspection-2.tcl", purpose = "Verifies TOUCH vs TTL/TYPE/EXISTS LRU/LFU access-time semantics.")
        impl.file("tests/integration/dismiss-mem.tcl", purpose = "Exercises dismissObject page release on large objects in fork children.")
    ]
}

impl.Bind(ref.component("keyspace").operation("active_expire_cycle")) {
    code = [impl.symbol("activeExpireCycle", file = "src/expire.c")]
    verified_by = [
        impl.file("tests/unit/expire.tcl", purpose = "Tests active expiration convergence, active-expire-effort, and TTL precision.")
        impl.file("tests/integration/replication-3.tcl", purpose = "Verifies writable replicas reclaim local keys tracked in slaveKeysWithExpire.")
    ]
}

impl.Bind(ref.component("keyspace").operation("perform_evictions")) {
    code = [impl.symbol("performEvictions", file = "src/evict.c")]
    verified_by = [
        impl.file("tests/unit/maxmemory.tcl", purpose = "Tests all maxmemory-policy modes, sampled LRU/LFU accuracy, tenacity bounds, and OOM rejection.")
        impl.file("tests/unit/lazyfree.tcl", purpose = "Tests lazyfree-lazy-eviction BIO reclamation under maxmemory.")
    ]
}

impl.Bind(ref.component("keyspace").operation("free_obj_async")) {
    code = [impl.symbol("freeObjAsync", file = "src/lazyfree.c")]
    verified_by = [
        impl.file("tests/unit/lazyfree.tcl", purpose = "Verifies UNLINK, FLUSHDB ASYNC, and lazyfree threshold offloading to BIO_LAZY_FREE.")
        impl.file("tests/unit/moduleapi/test_lazyfree.tcl", purpose = "Verifies module free_effort estimation and BIO_LAZY_FREE reclamation.")
    ]
}

impl.Bind(ref.component("keyspace").operation("active_defrag_step")) {
    code = [impl.symbol("computeDefragCycles", file = "src/defrag.c")]
    verified_by = [
        impl.file("tests/unit/memefficiency.tcl", purpose = "Exercises activedefrag fragmentation reduction and fork-pause behavior.")
        impl.file("tests/unit/moduleapi/defrag.tcl", purpose = "Verifies active defragmentation callbacks for module data types.")
    ]
}

impl.Bind(ref.invariant("robj_refcount_and_cow_lru_safety")) {
    verified_by = [
        impl.file("tests/unit/keyspace.tcl", purpose = "Exercises robj creation, sharing, and deletion across Redis data types.")
        impl.file("tests/unit/introspection-2.tcl", purpose = "Verifies LOOKUP_NOTOUCH preserves LRU/LFU metadata.")
    ]
}

impl.Bind(ref.invariant("replica_expiry_master_driven_unless_writable")) {
    verified_by = [
        impl.file("tests/unit/expire.tcl", purpose = "Verifies primary active and lazy expiration semantics.")
        impl.file("tests/integration/replication-3.tcl", purpose = "Verifies master-driven replica expiry and writable-replica slaveKeysWithExpire eviction.")
    ]
}

impl.Bind(ref.invariant("eviction_bounded_and_replica_safe")) {
    verified_by = [
        impl.file("tests/unit/maxmemory.tcl", purpose = "Exercises maxmemory eviction policies, replica-ignore-maxmemory, and OOM rejection.")
        impl.file("tests/unit/lazyfree.tcl", purpose = "Verifies BIO_LAZY_FREE coordination under lazy eviction.")
    ]
}

impl.Bind(ref.invariant("active_defrag_paused_during_fork")) {
    verified_by = [
        impl.file("tests/unit/memefficiency.tcl", purpose = "Exercises active defragmentation cycles with persistence enabled.")
        impl.file("tests/unit/moduleapi/defrag.tcl", purpose = "Verifies incremental defragmentation callbacks.")
    ]
}
