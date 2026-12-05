# AEL examples

Verified [Agentic Engineering Language (AEL)](https://github.com/0xff-ai/ael) specifications for four production open-source codebases spanning C, Rust, and JavaScript/TypeScript.

Each specification models all four AEL engineering facets (**intent**, **architecture**, **behavior**, and **design reasoning**), grounds every component and operation to real upstream Tree-sitter AST symbols, locks anchored signatures and test verifiers in `.ael/ael.lock`, and defines repo-local KCL domain extensions (`.ael/ext/*.k`) with compile-time `check:` rules.

Explore any of them interactively in the hosted Workbench at [ael.sh](https://ael.sh) or verify them offline against the pinned upstream trees.

## Flagship specifications

| System | Language | Upstream pin | Entities | Typed `ext.*` | Public symbols | Verifiers | Workbench |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- |
| [**SQLite 3.55.0**](./sqlite/) | C | [`sqlite/sqlite@65ceee7c`](https://github.com/sqlite/sqlite/tree/65ceee7c97b1ec3db2c2e76a78f3c254abc1d473) | 332 | 73 | 4,705 / 4,705 (100%) | 368 / 368 | [Open](https://ael.sh/w/sqlite) |
| [**Tokio**](./tokio/) | Rust | [`tokio-rs/tokio@553cc3b1`](https://github.com/tokio-rs/tokio/tree/553cc3b194df875cac8736473e1f01cf3e40a660) | 239 | 55 | 1,095 / 1,095 (100%) | 137 / 137 | [Open](https://ael.sh/w/tokio) |
| [**Redis**](./redis/) | C | [`redis/redis@e88f6acb`](https://github.com/redis/redis/tree/e88f6acb94c77c9a5b81f0b2a8bd132b2a5c3d3c) | 230 | 155 | 5,006 / 5,006 (100%) | 166 / 166 | [Open](https://ael.sh/w/redis) |
| [**Preact**](./preact/) | JS / TS | [`preactjs/preact@b17a9323`](https://github.com/preactjs/preact/tree/b17a932342bfdeeaf1dc0fbe4f436c83e258d6c8) | 128 | 28 | 125 / 125 (100%) | 80 / 80 | [Open](https://ael.sh/w/preact) |

Every specification passes:

- `ael check --strict --depth` with **0 errors, 0 warnings, and 0 depth advisories**
- **100% public symbol coverage** with zero catch-all root components
- **100% verifier resolution** against real upstream tests (Tcl, Loom, C self-tests, Karma/Vitest) with `.ael/ael.lock` in sync
- **Compile-time domain rules** via `.ael/ext/*.k` surfaced directly in `ael contract`

## What each example demonstrates

- **[SQLite](./sqlite/)** — Pager 7-state commit machine, WAL vs. rollback journal durability invariants scoped by `journal_mode` and `synchronous`, VDBE boundary forbidding direct WAL access, and typed `StorageOp`, `Pragma`, `FileFormat`, and `ApiEntry` extensions.
- **[Tokio](./tokio/)** — Lock-free atomic bitfield task state (`ext.AtomicBitfieldState`), `!Send` `LocalSet` affinity enforcement (`ext.LocalTaskOperation`), cancellation-safety contracts (`ext.AsyncOp`), nested `Park` driver stack (`ext.DriverOp`), and compile-time Cargo feature flags (`ext.FeatureFlag`).
- **[Redis](./redis/)** — Multi-part AOF commit pipeline (`ext.RedisCommit`), main-loop vs. `bio` vs. `io_threads` executor rules (`ext.RedisOp`, `ext.RedisState`), PSYNC2 replication, 16,384-slot Cluster state machine, and `MULTI`/`WATCH`/`EXEC` semantics.
- **[Preact](./preact/)** — Recursive DOM reconciler and hydration rules (`ext.ReconcilerOp`), positional hook ordering (`ext.HookOp`), addon chaining invariants (`ext.OptionsHook`), React 16.8 compat divergence tracking (`ext.CompatAdapter`), and package export contracts (`ext.PublicExport`).

## Try an example locally

Install `ael` from [ael.sh](https://ael.sh) (or `npx @0xff-ai/ael`), check out any pinned upstream commit, and copy its `.ael/` directory into the checkout:

```bash
# 1. Fetch SQLite at its pinned commit and drop in the spec
git init sqlite-demo && cd sqlite-demo
git fetch --depth=1 https://github.com/sqlite/sqlite.git 65ceee7c97b1ec3db2c2e76a78f3c254abc1d473
git checkout --detach FETCH_HEAD
cp -R /path/to/ael-examples/sqlite/.ael .

# 2. Verify boundaries, anchors, verifiers, and lockfile
ael check --strict --depth

# 3. Inspect the system map and a file's edit contract
ael map
ael contract src/pager.c
ael history component.vdbe

# 4. Open the interactive Workbench locally
ael serve
```

## Contributing a specification

Each system lives in `<name>/` with a `README.md` (naming the upstream repository, exact commit SHA, and extension vocabulary) and `<name>/.ael/` (excluding generated `.ael/.gen/` files). Pull requests adding or updating a specification should pass `ael check --strict --depth` with zero errors, zero warnings, and `.ael/ael.lock` in sync against the pinned upstream commit.

## License

Specifications in this repository are licensed under the [Apache License 2.0](./LICENSE). Upstream codebases remain under their respective licenses.
