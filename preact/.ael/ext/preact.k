"""Preact-specific AEL vocabulary: options hook chains, DOM reconciler ops, positional hooks, compat adapters, and public exports."""
import ael

schema OptionsHook[comp: ael.ComponentRef, slug: str](ael.Operation):
    """Addon operation that wraps one or more callback slots on Preact's shared options singleton."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "options_hook"
    # Primary options.* slot wrapped by this installer.
    hook_phase: "root" | "vnode" | "diff" | "render" | "diffed" | "commit" | "unmount" | "event" | "hook" | "catch_error"
    # Extra options.* slots wrapped in the same installer, if any.
    additional_phases?: ["root" | "vnode" | "diff" | "render" | "diffed" | "commit" | "unmount" | "event" | "hook" | "catch_error"]
    # True when this hook captures and delegates to the previously installed options.* callback.
    chains_prior_hook: bool = True
    # Condition under which a catch_error hook intentionally handles an error and stops propagation.
    short_circuits_on?: str
    # Whether the hook patches options on ES module import or via an explicit initializer call.
    install_timing: "module_import" | "explicit_init" = "module_import"

    check:
        chains_prior_hook or (short_circuits_on != None and len(short_circuits_on) > 0), "addon options hooks must chain prior handlers or declare short_circuits_on"
        chains_prior_hook if hook_phase != "catch_error", "non-error options hooks must always chain the previously installed options.* handler"
        len(preserves or []) > 0, "addon options hooks must declare the invariant(s) they preserve"
        len(post or []) > 0, "addon options hooks must declare postconditions for their lifecycle side effects"

schema ReconcilerOp[comp: ael.ComponentRef, slug: str](ael.Operation):
    """Core DOM reconciliation, commit, unmount, or error-dispatch operation inside src/diff."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "reconciler_op"
    # Reconciler stage in which this operation executes.
    runs_in_phase: "diff" | "commit" | "unmount" | "error"
    # True when the operation creates, inserts, removes, or updates host DOM nodes.
    mutates_dom: bool
    # True when the operation explicitly preserves server-rendered DOM during hydrate().
    hydration_safe: bool
    # True when nested setState, error dispatch, or recursive diff calls are safe during execution.
    reentrant_safe: bool = True
    # True when runtime failures are routed through options._catchError instead of escaping raw.
    error_routed_via_options: bool = True

    check:
        not mutates_dom if runs_in_phase == "error", "error dispatch must not mutate DOM directly; schedule recovery via component state"
        len(post or []) > 0 if mutates_dom, "DOM-mutating reconciler ops must declare explicit postconditions"
        len(pre or []) > 0 if (mutates_dom and hydration_safe), "hydration-sensitive DOM-mutating ops must declare caller preconditions"
        len(errors or {}) > 0 if runs_in_phase in ["diff", "unmount", "error"], "diff, unmount, and error-phase reconciler ops must declare failure outcomes"

schema HookOp[comp: ael.ComponentRef, slug: str](ael.Operation):
    """Function-component hook exported by preact/hooks whose slot identity depends on call order."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "hook_op"
    # Whether the hook allocates an index-addressed slot on component.__hooks._list.
    hook_index_order: "positional" | "stateless" = "positional"
    # When cleanup callbacks registered by this hook execute.
    cleanup_timing: "none" | "before_next_effect" | "commit" | "unmount" = "none"
    # True when invoking the returned setter/dispatch/callback can enqueue a core rerender.
    triggers_rerender: bool = False
    # True when options._skipEffects suppresses recording effects during SSR.
    respects_skip_effects: bool = False

    check:
        (len(reads or []) > 0 and len(writes or []) > 0) if hook_index_order == "positional", "positional hooks must declare reads and writes on hook state"
        len(pre or []) > 0 if hook_index_order == "positional", "positional hooks must declare render-phase ordering preconditions"
        len(when or []) > 0 if respects_skip_effects, "hooks gated by options._skipEffects must declare a ConfigGate in when"
        respects_skip_effects if cleanup_timing in ["before_next_effect", "commit"], "effect-scheduling hooks must respect options._skipEffects during SSR"

schema CompatAdapter[comp: ael.ComponentRef, slug: str](ael.Operation):
    """React 16.8 compatibility adapter implemented on top of Preact core and hooks."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "compat_adapter"
    # React API names adapted by this operation.
    react_api: [str]
    # Fidelity relative to React 16.8 semantics.
    react_parity: "exact" | "best_effort" | "stub" = "exact"
    # Required explanation whenever behavior intentionally diverges from React 16.8.
    divergence_note?: str

    check:
        len(react_api) > 0, "compat adapters must list the React API names they adapt"
        (divergence_note != None and len(divergence_note) > 0) if react_parity != "exact", "best_effort or stub compat adapters must document divergence_note"
        len(post or []) > 0, "compat adapters must declare postconditions specifying adapted behavior"

schema PublicExport[slug: str](ael.Interface):
    """Published package API surface exposed through package.json exports and typed declarations."""
    id = slug
    subtype: str = "public_export"
    mechanism = "api"
    # Published bare package specifier (e.g. preact, preact/hooks, preact/compat).
    package_specifier: str
    # Semver compatibility window for this package surface.
    semver_range: str
    # Primary TypeScript declaration file defining the public contract.
    types_file: str

    check:
        package_specifier == "preact" or package_specifier.startswith("preact/"), "public exports must target preact or a preact/* subpackage"
        len(semver_range) > 0, "public exports must declare semver_range"
        types_file.endswith(".d.ts"), "public exports must reference their TypeScript declaration file"
