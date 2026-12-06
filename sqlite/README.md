# SQLite — AEL specification

Verified AEL specification for [SQLite](https://sqlite.org) **3.55.0**, pinned to upstream commit [`65ceee7c97b1ec3db2c2e76a78f3c254abc1d473`](https://github.com/sqlite/sqlite/tree/65ceee7c97b1ec3db2c2e76a78f3c254abc1d473) ([open in Workbench](https://ael.sh/w/sqlite)). It covers the full library: the SQL compiler and planner, the VDBE, the B-Tree, the Pager with its rollback journal and WAL, the VFS, the public C API, and the `ext/` extensions. The spec passes strict verification with zero errors and zero warnings.

## Verify

Copy `.ael/` into a SQLite checkout at that commit, then run:

```bash
ael --root <sqlite-checkout> check --strict --depth
ael --root <sqlite-checkout> contract src/wal.c
```

Expected result:

- `check` reports 332 entities, 0 errors, 0 warnings and 0 depth advisories (exit 0).
- Coverage is 4705/4705 public symbols (100%).
- 368/368 verifier anchors resolve.
- `ael.lock` is in sync.

## What's in it

| Path | Contents |
| --- | --- |
| `system.k` | Requirements and constraints, the external OS/Tcl/zlib packages (declared as `impl.Bind{packages}`), and the top-level `sqlite_core` boundary. There is no catch-all directory component. Also holds the system-wide invariants (crash- vs power-loss-atomic commit, serializable isolation, contained corruption), the storage assumptions with `if_broken`, and the commit, recovery and checkpoint flows. |
| `ext/sqlite.k` | Repo-local kinds with KCL `check:` rules:<br>• `Pragma` (`pragma_scope`, header persistence)<br>• `FileFormat` (`min_reader_version`, magic, integrity)<br>• `StorageOp` (lock level, durability class, sync points; a synced op must declare a sync point and a `when` gate)<br>• `ApiEntry` (`sqlite3_*` symbols and result codes) |
| `pager/` | **The core of the spec.** The 7-state pager machine, the hot-journal rule, commit phase one/two ordering and statement journals. Durability invariants are scoped per `journal_mode` × `synchronous`, so nothing is claimed beyond what the code guarantees. |
| `wal/` | WAL and WAL-index formats, read marks, the checkpoint modes (PASSIVE/FULL/RESTART/TRUNCATE), `SQLITE_BUSY` vs `SQLITE_BUSY_SNAPSHOT`, and when the log restarts. |
| `os/` | The VFS boundary, the unix/win/kv/memdb backends, the 5-level file-lock ladder, xShm primitives, mutexes and memory. |
| `btree/` | The database file format, cursor and transaction states, freelist and ptrmap, shared-cache locks, backup and VACUUM. |
| `vdbe/` | Bytecode and record formats, the statement VM lifecycle, ON CONFLICT statement atomicity, and the sorter. |
| `compiler/` | Parser, resolver, planner, codegen and schema; the schema-cookie guard; the authorizer; and `trusted_schema`. |
| `api/` | Connection lifecycle and the main C API entry points. |
| `extensions/` | FTS3/FTS5, R-Tree, session/changesets, RBU (with its atomic-rename assumption), recover, intck, expert, ICU, misc, QRF, vec1, JNI and WASM. |
| `tools/` | The Tcl binding and test harness, the Lemon parser generator, build tools and mptest. |

## Caveats

- Verifiers are anchors to real tests (Tcl `test/*.test`, `ext/**/test`, and C test hooks). `ael` resolves these anchors but does not execute them.
- `autosetup/` (vendored Jim Tcl and autosetup) is ignored in `kcl.mod`.
- The tree-sitter C extractor misses some macro-heavy definitions (e.g. most of `src/malloc.c`). Where that happens, the affected anchors use `impl.file(...)` rather than a symbol, and the entity's prose names the real functions.
- Build inputs that `owns` globs can't claim (`src/parse.y`, `src/sqlite.h.in`) are attached to `parser` and `c_api` as `impl.file` code anchors.
