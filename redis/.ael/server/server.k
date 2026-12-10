import ael
import ael.impl
import ael.ref
import ext

ael.Component("server") {
    runtime = "in_process_c_server_core"
    title = "Server core, command dispatch, config, and transactions (server)"
    statement = "Owns the redis-server process entrypoint, central redisServer umbrella header, generated declarative command table, command execution pipeline, dynamic configuration engine, WATCH/MULTI/EXEC transactions, and child-process COW info pipe."
    satisfies = [ref.requirement("atomic_command_execution_and_transactions")]
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("acl_enforced_before_command_execution")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
        ref.invariant("cluster_slot_routing_enforced_before_exec")
        ref.invariant("maxmemory_and_client_buffer_bounds_enforced")
        ref.invariant("process_command_gate_order")
        ref.invariant("before_sleep_aof_before_reply_and_gil_last")
        ref.invariant("multi_exec_optimistic_cas_and_recheck")
        ref.invariant("config_set_atomic_rollback_and_redaction")
        ref.invariant("exclusive_fork_child_and_safe_shutdown")
    ]
    uses = [
        ael.Use(ref.component("platform")) {
            purpose = "Uses zmalloc, atomics, monotonic clocks, PRNGs, checksums, endianness, and platform macros."
        }
        ael.Use(ref.component("containers")) {
            purpose = "Embeds sds, dict, adlist, quicklist, rax, ziplist, zipmap, intset, and util helpers in server state."
        }
        ael.Use(ref.component("anet")) {
            via = [ref.interface("anet_socket_api")]
            purpose = "Creates listening sockets, pipes, and non-blocking descriptors during server startup and child IPC."
        }
        ael.Use(ref.component("ae")) {
            via = [ref.interface("ae_event_loop_api")]
            purpose = "Drives the main reactor loop, beforeSleep/afterSleep hooks, and serverCron periodic timers."
        }
        ael.Use(ref.component("bio")) {
            via = [ref.interface("bio_job_queue_api")]
            purpose = "Initializes background I/O worker threads on boot and coordinates shutdown/crash teardown."
        }
        ael.Use(ref.component("rio")) {
            via = [ref.interface("rio_stream_api")]
            purpose = "Exposes rio stream types in server.h for persistence and replication consumers."
        }
        ael.Use(ref.component("rdb")) {
            via = [ref.interface("rdb_binary_format")]
            purpose = "Triggers background/foreground RDB saves, startup RDB loads, and child reap handlers."
        }
        ael.Use(ref.component("aof")) {
            via = [ref.interface("aof_stream_format")]
            purpose = "Flushes aof_buf before client replies in beforeSleep, feeds propagated writes, and coordinates shutdown AOF fsync and rewrites."
        }
        ael.Use(ref.component("acl")) {
            purpose = "Enforces ACLCheckAllPerm in processCommand and re-checks ACL rules per queued command during EXEC."
        }
        ael.Use(ref.component("networking")) {
            purpose = "Uses connection transport abstractions in server.h and drives client I/O, replies, pauses, eviction, and blocking queues."
        }
        ael.Use(ref.component("datatypes")) {
            purpose = "Declares stream structures in server.h and dispatches registered data-type commands."
        }
        ael.Use(ref.component("cluster")) {
            purpose = "Validates cluster slot routing in processCommand, synchronizes cluster config, and runs clusterCron."
        }
        ael.Use(ref.component("scripting")) {
            purpose = "Initializes Lua and Redis Functions runtimes and enforces script execution state during command dispatch."
        }
        ael.Use(ref.component("modules")) {
            purpose = "Includes redismodule.h in server.h and coordinates module initialization, command hooks, GIL handoff, and server events."
        }
        ael.Use(ref.component("observability")) {
            purpose = "Records command latency samples, slowlog entries, and sparkline diagnostics via latency.h, slowlog.h, and sparkline.h."
        }
        ael.Use(ref.component("dep_lua")) {
            purpose = "Exposes lua_State in server.h for embedded Lua script and function execution."
        }
        ael.Use(ref.component("dep_systemd")) {
            purpose = "Sends optional sd_notify readiness and status updates when compiled with USE_SYSTEMD=yes."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("cli_tools")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "redis-server never links standalone redis-cli or redis-benchmark client binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Runtime server code never includes offline build generators or benchmark utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "Server core never compiles or links external sample modules directly."
        }
    ]
}

ext.RedisConfig(ref.component("server"), "enable_protected_configs") {
    config_name = "enable-protected-configs"
    mutable_flags = "immutable"
    set_at = "boot"
    values = ["no", "local", "yes"]
    default = "no"
    title = "Protected config runtime gate (enable-protected-configs)"
    statement = "Startup-only gate controlling whether CONFIG SET may modify PROTECTED_CONFIG directives (no, local connections only, or yes)."
}

ext.RedisConfig(ref.component("server"), "enable_debug_command") {
    config_name = "enable-debug-command"
    mutable_flags = "immutable"
    set_at = "boot"
    values = ["no", "local", "yes"]
    default = "no"
    title = "DEBUG command runtime gate (enable-debug-command)"
    statement = "Startup-only gate controlling whether clients may execute the CMD_PROTECTED DEBUG command."
}

ext.RedisConfig(ref.component("server"), "dir") {
    config_name = "dir"
    mutable_flags = "protected"
    security_note = "Changing dir redirects RDB, AOF, and persistence paths on the host filesystem; rejected unless enable-protected-configs allows the client and always denied during loading."
    set_at = "dynamic"
    default = "./"
    title = "Server working directory (dir)"
    statement = "Working directory for RDB snapshots and multi-part AOF directories, flagged PROTECTED_CONFIG | DENY_LOADING_CONFIG."
}

ext.RedisConfig(ref.component("server"), "requirepass") {
    config_name = "requirepass"
    mutable_flags = "sensitive"
    security_note = "Password argument is redacted via redactClientCommandArgument before slowlog, MONITOR, or error reporting even if another CONFIG SET parameter fails validation."
    set_at = "dynamic"
    title = "Legacy default-user password (requirepass)"
    statement = "Sets or clears the default ACL user's password via updateRequirePass -> ACLUpdateDefaultUserPassword; flagged SENSITIVE_CONFIG."
}

ext.RedisConfig(ref.component("server"), "shutdown_timeout") {
    config_name = "shutdown-timeout"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "10"
    title = "Graceful shutdown replica catch-up timeout (shutdown-timeout)"
    statement = "Maximum seconds prepareForShutdown pauses client writes waiting for lagging replicas to acknowledge server.master_repl_offset before forcing exit."
}

ael.Invariant("process_command_gate_order") {
    category = "security"
    title = "processCommand enforces strict pre-execution security and state gates"
    statement = "processCommand runs module filters, aborts HTTP POST/Host: cross-protocol attacks, checks lookup/arity, CMD_PROTECTED (enable-debug-command/enable-module-command), authRequired (CMD_NO_AUTH), CMD_NO_MULTI, ACLCheckAllPerm, cluster getNodeByQuery, client eviction, maxmemory performEvictions/OOM, disk/replica/RO/PubSub/stale/loading/script-timeout/client-pause checks before queuing or invoking call()."
    scope = [ref.component("server"), ref.component("acl"), ref.component("networking")]
}

ael.Invariant("before_sleep_aof_before_reply_and_gil_last") {
    category = "safety"
    title = "beforeSleep flushes AOF before client replies and releases module GIL last"
    statement = "In non-reentrant beforeSleep ticks, flushAppendOnlyFile(0) runs strictly after pending reads, TLS pending data, unblocked clients, and BCAST invalidations and strictly before handleClientsWithPendingWritesUsingThreads; moduleReleaseGIL() is always the final call (paired with moduleAcquireGIL() first in afterSleep)."
    scope = [ref.component("server"), ref.component("aof"), ref.component("networking")]
}

ael.Invariant("multi_exec_optimistic_cas_and_recheck") {
    category = "consistency"
    title = "WATCH/MULTI/EXEC enforces CAS dirty abort, non-blocking execution, and EXEC-time ACL re-check"
    statement = "execCommand aborts with -EXECABORT on CLIENT_DIRTY_EXEC or null-array when any watched key was touched or expired (CLIENT_DIRTY_CAS), sets server.in_exec=1 and CLIENT_DENY_BLOCKING, and re-evaluates ACLCheckAllPerm for each queued command before calling call()."
    scope = [ref.component("server"), ref.component("acl")]
}

ael.Invariant("config_set_atomic_rollback_and_redaction") {
    category = "security"
    title = "CONFIG SET redacts all sensitive args and rolls back atomically on any failure"
    statement = "configSetCommand scans all arguments to redact every SENSITIVE_CONFIG value even after an error, rejects IMMUTABLE_CONFIG and unauthorized PROTECTED_CONFIG directives, and restores every modified value via restoreBackupConfig if any setter or apply_fn fails."
    scope = [ref.component("server")]
    when = [ael.ConfigGate { config = ref.component("server").config("enable_protected_configs"), any_of = ["no", "local"] }]
}

ael.Invariant("exclusive_fork_child_and_safe_shutdown") {
    category = "safety"
    title = "At most one exclusive persistence/module child forks, and shutdown drains safely"
    statement = "redisFork enforces single-child exclusivity across CHILD_TYPE_RDB, CHILD_TYPE_AOF, and CHILD_TYPE_MODULE (only CHILD_TYPE_LDB may coexist), pauses dict rehashing while active, and prepareForShutdown pauses writes for replica catch-up (unless SHUTDOWN_NOW), blocks exit during AOF_WAIT_REWRITE unless SHUTDOWN_FORCE, and fsyncs AOF before sync RDB save."
    scope = [ref.component("server"), ref.component("rdb"), ref.component("aof")]
}

ext.RedisState(ref.component("server"), "multi_transaction_state") {
    memory_accounting = "client_buffer"
    cow_impact = "low"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["idle", "watching", "queuing", "dirty", "executing"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "watching"
            via = [ref.component("server").operation("exec_multi_transaction")]
            condition = "watchForKey registers key in db->watched_keys and c->watched_keys"
        }
        ael.Transition {
            from = "watching"
            to = "idle"
            via = [ref.component("server").operation("exec_multi_transaction")]
            condition = "UNWATCH clears c->watched_keys and CLIENT_DIRTY_CAS"
        }
        ael.Transition {
            from = "idle"
            to = "queuing"
            via = [ref.component("server").operation("process_command")]
            condition = "MULTI sets CLIENT_MULTI on client"
        }
        ael.Transition {
            from = "watching"
            to = "queuing"
            via = [ref.component("server").operation("process_command")]
            condition = "MULTI enters transaction while retaining watched keys"
        }
        ael.Transition {
            from = "watching"
            to = "dirty"
            via = [ref.component("server").operation("exec_multi_transaction")]
            condition = "touchWatchedKey or key expiration marks CLIENT_DIRTY_CAS and unwatches"
        }
        ael.Transition {
            from = "queuing"
            to = "dirty"
            via = [ref.component("server").operation("process_command"), ref.component("server").operation("exec_multi_transaction")]
            condition = "rejectCommand/flagTransaction marks CLIENT_DIRTY_EXEC or watched key becomes dirty"
        }
        ael.Transition {
            from = "queuing"
            to = "executing"
            via = [ref.component("server").operation("exec_multi_transaction")]
            condition = "clean EXEC unwatchAllKeys, sets server.in_exec=1 and CLIENT_DENY_BLOCKING"
        }
        ael.Transition {
            from = "executing"
            to = "idle"
            via = [ref.component("server").operation("exec_multi_transaction")]
            condition = "queued commands completed, discardTransaction freed mstate, server.in_exec=0"
        }
        ael.Transition {
            from = "queuing"
            to = "idle"
            via = [ref.component("server").operation("exec_multi_transaction")]
            condition = "DISCARD or RESET called discardTransaction"
        }
        ael.Transition {
            from = "dirty"
            to = "idle"
            via = [ref.component("server").operation("exec_multi_transaction")]
            condition = "EXEC replied -EXECABORT or null-array (or DISCARD ran) and called discardTransaction"
        }
    ]
    title = "Client WATCH/MULTI/EXEC transaction state (c->mstate, db->watched_keys)"
    statement = "Per-client queued command buffer and optimistic CAS watched-key registry enforcing atomic single-threaded transaction execution."
    preserves = [ref.invariant("multi_exec_optimistic_cas_and_recheck")]
}

ext.RedisState(ref.component("server"), "fork_child_state") {
    memory_accounting = "untracked_os"
    cow_impact = "high_write_amplification"
    fork_isolation_note = "While server.child_pid != -1, updateDictResizePolicy() suppresses dict rehashing up to load factor 5 (dict_force_resize_ratio), and the child adjusts OOM score (CONFIG_OOM_BGCHILD), dismisses unused pages, and reports COW bytes over child_info_pipe."
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["idle", "active_child", "reaping"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "active_child"
            via = [ref.component("server").operation("manage_fork_and_shutdown")]
            condition = "redisFork verified !hasActiveChildProcess(), opened child_info_pipe, and spawned child"
        }
        ael.Transition {
            from = "active_child"
            to = "reaping"
            via = [ref.component("server").operation("before_sleep_and_cron")]
            condition = "serverCron polled receiveChildInfo and waitpid(WNOHANG) observed exit in checkChildrenDone"
        }
        ael.Transition {
            from = "reaping"
            to = "idle"
            via = [ref.component("server").operation("before_sleep_and_cron"), ref.component("server").operation("manage_fork_and_shutdown")]
            condition = "child handler completed (or shutdown killed child), child_pid reset to -1, and dict resize policy restored"
        }
    ]
    title = "Exclusive background fork child state (server.child_pid, child_info_pipe)"
    statement = "Tracks the single active mutually exclusive RDB, AOF, or module fork child, its COW telemetry pipe, and parent dict-rehashing suppression."
    preserves = [ref.invariant("exclusive_fork_child_and_safe_shutdown"), ref.invariant("rdb_single_active_child")]
}

ext.RedisState(ref.component("server"), "shutdown_lifecycle") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["running", "waiting_replicas", "finishing", "exited"]
    transitions = [
        ael.Transition {
            from = "running"
            to = "waiting_replicas"
            via = [ref.component("server").operation("manage_fork_and_shutdown")]
            condition = "prepareForShutdown without SHUTDOWN_NOW saw lagging replicas and paused client writes up to shutdown-timeout"
        }
        ael.Transition {
            from = "waiting_replicas"
            to = "running"
            via = [ref.component("server").operation("manage_fork_and_shutdown")]
            condition = "SHUTDOWN ABORT invoked cancelShutdown and unpaused clients"
        }
        ael.Transition {
            from = "waiting_replicas"
            to = "finishing"
            via = [ref.component("server").operation("before_sleep_and_cron")]
            condition = "serverCron observed isReadyToShutdown() or server.mstime >= shutdown_mstime"
        }
        ael.Transition {
            from = "running"
            to = "finishing"
            via = [ref.component("server").operation("manage_fork_and_shutdown")]
            condition = "no lagging replicas or SHUTDOWN_NOW entered finishShutdown directly"
        }
        ael.Transition {
            from = "finishing"
            to = "exited"
            via = [ref.component("server").operation("manage_fork_and_shutdown")]
            condition = "background children killed, AOF flushed/fsynced, optional RDB saved, and process exited(0)"
        }
        ael.Transition {
            from = "finishing"
            to = "running"
            via = [ref.component("server").operation("manage_fork_and_shutdown")]
            condition = "AOF_WAIT_REWRITE or RDB save failed without SHUTDOWN_FORCE; server stayed online"
        }
    ]
    title = "Graceful shutdown state machine (server.shutdown_mstime, shutdown_flags)"
    statement = "Coordinates signal/command shutdown requests, replica offset catch-up pauses, background child teardown, final AOF fsync, and sync RDB save."
    preserves = [ref.invariant("exclusive_fork_child_and_safe_shutdown")]
}

ext.RedisOp(ref.component("server"), "process_command") {
    exec_context = "main_thread"
    title = "Validate command gates and dispatch or queue into MULTI"
    statement = "Executes the ordered security, ACL, cluster slot, eviction/OOM, persistence-error, replica, loading, script-timeout, and client-pause gates before queuing into MULTI or invoking call()."
    calls = [
        ref.component("acl").operation("check_permissions")
        ref.component("networking").operation("enforce_buffer_limits")
        ref.component("networking").operation("manage_blocked_and_paused_clients")
        ref.component("server").operation("call_command")
    ]
    writes = [ref.component("server").state("multi_transaction_state")]
    effects = ["allocates"]
    errors = {
        C_ERR = "Client destroyed during gate processing (HTTP cross-protocol abort, self-eviction via maxmemory-clients, or QUIT)."
        RejectedCommand = "Replies with -NOAUTH, -NOPERM, -MOVED/-ASK/-CROSSSLOT, -OOM, -MISCONF, -READONLY, -LOADING, or -BUSY; flags CLIENT_DIRTY_EXEC inside MULTI or aborts EXEC."
    }
    preserves = [
        ref.invariant("process_command_gate_order")
        ref.invariant("acl_enforced_before_command_execution")
        ref.invariant("cluster_slot_routing_enforced_before_exec")
        ref.invariant("maxmemory_and_client_buffer_bounds_enforced")
    ]
}

ext.RedisOp(ref.component("server"), "call_command") {
    exec_context = "main_thread"
    title = "Execute command re-entrantly and propagate deterministic effects"
    statement = "Runs c->cmd->proc(c) tracking server.in_nested_call, fixed_time_expire, server.dirty, latency/slowlog/MONITOR/tracking hooks, and flushes also_propagate atomically (wrapped in MULTI/EXEC when > 1 op) plus pending client-side invalidations at top-level exit."
    calls = [
        ref.component("observability").operation("record_latency_sample")
        ref.component("observability").operation("push_slowlog_entry")
        ref.component("networking").operation("track_client_keys")
        ref.component("aof").operation("feed_aof")
    ]
    effects = ["allocates"]
    post = [
        "Restores client propagation flags and server.core_propagates across recursive call() frames."
        "propagatePendingCommands() runs strictly before trackingHandlePendingKeyInvalidations() at in_nested_call == 0."
    ]
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ext.RedisOp(ref.component("server"), "before_sleep_and_cron") {
    exec_context = "main_thread"
    title = "Drive beforeSleep durability/reply barrier and serverCron periodic tasks"
    statement = "beforeSleep orders blocked timeouts, threaded reads, TLS pending data, cluster/fast-expire, unblocked clients, BCAST invalidations, flushAppendOnlyFile(0), threaded reply writes, client eviction, and moduleReleaseGIL() last; serverCron drives dynamic hz, watchdog, child COW polling/reaping, auto RDB/AOF triggers, postponed AOF retries, pause expiry, and shutdown progression."
    calls = [
        ref.component("networking").operation("manage_blocked_and_paused_clients")
        ref.component("networking").operation("threaded_io_reads")
        ref.component("aof").operation("flush_aof")
        ref.component("networking").operation("threaded_io_writes")
        ref.component("networking").operation("enforce_buffer_limits")
        ref.component("aof").operation("rewrite_aof_background")
        ref.component("rdb").operation("save_background")
        ref.component("server").operation("manage_fork_and_shutdown")
    ]
    reads = [ref.component("server").state("fork_child_state"), ref.component("server").state("shutdown_lifecycle")]
    writes = [ref.component("server").state("fork_child_state"), ref.component("server").state("shutdown_lifecycle")]
    effects = ["io", "blocking"]
    preserves = [
        ref.invariant("before_sleep_aof_before_reply_and_gil_last")
        ref.invariant("ae_barrier_write_before_reply")
    ]
}

ext.RedisOp(ref.component("server"), "exec_multi_transaction") {
    exec_context = "main_thread"
    title = "Execute or abort optimistic WATCH/MULTI/EXEC/DISCARD transaction"
    statement = "Manages db->watched_keys registration/touching, aborts EXEC on CLIENT_DIRTY_EXEC (-EXECABORT) or touched/expired WATCHed keys (null-array), and executes clean queued commands atomically under server.in_exec=1 and CLIENT_DENY_BLOCKING with per-command EXEC-time ACL re-verification."
    calls = [
        ref.component("acl").operation("check_permissions")
        ref.component("server").operation("call_command")
    ]
    reads = [ref.component("server").state("multi_transaction_state")]
    writes = [ref.component("server").state("multi_transaction_state")]
    effects = ["allocates"]
    errors = {
        ExecAbort = "CLIENT_DIRTY_EXEC set during queueing discards transaction and replies -EXECABORT."
        DirtyCas = "Touched or expired WATCHed key discards transaction and replies RESP2/RESP3 null-array."
        ExecTimeAclRevoked = "Replies inline -NOPERM for a queued command whose ACL permission was revoked before EXEC."
    }
    preserves = [
        ref.invariant("multi_exec_optimistic_cas_and_recheck")
        ref.invariant("command_execution_serialized_on_main_thread")
    ]
}

ext.RedisOp(ref.component("server"), "manage_config") {
    exec_context = "main_thread"
    durability_stage = "atomic_rename"
    commits = "CONFIG SET backs up old values, runs all setters and deduplicated apply_fns; CONFIG REWRITE renders updated config preserving comments, writes temp file with mkostemp(O_CLOEXEC), fsync(2)s, fchmod(0644 & ~umask)s, and atomically rename(2)s over server.configfile."
    rollback_on_error = "CONFIG SET finishes redacting all SENSITIVE_CONFIG arguments and calls restoreBackupConfig() on any setter or apply_fn error leaving live config unchanged; CONFIG REWRITE closes fd and unlinks the temp file on any write/fsync/chmod/rename error."
    title = "Atomically apply CONFIG SET and persist CONFIG REWRITE"
    statement = "Enforces IMMUTABLE_CONFIG, PROTECTED_CONFIG (enable-protected-configs), DENY_LOADING_CONFIG, and SENSITIVE_CONFIG argument redaction with all-or-nothing rollback on CONFIG SET and atomic temp+fsync+rename persistence on CONFIG REWRITE."
    effects = ["io", "blocking", "allocates"]
    errors = {
        ProtectedOrImmutable = "Rejects immutable or gated protected configs without mutating state while still redacting sensitive arguments."
        SetOrApplyFailed = "Restores all backed-up config values and re-runs apply_fns on partial failure."
        RewriteIoError = "Unlinks temp config file and returns error leaving original redis.conf untouched."
    }
    preserves = [ref.invariant("config_set_atomic_rollback_and_redaction")]
}

ext.RedisOp(ref.component("server"), "manage_fork_and_shutdown") {
    exec_context = "main_or_fork_child"
    handoff_to = "fork_child"
    handoff_channel = "redisFork() -> child_info_pipe (COW/progress IPC) + waitpid(WNOHANG) in checkChildrenDone"
    durability_stage = "fsynced"
    commits = "redisFork enforces single active exclusive child, opens child_info_pipe, freezes dict rehashing, and configures child signals/OOM score/page dismissal; finishShutdown kills bg children, force-flushes and redis_fsyncs AOF, and performs sync rdbSave before exit(0)."
    rollback_on_error = "On fork failure closes child_info_pipe and returns -1 leaving parent state untouched; during shutdown, lags pause clients up to shutdown-timeout (abortable via SHUTDOWN ABORT), and AOF_WAIT_REWRITE or RDB save failure aborts shutdown unless SHUTDOWN_FORCE is set."
    title = "Coordinate exclusive fork children and graceful durable SHUTDOWN"
    statement = "Enforces mutually exclusive CHILD_TYPE_RDB/AOF/MODULE forks with COW mitigation and orchestrates replica-draining, child-canceling, AOF-fsyncing, RDB-saving graceful shutdown."
    calls = [
        ref.component("networking").operation("manage_blocked_and_paused_clients")
        ref.component("aof").operation("flush_aof")
        ref.component("rdb").operation("save_disk")
        ref.component("rdb").operation("remove_temp_file")
    ]
    reads = [ref.component("server").state("fork_child_state"), ref.component("server").state("shutdown_lifecycle")]
    writes = [ref.component("server").state("fork_child_state"), ref.component("server").state("shutdown_lifecycle")]
    effects = ["io", "blocking"]
    errors = {
        EEXIST = "redisFork refuses to fork a second mutually exclusive child while hasActiveChildProcess() is true."
        ShutdownDeferredOrAborted = "Returns C_ERR while waiting for lagging replicas (shutdown_mstime set) or when AOF_WAIT_REWRITE / RDB save fails without SHUTDOWN_FORCE."
    }
    preserves = [ref.invariant("exclusive_fork_child_and_safe_shutdown"), ref.invariant("rdb_single_active_child")]
}

ael.Flow("command_dispatch_and_durability_tick") {
    mode = "pipeline"
    trigger = ref.component("server").operation("process_command")
    title = "Command gatekeeping, re-entrant execution, and pre-reply AOF flush"
    statement = "Validates client command gates, executes on the main thread accumulating deterministic write effects, propagates atomically at top-level call() exit, and flushes AOF in beforeSleep before replying."
    steps = [
        ael.Step(ref.component("server").operation("process_command")) {
            action = "Run security, auth, ACL, cluster slot, eviction/OOM, persistence, replica, and pause gates."
        }
        ael.Step(ref.component("server").operation("call_command")) {
            action = "Execute command handler and flush also_propagate (MULTI/EXEC-wrapped if >1 op) plus pending tracking invalidations."
        }
        ael.Step(ref.component("server").operation("before_sleep_and_cron")) {
            action = "Flush AOF to disk before flushing client reply buffers and releasing module GIL last."
        }
    ]
    preserves = [
        ref.invariant("process_command_gate_order")
        ref.invariant("before_sleep_aof_before_reply_and_gil_last")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ael.Decision("reentrant_call_top_level_propagation") {
    title = "Defer multi-op propagation and tracking invalidations until top-level call() exits"
    statement = "Nested call() frames (EXEC, Lua scripts, modules) append mutations to server.also_propagate and emit them in afterCommand() once server.in_nested_call reaches 0, wrapping >1 op in MULTI/EXEC before flushing tracking_pending_keys."
    rationale = "Guarantees replicas and AOF apply compound mutations atomically and prevents client-side cache invalidation pushes from interleaving inside a transaction or command response."
    motivated_by = [ref.invariant("replica_and_aof_receive_deterministic_effects")]
    governs = [ref.component("server").operation("call_command")]
    rejected_alternatives = {
        propagate_per_inner_call = "Streaming inner commands individually breaks transaction atomicity on replicas and interleaves cache invalidations mid-reply."
    }
}

ael.Decision("protected_config_default_deny") {
    title = "Gate dangerous configs and commands behind immutable startup flags defaulting to no"
    statement = "enable-protected-configs, enable-debug-command, and enable-module-command are IMMUTABLE_CONFIG directives defaulting to no, blocking runtime modification of filesystem/execution controls over remote connections."
    rationale = "Defense-in-depth ensures a compromised network client with admin credentials still cannot redirect persistence directories, load arbitrary shared libraries, or inject crash/sleep faults unless explicitly opted in at server startup."
    motivated_by = [ref.requirement("atomic_command_execution_and_transactions")]
    governs = [
        ref.component("server").config("enable_protected_configs")
        ref.component("server").config("enable_debug_command")
        ref.component("server").operation("manage_config")
    ]
    rejected_alternatives = {
        dynamic_protected_flags = "Allowing CONFIG SET to flip enable-protected-configs at runtime defeats the privilege boundary."
    }
}

impl.Bind(ref.component("server")) {
    owns = [
        impl.glob("src/server.*")
        impl.glob("src/commands.c")
        impl.glob("src/config.c")
        impl.glob("src/multi.c")
        impl.glob("src/childinfo.c")
        impl.glob("src/asciilogo.h")
    ]
}

impl.Bind(ref.component("server").operation("process_command")) {
    code = [impl.symbol("processCommand", file = "src/server.c")]
    verified_by = [
        impl.file("tests/unit/auth.tcl", purpose = "Verifies pre-auth CMD_NO_AUTH gate ordering in processCommand.")
        impl.file("tests/unit/introspection.tcl", purpose = "Verifies CMD_PROTECTED DEBUG gate and command rejection behavior.")
    ]
}

impl.Bind(ref.component("server").operation("call_command")) {
    code = [impl.symbol("call", file = "src/server.c")]
    verified_by = [
        impl.file("tests/unit/introspection-2.tcl", purpose = "Verifies command stats, rewritten commands, and script/MULTI call accounting.")
        impl.file("tests/unit/multi.tcl", purpose = "Verifies nested call() execution and MULTI/EXEC effect propagation.")
    ]
}

impl.Bind(ref.component("server").operation("before_sleep_and_cron")) {
    code = [
        impl.symbol("beforeSleep", file = "src/server.c")
        impl.symbol("serverCron", file = "src/server.c")
    ]
    verified_by = [
        impl.file("tests/integration/aof.tcl", purpose = "Verifies beforeSleep flushes AOF before client replies.")
    ]
}

impl.Bind(ref.component("server").operation("exec_multi_transaction")) {
    code = [
        impl.symbol("execCommand", file = "src/multi.c")
        impl.symbol("watchForKey", file = "src/multi.c")
    ]
    verified_by = [
        impl.file("tests/unit/multi.tcl", purpose = "Exercises WATCH/MULTI/EXEC/DISCARD CAS aborts, DIRTY_EXEC errors, and expired watched keys.")
    ]
}

impl.Bind(ref.component("server").operation("manage_config")) {
    code = [
        impl.symbol("configSetCommand", file = "src/config.c")
        impl.symbol("rewriteConfig", file = "src/config.c")
    ]
    verified_by = [
        impl.file("tests/unit/introspection.tcl", purpose = "Verifies CONFIG SET rollback on set/apply errors, protected/immutable gates, redaction, and CONFIG REWRITE.")
    ]
}

impl.Bind(ref.component("server").operation("manage_fork_and_shutdown")) {
    code = [
        impl.symbol("redisFork", file = "src/server.c")
        impl.symbol("prepareForShutdown", file = "src/server.c")
        impl.symbol("receiveChildInfo", file = "src/childinfo.c")
    ]
    verified_by = [
        impl.file("tests/unit/shutdown.tcl", purpose = "Tests SHUTDOWN SAVE/NOSAVE/FORCE and signal temp cleanup.")
        impl.file("tests/integration/shutdown.tcl", purpose = "Tests replica catch-up pause, SHUTDOWN NOW/ABORT, and AOF/RDB shutdown durability.")
        impl.file("tests/unit/other.tcl", purpose = "Verifies dict rehashing pauses while a fork child is active.")
    ]
}

impl.Bind(ref.invariant("process_command_gate_order")) {
    verified_by = [
        impl.file("tests/unit/auth.tcl", purpose = "Tests authentication enforcement prior to protected commands.")
        impl.file("tests/unit/acl.tcl", purpose = "Tests ACL rejection inside processCommand.")
        impl.file("tests/unit/introspection.tcl", purpose = "Tests enable-debug-command protection in processCommand.")
    ]
}

impl.Bind(ref.invariant("before_sleep_aof_before_reply_and_gil_last")) {
    verified_by = [
        impl.file("tests/integration/aof.tcl", purpose = "Verifies AOF flush ordering prior to client reply delivery.")
        impl.file("tests/unit/moduleapi/blockonbackground.tcl", purpose = "Verifies module GIL handoff around reactor sleep.")
    ]
}

impl.Bind(ref.invariant("multi_exec_optimistic_cas_and_recheck")) {
    verified_by = [
        impl.file("tests/unit/multi.tcl", purpose = "Tests WATCH/MULTI/EXEC CAS invalidation and EXECABORT.")
        impl.file("tests/unit/acl.tcl", purpose = "Tests EXEC-time ACL permission re-check after ACL SETUSER changes.")
    ]
}

impl.Bind(ref.invariant("config_set_atomic_rollback_and_redaction")) {
    verified_by = [
        impl.file("tests/unit/introspection.tcl", purpose = "Tests CONFIG SET rollback on set/apply errors, protected configs, and MONITOR redaction.")
    ]
}

impl.Bind(ref.invariant("exclusive_fork_child_and_safe_shutdown")) {
    verified_by = [
        impl.file("tests/unit/other.tcl", purpose = "Verifies dict rehashing suppression while a child process is active.")
        impl.file("tests/unit/shutdown.tcl", purpose = "Tests shutdown persistence flags and signal cleanup.")
        impl.file("tests/integration/shutdown.tcl", purpose = "Tests graceful replica-draining shutdown, timeout, and ABORT.")
    ]
}
