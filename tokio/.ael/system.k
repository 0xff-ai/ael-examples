# Tokio workspace architecture: system-level intent, boundaries, contracts, and cross-cutting flows.

import ael
import ael.impl
import ael.ref
import ext

# ===================================================================
# Requirements
# ===================================================================

ael.Requirement("async_task_execution") {
    title = "Async task execution"
    statement = "Runs `Send + 'static` futures as lightweight tasks on a multi-thread work-stealing or a current-thread scheduler."
    description = "Non-`Send` futures are also supported on a dedicated owning thread via `LocalSet`."
}

ael.Requirement("nonblocking_network_io") {
    title = "Non-blocking network I/O"
    statement = "Provides readiness-driven non-blocking TCP, UDP, Unix-socket, and Windows named-pipe I/O on top of an OS event queue."
}

ael.Requirement("timers") {
    title = "Millisecond timers"
    statement = "Provides millisecond-resolution `sleep`, `interval`, and `timeout` driven by the runtime's timing-wheel driver."
}

ael.Requirement("blocking_offload") {
    title = "Blocking pool offload"
    statement = "Runs blocking closures, filesystem calls, and stdio on a bounded pool of dedicated threads so async workers never block."
}

ael.Requirement("async_sync_primitives") {
    title = "Async sync primitives"
    statement = "Provides async channels, mutexes, rwlocks, semaphores, barriers, and `Notify` that work with any executor."
}

ael.Requirement("os_signals_and_processes") {
    title = "OS signals and processes"
    statement = "Delivers OS signals as async streams and spawns child processes whose exit status and pipes are awaitable."
}

ael.Requirement("deterministic_testing") {
    title = "Deterministic testing"
    statement = "Lets tests freeze and auto-advance time and drive futures or mock I/O deterministically without wall-clock waits."
}

ael.Requirement("framed_and_stream_utilities") {
    title = "Framed and stream utilities"
    statement = "Provides reusable byte-stream codecs, hierarchical cancellation tokens, delay queues, and `Stream` adapters outside `tokio` 1.x."
}

# ===================================================================
# Constraints
# ===================================================================

ael.Constraint("semver_1x_public_api") {
    title = "Semver 1.x public API"
    category = "compatibility"
    statement = "The `tokio` crate is 1.x: public items may only be added, never removed or changed incompatibly, within the major version."
    description = "APIs behind `--cfg tokio_unstable` (runtime stats, `task::Builder`, tracing instrumentation) are exempt. `tokio-util` (0.7) and `tokio-stream` (0.1) are pre-1.0 and may break on minor bumps."
    scope = [ref.component("tokio"), ref.interface("tokio_public_api")]
}

ael.Constraint("msrv_1_46") {
    title = "MSRV 1.46"
    category = "platform"
    statement = "Every workspace crate must build on Rust 1.46 (the declared `rust-version`)."
    description = "Limits language features across the workspace (no const generics in public APIs, no `let-else`)."
    scope = [ref.component("tokio"), ref.component("tokio_macros"), ref.component("tokio_util"), ref.component("tokio_stream"), ref.component("tokio_test")]
}

ael.Constraint("feature_gated_modules") {
    title = "Feature-gated modules"
    category = "compatibility"
    statement = "Every optional subsystem compiles only under its Cargo feature (`rt`, `rt-multi-thread`, `net`, `time`, `sync`, `fs`, `process`, `signal`, `io-util`, `io-std`, `macros`, `test-util`)."
    description = "Code in one subsystem must compile when unrelated features are disabled, so cross-module helpers carry `cfg_attr(not(feature = ...), allow(dead_code))`."
    scope = [ref.component("tokio")]
}

ael.Constraint("platform_specific_backends") {
    title = "Platform-specific backends"
    category = "platform"
    statement = "Signals, child reaping, Unix sockets, and `AsyncFd` are Unix-only; named pipes and console ctrl events are Windows-only."
    scope = [ref.component("signal"), ref.component("process"), ref.component("net"), ref.component("io")]
}

ael.Constraint("supported_pointer_width") {
    title = "Supported pointer width"
    category = "platform"
    statement = "Tokio requires a target pointer width of 32, 64, or 128 bits."
    description = "Atomic bit-packing and slab addressing assume at least 32-bit pointers."
    scope = [ref.component("tokio")]
}

# ===================================================================
# Measures
# ===================================================================

ael.Measure("blocking_thread_cap") {
    title = "Blocking thread cap"
    scope = [ref.component("blocking_pool")]
    unit = "threads"
    statement = "Default upper bound on live threads spawned for `spawn_blocking` closures."
}

impl.Bind(ref.measure("blocking_thread_cap")) {
    verified_by = [impl.symbol("tokio::tests::rt_threaded::max_blocking_threads", purpose = "Verifies the blocking pool enforces the `max_blocking_threads` upper bound.")]
}

ael.Measure("local_queue_capacity") {
    title = "Local queue capacity"
    scope = [ref.component("thread_pool")]
    unit = "tasks"
    statement = "Fixed ring-buffer capacity of a multi-thread worker's local run queue before half-overflow to the inject queue."
}

impl.Bind(ref.measure("local_queue_capacity")) {
    verified_by = [impl.symbol("tokio::src::runtime::tests::queue::fits_256", purpose = "Verifies a worker local ring buffer accepts 256 tasks without overflowing.")]
}

ael.Measure("timer_resolution_1ms") {
    title = "Timer resolution"
    scope = [ref.component("time"), ref.component("time_driver")]
    unit = "ms"
    statement = "Base tick granularity of the hierarchical timing wheel; sub-millisecond durations round up to the next tick."
}

impl.Bind(ref.measure("timer_resolution_1ms")) {
    verified_by = [impl.symbol("tokio::src::time::driver::tests::single_timer", purpose = "Verifies base 1 ms timing-wheel resolution on single timer expiration.")]
}

# ===================================================================
# Assumptions
# ===================================================================

ael.Assumption("futures_yield_cooperatively") {
    title = "Cooperative Future yielding"
    statement = "User futures return `Pending` regularly and never block the thread inside `poll`."
    description = "The coop budget only throttles Tokio resources; a future that loops on non-Tokio work or performs blocking syscalls monopolises its worker."
    if_broken = "One misbehaving task starves every other task on the same worker, and on the current-thread runtime stalls the I/O and time drivers entirely."
}

ael.Assumption("mio_edge_triggered_readiness") {
    title = "Edge-triggered readiness"
    statement = "mio reports readiness edge-triggered and a resource stays ready until an operation returns `WouldBlock`."
    if_broken = "Clearing readiness only after `WouldBlock` would lose wakeups and tasks awaiting I/O would hang."
}

ael.Assumption("registered_sources_are_nonblocking") {
    title = "Non-blocking OS sources"
    statement = "Callers configure OS descriptors in non-blocking mode before registering them with Tokio's I/O driver."
    if_broken = "A syscall after cached readiness has been consumed by another caller can block the polling executor thread indefinitely."
}

ael.Assumption("thread_locals_outlive_runtime_use") {
    title = "Thread-local lifetime"
    statement = "The `CONTEXT` and `ENTERED` thread-locals remain alive whenever runtime code (task drop, spawn, `block_on`) runs on a thread."
    if_broken = "Spawning or creating I/O resources from thread-local destructors panics instead of attaching to a runtime."
}

ael.Assumption("tokio_owns_signal_dispositions") {
    title = "Signal disposition ownership"
    statement = "No other code in the process replaces the OS signal handlers Tokio installs through `signal-hook-registry`."
    description = "Once a signal kind is registered, its default disposition (such as terminate on SIGINT) is replaced for the life of the process even after all `Signal` streams drop."
    if_broken = "Signal streams and SIGCHLD-driven child reaping silently stop receiving events."
}

# ===================================================================
# Interfaces
# ===================================================================

ael.Interface("tokio_public_api") {
    title = "Tokio public API"
    mechanism = "api"
    compatibility = "semver 1.x; MSRV 1.46; `tokio_unstable` items exempt"
    statement = "Public Rust API of the `tokio` crate: runtime, task, io, net, fs, time, sync, signal, process modules and the re-exported macros."
}

ael.Interface("async_io_traits") {
    title = "Async I/O traits"
    mechanism = "api"
    compatibility = "semver 1.x; trait method signatures are frozen"
    statement = "`AsyncRead`, `AsyncWrite`, `AsyncBufRead`, `AsyncSeek`, and `ReadBuf`: the poll-based byte-stream contract shared across ecosystem crates."
}

ael.Interface("park_trait") {
    title = "Park driver trait"
    mechanism = "api"
    compatibility = "crate-private; may change in any release"
    statement = "`Park` and `Unpark` traits: a driver blocks the thread in `park`/`park_timeout` and any thread wakes it with `unpark`."
    description = "Driver layers nest statically; each layer delegates `park` inward and post-processes on return."
}

ael.Interface("schedule_trait") {
    title = "Task schedule trait"
    mechanism = "api"
    compatibility = "crate-private; may change in any release"
    statement = "`task::Schedule` (`release`, `schedule`, `yield_now`) decouples the task cell from the concrete scheduler that owns it."
}

ael.Interface("runtime_entry_macros") {
    title = "Runtime entry macros"
    mechanism = "api"
    compatibility = "tokio-macros 1.x; expansion targets only public `tokio::runtime::Builder` methods"
    statement = "`#[tokio::main]` and `#[tokio::test]` wrap an `async fn` body in a `Builder::new_*().enable_all().build().unwrap().block_on(..)` call."
}

ael.Interface("framed_transport") {
    title = "Framed transport"
    mechanism = "stream"
    delivery = "ordered frames decoded from buffered bytes; backpressured writes drained in submission order"
    statement = "Decodes buffered bytes into incoming frames and encodes outgoing items into a buffered `AsyncWrite` transport."
}

ael.Interface("length_delimited_frames") {
    title = "Length-delimited frames"
    mechanism = "wire"
    compatibility = "peers must agree on length-field width, endianness, header offset, skip, and length adjustment"
    statement = "Wire framing format prefixing payloads with a configurable integer length validated against `max_frame_length` before allocation."
}

# ===================================================================
# Workspace crates and external dependencies
# ===================================================================

ael.Component("tokio") {
    title = "Tokio core crate"
    runtime = "in_process_rust_crate"
    statement = "The core async runtime crate: schedulers, drivers, async I/O, networking, fs, time, sync, signal, and process."
    implements = [ref.interface("tokio_public_api"), ref.interface("async_io_traits")]
    consumes = [ref.interface("runtime_entry_macros")]
    satisfies = [
        ref.requirement("async_task_execution")
        ref.requirement("nonblocking_network_io")
        ref.requirement("timers")
        ref.requirement("blocking_offload")
        ref.requirement("async_sync_primitives")
        ref.requirement("os_signals_and_processes")
    ]
    uses = [
        ael.Use(ref.component("tokio_macros")) { purpose = "Re-exports `main`, `test`, and `select!` helper proc-macros under the `macros` feature." }
        ael.Use(ref.component("tokio_test")) { purpose = "Dev-dependency only: `fs::file` unit tests mock the blocking pool with tokio-test helpers." }
        ael.Use(ref.component("mio_crate")) { purpose = "OS event queue (epoll/kqueue/IOCP) behind the I/O driver and socket types." }
    ]
    forbids = [
        ael.Forbid(ref.component("tokio_util")) { reason = "tokio-util layers on tokio; a reverse edge would create a crate cycle." }
        ael.Forbid(ref.component("tokio_stream")) { reason = "Stream utilities live outside tokio 1.x so the unstable `Stream` trait is not frozen into tokio's semver surface." }
        ael.Forbid(ref.component("tests_integration")) { reason = "Integration test crate consumes tokio; tokio never depends on it." }
        ael.Forbid(ref.component("tests_build")) { reason = "Compile-fail test crate consumes tokio; tokio never depends on it." }
    ]
}

ael.Component("tests_build") {
    title = "Macro compile tests"
    runtime = "trybuild compile-test harness"
    statement = "trybuild compile-pass/compile-fail suite that pins the diagnostics `#[tokio::main]` and `#[tokio::test]` emit for invalid input."
    uses = [ref.component("tokio")]
    satisfies = [ref.requirement("deterministic_testing")]
}

ael.Component("tests_integration") {
    title = "Workspace integration tests"
    runtime = "cargo integration harness and helper subprocesses"
    statement = "Cross-crate integration tests (macros, process stdio) that require helper binaries built from this workspace crate."
    uses = [ref.component("tokio")]
    satisfies = [ref.requirement("deterministic_testing")]
}

ael.Component("mio_crate") {
    title = "Mio event queue"
    external = True
    statement = "Third-party OS event-queue abstraction (epoll, kqueue, IOCP) and non-blocking socket types."
    description = "`forbids` on this component are enforced for `use mio::...` imports; fully qualified inline paths in net must still be reviewed manually."
}

ael.Component("rust_macro_tooling") {
    title = "Rust proc-macro tooling"
    external = True
    statement = "Standard Rust proc-macro token parsing and quotation crates (`syn`, `quote`, `proc_macro`, `proc_macro2`)."
}

impl.Bind(ref.component("tokio")) {
    owns = [impl.glob("tokio/**", purpose = "Core Tokio runtime crate sources, unit tests, and integration tests.")]
    code = [
        impl.file("tokio/Cargo.toml", purpose = "Core crate manifest declaring Cargo feature flags and optional dependencies.")
        impl.file("tokio/src/lib.rs", purpose = "Crate root and compile-time pointer-width guard rejecting targets narrower than 32 bits.")
    ]
}

impl.Bind(ref.component("tests_build")) {
    owns = [impl.glob("tests-build/**", purpose = "trybuild compile-pass and compile-fail fixtures for entry macro diagnostics.")]
    code = [impl.file("tests-build/Cargo.toml", purpose = "Manifest for the trybuild compile-test harness crate.")]
}

impl.Bind(ref.component("tests_integration")) {
    owns = [impl.glob("tests-integration/**", purpose = "Cross-crate integration tests and subprocess test binaries.")]
    code = [impl.file("tests-integration/Cargo.toml", purpose = "Manifest for the workspace integration-test crate.")]
}

impl.Bind(ref.component("mio_crate")) {
    packages = ["mio"]
}

impl.Bind(ref.component("rust_macro_tooling")) {
    packages = ["syn", "quote", "proc_macro", "proc_macro2"]
}

# ===================================================================
# Core Cargo feature flags
# ===================================================================

ext.FeatureFlag(ref.component("tokio"), "rt") {
    title = "Runtime feature"
    set_at = "compile"
    values = ["off", "on"]
    default = "off"
    cargo_feature = "rt"
    statement = "Enables Tokio's current-thread runtime, blocking pool, and public task execution APIs."
}

ext.FeatureFlag(ref.component("tokio"), "rt_multi_thread") {
    title = "Multi-thread feature"
    set_at = "compile"
    values = ["off", "on"]
    default = "off"
    cargo_feature = "rt-multi-thread"
    implies = ["rt"]
    statement = "Enables the work-stealing multi-thread scheduler and implies the `rt` feature."
}

ext.FeatureFlag(ref.component("tokio"), "time") {
    title = "Time feature"
    set_at = "compile"
    values = ["off", "on"]
    default = "off"
    cargo_feature = "time"
    statement = "Compiles the hierarchical timing-wheel driver and exposes public sleep, interval, and timeout APIs."
}

ext.FeatureFlag(ref.component("tokio"), "sync") {
    title = "Sync feature"
    set_at = "compile"
    values = ["off", "on"]
    default = "off"
    cargo_feature = "sync"
    statement = "Exposes Tokio's public synchronization module (selected primitives still compile privately for internal runtime use)."
}

ext.FeatureFlag(ref.component("tokio"), "macros") {
    title = "Macros feature"
    set_at = "compile"
    values = ["off", "on"]
    default = "off"
    cargo_feature = "macros"
    implies = ["tokio-macros"]
    statement = "Enables the optional `tokio-macros` proc-macro crate plus `#[tokio::main]`, `#[tokio::test]`, and `select!`."
}

# ===================================================================
# Cross-cutting decisions
# ===================================================================

ael.Decision("layered_park_driver_stack") {
    title = "Layered park driver stack"
    statement = "Resource drivers are nested `Park` implementations driven inline by whichever scheduler thread parks, not by a dedicated reactor thread."
    rationale = "Polling the OS event queue on the parking worker avoids a cross-thread hand-off per readiness event and lets one `park` call service timers, signals, child reaping, and I/O together."
    governs = [ref.component("park"), ref.component("runtime"), ref.component("io_driver"), ref.component("time_driver"), ref.component("signal"), ref.component("process")]
    rejected_alternatives = {
        background_reactor_thread = "tokio 0.1's background reactor added a context switch and cross-thread wake for every I/O event."
        dynamic_driver_registry = "A runtime-extensible list of drivers would need dynamic dispatch on every park and loses the fixed shutdown order."
    }
}

ael.Decision("loom_shim_for_concurrency") {
    title = "Loom concurrency shim"
    statement = "Concurrency-sensitive code imports atomics, mutexes, cells, and threads through `crate::loom`, which maps to std or to the loom model checker under `cfg(loom)`."
    rationale = "Routing every primitive through one shim lets the same task, scheduler, queue, and sync code be exhaustively model-checked by loom tests."
    governs = [ref.component("loom"), ref.component("task_core"), ref.component("thread_pool"), ref.component("sync"), ref.component("blocking_pool")]
    rejected_alternatives = {
        direct_std_imports = "Direct `std::sync` use cannot be swapped for loom, leaving lock-free queues and the task state machine unverifiable."
    }
}

ael.Decision("stream_outside_tokio") {
    title = "Stream outside Tokio 1.x"
    statement = "`Stream` adapters and wrappers live in the separate pre-1.0 `tokio-stream` crate instead of `tokio`."
    rationale = "`Stream` had not reached std before tokio 1.0; exposing `futures_core::Stream` in tokio would freeze a third-party trait into tokio's 1.x semver surface."
    motivated_by = [ref.constraint("semver_1x_public_api")]
    governs = [ref.component("tokio"), ref.component("tokio_stream")]
    rejected_alternatives = {
        stream_in_tokio_1 = "Would force a tokio 2.0 to adopt `std::stream::Stream` once stabilised."
    }
}

# ===================================================================
# Cross-cutting flows
# ===================================================================

ael.Flow("spawn_to_completion") {
    title = "Spawn to completion"
    mode = "pipeline"
    trigger = ref.component("task_api").operation("spawn")
    statement = "A spawned future is bound to the scheduler's OwnedTasks, queued, polled under a coop budget until Ready, then released and its output handed to the JoinHandle."
    steps = [
        ael.Step(ref.component("task_api").operation("spawn")) { action = "Looks up the current runtime spawner in the thread-local context." }
        ael.Step(ref.component("task_core").operation("bind")) { action = "Allocates the task cell and inserts it into OwnedTasks unless the collection is closed." }
        ael.Step(ref.component("thread_pool").operation("schedule")) { action = "Pushes the Notified handle to the LIFO slot/local queue or the inject queue and unparks an idle worker." }
        ael.Step(ref.component("thread_pool").operation("run_worker")) { action = "A worker pops or steals the task and runs it inside `coop::budget`." }
        ael.Step(ref.component("task_core").operation("poll")) { action = "Locks RUNNING, polls the future under catch_unwind, then transitions to idle, notified, or complete." }
    ]
    satisfies = [ref.requirement("async_task_execution")]
    preserves = [ref.invariant("task_single_poller"), ref.invariant("task_freed_exactly_once")]
}

ael.Flow("async_task_abort") {
    title = "Remote task abort"
    mode = "pipeline"
    trigger = ref.component("task_core").operation("abort")
    statement = "Marks a live task cancelled from any thread and hands teardown to its owning scheduler so `!Send` futures drop on their owner thread."
    steps = [
        ael.Step(ref.component("task_core").operation("abort")) { action = "Sets CANCELLED and submits a Notified ref if the task was idle." }
        ael.Step(ref.component("task_core").operation("poll")) { action = "The owning scheduler observes CANCELLED, drops the future under catch_unwind, and publishes JoinError::Cancelled." }
    ]
    preserves = [ref.invariant("task_single_poller"), ref.invariant("local_tasks_stay_on_owner_thread")]
}

ael.Flow("driver_turn") {
    title = "Layered driver turn"
    mode = "loop"
    trigger = "A scheduler thread finds no runnable task (or reaches its maintenance tick) and parks on its driver."
    statement = "One park services timers, child reaping, signals, and I/O readiness in fixed nesting order, waking the tasks they unblock."
    steps = [
        ael.Step(ref.component("time_driver").operation("park")) { action = "Computes the next wheel expiration, parks the inner driver for at most that long, then fires expired timers." }
        ael.Step(ref.component("process").operation("reap_orphans")) { action = "After the inner park returns, try-waits queued orphan children if SIGCHLD fired." }
        ael.Step(ref.component("signal").operation("dispatch_signals")) { action = "Drains the self-pipe and broadcasts pending signal events to registered listeners." }
        ael.Step(ref.component("io_driver").operation("turn")) { action = "Blocks in mio `poll` and dispatches readiness to ScheduledIo slots, waking waiters." }
    ]
    satisfies = [ref.requirement("nonblocking_network_io"), ref.requirement("timers"), ref.requirement("os_signals_and_processes")]
    preserves = [ref.invariant("stale_readiness_discarded")]
}

ael.Flow("runtime_shutdown") {
    title = "Runtime shutdown"
    mode = "recovery"
    trigger = ref.component("runtime").operation("shutdown")
    recovers = [
        ref.component("task_core").state("owned_tasks")
        ref.component("blocking_pool").state("pool_shared")
    ]
    statement = "Dropping or shutting down a Runtime closes task intake, cancels every owned task, drains queues, stops drivers, and waits (optionally bounded) for blocking threads."
    steps = [
        ael.Step(ref.component("thread_pool").operation("close")) { action = "Closes the inject queue and wakes every worker (multi-thread)." }
        ael.Step(ref.component("task_core").operation("shutdown_all")) { action = "Closes OwnedTasks then cancels each task, storing `JoinError::Cancelled`." }
        ael.Step(ref.component("thread_pool").operation("finalize_shutdown")) { action = "The last worker drains every local queue and the inject queue, then shuts down the driver." }
        ael.Step(ref.component("time_driver").operation("shutdown")) { action = "Marks the timer shut down and fires every pending timer with a shutdown error." }
        ael.Step(ref.component("blocking_pool").operation("shutdown")) { action = "Flags shutdown, cancels queued blocking tasks, and waits up to the timeout for running ones." }
        ael.Step(ref.component("io_driver").operation("shutdown")) { action = "On driver drop, wakes every registered resource so pending operations fail with 'IO driver has terminated'." }
    ]
    preserves = [ref.invariant("shutdown_cancels_all_tasks"), ref.invariant("driver_shutdown_wakes_waiters")]
}
