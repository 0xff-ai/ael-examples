import ael
import ael.impl
import ael.ref
import ext

ael.Component("pubsub") {
    runtime = "in_process_c_module"
    title = "Channel, pattern, and sharded Pub/Sub messaging (pubsub)"
    statement = "Manages client channel subscriptions, glob-pattern subscriptions, cluster hash-slot sharded Pub/Sub channels, synchronous fire-and-forget fan-out with zero AOF persistence, and output-buffer backpressure."
    implements = [ref.interface("pubsub_resp_messaging")]
    consumes = [ref.interface("cluster_gossip_bus")]
    satisfies = [ref.requirement("low_latency_pubsub_messaging")]
    preserves = [
        ref.invariant("pubsub_zero_aof_persistence")
        ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots")
        ref.invariant("pubsub_backpressure_disconnects_slow_subscribers")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Stores subscription dictionaries in global server state and delivers RESP push/array replies via server.h."
        }
        ael.Use(ref.component("cluster")) {
            via = [ref.interface("cluster_gossip_bus")]
            purpose = "Propagates classic and sharded Pub/Sub messages across cluster nodes and cleans up migrated slot channels via cluster.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("bio")) {
            reason = "Pub/Sub message delivery runs synchronously in memory without background I/O threads."
        }
        ael.Forbid(ref.component("aof")) {
            reason = "Pub/Sub messages are ephemeral fire-and-forget broadcasts not persisted to AOF."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Server Pub/Sub engine stays decoupled from Sentinel monitoring policy."
        }
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Pub/Sub engine never depends on standalone CLI binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Pub/Sub engine never depends on offline utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Pub/Sub engine never depends on external sample modules."
        }
    ]
}

ext.WireFormat("pubsub_resp_messaging") {
    protocol_version = "RESP2 arrays / RESP3 push frames (message, pmessage, smessage)"
    framing = "resp"
    auth_boundary = "ACL channel rules (&pattern / resetchannels) authorize SUBSCRIBE, PSUBSCRIBE, SSUBSCRIBE, PUBLISH, and SPUBLISH before execution; cluster sharded commands enforce single-slot routing via getNodeByQuery."
    compatibility = "Delivers 3-element arrays (message/smessage) or 4-element arrays (pmessage) as RESP2 arrays or RESP3 out-of-band push frames."
    title = "Classic, pattern, and sharded Pub/Sub RESP messaging protocol"
    statement = "Fire-and-forget fan-out messaging interface over RESP2/RESP3 client connections supporting exact channels, glob patterns, and cluster-sharded channels."
    preserves = [ref.invariant("pubsub_zero_aof_persistence"), ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots")]
}

ext.RedisConfig(ref.component("pubsub"), "pubsub_client_obuf_limit") {
    config_name = "client-output-buffer-limit pubsub"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "32mb 8mb 60"
    title = "Pub/Sub subscriber output buffer cap (client-output-buffer-limit pubsub)"
    statement = "Enforces hard (32 MB) and sustained soft (8 MB for 60s) output-buffer caps on subscribed clients so slow consumers are disconnected rather than exhausting server memory."
}

ael.Invariant("pubsub_zero_aof_persistence") {
    category = "consistency"
    title = "Pub/Sub broadcasts are ephemeral fire-and-forget and never persist to AOF"
    statement = "publishCommand and spublishCommand propagate messages strictly to replicas (forceCommandPropagation PROPAGATE_REPL) or cluster peers (clusterPropagatePublish / clusterPropagatePublishShard) and never append to AOF or retain offline queues."
    scope = [ref.component("pubsub")]
}

ael.Invariant("pubsub_sharded_ignores_patterns_and_tracks_slots") {
    category = "consistency"
    title = "Sharded Pub/Sub skips glob patterns and unsubscribes subscribers on slot ownership loss"
    statement = "spublishCommand delivers exclusively to exact server.pubsubshard_channels subscribers without matching server.pubsub_patterns; ssubscribeCommand registers channels in slots_to_channels and pubsubShardUnsubscribeAllClients notifies and detaches all subscribers when a slot leaves the node."
    scope = [ref.component("pubsub"), ref.component("cluster")]
}

ael.Invariant("pubsub_backpressure_disconnects_slow_subscribers") {
    category = "safety"
    title = "Pub/Sub fan-out never blocks publishers; slow subscribers trip output-buffer limits"
    statement = "pubsubPublishMessageInternal enqueues replies directly into each subscriber's output buffer and updates client memory accounting without blocking; clients exceeding client-output-buffer-limit pubsub are disconnected asynchronously."
    scope = [ref.component("pubsub")]
}

ext.RedisState(ref.component("pubsub"), "pubsub_subscriptions") {
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    phases = ["empty", "subscribed", "draining_slot"]
    transitions = [
        ael.Transition {
            from = "empty"
            to = "subscribed"
            via = [ref.component("pubsub").operation("subscribe_channels")]
            condition = "client added to server.pubsub_channels, server.pubsub_patterns, or server.pubsubshard_channels"
        }
        ael.Transition {
            from = "subscribed"
            to = "draining_slot"
            via = [ref.component("pubsub").operation("unsubscribe_slot_shard_channels")]
            condition = "cluster slot migrated or reassigned away from local node"
        }
        ael.Transition {
            from = "draining_slot"
            to = "empty"
            via = [ref.component("pubsub").operation("unsubscribe_slot_shard_channels")]
            condition = "affected shard channels removed from slots_to_channels and last subscribers detached"
        }
        ael.Transition {
            from = "subscribed"
            to = "empty"
            via = [ref.component("pubsub").operation("subscribe_channels")]
            condition = "all clients unsubscribed or disconnected"
        }
    ]
    title = "In-memory Pub/Sub subscription tables (pubsub_channels / pubsub_patterns / pubsubshard_channels)"
    statement = "Dual-indexed channel/pattern-to-client lists and per-client subscription sets maintained in memory with zero persistence."
    preserves = [ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots"), ref.invariant("pubsub_zero_aof_persistence")]
}

ext.RedisOp(ref.component("pubsub"), "subscribe_channels") {
    interface = ref.interface("pubsub_resp_messaging")
    exec_context = "main_thread"
    title = "Register client on classic, pattern, or sharded Pub/Sub channels"
    statement = "Adds client to exact channel, glob pattern, or slot-tracked shard channel tables (rejecting CLIENT_DENY_BLOCKING clients on SSUBSCRIBE), sets CLIENT_PUBSUB, and sends subscription confirmation frames."
    reads = [ref.component("pubsub").state("pubsub_subscriptions")]
    writes = [ref.component("pubsub").state("pubsub_subscriptions")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    preserves = [ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots")]
}

ext.RedisOp(ref.component("pubsub"), "publish_classic_message") {
    interface = ref.interface("pubsub_resp_messaging")
    exec_context = "main_thread"
    durability_stage = "memory_buffer"
    title = "Fan out classic and pattern Pub/Sub message without persistence (PUBLISH)"
    statement = "Enqueues message replies into every matching exact-channel and glob-pattern subscriber's output buffer, updates client memory accounting, propagates via clusterPropagatePublish or PROPAGATE_REPL (never AOF), and replies with local receiver count."
    reads = [ref.component("pubsub").state("pubsub_subscriptions")]
    effects = { has = ["allocates"], forbids = ["blocking"] }
    preserves = [ref.invariant("pubsub_zero_aof_persistence"), ref.invariant("pubsub_backpressure_disconnects_slow_subscribers")]
}

ext.RedisOp(ref.component("pubsub"), "publish_sharded_message") {
    interface = ref.interface("pubsub_resp_messaging")
    exec_context = "main_thread"
    durability_stage = "memory_buffer"
    title = "Fan out slot-scoped sharded Pub/Sub message (SPUBLISH)"
    statement = "Enqueues smessage replies exclusively to exact server.pubsubshard_channels subscribers (skipping glob patterns) and broadcasts only to shard peers via clusterPropagatePublishShard (or PROPAGATE_REPL in standalone)."
    reads = [ref.component("pubsub").state("pubsub_subscriptions")]
    effects = { has = ["allocates"], forbids = ["blocking"] }
    preserves = [
        ref.invariant("pubsub_zero_aof_persistence")
        ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots")
        ref.invariant("pubsub_backpressure_disconnects_slow_subscribers")
    ]
}

ext.RedisOp(ref.component("pubsub"), "unsubscribe_slot_shard_channels") {
    interface = ref.interface("pubsub_resp_messaging")
    exec_context = "main_thread"
    title = "Detach all sharded subscribers when a cluster slot leaves the node"
    statement = "Removes every client subscribed to a migrated shard channel, sends sunsubscribe notifications, clears CLIENT_PUBSUB if no subscriptions remain, and deletes the channel from server.pubsubshard_channels and slots_to_channels."
    reads = [ref.component("pubsub").state("pubsub_subscriptions")]
    writes = [ref.component("pubsub").state("pubsub_subscriptions")]
    effects = { forbids = ["io", "blocking"] }
    preserves = [ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots")]
}

ael.Flow("pubsub_fanout_pipeline") {
    mode = "pipeline"
    trigger = ref.component("pubsub").operation("subscribe_channels")
    title = "Synchronous fire-and-forget Pub/Sub fan-out pipeline"
    statement = "Subscribes clients into memory-only channel/pattern/shard tables and fans out published messages directly into subscriber output buffers bounded by client-output-buffer-limit pubsub."
    steps = [
        ael.Step(ref.component("pubsub").operation("subscribe_channels")) {
            action = "Register client in channel, pattern, or slot-tracked shard subscription maps."
        }
        ael.Step(ref.component("pubsub").operation("publish_classic_message")) {
            action = "Fan out classic/pattern messages synchronously and propagate via cluster bus or PROPAGATE_REPL."
        }
        ael.Step(ref.component("pubsub").operation("publish_sharded_message")) {
            action = "Fan out sharded messages strictly within the owning hash-slot shard."
        }
    ]
    preserves = [
        ref.invariant("pubsub_zero_aof_persistence")
        ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots")
        ref.invariant("pubsub_backpressure_disconnects_slow_subscribers")
    ]
}

ael.Decision("sharded_pubsub_slot_scoped_routing") {
    title = "Scope sharded Pub/Sub to CRC16 hash slots without global pattern matching"
    statement = "SPUBLISH/SSUBSCRIBE route channels by CRC16 slot, skip server.pubsub_patterns, and replicate only within the owning shard instead of broadcasting every message to all cluster nodes."
    rationale = "Classic cluster PUBLISH broadcasts every message to every node in the cluster (O(N) bus traffic), capping horizontal Pub/Sub throughput; slot-scoped sharded channels scale linearly with shard count."
    motivated_by = [ref.requirement("low_latency_pubsub_messaging"), ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots")]
    governs = [ref.component("pubsub").operation("publish_sharded_message"), ref.component("pubsub").operation("unsubscribe_slot_shard_channels")]
    rejected_alternatives = {
        cluster_wide_broadcast_for_all_pubsub = "Broadcasting every channel message to every cluster node saturates the cluster gossip bus as node count grows."
    }
}

impl.Bind(ref.component("pubsub")) {
    owns = [impl.glob("src/pubsub.c")]
}

impl.Bind(ref.interface("pubsub_resp_messaging")) {
    code = [impl.symbol("addReplyPubsubMessage", file = "src/pubsub.c")]
}

impl.Bind(ref.component("pubsub").operation("subscribe_channels")) {
    code = [
        impl.symbol("pubsubSubscribeChannel", file = "src/pubsub.c")
        impl.symbol("pubsubSubscribePattern", file = "src/pubsub.c")
    ]
    verified_by = [
        impl.file("tests/unit/pubsub.tcl", purpose = "Tests SUBSCRIBE, PSUBSCRIBE, UNSUBSCRIBE, and PUNSUBSCRIBE lifecycles.")
        impl.file("tests/unit/pubsubshard.tcl", purpose = "Tests SSUBSCRIBE and SUNSUBSCRIBE sharded channel lifecycles.")
    ]
}

impl.Bind(ref.component("pubsub").operation("publish_classic_message")) {
    code = [impl.symbol("publishCommand", file = "src/pubsub.c")]
    verified_by = [
        impl.file("tests/unit/pubsub.tcl", purpose = "Tests classic and glob-pattern PUBLISH fan-out and receiver counts.")
        impl.file("tests/cluster/tests/09-pubsub.tcl", purpose = "Tests cluster-wide classic Pub/Sub propagation.")
    ]
}

impl.Bind(ref.component("pubsub").operation("publish_sharded_message")) {
    code = [impl.symbol("spublishCommand", file = "src/pubsub.c")]
    verified_by = [
        impl.file("tests/unit/pubsubshard.tcl", purpose = "Tests SPUBLISH exact-match delivery excluding patterns.")
        impl.file("tests/cluster/tests/26-pubsubshard.tcl", purpose = "Tests cluster shard-scoped Pub/Sub delivery and routing.")
    ]
}

impl.Bind(ref.component("pubsub").operation("unsubscribe_slot_shard_channels")) {
    code = [impl.symbol("pubsubShardUnsubscribeAllClients", file = "src/pubsub.c")]
    verified_by = [impl.file("tests/cluster/tests/25-pubsubshard-slot-migration.tcl", purpose = "Verifies sharded subscribers are cleanly unsubscribed when a slot migrates away.")]
}

impl.Bind(ref.invariant("pubsub_zero_aof_persistence")) {
    verified_by = [
        impl.file("tests/unit/pubsub.tcl", purpose = "Verifies ephemeral fire-and-forget Pub/Sub delivery semantics.")
        impl.file("tests/unit/pubsubshard.tcl", purpose = "Verifies sharded Pub/Sub fire-and-forget delivery.")
    ]
}

impl.Bind(ref.invariant("pubsub_sharded_ignores_patterns_and_tracks_slots")) {
    verified_by = [
        impl.file("tests/unit/pubsubshard.tcl", purpose = "Verifies sharded Pub/Sub ignores glob pattern subscriptions.")
        impl.file("tests/cluster/tests/25-pubsubshard-slot-migration.tcl", purpose = "Verifies slot-to-channel tracking and forced unsubscribe on slot migration.")
        impl.file("tests/cluster/tests/26-pubsubshard.tcl", purpose = "Verifies cluster sharded Pub/Sub routing.")
    ]
}

impl.Bind(ref.invariant("pubsub_backpressure_disconnects_slow_subscribers")) {
    verified_by = [
        impl.file("tests/unit/obuf-limits.tcl", purpose = "Verifies client-output-buffer-limit pubsub disconnects slow subscribers cleanly.")
        impl.file("tests/unit/pubsub.tcl", purpose = "Exercises Pub/Sub fan-out under subscriber load.")
    ]
}
