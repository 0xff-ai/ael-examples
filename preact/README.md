# Preact — AEL specification

Verified AEL specification for [`preactjs/preact`](https://github.com/preactjs/preact) pinned at commit [`b17a9323`](https://github.com/preactjs/preact/tree/b17a932342bfdeeaf1dc0fbe4f436c83e258d6c8) (Preact 10.x, [open in Workbench](https://ael.sh/w/preact)), passing with zero errors, zero warnings, zero `--depth` advisory gaps, and 100% public symbol coverage.

## Specification statistics

| Dimension | Count |
| --- | ---: |
| Total entities | 128 |
| Components (internal / external) | 18 (10 / 8) |
| Interfaces (incl. 3 `ext.PublicExport`) | 8 |
| States (5 state machines, 18 transitions) | 12 |
| Operations (incl. 25 `ext.*` typed ops) | 40 |
| Cross-cutting flows | 6 |
| Config knobs | 4 |
| Requirements / Constraints / Invariants | 7 / 2 / 13 |
| Decisions (all with `rejected_alternatives`) / Tradeoffs / Assumptions | 10 / 2 / 6 |
| Architectural `forbids` edges | 100 |
| Public TypeScript symbol coverage | 125 / 125 (100%) |
| Resolved verifiers (`ael.lock` in sync) | 80 / 80 |

## Preact domain extensions (`.ael/ext/preact.k`)

Stack-specific invariants are modeled as typed KCL subclasses with compile-time `check:` rules:

| Schema | Base kind | Count | Compile-time checks enforced |
| --- | --- | ---: | --- |
| `ext.OptionsHook` | `ael.Operation` | 6 | Non-error addon hooks must set `chains_prior_hook = True`; `catch_error` hooks must chain or declare `short_circuits_on`; requires `preserves` and `post`. |
| `ext.ReconcilerOp` | `ael.Operation` | 7 | Error-phase ops cannot set `mutates_dom = True`; DOM-mutating ops require `post`; hydration-sensitive DOM ops require `pre`; diff/unmount/error ops require `errors`. |
| `ext.HookOp` | `ael.Operation` | 6 | Positional hooks require `reads`/`writes` on hook state and ordering `pre`; commit/after-paint hooks must set `respects_skip_effects = True` with a `when` `ConfigGate`. |
| `ext.CompatAdapter` | `ael.Operation` | 6 | Requires non-empty `react_api` and `post`; any `best_effort` or `stub` adapter must declare `divergence_note`. |
| `ext.PublicExport` | `ael.Interface` | 3 | Package specifier must be `preact` or `preact/*`, `semver_range` must be non-empty, and `types_file` must end in `.d.ts`. |

## Layout

- `.ael/ext/preact.k` — Preact-specific typed schemas and compile-time `check:` rules.
- `.ael/system.k` — Requirements, browser/peer constraints, external package bindings (`impl.Bind.packages`), cross-package interfaces, global invariants, assumptions, decisions, and tradeoffs.
- `.ael/core.k` — Core VNode construction, `Component`, batched rerender queue, context, and root `render`/`hydrate`.
- `.ael/diff.k` — Recursive DOM reconciler (`diff`, `diffChildren`, `diffProps`, `commitRoot`, `unmount`, `applyRef`, `_catchError`).
- `.ael/hooks.k` — `preact/hooks` positional slots, commit layout effects, and after-paint passive effect queue.
- `.ael/compat.k` — `preact/compat` React 16.8 shims, `forwardRef`, `memo`, portals, `Suspense`, `lazy`, `SuspenseList`, and server shim.
- `.ael/debug.k` — `preact/debug` development validators, owner stacks, and deduplicated `propTypes` warnings.
- `.ael/devtools.k` — `preact/devtools` browser extension bridge.
- `.ael/test_utils.k` — `preact/test-utils` deterministic `act()`, `setupRerender()`, and `teardown()`.
- `.ael/tooling.k` — Build, packaging, Karma/Babel mangle configuration, and interactive browser demo.
- `.ael/flows.k` — Six end-to-end runtime pipelines, loops, and error/Suspense recovery paths.

## How to verify

Clone `preactjs/preact` at commit `b17a9323`, copy `.ael/` into the repo root, and run:

```bash
git clone https://github.com/preactjs/preact.git /tmp/preact
git -C /tmp/preact checkout b17a9323
cp -R .ael /tmp/preact/.ael

ael --root /tmp/preact check --strict --depth
ael --root /tmp/preact contract src/diff/index.js
```
