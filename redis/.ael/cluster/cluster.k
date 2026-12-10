import ael
import ael.impl
import ael.ref
import ext

ael.Component("cluster") {
    runtime = "in_process_c_module"
    title = "Redis Cluster hash-slot sharding, gossip, and failover (cluster)"
    statement = "Implements Redis Cluster's 16,384 CRC16 hash slots, binary node-to-node gossip bus, MOVED/ASK/TRYAGAIN/CROSSSLOT redirection, live MIGRATE/RESTORE slot migration, monotonic epoch consensus, fsynced failover voting, and replica migration."
    implements = [ref.interface("cluster_gossip_bus"), ref.interface("cluster_nodes_conf_format")]
    consumes = [ref.interface("ae_event_loop_api"), ref.interface("rdb_binary_format")]
    satisfies = [ref.requirement("shared_nothing_cluster_sharding_and_failover")]
    preserves = [
        ref.invariant("cluster_slot_routing_enforced_before_exec")
        ref.invariant("cluster_vote_fsynced_before_ack_sent")
        ref.invariant("cluster_single_vote_per_epoch")
        ref.invariant("cluster_config_epoch_monotonic")
        ref.invariant("cluster_migration_preserves_slot_consistency")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Integrates cluster node state, command routing, slot key tracking, and clusterCron via server.h."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Converts multi-byte gossip packet fields to portable wire endianness via endianconv.h."
        }
        ael.Use(ref.component("ae")) {
            via = [ref.interface("ae_event_loop_api")]
            purpose = "Enforces AE_BARRIER write-after-beforeSleep ordering on cluster bus links so failover votes fsync before ACK transmission."
        }
        ael.Use(ref.component("rdb")) {
            via = [ref.interface("rdb_binary_format")]
            purpose = "Serializes and decodes DUMP/MIGRATE/RESTORE object payloads using versioned RDB codecs and CRC64 checks."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Cluster server engine never depends on standalone redis-cli."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Cluster server engine never depends on offline utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Cluster server engine never depends on external sample modules."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Redis Cluster handles failover natively via gossip quorum without Sentinel."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Cluster engine never invokes offline RDB verification."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Cluster engine never invokes offline AOF repair."
        }
    ]
}

ext.WireFormat("cluster_gossip_bus") {
    protocol_version = "CLUSTER_PROTO_VER 1 (RCmb binary header on TCP port + 10000)"
    framing = "binary_fixed"
    auth_boundary = "Carries unauthenticated authoritative slot bitmaps, epochs, Pub/Sub broadcasts, and failover votes; relies on cluster_bus_trusted_network isolation or cluster TLS."
    compatibility = "Fixed binary header (clusterMsg) with network-endian multi-byte fields and optional 8-byte-aligned PING/PONG extensions (CLUSTERMSG_FLAG0_EXT_DATA)."
    title = "Redis Cluster binary node-to-node gossip bus"
    statement = "Peer-to-peer binary protocol carrying MEET, PING/PONG gossip, PFAIL/FAIL reports, slot UPDATEs, FAILOVER_AUTH_REQUEST/ACK votes, and Pub/Sub/module frames."
    preserves = [ref.invariant("cluster_config_epoch_monotonic"), ref.invariant("cluster_vote_fsynced_before_ack_sent")]
}

ext.DiskFormat("cluster_nodes_conf_format") {
    format_version = "nodes.conf line records + vars currentEpoch/lastVoteEpoch"
    checksum = "none"
    compatibility = "Line-oriented node table with flags, master ID, ping/pong timestamps, configEpoch, and slot ranges followed by trailing 'vars currentEpoch <n> lastVoteEpoch <n>'."
    forward_compat_rule = "Parsers tolerate blank padding lines left by in-place updates; nodes.conf is exclusively locked via flock(2) so concurrent processes cannot corrupt or share one node identity."
    title = "Persistent cluster topology and epoch config (nodes.conf)"
    statement = "Durable per-node cluster configuration recording node IDs, slot ownership, currentEpoch, and lastVoteEpoch on disk."
    preserves = [ref.invariant("cluster_vote_fsynced_before_ack_sent"), ref.invariant("cluster_config_epoch_monotonic")]
}

ext.RedisConfig(ref.component("cluster"), "cluster_enabled") {
    config_name = "cluster-enabled"
    mutable_flags = "immutable"
    set_at = "boot"
    values = ["yes", "no"]
    default = "no"
    title = "Enable Redis Cluster mode (cluster-enabled)"
    statement = "Starts the instance in Redis Cluster mode with 16,384 CRC16 hash slots, cluster bus listener, and nodes.conf persistence."
}

ext.RedisConfig(ref.component("cluster"), "cluster_config_file") {
    config_name = "cluster-config-file"
    mutable_flags = "immutable"
    set_at = "boot"
    default = "nodes.conf"
    title = "Cluster topology file path (cluster-config-file)"
    statement = "Path to the flock-locked file where clusterSaveConfig persists topology, currentEpoch, and lastVoteEpoch."
}

ext.RedisConfig(ref.component("cluster"), "cluster_node_timeout") {
    config_name = "cluster-node-timeout"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "15000"
    title = "Cluster failure-detection timeout (cluster-node-timeout)"
    statement = "Millisecond threshold governing PFAIL marking, FAIL report expiry (2x timeout), failover vote cooldown (2x timeout), and replica validity."
}

ext.RedisConfig(ref.component("cluster"), "cluster_require_full_coverage") {
    config_name = "cluster-require-full-coverage"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "Require all 16,384 slots covered (cluster-require-full-coverage)"
    statement = "When yes, marks cluster state CLUSTER_FAIL (rejecting queries with CLUSTERDOWN) if any hash slot is unassigned or owned by a failing primary."
}

ext.RedisConfig(ref.component("cluster"), "cluster_allow_reads_when_down") {
    config_name = "cluster-allow-reads-when-down"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
    title = "Serve local reads when cluster is down (cluster-allow-reads-when-down)"
    statement = "When yes, permits read-only commands on locally owned slots even while cluster state is CLUSTER_FAIL."
}

ael.Invariant("cluster_vote_fsynced_before_ack_sent") {
    category = "safety"
    title = "Failover votes fsync nodes.conf before FAILOVER_AUTH_ACK leaves the socket"
    statement = "clusterSendFailoverAuthIfNeeded sets lastVoteEpoch = currentEpoch, schedules CLUSTER_TODO_SAVE_CONFIG | CLUSTER_TODO_FSYNC_CONFIG, and queues FAILOVER_AUTH_ACK via connSetWriteHandlerWithBarrier (AE_BARRIER), ensuring clusterBeforeSleep calls clusterSaveConfigOrDie(1) (fsync or exit(1)) before the ACK packet is written."
    scope = [ref.component("cluster"), ref.component("ae")]
    assumes = [ref.assumption("fsync_persists_to_media")]
}

ael.Invariant("cluster_single_vote_per_epoch") {
    category = "safety"
    title = "Each slot-serving primary casts at most one failover vote per epoch"
    statement = "clusterSendFailoverAuthIfNeeded votes only if myself is a master with numslots > 0, lastVoteEpoch < currentEpoch, the candidate's primary is FAIL (or FORCEACK is set), and every claimed slot has local configEpoch <= requestConfigEpoch."
    scope = [ref.component("cluster")]
}

ael.Invariant("cluster_config_epoch_monotonic") {
    category = "consistency"
    title = "Cluster currentEpoch and slot configEpoch advance monotonically"
    statement = "Gossip updates adopt higher observed currentEpoch values, apply slot reassignments strictly from higher configEpoch owners, and resolve equal-epoch collisions deterministically via clusterHandleConfigEpochCollision."
    scope = [ref.component("cluster")]
}

ael.Invariant("cluster_migration_preserves_slot_consistency") {
    category = "safety"
    title = "Live slot migration preserves routing and verified RDB payload integrity"
    statement = "While a slot is MIGRATING or IMPORTING, getNodeByQuery redirects missing keys with ASK (or TRYAGAIN for split multi-key commands) and requires ASKING on the importer; MIGRATE transfers DUMP payloads verified by verifyDumpPayload CRC64 before deleting source keys."
    scope = [ref.component("cluster")]
}

ext.RedisState(ref.component("cluster"), "cluster_topology_state") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    phases = ["uninitialized", "fail", "ok"]
    transitions = [
        ael.Transition {
            from = "uninitialized"
            to = "fail"
            via = [ref.component("cluster").operation("save_cluster_config")]
            condition = "clusterInit loaded or created flock-locked nodes.conf before full slot coverage"
        }
        ael.Transition {
            from = "fail"
            to = "ok"
            via = [ref.component("cluster").operation("process_gossip_packet"), ref.component("cluster").operation("save_cluster_config")]
            condition = "clusterUpdateState confirmed reachable master quorum and full slot coverage (or cluster-require-full-coverage=no)"
        }
        ael.Transition {
            from = "ok"
            to = "fail"
            via = [ref.component("cluster").operation("process_gossip_packet")]
            condition = "master quorum lost or covered slot became unavailable under cluster-require-full-coverage=yes"
        }
    ]
    title = "Cluster topology, epochs, and nodes.conf state (server.cluster)"
    statement = "Authoritative map of cluster nodes, 16,384 slot owners, currentEpoch, lastVoteEpoch, and CLUSTER_OK/CLUSTER_FAIL availability state backed by flock-locked nodes.conf."
    preserves = [ref.invariant("cluster_vote_fsynced_before_ack_sent"), ref.invariant("cluster_config_epoch_monotonic")]
}

ext.RedisState(ref.component("cluster"), "slot_migration_state") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    phases = ["stable", "migrating", "importing"]
    transitions = [
        ael.Transition {
            from = "stable"
            to = "migrating"
            via = [ref.component("cluster").operation("migrate_slot_keys")]
            condition = "CLUSTER SETSLOT <slot> MIGRATING <target> opened outbound migration"
        }
        ael.Transition {
            from = "stable"
            to = "importing"
            via = [ref.component("cluster").operation("restore_dump_payload")]
            condition = "CLUSTER SETSLOT <slot> IMPORTING <source> opened inbound migration requiring ASKING"
        }
        ael.Transition {
            from = "migrating"
            to = "stable"
            via = [ref.component("cluster").operation("process_gossip_packet"), ref.component("cluster").operation("migrate_slot_keys")]
            condition = "CLUSTER SETSLOT STABLE/NODE finalized slot ownership transfer"
        }
        ael.Transition {
            from = "importing"
            to = "stable"
            via = [ref.component("cluster").operation("process_gossip_packet"), ref.component("cluster").operation("restore_dump_payload")]
            condition = "CLUSTER SETSLOT STABLE/NODE promoted importer or aborted migration"
        }
    ]
    title = "Per-slot migration state (migrating_slots_to / importing_slots_from)"
    statement = "Tracks live resharding transitions between STABLE, MIGRATING, and IMPORTING states for each of the 16,384 hash slots."
    preserves = [ref.invariant("cluster_migration_preserves_slot_consistency")]
}

ext.RedisOp(ref.component("cluster"), "route_cluster_query") {
    exec_context = "main_thread"
    title = "Validate CRC16 single-slot ownership and emit MOVED/ASK/TRYAGAIN/CROSSSLOT/CLUSTERDOWN"
    statement = "Hashes every command (or MULTI/EXEC batch) key via keyHashSlot (CRC16 & 0x3FFF with {hash_tag} support) and returns myself when locally serviceable, or sets CLUSTER_REDIR_MOVED, ASK, UNSTABLE (TRYAGAIN), CROSS_SLOT, or DOWN_* before command execution."
    reads = [ref.component("cluster").state("cluster_topology_state"), ref.component("cluster").state("slot_migration_state")]
    effects = { forbids = ["io", "blocking"] }
    errors = {
        CrossSlot = "Rejected with CROSSSLOT when keys in one command or MULTI/EXEC hash to distinct slots."
        MovedOrAsk = "Returns MOVED <slot> <host:port> for non-local slots or ASK when a key is absent from a MIGRATING slot."
        TryAgainOrDown = "Returns TRYAGAIN on split keys during migration or CLUSTERDOWN when state is CLUSTER_FAIL."
    }
    preserves = [ref.invariant("cluster_slot_routing_enforced_before_exec"), ref.invariant("cluster_migration_preserves_slot_consistency")]
}

ext.RedisOp(ref.component("cluster"), "process_gossip_packet") {
    interface = ref.interface("cluster_gossip_bus")
    exec_context = "main_thread"
    title = "Validate and dispatch binary cluster bus gossip, failover, and Pub/Sub frames"
    statement = "Validates RCmb signature, totlen, and CLUSTER_PROTO_VER, updates monotonic currentEpoch and slot bitmaps from higher-epoch senders, processes PFAIL/FAIL reports, dispatches FAILOVER_AUTH_REQUEST/ACK, and relays cluster Pub/Sub/module frames."
    calls = [ref.component("cluster").operation("grant_failover_vote")]
    reads = [ref.component("cluster").state("cluster_topology_state")]
    writes = [ref.component("cluster").state("cluster_topology_state"), ref.component("cluster").state("slot_migration_state")]
    effects = ["io", "allocates"]
    preserves = [ref.invariant("cluster_config_epoch_monotonic")]
}

ext.RedisOp(ref.component("cluster"), "grant_failover_vote") {
    interface = ref.interface("cluster_gossip_bus")
    exec_context = "main_thread"
    title = "Validate failover candidate and queue fsync-barriered FAILOVER_AUTH_ACK"
    statement = "Verifies voter is a slot-serving master, currentEpoch > lastVoteEpoch, candidate's master is FAIL (or FORCEACK), cooldown elapsed, and claimed slot configEpochs are not stale; records lastVoteEpoch, schedules CLUSTER_TODO_SAVE_CONFIG|CLUSTER_TODO_FSYNC_CONFIG, and queues ACK behind AE_BARRIER."
    calls = [
        ref.component("ae").operation("manage_file_events")
        ref.component("cluster").operation("save_cluster_config")
    ]
    reads = [ref.component("cluster").state("cluster_topology_state")]
    writes = [ref.component("cluster").state("cluster_topology_state")]
    effects = ["io"]
    preserves = [ref.invariant("cluster_vote_fsynced_before_ack_sent"), ref.invariant("cluster_single_vote_per_epoch")]
}

ext.RedisOp(ref.component("cluster"), "save_cluster_config") {
    interface = ref.interface("cluster_nodes_conf_format")
    exec_context = "main_thread"
    durability_stage = "fsynced"
    commits = "Serializes topology plus vars currentEpoch and lastVoteEpoch, pads with newlines when shrinking so in-place overwrite covers prior bytes, writes to flock-locked nodes.conf, calls fsync(fd) when do_fsync=1, and ftruncates trailing padding."
    rollback_on_error = "Closes fd and returns -1 on open/fstat/write/fsync error; clusterSaveConfigOrDie exits(1) immediately so an unpersisted failover vote ACK never leaves the socket past AE_BARRIER."
    title = "Persist and fsync cluster nodes.conf in place"
    statement = "Flushes cluster node topology, slot assignments, currentEpoch, and lastVoteEpoch to the flock-locked nodes.conf file, invoked synchronously with fsync from clusterBeforeSleep before AE_BARRIER-gated bus replies flush."
    reads = [ref.component("cluster").state("cluster_topology_state")]
    writes = [ref.component("cluster").state("cluster_topology_state")]
    effects = ["io", "blocking"]
    preserves = [ref.invariant("cluster_vote_fsynced_before_ack_sent"), ref.invariant("cluster_config_epoch_monotonic")]
}

ext.RedisOp(ref.component("cluster"), "migrate_slot_keys") {
    exec_context = "main_thread"
    title = "Atomically transfer serialized keys to target node during slot migration (MIGRATE)"
    statement = "Serializes one or more keys via createDumpPayload, pipelines AUTH/SELECT/RESTORE-ASKING over a cached TCP/TLS socket to the target node within timeout, and deletes local keys (rewriting command as DEL for replication/AOF) only for keys acknowledged with +OK (unless COPY)."
    reads = [ref.component("cluster").state("slot_migration_state")]
    writes = [ref.component("cluster").state("slot_migration_state")]
    effects = ["io", "blocking", "allocates"]
    errors = {
        IOERR = "Socket write or read timeout aborts migration; keys without confirmed target +OK are not deleted locally to prevent silent data loss."
    }
    preserves = [ref.invariant("cluster_migration_preserves_slot_consistency")]
}

ext.RedisOp(ref.component("cluster"), "restore_dump_payload") {
    exec_context = "main_thread"
    title = "Verify and load serialized DUMP payload into keyspace (RESTORE / RESTORE-ASKING)"
    statement = "Validates trailing RDB version and CRC64 checksum via verifyDumpPayload, decodes the object via rdbLoadObject (honoring sanitize-dump-payload), enforces BUSYKEY unless REPLACE is set, and applies TTL/LRU/LFU metadata."
    calls = [ref.component("rdb").operation("load_rio")]
    reads = [ref.component("cluster").state("slot_migration_state")]
    writes = [ref.component("cluster").state("slot_migration_state")]
    effects = ["allocates"]
    errors = {
        CorruptPayload = "Rejects invalid RDB version, CRC64 mismatch, or malformed encodings without mutating existing keys."
        BusyKey = "Returns BUSYKEY when target key exists and REPLACE is not specified."
    }
    preserves = [ref.invariant("cluster_migration_preserves_slot_consistency")]
}

ael.Flow("cluster_failover_election_flow") {
    mode = "pipeline"
    trigger = ref.component("cluster").operation("process_gossip_packet")
    title = "Cluster gossip failure detection and fsynced failover vote pipeline"
    statement = "Propagates PFAIL/FAIL quorum over the binary gossip bus, validates candidate replicas in grant_failover_vote, fsyncs lastVoteEpoch to nodes.conf in clusterBeforeSleep before AE_BARRIER flushes FAILOVER_AUTH_ACK, and converges slot ownership via higher-epoch UPDATE frames."
    steps = [
        ael.Step(ref.component("cluster").operation("process_gossip_packet")) {
            action = "Receive FAILOVER_AUTH_REQUEST over the binary gossip bus after master reaches FAIL quorum."
        }
        ael.Step(ref.component("cluster").operation("grant_failover_vote")) {
            action = "Verify single-vote-per-epoch and slot configEpoch rules, schedule fsync, and queue ACK with AE_BARRIER."
        }
        ael.Step(ref.component("cluster").operation("save_cluster_config")) {
            action = "Write and fsync updated lastVoteEpoch to nodes.conf in clusterBeforeSleep (or exit(1) on failure) before ACK transmits."
        }
    ]
    preserves = [
        ref.invariant("cluster_vote_fsynced_before_ack_sent")
        ref.invariant("cluster_single_vote_per_epoch")
        ref.invariant("cluster_config_epoch_monotonic")
    ]
}

ael.Flow("cluster_slot_migration_flow") {
    mode = "pipeline"
    trigger = ref.component("cluster").operation("route_cluster_query")
    title = "Online hash-slot resharding and key migration flow"
    statement = "Routes live traffic with ASK/TRYAGAIN while MIGRATE pipelines CRC64-verified RDB payloads to RESTORE-ASKING on the importing node prior to finalizing slot ownership."
    steps = [
        ael.Step(ref.component("cluster").operation("route_cluster_query")) {
            action = "Serve present keys locally on migrating node and return ASK/TRYAGAIN for moved or split keys."
        }
        ael.Step(ref.component("cluster").operation("migrate_slot_keys")) {
            action = "Dump key payloads, pipeline RESTORE-ASKING to target node, and delete source keys only on +OK."
        }
        ael.Step(ref.component("cluster").operation("restore_dump_payload")) {
            action = "Verify payload version and CRC64 on importing node and install object with TTL."
        }
    ]
    preserves = [ref.invariant("cluster_slot_routing_enforced_before_exec"), ref.invariant("cluster_migration_preserves_slot_consistency")]
}

ael.Decision("cluster_inplace_flock_nodes_conf") {
    title = "Overwrite flock-locked nodes.conf in place with newline padding and ftruncate"
    statement = "clusterLockConfig holds a persistent flock(2) descriptor on nodes.conf, and clusterSaveConfig overwrites the same inode in place (padding with newlines before fsync and truncating trailing padding afterward) instead of replacing it via temp-file rename(2)."
    rationale = "POSIX flock(2) locks bind to the open file description/inode; renaming a replacement file would detach the lock and allow a second redis-server instance to boot on the same nodes.conf concurrently."
    motivated_by = [ref.requirement("shared_nothing_cluster_sharding_and_failover")]
    governs = [ref.interface("cluster_nodes_conf_format"), ref.component("cluster").operation("save_cluster_config")]
    assumes = [ref.assumption("fsync_persists_to_media")]
    rejected_alternatives = {
        temp_file_rename_nodes_conf = "Atomic rename replaces the locked inode, breaking exclusive flock protection against duplicate node startups."
    }
}

ael.Decision("cluster_ae_barrier_vote_durability") {
    title = "Gate FAILOVER_AUTH_ACK socket writes behind beforeSleep fsync via AE_BARRIER"
    statement = "clusterSendMessage registers clusterWriteHandler with connSetWriteHandlerWithBarrier(..., 1) while clusterSendFailoverAuthIfNeeded sets CLUSTER_TODO_SAVE_CONFIG | CLUSTER_TODO_FSYNC_CONFIG."
    rationale = "Guarantees lastVoteEpoch is durably fsynced on disk before the vote ACK packet leaves the socket without calling blocking fsync directly inside every packet handler."
    motivated_by = [ref.invariant("cluster_vote_fsynced_before_ack_sent"), ref.invariant("ae_barrier_write_before_reply")]
    governs = [ref.component("cluster").operation("grant_failover_vote"), ref.component("cluster").operation("save_cluster_config")]
    assumes = [ref.assumption("fsync_persists_to_media"), ref.assumption("cluster_bus_trusted_network")]
    rejected_alternatives = {
        send_ack_before_fsync = "Flushing FAILOVER_AUTH_ACK before fsyncing lastVoteEpoch lets a crashed and restarted master vote twice in the same epoch, enabling split-brain promotion."
    }
}

impl.Bind(ref.component("cluster")) {
    owns = [
        impl.glob("src/cluster.*")
        impl.glob("src/crc16.c")
    ]
}

impl.Bind(ref.interface("cluster_gossip_bus")) {
    code = [impl.symbol("clusterMsg", file = "src/cluster.h")]
}

impl.Bind(ref.interface("cluster_nodes_conf_format")) {
    code = [impl.symbol("clusterLoadConfig", file = "src/cluster.c")]
}

impl.Bind(ref.component("cluster").state("cluster_topology_state")) {
    code = [impl.symbol("clusterState", file = "src/cluster.h")]
}

impl.Bind(ref.component("cluster").operation("route_cluster_query")) {
    code = [
        impl.symbol("getNodeByQuery", file = "src/cluster.c")
        impl.symbol("keyHashSlot", file = "src/cluster.c")
        impl.symbol("crc16", file = "src/crc16.c")
    ]
    verified_by = [
        impl.file("tests/unit/cluster.tcl", purpose = "Tests hash tags, MOVED/ASK/CROSSSLOT redirections, and cluster command routing.")
        impl.file("tests/cluster/tests/15-cluster-slots.tcl", purpose = "Verifies slot mapping and routing behavior across cluster nodes.")
    ]
}

impl.Bind(ref.component("cluster").operation("process_gossip_packet")) {
    code = [impl.symbol("clusterProcessPacket", file = "src/cluster.c")]
    verified_by = [
        impl.file("tests/cluster/tests/01-faildet.tcl", purpose = "Tests PFAIL/FAIL failure detection over the binary gossip bus.")
        impl.file("tests/cluster/tests/08-update-msg.tcl", purpose = "Tests epoch-ordered UPDATE message slot convergence.")
    ]
}

impl.Bind(ref.component("cluster").operation("grant_failover_vote")) {
    code = [impl.symbol("clusterSendFailoverAuthIfNeeded", file = "src/cluster.c")]
    verified_by = [
        impl.file("tests/cluster/tests/02-failover.tcl", purpose = "Tests automatic replica failover election and quorum voting.")
        impl.file("tests/cluster/tests/05-slave-selection.tcl", purpose = "Tests replica ranking and failover vote selection.")
    ]
}

impl.Bind(ref.component("cluster").operation("save_cluster_config")) {
    code = [
        impl.symbol("clusterSaveConfig", file = "src/cluster.c")
        impl.symbol("clusterBeforeSleep", file = "src/cluster.c")
    ]
    verified_by = [impl.file("tests/cluster/tests/03-failover-loop.tcl", purpose = "Exercises repeated failovers, epoch persistence, and nodes.conf durability.")]
}

impl.Bind(ref.component("cluster").operation("migrate_slot_keys")) {
    code = [impl.symbol("migrateCommand", file = "src/cluster.c")]
    verified_by = [
        impl.file("tests/cluster/tests/04-resharding.tcl", purpose = "Tests live slot resharding and MIGRATE key transfers under traffic.")
        impl.file("tests/cluster/tests/20-half-migrated-slot.tcl", purpose = "Tests ASK/TRYAGAIN and partial migration recovery.")
    ]
}

impl.Bind(ref.component("cluster").operation("restore_dump_payload")) {
    code = [impl.symbol("restoreCommand", file = "src/cluster.c")]
    verified_by = [impl.file("tests/unit/dump.tcl", purpose = "Tests DUMP/RESTORE CRC64 validation, REPLACE/BUSYKEY, and TTL restoration.")]
}

impl.Bind(ref.invariant("cluster_slot_routing_enforced_before_exec")) {
    verified_by = [
        impl.file("tests/unit/cluster.tcl", purpose = "Verifies CROSSSLOT, MOVED, ASK, and MULTI/EXEC slot validation before command execution.")
        impl.file("tests/cluster/tests/15-cluster-slots.tcl", purpose = "Exercises cluster slot ownership routing across shards.")
    ]
}

impl.Bind(ref.invariant("cluster_vote_fsynced_before_ack_sent")) {
    verified_by = [
        impl.file("tests/cluster/tests/02-failover.tcl", purpose = "Verifies failover vote quorum and durable epoch progression.")
        impl.file("tests/cluster/tests/03-failover-loop.tcl", purpose = "Stress-tests repeated failover elections and nodes.conf persistence.")
    ]
}

impl.Bind(ref.invariant("cluster_single_vote_per_epoch")) {
    verified_by = [
        impl.file("tests/cluster/tests/02-failover.tcl", purpose = "Verifies single winning replica per failover epoch.")
        impl.file("tests/cluster/tests/05-slave-selection.tcl", purpose = "Verifies master voting eligibility and epoch checks.")
    ]
}

impl.Bind(ref.invariant("cluster_config_epoch_monotonic")) {
    verified_by = [
        impl.file("tests/cluster/tests/08-update-msg.tcl", purpose = "Verifies higher-epoch UPDATE messages supersede stale slot assignments.")
        impl.file("tests/cluster/tests/14-consistency-check.tcl", purpose = "Verifies cluster-wide epoch and slot convergence across partitions.")
    ]
}

impl.Bind(ref.invariant("cluster_migration_preserves_slot_consistency")) {
    verified_by = [
        impl.file("tests/cluster/tests/04-resharding.tcl", purpose = "Tests online slot resharding with zero lost keys.")
        impl.file("tests/cluster/tests/20-half-migrated-slot.tcl", purpose = "Tests ASK/TRYAGAIN routing consistency during half-migrated slots.")
    ]
}
