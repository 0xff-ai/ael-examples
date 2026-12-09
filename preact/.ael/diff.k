# Reconciler: recursive VNode diffing, keyed child placement, DOM property updates, commit, unmount, and error dispatch.

import ael
import ael.impl
import ael.ref
import ext

ael.Interface("reconciler_internal") {
    title = "Reconciler internal contract"
    mechanism = "api"
    compatibility = "Private contract between src/* and src/diff/**; never exported directly except unmount as __u."
    statement = "Reconciles new and old VNodes against host DOM containers, manages keyed children and props, commits callbacks, and dispatches errors."
}

ael.Component("diff") {
    title = "VNode reconciler"
    runtime = "browser_es_module"
    statement = "Reconciles new VNode trees against prior trees in one recursive synchronous pass, applying minimal DOM mutations, running lifecycles, and routing errors."
    implements = [ref.interface("reconciler_internal")]
    satisfies = [ref.requirement("vdom_rendering"), ref.requirement("hydration_from_server_markup")]
    preserves = [
        ref.invariant("core_addon_independence")
        ref.invariant("json_injection_guard")
        ref.invariant("unchanged_vnode_bailout")
        ref.invariant("keyed_child_identity")
        ref.invariant("hydration_reuses_dom")
        ref.invariant("commit_after_diff")
        ref.invariant("error_boundary_propagation")
    ]
    uses = [
        ael.Use(ref.component("core")) {
            via = [ref.interface("core_internal_runtime")]
            parts = [ref.component("core").state("options_registry"), ref.component("core").state("component_lifecycle")]
            purpose = "Instantiates Component, allocates VNodes via createVNode, finds DOM siblings via getDomSibling, and invokes options hooks."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("hooks")) { per = [ref.decision("options_plugin_extension")], reason = "Reconciler must stay addon-agnostic; hooks observe via options." }
        ael.Forbid(ref.component("compat")) { per = [ref.decision("compat_as_alias_package")], reason = "Reconciler must stay addon-agnostic." }
        ael.Forbid(ref.component("compat_src")) { per = [ref.decision("compat_as_alias_package")], reason = "Reconciler must stay addon-agnostic." }
        ael.Forbid(ref.component("debug")) { per = [ref.decision("options_plugin_extension")], reason = "Debug wraps diff through options." }
        ael.Forbid(ref.component("devtools")) { reason = "DevTools attach through options, never diff imports." }
        ael.Forbid(ref.component("test_utils")) { reason = "Test scheduler helpers stay outside the reconciler." }
        ael.Forbid(ref.component("demo")) { reason = "Demo apps consume Preact, never the reverse." }
        ael.Forbid(ref.component("build_tooling")) { reason = "Reconciler stays independent of Node build and test tooling." }
        ael.Forbid(ref.component("pkg_preact")) { reason = "Circular self-import." }
        ael.Forbid(ref.component("pkg_preact_hooks")) { reason = "Reconciler must stay addon-agnostic." }
        ael.Forbid(ref.component("pkg_preact_compat")) { reason = "Reconciler must stay addon-agnostic." }
        ael.Forbid(ref.component("pkg_preact_debug")) { reason = "Reconciler must stay addon-agnostic." }
        ael.Forbid(ref.component("pkg_preact_devtools")) { reason = "Reconciler must stay addon-agnostic." }
        ael.Forbid(ref.component("pkg_preact_test_utils")) { reason = "Reconciler must stay addon-agnostic." }
        ael.Forbid(ref.component("upstream_react")) { reason = "Preact implements its own reconciler." }
    ]
}

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

ael.State(ref.component("diff"), "mounted_vnode_tree") {
    title = "Mounted VNode forest"
    form = "ir"
    persistence = "memory"
    access = "shared_read"
    concurrency = "single_owner"
    statement = "Mutable VNode tree linked by _parent, _children, _depth, _dom, _nextDom, _component, _hydrating, and _original."
    description = "_dom holds the first DOM node in the subtree; _nextDom is an ephemeral placement cursor for Fragments and components where null means end-of-siblings and undefined means unset."
    preserves = [ref.invariant("keyed_child_identity"), ref.invariant("hydration_reuses_dom")]
}

# ---------------------------------------------------------------------------
# Reconciler operations (using ext.ReconcilerOp)
# ---------------------------------------------------------------------------

ext.ReconcilerOp(ref.component("diff"), "diff_tree") {
    title = "Diff VNode subtree"
    interface = ref.interface("reconciler_internal")
    runs_in_phase = "diff"
    mutates_dom = True
    hydration_safe = True
    reentrant_safe = True
    error_routed_via_options = True
    statement = "Diffs a VNode against its predecessor, running component lifecycles or DOM element reconciliation and queuing commit callbacks."
    calls = [
        ref.component("diff").operation("diff_children")
        ref.component("diff").operation("set_dom_property")
        ref.component("diff").operation("catch_error")
    ]
    reads = [
        ref.component("core").state("options_registry")
        ref.component("diff").state("mounted_vnode_tree")
        ref.component("core").state("component_lifecycle")
    ]
    writes = [
        ref.component("diff").state("mounted_vnode_tree")
        ref.component("core").state("component_lifecycle")
    ]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = [
        "newVNode was produced by createVNode (constructor === undefined) and oldVNode is a prior VNode or EMPTY_OBJ."
        "excessDomChildren is non-null only while hydrating or adopting existing DOM (e.g. replaceNode)."
    ]
    post = [
        "Returns null before touching DOM if newVNode.constructor !== undefined."
        "shouldComponentUpdate === false (without _force) or identical _original reuses _dom and _children and only reorders DOM."
        "componentDidMount and componentDidUpdate are queued onto _renderCallbacks and commitQueue, never called inline."
        "During hydration, newly created elements clear isHydrating for their subtree; controlled value and checked apply after children outside hydration."
    ]
    errors = {
        InjectedVNode = "Rejected immediately by returning null when newVNode.constructor !== undefined."
        ThrownDuringDiff = "Clears newVNode._original, preserves existing DOM and records _hydrating on initial mount/hydrate bailout, then delegates to options._catchError."
    }
    preserves = [
        ref.invariant("json_injection_guard")
        ref.invariant("unchanged_vnode_bailout")
        ref.invariant("hydration_reuses_dom")
        ref.invariant("commit_after_diff")
        ref.invariant("error_boundary_propagation")
    ]
}

ext.ReconcilerOp(ref.component("diff"), "diff_children") {
    title = "Diff keyed children"
    runs_in_phase = "diff"
    mutates_dom = True
    hydration_safe = True
    reentrant_safe = True
    error_routed_via_options = True
    statement = "Normalizes child values, matches old siblings by key and type, diffs each pair, places DOM in order, unmounts leftovers, then applies refs."
    calls = [
        ref.component("diff").operation("diff_tree")
        ref.component("diff").operation("unmount")
        ref.component("diff").operation("apply_ref")
        ref.component("core").operation("create_element")
    ]
    reads = [ref.component("diff").state("mounted_vnode_tree")]
    writes = [ref.component("diff").state("mounted_vnode_tree")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = [
        "renderResult is normalized to an array; oldDom == EMPTY_OBJ signals top-level or element child diff to initialize the DOM cursor."
    ]
    post = [
        "Strings and numbers wrap as text VNodes, arrays wrap as Fragments, booleans/nulls become holes, and reused VNodes are copied before diffing."
        "Unmatched old children and excess DOM nodes are removed before any collected ref changes execute."
        "Fragment-like parents record _nextDom so parent placement resumes after their last DOM child."
    ]
    errors = {
        ChildDiffError = "Propagates through diff_tree and options._catchError; ref and unmount errors isolate per child."
    }
    preserves = [ref.invariant("keyed_child_identity"), ref.invariant("commit_after_diff")]
}

ext.ReconcilerOp(ref.component("diff"), "set_dom_property") {
    title = "Diff DOM properties"
    runs_in_phase = "diff"
    mutates_dom = True
    hydration_safe = True
    reentrant_safe = True
    error_routed_via_options = False
    statement = "Applies changed host properties, attributes, namespaced SVG attributes, styles, and delegated event listeners to a DOM node."
    reads = [ref.component("core").state("options_registry")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    pre = ["Target host DOM node already exists; during hydration only function props (event listeners) are diffed."]
    post = [
        "Each element attaches at most one native listener per event and capture phase (eventProxy/eventProxyCapture), reading the live handler from dom._listeners."
        "Numeric style values append px unless IS_NON_DIMENSIONAL matches; CSS custom properties use style.setProperty."
        "false removes attributes except aria-* attributes, which stringify to 'false'."
        "options.event transforms native events before invoking user handlers."
    ]
    errors = {
        DomSetterError = "Exceptions from custom element setters or read-only DOM properties propagate to enclosing diff_tree error handling."
    }
    preserves = [ref.invariant("hydration_reuses_dom")]
}

ext.ReconcilerOp(ref.component("diff"), "commit_root") {
    title = "Commit root callbacks"
    runs_in_phase = "commit"
    mutates_dom = False
    hydration_safe = True
    reentrant_safe = True
    error_routed_via_options = True
    statement = "Invokes options._commit and then drains each queued component's _renderCallbacks after DOM mutations and refs complete."
    calls = [ref.component("diff").operation("catch_error")]
    reads = [ref.component("core").state("options_registry"), ref.component("core").state("component_lifecycle")]
    writes = [ref.component("core").state("component_lifecycle")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    pre = ["Subtree DOM reconciliation, unmounts, and ref assignments have finished for the current pass."]
    post = [
        "options._commit runs before core invokes remaining component callbacks."
        "Each component's _renderCallbacks array is cleared before invocation so callbacks never fire twice."
    ]
    errors = {
        CallbackError = "Caught per component and routed to options._catchError(e, c._vnode) while remaining queued components continue."
    }
    preserves = [ref.invariant("commit_after_diff"), ref.invariant("error_boundary_propagation")]
}

ext.ReconcilerOp(ref.component("diff"), "unmount") {
    title = "Unmount VNode subtree"
    runs_in_phase = "unmount"
    mutates_dom = True
    hydration_safe = False
    reentrant_safe = True
    error_routed_via_options = True
    statement = "Recursively tears down a VNode subtree: fires options.unmount, nulls owned refs, runs componentWillUnmount, and detaches only the topmost DOM node."
    calls = [ref.component("diff").operation("apply_ref"), ref.component("diff").operation("catch_error")]
    reads = [ref.component("core").state("options_registry"), ref.component("diff").state("mounted_vnode_tree")]
    writes = [ref.component("diff").state("mounted_vnode_tree"), ref.component("core").state("component_lifecycle")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    pre = ["vnode belongs to a mounted tree being replaced or removed; skipRemove is true when an ancestor DOM node will already be detached."]
    post = [
        "options.unmount and componentWillUnmount run before removeNode detaches host DOM."
        "Object refs are cleared only if ref.current still points to this VNode's DOM node."
        "vnode._dom and vnode._nextDom reset to undefined; component base and _parentDom clear to null."
    ]
    errors = {
        UnmountLifecycleError = "componentWillUnmount exceptions route to options._catchError(e, parentVNode) while sibling and child teardown continues."
    }
    preserves = [ref.invariant("commit_after_diff"), ref.invariant("error_boundary_propagation")]
}

ext.ReconcilerOp(ref.component("diff"), "apply_ref") {
    title = "Apply ref assignment"
    runs_in_phase = "commit"
    mutates_dom = False
    hydration_safe = True
    reentrant_safe = True
    error_routed_via_options = True
    statement = "Assigns a DOM node, component instance, or null to a callback or object ref."
    calls = [ref.component("diff").operation("catch_error")]
    reads = [ref.component("core").state("options_registry")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    pre = ["Unmatched siblings have already been unmounted before new refs are attached."]
    post = ["Function refs are called with value; object refs have ref.current updated."]
    errors = {
        RefCallbackError = "Thrown ref callbacks route to options._catchError(e, vnode) instead of aborting sibling ref updates."
    }
    preserves = [ref.invariant("commit_after_diff"), ref.invariant("error_boundary_propagation")]
}

ext.ReconcilerOp(ref.component("diff"), "catch_error") {
    title = "Dispatch error boundary"
    runs_in_phase = "error"
    mutates_dom = False
    hydration_safe = True
    reentrant_safe = True
    error_routed_via_options = True
    statement = "Default options._catchError handler: walks vnode._parent to the nearest eligible error boundary that becomes dirty, else rethrows."
    calls = [ref.component("core").operation("set_state")]
    reads = [ref.component("diff").state("mounted_vnode_tree"), ref.component("core").state("component_lifecycle")]
    writes = [ref.component("core").state("component_lifecycle")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    pre = ["Failing VNode retains _parent links up to its ancestor components."]
    post = [
        "Skips boundaries with _processingException set to avoid infinite recovery loops."
        "Invokes static getDerivedStateFromError and/or componentDidCatch; marks handling boundary with _pendingError and preserves vnode._hydrating."
        "If a boundary handler throws, the new error replaces the original and bubbling continues upward."
    ]
    errors = {
        UnhandledError = "Rethrown to render() or flush_render_queue when no eligible ancestor boundary marks itself dirty."
    }
    preserves = [ref.invariant("error_boundary_propagation")]
}

# ---------------------------------------------------------------------------
# Bindings
# ---------------------------------------------------------------------------

impl.Bind(ref.component("diff")) {
    owns = [impl.glob("src/diff/**", purpose = "Recursive VNode reconciler, keyed child placement, DOM prop/event diffing, commit, unmount, and default error boundary dispatch.")]
    code = [impl.symbol("children::toChildArray", purpose = "Public utility flattening nested children arrays while omitting null, undefined, and booleans.")]
}

impl.Bind(ref.component("diff").state("mounted_vnode_tree")) {
    code = [
        impl.symbol("diff::diff", purpose = "Recursive VNode differ invoking options._diff, _render, and diffed; maintains mounted _dom/_children/_component/_hydrating links, bails out on unchanged _original, and routes diff errors to options._catchError.")
        impl.symbol("children::diffChildren", purpose = "Sets child _parent/_depth links, clears matched oldChildren slots, and records Fragment/component _nextDom cursors.")
        impl.symbol("children::placeChild", purpose = "Consumes and clears ephemeral childVNode._nextDom cursors while positioning DOM nodes.")
    ]
}

impl.Bind(ref.component("diff").operation("diff_tree")) {
    code = [
        impl.symbol("diff::diff", purpose = "Recursive VNode differ invoking options._diff, _render, and diffed; guards constructor !== undefined, bails out on unchanged _original, and preserves DOM/_hydrating on thrown errors before calling options._catchError.")
        impl.symbol("diff::diffElementNodes", purpose = "Reuses matching host DOM nodes during hydration or replaceNode, clears isHydrating on newly created subtrees, diffs props and children, and applies controlled value/checked post-children.")
        impl.symbol("diff::reorderChildren", purpose = "Re-places reused child DOM nodes in order when shouldComponentUpdate === false or identical _original skips re-rendering.")
        impl.symbol("diff::doRender", purpose = "Backing Component.prototype.render adapter invoking function components as this.constructor(props, context).")
    ]
    verified_by = [impl.symbol("test::browser::components.test::should_render_functional_components", purpose = "Verifies functional component rendering through diff() and doRender().")]
}

impl.Bind(ref.component("diff").operation("diff_children")) {
    code = [
        impl.symbol("children::diffChildren", purpose = "Normalizes children, matches siblings by key and type (clearing matched oldChildren slots so leftovers unmount), resets option parent value for IE11 select behavior, unmounts leftovers, and applies refs last.")
        impl.symbol("children::placeChild", purpose = "Moves or appends reconciled DOM nodes in place relative to oldDom while preserving existing sibling order.")
    ]
    verified_by = [impl.symbol("test::browser::fragments.test::should_insert_in_between_fragments", purpose = "Verifies _nextDom cursor tracking inserts nodes accurately between sibling Fragments.")]
}

impl.Bind(ref.component("diff").operation("set_dom_property")) {
    code = [
        impl.symbol("props::diffProps", purpose = "Removes omitted props and updates changed props on host DOM nodes, restricting hydration passes to function props.")
        impl.symbol("props::setProperty", purpose = "Applies host DOM properties, namespaced SVG/XML attributes, styles (with px suffixing), and single-proxy on* event listeners.")
        impl.symbol("props::eventProxy", purpose = "Single bubble-phase DOM listener proxy invoking options.event before dispatching dom._listeners.")
        impl.symbol("props::eventProxyCapture", purpose = "Single capture-phase DOM listener proxy invoking options.event before dispatching dom._listeners.")
    ]
}

impl.Bind(ref.component("diff").operation("commit_root")) {
    code = [impl.symbol("diff::commitRoot", purpose = "Invokes options._commit and drains each queued component's _renderCallbacks after DOM updates and refs complete.")]
}

impl.Bind(ref.component("diff").operation("unmount")) {
    code = [impl.symbol("diff::unmount", purpose = "Invokes options.unmount, nulls matching refs, runs componentWillUnmount, tears down children, and detaches only the topmost DOM node.")]
}

impl.Bind(ref.component("diff").operation("apply_ref")) {
    code = [impl.symbol("diff::applyRef", purpose = "Invokes callback refs or assigns ref.current, routing thrown ref errors to options._catchError.")]
}

impl.Bind(ref.component("diff").operation("catch_error")) {
    code = [impl.symbol("catch-error::_catchError", purpose = "Default options._catchError handler walking vnode._parent to the nearest boundary without _processingException, or rethrowing.")]
    verified_by = [impl.file("test/browser/lifecycles/getDerivedStateFromError.test.js", purpose = "Verifies error boundary bubbling and state recovery via getDerivedStateFromError.")]
}
