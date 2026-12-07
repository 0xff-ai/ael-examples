# Runtime facade, thread-local context, configuration, blocking pool, public task API, and blocking shim.

import ael
import ael.impl
import ael.ref
import ext

# ===================================================================
# Runtime facade
# ===================================================================

ael.Component("runtime") {
    title = "Runtime facade"
    parent = ref.component("tokio")
    runtime = "in_process_library; threads created only through blocking_pool"
    statement = "Builds a Runtime from `Builder`, composes the driver stack, selects a scheduler flavor, and exposes `Handle` plus the thread-local runtime context."
    implements = [ref.interface("tokio_public_api")]
    consumes = [ref.interface("park_trait")]
    uses = [
        ael.Use(ref.component("task_core")) { purpose = "JoinHandle/Task types and OwnedTasks." }
        ael.Use(ref.component("basic_scheduler")) { purpose = "Current-thread flavor." }
        ael.Use(ref.component("thread_pool")) { purpose = "Multi-thread flavor." }
        ael.Use(ref.component("blocking_pool")) { purpose = "spawn_blocking and hosting every runtime thread." }
        ael.Use(ref.component("io_driver")) { purpose = "Innermost driver layer when `enable_io` is set." }
        ael.Use(ref.component("signal")) { purpose = "Unix signal driver layered on the I/O driver." }
        ael.Use(ref.component("process")) { purpose = "Orphan-reaping driver layered on the signal driver." }
        ael.Use(ref.component("time_driver")) { purpose = "Outermost driver layer when `enable_time` is set." }
        ael.Use(ref.component("time")) { purpose = "Clock creation (pausable only for current_thread)." }
        ael.Use(ref.component("park")) { purpose = "Park trait and ParkThread fallback when I/O is disabled." }
        ael.Use(ref.component("coop")) { purpose = "`block_on_timeout` polls under a budget." }
        ael.Use(ref.component("sync")) { purpose = "`Notify` hands the current-thread core between block_on callers; oneshot signals blocking-pool shutdown." }
        ael.Use(ref.component("task_api")) { purpose = "Re-exports `JoinHandle` and invokes `task::spawn` paths." }
        ael.Use(ref.component("util")) { purpose = "AtomicCell, error strings, and tracing helpers." }
        ael.Use(ref.component("loom")) { purpose = "Mutex, Condvar, and atomics." }
        ael.Use(ref.component("future")) { purpose = "poll_fn in block_on." }
    ]
    forbids = [
        ael.Forbid(ref.component("tokio_test")) { reason = "Production runtime code never depends on the test-helper crate." }
        ael.Forbid(ref.component("mio_crate")) { reason = "OS readiness stays behind io_driver; schedulers only see the Park trait." }
    ]
    satisfies = [ref.requirement("async_task_execution")]
    preserves = [ref.invariant("no_nested_blocking_runtime")]
}

impl.Bind(ref.component("runtime")) {
    owns = [impl.glob("tokio/src/runtime/**", purpose = "Runtime builder, driver composition, thread-local context, schedulers, task cell, and blocking pool.")]
    code = [
        impl.file("tokio/src/runtime/mod.rs", purpose = "Public `Runtime` facade, `block_on`, `spawn`, and shutdown entrypoints.")
        impl.symbol("builder::Builder", purpose = "Configures scheduler flavor, driver flags, worker count, and blocking-pool limits.")
        impl.symbol("handle::Handle", purpose = "Cloneable handle to a runtime's spawner and driver handles.")
    ]
}

# -------------------------------------------------------------------
# Configuration
# -------------------------------------------------------------------

ael.Config(ref.component("runtime"), "flavor") {
    title = "Scheduler flavor"
    set_at = "boot"
    values = ["current_thread", "multi_thread"]
    default = "multi_thread"
    statement = "Scheduler flavor chosen by `Builder::new_current_thread` or `new_multi_thread` (`Runtime::new` and `#[tokio::main]` default to `multi_thread`)."
    description = "`#[tokio::test]` defaults to `current_thread`. `multi_thread` requires the `rt-multi-thread` feature."
}

ael.Config(ref.component("runtime"), "enable_io") {
    title = "Enable I/O driver"
    set_at = "boot"
    values = ["off", "on"]
    default = "off"
    statement = "`Builder::enable_io` builds the I/O, signal, and process driver layers; otherwise a `ParkThread` stands in."
    description = "Using net, process, or signal types without it panics: 'A Tokio 1.x context was found, but IO is disabled'."
}

ael.Config(ref.component("runtime"), "enable_time") {
    title = "Enable time driver"
    set_at = "boot"
    values = ["off", "on"]
    default = "off"
    statement = "`Builder::enable_time` wraps the driver stack in the timer-wheel driver; otherwise timers panic with 'timers are disabled'."
}

ext.FeatureFlag(ref.component("runtime"), "tokio_unstable") {
    title = "Tokio unstable flag"
    set_at = "compile"
    values = ["off", "on"]
    default = "off"
    cargo_feature = "--cfg tokio_unstable"
    unstable = True
    statement = "`RUSTFLAGS=--cfg tokio_unstable` exposes runtime stats, `task::Builder`, and tracing instrumentation outside 1.x semver guarantees."
}

# -------------------------------------------------------------------
# Thread-local context state
# -------------------------------------------------------------------

ael.State(ref.component("runtime"), "current_handle") {
    title = "Thread-local handle"
    form = "model"
    persistence = "memory"
    access = "shared_read"
    concurrency = "single_owner"
    statement = "Thread-local `CONTEXT: RefCell<Option<Handle>>` naming the runtime whose spawner and driver handles this thread uses."
}

impl.Bind(ref.component("runtime").state("current_handle")) {
    code = [
        impl.symbol("enter", file = "tokio/src/runtime/context.rs", purpose = "Installs the runtime `Handle` into thread-local `CONTEXT` for `Handle::enter`, `Runtime::enter`, and worker or blocking thread startup.")
        impl.symbol("EnterGuard::drop", file = "tokio/src/runtime/context.rs", purpose = "Restores the previous thread-local `CONTEXT` handle when the enter guard drops.")
        impl.symbol("try_current", file = "tokio/src/runtime/context.rs", purpose = "Reads thread-local `CONTEXT` via `try_with`, surfacing destroyed thread-locals as `TryCurrentError::ThreadLocalDestroyed`.")
    ]
}

ael.State(ref.component("runtime"), "entered") {
    title = "Runtime entered state"
    form = "model"
    persistence = "memory"
    access = "shared_write"
    concurrency = "single_owner"
    statement = "Thread-local `ENTERED` flag recording whether this thread is driving a runtime and whether blocking is allowed."
    phases = ["not_entered", "entered_blocking_allowed", "entered_blocking_disallowed"]
    transitions = [
        ael.Transition {
            from = "not_entered"
            to = "entered_blocking_disallowed"
            via = [ref.component("runtime").operation("block_on")]
            condition = "Current-thread block_on or `future::block_on` enters with allow_blocking=false."
        }
        ael.Transition {
            from = "not_entered"
            to = "entered_blocking_allowed"
            via = [ref.component("runtime").operation("block_on")]
            condition = "Multi-thread block_on and worker threads enter with allow_blocking=true."
        }
        ael.Transition {
            from = "entered_blocking_allowed"
            to = "not_entered"
            via = [ref.component("thread_pool").operation("hand_off_core")]
            condition = "`enter::exit` clears the flag while the blocking closure runs, then restores it."
        }
        ael.Transition {
            from = "entered_blocking_disallowed"
            to = "not_entered"
            via = [ref.component("runtime").operation("block_on")]
            condition = "Enter guard dropped when block_on returns."
        }
        ael.Transition {
            from = "entered_blocking_allowed"
            to = "not_entered"
            via = [ref.component("runtime").operation("block_on")]
            condition = "Enter guard dropped when block_on returns."
        }
    ]
    preserves = [ref.invariant("no_nested_blocking_runtime")]
}

impl.Bind(ref.component("runtime").state("entered")) {
    code = [
        impl.symbol("EnterContext", file = "tokio/src/runtime/enter.rs", purpose = "Thread-local `ENTERED` state tracking whether the thread drives a runtime and permits blocking.")
        impl.file("tokio/src/runtime/enter.rs", purpose = "Manages `try_enter`, `exit` (for `block_in_place`), and `Enter` drop restoration across runtime entrypoints and shutdown waits.")
    ]
}

# -------------------------------------------------------------------
# Operations
# -------------------------------------------------------------------

ael.Operation(ref.component("runtime"), "build") {
    title = "Build runtime"
    interface = ref.interface("tokio_public_api")
    statement = "Creates the driver stack from the `enable_*` flags, the chosen scheduler, and the blocking pool, and for `multi_thread` launches workers."
    when = [ael.ConfigGate { config = ref.component("tokio").config("rt"), any_of = ["on"] }]
    effects = ["allocates"]
    pre = ["`rt-multi-thread` is enabled when constructing a `multi_thread` builder, and `worker_threads > 0`."]
    post = ["Returns a Runtime whose Handle carries spawner, io/signal/time handles, clock, and blocking spawner."]
    errors = {
        IoError = "Creating the mio Poll, its waker, or the signal self-pipe failed; nothing is leaked."
    }
}

impl.Bind(ref.component("runtime").operation("build")) {
    code = [
        impl.symbol("Builder::build", purpose = "Dispatches runtime construction; multi-thread sizes the blocking pool at `max_blocking_threads + worker_threads` because workers run on the blocking pool.")
        impl.symbol("Builder::build_basic_runtime", purpose = "Builds the `current_thread` runtime and enables pausable virtual time only for this flavor.")
        impl.symbol("Driver::new", file = "tokio/src/runtime/driver.rs", purpose = "Assembles the nested `TimeDriver<Either<ProcessDriver<SignalDriver<IoDriver>>, ParkThread>>` stack from `enable_io`/`enable_time`.")
    ]
}

ael.Operation(ref.component("runtime"), "block_on") {
    title = "Runtime block on"
    interface = ref.interface("tokio_public_api")
    statement = "Enters the runtime context and blocks the calling thread until the future completes, driving the scheduler when it is `current_thread`."
    calls = [ref.component("basic_scheduler").operation("block_on"), ref.component("park").operation("block_on_thread")]
    reads = [ref.component("runtime").state("current_handle")]
    writes = [ref.component("runtime").state("entered")]
    effects = ["blocking"]
    pre = ["The calling thread is not already driving a runtime (`ENTERED` is `not_entered`)."]
    post = [
        "Returns the root future's output and restores the previous thread-local `ENTERED` and `CONTEXT` state."
        "`Handle::block_on` polls its own future without taking the current-thread Core, so another `Runtime::block_on` must drive current-thread resources."
    ]
    errors = {
        NestedRuntimePanic = "Panics 'Cannot start a runtime from within a runtime' when called from inside an async context."
    }
    preserves = [ref.invariant("no_nested_blocking_runtime")]
}

impl.Bind(ref.component("runtime").operation("block_on")) {
    code = [
        impl.symbol("Handle::block_on", purpose = "Enters runtime context and polls a future to completion without acquiring the `current_thread` Core.")
        impl.symbol("enter::Enter", purpose = "RAII guard enforcing `ENTERED` exclusion and restoring thread-local state on return or unwind.")
        impl.file("tokio/src/runtime/enter.rs", purpose = "Enforces non-nested runtime entry via `try_enter` and panics on nested blocking calls.")
    ]
}

ael.Operation(ref.component("runtime"), "spawn") {
    title = "Handle spawn"
    interface = ref.interface("tokio_public_api")
    statement = "Spawns a `Send + 'static` future onto this runtime from any thread via `Handle::spawn` or `Runtime::spawn`."
    calls = [ref.component("basic_scheduler").operation("spawn"), ref.component("thread_pool").operation("bind_and_schedule")]
    effects = {forbids = ["blocking"]}
    pre = ["Future and output types are `Send + 'static`."]
    post = ["Returns a JoinHandle without synchronously polling the future; if the runtime already shut down the task is cancelled immediately and the JoinHandle yields a cancelled JoinError."]
}

impl.Bind(ref.component("runtime").operation("spawn")) {
    code = [
        impl.symbol("Handle::spawn", purpose = "Public handle entrypoint spawning `Send + 'static` futures onto the runtime from any thread.")
        impl.symbol("Spawner::spawn", file = "tokio/src/runtime/spawner.rs", purpose = "Dispatches spawn requests to the active `current_thread` or `multi_thread` scheduler.")
    ]
}

ael.Operation(ref.component("runtime"), "shutdown") {
    title = "Runtime shutdown"
    interface = ref.interface("tokio_public_api")
    statement = "`Runtime::drop`, `shutdown_timeout`, and `shutdown_background` shut the scheduler down and wait for blocking threads up to the given timeout."
    calls = [ref.component("thread_pool").operation("close"), ref.component("blocking_pool").operation("shutdown")]
    effects = ["blocking"]
    pre = ["When waiting with a non-zero timeout, the calling thread is not inside an async context where blocking is disallowed."]
    post = [
        "Every task owned by the scheduler has been cancelled and dropped (current_thread drops them inside the runtime's own context)."
        "`shutdown_background` (timeout 0) returns without waiting; still-running blocking threads are detached."
    ]
    errors = {
        DropInAsyncContext = "Panics 'Cannot drop a runtime in a context where blocking is not allowed' when the blocking wait is attempted from inside another runtime."
    }
    preserves = [ref.invariant("shutdown_cancels_all_tasks")]
}

impl.Bind(ref.component("runtime").operation("shutdown")) {
    code = [
        impl.file("tokio/src/runtime/mod.rs", purpose = "Implements `Runtime::drop`, `shutdown_timeout`, and `shutdown_background` teardown paths.")
        impl.symbol("Handle::shutdown", purpose = "Signals the scheduler to close task intake and begin teardown.")
    ]
}

ael.Invariant("no_nested_blocking_runtime") {
    title = "No nested blocking runtime"
    category = "safety"
    statement = "A thread already driving a runtime never blocks on another future: nested `block_on`, `blocking_*` sync calls, or dropping a runtime there panic with a descriptive message."
    description = "Blocking inside an async worker would deadlock the tasks that worker must poll."
    scope = [ref.component("runtime"), ref.component("blocking_pool"), ref.component("sync")]
    assumes = [ref.assumption("thread_locals_outlive_runtime_use")]
}

impl.Bind(ref.invariant("no_nested_blocking_runtime")) {
    verified_by = [
        impl.symbol("tokio::tests::task_blocking::useful_panic_message_when_dropping_rt_in_rt", purpose = "Verifies dropping a `Runtime` inside an async context panics with a descriptive message.")
        impl.file("tokio/tests/rt_handle_block_on.rs", purpose = "Integration tests verifying `Handle::block_on` rejects nested runtime entry.")
    ]
}

# ===================================================================
# Blocking pool
# ===================================================================

ael.Component("blocking_pool") {
    title = "Blocking thread pool"
    parent = ref.component("runtime")
    statement = "Elastic pool of OS threads that runs `spawn_blocking` closures, filesystem/stdio work, and the multi-thread scheduler's worker loops."
    runtime = "dedicated OS threads named by `thread_name_fn`"
    implements = [ref.interface("schedule_trait")]
    uses = [ref.component("task_core"), ref.component("loom"), ref.component("sync"), ref.component("coop")]
    forbids = [ael.Forbid(ref.component("mio_crate")) { reason = "Blocking threads run closures; they never touch the reactor." }]
    satisfies = [ref.requirement("blocking_offload")]
    preserves = [ref.invariant("blocking_threads_bounded"), ref.invariant("blocking_shutdown_does_not_interrupt_running_work")]
}

impl.Bind(ref.component("blocking_pool")) {
    owns = [impl.glob("tokio/src/runtime/blocking/**", purpose = "Dedicated OS thread pool hosting `spawn_blocking` closures and multi-thread worker loops.")]
    code = [
        impl.symbol("pool::BlockingPool", purpose = "Owns the pool's shared queue, shutdown channel, and OS thread lifecycle.")
        impl.symbol("schedule::NoopSchedule", purpose = "No-op `Schedule` implementation for unowned blocking tasks.")
    ]
}

ael.Config(ref.component("blocking_pool"), "max_blocking_threads") {
    title = "Max blocking threads"
    set_at = "boot"
    default = "512"
    statement = "Upper bound on blocking threads spawned for `spawn_blocking` (multi-thread adds `worker_threads` on top)."
}

ael.Config(ref.component("blocking_pool"), "thread_keep_alive") {
    title = "Thread keep-alive"
    set_at = "boot"
    default = "10s"
    statement = "How long an idle blocking thread waits on the condvar before exiting."
}

ael.State(ref.component("blocking_pool"), "pool_shared") {
    title = "Blocking pool queue"
    form = "pool"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    statement = "Mutex-protected queue of pending UnownedTasks plus `num_th`, `num_idle`, `num_notify`, the shutdown flag, and worker JoinHandles."
    phases = ["running", "shutting_down"]
    transitions = [
        ael.Transition {
            from = "running"
            to = "shutting_down"
            via = [ref.component("blocking_pool").operation("shutdown")]
            condition = "First call sets `shutdown`, drops the shutdown sender, and notifies all idle threads; later calls are no-ops."
        }
    ]
    preserves = [ref.invariant("blocking_threads_bounded"), ref.invariant("blocking_shutdown_does_not_interrupt_running_work")]
}

impl.Bind(ref.component("blocking_pool").state("pool_shared")) {
    code = [impl.symbol("Shared", file = "tokio/src/runtime/blocking/pool.rs", purpose = "Mutex-guarded pending task queue and thread counters; `num_notify` tracks exact wakeups so spurious condvar wakes never pull idle threads into busy.")]
}

ael.Operation(ref.component("blocking_pool"), "spawn") {
    title = "Submit blocking task"
    statement = "Queues a blocking task, waking an idle thread or spawning a new one while `num_th < thread_cap`."
    writes = [ref.component("blocking_pool").state("pool_shared")]
    effects = ["allocates"]
    pre = ["Closure and return value are `Send + 'static`."]
    post = [
        "If every thread is busy and the cap is reached the task waits in the FIFO queue."
        "New threads enter the spawning runtime's context before running tasks."
    ]
    errors = {
        ShutDown = "After shutdown the task is cancelled immediately (`JoinError::Cancelled`) and never queued."
    }
    preserves = [ref.invariant("blocking_threads_bounded"), ref.invariant("blocking_shutdown_does_not_interrupt_running_work")]
}

impl.Bind(ref.component("blocking_pool").operation("spawn")) {
    code = [
        impl.symbol("pool::Spawner::spawn", purpose = "Enqueues an unowned blocking task, waking an idle thread or spawning one while `num_th < thread_cap`.")
        impl.symbol("pool::spawn_blocking", purpose = "Convenience entrypoint submitting a blocking closure to the current runtime's blocking pool.")
    ]
}

ael.Operation(ref.component("blocking_pool"), "run_blocking_task") {
    title = "Run blocking task"
    statement = "A pool thread pops tasks FIFO and runs each to completion outside the lock, idling up to `keep_alive` before exiting."
    reads = [ref.component("blocking_pool").state("pool_shared")]
    writes = [ref.component("blocking_pool").state("pool_shared")]
    effects = ["blocking"]
    pre = ["Executing on a dedicated blocking-pool worker thread."]
    post = ["A started closure runs until return or panic; queued tasks drained during shutdown are cancelled."]
    preserves = [ref.invariant("blocking_shutdown_does_not_interrupt_running_work")]
}

impl.Bind(ref.component("blocking_pool").operation("run_blocking_task")) {
    code = [
        impl.symbol("pool::Inner::run", purpose = "Worker thread loop popping FIFO tasks, cancelling queued tasks on shutdown, and asserting `num_idle` accounting on exit.")
        impl.symbol("BlockingTask::poll", file = "tokio/src/runtime/blocking/task.rs", purpose = "Executes a blocking closure once with cooperative budgeting disabled.")
    ]
}

ael.Operation(ref.component("blocking_pool"), "shutdown") {
    title = "Shutdown blocking pool"
    statement = "Marks the pool shut down, wakes idle threads, and waits for all threads to exit up to an optional timeout before joining them."
    writes = [ref.component("blocking_pool").state("pool_shared")]
    effects = ["blocking"]
    pre = ["When timeout is non-zero, the caller is not inside a runtime context forbidding blocking."]
    post = ["Idempotent; returns immediately when timeout is zero, otherwise joins worker threads only if they all exited in time."]
    errors = {
        DropInAsyncContext = "Panics when the wait would block a thread already driving a runtime (unless already panicking)."
    }
    preserves = [ref.invariant("no_nested_blocking_runtime"), ref.invariant("blocking_shutdown_does_not_interrupt_running_work")]
}

impl.Bind(ref.component("blocking_pool").operation("shutdown")) {
    code = [
        impl.symbol("BlockingPool::shutdown", purpose = "Marks the pool shut down, wakes all idle threads, and joins exited worker threads within the timeout.")
        impl.symbol("shutdown::Receiver::wait", purpose = "Waits for blocking threads to finish up to the timeout and enforces `ENTERED` non-blocking checks.")
    ]
    verified_by = [impl.symbol("tokio::tests::task_blocking::can_shutdown_with_zero_timeout_in_runtime", purpose = "Verifies zero-timeout shutdown returns without panicking inside an async runtime.")]
}

ael.Invariant("blocking_threads_bounded") {
    title = "Blocking threads bounded"
    category = "safety"
    statement = "The blocking pool never runs more than `thread_cap` threads; excess work queues FIFO instead of spawning."
    scope = [ref.component("blocking_pool")]
    bounds = [ael.Bound { measure = ref.measure("blocking_thread_cap"), op = "<=", limit = 512, workload = "default Builder configuration" }]
}

impl.Bind(ref.invariant("blocking_threads_bounded")) {
    verified_by = [
        impl.symbol("tokio::tests::rt_threaded::max_blocking_threads", purpose = "Verifies concurrent `spawn_blocking` calls never exceed `max_blocking_threads`.")
        impl.symbol("tokio::src::runtime::tests::loom_blocking::blocking_shutdown", purpose = "Loom test checking blocking-pool thread accounting and shutdown races.")
    ]
}

ael.Invariant("blocking_shutdown_does_not_interrupt_running_work") {
    title = "Running blocking work completes"
    category = "safety"
    statement = "Closing the blocking pool rejects new submissions and cancels queued work while allowing already-started closures to run to completion."
    scope = [ref.component("blocking_pool")]
}

impl.Bind(ref.invariant("blocking_shutdown_does_not_interrupt_running_work")) {
    verified_by = [
        impl.file("tokio/tests/rt_handle_block_on.rs", purpose = "Verifies shutdown behavior across runtime handles and blocking waits.")
        impl.symbol("tokio::src::runtime::tests::loom_blocking::blocking_shutdown", purpose = "Loom model check for racing blocking submissions against pool shutdown.")
    ]
}

ael.Decision("blocking_pool_hosts_workers") {
    title = "Blocking pool hosts workers"
    statement = "Multi-thread worker loops are launched as blocking-pool tasks, so every runtime thread comes from one pool."
    rationale = "`block_in_place` hands a worker's core to a fresh blocking thread; reusing the pool gives that handoff thread naming, start/stop callbacks, and shutdown joining for free."
    governs = [ref.component("blocking_pool"), ref.component("thread_pool")]
    rejected_alternatives = {
        separate_worker_threads = "Dedicated worker threads would need a second spawn/join/shutdown path and could not absorb block_in_place handoff threads."
    }
}

ael.Tradeoff("blocking_thread_keep_alive") {
    title = "Blocking thread keep-alive"
    statement = "Idle blocking threads linger for `keep_alive` (10s) instead of exiting immediately."
    rationale = "Bursty fs and `spawn_blocking` workloads avoid paying OS thread creation per call."
    via = [ref.component("blocking_pool").config("thread_keep_alive")]
    sides = [
        ael.TradeoffSide { item = ref.requirement("blocking_offload"), direction = "improves", explanation = "Reuses warm threads for back-to-back blocking calls." }
        ael.TradeoffSide { item = ref.invariant("blocking_threads_bounded"), direction = "degrades", explanation = "Idle threads hold stacks and count toward the cap until they time out.", measures = [ref.measure("blocking_thread_cap")] }
    ]
}

ael.Flow("blocking_task_handoff") {
    title = "Blocking task handoff"
    mode = "pipeline"
    trigger = ref.component("task_api").operation("spawn_blocking")
    statement = "Hands a synchronous closure off to the blocking pool and delivers its result or cancellation via JoinHandle."
    steps = [
        ael.Step(ref.component("task_api").operation("spawn_blocking")) { action = "Reads the current runtime handle and submits the closure." }
        ael.Step(ref.component("blocking_pool").operation("spawn")) { action = "Enqueues the task and wakes an idle thread or spawns within `thread_cap`." }
        ael.Step(ref.component("blocking_pool").operation("run_blocking_task")) { action = "A pool thread runs the closure to completion outside the lock and resolves the JoinHandle." }
    ]
    satisfies = [ref.requirement("blocking_offload")]
    preserves = [ref.invariant("blocking_threads_bounded"), ref.invariant("blocking_shutdown_does_not_interrupt_running_work")]
}

# ===================================================================
# Public task API
# ===================================================================

ael.Component("task_api") {
    title = "Public task API"
    parent = ref.component("tokio")
    statement = "Public `tokio::task` module: `spawn`, `spawn_blocking`, `block_in_place`, `LocalSet`/`spawn_local`, `yield_now`, `task_local!`, and `unconstrained`."
    implements = [ref.interface("tokio_public_api"), ref.interface("schedule_trait")]
    uses = [
        ael.Use(ref.component("runtime")) { purpose = "Reads the thread-local spawner and re-exports JoinHandle/JoinError." }
        ael.Use(ref.component("task_core")) { purpose = "LocalOwnedTasks and task binding for LocalSet." }
        ael.Use(ref.component("thread_pool")) { purpose = "`block_in_place` delegates to the multi-thread worker handoff." }
        ael.Use(ref.component("blocking_pool")) { purpose = "`spawn_blocking`." }
        ael.Use(ref.component("coop")) { purpose = "`unconstrained` and LocalSet budgeting." }
        ael.Use(ref.component("sync")) { purpose = "AtomicWaker wakes the LocalSet from remote threads." }
        ael.Use(ref.component("util")) { purpose = "VecDequeCell and tracing helpers." }
        ael.Use(ref.component("loom")) { purpose = "Mutex and Arc." }
    ]
    forbids = [
        ael.Forbid(ref.component("time")) { reason = "Task spawning and local sets do not depend on timers." }
        ael.Forbid(ref.component("mio_crate")) { reason = "Task API never touches the reactor." }
    ]
    satisfies = [ref.requirement("async_task_execution")]
    preserves = [ref.invariant("local_tasks_stay_on_owner_thread")]
}

impl.Bind(ref.component("task_api")) {
    owns = [impl.glob("tokio/src/task/**", purpose = "Public `tokio::task` spawning, `LocalSet`, `yield_now`, `task_local!`, and `unconstrained` APIs.")]
    code = [impl.symbol("local::LocalSet::run_until", purpose = "Drives a future alongside `!Send` local tasks on the current thread.")]
}

ael.Operation(ref.component("task_api"), "spawn") {
    title = "Spawn task"
    interface = ref.interface("tokio_public_api")
    statement = "`tokio::spawn` boxes futures larger than 2 KiB in debug builds and spawns onto the runtime found in the thread-local context."
    calls = [ref.component("runtime").operation("spawn")]
    reads = [ref.component("runtime").state("current_handle")]
    effects = {forbids = ["blocking"]}
    when = [ael.ConfigGate { config = ref.component("tokio").config("rt"), any_of = ["on"] }]
    pre = ["Called from within an entered runtime context (worker, `block_on`, or `Handle::enter`) with a `Send + 'static` future."]
    post = ["Returns a JoinHandle without polling the future synchronously."]
    errors = {
        NoContext = "Panics with `CONTEXT_MISSING_ERROR` when no runtime is entered on this thread."
    }
    satisfies = [ref.requirement("async_task_execution")]
}

impl.Bind(ref.component("task_api").operation("spawn")) {
    code = [impl.file("tokio/src/task/spawn.rs", purpose = "Public `tokio::spawn` boxing oversized debug futures and forwarding to the thread-local runtime handle.")]
}

ael.Operation(ref.component("task_api"), "spawn_blocking") {
    title = "Spawn blocking closure"
    interface = ref.interface("tokio_public_api")
    statement = "Runs a blocking closure on the current runtime's blocking pool and returns a JoinHandle for its result."
    calls = [ref.component("blocking_pool").operation("spawn")]
    reads = [ref.component("runtime").state("current_handle")]
    pre = ["Called from within an entered runtime context with a `Send + 'static` closure."]
    post = ["Returns a JoinHandle independently of when a pool thread begins running the closure."]
    errors = {
        NoContext = "Panics with `CONTEXT_MISSING_ERROR` when no runtime is entered on this thread."
    }
    satisfies = [ref.requirement("blocking_offload")]
}

impl.Bind(ref.component("task_api").operation("spawn_blocking")) {
    code = [impl.file("tokio/src/task/blocking.rs", purpose = "Public `spawn_blocking` entrypoint forwarding closures to the entered runtime's blocking pool.")]
}

ael.Operation(ref.component("task_api"), "block_in_place") {
    title = "Block in place"
    interface = ref.interface("tokio_public_api")
    statement = "Runs a blocking closure on the current multi-thread worker after handing the worker's core to a new blocking thread."
    calls = [ref.component("thread_pool").operation("hand_off_core")]
    effects = ["blocking"]
    pre = ["Not on a `current_thread` runtime or inside a `LocalSet` (`ENTERED` allows blocking)."]
    post = [
        "The coop budget is unconstrained while the closure runs and restored afterwards."
        "On return the thread tries to reclaim its core; if another thread took it the task continues without a core."
    ]
    errors = {
        CurrentThreadPanic = "Panics 'can call blocking only when running on the multi-threaded runtime'."
    }
}

impl.Bind(ref.component("task_api").operation("block_in_place")) {
    code = [impl.file("tokio/src/task/blocking.rs", purpose = "Public `block_in_place` delegating worker-core handoff to the multi-thread scheduler.")]
}

ext.LocalTaskOperation(ref.component("task_api"), "spawn_local") {
    title = "Spawn local task"
    interface = ref.interface("tokio_public_api")
    executor = "localset_thread"
    task_actions = ["bind", "schedule"]
    cross_thread_safe = False
    loom_tested = True
    statement = "Spawns a `!Send` future onto the `LocalSet` currently running on this thread."
    calls = [ref.component("task_core").operation("bind")]
    when = [ael.ConfigGate { config = ref.component("tokio").config("rt"), any_of = ["on"] }]
    pre = ["Called while a `LocalSet` is actively driven on this thread (`run_until`, `block_on`, or awaited), or via `LocalSet::spawn_local` on the owning thread."]
    post = ["The future is only ever polled or dropped on the `LocalSet` owner thread; remaining tasks resume if the set is driven again."]
    errors = {
        NoLocalSet = "Panics '`spawn_local` called from outside of a `task::LocalSet`'."
    }
    preserves = [ref.invariant("local_tasks_stay_on_owner_thread")]
}

impl.Bind(ref.component("task_api").operation("spawn_local")) {
    code = [
        impl.symbol("local::LocalSet::spawn_local", purpose = "Binds a `!Send` future into `LocalOwnedTasks` and pushes it onto the owner thread's local queue.")
        impl.symbol("local::LocalSet::tick", purpose = "Polls queued `!Send` tasks on the `LocalSet` owner thread and drains remotely woken tasks.")
        impl.symbol("Shared::schedule", file = "tokio/src/task/local.rs", purpose = "Routes cross-thread wakeups into a mutex-protected remote queue drained only by the `LocalSet` owner.")
    ]
}

ael.Invariant("local_tasks_stay_on_owner_thread") {
    title = "LocalSet thread affinity"
    category = "safety"
    statement = "A `!Send` task bound to a `LocalOwnedTasks` is only polled or dropped on the thread that owns that `LocalSet`."
    description = "Tasks still bound when the set drops without draining are leaked rather than dropped on a non-owning thread."
    scope = [ref.component("task_api"), ref.component("task_core")]
}

impl.Bind(ref.invariant("local_tasks_stay_on_owner_thread")) {
    verified_by = [
        impl.symbol("tokio::tests::task_local_set::all_spawns_are_local", purpose = "Verifies all tasks spawned into a `LocalSet` run on the owning thread.")
        impl.symbol("tokio::tests::task_local_set::drop_cancels_remote_tasks", purpose = "Verifies dropping a `LocalSet` cancels and drops remotely woken tasks on the owner thread.")
        impl.symbol("tokio::src::runtime::tests::loom_local::wake_during_shutdown", purpose = "Loom check verifying remote wakes racing `LocalSet` shutdown preserve thread affinity.")
        impl.symbol("tokio::tests::task_abort::remote_abort_local_set_3929", purpose = "Regression test ensuring remote `JoinHandle::abort` drops `!Send` futures on the `LocalSet` thread.")
    ]
}

# ===================================================================
# Blocking shim (crate root)
# ===================================================================

ael.Component("blocking_shim") {
    title = "Blocking feature shim"
    parent = ref.component("tokio")
    visibility = "internal"
    statement = "Single internal entry through which `net`, `fs`, and `io-std` reach `spawn_blocking` without depending on the runtime module."
    uses = [
        ael.Use(ref.component("runtime")) { purpose = "Re-exports `runtime::spawn_blocking` and `task::JoinHandle`." }
        ael.Use(ref.component("blocking_pool")) { purpose = "The re-exported function queues work on the blocking pool." }
    ]
}

impl.Bind(ref.component("blocking_shim")) {
    owns = [impl.glob("tokio/src/blocking.rs", purpose = "Feature-gated shim decoupling `net`, `fs`, and `io-std` from `runtime`.")]
    code = [impl.file("tokio/src/blocking.rs", purpose = "Re-exports `runtime::spawn_blocking` and `JoinHandle` under `rt`, or stubs that panic when `rt` is disabled so resource modules still compile.")]
}

ael.Operation(ref.component("blocking_shim"), "spawn_blocking") {
    title = "Shim spawn blocking"
    statement = "Forwards a blocking closure to the current runtime's blocking pool, or panics when compiled without `rt`."
    calls = [ref.component("blocking_pool").operation("spawn")]
    pre = ["Built with the `rt` feature and called inside an entered runtime context."]
    post = ["Submits the closure to the blocking pool and returns its `JoinHandle`."]
    errors = {
        NoRt = "Panics 'requires the `rt` Tokio feature flag' when the crate is built without `rt`."
    }
    satisfies = [ref.requirement("blocking_offload")]
}

impl.Bind(ref.component("blocking_shim").operation("spawn_blocking")) {
    code = [impl.file("tokio/src/blocking.rs", purpose = "Forwards blocking closures to `blocking_pool` when `rt` is enabled, or panics without `rt`.")]
}
