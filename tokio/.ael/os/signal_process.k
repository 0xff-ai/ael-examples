# OS signal delivery and child-process management.

import ael
import ael.impl
import ael.ref
import ext

# ===================================================================
# signal
# ===================================================================

ael.Component("signal") {
    title = "OS signal driver"
    parent = ref.component("tokio")
    statement = "Delivers OS signals as async events: an async-signal-safe handler records the event and writes to a self-pipe that the signal driver drains and broadcasts over watch channels."
    implements = [ref.interface("park_trait")]
    consumes = [ref.interface("park_trait")]
    uses = [
        ael.Use(ref.component("io_driver")) { purpose = "The signal driver wraps the I/O driver and registers the self-pipe receiver with it." }
        ael.Use(ref.component("io")) { purpose = "PollEvented for the self-pipe." }
        ael.Use(ref.component("sync")) { purpose = "One watch channel per signal broadcasts events to listeners." }
        ael.Use(ref.component("runtime")) { purpose = "Reads the signal handle from the thread-local context." }
        ael.Use(ref.component("park")) { purpose = "Implements Park over the I/O driver." }
        ael.Use(ref.component("mio_crate")) { purpose = "UnixStream pair used as the self-pipe." }
        ael.Use(ref.component("future")) { purpose = "poll_fn." }
    ]
    forbids = [ael.Forbid(ref.component("process")) { reason = "Process reaping consumes SIGCHLD from signal; signal never depends on process." }]
    satisfies = [ref.requirement("os_signals_and_processes")]
    preserves = [ref.invariant("signal_handler_async_signal_safe")]
}

impl.Bind(ref.component("signal")) {
    owns = [impl.glob("tokio/src/signal/**", purpose = "OS signal registry, self-pipe driver, and streams (compiled as `signal_internal` whenever `process` needs SIGCHLD).")]
    code = [
        impl.symbol("registry::Globals", purpose = "Process-global lazy registry shared across every runtime in the process.")
        impl.symbol("unix::Signal", purpose = "Public Unix signal stream subscribing to a signal's watch channel.")
        impl.symbol("driver::Driver", file = "tokio/src/signal/unix/driver.rs", purpose = "Park layer wrapping `io_driver` that drains the self-pipe on return.")
    ]
}

ael.State(ref.component("signal"), "registry") {
    title = "Global signal registry"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    statement = "Process-global `Lazy` registry: per-signal `pending` `AtomicBool`, `Once` handler install flag, watch sender, and the self-pipe pair."
}

impl.Bind(ref.component("signal").state("registry")) {
    code = [
        impl.symbol("registry::Globals", purpose = "Process-global lazy singleton shared across every runtime in the process; installed OS handlers persist until process exit.")
        impl.symbol("Registry", file = "tokio/src/signal/registry.rs", purpose = "Per-signal pending `AtomicBool` and watch sender storage indexed by OS signal number.")
    ]
}

ext.AsyncOp(ref.component("signal"), "signal") {
    title = "Subscribe signal stream"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = False
    wakeup_guarantee = "broadcast_all"
    statement = "Creates a `Signal` stream for a signal kind, installing the OS handler on first use, and subscribes to that signal's watch channel."
    writes = [ref.component("signal").state("registry")]
    pre = ["A runtime with `enable_io` is current (the signal driver must be running) and the signal number is registerable."]
    post = ["Each received item stands for at least one delivery; deliveries between polls coalesce; dropping listeners leaves the process handler installed."]
    errors = {
        Forbidden = "Returns 'Refusing to register signal N' for negative or `signal_hook_registry::FORBIDDEN` signals (SIGKILL, SIGSTOP, SIGILL, SIGFPE, SIGSEGV)."
        TooLarge = "Returns 'signal too large' when the number exceeds registry storage."
        NoDriver = "Returns an I/O error (not a panic) when the signal driver has shut down."
        HandlerFailed = "Returns 'Failed to register signal handler'; the `Once` is not retried."
    }
    satisfies = [ref.requirement("os_signals_and_processes")]
}

impl.Bind(ref.component("signal").operation("signal")) {
    code = [
        impl.symbol("signal", file = "tokio/src/signal/unix.rs", purpose = "Public entrypoint creating a Unix `Signal` stream for a given `SignalKind`.")
        impl.symbol("unix::signal_enable", purpose = "Validates the signal number and installs the process-wide OS handler once via `signal-hook-registry`.")
    ]
    verified_by = [
        impl.symbol("signal_enable_error_on_invalid_input", file = "tokio/src/signal/unix.rs", purpose = "Verifies negative or out-of-range signal numbers are rejected.")
        impl.symbol("signal_enable_error_on_forbidden_input", file = "tokio/src/signal/unix.rs", purpose = "Verifies forbidden signals (SIGKILL/SIGSTOP/SIGSEGV/etc.) are refused.")
        impl.symbol("tokio::tests::signal_no_rt::no_runtime_panics_creating_signals", purpose = "Verifies creating a signal stream outside a runtime panics.")
        impl.symbol("tokio::tests::signal_notify_both::notify_both", purpose = "Verifies multiple subscribers to the same signal all receive notifications.")
    ]
}

ext.DriverOp(ref.component("signal"), "os_handler") {
    title = "OS signal handler"
    driver_layer = "signal"
    delegates_park = False
    wakes_outside_lock = True
    on_driver_shutdown = "noop"
    statement = "The installed OS handler sets the signal's pending `AtomicBool` and writes one byte to the non-blocking self-pipe, ignoring a full pipe."
    writes = [ref.component("signal").state("registry")]
    effects = {has = ["io"], forbids = ["allocates", "blocking"]}
    pre = ["Invoked asynchronously by the OS kernel in signal-handler context."]
    post = ["Records pending delivery using only async-signal-safe operations; zero allocations, locks, or waker calls."]
    preserves = [ref.invariant("signal_handler_async_signal_safe")]
}

impl.Bind(ref.component("signal").operation("os_handler")) {
    code = [impl.symbol("unix::action", purpose = "Async-signal-safe OS handler that flips the pending atomic flag and writes one non-blocking byte to the self-pipe.")]
}

ext.DriverOp(ref.component("signal"), "dispatch_signals") {
    title = "Dispatch pending signals"
    interface = ref.interface("park_trait")
    driver_layer = "signal"
    delegates_park = True
    wakes_outside_lock = True
    on_driver_shutdown = "panic"
    statement = "After the inner I/O park returns, drains the self-pipe if readable and broadcasts every pending signal to its watch channel."
    reads = [ref.component("signal").state("registry")]
    writes = [ref.component("signal").state("registry")]
    calls = [ref.component("io_driver").operation("turn")]
    effects = ["io"]
    pre = ["Called by the parking scheduler thread wrapping `io_driver`."]
    post = ["All pending flags set before draining are broadcast to every subscribed watch receiver."]
    errors = {
        SelfPipeBroken = "Panics on EOF or a non-`WouldBlock` read error on the self-pipe, or if the reactor is gone."
    }
}

impl.Bind(ref.component("signal").operation("dispatch_signals")) {
    code = [
        impl.symbol("Driver::process", file = "tokio/src/signal/unix/driver.rs", purpose = "Runs on the driver thread after inner I/O park to drain the self-pipe and trigger signal broadcast.")
        impl.symbol("Globals::broadcast", purpose = "Sweeps pending atomic flags on the driver thread and wakes subscribed watch receivers outside signal context.")
    ]
}

ael.Invariant("signal_handler_async_signal_safe") {
    title = "Async-signal-safe handler"
    category = "safety"
    statement = "The code run inside the OS signal handler only stores an atomic flag and performs a single `write` to a pre-opened pipe: no allocation, locking, or waking."
    scope = [ref.component("signal")]
}

impl.Bind(ref.invariant("signal_handler_async_signal_safe")) {
    verified_by = [
        impl.symbol("tokio::src::signal::registry::tests::record_invalid_event_does_nothing", purpose = "Verifies invalid signal IDs are safely ignored in the handler path.")
        impl.symbol("tokio::src::signal::registry::tests::broadcast_returns_if_at_least_one_event_fired", purpose = "Verifies driver-thread broadcast wakes receivers for pending events.")
        impl.symbol("tokio::tests::signal_multi_rt::multi_loop", purpose = "Verifies self-pipe delivery works across multiple runtimes in one process.")
    ]
}

ael.Decision("self_pipe_signal_delivery") {
    title = "Self-pipe signal delivery"
    statement = "Signals are forwarded from the handler to the runtime through a process-global self-pipe registered with each runtime's I/O driver."
    rationale = "Writing a byte is async-signal-safe and turns signals into ordinary readiness events, so multiple runtimes and threads observe them without a dedicated thread."
    motivated_by = [ref.invariant("signal_handler_async_signal_safe")]
    governs = [ref.component("signal")]
    assumes = [ref.assumption("tokio_owns_signal_dispositions")]
    rejected_alternatives = {
        signalfd = "Linux-only and requires blocking the signal in every thread of the process, which Tokio cannot enforce."
        waking_in_handler = "Calling Waker::wake from the handler can allocate or lock, which is undefined behavior in signal context."
    }
}

# ===================================================================
# process
# ===================================================================

ael.Component("process") {
    title = "Async child processes"
    parent = ref.component("tokio")
    statement = "Async child processes: `Command` spawns children whose exit status, kill, and stdio pipes are awaitable; Unix reaps via SIGCHLD and Windows via wait-object callbacks."
    implements = [ref.interface("park_trait")]
    consumes = [ref.interface("park_trait")]
    uses = [
        ael.Use(ref.component("signal")) { purpose = "SIGCHLD listener and the signal driver it wraps." }
        ael.Use(ref.component("io")) { purpose = "PollEvented pipes for child stdio." }
        ael.Use(ref.component("io_util")) { purpose = "Reading child output in `Child::wait_with_output`." }
        ael.Use(ref.component("sync")) { purpose = "oneshot for Windows wait callbacks." }
        ael.Use(ref.component("park")) { purpose = "Implements Park over the signal driver." }
        ael.Use(ref.component("mio_crate")) { purpose = "Pipe registration." }
        ael.Use(ref.component("loom")) { purpose = "Mutex for the orphan queue." }
    ]
    forbids = [ael.Forbid(ref.component("runtime")) { reason = "The process driver sits beneath the runtime and receives its signal handle explicitly." }]
    satisfies = [ref.requirement("os_signals_and_processes")]
    preserves = [ref.invariant("unix_child_exit_wakeup"), ref.invariant("dropped_children_reaped")]
}

impl.Bind(ref.component("process")) {
    owns = [impl.glob("tokio/src/process/**", purpose = "Async child process spawning, stdio pipe wrappers, Unix SIGCHLD reaper, and Windows wait callbacks.")]
    code = [
        impl.symbol("Command", file = "tokio/src/process/mod.rs", purpose = "Builder configuring and spawning async child processes.")
        impl.symbol("Child", file = "tokio/src/process/mod.rs", purpose = "Handle owning a spawned child process and its optional async stdio pipes.")
        impl.symbol("reap::Reaper", purpose = "Unix wrapper polling SIGCHLD before `try_wait` and moving dropped live children to the global orphan queue.")
    ]
}

ael.State(ref.component("process"), "orphan_queue") {
    title = "Unix orphan queue"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    statement = "Process-global queue of dropped-but-not-exited Unix children plus a lazily created SIGCHLD listener guarded by a try-lock."
    preserves = [ref.invariant("dropped_children_reaped")]
}

impl.Bind(ref.component("process").state("orphan_queue")) {
    code = [impl.symbol("OrphanQueueImpl", file = "tokio/src/process/unix/orphan.rs", purpose = "Global mutex-protected orphan list paired with a try-locked SIGCHLD listener.")]
}

ael.Operation(ref.component("process"), "spawn") {
    title = "Spawn child process"
    interface = ref.interface("tokio_public_api")
    statement = "Spawns the OS child process, wraps it in a `Reaper` bound to a SIGCHLD listener on Unix, and registers piped stdio with the reactor."
    calls = [ref.component("signal").operation("signal")]
    pre = ["Called inside a runtime with `enable_io` enabled when spawning on Unix or with piped stdio."]
    post = [
        "Dropping the `Child` does not kill it unless `kill_on_drop(true)` was set."
        "A child dropped before exit is moved to the orphan queue instead of becoming a permanent zombie."
    ]
    errors = {
        SpawnFailed = "Propagates the OS spawn error, or the signal-registration error when no signal driver is running."
    }
    satisfies = [ref.requirement("os_signals_and_processes")]
}

impl.Bind(ref.component("process").operation("spawn")) {
    code = [
        impl.symbol("Command::spawn", purpose = "Spawns the OS child and wraps its stdio pipes into Tokio async handles.")
        impl.symbol("unix::spawn_child", purpose = "Unix spawn path pairing the OS child with a SIGCHLD-backed `Reaper`.")
    ]
    verified_by = [impl.symbol("tokio::tests::process_kill_on_drop::kill_on_drop", purpose = "Verifies `kill_on_drop(true)` terminates the child when `Child` drops.")]
}

ext.AsyncOp(ref.component("process"), "wait") {
    title = "Wait child exit"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "conditional"
    cancel_note = "`Child::wait` closes owned `stdin` before awaiting; cancelling the future leaves the `Child` awaitable again, but `stdin` remains dropped."
    coop_budgeted = False
    wakeup_guarantee = "single_waiter"
    statement = "Closes owned `stdin`, registers SIGCHLD interest before checking `try_wait` on each poll, and caches a reaped `ExitStatus`."
    effects = ["io"]
    post = [
        "A successful `ExitStatus` is cached and returned on subsequent waits."
        "Polling SIGCHLD before `try_wait` closes the race window between an exit check and signal registration."
    ]
    errors = {
        WaitFailed = "Propagates OS wait errors without caching an exit status."
    }
    preserves = [ref.invariant("unix_child_exit_wakeup")]
}

impl.Bind(ref.component("process").operation("wait")) {
    code = [
        impl.symbol("Child::wait", file = "tokio/src/process/mod.rs", purpose = "Drops owned `stdin` and awaits the child's exit status.")
        impl.symbol("Reaper::poll", file = "tokio/src/process/unix/reap.rs", purpose = "Arms SIGCHLD before invoking `try_wait` so exits cannot race signal registration.")
    ]
    verified_by = [impl.symbol("tokio::tests::process_smoke::simple", purpose = "Smoke test awaiting normal child process exit.")]
}

ext.DriverOp(ref.component("process"), "reap_orphans") {
    title = "Reap orphan children"
    interface = ref.interface("park_trait")
    driver_layer = "process"
    delegates_park = True
    wakes_outside_lock = True
    on_driver_shutdown = "noop"
    statement = "After each driver park, try-locks the SIGCHLD slot; if SIGCHLD fired (or the listener is first created) it try-waits every orphan once and re-queues those still running."
    reads = [ref.component("process").state("orphan_queue")]
    writes = [ref.component("process").state("orphan_queue")]
    calls = [ref.component("signal").operation("dispatch_signals")]
    effects = ["io"]
    post = ["Lock contention means another thread is reaping, so this call returns without blocking; invalid or reaped entries are removed."]
    preserves = [ref.invariant("dropped_children_reaped")]
}

impl.Bind(ref.component("process").operation("reap_orphans")) {
    code = [
        impl.symbol("OrphanQueueImpl::reap_orphans", purpose = "Try-locks the SIGCHLD slot after driver park, try-waits queued orphans once, and re-queues live children.")
        impl.symbol("Reaper::drop", purpose = "Attempts a final `try_wait` on drop and pushes still-running children into the global orphan queue.")
    ]
}

ael.Invariant("unix_child_exit_wakeup") {
    title = "SIGCHLD armed before wait"
    category = "liveness"
    statement = "The Unix `Reaper` polls its SIGCHLD stream before calling `try_wait` so a child exiting between `try_wait` and parking cannot lose its wakeup."
    scope = [ref.component("process")]
    assumes = [ref.assumption("tokio_owns_signal_dispositions")]
}

impl.Bind(ref.invariant("unix_child_exit_wakeup")) {
    verified_by = [impl.symbol("tokio::src::process::unix::reap::test::reaper", purpose = "Verifies `Reaper` polls SIGCHLD before `try_wait` using mock wait/signal handles.")]
}

ael.Invariant("dropped_children_reaped") {
    title = "Dropped children reaped"
    category = "liveness"
    statement = "On Unix, a `Child` dropped before exiting is eventually reaped (best effort) by the runtime once SIGCHLD is observed, preventing permanent zombies."
    description = "Best-effort: reaping happens only while some runtime with a process driver keeps parking."
    scope = [ref.component("process")]
    assumes = [ref.assumption("tokio_owns_signal_dispositions")]
}

impl.Bind(ref.invariant("dropped_children_reaped")) {
    verified_by = [
        impl.symbol("tokio::src::process::unix::orphan::test::drain_attempts_a_single_reap_of_all_queued_orphans", purpose = "Verifies each SIGCHLD turn try-waits every queued orphan once and retains still-running ones.")
        impl.symbol("tokio::src::process::unix::orphan::test::no_reap_if_no_signal_received", purpose = "Verifies orphan reaping is skipped when SIGCHLD has not fired.")
        impl.symbol("tokio::src::process::unix::reap::test::drop_enqueues_orphan_if_wait_fails", purpose = "Verifies `Reaper::drop` enqueues a child whose final `try_wait` did not exit.")
    ]
}

ael.Flow("unix_orphan_reaping") {
    title = "Unix orphan reaping"
    mode = "recovery"
    recovers = [ref.component("process").state("orphan_queue")]
    trigger = "A Unix `Child` is dropped before its exit status is collected."
    statement = "Transfers an unreaped child to the process-global orphan queue on drop so later SIGCHLD-driven process-driver turns reap it."
    steps = [
        ael.Step(ref.component("process").operation("wait")) { action = "On `Reaper::drop`, attempts a final `try_wait` and pushes still-running children into `orphan_queue`." }
        ael.Step(ref.component("signal").operation("dispatch_signals")) { action = "Drains the self-pipe and broadcasts SIGCHLD to the orphan listener." }
        ael.Step(ref.component("process").operation("reap_orphans")) { action = "Drains `orphan_queue` on the parking thread and re-queues only live children." }
    ]
    preserves = [ref.invariant("dropped_children_reaped")]
}
