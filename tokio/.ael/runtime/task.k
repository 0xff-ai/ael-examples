# Task cell, atomic bitfield lifecycle state machine, ownership lists, and JoinHandle.

import ael
import ael.impl
import ael.ref
import ext

ael.Component("task_core") {
    title = "Task cell"
    parent = ref.component("runtime")
    runtime = "lock-free state machine shared by every scheduler thread"
    statement = "Heap-allocated task cell (header, future/output stage, trailer waker) driven through an atomic lifecycle and ref-count word, independent of any concrete scheduler."
    consumes = [ref.interface("schedule_trait")]
    uses = [ref.component("util"), ref.component("loom"), ref.component("coop"), ref.component("future")]
    forbids = [
        ael.Forbid(ref.component("blocking_pool")) { reason = "Task cells reach schedulers only through the Schedule trait." }
        ael.Forbid(ref.component("thread_pool")) { reason = "Task cells reach schedulers only through the Schedule trait." }
        ael.Forbid(ref.component("basic_scheduler")) { reason = "Task cells reach schedulers only through the Schedule trait." }
        ael.Forbid(ref.component("task_api")) { reason = "The public task API sits above the task cell." }
    ]
    preserves = [ref.invariant("task_single_poller"), ref.invariant("task_freed_exactly_once"), ref.invariant("task_panics_contained")]
}

impl.Bind(ref.component("task_core")) {
    owns = [impl.glob("tokio/src/runtime/task/**", purpose = "Scheduler-independent task cell, packed atomic state machine, `Harness`, `JoinHandle`, `OwnedTasks`, and `Inject` queue.")]
    code = [
        impl.symbol("state::State", purpose = "Packed `AtomicUsize` lifecycle flags and high-bit ref-count driving all task transitions.")
        impl.symbol("harness::Harness", purpose = "Typed raw-pointer handle orchestrating task poll, completion, cancellation, wake, join, and deallocation.")
        impl.symbol("join::JoinHandle::abort", purpose = "Public abort entrypoint routing cancellation through the task's owning scheduler.")
        impl.symbol("list::OwnedTasks", purpose = "Per-scheduler mutex-guarded intrusive list tracking every live task for shutdown.")
        impl.symbol("inject::Inject", purpose = "Intrusive global FIFO queue with close bit used for remote schedules and local-queue overflow.")
    ]
}

# -------------------------------------------------------------------
# State
# -------------------------------------------------------------------

ext.AtomicBitfieldState(ref.component("task_core"), "task_state") {
    title = "Task state word"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    word_type = "AtomicUsize"
    flags = ["RUNNING", "COMPLETE", "NOTIFIED", "JOIN_INTEREST", "JOIN_WAKER", "CANCELLED", "REF_COUNT"]
    exclusive_bits = ["RUNNING vs COMPLETE"]
    ref_counted = True
    loom_verified = True
    statement = "Single `AtomicUsize` per task packing lifecycle, notification, join-handle, and cancellation bits with a high-bit ref-count."
    phases = ["idle", "notified", "running", "complete"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "notified"
            via = [ref.component("task_core").operation("wake"), ref.component("task_core").operation("abort")]
            condition = "Waker or remote abort finds the task idle and not notified; a new Notified ref is submitted to the scheduler."
        }
        ael.Transition {
            from = "notified"
            to = "running"
            via = [ref.component("task_core").operation("poll")]
            condition = "`transition_to_running` locks RUNNING and clears NOTIFIED."
        }
        ael.Transition {
            from = "running"
            to = "idle"
            via = [ref.component("task_core").operation("poll")]
            condition = "Future returned Pending, not cancelled, and not re-notified during the poll."
        }
        ael.Transition {
            from = "running"
            to = "notified"
            via = [ref.component("task_core").operation("poll")]
            condition = "Woken during the poll (`OkNotified`); the poller resubmits through `yield_now`."
        }
        ael.Transition {
            from = "running"
            to = "complete"
            via = [ref.component("task_core").operation("poll")]
            condition = "Future returned Ready, panicked, or CANCELLED was observed; output or JoinError is stored before setting COMPLETE."
        }
        ael.Transition {
            from = "idle"
            to = "complete"
            via = [ref.component("task_core").operation("shutdown_all")]
            condition = "`transition_to_shutdown` grabs RUNNING on an idle task and cancels it in place."
        }
    ]
    preserves = [ref.invariant("task_single_poller"), ref.invariant("task_freed_exactly_once")]
}

impl.Bind(ref.component("task_core").state("task_state")) {
    code = [
        impl.symbol("state::State", purpose = "Packed `AtomicUsize` lifecycle flags and high-bit ref-count updated via CAS loops.")
        impl.symbol("INITIAL_STATE", file = "tokio/src/runtime/task/state.rs", purpose = "Starts at 3 refs (`OwnedTask`, `Notified`, `JoinHandle`) with `JOIN_INTEREST | NOTIFIED`.")
        impl.symbol("RUNNING", file = "tokio/src/runtime/task/state.rs", purpose = "Exclusive stage lock bit; only the thread that sets it polls or drops the future.")
        impl.symbol("COMPLETE", file = "tokio/src/runtime/task/state.rs", purpose = "Terminal completion bit never unset once output or `JoinError` is published.")
        impl.symbol("CANCELLED", file = "tokio/src/runtime/task/state.rs", purpose = "Cross-thread cancellation bit acted on exclusively by the owning scheduler.")
    ]
}

ael.State(ref.component("task_core"), "owned_tasks") {
    title = "Owned tasks list"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    statement = "Per-scheduler intrusive list of every live task plus a `closed` flag and a unique non-zero id stamped into each task header."
    phases = ["open", "closed"]
    transitions = [
        ael.Transition {
            from = "open"
            to = "closed"
            via = [ref.component("task_core").operation("shutdown_all")]
            condition = "`close_and_shutdown_all` sets closed under the lock before draining."
        }
    ]
    preserves = [ref.invariant("shutdown_cancels_all_tasks")]
}

impl.Bind(ref.component("task_core").state("owned_tasks")) {
    code = [
        impl.symbol("list::OwnedTasks", purpose = "Mutex-protected intrusive list of live scheduler tasks with close bit and unique owner ID.")
        impl.symbol("list::LocalOwnedTasks", purpose = "`!Send` `UnsafeCell` variant without a mutex used by `LocalSet` on its owning thread.")
        impl.symbol("LocalOwnedTasks::assert_owner", file = "tokio/src/runtime/task/list.rs", purpose = "Verifies a `Notified` task header ID matches this `LocalSet` before polling.")
    ]
}

ael.State(ref.component("task_core"), "inject_queue") {
    title = "Global inject queue"
    form = "stream"
    persistence = "memory"
    access = "shared_write"
    concurrency = "mutex"
    statement = "Global FIFO of Notified tasks (intrusive via `queue_next`) with an atomic length and a closed flag; pushes after close drop the notification."
    phases = ["open", "closed"]
    transitions = [
        ael.Transition {
            from = "open"
            to = "closed"
            via = [ref.component("thread_pool").operation("close")]
            condition = "`Inject::close` returns true only for the first caller, which then unparks every worker."
        }
    ]
    preserves = [ref.invariant("shutdown_cancels_all_tasks")]
}

impl.Bind(ref.component("task_core").state("inject_queue")) {
    code = [impl.symbol("inject::Inject", purpose = "Intrusive global FIFO queue with close bit used by the multi-thread scheduler for remote schedules and local-queue overflow.")]
}

# -------------------------------------------------------------------
# Operations
# -------------------------------------------------------------------

ext.LocalTaskOperation(ref.component("task_core"), "bind") {
    title = "Bind task cell"
    interface = ref.interface("schedule_trait")
    executor = "owner_scheduler"
    task_actions = ["bind"]
    cross_thread_safe = False
    loom_tested = True
    statement = "Allocates a task cell, stamps the `OwnedTasks` id, and links it into the list, or cancels it immediately if the list is closed."
    writes = [ref.component("task_core").state("owned_tasks"), ref.component("task_core").state("task_state")]
    effects = ["allocates"]
    pre = ["Called with the owning scheduler's `OwnedTasks` (or on the `LocalSet` thread for `LocalOwnedTasks`)."]
    post = [
        "Open list: returns `(JoinHandle, Some(Notified))` and the caller must schedule the `Notified`."
        "Closed list: the task is shut down before return and the `JoinHandle` resolves to a cancelled `JoinError`."
    ]
    preserves = [ref.invariant("shutdown_cancels_all_tasks")]
}

impl.Bind(ref.component("task_core").operation("bind")) {
    code = [
        impl.symbol("OwnedTasks::bind", purpose = "Stamps owner ID and inserts a new task into the thread-safe list, or shuts it down if closed.")
        impl.symbol("LocalOwnedTasks::bind", purpose = "Binds a `!Send` task into the thread-local `LocalSet` list, or cancels it immediately if closed.")
        impl.symbol("RawTask::new", purpose = "Heap-allocates the type-erased task cell with `INITIAL_STATE` and vtable.")
    ]
}

ext.LocalTaskOperation(ref.component("task_core"), "poll") {
    title = "Poll task harness"
    interface = ref.interface("schedule_trait")
    executor = "owner_scheduler"
    task_actions = ["poll_future", "drop_future"]
    cross_thread_safe = False
    loom_tested = True
    statement = "Consumes a `Notified` ref, locks `RUNNING`, polls the future under `catch_unwind`, and completes, idles, re-schedules, or deallocates the task."
    reads = [ref.component("task_core").state("task_state")]
    writes = [ref.component("task_core").state("task_state")]
    effects = ["unsafe"]
    pre = ["The caller converted the `Notified` via `assert_owner`, proving execution on the scheduler (or `LocalSet` thread) that owns the task."]
    post = [
        "Complete: output (or `JoinError`) is stored, `COMPLETE` set, the `JoinHandle` woken if `JOIN_WAKER`, the task released from `OwnedTasks`, then ref-counts dropped."
        "If `JOIN_INTEREST` was already cleared at completion, the output is dropped on the completing thread."
        "Failed transition (already running or complete): only the `Notified` ref-count is released."
    ]
    errors = {
        Panic = "A panic in poll drops the future inside the guard and stores `JoinError::Panic`; the worker continues."
        Cancelled = "`CANCELLED` observed before or after poll drops the future and stores `JoinError::Cancelled`."
    }
    preserves = [ref.invariant("task_single_poller"), ref.invariant("task_panics_contained"), ref.invariant("task_freed_exactly_once"), ref.invariant("local_tasks_stay_on_owner_thread")]
}

impl.Bind(ref.component("task_core").operation("poll")) {
    code = [
        impl.symbol("Harness::poll", purpose = "Entry point consuming a `Notified` ref and dispatching `poll_inner` outcomes (`yield_now`, `complete`, `dealloc`).")
        impl.symbol("Harness::poll_inner", purpose = "Acquires `RUNNING`, polls the future, and resolves idle, re-notified, cancelled, or dealloc transitions.")
        impl.symbol("Harness::complete", purpose = "Sets `COMPLETE`, drops unwanted output or wakes `JoinHandle` under `catch_unwind`, releases from `OwnedTasks`, and drops final refs.")
        impl.symbol("harness::poll_future", purpose = "Polls `CoreStage` inside a panic guard so panicking futures drop cleanly and store `JoinError::Panic`.")
        impl.symbol("harness::cancel_task", purpose = "Drops the future inside `catch_unwind` and stores `JoinError::Cancelled` or `JoinError::Panic`.")
        impl.symbol("State::transition_to_running", purpose = "Atomically locks `RUNNING` and clears `NOTIFIED`, rejecting concurrent or completed polls.")
        impl.symbol("State::transition_to_idle", purpose = "Releases `RUNNING` after `Pending`, surfacing mid-poll wakeups or cancellation.")
    ]
}

ext.LocalTaskOperation(ref.component("task_core"), "wake") {
    title = "Wake task"
    executor = "any_thread"
    task_actions = ["schedule"]
    cross_thread_safe = True
    loom_tested = True
    statement = "Waker paths set `NOTIFIED` and submit a new `Notified` to the scheduler only when the task is idle; running tasks are re-polled by their current poller."
    writes = [ref.component("task_core").state("task_state")]
    effects = {forbids = ["blocking"]}
    pre = ["Caller holds a live `Waker` ref-count to the task cell."]
    post = ["At most one `Notified` handle exists per task at any time; `wake_by_val` consumes the waker's ref-count."]
    preserves = [ref.invariant("task_single_poller"), ref.invariant("task_freed_exactly_once")]
}

impl.Bind(ref.component("task_core").operation("wake")) {
    code = [
        impl.symbol("Harness::wake_by_val", purpose = "Consumes a `Waker` ref, submits a `Notified` handle if idle, and keeps the caller ref alive across `schedule`.")
        impl.symbol("Harness::wake_by_ref", purpose = "Notifies without consuming the caller's `Waker` ref, submitting `Notified` only when transitioning from idle.")
        impl.symbol("State::transition_to_notified_by_val", purpose = "CAS transition atomically setting `NOTIFIED` and adjusting ref-count for `wake_by_val`.")
    ]
}

ext.LocalTaskOperation(ref.component("task_core"), "abort") {
    title = "Remote task abort"
    interface = ref.interface("tokio_public_api")
    executor = "any_thread"
    task_actions = ["set_cancelled", "schedule"]
    cross_thread_safe = True
    loom_tested = True
    statement = "`JoinHandle::abort` sets `CANCELLED` and, if the task was idle, schedules it so the owning scheduler cancels and drops the future on its own thread."
    writes = [ref.component("task_core").state("task_state")]
    effects = {forbids = ["blocking"]}
    pre = ["Caller holds a live `JoinHandle` referencing the task."]
    post = [
        "Aborting a completed or already-cancelled task is a no-op."
        "The future is dropped by the owning scheduler (never by the aborting thread), keeping `!Send` futures on their `LocalSet` thread."
        "Awaiting the `JoinHandle` afterwards yields `JoinError::Cancelled`, or `JoinError::Panic` if dropping the future panicked."
    ]
    preserves = [ref.invariant("local_tasks_stay_on_owner_thread"), ref.invariant("task_panics_contained")]
}

impl.Bind(ref.component("task_core").operation("abort")) {
    code = [
        impl.symbol("JoinHandle::abort", purpose = "Public non-blocking abort forwarding to `Harness::remote_abort`.")
        impl.symbol("Harness::remote_abort", purpose = "Sets `CANCELLED` and schedules an idle task on its owning scheduler so `!Send` futures never drop off-thread.")
        impl.symbol("State::transition_to_notified_and_cancel", purpose = "CAS transition setting `CANCELLED` and adding a `Notified` ref only when the task is idle.")
    ]
    verified_by = [impl.symbol("tokio::tests::task_abort::test_abort_wakes_task_3964", purpose = "Regression test ensuring `JoinHandle::abort` wakes and cancels an idle task.")]
}

ext.LocalTaskOperation(ref.component("task_core"), "join") {
    title = "Join task output"
    interface = ref.interface("tokio_public_api")
    executor = "any_thread"
    task_actions = ["read_output", "drop_handle"]
    cross_thread_safe = True
    loom_tested = True
    statement = "Polling a `JoinHandle` spends coop budget, reads the output when `COMPLETE`, otherwise installs the join waker; dropping it clears `JOIN_INTEREST`."
    reads = [ref.component("task_core").state("task_state")]
    writes = [ref.component("task_core").state("task_state")]
    pre = ["The `JoinHandle` has not already returned `Poll::Ready`."]
    post = [
        "Dropping the `JoinHandle` detaches the task; it keeps running and its output is dropped on completion."
        "If the output was already stored, the dropping thread drops it (panics in that drop are resumed after ref-count release)."
    ]
    errors = {
        PolledAfterCompletion = "Panics 'polling after `JoinHandle` already completed'."
    }
    preserves = [ref.invariant("task_freed_exactly_once")]
}

impl.Bind(ref.component("task_core").operation("join")) {
    code = [
        impl.symbol("Harness::try_read_output", purpose = "Reads completed output into the `JoinHandle` poll destination or registers the join waker.")
        impl.symbol("Harness::drop_join_handle_slow", purpose = "Clears `JOIN_INTEREST`, drops already-stored output on the handle thread if complete, and releases the handle ref before resuming any drop panic.")
    ]
}

ext.LocalTaskOperation(ref.component("task_core"), "shutdown_all") {
    title = "Shutdown owned tasks"
    executor = "owner_scheduler"
    task_actions = ["set_cancelled", "drop_future"]
    cross_thread_safe = False
    loom_tested = True
    statement = "Closes an `OwnedTasks` list, then repeatedly pops and force-shuts-down each task until the list is empty."
    writes = [ref.component("task_core").state("owned_tasks"), ref.component("task_core").state("task_state")]
    pre = ["Invoked by the owning scheduler (or `LocalSet` thread) during teardown."]
    post = [
        "After return no new task can be bound to this list."
        "Idle tasks are cancelled in place; running tasks see `CANCELLED` and are cancelled by their poller when the poll ends."
    ]
    preserves = [ref.invariant("shutdown_cancels_all_tasks"), ref.invariant("local_tasks_stay_on_owner_thread")]
}

impl.Bind(ref.component("task_core").operation("shutdown_all")) {
    code = [
        impl.symbol("OwnedTasks::close_and_shutdown_all", purpose = "Marks the list closed under its lock then pops and forcibly shuts down every remaining task.")
        impl.symbol("Harness::shutdown", purpose = "Grabs `RUNNING` to cancel an idle task in place, or drops its ref if concurrently running (leaving `CANCELLED` for the active poller).")
        impl.symbol("State::transition_to_shutdown", purpose = "CAS transition setting `CANCELLED` and locking `RUNNING` only if the task is idle.")
    ]
}

# -------------------------------------------------------------------
# Invariants
# -------------------------------------------------------------------

ael.Invariant("task_single_poller") {
    title = "Task single poller"
    category = "safety"
    statement = "At most one thread polls or drops a task's future at a time: only the thread that set `RUNNING` (or, after `COMPLETE`, the `JoinHandle`) touches the stage."
    description = "Recursive poll or shutdown observes `RUNNING` and defers cancellation to the active poller."
    scope = [ref.component("task_core")]
}

impl.Bind(ref.invariant("task_single_poller")) {
    verified_by = [
        impl.symbol("tokio::src::runtime::tests::task_combinations::test_combinations", purpose = "Exhaustive state-machine combination test covering poll, wake, cancel, join, and shutdown interleavings.")
        impl.symbol("tokio::src::runtime::tests::loom_pool::group_b::poll_drop_handle_then_drop", purpose = "Loom check verifying concurrent poll and `JoinHandle` drop respect single-poller exclusion.")
        impl.symbol("tokio::src::runtime::tests::loom_pool::group_b::join_output", purpose = "Loom check verifying output handoff between completing worker and `JoinHandle`.")
    ]
}

ael.Invariant("task_freed_exactly_once") {
    title = "Task freed exactly once"
    category = "safety"
    statement = "A task cell is deallocated exactly once, when its packed ref-count reaches zero, and never while a scheduler, waker, or `JoinHandle` still references it."
    description = "Each handle type (`OwnedTask`, `Notified`, `JoinHandle`, each `Waker`) holds one ref; Unowned (blocking) tasks hold two. Ref-count overflow aborts the process."
    scope = [ref.component("task_core")]
}

impl.Bind(ref.invariant("task_freed_exactly_once")) {
    verified_by = [
        impl.symbol("tokio::src::runtime::tests::task::create_drop1", purpose = "Verifies task cell deallocates cleanly when `JoinHandle` drops before `Notified`.")
        impl.symbol("tokio::src::runtime::tests::task::create_drop2", purpose = "Verifies task cell deallocates cleanly when `Notified` drops before `JoinHandle`.")
        impl.symbol("tokio::src::runtime::tests::task::unowned_poll", purpose = "Verifies two-ref unowned (blocking) task lifecycle frees exactly once.")
        impl.symbol("tokio::src::runtime::tests::task_combinations::test_combinations", purpose = "Exhaustive combination suite verifying zero leaks and zero double-frees across all transition orders.")
    ]
}

ael.Invariant("task_panics_contained") {
    title = "Task panics contained"
    category = "safety"
    statement = "A panic while polling or dropping a task's future is caught and delivered as `JoinError::Panic`; it never unwinds through the scheduler."
    scope = [ref.component("task_core")]
}

impl.Bind(ref.invariant("task_panics_contained")) {
    verified_by = [
        impl.symbol("tokio::tests::task_abort::test_abort_task_that_panics_on_drop_contained", purpose = "Verifies panicking during cancelled future drop is contained from unwinding the worker.")
        impl.symbol("tokio::tests::task_abort::test_abort_task_that_panics_on_drop_returned", purpose = "Verifies a future drop panic on abort surfaces as `JoinError::Panic`.")
    ]
}

ael.Invariant("shutdown_cancels_all_tasks") {
    title = "Shutdown cancels all tasks"
    category = "safety"
    statement = "When a scheduler shuts down, every task bound to it is cancelled and freed, and tasks spawned during or after shutdown are cancelled instead of leaking."
    scope = [ref.component("task_core"), ref.component("thread_pool"), ref.component("basic_scheduler"), ref.component("task_api")]
}

impl.Bind(ref.invariant("shutdown_cancels_all_tasks")) {
    verified_by = [
        impl.symbol("tokio::src::runtime::tests::task::spawn_during_shutdown", purpose = "Verifies tasks bound after `OwnedTasks` closes are cancelled immediately.")
        impl.symbol("tokio::src::runtime::tests::task::shutdown", purpose = "Verifies `OwnedTasks::close_and_shutdown_all` cancels and frees all idle tasks.")
        impl.symbol("tokio::src::runtime::tests::loom_pool::group_a::racy_shutdown", purpose = "Loom check for spawns and wakes racing multi-thread runtime shutdown.")
        impl.symbol("tokio::src::runtime::tests::loom_shutdown_join::join_handle_cancel_on_shutdown", purpose = "Loom check verifying `JoinHandle` observes cancellation across concurrent shutdown.")
        impl.symbol("tokio::tests::rt_threaded::drop_threadpool_drops_futures", purpose = "Integration test verifying dropping a multi-thread runtime drops all live task futures.")
    ]
}

ael.Decision("packed_atomic_task_state") {
    title = "Packed atomic task state"
    statement = "Lifecycle flags and the ref-count share a single `AtomicUsize` updated by CAS loops, instead of an `Arc` plus a separate lock."
    rationale = "Every wake, poll, and drop needs both the flags and the count; one CAS keeps them consistent and avoids a second allocation and a lock on the hot wake path."
    motivated_by = [ref.invariant("task_single_poller"), ref.invariant("task_freed_exactly_once")]
    governs = [ref.component("task_core").state("task_state")]
    rejected_alternatives = {
        arc_plus_mutex = "Separate Arc counting plus a Mutex<State> doubles atomic traffic per wake and adds lock contention between wakers and the poller."
        abort_drops_future_directly = "Dropping the future on the aborting thread would move `!Send` futures across threads; aborts are routed through the scheduler instead."
    }
}

ael.Decision("close_bits_on_owned_and_inject") {
    title = "Dual close bits on shutdown"
    statement = "Shutdown closes both `OwnedTasks` and the inject queue before draining either."
    rationale = "Each collection is closed first and emptied afterwards, so no task can be added after it has been drained."
    motivated_by = [ref.invariant("shutdown_cancels_all_tasks")]
    governs = [ref.component("task_core").state("owned_tasks"), ref.component("task_core").state("inject_queue")]
    rejected_alternatives = {
        close_inject_only = "A spawn could bind a task into OwnedTasks long after the runtime shut down, leaving it never polled or cancelled."
        close_owned_only = "A notification pushed into the inject queue after the final drain keeps a task alive forever, a ref-count cycle and memory leak."
    }
}
