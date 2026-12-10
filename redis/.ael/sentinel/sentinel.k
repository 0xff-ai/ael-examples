import ael
import ael.impl
import ael.ref
import ext

ael.Component("sentinel") {
    runtime = "multicall_ha_daemon"
    title = "Redis Sentinel HA monitor and failover orchestrator (sentinel)"
    statement = "Runs Redis in multi-call Sentinel mode (redis-sentinel), monitoring primaries and replicas over async hiredis/TLS links, establishing SDOWN/ODOWN quorums, electing leaders with persisted epochs, orchestrating automatic failover, and executing notification/reconfig scripts."
    implements = [ref.interface("sentinel_hello_gossip"), ref.interface("sentinel_conf_format")]
    satisfies = [ref.requirement("automated_sentinel_ha_monitoring")]
    preserves = [
        ref.invariant("sentinel_quorum_gates_odown_and_failover")
        ref.invariant("sentinel_epoch_and_vote_persisted")
        ref.invariant("sentinel_tilt_blocks_failover_decisions")
        ref.invariant("sentinel_scripts_reconfig_denied_by_default")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Shares the redis-server event loop, TLS contexts, config rewriting, and multi-call startup via server.h."
        }
        ael.Use(ref.component("dep_hiredis")) {
            purpose = "Maintains async command and Pub/Sub connections to monitored primaries, replicas, and peer Sentinels."
        }
        ael.Use(ref.component("dep_openssl")) {
            purpose = "Secures hiredis monitoring connections with optional OpenSSL TLS contexts."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("cluster")) {
            reason = "Sentinel provides standalone primary-replica HA and does not participate in Redis Cluster gossip or hash-slot management."
        }
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Sentinel runs inside the redis-server multi-call binary without linking redis-cli or redis-benchmark."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Sentinel never depends on offline build or simulation utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Sentinel never depends on external sample modules."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Sentinel does not persist or verify RDB snapshots."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Sentinel does not replay or repair AOF logs."
        }
    ]
}

ext.WireFormat("sentinel_hello_gossip") {
    protocol_version = "__sentinel__:hello CSV over RESP Pub/Sub + SENTINEL is-master-down-by-addr RPC"
    framing = "resp"
    auth_boundary = "Authenticates to monitored primaries/replicas using per-master auth-user/auth-pass and to peer Sentinels using sentinel-user/sentinel-pass (or requirepass) over TCP or OpenSSL TLS."
    compatibility = "8-field CSV hello payload carrying Sentinel address, runid, current_epoch, and monitored master address/config_epoch; supports optional hostname resolution and announcement."
    title = "Sentinel Pub/Sub discovery and peer quorum RPC protocol"
    statement = "Asynchronous hiredis protocol used by Sentinels to discover peers via __sentinel__:hello, probe instances with PING/INFO, query ODOWN status, and run leader elections."
    preserves = [ref.invariant("sentinel_quorum_gates_odown_and_failover")]
}

ext.DiskFormat("sentinel_conf_format") {
    format_version = "sentinel.conf rewritten redis.conf directives"
    checksum = "none"
    compatibility = "Standard Redis configuration directives (sentinel monitor, current-epoch, config-epoch, leader-epoch, known-replica, known-sentinel) rewritten by rewriteConfig."
    forward_compat_rule = "sentinelCheckConfigFile requires a writable sentinel.conf at boot; every epoch advance, leader vote, and topology change flushes and fsyncs sentinel.conf so restarts never regress epochs."
    title = "Persistent Sentinel state file (sentinel.conf)"
    statement = "Durable configuration file storing monitored master definitions, current_epoch, leader votes, and discovered replicas and peer Sentinels."
    preserves = [ref.invariant("sentinel_epoch_and_vote_persisted")]
}

ext.RedisConfig(ref.component("sentinel"), "sentinel_deny_scripts_reconfig") {
    config_name = "sentinel deny-scripts-reconfig"
    mutable_flags = "protected"
    set_at = "boot"
    values = ["yes", "no"]
    default = "yes"
    security_note = "Defaults to yes so authenticated clients cannot use SENTINEL SET to assign arbitrary notification-script or client-reconfig-script executables and gain host code execution."
    title = "Block runtime script-path reconfiguration (sentinel deny-scripts-reconfig)"
    statement = "Prevents SENTINEL SET from modifying notification-script or client-reconfig-script paths at runtime."
}

ext.RedisConfig(ref.component("sentinel"), "sentinel_auth_pass") {
    config_name = "sentinel sentinel-pass"
    mutable_flags = "sensitive"
    set_at = "dynamic"
    security_note = "Secret password used to authenticate outgoing hiredis connections to peer Sentinels; persisted in sentinel.conf and should be combined with TLS and restrictive file permissions."
    title = "Peer Sentinel authentication password (sentinel sentinel-pass)"
    statement = "Password (with optional sentinel-user) sent when authenticating to peer Sentinel instances."
}

ext.RedisConfig(ref.component("sentinel"), "sentinel_down_after_ms") {
    config_name = "sentinel down-after-milliseconds"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "30000"
    title = "Subjective down threshold (sentinel down-after-milliseconds)"
    statement = "Elapsed milliseconds without a valid PING reply (or with mismatched slave role) before marking a monitored instance SDOWN."
}

ext.RedisConfig(ref.component("sentinel"), "sentinel_failover_timeout") {
    config_name = "sentinel failover-timeout"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "180000"
    title = "Failover state-machine timeout (sentinel failover-timeout)"
    statement = "Millisecond budget governing failover retry spacing, replica promotion wait, and parallel-syncs reconfiguration cutoff."
}

ael.Invariant("sentinel_quorum_gates_odown_and_failover") {
    category = "safety"
    title = "Automatic failover requires local SDOWN, quorum ODOWN, and majority leader election"
    statement = "sentinelCheckObjectivelyDown sets SRI_O_DOWN only when local SRI_S_DOWN holds and at least master->quorum Sentinels agree; failover starts only after a Sentinel wins leader votes from both >= quorum and a strict majority of known Sentinels."
    scope = [ref.component("sentinel")]
}

ael.Invariant("sentinel_epoch_and_vote_persisted") {
    category = "safety"
    title = "Sentinel persists epoch bumps and leader votes to sentinel.conf before answering"
    statement = "sentinelVoteLeader advances sentinel.current_epoch and records at most one leader per epoch (master->leader_epoch < req_epoch), calling sentinelFlushConfig() (rewriteConfig + fsync) before returning the vote."
    scope = [ref.component("sentinel")]
    assumes = [ref.assumption("fsync_persists_to_media")]
}

ael.Invariant("sentinel_tilt_blocks_failover_decisions") {
    category = "safety"
    title = "TILT mode suspends active failover and voting after clock or scheduling stalls"
    statement = "When sentinelCheckTiltCondition detects a negative or >2s timer jump, Sentinel enters TILT mode for 30s, continuing passive monitoring while refusing to initiate failovers or answer positive is-master-down-by-addr votes."
    scope = [ref.component("sentinel")]
    assumes = [ref.assumption("monotonic_clock_non_decreasing")]
}

ael.Invariant("sentinel_scripts_reconfig_denied_by_default") {
    category = "security"
    title = "Runtime modification of Sentinel script paths is denied under deny-scripts-reconfig=yes"
    statement = "When sentinel deny-scripts-reconfig is yes, SENTINEL SET rejects changes to notification-script and client-reconfig-script."
    scope = [ref.component("sentinel")]
    when = [ael.ConfigGate { config = ref.component("sentinel").config("sentinel_deny_scripts_reconfig"), any_of = ["yes"] }]
}

ext.RedisState(ref.component("sentinel"), "sentinel_failover_fsm") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    phases = ["none", "wait_start", "select_slave", "send_slaveof_noone", "wait_promotion", "reconf_slaves", "update_config"]
    transitions = [
        ael.Transition {
            from = "none"
            to = "wait_start"
            via = [ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "ODOWN master (or manual SENTINEL FAILOVER) started failover and bumped current_epoch"
        }
        ael.Transition {
            from = "wait_start"
            to = "select_slave"
            via = [ref.component("sentinel").operation("elect_failover_leader"), ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "this Sentinel won majority leader election for failover_epoch"
        }
        ael.Transition {
            from = "wait_start"
            to = "none"
            via = [ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "election timed out or another Sentinel won; sentinelAbortFailover reset state"
        }
        ael.Transition {
            from = "select_slave"
            to = "send_slaveof_noone"
            via = [ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "sentinelSelectSlave picked highest-priority, highest-offset healthy replica"
        }
        ael.Transition {
            from = "select_slave"
            to = "none"
            via = [ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "no eligible replica available; sentinelAbortFailover aborted failover"
        }
        ael.Transition {
            from = "send_slaveof_noone"
            to = "wait_promotion"
            via = [ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "REPLICAOF NO ONE sent to selected replica"
        }
        ael.Transition {
            from = "wait_promotion"
            to = "reconf_slaves"
            via = [ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "INFO confirmed promoted replica switched role to master"
        }
        ael.Transition {
            from = "wait_promotion"
            to = "none"
            via = [ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "promotion timed out before master role confirmed; sentinelAbortFailover aborted"
        }
        ael.Transition {
            from = "reconf_slaves"
            to = "update_config"
            via = [ref.component("sentinel").operation("advance_failover_fsm")]
            condition = "sibling replicas reconfigured (up to parallel-syncs at once) or failover timeout elapsed"
        }
        ael.Transition {
            from = "update_config"
            to = "none"
            via = [ref.component("sentinel").operation("advance_failover_fsm"), ref.component("sentinel").operation("flush_sentinel_config")]
            condition = "sentinelFailoverSwitchToPromotedSlave switched master address, flushed sentinel.conf, and queued client-reconfig-script"
        }
    ]
    title = "Master failover state machine (ri->failover_state)"
    statement = "Per-master state machine governing leader wait, replica selection, promotion, throttled sibling reconfiguration, and config switchover."
    preserves = [ref.invariant("sentinel_quorum_gates_odown_and_failover")]
}

ext.RedisState(ref.component("sentinel"), "sentinel_config_file") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    phases = ["unverified", "clean", "flushing"]
    transitions = [
        ael.Transition {
            from = "unverified"
            to = "clean"
            via = [ref.component("sentinel").operation("flush_sentinel_config")]
            condition = "sentinelCheckConfigFile verified sentinel.conf exists and is writable at startup"
        }
        ael.Transition {
            from = "clean"
            to = "flushing"
            via = [ref.component("sentinel").operation("flush_sentinel_config")]
            condition = "epoch advance, leader vote, or topology update invoked sentinelFlushConfig"
        }
        ael.Transition {
            from = "flushing"
            to = "clean"
            via = [ref.component("sentinel").operation("flush_sentinel_config")]
            condition = "rewriteConfig and fsync(2) completed"
        }
    ]
    title = "On-disk Sentinel configuration file (server.configfile)"
    statement = "Writable sentinel.conf persisted synchronously across epoch bumps, leader votes, and topology changes."
    preserves = [ref.invariant("sentinel_epoch_and_vote_persisted")]
}

ext.RedisOp(ref.component("sentinel"), "detect_failure_quorum") {
    interface = ref.interface("sentinel_hello_gossip")
    exec_context = "main_thread"
    title = "Evaluate SDOWN/ODOWN failure quorum and TILT safety"
    statement = "Checks per-instance PING/role timeouts for SRI_S_DOWN (sentinelCheckSubjectivelyDown), tallies peer is-master-down-by-addr confirmations against master->quorum for SRI_O_DOWN (sentinelCheckObjectivelyDown), and enforces TILT suppression on clock jumps."
    reads = [ref.component("sentinel").state("sentinel_failover_fsm")]
    effects = ["io"]
    preserves = [ref.invariant("sentinel_quorum_gates_odown_and_failover"), ref.invariant("sentinel_tilt_blocks_failover_decisions")]
}

ext.RedisOp(ref.component("sentinel"), "elect_failover_leader") {
    interface = ref.interface("sentinel_hello_gossip")
    exec_context = "main_thread"
    title = "Cast monotonic epoch-persisted failover leader vote"
    statement = "Advances sentinel.current_epoch when req_epoch is newer, casts at most one vote per epoch (master->leader_epoch < req_epoch), flushes sentinel.conf via sentinelFlushConfig before replying, and schedules a desync backoff when voting for a peer."
    calls = [ref.component("sentinel").operation("flush_sentinel_config")]
    reads = [ref.component("sentinel").state("sentinel_failover_fsm")]
    writes = [ref.component("sentinel").state("sentinel_failover_fsm")]
    effects = ["io", "blocking"]
    preserves = [ref.invariant("sentinel_epoch_and_vote_persisted"), ref.invariant("sentinel_quorum_gates_odown_and_failover")]
}

ext.RedisOp(ref.component("sentinel"), "advance_failover_fsm") {
    interface = ref.interface("sentinel_hello_gossip")
    exec_context = "main_thread"
    title = "Drive Sentinel failover promotion and replica reconfiguration state machine"
    statement = "Steps an ODOWN or manually failed-over master through WAIT_START, SELECT_SLAVE (priority/offset/runid ranking), SEND_SLAVEOF_NOONE, WAIT_PROMOTION, throttled RECONF_SLAVES (parallel-syncs), and UPDATE_CONFIG; aborts safely before promotion confirmation via sentinelAbortFailover."
    calls = [
        ref.component("sentinel").operation("elect_failover_leader")
        ref.component("sentinel").operation("flush_sentinel_config")
        ref.component("sentinel").operation("run_notification_scripts")
    ]
    reads = [ref.component("sentinel").state("sentinel_failover_fsm")]
    writes = [ref.component("sentinel").state("sentinel_failover_fsm")]
    effects = ["io", "blocking", "allocates"]
    preserves = [ref.invariant("sentinel_quorum_gates_odown_and_failover")]
}

ext.RedisOp(ref.component("sentinel"), "flush_sentinel_config") {
    interface = ref.interface("sentinel_conf_format")
    exec_context = "main_thread"
    durability_stage = "fsynced"
    commits = "Restores CONFIG_DEFAULT_HZ around rewriteConfig(server.configfile, 0) to write updated masters, epochs, votes, replicas, and peer Sentinels, then opens server.configfile and calls fsync(2)."
    rollback_on_error = "Logs a high-severity WARNING and closes any open fd on rewriteConfig, open, fsync, or close failure without aborting the running monitor; at boot, sentinelCheckConfigFile exits(1) if sentinel.conf is absent or unwritable."
    title = "Rewrite and fsync sentinel.conf durably"
    statement = "Rewrites and fsyncs sentinel.conf after every epoch advance, leader vote, master promotion, or peer/replica topology discovery."
    reads = [ref.component("sentinel").state("sentinel_config_file")]
    writes = [ref.component("sentinel").state("sentinel_config_file")]
    effects = ["io", "blocking"]
    preserves = [ref.invariant("sentinel_epoch_and_vote_persisted")]
}

ext.RedisOp(ref.component("sentinel"), "run_notification_scripts") {
    exec_context = "main_or_fork_child"
    handoff_to = "fork_child"
    handoff_channel = "fork() + tlsCleanup() + execve(script) reaped by sentinelCollectTerminatedScripts and bounded by sentinelKillTimedoutScripts"
    title = "Execute bounded notification and client-reconfig scripts asynchronously"
    statement = "Forks and execs queued notification-script and client-reconfig-script jobs (capped at 16 concurrent children), retries exit code 1 with exponential backoff up to 10 attempts (stopping on exit code 2), and SIGKILLs scripts exceeding 60 seconds."
    effects = ["io"]
    errors = {
        ForkOrExecFailure = "Reports -script-error (signal 99 on fork failure, exit 2 on execve failure) without blocking the Sentinel event loop."
    }
    preserves = [ref.invariant("sentinel_scripts_reconfig_denied_by_default")]
}

ael.Flow("sentinel_ha_failover_flow") {
    mode = "pipeline"
    trigger = ref.component("sentinel").operation("detect_failure_quorum")
    title = "Sentinel SDOWN/ODOWN quorum detection and failover orchestration pipeline"
    statement = "Detects primary outage across peer Sentinels, elects a single leader with fsynced epoch state, promotes the best replica, reconfigures sibling replicas, persists updated sentinel.conf, and notifies clients via scripts and Pub/Sub."
    steps = [
        ael.Step(ref.component("sentinel").operation("detect_failure_quorum")) {
            action = "Establish local SDOWN and confirm peer quorum for ODOWN (unless suppressed by TILT mode)."
        }
        ael.Step(ref.component("sentinel").operation("elect_failover_leader")) {
            action = "Advance epoch, vote once per epoch, and fsync sentinel.conf before returning leader vote."
        }
        ael.Step(ref.component("sentinel").operation("advance_failover_fsm")) {
            action = "Select best replica, promote via REPLICAOF NO ONE, reconfigure siblings, and switch master address."
        }
        ael.Step(ref.component("sentinel").operation("run_notification_scripts")) {
            action = "Invoke notification-script and client-reconfig-script asynchronously with bounded retries."
        }
    ]
    preserves = [
        ref.invariant("sentinel_quorum_gates_odown_and_failover")
        ref.invariant("sentinel_epoch_and_vote_persisted")
        ref.invariant("sentinel_tilt_blocks_failover_decisions")
    ]
}

ael.Flow("sentinel_config_persistence_recovery") {
    mode = "recovery"
    trigger = ref.component("sentinel").operation("flush_sentinel_config")
    recovers = [ref.component("sentinel").state("sentinel_config_file")]
    title = "Sentinel config durability and restart epoch continuity"
    statement = "Verifies sentinel.conf writability on boot and persists epoch/topology updates via rewriteConfig + fsync so restarted Sentinels never forget votes or monitored topology."
    steps = [
        ael.Step(ref.component("sentinel").operation("flush_sentinel_config")) {
            action = "Rewrite and fsync sentinel.conf on every epoch or topology mutation."
        }
    ]
    preserves = [ref.invariant("sentinel_epoch_and_vote_persisted")]
}

ael.Decision("sentinel_randomized_hz_desync") {
    title = "Randomize Sentinel timer hz on every tick to avoid split-vote livelocks"
    statement = "sentinelTimer resets server.hz = CONFIG_DEFAULT_HZ + rand() % CONFIG_DEFAULT_HZ on each invocation instead of running at a fixed period."
    rationale = "Sentinels launched simultaneously otherwise drift in lockstep and initiate leader elections at the exact same instant, causing repeated split votes."
    motivated_by = [ref.requirement("automated_sentinel_ha_monitoring")]
    governs = [ref.component("sentinel"), ref.component("sentinel").operation("elect_failover_leader")]
    rejected_alternatives = {
        fixed_timer_frequency = "Lockstep Sentinel timers repeatedly split leader election votes when processes start together."
    }
}

ael.Decision("sentinel_deny_runtime_script_reconfig") {
    title = "Deny runtime script-path reconfiguration by default"
    statement = "SENTINEL_DEFAULT_DENY_SCRIPTS_RECONFIG defaults to 1 so SENTINEL SET cannot change notification-script or client-reconfig-script paths unless an operator explicitly enables it at startup."
    rationale = "Preventing runtime script-path changes blocks an authenticated Redis client from turning Sentinel access into arbitrary OS command execution."
    motivated_by = [ref.invariant("sentinel_scripts_reconfig_denied_by_default")]
    governs = [ref.component("sentinel").config("sentinel_deny_scripts_reconfig"), ref.component("sentinel").operation("run_notification_scripts")]
    rejected_alternatives = {
        allow_runtime_script_changes = "Allowing SENTINEL SET to overwrite executable paths enables remote code execution if Sentinel credentials leak."
    }
}

impl.Bind(ref.component("sentinel")) {
    owns = [impl.glob("src/sentinel.c")]
}

impl.Bind(ref.interface("sentinel_hello_gossip")) {
    code = [impl.symbol("SENTINEL_HELLO_CHANNEL", file = "src/sentinel.c")]
}

impl.Bind(ref.interface("sentinel_conf_format")) {
    code = [impl.symbol("sentinelCheckConfigFile", file = "src/sentinel.c")]
}

impl.Bind(ref.component("sentinel").state("sentinel_failover_fsm")) {
    code = [impl.symbol("sentinelState", file = "src/sentinel.c")]
}

impl.Bind(ref.component("sentinel").operation("detect_failure_quorum")) {
    code = [
        impl.symbol("sentinelCheckSubjectivelyDown", file = "src/sentinel.c")
        impl.symbol("sentinelCheckObjectivelyDown", file = "src/sentinel.c")
        impl.symbol("sentinelCheckTiltCondition", file = "src/sentinel.c")
    ]
    verified_by = [
        impl.file("tests/sentinel/tests/06-ckquorum.tcl", purpose = "Tests Sentinel quorum reachability and ODOWN agreement.")
        impl.file("tests/sentinel/tests/07-down-conditions.tcl", purpose = "Tests SDOWN, ODOWN, and failure-detection timing conditions.")
    ]
}

impl.Bind(ref.component("sentinel").operation("elect_failover_leader")) {
    code = [impl.symbol("sentinelVoteLeader", file = "src/sentinel.c")]
    verified_by = [impl.file("tests/sentinel/tests/00-base.tcl", purpose = "Tests Sentinel leader election and basic automatic failover.")]
}

impl.Bind(ref.component("sentinel").operation("advance_failover_fsm")) {
    code = [
        impl.symbol("sentinelFailoverStateMachine", file = "src/sentinel.c")
        impl.symbol("sentinelAbortFailover", file = "src/sentinel.c")
    ]
    verified_by = [
        impl.file("tests/sentinel/tests/02-slaves-reconf.tcl", purpose = "Tests replica reconfiguration during failover.")
        impl.file("tests/sentinel/tests/04-slave-selection.tcl", purpose = "Tests replica promotion ranking and selection.")
        impl.file("tests/sentinel/tests/05-manual.tcl", purpose = "Tests manual SENTINEL FAILOVER state-machine execution.")
    ]
}

impl.Bind(ref.component("sentinel").operation("flush_sentinel_config")) {
    code = [impl.symbol("sentinelFlushConfig", file = "src/sentinel.c")]
    verified_by = [impl.file("tests/sentinel/tests/01-conf-update.tcl", purpose = "Verifies sentinel.conf updates persist epochs and topology across failovers.")]
}

impl.Bind(ref.component("sentinel").operation("run_notification_scripts")) {
    code = [impl.symbol("sentinelRunPendingScripts", file = "src/sentinel.c")]
    verified_by = [impl.file("tests/sentinel/tests/03-runtime-reconf.tcl", purpose = "Tests Sentinel runtime reconfiguration and script-path restrictions.")]
}

impl.Bind(ref.invariant("sentinel_quorum_gates_odown_and_failover")) {
    verified_by = [
        impl.file("tests/sentinel/tests/06-ckquorum.tcl", purpose = "Verifies quorum enforcement for ODOWN and failover.")
        impl.file("tests/sentinel/tests/07-down-conditions.tcl", purpose = "Verifies SDOWN/ODOWN conditions before failover starts.")
    ]
}

impl.Bind(ref.invariant("sentinel_epoch_and_vote_persisted")) {
    verified_by = [
        impl.file("tests/sentinel/tests/01-conf-update.tcl", purpose = "Verifies durable sentinel.conf persistence on epoch and topology changes.")
        impl.file("tests/sentinel/tests/00-base.tcl", purpose = "Exercises leader election and epoch progression.")
    ]
}

impl.Bind(ref.invariant("sentinel_tilt_blocks_failover_decisions")) {
    verified_by = [impl.file("tests/sentinel/tests/07-down-conditions.tcl", purpose = "Verifies failure-detection guards including down-after thresholds and TILT safety.")]
}

impl.Bind(ref.invariant("sentinel_scripts_reconfig_denied_by_default")) {
    verified_by = [impl.file("tests/sentinel/tests/03-runtime-reconf.tcl", purpose = "Verifies sentinel deny-scripts-reconfig blocks runtime script-path changes.")]
}
