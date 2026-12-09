# React 16.8 compatibility package: VNode/event shims, Suspense, lazy, SuspenseList, portals, memo, and forwardRef.

import ael
import ael.impl
import ael.ref
import ext

ext.PublicExport("react_compat_api") {
    title = "React compat API"
    package_specifier = "preact/compat"
    semver_range = "10.x"
    types_file = "compat/src/index.d.ts"
    compatibility = "Advertises React version 16.8.0 with named and default exports plus compat/server and compat/test-utils CJS shims."
    statement = "Exports React-compatible render, hydrate, Children, PureComponent, memo, forwardRef, createPortal, Suspense, lazy, SuspenseList, and all hooks."
}

ael.Component("compat") {
    title = "React compat package"
    runtime = "npm_subpackage"
    statement = "Publishes the preact/compat bundle along with CommonJS shims for preact/compat/server and preact/compat/test-utils."
    implements = [ref.interface("react_compat_api")]
    satisfies = [ref.requirement("react_ecosystem_compat")]
    uses = [
        ael.Use(ref.component("preact_render_to_string")) { purpose = "compat/server.js lazily requires renderToString and renderToStaticMarkup." }
        ael.Use(ref.component("pkg_preact_test_utils")) { purpose = "compat/test-utils.js re-exports act and setupRerender for react-dom/test-utils aliasing." }
    ]
}

ael.Component("compat_src") {
    title = "React compat runtime"
    parent = ref.component("compat")
    runtime = "browser_es_module"
    statement = "Re-exports Preact core and hooks under React 16.8 names and installs options hooks to emulate React VNode, event, ref, portal, and Suspense semantics."
    implements = [ref.interface("react_compat_api"), ref.interface("options_hooks")]
    consumes = [ref.interface("preact_public_api"), ref.interface("hooks_public_api"), ref.interface("options_hooks"), ref.interface("mangled_internal_properties")]
    satisfies = [ref.requirement("react_ecosystem_compat")]
    preserves = [ref.invariant("options_hooks_chain"), ref.invariant("suspense_settles_all_suspenders"), ref.invariant("error_boundary_propagation")]
    uses = [
        ael.Use(ref.component("pkg_preact")) { purpose = "Delegates to core render, hydrate, createElement, Component, options, toChildArray, and internal __u unmount." }
        ael.Use(ref.component("pkg_preact_hooks")) { purpose = "Re-exports every hook as named and default exports." }
    ]
    forbids = [
        ael.Forbid(ref.component("core")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Addons import core only via the bare preact specifier." }
        ael.Forbid(ref.component("diff")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Compat reaches unmount via preact __u, never src/diff." }
        ael.Forbid(ref.component("hooks")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Hooks are imported via preact/hooks so bundles share one instance." }
        ael.Forbid(ref.component("debug")) { reason = "Compat runs without development diagnostics." }
        ael.Forbid(ref.component("devtools")) { reason = "DevTools attachment is independent of compat." }
        ael.Forbid(ref.component("test_utils")) { reason = "Runtime compat never ships test helpers; only compat/test-utils.js re-exports them." }
        ael.Forbid(ref.component("demo")) { reason = "Demo apps consume compat, never the reverse." }
        ael.Forbid(ref.component("pkg_preact_debug")) { reason = "Debug is opt-in." }
        ael.Forbid(ref.component("pkg_preact_devtools")) { reason = "DevTools are opt-in." }
        ael.Forbid(ref.component("pkg_preact_test_utils")) { reason = "Runtime compat never imports test-utils." }
        ael.Forbid(ref.component("upstream_react")) { reason = "Compat implements React APIs on Preact rather than importing React." }
    ]
}

# ---------------------------------------------------------------------------
# Invariant and State
# ---------------------------------------------------------------------------

ael.Invariant("suspense_settles_all_suspenders") {
    title = "Suspense settles all suspenders"
    category = "liveness"
    statement = "Outside hydration, a Suspense boundary leaves fallback only after every promise thrown beneath it settles or its suspender unmounts, then force-updates each surviving suspender."
    scope = [ref.component("compat_src")]
}

ael.State(ref.component("compat_src"), "suspense_boundary") {
    title = "Suspense boundary state"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Per-Suspense instance tracking _pendingSuspensionCount, _suspenders, _detachOnNextRender, and state._suspended (the parked child VNode)."
    phases = ["showing_children", "showing_fallback", "resolving"]
    transitions = [
        ael.Transition {
            from = "showing_children"
            to = "showing_fallback"
            via = [ref.component("compat_src").operation("suspend")]
            condition = "First thrown thenable below the boundary outside hydration parks the primary child VNode in state._suspended."
        }
        ael.Transition {
            from = "showing_fallback"
            to = "resolving"
            via = [ref.component("compat_src").operation("resolve_suspension")]
            condition = "A tracked promise settles or its suspender unmounts, invoking the guarded onResolved callback."
        }
        ael.Transition {
            from = "resolving"
            to = "showing_children"
            via = [ref.component("compat_src").operation("resolve_suspension")]
            condition = "Pending count drops to zero and any enclosing SuspenseList releases the callback; parked child restores and suspenders forceUpdate."
        }
    ]
    preserves = [ref.invariant("suspense_settles_all_suspenders")]
}

ael.State(ref.component("compat_src"), "suspense_list_state") {
    title = "SuspenseList reveal queue"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Per-SuspenseList map of child VNodes to mutable [suspended, resolved, next, ...callbacks] linked-list nodes coordinating revealOrder."
}

# ---------------------------------------------------------------------------
# Operations (using ext.OptionsHook and ext.CompatAdapter)
# ---------------------------------------------------------------------------

ext.OptionsHook(ref.component("compat_src"), "install_react_shims") {
    title = "Install React VNode shims"
    interface = ref.interface("options_hooks")
    hook_phase = "vnode"
    additional_phases = ["event", "render"]
    chains_prior_hook = True
    install_timing = "module_import"
    statement = "Wraps options.vnode, options.event, and options._render at import to apply React element markers, prop/event normalization, and currentComponent tracking."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Stamps vnode.$$typeof = REACT_ELEMENT_TYPE on every VNode."
        "Aliases className to class, maps onDoubleClick->ondblclick, onChange->oninput on text inputs/textarea, kebab-cases SVG props, handles defaultValue, download=true, and <select multiple value=[...]>."
        "Decorates events with persist(), isPropagationStopped(), isDefaultPrevented(), and nativeEvent."
        "Patches Component.prototype with isReactComponent and UNSAFE_componentWillMount/ReceiveProps/Update accessors."
    ]
    preserves = [ref.invariant("options_hooks_chain")]
}

ext.OptionsHook(ref.component("compat_src"), "forward_ref") {
    title = "Forward ref hook"
    interface = ref.interface("react_compat_api")
    hook_phase = "diff"
    chains_prior_hook = True
    install_timing = "module_import"
    statement = "Flags forwardRef, memo, and lazy wrappers with _forwarded and installs an options._diff hook moving vnode.ref into props.ref before diffing."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Moves vnode.ref into vnode.props.ref and nulls vnode.ref only when vnode.type._forwarded is truthy."
        "Clones props without ref and passes null when ref is missing or not a valid function/ref object."
        "Sets REACT_FORWARD_SYMBOL, self-referential render, and isReactComponent for React ecosystem libraries."
    ]
    preserves = [ref.invariant("options_hooks_chain")]
}

ext.OptionsHook(ref.component("compat_src"), "suspend") {
    title = "Suspense error interceptor"
    interface = ref.interface("options_hooks")
    hook_phase = "catch_error"
    chains_prior_hook = True
    short_circuits_on = "Thrown thenable caught by an ancestor Suspense boundary"
    install_timing = "module_import"
    statement = "Wraps options._catchError to route thrown thenables to the nearest Suspense ancestor, parking the child subtree and rendering fallback."
    reads = [ref.component("compat_src").state("suspense_boundary")]
    writes = [ref.component("compat_src").state("suspense_boundary")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["A descendant component threw a thenable (error.then) beneath a mounted Suspense boundary."]
    post = [
        "Non-thenable errors and thenables with no Suspense ancestor delegate unchanged to the previous options._catchError."
        "Outside hydration, first suspension parks the child VNode in state._suspended and detaches it on the next render while preserving sibling state."
        "During hydration, existing server markup stays on screen instead of swapping to fallback."
    ]
    errors = {
        LazyLoadRejected = "lazy() caches truthy loader rejections and rethrows them on the next render so normal error boundaries handle them."
    }
    preserves = [ref.invariant("suspense_settles_all_suspenders"), ref.invariant("options_hooks_chain"), ref.invariant("error_boundary_propagation")]
}

ext.CompatAdapter(ref.component("compat_src"), "resolve_suspension") {
    title = "Resolve suspended subtree"
    interface = ref.interface("react_compat_api")
    react_api = ["Suspense", "lazy"]
    react_parity = "best_effort"
    divergence_note = "Uses detached VNode cloning and forceUpdate on tracked suspenders rather than React's offscreen fiber lanes."
    statement = "Idempotently decrements pending suspensions on promise settlement or suspender unmount, restoring the parked subtree and force-updating surviving suspenders."
    reads = [ref.component("compat_src").state("suspense_boundary")]
    writes = [ref.component("compat_src").state("suspense_boundary")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Guarded per-promise callback runs at most once across fulfillment, rejection, and componentWillUnmount."
        "When pending count hits zero and any parent SuspenseList releases it, _original is stripped from the parked tree, fallback state clears, and each suspender force-updates."
    ]
    preserves = [ref.invariant("suspense_settles_all_suspenders")]
}

ext.CompatAdapter(ref.component("compat_src"), "suspense_list_reveal") {
    title = "Coordinate SuspenseList reveal"
    interface = ref.interface("react_compat_api")
    react_api = ["SuspenseList"]
    react_parity = "best_effort"
    divergence_note = "Implements forwards, backwards, and together reveal orders via a synchronous linked-list gate without React's tail collapsing."
    statement = "Coordinates child Suspense reveals in forwards, backwards, or together order through the _suspended parent notification protocol."
    calls = [ref.component("compat_src").operation("suspend")]
    reads = [ref.component("compat_src").state("suspense_list_state")]
    writes = [ref.component("compat_src").state("suspense_list_state")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Every mapped child node starts with suspended=1 until componentDidMount or componentDidUpdate balances it."
        "Without revealOrder, resolved children unsuspend immediately; nested SuspenseLists delegate upward through suspended()."
    ]
}

ext.CompatAdapter(ref.component("compat_src"), "react_render") {
    title = "React render and hydrate"
    interface = ref.interface("react_compat_api")
    react_api = ["render", "hydrate", "unmountComponentAtNode"]
    react_parity = "best_effort"
    divergence_note = "Returns vnode._component synchronously; does not implement React 18 createRoot concurrent APIs."
    statement = "Provides React-style render (clearing pre-existing container DOM on first mount only), hydrate, and unmountComponentAtNode."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["parent is a browser DOM container element."]
    post = [
        "render() clears parent.textContent only when parent._children == null before delegating to core render()."
        "Invokes the optional completion callback after core render/hydrate finishes and returns vnode._component or null."
        "unmountComponentAtNode renders null into containers with an existing _children root and returns true iff a root was unmounted."
    ]
}

ext.CompatAdapter(ref.component("compat_src"), "create_portal") {
    title = "Render portal subtree"
    interface = ref.interface("react_compat_api")
    react_api = ["createPortal"]
    react_parity = "best_effort"
    divergence_note = "Uses an empty Text placeholder node and saves/restores target container._children rather than React's synthetic event portal bubbling."
    statement = "Renders a child subtree into an alternate DOM container while forwarding parent context and preserving the target container's own root."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Parent context propagates through an internal ContextProvider wrapper."
        "Target container._children is saved and restored around initial portal mount so independent roots on the same container remain intact."
        "Switching containers or rendering a falsy VNode unmounts the previous portal tree and removes its placeholder node."
    ]
}

ext.CompatAdapter(ref.component("compat_src"), "pure_compare") {
    title = "Shallow memoization adapters"
    interface = ref.interface("react_compat_api")
    react_api = ["PureComponent", "memo"]
    react_parity = "exact"
    statement = "PureComponent and memo() skip re-renders when shallowDiffers reports no change (ignoring __source), with custom comparer and ref-reset support in memo()."
    effects = { forbids = ["blocking", "io", "unsafe"] }
    post = [
        "PureComponent compares nextProps and nextState shallowly via shallowDiffers."
        "memo() clears an outdated ref before forwarding the new ref and marks the wrapper _forwarded."
    ]
}

ext.CompatAdapter(ref.component("compat"), "load_server_renderer") {
    title = "Compat server shim"
    interface = ref.interface("react_compat_api")
    react_api = ["renderToString", "renderToStaticMarkup"]
    react_parity = "best_effort"
    divergence_note = "Lazily delegates both renderToString and renderToStaticMarkup to preact-render-to-string instead of streaming React server renderers."
    statement = "CommonJS shim at preact/compat/server that lazily requires preact-render-to-string and exports it under React server renderer names."
    effects = { has = ["io"] }
    post = ["Resolves the module's default export when present, otherwise the CommonJS export value."]
    errors = {
        MissingServerRenderer = "Throws an explicit error instructing callers to install preact-render-to-string when the optional peer package is missing."
    }
}

# ---------------------------------------------------------------------------
# Bindings
# ---------------------------------------------------------------------------

impl.Bind(ref.interface("react_compat_api")) {
    code = [
        impl.file("compat/src/index.js", purpose = "Re-exports React 16.8 compatible named and default APIs over Preact core and hooks.")
        impl.file("compat/server.js", purpose = "CommonJS shim exposing renderToString and renderToStaticMarkup via preact-render-to-string.")
    ]
    verified_by = [
        impl.symbol("compat::test::browser::exports.test::compat_exports::should_have_named_exports", purpose = "Verifies expected named React 16.8 exports on preact/compat.")
        impl.symbol("compat::test::browser::exports.test::compat_exports::should_have_a_default_export", purpose = "Verifies default export object mirrors named compat exports.")
    ]
}

impl.Bind(ref.component("compat")) {
    owns = [impl.glob("compat/**", purpose = "React compatibility subpackage: CJS server/test-utils shims, package metadata, and compat test suite.")]
    code = [impl.file("compat/test-utils.js", purpose = "CommonJS shim re-exporting preact/test-utils for react-dom/test-utils aliasing.")]
}

impl.Bind(ref.component("compat_src")) {
    owns = [impl.glob("compat/src/**", purpose = "React 16.8 runtime shims: VNode/event normalization, Component.prototype UNSAFE_* patches, Suspense, portals, memo, and forwardRef.")]
    code = [impl.symbol("compat::src::util::assign", purpose = "Shallow property copy helper shared across compat modules.")]
}

impl.Bind(ref.component("compat").operation("load_server_renderer")) {
    code = [impl.file("compat/server.js", purpose = "Lazily requires preact-render-to-string and re-exports it under React server renderer names.")]
}

impl.Bind(ref.component("compat_src").state("suspense_boundary")) {
    code = [impl.symbol("suspense::Suspense", purpose = "Holds _pendingSuspensionCount, _suspenders, _detachOnNextRender, and state._suspended parked VNode.")]
}

impl.Bind(ref.component("compat_src").state("suspense_list_state")) {
    code = [impl.symbol("suspense-list::SuspenseList", purpose = "Rebuilds the revealOrder child-to-node map on each render, starting every child with suspended=1 until componentDidMount or componentDidUpdate balances it.")]
}

impl.Bind(ref.component("compat_src").operation("install_react_shims")) {
    code = [
        impl.file("compat/src/render.js", purpose = "Patches Component.prototype (isReactComponent, UNSAFE_* lifecycle accessors) and wraps options.vnode, event, and _render on import.")
        impl.symbol("render::REACT_ELEMENT_TYPE", "compat/src/render.js", purpose = "React element $$typeof brand symbol falling back to numeric tag 0xeac7 when Symbol is unavailable (IE11).")
        impl.symbol("render::isDefaultPrevented", "compat/src/render.js", purpose = "Synthetic event compatibility helper attached inside the options.event wrapper.")
    ]
    verified_by = [
        impl.symbol("compat::test::browser::events.test::preact_compat_events::should_patch_events", purpose = "Verifies synthetic event helpers attach via options.event.")
        impl.symbol("compat::test::browser::events.test::preact_compat_events::should_normalize_onchange", purpose = "Verifies onChange maps to oninput on text inputs and textareas.")
        impl.symbol("compat::test::browser::createElement.test::compat_createelement::should_normalize_vnodes", purpose = "Verifies options.vnode applies React prop and className normalizations.")
        impl.symbol("compat::test::browser::isValidElement.test::isvalidelement::should_detect_a_compat_vnode", purpose = "Verifies VNodes carry REACT_ELEMENT_TYPE $$typeof marker.")
    ]
}

impl.Bind(ref.component("compat_src").operation("forward_ref")) {
    code = [
        impl.symbol("forwardRef::forwardRef", purpose = "Wraps render functions with _forwarded and REACT_FORWARD_SYMBOL so refs forward as the second argument.")
        impl.symbol("forwardRef::REACT_FORWARD_SYMBOL", "compat/src/forwardRef.js", purpose = "forwardRef $$typeof brand symbol falling back to numeric tag 0xf47 when Symbol is unavailable (IE11).")
        impl.file("compat/src/forwardRef.js", purpose = "Installs the options._diff hook that moves vnode.ref into vnode.props.ref for _forwarded components.")
    ]
    verified_by = [impl.symbol("compat::test::browser::forwardRef.test::should_forward_null_on_unmount", purpose = "Verifies forwarded refs receive null when the component unmounts.")]
}

impl.Bind(ref.component("compat_src").operation("suspend")) {
    code = [
        impl.symbol("suspense::Suspense", purpose = "Implements _childDidSuspend: wraps each suspender's componentWillUnmount to release pending counts, parks children outside hydration, and keeps server markup visible during hydration.")
        impl.symbol("suspense::suspended", purpose = "Notifies enclosing SuspenseList boundaries when a child Suspense enters or exits suspension.")
        impl.file("compat/src/suspense.js", purpose = "Wraps options._catchError to intercept thrown thenables for the nearest Suspense ancestor while delegating all other errors.")
    ]
    verified_by = [
        impl.symbol("compat::test::browser::suspense.test::should_suspend_when_a_promise_is_thrown", purpose = "Verifies thrown promises switch Suspense to fallback and recover on resolution.")
        impl.symbol("compat::test::browser::suspense.test::should_properly_call_lifecycle_methods_and_maintain_state_of_a_delayed_suspending_component", purpose = "Verifies suspended subtree lifecycles and state survive suspend/resume.")
    ]
}

impl.Bind(ref.component("compat_src").operation("resolve_suspension")) {
    code = [
        impl.symbol("suspense::lazy", purpose = "Caches dynamic import promise, resolved component, or truthy rejection and throws the pending promise to trigger Suspense.")
        impl.symbol("suspense::Suspense", purpose = "Tracks idempotent onResolved callbacks, clears parked _original links, exits fallback, and force-updates surviving suspenders.")
    ]
    verified_by = [impl.symbol("compat::test::browser::suspense.test::should_support_lazy", purpose = "Verifies lazy() suspends during module load and renders the resolved component.")]
}

impl.Bind(ref.component("compat_src").operation("suspense_list_reveal")) {
    code = [
        impl.symbol("suspense-list::SuspenseList", purpose = "Coordinates forwards, backwards, and together reveal orders across child Suspense boundaries.")
        impl.symbol("suspense-list::resolve", "compat/src/suspense-list.js", purpose = "Walks the reveal linked list and flushes unblocked child resolution callbacks.")
    ]
    verified_by = [
        impl.symbol("compat::test::browser::suspense-list.test::should_make_components_appear_together_if_revealorder_forwards_and_others_resolves_before_first", purpose = "Verifies forwards revealOrder holds later Suspense children until earlier ones settle.")
        impl.symbol("compat::test::browser::suspense-list.test::should_make_sure_nested_suspenselist_works_with_backwards", purpose = "Verifies nested SuspenseList coordinates backwards reveal order.")
    ]
}

impl.Bind(ref.component("compat_src").operation("react_render")) {
    code = [
        impl.symbol("compat::src::render::render", purpose = "Clears pre-existing container DOM on first mount only, delegates to core render(), invokes completion callback, and returns component instance.")
        impl.symbol("compat::src::render::hydrate", purpose = "Delegates to core hydrate() and invokes React-style completion callback.")
        impl.symbol("unmountComponentAtNode", "compat/src/index.js", purpose = "Checks container._children and renders null into the container to unmount an existing React root.")
    ]
    verified_by = [
        impl.symbol("compat::test::browser::render.test::should_only_destroy_existing_dom_nodes_on_first_render", purpose = "Verifies compat render() clears container textContent only when container._children is absent.")
        impl.symbol("compat::test::browser::render.test::should_call_the_callback", purpose = "Verifies compat render() invokes its optional callback after commit.")
        impl.symbol("compat::test::browser::hydrate.test::compat_hydrate::should_render_react_style_jsx", purpose = "Verifies compat hydrate() adopts server markup with React prop shims.")
    ]
}

impl.Bind(ref.component("compat_src").operation("create_portal")) {
    code = [
        impl.symbol("portals::createPortal", purpose = "Wraps a VNode and alternate target DOM container into a Portal VNode.")
        impl.symbol("portals::Portal", "compat/src/portals.js", purpose = "Mounts portal children inside ContextProvider while saving and restoring target container._children so independent roots stay intact.")
    ]
    verified_by = [
        impl.symbol("compat::test::browser::portals.test::should_render_into_a_different_root_node", purpose = "Verifies createPortal renders children into an alternate DOM container.")
        impl.symbol("compat::test::browser::portals.test::should_leave_a_working_root_after_the_portal", purpose = "Verifies saving/restoring container._children keeps the target container's own root intact.")
    ]
}

impl.Bind(ref.component("compat_src").operation("pure_compare")) {
    code = [
        impl.symbol("PureComponent::PureComponent", purpose = "Component subclass skipping re-renders when shallowDiffers reports unchanged props and state.")
        impl.symbol("memo::memo", purpose = "Wraps a component with shallowDiffers or a custom comparer, resets changed refs, and marks _forwarded.")
        impl.symbol("util::shallowDiffers", purpose = "Performs shallow key-by-key comparison ignoring __source metadata.")
    ]
}

impl.Bind(ref.invariant("suspense_settles_all_suspenders")) {
    verified_by = [
        impl.symbol("compat::test::browser::suspense.test::should_suspend_when_a_promise_is_thrown", purpose = "Verifies boundary enters fallback until thrown promise settles.")
        impl.symbol("compat::test::browser::suspense.test::should_un_suspend_when_suspender_unmounts", purpose = "Verifies wrapped suspender componentWillUnmount releases pending count so fallback does not hang.")
        impl.symbol("compat::test::browser::suspense.test::should_keep_state_of_siblings_when_suspending", purpose = "Verifies detaching suspended children preserves sibling state across fallback.")
        impl.symbol("compat::test::browser::suspense-list.test::should_make_components_appear_together_if_revealorder_together_and_second_one_resolves_before_others", purpose = "Verifies together revealOrder holds all children until every suspender resolves.")
    ]
}
