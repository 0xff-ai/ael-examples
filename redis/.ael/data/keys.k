import ael
import ael.impl
import ael.ref

_db = ref.component("keyspace")
_types = ref.component("types")
_keys = _db.state("keys")

ael.Requirement("typed_storage") {
    title = "Typed in-memory storage"
    statement = "Applications read and update typed values by key, condition replacements on existence and set expiration deadlines."
}

ael.State(_db, "keys") {
    title = "Live database records"
    statement = "Each database indexes key-value records by slot and maintains separate indexes for key and field expiration."
    description = "The key record holds its deadline. Changing expiration metadata can relocate the record. Refresh borrowed pointers after mutations or callbacks."
    form = "store"
    access = "shared_write"
    concurrency = "single_owner"
}

impl.Bind(_keys) {
    code = [impl.symbol("setExpireByLink"), impl.symbol("setKeyByLink")]
}

ael.Operation(_db, "modify") {
    title = "Signal a key change"
    statement = "A signaled key modification dirties matching watches and invalidates tracked reads for that key."
    writes = [_keys]
    calls = [ref.component("events").operation("invalidate")]
    description = "Use the database and key that actually changed. Internal callers suppressing signals assume responsibility for the final notification."
}

impl.Bind(_db.operation("modify")) {
    code = [impl.symbol("keyModified")]
    verified_by = [
        impl.file("tests/unit/multi.tcl", purpose="Checks WATCH distinguishes databases and detects modification.")
        impl.file("tests/unit/tracking.tcl", purpose="Checks invalidation of a tracked key after INCR in MULTI.")
    ]
    unverified = [impl.Gap {reason = "A new command bypassing modification signals on a different mutation path would escape these cases."}]
}

ael.Operation(_types, "set") {
    title = "Conditionally replace a string"
    statement = "SET validates the deadline and optional old-value read before replacing a key whose conditions match."
    reads = [_keys]
    writes = [_keys]
    calls = [_db.operation("modify")]
    description = "A failed NX or XX leaves a live record and its TTL unchanged. GET can still return the old string. Successful replacement clears an old TTL unless preserved or replaced. An elapsed absolute deadline can delete the old value without installing a new one."
    errors = {
        WRONGTYPE = "SET GET cannot return a non-string old value and leaves it intact."
        invalid_expiry = "Correct the invalid deadline before retrying. No replacement took place."
    }
    satisfies = [ref.requirement("typed_storage")]
}

impl.Bind(_types.operation("set")) {
    code = [impl.symbol("setGenericCommand", file="src/t_string.c")]
    verified_by = [impl.file("tests/unit/type/string.tcl", purpose="Checks GET NX returns and retains the old string and WRONGTYPE leaves a list intact.")]
    unverified = [impl.Gap {reason = "Comparing only the old value would miss a lost deadline on a failed condition."}]
}

ael.Invariant("expiry_visibility") {
    title = "Logical expiration"
    category = "consistency"
    statement = "Ordinary client lookups treat a key as absent once command time passes its deadline, even before physical deletion."
    description = "Loading, upstream replication and internal operations that explicitly allow access to expired records have different visibility rules."
    scope = [_db.operation("expire")]
}

ael.Operation(_db, "expire") {
    title = "Enforce key expiration"
    statement = "Primary lookups and periodic sampling reclaim expired keys and propagate deletions to downstream consumers."
    description = "An ordinary replica read hides an expired key while awaiting the primary's deletion. Writable replica writes can force deletion. Lazy expiry propagates the deletion independently of the triggering read."
    reads = [_keys]
    writes = [_keys]
    preserves = [ref.invariant("expiry_visibility")]
    satisfies = [ref.requirement("typed_storage")]
}

impl.Bind(_db.operation("expire")) {
    code = [impl.symbol("expireIfNeeded"), impl.symbol("activeExpireCycle"), impl.symbol("deleteExpiredKeyAndPropagate")]
    verified_by = [impl.file("tests/unit/expire.tcl", purpose="Disables active expiry, checks DBSIZE before and after MGET and inspects propagated DEL without GET.")]
}

impl.Bind(ref.invariant("expiry_visibility")) {
    verified_by = [
        impl.file("tests/integration/replication-3.tcl", purpose="Confirms PFCOUNT ignores an expired replica key while DBSIZE still includes it.")
        impl.file("tests/integration/replication-4.tcl", purpose="Delays a replicated INCR past expiry, then checks EXISTS reports absence while DEBUG OBJECT still finds the record.")
    ]
    unverified = [impl.Gap {reason = "Checking after expiration would miss treating a deadline exactly equal to command time as already elapsed."}]
}

ael.Decision("absolute_expiration") {
    title = "Propagate absolute deadlines"
    statement = "Redis converts relative SET lifetimes into absolute millisecond deadlines before replication and append logging."
    rationale = "Replica lag and time spent offline would extend a relative lifetime on replay. A shared deadline also agrees with snapshot expiry."
    governs = [_types.operation("set"), _db.operation("expire"), ref.component("server").operation("propagate")]
    rejected_alternatives = {relative_replay = "Replaying SET EX would restart the countdown on each consumer."}
}

ael.Operation(_db, "evict") {
    title = "Reclaim memory under pressure"
    statement = "Redis applies the configured eviction policy within a time budget and schedules continuation when reclamation needs more time."
    reads = [_keys]
    writes = [_keys]
    description = "Eviction can occur before a command runs. Each victim is a real deletion that may itself require propagation and cache invalidation."
    errors = {EVICT_FAIL = "If memory remains over the limit with no eligible victim, dispatch can reject commands flagged DENYOOM."}
}

impl.Bind(_db.operation("evict")) {
    code = [impl.symbol("performEvictions")]
    verified_by = [
        impl.file("tests/unit/maxmemory.tcl", purpose="Checks eventual empty database and three DELs in the replication stream under allkeys-lru.")
        impl.file("tests/unit/moduleapi/postnotifications.tcl", purpose="Checks SET returns OOM when eviction cannot meet the memory limit.")
    ]
    unverified = [impl.Gap {reason = "Eventual reclamation would pass even if the eviction loop monopolized the main thread."}]
}

ael.Requirement("stream_groups") {
    title = "Stream consumer groups"
    statement = "Consumers share stream deliveries, inspect pending work and acknowledge processed IDs independently in each group."
}

ael.State(_types, "pending") {
    title = "Pending stream deliveries"
    statement = "Each stream group indexes pending IDs and shares assigned delivery records with the corresponding consumer index."
    form = "model"
    description = "NOACK skips pending registration. XNACK can leave a pending entry without a consumer."
}

ael.Invariant("pending_consistency") {
    title = "Consistent acknowledgment indexes"
    statement = "Acknowledging a pending ID removes it from the group's pending indexes and any assigned consumer's index together."
    scope = [_types.operation("acknowledge")]
}

impl.Bind(ref.invariant("pending_consistency")) {
    verified_by = [impl.file("tests/unit/type/stream-cgroups.tcl", purpose="Checks XPENDING for both the consumer and the group after XACK and repeats the acknowledgment.")]
    unverified = [impl.Gap {reason = "Assigned entries do not exercise an unassigned pending record or expose a stale internal time index."}]
}

ael.Operation(_types, "acknowledge") {
    title = "Acknowledge stream entries"
    statement = "XACK removes matching pending records and counts newly acknowledged IDs while preserving the stream entries."
    reads = [_types.state("pending")]
    writes = [_types.state("pending")]
    description = "Missing streams or groups return zero before ID parsing. For an existing group validate all IDs first. Repeating an acknowledgment counts zero unless the ID became pending again."
    errors = {invalid_id = "Reject the entire ID list without acknowledging an earlier valid ID."}
    preserves = [ref.invariant("pending_consistency")]
    satisfies = [ref.requirement("stream_groups")]
}

impl.Bind(_types.operation("acknowledge")) {
    code = [impl.symbol("xackCommand")]
    verified_by = [impl.file("tests/unit/type/stream-cgroups.tcl", purpose="After a malformed trailing ID the preceding valid ID still acknowledges once.")]
    unverified = [impl.Gap {reason = "A mistaken deletion of the stream payload could leave pending counts correct."}]
}
