# Time API, pausable test-util clock, and hierarchical timer-wheel driver.

import ael
import ael.impl
import ael.ref
import ext

# ===================================================================
# time: public API and clock
# ===================================================================

ael.Component("time") {
    title = "Async time API"
    parent = ref.component("tokio")
    statement = "Public time API: `Instant`, `sleep`/`sleep_until`, `Interval` with `MissedTickBehavior`, `timeout`, and the pausable `test-util` clock."
    implements = [ref.interface("tokio_public_api")]
    uses = [
        ael.Use(ref.component("time_driver")) { purpose = "Sleep and TimerEntry are implemented by the driver." }
        ael.Use(ref.component("runtime")) { purpose = "Reads the thread-local clock and time handle." }
        ael.Use(ref.component("coop")) { purpose = "Timeout polls the inner future before the deadline under the budget." }
        ael.Use(ref.component("future")) { purpose = "poll_fn for Interval::tick." }
        ael.Use(ref.component("util")) { purpose = "Tracing helpers." }
        ael.Use(ref.component("loom")) { purpose = "Mutex for the clock." }
    ]
    forbids = [
        ael.Forbid(ref.component("sync_mpsc")) { reason = "Timers sit below channels; mpsc's send_timeout depends on time, not the reverse." }
        ael.Forbid(ref.component("mio_crate")) { reason = "Timers never touch the reactor directly; they only nest via the Park trait." }
    ]
    satisfies = [ref.requirement("timers"), ref.requirement("deterministic_testing")]
    preserves = [ref.invariant("pause_requires_current_thread"), ref.invariant("timeout_poll_priority")]
}

impl.Bind(ref.component("time")) {
    owns = [impl.glob("tokio/src/time/**", purpose = "Public `Instant`, `sleep`, `Interval`, `timeout`, pausable `test-util` clock, and timing-wheel driver.")]
    code = [
        impl.symbol("interval::Interval", purpose = "Repeating timer applying `Burst`, `Delay`, or `Skip` missed-tick policy.")
        impl.symbol("timeout::timeout", purpose = "Wraps a future with a deadline while polling the inner future first.")
        impl.symbol("instant::Instant", purpose = "Monotonic instant sourced from the runtime's real or paused clock.")
    ]
}

ext.FeatureFlag(ref.component("time"), "test_util") {
    title = "Test-util feature"
    set_at = "compile"
    values = ["off", "on"]
    default = "off"
    cargo_feature = "test-util"
    implies = ["rt", "sync", "time"]
    statement = "Compiles the pausable virtual clock plus `time::pause`, `resume`, and `advance`."
}

ael.Config(ref.component("time"), "start_paused") {
    title = "Start clock paused"
    set_at = "boot"
    values = ["false", "true"]
    default = "false"
    statement = "`Builder::start_paused` or `#[tokio::test(start_paused = true)]` builds the runtime with the clock already frozen."
}

ael.State(ref.component("time"), "clock") {
    title = "Runtime clock"
    form = "model"
    persistence = "memory"
    access = "shared_read"
    concurrency = "mutex"
    statement = "Per-runtime clock: `base` instant plus optional `unfrozen` instant; `now()` equals `base + elapsed` when running, else `base`."
    phases = ["running", "paused"]
    transitions = [
        ael.Transition {
            from = "running"
            to = "paused"
            via = [ref.component("time").operation("pause")]
            condition = "Pausing is enabled for this runtime and the clock is not already frozen."
        }
        ael.Transition {
            from = "paused"
            to = "running"
            via = [ref.component("time").operation("pause")]
            condition = "`time::resume` clears the frozen state."
        }
    ]
    preserves = [ref.invariant("pause_requires_current_thread")]
}

impl.Bind(ref.component("time").state("clock")) {
    code = [impl.file("tokio/src/time/clock.rs", purpose = "Thin wrapper over `std::time::Instant::now` normally; under `test-util`, adds `enable_pausing` (only for `current_thread`) and auto-advance base.")]
}

ael.Operation(ref.component("time"), "pause") {
    title = "Pause/Resume/Advance clock"
    interface = ref.interface("tokio_public_api")
    statement = "`time::pause`, `resume`, and `advance` freeze, unfreeze, or deterministically step the current runtime's virtual clock."
    writes = [ref.component("time").state("clock")]
    when = [ael.ConfigGate { config = ref.component("time").config("test_util"), any_of = ["on"] }]
    pre = ["Called inside a `current_thread` runtime (`advance` and `resume` require the clock to already be paused)."]
    post = ["Updates `tokio::time::Instant` deterministically without affecting `std::time::Instant`."]
    errors = {
        MultiThread = "Panics '`time::pause()` requires the `current_thread` Tokio runtime'."
        NoRuntime = "Panics 'time cannot be frozen from outside the Tokio runtime'."
        AlreadyFrozen = "`pause` panics 'time is already frozen'; `resume` and `advance` panic 'time is not frozen'."
    }
    preserves = [ref.invariant("pause_requires_current_thread")]
}

impl.Bind(ref.component("time").operation("pause")) {
    code = [impl.file("tokio/src/time/clock.rs", purpose = "Implements `time::pause`, `resume`, and `advance` against the `current_thread` runtime clock.")]
    verified_by = [impl.symbol("tokio::tests::time_pause::exact_1ms_advance", purpose = "Verifies `time::advance` steps the paused clock and fires due timers deterministically.")]
}

ext.AsyncOp(ref.component("time"), "sleep") {
    title = "Async sleep"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "single_waiter"
    statement = "Creates a pinned `Sleep` bound to the current runtime's timer; first poll registers it lazily in the wheel and spends coop budget."
    calls = [ref.component("time_driver").operation("reregister"), ref.component("coop").operation("poll_proceed")]
    reads = [ref.component("time").state("clock")]
    when = [
        ael.ConfigGate { config = ref.component("tokio").config("time"), any_of = ["on"] }
        ael.ConfigGate { config = ref.component("runtime").config("enable_time"), any_of = ["on"] }
    ]
    pre = ["Constructed inside an entered runtime with `enable_time`; pinned before polling or resetting."]
    post = ["Completes only at or after its deadline (rounded up to 1 ms); dropping unlinks the entry safely."]
    errors = {
        TimersDisabled = "Panics 'A Tokio 1.x context was found, but timers are disabled' when the runtime lacks `enable_time`."
        NoRuntime = "Panics with `CONTEXT_MISSING_ERROR` when created outside any runtime."
        DriverShutdown = "Polling after the timer shut down panics with the 'timer is shutdown' error."
    }
    satisfies = [ref.requirement("timers")]
    preserves = [ref.invariant("timers_never_fire_early"), ref.invariant("timer_unlinks_before_drop")]
}

impl.Bind(ref.component("time").operation("sleep")) {
    code = [
        impl.symbol("sleep::sleep", purpose = "Constructs a `Sleep` future relative to the current runtime clock.")
        impl.symbol("sleep::sleep_until", purpose = "Constructs a `Sleep` future for an absolute `Instant` deadline.")
        impl.symbol("Sleep::poll_elapsed", purpose = "Spends coop budget and lazily registers or polls the pinned `TimerEntry`.")
    ]
    verified_by = [
        impl.symbol("tokio::tests::time_sleep::creating_sleep_outside_of_context", purpose = "Verifies creating a `Sleep` outside a Tokio runtime panics.")
        impl.symbol("tokio::tests::time_sleep::delayed_sleep_level_0", purpose = "Verifies level-0 wheel sleep completes at or after its deadline.")
    ]
}

ext.AsyncOp(ref.component("time"), "poll_timeout") {
    title = "Poll timeout wrapper"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "conditional"
    cancel_note = "Cancel safety delegates to the wrapped inner future; dropping `Timeout` drops both the inner future and its `Sleep`."
    coop_budgeted = True
    wakeup_guarantee = "single_waiter"
    statement = "Polls the wrapped future first, then polls the associated `Sleep` under an unconstrained budget if the inner poll exhausted coop budget."
    calls = [ref.component("time").operation("sleep")]
    when = [ael.ConfigGate { config = ref.component("runtime").config("enable_time"), any_of = ["on"] }]
    post = [
        "A ready inner future wins even if the deadline elapsed on the same poll."
        "`into_inner` recovers the wrapped future without dropping it."
    ]
    errors = {
        Elapsed = "Returned when the inner future is `Pending` and the deadline has elapsed."
    }
    satisfies = [ref.requirement("timers")]
    preserves = [ref.invariant("timeout_poll_priority")]
}

impl.Bind(ref.component("time").operation("poll_timeout")) {
    code = [impl.symbol("Timeout::poll", file = "tokio/src/time/timeout.rs", purpose = "Polls the wrapped future first, then checks the `Sleep` deadline under an unconstrained budget if coop budget was exhausted.")]
}

ext.AsyncOp(ref.component("time"), "interval_tick") {
    title = "Interval tick"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "single_waiter"
    statement = "Waits for the next scheduled interval tick and applies `Burst`, `Delay`, or `Skip` behavior when deadlines were missed."
    calls = [ref.component("time").operation("sleep")]
    pre = ["Interval period is non-zero (asserted on construction)."]
    post = ["First tick completes immediately for `interval()` and at `start` for `interval_at()`; dropping `tick()` preserves the next deadline."]
    satisfies = [ref.requirement("timers")]
    preserves = [ref.invariant("timers_never_fire_early")]
}

impl.Bind(ref.component("time").operation("interval_tick")) {
    code = [impl.symbol("interval::Interval::tick", purpose = "Awaits the next interval deadline and updates the schedule per `MissedTickBehavior`.")]
    verified_by = [impl.symbol("tokio::tests::time_interval::burst", purpose = "Verifies default `Burst` missed-tick catch-up behavior.")]
}

ael.Invariant("pause_requires_current_thread") {
    title = "Clock pause requires current-thread"
    category = "safety"
    statement = "The clock can only be paused on a `current_thread` runtime; `multi_thread` runtimes reject `time::pause` and `start_paused`."
    description = "Auto-advance requires a single thread that can observe when the entire runtime is idle; `#[tokio::test]` also rejects `start_paused` on `multi_thread` at compile time."
    scope = [ref.component("time"), ref.component("runtime"), ref.component("tokio_macros")]
    when = [ael.ConfigGate { config = ref.component("time").config("test_util"), any_of = ["on"] }]
}

impl.Bind(ref.invariant("pause_requires_current_thread")) {
    verified_by = [
        impl.symbol("tokio::tests::time_pause::pause_time_in_main_threads", purpose = "Verifies `time::pause()` panics on a multi-thread runtime.")
        impl.symbol("tokio::tests::time_pause::pause_time_in_spawn_threads", purpose = "Verifies `time::pause()` panics inside tasks spawned on a multi-thread runtime.")
        impl.symbol("tokio::tests::time_pause::paused_time_is_deterministic", purpose = "Verifies paused `current_thread` time auto-advances deterministically.")
    ]
}

ael.Invariant("timeout_poll_priority") {
    title = "Timeout polls Future first"
    category = "liveness"
    statement = "`Timeout` accepts a ready inner future before reporting `Elapsed` and checks its deadline with an unconstrained budget if the inner poll exhausted coop budget."
    scope = [ref.component("time")]
    when = [ael.ConfigGate { config = ref.component("runtime").config("enable_time"), any_of = ["on"] }]
}

impl.Bind(ref.invariant("timeout_poll_priority")) {
    verified_by = [
        impl.symbol("tokio::tests::time_timeout::simultaneous_deadline_future_completion", purpose = "Verifies a ready future wins when deadline elapses on the same poll.")
        impl.symbol("tokio::tests::time_timeout::timeout_is_not_exhausted_by_future", purpose = "Verifies deadline check runs unconstrained even when the inner future exhausts coop budget.")
    ]
}

ael.Decision("paused_clock_auto_advance") {
    title = "Paused clock auto-advance"
    statement = "A paused clock jumps straight to the next timer whenever the `current_thread` runtime would otherwise park."
    rationale = "Tests with long timeouts run instantly and deterministically without rewriting production code to inject a mock clock."
    motivated_by = [ref.requirement("deterministic_testing")]
    governs = [ref.component("time").state("clock"), ref.component("time_driver")]
    rejected_alternatives = {
        injected_clock_trait = "Passing a clock object through every API would leak a test concern into the public API."
        paused_multi_thread = "Workers park independently, so no single thread can know all tasks are idle; auto-advance would fire timers early."
    }
}

# ===================================================================
# time_driver: timer wheel
# ===================================================================

ael.Component("time_driver") {
    title = "Timer wheel driver"
    parent = ref.component("time")
    runtime = "driven inline by the parking scheduler thread as the outermost driver layer"
    statement = "Hierarchical hashed timing wheel (6 levels x 64 slots, 1 ms base) with pinned intrusive timer entries, layered over an inner `Park`."
    implements = [ref.interface("park_trait")]
    consumes = [ref.interface("park_trait")]
    uses = [ref.component("park"), ref.component("runtime"), ref.component("sync"), ref.component("util"), ref.component("loom"), ref.component("coop")]
    forbids = [
        ael.Forbid(ref.component("tokio_test")) { reason = "Production timer code never depends on the test-helper crate." }
        ael.Forbid(ref.component("io_driver")) { reason = "The time driver only knows its inner layer through the Park trait." }
    ]
    satisfies = [ref.requirement("timers")]
    preserves = [ref.invariant("timers_never_fire_early"), ref.invariant("timer_unlinks_before_drop"), ref.invariant("driver_shutdown_wakes_waiters")]
}

impl.Bind(ref.component("time_driver")) {
    owns = [impl.glob("tokio/src/time/driver/**", purpose = "Hierarchical 6-level timing wheel, pinned intrusive timer entries, and outermost `Park` layer.")]
    code = [
        impl.symbol("Driver", file = "tokio/src/time/driver/mod.rs", purpose = "Outermost `Park` driver advancing the timing wheel and auto-advancing paused clocks.")
        impl.symbol("wheel::Wheel", purpose = "6-level x 64-slot hashed timing wheel with O(1) insert, remove, and bitfield next-expiration scan.")
        impl.symbol("entry::TimerEntry", purpose = "Pinned intrusive sleep node linking into the wheel without per-timer heap allocation.")
    ]
}

ael.State(ref.component("time_driver"), "wheel") {
    title = "Hierarchical timing wheel"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    statement = "Driver lock guarding the 6-level x 64-slot wheel, pending list, `elapsed` tick, and `next_wake`."
    phases = ["running", "shut_down"]
    transitions = [
        ael.Transition {
            from = "running"
            to = "shut_down"
            via = [ref.component("time_driver").operation("shutdown")]
            condition = "Driver shutdown or drop sets `is_shutdown` and processes timers at `u64::MAX`."
        }
    ]
    preserves = [ref.invariant("timers_never_fire_early"), ref.invariant("timer_unlinks_before_drop")]
}

ext.AtomicBitfieldState(ref.component("time_driver"), "timer_entry") {
    title = "Pinned timer entry state"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    word_type = "AtomicU64"
    flags = ["DEADLINE_TICK", "STATE_PENDING_FIRE", "STATE_DEREGISTERED"]
    exclusive_bits = ["STATE_PENDING_FIRE vs STATE_DEREGISTERED"]
    loom_verified = False
    statement = "Per-sleep pinned `TimerShared` atomic word holding either the true expiration tick, `STATE_PENDING_FIRE`, or `STATE_DEREGISTERED`."
    phases = ["unregistered", "scheduled", "elapsed", "dropped"]
    transitions = [
        ael.Transition {
            from = "unregistered"
            to = "scheduled"
            via = [ref.component("time_driver").operation("reregister")]
            condition = "First poll or reset inserts a future deadline into the wheel."
        }
        ael.Transition {
            from = "unregistered"
            to = "elapsed"
            via = [ref.component("time_driver").operation("reregister")]
            condition = "Initial deadline has already elapsed or driver is shut down."
        }
        ael.Transition {
            from = "scheduled"
            to = "elapsed"
            via = [ref.component("time_driver").operation("park"), ref.component("time_driver").operation("reregister")]
            condition = "Driver advances past the true deadline or reset sets an already-elapsed deadline."
        }
        ael.Transition {
            from = "elapsed"
            to = "scheduled"
            via = [ref.component("time_driver").operation("reregister")]
            condition = "Caller resets an elapsed `Sleep` to a new future deadline."
        }
        ael.Transition {
            from = "unregistered"
            to = "dropped"
            via = [ref.component("time_driver").operation("drop_sleep")]
            condition = "Drop acquires the driver lock to fence concurrent access before freeing."
        }
        ael.Transition {
            from = "scheduled"
            to = "dropped"
            via = [ref.component("time_driver").operation("drop_sleep")]
            condition = "Drop unlinks the intrusive entry from the wheel under the driver lock."
        }
        ael.Transition {
            from = "elapsed"
            to = "dropped"
            via = [ref.component("time_driver").operation("drop_sleep")]
            condition = "Drop synchronizes with driver completion under the lock before freeing."
        }
    ]
    preserves = [ref.invariant("timers_never_fire_early"), ref.invariant("timer_unlinks_before_drop")]
}

impl.Bind(ref.component("time_driver").state("timer_entry")) {
    code = [
        impl.symbol("entry::TimerEntry", purpose = "Pinned intrusive wheel entry whose link pointers are serialized by the driver mutex.")
        impl.symbol("StateCell::extend_expiration", file = "tokio/src/time/driver/entry.rs", purpose = "Updates the atomic deadline tick lock-free when extending an already-scheduled sleep.")
        impl.symbol("StateCell::mark_pending", file = "tokio/src/time/driver/entry.rs", purpose = "CAS-transitions a due entry to `STATE_PENDING_FIRE`, rejecting early fire if a concurrent `reset` extended its deadline.")
    ]
}

ext.DriverOp(ref.component("time_driver"), "park") {
    title = "Time driver park"
    interface = ref.interface("park_trait")
    driver_layer = "time"
    delegates_park = True
    wakes_outside_lock = True
    on_driver_shutdown = "panic"
    statement = "Parks the inner driver until the earliest wheel expiration (rounded up to 1 ms, capped by caller timeout), then fires every elapsed timer."
    writes = [ref.component("time_driver").state("wheel"), ref.component("time_driver").state("timer_entry")]
    effects = ["blocking"]
    pre = ["The time driver is not shut down (asserted)."]
    post = ["`elapsed` never moves backwards even if the clock source does; due entries are unlinked before their wakers run outside the lock."]
    errors = {
        DriverShutdown = "Asserts and panics if `park` is invoked after driver shutdown."
    }
    preserves = [ref.invariant("timers_never_fire_early"), ref.invariant("timer_unlinks_before_drop")]
}

impl.Bind(ref.component("time_driver").operation("park")) {
    code = [
        impl.symbol("Driver::park_internal", purpose = "Parks inner driver until next expiration; with a paused clock parks for zero time and auto-advances to the next timer if nothing woke.")
        impl.symbol("Handle::process_at_time", purpose = "Advances wheel `elapsed` monotonically, drains due timers under lock, and fires their wakers after unlocking.")
        impl.symbol("Wheel::poll", purpose = "Cascades higher wheel levels down and pops the next expired entry.")
    ]
}

ext.DriverOp(ref.component("time_driver"), "reregister") {
    title = "Reregister timer entry"
    driver_layer = "time"
    delegates_park = False
    wakes_outside_lock = True
    on_driver_shutdown = "error"
    statement = "Moves a pinned entry to a new deadline (lock-free when extending an already-scheduled deadline, else under the driver lock), firing immediately if elapsed or shut down."
    writes = [ref.component("time_driver").state("wheel"), ref.component("time_driver").state("timer_entry")]
    pre = ["Caller holds an exclusive pinned reference to the `TimerEntry`."]
    post = ["Unparks the driver if the new deadline is earlier than `next_wake`."]
    errors = {
        Shutdown = "Fires the entry with `Error::shutdown()` when the driver is shut down."
    }
    preserves = [ref.invariant("timers_never_fire_early"), ref.invariant("timer_unlinks_before_drop")]
}

impl.Bind(ref.component("time_driver").operation("reregister")) {
    code = [
        impl.symbol("Handle::reregister", purpose = "Inserts or moves a timer entry in the wheel under the driver lock and unparks if earlier than `next_wake`.")
        impl.symbol("TimerEntry::reset", purpose = "Extends already-scheduled deadlines lock-free via atomic state or acquires the driver lock for earlier/new deadlines.")
    ]
}

ael.Operation(ref.component("time_driver"), "drop_sleep") {
    title = "Unlink and drop sleep"
    statement = "Cancels a pinned `TimerEntry` and acquires the driver lock to remove its intrusive links and fence concurrent driver access before memory is freed."
    writes = [ref.component("time_driver").state("wheel"), ref.component("time_driver").state("timer_entry")]
    pre = ["Called from `TimerEntry::drop` while the entry is still pinned in place."]
    post = ["The wheel holds no dangling pointer to the dropped entry; cancellation does not wake the abandoned task."]
    preserves = [ref.invariant("timer_unlinks_before_drop")]
}

impl.Bind(ref.component("time_driver").operation("drop_sleep")) {
    code = [
        impl.symbol("TimerEntry::drop", file = "tokio/src/time/driver/entry.rs", purpose = "Delegates pinned sleep teardown to `TimerEntry::cancel` before storage frees.")
        impl.symbol("TimerEntry::cancel", file = "tokio/src/time/driver/entry.rs", purpose = "Acquires driver lock via `clear_entry` to fence concurrent firing and unlink intrusive pointers.")
        impl.symbol("Handle::clear_entry", file = "tokio/src/time/driver/mod.rs", purpose = "Locks the wheel and removes a cancelled timer entry safely.")
        impl.symbol("Wheel::remove", file = "tokio/src/time/driver/wheel/mod.rs", purpose = "Unlinks an intrusive timer node from its wheel slot list.")
    ]
}

ext.DriverOp(ref.component("time_driver"), "shutdown") {
    title = "Time driver shutdown"
    driver_layer = "time"
    delegates_park = False
    wakes_outside_lock = True
    on_driver_shutdown = "drain_and_wake"
    statement = "Marks the driver shut down, fires every remaining timer by processing at the end of time, then shuts down the inner park."
    writes = [ref.component("time_driver").state("wheel")]
    post = ["Idempotent: a second call returns immediately; all pending sleeps wake with `Error::shutdown()`."]
    preserves = [ref.invariant("driver_shutdown_wakes_waiters")]
}

impl.Bind(ref.component("time_driver").operation("shutdown")) {
    code = [impl.symbol("Driver::shutdown", file = "tokio/src/time/driver/mod.rs", purpose = "Marks the wheel shut down, fires all remaining timers with `Error::shutdown()`, and shuts down the inner park.")]
}

ael.Invariant("timers_never_fire_early") {
    title = "Timers never fire early"
    category = "safety"
    statement = "A timer is never completed with `Ok` before its deadline as measured by the runtime clock; sub-millisecond durations round up to the next millisecond."
    scope = [ref.component("time_driver")]
    bounds = [ael.Bound { measure = ref.measure("timer_resolution_1ms"), op = "<=", limit = 1.0, workload = "all wheel levels" }]
}

impl.Bind(ref.invariant("timers_never_fire_early")) {
    verified_by = [
        impl.symbol("tokio::tests::time_sleep::sub_ms_delayed_sleep", purpose = "Verifies sub-millisecond sleeps round up instead of firing early.")
        impl.symbol("tokio::tests::time_sleep::reset_future_sleep_before_fire", purpose = "Verifies extending a sleep deadline prevents firing at the old tick.")
        impl.symbol("tokio::src::time::driver::tests::reset_future", purpose = "Driver unit test verifying lazy deadline extension reschedules accurately.")
    ]
}

ael.Invariant("timer_unlinks_before_drop") {
    title = "Timer unlinks before drop"
    category = "safety"
    statement = "Dropping a pinned `TimerEntry` synchronizes under the driver lock and unlinks its intrusive pointers from the wheel before freeing its stack/heap storage."
    scope = [ref.component("time_driver")]
    when = [ael.ConfigGate { config = ref.component("runtime").config("enable_time"), any_of = ["on"] }]
}

impl.Bind(ref.invariant("timer_unlinks_before_drop")) {
    verified_by = [
        impl.symbol("tokio::tests::time_sleep::drop_after_reschedule_at_new_scheduled_time", purpose = "Verifies dropping a rescheduled sleep cleanly unlinks it from the wheel.")
        impl.symbol("tokio::tests::time_sleep::drop_from_wake", purpose = "Verifies dropping a sleep inside its own waker does not leave dangling wheel links.")
    ]
}

ael.Decision("hierarchical_timing_wheel") {
    title = "Hierarchical timing wheel"
    statement = "Timers live in a six-level hashed timing wheel with 64 slots per level, cascading entries down as time advances."
    rationale = "Insert and cancel are O(1) with zero per-timer heap allocation; occupancy bitfields find the next expiration without a heap; lazy resets make extending a deadline lock-free."
    governs = [ref.component("time_driver")]
    rejected_alternatives = {
        binary_heap = "O(log n) insert and arbitrary-delete with a lock held, and no cheap way to support lock-free lazy reset."
        per_timer_os_timer = "One OS timer per sleep would exhaust kernel resources and add a syscall per timer."
    }
}

ael.Tradeoff("timer_granularity_vs_scale") {
    title = "Timer granularity vs scale"
    statement = "Quantize deadlines onto a 1 ms timing wheel instead of programming exact nanosecond OS timers per sleep."
    rationale = "O(1) wheel insertion and bitfield scanning scale to millions of timers per runtime while rounding up preserves the never-fire-early guarantee."
    via = [ref.component("time_driver").operation("park"), ref.component("time_driver").operation("reregister")]
    sides = [
        ael.TradeoffSide { item = ref.requirement("timers"), direction = "improves", explanation = "O(1) insert/cancel with zero per-timer OS handles or heap nodes." }
        ael.TradeoffSide { item = ref.invariant("timers_never_fire_early"), direction = "degrades", explanation = "Sub-millisecond deadlines incur up to 1 ms of rounding delay.", measures = [ref.measure("timer_resolution_1ms")] }
    ]
}
