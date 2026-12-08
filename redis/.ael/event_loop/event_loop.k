import ael
import ael.impl
import ael.ref
import ext

ael.Component("event_loop") {
    title = "AE event loop"
    runtime = "main_loop (single-threaded reactor)"
    statement = "Portable epoll/kqueue/evport/select reactor plus thin socket helpers driving all file and timer events."
    uses = [ael.Use(ref.component("libs")) { purpose = "zmalloc, monotonic clock, and redisassert." }]
    forbids = [
        ael.Forbid(ref.component("server")) { reason = "The reactor is reused by the CLI tools and must not depend on server globals." }
        ael.Forbid(ref.component("networking")) { reason = "Connection and client logic sit above the reactor via callbacks." }
        ael.Forbid(ref.component("keyspace")) { reason = "The reactor never touches the dataset." }
        ael.Forbid(ref.component("lua")) { reason = "No scripting at the reactor layer." }
    ]
}

impl.Bind(ref.component("event_loop")) {
    owns = [
        impl.glob("src/ae*", purpose = "Portable reactor core (ae.c) compiling one OS backend (ae_epoll, ae_kqueue, ae_evport, or ae_select) via #include without server.h.")
        impl.glob("src/anet.*", purpose = "Thin non-blocking TCP and Unix domain socket setup helpers.")
    ]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("event_loop"), "event_registry") {
    title = "AE file and timer registry"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    statement = "Per-fd read/write handlers, the fired-event array, and the timer-event list of one aeEventLoop."
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("event_loop"), "process_events") {
    title = "Reactor poll and dispatch"
    executor = "main_loop"
    statement = "Runs beforesleep, polls the OS backend, fires ready file handlers then due timers, and runs aftersleep."
    reads = [ref.component("event_loop").state("event_registry")]
    writes = [ref.component("event_loop").state("event_registry")]
    pre = ["aeEventLoop is initialized via aeCreateEventLoop(setsize)."]
    post = ["All ready file events and due time events for this tick have executed in deterministic single-threaded order."]
    effects = { has = ["blocking", "io"] }
}

impl.Bind(ref.component("event_loop").operation("process_events")) {
    code = [
        impl.symbol("aeProcessEvents", file = "src/ae.c", purpose = "Polls OS readiness and dispatches handlers; AE_BARRIER inverts write dispatch after reads/beforeSleep fsync for appendfsync=always and cluster vote durability.")
        impl.symbol("aeMain", file = "src/ae.c", purpose = "Main event-loop driver invoking aeProcessEvents until stop is flagged.")
    ]
}

ext.RedisOp(ref.component("event_loop"), "register_handlers") {
    title = "Register file and timer events"
    executor = "main_loop"
    statement = "Registers file-event callbacks and timer events on the event loop, rejecting fds at or above setsize."
    writes = [ref.component("event_loop").state("event_registry")]
    pre = ["fd >= 0 and fd < eventLoop->setsize."]
    post = ["OS poller tracks requested mask and invokes callback on readiness."]
    errors = {
        ERANGE = "aeCreateFileEvent returns AE_ERR when fd >= setsize (maxclients + reserved fds)."
    }
}

impl.Bind(ref.component("event_loop").operation("register_handlers")) {
    code = [
        impl.symbol("aeCreateFileEvent", file = "src/ae.c", purpose = "Registers an fd read/write/barrier callback on the OS poller, rejecting fd >= setsize.")
        impl.symbol("aeCreateTimeEvent", file = "src/ae.c", purpose = "Schedules a periodic or one-shot timer callback on the event loop.")
        impl.symbol("anetTcpServer", file = "src/anet.c", purpose = "Creates and binds a listening TCP socket.")
    ]
}
