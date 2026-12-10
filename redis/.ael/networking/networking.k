import ael
import ael.impl
import ael.ref
import ext

ael.Component("networking") {
    runtime = "in_process_c_module_with_io_threads"
    title = "Client networking, RESP/TLS transport, I/O threads, blocking, and tracking (networking)"
    statement = "Manages client connections, pluggable TCP/Unix/OpenSSL TLS transports, RESP2/RESP3 parsing, threaded socket I/O fan-out, client output/query buffer limits, structured call replies, blocking client timeout wheels, and client-side caching invalidation."
    implements = [ref.interface("resp_client_protocol"), ref.interface("tls_client_transport")]
    satisfies = [ref.requirement("high_throughput_resp_networking_and_tls")]
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("acl_enforced_before_command_execution")
        ref.invariant("maxmemory_and_client_buffer_bounds_enforced")
        ref.invariant("io_threads_fanout_barrier_and_replica_pinning")
        ref.invariant("client_pause_most_restrictive_and_replica_exempt")
        ref.invariant("client_buffer_limits_and_eviction_bound_memory")
        ref.invariant("blocked_client_timeout_and_tracking_invalidation")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Dispatches parsed commands to processCommand and coordinates global client lists and config via server.h."
        }
        ael.Use(ref.component("ae")) {
            via = [ref.interface("ae_event_loop_api")]
            purpose = "Installs and removes socket/TLS file readiness handlers on the main event loop after threaded I/O barriers."
        }
        ael.Use(ref.component("acl")) {
            purpose = "Authenticates credentials during HELLO AUTH <user> <pass> protocol negotiation via ACLAuthenticateUser."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Uses atomicvar.h for io_threads barriers and monotonic.h for blocked-client timeout accounting."
        }
        ael.Use(ref.component("containers")) {
            purpose = "Manages TLS pending lists, client buffers, timeout radix trees, and tracking tables using adlist.h and rax.h."
        }
        ael.Use(ref.component("cluster")) {
            purpose = "Checks cluster slot ownership and paused/redirected client state via cluster.h."
        }
        ael.Use(ref.component("scripting")) {
            purpose = "Honors active script/function execution state when deferring client reads, replies, or unblocking via script.h."
        }
        ael.Use(ref.component("observability")) {
            purpose = "Records blocking-command latency and slowlog samples on unblock via latency.h and slowlog.h."
        }
        ael.Use(ref.component("dep_openssl")) {
            purpose = "Implements optional OpenSSL TLS connection handshakes, certificate validation, and encrypted socket I/O in tls.c."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Server networking never depends on standalone client CLI binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Server networking never depends on offline utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Server networking never depends on external sample modules."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Generic client transport and RESP parsing remain independent of Sentinel HA orchestration."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Client networking never invokes offline RDB verification."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Client networking never invokes offline AOF repair."
        }
    ]
}

ext.WireFormat("resp_client_protocol") {
    protocol_version = "RESP2 / RESP3 (per-connection upgrade via HELLO 2|3)"
    framing = "resp"
    auth_boundary = "Connections start in RESP2 and may only invoke CMD_NO_AUTH commands until authenticated; HELLO requires prior auth or inline HELLO AUTH <user> <pass>; HTTP POST/Host: requests abort immediately."
    compatibility = "Backward-compatible RESP2 default accepting multibulk and inline commands; RESP3 opt-in per connection enables out-of-band push frames (tracking invalidations) and typed maps/sets."
    title = "Redis RESP2/RESP3 client wire protocol"
    statement = "Length-prefixed multibulk and inline request framing paired with versioned RESP2/RESP3 typed replies and RESP3 push invalidations."
    preserves = [ref.invariant("acl_enforced_before_command_execution")]
}

ext.WireFormat("tls_client_transport") {
    protocol_version = "OpenSSL TLS 1.2 / TLS 1.3 (tls-protocols)"
    framing = "tls_stream"
    auth_boundary = "Optional mutual TLS client certificate verification governed by tls-auth-clients (yes|no|optional) completes in connTLSAccept before RESP parsing; SSL contexts remain strictly parent-process owned."
    compatibility = "Implements the connectionType vtable (CT_TLS alongside CT_Socket) so upper RESP I/O and event dispatch stay transport-agnostic."
    title = "OpenSSL TLS encrypted client transport"
    statement = "Non-blocking OpenSSL transport handling WANT_READ/WANT_WRITE event remapping, pending SSL buffer draining in beforeSleep, and mutual TLS peer authentication."
}

ext.RedisConfig(ref.component("networking"), "io_threads") {
    config_name = "io-threads"
    mutable_flags = "immutable"
    set_at = "boot"
    default = "1"
    title = "Threaded socket I/O worker count (io-threads)"
    statement = "Total I/O thread count (1..128, thread 0 is main thread); immutable after initThreadedIO spawns worker pthreads at boot."
}

ext.RedisConfig(ref.component("networking"), "io_threads_do_reads") {
    config_name = "io-threads-do-reads"
    mutable_flags = "immutable"
    set_at = "boot"
    values = ["no", "yes"]
    default = "no"
    title = "Enable threaded client read/parse fan-out (io-threads-do-reads)"
    statement = "When yes with io-threads > 1, postpones normal client socket reads and first-command RESP parsing to io_threads workers before main-thread execution."
}

ext.RedisConfig(ref.component("networking"), "maxmemory_clients") {
    config_name = "maxmemory-clients"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    default = "0"
    title = "Aggregate client memory eviction cap (maxmemory-clients)"
    statement = "Maximum combined memory (absolute bytes or negative % of maxmemory, floored at 128 KiB) for normal and pubsub clients before evictClients disconnects largest clients first."
}

ext.RedisConfig(ref.component("networking"), "client_output_buffer_limit") {
    config_name = "client-output-buffer-limit"
    mutable_flags = "dynamic"
    set_at = "dynamic"
    title = "Per-class output buffer hard and soft limits (client-output-buffer-limit)"
    statement = "Configures hard byte cap and sustained soft byte/seconds cap per client class (normal, replica, pubsub); replica hard limit is floored at repl-backlog-size."
}

ext.RedisConfig(ref.component("networking"), "tls_auth_clients") {
    config_name = "tls-auth-clients"
    mutable_flags = "protected"
    security_note = "Setting tls-auth-clients to no or optional relaxes mutual TLS client certificate enforcement and expands the network trust boundary."
    set_at = "dynamic"
    values = ["yes", "no", "optional"]
    default = "yes"
    title = "Mutual TLS client certificate requirement (tls-auth-clients)"
    statement = "Controls whether incoming TLS connections must present a valid client certificate signed by the configured CA."
}

ael.Invariant("io_threads_fanout_barrier_and_replica_pinning") {
    category = "safety"
    title = "io_threads execute strictly inside fan-out barriers and pin replicas to thread 0"
    statement = "IOThreadMain workers process io_threads_list[1..N-1] solely while main thread spins on atomic io_threads_pending[j] == 0, never run commands (read path stops after setting CLIENT_PENDING_COMMAND), never mutate ae file events (handler_installed=0), and pin every CLIENT_TYPE_SLAVE to io_threads_list[0] because replicas share the global replication buffer."
    scope = [ref.component("networking"), ref.component("server")]
}

ael.Invariant("client_pause_most_restrictive_and_replica_exempt") {
    category = "consistency"
    title = "Multi-purpose client pause aggregates conservatively and exempts replicas"
    statement = "updateClientPauseTypeAndEndTime aggregates all active pause purposes to the most restrictive type (ALL > WRITE > OFF) and furthest matching end time; CLIENT_SLAVE connections bypass pause blocking (while denied keyspace reads/writes), and any restriction relaxation unblocks server.paused_clients immediately."
    scope = [ref.component("networking"), ref.component("server")]
}

ael.Invariant("client_buffer_limits_and_eviction_bound_memory") {
    category = "safety"
    title = "Querybuf, obuf soft/hard caps, and client eviction bound client memory"
    statement = "Non-master clients exceeding client-query-buffer-limit close ASAP; checkClientOutputBufferLimits enforces hard and sustained soft caps (flooring replica hard caps at repl-backlog-size); evictClients disconnects normal/pubsub clients from highest memory-usage buckets downward until below maxmemory-clients (floored at 128 KiB)."
    scope = [ref.component("networking"), ref.component("server")]
}

ael.Invariant("blocked_client_timeout_and_tracking_invalidation") {
    category = "consistency"
    title = "Blocked timeout wheel fires in beforeSleep and self-invalidations never interleave replies"
    statement = "Timed blocked clients are ordered in the big-endian (timeout_ms || client*) clients_timeout_table radix tree and expired in beforeSleep, queuing unblocked clients for querybuf reprocessing; trackingInvalidateKey defers notifications for server.current_client into tracking_pending_keys until afterCommand so push frames never split a command or transaction reply."
    scope = [ref.component("networking"), ref.component("server")]
}

ext.RedisState(ref.component("networking"), "io_threads_pool") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "pool"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    phases = ["stopped", "idle", "reading", "writing"]
    transitions = [
        ael.Transition {
            from = "stopped"
            to = "idle"
            via = [ref.component("networking").operation("threaded_io_writes")]
            condition = "pending writes >= io_threads_num * 2; startThreadedIO unlocks worker mutexes"
        }
        ael.Transition {
            from = "idle"
            to = "reading"
            via = [ref.component("networking").operation("threaded_io_reads")]
            condition = "io_threads_op=IO_THREADS_OP_READ and setIOPendingCount(j, count) wakes workers"
        }
        ael.Transition {
            from = "reading"
            to = "idle"
            via = [ref.component("networking").operation("threaded_io_reads")]
            condition = "all workers drop pending count to 0 and main thread sets IO_THREADS_OP_IDLE"
        }
        ael.Transition {
            from = "idle"
            to = "writing"
            via = [ref.component("networking").operation("threaded_io_writes")]
            condition = "io_threads_op=IO_THREADS_OP_WRITE with replicas pinned to list[0]"
        }
        ael.Transition {
            from = "writing"
            to = "idle"
            via = [ref.component("networking").operation("threaded_io_writes")]
            condition = "all workers drop pending count to 0 and main thread installs residual ae write handlers"
        }
        ael.Transition {
            from = "idle"
            to = "stopped"
            via = [ref.component("networking").operation("threaded_io_writes")]
            condition = "stopThreadedIOIfNeeded sees pending < io_threads_num * 2, drains reads, and locks worker mutexes"
        }
    ]
    title = "Threaded socket I/O worker pool (io_threads_list, io_threads_pending)"
    statement = "Per-thread client slices, mutex park locks, and atomic pending counters synchronizing fan-out/fan-in socket I/O."
    preserves = [ref.invariant("io_threads_fanout_barrier_and_replica_pinning")]
}

ext.RedisState(ref.component("networking"), "client_pause_state") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["off", "pause_write", "pause_all"]
    transitions = [
        ael.Transition {
            from = "off"
            to = "pause_write"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "pauseClients activated CLIENT_PAUSE_WRITE (e.g., SHUTDOWN, FAILOVER, or CLIENT PAUSE WRITE)"
        }
        ael.Transition {
            from = "off"
            to = "pause_all"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "pauseClients activated CLIENT_PAUSE_ALL"
        }
        ael.Transition {
            from = "pause_write"
            to = "pause_all"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "more restrictive CLIENT_PAUSE_ALL purpose added concurrently"
        }
        ael.Transition {
            from = "pause_all"
            to = "pause_write"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "ALL pause expired/unpaused while a WRITE pause remains; paused_clients unblocked to recheck"
        }
        ael.Transition {
            from = "pause_write"
            to = "off"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "all pause purposes expired or unpaused; server.paused_clients unblocked"
        }
        ael.Transition {
            from = "pause_all"
            to = "off"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "all pause purposes expired or unpaused; server.paused_clients unblocked"
        }
    ]
    title = "Aggregated client pause state (server.client_pause_per_purpose)"
    statement = "Tracks per-purpose pause deadlines and effective global client_pause_type controlling BLOCKED_PAUSE gating."
    preserves = [ref.invariant("client_pause_most_restrictive_and_replica_exempt")]
}

ext.RedisState(ref.component("networking"), "client_buffers_and_buckets") {
    memory_accounting = "client_buffer"
    cow_impact = "high_write_amplification"
    fork_isolation_note = "Client querybuf and reply buffers churn on every network read/write; enforcing querybuf caps, obuf soft/hard limits, and maxmemory-clients buckets bounds copy-on-write page amplification during active RDB/AOF fork children."
    form = "pool"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["normal", "soft_limit_exceeded", "closing_async"]
    transitions = [
        ael.Transition {
            from = "normal"
            to = "soft_limit_exceeded"
            via = [ref.component("networking").operation("enforce_buffer_limits")]
            condition = "output buffer crossed soft_limit_bytes; obuf_soft_limit_reached_time latched"
        }
        ael.Transition {
            from = "soft_limit_exceeded"
            to = "normal"
            via = [ref.component("networking").operation("enforce_buffer_limits")]
            condition = "output buffer drained below soft_limit_bytes; timer reset to 0"
        }
        ael.Transition {
            from = "soft_limit_exceeded"
            to = "closing_async"
            via = [ref.component("networking").operation("enforce_buffer_limits")]
            condition = "elapsed time exceeded soft_limit_seconds; freeClientAsync/freeClient triggered"
        }
        ael.Transition {
            from = "normal"
            to = "closing_async"
            via = [ref.component("networking").operation("enforce_buffer_limits"), ref.component("networking").operation("threaded_io_reads")]
            condition = "hard obuf limit, client-query-buffer-limit, or maxmemory-clients bucket eviction triggered close"
        }
    ]
    title = "Client query/output buffers and memory-usage eviction buckets"
    statement = "Per-client input/reply buffers grouped into logarithmic server.client_mem_usage_buckets for O(1) largest-first eviction."
    preserves = [ref.invariant("client_buffer_limits_and_eviction_bound_memory")]
}

ext.RedisState(ref.component("networking"), "blocked_timeout_wheel") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["unblocked", "blocked", "queued_unblocked"]
    transitions = [
        ael.Transition {
            from = "unblocked"
            to = "blocked"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "blockClient set CLIENT_BLOCKED and inserted non-zero timeout into clients_timeout_table rax"
        }
        ael.Transition {
            from = "blocked"
            to = "queued_unblocked"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "data arrived, pause ended, or handleBlockedClientsTimeout expired; client added to unblocked_clients"
        }
        ael.Transition {
            from = "queued_unblocked"
            to = "unblocked"
            via = [ref.component("networking").operation("manage_blocked_and_paused_clients")]
            condition = "processUnblockedClients executed pending command and drained accumulated querybuf"
        }
    ]
    title = "Blocked client timeout radix tree and unblocked queue (clients_timeout_table)"
    statement = "Sorted big-endian (timeout_ms || client*) radix index and server.unblocked_clients reprocessing queue."
    preserves = [ref.invariant("blocked_client_timeout_and_tracking_invalidation")]
}

ext.RedisState(ref.component("networking"), "tracking_table") {
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["empty", "tracking", "invalidating"]
    transitions = [
        ael.Transition {
            from = "empty"
            to = "tracking"
            via = [ref.component("networking").operation("track_client_keys")]
            condition = "trackingRememberKeys recorded read keys in TrackingTable (or BCAST PrefixTable)"
        }
        ael.Transition {
            from = "tracking"
            to = "invalidating"
            via = [ref.component("networking").operation("track_client_keys")]
            condition = "key mutation or eviction triggered trackingInvalidateKey (deferring self-client to tracking_pending_keys)"
        }
        ael.Transition {
            from = "invalidating"
            to = "tracking"
            via = [ref.component("networking").operation("track_client_keys")]
            condition = "invalidation sent and invalidated key entry removed while other tracked keys remain"
        }
        ael.Transition {
            from = "invalidating"
            to = "empty"
            via = [ref.component("networking").operation("track_client_keys")]
            condition = "flush or final key invalidation emptied TrackingTable"
        }
    ]
    title = "Client-side caching invalidation tables (TrackingTable, PrefixTable)"
    statement = "Radix maps from keys/prefixes to tracking client IDs plus server.tracking_pending_keys deferral list for self-invalidations."
    preserves = [ref.invariant("blocked_client_timeout_and_tracking_invalidation")]
}

ext.RedisOp(ref.component("networking"), "threaded_io_reads") {
    interface = ref.interface("resp_client_protocol")
    exec_context = "io_worker"
    handoff_from = "main_thread"
    handoff_to = "main_thread"
    handoff_channel = "io_threads_list[1..N-1] + atomic io_threads_pending[j] barrier + CLIENT_PENDING_COMMAND flag"
    title = "Read and parse client RESP buffers across io_threads barrier"
    statement = "Fans out postponed non-master/non-replica/non-blocked clients to IOThreadMain workers to execute socket reads, enforce client-query-buffer-limit, and parse the first RESP command (stopping at CLIENT_PENDING_COMMAND); after fan-in barrier, main thread updates memory buckets and executes commands sequentially."
    calls = [ref.component("server").operation("process_command")]
    reads = [ref.component("networking").state("io_threads_pool")]
    writes = [ref.component("networking").state("io_threads_pool"), ref.component("networking").state("client_buffers_and_buckets")]
    effects = ["io", "allocates"]
    errors = {
        QueryBufExceeded = "Non-master client exceeding client-query-buffer-limit is flagged freeClientAsync(c)."
        ReadOrProtocolError = "EOF, transport error, or invalid RESP framing flags freeClientAsync(c) and aborts remaining querybuf."
    }
    preserves = [
        ref.invariant("io_threads_fanout_barrier_and_replica_pinning")
        ref.invariant("command_execution_serialized_on_main_thread")
    ]
}

ext.RedisOp(ref.component("networking"), "threaded_io_writes") {
    interface = ref.interface("resp_client_protocol")
    exec_context = "io_worker"
    handoff_from = "main_thread"
    handoff_to = "main_thread"
    handoff_channel = "io_threads_list[1..N-1] (CLIENT_TYPE_SLAVE pinned to main thread list[0]) + atomic io_threads_pending[j] barrier"
    title = "Flush pending client reply buffers across io_threads with replica pinning"
    statement = "Partitions clients_pending_write across worker threads while pinning all replicas to io_threads_list[0], runs writeToClient(c, 0) in parallel up to NET_MAX_WRITES_PER_EVENT (exempting replicas and over-maxmemory), and after barrier updates memory buckets and installs ae write handlers on the main thread."
    calls = [ref.component("ae").operation("manage_file_events")]
    reads = [ref.component("networking").state("io_threads_pool")]
    writes = [ref.component("networking").state("io_threads_pool"), ref.component("networking").state("client_buffers_and_buckets")]
    effects = ["io"]
    errors = {
        WriteError = "Closed or errored transport flags freeClientAsync(c) without mutating ae event state inside workers."
    }
    preserves = [ref.invariant("io_threads_fanout_barrier_and_replica_pinning")]
}

ext.RedisOp(ref.component("networking"), "negotiate_tls_and_resp") {
    interface = ref.interface("tls_client_transport")
    exec_context = "main_thread"
    title = "Perform non-blocking TLS handshake/I/O and HELLO RESP2/RESP3 negotiation"
    statement = "Executes OpenSSL SSL_accept/SSL_read/SSL_write with WANT_READ/WANT_WRITE event remapping and mutual TLS peer verification, and processes HELLO [2|3] [AUTH <user> <pass>] [SETNAME <name>] with credential redaction and auth enforcement."
    calls = [ref.component("acl").operation("authenticate_user")]
    effects = ["io", "allocates"]
    errors = {
        TLSHandshakeOrIOError = "Transitions connection to CONN_STATE_ERROR/CLOSED on SSL verification or transport failure."
        NoProtoOrNoAuth = "HELLO rejects unsupported versions (-NOPROTO), bad credentials (-WRONGPASS), or unauthenticated upgrades (-NOAUTH)."
    }
    preserves = [ref.invariant("acl_enforced_before_command_execution")]
}

ext.RedisOp(ref.component("networking"), "enforce_buffer_limits") {
    exec_context = "main_thread"
    title = "Enforce output buffer soft/hard limits and maxmemory-clients eviction"
    statement = "Evaluates per-class hard and sustained soft output-buffer limits (flooring replica hard limits at repl-backlog-size) and disconnects largest normal/pubsub clients from highest client_mem_usage_buckets down until aggregate memory drops below maxmemory-clients."
    reads = [ref.component("networking").state("client_buffers_and_buckets")]
    writes = [ref.component("networking").state("client_buffers_and_buckets")]
    effects = ["allocates"]
    preserves = [
        ref.invariant("client_buffer_limits_and_eviction_bound_memory")
        ref.invariant("maxmemory_and_client_buffer_bounds_enforced")
    ]
}

ext.RedisOp(ref.component("networking"), "manage_blocked_and_paused_clients") {
    exec_context = "main_thread"
    title = "Manage blocked client timeout wheel, unblocking, and client pause state machine"
    statement = "Blocks clients on keys/WAIT/modules/CLIENT PAUSE, indexes non-zero deadlines in clients_timeout_table, expires timed-out clients and reprocesses server.unblocked_clients in beforeSleep (updating slowlog/latency stats on unblock), and aggregates multi-purpose pause deadlines."
    calls = [
        ref.component("observability").operation("record_latency_sample")
        ref.component("observability").operation("push_slowlog_entry")
    ]
    reads = [ref.component("networking").state("blocked_timeout_wheel"), ref.component("networking").state("client_pause_state")]
    writes = [ref.component("networking").state("blocked_timeout_wheel"), ref.component("networking").state("client_pause_state")]
    effects = ["allocates"]
    pre = ["CLIENT_MASTER is never blocked except for BLOCKED_MODULE or BLOCKED_PAUSE."]
    preserves = [
        ref.invariant("client_pause_most_restrictive_and_replica_exempt")
        ref.invariant("blocked_client_timeout_and_tracking_invalidation")
    ]
}

ext.RedisOp(ref.component("networking"), "track_client_keys") {
    interface = ref.interface("resp_client_protocol")
    exec_context = "main_thread"
    title = "Record client-side caching reads and dispatch deferred/BCAST invalidations"
    statement = "Records read-command keys into TrackingTable (honoring OPTIN/OPTOUT/NOLOOP), delivers RESP3 push or redirected RESP2 __redis__:invalidate messages on mutation/eviction/flush, defers self-client invalidations until afterCommand, and bounds tracking table slots."
    reads = [ref.component("networking").state("tracking_table")]
    writes = [ref.component("networking").state("tracking_table")]
    effects = { has = ["allocates"], forbids = ["blocking", "io"] }
    preserves = [ref.invariant("blocked_client_timeout_and_tracking_invalidation")]
}

ael.Flow("threaded_io_tick_flow") {
    mode = "pipeline"
    trigger = ref.component("networking").operation("threaded_io_reads")
    title = "Threaded socket read fan-out, main-thread execution, and write fan-out"
    statement = "Workers read and parse client buffers in parallel, main thread executes commands sequentially without locks, and workers flush serialized replies in parallel (with replicas pinned to thread 0)."
    steps = [
        ael.Step(ref.component("networking").operation("threaded_io_reads")) {
            action = "Fan out postponed reads across io_threads_list[1..N-1], join barrier, and dispatch parsed commands on main thread."
        }
        ael.Step(ref.component("networking").operation("threaded_io_writes")) {
            action = "Pin replicas to list[0], fan out pending writes across workers, join barrier, and install residual ae write handlers."
        }
    ]
    preserves = [
        ref.invariant("io_threads_fanout_barrier_and_replica_pinning")
        ref.invariant("command_execution_serialized_on_main_thread")
    ]
}

ael.Decision("pin_replicas_to_main_io_thread") {
    title = "Pin all replica output flushes to io_threads_list[0] (main thread)"
    statement = "handleClientsWithPendingWritesUsingThreads routes every CLIENT_TYPE_SLAVE client to io_threads_list[0] instead of worker threads 1..N-1."
    rationale = "All online replicas share reference-counted blocks in the global replication backlog buffer; writing replica sockets concurrently from multiple worker threads would race on shared backlog block refcounts and trim cursors."
    motivated_by = [ref.constraint("io_threads_no_keyspace_mutation")]
    governs = [ref.component("networking").operation("threaded_io_writes")]
    rejected_alternatives = {
        lock_global_repl_buffer = "Adding mutex locking around shared replication buffer reads would serialize worker threads and add hot-path contention."
    }
}

impl.Bind(ref.component("networking")) {
    owns = [
        impl.glob("src/networking.c")
        impl.glob("src/connection.*")
        impl.glob("src/connhelpers.h")
        impl.glob("src/tls.c")
        impl.glob("src/syncio.c")
        impl.glob("src/resp_parser.*")
        impl.glob("src/call_reply.*")
        impl.glob("src/blocked.c")
        impl.glob("src/timeout.c")
        impl.glob("src/tracking.c")
    ]
}

impl.Bind(ref.interface("resp_client_protocol")) {
    code = [
        impl.symbol("processInputBuffer", file = "src/networking.c")
        impl.symbol("parseReply", file = "src/resp_parser.c")
    ]
    verified_by = [impl.file("tests/unit/protocol.tcl", purpose = "Tests RESP2/RESP3 multibulk, inline framing, and protocol error handling.")]
}

impl.Bind(ref.interface("tls_client_transport")) {
    code = [impl.symbol("connTLSGetType", file = "src/tls.c")]
    verified_by = [impl.file("tests/unit/tls.tcl", purpose = "Tests TLS handshakes, client auth modes, and encrypted command transport.")]
}

impl.Bind(ref.component("networking").operation("threaded_io_reads")) {
    code = [
        impl.symbol("handleClientsWithPendingReadsUsingThreads", file = "src/networking.c")
        impl.symbol("IOThreadMain", file = "src/networking.c")
    ]
    verified_by = [
        impl.file("tests/unit/networking.tcl", purpose = "Exercises io-threads read/write handling and client lifecycle.")
        impl.file("tests/unit/querybuf.tcl", purpose = "Tests client-query-buffer-limit enforcement on large input streams.")
    ]
}

impl.Bind(ref.component("networking").operation("threaded_io_writes")) {
    code = [impl.symbol("handleClientsWithPendingWritesUsingThreads", file = "src/networking.c")]
    verified_by = [
        impl.file("tests/unit/networking.tcl", purpose = "Tests threaded reply flushing and write-handler installation.")
    ]
}

impl.Bind(ref.component("networking").operation("negotiate_tls_and_resp")) {
    code = [
        impl.symbol("connTLSAccept", file = "src/tls.c")
        impl.symbol("helloCommand", file = "src/networking.c")
    ]
    verified_by = [
        impl.file("tests/unit/tls.tcl", purpose = "Tests OpenSSL TLS connection setup, certificate validation, and encrypted I/O.")
        impl.file("tests/unit/protocol.tcl", purpose = "Tests HELLO RESP2/RESP3 negotiation and AUTH enforcement.")
    ]
}

impl.Bind(ref.component("networking").operation("enforce_buffer_limits")) {
    code = [
        impl.symbol("checkClientOutputBufferLimits", file = "src/networking.c")
        impl.symbol("evictClients", file = "src/networking.c")
    ]
    verified_by = [
        impl.file("tests/unit/obuf-limits.tcl", purpose = "Tests hard and soft output buffer disconnection caps across client classes.")
        impl.file("tests/unit/client-eviction.tcl", purpose = "Tests maxmemory-clients largest-bucket-first eviction.")
    ]
}

impl.Bind(ref.component("networking").operation("manage_blocked_and_paused_clients")) {
    code = [
        impl.symbol("blockClient", file = "src/blocked.c")
        impl.symbol("handleBlockedClientsTimeout", file = "src/timeout.c")
        impl.symbol("pauseClients", file = "src/networking.c")
    ]
    verified_by = [
        impl.file("tests/unit/pause.tcl", purpose = "Tests CLIENT PAUSE WRITE/ALL aggregation, replica exemption, and unblocking.")
        impl.file("tests/unit/type/list.tcl", purpose = "Tests BLPOP/BRPOP blocking client timeout wheel expiration and reprocessing.")
    ]
}

impl.Bind(ref.component("networking").operation("track_client_keys")) {
    code = [
        impl.symbol("trackingRememberKeys", file = "src/tracking.c")
        impl.symbol("trackingInvalidateKey", file = "src/tracking.c")
    ]
    verified_by = [
        impl.file("tests/unit/tracking.tcl", purpose = "Tests client-side caching OPTIN/OPTOUT/BCAST/NOLOOP, redirection, and deferred invalidations.")
    ]
}

impl.Bind(ref.invariant("io_threads_fanout_barrier_and_replica_pinning")) {
    verified_by = [impl.file("tests/unit/networking.tcl", purpose = "Exercises threaded I/O barriers and serialized main-thread execution.")]
}

impl.Bind(ref.invariant("client_pause_most_restrictive_and_replica_exempt")) {
    verified_by = [impl.file("tests/unit/pause.tcl", purpose = "Tests concurrent pause modes, unpause transitions, and replica exemption.")]
}

impl.Bind(ref.invariant("client_buffer_limits_and_eviction_bound_memory")) {
    verified_by = [
        impl.file("tests/unit/querybuf.tcl", purpose = "Verifies querybuf hard limit disconnects oversized non-master clients.")
        impl.file("tests/unit/obuf-limits.tcl", purpose = "Verifies soft/hard client-output-buffer-limit enforcement.")
        impl.file("tests/unit/client-eviction.tcl", purpose = "Verifies maxmemory-clients eviction order and floor.")
    ]
}

impl.Bind(ref.invariant("blocked_client_timeout_and_tracking_invalidation")) {
    verified_by = [
        impl.file("tests/unit/type/list.tcl", purpose = "Verifies blocked client timeouts in clients_timeout_table.")
        impl.file("tests/unit/tracking.tcl", purpose = "Verifies non-interleaved RESP3/redirected tracking invalidations.")
    ]
}
