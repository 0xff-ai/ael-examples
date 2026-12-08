import ael
import ael.impl
import ael.ref
import ext

ael.Component("sentinel") {
    title = "Redis sentinel HA"
    runtime = "main_loop in sentinel mode (redis-sentinel / --sentinel) with hiredis async links"
    statement = "Monitors masters and replicas, agrees on objective failure by quorum, elects one leader per epoch, and orchestrates automatic failover."
    description = "Sentinel mode disables keyspace commands and forces SHUTDOWN NOSAVE."
    consumes = [ref.interface("resp_protocol"), ref.interface("config_file")]
    uses = [
        ael.Use(ref.component("server")) { purpose = "Runs inside the server binary; reuses config rewrite, event loop timers, and command dispatch." }
        ael.Use(ref.component("networking")) { purpose = "Serves SENTINEL and client commands." }
        ael.Use(ref.component("hiredis")) { purpose = "Async command and Pub/Sub links to monitored instances and peers." }
        ael.Use(ref.component("event_loop")) { purpose = "hiredis ae adapter." }
        ael.Use(ref.component("libs")) { purpose = "dict of instances, sds." }
    ]
    satisfies = [ref.requirement("automatic_failover")]
    preserves = [ref.invariant("sentinel_single_leader_per_epoch")]
}

impl.Bind(ref.component("sentinel")) {
    owns = [impl.glob("src/sentinel.c", purpose = "Peer discovery via __sentinel__:hello Pub/Sub, SDOWN/ODOWN quorum monitoring, epoch voting, failover state machine, and atomic sentinel.conf persistence.")]
}

# --- Invariants ------------------------------------------------------------

ael.Invariant("sentinel_single_leader_per_epoch") {
    title = "Single sentinel leader per epoch"
    category = "safety"
    statement = "A Sentinel votes for at most one leader per epoch, and failover starts only with votes >= max(quorum, majority of known Sentinels)."
    scope = [ref.component("sentinel")]
    assumes = [ref.assumption("fsync_persists_to_media"), ref.assumption("rename_is_atomic")]
}

impl.Bind(ref.invariant("sentinel_single_leader_per_epoch")) {
    verified_by = [impl.file("tests/sentinel/tests/00-base.tcl"), impl.file("tests/sentinel/tests/06-ckquorum.tcl")]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("sentinel"), "failover_state") {
    title = "Sentinel failover state machine"
    form = "model"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "media"
    owner_executor = "main_loop"
    phases = ["none", "wait_start", "select_slave", "send_slaveof_noone", "wait_promotion", "reconf_slaves", "update_config"]
    transitions = [
        ael.Transition { from = "none", to = "wait_start", via = [ref.component("sentinel").operation("start_failover")], condition = "master ODOWN and no failover within 2*failover_timeout" }
        ael.Transition { from = "wait_start", to = "select_slave", via = [ref.component("sentinel").operation("failover_state_machine")], condition = "this Sentinel won the leader election for the epoch" }
        ael.Transition { from = "select_slave", to = "send_slaveof_noone", via = [ref.component("sentinel").operation("failover_state_machine")], condition = "a suitable replica exists" }
        ael.Transition { from = "send_slaveof_noone", to = "wait_promotion", via = [ref.component("sentinel").operation("failover_state_machine")] }
        ael.Transition { from = "wait_promotion", to = "reconf_slaves", via = [ref.component("sentinel").operation("failover_state_machine")], condition = "promoted replica reports role master" }
        ael.Transition { from = "reconf_slaves", to = "update_config", via = [ref.component("sentinel").operation("failover_state_machine")], condition = "all replicas reconfigured or timeout" }
        ael.Transition { from = "update_config", to = "none", via = [ref.component("sentinel").operation("failover_state_machine")], condition = "master switched to the promoted replica" }
        ael.Transition { from = "wait_start", to = "none", via = [ref.component("sentinel").operation("failover_state_machine")], condition = "not elected before election timeout" }
        ael.Transition { from = "select_slave", to = "none", via = [ref.component("sentinel").operation("failover_state_machine")], condition = "no suitable replica" }
        ael.Transition { from = "wait_promotion", to = "none", via = [ref.component("sentinel").operation("failover_state_machine")], condition = "promotion timed out" }
    ]
    statement = "Per-master failover_state tracking leader, leader_epoch, failover_epoch, and promoted_slave, persisted via sentinel.conf rewrite."
    preserves = [ref.invariant("sentinel_single_leader_per_epoch")]
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("sentinel"), "timer") {
    title = "Sentinel 10Hz monitoring loop"
    executor = "main_loop"
    statement = "Runs every ~100ms with jitter: reconnects hiredis links, sends PING/INFO/hello, evaluates SDOWN/ODOWN, and advances failover state machines."
    calls = [ref.component("sentinel").operation("check_down"), ref.component("sentinel").operation("failover_state_machine")]
    pre = ["Server is running in sentinel_mode."]
    post = ["Health checks, gossip heartbeats, and active failover state transitions are advanced."]
    effects = { has = ["io"] }
}

impl.Bind(ref.component("sentinel").operation("timer")) {
    code = [impl.symbol("sentinelTimer", file = "src/sentinel.c"), impl.symbol("sentinelHandleRedisInstance", file = "src/sentinel.c")]
    verified_by = [impl.file("tests/sentinel/tests/00-base.tcl")]
}

ext.RedisOp(ref.component("sentinel"), "check_down") {
    title = "SDOWN and ODOWN quorum check"
    executor = "main_loop"
    statement = "Marks an instance SDOWN after down-after-milliseconds without valid replies, and a master ODOWN when >= quorum Sentinels agree."
    pre = ["Monitored instance state updated with latest PING/INFO replies and peer is-master-down-by-addr votes."]
    post = ["Sets or clears SRI_S_DOWN and SRI_O_DOWN flags according to quorum threshold."]
    errors = {
        NotODOWN = "Fewer than quorum Sentinels report SDOWN: failover does not start."
    }
}

impl.Bind(ref.component("sentinel").operation("check_down")) {
    code = [impl.symbol("sentinelCheckSubjectivelyDown", file = "src/sentinel.c"), impl.symbol("sentinelCheckObjectivelyDown", file = "src/sentinel.c")]
    verified_by = [impl.file("tests/sentinel/tests/07-down-conditions.tcl")]
}

ext.RedisOp(ref.component("sentinel"), "start_failover") {
    title = "Initiate sentinel failover"
    executor = "main_loop"
    statement = "Increments current_epoch, records failover_epoch, and solicits leader votes from peers for an ODOWN master."
    writes = [ref.component("sentinel").state("failover_state")]
    pre = ["Master is ODOWN, no failover is active, and cooldown since previous failover attempt has elapsed."]
    post = ["failover_state transitions from none to wait_start and vote requests are sent to peer Sentinels."]
}

impl.Bind(ref.component("sentinel").operation("start_failover")) {
    code = [impl.symbol("sentinelStartFailover", file = "src/sentinel.c"), impl.symbol("sentinelStartFailoverIfNeeded", file = "src/sentinel.c")]
    verified_by = [impl.file("tests/sentinel/tests/00-base.tcl")]
}

ext.RedisOp(ref.component("sentinel"), "vote_leader") {
    title = "Sentinel epoch vote grant"
    executor = "main_loop"
    statement = "Grants this Sentinel's vote for an epoch to the first requester and durably flushes sentinel.conf before replying."
    writes = [ref.component("sentinel").state("failover_state")]
    pre = ["Peer sent SENTINEL is-master-down-by-addr with req_epoch >= master->leader_epoch."]
    post = ["leader_epoch advances monotonically and sentinel.conf is flushed before sending the vote reply; duplicate requests in the same epoch receive the already-recorded leader."]
    calls = [ref.component("sentinel").operation("flush_config")]
    preserves = [ref.invariant("sentinel_single_leader_per_epoch")]
}

impl.Bind(ref.component("sentinel").operation("vote_leader")) {
    code = [
        impl.symbol("sentinelVoteLeader", file = "src/sentinel.c", purpose = "Records leader and leader_epoch for at most one requester per epoch and durably flushes sentinel.conf before replying.")
        impl.symbol("sentinelGetLeader", file = "src/sentinel.c", purpose = "Tallies peer votes and requires both master->quorum and voters/2 + 1 majority.")
    ]
    verified_by = [impl.file("tests/sentinel/tests/00-base.tcl")]
}

ext.RedisOp(ref.component("sentinel"), "failover_state_machine") {
    title = "Advance failover state machine"
    executor = "main_loop"
    statement = "Drives failover phases: rank replica by priority/offset/runid, send REPLICAOF NO ONE, wait promotion, reconfigure replicas, switch master."
    writes = [ref.component("sentinel").state("failover_state")]
    pre = ["Master has SRI_FAILOVER_IN_PROGRESS active."]
    post = ["Promoted replica becomes the monitored master and peers converge via gossip and persisted config, or pre-reconf failure aborts cleanly."]
    errors = {
        Aborted = "Election or promotion timeout prior to reconf_slaves returns failover_state to none and enforces 2*failover-timeout backoff."
    }
    calls = [ref.component("sentinel").operation("flush_config")]
    satisfies = [ref.requirement("automatic_failover")]
}

impl.Bind(ref.component("sentinel").operation("failover_state_machine")) {
    code = [
        impl.symbol("sentinelFailoverStateMachine", file = "src/sentinel.c", purpose = "Advances failover phases from election through promotion, replica reconfiguration, and master switchover.")
        impl.symbol("sentinelSelectSlave", file = "src/sentinel.c", purpose = "Ranks eligible replicas by priority, replication offset, and runid.")
        impl.symbol("sentinelAbortFailover", file = "src/sentinel.c", purpose = "Aborts failed pre-promotion failovers; asserts state <= wait_promotion because reconf_slaves is irreversible.")
    ]
    verified_by = [impl.file("tests/sentinel/tests/04-slave-selection.tcl"), impl.file("tests/sentinel/tests/05-manual.tcl"), impl.file("tests/sentinel/tests/10-replica-priority.tcl")]
}

ext.RedisOp(ref.component("sentinel"), "flush_config") {
    title = "Atomic sentinel config flush"
    interface = ref.interface("config_file")
    executor = "main_loop"
    commits = [
        ext.RedisCommit {
            kind = "write"
            durability = "page_cache"
            recovery = "Writes updated sentinel.conf to temp file; failure logs warning and leaves live sentinel.conf intact"
        }
        ext.RedisCommit {
            kind = "fsync"
            durability = "media"
            recovery = "Fsyncs temp sentinel.conf before rename; failure leaves prior config intact and logs warning"
        }
        ext.RedisCommit {
            kind = "rename"
            durability = "media"
            recovery = "Atomic rename replaces sentinel.conf in place"
        }
    ]
    statement = "Atomically rewrites sentinel.conf (temp file, fsync, rename) to persist epochs, leader votes, and discovered topology."
    calls = [ref.component("server").operation("config_set")]
    pre = ["Sentinel was started with a writable configfile path."]
    post = ["Updated epochs, votes, and master/replica topology are durable in sentinel.conf."]
    errors = {
        RewriteFailed = "Logged; in-memory state continues but a restart could lose the latest epoch or vote."
    }
    effects = { has = ["io", "blocking"] }
    preserves = [ref.invariant("sentinel_single_leader_per_epoch")]
}

impl.Bind(ref.component("sentinel").operation("flush_config")) {
    code = [impl.symbol("sentinelFlushConfig", file = "src/sentinel.c")]
    verified_by = [impl.file("tests/sentinel/tests/01-conf-update.tcl")]
}
