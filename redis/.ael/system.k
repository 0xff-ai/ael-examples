import ael
import ael.impl
import ael.ref

# =============================================================================
# System-wide requirements
# =============================================================================

# --- Seeded persistence, event-loop, and background I/O requirements ---

ael.Requirement("reusable_networking_and_event_core") {
    title = "Standalone socket and event-loop libraries"
    statement = "The socket primitives (anet) and event loop (ae) build and link independently into redis-server, redis-cli, and redis-benchmark without server persistence or background-thread modules."
}

ael.Requirement("crash_resilient_aof_durability") {
    title = "Configurable crash-resilient AOF persistence"
    statement = "Redis records write commands in manifest-tracked multi-part AOF files with configurable fsync policies (always, everysec, no), non-blocking fork compaction, and deterministic startup replay."
}

ael.Requirement("point_in_time_rdb_snapshots") {
    title = "Point-in-time RDB snapshots and diskless replication"
    statement = "Redis serializes and restores full dataset snapshots in the backward-compatible binary RDB format both atomically on disk and over streaming pipes for diskless replication."
}

ael.Requirement("non_blocking_background_io") {
    title = "Offloaded blocking I/O and lazy deallocation"
    statement = "Blocking close(2), deferred everysec AOF fsync, and large object deallocations run on dedicated background worker threads so the single-threaded event loop remains responsive."
}

ael.Requirement("offline_persistence_verification_and_repair") {
    title = "Offline persistence integrity checks and AOF repair"
    statement = "Operators can validate RDB files, inspect RDB preambles, repair truncated AOF tails, and truncate AOF logs to a timestamp using redis-check-rdb and redis-check-aof."
}

# --- Full-Redis system requirements ---

ael.Requirement("portable_zero_server_dep_core_libs") {
    title = "Reusable server-independent platform and container libraries"
    statement = "Memory allocation, atomics, monotonic clocks, hashing/crypto, compression, and in-memory data-structure libraries (platform, containers) build without server.h so redis-server, redis-cli, redis-benchmark, and offline tools link them directly."
}

ael.Requirement("atomic_command_execution_and_transactions") {
    title = "Atomic command dispatch, runtime configuration, and MULTI/EXEC transactions"
    statement = "Redis executes commands sequentially with declarative command metadata, dynamic runtime configuration, optimistic WATCH/MULTI/EXEC transactions, and child-process IPC coordination."
}

ael.Requirement("high_throughput_resp_networking_and_tls") {
    title = "High-throughput RESP2/RESP3 client networking, TLS, and blocking queues"
    statement = "Redis serves concurrent RESP2/RESP3 clients over TCP, Unix sockets, and optional OpenSSL TLS with threaded socket I/O, bounded client buffers, blocking command queues, and client-side caching invalidation."
}

ael.Requirement("bounded_memory_keyspace_management") {
    title = "Bounded-memory multi-DB keyspace, expiration, eviction, and defragmentation"
    statement = "Redis manages multi-database keyspaces with reference-counted robj encodings, lazy and active TTL expiration, configurable maxmemory eviction, asynchronous lazy reclamation, jemalloc active defragmentation, and keyspace notifications."
}

ael.Requirement("memory_efficient_rich_datatypes") {
    title = "Memory-efficient high-level Redis data types"
    statement = "Redis provides String, List, Set, Hash, Sorted Set, Stream, Bitmap, HyperLogLog, Geospatial, and SORT commands backed by adaptive compact encodings."
}

ael.Requirement("primary_replica_streaming_replication") {
    title = "Primary-replica streaming replication and PSYNC2"
    statement = "Redis maintains asynchronous primary-replica replication with circular backlog buffers, PSYNC2 partial resync, disk and diskless full synchronization, and WAIT acknowledgment barriers."
}

ael.Requirement("shared_nothing_cluster_sharding_and_failover") {
    title = "Redis Cluster hash-slot sharding, gossip, and automatic failover"
    statement = "Redis Cluster partitions keys across 16,384 CRC16 hash slots with peer-to-peer binary gossip, MOVED/ASK redirection, live slot migration, and automatic replica promotion."
}

ael.Requirement("automated_sentinel_ha_monitoring") {
    title = "Redis Sentinel high-availability monitoring and failover"
    statement = "Redis Sentinel monitors primaries and replicas independently via hiredis, establishes subjective and objective failure quorums, orchestrates automatic failover, and publishes updated topology to clients."
}

ael.Requirement("low_latency_pubsub_messaging") {
    title = "Low-latency channel, pattern, and sharded Pub/Sub messaging"
    statement = "Redis delivers channel, glob-pattern, and cluster-sharded Pub/Sub messages to subscribed clients without blocking command execution."
}

ael.Requirement("role_based_acl_access_control") {
    title = "Fine-grained ACL authentication and authorization"
    statement = "Redis enforces per-user password/selector authentication and command, category, key-pattern, and Pub/Sub channel authorization rules before executing commands."
}

ael.Requirement("deterministic_server_side_scripting_and_functions") {
    title = "Sandboxed Lua scripting and persistent Redis Functions"
    statement = "Redis executes atomic server-side Lua 5.1 scripts (EVAL/EVALSHA) and replicated persistent function libraries (FUNCTION) with deterministic effects propagation and sandbox isolation."
}

ael.Requirement("stable_c_module_extension_abi") {
    title = "Stable opaque C ABI for dynamic Redis modules"
    statement = "External native modules compile exclusively against redismodule.h and dynamically register custom commands, data types, RDB codecs, timers, hooks, and thread-safe background tasks."
}

ael.Requirement("standalone_cli_and_benchmark_tools") {
    title = "Standalone redis-cli and redis-benchmark client binaries"
    statement = "Operators interact with, inspect, manage clusters, and benchmark Redis deployments using standalone hiredis-based binaries decoupled from server internals."
}

ael.Requirement("runtime_observability_and_diagnostics") {
    title = "Runtime latency monitoring, slowlog, crash diagnostics, and build utilities"
    statement = "Operators diagnose latency spikes, slow queries, memory anomalies, and crashes via LATENCY, SLOWLOG, DEBUG, and standalone code-generation and simulation utilities."
}

# =============================================================================
# System-wide constraints
# =============================================================================

ael.Constraint("single_threaded_core_event_loop") {
    category = "platform"
    title = "Single-threaded command execution core"
    statement = "Redis executes client commands and main-loop I/O on a single thread; persistence snapshots use copy-on-write fork(2) children, blocking disk/memory cleanup uses bio worker threads, and optional io_threads handle only socket reads/writes."
    scope = [
        ref.component("ae")
        ref.component("bio")
        ref.component("rdb")
        ref.component("aof")
        ref.component("server")
        ref.component("networking")
        ref.component("keyspace")
        ref.component("scripting")
        ref.component("modules")
    ]
}

ael.Constraint("posix_c_portability") {
    category = "platform"
    title = "Cross-platform POSIX C99/C11 portability"
    statement = "Core libraries, networking, multiplexing, and persistence modules compile across Linux, BSD/macOS, and Solaris/illumos on 32/64-bit big- and little-endian architectures using compile-time feature selection."
    scope = [
        ref.component("platform")
        ref.component("containers")
        ref.component("anet")
        ref.component("ae")
        ref.component("rio")
        ref.component("rdb")
        ref.component("aof")
    ]
}

ael.Constraint("io_threads_no_keyspace_mutation") {
    category = "platform"
    title = "I/O worker threads never execute commands or mutate the keyspace"
    statement = "Threaded socket I/O workers only read/parse client input buffers and flush serialized reply buffers while the main thread blocks at an atomic pending-count barrier; all command execution and DB mutations remain single-threaded."
    scope = [ref.component("networking"), ref.component("server"), ref.component("keyspace")]
}

ael.Constraint("module_abi_header_isolation") {
    category = "compatibility"
    title = "External modules depend exclusively on redismodule.h"
    statement = "Loadable Redis modules must compile against the public redismodule.h function-pointer ABI without including server.h or any internal Redis header."
    scope = [ref.component("modules"), ref.component("example_modules")]
}

ael.Constraint("memory_bounded_by_maxmemory") {
    category = "resource"
    title = "Memory growth is bounded by maxmemory and client buffer limits"
    statement = "When maxmemory is configured, write commands tagged CMD_DENYOOM trigger eviction or return OOM before allocation, and client query/output buffers enforce configured soft and hard caps."
    scope = [ref.component("keyspace"), ref.component("networking"), ref.component("server")]
}

# =============================================================================
# Shared load-bearing assumptions
# =============================================================================

ael.Assumption("fsync_persists_to_media") {
    title = "OS fsync/fdatasync flushes to durable storage"
    statement = "The operating system and storage controller honor fsync(2)/fdatasync(2) write barriers before reporting success."
    if_broken = "Acknowledged AOF writes under appendfsync=always, persisted AOF manifests, or atomically renamed RDB snapshots can disappear or revert after power loss."
}

ael.Assumption("posix_rename_atomic_same_fs") {
    title = "POSIX rename(2) is atomic within the persistence directory"
    statement = "Temporary RDB, rewritten AOF base, and manifest files live on the same filesystem as their target names so rename(2) replaces the target atomically."
    if_broken = "A crash mid-save or mid-rewrite can leave a partially written or missing dump.rdb, base AOF, or manifest file instead of either the old or new complete image."
}

ael.Assumption("fork_copy_on_write_semantics") {
    title = "OS fork(2) provides point-in-time copy-on-write isolation"
    statement = "Forking a BGSAVE, BGREWRITEAOF, or module fork child gives the child an immutable point-in-time memory snapshot without pausing the parent's dataset mutations."
    if_broken = "Background snapshots and AOF rewrites would observe torn concurrent mutations or exhaust memory immediately on fork."
}

ael.Assumption("monotonic_clock_non_decreasing") {
    title = "Monotonic clock never moves backward"
    statement = "getMonotonicUs() provides a strictly non-decreasing microsecond timebase independent of wall-clock NTP adjustments."
    if_broken = "Blocked client timeouts, Sentinel/Cluster failure detectors, active expiration budgets, and latency histograms would stall or fire prematurely."
}

ael.Assumption("jemalloc_frag_hint_for_defrag") {
    title = "Active defragmentation relies on patched jemalloc hint hooks"
    statement = "Incremental active defragmentation assumes the vendored jemalloc exposes je_get_defrag_hint() (JEMALLOC_FRAG_HINT); builds using libc or tcmalloc disable active defragmentation."
    if_broken = "Active defragmentation cannot identify fragmented allocator runs and either disables itself or fails to reclaim fragmented RSS."
}

ael.Assumption("cluster_bus_trusted_network") {
    title = "Cluster gossip bus operates on a trusted or TLS-protected network"
    statement = "The Redis Cluster node-to-node binary bus (port + 10000) carries authoritative slot ownership, epoch, and failover votes without per-user ACL authentication and assumes network isolation or cluster TLS."
    if_broken = "An untrusted peer reaching the cluster bus can forge gossip frames, hijack hash slots, or force spurious failovers."
}

# =============================================================================
# System-wide invariants
# =============================================================================

ael.Invariant("command_execution_serialized_on_main_thread") {
    category = "safety"
    title = "All keyspace mutations serialize on the main thread (or under module GIL)"
    statement = "Client commands, MULTI/EXEC transactions, Lua scripts, and module callbacks never mutate server.db concurrently with I/O threads; background module threads must acquire the Redis global lock via RM_ThreadSafeContextLock before touching server state."
    scope = [
        ref.component("server")
        ref.component("networking")
        ref.component("keyspace")
        ref.component("scripting")
        ref.component("modules")
    ]
}

ael.Invariant("acl_enforced_before_command_execution") {
    category = "security"
    title = "Authentication and ACL permission checks gate every protected command"
    statement = "Every client command without CMD_NO_AUTH passes user authentication and ACL command, key-pattern, and Pub/Sub channel authorization checks before processCommand invokes the command handler."
    scope = [ref.component("acl"), ref.component("server"), ref.component("networking")]
}

ael.Invariant("module_abi_excludes_server_internals") {
    category = "consistency"
    title = "External modules compile solely against redismodule.h"
    statement = "External modules interact with Redis exclusively through the opaque RedisModule_* function-pointer table in redismodule.h and never depend on server.h or internal struct layouts."
    scope = [ref.component("modules"), ref.component("example_modules")]
}

ael.Invariant("replica_and_aof_receive_deterministic_effects") {
    category = "consistency"
    title = "AOF and replicas receive identical deterministic write effects"
    statement = "Mutations from commands, MULTI/EXEC transactions, Lua scripts, Redis Functions, and modules propagate as resolved deterministic commands through alsoPropagate/propagatePendingCommands to both the replication stream and AOF."
    scope = [
        ref.component("server")
        ref.component("replication")
        ref.component("scripting")
        ref.component("aof")
    ]
}

ael.Invariant("cluster_slot_routing_enforced_before_exec") {
    category = "consistency"
    title = "Cluster mode validates single-slot ownership before command execution"
    statement = "In cluster mode, getNodeByQuery verifies that all keys touched by a command hash to one 14-bit CRC16 slot owned by the local node (or rejects with CROSSSLOT, MOVED, or ASK) before mutating any key."
    scope = [ref.component("cluster"), ref.component("server")]
}

ael.Invariant("maxmemory_and_client_buffer_bounds_enforced") {
    category = "safety"
    title = "Maxmemory eviction and client buffer caps prevent unbounded memory growth"
    statement = "Before executing CMD_DENYOOM write commands under maxmemory, performEvictions reclaims memory or rejects with OOM, and client query/output buffers disconnect or evict clients exceeding configured limits."
    scope = [ref.component("keyspace"), ref.component("networking"), ref.component("server")]
}

ael.Invariant("lua_sandbox_blocks_bytecode_and_os_escape") {
    category = "security"
    title = "Lua scripting sandbox disables bytecode execution and unsafe OS/IO libraries"
    statement = "The vendored Lua 5.1 engine strips LUA_SIGNATURE bytecode loading, omits os/io/package globals, and enforces read-only global tables so untrusted EVAL and FUNCTION payloads cannot execute arbitrary host code."
    scope = [ref.component("scripting")]
}

# =============================================================================
# Cross-cutting decisions & tradeoffs
# =============================================================================

ael.Decision("standalone_ae_and_anet_libraries") {
    title = "Keep anet and ae decoupled from server.h and persistence"
    statement = "anet and ae never include server.h or depend on persistence or background I/O modules so redis-server, redis-cli, and redis-benchmark link them directly."
    rationale = "Makefile targets REDIS_CLI_OBJ and REDIS_BENCHMARK_OBJ link ae.o and anet.o without server.o, bio.o, rio.o, rdb.o, or aof.o; preserving a zero-server-dependency boundary prevents build coupling."
    motivated_by = [ref.requirement("reusable_networking_and_event_core")]
    governs = [ref.component("anet"), ref.component("ae")]
    rejected_alternatives = {
        include_server_h_in_ae = "Pulling server.h into ae.c or anet.c breaks standalone compilation of redis-cli and redis-benchmark."
    }
}

ael.Decision("layered_zero_server_dep_libraries") {
    title = "Keep platform and containers strictly acyclic and free of server.h"
    statement = "platform has zero internal Redis dependencies, and containers depends only on platform; neither includes server.h, ae, or anet."
    rationale = "Keeping allocator, crypto/checksums, atomics, and core data structures (sds, dict, listpack, quicklist, rax) strictly below server.h lets redis-server, redis-cli, redis-benchmark, and standalone utils share them cleanly without pulling in global server state."
    motivated_by = [ref.requirement("portable_zero_server_dep_core_libs")]
    governs = [ref.component("platform"), ref.component("containers")]
    rejected_alternatives = {
        couple_containers_to_server_h = "Including server.h in dict.c or sds.c prevents standalone linking of redis-cli, redis-benchmark, and utils benchmarks."
    }
}

ael.Decision("umbrella_header_layering_policy") {
    title = "Enforce intra-server layering via contracts where server.h is included"
    statement = "Because Redis server translation units include the server.h umbrella header (which transitively pulls core container, networking, RDB, RIO, and module headers), hard import forbids enforce standalone/CLI/module boundaries while intra-server layering is enforced by component contracts."
    rationale = "Redis centralizes global struct redisServer and shared declarations in server.h; forbidding headers already pulled by server.h would cause false-positive include violations across server translation units."
    governs = [
        ref.component("server")
        ref.component("bio")
        ref.component("rio")
        ref.component("rdb")
        ref.component("aof")
        ref.component("check_rdb")
        ref.component("check_aof")
        ref.component("networking")
        ref.component("keyspace")
        ref.component("datatypes")
        ref.component("replication")
        ref.component("cluster")
        ref.component("sentinel")
        ref.component("pubsub")
        ref.component("acl")
        ref.component("scripting")
        ref.component("modules")
        ref.component("observability")
    ]
    rejected_alternatives = {
        split_server_h = "Splitting server.h across all 100+ Redis translation units is out of scope and breaks upstream Redis build conventions."
    }
}

ael.Decision("io_threads_fanout_barrier_model") {
    title = "Offload only socket reads and reply writes to io_threads with a main-thread barrier"
    statement = "When io-threads > 1, the main thread partitions pending clients across worker threads for parallel socket reads/parsing and reply writes, spinning on atomic pending counters until all workers finish before running commands sequentially."
    rationale = "Socket syscalls and RESP framing dominate CPU on high-QPS workloads; restricting worker threads strictly to I/O eliminates fine-grained keyspace locking and preserves atomic command semantics."
    motivated_by = [ref.requirement("high_throughput_resp_networking_and_tls"), ref.constraint("io_threads_no_keyspace_mutation")]
    governs = [ref.component("networking"), ref.component("server")]
    rejected_alternatives = {
        multithreaded_keyspace_locking = "Per-key or per-DB mutexes add lock overhead, complicate MULTI/EXEC and Lua atomicity, and risk deadlocks across multi-key commands."
    }
}

ael.Decision("effects_based_script_and_module_replication") {
    title = "Propagate script and module mutations as resolved write effects"
    statement = "Lua scripts, Redis Functions, and module RM_Replicate calls propagate their deterministic write commands (wrapped in MULTI/EXEC) to replicas and AOF rather than re-executing non-deterministic script source on replicas."
    rationale = "Effects replication decouples replica convergence from PRNG state, timestamps, and non-deterministic command ordering while ensuring identical AOF and replica state."
    motivated_by = [ref.requirement("deterministic_server_side_scripting_and_functions"), ref.invariant("replica_and_aof_receive_deterministic_effects")]
    governs = [ref.component("scripting"), ref.component("replication"), ref.component("modules")]
    rejected_alternatives = {
        verbatim_script_replication_only = "Re-running arbitrary script source on replicas risks divergence on non-deterministic reads, TTLs, or random operations."
    }
}

ael.Decision("multicall_server_and_sentinel_binary") {
    title = "Ship redis-sentinel and check tools as multi-call aliases of redis-server, keeping CLI tools separate"
    statement = "Makefile installs redis-sentinel, redis-check-rdb, and redis-check-aof as aliases of redis-server dispatched by argv[0], whereas redis-cli and redis-benchmark compile as standalone hiredis-linked binaries."
    rationale = "Sentinel and persistence checkers reuse the server event loop, TLS, config, and exact RDB decoder without duplication, while CLI and benchmark binaries stay lightweight and decoupled from server state."
    motivated_by = [ref.requirement("automated_sentinel_ha_monitoring"), ref.requirement("standalone_cli_and_benchmark_tools")]
    governs = [ref.component("server"), ref.component("sentinel"), ref.component("cli_tools")]
    rejected_alternatives = {
        link_server_into_redis_cli = "Linking server.o into redis-cli bloats client tools and couples client builds to server internals."
    }
}

ael.Decision("vendored_patched_deps_tree") {
    title = "Vendor patched jemalloc, Lua 5.1, hiredis, linenoise, and hdr_histogram under deps/"
    statement = "Redis vendors its core C dependencies in deps/ rather than relying on system packages, carrying Redis-specific patches such as jemalloc's je_get_defrag_hint and Lua's bytecode-loading removal."
    rationale = "Guarantees deterministic builds with only a C compiler and libc while preserving ABI compatibility (hiredis SDS), security patches (Lua), and active defragmentation hooks (jemalloc)."
    motivated_by = [ref.constraint("posix_c_portability")]
    governs = [
        ref.component("dep_jemalloc")
        ref.component("dep_lua")
        ref.component("dep_hiredis")
        ref.component("dep_linenoise")
        ref.component("dep_hdr_histogram")
    ]
    assumes = [ref.assumption("jemalloc_frag_hint_for_defrag")]
    rejected_alternatives = {
        system_dynamic_deps_only = "Unpatched system jemalloc lacks active-defrag hints, and unpatched system Lua 5.1 allows raw bytecode execution."
    }
}

ael.Decision("declarative_json_command_table_codegen") {
    title = "Generate src/commands.c from declarative src/commands/*.json definitions"
    statement = "Command arity, flags, ACL categories, keyspecs, and subcommand metadata live in src/commands/*.json and are compiled into src/commands.c via utils/generate-command-code.py."
    rationale = "Single source of truth keeps runtime command dispatch, COMMAND introspection, ACL checking, and cluster key extraction consistent without hand-maintained C table drift."
    motivated_by = [ref.requirement("atomic_command_execution_and_transactions")]
    governs = [ref.component("server"), ref.component("dev_utils")]
    rejected_alternatives = {
        hand_maintained_c_command_table = "Hand-editing parallel C tables for command flags, ACL categories, and keyspecs caused recurring metadata drift."
    }
}

ael.Tradeoff("aof_durability_vs_latency") {
    title = "AOF durability window versus command tail latency"
    statement = "Tighter AOF fsync policies reduce potential crash data loss at the direct cost of main-thread blocking latency during command replies and background child I/O."
    rationale = "appendfsync=always synchronously calls fdatasync/fsync before replying (and exits on error); everysec offloads fsync to bio with up to a 2-second write-postpone window; no-appendfsync-on-rewrite suspends fsync during active fork children to prevent disk-contention stalls."
    via = [
        ref.component("aof").config("appendfsync")
        ref.component("aof").config("no_appendfsync_on_rewrite")
        ref.component("aof").operation("flush_aof")
        ref.component("bio").operation("submit_job")
    ]
    sides = [
        ael.TradeoffSide {
            item = ref.invariant("aof_durable_before_reply_always")
            direction = "improves"
            explanation = "Synchronous fsync before reply guarantees zero acknowledged write loss on crash under appendfsync=always."
        }
        ael.TradeoffSide {
            item = ref.constraint("single_threaded_core_event_loop")
            direction = "degrades"
            explanation = "Synchronous fsync or forced writes while BIO fsync is busy stall the single-threaded event loop and raise client tail latency."
        }
    ]
    assumes = [ref.assumption("fsync_persists_to_media")]
}

ael.Tradeoff("single_threaded_simplicity_vs_multicore_compute") {
    title = "Single-threaded command atomicity versus multi-core compute scaling"
    statement = "Executing all commands on one main thread (offloading only socket I/O to io_threads) preserves lock-free keyspace semantics at the cost of bounding single-instance CPU compute to one core."
    rationale = "Eliminating keyspace locks keeps single-key operations sub-microsecond and makes MULTI/EXEC and Lua scripts trivially atomic; horizontal compute scaling is achieved via Redis Cluster sharding."
    via = [ref.component("server"), ref.component("networking"), ref.component("cluster")]
    sides = [
        ael.TradeoffSide {
            item = ref.invariant("command_execution_serialized_on_main_thread")
            direction = "improves"
            explanation = "Zero lock contention and trivial atomicity for multi-key commands, transactions, and Lua scripts."
        }
        ael.TradeoffSide {
            item = ref.requirement("high_throughput_resp_networking_and_tls")
            direction = "degrades"
            explanation = "CPU-heavy commands (SORT, complex Lua, large ZUNIONSTORE) cannot parallelize across CPU cores within a single instance."
        }
    ]
}

ael.Tradeoff("async_replication_throughput_vs_failover_durability") {
    title = "Asynchronous replication throughput versus failover write durability"
    statement = "Streaming write commands asynchronously to replicas keeps primary write latency independent of replica RTT at the risk of losing acknowledged writes during an ungraceful primary failover."
    rationale = "Most Redis workloads prioritize low latency over synchronous consensus; callers needing stronger durability opt in via WAIT and min-replicas-to-write."
    via = [ref.component("replication"), ref.component("cluster"), ref.component("sentinel")]
    sides = [
        ael.TradeoffSide {
            item = ref.requirement("primary_replica_streaming_replication")
            direction = "improves"
            explanation = "Primary replies immediately without blocking on replica network RTT or disk flushes."
        }
        ael.TradeoffSide {
            item = ref.invariant("replica_and_aof_receive_deterministic_effects")
            direction = "degrades"
            explanation = "Unreplicated tail writes buffered on a crashed primary are discarded when a lagging replica is promoted."
        }
    ]
}

ael.Tradeoff("compact_encodings_vs_cpu_mutation_cost") {
    title = "Compact memory encodings versus O(N) mutation CPU cost"
    statement = "Encoding small hashes, lists, sets, and sorted sets in flat contiguous arrays (listpack, intset, quicklist) minimizes pointer overhead at the cost of linear scans and copy-on-insert CPU."
    rationale = "Memory capacity is typically the binding cost in Redis deployments; adaptive thresholds promote keys to hash tables or skiplists once size limits are crossed."
    via = [ref.component("containers"), ref.component("datatypes"), ref.component("keyspace")]
    sides = [
        ael.TradeoffSide {
            item = ref.requirement("memory_efficient_rich_datatypes")
            direction = "improves"
            explanation = "Contiguous byte-packed encodings eliminate per-entry allocator headers and pointers for millions of small keys."
        }
        ael.TradeoffSide {
            item = ref.constraint("single_threaded_core_event_loop")
            direction = "degrades"
            explanation = "Insertions and threshold-crossing conversions incur O(N) memmove/re-encoding stalls on the main thread."
        }
    ]
}

# =============================================================================
# External vendored and optional system libraries (deps/** + system)
# =============================================================================

ael.Component("dep_jemalloc") {
    external = True
    runtime = "vendored_c_library"
    title = "Vendored jemalloc memory allocator (deps/jemalloc)"
    statement = "Default Linux allocator vendored under deps/jemalloc with Redis-specific JEMALLOC_FRAG_HINT / je_get_defrag_hint hooks for active defragmentation."
}

ael.Component("dep_lua") {
    external = True
    runtime = "vendored_c_library"
    title = "Vendored Lua 5.1 scripting runtime (deps/lua)"
    statement = "Embedded Lua 5.1 interpreter with bundled cjson, struct, cmsgpack, and bit libraries and a security patch disabling direct bytecode loading."
}

ael.Component("dep_hiredis") {
    external = True
    runtime = "vendored_c_library"
    title = "Vendored hiredis C client library (deps/hiredis)"
    statement = "Official Redis C client library providing synchronous and async RESP/TLS connections for redis-cli, redis-benchmark, and Redis Sentinel."
}

ael.Component("dep_linenoise") {
    external = True
    runtime = "vendored_c_library"
    title = "Vendored linenoise terminal editor (deps/linenoise)"
    statement = "Minimal interactive line-editing, history, hints, and tab-completion library linked exclusively into redis-cli."
}

ael.Component("dep_hdr_histogram") {
    external = True
    runtime = "vendored_c_library"
    title = "Vendored HdrHistogram latency library (deps/hdr_histogram)"
    statement = "High-dynamic-range latency histogram library used by redis-server command latency CDF tracking and redis-benchmark."
}

ael.Component("dep_openssl") {
    external = True
    runtime = "system_shared_library"
    title = "Optional OpenSSL TLS/crypto library (BUILD_TLS=yes)"
    statement = "System OpenSSL library providing TLS transport encryption and certificate validation for server TLS connections, Sentinel, and CLI tools."
}

ael.Component("dep_systemd") {
    external = True
    runtime = "system_shared_library"
    title = "Optional Linux libsystemd daemon integration (USE_SYSTEMD=yes)"
    statement = "System libsystemd library providing sd_notify readiness and watchdog notifications for supervised redis-server deployments."
}

# =============================================================================
# Seeded core architectural components (preserved + connected to full Redis)
# =============================================================================

ael.Component("anet") {
    runtime = "c_static_library"
    title = "POSIX socket primitives (anet)"
    statement = "Provides cross-platform POSIX TCP, Unix domain socket, pipe, and descriptor flag helpers shared across server and CLI binaries."
    implements = [ref.interface("anet_socket_api")]
    satisfies = [ref.requirement("reusable_networking_and_event_core")]
    uses = [
        ael.Use(ref.component("platform")) {
            purpose = "Uses fmacros.h and config.h for POSIX feature macros and platform socket portability."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("ae")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "anet is the bottom-level socket leaf library used by ae; reverse edges create a cycle."
        }
        ael.Forbid(ref.component("bio")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "anet is linked into redis-cli and redis-benchmark without server background threads."
        }
        ael.Forbid(ref.component("persistence")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "anet is linked into redis-cli and redis-benchmark without persistence or RDB/AOF modules."
        }
        ael.Forbid(ref.component("server")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "anet must stay free of server.h so CLI and benchmark binaries link it standalone."
        }
        ael.Forbid(ref.component("containers")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "anet is a minimal zero-allocation POSIX socket wrapper that must not depend on heap container libraries."
        }
    ]
}

ael.Component("ae") {
    runtime = "c_static_library"
    title = "Event loop and OS multiplexer (ae)"
    statement = "Runs the single-threaded file and monotonic time event loop over compile-time-selected OS multiplexers (evport, epoll, kqueue, select)."
    implements = [ref.interface("ae_event_loop_api")]
    consumes = [ref.interface("anet_socket_api")]
    satisfies = [ref.requirement("reusable_networking_and_event_core")]
    preserves = [ref.invariant("ae_barrier_write_before_reply")]
    uses = [
        ael.Use(ref.component("anet")) {
            via = [ref.interface("anet_socket_api")]
            purpose = "Sets FD_CLOEXEC on epoll, kqueue, and evport descriptors so forked/exec'd children do not inherit them."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Uses zmalloc, monotonic clocks, redisassert, and platform config.h feature detection."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("bio")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "ae is a standalone reusable event-loop library linked into redis-cli and redis-benchmark without server BIO threads."
        }
        ael.Forbid(ref.component("persistence")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "ae must stay agnostic to Redis persistence engines so CLI, benchmark, and server binaries share it unchanged."
        }
        ael.Forbid(ref.component("server")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "ae must never include server.h so redis-cli and redis-benchmark link it standalone."
        }
        ael.Forbid(ref.component("containers")) {
            per = [ref.decision("standalone_ae_and_anet_libraries")]
            reason = "ae manages its own flat fd arrays and timer linked list without pulling in server container libraries."
        }
    ]
}

ael.Component("bio") {
    runtime = "pthread_worker_pool"
    title = "Background I/O worker pool (bio)"
    statement = "Executes blocking file closes, AOF fsyncs, and lazy object deallocations on dedicated per-opcode FIFO worker threads."
    implements = [ref.interface("bio_job_queue_api")]
    satisfies = [ref.requirement("non_blocking_background_io")]
    preserves = [ref.invariant("bio_fifo_per_opcode")]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Reads global server configuration and publishes atomic aof_bio_fsync_status via server.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("aof")) {
            per = [ref.decision("umbrella_header_layering_policy")]
            reason = "bio executes opaque fsync/close jobs and reports status atomically; it must not depend upward on AOF policy or manifest logic."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Offline/diagnostic RDB checker must not be coupled into background I/O worker threads."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Offline AOF repair tool must not be coupled into background I/O worker threads."
        }
    ]
}

ael.Component("persistence") {
    runtime = "in_process_persistence_subsystem"
    title = "Persistence and durability subsystem"
    statement = "Groups Redis stream I/O, RDB snapshot serialization, multi-part AOF journaling, and offline integrity/repair tools."
    satisfies = [
        ref.requirement("point_in_time_rdb_snapshots")
        ref.requirement("crash_resilient_aof_durability")
        ref.requirement("offline_persistence_verification_and_repair")
    ]
}

ael.Component("rio") {
    parent = ref.component("persistence")
    runtime = "in_process_c_module"
    title = "Polymorphic stream I/O (rio)"
    statement = "Provides a vtable-dispatched byte stream over memory buffers, stdio files, sockets, and pipes with incremental CRC64 checksumming and autosync."
    implements = [ref.interface("rio_stream_api")]
    preserves = [ref.invariant("rio_sticky_error_latches"), ref.invariant("rio_conn_read_limit_bounded")]
    uses = [
        ael.Use(ref.component("platform")) {
            purpose = "Uses crc64 checksums, config.h sync_file_range detection, and fmacros.h."
        }
        ael.Use(ref.component("containers")) {
            purpose = "Serializes into sds buffers and formats integers via util.h."
        }
        ael.Use(ref.component("networking")) {
            purpose = "Reads bounded replication RDB streams over connection.h transport handles."
        }
        ael.Use(ref.component("server")) {
            purpose = "Accesses shared server definitions and sync/autosync constants via server.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("bio")) {
            reason = "rio is a synchronous stream abstraction and must not couple to background thread queues."
        }
        ael.Forbid(ref.component("aof")) {
            reason = "rio sits below AOF; object-level AOF writers remain in aof.c to avoid coupling rio to Redis object internals."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "rio is a generic stream layer below offline RDB diagnostics."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "rio is a generic stream layer below offline AOF repair tools."
        }
    ]
}

ael.Component("rdb") {
    parent = ref.component("persistence")
    runtime = "in_process_c_module_with_fork_child"
    title = "RDB snapshot persistence (rdb)"
    statement = "Serializes and loads Redis datasets in the versioned binary RDB format via atomic disk snapshots, fork-based background saves, and diskless replication pipes."
    implements = [ref.interface("rdb_binary_format")]
    consumes = [ref.interface("rio_stream_api"), ref.interface("anet_socket_api"), ref.interface("ae_event_loop_api"), ref.interface("check_rdb_cli")]
    satisfies = [ref.requirement("point_in_time_rdb_snapshots")]
    preserves = [
        ref.invariant("rdb_atomic_publish")
        ref.invariant("rdb_crc64_integrity")
        ref.invariant("rdb_deep_payload_sanitization")
        ref.invariant("rdb_single_active_child")
        ref.invariant("rdb_signal_safe_temp_cleanup")
    ]
    uses = [
        ael.Use(ref.component("rio")) {
            via = [ref.interface("rio_stream_api")]
            purpose = "Reads and writes RDB binary streams over files, buffers, sockets, and pipes with CRC64 checksumming and autosync."
        }
        ael.Use(ref.component("anet")) {
            via = [ref.interface("anet_socket_api")]
            purpose = "Creates non-blocking pipes for diskless RDB-to-replica parent/child transfer."
        }
        ael.Use(ref.component("ae")) {
            via = [ref.interface("ae_event_loop_api")]
            purpose = "Registers and removes readable file events on the diskless RDB child pipe."
        }
        ael.Use(ref.component("check_rdb")) {
            via = [ref.interface("check_rdb_cli")]
            purpose = "Invokes embedded RDB diagnostics on disk load corruption and honors rdbCheckMode."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Uses LZF compression and endianness conversion helpers for portable RDB encoding."
        }
        ael.Use(ref.component("containers")) {
            purpose = "Decodes legacy zipmap and compact container encodings during RDB load and save."
        }
        ael.Use(ref.component("datatypes")) {
            purpose = "Serializes and reconstructs Redis Stream radix trees and consumer groups via stream.h."
        }
        ael.Use(ref.component("scripting")) {
            purpose = "Persists and reloads Redis Functions library definitions via functions.h."
        }
        ael.Use(ref.component("server")) {
            purpose = "Accesses global server.db, child process state, and object/fork helpers via server.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("aof")) {
            reason = "RDB is the lower-level snapshot format consumed by AOF preambles; it must not depend on AOF write or manifest logic."
        }
        ael.Forbid(ref.component("bio")) {
            reason = "RDB relies on fork-based snapshots and bg_unlink helpers rather than direct BIO queue submission."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "RDB persistence never invokes the offline AOF truncation tool."
        }
    ]
}

ael.Component("aof") {
    parent = ref.component("persistence")
    runtime = "in_process_c_module_with_fork_child"
    title = "Multi-part append-only log (aof)"
    statement = "Records write commands in manifest-tracked BASE/INCR/HISTORY append-only files with configurable fsync durability, fork-based compaction, and startup replay."
    implements = [ref.interface("aof_manifest_format"), ref.interface("aof_stream_format")]
    consumes = [ref.interface("rio_stream_api"), ref.interface("bio_job_queue_api"), ref.interface("rdb_binary_format")]
    satisfies = [ref.requirement("crash_resilient_aof_durability")]
    preserves = [
        ref.invariant("aof_durable_before_reply_always")
        ref.invariant("aof_manifest_atomic_and_monotonic")
        ref.invariant("aof_no_truncation_on_non_final_part")
        ref.invariant("aof_multi_exec_replay_atomicity")
        ref.invariant("aof_replay_no_feedback_or_blocking")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
    uses = [
        ael.Use(ref.component("rio")) {
            via = [ref.interface("rio_stream_api")]
            purpose = "Streams rewritten AOF commands and RDB preambles through file-backed rio with incremental autosync."
        }
        ael.Use(ref.component("bio")) {
            via = [ref.interface("bio_job_queue_api")]
            purpose = "Offloads everysec AOF fsync and old incremental AOF descriptor closes to background worker threads."
        }
        ael.Use(ref.component("rdb")) {
            via = [ref.interface("rdb_binary_format")]
            purpose = "Reads and writes RDB preambles during AOF rewrite and startup load, and shares loading/saving progress hooks."
        }
        ael.Use(ref.component("scripting")) {
            purpose = "Emits FUNCTION LOAD commands for registered Redis Functions during RESP AOF rewrite via functions.h."
        }
        ael.Use(ref.component("server")) {
            purpose = "Accesses global server AOF state, fake replay client, and child fork helpers via server.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("check_aof")) {
            reason = "Runtime AOF loading never runs interactive offline repair; operators invoke redis-check-aof --fix manually."
        }
    ]
}

ael.Component("check_rdb") {
    parent = ref.component("persistence")
    runtime = "multicall_cli_and_embedded_diagnostic"
    title = "RDB integrity checker (redis-check-rdb)"
    statement = "Validates RDB files and AOF RDB preambles offline or on server load failure with signal-trapped offset and object diagnostics."
    implements = [ref.interface("check_rdb_cli")]
    consumes = [ref.interface("rdb_binary_format"), ref.interface("rio_stream_api")]
    satisfies = [ref.requirement("offline_persistence_verification_and_repair")]
    uses = [
        ael.Use(ref.component("rdb")) {
            via = [ref.interface("rdb_binary_format")]
            purpose = "Reuses the exact RDB decoder primitives and deep payload sanitizer so checker and server never drift."
        }
        ael.Use(ref.component("rio")) {
            via = [ref.interface("rio_stream_api")]
            purpose = "Reads RDB files with streaming progress and CRC64 verification callbacks."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Initializes PRNG state via mt19937-64.h before running standalone RDB decoding."
        }
        ael.Use(ref.component("server")) {
            purpose = "Reuses server object/type definitions and startup flags via server.h as a multi-call server binary."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("aof")) {
            reason = "RDB checker inspects binary RDB payloads only and does not parse AOF RESP tails or manifests."
        }
        ael.Forbid(ref.component("bio")) {
            reason = "Offline RDB verification runs synchronously in a single process without BIO worker threads."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "check_aof delegates RDB preambles to check_rdb, never the reverse."
        }
    ]
}

ael.Component("check_aof") {
    parent = ref.component("persistence")
    runtime = "multicall_cli"
    title = "AOF integrity checker and repair tool (redis-check-aof)"
    statement = "Parses AOF files (including RDB preambles and MULTI/EXEC framing) offline to detect corruption, repair truncated tails, or truncate to a timestamp."
    implements = [ref.interface("check_aof_cli")]
    consumes = [ref.interface("check_rdb_cli"), ref.interface("aof_stream_format")]
    satisfies = [ref.requirement("offline_persistence_verification_and_repair")]
    preserves = [ref.invariant("check_aof_preserves_multi_atomicity")]
    uses = [
        ael.Use(ref.component("check_rdb")) {
            via = [ref.interface("check_rdb_cli")]
            purpose = "Delegates verification of an AOF file's leading REDIS binary RDB preamble before scanning RESP commands."
        }
        ael.Use(ref.component("server")) {
            purpose = "Shares server constants and multi-call dispatch declarations via server.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("aof")) {
            reason = "Offline AOF verification uses a standalone RESP/MULTI parser without booting server AOF state or manifest mutations."
        }
        ael.Forbid(ref.component("bio")) {
            reason = "Offline AOF repair runs synchronously on a single file without background I/O threads."
        }
    ]
}

# =============================================================================
# Seeded file ownership bindings & system-wide verifier/package bindings
# =============================================================================

impl.Bind(ref.component("anet")) {
    owns = [impl.glob("src/anet.*")]
}

impl.Bind(ref.component("ae")) {
    owns = [impl.glob("src/ae*")]
}

impl.Bind(ref.component("bio")) {
    owns = [impl.glob("src/bio.*")]
}

impl.Bind(ref.component("rio")) {
    owns = [impl.glob("src/rio.*")]
}

impl.Bind(ref.component("rdb")) {
    owns = [impl.glob("src/rdb.*")]
}

impl.Bind(ref.component("aof")) {
    owns = [impl.glob("src/aof.c")]
}

impl.Bind(ref.component("check_rdb")) {
    owns = [impl.glob("src/redis-check-rdb.c")]
}

impl.Bind(ref.component("check_aof")) {
    owns = [impl.glob("src/redis-check-aof.c")]
}

# --- External package bindings ---

impl.Bind(ref.component("dep_jemalloc")) {
    packages = ["jemalloc/jemalloc.h"]
}

impl.Bind(ref.component("dep_lua")) {
    packages = ["lua.h", "lauxlib.h", "lualib.h"]
}

impl.Bind(ref.component("dep_hiredis")) {
    packages = ["hiredis.h", "hiredis_ssl.h"]
}

impl.Bind(ref.component("dep_openssl")) {
    packages = ["openssl/ssl.h", "openssl/err.h", "openssl/conf.h", "openssl/pem.h", "openssl/rand.h"]
}

impl.Bind(ref.component("dep_systemd")) {
    packages = ["systemd/sd-daemon.h"]
}

# --- System-wide safety & security invariant verifier bindings ---

impl.Bind(ref.invariant("command_execution_serialized_on_main_thread")) {
    verified_by = [
        impl.file("tests/unit/multi.tcl", purpose = "Verifies atomic WATCH/MULTI/EXEC execution without concurrent interleaving.")
        impl.file("tests/unit/networking.tcl", purpose = "Exercises threaded I/O read/write handling with serialized command execution.")
        impl.file("tests/unit/moduleapi/blockonbackground.tcl", purpose = "Verifies background module threads serialize server mutations under the module GIL.")
    ]
}

impl.Bind(ref.invariant("acl_enforced_before_command_execution")) {
    verified_by = [
        impl.file("tests/unit/acl.tcl", purpose = "Exercises ACL user rules, command categories, key patterns, and Pub/Sub channel enforcement.")
        impl.file("tests/unit/auth.tcl", purpose = "Verifies pre-authentication rejection and requirepass/AUTH enforcement.")
    ]
}

impl.Bind(ref.invariant("maxmemory_and_client_buffer_bounds_enforced")) {
    verified_by = [
        impl.file("tests/unit/maxmemory.tcl", purpose = "Exercises maxmemory eviction policies and OOM rejection on CMD_DENYOOM writes.")
        impl.file("tests/unit/client-eviction.tcl", purpose = "Verifies maxmemory-clients client eviction caps.")
        impl.file("tests/unit/obuf-limits.tcl", purpose = "Verifies client-output-buffer-limit soft and hard disconnection caps.")
    ]
}

impl.Bind(ref.invariant("lua_sandbox_blocks_bytecode_and_os_escape")) {
    verified_by = [
        impl.file("tests/unit/scripting.tcl", purpose = "Verifies Lua global isolation, read-only tables, and disabled unsafe libraries.")
        impl.file("tests/unit/functions.tcl", purpose = "Exercises Redis Functions Lua engine isolation and execution boundaries.")
    ]
}
