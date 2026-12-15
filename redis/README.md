# Redis AEL specification (v0.3)

Verified AEL v0.3 specification for [Redis](https://github.com/redis/redis), pinned to upstream commit [`c5e03666`](https://github.com/redis/redis/tree/c5e036662ac5c988e82beb6c95f90c9f9b7f5cba) and generated from scratch in a clean checkout using the v0.3 `ael-init` skill.

It models the server runtime, client sessions and I/O threads, ACLs, watched transactions, keyspace expiry and eviction, data types (including packed B+ tree sorted sets), pub/sub and client-side tracking invalidation, RDB and multipart AOF persistence, PSYNC2 replication, 16,384-slot Cluster routing and atomic slot migration, Sentinel failover, Lua scripting and functions, the RedisModule C ABI, vector sets, CLI tools, and shared container and platform primitives.

## Verify

Copy `.ael/` into a `redis/redis` checkout at commit `c5e036662ac5c988e82beb6c95f90c9f9b7f5cba`, then run:

```bash
ael --root <redis-checkout> check --strict
ael --root <redis-checkout> vet
ael --root <redis-checkout> contract src/aof.c
```

Expected result:

- `ael check --strict` reports **130 entities** (`29` intent, `37` architecture, `51` behavior, `13` reasoning), **0 errors**, and **0 warnings** (exit `0`).
- Public symbol coverage is **8,051 / 8,051 (100%)** across **245 owned production files** in **19 components** (`0` unowned, `0` multi-owned, `0` boundary divergences).
- **99 source signatures** and **70 / 70 verifier anchors** are pinned in `.ael/ael.pins`.
- **48 `impl.Gap` declarations** document partial test coverage alongside resolved Tcl and C verifiers.

## Layout

| Path | Contents |
| --- | --- |
| `system.k` | 19 components (`server`, `network`, `acl`, `transactions`, `keyspace`, `types`, `events`, `persistence`, `replication`, `cluster`, `sentinel`, `scripting`, `modules`, `examples`, `vectors`, `cli`, `containers`, `platform`, `tools`), ownership globs, dependency declarations, and loadable-module `forbids` boundaries. |
| `commands/session.k` | RESP wire interface, client framing and I/O-thread handoff, main-thread command admission and dispatch, `MULTI`/`WATCH`/`EXEC` conditional batching and `EXEC`-time ACL rechecks, pub/sub fan-out, and client-side tracking invalidations. |
| `commands/catalog.k` | Runtime command table, built-in `src/commands` metadata generation, module command registration, and static/callback key extraction. |
| `commands/configuration.k` | Boot and runtime `CONFIG SET` / `CONFIG REWRITE` handling and source-preserving configuration rewrites. |
| `data/keys.k` | Keyspace slot indexing, lazy and active expiration, absolute `PXAT` propagation, memory eviction, and stream consumer groups / PEL consistency. |
| `data/sorted_sets.k` | Sorted set ordering across listpack and packed B+ tree representations (`zset_btree.c`) and the `packed_score_tree` design decision. |
| `durability/storage.k` | RDB snapshot publication, multipart AOF (`BASE`, `INCR`, `HISTORY`) manifest rotation, `appendonly` / `appendfsync` / `no-appendfsync-on-rewrite` conditional durability gates, and `WAITAOF` synchronization. |
| `distribution/migration.k` | Atomic slot migration (`CLUSTER MIGRATION IMPORT`, `handoff`, `takeover`, `move_slots` pipeline, and `handoff_barrier` write-pause invariant). |
| `distribution/replicas.k` | PSYNC2 dual-replid partial resynchronization, full-sync RDB handoff, replica stream ordering, and `WAIT` offset acknowledgments. |
| `distribution/topology.k` | 16,384-slot routing (`MOVED`, `ASK`, `TRYAGAIN`, `CROSSSLOT`, `CLUSTERDOWN`), epoch voting, and Sentinel quorum failover. |
| `extensions/runtime.k` | Lua scripts and persisted functions, busy-script ownership and I/O-thread deferral, RedisModule host boundary (`module_boundary`), and vector-set indexing and replay. |
