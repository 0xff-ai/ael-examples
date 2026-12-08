import ael
import ael.impl
import ael.ref
import ext

ael.Component("networking") {
    title = "Networking & I/O threads"
    runtime = "main_loop plus optional io_threads during synchronized fan-out read/write barriers"
    statement = "Owns client lifecycle, TCP/Unix/TLS connection vtables, RESP parsing, reply buffering, blocking, client pause, and client eviction."
    implements = [ref.interface("resp_protocol")]
    uses = [
        ael.Use(ref.component("event_loop")) { purpose = "Registers read/write handlers (with AE_BARRIER for appendfsync always)." }
        ael.Use(ref.component("server")) { purpose = "Hands complete commands to processCommand and reads global limits." }
        ael.Use(ref.component("libs")) { purpose = "sds query buffers, adlist reply blocks, and zmalloc accounting." }
        ael.Use(ref.component("replication")) { purpose = "Caches the master client on disconnect and detaches replicas from the replication buffer." }
    ]
    satisfies = [ref.requirement("resp_command_service")]
    preserves = [
        ref.invariant("main_thread_owns_dataset")
        ref.invariant("io_threads_no_keyspace_access")
        ref.invariant("aof_always_durable")
        ref.invariant("paused_dataset_is_static")
    ]
}

impl.Bind(ref.component("networking")) {
    owns = [
        impl.glob("src/networking.c", purpose = "Client lifecycle, RESP parsing, reply buffers, I/O-thread fan-out/fan-in barriers, client pause, and client eviction.")
        impl.glob("src/connection.*", purpose = "ConnectionType vtables abstracting TCP, Unix domain sockets, and TLS transports.")
        impl.glob("src/connhelpers.h", purpose = "Shared ConnectionType handler dispatch helpers.")
        impl.glob("src/tls.c", purpose = "OpenSSL TLS ConnectionType transport implementation.")
        impl.glob("src/timeout.c", purpose = "Radix-tree deadline management for blocked clients.")
        impl.glob("src/blocked.c", purpose = "Blocking-operation queues shared by lists, streams, WAIT, and modules.")
        impl.glob("src/call_reply.*", purpose = "Structured CallReply AST used by RM_Call and scripting.")
        impl.glob("src/resp_parser.*", purpose = "Incremental RESP2/RESP3 reply parser for scripts and modules.")
    ]
}

# --- Config ----------------------------------------------------------------

ext.RedisConfig(ref.component("networking"), "io_threads") {
    title = "io-threads"
    set_at = "boot"
    runtime_mutable = False
    values = ["1", "2-128"]
    default = "1"
    statement = "Number of I/O threads (including main_loop); 1 disables threaded I/O entirely."
}

impl.Bind(ref.component("networking").config("io_threads")) {
    code = [
        impl.symbol("startThreadedIO", file = "src/networking.c", purpose = "Wakes I/O worker threads lazily once pending writes justify fan-out.")
        impl.symbol("stopThreadedIOIfNeeded", file = "src/networking.c", purpose = "Parks I/O worker threads when pending writes drop below 2x thread count.")
    ]
}

ext.RedisConfig(ref.component("networking"), "io_threads_do_reads") {
    title = "io-threads-do-reads"
    set_at = "boot"
    runtime_mutable = False
    values = ["no", "yes"]
    default = "no"
    statement = "Allows I/O worker threads to read sockets and parse the first RESP command before handing execution back to main_loop."
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("networking"), "clients") {
    title = "Active client pool"
    form = "pool"
    persistence = "memory"
    access = "shared_write"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    statement = "server.clients list and per-client structs holding query buffers, parsed argv, reply buffers, flags, user, db, and blocking state."
    description = "During an I/O-thread fan-out each client belongs to one disjoint io_threads_list[i]; clients_pending_write and clients_pending_read are mutated exclusively on main_loop outside the barrier."
    preserves = [ref.invariant("main_thread_owns_dataset"), ref.invariant("io_threads_no_keyspace_access")]
}

ext.RedisState(ref.component("networking"), "client_pause") {
    title = "Client pause gate state"
    form = "model"
    persistence = "memory"
    access = "shared_read"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    phases = ["unpaused", "paused_write", "paused_all"]
    transitions = [
        ael.Transition { from = "unpaused", to = "paused_write", via = [ref.component("networking").operation("pause_clients")], condition = "CLIENT PAUSE WRITE, FAILOVER, or shutdown wait" }
        ael.Transition { from = "unpaused", to = "paused_all", via = [ref.component("networking").operation("pause_clients")], condition = "CLIENT PAUSE ALL" }
        ael.Transition { from = "paused_write", to = "unpaused", via = [ref.component("networking").operation("pause_clients")], condition = "timeout or CLIENT UNPAUSE for every purpose" }
        ael.Transition { from = "paused_all", to = "unpaused", via = [ref.component("networking").operation("pause_clients")], condition = "timeout or CLIENT UNPAUSE for every purpose" }
    ]
    statement = "Per-purpose pause deadlines and mode (write or all) blocking command execution for non-exempt clients."
    preserves = [ref.invariant("paused_dataset_is_static")]
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("networking"), "read_query") {
    title = "Read and parse client query"
    interface = ref.interface("resp_protocol")
    executor = "main_loop"
    statement = "Reads socket bytes into the client's query buffer, parses inline or multibulk RESP requests into argv, and dispatches commands."
    writes = [ref.component("networking").state("clients")]
    calls = [ref.component("server").operation("process_command"), ref.component("networking").operation("io_thread_read")]
    pre = ["Client socket is readable and not marked CLIENT_CLOSE_ASAP."]
    post = ["Complete commands are parsed into argv and dispatched on main_loop; partial frames remain buffered in c->querybuf."]
    errors = {
        ProtocolError = "Malformed multibulk/inline or bulk > proto-max-bulk-len: queues protocol error reply and sets CLIENT_CLOSE_AFTER_REPLY."
        QueryBufferLimit = "Non-master querybuf exceeds client-query-buffer-limit: client freed asynchronously."
    }
    effects = { has = ["io", "allocates"] }
    preserves = [ref.invariant("main_thread_owns_dataset")]
}

impl.Bind(ref.component("networking").operation("read_query")) {
    code = [
        impl.symbol("readQueryFromClient", file = "src/networking.c", purpose = "Socket read handler; defers eligible sockets to postponeClientRead() when io-threads-do-reads is active, else parses and dispatches inline.")
        impl.symbol("processInputBuffer", file = "src/networking.c", purpose = "Drives inline/multibulk parsing; when running on an I/O thread asserts io_threads_op == IO_THREADS_OP_READ and stops after flagging CLIENT_PENDING_COMMAND.")
        impl.symbol("processMultibulkBuffer", file = "src/networking.c", purpose = "Parses length-prefixed RESP multibulk requests into c->argv.")
        impl.symbol("processInlineBuffer", file = "src/networking.c", purpose = "Parses whitespace-delimited inline commands bounded by PROTO_INLINE_MAX_SIZE.")
    ]
    verified_by = [impl.file("tests/unit/protocol.tcl"), impl.file("tests/unit/querybuf.tcl")]
}

ext.RedisOp(ref.component("networking"), "io_thread_read") {
    title = "Threaded socket read fan-out"
    interface = ref.interface("resp_protocol")
    executor = "io_threads"
    handoff_from = "main_loop"
    statement = "Fans out deferred normal-client reads across io-threads to read sockets and parse the first command into argv without executing commands or touching keyspace."
    writes = [ref.component("networking").state("clients")]
    when = [
        ael.ConfigGate { config = ref.component("networking").config("io_threads"), any_of = ["2-128"] }
        ael.ConfigGate { config = ref.component("networking").config("io_threads_do_reads"), any_of = ["yes"] }
    ]
    pre = ["server.io_threads_active && server.io_threads_do_reads; main_loop distributes clients round-robin into disjoint io_threads_list[0..N-1]."]
    post = ["All worker threads reach getIOPendingCount() == 0 and io_threads_op returns to IO_THREADS_OP_IDLE before main_loop executes any parsed command."]
    errors = {
        ReadOrParseError = "Worker marks client CLIENT_CLOSE_ASAP or queues protocol error reply without calling freeClient() or mutating global registries; main_loop cleans up after fan-in."
    }
    effects = { has = ["io", "allocates"] }
    preserves = [ref.invariant("io_threads_no_keyspace_access"), ref.invariant("main_thread_owns_dataset")]
}

impl.Bind(ref.component("networking").operation("io_thread_read")) {
    code = [
        impl.symbol("handleClientsWithPendingReadsUsingThreads", file = "src/networking.c", purpose = "Synchronizes threaded socket read/parse fan-out and fan-in via atomic io_threads_pending barriers under IO_THREADS_OP_READ.")
        impl.symbol("postponeClientRead", file = "src/networking.c", purpose = "Defers normal readable clients to I/O threads while excluding CLIENT_MASTER, CLIENT_SLAVE, and CLIENT_BLOCKED.")
        impl.symbol("processPendingCommandsAndResetClient", file = "src/networking.c", purpose = "Executes parsed CLIENT_PENDING_COMMAND requests back on main_loop after the read fan-in barrier completes.")
    ]
    verified_by = [impl.file("tests/unit/networking.tcl"), impl.file("tests/unit/protocol.tcl")]
}

ext.RedisOp(ref.component("networking"), "write_replies") {
    title = "Write pending client replies"
    interface = ref.interface("resp_protocol")
    executor = "io_threads"
    handoff_from = "main_loop"
    commits = [
        ext.RedisCommit { kind = "reply", durability = "volatile" }
    ]
    statement = "Flushes queued replies to client sockets, fanning out non-replica clients across io-threads when active and installing write handlers for remaining bytes."
    writes = [ref.component("networking").state("clients")]
    pre = ["Invoked from beforeSleep() AFTER flushAppendOnlyFile(0) so appendfsync=always reaches media first."]
    post = ["Worker fan-in completes before main_loop updates client memory usage buckets and installs sendReplyToClient write handlers for leftover bytes."]
    errors = {
        SocketWriteError = "Failing write calls freeClientAsync(c) so main_loop frees the client safely after fan-in."
    }
    effects = { has = ["io"] }
    preserves = [ref.invariant("io_threads_no_keyspace_access"), ref.invariant("aof_always_durable")]
}

impl.Bind(ref.component("networking").operation("write_replies")) {
    code = [
        impl.symbol("handleClientsWithPendingWritesUsingThreads", file = "src/networking.c", purpose = "Fans out reply writes via atomic io_threads_pending barriers, pinning replicas to io_threads_list[0] on main_loop because they share the global replication buffer.")
        impl.symbol("handleClientsWithPendingWrites", file = "src/networking.c", purpose = "Single-threaded reply flush; installs sendReplyToClient with AE_BARRIER when appendonly=yes and appendfsync=always so replies never overtake beforeSleep fsync.")
        impl.symbol("writeToClient", file = "src/networking.c", purpose = "Writes buffered reply bytes to a client connection and calls freeClientAsync on socket error.")
        impl.symbol("IOThreadMain", file = "src/networking.c", purpose = "I/O worker loop spinning on io_threads_pending to run IO_THREADS_OP_READ or IO_THREADS_OP_WRITE without touching keyspace.")
    ]
    verified_by = [impl.file("tests/unit/networking.tcl")]
}

ext.RedisOp(ref.component("networking"), "enforce_output_limits") {
    title = "Output buffer limit enforcement"
    executor = "main_loop"
    statement = "Asynchronously disconnects clients whose output buffer exceeds the hard limit or remains above the soft limit past soft-limit seconds."
    reads = [ref.component("networking").state("clients")]
    writes = [ref.component("networking").state("clients")]
    pre = ["Client reply memory changed or serverCron checks soft-limit duration."]
    post = ["Over-limit clients receive no further replies and are freed in beforeSleep via freeClientsInAsyncFreeQueue."]
}

impl.Bind(ref.component("networking").operation("enforce_output_limits")) {
    code = [
        impl.symbol("checkClientOutputBufferLimits", file = "src/networking.c", purpose = "Evaluates per-class (normal, replica, pubsub) hard/soft output limits, raising replica hard limits to at least repl-backlog-size because replicas share backlog memory.")
        impl.symbol("closeClientOnOutputBufferLimitReached", file = "src/networking.c", purpose = "Marks over-limit clients CLIENT_CLOSE_ASAP so teardown runs safely in beforeSleep.")
    ]
    verified_by = [impl.file("tests/unit/obuf-limits.tcl")]
}

ext.RedisOp(ref.component("networking"), "free_client") {
    title = "Client teardown and cleanup"
    executor = "main_loop"
    statement = "Releases a client: unblocks keys, unwatches transactions, unsubscribes channels, detaches from replication, and frees query/reply buffers."
    writes = [ref.component("networking").state("clients")]
    calls = [ref.component("replication").operation("cache_master")]
    pre = ["freeClient() runs only on main_loop outside active I/O-thread barriers; I/O threads call freeClientAsync()."]
    post = ["Client is unlinked from server.clients, event loop, watched keys, and blocking queues."]
}

impl.Bind(ref.component("networking").operation("free_client")) {
    code = [
        impl.symbol("freeClient", file = "src/networking.c", purpose = "Synchronous main_loop client teardown; caches active master links via replicationCacheMaster() to preserve PSYNC2 identity.")
        impl.symbol("freeClientAsync", file = "src/networking.c", purpose = "Defers teardown via CLIENT_CLOSE_ASAP; mandatory from I/O threads and reply-building paths.")
        impl.symbol("freeClientsInAsyncFreeQueue", file = "src/networking.c", purpose = "Drains clients_to_close on main_loop during beforeSleep.")
    ]
}

ext.RedisOp(ref.component("networking"), "pause_clients") {
    title = "Pause and unpause clients"
    executor = "main_loop"
    statement = "Pauses client command execution (writes or all commands) until a per-purpose deadline or explicit unpause."
    writes = [ref.component("networking").state("client_pause")]
    pre = ["Called by CLIENT PAUSE/UNPAUSE, FAILOVER, or shutdown replica wait."]
    post = ["While paused, non-exempt clients queue in clients_paused and resume on unpause; expiry and eviction are suppressed."]
    preserves = [ref.invariant("paused_dataset_is_static")]
}

impl.Bind(ref.component("networking").operation("pause_clients")) {
    code = [
        impl.symbol("pauseClients", file = "src/networking.c", purpose = "Activates write or all-command pause for a specific purpose and deadline.")
        impl.symbol("unpauseClients", file = "src/networking.c", purpose = "Clears pause state and re-enables queued paused clients.")
        impl.symbol("areClientsPaused", file = "src/networking.c", purpose = "Reports whether any pause purpose is currently active.")
        impl.symbol("checkClientPauseTimeoutAndReturnIfPaused", file = "src/networking.c", purpose = "Checks pause timeout and unpauses on expiry; queried by expireIfNeeded and isSafeToPerformEvictions to keep paused datasets static.")
    ]
    verified_by = [impl.file("tests/unit/pause.tcl")]
}

ext.RedisOp(ref.component("networking"), "evict_clients") {
    title = "Maxmemory client eviction"
    executor = "main_loop"
    statement = "Disconnects the highest-memory evictable clients (excluding CLIENT_NO_EVICT and master/replicas) when total client memory exceeds maxmemory-clients."
    reads = [ref.component("networking").state("clients")]
    writes = [ref.component("networking").state("clients")]
    pre = ["getClientEvictionLimit() > 0 and cumulative evictable client memory exceeds limit."]
    post = ["Largest clients in client_mem_usage_buckets are disconnected until memory falls below limit or no evictable clients remain."]
}

impl.Bind(ref.component("networking").operation("evict_clients")) {
    code = [impl.symbol("evictClients", file = "src/networking.c")]
    verified_by = [impl.file("tests/unit/client-eviction.tcl")]
}

ext.RedisOp(ref.component("networking"), "block_client") {
    title = "Block and unblock clients"
    executor = "main_loop"
    statement = "Parks a client on keys, WAIT, a module, or a pause, and re-executes its command when unblocked or replies nil on timeout."
    writes = [ref.component("networking").state("clients")]
    pre = ["Client is not inside MULTI (CLIENT_DENY_BLOCKING) or a script."]
    post = ["Served clients re-run through processCommandAndResetClient() so normal propagation and ACL rules apply."]
}

impl.Bind(ref.component("networking").operation("block_client")) {
    code = [impl.symbol("blockClient", file = "src/blocked.c"), impl.symbol("handleClientsBlockedOnKeys", file = "src/blocked.c"), impl.symbol("handleBlockedClientsTimeout", file = "src/timeout.c")]
    verified_by = [impl.file("tests/unit/type/list.tcl")]
}

# --- Decisions -------------------------------------------------------------

ael.Decision("threaded_io_not_execution") {
    title = "Threaded I/O without parallel execution"
    statement = "Use optional I/O threads only for socket reads, parsing, and reply writes behind main_loop fan-out/fan-in barriers."
    rationale = "Socket syscalls dominate CPU at high connection counts; keeping command execution on main_loop preserves lock-free atomicity at the cost of barrier synchronization latency."
    governs = [ref.component("networking"), ref.component("networking").config("io_threads"), ref.component("networking").config("io_threads_do_reads")]
    motivated_by = [ref.constraint("single_threaded_dataset")]
    rejected_alternatives = {
        always_on_threads = "Spinning I/O threads waste CPU at low load; they are stopped when pending writes drop below 2x thread count."
        per_thread_event_loops = "Separate loops per thread would require cross-thread command handoff and locks on the client list."
    }
}
