import ael
import ael.impl
import ael.ref
import ext

ael.Component("server") {
    title = "Core server runtime"
    runtime = "main_loop of redis-server"
    statement = "Boots the process and owns command dispatch, effect propagation, MULTI/WATCH transactions, cron, fork lifecycle, shutdown, and runtime configuration."
    implements = [ref.interface("command_table"), ref.interface("config_file")]
    uses = [
        ael.Use(ref.component("event_loop")) { purpose = "Runs aeMain with beforeSleep/afterSleep hooks and serverCron timer." }
        ael.Use(ref.component("networking")) { purpose = "Receives parsed clients and queues replies." }
        ael.Use(ref.component("keyspace")) { purpose = "Command procs read and write databases; cron drives active expire and defrag." }
        ael.Use(ref.component("datatypes")) { purpose = "Dispatches type-specific command procs from the command table." }
        ael.Use(ref.component("persistence")) { purpose = "Feeds the AOF, schedules BGSAVE/BGREWRITEAOF, and loads data at boot." }
        ael.Use(ref.component("replication")) { purpose = "Feeds replicas and enforces min-replicas and replica-read-only gates." }
        ael.Use(ref.component("cluster")) { purpose = "Redirects commands for slots this node does not serve." }
        ael.Use(ref.component("acl")) { purpose = "Authorizes every command before execution and again inside EXEC." }
        ael.Use(ref.component("scripting")) { purpose = "EVAL/FCALL procs and busy-script handling." }
        ael.Use(ref.component("module_api")) { purpose = "Command filters, server events, and the module GIL around sleep." }
        ael.Use(ref.component("pubsub")) { purpose = "Keyspace notifications and tracking invalidations after writes." }
        ael.Use(ref.component("background_jobs")) { purpose = "Starts bio threads at init and kills them on crash." }
        ael.Use(ref.component("libs")) { purpose = "Core data structures and allocator." }
        ael.Use(ref.component("lua")) { purpose = "server.h exposes lua_State in shared structs." }
        ael.Use(ref.component("hdr_histogram")) { purpose = "Per-command latency histograms." }
    ]
    forbids = [
        ael.Forbid(ref.component("modules")) { reason = "Example modules are loaded at runtime through the ABI; the server never compiles against them." }
        ael.Forbid(ref.component("utils")) { reason = "Offline tooling and experiments are never linked into the server." }
    ]
    satisfies = [ref.requirement("resp_command_service")]
    preserves = [
        ref.invariant("propagation_matches_execution")
        ref.invariant("acl_checked_before_execution")
        ref.invariant("watched_key_aborts_exec")
        ref.invariant("aof_always_durable")
        ref.invariant("single_snapshot_child")
        ref.invariant("main_thread_owns_dataset")
        ref.invariant("paused_dataset_is_static")
        ref.invariant("script_atomicity")
    ]
}

impl.Bind(ref.component("server")) {
    owns = [
        impl.glob("src/server.*", purpose = "Core runtime (server.c) and umbrella header (server.h) shared across all server-side subsystems.")
        impl.glob("src/config.c", purpose = "Config file parsing, atomic CONFIG SET with rollback, and atomic CONFIG REWRITE.")
        impl.glob("src/commands.c", purpose = "Generated command table produced from src/commands/*.json; never hand-edit.")
        impl.glob("src/multi.c", purpose = "MULTI/EXEC/DISCARD transaction queueing and optimistic WATCH/UNWATCH CAS.")
        impl.glob("src/debug.c", purpose = "Protected DEBUG commands, crash backtraces, and assertion diagnostics.")
        impl.glob("src/latency.*", purpose = "Latency monitor samples, doctor diagnostics, and per-command HdrHistogram hooks.")
        impl.glob("src/slowlog.*", purpose = "Bounded ring buffer recording commands exceeding slowlog-log-slower-than.")
        impl.glob("src/sparkline.*", purpose = "ASCII sparkline rendering for latency graphs.")
        impl.glob("src/lolwut*", purpose = "LOLWUT version-specific generative art commands.")
        impl.glob("src/asciilogo.h", purpose = "Startup banner ASCII artwork.")
        impl.glob("src/childinfo.c", purpose = "Pipe IPC carrying COW memory stats from forked snapshot children back to main_loop.")
        impl.glob("src/syncio.c", purpose = "Blocking socket I/O helpers with millisecond deadlines used by MIGRATE and synchronous handshakes.")
    ]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("server"), "pending_propagation") {
    title = "Pending propagation queue"
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    statement = "server.also_propagate: ordered redisOp array of effects queued during the current outermost call()."
    preserves = [ref.invariant("propagation_matches_execution")]
}

ext.RedisState(ref.component("server"), "transaction_state") {
    title = "Client MULTI/WATCH state"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    phases = ["normal", "queuing", "dirty_cas", "dirty_exec", "executing"]
    transitions = [
        ael.Transition { from = "normal", to = "queuing", via = [ref.component("server").operation("multi_watch")], condition = "MULTI received outside an open transaction" }
        ael.Transition { from = "queuing", to = "dirty_exec", via = [ref.component("server").operation("queue_transaction_cmd")], condition = "command failed queue-time validation (flagTransaction sets CLIENT_DIRTY_EXEC)" }
        ael.Transition { from = "queuing", to = "dirty_cas", via = [ref.component("server").operation("multi_watch")], condition = "touchWatchedKey() or isWatchedKeyExpired() sets CLIENT_DIRTY_CAS" }
        ael.Transition { from = "queuing", to = "executing", via = [ref.component("server").operation("exec_transaction")], condition = "EXEC with neither CLIENT_DIRTY_EXEC nor CLIENT_DIRTY_CAS" }
        ael.Transition { from = "executing", to = "normal", via = [ref.component("server").operation("exec_transaction")], condition = "all queued commands executed; discardTransaction clears state" }
        ael.Transition { from = "dirty_cas", to = "normal", via = [ref.component("server").operation("exec_transaction"), ref.component("server").operation("discard_transaction")], condition = "EXEC returns null array or DISCARD clears transaction" }
        ael.Transition { from = "dirty_exec", to = "normal", via = [ref.component("server").operation("exec_transaction"), ref.component("server").operation("discard_transaction")], condition = "EXEC returns -EXECABORT or DISCARD clears transaction" }
        ael.Transition { from = "queuing", to = "normal", via = [ref.component("server").operation("discard_transaction")], condition = "DISCARD clears queue and unwatches keys" }
    ]
    statement = "Per-client c->mstate command queue, c->watched_keys list, and db->watched_keys map governing MULTI/WATCH/EXEC/DISCARD."
    preserves = [ref.invariant("watched_key_aborts_exec")]
}

ext.RedisState(ref.component("server"), "child_process") {
    title = "Active fork child state"
    form = "model"
    persistence = "kernel"
    access = "shared_read"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    phases = ["none", "rdb", "aof", "module"]
    transitions = [
        ael.Transition { from = "none", to = "rdb", via = [ref.component("server").operation("fork_child")], condition = "BGSAVE, save point, or full sync" }
        ael.Transition { from = "none", to = "aof", via = [ref.component("server").operation("fork_child")], condition = "BGREWRITEAOF or auto-rewrite" }
        ael.Transition { from = "none", to = "module", via = [ref.component("server").operation("fork_child")], condition = "RM_Fork" }
        ael.Transition { from = "rdb", to = "none", via = [ref.component("server").operation("check_children_done")] }
        ael.Transition { from = "aof", to = "none", via = [ref.component("server").operation("check_children_done")] }
        ael.Transition { from = "module", to = "none", via = [ref.component("server").operation("check_children_done")] }
    ]
    statement = "server.child_pid/child_type: the single active exclusive fork child plus its info pipe for COW stats."
    preserves = [ref.invariant("single_snapshot_child")]
}

ext.RedisState(ref.component("server"), "runtime_config") {
    title = "Runtime server configuration"
    form = "model"
    persistence = "memory"
    access = "shared_read"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    statement = "Fields of struct redisServer populated from standardConfig entries at boot and mutated atomically by CONFIG SET."
}

ext.RedisConfig(ref.component("server"), "protected_commands") {
    title = "Protected commands gate"
    set_at = "boot"
    runtime_mutable = False
    values = ["no", "yes", "local"]
    default = "no"
    statement = "enable-debug-command / enable-module-command gate DEBUG and MODULE (CMD_PROTECTED) per connection origin."
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("server"), "main") {
    title = "Server boot entrypoint"
    executor = "main_loop"
    statement = "Parses args and config, initializes subsystems, loads data from disk, and enters the aeMain event loop."
    calls = [ref.component("persistence").operation("aof_load"), ref.component("persistence").operation("rdb_load")]
    pre = ["Process starts with valid command-line arguments and readable config file if specified."]
    post = ["Subsystems initialized, dataset loaded from AOF or RDB, listeners bound, and aeMain running."]
    errors = {
        ConfigOrLoadFatal = "Invalid config directive, bind failure, or fatal AOF/RDB load error exits the process with code 1."
    }
    effects = { has = ["io", "blocking", "allocates"] }
}

impl.Bind(ref.component("server").operation("main")) {
    code = [
        impl.symbol("main", file = "src/server.c", purpose = "Dispatches argv[0] to redis-check-rdb/redis-check-aof or redis-sentinel/--sentinel, parses config, boots server, and runs aeMain.")
        impl.symbol("initServer", file = "src/server.c", purpose = "Initializes event loop, databases, shared objects, bio threads, listeners, and cron timer.")
        impl.symbol("loadDataFromDisk", file = "src/server.c", purpose = "Branches on server.aof_state == AOF_ON to load AOF manifest exclusively over dump.rdb, else loads RDB.")
    ]
}

ext.RedisOp(ref.component("server"), "process_command") {
    title = "Command gate and dispatch"
    interface = ref.interface("resp_protocol")
    executor = "main_loop"
    statement = "Validates and gates a parsed command, then queues it inside MULTI or executes it via call()."
    calls = [
        ref.component("acl").operation("check_permissions")
        ref.component("cluster").operation("route_command")
        ref.component("keyspace").operation("perform_evictions")
        ref.component("server").operation("queue_transaction_cmd")
        ref.component("server").operation("call")
    ]
    reads = [ref.component("server").state("runtime_config")]
    pre = ["Called on main_loop with c->argv populated; server.in_exec and server.in_script are 0 unless a script timed out."]
    post = [
        "A rejected command produces exactly one error reply and flags an open MULTI with CLIENT_DIRTY_EXEC."
        "Writes are refused with -MISCONF on a master after a failed BGSAVE (stop-writes-on-bgsave-error) or AOF write/bio-fsync error."
        "Writes are refused with -NOREPLICAS when fewer than min-replicas-to-write replicas acked within min-replicas-max-lag."
    ]
    errors = {
        NOAUTH = "authRequired(c) and the command lacks CMD_NO_AUTH."
        NOPERM = "ACLCheckAllPerm denied command, key, or channel; an ACL LOG entry is added."
        MOVED_ASK = "Cluster mode and the key's slot is served elsewhere; client is redirected."
        OOM = "maxmemory reached, eviction failed, and the command is DENYOOM (or any queued command in MULTI)."
        MISCONF = "Last background save or AOF write/fsync failed on a master; also blocks PING."
        READONLY = "Replica with replica-read-only yes and the sender is not the master."
        BUSY = "A script or function exceeded script-time-limit; only allow-busy commands run."
    }
    preserves = [ref.invariant("acl_checked_before_execution"), ref.invariant("paused_dataset_is_static")]
    satisfies = [ref.requirement("resp_command_service")]
}

impl.Bind(ref.component("server").operation("process_command")) {
    code = [
        impl.symbol("processCommand", file = "src/server.c", purpose = "Enforces strict gate order: command filters, lookup/arity, protected, auth, NO_MULTI, ACL, cluster redirect, client eviction, maxmemory (performEvictions), MISCONF, min-replicas, replica read-only, RESP2 pubsub context, stale replica, loading, busy script, and pause.")
        impl.symbol("rejectCommand", file = "src/server.c", purpose = "Emits one error reply and marks any open MULTI transaction CLIENT_DIRTY_EXEC.")
        impl.symbol("writeCommandsDeniedByDiskError", file = "src/server.c", purpose = "Checks whether failed BGSAVE or AOF write/bio-fsync triggers -MISCONF write refusal.")
    ]
    verified_by = [impl.file("tests/unit/acl.tcl"), impl.file("tests/unit/maxmemory.tcl"), impl.file("tests/unit/pause.tcl")]
}

ext.RedisOp(ref.component("server"), "call") {
    title = "Command proc invocation"
    executor = "main_loop"
    statement = "Executes one command proc, records stats, slowlog and latency, and queues its effects for propagation."
    calls = [ref.component("server").operation("propagate_pending")]
    writes = [ref.component("server").state("pending_propagation")]
    pre = ["Called on main_loop (or under module GIL) after command lookup and permission gates."]
    post = ["If the command dirtied the dataset (or forced propagation), its argv is appended to also_propagate before nested effects drain."]
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("server").operation("call")) {
    code = [
        impl.symbol("call", file = "src/server.c", purpose = "Re-entrant across EXEC, EVAL, and RM_Call; saves/restores server.core_propagates so only the outermost core call drains also_propagate, honoring CLIENT_FORCE_*/CLIENT_PREVENT_* flags.")
        impl.symbol("afterCommand", file = "src/server.c", purpose = "Drains pending_propagation via propagatePendingCommands() once the outermost core call unwinds.")
    ]
    verified_by = [impl.file("tests/unit/multi.tcl"), impl.file("tests/unit/moduleapi/propagate.tcl")]
}

ext.RedisOp(ref.component("server"), "propagate_pending") {
    title = "Drain pending propagation"
    executor = "main_loop"
    statement = "Queues effects via alsoPropagate and drains them to the AOF buffer and replication stream, wrapping >1 ops in MULTI/EXEC."
    calls = [ref.component("persistence").operation("aof_feed"), ref.component("replication").operation("feed_replicas")]
    reads = [ref.component("server").state("pending_propagation")]
    writes = [ref.component("server").state("pending_propagation")]
    pre = ["Clients are not paused for writes unless inside the transaction that started the pause (asserted in propagateNow)."]
    post = ["also_propagate is empty; a single op is emitted unwrapped while multi-op batches are bracketed by MULTI/EXEC."]
    effects = { forbids = ["io", "blocking"] }
    preserves = [ref.invariant("propagation_matches_execution"), ref.invariant("paused_dataset_is_static")]
}

impl.Bind(ref.component("server").operation("propagate_pending")) {
    code = [
        impl.symbol("propagatePendingCommands", file = "src/server.c", purpose = "Drains also_propagate from afterCommand(), activeExpireCycle, performEvictions, handleClientsBlockedOnKeys, and module contexts, wrapping >1 ops in MULTI/EXEC.")
        impl.symbol("alsoPropagate", file = "src/server.c", purpose = "Appends a command effect onto server.also_propagate in execution order.")
        impl.symbol("propagateNow", file = "src/server.c", purpose = "Emits one operation to feedAppendOnlyFile() and replicationFeedSlaves(); asserts no client write pause outside a transaction.")
    ]
    verified_by = [impl.file("tests/unit/multi.tcl")]
}

ext.RedisCommand(ref.component("server"), "multi_watch") {
    title = "MULTI and WATCH commands"
    interface = ref.interface("resp_protocol")
    arity = -1
    flags = ["noscript", "loading", "stale", "fast", "no_multi"]
    acl = ["@fast", "@transaction"]
    statement = "Opens a transaction (MULTI) or registers optimistic CAS watches (WATCH/UNWATCH), flagging clients CLIENT_DIRTY_CAS on key modification or expiry."
    writes = [ref.component("server").state("transaction_state")]
    pre = ["MULTI and WATCH are rejected if CLIENT_MULTI is already set (no nested transactions or WATCH inside MULTI)."]
    post = [
        "MULTI sets CLIENT_MULTI and replies +OK."
        "WATCH links client and key in db->watched_keys and c->watched_keys; any subsequent signalModifiedKey marks CLIENT_DIRTY_CAS."
    ]
    errors = {
        NestedMulti = "MULTI inside MULTI replies ERR MULTI calls can not be nested."
        WatchInsideMulti = "WATCH inside MULTI is rejected with CMD_NO_MULTI and flags CLIENT_DIRTY_EXEC."
    }
    preserves = [ref.invariant("watched_key_aborts_exec")]
}

impl.Bind(ref.component("server").operation("multi_watch")) {
    code = [
        impl.symbol("multiCommand", file = "src/multi.c", purpose = "Opens a transaction by setting CLIENT_MULTI (rejecting nested MULTI).")
        impl.symbol("watchCommand", file = "src/multi.c", purpose = "Registers watched keys in db->watched_keys and c->watched_keys.")
        impl.symbol("unwatchCommand", file = "src/multi.c", purpose = "Clears all active WATCH registrations for the client.")
        impl.symbol("touchWatchedKey", file = "src/multi.c", purpose = "Marks every client watching a mutated key CLIENT_DIRTY_CAS.")
        impl.symbol("isWatchedKeyExpired", file = "src/multi.c", purpose = "Detects logical TTL expiration of a watched key even when no active delete ran before EXEC.")
    ]
    verified_by = [impl.file("tests/unit/multi.tcl")]
}

ext.RedisOp(ref.component("server"), "queue_transaction_cmd") {
    title = "Queue transaction command"
    executor = "main_loop"
    statement = "Appends a validated command into c->mstate during MULTI, or marks CLIENT_DIRTY_EXEC on any queue-time rejection."
    writes = [ref.component("server").state("transaction_state")]
    pre = ["Client has CLIENT_MULTI set and is not executing EXEC/DISCARD/MULTI/WATCH/RESET."]
    post = [
        "Valid commands transfer argv ownership into c->mstate.commands and reply +QUEUED."
        "Any command rejected at queue time calls flagTransaction(), setting CLIENT_DIRTY_EXEC so EXEC returns -EXECABORT."
    ]
    errors = {
        QueueRejection = "Unknown command, wrong arity, NO_MULTI, auth, or ACL failure sets CLIENT_DIRTY_EXEC and replies with the specific error."
    }
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    preserves = [ref.invariant("watched_key_aborts_exec")]
}

impl.Bind(ref.component("server").operation("queue_transaction_cmd")) {
    code = [
        impl.symbol("queueMultiCommand", file = "src/multi.c", purpose = "Appends argv to c->mstate; skips allocating entries once CLIENT_DIRTY_CAS or CLIENT_DIRTY_EXEC is set so pipelined commands do not waste RAM.")
        impl.symbol("flagTransaction", file = "src/multi.c", purpose = "Marks an open MULTI transaction CLIENT_DIRTY_EXEC after a queue-time rejection.")
        impl.symbol("execCommandAbort", file = "src/multi.c", purpose = "Immediately discards the transaction and replies -EXECABORT when EXEC itself fails pre-execution gates (such as OOM or cluster state).")
    ]
    verified_by = [impl.file("tests/unit/multi.tcl")]
}

ext.RedisCommand(ref.component("server"), "exec_transaction") {
    title = "EXEC transaction command"
    interface = ref.interface("resp_protocol")
    arity = 1
    flags = ["noscript", "loading", "stale", "no_prop_ok"]
    acl = ["@slow", "@transaction"]
    statement = "Atomically runs queued MULTI commands back-to-back, distinguishing queue-error EXECABORT, dirty-WATCH null reply, and non-rollback per-command runtime errors."
    reads = [ref.component("server").state("transaction_state")]
    writes = [ref.component("server").state("transaction_state")]
    calls = [ref.component("acl").operation("check_permissions"), ref.component("server").operation("call")]
    pre = ["Client has CLIENT_MULTI set; processCommand has verified OOM, MISCONF, min-replicas, and pause gates for aggregated mstate.cmd_flags."]
    post = [
        "On CLIENT_DIRTY_EXEC: replies -EXECABORT, executes zero commands, and calls discardTransaction()."
        "On CLIENT_DIRTY_CAS (including expired watched key): replies null array (*-1 / RESP3 _), executes zero commands, and calls discardTransaction()."
        "Otherwise: unwatches keys, runs every queued command without interleaving, wraps effects via propagatePendingCommands, and clears MULTI state."
    ]
    errors = {
        WithoutMulti = "ERR EXEC without MULTI when CLIENT_MULTI is not set."
        EXECABORT = "CLIENT_DIRTY_EXEC set by an earlier queue-time error (or execCommandAbort): transaction discarded with zero commands run."
        NullReplyDirtyCAS = "CLIENT_DIRTY_CAS set because a WATCHed key was modified or expired: null array returned, zero commands run."
        PerCommandRuntimeOrACL = "WRONGTYPE, ACL revocation (NOPERM), or command runtime error populates only that array element; sibling commands still execute without rollback."
    }
    preserves = [
        ref.invariant("watched_key_aborts_exec")
        ref.invariant("acl_checked_before_execution")
        ref.invariant("propagation_matches_execution")
    ]
}

impl.Bind(ref.component("server").operation("exec_transaction")) {
    code = [impl.symbol("execCommand", file = "src/multi.c", purpose = "Checks isWatchedKeyExpired() and CLIENT_DIRTY_CAS/EXEC, sets server.in_exec=1 and CLIENT_DENY_BLOCKING, re-checks ACLCheckAllPerm per queued command, and records per-command runtime/ACL errors in their own reply slot without rolling back siblings.")]
    verified_by = [impl.file("tests/unit/multi.tcl")]
}

ext.RedisCommand(ref.component("server"), "discard_transaction") {
    title = "DISCARD transaction command"
    interface = ref.interface("resp_protocol")
    arity = 1
    flags = ["noscript", "loading", "stale", "fast"]
    acl = ["@fast", "@transaction"]
    statement = "Aborts an open MULTI transaction, freeing queued commands, clearing dirty flags, and unwatching all keys."
    writes = [ref.component("server").state("transaction_state")]
    pre = ["Client has CLIENT_MULTI set."]
    post = ["mstate freed, CLIENT_MULTI/CLIENT_DIRTY_CAS/CLIENT_DIRTY_EXEC cleared, all WATCHed keys released, replies +OK."]
    errors = {
        WithoutMulti = "ERR DISCARD without MULTI when CLIENT_MULTI is not set."
    }
    preserves = [ref.invariant("watched_key_aborts_exec")]
}

impl.Bind(ref.component("server").operation("discard_transaction")) {
    code = [impl.symbol("discardCommand", file = "src/multi.c"), impl.symbol("discardTransaction", file = "src/multi.c")]
    verified_by = [impl.file("tests/unit/multi.tcl")]
}

ext.RedisOp(ref.component("server"), "before_sleep") {
    title = "Event loop before-sleep hook"
    executor = "main_loop"
    commits = [
        ext.RedisCommit { kind = "reply", durability = "volatile" }
    ]
    statement = "Per-iteration housekeeping before polling: fast expire, unblocks, tracking broadcasts, AOF flush, I/O reply fan-out, then module GIL release."
    calls = [
        ref.component("persistence").operation("aof_flush")
        ref.component("networking").operation("write_replies")
        ref.component("keyspace").operation("active_expire")
        ref.component("module_api").operation("gil")
    ]
    pre = ["Invoked on main_loop by aeProcessEvents() before blocking in aeApiPoll()."]
    post = ["Pending AOF bytes flushed per policy, client replies dispatched or armed with write handlers, async-free queue drained, and module GIL released."]
    effects = { has = ["io"] }
    preserves = [ref.invariant("main_thread_owns_dataset"), ref.invariant("aof_always_durable")]
}

impl.Bind(ref.component("server").operation("before_sleep")) {
    code = [impl.symbol("beforeSleep", file = "src/server.c", purpose = "Strictly orders flushAppendOnlyFile(0) before handleClientsWithPendingWritesUsingThreads() so appendfsync=always reaches media before replies leave; releases moduleGIL last with no keyspace work after it.")]
    verified_by = [impl.file("tests/integration/aof.tcl")]
}

ext.RedisOp(ref.component("server"), "server_cron") {
    title = "Server cron timer loop"
    executor = "main_loop"
    statement = "hz-driven timer: stats, client cron, database resize/rehash, save points, auto AOF rewrite, child reaping, replication and cluster cron."
    calls = [
        ref.component("persistence").operation("rdb_bgsave")
        ref.component("persistence").operation("aof_rewrite")
        ref.component("replication").operation("replication_cron")
        ref.component("server").operation("check_children_done")
    ]
    pre = ["Invoked periodically on main_loop at dynamic hz rate."]
    post = ["Due background persistence, child reaping, expiry, and cron maintenance steps have run."]
    effects = { has = ["io"] }
}

impl.Bind(ref.component("server").operation("server_cron")) {
    code = [impl.symbol("serverCron", file = "src/server.c")]
}

ext.RedisOp(ref.component("server"), "fork_child") {
    title = "Exclusive child fork"
    executor = "main_loop"
    statement = "Forks an exclusive background child for RDB, AOF rewrite, or a module, refusing when another exclusive child is alive."
    writes = [ref.component("server").state("child_process")]
    pre = ["hasActiveChildProcess() is false for exclusive child types."]
    post = ["On parent success, server.child_pid and server.child_type record the child and dict resizing is disabled."]
    errors = {
        EEXIST = "hasActiveChildProcess() is true: returns -1 without forking."
        ForkError = "OS fork(2) failed (ENOMEM/EAGAIN): returns -1 and leaves child_process phase at none."
    }
    effects = { has = ["blocking"] }
    preserves = [ref.invariant("single_snapshot_child")]
}

impl.Bind(ref.component("server").operation("fork_child")) {
    code = [
        impl.symbol("redisFork", file = "src/server.c", purpose = "Forks exclusive snapshot child: child resets signals, adjusts OOM score, dismisses unused memory, and closes listeners; parent disables voluntary dict resizing via updateDictResizePolicy() to reduce COW faults.")
        impl.symbol("hasActiveChildProcess", file = "src/server.c", purpose = "Enforces mutual exclusion across RDB, AOF rewrite, and module fork children.")
    ]
    verified_by = [impl.file("tests/unit/aofrw.tcl"), impl.file("tests/unit/other.tcl")]
}

ext.RedisOp(ref.component("server"), "check_children_done") {
    title = "Reap finished fork child"
    executor = "main_loop"
    handoff_from = "forked_child"
    statement = "Non-blocking waitpid reaps the finished child, reads COW stats, restores dict resize policy, and dispatches to the RDB, AOF, or module done handler."
    writes = [ref.component("server").state("child_process")]
    calls = [ref.component("persistence").operation("aof_rewrite_done")]
    pre = ["Called on main_loop from serverCron or beforeSleep when server.child_pid != -1."]
    post = ["Child process reaped, child_process transitions back to none, and subsystem completion handler invoked."]
}

impl.Bind(ref.component("server").operation("check_children_done")) {
    code = [impl.symbol("checkChildrenDone", file = "src/server.c")]
}

ext.RedisCommand(ref.component("server"), "shutdown") {
    title = "SHUTDOWN command"
    interface = ref.interface("resp_protocol")
    arity = -1
    flags = ["admin", "noscript", "loading", "stale", "no_prop_ok"]
    acl = ["@admin", "@slow", "@dangerous"]
    statement = "Optionally waits for replicas to catch up under write pause, kills children, flushes/fsyncs AOF, saves RDB if configured, and exits."
    calls = [ref.component("persistence").operation("rdb_save"), ref.component("persistence").operation("aof_flush")]
    pre = ["Caller authorized for @admin SHUTDOWN or process received SIGINT/SIGTERM."]
    post = ["AOF flushed and fsynced, final RDB saved unless NOSAVE, pidfile removed, and process exits 0."]
    errors = {
        SaveFailed = "finishShutdown aborts shutdown (unless FORCE) when the final RDB save fails, keeping the server running."
    }
    effects = { has = ["io", "blocking"] }
}

impl.Bind(ref.component("server").operation("shutdown")) {
    code = [
        impl.symbol("prepareForShutdown", file = "src/server.c", purpose = "Pauses writes under PAUSE_DURING_SHUTDOWN while waiting for replicas (shutdown-timeout); forces NOSAVE during loading or Sentinel mode so a partial dataset never overwrites a valid snapshot.")
        impl.symbol("finishShutdown", file = "src/server.c", purpose = "Kills children, flushes/fsyncs AOF, writes final RDB unless NOSAVE, and aborts shutdown on save failure unless FORCE.")
    ]
    verified_by = [impl.file("tests/unit/shutdown.tcl"), impl.file("tests/integration/shutdown.tcl")]
}

ext.RedisCommand(ref.component("server"), "config_set") {
    title = "CONFIG SET and REWRITE"
    interface = ref.interface("config_file")
    arity = -3
    flags = ["admin", "noscript", "loading", "stale", "no_prop_ok"]
    acl = ["@admin", "@slow", "@dangerous"]
    statement = "Applies CONFIG SET atomically across all given parameters (rolling back on any failure), and CONFIG REWRITE atomically persists redis.conf."
    writes = [ref.component("server").state("runtime_config")]
    pre = ["All named parameters exist and are mutable (not IMMUTABLE_CONFIG)."]
    post = ["Either every parameter in the call takes effect together, or all modified parameters roll back to their prior values."]
    errors = {
        ERR = "Unknown, immutable, invalid value, or failing-apply parameter; every change in the batch is rolled back."
    }
}

impl.Bind(ref.component("server").operation("config_set")) {
    code = [
        impl.symbol("configSetCommand", file = "src/config.c", purpose = "Rejects IMMUTABLE_CONFIG directives and rolls back every changed parameter if any apply callback fails.")
        impl.symbol("rewriteConfig", file = "src/config.c", purpose = "Atomically persists modified redis.conf directives (including inline ACL users) via temp file, fsync, and rename.")
        impl.symbol("loadServerConfig", file = "src/config.c", purpose = "Parses redis.conf and CLI overrides into struct redisServer at boot.")
    ]
    verified_by = [impl.file("tests/unit/introspection.tcl")]
}
