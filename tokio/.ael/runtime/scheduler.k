# Current-thread (basic) scheduler and multi-thread work-stealing scheduler.

import ael
import ael.impl
import ael.ref
import ext

# ===================================================================
# Current-thread scheduler
# ===================================================================

ael.Component("basic_scheduler") {
    title = "Current-thread scheduler"
    parent = ref.component("runtime")
    visibility = "internal"
    runtime = "runs on whichever thread currently holds its Core inside `block_on`"
    statement = "Single-threaded executor: the thread inside `block_on` owns the Core (local VecDeque plus driver) and alternates between the block_on future, queued tasks, and the driver."
    implements = [ref.interface("schedule_trait")]
    consumes = [ref.interface("park_trait")]
    uses = [ref.component("task_core"), ref.component("coop"), ref.component("park"), ref.component("sync"), ref.component("util"), ref.component("loom"), ref.component("future")]
    forbids = [ael.Forbid(ref.component("thread_pool")) { reason = "The two flavors are independent; shared logic lives in task_core." }]
    preserves = [
        ref.invariant("current_thread_driver_ownership")
        ref.invariant("shutdown_cancels_all_tasks")
        ref.invariant("coop_budget_bounds_task_poll")
        ref.invariant("no_task_starvation")
    ]
}

impl.Bind(ref.component("basic_scheduler")) {
    owns = [impl.glob("tokio/src/runtime/basic_scheduler.rs", purpose = "Single-threaded `current_thread` scheduler, local/remote queues, and Core ownership handoff.")]
    code = [
        impl.symbol("BasicScheduler", purpose = "Owns the `AtomicCell<Core>`, remote queue, and `Notify` coordinating concurrent `block_on` callers.")
        impl.symbol("CoreGuard", purpose = "RAII guard holding the scheduler Core during `block_on` and returning it via `Notify` on drop or panic.")
    ]
}

ael.State(ref.component("basic_scheduler"), "core") {
    title = "Current-thread core"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "`AtomicCell<Core>` holding the local run queue, tick counter, and driver; whoever takes it is the only thread running tasks."
    phases = ["parked_in_cell", "held_by_block_on"]
    transitions = [
        ael.Transition {
            from = "parked_in_cell"
            to = "held_by_block_on"
            via = [ref.component("basic_scheduler").operation("block_on")]
            condition = "`take_core` succeeds."
        }
        ael.Transition {
            from = "held_by_block_on"
            to = "parked_in_cell"
            via = [ref.component("basic_scheduler").operation("block_on")]
            condition = "CoreGuard drop (also on panic) puts the Core back and `notify_one`s waiting block_on callers."
        }
    ]
    preserves = [ref.invariant("current_thread_driver_ownership")]
}

impl.Bind(ref.component("basic_scheduler").state("core")) {
    code = [
        impl.symbol("Core", file = "tokio/src/runtime/basic_scheduler.rs", purpose = "Single-owner local run queue, tick counter, and driver stack held inside `AtomicCell`.")
        impl.symbol("CoreGuard::drop", file = "tokio/src/runtime/basic_scheduler.rs", purpose = "Returns `Core` to the cell even on panic and wakes one waiting `block_on` caller via `Notify`.")
    ]
}

ael.Operation(ref.component("basic_scheduler"), "block_on") {
    title = "Current-thread block on"
    statement = "Takes the Core and loops: poll the `block_on` future when woken, run up to 61 queued tasks per tick, then yield to the driver."
    reads = [ref.component("basic_scheduler").state("core")]
    writes = [ref.component("basic_scheduler").state("core")]
    calls = [ref.component("task_core").operation("poll"), ref.component("coop").operation("poll_proceed")]
    effects = ["blocking"]
    when = [ael.ConfigGate { config = ref.component("runtime").config("flavor"), any_of = ["current_thread"] }]
    pre = ["Entered through `Runtime::block_on` from a thread where blocking is permitted."]
    post = ["Returns the root future's output; the Core is returned to its cell even if the future panics."]
    preserves = [ref.invariant("current_thread_driver_ownership"), ref.invariant("coop_budget_bounds_task_poll")]
}

impl.Bind(ref.component("basic_scheduler").operation("block_on")) {
    code = [
        impl.symbol("BasicScheduler::block_on", purpose = "Acquires `Core` or waits on `Notify` for either `Core` availability or root-future completion.")
        impl.symbol("CoreGuard::block_on", purpose = "Main single-thread loop alternating root future polls, queued tasks, and driver yields.")
        impl.symbol("REMOTE_FIRST_INTERVAL", file = "tokio/src/runtime/basic_scheduler.rs", purpose = "Every 31st tick checks the remote queue before the local queue to prevent starvation.")
        impl.symbol("Context::park", file = "tokio/src/runtime/basic_scheduler.rs", purpose = "Parks on the driver when idle, invoking `before_park` and `after_unpark` hooks.")
    ]
}

ael.Operation(ref.component("basic_scheduler"), "spawn") {
    title = "Current-thread spawn"
    interface = ref.interface("schedule_trait")
    statement = "Binds a task to the scheduler's `OwnedTasks` and schedules it locally when on the Core's thread, else onto the remote queue with an unpark."
    calls = [ref.component("task_core").operation("bind")]
    effects = {forbids = ["blocking"]}
    pre = ["Task future is `Send + 'static`."]
    post = ["If the remote queue is `None` (runtime dropped) the notification is discarded."]
}

impl.Bind(ref.component("basic_scheduler").operation("spawn")) {
    code = [impl.symbol("Spawner::spawn", file = "tokio/src/runtime/basic_scheduler.rs", purpose = "Binds a task to `OwnedTasks` and pushes locally or onto the mutex-protected remote queue with a driver unpark.")]
}

ael.Operation(ref.component("basic_scheduler"), "shutdown") {
    title = "Current-thread shutdown"
    statement = "`BasicScheduler::drop` takes the Core, closes and cancels `OwnedTasks`, drains the local queue, then replaces the remote queue with `None`."
    calls = [ref.component("task_core").operation("shutdown_all")]
    pre = ["No `block_on` caller still holds the Core."]
    post = ["Asserts `OwnedTasks` is empty; task destructors run inside the runtime's own context guard."]
    errors = {
        CoreMissing = "Panics 'Oh no! We never placed the Core back' unless the thread is already panicking."
    }
    preserves = [ref.invariant("shutdown_cancels_all_tasks")]
}

impl.Bind(ref.component("basic_scheduler").operation("shutdown")) {
    code = [impl.symbol("BasicScheduler::drop", purpose = "Reclaims `Core`, closes and cancels `OwnedTasks`, drains local tasks inside context, and closes the remote queue.")]
}

ael.Invariant("current_thread_driver_ownership") {
    title = "Current-thread driver ownership"
    category = "liveness"
    statement = "Tasks spawned onto a `current_thread` runtime make progress only while a `Runtime::block_on` caller actively drives the Core."
    scope = [ref.component("basic_scheduler"), ref.component("runtime")]
    when = [ael.ConfigGate { config = ref.component("runtime").config("flavor"), any_of = ["current_thread"] }]
}

impl.Bind(ref.invariant("current_thread_driver_ownership")) {
    verified_by = [impl.symbol("tokio::tests::rt_basic::spawned_task_does_not_progress_without_block_on", purpose = "Verifies tasks spawned on `current_thread` stay idle until `Runtime::block_on` drives the Core.")]
}

# ===================================================================
# Multi-thread work-stealing scheduler
# ===================================================================

ael.Component("thread_pool") {
    title = "Work-stealing scheduler"
    parent = ref.component("runtime")
    runtime = "N worker threads hosted by blocking_pool; each holds a Core while running"
    statement = "Work-stealing scheduler: each worker owns a Core with a LIFO slot and a 256-slot lock-free local queue; idle workers steal half of a peer's queue or pop the shared inject queue."
    implements = [ref.interface("schedule_trait")]
    consumes = [ref.interface("park_trait")]
    uses = [ref.component("task_core"), ref.component("blocking_pool"), ref.component("coop"), ref.component("park"), ref.component("util"), ref.component("loom"), ref.component("future")]
    forbids = [
        ael.Forbid(ref.component("task_api")) { reason = "The scheduler sits below the public task API." }
        ael.Forbid(ref.component("basic_scheduler")) { reason = "The two flavors are independent; shared logic lives in task_core." }
    ]
    preserves = [
        ref.invariant("shutdown_cancels_all_tasks")
        ref.invariant("coop_budget_bounds_task_poll")
        ref.invariant("no_task_starvation")
        ref.invariant("run_queue_capacity_bound")
    ]
}

impl.Bind(ref.component("thread_pool")) {
    owns = [
        impl.glob("tokio/src/runtime/thread_pool/**", purpose = "Multi-thread work-stealing worker loops, idle coordinator, and `block_in_place` core handoff.")
        impl.glob("tokio/src/runtime/queue.rs", purpose = "Fixed 256-slot single-producer multi-stealer local run queue.")
        impl.glob("tokio/src/runtime/park.rs", purpose = "Single-driver `Parker` letting one parked worker drive I/O and timers while peers wait on condvars.")
    ]
    code = [
        impl.symbol("worker::Shared", purpose = "Shared multi-thread scheduler state holding remotes, inject queue, idle state, and `OwnedTasks`.")
        impl.symbol("queue::Local", purpose = "Worker-local 256-slot ring buffer with lock-free CAS stealing.")
        impl.symbol("idle::Idle", purpose = "Packed searching/unparked worker coordinator and sleeper list.")
        impl.symbol("Parker", file = "tokio/src/runtime/park.rs", purpose = "Arbitrates exclusive driver ownership among parked workers, falling back to condvars for peers.")
    ]
}

ael.Config(ref.component("thread_pool"), "worker_threads") {
    title = "Worker thread count"
    set_at = "boot"
    default = "num_cpus"
    statement = "Number of worker Cores (`Builder::worker_threads`, `#[tokio::main(worker_threads = N)]`); zero is rejected."
}

ext.AtomicBitfieldState(ref.component("thread_pool"), "local_run_queue") {
    title = "Work-stealing queue"
    form = "stream"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    word_type = "AtomicU32"
    flags = ["STEAL_HEAD_U16", "REAL_HEAD_U16", "TAIL_U16"]
    loom_verified = True
    statement = "Per-worker fixed 256-slot ring buffer: single producer (owning worker), many stealers coordinated by a packed `(steal, real)` u16 head."
    preserves = [ref.invariant("run_queue_capacity_bound")]
}

impl.Bind(ref.component("thread_pool").state("local_run_queue")) {
    code = [
        impl.symbol("queue::Local", purpose = "Worker-owned 256-slot ring buffer packing `(steal, real)` u16 heads to serialize concurrent stealers.")
        impl.symbol("Local::push_overflow", file = "tokio/src/runtime/queue.rs", purpose = "Moves half the full local queue plus the incoming task to the shared inject queue.")
    ]
}

ext.AtomicBitfieldState(ref.component("thread_pool"), "idle_workers") {
    title = "Idle worker coordinator"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    word_type = "AtomicUsize"
    flags = ["NUM_SEARCHING_LOW16", "NUM_UNPARKED_HIGH"]
    loom_verified = True
    statement = "Packed `AtomicUsize` counting searching and unparked workers plus a mutex-protected list of sleeping worker ids."
    phases = ["running", "searching", "parked"]
    transitions = [
        ael.Transition {
            from = "running"
            to = "searching"
            via = [ref.component("thread_pool").operation("run_worker")]
            condition = "Local queue and LIFO slot empty and fewer than half the workers already searching."
        }
        ael.Transition {
            from = "searching"
            to = "running"
            via = [ref.component("thread_pool").operation("run_worker")]
            condition = "Found work; if it was the last searcher another parked worker is notified."
        }
        ael.Transition {
            from = "searching"
            to = "parked"
            via = [ref.component("thread_pool").operation("run_worker")]
            condition = "No work found anywhere; the worker parks on its Parker."
        }
        ael.Transition {
            from = "parked"
            to = "searching"
            via = [ref.component("thread_pool").operation("schedule")]
            condition = "`notify_parked` unparks a sleeper, which wakes in the searching state."
        }
    ]
    preserves = [ref.invariant("no_task_starvation")]
}

impl.Bind(ref.component("thread_pool").state("idle_workers")) {
    code = [
        impl.symbol("idle::Idle", purpose = "Packed searching/unparked counter and sleeping worker list.")
        impl.symbol("Idle::transition_worker_to_searching", file = "tokio/src/runtime/thread_pool/idle.rs", purpose = "Refuses once about half the workers are searching to bound steal contention.")
        impl.symbol("Idle::notify_should_wakeup", file = "tokio/src/runtime/thread_pool/idle.rs", purpose = "Unparks a sleeper only when zero workers are searching (`SeqCst` paired).")
        impl.symbol("Shared::notify_if_work_pending", file = "tokio/src/runtime/thread_pool/worker.rs", purpose = "Re-checks all local and inject queues when the last searcher parks so pending work is never stranded.")
    ]
}

ael.Operation(ref.component("thread_pool"), "bind_and_schedule") {
    title = "Bind and schedule"
    interface = ref.interface("schedule_trait")
    statement = "Binds a new task to the pool's `OwnedTasks` and schedules the returned `Notified`."
    calls = [ref.component("task_core").operation("bind"), ref.component("thread_pool").operation("schedule")]
    effects = {forbids = ["blocking"]}
    when = [ael.ConfigGate { config = ref.component("tokio").config("rt_multi_thread"), any_of = ["on"] }]
    pre = ["Future is `Send + 'static`."]
    post = ["Returns a JoinHandle and schedules the task if `OwnedTasks` is open."]
}

impl.Bind(ref.component("thread_pool").operation("bind_and_schedule")) {
    code = [impl.symbol("Shared::bind_new_task", purpose = "Binds a new future into the pool's `OwnedTasks` and submits its initial `Notified` handle.")]
}

ael.Operation(ref.component("thread_pool"), "schedule") {
    title = "Schedule notified task"
    interface = ref.interface("schedule_trait")
    statement = "Schedules a `Notified` into the current worker's LIFO slot (displacing the previous one to the local queue) or, off-worker, into the inject queue plus `notify_parked`."
    writes = [ref.component("thread_pool").state("local_run_queue"), ref.component("task_core").state("inject_queue")]
    effects = {forbids = ["blocking"]}
    pre = ["Caller holds a `Notified` handle bound to this pool."]
    post = ["If the inject queue is closed the notification is dropped (task already cancelled by shutdown)."]
    preserves = [ref.invariant("run_queue_capacity_bound")]
}

impl.Bind(ref.component("thread_pool").operation("schedule")) {
    code = [
        impl.symbol("Shared::schedule", purpose = "Pushes remote schedules into the inject queue and unparks an idle worker if needed.")
        impl.symbol("Shared::schedule_local", purpose = "Places tasks in the worker's LIFO slot or local queue, deferring batch unparks while `core.park` is `None` inside the driver.")
        impl.symbol("Arc::yield_now", file = "tokio/src/runtime/thread_pool/worker.rs", purpose = "Schedules yielded tasks at the back of the local queue instead of the LIFO slot.")
        impl.symbol("Local::push_back", purpose = "Appends a task to the worker ring buffer, overflowing half to the inject queue when full.")
    ]
}

ael.Operation(ref.component("thread_pool"), "run_worker") {
    title = "Run worker loop"
    statement = "Worker loop: tick, run maintenance every 61 ticks, run local (LIFO first) or inject work, steal from a random peer, else park."
    reads = [ref.component("thread_pool").state("local_run_queue"), ref.component("task_core").state("inject_queue")]
    writes = [ref.component("thread_pool").state("idle_workers"), ref.component("thread_pool").state("local_run_queue")]
    calls = [ref.component("task_core").operation("poll"), ref.component("thread_pool").operation("steal"), ref.component("coop").operation("poll_proceed")]
    effects = ["blocking"]
    pre = ["Running on a blocking-pool thread that holds a multi-thread worker Core."]
    post = ["Runs until shutdown closes the inject queue, then deposits the Core via `finalize_shutdown`."]
    preserves = [ref.invariant("coop_budget_bounds_task_poll"), ref.invariant("no_task_starvation")]
}

impl.Bind(ref.component("thread_pool").operation("run_worker")) {
    code = [
        impl.symbol("worker::run", purpose = "Entry loop hosted on a blocking-pool thread that enters runtime context and drives a worker `Core`.")
        impl.symbol("Context::run", file = "tokio/src/runtime/thread_pool/worker.rs", purpose = "Main tick loop running maintenance, polling local/stolen tasks, or parking until shutdown.")
        impl.symbol("Context::run_task", file = "tokio/src/runtime/thread_pool/worker.rs", purpose = "Polls a task under `coop::budget` and drains the LIFO slot only while coop budget remains.")
        impl.symbol("Core::next_task", purpose = "Pops the inject queue first every 61st tick (`GLOBAL_POLL_INTERVAL`), otherwise drains LIFO and local queue.")
        impl.symbol("Context::maintenance", file = "tokio/src/runtime/thread_pool/worker.rs", purpose = "Polls the driver with zero timeout every 61 ticks and checks for inject-queue closure.")
    ]
}

ael.Operation(ref.component("thread_pool"), "steal") {
    title = "Steal peer work"
    statement = "Moves half of a victim's local queue into the stealer's queue in one CAS-claimed batch and returns one task to run."
    reads = [ref.component("thread_pool").state("local_run_queue")]
    writes = [ref.component("thread_pool").state("local_run_queue")]
    effects = {forbids = ["blocking", "allocates"]}
    pre = ["Destination queue is at most half full and caller is in the searching phase."]
    post = [
        "Takes ceil(n/2) of the victim's n queued tasks; aborts if the destination is more than half full."
        "If another stealer is mid-steal on the same victim (`steal != real` in the packed head) it returns `None` instead of waiting."
    ]
    preserves = [ref.invariant("run_queue_capacity_bound")]
}

impl.Bind(ref.component("thread_pool").operation("steal")) {
    code = [
        impl.symbol("Steal::steal_into", purpose = "Moves half a victim's ring buffer into the stealer's queue and returns one task.")
        impl.symbol("Steal::steal_into2", purpose = "CAS-claims `ceil(n/2)` slots; aborts immediately if `steal != real` indicates a concurrent stealer.")
        impl.symbol("Core::steal_work", purpose = "Probes peers from a randomized starting index before checking the shared inject queue.")
    ]
    verified_by = [
        impl.symbol("tokio::src::runtime::tests::loom_queue::multi_stealer", purpose = "Loom check for multiple stealers racing on the same victim queue.")
        impl.symbol("tokio::src::runtime::tests::loom_queue::chained_steal", purpose = "Loom check for transitive stealing across workers.")
        impl.symbol("tokio::src::runtime::tests::loom_queue::steal_overflow", purpose = "Loom check for stealing concurrent with local-queue overflow.")
        impl.symbol("tokio::src::runtime::tests::queue::steal_batch", purpose = "Unit test verifying half-batch steal arithmetic and FIFO ordering.")
    ]
}

ael.Operation(ref.component("thread_pool"), "hand_off_core") {
    title = "Hand off worker core"
    statement = "`block_in_place` moves the current worker's Core back to the shared slot and spawns a blocking-pool thread that resumes the worker loop with it."
    calls = [ref.component("blocking_pool").operation("spawn")]
    effects = ["blocking"]
    pre = ["Running on a multi-thread worker, or inside multi-thread `block_on` with blocking allowed."]
    post = ["When the closure returns the thread re-takes the Core from the slot if no other thread claimed it, and restores the coop budget."]
    errors = {
        CurrentThreadPanic = "Panics if invoked on a `current_thread` runtime or inside a `LocalSet`."
    }
}

impl.Bind(ref.component("thread_pool").operation("hand_off_core")) {
    code = [impl.symbol("worker::block_in_place", purpose = "Deposits the worker `Core`, spawns a replacement blocking thread to resume it, and runs the closure unconstrained.")]
    verified_by = [
        impl.symbol("tokio::tests::task_blocking::no_block_in_basic_scheduler", purpose = "Verifies `block_in_place` panics on `current_thread` runtimes.")
        impl.symbol("tokio::tests::task_blocking::no_block_in_basic_block_on", purpose = "Verifies `block_in_place` panics inside `current_thread` `block_on`.")
        impl.symbol("tokio::tests::task_blocking::coop_disabled_in_block_in_place", purpose = "Verifies coop budget is unconstrained inside `block_in_place`.")
        impl.symbol("tokio::tests::rt_threaded::test_block_in_place1", purpose = "Integration test verifying worker core handoff and resumption.")
    ]
}

ael.Operation(ref.component("thread_pool"), "close") {
    title = "Close inject queue"
    statement = "Closes the inject queue; the first closer unparks every worker so each observes shutdown at its next maintenance."
    writes = [ref.component("task_core").state("inject_queue")]
    effects = {forbids = ["blocking"]}
    post = ["Idempotent; subsequent closes are no-ops and no future push enters the inject queue."]
    preserves = [ref.invariant("shutdown_cancels_all_tasks")]
}

impl.Bind(ref.component("thread_pool").operation("close")) {
    code = [
        impl.symbol("Shared::close", purpose = "Closes the inject queue once and unparks every worker to observe shutdown.")
        impl.symbol("Spawner::shutdown", file = "tokio/src/runtime/thread_pool/mod.rs", purpose = "Runtime teardown entrypoint closing the multi-thread pool.")
    ]
}

ael.Operation(ref.component("thread_pool"), "finalize_shutdown") {
    title = "Finalize pool shutdown"
    statement = "Each worker cancels all owned tasks (`pre_shutdown`) and deposits its Core; the last one drains every local queue and the inject queue and shuts the parker down."
    calls = [ref.component("task_core").operation("shutdown_all")]
    writes = [ref.component("thread_pool").state("local_run_queue"), ref.component("task_core").state("inject_queue")]
    pre = ["The inject queue has been closed by `close`."]
    post = ["No queue holds a `Notified` after this returns; debug builds assert `OwnedTasks` is empty."]
    preserves = [ref.invariant("shutdown_cancels_all_tasks")]
}

impl.Bind(ref.component("thread_pool").operation("finalize_shutdown")) {
    code = [
        impl.symbol("Core::pre_shutdown", purpose = "Closes and cancels all tasks in `OwnedTasks` before the worker deposits its Core.")
        impl.symbol("Shared::shutdown", file = "tokio/src/runtime/thread_pool/worker.rs", purpose = "Last exiting worker drains all local queues and the inject queue, then shuts down the parker.")
    ]
}

ael.Invariant("no_task_starvation") {
    title = "No task starvation"
    category = "liveness"
    statement = "Every scheduled task is eventually polled: local work cannot indefinitely starve the inject/remote queue or tasks behind the LIFO slot."
    scope = [ref.component("thread_pool"), ref.component("basic_scheduler")]
    assumes = [ref.assumption("futures_yield_cooperatively")]
}

impl.Bind(ref.invariant("no_task_starvation")) {
    verified_by = [
        impl.symbol("tokio::src::runtime::tests::loom_pool::group_b::shutdown_with_notification", purpose = "Loom check verifying notifications racing shutdown are not lost.")
        impl.symbol("tokio::tests::rt_threaded::wake_during_shutdown", purpose = "Verifies tasks woken during multi-thread shutdown do not strand or leak.")
    ]
}

ael.Invariant("run_queue_capacity_bound") {
    title = "Local queue capacity bound"
    category = "budget"
    statement = "Each worker-local ring buffer holds at most 256 notified tasks (4 under loom) and overflows half its entries plus the incoming task to the inject queue when full."
    scope = [ref.component("thread_pool")]
    bounds = [ael.Bound { measure = ref.measure("local_queue_capacity"), op = "==", limit = 256, workload = "non-loom builds" }]
}

impl.Bind(ref.invariant("run_queue_capacity_bound")) {
    verified_by = [
        impl.symbol("tokio::src::runtime::tests::queue::fits_256", purpose = "Verifies local ring buffer accepts exactly 256 tasks without overflowing.")
        impl.symbol("tokio::src::runtime::tests::queue::overflow", purpose = "Verifies pushing a 257th task spills half the queue plus the new task to the inject queue.")
    ]
}

ael.Decision("work_stealing_with_lifo_slot") {
    title = "Work-stealing with LIFO slot"
    statement = "Each worker keeps a LIFO slot and a bounded 256-slot local queue that peers steal half of, with a shared inject queue for remote spawns and overflow."
    rationale = "Local queues keep scheduling contention-free in the common case; the LIFO slot runs a just-woken task next, which suits request/response message passing; stealing halves rebalances load in O(1) CAS operations."
    governs = [ref.component("thread_pool")]
    rejected_alternatives = {
        single_global_queue = "Every schedule and pop would contend on one lock or CAS across all workers."
        unbounded_local_deque = "Growable per-worker deques need allocation on the hot path; overflow to the inject queue is simpler and bounds memory."
        always_fifo = "Without the LIFO slot a woken task waits behind the whole local queue, raising latency for ping-pong workloads."
    }
}

ael.Tradeoff("lifo_slot_locality_vs_fairness") {
    title = "LIFO slot locality vs fairness"
    statement = "The LIFO slot runs the most recently woken task immediately instead of in FIFO order."
    rationale = "Cache locality and latency for message passing outweigh strict FIFO order; the coop budget check before running the LIFO task bounds the unfairness."
    via = [ref.component("thread_pool").operation("schedule"), ref.component("thread_pool").operation("run_worker")]
    sides = [
        ael.TradeoffSide { item = ref.requirement("async_task_execution"), direction = "improves", explanation = "Lower wake-to-run latency and warmer caches for producer/consumer pairs." }
        ael.TradeoffSide { item = ref.invariant("no_task_starvation"), direction = "degrades", explanation = "Two tasks waking each other bypass queued tasks; only the coop budget check before running the LIFO task bounds this." }
    ]
}

ael.Tradeoff("global_queue_poll_interval") {
    title = "Global queue Poll interval"
    statement = "Workers check the inject queue before local work only every 61 ticks."
    rationale = "Keeps the common path lock-free while guaranteeing remote spawns are not starved indefinitely by a busy local queue."
    via = [ref.component("thread_pool").operation("run_worker"), ref.component("basic_scheduler").operation("block_on")]
    sides = [
        ael.TradeoffSide { item = ref.requirement("async_task_execution"), direction = "improves", explanation = "Local tasks are popped without touching the inject mutex." }
        ael.TradeoffSide { item = ref.invariant("no_task_starvation"), direction = "degrades", explanation = "Remotely spawned tasks may wait up to 61 local polls (31 on current_thread) before being picked." }
    ]
}
