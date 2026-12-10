import ael
import ael.impl
import ael.ref
import ext

ael.Interface("ae_event_loop_api") {
    mechanism = "api"
    compatibility = "internal C reactor API shared by redis-server, redis-cli, and redis-benchmark"
    title = "Event loop and timer API"
    statement = "Manages file-descriptor readiness callbacks (with AE_BARRIER ordering), monotonic time events, and beforeSleep/afterSleep hooks."
    preserves = [ref.invariant("ae_barrier_write_before_reply")]
}

ael.Config(ref.component("ae"), "multiplexer_backend") {
    set_at = "compile"
    values = ["evport", "epoll", "kqueue", "select"]
    default = "epoll"
    title = "Compile-time OS I/O multiplexer"
    statement = "Selects the platform polling implementation compiled directly into ae.c in priority order: evport, epoll, kqueue, then select fallback."
}

ael.Invariant("ae_barrier_write_before_reply") {
    category = "consistency"
    title = "AE_BARRIER inverts writable before readable in one tick"
    statement = "When AE_BARRIER is set on a file descriptor, aeProcessEvents dispatches AE_WRITABLE before AE_READABLE in the same loop iteration so replies produced by a new read wait until beforeSleep (e.g., AOF flush/fsync) runs."
    scope = [ref.component("ae"), ref.component("aof")]
}

ael.Invariant("ae_timer_reentrant_refcount") {
    category = "consistency"
    title = "Re-entrant time-event deletion defers free via refcount"
    statement = "aeDeleteTimeEvent marks timers with AE_DELETED_EVENT_ID and processTimeEvents skips freeing any timer with refcount > 0 so recursive aeProcessEvents calls never cause use-after-free."
    scope = [ref.component("ae")]
}

ael.State(ref.component("ae"), "event_loop") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["idle", "polling", "dispatching"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "polling"
            via = [ref.component("ae").operation("process_events")]
            condition = "beforesleep hook ran and timeout computed from earliest monotonic timer"
        }
        ael.Transition {
            from = "polling"
            to = "dispatching"
            via = [ref.component("ae").operation("process_events")]
            condition = "aeApiPoll returned fired descriptors or timeout expired"
        }
        ael.Transition {
            from = "dispatching"
            to = "idle"
            via = [ref.component("ae").operation("process_events")]
            condition = "fired file events and due monotonic time events finished"
        }
    ]
    title = "Event loop registry (aeEventLoop)"
    statement = "Owns the fd-indexed file event table (setsize/maxfd), fired event scratch array, monotonic timer doubly-linked list, and FD_CLOEXEC-protected backend apidata."
    preserves = [ref.invariant("ae_barrier_write_before_reply"), ref.invariant("ae_timer_reentrant_refcount")]
}

ext.RedisOp(ref.component("ae"), "manage_file_events") {
    interface = ref.interface("ae_event_loop_api")
    exec_context = "main_thread"
    title = "Register or remove file readiness events and AE_BARRIER"
    statement = "Adds/removes AE_READABLE/AE_WRITABLE/AE_BARRIER on fd in the OS multiplexer (rejecting fd >= setsize with ERANGE, always clearing AE_BARRIER when AE_WRITABLE is removed, and maintaining maxfd) and protects multiplexer fds with FD_CLOEXEC."
    calls = [ref.component("anet").operation("set_cloexec")]
    reads = [ref.component("ae").state("event_loop")]
    writes = [ref.component("ae").state("event_loop")]
    effects = ["io"]
    pre = ["fd < eventLoop->setsize when registering an event."]
    errors = {
        AE_ERR = "Sets errno=ERANGE if fd >= setsize or propagates OS multiplexer registration failure."
    }
    preserves = [ref.invariant("ae_barrier_write_before_reply")]
}

ext.RedisOp(ref.component("ae"), "process_events") {
    interface = ref.interface("ae_event_loop_api")
    exec_context = "main_thread"
    title = "Execute one reactor tick (beforeSleep, poll, AE_BARRIER dispatch, timers)"
    statement = "Computes earliest timer timeout, runs beforeSleep, polls the OS multiplexer, runs afterSleep, dispatches fired file events honoring AE_BARRIER while refreshing events[fd] after callbacks in case of resize or deletion, then processes due monotonic timers with refcount-safe deferred free."
    reads = [ref.component("ae").state("event_loop")]
    writes = [ref.component("ae").state("event_loop")]
    effects = ["blocking", "io"]
    post = [
        "Re-reads events[fd] after each callback in case aeResizeSetSize reallocated the array."
        "Skips handlers removed by earlier callbacks within the same poll batch."
    ]
    preserves = [ref.invariant("ae_barrier_write_before_reply"), ref.invariant("ae_timer_reentrant_refcount")]
}

ael.Flow("event_loop_iteration") {
    mode = "loop"
    trigger = ref.component("ae").operation("process_events")
    watches = [ref.component("ae").state("event_loop")]
    title = "Single-threaded event loop iteration"
    statement = "Each tick runs beforeSleep (flushing AOF and client buffers), blocks in the OS multiplexer until I/O readiness or the nearest monotonic timer, runs afterSleep, dispatches file callbacks with AE_BARRIER ordering, and fires due timers."
    steps = [
        ael.Step(ref.component("ae").operation("process_events")) {
            action = "Run beforeSleep, poll OS multiplexer, dispatch fired file events (respecting AE_BARRIER), and run due monotonic timers."
        }
    ]
    preserves = [ref.invariant("ae_barrier_write_before_reply"), ref.invariant("ae_timer_reentrant_refcount")]
}

ael.Decision("compile_time_multiplexer_selection") {
    title = "Include best OS multiplexer backend directly into ae.c at compile time"
    statement = "ae.c selects exactly one backend (ae_evport.c, ae_epoll.c, ae_kqueue.c, or ae_select.c) via preprocessor #include instead of runtime vtable dispatch."
    rationale = "Avoids indirect function-call overhead on the hot poll path and keeps static backend functions inlinable while exposing one portable ae.h API."
    motivated_by = [ref.constraint("posix_c_portability")]
    governs = [ref.component("ae"), ref.component("ae").config("multiplexer_backend")]
    rejected_alternatives = {
        runtime_backend_vtable = "Runtime backend switching adds indirection on every event loop tick without a use case for changing OS kernels at runtime."
        third_party_libev_libevent = "Pulling external event libraries violates Redis's minimal-dependency manifesto and complicates custom hooks like AE_BARRIER."
    }
}

impl.Bind(ref.interface("ae_event_loop_api")) {
    code = [impl.file("src/ae.h")]
}

impl.Bind(ref.component("ae").state("event_loop")) {
    code = [impl.symbol("aeEventLoop", file = "src/ae.h")]
}

impl.Bind(ref.component("ae").operation("manage_file_events")) {
    code = [impl.symbol("aeCreateFileEvent", file = "src/ae.c")]
    verified_by = [impl.file("tests/unit/limits.tcl", purpose = "Exercises maxclients and event-loop fd setsize registration boundaries.")]
}

impl.Bind(ref.component("ae").operation("process_events")) {
    code = [impl.symbol("aeProcessEvents", file = "src/ae.c")]
}

impl.Bind(ref.invariant("ae_barrier_write_before_reply")) {
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Tests 'AOF fsync always barrier issue' verifying AE_BARRIER flushes AOF before replying.")]
}
