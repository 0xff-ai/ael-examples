import ael
import ael.impl
import ael.ref
import ext

ael.Component("observability") {
    runtime = "in_process_c_module"
    title = "Latency monitor, slowlog, diagnostics, and LOLWUT (observability)"
    statement = "Collects latency spikes and command CDF histograms, maintains the slowlog ring buffer, renders ASCII sparklines, and provides signal-safe crash/watchdog diagnostics, DEBUG introspection, and LOLWUT commands."
    satisfies = [ref.requirement("runtime_observability_and_diagnostics")]
    preserves = [
        ref.invariant("signal_safe_crash_and_watchdog_reporting")
        ref.invariant("slowlog_duplication_prevents_lazyfree_race")
        ref.invariant("debug_command_startup_safety_gate")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Accesses global server state, command tables, INFO rendering, and signal crash handlers via server.h."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Uses crc64 and sha1 digests for DEBUG DIGEST dataset checksumming."
        }
        ael.Use(ref.component("containers")) {
            purpose = "Inspects quicklist and util internals during DEBUG diagnostics."
        }
        ael.Use(ref.component("bio")) {
            via = [ref.interface("bio_job_queue_api")]
            purpose = "Cancels BIO worker threads cleanly during fatal crash memory checks in debug.c."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("cli_tools")) {
            reason = "In-server observability never depends on standalone CLI binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "In-server diagnostics never depend on offline build/simulation utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Observability never depends on external sample modules."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Core latency/slowlog/debug diagnostics do not depend on Sentinel HA orchestration."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Runtime diagnostics never invoke offline AOF repair."
        }
    ]
}

ext.RedisConfig(ref.component("observability"), "latency_monitor_threshold") {
    config_name = "latency-monitor-threshold"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "0"
    title = "Latency spike sampling threshold in milliseconds (latency-monitor-threshold)"
    statement = "Minimum event duration in ms recorded into per-event 160-slot latency time series; 0 disables spike sampling."
}

ext.RedisConfig(ref.component("observability"), "slowlog_log_slower_than") {
    config_name = "slowlog-log-slower-than"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "10000"
    title = "Slowlog execution threshold in microseconds (slowlog-log-slower-than)"
    statement = "Commands executing at or above this microsecond threshold are pushed to server.slowlog; negative values disable slowlog recording."
}

ext.RedisConfig(ref.component("observability"), "slowlog_max_len") {
    config_name = "slowlog-max-len"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "128"
    title = "Maximum slowlog ring buffer entries (slowlog-max-len)"
    statement = "Upper bound on retained entries in server.slowlog; oldest entries are evicted on push."
}

ext.RedisConfig(ref.component("observability"), "watchdog_period") {
    config_name = "watchdog-period"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "0"
    title = "Software watchdog SIGALRM period in milliseconds (watchdog-period)"
    statement = "Arms ITIMER_REAL SIGALRM (clamped to >= 2 * 1000/hz when > 0) to log main-thread backtraces whenever serverCron stalls; 0 sets SIG_IGN."
}

ext.RedisConfig(ref.component("observability"), "crash_log_enabled") {
    config_name = "crash-log-enabled"
    mutable_flags = "protected"
    security_note = "Controls whether fatal signals emit stack traces, register dumps, and active client/server state to the server log file."
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "Enable signal crash report handler (crash-log-enabled)"
    statement = "Installs or removes sigsegvHandler for fatal signals (SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGABRT)."
}

ael.Invariant("signal_safe_crash_and_watchdog_reporting") {
    category = "safety"
    title = "Watchdog stays async-signal-safe and crash handler preserves core-dump termination"
    statement = "watchdogSignalHandler logs stalled main-thread backtraces exclusively via async-signal-safe serverLogFromHandler (with BIO workers masking SIGALRM); sigsegvHandler cancels BIO/IO threads before fast memory tests, never calls free() on potentially corrupt heap, unlinks pidfile, and re-raises the fatal signal with SIG_DFL."
    scope = [ref.component("observability"), ref.component("bio")]
    assumes = [ref.assumption("bio_sigalrm_masked_on_workers")]
}

ael.Invariant("slowlog_duplication_prevents_lazyfree_race") {
    category = "safety"
    title = "Slowlog duplicates non-shared argv strings to avoid async lazy-free races"
    statement = "slowlogCreateEntry copies non-shared argument robjs (truncating arguments > 128 bytes and capping argc at 32) instead of sharing refcounts with keyspace values so FLUSHALL ASYNC or UNLINK on BIO_LAZY_FREE cannot race with slowlog entries."
    scope = [ref.component("observability")]
}

ael.Invariant("debug_command_startup_safety_gate") {
    category = "security"
    title = "DEBUG diagnostics and fault injection require explicit startup opt-in"
    statement = "DEBUG carries CMD_PROTECTED and is blocked by processCommand unless immutable startup config enable-debug-command allows the client (yes or local), preventing unprivileged runtime fault injection (SEGFAULT, PANIC, SLEEP, MALLCTL, RELOAD)."
    scope = [ref.component("observability"), ref.component("server")]
    when = [ael.ConfigGate { config = ref.component("server").config("enable_debug_command"), any_of = ["no", "local"] }]
}

ext.RedisState(ref.component("observability"), "latency_time_series") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["empty", "collecting"]
    transitions = [
        ael.Transition {
            from = "empty"
            to = "collecting"
            via = [ref.component("observability").operation("record_latency_sample")]
            condition = "event exceeding latency-monitor-threshold allocated 160-slot ring in server.latency_events"
        }
        ael.Transition {
            from = "collecting"
            to = "empty"
            via = [ref.component("observability").operation("record_latency_sample")]
            condition = "LATENCY RESET deleted tracked event time series"
        }
    ]
    title = "Per-event latency spike ring buffers (server.latency_events)"
    statement = "Dictionary mapping event names to fixed 160-slot (LATENCY_TS_LEN) circular time series coalescing same-second spikes to their max and retaining all-time high."
}

ext.RedisState(ref.component("observability"), "slowlog_ring") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["empty", "recording", "capped"]
    transitions = [
        ael.Transition {
            from = "empty"
            to = "recording"
            via = [ref.component("observability").operation("push_slowlog_entry")]
            condition = "command duration >= slowlog-log-slower-than pushed duplicated-argv entry"
        }
        ael.Transition {
            from = "recording"
            to = "capped"
            via = [ref.component("observability").operation("push_slowlog_entry")]
            condition = "server.slowlog reached slowlog-max-len; tail entries evicted FIFO"
        }
        ael.Transition {
            from = "recording"
            to = "empty"
            via = [ref.component("observability").operation("push_slowlog_entry")]
            condition = "SLOWLOG RESET drained all entries"
        }
        ael.Transition {
            from = "capped"
            to = "empty"
            via = [ref.component("observability").operation("push_slowlog_entry")]
            condition = "SLOWLOG RESET drained all entries"
        }
    ]
    title = "Bounded slow command log (server.slowlog)"
    statement = "Doubly-linked ring buffer bounded by slowlog-max-len holding monotonically indexed command duration snapshots with duplicated argv strings."
    preserves = [ref.invariant("slowlog_duplication_prevents_lazyfree_race")]
}

ext.RedisOp(ref.component("observability"), "handle_crash_and_watchdog_signal") {
    exec_context = "signal_handler"
    async_signal_safe = True
    title = "Emit signal-safe watchdog traces and fatal crash diagnostics"
    statement = "watchdogSignalHandler logs stalled main-thread backtraces using async-signal-safe serverLogFromHandler; sigsegvHandler logs fault address/registers/backtrace/INFO/current client, cancels BIO and IO threads before running fast RAM memtest, unlinks pidfile, and re-raises with SIG_DFL."
    calls = [ref.component("bio").operation("kill_threads")]
    effects = ["io"]
    preserves = [ref.invariant("signal_safe_crash_and_watchdog_reporting")]
}

ext.RedisOp(ref.component("observability"), "record_latency_sample") {
    exec_context = "main_thread"
    title = "Record latency spikes and render LATENCY DOCTOR / sparkline diagnostics"
    statement = "Appends latency spikes to per-event 160-slot ring buffers (coalescing same-second peaks) and serves LATENCY LATEST, HISTORY, GRAPH, DOCTOR (with THP/fork/AOF heuristics), HISTOGRAM, and RESET."
    reads = [ref.component("observability").state("latency_time_series")]
    writes = [ref.component("observability").state("latency_time_series")]
    effects = { has = ["allocates"], forbids = ["blocking", "io"] }
}

ext.RedisOp(ref.component("observability"), "push_slowlog_entry") {
    exec_context = "main_thread"
    title = "Record slow commands with duplicated argv and serve SLOWLOG queries"
    statement = "Pushes commands meeting slowlog-log-slower-than with duplicated/truncated argv copies (isolated from keyspace lazy-free), trims to slowlog-max-len, and serves SLOWLOG GET/LEN/RESET."
    reads = [ref.component("observability").state("slowlog_ring")]
    writes = [ref.component("observability").state("slowlog_ring")]
    effects = { has = ["allocates"], forbids = ["blocking", "io"] }
    preserves = [ref.invariant("slowlog_duplication_prevents_lazyfree_race")]
}

ext.RedisOp(ref.component("observability"), "execute_debug_diagnostics") {
    exec_context = "main_thread"
    title = "Execute startup-gated DEBUG inspection, digest, reload, and fault injection"
    statement = "Serves operator/test diagnostics (DIGEST, DIGEST-VALUE, OBJECT, HTSTATS, RELOAD, LOADAOF, MALLCTL, SEGFAULT, PANIC, SLEEP) gated behind CMD_PROTECTED and enable-debug-command."
    effects = ["io", "blocking", "allocates"]
    pre = ["Caller passed processCommand CMD_PROTECTED gate (enable-debug-command allows client)."]
    preserves = [ref.invariant("debug_command_startup_safety_gate")]
}

ael.Flow("crash_report_teardown_flow") {
    mode = "pipeline"
    trigger = ref.component("observability").operation("handle_crash_and_watchdog_signal")
    title = "Fatal signal crash reporting and thread-quiesced memory check"
    statement = "On fatal signal, logs registers, backtrace, INFO, and current client, cancels BIO/IO worker threads to run a safe fast RAM check, unlinks pidfile, and re-raises the signal with SIG_DFL for core dump generation."
    steps = [
        ael.Step(ref.component("observability").operation("handle_crash_and_watchdog_signal")) {
            action = "Log signal context, backtrace, registers, server INFO, and current client without freeing corrupt heap."
        }
        ael.Step(ref.component("bio").operation("kill_threads")) {
            action = "Cancel and join BIO worker threads prior to anonymous-map fast memory check."
        }
    ]
    preserves = [ref.invariant("signal_safe_crash_and_watchdog_reporting")]
}

ael.Decision("duplicate_slowlog_string_args") {
    title = "Duplicate non-shared command argument objects when creating slowlog entries"
    statement = "slowlogCreateEntry calls dupStringObject (truncating beyond 128 bytes) for non-OBJ_SHARED_REFCOUNT arguments instead of incrementing refcount on the original robj."
    rationale = "Command argument objects may be inserted directly into the keyspace; sharing refcounts across slowlog and server.db would create concurrent refcount/deallocation races with BIO_LAZY_FREE (FLUSHALL ASYNC / UNLINK)."
    motivated_by = [ref.invariant("slowlog_duplication_prevents_lazyfree_race")]
    governs = [ref.component("observability").operation("push_slowlog_entry")]
    rejected_alternatives = {
        incr_refcount_on_argv = "Sharing robj pointers with keyspace entries causes data races when BIO_LAZY_FREE frees keys on a background thread."
    }
}

impl.Bind(ref.component("observability")) {
    owns = [
        impl.glob("src/latency.*")
        impl.glob("src/slowlog.*")
        impl.glob("src/sparkline.*")
        impl.glob("src/debug.c")
        impl.glob("src/lolwut*")
    ]
}

impl.Bind(ref.component("observability").operation("handle_crash_and_watchdog_signal")) {
    code = [
        impl.symbol("sigsegvHandler", file = "src/debug.c")
        impl.symbol("watchdogSignalHandler", file = "src/debug.c")
    ]
    verified_by = [
        impl.file("tests/integration/logging.tcl", purpose = "Tests watchdog-period SIGALRM backtrace logging and SIGABRT/DEBUG SEGFAULT crash reports.")
    ]
}

impl.Bind(ref.component("observability").operation("record_latency_sample")) {
    code = [
        impl.symbol("latencyAddSample", file = "src/latency.c")
        impl.symbol("createLatencyReport", file = "src/latency.c")
    ]
    verified_by = [
        impl.file("tests/unit/latency-monitor.tcl", purpose = "Tests latency-monitor-threshold spike sampling, LATEST/HISTORY/GRAPH/DOCTOR/RESET.")
    ]
}

impl.Bind(ref.component("observability").operation("push_slowlog_entry")) {
    code = [impl.symbol("slowlogPushEntryIfNeeded", file = "src/slowlog.c")]
    verified_by = [
        impl.file("tests/unit/slowlog.tcl", purpose = "Tests slowlog threshold, max-len trimming, arg truncation/duplication, and SLOWLOG GET/LEN/RESET.")
    ]
}

impl.Bind(ref.component("observability").operation("execute_debug_diagnostics")) {
    code = [impl.symbol("debugCommand", file = "src/debug.c")]
    verified_by = [
        impl.file("tests/unit/introspection.tcl", purpose = "Verifies enable-debug-command=no/local blocks unauthorized DEBUG execution.")
        impl.file("tests/unit/info.tcl", purpose = "Exercises INFO sections, commandstats, and server observability output.")
    ]
}

impl.Bind(ref.invariant("signal_safe_crash_and_watchdog_reporting")) {
    verified_by = [
        impl.file("tests/integration/logging.tcl", purpose = "Verifies watchdog SIGALRM stack traces and SIGABRT/DEBUG SEGFAULT crash reports.")
    ]
}

impl.Bind(ref.invariant("slowlog_duplication_prevents_lazyfree_race")) {
    verified_by = [
        impl.file("tests/unit/slowlog.tcl", purpose = "Tests slowlog argument capture, truncation, and isolation.")
        impl.file("tests/unit/lazyfree.tcl", purpose = "Exercises asynchronous FLUSHALL ASYNC / UNLINK lazy reclamation.")
    ]
}

impl.Bind(ref.invariant("debug_command_startup_safety_gate")) {
    verified_by = [
        impl.file("tests/unit/introspection.tcl", purpose = "Verifies enable-debug-command=no and local restrict DEBUG access.")
    ]
}
