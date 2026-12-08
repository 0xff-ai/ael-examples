# Redis system map: global intent, external dependencies, cross-cutting
# invariants, boundary interfaces, flows, tradeoffs, and decisions.
#
# Subsystem slices live in .ael/<subsystem>/*.k. `src/` is a flat C tree, so
# component boundaries follow responsibility and per-binary Makefile object
# lists. `server.h` is an umbrella header transitively including nearly every
# library header, so `forbids` target genuinely isolated leaves (libs,
# event_loop, cli_tools, modules) that never include it.

import ael
import ael.impl
import ael.ref
import ext

# ---------------------------------------------------------------------------
# Requirements
# ---------------------------------------------------------------------------

ael.Requirement("resp_command_service") {
    title = "RESP command service"
    statement = "Serves keyspace commands to many concurrent clients over RESP2/RESP3 with single-command atomicity."
}

ael.Requirement("durable_persistence") {
    title = "Durable persistence"
    statement = "Persists the dataset through RDB snapshots and the multi-part AOF so a restart reloads acknowledged writes."
    description = "Durability strength depends on appendfsync: always loses nothing acknowledged, everysec up to 1-2s, no relies on the OS."
}

ael.Requirement("async_replication") {
    title = "Async replication"
    statement = "Streams every dataset mutation from a master to replicas, resuming with partial resync after link loss."
}

ael.Requirement("automatic_failover") {
    title = "Automatic failover"
    statement = "Promotes a replica when a master fails, via Sentinel quorum or Redis Cluster replica election."
}

ael.Requirement("module_extensibility") {
    title = "Module extensibility"
    statement = "Loads native modules at runtime that add commands, data types, hooks, and blocking operations."
}

ael.Requirement("access_control") {
    title = "ACL security"
    statement = "Authenticates connections as ACL users and restricts commands, keys, and channels per user."
}

ael.Requirement("server_side_scripting") {
    title = "Server-side scripting"
    statement = "Executes Lua EVAL scripts and persisted FUNCTION libraries atomically against the dataset."
}

# ---------------------------------------------------------------------------
# External dependencies (vendored under deps/, ignored by ownership)
# ---------------------------------------------------------------------------

ael.Component("lua") {
    title = "Lua 5.1 interpreter"
    external = True
    statement = "Vendored Lua 5.1 interpreter embedded by the scripting engine."
}

impl.Bind(ref.component("lua")) {
    packages = ["lua.h", "lauxlib.h", "lualib.h"]
}

ael.Component("hiredis") {
    title = "hiredis client library"
    external = True
    statement = "Vendored hiredis client library used by redis-cli, redis-benchmark, and Sentinel."
}

impl.Bind(ref.component("hiredis")) {
    packages = ["hiredis.h", "async.h", "hiredis_ssl.h", "sdscompat.h", "read.h"]
}

ael.Component("linenoise") {
    title = "linenoise line editor"
    external = True
    statement = "Vendored line-editing library used only by the interactive redis-cli prompt."
}

impl.Bind(ref.component("linenoise")) {
    packages = ["linenoise.h"]
}

ael.Component("hdr_histogram") {
    title = "HdrHistogram latency tracker"
    external = True
    statement = "Vendored HdrHistogram used for per-command latency percentiles and redis-benchmark reports."
}

impl.Bind(ref.component("hdr_histogram")) {
    packages = ["hdr_histogram.h", "hdr_alloc.h"]
}

# ---------------------------------------------------------------------------
# Constraints & assumptions
# ---------------------------------------------------------------------------

ael.Constraint("single_threaded_dataset") {
    title = "Single-threaded dataset"
    category = "platform"
    statement = "Only the main event-loop thread (or a module thread holding the module GIL) reads or mutates the keyspace."
    description = "I/O threads only read/parse queries and write reply buffers while the main thread waits at a fan-in barrier; bio threads only fsync, close fds, and free already-unlinked objects."
    scope = [ref.component("server"), ref.component("networking"), ref.component("keyspace"), ref.component("background_jobs"), ref.component("module_api")]
}

ael.Constraint("posix_fork_snapshots") {
    title = "POSIX fork snapshots"
    category = "platform"
    statement = "Background RDB saves, AOF rewrites, and diskless replication snapshot the dataset by forking the server process."
    scope = [ref.component("persistence"), ref.component("replication"), ref.component("server")]
}

ael.Assumption("fork_copy_on_write") {
    title = "Copy-on-write fork"
    statement = "fork() shares parent pages copy-on-write so the child observes a frozen point-in-time dataset."
    if_broken = "Snapshots would be inconsistent or fork would double memory and stall; RDB/AOF rewrite and full sync become unsafe."
}

ael.Assumption("cow_memory_headroom") {
    title = "COW memory headroom"
    statement = "Host RAM has sufficient headroom for pages dirtied by parent writes while a forked snapshot child runs."
    if_broken = "Write-heavy workloads during BGSAVE or AOF rewrite trigger the OS OOM killer."
}

ael.Assumption("fsync_persists_to_media") {
    title = "Fsync persists to media"
    statement = "fsync/fdatasync returns only after written data reaches stable storage."
    if_broken = "appendfsync always and RDB temp-file fsync no longer protect acknowledged writes across power loss."
}

ael.Assumption("everysec_fsync_within_2s") {
    title = "Two-second fsync window"
    statement = "Under appendfsync=everysec, the bio fsync worker completes fdatasync within two seconds."
    if_broken = "flushAppendOnlyFile postpones writes up to 2s and then blocks the main event loop on write(2) contention."
}

ael.Assumption("rename_is_atomic") {
    title = "Atomic POSIX rename"
    statement = "rename(2) atomically replaces the destination path on the same filesystem."
    if_broken = "A crash during RDB save, AOF manifest update, or CONFIG REWRITE could leave a truncated or missing file."
}

ael.Assumption("modules_are_trusted") {
    title = "Trusted in-process modules"
    statement = "Loaded modules run in-process with full memory access and follow the GIL and context rules of redismodule.h."
    if_broken = "A misbehaving module can corrupt the keyspace, deadlock the event loop, or bypass ACL checks; nothing isolates it."
}

# ---------------------------------------------------------------------------
# Global invariants
# ---------------------------------------------------------------------------

ael.Invariant("main_thread_owns_dataset") {
    title = "Main thread owns dataset"
    category = "safety"
    statement = "Keyspace reads and writes and command execution happen only on the main thread or under the module GIL."
    scope = [ref.component("server"), ref.component("networking"), ref.component("keyspace"), ref.component("background_jobs"), ref.component("module_api")]
}

impl.Bind(ref.invariant("main_thread_owns_dataset")) {
    verified_by = [
        impl.file("tests/unit/lazyfree.tcl", purpose = "Verifies BIO_LAZY_FREE only frees objects already unlinked on main_loop.")
        impl.file("tests/unit/moduleapi/blockedclient.tcl", purpose = "Verifies module threads serialize keyspace access via moduleGIL.")
    ]
}

ael.Invariant("io_threads_no_keyspace_access") {
    title = "I/O threads never touch keyspace"
    category = "safety"
    statement = "When io-threads > 1, worker threads only parse socket reads or flush non-replica reply buffers and never execute commands or touch keyspace dicts."
    scope = [ref.component("networking"), ref.component("keyspace"), ref.component("server")]
    when = [ael.ConfigGate { config = ref.component("networking").config("io_threads"), any_of = ["2-128"] }]
}

impl.Bind(ref.invariant("io_threads_no_keyspace_access")) {
    verified_by = [impl.file("tests/unit/networking.tcl"), impl.file("tests/unit/protocol.tcl")]
}

ael.Invariant("aof_always_durable") {
    title = "AOF always durable before reply"
    category = "safety"
    statement = "With appendonly=yes and appendfsync=always, every acknowledged mutation is written and fdatasynced to media before any client reply leaves."
    scope = [ref.component("persistence"), ref.component("server"), ref.component("networking")]
    when = [
        ael.ConfigGate { config = ref.component("persistence").config("appendonly"), any_of = ["yes"] }
        ael.ConfigGate { config = ref.component("persistence").config("appendfsync"), any_of = ["always"] }
    ]
    assumes = [ref.assumption("fsync_persists_to_media")]
}

impl.Bind(ref.invariant("aof_always_durable")) {
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Verifies appendfsync=always reaches media before replies leave and exits on sync failure.")]
}

ael.Invariant("watched_key_aborts_exec") {
    title = "WATCH mutation aborts EXEC"
    category = "consistency"
    statement = "EXEC aborts with EXECABORT on queue errors, returns a null array if any WATCHed key changed or expired, and otherwise executes every queued command without rolling back per-command runtime errors."
    scope = [ref.component("server"), ref.component("keyspace")]
}

impl.Bind(ref.invariant("watched_key_aborts_exec")) {
    verified_by = [impl.file("tests/unit/multi.tcl")]
}

ael.Invariant("propagation_matches_execution") {
    title = "Propagation matches execution"
    category = "consistency"
    statement = "Effects reach the AOF and replicas in execution order, and multi-effect commands are wrapped in MULTI/EXEC."
    description = "Lazy expiry and eviction DELs use the same propagation queue as client commands."
    scope = [ref.component("server"), ref.component("persistence"), ref.component("replication"), ref.component("keyspace"), ref.component("scripting"), ref.component("module_api")]
}

impl.Bind(ref.invariant("propagation_matches_execution")) {
    verified_by = [impl.file("tests/unit/multi.tcl"), impl.file("tests/unit/maxmemory.tcl"), impl.file("tests/unit/moduleapi/propagate.tcl")]
}

ael.Invariant("replica_dataset_follows_master") {
    title = "Replica follows master"
    category = "consistency"
    statement = "Replicas never expire or evict keys on their own; they apply the DELs the master synthesizes."
    scope = [ref.component("keyspace"), ref.component("replication")]
    when = [ael.ConfigGate { config = ref.component("keyspace").config("replica_ignore_maxmemory"), any_of = ["yes"] }]
}

impl.Bind(ref.invariant("replica_dataset_follows_master")) {
    verified_by = [impl.file("tests/unit/expire.tcl")]
}

ael.Invariant("paused_dataset_is_static") {
    title = "Paused dataset static"
    category = "consistency"
    statement = "While clients are paused for writes, the dataset does not change through expiry, eviction, or propagation."
    scope = [ref.component("networking"), ref.component("keyspace"), ref.component("server"), ref.component("replication")]
}

impl.Bind(ref.invariant("paused_dataset_is_static")) {
    verified_by = [impl.file("tests/unit/pause.tcl")]
}

ael.Invariant("single_snapshot_child") {
    title = "Single snapshot child"
    category = "safety"
    statement = "At most one mutually exclusive fork child (RDB, AOF rewrite, or module fork) runs at a time."
    scope = [ref.component("server"), ref.component("persistence"), ref.component("replication"), ref.component("module_api")]
    assumes = [ref.assumption("fork_copy_on_write"), ref.assumption("cow_memory_headroom")]
}

impl.Bind(ref.invariant("single_snapshot_child")) {
    verified_by = [impl.file("tests/unit/aofrw.tcl", purpose = "Verifies mutual exclusion and scheduling between BGSAVE and BGREWRITEAOF children.")]
}

ael.Invariant("acl_checked_before_execution") {
    title = "ACL checked before execution"
    category = "security"
    statement = "Every client command, queued EXEC command, and script redis.call passes ACLCheckAllPerm for the effective user before call() runs it."
    description = "Module RM_Call checks ACLs only when the 'C' flag is set; master link and AOF fake clients have user == NULL and bypass ACL checks."
    scope = [ref.component("server"), ref.component("acl"), ref.component("scripting"), ref.component("module_api")]
}

impl.Bind(ref.invariant("acl_checked_before_execution")) {
    verified_by = [impl.file("tests/unit/acl.tcl"), impl.file("tests/unit/moduleapi/aclcheck.tcl")]
}

ael.Invariant("atomic_durable_file_replace") {
    title = "Atomic durable file replace"
    category = "safety"
    statement = "RDB files, the AOF manifest, and rewritten AOF bases are written to a temp file, fsynced, then renamed into place."
    description = "Exception: cluster nodes.conf is rewritten in place with newline padding and ftruncate rather than via temp-file rename."
    scope = [ref.component("persistence")]
    assumes = [ref.assumption("rename_is_atomic"), ref.assumption("fsync_persists_to_media")]
}

impl.Bind(ref.invariant("atomic_durable_file_replace")) {
    verified_by = [
        impl.file("tests/integration/aof-multi-part.tcl", purpose = "Verifies atomic temp-file fsync+rename publication for AOF manifests and BASE files.")
        impl.file("tests/integration/rdb.tcl", purpose = "Verifies atomic temp-file fsync+rename replacement for RDB snapshots.")
    ]
}

ael.Invariant("corrupt_payload_never_crashes") {
    title = "Sanitized dump validation"
    category = "security"
    statement = "When sanitize-dump-payload demands it, RESTORE and RDB payloads are deep-validated so corrupt encodings are rejected instead of crashing."
    description = "With sanitize-dump-payload=yes every RDB and RESTORE load is validated; with clients only non-master RESTORE is checked."
    scope = [ref.component("persistence"), ref.component("libs")]
    when = [ael.ConfigGate { config = ref.component("persistence").config("sanitize_dump_payload"), any_of = ["yes", "clients"] }]
}

impl.Bind(ref.invariant("corrupt_payload_never_crashes")) {
    verified_by = [
        impl.file("tests/integration/corrupt-dump.tcl", purpose = "Regression suite of malformed RDB/RESTORE payloads rejected cleanly.")
        impl.file("tests/integration/corrupt-dump-fuzzer.tcl", purpose = "Fuzzes compact encodings under sanitize-dump-payload to ensure zero crashes.")
    ]
}

ael.Invariant("script_atomicity") {
    title = "Atomic script execution"
    category = "consistency"
    statement = "Scripts and functions run without interleaving other clients' writes, and a script that has written cannot be killed."
    scope = [ref.component("scripting"), ref.component("server")]
}

impl.Bind(ref.invariant("script_atomicity")) {
    verified_by = [impl.file("tests/unit/scripting.tcl"), impl.file("tests/unit/functions.tcl")]
}

# ---------------------------------------------------------------------------
# Boundary interfaces (wire protocols, durable formats, plugin ABI)
# ---------------------------------------------------------------------------

ext.WireFormat("resp_protocol") {
    title = "RESP3 wire protocol"
    mechanism = "wire"
    min_version = "RESP2 (opt-in RESP3 via HELLO 3)"
    magic = "Leading type byte (*, $, +, -, :, _, #, ,, (, !, =, %, ~, >) with CRLF framing or inline text"
    integrity = "Length-prefixed bulk/array framing bounded by PROTO_INLINE_MAX_SIZE (64KB), proto-max-bulk-len, and client-query-buffer-limit"
    compatibility = "RESP2 is the default for every connection; RESP3 is opt-in via HELLO 3. Inline commands remain accepted."
    statement = "Request/response protocol clients, replicas, and redis-cli use: multibulk or inline requests, typed RESP replies."
}

ael.Interface("command_table") {
    title = "Command table ABI"
    mechanism = "api"
    compatibility = "Command names, arity, flags, ACL categories, and key specs are user-visible contracts exposed by COMMAND/COMMAND DOCS."
    statement = "Generated redisCommandTable describing every command, subcommand, key spec, and flag the dispatcher enforces."
}

impl.Bind(ref.interface("command_table")) {
    code = [
        impl.file("src/commands.c", purpose = "Generated command table produced from src/commands/*.json; never hand-edit.")
        impl.file("utils/generate-command-code.py", purpose = "Regenerates src/commands.c from src/commands/*.json command specs.")
    ]
}

ext.WireFormat("rdb_format") {
    title = "RDB snapshot format"
    mechanism = "format"
    min_version = "RDB_VERSION 1..10 (rejects newer)"
    magic = "ASCII header 'REDIS%04d' followed by typed opcodes and 0xFF EOF marker"
    integrity = "Trailing 8-byte CRC64 checksum (when rdbchecksum=yes) plus optional deep compact-encoding validation via sanitize-dump-payload"
    compatibility = "Loads every version 1..RDB_VERSION (10); refuses newer files. RDB_TYPE_* and RDB_OPCODE_* numbers are append-only."
    statement = "Binary point-in-time snapshot: 'REDIS%04d' header, aux fields, per-db key/value records, functions, module aux, CRC64 trailer."
    description = "Also carries DUMP/RESTORE payloads, full-sync transfers, and RDB-preamble AOF BASE files. Adding a type requires updating rdbIsObjectType()."
}

ext.WireFormat("aof_format") {
    title = "Multi-part AOF format"
    mechanism = "format"
    min_version = "Redis 7.0 multi-part manifest (auto-upgrades legacy single appendonly.aof)"
    magic = "Manifest lines 'file <name> seq <n> type <b|i|h>'; BASE starts with 'REDIS' (RDB preamble) or RESP '*' command frames"
    integrity = "Atomic manifest temp-file fsync+rename; strict parser rejects corrupt or mid-sequence truncated files, allowing tail truncation only on the last INCR when aof-load-truncated=yes"
    compatibility = "Upgrades a legacy single appendonly.aof into the multi-part layout on first start (aofUpgradePrepare); the upgrade is restartable."
    statement = "Multi-part AOF: a manifest naming one BASE file (RDB-preamble or RESP) plus ordered INCR files of RESP commands."
    description = "History files are unlinked in bio after manifest publication; optional '#TS:' annotations support point-in-time truncation."
}

ext.WireFormat("replication_stream") {
    title = "PSYNC2 replication wire"
    mechanism = "wire"
    min_version = "PSYNC2 (with legacy SYNC compatibility via CLIENT_PRE_PSYNC)"
    magic = "PSYNC <replid|?> <offset> -> +CONTINUE <replid> or +FULLRESYNC <replid> <offset> followed by bulk/$EOF RDB and RESP command stream"
    integrity = "Dual replid/replid2 + second_replid_offset continuity guard, monotonic master_repl_offset, 40-byte random EOF delimiter for diskless RDB, and periodic REPLCONF ACK offsets"
    compatibility = "PSYNC2 (replid + replid2 offset) with fallback to full resync; capabilities negotiated via REPLCONF capa eof/psync2."
    statement = "Master-to-replica protocol: PSYNC handshake, +FULLRESYNC RDB transfer or +CONTINUE backlog, then the RESP command stream."
    description = "Sub-replicas proxy the master's identical byte stream so offsets and replids match the top master."
}

ext.WireFormat("cluster_bus") {
    title = "Cluster gossip bus"
    mechanism = "wire"
    min_version = "CLUSTER_PROTO_VER 1"
    magic = "4-byte ASCII signature 'RCmb' with big-endian totlen, ver, port, and clusterMsg type header"
    integrity = "clusterProcessPacket validates signature, totlen against packet type, and sender identity before applying gossip or vote updates"
    compatibility = "Binary clusterMsg with signature 'RCmb' and CLUSTER_PROTO_VER 1; new data travels in typed ping extensions so older nodes skip it."
    statement = "Node-to-node gossip, failure reports, failover votes, slot UPDATEs, and pubsub forwarding on the cluster bus port."
}

ael.Interface("module_abi") {
    title = "RedisModule C ABI"
    mechanism = "plugin"
    compatibility = "REDISMODULE_APIVER_1; functions are resolved by name via RedisModule_GetApi so new APIs never break old binaries. Type method version 4."
    statement = "C plugin ABI in redismodule.h: RedisModule_OnLoad entry, RM_* function table, module types, and server events."
}

impl.Bind(ref.interface("module_abi")) {
    code = [impl.file("src/redismodule.h", purpose = "Public C ABI header; modules must check RedisModule_* pointers for NULL before calling APIs newer than the running server.")]
}

ext.WireFormat("config_file") {
    title = "Configuration file format"
    mechanism = "format"
    min_version = "redis.conf / sentinel.conf directive syntax (deprecated aliases preserved)"
    magic = "Line-oriented quoted-argument directives with '# Generated by CONFIG REWRITE' boundary marker"
    integrity = "CONFIG REWRITE validates all changes before writing a temp file, fsyncing, and renaming over the live config file"
    compatibility = "Deprecated directive names stay accepted as aliases (e.g. slave-read-only); CONFIG REWRITE preserves unknown lines and comments."
    statement = "redis.conf/sentinel.conf directive files loaded at boot and optionally rewritten by CONFIG REWRITE."
}

# ---------------------------------------------------------------------------
# Cross-cutting flows
# ---------------------------------------------------------------------------

ael.Flow("command_execution") {
    title = "Command execution pipeline"
    mode = "pipeline"
    trigger = ref.component("networking").operation("read_query")
    statement = "Reads a client query, gates it, executes it atomically, propagates effects, flushes AOF, then writes the reply."
    steps = [
        ael.Step(ref.component("networking").operation("read_query")) { action = "Parse RESP into argv (on main thread or I/O thread fan-out)." }
        ael.Step(ref.component("server").operation("process_command")) { action = "Lookup, arity, auth, ACL, cluster redirect, OOM, MISCONF, replica-ro, pause gates." }
        ael.Step(ref.component("server").operation("call")) { action = "Run command proc, record stats/slowlog, queue effects in also_propagate." }
        ael.Step(ref.component("server").operation("propagate_pending")) { action = "Drain queued effects to aof_buf and shared replication backlog." }
        ael.Step(ref.component("server").operation("before_sleep")) { action = "Flush AOF buffer per appendfsync policy, then fan out client reply writes." }
    ]
    satisfies = [ref.requirement("resp_command_service")]
    preserves = [
        ref.invariant("propagation_matches_execution")
        ref.invariant("acl_checked_before_execution")
        ref.invariant("aof_always_durable")
        ref.invariant("io_threads_no_keyspace_access")
    ]
}

ael.Flow("startup_recovery") {
    title = "Startup dataset recovery"
    mode = "recovery"
    trigger = "Server process start (main) after clean shutdown or crash."
    recovers = [ref.component("keyspace").state("keyspace"), ref.component("replication").state("replication_identity")]
    statement = "Rebuilds the keyspace at boot exclusively from AOF when appendonly=yes, otherwise from RDB, restoring replication identity."
    steps = [
        ael.Step(ref.component("server").operation("main")) { action = "Load config, initialize subsystems, and branch in loadDataFromDisk() on appendonly." }
        ael.Step(ref.component("persistence").operation("aof_load")) { action = "Branch A (appendonly=yes): upgrade legacy AOF if needed, load manifest, replay BASE then ordered INCR files." }
        ael.Step(ref.component("persistence").operation("rdb_load")) { action = "Branch B (appendonly=no): load dump.rdb, validate encodings/CRC64, and restore replication aux fields." }
    ]
    satisfies = [ref.requirement("durable_persistence")]
    preserves = [ref.invariant("atomic_durable_file_replace"), ref.invariant("corrupt_payload_never_crashes")]
}

impl.Bind(ref.flow("startup_recovery")) {
    code = [impl.symbol("loadDataFromDisk", file = "src/server.c", purpose = "Branches on server.aof_state == AOF_ON: replays AOF manifest (BASE then INCRs) superseding dump.rdb, else runs rdbLoad() restoring keys and repl-id/repl-offset aux fields.")]
}

ael.Flow("full_resync") {
    title = "Full resync pipeline"
    mode = "pipeline"
    trigger = ref.component("replication").operation("psync_master")
    statement = "Serves a replica that fails PSYNC2 continuity by snapshotting via fork, transferring the RDB, then handing off to the live replication buffer."
    steps = [
        ael.Step(ref.component("replication").operation("psync_master")) { action = "Validate dual replids/backlog; on miss enqueue replica for BGSAVE and send +FULLRESYNC <replid> <offset>." }
        ael.Step(ref.component("persistence").operation("rdb_bgsave")) { action = "Fork an RDB child to disk or directly to replica sockets (diskless)." }
        ael.Step(ref.component("replication").operation("handoff_full_resync")) { action = "On child exit open RDB bulk transfer or wait for diskless REPLCONF ACK before installing buffered write handler." }
        ael.Step(ref.component("replication").operation("replica_sync")) { action = "Replica loads RDB, switches to CONNECTED, and applies buffered commands from the snapshot offset." }
    ]
    satisfies = [ref.requirement("async_replication")]
    preserves = [ref.invariant("single_snapshot_child"), ref.invariant("propagation_matches_execution")]
}

ael.Flow("aof_rewrite") {
    title = "Multi-part AOF rewrite"
    mode = "pipeline"
    trigger = ref.component("persistence").operation("aof_rewrite")
    statement = "Compacts the AOF by opening a new INCR file, forking a child to write a new BASE, and atomically publishing the updated manifest."
    steps = [
        ael.Step(ref.component("persistence").operation("aof_rewrite")) { action = "Flush aof_buf, atomically open/persist a new INCR file, and fork child writing temp BASE." }
        ael.Step(ref.component("server").operation("check_children_done")) { action = "Reap the rewrite child and dispatch its exit status to backgroundRewriteDoneHandler." }
        ael.Step(ref.component("persistence").operation("aof_rewrite_done")) { action = "Rename temp BASE, mark prior BASE/INCR as history, atomically publish manifest, and unlink history in bio." }
    ]
    satisfies = [ref.requirement("durable_persistence")]
    preserves = [ref.invariant("atomic_durable_file_replace"), ref.invariant("single_snapshot_child")]
}

impl.Bind(ref.flow("aof_rewrite")) {
    code = [impl.symbol("openNewIncrAofForAppend", file = "src/aof.c", purpose = "Atomically rotates and persists a new INCR file before fork so live writes never touch superseded files while child abort or persist failure keeps the prior manifest authoritative.")]
}

# ---------------------------------------------------------------------------
# Decisions & tradeoffs
# ---------------------------------------------------------------------------

ael.Decision("single_threaded_execution") {
    title = "Single-threaded command execution"
    statement = "Execute every command on one event-loop thread; offload only socket I/O and slow frees to helper threads."
    rationale = "Single-threaded execution gives per-command atomicity and lock-free data structures at the cost of capping single-instance CPU scaling to one execution core."
    governs = [ref.component("server"), ref.component("networking"), ref.component("keyspace"), ref.component("background_jobs")]
    motivated_by = [ref.constraint("single_threaded_dataset")]
    rejected_alternatives = {
        fine_grained_locking = "Per-key or per-dict locks add contention and break MULTI/Lua atomicity guarantees without changing the memory-bound profile."
        io_threads_execute_commands = "Letting I/O threads run commands would race on the keyspace; they only parse and write, gated by io_threads_op."
    }
}

ael.Decision("effects_replication") {
    title = "Effect-based replication"
    statement = "Replicate and persist the effects a command produced (via alsoPropagate) rather than re-running scripts or nondeterministic commands."
    rationale = "Effect replication guarantees identical state across replicas and AOF replays at the cost of larger replication bandwidth for write-amplifying scripts."
    governs = [ref.component("server"), ref.component("scripting"), ref.component("replication"), ref.component("persistence")]
    motivated_by = [ref.invariant("propagation_matches_execution")]
    rejected_alternatives = {
        verbatim_script_replication = "Re-running EVAL on replicas required deterministic scripts and broke with time/random-dependent logic; removed in favour of effects."
        replica_local_expiry = "Replicas expiring independently would diverge from the master's history and break PSYNC offsets."
    }
}

ael.Decision("fork_based_snapshots") {
    title = "Fork copy-on-write snapshots"
    statement = "Produce RDB snapshots and AOF rewrites in a forked child that relies on copy-on-write instead of iterating the live dataset."
    rationale = "The child sees a frozen dataset without hot-path locking or versioning, paying fork page-table setup latency and COW memory amplification during heavy writes."
    governs = [ref.component("persistence"), ref.component("server")]
    assumes = [ref.assumption("fork_copy_on_write"), ref.assumption("cow_memory_headroom")]
    motivated_by = [ref.constraint("posix_fork_snapshots")]
    rejected_alternatives = {
        incremental_mvcc_snapshot = "Would require per-object versioning and slow every write path."
        blocking_save = "SAVE stalls all clients for the entire dump; reserved for explicit admin saves and shutdown."
    }
}

ael.Decision("generated_command_table") {
    title = "Generated command table"
    statement = "Author command metadata as JSON under src/commands/ and generate src/commands.c instead of editing the C table."
    rationale = "One source of truth drives the dispatcher, ACL categories, key specs, and COMMAND DOCS at the cost of a Python codegen step on command changes."
    governs = [ref.component("server"), ref.interface("command_table")]
    rejected_alternatives = {
        hand_written_table = "The pre-7.0 hand-maintained table drifted from documentation and lacked key specs for ACL and cluster routing."
    }
}

ael.Tradeoff("aof_fsync_durability_vs_latency") {
    title = "AOF fsync durability vs latency"
    statement = "appendfsync=everysec trades up to 1-2s of crash-loss window for non-blocking main-loop throughput."
    rationale = "Synchronous fdatasync on every iteration bounds throughput to disk IOPS, whereas delegating fsync to bio risks losing writes buffered in page cache on power loss."
    via = [ref.component("persistence").config("appendfsync")]
    assumes = [ref.assumption("fsync_persists_to_media"), ref.assumption("everysec_fsync_within_2s")]
    sides = [
        ael.TradeoffSide {
            item = ref.requirement("resp_command_service")
            direction = "improves"
            explanation = "Main loop writes to OS page cache and hands fdatasync to a bio worker instead of blocking replies."
        }
        ael.TradeoffSide {
            item = ref.requirement("durable_persistence")
            direction = "degrades"
            explanation = "A power failure can lose up to 1-2s of acknowledged writes not yet fdatasynced to media."
        }
    ]
}

ael.Tradeoff("async_replication_vs_durability") {
    title = "Async replication vs failover loss"
    statement = "Asynchronous command streaming keeps master write latency independent of replica RTT at the cost of losing unshipped writes on ungraceful failover."
    rationale = "Waiting for replica acknowledgments on every write would add network RTT to the single-threaded event loop; callers opt in explicitly via WAIT or min-replicas-to-write."
    via = [ref.interface("replication_stream")]
    sides = [
        ael.TradeoffSide {
            item = ref.requirement("resp_command_service")
            direction = "improves"
            explanation = "Master replies immediately after local execution and AOF policy without waiting on replica sockets."
        }
        ael.TradeoffSide {
            item = ref.requirement("automatic_failover")
            direction = "degrades"
            explanation = "A sudden master crash can promote a replica missing the tail of acknowledged master writes."
        }
    ]
}

ael.Tradeoff("snapshot_fork_cow_vs_mvcc") {
    title = "Fork COW vs hot-path overhead"
    statement = "Fork-based copy-on-write snapshots preserve lock-free single-threaded write speed at the cost of fork latency and COW memory amplification."
    rationale = "Avoiding per-object MVCC headers keeps base memory low and reads/writes direct, while write bursts during BGSAVE or AOF rewrite duplicate modified 4KB pages."
    via = [ref.decision("fork_based_snapshots")]
    assumes = [ref.assumption("fork_copy_on_write"), ref.assumption("cow_memory_headroom")]
    sides = [
        ael.TradeoffSide {
            item = ref.requirement("resp_command_service")
            direction = "improves"
            explanation = "Zero locking or version-chain indirection on every keyspace read and write."
        }
        ael.TradeoffSide {
            item = ref.requirement("durable_persistence")
            direction = "degrades"
            explanation = "Heavy concurrent writes during snapshot children can spike RSS up to 2x and stall briefly on fork()."
        }
    ]
}
