"""Tokio-specific AEL vocabulary: lock-free atomic bitfields, thread-affine task operations, cancel-safe async operations, layered Park driver operations, and Cargo feature flags."""
import ael

schema AtomicBitfieldState[comp: ael.ComponentRef, slug: str](ael.State):
    """A lock-free packed atomic state word encoding lifecycle flags, ticks, generations, or an inline ref-count."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "atomic_bitfield"
    # Backing atomic integer type carrying the packed word.
    word_type: "AtomicUsize" | "AtomicU32" | "AtomicU64" = "AtomicUsize"
    # Named bit flags or bit-packed subfields inside the atomic word.
    flags: [str]
    # Mutually exclusive bit combinations that must never be set simultaneously.
    exclusive_bits?: [str]
    # True when high bits pack a reference count governing allocation or slot lifetime.
    ref_counted: bool = False
    # True when concurrent interleavings of this state word are covered by Loom model-checking tests.
    loom_verified: bool = False

    check:
        len(flags) > 0, "AtomicBitfieldState must declare its packed flags or subfields"
        concurrency == "atomic" if len(flags) > 0, "AtomicBitfieldState with flags must declare concurrency = \"atomic\""
        len(preserves or []) > 0 if ref_counted, "ref-counted AtomicBitfieldState must link at least one preserving safety invariant"
        len(transitions or []) > 0 if len(phases or []) > 0, "phased AtomicBitfieldState must declare transitions"

schema LocalTaskOperation[comp: ael.ComponentRef, slug: str](ael.Operation):
    """A task-cell or LocalSet operation whose thread-affinity rules enforce !Send future safety."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "local_task_op"
    # Which thread may legally execute this operation.
    executor: "any_thread" | "owner_scheduler" | "localset_thread"
    # Concrete mutations this operation performs on the task cell or its future stage.
    task_actions: ["poll_future" | "drop_future" | "schedule" | "set_cancelled" | "read_output" | "bind" | "drop_handle"]
    # True when the operation may be invoked from threads outside the owning scheduler or LocalSet.
    cross_thread_safe: bool = False
    # True when race windows of this operation are exercised by Loom concurrency tests.
    loom_tested: bool = False

    check:
        len(task_actions) > 0, "LocalTaskOperation must declare its task_actions"
        (executor != "any_thread") if ("poll_future" in task_actions or "drop_future" in task_actions), "operations that poll_future or drop_future cannot run on any_thread (violates !Send LocalSet safety)"
        not cross_thread_safe if executor == "localset_thread", "localset_thread operations cannot declare cross_thread_safe = True"
        len(pre or []) > 0 if executor in ["owner_scheduler", "localset_thread"], "thread-affine task operations must declare caller affinity preconditions in pre"
        len(preserves or []) > 0 if ("poll_future" in task_actions or "drop_future" in task_actions), "future-polling or future-dropping task operations must link preserving safety invariants"

schema AsyncOp[comp: ael.ComponentRef, slug: str](ael.Operation):
    """An async or poll-based operation with explicit cancellation safety, coop budgeting, and wakeup guarantees."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "async_op"
    # Whether dropping the future mid-poll preserves progress and loses no data (critical in tokio::select!).
    cancel_safe: "yes" | "no" | "conditional"
    # Required explanation of partial state, dropped buffers, or permit effects when cancel_safe is no or conditional.
    cancel_note?: str
    # True when this operation consults crate::coop::poll_proceed on its ready path.
    coop_budgeted: bool = False
    # How waiting tasks are woken when progress occurs.
    wakeup_guarantee: "none" | "single_waiter" | "fifo_waiters" | "broadcast_all" | "scheduler_notify" = "none"
    # True when concurrent wake/cancel races are verified with Loom tests.
    loom_tested: bool = False

    check:
        (cancel_note and len(cancel_note) > 0) if cancel_safe in ["no", "conditional"], "non-cancel-safe or conditional AsyncOp must explain drop behavior in cancel_note"
        len(post or []) > 0, "AsyncOp must declare observable postconditions"
        len(errors or {}) > 0 if cancel_safe == "no", "non-cancel-safe AsyncOp must document failure or misuse outcomes in errors"

schema DriverOp[comp: ael.ComponentRef, slug: str](ael.Operation):
    """An operation on Tokio's nested Park driver stack (Time -> Process -> Signal -> Io -> ParkThread)."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "driver_op"
    # Position in the nested Park driver stack.
    driver_layer: "time" | "process" | "signal" | "io" | "park_thread"
    # True when this operation delegates park/park_timeout inward to the wrapped Park layer.
    delegates_park: bool = False
    # True when wakers collected under an internal driver lock are invoked only after dropping the lock.
    wakes_outside_lock: bool = True
    # Behavior observed by callers once the owning runtime or driver has shut down.
    on_driver_shutdown: "error" | "panic" | "drain_and_wake" | "noop"

    check:
        not delegates_park if driver_layer == "park_thread", "park_thread is the innermost driver layer and cannot delegate park inward"
        len(errors or {}) > 0 if on_driver_shutdown in ["error", "panic"], "driver ops that error or panic on shutdown must document that outcome in errors"
        len(post or []) > 0, "DriverOp must declare observable postconditions"

schema FeatureFlag[comp: ael.ComponentRef, slug: str](ael.Config):
    """A compile-time Cargo feature flag or cfg gate controlling optional Tokio subsystems."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "cargo_feature"
    # Exact Cargo feature name or rustc cfg flag (e.g. "rt-multi-thread", "--cfg tokio_unstable").
    cargo_feature: str
    # Other Cargo features automatically enabled when this feature is active.
    implies?: [str]
    # True when items behind this flag are exempt from Tokio 1.x semver stability guarantees.
    unstable: bool = False

    check:
        set_at == "compile", "FeatureFlag must declare set_at = \"compile\""
        len(cargo_feature) > 0, "FeatureFlag must name its cargo_feature or cfg flag"
        values == ["off", "on"], "FeatureFlag must declare values = [\"off\", \"on\"]"
        default == "off", "Tokio optional FeatureFlags must default to \"off\""
