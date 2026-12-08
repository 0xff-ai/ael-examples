import ael
import ael.impl
import ael.ref
import ext

ael.Component("pubsub") {
    title = "Pub/Sub & client tracking"
    runtime = "main_loop"
    statement = "Server-push messaging: Pub/Sub and sharded Pub/Sub, keyspace notifications, and client-side caching invalidation."
    uses = [
        ael.Use(ref.component("networking")) { purpose = "Pushes messages into subscriber reply buffers." }
        ael.Use(ref.component("cluster")) { purpose = "Forwards PUBLISH across the bus; SPUBLISH stays within the slot's shard." }
        ael.Use(ref.component("module_api")) { purpose = "Delivers keyspace events to module subscribers." }
        ael.Use(ref.component("libs")) { purpose = "dict channel registries and rax tracking table." }
    ]
}

impl.Bind(ref.component("pubsub")) {
    owns = [
        impl.glob("src/pubsub.c", purpose = "Channel, pattern, and sharded Pub/Sub subscriptions and message delivery.")
        impl.glob("src/tracking.c", purpose = "Client-side caching rax table and RESP3 push or __redis__:invalidate redirect invalidations.")
        impl.glob("src/notify.c", purpose = "Keyspace and keyevent notification publisher gated by notify-keyspace-events.")
    ]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("pubsub"), "tracking_table") {
    title = "Client-side caching tracking table"
    form = "cache"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    derived_from = ref.component("keyspace").state("keyspace")
    invalidation = "Every signalModifiedKey/flush invokes trackingInvalidateKey; exceeding tracking-table-max-keys evicts and invalidates random keys early."
    consistency = "at-least-once invalidation: tracked clients are notified on any key mutation or table cap eviction"
    statement = "Rax mapping key -> set of client IDs that may hold cached copies, driving client-side caching invalidation."
}

# --- Operations ------------------------------------------------------------

ext.RedisCommand(ref.component("pubsub"), "publish") {
    title = "PUBLISH and SPUBLISH"
    interface = ref.interface("resp_protocol")
    arity = 3
    flags = ["pubsub", "loading", "stale", "fast", "no_prop_ok"]
    acl = ["@pubsub", "@fast"]
    statement = "Delivers a fire-and-forget message to matching channel and pattern subscribers, broadcasting PUBLISH across the cluster bus."
    pre = ["Caller authorized for target pubsub channel."]
    post = ["Returns count of local receivers; no persistence or delivery acknowledgment is performed."]
    effects = { has = ["allocates"] }
}

impl.Bind(ref.component("pubsub").operation("publish")) {
    code = [impl.symbol("pubsubPublishMessage", file = "src/pubsub.c"), impl.symbol("pubsubPublishMessageShard", file = "src/pubsub.c")]
    verified_by = [impl.file("tests/unit/pubsub.tcl"), impl.file("tests/unit/pubsubshard.tcl")]
}

ext.RedisOp(ref.component("pubsub"), "invalidate_tracking") {
    title = "Client cache invalidation"
    executor = "main_loop"
    statement = "Emits invalidation notifications for a modified key to every client that may cache it, then removes the tracking entry."
    reads = [ref.component("pubsub").state("tracking_table")]
    writes = [ref.component("pubsub").state("tracking_table")]
    pre = ["Triggered by signalModifiedKey() or trackingTableMaxKeys enforcement."]
    post = ["Subscribed tracking clients receive invalidation push/redirect and the key entry is cleared from TrackingTable."]
}

impl.Bind(ref.component("pubsub").operation("invalidate_tracking")) {
    code = [
        impl.symbol("trackingInvalidateKey", file = "src/tracking.c", purpose = "Queues key invalidations for affected tracking clients and removes the key from TrackingTable.")
        impl.symbol("trackingBroadcastInvalidationMessages", file = "src/tracking.c", purpose = "Flushes buffered BCAST prefix invalidations in beforeSleep so clients never see invalidation before their own reply.")
        impl.symbol("trackingRememberKeys", file = "src/tracking.c", purpose = "Records keys read by a tracking client into the TrackingTable rax.")
        impl.symbol("trackingLimitUsedSlots", file = "src/tracking.c", purpose = "Evicts and invalidates random keys when TrackingTable exceeds tracking-table-max-keys.")
    ]
    verified_by = [impl.file("tests/unit/tracking.tcl")]
}

ext.RedisOp(ref.component("pubsub"), "notify_keyspace_event") {
    title = "Keyspace event notification"
    executor = "main_loop"
    statement = "Publishes __keyspace@db__ and __keyevent@db__ messages when notify-keyspace-events matches, and dispatches module keyspace subscribers."
    calls = [ref.component("pubsub").operation("publish")]
    pre = ["Key mutation occurred with event type bitmask."]
    post = ["Matching pubsub channels and module event hooks are notified synchronously on main_loop."]
}

impl.Bind(ref.component("pubsub").operation("notify_keyspace_event")) {
    code = [impl.symbol("notifyKeyspaceEvent", file = "src/notify.c")]
    verified_by = [impl.file("tests/unit/pubsub.tcl"), impl.file("tests/unit/moduleapi/keyspace_events.tcl")]
}
