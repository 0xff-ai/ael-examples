# Hooks addon: positional per-component hook slots and lifecycle-driven effect scheduling via options hooks.

import ael
import ael.impl
import ael.ref
import ext

ext.PublicExport("hooks_public_api") {
    title = "Hooks public API"
    package_specifier = "preact/hooks"
    semver_range = "10.x"
    types_file = "hooks/src/index.d.ts"
    compatibility = "React 16.8 hook signatures with Preact positional slot semantics."
    statement = "Exports useState, useReducer, useEffect, useLayoutEffect, useRef, useImperativeHandle, useMemo, useCallback, useContext, useDebugValue, and useErrorBoundary."
}

ael.Component("hooks") {
    title = "Hooks addon"
    runtime = "browser_es_module"
    statement = "Stores positional hook state on component.__hooks and schedules commit-phase layout effects and after-paint passive effects through options hooks."
    implements = [ref.interface("hooks_public_api"), ref.interface("options_hooks")]
    consumes = [ref.interface("options_hooks"), ref.interface("mangled_internal_properties")]
    satisfies = [ref.requirement("hooks_api")]
    preserves = [ref.invariant("options_hooks_chain"), ref.invariant("effects_after_paint"), ref.invariant("commit_after_diff"), ref.invariant("error_boundary_propagation")]
    uses = [
        ael.Use(ref.component("pkg_preact")) { purpose = "Imports options to wrap _render, diffed, _commit, and unmount hooks." }
    ]
    forbids = [
        ael.Forbid(ref.component("core")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Addons import core only via the bare preact specifier, never relative paths." }
        ael.Forbid(ref.component("diff")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Hooks never import internal reconciler modules directly." }
        ael.Forbid(ref.component("compat")) { reason = "compat builds on hooks; the reverse dependency would be circular." }
        ael.Forbid(ref.component("compat_src")) { reason = "compat builds on hooks; the reverse dependency would be circular." }
        ael.Forbid(ref.component("debug")) { reason = "Debug observes hooks via options._hook; hooks never import debug." }
        ael.Forbid(ref.component("devtools")) { reason = "DevTools observes hooks via options._hook and useDebugValue." }
        ael.Forbid(ref.component("test_utils")) { reason = "Tests override options.requestAnimationFrame without hooks importing test-utils." }
        ael.Forbid(ref.component("demo")) { reason = "Demo apps consume hooks, never the reverse." }
        ael.Forbid(ref.component("pkg_preact_compat")) { reason = "Hooks must stay independent of compat." }
        ael.Forbid(ref.component("pkg_preact_debug")) { reason = "Hooks must stay independent of debug." }
        ael.Forbid(ref.component("pkg_preact_devtools")) { reason = "Hooks must stay independent of devtools." }
        ael.Forbid(ref.component("pkg_preact_test_utils")) { reason = "Hooks must stay independent of test-utils." }
        ael.Forbid(ref.component("upstream_react")) { reason = "Preact hooks are implemented natively on Preact core." }
    ]
}

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

ael.Config(ref.component("hooks"), "request_animation_frame") {
    title = "After-paint scheduler hook"
    set_at = "dynamic"
    values = ["raf_with_timeout", "custom"]
    default = "raf_with_timeout"
    statement = "options.requestAnimationFrame overrides the rAF plus 100 ms timeout scheduler used to flush passive effects."
}

ael.Config(ref.component("hooks"), "skip_effects") {
    title = "Skip effects gate"
    set_at = "dynamic"
    values = ["false", "true"]
    default = "false"
    statement = "options._skipEffects suppresses recording useEffect and useLayoutEffect callbacks during SSR without altering hook slot indices."
}

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

ael.State(ref.component("hooks"), "hook_list") {
    title = "Per-component hook slots"
    form = "store"
    persistence = "memory"
    access = "shared_read"
    concurrency = "single_owner"
    statement = "Per-component __hooks record storing index-addressed _list slots and _pendingEffects awaiting after-paint execution."
}

ael.State(ref.component("hooks"), "after_paint_queue") {
    title = "After-paint effect queue"
    form = "stream"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Module-level queue of components with pending passive effects, drained once per scheduled after-paint tick."
    phases = ["idle", "scheduled"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "scheduled"
            via = [ref.component("hooks").operation("install_render_hooks")]
            condition = "options.diffed pushes the first pending component or options.requestAnimationFrame changed."
        }
        ael.Transition {
            from = "scheduled"
            to = "idle"
            via = [ref.component("hooks").operation("flush_after_paint_effects")]
            condition = "Scheduled callback drains cleanups then effects for mounted components and clears the queue."
        }
    ]
    preserves = [ref.invariant("effects_after_paint")]
}

# ---------------------------------------------------------------------------
# Operations (using ext.OptionsHook and ext.HookOp)
# ---------------------------------------------------------------------------

ext.OptionsHook(ref.component("hooks"), "install_render_hooks") {
    title = "Install hooks lifecycle wrappers"
    interface = ref.interface("options_hooks")
    hook_phase = "render"
    additional_phases = ["diffed", "commit", "unmount"]
    chains_prior_hook = True
    install_timing = "module_import"
    statement = "Wraps options._render, diffed, _commit, and unmount at module import, chaining every previously installed callback."
    reads = [ref.component("hooks").state("hook_list")]
    writes = [ref.component("hooks").state("hook_list"), ref.component("hooks").state("after_paint_queue")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    post = [
        "_render sets currentComponent, resets currentIndex to 0, and flushes any still-pending passive effects from the prior render."
        "diffed enqueues components with pending passive effects onto afterPaintEffects and schedules afterPaint."
        "_commit runs layout cleanups then layout effects filtered out of _renderCallbacks; on throw clears queued callbacks and calls options._catchError."
        "unmount invokes cleanup functions across __hooks._list and routes thrown cleanup errors to options._catchError."
    ]
    preserves = [ref.invariant("options_hooks_chain"), ref.invariant("effects_after_paint"), ref.invariant("commit_after_diff")]
}

ext.HookOp(ref.component("hooks"), "use_reducer") {
    title = "State and reducer hook"
    interface = ref.interface("hooks_public_api")
    hook_index_order = "positional"
    cleanup_timing = "none"
    triggers_rerender = True
    respects_skip_effects = False
    statement = "Returns [state, dispatch] for the current slot (useState delegates here); dispatch runs the latest reducer and calls setState({}) only when value changes."
    reads = [ref.component("hooks").state("hook_list")]
    writes = [ref.component("hooks").state("hook_list")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["Invoked unconditionally during component render in stable positional order."]
    post = [
        "Dispatch retains stable function identity for the component's lifetime."
        "Strictly equal (===) next values skip calling setState and avoid scheduling a rerender."
    ]
    errors = {
        OutsideRender = "Production does not guard against calls outside render; preact/debug throws via options._hook."
    }
}

ext.HookOp(ref.component("hooks"), "use_effect") {
    title = "Passive effect hook"
    interface = ref.interface("hooks_public_api")
    hook_index_order = "positional"
    cleanup_timing = "before_next_effect"
    triggers_rerender = False
    respects_skip_effects = True
    statement = "Queues a passive effect on __hooks._pendingEffects when dependencies change so it executes after the next paint."
    reads = [ref.component("hooks").state("hook_list")]
    writes = [ref.component("hooks").state("hook_list")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    when = [ael.ConfigGate { config = ref.component("hooks").config("skip_effects"), any_of = ["false"] }]
    pre = ["Invoked unconditionally during component render in stable positional order."]
    post = [
        "Dependency arrays compare by length and strict element equality."
        "Prior cleanup executes immediately before the replacement effect; unmounted components skip pending effect bodies."
    ]
    preserves = [ref.invariant("effects_after_paint")]
}

ext.HookOp(ref.component("hooks"), "use_layout_effect") {
    title = "Layout effect hook"
    interface = ref.interface("hooks_public_api")
    hook_index_order = "positional"
    cleanup_timing = "commit"
    triggers_rerender = False
    respects_skip_effects = True
    statement = "Queues a synchronous layout effect onto component._renderCallbacks to run inside commitRoot after DOM mutation; useImperativeHandle builds on it."
    reads = [ref.component("hooks").state("hook_list")]
    writes = [ref.component("hooks").state("hook_list")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    when = [ael.ConfigGate { config = ref.component("hooks").config("skip_effects"), any_of = ["false"] }]
    pre = ["Invoked unconditionally during component render in stable positional order."]
    post = [
        "Layout cleanups run before replacement layout effects inside options._commit after refs are assigned."
        "Hook entries are filtered out of _renderCallbacks before core invokes remaining callbacks."
    ]
    errors = {
        LayoutEffectError = "Clears remaining render callbacks in that commit queue and routes the error to options._catchError."
    }
    preserves = [ref.invariant("commit_after_diff"), ref.invariant("error_boundary_propagation")]
}

ext.HookOp(ref.component("hooks"), "use_memo") {
    title = "Memoization and ref hook"
    interface = ref.interface("hooks_public_api")
    hook_index_order = "positional"
    cleanup_timing = "none"
    triggers_rerender = False
    respects_skip_effects = False
    statement = "Caches a factory result in the current slot until dependencies change; useCallback and useRef wrap this primitive."
    reads = [ref.component("hooks").state("hook_list")]
    writes = [ref.component("hooks").state("hook_list")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["Invoked unconditionally during component render in stable positional order."]
    post = [
        "useRef allocates { current: initialValue } once with an empty dependency list."
        "Omitted dependency arrays recompute on every render (preact/debug warns)."
    ]
}

ext.HookOp(ref.component("hooks"), "use_context") {
    title = "Context subscription hook"
    interface = ref.interface("hooks_public_api")
    hook_index_order = "positional"
    cleanup_timing = "unmount"
    triggers_rerender = False
    respects_skip_effects = False
    statement = "Reads the nearest context Provider value and subscribes the component once, or returns defaultValue when no Provider exists."
    reads = [ref.component("hooks").state("hook_list")]
    writes = [ref.component("hooks").state("hook_list")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["Invoked unconditionally during component render in stable positional order."]
    post = [
        "Still calls getHookState without a Provider so options._hook and DevTools observe the hook."
        "Subscribes via provider.sub(currentComponent) at most once per mounted component."
    ]
}

ext.HookOp(ref.component("hooks"), "use_error_boundary") {
    title = "Error boundary hook"
    interface = ref.interface("hooks_public_api")
    hook_index_order = "positional"
    cleanup_timing = "none"
    triggers_rerender = True
    respects_skip_effects = False
    statement = "Installs componentDidCatch on the current component to capture descendant errors into hook state and expose a reset callback."
    calls = [ref.component("hooks").operation("use_reducer")]
    reads = [ref.component("hooks").state("hook_list")]
    writes = [ref.component("hooks").state("hook_list")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["Invoked unconditionally during component render in stable positional order."]
    post = [
        "Always forwards caught errors to the latest user callback stored in the slot."
        "Calling the returned reset function clears the captured error state to undefined."
    ]
    preserves = [ref.invariant("error_boundary_propagation")]
}

ael.Operation(ref.component("hooks"), "flush_after_paint_effects") {
    title = "Flush after-paint effects"
    statement = "Runs pending cleanups then passive effects for every still-mounted queued component and resets the module queue."
    reads = [ref.component("hooks").state("after_paint_queue"), ref.component("hooks").state("hook_list")]
    writes = [ref.component("hooks").state("after_paint_queue"), ref.component("hooks").state("hook_list")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Components with _parentDom == null (unmounted before paint) are skipped."
        "Cleanups for a component run before its replacement effects."
    ]
    errors = {
        EffectThrew = "Clears the failing component's _pendingEffects, routes the error to options._catchError, and stops the current pass."
    }
    preserves = [ref.invariant("effects_after_paint"), ref.invariant("error_boundary_propagation")]
}

# ---------------------------------------------------------------------------
# Decision
# ---------------------------------------------------------------------------

ael.Decision("call_order_hook_slots") {
    title = "Positional hook slot array"
    statement = "Hook state lives in a per-component array indexed by render call order rather than keyed maps or compiler transforms."
    rationale = "Positional slots eliminate keys and wrapper closures, keep hooks tiny, and match React's Rules of Hooks so third-party hook libraries work unchanged."
    governs = [ref.component("hooks"), ref.component("hooks").state("hook_list")]
    motivated_by = [ref.requirement("hooks_api"), ref.requirement("react_ecosystem_compat")]
    assumes = [ref.assumption("hooks_called_in_stable_order")]
    rejected_alternatives = {
        keyed_hooks = "Requiring explicit hook keys diverges from React's API and breaks ecosystem hook libraries."
        separate_hook_component = "A parallel component type duplicates lifecycle, context, and error-boundary logic."
        global_hook_stack = "A global state store leaks across async boundaries and complicates unmount cleanup."
    }
}

# ---------------------------------------------------------------------------
# Bindings
# ---------------------------------------------------------------------------

impl.Bind(ref.interface("hooks_public_api")) {
    code = [impl.file("hooks/src/index.js", purpose = "Exports all preact/hooks functions and installs options lifecycle wrappers on module import.")]
}

impl.Bind(ref.component("hooks")) {
    owns = [impl.glob("hooks/**", purpose = "Preact hooks addon implementation, TypeScript declarations, package metadata, and test suite.")]
    code = [impl.symbol("src::useDebugValue", "hooks/src/index.js", purpose = "Forwards custom hook labels to options.useDebugValue for DevTools inspection.")]
}

impl.Bind(ref.component("hooks").config("request_animation_frame")) {
    code = [
        impl.symbol("src::prevRaf", "hooks/src/index.js", purpose = "Tracks the last options.requestAnimationFrame reference so afterPaint() reschedules whenever test-utils act() or callers swap it.")
        impl.symbol("src::afterNextFrame", "hooks/src/index.js", purpose = "Default requestAnimationFrame plus 100 ms timeout fallback scheduler flushing passive effects after paint.")
    ]
}

impl.Bind(ref.component("hooks").state("hook_list")) {
    code = [impl.symbol("src::getHookState", "hooks/src/index.js", purpose = "Lazily allocates component.__hooks._list on the first hook call, returns the positional slot, and notifies options._hook.")]
}

impl.Bind(ref.component("hooks").state("after_paint_queue")) {
    code = [
        impl.symbol("src::afterPaint", "hooks/src/index.js", purpose = "Schedules flushAfterPaintEffects via options.requestAnimationFrame or afterNextFrame when the queue becomes active or prevRaf changes.")
        impl.symbol("src::afterNextFrame", "hooks/src/index.js", purpose = "Races requestAnimationFrame against a 100 ms timer so background tabs still drain passive effects.")
    ]
}

impl.Bind(ref.component("hooks").operation("install_render_hooks")) {
    code = [impl.file("hooks/src/index.js", purpose = "Wraps options._render (draining stale pending effects before render), diffed, _commit (running layout effects), and unmount (running cleanups).")]
}

impl.Bind(ref.component("hooks").operation("use_reducer")) {
    code = [
        impl.symbol("src::useReducer", "hooks/src/index.js", purpose = "Allocates positional reducer slot with stable dispatch that calls setState({}) only on strict value change.")
        impl.symbol("src::useState", "hooks/src/index.js", purpose = "Delegates to useReducer with invokeOrReturn so functional and value updaters share one implementation.")
    ]
    verified_by = [
        impl.symbol("hooks::test::browser::useReducer.test::usereducer::provides_a_stable_reference_for_dispatch", purpose = "Verifies dispatch maintains referential identity across renders.")
        impl.symbol("hooks::test::browser::useReducer.test::usereducer::uses_latest_reducer", purpose = "Verifies dispatch invokes the most recent reducer closure.")
    ]
}

impl.Bind(ref.component("hooks").operation("use_effect")) {
    code = [impl.symbol("src::useEffect", "hooks/src/index.js", purpose = "Queues a passive effect on __hooks._pendingEffects when argsChanged reports dependency updates and options._skipEffects is false.")]
    verified_by = [impl.symbol("hooks::test::browser::hooks.options.test::should_skip_effect_hooks", purpose = "Verifies options._skipEffects suppresses effect queuing during SSR.")]
}

impl.Bind(ref.component("hooks").operation("use_layout_effect")) {
    code = [
        impl.symbol("src::useLayoutEffect", "hooks/src/index.js", purpose = "Queues a commit-phase layout effect onto component._renderCallbacks when dependencies change.")
        impl.symbol("src::useImperativeHandle", "hooks/src/index.js", purpose = "Builds on useLayoutEffect to populate forwarded callback or object refs synchronously after DOM mutation.")
    ]
    verified_by = [impl.symbol("hooks::test::browser::combinations.test::can_access_refs_from_within_a_layout_effect_callback", purpose = "Verifies layout effects observe assigned DOM refs inside commitRoot.")]
}

impl.Bind(ref.component("hooks").operation("use_memo")) {
    code = [
        impl.symbol("src::useMemo", "hooks/src/index.js", purpose = "Caches factory result in the current hook slot until argsChanged detects a dependency change.")
        impl.symbol("src::useCallback", "hooks/src/index.js", purpose = "Memoizes a callback function by delegating to useMemo.")
        impl.symbol("src::useRef", "hooks/src/index.js", purpose = "Allocates { current: initialValue } once via useMemo with an empty dependency array.")
    ]
}

impl.Bind(ref.component("hooks").operation("use_context")) {
    code = [impl.symbol("src::useContext", "hooks/src/index.js", purpose = "Reads nearest Provider value (or defaultValue) and subscribes the component once while still recording a hook slot.")]
}

impl.Bind(ref.component("hooks").operation("use_error_boundary")) {
    code = [impl.symbol("src::useErrorBoundary", "hooks/src/index.js", purpose = "Installs componentDidCatch on the current component to store caught errors in hook state and return a reset callback.")]
}

impl.Bind(ref.component("hooks").operation("flush_after_paint_effects")) {
    code = [impl.symbol("src::flushAfterPaintEffects", "hooks/src/index.js", purpose = "Drains pending passive cleanups then replacement effects for mounted queued components, routing thrown errors to options._catchError.")]
}
