<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/og-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/og-light.png">
    <img alt="The AEL wordmark above the words The Agentic Engineering Language, with bars in four colours labelled Intent, Architecture, Behavior, and Reasoning" src="assets/og-light.png" width="100%">
  </picture>
</p>

<h1 align="center">AEL Examples</h1>

<p align="center">
  Coding agents write code faster than people can understand it. This repository holds verified <a href="https://github.com/0xff-ai/ael">Agentic Engineering Language (AEL)</a> specifications for open-source codebases, capturing each system's intent, architecture, behavior, and reasoning bound directly to upstream source code.
</p>

<p align="center">
  <a href="#examples">Examples</a> ·
  <a href="#try-locally">Try locally</a> ·
  <a href="#example">Example</a> ·
  <a href="#contributing">Contributing</a> ·
  <a href="https://github.com/0xff-ai/ael">AEL</a> ·
  <a href="https://ael.sh/docs">Docs</a> ·
  <a href="https://ael.sh/w/sqlite">Workbench</a>
</p>

---

Every specification in this repository is hosted live in the **AEL Workbench** on [ael.sh](https://ael.sh) with nothing installed. Open **[SQLite](https://ael.sh/w/sqlite)**, **[Redis](https://ael.sh/w/redis)**, **[Tokio](https://ael.sh/w/tokio)**, or **[Preact](https://ael.sh/w/preact)** directly in your browser to inspect their system maps, forbidden boundaries, edit contracts, and `.ael/` source side by side.

- **Browse live on `ael.sh`:** Every example is served interactively at `ael.sh/w/<name>` with the full system map, dependency graph, edit contracts, and linked source files.
- **Four production codebases:** Full specifications for SQLite, Redis, Tokio, and Preact across C, Rust, and TypeScript/JavaScript, with every production file owned by its subsystem and zero catch-all root components.
- **Verified against upstream source:** Every spec passes `ael check --strict --depth` with zero errors, zero warnings, zero depth advisories, 100% public symbol coverage, and `.ael/ael.lock` in sync.
- **Repo-local domain rules & upstream tests:** Each system extends the 13 core AEL kinds under `.ael/ext/*.k` with compile-time `check:` rules and binds verifiers directly to its upstream test suite (Tcl, Loom, C self-tests, Karma/Vitest).

## Examples

| System | Hosted Workbench | Language | Upstream pin | Entities | Typed `ext.*` | Public symbols | Verifiers |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: |
| [**SQLite 3.55.0**](./sqlite/) | [`ael.sh/w/sqlite`](https://ael.sh/w/sqlite) | C | [`sqlite/sqlite@65ceee7c`](https://github.com/sqlite/sqlite/tree/65ceee7c97b1ec3db2c2e76a78f3c254abc1d473) | 332 | 73 | 4,705 / 4,705 (100%) | 368 / 368 |
| [**Redis**](./redis/) | [`ael.sh/w/redis`](https://ael.sh/w/redis) | C | [`redis/redis@e88f6acb`](https://github.com/redis/redis/tree/e88f6acb94c77c9a5b81f0b2a8bd132b2a5c3d3c) | 469 | 212 | 5,006 / 5,006 (100%) | 306 / 306 |
| [**Tokio**](./tokio/) | [`ael.sh/w/tokio`](https://ael.sh/w/tokio) | Rust | [`tokio-rs/tokio@553cc3b1`](https://github.com/tokio-rs/tokio/tree/553cc3b194df875cac8736473e1f01cf3e40a660) | 239 | 55 | 1,095 / 1,095 (100%) | 137 / 137 |
| [**Preact**](./preact/) | [`ael.sh/w/preact`](https://ael.sh/w/preact) | JS / TS | [`preactjs/preact@b17a9323`](https://github.com/preactjs/preact/tree/b17a932342bfdeeaf1dc0fbe4f436c83e258d6c8) | 128 | 28 | 125 / 125 (100%) | 80 / 80 |

### What each specification covers

- **[SQLite](./sqlite/):** Pager 7-state commit machine, WAL vs. rollback journal durability invariants gated on `journal_mode` and `synchronous`, VDBE boundaries forbidding direct WAL access, and typed `StorageOp`, `Pragma`, `FileFormat`, and `ApiEntry` extensions.
- **[Redis](./redis/):** Full 33-component server, CLI, Sentinel, and Cluster model with zero-server-dependency leaf libraries (`platform`, `containers`, `anet`, `ae`), manifest-tracked multi-part AOF and RDB durability, PSYNC2 replication, I/O-thread barriers, and typed `RedisOp`, `DiskFormat`, `WireFormat`, `RedisConfig`, and `RedisState` extensions with compile-time handoff, COW, and crash-commit gates.
- **[Tokio](./tokio/):** Lock-free atomic bitfield task state (`ext.AtomicBitfieldState`), `!Send` `LocalSet` affinity enforcement (`ext.LocalTaskOperation`), cancellation-safety contracts (`ext.AsyncOp`), nested `Park` driver stack (`ext.DriverOp`), and compile-time Cargo feature flags (`ext.FeatureFlag`).
- **[Preact](./preact/):** Recursive DOM reconciler and hydration rules (`ext.ReconcilerOp`), positional hook ordering (`ext.HookOp`), addon chaining invariants (`ext.OptionsHook`), React 16.8 compat divergence tracking (`ext.CompatAdapter`), and package export contracts (`ext.PublicExport`).

## Try locally

1. **Install AEL** (macOS and Linux):

   ```sh
   npm install -g @0xff-ai/ael
   ```

2. **Check out any pinned upstream commit and copy its `.ael/` directory in** (for example, Redis):

   ```sh
   git init redis-demo && cd redis-demo
   git fetch --depth=1 https://github.com/redis/redis.git e88f6acb94c77c9a5b81f0b2a8bd132b2a5c3d3c
   git checkout --detach FETCH_HEAD
   cp -R /path/to/ael-examples/redis/.ael .
   ```

3. **Verify against live source, inspect a file contract, and open the Workbench:**

   ```sh
   ael check --strict --depth
   ael map
   ael contract src/ae.c
   ael serve
   ```

<details>
<summary>Other install methods (shell installer, build from source)</summary>

**Shell installer:**

```sh
curl -fsSL https://ael.sh | sh
```

**From source:** see [0xff-ai/ael](https://github.com/0xff-ai/ael#install).

</details>

## Example

Every specification pairs core architecture boundaries with repo-local typed extensions. In [Redis's `.ael/ext/redis.k`](./redis/.ael/ext/redis.k), operations declare their execution context, cross-executor handoff channel, and durability commit/rollback contract, enforced at KCL compile time:

```kcl
schema RedisOp[comp: ael.ComponentRef, slug: str](ael.Operation):
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    exec_context: ExecContext
    handoff_from?: ExecContext
    handoff_to?: ExecContext
    handoff_channel?: str
    durability_stage?: DurabilityStage
    commits?: str
    rollback_on_error?: str
    check:
        (handoff_channel and len(handoff_channel.strip()) > 0) if (handoff_from or handoff_to or exec_context == "io_worker"), "cross-executor handoff and io_worker operations must declare handoff_channel"
        (commits and len(commits.strip()) > 0) if durability_stage in ["fsynced", "atomic_rename"], "durable operations (fsynced/atomic_rename) must declare commits"
        (rollback_on_error and len(rollback_on_error.strip()) > 0) if durability_stage in ["fsynced", "atomic_rename"], "durable operations (fsynced/atomic_rename) must declare rollback_on_error"
```

<details>
<summary>What an agent sees before editing <code>src/ae.c</code> (<code>ael contract src/ae.c</code>)</summary>

```console
$ ael contract src/ae.c
# Edit contract: src/ae.c

owner `component.ae` (`src/ae*`) | source | boundaries enforced

## Must not import
- `component.bio` — declared by `component.ae`: ae is a standalone reusable event-loop library linked into redis-cli and redis-benchmark without server BIO threads. (per decision.standalone_ae_and_anet_libraries)
- `component.containers` — declared by `component.ae`: ae manages its own flat fd arrays and timer linked list without pulling in server container libraries. (per decision.standalone_ae_and_anet_libraries)
- `component.persistence` — declared by `component.ae`: ae must stay agnostic to Redis persistence engines so CLI, benchmark, and server binaries share it unchanged. (per decision.standalone_ae_and_anet_libraries)
- `component.server` — declared by `component.ae`: ae must never include server.h so redis-cli and redis-benchmark link it standalone. (per decision.standalone_ae_and_anet_libraries)

Declared dependencies: component.anet, component.platform

## Locked code in this file
- `src::ae::aeCreateFileEvent` (lines 158–176) | operation.ae::manage_file_events | signature locked
  - Signature: `int aeCreateFileEvent(aeEventLoop *eventLoop, int fd, int mask, aeFileProc *proc, void *clientData)`
  - Adds/removes AE_READABLE/AE_WRITABLE/AE_BARRIER on fd in the OS multiplexer (rejecting fd >= setsize with ERANGE, always clearing AE_BARRIER when AE_WRITABLE is removed, and maintaining maxfd) and protects multiplexer fds with FD_CLOEXEC.
  - pre: fd < eventLoop->setsize when registering an event.
  - error `AE_ERR`: Sets errno=ERANGE if fd >= setsize or propagates OS multiplexer registration failure.
  - ext `exec_context` = `"main_thread"`
- `src::ae::aeProcessEvents` (lines 349–461) | operation.ae::process_events | signature locked
  - Signature: `int aeProcessEvents(aeEventLoop *eventLoop, int flags)`
  - Computes earliest timer timeout, runs beforeSleep, polls the OS multiplexer, runs afterSleep, dispatches fired file events honoring AE_BARRIER while refreshing events[fd] after callbacks in case of resize or deletion, then processes due monotonic timers with refcount-safe deferred free.
  - post: Re-reads events[fd] after each callback in case aeResizeSetSize reallocated the array.
  - post: Skips handlers removed by earlier callbacks within the same poll batch.
  - ext `exec_context` = `"main_thread"`

## Invariants
- `invariant.ae_barrier_write_before_reply` (consistency): When AE_BARRIER is set on a file descriptor, aeProcessEvents dispatches AE_WRITABLE before AE_READABLE in the same loop iteration so replies produced by a new read wait until beforeSleep (e.g., AOF flush/fsync) runs.
- `invariant.ae_timer_reentrant_refcount` (consistency): aeDeleteTimeEvent marks timers with AE_DELETED_EVENT_ID and processTimeEvents skips freeing any timer with refcount > 0 so recursive aeProcessEvents calls never cause use-after-free.
- `invariant.aof_durable_before_reply_always`
- `invariant.cluster_vote_fsynced_before_ack_sent`

## Constraints
- `constraint.posix_c_portability`
- `constraint.single_threaded_core_event_loop`

## Verify after editing
- `tests/unit/limits.tcl` — operation.ae::manage_file_events: Exercises maxclients and event-loop fd setsize registration boundaries.
- `tests/integration/aof.tcl` — invariant.ae_barrier_write_before_reply: Tests 'AOF fsync always barrier issue' verifying AE_BARRIER flushes AOF before replying.

Decision: `decision.aof_always_exit_on_write_error` (via `invariant.aof_durable_before_reply_always`), `decision.cluster_ae_barrier_vote_durability` (via `invariant.ae_barrier_write_before_reply`), `decision.compile_time_multiplexer_selection` (via `component.ae`), `decision.standalone_ae_and_anet_libraries` (via `component.ae`)
```

</details>

## Contributing

Each system lives under `<name>/` with:

- `<name>/README.md` naming the upstream repository, exact commit SHA, verification steps, and domain extension vocabulary.
- `<name>/.ael/` containing the specification and `.ael/ael.lock` (excluding generated `.ael/.gen/` files).

Pull requests adding or updating a specification should pass `ael check --strict --depth` with zero errors, zero warnings, zero depth advisories, and `.ael/ael.lock` in sync against the pinned upstream commit.

## Documentation

- **Core repository:** [0xff-ai/ael](https://github.com/0xff-ai/ael)
- **Web docs:** [ael.sh/docs](https://ael.sh/docs)
- **Hosted Workbench:** [SQLite](https://ael.sh/w/sqlite), [Redis](https://ael.sh/w/redis), [Tokio](https://ael.sh/w/tokio), [Preact](https://ael.sh/w/preact), and [AEL itself](https://ael.sh/w/self)

## License

Specifications in this repository are licensed under Apache-2.0. See [LICENSE](./LICENSE). Upstream codebases remain under their respective licenses.
