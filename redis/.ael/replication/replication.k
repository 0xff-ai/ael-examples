import ael
import ael.impl
import ael.ref
import ext

ael.Component("replication") {
    title = "PSYNC2 replication"
    runtime = "main_loop (master and replica), with RDB transfer via forked_child or diskless socket pipe"
    statement = "Owns master/replica roles, PSYNC2 dual-replid negotiation, the shared replication buffer and backlog, full and partial resync, WAIT, and FAILOVER."
    implements = [ref.interface("replication_stream")]
    consumes = [ref.interface("rdb_format")]
    uses = [
        ael.Use(ref.component("persistence")) { purpose = "BGSAVE for full sync (disk or diskless) and RDB load on the replica." }
        ael.Use(ref.component("networking")) { purpose = "Replica and master links are ordinary clients with CLIENT_SLAVE / CLIENT_MASTER flags." }
        ael.Use(ref.component("keyspace")) { purpose = "Empties or swaps databases before loading a full sync payload." }
        ael.Use(ref.component("server")) { purpose = "processCommand for the master stream and propagation feed." }
        ael.Use(ref.component("event_loop")) { purpose = "Non-blocking connect/handshake handlers and RDB pipe readers." }
        ael.Use(ref.component("libs")) { purpose = "rax index over buffer blocks, sds, adlist." }
    ]
    satisfies = [ref.requirement("async_replication")]
    preserves = [
        ref.invariant("propagation_matches_execution")
        ref.invariant("replica_dataset_follows_master")
        ref.invariant("single_snapshot_child")
        ref.invariant("paused_dataset_is_static")
    ]
}

impl.Bind(ref.component("replication")) {
    owns = [impl.glob("src/replication.c", purpose = "PSYNC2 master/replica state machine, shared refcounted replBufBlock backlog, full/partial resync, WAIT, and FAILOVER.")]
}

# --- Config ----------------------------------------------------------------

ext.RedisConfig(ref.component("replication"), "replica_read_only") {
    title = "replica-read-only"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["yes", "no"]
    default = "yes"
    statement = "Replicas reject write commands from normal clients with -READONLY."
}

ext.RedisConfig(ref.component("replication"), "repl_diskless_sync") {
    title = "repl-diskless-sync"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["no", "yes"]
    default = "no"
    statement = "Full sync streams the RDB from the fork child directly to replica sockets instead of writing to disk first."
}

ext.RedisConfig(ref.component("replication"), "min_replicas_to_write") {
    title = "min-replicas-to-write"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["0", "1+"]
    default = "0"
    statement = "Masters reject writes with -NOREPLICAS when fewer replicas than this acked within min-replicas-max-lag seconds."
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("replication"), "replication_identity") {
    title = "Dual replication identity"
    form = "model"
    persistence = "disk"
    access = "shared_read"
    concurrency = "single_owner"
    durability_stage = "media"
    owner_executor = "main_loop"
    statement = "server.replid, server.replid2, server.second_replid_offset, and server.master_repl_offset naming this node's replication history."
    description = "Persisted as RDB aux fields (repl-id, repl-offset) so restarts preserve PSYNC2 eligibility."
    preserves = [ref.invariant("propagation_matches_execution")]
}

ext.RedisState(ref.component("replication"), "backlog") {
    title = "Shared replication backlog"
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "append_only"
    durability_stage = "replicated"
    owner_executor = "main_loop"
    derived_from = ref.component("keyspace").state("keyspace")
    consistency = "eventual: ordered byte stream of propagated master mutations retained over [repl_backlog->offset, repl_backlog->offset + histlen]"
    statement = "Circular replication history (repl-backlog-size) built from shared refcounted replBufBlock nodes indexed by offset in a rax."
    description = "Trimmed incrementally in beforeSleep; blocks pinned by a lagging replica stay live until that replica advances or is disconnected by client-output-buffer-limit."
}

ext.RedisState(ref.component("replication"), "replica_link") {
    title = "Replica sync state machine"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    phases = ["none", "connect", "connecting", "handshake", "transfer", "connected"]
    transitions = [
        ael.Transition { from = "none", to = "connect", via = [ref.component("replication").operation("set_master")], condition = "REPLICAOF host port" }
        ael.Transition { from = "connect", to = "connecting", via = [ref.component("replication").operation("replication_cron")] }
        ael.Transition { from = "connecting", to = "handshake", via = [ref.component("replication").operation("replica_sync")], condition = "socket connected" }
        ael.Transition { from = "handshake", to = "transfer", via = [ref.component("replication").operation("replica_sync")], condition = "+FULLRESYNC" }
        ael.Transition { from = "handshake", to = "connected", via = [ref.component("replication").operation("replica_sync")], condition = "+CONTINUE (partial resync)" }
        ael.Transition { from = "transfer", to = "connected", via = [ref.component("replication").operation("replica_sync")], condition = "RDB fully loaded" }
        ael.Transition { from = "transfer", to = "connect", via = [ref.component("replication").operation("replication_cron")], condition = "transfer timeout or load error" }
        ael.Transition { from = "handshake", to = "connect", via = [ref.component("replication").operation("replication_cron")], condition = "handshake timeout or error" }
        ael.Transition { from = "connected", to = "connect", via = [ref.component("replication").operation("cache_master")], condition = "master link lost; master cached for PSYNC" }
        ael.Transition { from = "connected", to = "none", via = [ref.component("replication").operation("unset_master")], condition = "REPLICAOF NO ONE / failover promotion" }
    ]
    statement = "server.repl_state on a replica tracking REPL_STATE_* from connect through PING/AUTH/REPLCONF/PSYNC handshake to transfer and connected."
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("replication"), "feed_replicas") {
    title = "Feed shared replication stream"
    interface = ref.interface("replication_stream")
    executor = "main_loop"
    commits = [
        ext.RedisCommit { kind = "append", durability = "replica" }
    ]
    statement = "Appends a propagated command (with SELECT on db change) to the shared replication buffer and backlog, advancing master_repl_offset."
    writes = [ref.component("replication").state("backlog"), ref.component("replication").state("replication_identity")]
    pre = ["Called on main_loop from propagatePendingCommands() with deterministic command argv."]
    post = ["Bytes are appended once to the shared replBufBlock tail and master_repl_offset increments by the exact byte length."]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("replication").operation("feed_replicas")) {
    code = [
        impl.symbol("replicationFeedSlaves", file = "src/replication.c", purpose = "Appends propagated commands to the shared backlog on top-level masters; returns immediately on chained replicas.")
        impl.symbol("replicationFeedStreamFromMasterStream", file = "src/replication.c", purpose = "Forwards the top master's exact byte stream on sub-replicas so downstream offsets and replids match verbatim.")
        impl.symbol("feedReplicationBuffer", file = "src/replication.c", purpose = "Appends bytes once to the shared refcounted replBufBlock tail and advances master_repl_offset.")
    ]
    verified_by = [impl.file("tests/integration/replication-buffer.tcl"), impl.file("tests/integration/replication.tcl")]
}

ext.RedisCommand(ref.component("replication"), "psync_master") {
    title = "PSYNC master negotiation"
    interface = ref.interface("replication_stream")
    arity = -3
    flags = ["readonly", "admin", "noscript", "no_prop_ok"]
    acl = ["@admin", "@slow", "@dangerous"]
    statement = "Negotiates PSYNC2: serves +CONTINUE from backlog if dual replid and offset match, otherwise falls back to +FULLRESYNC with BGSAVE attachment."
    reads = [ref.component("replication").state("replication_identity"), ref.component("replication").state("backlog")]
    writes = [ref.component("replication").state("backlog"), ref.component("replication").state("replication_identity")]
    calls = [ref.component("persistence").operation("rdb_bgsave"), ref.component("replication").operation("handoff_full_resync")]
    pre = [
        "Requesting client is not already CLIENT_SLAVE, has no pending replies, and server is not mid-failover or disconnected from its own master."
        "Filtered RDB requests require SLAVE_CAPA_EOF (diskless socket target)."
    ]
    post = [
        "Partial resync hit: marks client SLAVE_STATE_ONLINE, sends +CONTINUE <replid>, and queues backlog tail from psync_offset."
        "Partial resync miss: transitions client to WAIT_BGSAVE_START/WAIT_BGSAVE_END and replies +FULLRESYNC <replid> <offset> aligned to the exact snapshot fork offset."
    ]
    errors = {
        NOMASTERLINK = "Refused while failing over or while a chained replica is disconnected from its master."
        PendingOutput = "Rejected when clientHasPendingReplies(c) is true because the reply buffer must capture clean post-snapshot diffs."
        NeedFullResync = "Unknown replid, offset > second_replid_offset for replid2, offset outside backlog bounds, or '?' replid: falls back to full resync."
    }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("replication").operation("psync_master")) {
    code = [
        impl.symbol("masterTryPartialResynchronization", file = "src/replication.c", purpose = "Accepts +CONTINUE only when (replid == server.replid OR (replid == server.replid2 AND offset <= second_replid_offset)) and repl_backlog covers [offset, offset+histlen].")
        impl.symbol("syncCommand", file = "src/replication.c", purpose = "Handles SYNC/PSYNC; on miss creates backlog if absent, reuses a compatible disk BGSAVE by copying its replica buffer at psync_initial_offset, or queues SLAVE_STATE_WAIT_BGSAVE_START.")
        impl.symbol("startBgsaveForReplication", file = "src/replication.c", purpose = "Launches disk or diskless socket BGSAVE for waiting replicas.")
    ]
    verified_by = [
        impl.file("tests/integration/psync2.tcl")
        impl.file("tests/integration/psync2-reg.tcl")
        impl.file("tests/integration/replication-psync.tcl")
    ]
}

ext.RedisOp(ref.component("replication"), "handoff_full_resync") {
    title = "Snapshot-to-buffer handoff"
    interface = ref.interface("replication_stream")
    executor = "main_loop"
    handoff_from = "forked_child"
    statement = "Transitions waiting replicas from BGSAVE snapshot transfer to live buffered replication without losing or duplicating writes."
    reads = [ref.component("replication").state("backlog")]
    writes = [ref.component("replication").state("replication_identity")]
    pre = ["Invoked on main_loop from backgroundSaveDoneHandler() after RDB child exits for slaves in SLAVE_STATE_WAIT_BGSAVE_END."]
    post = [
        "Disk BGSAVE: slave enters SLAVE_STATE_SEND_BULK with $len preamble and sendBulkToSlave write handler."
        "Diskless BGSAVE: slave enters SLAVE_STATE_ONLINE with repl_put_online_on_ack=1 until REPLCONF ACK enables buffered diff writes."
    ]
    errors = {
        BgsaveFailed = "Non-OK child exit or inability to open/stat dump.rdb disconnects the waiting replica via freeClient()."
    }
    effects = { has = ["io"] }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("replication").operation("handoff_full_resync")) {
    code = [
        impl.symbol("updateSlavesWaitingBgsave", file = "src/replication.c", purpose = "Transitions disk BGSAVE replicas to SLAVE_STATE_SEND_BULK (dump.rdb) and diskless replicas to SLAVE_STATE_ONLINE with repl_put_online_on_ack=1 until REPLCONF ACK after the 40-byte EOF marker.")
        impl.symbol("replicationSetupSlaveForFullResync", file = "src/replication.c", purpose = "Sends +FULLRESYNC <replid> <offset> aligned to the exact snapshot fork offset.")
        impl.symbol("sendBulkToSlave", file = "src/replication.c", purpose = "Streams disk dump.rdb bytes to a replica in SLAVE_STATE_SEND_BULK before enabling live buffered diff writes.")
    ]
    verified_by = [impl.file("tests/integration/replication.tcl"), impl.file("tests/integration/replication-4.tcl")]
}

ext.RedisOp(ref.component("replication"), "replica_sync") {
    title = "Replica handshake and RDB load"
    interface = ref.interface("replication_stream")
    executor = "main_loop"
    statement = "Runs the non-blocking replica handshake, attempts PSYNC with cached master identity, and loads full-sync RDB payloads from disk or socket."
    writes = [
        ref.component("replication").state("replica_link")
        ref.component("replication").state("replication_identity")
        ref.component("keyspace").state("keyspace")
    ]
    calls = [ref.component("persistence").operation("rdb_load")]
    pre = ["Replica has masterhost configured and socket connected (REPL_STATE_CONNECTING or later)."]
    post = ["On +CONTINUE or clean RDB load, replica enters REPL_STATE_CONNECTED and applies the live master stream."]
    errors = {
        LoadFailed = "Corrupt or truncated RDB payload aborts transfer, preserves prior db when swapdb is used, and retries from replicationCron."
    }
    effects = { has = ["io"] }
    preserves = [ref.invariant("replica_dataset_follows_master")]
}

impl.Bind(ref.component("replication").operation("replica_sync")) {
    code = [
        impl.symbol("syncWithMaster", file = "src/replication.c", purpose = "Drives the non-blocking PING/AUTH/REPLCONF/PSYNC replica handshake.")
        impl.symbol("slaveTryPartialResynchronization", file = "src/replication.c", purpose = "Sends cached master replid and offset to attempt +CONTINUE before falling back to full resync.")
        impl.symbol("readSyncBulkPayload", file = "src/replication.c", purpose = "Loads full-sync RDB from disk or socket; under repl-diskless-load swapdb/on-empty-db loads into a temp db and swaps atomically on success.")
    ]
    verified_by = [impl.file("tests/integration/replication.tcl"), impl.file("tests/integration/replication-4.tcl")]
}

ext.RedisCommand(ref.component("replication"), "set_master") {
    title = "REPLICAOF master switch"
    interface = ref.interface("resp_protocol")
    arity = 3
    flags = ["admin", "noscript", "stale", "no_prop_ok"]
    acl = ["@admin", "@slow", "@dangerous"]
    statement = "Configures this node as a replica of host:port, caching any prior master state for PSYNC2 and initiating connection."
    writes = [ref.component("replication").state("replica_link")]
    pre = ["Caller authorized for @admin REPLICAOF with valid host and port."]
    post = ["replica_link transitions to connect; prior master link is cached if connected."]
    errors = {
        InvalidPort = "Non-numeric or out-of-range port rejects REPLICAOF without changing role."
    }
}

impl.Bind(ref.component("replication").operation("set_master")) {
    code = [impl.symbol("replicationSetMaster", file = "src/replication.c"), impl.symbol("replicaofCommand", file = "src/replication.c")]
    verified_by = [impl.file("tests/integration/replication.tcl")]
}

ext.RedisOp(ref.component("replication"), "unset_master") {
    title = "Promote replica to master"
    executor = "main_loop"
    statement = "Promotes a replica to master: disconnects master link, shifts replid into replid2 with cutoff offset+1, and lets sub-replicas PSYNC2."
    writes = [ref.component("replication").state("replica_link"), ref.component("replication").state("replication_identity")]
    pre = ["Node is currently a replica (server.masterhost != NULL) being promoted via REPLICAOF NO ONE or failover."]
    post = ["replid2 holds prior replid up to second_replid_offset = master_repl_offset + 1, a fresh replid is generated, and sub-replicas can partially resync."]
}

impl.Bind(ref.component("replication").operation("unset_master")) {
    code = [
        impl.symbol("replicationUnsetMaster", file = "src/replication.c", purpose = "Disconnects master link and promotes replica to master.")
        impl.symbol("shiftReplicationId", file = "src/replication.c", purpose = "Copies replid -> replid2 with second_replid_offset = master_repl_offset + 1 and mints a fresh replid so sub-replicas can PSYNC2.")
    ]
    verified_by = [impl.file("tests/integration/psync2.tcl")]
}

ext.RedisOp(ref.component("replication"), "cache_master") {
    title = "Cache disconnected master"
    executor = "main_loop"
    statement = "Preserves the disconnected master client struct and its replication offset so the next reconnect can attempt PSYNC2 instead of full resync."
    writes = [ref.component("replication").state("replica_link")]
    pre = ["Master client is disconnecting while repl_state == REPL_STATE_CONNECTED."]
    post = ["server.cached_master stores replid and reploff; replica_link returns to connect for retry."]
}

impl.Bind(ref.component("replication").operation("cache_master")) {
    code = [impl.symbol("replicationCacheMaster", file = "src/replication.c"), impl.symbol("replicationResurrectCachedMaster", file = "src/replication.c")]
    verified_by = [impl.file("tests/integration/psync2-pingoff.tcl")]
}

ext.RedisCommand(ref.component("replication"), "wait_replicas") {
    title = "WAIT replication barrier"
    interface = ref.interface("resp_protocol")
    arity = 3
    flags = ["noscript", "no_prop_ok"]
    acl = ["@keyspace", "@slow"]
    statement = "Blocks the calling client until numreplicas replicas acknowledge the client's last write offset or timeout expires."
    calls = [ref.component("networking").operation("block_client")]
    pre = ["Node is a master; numreplicas >= 0 and timeout >= 0."]
    post = ["Replies with the integer count of replicas whose repl_ack_off >= c->woff."]
    errors = {
        ERR = "WAIT on a replica or with negative arguments returns an error."
    }
}

impl.Bind(ref.component("replication").operation("wait_replicas")) {
    code = [
        impl.symbol("waitCommand", file = "src/replication.c", purpose = "Returns immediately inside MULTI or when already satisfied; observes replica receipt in memory rather than disk fsync or linearizable failover.")
        impl.symbol("processClientsWaitingReplicas", file = "src/replication.c", purpose = "Unblocks WAIT clients once enough replicas report repl_ack_off >= c->woff.")
    ]
    verified_by = [impl.file("tests/unit/wait.tcl")]
}

ext.RedisCommand(ref.component("replication"), "failover") {
    title = "Coordinated FAILOVER command"
    interface = ref.interface("resp_protocol")
    arity = -1
    flags = ["admin", "noscript", "stale", "no_prop_ok"]
    acl = ["@admin", "@slow", "@dangerous"]
    statement = "Pauses writes on the master, waits for a target replica to reach master_repl_offset, then hands off leadership via PSYNC FAILOVER."
    calls = [ref.component("networking").operation("pause_clients"), ref.component("replication").operation("set_master")]
    pre = ["Node is a master with at least one online replica (or specified TO host port)."]
    post = ["Target replica promotes with matching replid/offset and old master demotes to replica, or failover aborts and unpauses writes."]
    errors = {
        Aborted = "Timeout without FORCE, target disconnect, or FAILOVER ABORT: unpauses writes and keeps current master role."
    }
    preserves = [ref.invariant("paused_dataset_is_static")]
    satisfies = [ref.requirement("automatic_failover")]
}

impl.Bind(ref.component("replication").operation("failover")) {
    code = [impl.symbol("failoverCommand", file = "src/replication.c"), impl.symbol("updateFailoverStatus", file = "src/replication.c"), impl.symbol("abortFailover", file = "src/replication.c")]
    verified_by = [impl.file("tests/integration/failover.tcl")]
}

ext.RedisOp(ref.component("replication"), "replication_cron") {
    title = "Replication cron maintenance"
    executor = "main_loop"
    statement = "Runs every second: reconnects or times out master links, pings replicas, sends REPLCONF ACK, frees idle backlog, and starts pending full-sync forks."
    writes = [ref.component("replication").state("replica_link"), ref.component("replication").state("backlog")]
    pre = ["Called once per second on main_loop from serverCron()."]
    post = ["Timed-out links disconnected, idle backlog reclaimed after repl-backlog-ttl, and deferred diskless/disk sync forks launched."]
    effects = { has = ["io"] }
}

impl.Bind(ref.component("replication").operation("replication_cron")) {
    code = [impl.symbol("replicationCron", file = "src/replication.c"), impl.symbol("replicationStartPendingFork", file = "src/replication.c")]
}

# --- Decisions -------------------------------------------------------------

ael.Decision("shared_replication_buffer") {
    title = "Shared refcounted replication buffer"
    statement = "Share one refcounted block list between the backlog and all replica output buffers instead of copying the stream per replica."
    rationale = "Replication stream memory stays O(stream) rather than O(stream x replicas), at the cost of refcount bookkeeping and lagging replicas pinning old blocks."
    governs = [ref.component("replication"), ref.component("replication").state("backlog")]
    rejected_alternatives = {
        per_replica_copy = "Pre-7.0 design duplicated every write into each replica's reply list and the backlog, multiplying memory linearly with replica count."
    }
}
