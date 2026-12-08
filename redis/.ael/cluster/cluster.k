import ael
import ael.impl
import ael.ref
import ext

ael.Component("cluster") {
    title = "Redis cluster sharding"
    runtime = "main_loop; cluster bus handlers on the same aeEventLoop"
    statement = "Owns Redis Cluster: 16384-slot sharding, node gossip, failure detection, replica election, epochs, slot migration, and client redirection."
    implements = [ref.interface("cluster_bus"), ref.interface("cluster_nodes_conf")]
    uses = [
        ael.Use(ref.component("server")) { purpose = "Hooks into processCommand for redirection and beforeSleep for deferred todo actions." }
        ael.Use(ref.component("replication")) { purpose = "Replicas follow masters via replicationSetMaster; promotion uses replicationUnsetMaster." }
        ael.Use(ref.component("keyspace")) { purpose = "Per-slot key counting and deletion when slots are lost." }
        ael.Use(ref.component("persistence")) { purpose = "DUMP/RESTORE/MIGRATE payloads use rdb_format." }
        ael.Use(ref.component("pubsub")) { purpose = "Forwards PUBLISH and SPUBLISH over the cluster bus." }
        ael.Use(ref.component("networking")) { purpose = "Redirect replies and CLIENT_ASKING flags." }
        ael.Use(ref.component("event_loop")) { purpose = "Bus accept, read, and AE_BARRIER write handlers." }
        ael.Use(ref.component("libs")) { purpose = "dict of nodes, sds, crc16 slot table." }
    ]
    satisfies = [ref.requirement("automatic_failover")]
    preserves = [ref.invariant("cluster_slot_single_owner"), ref.invariant("cluster_vote_durable_before_send")]
}

impl.Bind(ref.component("cluster")) {
    owns = [
        impl.glob("src/cluster.*", purpose = "16384-slot sharding, gossip bus, failover voting, resharding, and in-place nodes.conf persistence.")
        impl.glob("src/crc16.c", purpose = "CRC16 hash computing keyHashSlot for Cluster and CLI tools.")
    ]
}

# --- Config & Format -------------------------------------------------------

ext.RedisConfig(ref.component("cluster"), "cluster_enabled") {
    title = "cluster-enabled"
    set_at = "boot"
    runtime_mutable = False
    values = ["no", "yes"]
    default = "no"
    statement = "Starts the node in cluster mode with the gossip bus on port+10000 (or cluster-port); immutable at runtime."
}

ext.RedisConfig(ref.component("cluster"), "cluster_require_full_coverage") {
    title = "cluster-require-full-coverage"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["yes", "no"]
    default = "yes"
    statement = "Reports CLUSTERDOWN for all queries if any slot is unassigned or owned by a FAILed master."
}

ext.WireFormat("cluster_nodes_conf") {
    title = "Cluster nodes.conf format"
    mechanism = "format"
    min_version = "Redis Cluster nodes.conf v1"
    magic = "40-hex-char node-id records with 'myself' flag plus 'vars currentEpoch <n> lastVoteEpoch <n>'"
    integrity = "Exclusive flock() at boot; clusterLoadConfig validates mandatory myself entry, token counts, and slot ranges, aborting on torn files"
    compatibility = "One line per node (id, ip:port@cport[,hostname], flags, master, ping/pong, configEpoch, link-state, slots) plus vars line."
    statement = "Per-node cluster topology and epoch file (cluster-config-file) locked with flock at startup and rewritten in place."
}

# --- Invariants ------------------------------------------------------------

ael.Invariant("cluster_slot_single_owner") {
    title = "Cluster slot single owner"
    category = "consistency"
    statement = "Each slot converges to the single master claiming it with the highest configEpoch; equal epochs are broken by node ID."
    scope = [ref.component("cluster")]
    when = [ael.ConfigGate { config = ref.component("cluster").config("cluster_enabled"), any_of = ["yes"] }]
}

impl.Bind(ref.invariant("cluster_slot_single_owner")) {
    verified_by = [impl.file("tests/cluster/tests/08-update-msg.tcl"), impl.file("tests/cluster/tests/14-consistency-check.tcl")]
}

ael.Invariant("cluster_vote_durable_before_send") {
    title = "Failover vote durable before send"
    category = "safety"
    statement = "A master grants at most one failover vote per currentEpoch, and persists lastVoteEpoch to nodes.conf before the vote leaves the node."
    scope = [ref.component("cluster")]
    assumes = [ref.assumption("fsync_persists_to_media")]
}

impl.Bind(ref.invariant("cluster_vote_durable_before_send")) {
    verified_by = [impl.file("tests/cluster/tests/02-failover.tcl"), impl.file("tests/cluster/tests/03-failover-loop.tcl")]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("cluster"), "cluster_state") {
    title = "Cluster topology state"
    form = "model"
    persistence = "disk"
    access = "shared_read"
    concurrency = "single_owner"
    durability_stage = "media"
    owner_executor = "main_loop"
    phases = ["ok", "fail"]
    transitions = [
        ael.Transition { from = "ok", to = "fail", via = [ref.component("cluster").operation("update_state")], condition = "slot uncovered (full coverage) or minority partition" }
        ael.Transition { from = "fail", to = "ok", via = [ref.component("cluster").operation("update_state")], condition = "coverage restored after rejoin delay" }
    ]
    statement = "clusterState: node table, slots[] owner map, currentEpoch, lastVoteEpoch, and ok/fail availability state."
    preserves = [ref.invariant("cluster_slot_single_owner"), ref.invariant("cluster_vote_durable_before_send")]
}

ext.RedisState(ref.component("cluster"), "slot_migration") {
    title = "Slot migration state machine"
    form = "model"
    persistence = "memory"
    access = "shared_read"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    phases = ["stable", "migrating", "importing"]
    transitions = [
        ael.Transition { from = "stable", to = "migrating", via = [ref.component("cluster").operation("set_slot_state")], condition = "CLUSTER SETSLOT <slot> MIGRATING <target_id> on owning master" }
        ael.Transition { from = "stable", to = "importing", via = [ref.component("cluster").operation("set_slot_state")], condition = "CLUSTER SETSLOT <slot> IMPORTING <source_id> on non-owning master" }
        ael.Transition { from = "migrating", to = "stable", via = [ref.component("cluster").operation("set_slot_state")], condition = "CLUSTER SETSLOT <slot> STABLE, or NODE <target_id> once countKeysInSlot == 0" }
        ael.Transition { from = "importing", to = "stable", via = [ref.component("cluster").operation("set_slot_state")], condition = "CLUSTER SETSLOT <slot> STABLE, or NODE <myself> bumping configEpoch" }
    ]
    statement = "Per-slot migrating_slots_to[] and importing_slots_from[] tables controlling ASK redirection and ASKING acceptance during live resharding."
    preserves = [ref.invariant("cluster_slot_single_owner")]
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("cluster"), "route_command") {
    title = "Cluster slot routing"
    executor = "main_loop"
    statement = "Maps a command's keys to one hash slot and decides whether to serve locally or reply -MOVED/-ASK/-TRYAGAIN/-CROSSSLOT/-CLUSTERDOWN."
    reads = [ref.component("cluster").state("cluster_state"), ref.component("cluster").state("slot_migration")]
    pre = ["Cluster mode is enabled and command key specs resolve >= 1 key."]
    post = ["Returns myself if executable locally, or sets error_code and invokes clusterRedirectClient()."]
    errors = {
        CROSSSLOT = "Keys hash to different slots."
        MOVED = "Slot is permanently owned by another node."
        ASK = "Slot is in migrating phase and requested key is missing locally."
        TRYAGAIN = "Multi-key request during migration with keys split across source and target."
        CLUSTERDOWN = "Cluster state is fail or slot is unbound (reads may pass with cluster-allow-reads-when-down)."
    }
    effects = { forbids = ["io", "blocking"] }
}

impl.Bind(ref.component("cluster").operation("route_command")) {
    code = [
        impl.symbol("getNodeByQuery", file = "src/cluster.c", purpose = "Resolves slot ownership (skipped for master link and keyless commands); migrating slots serve existing keys and -ASK missing ones, importing slots require one-shot CLIENT_ASKING or READONLY.")
        impl.symbol("clusterRedirectClient", file = "src/cluster.c", purpose = "Emits -MOVED, -ASK, -TRYAGAIN, -CROSSSLOT, or -CLUSTERDOWN replies.")
        impl.symbol("keyHashSlot", file = "src/cluster.c", purpose = "Computes the 0..16383 hash slot (respecting {hash_tag} substrings) via crc16.")
    ]
    verified_by = [impl.file("tests/unit/cluster.tcl"), impl.file("tests/cluster/tests/20-half-migrated-slot.tcl")]
}

ext.RedisCommand(ref.component("cluster"), "set_slot_state") {
    title = "CLUSTER SETSLOT and ASKING"
    interface = ref.interface("resp_protocol")
    arity = -1
    flags = ["admin", "no_prop_ok"]
    acl = ["@admin", "@slow", "@dangerous"]
    statement = "Drives live slot migration transitions (MIGRATING, IMPORTING, STABLE, NODE) and handles one-shot ASKING client flags."
    writes = [ref.component("cluster").state("slot_migration"), ref.component("cluster").state("cluster_state")]
    pre = ["SETSLOT runs only on master nodes in cluster mode with a valid slot 0..16383 and known target master node ID."]
    post = ["Updates migrating_slots_to/importing_slots_from or slot ownership and schedules CLUSTER_TODO_SAVE_CONFIG."]
    errors = {
        NotMasterOrOwner = "Refuses SETSLOT on replicas, MIGRATING on non-owner, IMPORTING on current owner, or unknown/replica target."
        KeysRemaining = "SETSLOT NODE <other> fails while local keys still exist in that slot."
    }
    preserves = [ref.invariant("cluster_slot_single_owner")]
}

impl.Bind(ref.component("cluster").operation("set_slot_state")) {
    code = [
        impl.symbol("clusterCommand", file = "src/cluster.c", purpose = "Handles CLUSTER SETSLOT transitions; claiming an importing slot via NODE <myself> clears importing state and bumps configEpoch.")
        impl.symbol("askingCommand", file = "src/cluster.c", purpose = "Sets one-shot CLIENT_ASKING so the next command may access an importing slot.")
        impl.symbol("countKeysInSlot", file = "src/cluster.c", purpose = "Counts keys remaining in a slot so SETSLOT NODE <other> refuses to relinquish non-empty migrating slots.")
    ]
    verified_by = [impl.file("tests/cluster/tests/04-resharding.tcl"), impl.file("tests/cluster/tests/20-half-migrated-slot.tcl")]
}

ext.RedisOp(ref.component("cluster"), "process_packet") {
    title = "Cluster bus packet handler"
    interface = ref.interface("cluster_bus")
    executor = "main_loop"
    statement = "Validates a cluster bus message's signature, length, and type, then applies gossip, PFAIL/FAIL reports, epoch/slot updates, votes, and pubsub."
    reads = [ref.component("cluster").state("cluster_state")]
    writes = [ref.component("cluster").state("cluster_state")]
    pre = ["Full clusterMsg frame received on a clusterLink socket."]
    post = ["Valid gossip, failover auth, or UPDATE packets update cluster_state and schedule config save if epochs/slots changed."]
    errors = {
        InvalidLength = "Messages whose totlen or magic disagrees with their type are dropped while keeping the link."
    }
    preserves = [ref.invariant("cluster_slot_single_owner")]
}

impl.Bind(ref.component("cluster").operation("process_packet")) {
    code = [impl.symbol("clusterProcessPacket", file = "src/cluster.c"), impl.symbol("clusterProcessGossipSection", file = "src/cluster.c")]
    verified_by = [impl.file("tests/cluster/tests/01-faildet.tcl"), impl.file("tests/cluster/tests/24-links.tcl")]
}

ext.RedisOp(ref.component("cluster"), "update_slots_config") {
    title = "Rebind slots by configEpoch"
    executor = "main_loop"
    statement = "Rebinds slots to a sender advertising a strictly higher configEpoch, demoting this node to replica if it lost all slots to the sender."
    writes = [ref.component("cluster").state("cluster_state"), ref.component("keyspace").state("keyspace")]
    calls = [ref.component("replication").operation("set_master")]
    pre = ["Sender is a master node carrying a higher configEpoch than the current owner of the claimed slots."]
    post = ["slots[] converges to the higher-epoch owner and schedules nodes.conf persistence."]
    preserves = [ref.invariant("cluster_slot_single_owner")]
}

impl.Bind(ref.component("cluster").operation("update_slots_config")) {
    code = [
        impl.symbol("clusterUpdateSlotsConfigWith", file = "src/cluster.c", purpose = "Rebinds slots strictly for a greater sender configEpoch and marks lost non-empty slots dirty for deletion when not demoted.")
        impl.symbol("clusterHandleConfigEpochCollision", file = "src/cluster.c", purpose = "Breaks equal configEpoch ties by bumping the lexicographically smaller node's epoch.")
    ]
    verified_by = [impl.file("tests/cluster/tests/08-update-msg.tcl")]
}

ext.RedisOp(ref.component("cluster"), "replica_failover") {
    title = "Cluster replica election"
    executor = "main_loop"
    statement = "A replica of a FAILed master requests votes for currentEpoch+1 after a rank-based delay and promotes itself on master majority."
    writes = [ref.component("cluster").state("cluster_state")]
    calls = [ref.component("replication").operation("unset_master"), ref.component("cluster").operation("save_config")]
    pre = ["Node is a replica of a FAILed master (or manual failover authorized) with valid replication data age."]
    post = ["On quorum, promotes to master with incremented configEpoch, claims old master's slots, saves nodes.conf, and broadcasts PONG."]
    errors = {
        NoQuorum = "Votes not gathered within max(2*node_timeout, 2s): retries after 2x that window."
    }
    preserves = [ref.invariant("cluster_slot_single_owner")]
    satisfies = [ref.requirement("automatic_failover")]
}

impl.Bind(ref.component("cluster").operation("replica_failover")) {
    code = [
        impl.symbol("clusterHandleSlaveFailover", file = "src/cluster.c", purpose = "Waits 500ms + random(0..500) + rank*1000 so the highest-offset replica wins (skipped on manual failover), then promotes on (cluster_size / 2) + 1 master votes.")
        impl.symbol("clusterBumpConfigEpochWithoutConsensus", file = "src/cluster.c", purpose = "Advances configEpoch on forced takeover without waiting for master quorum.")
    ]
    verified_by = [impl.file("tests/cluster/tests/02-failover.tcl"), impl.file("tests/cluster/tests/10-manual-failover.tcl")]
}

ext.RedisOp(ref.component("cluster"), "grant_vote") {
    title = "Cluster failover vote grant"
    interface = ref.interface("cluster_bus")
    executor = "main_loop"
    writes = [ref.component("cluster").state("cluster_state")]
    statement = "Master side of election: grants at most one vote per epoch to an eligible replica of a FAILed master and fsyncs lastVoteEpoch before replying."
    pre = ["Request currentEpoch >= ours; we are a master with slots; we have not voted in this epoch; no vote for a replica of the same master within 2*node_timeout."]
    post = ["lastVoteEpoch == currentEpoch is saved and fsynced via clusterBeforeSleep before FAILOVER_AUTH_ACK leaves the socket (AE_BARRIER)."]
    calls = [ref.component("cluster").operation("save_config")]
    preserves = [ref.invariant("cluster_vote_durable_before_send")]
}

impl.Bind(ref.component("cluster").operation("grant_vote")) {
    code = [
        impl.symbol("clusterSendFailoverAuthIfNeeded", file = "src/cluster.c", purpose = "Validates voter eligibility, sets lastVoteEpoch, and requests CLUSTER_TODO_SAVE_CONFIG|FSYNC_CONFIG before queueing FAILOVER_AUTH_ACK.")
        impl.symbol("clusterSendMessage", file = "src/cluster.c", purpose = "Installs the cluster link write handler with AE_BARRIER so clusterBeforeSleep saves and fsyncs before the vote leaves the socket.")
    ]
    verified_by = [impl.file("tests/cluster/tests/02-failover.tcl")]
}

ext.RedisOp(ref.component("cluster"), "save_config") {
    title = "Persist cluster nodes.conf"
    interface = ref.interface("cluster_nodes_conf")
    executor = "main_loop"
    commits = [
        ext.RedisCommit {
            kind = "write"
            durability = "page_cache"
            recovery = "Pads to prior file length then ftruncate() in place; not rename-atomic, so WriteFailed returns -1 and clusterSaveConfigOrDie calls exit(1)"
        }
        ext.RedisCommit {
            kind = "fsync"
            durability = "media"
            recovery = "When do_force is set (e.g. failover vote), fsyncs fd before clusterSendMessage releases AE_BARRIER; failure aborts via clusterSaveConfigOrDie"
        }
    ]
    statement = "Rewrites nodes.conf in place (padding with newlines then truncating) and fsyncs when do_force is requested."
    reads = [ref.component("cluster").state("cluster_state")]
    pre = ["Node holds exclusive flock on cluster-config-file from boot."]
    post = ["nodes.conf contains current node table, currentEpoch, and lastVoteEpoch, synced to media when do_force != 0."]
    errors = {
        WriteFailed = "Returns -1; clusterSaveConfigOrDie exits the process."
    }
    effects = { has = ["io", "blocking"] }
    preserves = [ref.invariant("cluster_vote_durable_before_send")]
}

impl.Bind(ref.component("cluster").operation("save_config")) {
    code = [
        impl.symbol("clusterSaveConfig", file = "src/cluster.c", purpose = "Rewrites nodes.conf in place with newline padding and ftruncate (not rename-atomic) plus optional fsync.")
        impl.symbol("clusterSaveConfigOrDie", file = "src/cluster.c", purpose = "Aborts the process if critical epoch or failover-vote persistence fails.")
        impl.symbol("clusterLoadConfig", file = "src/cluster.c", purpose = "Loads and validates nodes.conf at boot, rejecting torn files left by a mid-write crash.")
    ]
}

ext.RedisOp(ref.component("cluster"), "update_state") {
    title = "Recompute cluster availability"
    executor = "main_loop"
    statement = "Recomputes cluster ok/fail from 16384-slot coverage and reachable master majority, delaying recovery after partition rejoin."
    reads = [ref.component("cluster").state("cluster_state")]
    writes = [ref.component("cluster").state("cluster_state")]
    pre = ["Called from clusterCron or clusterBeforeSleep when CLUSTER_TODO_UPDATE_STATE is set."]
    post = ["cluster_state phase reflects whether full slot coverage and majority quorum are met."]
}

impl.Bind(ref.component("cluster").operation("update_state")) {
    code = [
        impl.symbol("clusterUpdateState", file = "src/cluster.c", purpose = "Recomputes cluster ok/fail from 16384-slot coverage and reachable master quorum.")
        impl.symbol("clusterCron", file = "src/cluster.c", purpose = "Periodic gossip, failure detection, and failover trigger loop.")
        impl.symbol("clusterBeforeSleep", file = "src/cluster.c", purpose = "Drains deferred CLUSTER_TODO_SAVE_CONFIG/FSYNC_CONFIG and state updates before AE_BARRIER bus writes leave.")
    ]
    verified_by = [impl.file("tests/cluster/tests/00-base.tcl")]
}

ext.RedisCommand(ref.component("cluster"), "migrate_keys") {
    title = "MIGRATE and RESTORE commands"
    interface = ref.interface("resp_protocol")
    arity = -6
    flags = ["write", "admin"]
    acl = ["@keyspace", "@write", "@slow", "@dangerous"]
    statement = "Serializes keys in DUMP format (RDB object + version + CRC64) and RESTOREs them on the target node, deleting locally only after target +OK."
    pre = ["Target host/port reachable and keys belong to the requested db (and slot if resharding)."]
    post = ["Transferred keys exist on target and (without COPY) are deleted locally and propagated as DEL."]
    errors = {
        IOERR = "Target timeout or protocol error: local keys are kept intact and cached socket is closed."
    }
    effects = { has = ["io", "blocking"] }
}

impl.Bind(ref.component("cluster").operation("migrate_keys")) {
    code = [
        impl.symbol("migrateCommand", file = "src/cluster.c", purpose = "Serializes keys to target via RESTORE; keeps local keys intact when COPY is set.")
        impl.symbol("restoreCommand", file = "src/cluster.c", purpose = "Validates RDB version, CRC64, and compact encodings per sanitize-dump-payload before inserting.")
    ]
    verified_by = [impl.file("tests/unit/dump.tcl"), impl.file("tests/cluster/tests/04-resharding.tcl")]
}

# --- Decisions -------------------------------------------------------------

ael.Decision("gossip_with_epochs") {
    title = "Gossip and monotonic epochs"
    statement = "Coordinate cluster membership with gossip plus monotonically increasing config epochs instead of a consensus log or external coordinator."
    rationale = "Avoids external quorum services and hot-path consensus latency while resolving slot ownership conflicts deterministically by configEpoch, at the cost of asynchronous failover loss."
    governs = [ref.component("cluster"), ref.interface("cluster_bus")]
    rejected_alternatives = {
        raft_log = "Full consensus on every slot change adds latency and complexity for a system that accepts asynchronous replication losses anyway."
        external_coordinator = "Requiring ZooKeeper/etcd adds an operational dependency; Sentinel already covers non-cluster deployments."
    }
}
