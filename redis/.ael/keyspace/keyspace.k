import ael
import ael.impl
import ael.ref
import ext

ael.Component("keyspace") {
    title = "Keyspace & expires"
    runtime = "main_loop"
    statement = "Owns the per-database key and expire dictionaries, object lifecycle, expiry, maxmemory eviction, lazy-free handoff, and jemalloc active defrag."
    uses = [
        ael.Use(ref.component("libs")) { purpose = "dict for keys/expires, compact encodings for small objects." }
        ael.Use(ref.component("server")) { purpose = "Propagates synthesized DEL/UNLINK through alsoPropagate." }
        ael.Use(ref.component("pubsub")) { purpose = "Keyspace notifications and client-side-caching invalidation on every modification." }
        ael.Use(ref.component("background_jobs")) { purpose = "Hands large unlinked values to the BIO_LAZY_FREE thread." }
    ]
    preserves = [
        ref.invariant("replica_dataset_follows_master")
        ref.invariant("paused_dataset_is_static")
        ref.invariant("propagation_matches_execution")
        ref.invariant("main_thread_owns_dataset")
    ]
}

impl.Bind(ref.component("keyspace")) {
    owns = [
        impl.glob("src/db.c", purpose = "Sanctioned keyspace lookup and mutation path (dbAdd/setKey/dbDelete) coordinating WATCH invalidation, client tracking, and keyspace notifications.")
        impl.glob("src/object.c", purpose = "robj allocation, encoding tags, LRU/LFU metadata, and refcounting.")
        impl.glob("src/expire.c", purpose = "Master active TTL sampling (activeExpireCycle) and writable-replica local expiry (expireSlaveKeys).")
        impl.glob("src/evict.c", purpose = "Sampled LRU/LFU/TTL maxmemory eviction pool and performEvictions loop.")
        impl.glob("src/lazyfree.c", purpose = "Effort estimation and BIO_LAZY_FREE handoff for detached objects and dicts.")
        impl.glob("src/defrag.c", purpose = "Incremental jemalloc active defragmentation (compiled only under HAVE_DEFRAG).")
    ]
}

# --- Config ----------------------------------------------------------------

ext.RedisConfig(ref.component("keyspace"), "maxmemory_policy") {
    title = "maxmemory-policy"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["volatile-lru", "volatile-lfu", "volatile-random", "volatile-ttl", "allkeys-lru", "allkeys-lfu", "allkeys-random", "noeviction"]
    default = "noeviction"
    statement = "Selects which keys performEvictions may remove once used memory exceeds maxmemory."
}

ext.RedisConfig(ref.component("keyspace"), "replica_ignore_maxmemory") {
    title = "replica-ignore-maxmemory"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["yes", "no"]
    default = "yes"
    statement = "When yes, replicas never evict on their own and rely solely on the master's propagated DELs."
}

ext.RedisConfig(ref.component("keyspace"), "lazyfree_lazy_expire") {
    title = "lazyfree-lazy-expire"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["no", "yes"]
    default = "no"
    statement = "Deletes expired keys via dbAsyncDelete (propagated as UNLINK) instead of freeing synchronously on main_loop."
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("keyspace"), "keyspace") {
    title = "In-memory database keyspace"
    form = "store"
    persistence = "memory"
    access = "shared_write"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    statement = "server.db[]: per-database dict of keys to robj values plus parallel expires dict of absolute ms deadlines and replica-local slaveKeysWithExpire."
    preserves = [ref.invariant("main_thread_owns_dataset"), ref.invariant("replica_dataset_follows_master")]
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("keyspace"), "lookup_key") {
    title = "Key lookup and lazy expire"
    executor = "main_loop"
    statement = "Looks up a key for read or write, lazily checking TTL expiration and updating LRU/LFU clocks and hit/miss counters."
    reads = [ref.component("keyspace").state("keyspace")]
    writes = [ref.component("keyspace").state("keyspace")]
    calls = [ref.component("keyspace").operation("delete_expired")]
    pre = ["Called on main_loop (or under module GIL) with valid redisDb and key robj."]
    post = ["Returns live robj or NULL if absent/expired; on a master an expired key is deleted and propagated before returning NULL."]
    preserves = [ref.invariant("replica_dataset_follows_master"), ref.invariant("paused_dataset_is_static")]
}

impl.Bind(ref.component("keyspace").operation("lookup_key")) {
    code = [
        impl.symbol("lookupKey", file = "src/db.c", purpose = "Fetches key robj and updates LRU/LFU access metadata.")
        impl.symbol("expireIfNeeded", file = "src/db.c", purpose = "Lazily checks TTL: deletes and propagates on masters, hides without deleting on replicas unless force_delete_expired, and skips expiry while applying the master stream or while clients are paused.")
        impl.symbol("lookupKeyRead", file = "src/db.c", purpose = "Read-path lookup checking expireIfNeeded and updating keyspace hit/miss stats.")
        impl.symbol("lookupKeyWrite", file = "src/db.c", purpose = "Write-path lookup checking expireIfNeeded with write-side expiry flags.")
    ]
    verified_by = [impl.file("tests/unit/expire.tcl"), impl.file("tests/unit/pause.tcl")]
}

ext.RedisOp(ref.component("keyspace"), "mutate_key") {
    title = "Keyspace mutation and signaling"
    executor = "main_loop"
    statement = "Adds, overwrites, or deletes a key and notifies WATCH clients, client-side caching tracking, and keyspace event subscribers."
    writes = [ref.component("keyspace").state("keyspace")]
    calls = [ref.component("keyspace").operation("lazy_free")]
    pre = ["Called on main_loop (or under module GIL); dbAdd requires key not already present."]
    post = ["Keyspace dict updated, server.dirty incremented by caller, and WATCH/tracking notified."]
    preserves = [ref.invariant("main_thread_owns_dataset"), ref.invariant("watched_key_aborts_exec")]
}

impl.Bind(ref.component("keyspace").operation("mutate_key")) {
    code = [
        impl.symbol("dbAdd", file = "src/db.c", purpose = "Inserts a new key into db->dict and cluster slot map.")
        impl.symbol("setKey", file = "src/db.c", purpose = "Adds or overwrites a key and invokes signalModifiedKey for WATCH and tracking.")
        impl.symbol("dbDelete", file = "src/db.c", purpose = "Unlinks a key from db->dict/expires, selecting sync or async lazy-free per config.")
        impl.symbol("signalModifiedKey", file = "src/db.c", purpose = "Triggers touchWatchedKey (WATCH CAS) and trackingInvalidateKey on every keyspace mutation.")
    ]
    verified_by = [impl.file("tests/unit/keyspace.tcl")]
}

ext.RedisOp(ref.component("keyspace"), "delete_expired") {
    title = "Delete and propagate expired key"
    executor = "main_loop"
    statement = "Removes an expired key on the master, fires the expired keyspace event, and queues DEL (or UNLINK) for AOF and replica propagation."
    writes = [ref.component("keyspace").state("keyspace")]
    calls = [ref.component("server").operation("propagate_pending"), ref.component("keyspace").operation("lazy_free")]
    pre = ["Node is master (or writable replica deleting its own key), clients are not paused, and key deadline <= now."]
    post = ["Key is unlinked from keyspace, expired keyspace event fires, and DEL/UNLINK is queued in also_propagate in the same iteration."]
    preserves = [ref.invariant("propagation_matches_execution"), ref.invariant("replica_dataset_follows_master")]
}

impl.Bind(ref.component("keyspace").operation("delete_expired")) {
    code = [impl.symbol("deleteExpiredKeyAndPropagate", file = "src/db.c"), impl.symbol("propagateDeletion", file = "src/db.c")]
    verified_by = [impl.file("tests/unit/expire.tcl")]
}

ext.RedisOp(ref.component("keyspace"), "active_expire") {
    title = "Active TTL sampling cycle"
    executor = "main_loop"
    statement = "Samples keys with TTLs per database and deletes expired ones within a bounded CPU budget (slow in serverCron, fast in beforeSleep)."
    writes = [ref.component("keyspace").state("keyspace")]
    calls = [ref.component("keyspace").operation("delete_expired")]
    pre = ["server.masterhost == NULL (for activeExpireCycle) and clients are not paused for writes."]
    post = ["Deletes sampled expired keys within CPU time limit and propagates every deletion."]
    preserves = [ref.invariant("replica_dataset_follows_master"), ref.invariant("paused_dataset_is_static")]
}

impl.Bind(ref.component("keyspace").operation("active_expire")) {
    code = [
        impl.symbol("activeExpireCycle", file = "src/expire.c", purpose = "Master-only (masterhost == NULL) time-bounded TTL sampling cycle propagating every deletion.")
        impl.symbol("expireSlaveKeys", file = "src/expire.c", purpose = "Writable-replica cleanup strictly over locally created slaveKeysWithExpire without touching master-owned keys.")
    ]
    verified_by = [impl.file("tests/unit/expire.tcl")]
}

ext.RedisOp(ref.component("keyspace"), "perform_evictions") {
    title = "Maxmemory eviction loop"
    executor = "main_loop"
    statement = "Evicts keys selected by maxmemory-policy until effective memory (used minus replica and AOF buffers) drops below maxmemory."
    writes = [ref.component("keyspace").state("keyspace")]
    calls = [ref.component("keyspace").operation("delete_expired")]
    when = [ael.ConfigGate { config = ref.component("keyspace").config("maxmemory_policy"), any_of = ["volatile-lru", "volatile-lfu", "volatile-random", "volatile-ttl", "allkeys-lru", "allkeys-lfu", "allkeys-random"] }]
    pre = ["maxmemory > 0, isSafeToPerformEvictions() is true, and also_propagate is empty."]
    post = ["Returns EVICT_OK once memory is below maxmemory, EVICT_RUNNING if deferred to timer, or EVICT_FAIL if no victim exists."]
    errors = {
        EVICT_FAIL = "Nothing evictable (noeviction or no volatile keys): processCommand rejects DENYOOM commands with -OOM."
    }
    preserves = [ref.invariant("replica_dataset_follows_master"), ref.invariant("paused_dataset_is_static"), ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("keyspace").operation("perform_evictions")) {
    code = [
        impl.symbol("performEvictions", file = "src/evict.c", purpose = "Evicts sampled victims within a time budget, deferring remaining work to an eviction timer (EVICT_RUNNING) if the budget expires.")
        impl.symbol("isSafeToPerformEvictions", file = "src/evict.c", purpose = "Skips evictions during script timeout, loading, replica-ignore-maxmemory=yes, client pause, or non-empty also_propagate.")
    ]
    verified_by = [impl.file("tests/unit/maxmemory.tcl")]
}

ext.RedisOp(ref.component("keyspace"), "lazy_free") {
    title = "Async unlinked object free"
    executor = "bio"
    handoff_from = "main_loop"
    statement = "Frees large unreferenced values on the BIO_LAZY_FREE thread and small or shared objects synchronously on main_loop."
    calls = [ref.component("background_jobs").operation("submit_job")]
    pre = ["Object or emptied dict has already been unlinked from server.db[] on main_loop."]
    post = ["Small/shared values freed inline; large detached values handed off to BIO_LAZY_FREE."]
    preserves = [ref.invariant("main_thread_owns_dataset")]
}

impl.Bind(ref.component("keyspace").operation("lazy_free")) {
    code = [
        impl.symbol("freeObjAsync", file = "src/lazyfree.c", purpose = "Enqueues detached objects with refcount == 1 and effort > LAZYFREE_THRESHOLD (64) to BIO_LAZY_FREE; frees smaller or shared objects inline.")
        impl.symbol("emptyDbAsync", file = "src/lazyfree.c", purpose = "Detaches database dicts on main_loop and hands disposal to BIO_LAZY_FREE.")
        impl.symbol("lazyfreeGetFreeEffort", file = "src/lazyfree.c", purpose = "Estimates allocation free work to decide whether an unlinked object exceeds LAZYFREE_THRESHOLD (64).")
    ]
    verified_by = [impl.file("tests/unit/lazyfree.tcl")]
}

ext.RedisOp(ref.component("keyspace"), "active_defrag") {
    title = "Incremental active defrag"
    executor = "main_loop"
    statement = "Incrementally reallocates fragmented values and dict entries using jemalloc allocator hints within a CPU budget."
    writes = [ref.component("keyspace").state("keyspace")]
    pre = ["activedefrag=yes, HAVE_DEFRAG enabled, and !hasActiveChildProcess()."]
    post = ["Reallocates fragmented allocations in place without altering logical keyspace contents."]
    effects = { has = ["allocates"] }
}

impl.Bind(ref.component("keyspace").operation("active_defrag")) {
    code = [impl.file("src/defrag.c", purpose = "Compiled only under HAVE_DEFRAG (jemalloc), otherwise an empty stub; suppressed while any fork child is active to avoid COW spikes.")]
    verified_by = [impl.file("tests/unit/memefficiency.tcl")]
}

# --- Decisions -------------------------------------------------------------

ael.Decision("approximated_lru_eviction") {
    title = "Sampled LRU/LFU eviction pool"
    statement = "Pick eviction victims by sampling maxmemory-samples keys into a small pool using a 24-bit LRU clock or LFU counter in each robj."
    rationale = "Avoids 16-byte per-key doubly-linked-list pointers and access-path list mutations at the cost of approximate rather than exact global LRU order."
    governs = [ref.component("keyspace"), ref.component("keyspace").operation("perform_evictions")]
    rejected_alternatives = {
        exact_lru_list = "A global doubly-linked list across all keys costs 16 bytes per key and mutates shared pointers on every read."
        random_only = "Pure random eviction ignores recency and frequency; kept only as the *-random policies."
    }
}
