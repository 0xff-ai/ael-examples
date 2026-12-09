# Preact 10.x system intent, package boundaries, cross-cutting contracts, and architectural rationale.

import ael
import ael.impl
import ael.ref
import ext

# ---------------------------------------------------------------------------
# Requirements
# ---------------------------------------------------------------------------

ael.Requirement("vdom_rendering") {
    title = "Virtual DOM rendering"
    statement = "Renders and updates declarative VNode trees into browser DOM with minimal mutations and batched component lifecycles."
}

ael.Requirement("hydration_from_server_markup") {
    title = "DOM hydration"
    statement = "Hydrates existing server-rendered markup by adopting matching DOM nodes, inserting missing nodes, and removing excess nodes."
}

ael.Requirement("small_core_bundle") {
    title = "Small core bundle"
    statement = "Keeps the core preact bundle near 3 kB min+gzip by shipping optional features as separately imported addon packages."
}

ael.Requirement("hooks_api") {
    title = "Function component hooks"
    statement = "Provides React-style state, effect, memo, ref, context, and error-boundary hooks via the preact/hooks addon."
}

ael.Requirement("react_ecosystem_compat") {
    title = "React ecosystem compatibility"
    statement = "Lets unmodified React 16.8 libraries run when bundlers alias react and react-dom to preact/compat."
}

ael.Requirement("developer_diagnostics") {
    title = "Developer diagnostics"
    statement = "Reports misuse (invalid render targets, bad children, hook violations, propTypes failures) and connects Preact DevTools during development."
}

ael.Requirement("deterministic_test_flush") {
    title = "Deterministic test flush"
    statement = "Lets tests synchronously drain queued renders and passive effects via preact/test-utils act() and setupRerender()."
}

# ---------------------------------------------------------------------------
# Constraints
# ---------------------------------------------------------------------------

ael.Constraint("legacy_browser_runtime") {
    title = "Legacy browser support"
    category = "platform"
    statement = "Shipped runtime source must execute in the last two major browser versions and IE11 after Babel preset-env transpilation."
    scope = [ref.component("core"), ref.component("diff"), ref.component("hooks"), ref.component("compat_src"), ref.component("debug")]
}

ael.Constraint("addons_peer_on_single_preact") {
    title = "Single core peer dependency"
    category = "compatibility"
    statement = "Every addon declares preact as a peer dependency and imports only bare preact/* specifiers so all addons patch one shared core instance."
    scope = [ref.component("hooks"), ref.component("compat_src"), ref.component("debug"), ref.component("devtools"), ref.component("test_utils")]
}

# ---------------------------------------------------------------------------
# External package specifiers (bound via impl.Bind.packages for import checking)
# ---------------------------------------------------------------------------

ael.Component("pkg_preact") {
    external = True
    title = "Preact package specifier"
    statement = "Bare preact package specifier resolved to the built core bundle (or src/ via test and demo aliases)."
}

ael.Component("pkg_preact_hooks") {
    external = True
    title = "Hooks package specifier"
    statement = "Bare preact/hooks specifier resolved to the hooks addon bundle (or hooks/src via aliases)."
}

ael.Component("pkg_preact_compat") {
    external = True
    title = "Compat package specifier"
    statement = "Bare preact/compat specifier resolved to the React compatibility bundle (or compat/src via aliases)."
}

ael.Component("pkg_preact_debug") {
    external = True
    title = "Debug package specifier"
    statement = "Bare preact/debug specifier resolved to the development diagnostics addon."
}

ael.Component("pkg_preact_devtools") {
    external = True
    title = "DevTools package specifier"
    statement = "Bare preact/devtools specifier resolved to the browser extension bridge."
}

ael.Component("pkg_preact_test_utils") {
    external = True
    title = "Test utils specifier"
    statement = "Bare preact/test-utils specifier resolved to the deterministic test scheduler addon."
}

ael.Component("upstream_react") {
    external = True
    title = "Upstream React packages"
    statement = "Upstream React and React DOM specifiers that consumer bundlers alias to preact/compat."
}

ael.Component("preact_render_to_string") {
    external = True
    title = "Preact server renderer"
    statement = "Optional SSR package required lazily by compat/server.js; sets options._skipEffects while rendering."
}

impl.Bind(ref.component("pkg_preact")) {
    packages = ["preact"]
}

impl.Bind(ref.component("pkg_preact_hooks")) {
    packages = ["preact/hooks"]
}

impl.Bind(ref.component("pkg_preact_compat")) {
    packages = ["preact/compat"]
}

impl.Bind(ref.component("pkg_preact_debug")) {
    packages = ["preact/debug"]
}

impl.Bind(ref.component("pkg_preact_devtools")) {
    packages = ["preact/devtools"]
}

impl.Bind(ref.component("pkg_preact_test_utils")) {
    packages = ["preact/test-utils"]
}

impl.Bind(ref.component("upstream_react")) {
    packages = ["react", "react-dom", "react-dom/client", "react-dom/server", "react/jsx-runtime"]
}

impl.Bind(ref.component("preact_render_to_string")) {
    packages = ["preact-render-to-string"]
}

# ---------------------------------------------------------------------------
# Cross-package interfaces
# ---------------------------------------------------------------------------

ext.PublicExport("preact_public_api") {
    title = "Preact public API"
    package_specifier = "preact"
    semver_range = "10.x"
    types_file = "src/index.d.ts"
    compatibility = "Semver-stable across 10.x; also exports internal __u (unmount) solely for compat portals."
    statement = "Exports render, hydrate, createElement/h, Fragment, Component, createContext, createRef, cloneElement, isValidElement, toChildArray, and options."
    preserves = [ref.invariant("json_injection_guard")]
}

ael.Interface("options_hooks") {
    title = "Options hook chain"
    mechanism = "plugin"
    compatibility = "Unprefixed slots (vnode, diffed, unmount, event, debounceRendering, requestAnimationFrame, useDebugValue) are public; underscore slots (_root, _diff, _render, _commit, _hook, _catchError, _skipEffects) are private first-party contracts shared via mangle.json."
    statement = "Mutable singleton options object whose callback slots core invokes at each render stage so addons observe or alter rendering."
    preserves = [ref.invariant("options_hooks_chain")]
}

ael.Interface("mangled_internal_properties") {
    title = "Mangled internal properties"
    mechanism = "format"
    compatibility = "Short names in root mangle.json are frozen within 10.x; renaming an existing mapping breaks mixing core and addon dist bundles."
    statement = "Fixed rename table mapping each underscore-prefixed internal property on VNodes, Components, hooks, and options to a stable short name shared across all bundles."
}

# ---------------------------------------------------------------------------
# Global invariants
# ---------------------------------------------------------------------------

ael.Invariant("core_addon_independence") {
    title = "Core addon independence"
    category = "consistency"
    statement = "Core src/ never imports any addon component, preact/* specifier, or React package; addons depend on core only."
    scope = [ref.component("core"), ref.component("diff")]
}

ael.Invariant("options_hooks_chain") {
    title = "Options hook chaining"
    category = "safety"
    statement = "Every addon installing an options hook captures the previous callback at install time and delegates to it so addons compose in any import order."
    description = "Non-error hooks always call the captured predecessor. _catchError always has core's default predecessor and must delegate unless the error is fully handled (such as compat Suspense catching a thenable)."
    scope = [ref.interface("options_hooks"), ref.component("hooks"), ref.component("compat_src"), ref.component("debug"), ref.component("test_utils")]
    assumes = [ref.assumption("single_preact_instance"), ref.assumption("addons_initialize_before_render")]
}

ael.Invariant("json_injection_guard") {
    title = "JSON injection guard"
    category = "security"
    statement = "diff() renders nothing for any object whose constructor is not undefined, blocking JSON-deserialized element injection."
    scope = [ref.component("core"), ref.component("diff")]
}

ael.Invariant("render_queue_depth_order") {
    title = "Depth-ordered render queue"
    category = "consistency"
    statement = "Each render-queue flush coalesces duplicate updates, sorts dirty components shallowest-first by _vnode._depth, and renders each dirty component at most once."
    description = "Parent reconciliation clears _dirty on re-rendered children so their queued entries are skipped during the depth-sorted flush."
    scope = [ref.component("core")]
}

ael.Invariant("keyed_child_identity") {
    title = "Keyed child identity"
    category = "consistency"
    statement = "Reordering siblings with matching keys and types preserves their existing VNode, component instance, and DOM identity."
    scope = [ref.component("diff")]
}

ael.Invariant("unchanged_vnode_bailout") {
    title = "Unchanged VNode bailout"
    category = "consistency"
    statement = "A VNode sharing the same _original identity as its predecessor reuses existing DOM and children without re-rendering."
    scope = [ref.component("core"), ref.component("diff")]
    assumes = [ref.assumption("vnode_original_identity_stable")]
}

ael.Invariant("commit_after_diff") {
    title = "Commit after diff"
    category = "consistency"
    statement = "Unmounted children tear down before new refs apply, and componentDidMount, componentDidUpdate, setState callbacks, and layout effects run in commitRoot only after the tree diff completes."
    scope = [ref.component("core"), ref.component("diff"), ref.component("hooks")]
}

ael.Invariant("error_boundary_propagation") {
    title = "Error boundary propagation"
    category = "safety"
    statement = "Errors thrown during diffing, committing, ref application, or unmounting route through options._catchError to the nearest eligible boundary that marks itself dirty, or rethrow."
    scope = [ref.component("diff"), ref.component("hooks"), ref.component("compat_src")]
}

ael.Invariant("hydration_reuses_dom") {
    title = "Hydration reuses DOM"
    category = "consistency"
    statement = "hydrate() adopts existing matching DOM nodes without diffing non-function props, attaches event handlers, creates missing nodes, and removes excess nodes."
    scope = [ref.component("core"), ref.component("diff")]
}

ael.Invariant("effects_after_paint") {
    title = "Passive effects after paint"
    category = "liveness"
    statement = "useEffect cleanups run before replacement effects after the next browser paint (rAF plus 100 ms fallback) and always flush before that component's next render."
    scope = [ref.component("hooks")]
    when = [ael.ConfigGate { config = ref.component("hooks").config("skip_effects"), any_of = ["false"] }]
}

# ---------------------------------------------------------------------------
# Assumptions
# ---------------------------------------------------------------------------

ael.Assumption("single_preact_instance") {
    title = "Single Preact instance"
    statement = "The consuming application resolves preact and every preact/* addon to one shared core module instance."
    if_broken = "Addons patch a different options object and Component.prototype; hooks fail on undefined currentComponent, while compat normalizers and debug checks silently stop running."
}

ael.Assumption("addons_initialize_before_render") {
    title = "Addons load before render"
    statement = "Addons are imported and patch options before the first root render or component mount."
    if_broken = "Hooks, compat shims, and debug stacks miss components already mounted before the wrappers were installed."
}

ael.Assumption("hooks_called_in_stable_order") {
    title = "Stable hook call order"
    statement = "Application components invoke hooks unconditionally in the exact same order on every render."
    if_broken = "Hook state is indexed by call position (currentIndex), so conditional or reordered calls read another hook's slot and corrupt state."
}

ael.Assumption("bundles_share_mangle_table") {
    title = "Shared mangle table agreement"
    statement = "Core and addon dist bundles loaded together were compiled against the same mangle.json property table."
    if_broken = "Addons read undefined short property names (such as vnode.__c) and break only in minified production builds."
}

ael.Assumption("vnode_original_identity_stable") {
    title = "Stable VNode original identity"
    statement = "Callers and JSX compilers reuse a VNode's _original reference only when its rendered output is semantically unchanged."
    if_broken = "The _original === oldVNode._original bailout skips re-rendering and leaves stale props, children, or DOM mounted."
}

ael.Assumption("dom_host_available") {
    title = "Browser DOM host available"
    statement = "The runtime environment provides standard browser DOM APIs (document, Element, Text, event listeners)."
    if_broken = "render(), hydrate(), portals, and DOM diff paths throw; server-side rendering must use preact-render-to-string instead."
}

# ---------------------------------------------------------------------------
# Architectural decisions and tradeoffs
# ---------------------------------------------------------------------------

ael.Decision("options_plugin_extension") {
    title = "Options plugin extension"
    statement = "Addons extend core by wrapping nullable callback slots on one shared mutable options object rather than core importing or registering plugins."
    rationale = "Nullable property reads at fixed render stages cost minimal bytes in core and keep hooks, compat, debug, and devtools completely tree-shakable."
    governs = [ref.interface("options_hooks"), ref.component("core"), ref.component("hooks"), ref.component("compat_src"), ref.component("debug")]
    motivated_by = [ref.requirement("small_core_bundle")]
    assumes = [ref.assumption("single_preact_instance"), ref.assumption("addons_initialize_before_render")]
    rejected_alternatives = {
        core_imports_addons = "Importing hooks or compat from core ships them to every consumer and breaks the 3 kB bundle budget."
        event_emitter_registry = "A subscribe/emit array adds allocation and per-vnode loop overhead on hot diff paths."
        renderer_subclassing = "Subclassing the reconciler duplicates diff code per addon and prevents multiple addons from composing."
    }
}

ael.Decision("shared_mangle_table") {
    title = "Shared mangle table"
    statement = "Private underscore-prefixed properties are renamed through one checked-in mangle.json table rather than per-bundle minifier mangling."
    rationale = "Separately built addon bundles read core internals directly; one shared table keeps short names consistent across packages while preserving bundle size."
    governs = [ref.interface("mangled_internal_properties")]
    motivated_by = [ref.requirement("small_core_bundle")]
    assumes = [ref.assumption("bundles_share_mangle_table")]
    rejected_alternatives = {
        per_bundle_mangling = "Independent Terser runs pick conflicting short names across bundles, breaking addon access to vnode._component."
        symbols_or_weakmaps = "Symbol and WeakMap internals fail on IE11 targets and add byte and lookup overhead."
        unmangled_names = "Keeping full internal property names in dist adds hundreds of bytes across every bundle."
    }
}

ael.Decision("microtask_batched_rendering") {
    title = "Microtask batched rendering"
    statement = "setState and forceUpdate mark components dirty and schedule one depth-sorted flush via Promise microtask (setTimeout fallback), overridable through options.debounceRendering."
    rationale = "Coalescing updates prevents cascading child-before-parent renders while giving tests and custom hosts full control over flush timing."
    governs = [ref.component("core"), ref.component("core").state("rerender_queue")]
    motivated_by = [ref.requirement("vdom_rendering"), ref.requirement("deterministic_test_flush")]
    rejected_alternatives = {
        synchronous_set_state = "Rendering inside setState triggers nested update storms and renders children before dirty ancestors."
        raf_default = "Scheduling via requestAnimationFrame delays every state update by a frame and stalls in background tabs."
        embedded_scheduler = "Shipping a priority scheduler like React's exceeds Preact's core size budget."
    }
}

ael.Decision("recursive_synchronous_diff") {
    title = "Recursive synchronous diff"
    statement = "The reconciler diffs VNode trees recursively and mutates DOM in a single synchronous pass without an interruptible fiber work loop."
    rationale = "One recursive pass minimizes code size, allocation overhead, and latency for typical UI trees."
    governs = [ref.component("diff")]
    motivated_by = [ref.requirement("small_core_bundle"), ref.requirement("vdom_rendering")]
    assumes = [ref.assumption("dom_host_available")]
    rejected_alternatives = {
        fiber_work_loop = "Interruptible fiber scheduling requires a work-in-progress tree and cooperative scheduler costing many kilobytes."
        separate_patch_list = "Computing an intermediate patch list and applying it later doubles allocations and tree traversal."
    }
}

ael.Decision("keyed_in_place_reconciliation") {
    title = "Keyed in-place reconciliation"
    statement = "diffChildren matches children by key and type and moves DOM nodes in place rather than allocating a persistent key map or recreating reordered subtrees."
    rationale = "In-place DOM moves preserve component state, focus, and scroll position with minimal memory overhead."
    governs = [ref.component("diff"), ref.component("diff").operation("diff_children")]
    motivated_by = [ref.requirement("vdom_rendering")]
    rejected_alternatives = {
        index_only_matching = "Positional matching destroys and remounts stateful children whenever items are inserted or reordered."
        full_virtual_copy = "Cloning the previous child tree or maintaining per-parent key maps increases per-render allocations."
    }
}

ael.Decision("root_tree_on_dom_expando") {
    title = "Root tree on DOM expando"
    statement = "render() and hydrate() store the committed root Fragment VNode on container._children (or replaceNode._children) rather than a global root registry."
    rationale = "Keeping the root pointer directly on the DOM node avoids a global WeakMap, works in IE11, and keeps multiple roots and portals self-contained."
    governs = [ref.component("core").state("root_vnode_tree"), ref.component("core").operation("render_root"), ref.component("core").operation("hydrate_root")]
    motivated_by = [ref.requirement("small_core_bundle"), ref.requirement("hydration_from_server_markup")]
    rejected_alternatives = {
        global_weak_map = "WeakMap is unavailable in IE11 without polyfills and adds lookup indirection on every root render."
        module_root_list = "A module-level array leaks detached containers unless callers explicitly unregister roots."
    }
}

ael.Decision("compat_as_alias_package") {
    title = "Compat as alias package"
    statement = "React-specific semantics (synthetic event helpers, className aliasing, onChange-to-onInput, UNSAFE_ lifecycles, Suspense, portals) live in preact/compat rather than core."
    rationale = "Native Preact users avoid React compatibility overhead while React ecosystem consumers opt in via bundler aliases."
    governs = [ref.component("compat_src"), ref.component("core")]
    motivated_by = [ref.requirement("react_ecosystem_compat"), ref.requirement("small_core_bundle")]
    rejected_alternatives = {
        react_semantics_in_core = "Adding synthetic shims and React attribute rules to core bloats every bundle and changes native DOM behavior."
        forked_renderer = "Maintaining a separate React-compatible reconciler duplicates code and causes drift from core fixes."
        build_time_only_alias = "Static aliases alone cannot normalize runtime events, props, forwardRef, or Suspense boundaries."
    }
}

ael.Decision("suspense_via_thrown_promise") {
    title = "Suspense via thrown promise"
    statement = "compat Suspense intercepts thrown thenables inside options._catchError, detaches the suspended child subtree, and restores it when all promises settle."
    rationale = "Catching thrown promises preserves React Suspense and lazy() semantics without adding Suspense machinery to core."
    governs = [ref.component("compat_src"), ref.component("compat_src").state("suspense_boundary")]
    motivated_by = [ref.requirement("react_ecosystem_compat"), ref.requirement("small_core_bundle")]
    rejected_alternatives = {
        explicit_loading_props = "Requiring components to return explicit loading markers breaks React lazy() and third-party Suspense libraries."
        global_suspense_store = "A global registry complicates nested Suspense boundaries and unmount cancellation."
    }
}

ael.Tradeoff("monkeypatch_hooks_vs_composition_safety") {
    title = "Hook chaining vs core size"
    statement = "Mutable options slots keep core tiny but rely on every addon faithfully chaining the previously installed callback."
    rationale = "Preact trades runtime plugin-registry enforcement for zero-cost nullable slot calls, backed by per-addon chaining tests."
    via = [ref.decision("options_plugin_extension")]
    sides = [
        ael.TradeoffSide {
            item = ref.requirement("small_core_bundle")
            direction = "improves"
            explanation = "Core pays only a nullable property read at each lifecycle stage."
        }
        ael.TradeoffSide {
            item = ref.invariant("options_hooks_chain")
            direction = "degrades"
            explanation = "Core does not enforce chaining at runtime; one unchained hook silently disables earlier addons."
        }
    ]
    assumes = [ref.assumption("single_preact_instance")]
}

ael.Tradeoff("minimal_core_vs_react_parity") {
    title = "Minimal core vs React parity"
    statement = "Preact prioritizes a 3 kB core and best-effort React 16.8 compat over full React behavioral parity in every edge case."
    rationale = "Omitting React's fiber scheduler, StrictMode double-invocations, and synthetic event pooling keeps both core and compat fast and small."
    via = [ref.decision("compat_as_alias_package"), ref.decision("recursive_synchronous_diff")]
    sides = [
        ael.TradeoffSide {
            item = ref.requirement("small_core_bundle")
            direction = "improves"
            explanation = "Core and compat avoid scheduler queues, synthetic event pools, and StrictMode double-render machinery."
        }
        ael.TradeoffSide {
            item = ref.requirement("react_ecosystem_compat")
            direction = "degrades"
            explanation = "StrictMode aliases Fragment and unstable_batchedUpdates directly invokes its callback, differing from React in edge cases."
        }
    ]
}

# ---------------------------------------------------------------------------
# Cross-cutting bindings and verifiers
# ---------------------------------------------------------------------------

impl.Bind(ref.interface("preact_public_api")) {
    code = [impl.file("src/index.js", purpose = "Re-exports the semver-stable Preact 10.x core API plus internal __u unmount for compat portals.")]
    verified_by = [
        impl.symbol("test::shared::exports.test::preact::should_be_available_as_named_exports", purpose = "Verifies all public Preact named exports.")
        impl.symbol("test::node::index.test::build_artifact::should_have_exported_properties", purpose = "Verifies built dist artifact exposes expected public exports.")
    ]
}

impl.Bind(ref.interface("options_hooks")) {
    code = [impl.file("src/options.js", purpose = "Shared mutable options singleton initialized with _catchError; core invokes _root, vnode, _diff, _render, diffed, _commit, unmount, event, and _catchError across render stages.")]
}

impl.Bind(ref.interface("mangled_internal_properties")) {
    code = [
        impl.file("mangle.json", purpose = "Frozen 10.x internal property rename table applied by Microbundle to every core and addon dist bundle.")
        impl.file("babel.config.js", purpose = "Applies mangle.json during source-mode tests so source and dist runs share identical cross-bundle property names.")
    ]
}

impl.Bind(ref.invariant("options_hooks_chain")) {
    verified_by = [
        impl.symbol("hooks::test::browser::hooks.options.test::should_call_old_options_on_mount", purpose = "Verifies hooks addon chains previously installed options callbacks on mount.")
        impl.symbol("compat::test::browser::compat.options.test::should_call_old_options_on_mount", purpose = "Verifies compat addon chains previously installed options callbacks on mount.")
        impl.symbol("debug::test::browser::debug.options.test::should_call_old_hook_options_for_hook_components", purpose = "Verifies debug addon chains previously installed options._hook callbacks.")
    ]
}

impl.Bind(ref.invariant("core_addon_independence")) {
    verified_by = [impl.symbol("test::shared::exports.test::preact::should_be_available_as_named_exports", purpose = "Verifies core exports resolve without importing any addon package.")]
}

impl.Bind(ref.invariant("json_injection_guard")) {
    verified_by = [
        impl.symbol("test::browser::render.test::should_not_render_when_detecting_json_injection", purpose = "Verifies diff() renders nothing for plain objects with non-undefined constructor.")
        impl.symbol("test::shared::createElement.test::should_set_vnode_constructor_property_to_prevent_json_injection", purpose = "Verifies createVNode stamps constructor: undefined on constructed VNodes.")
    ]
}

impl.Bind(ref.invariant("render_queue_depth_order")) {
    verified_by = [
        impl.symbol("test::browser::components.test::should_render_components_by_depth", purpose = "Verifies dirty components flush shallowest-first by VNode depth.")
        impl.symbol("test::browser::render.test::should_not_call_options_debouncerendering_unnecessarily", purpose = "Verifies enqueueRender schedules options.debounceRendering only on idle-to-scheduled transitions.")
        impl.symbol("test::browser::createContext.test::should_order_updates_correctly", purpose = "Verifies context-triggered updates preserve depth-ordered flush semantics.")
    ]
}

impl.Bind(ref.invariant("keyed_child_identity")) {
    verified_by = [
        impl.symbol("test::browser::keys.test::should_append_new_keyed_elements", purpose = "Verifies keyed siblings preserve existing DOM identity when reordered or appended.")
        impl.symbol("test::browser::fragments.test::should_preserve_state_when_it_does_not_change_positions", purpose = "Verifies Fragment children retain component state across renders.")
    ]
}

impl.Bind(ref.invariant("unchanged_vnode_bailout")) {
    verified_by = [impl.symbol("test::browser::render.test::should_not_lead_to_stale_dom_nodes", purpose = "Verifies _original bailout reuses DOM without leaving stale nodes.")]
}

impl.Bind(ref.invariant("commit_after_diff")) {
    verified_by = [
        impl.symbol("test::browser::lifecycles::componentDidMount.test::lifecycle_methods::componentdidmount::is_invoked_after_refs_are_set", purpose = "Verifies componentDidMount runs in commitRoot after refs are assigned.")
        impl.symbol("test::browser::lifecycles::componentDidUpdate.test::lifecycle_methods::is_invoked_after_refs_are_set", purpose = "Verifies componentDidUpdate runs in commitRoot after refs are assigned.")
        impl.symbol("test::browser::refs.test::should_have_a_consistent_order", purpose = "Verifies old refs clear during unmount before new refs attach.")
        impl.symbol("test::browser::lifecycles::componentWillUnmount.test::should_only_remove_dom_after_componentwillunmount_was_called", purpose = "Verifies componentWillUnmount runs before DOM detachment.")
        impl.symbol("hooks::test::browser::useLayoutEffect.test::should_execute_multiple_layout_effects_in_same_component_in_the_right_order", purpose = "Verifies layout effects execute in declaration order during commitRoot.")
    ]
}

impl.Bind(ref.invariant("error_boundary_propagation")) {
    verified_by = [
        impl.symbol("test::browser::lifecycles::componentDidCatch.test::should_be_called_when_child_fails_in_constructor", purpose = "Verifies child constructor errors bubble to componentDidCatch.")
        impl.symbol("test::browser::lifecycles::getDerivedStateFromError.test::should_be_called_when_child_fails_in_constructor", purpose = "Verifies child constructor errors trigger static getDerivedStateFromError.")
        impl.symbol("hooks::test::browser::errorBoundary.test::calls_the_errorboundary_callback", purpose = "Verifies useErrorBoundary receives descendant errors via componentDidCatch.")
        impl.symbol("hooks::test::browser::useLayoutEffect.test::should_throw_an_error_upwards_from_return", purpose = "Verifies layout effect cleanup errors route upward through options._catchError.")
    ]
}

impl.Bind(ref.invariant("hydration_reuses_dom")) {
    verified_by = [
        impl.symbol("test::browser::hydrate.test::should_reuse_existing_dom", purpose = "Verifies hydrate() adopts matching server-rendered DOM nodes in place.")
        impl.symbol("test::browser::hydrate.test::should_not_remove_values", purpose = "Verifies hydrate() skips diffing non-function props on reused nodes.")
        impl.symbol("test::browser::hydrate.test::should_attach_event_handlers", purpose = "Verifies hydrate() attaches function event listeners to reused DOM nodes.")
        impl.symbol("test::browser::hydrate.test::should_add_missing_nodes_to_existing_dom_when_hydrating", purpose = "Verifies hydrate() creates missing DOM nodes.")
        impl.symbol("test::browser::hydrate.test::should_remove_extra_nodes_from_existing_dom_when_hydrating", purpose = "Verifies hydrate() detaches excess server DOM nodes.")
        impl.symbol("test::browser::hydrate.test::should_deopt_for_trees_introduced_in_hydrate_append", purpose = "Verifies newly created subtrees clear isHydrating so normal prop diffing runs.")
    ]
}

impl.Bind(ref.invariant("effects_after_paint")) {
    verified_by = [
        impl.symbol("hooks::test::browser::combinations.test::ensures_useeffect_always_schedule_after_the_next_paint_following_a_redraw_effect_when_using_the_default_debounce_strategy", purpose = "Verifies passive effects schedule after the next browser paint.")
        impl.symbol("hooks::test::browser::useEffect.test::cancels_the_effect_when_the_component_get_unmounted_before_it_had_the_chance_to_run_it", purpose = "Verifies unmounted components skip pending passive effect bodies.")
        impl.symbol("hooks::test::browser::combinations.test::can_rerender_asynchronously_from_within_an_effect", purpose = "Verifies passive effects flush cleanly and can trigger follow-up renders.")
    ]
}
