# Redis — AEL specification

Verified AEL specification for [Redis](https://github.com/redis/redis) (143K LOC C), pinned to upstream commit [`e88f6acb`](https://github.com/redis/redis/tree/e88f6acb94c77c9a5b81f0b2a8bd132b2a5c3d3c) ([open in Workbench](https://ael.sh/w/redis)). It covers the full server, CLI tools, Sentinel, Redis Cluster, multi-part AOF and RDB persistence, PSYNC2 replication, I/O threads, Lua scripting and functions, ACLs, Streams consumer groups, the RedisModule C ABI, and core data-structure libraries. Every file in `src/` and `utils/` is owned by its genuine subsystem with zero catch-all root components, and the spec passes strict verification with zero errors and zero warnings.

## Verify

Copy `.ael/` into a `redis/redis` checkout at commit `e88f6acb`, then run:

```bash
ael --root <redis-checkout> check --strict --depth
ael --root <redis-checkout> contract src/aof.c
```

Expected result:

- `check --strict --depth` reports **230 entities**, **0 errors**, **0 warnings**, and **0 depth advisories** (exit 0).
- Public symbol coverage is **5,006/5,006 (100%)**.
- **166/166** verifier anchors resolve against real Tcl test suites and C unit tests.
- `.ael/ael.lock` is in sync.
- `contract src/aof.c` renders custom `ext` fields (`executor`, `handoff_from`, `commits`), `pre`/`post`/`errors`, forbidden effects, and all 5 persistence invariants directly in the edit contract.

## What's in it

| Path | Contents |
| --- | --- |
| `system.k` | Global requirements, constraints, external vendored libraries (`lua`, `hiredis`, `linenoise`, `hdr_histogram` bound via `impl.Bind.packages`), 7 assumptions with `if_broken`, 12 system-wide invariants (including `io_threads_no_keyspace_access`, `aof_always_durable`, `watched_key_aborts_exec`), `WireFormat` protocol/file contracts, 4 cross-cutting flows, 4 decisions, and 3 explicit tradeoffs. |
| `ext/redis.k` | Repo-local typed schemas with compile-time KCL `check:` rules (155 `ext.*` instances across the spec):<br>- `RedisCommit` (`append`/`write`/`fsync`/`rename`/`reply` milestones; enforces short-write `recovery` on `write`, `media` durability on `fsync`, and forbids non-`fsync`/`rename` stages from claiming `media`)<br>- `RedisOp` (`executor`, `handoff_from`, `commits`; forbids `io_threads` from writing `keyspace::*`, requires `handoff_from` on `bio` ops, requires `pre` on `media`-durable ops)<br>- `RedisState` (`durability_stage`, `owner_executor`; forbids `cache` states from claiming `media` durability)<br>- `RedisCommand` (`arity`, `flags`, `acl`, `propagates`; rejects simultaneous `write` + `readonly` and unpropagated writes unless `no_prop_ok`)<br>- `RedisConfig` (`runtime_mutable` cross-checked against `Config.set_at`)<br>- `WireFormat` (`min_version`, `magic`, `integrity` on wire and on-disk formats) |
| `persistence/` | Multi-part AOF (`aof_feed` volatile append -> `aof_flush` `page_cache` write with `ftruncate` short-write recovery -> `main_loop` `always` fsync vs `bio` `everysec` handoff -> manifest atomic rename vs child abort recovery), RDB snapshot save/load, `sanitize-dump-payload` deep validation, and offline checkers. |
| `server/` | Boot, `processCommand` gate order, re-entrant `call()` and `also_propagate`, `beforeSleep` ordering (`flushAppendOnlyFile` before reply fan-out), `serverCron`, exclusive `fork_child`, `SHUTDOWN`, `CONFIG SET/REWRITE`, and the full `MULTI`/`WATCH`/`EXEC`/`DISCARD` state machine distinguishing queue `EXECABORT`, dirty `WATCH` null reply, and per-command runtime/ACL errors without sibling rollback. |
| `replication/` | PSYNC2 dual replication IDs (`replid`/`replid2` + `second_replid_offset`), shared refcounted replication buffer/backlog, full-sync fallback, disk vs diskless snapshot-to-buffer handoff (`updateSlavesWaitingBgsave`), `WAIT`, and coordinated `FAILOVER`. |
| `networking/` | Connection/TLS abstraction, RESP query parsing, I/O thread fan-out/fan-in read and write barriers (`io-threads`, `io-threads-do-reads`) pinning replicas to `main_loop`, client pause state machine, output buffer limits, client eviction, and blocked clients. |
| `cluster/` | 16384-slot routing (`MOVED`/`ASK`/`TRYAGAIN`/`CROSSSLOT`/`CLUSTERDOWN`), gossip and monotonic `configEpoch`, `nodes.conf` in-place durability with `AE_BARRIER` failover vote persistence, `MIGRATING`/`IMPORTING`/`STABLE` slot migration state machine, and `MIGRATE`/`RESTORE`. |
| `keyspace/` | Per-db dicts and expires, lazy/active expiry, replica-local `slaveKeysWithExpire` shadow tracking, sampled LRU/LFU eviction, `BIO_LAZY_FREE` handoff, and jemalloc active defrag. |
| `datatypes/` | Strings, lists, hashes, sets, sorted sets, Streams with consumer groups and shared group/consumer PEL (`streamCG`/`streamNACK`), blocking pops, HyperLogLog, and compact-to-full encoding promotion. |
| `acl/`, `scripting/`, `module_api/`, `sentinel/`, `pubsub/` | Constant-time ACL auth and per-command/key/channel enforcement; Lua `EVAL` vs persisted `FUNCTION` libraries and busy-script killability; `RedisModule_*` ABI and `moduleGIL`; Sentinel quorum/election failover state machine; Pub/Sub and client-side caching tracking invalidation. |
| `background_jobs/`, `event_loop/`, `libs/`, `cli_tools/`, `examples/` | Dedicated `bio` FIFO worker pthreads, portable `ae` reactor, pure leaf data-structure/allocator/validator libraries (`libs`), standalone `redis-cli`/`redis-benchmark` binaries, example modules, and offline generators/simulations. |

## Caveats

- Verification anchors bind real Tcl integration/unit suites under `tests/` and C self-test symbols (`dictTest`, `listpackTest`, `ziplistTest`, `sdsTest`, `quicklistTest`, `intsetTest`). `ael check` verifies anchor resolution and the lock without executing the Tcl test suite.
- Vendored dependencies under `deps/**` are ignored in `kcl.mod`.
- Because `src/server.h` is an umbrella header transitively re-exporting subsystem headers, `forbids` edges target genuinely isolated boundaries (`libs`, `event_loop`, `cli_tools`, `modules`, `utils`, and external libraries) rather than server-internal siblings.
