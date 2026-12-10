# Redis: AEL specification

Verified AEL specification for [Redis](https://github.com/redis/redis) (143K LOC C), pinned to upstream commit [`e88f6acb`](https://github.com/redis/redis/tree/e88f6acb94c77c9a5b81f0b2a8bd132b2a5c3d3c) ([open in Workbench](https://ael.sh/w/redis)). It models the full codebase's intent, architecture, behavior, and reasoning across 26 internal components and 7 external vendored/system libraries, covering the server core, networking and I/O threads, multi-part AOF and RDB persistence, PSYNC2 replication, Redis Cluster, Sentinel, ACLs, Lua scripting and Redis Functions, the RedisModule C ABI, rich data types, keyspace management, standalone CLI tools, and zero-server-dependency leaf libraries. Every production file in `src/` and `utils/` is single-owned with zero catch-all root components, and the spec passes strict verification with zero errors, zero warnings, and zero depth advisories.

## Verify

Copy `.ael/` into a `redis/redis` checkout at commit `e88f6acb`, then run:

```bash
ael --root <redis-checkout> check --strict --depth
ael --root <redis-checkout> contract src/aof.c
```

Expected result:

- `check --strict --depth` reports **469 entities**, **0 errors**, **0 warnings**, and **0 depth advisories** (exit 0).
- `reconcile` reports **33 components**, **170 owned / 0 unowned / 0 multi-owned / 386 ignored**, **92 agreements**, **0 divergences**, and **0 failing `forbids`**.
- Public symbol coverage is **5,006/5,006 (100%)**.
- **306/306** verifier anchors resolve against real Tcl integration/unit suites and C self-test symbols.
- `.ael/ael.lock` is in sync.
- `contract src/aof.c` renders custom `ext.RedisOp` fields (`exec_context`, `handoff_to`, `handoff_channel`, `durability_stage`, `commits`, `rollback_on_error`), `pre`/`post`/`errors`, forbidden effects, and persistence invariants directly in the edit contract (~114 lines).

## What's in it

| Path | Contents |
| --- | --- |
| `system.k` | 19 system requirements, 5 constraints, 7 assumptions with `if_broken`, 7 system-wide invariants, 8 cross-cutting decisions, 4 explicit tradeoffs, 7 external vendored/system components (`dep_jemalloc`, `dep_lua`, `dep_hiredis`, `dep_linenoise`, `dep_hdr_histogram`, `dep_openssl`, `dep_systemd`), and the top-level `anet`, `ae`, `bio`, and `persistence` (`rio`, `rdb`, `aof`, `check_rdb`, `check_aof`) component hierarchy with 137 intent-backed `forbids` across the model. |
| `ext/redis.k` | Repo-local typed schemas with compile-time KCL `check:` rules (212 `ext.*` instances across the spec):<br>- `ext.RedisOp` (`exec_context`, `handoff_from`/`handoff_to`/`handoff_channel`, `lock_discipline`, `durability_stage`, `commits`, `rollback_on_error`, `async_signal_safe`, `cow_safe`; enforces signal safety, COW safety on fork children, explicit handoff channels on cross-executor and `io_worker` ops, lock discipline on module threads, and commit/rollback contracts on `fsynced`/`atomic_rename` ops)<br>- `ext.DiskFormat` (`format_version`, `checksum`, `forward_compat_rule` on RDB, AOF manifest, `nodes.conf`, and `sentinel.conf`)<br>- `ext.WireFormat` (`protocol_version`, `framing`, `auth_boundary` on RESP2/RESP3, PSYNC2, Cluster bus, Sentinel, Pub/Sub, and CLI protocols)<br>- `ext.RedisConfig` (`config_name`, `mutable_flags`, `security_note`; requires `security_note` on `protected`/`sensitive` directives)<br>- `ext.RedisState` (`memory_accounting`, `cow_impact`, `fork_isolation_note`; requires `fork_isolation_note` on `high_write_amplification` stores) |
| `anet/`, `ae/`, `bio/` | Standalone zero-server-dep POSIX socket primitives (`anet`), single-threaded OS event multiplexer with `AE_BARRIER` (`ae`), and per-opcode FIFO background I/O worker pool (`bio`). |
| `rio/`, `rdb/`, `aof/`, `tools/checkers.k` | Polymorphic checksummed stream I/O (`rio`), point-in-time RDB snapshots and diskless replication pipes with `sanitize-dump-payload` (`rdb`), manifest-tracked multi-part AOF with `always`/`everysec` durability and fork rewrite compaction (`aof`), and offline `redis-check-rdb`/`redis-check-aof` repair tools. |
| `server/`, `networking/`, `acl/`, `observability/` | Command dispatch gate order, re-entrant `call()` propagation, `beforeSleep` flush-before-reply ordering, `WATCH`/`MULTI`/`EXEC`, `CONFIG SET/REWRITE`, exclusive `redisFork` and shutdown; RESP2/RESP3 framing, TLS, `io-threads` fan-out/fan-in barriers, client pause, buffer limits, and client-side caching; constant-time ACL auth and per-command/key/channel gating; `LATENCY`, `SLOWLOG`, and signal-safe crash diagnostics. |
| `platform/`, `containers/`, `keyspace/`, `dev_utils/` | Zero-server-dep `zmalloc`, atomics, CRC64/SipHash/SHA256, LZF, and monotonic clocks (`platform`); incremental dual-table `dict` rehashing, `sds`, `listpack`, `quicklist`, `intset`, and `rax` (`containers`); multi-DB keyspaces, lazy/active TTL expiry, sampled eviction, `BIO_LAZY_FREE`, and jemalloc active defrag (`keyspace`); command-table codegen and offline utilities (`dev_utils`). |
| `datatypes/`, `scripting/`, `modules/`, `example_modules/` | Adaptive-encoding Strings, Lists, Hashes, Sets, ZSets, Streams with consumer groups/PEL, HyperLogLog, Geo, and Bitmaps; Lua 5.1 sandbox (`EVAL`/`EVALSHA`) and persisted `FUNCTION` libraries; opaque `RedisModule_*` C ABI and `moduleGIL`; and standalone example modules. |
| `replication/`, `cluster/`, `sentinel/`, `pubsub/`, `cli_tools/` | PSYNC2 dual-replid partial resync, shared refcounted replication buffers, disk/diskless full sync, `WAIT`, and `FAILOVER`; 16,384-slot CRC16 routing, binary gossip, `configEpoch`, `nodes.conf`, and live slot migration; Sentinel quorum/election failover; classic, pattern, and cluster-sharded Pub/Sub; and standalone `redis-cli`/`redis-benchmark` binaries. |

## Caveats

- Verification anchors bind real Tcl integration/unit suites under `tests/` and C self-test symbols (`dictTest`, `listpackTest`, `ziplistTest`, `sdsTest`, `quicklistTest`, `intsetTest`, `zmalloc_test`, `crc64Test`, `siphash_test`, `endianconvTest`). `ael check` verifies anchor resolution and `.ael/ael.lock` without executing the Tcl test suite.
- Vendored dependencies under `deps/**` are ignored in `kcl.mod`.
- Because `src/server.h` is an umbrella header transitively re-exporting subsystem headers, `forbids` edges target genuinely isolated boundaries (`platform`, `containers`, `anet`, `ae`, `cli_tools`, `example_modules`, `dev_utils`, `check_rdb`, `check_aof`, and external libraries) rather than server-internal siblings.
