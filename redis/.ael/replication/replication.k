import ael
import ael.impl
import ael.ref
import ext

ael.Component("replication") {
    runtime = "in_process_c_module"
    title = "Primary-replica streaming replication and PSYNC2 (replication)"
    statement = "Implements Redis primary and replica state machines, shared refcounted replication backlog buffering, PSYNC2 dual-replid partial resynchronization, disk and diskless full sync handshakes, replica offset ACKs, WAIT barriers, and coordinated FAILOVER."
    implements = [ref.interface("psync2_replication_protocol")]
    consumes = [ref.interface("bio_job_queue_api"), ref.interface("rdb_binary_format")]
    satisfies = [ref.requirement("primary_replica_streaming_replication")]
    preserves = [
        ref.invariant("replica_and_aof_receive_deterministic_effects")
        ref.invariant("psync2_dual_replid_offset_bound")
        ref.invariant("repl_buffer_shared_refcount_safety")
        ref.invariant("diskless_swapdb_atomic_rollback")
        ref.invariant("wait_and_min_replicas_write_gate")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Reads server replication config/state, streams commands to replica clients, and coordinates fork children via server.h."
        }
        ael.Use(ref.component("bio")) {
            via = [ref.interface("bio_job_queue_api")]
            purpose = "Offloads closing superseded replication temp files to BIO_CLOSE_FILE."
        }
        ael.Use(ref.component("rdb")) {
            via = [ref.interface("rdb_binary_format")]
            purpose = "Generates disk or diskless RDB snapshots for full resync and decodes incoming snapshots on replicas."
        }
        ael.Use(ref.component("cluster")) {
            purpose = "Coordinates replica failover state and cluster epoch updates via cluster.h."
        }
        ael.Use(ref.component("scripting")) {
            purpose = "Resets and swaps Redis Functions state cleanly when loading a primary snapshot during full resync via functions.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Replication engine never depends on standalone CLI binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Replication engine never depends on offline utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Replication engine never depends on external sample modules."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Core primary-replica protocol stays decoupled from Sentinel external monitoring."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Replication never invokes offline RDB checker CLI."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Replication never invokes offline AOF repair CLI."
        }
    ]
}

ext.WireFormat("psync2_replication_protocol") {
    protocol_version = "PSYNC2 (RESP2 handshake + RDB bulk or $EOF:<40-hex> diskless frame + streaming RESP)"
    framing = "resp"
    auth_boundary = "Replicas authenticate with masteruser/masterauth via AUTH before REPLCONF and PSYNC; once online, the primary streams deterministic write commands without per-command client replies."
    compatibility = "Backward-compatible with PSYNC1 full-resync fallback; replicas advertise capa eof and capa psync2 via REPLCONF."
    title = "PSYNC2 primary-replica wire protocol"
    statement = "Stateful replication handshake and streaming protocol supporting dual-replid partial resync (+CONTINUE), disk or EOF-delimited diskless RDB full sync (+FULLRESYNC), and periodic REPLCONF ACK offset reports."
    preserves = [ref.invariant("psync2_dual_replid_offset_bound"), ref.invariant("replica_and_aof_receive_deterministic_effects")]
}

ext.RedisConfig(ref.component("replication"), "repl_diskless_sync") {
    config_name = "repl-diskless-sync"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
    title = "Diskless primary RDB streaming (repl-diskless-sync)"
    statement = "Streams full-resync RDB snapshots directly from a fork child through a parent pipe with $EOF:<40-hex> framing instead of writing dump.rdb to disk."
}

ext.RedisConfig(ref.component("replication"), "repl_diskless_load") {
    config_name = "repl-diskless-load"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    values = ["disabled", "on-empty-db", "swapdb"]
    default = "disabled"
    title = "Replica diskless RDB load mode (repl-diskless-load)"
    statement = "Controls whether replicas stage incoming RDB snapshots to a temp disk file (disabled), load directly from socket when empty (on-empty-db), or load into an isolated tempDb before swapping (swapdb)."
}

ext.RedisConfig(ref.component("replication"), "repl_backlog_size") {
    config_name = "repl-backlog-size"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "1mb"
    title = "Replication backlog retention size (repl-backlog-size)"
    statement = "Minimum byte history retained in shared repl_buffer_blocks so briefly disconnected replicas can resume via PSYNC2 partial resync."
}

ext.RedisConfig(ref.component("replication"), "min_replicas_to_write") {
    config_name = "min-replicas-to-write"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "0"
    title = "Minimum healthy replicas required for primary writes (min-replicas-to-write)"
    statement = "When > 0, rejects primary write commands if fewer than N online replicas have sent REPLCONF ACK within min-replicas-max-lag seconds."
}

ext.RedisConfig(ref.component("replication"), "masterauth") {
    config_name = "masterauth"
    mutable_flags = "sensitive"
    set_at = "dynamic"
    security_note = "Marked SENSITIVE_CONFIG in config.c so CONFIG GET redacts the primary credential; transmitted during replica AUTH handshake alongside optional masteruser and should be protected by TLS on untrusted networks."
    title = "Primary authentication password (masterauth)"
    statement = "Password presented by a replica during the replication handshake before issuing REPLCONF and PSYNC."
}

ael.Invariant("psync2_dual_replid_offset_bound") {
    category = "safety"
    title = "PSYNC2 partial resync enforces replid/replid2 and second_replid_offset bounds"
    statement = "masterTryPartialResynchronization accepts +CONTINUE only when the requested replid matches server.replid, or matches server.replid2 with psync_offset <= server.second_replid_offset, and the offset lies inside [repl_backlog->offset, repl_backlog->offset + histlen]; otherwise it forces +FULLRESYNC."
    scope = [ref.component("replication")]
}

ael.Invariant("repl_buffer_shared_refcount_safety") {
    category = "safety"
    title = "Shared replication buffer blocks stay live until every replica and backlog releases them"
    statement = "Primary writes append once into global server.repl_buffer_blocks chunks reference-counted across repl_backlog and each replica cursor; incrementalTrimReplicationBacklog only frees head blocks once refcount reaches 0."
    scope = [ref.component("replication")]
}

ael.Invariant("diskless_swapdb_atomic_rollback") {
    category = "safety"
    title = "Diskless swapdb full sync preserves live DB on stream error and swaps only on full load"
    statement = "When repl-diskless-load=swapdb, readSyncBulkPayload decodes the socket RDB into an isolated tempDb and temp_functions_lib_ctx while serving reads from the live DB; any decode/EOF error discards tempDb without touching live data, and swapMainDbWithTempDb runs only after full load succeeds."
    scope = [ref.component("replication")]
    when = [ael.ConfigGate { config = ref.component("replication").config("repl_diskless_load"), any_of = ["swapdb"] }]
}

ael.Invariant("wait_and_min_replicas_write_gate") {
    category = "consistency"
    title = "WAIT blocks until offset ACKs arrive and min-replicas-to-write gates primary writes"
    statement = "WAIT blocks clients until replicationCountAcksByOffset(c->woff) >= numreplicas or timeout expires (triggering REPLCONF GETACK *), and refreshGoodSlavesCount updates repl_good_slaves_count to reject writes when fewer than min-replicas-to-write replicas ACK within min-replicas-max-lag."
    scope = [ref.component("replication")]
}

ext.RedisState(ref.component("replication"), "repl_buffer_backlog") {
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "client_buffer"
    cow_impact = "high_write_amplification"
    fork_isolation_note = "Active write streams continuously append new replBufBlock chunks during BGSAVE/BGREWRITEAOF; sharing one refcounted block list across repl_backlog and all replicas avoids N-way copy amplification while bounding retention by repl-backlog-size and replica client-output-buffer-limit."
    phases = ["absent", "active", "trimming"]
    transitions = [
        ael.Transition {
            from = "absent"
            to = "active"
            via = [ref.component("replication").operation("feed_replication_buffer"), ref.component("replication").operation("try_partial_resync")]
            condition = "first replica attached or backlog allocated via createReplicationBacklog"
        }
        ael.Transition {
            from = "active"
            to = "trimming"
            via = [ref.component("replication").operation("feed_replication_buffer")]
            condition = "histlen exceeded repl_backlog_size and unreferenced head blocks queued for incremental trim"
        }
        ael.Transition {
            from = "trimming"
            to = "active"
            via = [ref.component("replication").operation("feed_replication_buffer")]
            condition = "incrementalTrimReplicationBacklog reclaimed zero-refcount head blocks"
        }
        ael.Transition {
            from = "active"
            to = "absent"
            via = [ref.component("replication").operation("load_sync_bulk_payload")]
            condition = "freeReplicationBacklog freed blocks after repl-backlog-ttl expiry or full resync from new primary"
        }
    ]
    title = "Shared refcounted replication buffer and backlog (server.repl_buffer_blocks)"
    statement = "Single linked list of reference-counted replBufBlock chunks feeding both the PSYNC2 backlog index and all online or BGSAVE-waiting replicas."
    preserves = [ref.invariant("repl_buffer_shared_refcount_safety"), ref.invariant("psync2_dual_replid_offset_bound")]
}

ext.RedisState(ref.component("replication"), "replica_sync_state") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    phases = ["none", "handshaking", "transferring_rdb", "connected", "failing_over"]
    transitions = [
        ael.Transition {
            from = "none"
            to = "handshaking"
            via = [ref.component("replication").operation("try_partial_resync")]
            condition = "REPLICAOF configured primary; connectWithMaster initiated PING/AUTH/REPLCONF/PSYNC handshake"
        }
        ael.Transition {
            from = "handshaking"
            to = "connected"
            via = [ref.component("replication").operation("try_partial_resync")]
            condition = "primary accepted PSYNC2 +CONTINUE and resurrected cached master client"
        }
        ael.Transition {
            from = "handshaking"
            to = "transferring_rdb"
            via = [ref.component("replication").operation("handoff_bgsave_to_replicas")]
            condition = "primary replied +FULLRESYNC and started disk or diskless RDB transfer"
        }
        ael.Transition {
            from = "transferring_rdb"
            to = "connected"
            via = [ref.component("replication").operation("load_sync_bulk_payload")]
            condition = "replica finished loading disk or diskless RDB and attached live primary stream"
        }
        ael.Transition {
            from = "transferring_rdb"
            to = "handshaking"
            via = [ref.component("replication").operation("load_sync_bulk_payload")]
            condition = "RDB transfer or decode failed; replica aborted sync and retries handshake"
        }
        ael.Transition {
            from = "connected"
            to = "failing_over"
            via = [ref.component("replication").operation("coordinated_failover")]
            condition = "FAILOVER command paused primary writes and requested target replica to catch up"
        }
        ael.Transition {
            from = "failing_over"
            to = "none"
            via = [ref.component("replication").operation("coordinated_failover")]
            condition = "target replica promoted to primary or failover timed out/aborted"
        }
    ]
    title = "Replica synchronization and failover state (server.repl_state / server.failover_state)"
    statement = "Tracks replica handshake/RDB-transfer/connected lifecycle and primary coordinated FAILOVER progression."
    preserves = [ref.invariant("diskless_swapdb_atomic_rollback")]
}

ext.RedisOp(ref.component("replication"), "try_partial_resync") {
    interface = ref.interface("psync2_replication_protocol")
    exec_context = "main_thread"
    title = "Evaluate PSYNC2 dual-replid partial resync or fall back to full sync"
    statement = "Validates replica replid against server.replid and server.replid2 (bounded by second_replid_offset) plus backlog coverage; on hit replies +CONTINUE and streams the backlog slice, else triggers full resync via disk or diskless BGSAVE."
    calls = [
        ref.component("rdb").operation("save_background")
        ref.component("rdb").operation("save_to_slaves_sockets")
    ]
    reads = [ref.component("replication").state("repl_buffer_backlog")]
    writes = [ref.component("replication").state("repl_buffer_backlog"), ref.component("replication").state("replica_sync_state")]
    effects = ["io", "allocates"]
    post = ["On +CONTINUE, replica enters SLAVE_STATE_ONLINE without flushing its dataset; on miss, replica enters SLAVE_STATE_WAIT_BGSAVE_START or WAIT_BGSAVE_END."]
    preserves = [ref.invariant("psync2_dual_replid_offset_bound")]
}

ext.RedisOp(ref.component("replication"), "feed_replication_buffer") {
    interface = ref.interface("psync2_replication_protocol")
    exec_context = "main_thread"
    durability_stage = "memory_buffer"
    title = "Append propagated writes once into shared refcounted replication buffer"
    statement = "Advances server.master_repl_offset, appends serialized command bytes into the tail replBufBlock of server.repl_buffer_blocks, schedules replica write handlers, and incrementally trims zero-refcount backlog blocks."
    reads = [ref.component("replication").state("repl_buffer_backlog")]
    writes = [ref.component("replication").state("repl_buffer_backlog")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    preserves = [ref.invariant("repl_buffer_shared_refcount_safety"), ref.invariant("replica_and_aof_receive_deterministic_effects")]
}

ext.RedisOp(ref.component("replication"), "handoff_bgsave_to_replicas") {
    interface = ref.interface("psync2_replication_protocol")
    exec_context = "main_thread"
    handoff_from = "fork_child"
    handoff_channel = "backgroundSaveDoneHandler -> updateSlavesWaitingBgsave (disk dump.rdb or RDB_CHILD_TYPE_SOCKET pipe)"
    title = "Transition BGSAVE-waiting replicas from snapshot transfer to live streaming"
    statement = "On BGSAVE completion, opens dump.rdb and starts sendBulkToSlave for disk sync, or for diskless socket sync marks replicas online pending their first REPLCONF ACK before installing sendReplyToClient; disconnects waiting replicas if BGSAVE failed."
    writes = [ref.component("replication").state("replica_sync_state")]
    effects = ["io"]
    errors = {
        BgsaveFailed = "Disconnects every SLAVE_STATE_WAIT_BGSAVE_END replica so it retries synchronization cleanly."
    }
    preserves = [ref.invariant("replica_and_aof_receive_deterministic_effects")]
}

ext.RedisOp(ref.component("replication"), "load_sync_bulk_payload") {
    interface = ref.interface("psync2_replication_protocol")
    exec_context = "main_thread"
    handoff_to = "bio_worker"
    handoff_channel = "bg_unlink / BIO_CLOSE_FILE for superseded temp RDB file and async emptyData / disklessLoadDiscardTempDb"
    durability_stage = "fsynced"
    commits = "In disk mode, writes incoming RDB bytes to temp-<ts>.<pid>.rdb with 8 MB periodic fsync (REPL_MAX_WRITTEN_BEFORE_FSYNC), calls fsync and atomic rename(2) over rdb_filename, flushes old DB, and loads via rdbLoad. In diskless swapdb mode, loads RDB from socket into isolated tempDb and swaps atomically via swapMainDbWithTempDb + functionsLibCtxSwapWithCurrent only after complete decode."
    rollback_on_error = "Aborts transfer via replicationAbortSyncTransfer; in disk mode unlinks temp RDB without replacing existing dbfilename; in diskless swapdb mode discards tempDb via disklessLoadDiscardTempDb leaving live DB and functions intact; in on-empty-db mode empties partial data and retries handshake."
    title = "Receive and load primary RDB snapshot (disk or diskless swapdb)"
    statement = "Reads the primary's full-resync RDB stream (length-prefixed or $EOF:<40-hex>-framed), verifies and loads it via rdbLoadRioWithLoadingCtx, atomically installs the dataset, restarts AOF if enabled, and attaches the live primary client."
    calls = [
        ref.component("rdb").operation("load_rio")
        ref.component("bio").operation("submit_job")
    ]
    writes = [ref.component("replication").state("replica_sync_state"), ref.component("replication").state("repl_buffer_backlog")]
    effects = ["io", "blocking", "allocates"]
    preserves = [ref.invariant("diskless_swapdb_atomic_rollback")]
}

ext.RedisOp(ref.component("replication"), "wait_for_replicas") {
    exec_context = "main_thread"
    title = "Block client until N replicas acknowledge write offset (WAIT)"
    statement = "Checks replicationCountAcksByOffset(c->woff), returns immediately if satisfied or inside MULTI, otherwise blocks client in server.clients_waiting_acks with timeout and issues REPLCONF GETACK * to connected replicas."
    reads = [ref.component("replication").state("replica_sync_state")]
    effects = ["io"]
    errors = {
        ReplicaRejected = "Returns error if invoked on a replica instance because replica writes are not propagated."
    }
    preserves = [ref.invariant("wait_and_min_replicas_write_gate")]
}

ext.RedisOp(ref.component("replication"), "coordinated_failover") {
    exec_context = "main_thread"
    title = "Orchestrate graceful primary-to-replica handover (FAILOVER)"
    statement = "Pauses client writes on the standalone primary, waits for the target replica (or best eligible replica) to acknowledge server.master_repl_offset via REPLCONF ACK, sends PSYNC failover promotion signal, and unpauses/aborts cleanly on timeout or FAILOVER ABORT."
    reads = [ref.component("replication").state("replica_sync_state")]
    writes = [ref.component("replication").state("replica_sync_state")]
    effects = ["io"]
    errors = {
        ClusterModeRejected = "Rejected in cluster mode, which uses CLUSTER FAILOVER instead."
        TimeoutOrAbort = "abortFailover unpauses clients and resets server.failover_state to NO_FAILOVER."
    }
}

ael.Flow("psync2_sync_pipeline") {
    mode = "pipeline"
    trigger = ref.component("replication").operation("try_partial_resync")
    title = "PSYNC2 partial/full synchronization and live streaming pipeline"
    statement = "Evaluates dual-replid PSYNC2 partial resync against the shared backlog; on miss runs disk or diskless BGSAVE, hands off the snapshot to waiting replicas, loads it on the replica, and streams subsequent writes through refcounted repl_buffer_blocks."
    steps = [
        ael.Step(ref.component("replication").operation("try_partial_resync")) {
            action = "Check replid/replid2 + second_replid_offset + backlog coverage; stream backlog on hit or start BGSAVE on miss."
        }
        ael.Step(ref.component("replication").operation("handoff_bgsave_to_replicas")) {
            action = "Upon BGSAVE completion, serve disk RDB or await REPLCONF ACK after diskless pipe transfer."
        }
        ael.Step(ref.component("replication").operation("load_sync_bulk_payload")) {
            action = "Load snapshot on replica (disk rename or diskless swapdb) and attach live primary stream."
        }
        ael.Step(ref.component("replication").operation("feed_replication_buffer")) {
            action = "Append ongoing primary writes once to shared refcounted repl_buffer_blocks."
        }
    ]
    preserves = [
        ref.invariant("psync2_dual_replid_offset_bound")
        ref.invariant("repl_buffer_shared_refcount_safety")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ael.Flow("diskless_swapdb_recovery") {
    mode = "recovery"
    trigger = ref.component("replication").operation("load_sync_bulk_payload")
    recovers = [ref.component("replication").state("replica_sync_state")]
    title = "Diskless swapdb full-sync rollback recovery"
    statement = "Isolates incoming diskless RDB decoding in tempDb so mid-stream disconnects or corrupt payloads discard tempDb without disturbing the replica's live keyspace."
    steps = [
        ael.Step(ref.component("replication").operation("load_sync_bulk_payload")) {
            action = "Decode RDB into tempDb while serving reads; discard tempDb on error or swapMainDbWithTempDb atomically on success."
        }
    ]
    preserves = [ref.invariant("diskless_swapdb_atomic_rollback")]
}

ael.Decision("unified_refcounted_repl_buffer") {
    title = "Share one refcounted replBufBlock list across backlog and all replicas"
    statement = "Primary writes append once into global server.repl_buffer_blocks chunks reference-counted by the backlog and every replica cursor instead of maintaining a separate circular backlog plus per-replica output buffers."
    rationale = "Eliminates N-way memory duplication and memcpy overhead during fan-out to many replicas or slow full-sync buffer accumulation while bounding memory via incremental zero-refcount trimming."
    motivated_by = [ref.requirement("primary_replica_streaming_replication"), ref.invariant("repl_buffer_shared_refcount_safety")]
    governs = [ref.component("replication").state("repl_buffer_backlog"), ref.component("replication").operation("feed_replication_buffer")]
    rejected_alternatives = {
        separate_backlog_and_per_replica_obuf = "Duplicating every write into a circular backlog and each replica's reply buffer multiplies RAM usage linearly with replica count."
    }
}

ael.Decision("psync2_dual_replid_history") {
    title = "Retain previous primary replid2 and second_replid_offset across promotions"
    statement = "When a replica is promoted via shiftReplicationId, it copies its prior replid into server.replid2, records second_replid_offset = master_repl_offset + 1, and generates a fresh server.replid."
    rationale = "Allows sibling replicas that were replicating from the former primary up to the cutover offset to partially resync with the newly promoted primary without triggering a full-RDB resync storm."
    motivated_by = [ref.requirement("primary_replica_streaming_replication"), ref.invariant("psync2_dual_replid_offset_bound")]
    governs = [ref.interface("psync2_replication_protocol"), ref.component("replication").operation("try_partial_resync")]
    rejected_alternatives = {
        single_replid_only = "Changing a single replication ID on failover forces every sibling replica to run a costly full RDB resync."
    }
}

impl.Bind(ref.component("replication")) {
    owns = [impl.glob("src/replication.c")]
}

impl.Bind(ref.interface("psync2_replication_protocol")) {
    code = [
        impl.symbol("syncWithMaster", file = "src/replication.c")
        impl.symbol("shiftReplicationId", file = "src/replication.c")
    ]
}

impl.Bind(ref.component("replication").state("repl_buffer_backlog")) {
    code = [impl.symbol("createReplicationBacklog", file = "src/replication.c")]
}

impl.Bind(ref.component("replication").operation("try_partial_resync")) {
    code = [impl.symbol("masterTryPartialResynchronization", file = "src/replication.c")]
    verified_by = [
        impl.file("tests/integration/psync2.tcl", purpose = "Tests PSYNC2 dual-replid partial resync across failovers and chained replicas.")
        impl.file("tests/integration/replication-psync.tcl", purpose = "Tests partial vs full resync transitions and backlog coverage bounds.")
    ]
}

impl.Bind(ref.component("replication").operation("feed_replication_buffer")) {
    code = [impl.symbol("feedReplicationBuffer", file = "src/replication.c")]
    verified_by = [impl.file("tests/integration/replication-buffer.tcl", purpose = "Verifies shared refcounted repl_buffer_blocks trimming and replica buffer limits.")]
}

impl.Bind(ref.component("replication").operation("handoff_bgsave_to_replicas")) {
    code = [impl.symbol("updateSlavesWaitingBgsave", file = "src/replication.c")]
    verified_by = [impl.file("tests/integration/replication.tcl", purpose = "Exercises disk and diskless BGSAVE-to-replica handoff and online streaming.")]
}

impl.Bind(ref.component("replication").operation("load_sync_bulk_payload")) {
    code = [impl.symbol("readSyncBulkPayload", file = "src/replication.c")]
    verified_by = [
        impl.file("tests/integration/replication.tcl", purpose = "Exercises disk and diskless swapdb/on-empty-db snapshot loading on replicas.")
        impl.file("tests/cluster/tests/17-diskless-load-swapdb.tcl", purpose = "Verifies diskless swapdb preserves live data on failure and swaps cleanly on completion.")
    ]
}

impl.Bind(ref.component("replication").operation("wait_for_replicas")) {
    code = [impl.symbol("waitCommand", file = "src/replication.c")]
    verified_by = [impl.file("tests/unit/wait.tcl", purpose = "Tests WAIT acknowledgment counts, timeouts, and replica rejection.")]
}

impl.Bind(ref.component("replication").operation("coordinated_failover")) {
    code = [impl.symbol("failoverCommand", file = "src/replication.c")]
    verified_by = [impl.file("tests/integration/failover.tcl", purpose = "Tests coordinated FAILOVER TO/TIMEOUT/FORCE/ABORT handover flows.")]
}

impl.Bind(ref.invariant("psync2_dual_replid_offset_bound")) {
    verified_by = [
        impl.file("tests/integration/psync2.tcl", purpose = "Verifies replid/replid2 and second_replid_offset acceptance and rejection boundaries.")
        impl.file("tests/integration/psync2-master-restart.tcl", purpose = "Verifies PSYNC2 continuity across primary restarts.")
    ]
}

impl.Bind(ref.invariant("repl_buffer_shared_refcount_safety")) {
    verified_by = [impl.file("tests/integration/replication-buffer.tcl", purpose = "Tests shared replication buffer refcounting, resizing, and incremental block trimming.")]
}

impl.Bind(ref.invariant("diskless_swapdb_atomic_rollback")) {
    verified_by = [
        impl.file("tests/integration/replication.tcl", purpose = "Exercises repl-diskless-load=swapdb load and error rollback.")
        impl.file("tests/cluster/tests/17-diskless-load-swapdb.tcl", purpose = "Verifies swapdb rollback and read availability during async loading.")
    ]
}

impl.Bind(ref.invariant("wait_and_min_replicas_write_gate")) {
    verified_by = [
        impl.file("tests/unit/wait.tcl", purpose = "Tests WAIT offset blocking and REPLCONF ACK wakeup.")
        impl.file("tests/integration/replication-2.tcl", purpose = "Tests min-replicas-to-write and min-replicas-max-lag write rejection.")
    ]
}
