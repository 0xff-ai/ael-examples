# Foundation layer of the `tokio` crate: loom shim, util, park, coop, future helpers, declarative macros.

import ael
import ael.impl
import ael.ref
import ext

# ===================================================================
# loom shim
# ===================================================================

ael.Component("loom") {
    title = "Loom concurrency shim"
    parent = ref.component("tokio")
    visibility = "internal"
    statement = "Maps atomics, cells, mutexes, threads, and RNG seeding to std/parking_lot normally, or to the loom model checker under `cfg(loom)`."
    uses = [ael.Use(ref.component("sync")) { purpose = "Re-exports `sync::task::AtomicWaker` as `loom::future::AtomicWaker`." }]
    forbids = [
        ael.Forbid(ref.component("io")) { reason = "The primitive shim sits below every subsystem." }
        ael.Forbid(ref.component("sync_mpsc")) { reason = "The primitive shim sits below every subsystem." }
        ael.Forbid(ref.component("park")) { reason = "The primitive shim sits below every subsystem." }
        ael.Forbid(ref.component("runtime")) { reason = "The primitive shim sits below every subsystem." }
        ael.Forbid(ref.component("time")) { reason = "The primitive shim sits below every subsystem." }
        ael.Forbid(ref.component("process")) { reason = "The primitive shim sits below every subsystem." }
        ael.Forbid(ref.component("task_api")) { reason = "The primitive shim sits below every subsystem." }
        ael.Forbid(ref.component("util")) { reason = "util builds on loom, not the reverse." }
    ]
}

impl.Bind(ref.component("loom")) {
    owns = [impl.glob("tokio/src/loom/**", purpose = "Std, parking_lot, and cfg(loom) concurrency shims shared across Tokio.")]
    code = [impl.symbol("std::mutex::Mutex", purpose = "Wraps `std::sync::Mutex` and feature-gated `parking_lot::Mutex` with a poison-free `lock()` API matching loom.")]
}

# ===================================================================
# util
# ===================================================================

ael.Component("util") {
    title = "Internal utilities"
    parent = ref.component("tokio")
    visibility = "internal"
    statement = "Leaf data structures shared across subsystems: intrusive linked list, paged slab, WakeList, AtomicCell, FastRand, bit packing, and error strings."
    uses = [ref.component("loom")]
    forbids = [
        ael.Forbid(ref.component("io")) { reason = "Leaf utilities never depend on subsystems." }
        ael.Forbid(ref.component("tokio_macros_internal")) { reason = "Leaf utilities never depend on subsystems." }
        ael.Forbid(ref.component("runtime")) { reason = "Leaf utilities never depend on subsystems." }
        ael.Forbid(ref.component("sync")) { reason = "Leaf utilities never depend on subsystems." }
        ael.Forbid(ref.component("time")) { reason = "Leaf utilities never depend on subsystems." }
        ael.Forbid(ref.component("task_api")) { reason = "Leaf utilities never depend on subsystems." }
        ael.Forbid(ref.component("mio_crate")) { reason = "OS I/O stays behind io_driver and net." }
    ]
    preserves = [ref.invariant("wake_outside_locks")]
}

impl.Bind(ref.component("util")) {
    owns = [impl.glob("tokio/src/util/**", purpose = "Feature-independent leaf data structures with no runtime or driver knowledge.")]
    code = [
        impl.symbol("linked_list::LinkedList", purpose = "Intrusive doubly-linked list backing waiter queues, task lists, and timer wheel slots.")
        impl.symbol("slab::Slab", purpose = "Paged lock-free address slab storing I/O readiness entries with generation tags.")
        impl.symbol("wake_list::WakeList", purpose = "Fixed 32-slot stack buffer collecting wakers under locks so they fire after lock release.")
    ]
}

ael.Invariant("wake_outside_locks") {
    title = "Wake outside locks"
    category = "liveness"
    statement = "Wakers collected under an internal lock are invoked only after that lock is released, in batches of at most 32 via `WakeList`."
    description = "Waking while holding an internal lock would deadlock if the waker re-enters the same primitive."
    scope = [ref.component("util"), ref.component("sync"), ref.component("io_driver")]
}

impl.Bind(ref.invariant("wake_outside_locks")) {
    verified_by = [impl.symbol("tokio::src::sync::tests::notify::notify_clones_waker_before_lock", purpose = "Verifies `Notify` clones and drops locks before invoking wakers.")]
}

# ===================================================================
# park
# ===================================================================

ael.Component("park") {
    title = "Park protocol"
    parent = ref.component("tokio")
    visibility = "internal"
    statement = "Defines the `Park`/`Unpark` traits, the condvar-based `ParkThread`/`CachedParkThread`, and `Either` for optional driver layers."
    implements = [ref.interface("park_trait")]
    uses = [ref.component("loom")]
    forbids = [
        ael.Forbid(ref.component("io_driver")) { reason = "Drivers implement Park; the trait layer must not know concrete drivers." }
        ael.Forbid(ref.component("sync_mpsc")) { reason = "Parking is below channels." }
        ael.Forbid(ref.component("runtime")) { reason = "The runtime composes parkers; parkers never reach up into it." }
        ael.Forbid(ref.component("signal")) { reason = "Drivers implement Park; the trait layer must not know concrete drivers." }
        ael.Forbid(ref.component("process")) { reason = "Drivers implement Park; the trait layer must not know concrete drivers." }
        ael.Forbid(ref.component("time_driver")) { reason = "Drivers implement Park; the trait layer must not know concrete drivers." }
    ]
}

impl.Bind(ref.component("park")) {
    owns = [impl.glob("tokio/src/park/**", purpose = "Park/Unpark trait definitions, condvar thread parker, and Either driver combiner.")]
    code = [
        impl.symbol("Park", file = "tokio/src/park/mod.rs", purpose = "Core driver trait implemented by each nested park layer.")
        impl.symbol("thread::CachedParkThread", purpose = "Thread-local condvar parker used when I/O is disabled or in blocking sync helpers.")
    ]
}

ext.DriverOp(ref.component("park"), "block_on_thread") {
    title = "Thread-parked block on"
    interface = ref.interface("park_trait")
    driver_layer = "park_thread"
    delegates_park = False
    wakes_outside_lock = True
    on_driver_shutdown = "noop"
    statement = "Polls a future on the current thread, parking on a thread-local condvar parker between wakeups."
    effects = ["blocking"]
    pre = ["The thread-local `CachedParkThread` has not been destroyed."]
    post = ["Returns the future's output once `Poll::Ready` is observed; preserves any notification token arriving before sleep."]
    errors = {
        ThreadLocalDestroyed = "Returns `Err(ParkError)` if the thread-local parker was already destroyed during thread exit."
    }
}

impl.Bind(ref.component("park").operation("block_on_thread")) {
    code = [impl.symbol("CachedParkThread::block_on", purpose = "Polls a future to completion on the current thread using the thread-local condvar parker.")]
}

# ===================================================================
# coop
# ===================================================================

ael.Component("coop") {
    title = "Cooperative budget"
    parent = ref.component("tokio")
    visibility = "internal"
    statement = "Per-task cooperative budget: schedulers grant 128 units per poll and Tokio leaf resources spend one unit per ready operation."
    forbids = [
        ael.Forbid(ref.component("runtime")) { reason = "Budget bookkeeping is a thread-local leaf consulted by resources and schedulers alike." }
        ael.Forbid(ref.component("mio_crate")) { reason = "Budget checks must not perform I/O." }
    ]
    preserves = [ref.invariant("coop_budget_bounds_task_poll")]
}

impl.Bind(ref.component("coop")) {
    owns = [impl.glob("tokio/src/coop.rs", purpose = "Thread-local cooperative task budget and resource yield-point enforcement.")]
    code = [impl.file("tokio/src/coop.rs", purpose = "Implements `Budget`, `budget()`, `with_unconstrained()`, and `poll_proceed()` yield checks.")]
}

ael.State(ref.component("coop"), "budget") {
    title = "Thread-local coop budget"
    form = "model"
    persistence = "memory"
    access = "shared_write"
    concurrency = "single_owner"
    statement = "Thread-local `Cell<Budget>`: `None` means unconstrained, `Some(n)` counts remaining ready operations for the task being polled."
}

impl.Bind(ref.component("coop").state("budget")) {
    code = [
        impl.symbol("Budget", file = "tokio/src/coop.rs", purpose = "Opaque `Option<u8>` budget counter stored in the `CURRENT` thread-local cell.")
        impl.symbol("budget", file = "tokio/src/coop.rs", purpose = "Installs a fresh 128-unit budget around each scheduler task poll and restores the prior value on exit.")
        impl.symbol("with_unconstrained", file = "tokio/src/coop.rs", purpose = "Temporarily clears the budget for `task::unconstrained` and `block_in_place` and restores it on exit.")
    ]
}

ael.Operation(ref.component("coop"), "poll_proceed") {
    title = "Poll coop budget"
    statement = "Spends one budget unit, or wakes the current task and returns `Pending` when the budget is exhausted."
    reads = [ref.component("coop").state("budget")]
    writes = [ref.component("coop").state("budget")]
    effects = {forbids = ["blocking", "io", "allocates"]}
    pre = ["Called from a Tokio leaf resource before performing a ready operation."]
    post = [
        "On `Ready`, returns a `RestoreOnPending` guard that refunds the unit unless `made_progress()` is called."
        "On `Pending`, the waker was already invoked so the task is rescheduled after yielding."
    ]
    preserves = [ref.invariant("coop_budget_bounds_task_poll")]
}

impl.Bind(ref.component("coop").operation("poll_proceed")) {
    code = [impl.file("tokio/src/coop.rs", purpose = "Defines `poll_proceed` and `RestoreOnPending` under `cfg_coop!` to decrement and conditionally refund budget units.")]
}

ael.Invariant("coop_budget_bounds_task_poll") {
    title = "Coop budget bounds Poll"
    category = "liveness"
    statement = "Within one scheduler-granted poll a task completes at most 128 Tokio resource operations before resources start returning `Pending`."
    description = "Only Tokio leaf resources consult the budget; `task::unconstrained` and `block_in_place` opt out."
    scope = [ref.component("coop"), ref.component("thread_pool"), ref.component("basic_scheduler")]
    assumes = [ref.assumption("futures_yield_cooperatively")]
}

impl.Bind(ref.invariant("coop_budget_bounds_task_poll")) {
    verified_by = [
        impl.symbol("tokio::src::coop::test::bugeting", purpose = "Unit test verifying budget decrement, `RestoreOnPending` refund, and exhaustion yield.")
        impl.symbol("tokio::tests::rt_threaded::coop_and_block_in_place", purpose = "Verifies `block_in_place` suspends coop budget and restores it on return.")
    ]
}

ael.Decision("cooperative_budget_instead_of_preemption") {
    title = "Cooperative budget over preemption"
    statement = "Fairness comes from a per-poll operation budget enforced inside Tokio resources, not from preempting tasks."
    rationale = "Rust futures cannot be preempted; injecting forced yields at resource boundaries is the only place the runtime regains control."
    motivated_by = [ref.invariant("coop_budget_bounds_task_poll")]
    governs = [ref.component("coop")]
    rejected_alternatives = {
        no_budget = "A task reading from an always-ready socket or full channel would never return Pending and would starve its worker."
        per_task_time_slice = "Measuring elapsed time per poll adds clock reads to the hot path and still cannot interrupt a running future."
    }
}

# ===================================================================
# future helpers
# ===================================================================

ael.Component("future") {
    title = "Internal Future helpers"
    parent = ref.component("tokio")
    visibility = "internal"
    statement = "Internal future combinators (`poll_fn`, `maybe_done`, `try_join`) and the `block_on` helper used by `blocking_*` sync APIs."
    uses = [
        ael.Use(ref.component("runtime")) { purpose = "`future::block_on` enters a non-blocking-allowed runtime context so nested runtime use panics." }
        ael.Use(ref.component("park")) { purpose = "Falls back to `CachedParkThread` when the `rt` feature is disabled." }
    ]
}

impl.Bind(ref.component("future")) {
    owns = [impl.glob("tokio/src/future/**", purpose = "Internal future combinators and blocking helper used by sync `blocking_*` methods.")]
    code = [impl.file("tokio/src/future/block_on.rs", purpose = "Drives a future synchronously inside a non-blocking-allowed runtime context or `CachedParkThread` fallback.")]
}

# ===================================================================
# Declarative macros
# ===================================================================

ael.Component("tokio_macros_internal") {
    title = "Declarative macros"
    parent = ref.component("tokio")
    statement = "Declarative macros: `cfg_*` feature gates, `select!`, `join!`, `try_join!`, `pin!`, scoped thread-locals, and loom helpers."
    uses = [ref.component("util"), ref.component("future"), ref.component("tokio_macros")]
    preserves = [ref.invariant("select_disables_completed_mismatches")]
}

impl.Bind(ref.component("tokio_macros_internal")) {
    owns = [impl.glob("tokio/src/macros/**", purpose = "Declarative macro definitions for feature gating, `select!`, `join!`, `try_join!`, and `pin!`.")]
    code = [
        impl.file("tokio/src/macros/select.rs", purpose = "`select!` macro expanding against hidden `tokio-macros` helpers (`select_priv_*`) and randomizing branch order via `thread_rng_n` unless `biased;`.")
        impl.file("tokio/src/macros/cfg.rs", purpose = "`cfg_*!` compile-time feature-gating macros shared across all optional Tokio subsystems.")
    ]
}

ext.AsyncOp(ref.component("tokio_macros_internal"), "select_branch") {
    title = "Select branch Poll"
    cancel_safe = "conditional"
    cancel_note = "When one branch matches, all sibling futures created inline are dropped immediately; loop-based `select!` requires cancel-safe branch futures or pinned references."
    coop_budgeted = False
    wakeup_guarantee = "none"
    statement = "Polls enabled branch futures on one task until a completed output matches its pattern or every branch is disabled."
    when = [ael.ConfigGate { config = ref.component("tokio").config("macros"), any_of = ["on"] }]
    pre = ["Branch futures recreated across loop iterations must be cancel-safe."]
    post = [
        "A false `if` precondition skips polling that branch while still evaluating its future expression."
        "Default mode randomizes the starting branch; `biased;` polls in source order."
        "The winning handler runs after the polling scope ends so mutable borrows held by losing futures are released."
    ]
    errors = {
        AllDisabled = "Evaluates the `else` branch if provided; otherwise panics."
    }
    preserves = [ref.invariant("select_disables_completed_mismatches")]
}

impl.Bind(ref.component("tokio_macros_internal").operation("select_branch")) {
    code = [impl.file("tokio/src/macros/select.rs", purpose = "Generates the single-task branch polling loop, `if` precondition disable mask, and post-scope winning handler.")]
    verified_by = [
        impl.symbol("tokio::tests::macros_select::disable_with_if", purpose = "Verifies false `if` preconditions disable branch polling cleanly.")
        impl.symbol("tokio::tests::macros_select::biased_one_not_ready", purpose = "Verifies `biased;` polls branches strictly in declaration order.")
    ]
}

ael.Invariant("select_disables_completed_mismatches") {
    title = "Select disables mismatched branches"
    category = "safety"
    statement = "A `select!` branch whose future completes with a value that fails its pattern match is disabled for the rest of that invocation and never polled again."
    scope = [ref.component("tokio_macros_internal")]
    when = [ael.ConfigGate { config = ref.component("tokio").config("macros"), any_of = ["on"] }]
}

impl.Bind(ref.invariant("select_disables_completed_mismatches")) {
    verified_by = [impl.symbol("tokio::tests::macros_select::future_panics_after_poll", purpose = "Verifies a branch that completed with a pattern mismatch is disabled and never re-polled.")]
}
