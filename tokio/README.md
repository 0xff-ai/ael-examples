# Tokio — AEL specification

Verified AEL specification for the [Tokio](https://github.com/tokio-rs/tokio) async Rust runtime workspace ([open in Workbench](https://ael.sh/w/tokio)).

- **Upstream repository:** `tokio-rs/tokio`
- **Pinned commit:** `553cc3b1` (`tokio` v1.15.0)
- **Verification status:** `0 errors, 0 warnings`, `1,095/1,095` public Rust symbols covered (`100%`), `137/137` verifiers resolved (including Loom concurrency tests), `0` `--depth` phase advisories, `.ael/ael.lock` in sync.

## Spec overview

| Metric | Count |
| --- | --- |
| Total entities (all 13 core kinds) | 239 |
| Components (34 internal, 2 external via `impl.Bind.packages`) | 36 |
| Operations (`pre`: 54, `post`: 75, `errors`: 46, `effects`: 37) | 75 |
| States (17 phased state machines, 49 transitions) | 24 |
| Invariants (safety, liveness, consistency, security, budget) | 35 |
| Decisions (all with concrete `rejected_alternatives`) | 14 |
| Configs | 15 |
| Requirements / Interfaces / Flows | 8 / 7 / 7 |
| Assumptions / Constraints / Tradeoffs / Measures | 6 / 5 / 4 / 3 |
| Enforced `forbids` edges / `uses` edges | 69 / 131 |
| Locked code anchors (symbols / files) | 217 / 36 |
| Resolved verifiers | 137 |
| Repo-local `ext.*` typed instances | 55 |

### File layout

- `.ael/ext/tokio.k` — Tokio-specific extension schemas and compile-time KCL `check:` rules.
- `.ael/system.k` — Workspace crates, external dependencies (`mio`, Rust proc-macro crates), requirements, constraints, measures, assumptions, interfaces, Cargo feature flags, and cross-cutting decisions/flows.
- `.ael/foundation/foundation.k` — Loom concurrency shim, leaf utilities (`WakeList`, intrusive lists, slab), `Park` protocol, cooperative budget (`coop`), internal future helpers, and declarative macros (`select!`).
- `.ael/runtime/runtime.k` — Runtime facade, thread-local `CONTEXT`/`ENTERED`, blocking thread pool, public `tokio::task` API (`LocalSet`, `block_in_place`), and `blocking_shim`.
- `.ael/runtime/task.k` — Lock-free task cell (`State` bitfield, `Harness`, `OwnedTasks`, `Inject`, `JoinHandle`).
- `.ael/runtime/scheduler.k` — Current-thread (`BasicScheduler`) and multi-thread work-stealing (`ThreadPool`) schedulers.
- `.ael/io/io.k` — Async I/O traits (`ReadBuf`), `mio`-backed reactor (`ScheduledIo` slab), `io::util`, `net`, and blocking-pool `fs`.
- `.ael/time/time.k` — Time API, pausable `test-util` clock, `Timeout` budget priority, and 6-level hierarchical timing wheel.
- `.ael/os/signal_process.k` — Async-signal-safe self-pipe signal driver and Unix SIGCHLD child reaping + orphan recovery.
- `.ael/sync/sync.k` — Fair batch-semaphore core, `oneshot`, `watch`, and bounded/unbounded `mpsc`.
- `.ael/ecosystem/ecosystem.k` — `tokio-macros`, `tokio-util` (codecs, `CancellationToken`, `DelayQueue`), `tokio-stream`, and `tokio-test`.

## Tokio extension vocabulary (`.ael/ext/tokio.k`)

55 entities (40 operations, 8 states, 7 configs) instantiate five Tokio-native schemas with compile-time KCL `check:` enforcement:

| Schema | Base kind | Instances | Enforced compile-time checks |
| --- | --- | --- | --- |
| `ext.AtomicBitfieldState` | `ael.State` | 8 | Requires non-empty `flags`, enforces `concurrency == "atomic"`, requires safety `preserves` when `ref_counted = True`, and requires `transitions` on phased states. |
| `ext.LocalTaskOperation` | `ael.Operation` | 7 | Rejects `poll_future` or `drop_future` on `executor == "any_thread"` (enforcing `!Send` `LocalSet` safety), rejects `cross_thread_safe = True` on `localset_thread`, and requires affinity `pre` plus safety `preserves`. |
| `ext.AsyncOp` | `ael.Operation` | 22 | Tracks `cancel_safe` (`yes` / `no` / `conditional`), `coop_budgeted`, `wakeup_guarantee`, and `loom_tested`; requires `cancel_note` whenever cancellation safety is `no` or `conditional`, `post` on all ops, and `errors` on non-cancel-safe ops. |
| `ext.DriverOp` | `ael.Operation` | 11 | Encodes position in the nested `Park` stack (`time` -> `process` -> `signal` -> `io` -> `park_thread`), forbids `park_thread` from delegating park inward, and requires `errors` when `on_driver_shutdown` errors or panics. |
| `ext.FeatureFlag` | `ael.Config` | 7 | Enforces `set_at == "compile"`, `values == ["off", "on"]`, `default == "off"` (featureless default build), and non-empty `cargo_feature`. |

## How to verify

Clone `tokio-rs/tokio` at commit `553cc3b1`, copy `.ael/` into the repository root, and run:

```bash
git clone https://github.com/tokio-rs/tokio.git
cd tokio
git checkout 553cc3b1
cp -r /path/to/ael-examples/tokio/.ael .

ael check --strict --depth
ael contract tokio/src/runtime/task/harness.rs
```
