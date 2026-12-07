# Runtime-agnostic synchronization primitives and MPSC channels.

import ael
import ael.impl
import ael.ref
import ext

ael.Component("sync") {
    title = "Async sync primitives"
    parent = ref.component("tokio")
    statement = "Async synchronization primitives built only on wakers and loom atomics: batch semaphore, `Mutex`, `RwLock`, `Semaphore`, `Notify`, `Barrier`, `OnceCell`, `oneshot`, `broadcast`, `watch`, and `AtomicWaker`."
    description = "Primitives work on any executor; selected primitives compile privately for internal runtime use even without the `sync` feature."
    implements = [ref.interface("tokio_public_api")]
    uses = [
        ael.Use(ref.component("util")) { purpose = "Intrusive linked lists of waiters and WakeList." }
        ael.Use(ref.component("loom")) { purpose = "Atomics, Mutex, and UnsafeCell." }
        ael.Use(ref.component("future")) { purpose = "`block_on` for `blocking_lock`/`blocking_recv`/`blocking_send`." }
        ael.Use(ref.component("coop")) { purpose = "Channel receives and semaphore acquires spend coop budget." }
    ]
    forbids = [
        ael.Forbid(ref.component("fs")) { reason = "Synchronization primitives are runtime-agnostic and sit below every resource." }
        ael.Forbid(ref.component("process")) { reason = "Synchronization primitives are runtime-agnostic and sit below every resource." }
        ael.Forbid(ref.component("runtime")) { reason = "Primitives must work with any executor, so they never reach into runtime internals." }
        ael.Forbid(ref.component("signal")) { reason = "Signal builds on watch, not the reverse." }
        ael.Forbid(ref.component("task_api")) { reason = "Primitives never spawn tasks." }
        ael.Forbid(ref.component("time_driver")) { reason = "Primitives never depend on timer internals." }
        ael.Forbid(ref.component("mio_crate")) { reason = "Primitives never perform OS I/O." }
        ael.Forbid(ref.component("tokio_test")) { reason = "Production code never depends on the test-helper crate." }
    ]
    satisfies = [ref.requirement("async_sync_primitives")]
    preserves = [
        ref.invariant("semaphore_fifo_fairness")
        ref.invariant("oneshot_single_delivery")
        ref.invariant("watch_observes_final_value")
        ref.invariant("wake_outside_locks")
        ref.invariant("no_nested_blocking_runtime")
    ]
}

impl.Bind(ref.component("sync")) {
    owns = [impl.glob("tokio/src/sync/**", purpose = "Runtime-agnostic async synchronization primitives and channels.")]
    code = [
        impl.symbol("batch_semaphore::Semaphore", purpose = "Shared fair intrusive batch semaphore backing `Mutex`, `RwLock`, `Semaphore`, and bounded mpsc.")
        impl.symbol("mutex::Mutex", purpose = "Async mutual-exclusion lock backed by a 1-permit batch semaphore.")
        impl.symbol("rwlock::RwLock", purpose = "Fair async read-write lock where readers take 1 permit and writers take all `MAX_READS` permits.")
        impl.symbol("notify::Notify", purpose = "Single- and broadcast-waiter task notification primitive.")
        impl.symbol("Notify::notify_waiters", file = "tokio/src/sync/notify.rs", purpose = "Drains waiting tasks into `WakeList` under the waiter lock and wakes them after lock release.")
        impl.symbol("broadcast::Sender", purpose = "Multi-producer multi-consumer ring-buffer broadcast channel.")
        impl.symbol("oneshot::Sender", purpose = "Single-use channel sender enforcing at-most-once value publication.")
    ]
}

ext.AtomicBitfieldState(ref.component("sync"), "semaphore_permits") {
    title = "Batch semaphore permits"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    word_type = "AtomicUsize"
    flags = ["CLOSED_BIT0", "AVAILABLE_PERMITS_SHIFT1"]
    loom_verified = True
    statement = "Batch semaphore state: `AtomicUsize` of available permits shifted left one bit with a `CLOSED` flag in bit 0, plus a mutex-protected FIFO waiter list."
    phases = ["open", "closed"]
    transitions = [
        ael.Transition {
            from = "open"
            to = "closed"
            via = [ref.component("sync").operation("semaphore_close")]
            condition = "Sets `CLOSED` in the counter while holding the waiter lock, then wakes every queued waiter."
        }
    ]
    preserves = [ref.invariant("semaphore_fifo_fairness")]
}

impl.Bind(ref.component("sync").state("semaphore_permits")) {
    code = [
        impl.symbol("batch_semaphore::Semaphore", purpose = "Holds the packed `AtomicUsize` permit/closed word and mutex-protected FIFO waitlist.")
        impl.symbol("Semaphore::MAX_PERMITS", file = "tokio/src/sync/batch_semaphore.rs", purpose = "Upper permit bound (`usize::MAX >> 3`) shared by `Mutex`, `RwLock`, `Semaphore`, and bounded mpsc.")
    ]
}

ext.AsyncOp(ref.component("sync"), "semaphore_acquire") {
    title = "Acquire semaphore permits"
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "fifo_waiters"
    loom_tested = True
    statement = "CASes the needed permits off the counter; if too few are available it takes what is there and enqueues a waiter (lock taken before the CAS) that accumulates the rest."
    writes = [ref.component("sync").state("semaphore_permits")]
    calls = [ref.component("coop").operation("poll_proceed")]
    effects = {forbids = ["blocking"]}
    pre = ["Requested permit count does not exceed `MAX_PERMITS`."]
    post = [
        "Older queued multi-permit requests (such as `RwLock::write`) are served ahead of later smaller requests."
        "Dropping an `Acquire` future unlinks the waiter and returns any partially assigned permits via `release`."
    ]
    errors = {
        Closed = "Fails with `AcquireError` / `TryAcquireError::Closed` once the semaphore is closed."
        TooMany = "Panics when requesting more than `MAX_PERMITS`."
    }
    preserves = [ref.invariant("semaphore_fifo_fairness")]
}

impl.Bind(ref.component("sync").operation("semaphore_acquire")) {
    code = [
        impl.symbol("Semaphore::poll_acquire", purpose = "CASes available permits or enqueues an intrusive waiter accumulating remaining permits in FIFO order.")
        impl.symbol("batch_semaphore::Semaphore::try_acquire", purpose = "Non-blocking fast-path permit CAS.")
        impl.symbol("Acquire::drop", purpose = "Unlinks a cancelled waiter and releases any partially assigned permits.")
    ]
}

ael.Operation(ref.component("sync"), "semaphore_release") {
    title = "Release semaphore permits"
    statement = "Assigns released permits to waiters from the front of the queue, waking each fully satisfied waiter after dropping the lock, and returns the remainder to the counter."
    writes = [ref.component("sync").state("semaphore_permits")]
    effects = {forbids = ["blocking"]}
    pre = ["Added permits do not overflow `MAX_PERMITS`."]
    post = ["Satisfied waiters are woken via `WakeList` strictly after releasing the waiter mutex."]
    errors = {
        Overflow = "Panics when the added permits would exceed `MAX_PERMITS`."
    }
    preserves = [ref.invariant("semaphore_fifo_fairness"), ref.invariant("wake_outside_locks")]
}

impl.Bind(ref.component("sync").operation("semaphore_release")) {
    code = [
        impl.symbol("batch_semaphore::Semaphore::release", purpose = "Public-internal release entrypoint delegating under the waiter lock when waiters are present.")
        impl.symbol("Semaphore::add_permits_locked", purpose = "Assigns released permits to queued waiters (partially filling the head) before returning any to the counter, waking satisfied waiters via `WakeList` outside the lock.")
    ]
}

ael.Operation(ref.component("sync"), "semaphore_close") {
    title = "Close semaphore"
    statement = "Closes the semaphore so no new permits are issued and every pending waiter wakes with a closed error."
    writes = [ref.component("sync").state("semaphore_permits")]
    post = ["Idempotent; sets `CLOSED` under the waiter lock and wakes all queued waiters outside the lock."]
    preserves = [ref.invariant("semaphore_fifo_fairness"), ref.invariant("wake_outside_locks")]
}

impl.Bind(ref.component("sync").operation("semaphore_close")) {
    code = [impl.symbol("batch_semaphore::Semaphore::close", purpose = "Sets `CLOSED` under the waiter lock and drains all queued waiters for wake outside the lock.")]
    verified_by = [
        impl.symbol("tokio::src::sync::tests::semaphore_batch::close_semaphore_prevents_acquire", purpose = "Verifies new acquires fail with closed error once `close()` runs.")
        impl.symbol("tokio::src::sync::tests::semaphore_batch::close_semaphore_notifies_permit1", purpose = "Verifies closing wakes pending waiters with closed error.")
    ]
}

ext.AtomicBitfieldState(ref.component("sync"), "oneshot_slot") {
    title = "Oneshot slot state"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    word_type = "AtomicUsize"
    flags = ["RX_TASK_SET", "VALUE_SENT", "CLOSED", "TX_TASK_SET"]
    loom_verified = True
    statement = "Single-use channel state word coordinating value publication, receiver/sender waker installation, and closure."
    phases = ["open", "sent", "closed"]
    transitions = [
        ael.Transition {
            from = "open"
            to = "sent"
            via = [ref.component("sync").operation("oneshot_send")]
            condition = "Sender writes the value and atomically sets `VALUE_SENT` while the receiver is open."
        }
        ael.Transition {
            from = "open"
            to = "closed"
            via = [ref.component("sync").operation("oneshot_recv")]
            condition = "Receiver closes/drops or Sender drops before sending."
        }
        ael.Transition {
            from = "sent"
            to = "closed"
            via = [ref.component("sync").operation("oneshot_recv")]
            condition = "Receiver consumes the value or drops after send."
        }
    ]
    preserves = [ref.invariant("oneshot_single_delivery")]
}

impl.Bind(ref.component("sync").state("oneshot_slot")) {
    code = [impl.file("tokio/src/sync/oneshot.rs", purpose = "Lock-free single-use slot and atomic bitfield coordinating value transfer and wakers.")]
}

ael.Operation(ref.component("sync"), "oneshot_send") {
    title = "Oneshot Send"
    interface = ref.interface("tokio_public_api")
    statement = "Consumes the `oneshot::Sender`, publishes the sole value into the slot, and wakes the receiver if `RX_TASK_SET`."
    writes = [ref.component("sync").state("oneshot_slot")]
    effects = {forbids = ["blocking"]}
    pre = ["Caller owns the `oneshot::Sender` (compile-time move enforces at-most-once send)."]
    post = ["Value ownership transfers to the receiver if open; otherwise the unsent value is returned in `Err(t)`."]
    errors = {
        ReceiverDropped = "Returns `Err(value)` when the receiver already closed or dropped."
    }
    preserves = [ref.invariant("oneshot_single_delivery")]
}

impl.Bind(ref.component("sync").operation("oneshot_send")) {
    code = [impl.symbol("oneshot::Sender::send", purpose = "Writes the sole value, sets `VALUE_SENT`, and wakes the receiver if `RX_TASK_SET`.")]
    verified_by = [impl.symbol("tokio::tests::sync_oneshot::send_recv", purpose = "Verifies single value transfer from sender to receiver.")]
}

ext.AsyncOp(ref.component("sync"), "oneshot_recv") {
    title = "Oneshot receive"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "single_waiter"
    loom_tested = True
    statement = "Polls the oneshot slot for the single published value or observes sender closure as `RecvError`."
    reads = [ref.component("sync").state("oneshot_slot")]
    writes = [ref.component("sync").state("oneshot_slot")]
    post = ["Delivers the value at most once; dropping the receiver sets `CLOSED` and wakes any `Sender::closed()` waiter."]
    errors = {
        RecvError = "Returned when the `Sender` was dropped without sending."
    }
    preserves = [ref.invariant("oneshot_single_delivery")]
}

impl.Bind(ref.component("sync").operation("oneshot_recv")) {
    code = [impl.file("tokio/src/sync/oneshot.rs", purpose = "Polls `VALUE_SENT` under coop budget or observes sender closure as `RecvError`.")]
    verified_by = [impl.symbol("tokio::tests::sync_oneshot::close_rx", purpose = "Verifies closing the receiver sets `CLOSED` and rejects subsequent sends.")]
}

ael.State(ref.component("sync"), "watch_value") {
    title = "Watch latest value"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "rwlock"
    consistency = "latest-value with monotonic version and closed bit"
    statement = "Single `RwLock`-protected value paired with an atomic version counter and per-receiver last-seen version."
    preserves = [ref.invariant("watch_observes_final_value")]
}

impl.Bind(ref.component("sync").state("watch_value")) {
    code = [impl.file("tokio/src/sync/watch.rs", purpose = "`RwLock`-guarded latest value, atomic monotonic version counter, and `Notify` broadcast.")]
}

ael.Operation(ref.component("sync"), "channel") {
    title = "Create watch channel"
    interface = ref.interface("tokio_public_api")
    statement = "Creates a watch channel holding an initial value marked seen by its initial receiver."
    writes = [ref.component("sync").state("watch_value")]
    post = ["`borrow()` reads the initial value immediately; `changed()` waits for a newer version or sender closure."]
    preserves = [ref.invariant("watch_observes_final_value")]
}

impl.Bind(ref.component("sync").operation("channel")) {
    code = [impl.symbol("channel", file = "tokio/src/sync/watch.rs", purpose = "Initializes shared watch state with version 0 marked seen by the initial receiver.")]
    verified_by = [impl.symbol("tokio::tests::sync_watch::single_rx_recv", purpose = "Verifies watch channel creation and single-receiver update delivery.")]
}

ael.Operation(ref.component("sync"), "watch_send") {
    title = "Watch replace value"
    interface = ref.interface("tokio_public_api")
    statement = "Acquires the value write lock, replaces the latest value, increments the version, and notifies all waiting receivers."
    writes = [ref.component("sync").state("watch_value")]
    effects = ["blocking"]
    post = ["`send_replace` succeeds and returns the old value even with zero receivers; `send` rejects the value if no receivers exist."]
    errors = {
        SendError = "`Sender::send` returns the value when all receivers have dropped."
    }
    preserves = [ref.invariant("watch_observes_final_value")]
}

impl.Bind(ref.component("sync").operation("watch_send")) {
    code = [
        impl.symbol("Sender::send_replace", file = "tokio/src/sync/watch.rs", purpose = "Acquires the synchronous write lock (waiting briefly for any live `borrow()` read guards), replaces the value, bumps version, and wakes receivers.")
        impl.symbol("Sender::send", file = "tokio/src/sync/watch.rs", purpose = "Publishes a new value only while at least one receiver remains alive.")
    ]
}

ext.AsyncOp(ref.component("sync"), "watch_changed") {
    title = "Watch await change"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = False
    wakeup_guarantee = "broadcast_all"
    loom_tested = True
    statement = "Waits for an unseen watch version and marks it seen on return, or reports sender closure after the final value has been observed."
    reads = [ref.component("sync").state("watch_value")]
    writes = [ref.component("sync").state("watch_value")]
    post = ["Arms notification before inspecting the version to prevent missed wakes; cancelling a pending `changed()` leaves the receiver version unchanged."]
    errors = {
        Closed = "Returns `RecvError` only after the sender has dropped and the latest version was already seen."
    }
    preserves = [ref.invariant("watch_observes_final_value")]
}

impl.Bind(ref.component("sync").operation("watch_changed")) {
    code = [
        impl.symbol("Receiver::changed", file = "tokio/src/sync/watch.rs", purpose = "Arms notification before checking version so concurrent updates never miss a wake.")
        impl.symbol("maybe_changed", file = "tokio/src/sync/watch.rs", purpose = "Compares receiver version against shared version and distinguishes unseen final values from closure.")
    ]
    verified_by = [impl.symbol("watch_spurious_wakeup", file = "tokio/src/sync/watch.rs", purpose = "Unit test ensuring spurious wakes do not report unchanged versions.")]
}

ael.Invariant("semaphore_fifo_fairness") {
    title = "Semaphore FIFO fairness"
    category = "safety"
    statement = "Permits are granted to queued waiters strictly in arrival order, so a large request (such as an `RwLock` writer) is never starved by later small requests."
    description = "Fast-path acquires skip the queue; fairness holds because the counter stays zero while any waiter is queued."
    scope = [ref.component("sync")]
}

impl.Bind(ref.invariant("semaphore_fifo_fairness")) {
    verified_by = [
        impl.symbol("tokio::src::sync::tests::semaphore_batch::poll_acquire_many_unavailable", purpose = "Verifies a queued multi-permit waiter blocks later smaller requests from barging.")
        impl.symbol("tokio::src::sync::tests::semaphore_batch::cancel_acquire_releases_permits", purpose = "Verifies dropping a partially satisfied waiter releases its permits to the next waiter.")
        impl.symbol("tokio::src::sync::tests::loom_semaphore_batch::batch", purpose = "Loom check verifying FIFO multi-permit assignment under concurrent releases.")
        impl.symbol("tokio::src::sync::tests::loom_semaphore_batch::concurrent_cancel", purpose = "Loom check verifying cancellation racing permit handoff preserves permit count and fairness.")
        impl.symbol("tokio::src::sync::tests::loom_rwlock::concurrent_read_write", purpose = "Loom check verifying `RwLock` writers are not starved by concurrent readers.")
    ]
}

ael.Invariant("oneshot_single_delivery") {
    title = "Oneshot single delivery"
    category = "safety"
    statement = "A oneshot channel delivers its value to at most one receiver; a closed receiver rejects send and a dropped sender resolves receive with `RecvError`."
    scope = [ref.component("sync")]
}

impl.Bind(ref.invariant("oneshot_single_delivery")) {
    verified_by = [
        impl.symbol("tokio::tests::sync_oneshot::send_recv", purpose = "Verifies normal single-value delivery.")
        impl.symbol("tokio::tests::sync_oneshot::close_rx", purpose = "Verifies closed receiver rejects send and returns the unsent value.")
        impl.symbol("tokio::src::sync::tests::loom_oneshot::smoke", purpose = "Loom check for concurrent send, recv, and drop interleavings.")
    ]
}

ael.Invariant("watch_observes_final_value") {
    title = "Watch observes final value"
    category = "consistency"
    statement = "A watch receiver with an unseen version observes that final value before `changed()` reports sender closure, and versions never regress."
    scope = [ref.component("sync")]
}

impl.Bind(ref.invariant("watch_observes_final_value")) {
    verified_by = [
        impl.symbol("tokio::tests::sync_watch::rx_observes_final_value", purpose = "Verifies an unseen last value is delivered before `changed()` reports closure.")
        impl.symbol("tokio::tests::sync_watch::borrow_and_update", purpose = "Verifies `borrow_and_update` advances the receiver's seen version monotonically.")
        impl.symbol("tokio::src::sync::tests::loom_watch::smoke", purpose = "Loom check for concurrent watch updates, drops, and receiver polls.")
    ]
}

ael.Decision("single_batch_semaphore_core") {
    title = "Shared batch semaphore core"
    statement = "`Mutex`, `RwLock`, `Semaphore`, and bounded mpsc capacity all share one fair intrusive batch semaphore."
    rationale = "One loom-verified waiter queue gives every primitive FIFO fairness and cancellation safety instead of re-implementing them per type."
    motivated_by = [ref.invariant("semaphore_fifo_fairness")]
    governs = [ref.component("sync"), ref.component("sync_mpsc")]
    rejected_alternatives = {
        per_primitive_queues = "Separate waiter logic in each primitive multiplies the unsafe intrusive-list code that needs loom coverage."
        unfair_spin_acquire = "Letting newcomers barge ahead starves RwLock writers under constant reader load."
    }
}

# ===================================================================
# mpsc
# ===================================================================

ael.Component("sync_mpsc") {
    title = "Bounded & unbounded MPSC"
    parent = ref.component("sync")
    statement = "Multi-producer single-consumer channels: a lock-free block-linked list of slots with a semaphore (bounded) or `AtomicUsize` (unbounded) gating capacity."
    uses = [
        ael.Use(ref.component("sync")) { purpose = "batch_semaphore for capacity, Notify for `closed()`, AtomicWaker for the receiver." }
        ael.Use(ref.component("time")) { purpose = "`Sender::send_timeout` wraps `reserve` in `time::timeout`." }
        ael.Use(ref.component("park")) { purpose = "`try_recv` parks on a CachedParkThread while a concurrent send is mid-push (`TryPopResult::Busy`)." }
        ael.Use(ref.component("future")) { purpose = "`block_on` for blocking_send/recv." }
        ael.Use(ref.component("loom")) { purpose = "Atomics for the block list." }
        ael.Use(ref.component("coop")) { purpose = "`recv` spends coop budget per received value." }
    ]
    preserves = [ref.invariant("mpsc_bounded_capacity"), ref.invariant("bounded_channel_drains_reservations")]
}

impl.Bind(ref.component("sync_mpsc")) {
    owns = [impl.glob("tokio/src/sync/mpsc/**", purpose = "Bounded and unbounded MPSC channels, lock-free block list, and synchronous/timeout send adapters.")]
    code = [
        impl.symbol("bounded::Sender", purpose = "Cloneable bounded sender backed by the capacity semaphore.")
        impl.symbol("bounded::Receiver", purpose = "Single-consumer bounded receiver releasing permits per popped item.")
        impl.symbol("Sender::send_timeout", file = "tokio/src/sync/mpsc/bounded.rs", purpose = "Timed bounded send wrapping `reserve` in `tokio::time::timeout`.")
        impl.symbol("Sender::blocking_send", file = "tokio/src/sync/mpsc/bounded.rs", purpose = "Synchronous send bridge via `future::block_on` for non-async callers.")
        impl.symbol("chan::Chan", purpose = "Shared channel core pairing the block-linked list with bounded or unbounded semaphore accounting.")
        impl.symbol("list::Tx", purpose = "Lock-free multi-producer tail writer appending values into linked slot blocks.")
    ]
}

ael.State(ref.component("sync_mpsc"), "bounded_queue") {
    title = "Bounded MPSC queue"
    form = "stream"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    statement = "Lock-free block list of queued messages paired with a capacity semaphore accounting for free slots, outstanding `Permit`s, and unread messages."
    phases = ["open", "draining", "exhausted"]
    transitions = [
        ael.Transition {
            from = "open"
            to = "draining"
            via = [ref.component("sync_mpsc").operation("close_receiver")]
            condition = "Receiver calls `close()` (or all senders drop), stopping new permit reservations."
        }
        ael.Transition {
            from = "draining"
            to = "exhausted"
            via = [ref.component("sync_mpsc").operation("recv")]
            condition = "All queued messages and pre-existing `Permit` reservations have settled."
        }
    ]
    preserves = [ref.invariant("mpsc_bounded_capacity"), ref.invariant("bounded_channel_drains_reservations")]
}

ext.AsyncOp(ref.component("sync_mpsc"), "reserve_capacity") {
    title = "Reserve MPSC permit"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "fifo_waiters"
    loom_tested = True
    statement = "Acquires one semaphore permit before publishing a value, returning a `Permit` or `OwnedPermit` that sends synchronously."
    calls = [ref.component("sync").operation("semaphore_acquire")]
    writes = [ref.component("sync_mpsc").state("bounded_queue")]
    pre = ["Channel was created with `buffer > 0`."]
    post = [
        "Cancelling a pending `reserve()` drops its waiter without consuming capacity."
        "Dropping an acquired `Permit` returns its slot to the semaphore; sending with a held `Permit` succeeds even after `Receiver::close()`."
    ]
    errors = {
        Closed = "Returns `SendError` once the receiver has closed or dropped."
    }
    preserves = [ref.invariant("mpsc_bounded_capacity"), ref.invariant("bounded_channel_drains_reservations")]
}

impl.Bind(ref.component("sync_mpsc").operation("reserve_capacity")) {
    code = [
        impl.symbol("bounded::Sender::reserve_inner", purpose = "Awaits one capacity semaphore permit before returning a send reservation.")
        impl.symbol("Permit::drop", purpose = "Returns an unused borrowed reservation permit to the capacity semaphore.")
        impl.symbol("OwnedPermit::drop", purpose = "Returns an unused owned reservation permit to the capacity semaphore.")
    ]
}

ext.AsyncOp(ref.component("sync_mpsc"), "send") {
    title = "Bounded MPSC Send"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "conditional"
    cancel_note = "Cancelling `send()` before a permit is acquired drops the supplied value without publishing it; use `reserve()` in `select!` to avoid losing the value."
    coop_budgeted = True
    wakeup_guarantee = "single_waiter"
    loom_tested = True
    statement = "Reserves one semaphore permit (waiting if the buffer is full), then pushes the value into the block list and wakes the receiver."
    calls = [ref.component("sync_mpsc").operation("reserve_capacity")]
    writes = [ref.component("sync_mpsc").state("bounded_queue")]
    pre = ["`channel(buffer)` was created with `buffer > 0` (asserted)."]
    post = ["Value is appended in FIFO send order and capacity remains held until `recv` removes it."]
    errors = {
        Closed = "`SendError` returns the value once the `Receiver` is dropped or closed."
        BlockingInAsync = "`blocking_send` panics when called inside an async execution context."
    }
    preserves = [ref.invariant("mpsc_bounded_capacity")]
}

impl.Bind(ref.component("sync_mpsc").operation("send")) {
    code = [
        impl.symbol("bounded::Sender::send", purpose = "Reserves a permit then publishes the value into the block list.")
        impl.symbol("bounded::Sender::reserve", purpose = "Cancel-safe permit reservation separating backpressure wait from value consumption.")
        impl.symbol("bounded::channel", purpose = "Constructs a bounded channel asserting `buffer > 0`.")
        impl.symbol("Permit::send", purpose = "Synchronously publishes a value using a held permit even after `Receiver::close()`.")
    ]
}

ael.Operation(ref.component("sync_mpsc"), "close_receiver") {
    title = "Close MPSC receiver"
    interface = ref.interface("tokio_public_api")
    statement = "Closes the semaphore to stop new reservations while leaving already-queued messages and held `Permit`s drainable."
    calls = [ref.component("sync").operation("semaphore_close")]
    writes = [ref.component("sync_mpsc").state("bounded_queue")]
    post = ["Idempotent; `Receiver::drop` also closes and discards any remaining buffered values."]
    preserves = [ref.invariant("bounded_channel_drains_reservations")]
}

impl.Bind(ref.component("sync_mpsc").operation("close_receiver")) {
    code = [
        impl.symbol("bounded::Receiver::close", purpose = "Closes the capacity semaphore so new reservations fail while buffered items remain drainable.")
        impl.symbol("chan::Rx::close", purpose = "Internal close path shared across bounded and unbounded receivers.")
    ]
}

ext.AsyncOp(ref.component("sync_mpsc"), "recv") {
    title = "MPSC receive"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "fifo_waiters"
    loom_tested = True
    statement = "Pops the next value in send order, returning one permit per value; returns `None` only after close and all buffered items plus held permits settle."
    reads = [ref.component("sync_mpsc").state("bounded_queue")]
    writes = [ref.component("sync_mpsc").state("bounded_queue")]
    calls = [ref.component("coop").operation("poll_proceed"), ref.component("sync").operation("semaphore_release")]
    post = [
        "Cancel-safe: dropping a pending `recv()` consumes no message."
        "After `close()`, already-sent values and values published via pre-existing `Permit`s are delivered before `None`."
    ]
    preserves = [ref.invariant("mpsc_bounded_capacity"), ref.invariant("bounded_channel_drains_reservations")]
}

impl.Bind(ref.component("sync_mpsc").operation("recv")) {
    code = [
        impl.symbol("bounded::Receiver::recv", purpose = "Public async receive popping queued messages in FIFO order.")
        impl.symbol("chan::Rx::recv", purpose = "Spends coop budget, pops the next block slot, and releases one semaphore permit per received item.")
    ]
}

ael.Operation(ref.component("sync_mpsc"), "try_recv") {
    title = "MPSC try receive"
    interface = ref.interface("tokio_public_api")
    statement = "Returns the next value, `Empty`, or `Disconnected` without awaiting, but parks the calling thread briefly if a sender has claimed a slot and not yet written it."
    reads = [ref.component("sync_mpsc").state("bounded_queue")]
    writes = [ref.component("sync_mpsc").state("bounded_queue")]
    effects = ["blocking"]
    post = ["Returns the next message, `TryRecvError::Empty`, or `TryRecvError::Disconnected`."]
    errors = {
        Empty = "No value is currently available and senders remain."
        Disconnected = "Channel is closed and empty."
    }
}

impl.Bind(ref.component("sync_mpsc").operation("try_recv")) {
    code = [impl.symbol("chan::Rx::try_recv", purpose = "Non-async receive that briefly parks on `CachedParkThread` only while an in-flight sender finishes writing a claimed slot.")]
    verified_by = [impl.symbol("tokio::src::sync::tests::loom_mpsc::try_recv", purpose = "Loom check verifying `try_recv` across concurrent slot claim/write races.")]
}

ael.Invariant("mpsc_bounded_capacity") {
    title = "MPSC bounded capacity"
    category = "safety"
    statement = "Queued values plus outstanding reserved `Permit`s never exceed `buffer`; each send consumes a semaphore permit that only a receive (or dropping an unused `Permit`) returns."
    scope = [ref.component("sync_mpsc")]
}

impl.Bind(ref.invariant("mpsc_bounded_capacity")) {
    verified_by = [
        impl.symbol("tokio::tests::sync_mpsc::send_recv_buffer_limited", purpose = "Verifies buffered sends block once `buffer` slots are occupied.")
        impl.symbol("tokio::tests::sync_mpsc::drop_permit_releases_permit", purpose = "Verifies dropping an unused `Permit` restores capacity immediately.")
        impl.symbol("tokio::src::sync::tests::loom_mpsc::closing_and_sending", purpose = "Loom check for concurrent send, permit release, and close accounting.")
    ]
}

ael.Invariant("bounded_channel_drains_reservations") {
    title = "MPSC close drains permits"
    category = "safety"
    statement = "After `Receiver::close()`, `recv()` returns `None` only after all queued messages and outstanding `Permit` reservations have settled."
    scope = [ref.component("sync_mpsc")]
    when = [ael.ConfigGate { config = ref.component("tokio").config("sync"), any_of = ["on"] }]
}

impl.Bind(ref.invariant("bounded_channel_drains_reservations")) {
    verified_by = [
        impl.symbol("tokio::tests::sync_mpsc::recv_close_gets_none_reserved", purpose = "Verifies `recv()` waits for pre-existing `Permit`s to publish or drop before returning `None`.")
        impl.symbol("tokio::tests::sync_mpsc::ready_close_cancel_bounded", purpose = "Verifies closing a full bounded channel drains already-queued values cleanly.")
    ]
}

ael.Flow("bounded_channel_close_and_drain") {
    title = "MPSC close and drain"
    mode = "pipeline"
    trigger = ref.component("sync_mpsc").operation("close_receiver")
    statement = "Closes bounded admission, lets pre-existing permits publish or drop, and drains all buffered values before signaling end of stream."
    steps = [
        ael.Step(ref.component("sync_mpsc").operation("close_receiver")) { action = "Closes the capacity semaphore so new `reserve()` calls fail with `SendError`." }
        ael.Step(ref.component("sync_mpsc").operation("send")) { action = "Any already-held `Permit` either publishes its value or drops to settle its slot." }
        ael.Step(ref.component("sync_mpsc").operation("recv")) { action = "Drains remaining queued messages until empty and returns `None`." }
    ]
    preserves = [ref.invariant("bounded_channel_drains_reservations")]
}
