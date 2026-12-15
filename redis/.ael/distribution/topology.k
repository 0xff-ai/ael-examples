import ael
import ael.impl
import ael.ref

_cluster = ref.component("cluster")
_sentinel = ref.component("sentinel")
_enabled = ael.ConfigGate {config = ref.component("server").config("cluster_enabled"), any_of = ["yes"]}

ael.Requirement("sharding") {
    title = "Slot-based distribution"
    statement = "Cluster clients can locate the node serving a key and follow redirects while ownership changes."
}

ael.Config(ref.component("server"), "cluster_enabled") {
    title = "Redis Cluster mode"
    statement = "The cluster-enabled setting activates slot routing and cluster coordination at server startup."
    values = ["yes", "no"]
    default = "no"
}

ael.State(_cluster, "slots") {
    title = "Local slot view"
    statement = "Each node tracks the owner and any ongoing import or migration for each of 16,384 hash slots."
    form = "model"
}

ael.Constraint("same_slot") {
    title = "Single-slot keyed requests"
    statement = "Ordinary multi-key cluster commands and queued transactions routed as a unit require their keys to share one hash slot."
    category = "compatibility"
    scope = [_cluster.operation("route")]
    when = [_enabled]
}

impl.Bind(ref.constraint("same_slot")) {
    verified_by = [impl.file("tests/unit/cluster/misc.tcl", purpose="Checks CROSSSLOT for MSET, DEL and MGET.")]
    unverified = [impl.Gap {reason = "Checking keys within a command cannot detect a conflict between two individually valid queued commands."}]
}

ael.Operation(_cluster, "route") {
    title = "Route a keyed request"
    statement = "Redis checks extracted keys and slot ownership before allowing ordinary cluster command execution on this node."
    when = [_enabled]
    reads = [_cluster.state("slots")]
    description = "For manual migration the source serves present keys. An importing target accepts ASKING for the next request but can reject a multi-key request missing distinct keys. Read-only replica routing and module overrides have separate rules."
    errors = {
        CROSSSLOT = "Change the key layout or split the request if independent execution is acceptable."
        MOVED = "Update the slot mapping and resend to the advertised owner."
        ASK = "For this request only, send ASKING then the command on the target connection. Keep the existing slot map."
        TRYAGAIN = "Keys are split during migration. Retry the whole request later."
        CLUSTERDOWN = "An unbound slot or cluster availability policy prevents service."
    }
    satisfies = [ref.requirement("sharding")]
}

impl.Bind(_cluster.operation("route")) {
    code = [impl.symbol("getNodeByQuery"), impl.symbol("clusterRedirectClient")]
    verified_by = [
        impl.file("tests/unit/cluster/transactions-on-replica.tcl", purpose="Checks MOVED without READONLY and a read-only transaction on a replica after READONLY.")
        impl.file("tests/unit/cluster/slot-migration-response.tcl", purpose="Matches MOVED, ASK for missing keys and TRYAGAIN for mixed presence.")
    ]
    unverified = [impl.Gap {reason = "Matching error names alone misses the wrong destination or a partial MSET before redirection."}]
}

ael.Requirement("primary_discovery") {
    title = "Monitored primary failover"
    statement = "Sentinel clients discover a monitored primary by name and can rediscover its replacement after automatic failover."
}

ael.State(_sentinel, "monitor") {
    title = "Monitored replication groups"
    statement = "Each Sentinel tracks known peers, down reports, election epochs, replica candidates and the primary address for each group."
    form = "model"
    description = "Sentinel rewrites durable configuration as topology changes. Liveness observations and timeouts are local runtime state."
}

ael.Invariant("failover_authority") {
    title = "Automatic promotion authority"
    statement = "Automatic Sentinel failover requires objective down and a leader elected by both quorum and a strict majority of known Sentinels."
    description = "Count the local Sentinel in the electorate. A forced manual failover follows a separate authorization path."
    scope = [_sentinel]
}

impl.Bind(ref.invariant("failover_authority")) {
    verified_by = [
        impl.file("tests/sentinel/tests/00-base.tcl", purpose="Checks discovery after promotion and the unchanged address immediately after loss of quorum or majority.")
        impl.file("tests/sentinel/tests/06-ckquorum.tcl", purpose="Checks NOQUORUM diagnostics for insufficient reports or authorization.")
    ]
    unverified = [impl.Gap {reason = "Immediate negative checks would miss a delayed unauthorized promotion during a prolonged partition."}]
}

ael.Operation(_sentinel, "elect") {
    title = "Authorize automatic failover"
    statement = "Local suspicion plus sufficient peer reports establishes objective down and permits an election for this failover epoch."
    reads = [_sentinel.state("monitor")]
    writes = [_sentinel.state("monitor")]
    errors = {timeout = "Abort this automatic attempt if no qualifying local leadership is obtained in time."}
    preserves = [ref.invariant("failover_authority")]
}

impl.Bind(_sentinel.operation("elect")) {
    code = [impl.symbol("sentinelCheckObjectivelyDown"), impl.symbol("sentinelGetLeader"), impl.symbol("sentinelFailoverWaitStart")]
    verified_by = [impl.file("tests/sentinel/tests/00-base.tcl", purpose="Requires every Sentinel to discover a replacement with quorum set to the full electorate.")]
    unverified = [impl.Gap {reason = "An election with unanimous availability does not exercise rejection of a stale vote from a previous epoch."}]
}

ael.Operation(_sentinel, "promote") {
    title = "Promote a replica"
    statement = "The failover leader selects an eligible replica, requests promotion and observes its role before directing other replicas to follow."
    reads = [_sentinel.state("monitor")]
    writes = [_sentinel.state("monitor")]
    errors = {no_candidate = "Abort this attempt when no replica qualifies. An earlier client acknowledgment cannot guarantee the replacement has that write."}
}

impl.Bind(_sentinel.operation("promote")) {
    code = [impl.symbol("sentinelFailoverSelectSlave"), impl.symbol("sentinelFailoverStateMachine"), impl.symbol("sentinelFailoverSwitchToPromotedSlave")]
    verified_by = [impl.file("tests/sentinel/tests/00-base.tcl", purpose="Checks changed discovery ports, promoted role and replica destinations after killing the primary.")]
    unverified = [impl.Gap {reason = "A healthy candidate set cannot demonstrate correct refusal with no eligible replica."}]
}

ael.Flow("sentinel_failover") {
    title = "Automatic Sentinel failover"
    statement = "Sentinels coordinate promotion and publish a new primary address for a monitored replication group."
    mode = "recovery"
    trigger = "A Sentinel suspects that a monitored primary is down."
    recovers = [_sentinel.state("monitor")]
    steps = [
        _sentinel.operation("elect")
        ael.Step(_sentinel.operation("promote")) {action = "Only the elected leader proceeds. Stop if candidate selection or promotion fails."}
        "Publish the new configuration and let clients rediscover the primary. Replica reconfiguration may continue afterward."
    ]
    satisfies = [ref.requirement("primary_discovery")]
    preserves = [ref.invariant("failover_authority")]
}

ael.Decision("majority_vote") {
    title = "Separate suspicion from authority"
    statement = "Sentinel requires majority authorization for automatic failover even when the configured down-report quorum is smaller."
    rationale = "As sentinel.conf explains, a minority partition can agree that a primary is unreachable while the majority still has access."
    governs = [_sentinel.operation("elect")]
    motivated_by = [ref.invariant("failover_authority")]
    rejected_alternatives = {quorum_only = "A small group of isolated monitors could independently promote a replacement."}
}
