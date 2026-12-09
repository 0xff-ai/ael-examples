# Core runtime: VNode construction, Component base class, batched render queue, context, and root entrypoints.

import ael
import ael.impl
import ael.ref

ael.Interface("core_internal_runtime") {
    title = "Core internal runtime"
    mechanism = "api"
    compatibility = "Private contract between src/* and src/diff/**; changes must update both directories together."
    statement = "Supplies VNode factories, Component constructors, EMPTY_OBJ/EMPTY_ARR sentinels, getDomSibling, DOM utilities, and options to the reconciler."
}

ael.Component("core") {
    title = "Preact core"
    runtime = "browser_es_module"
    statement = "Constructs VNodes and contexts, owns the Component base class and batched rerender queue, and exposes render, hydrate, and the options plugin registry."
    implements = [
        ref.interface("preact_public_api")
        ref.interface("core_internal_runtime")
        ref.interface("options_hooks")
        ref.interface("mangled_internal_properties")
    ]
    satisfies = [
        ref.requirement("vdom_rendering")
        ref.requirement("hydration_from_server_markup")
        ref.requirement("small_core_bundle")
    ]
    preserves = [
        ref.invariant("core_addon_independence")
        ref.invariant("json_injection_guard")
        ref.invariant("render_queue_depth_order")
        ref.invariant("unchanged_vnode_bailout")
        ref.invariant("hydration_reuses_dom")
        ref.invariant("commit_after_diff")
    ]
    uses = [
        ael.Use(ref.component("diff")) {
            via = [ref.interface("reconciler_internal")]
            purpose = "Delegates tree reconciliation, commit flushing, unmount re-exports, and default error dispatch to src/diff."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("hooks")) { per = [ref.decision("options_plugin_extension")], reason = "Core stays addon-agnostic; hooks attach through options." }
        ael.Forbid(ref.component("compat")) { per = [ref.decision("compat_as_alias_package")], reason = "React compatibility is opt-in via preact/compat." }
        ael.Forbid(ref.component("compat_src")) { per = [ref.decision("compat_as_alias_package")], reason = "React compatibility is opt-in via preact/compat." }
        ael.Forbid(ref.component("debug")) { per = [ref.decision("options_plugin_extension")], reason = "Development checks must stay tree-shakable from production bundles." }
        ael.Forbid(ref.component("devtools")) { reason = "DevTools bridge is opt-in." }
        ael.Forbid(ref.component("test_utils")) { reason = "Test scheduler overrides never ship in core." }
        ael.Forbid(ref.component("demo")) { reason = "Demo apps consume Preact, never the reverse." }
        ael.Forbid(ref.component("build_tooling")) { reason = "Browser runtime stays independent of Node build and test tooling." }
        ael.Forbid(ref.component("pkg_preact")) { reason = "Core importing its own bare specifier creates a circular bundle." }
        ael.Forbid(ref.component("pkg_preact_hooks")) { reason = "Core must not import preact/hooks." }
        ael.Forbid(ref.component("pkg_preact_compat")) { reason = "Core must not import preact/compat." }
        ael.Forbid(ref.component("pkg_preact_debug")) { reason = "Core must not import preact/debug." }
        ael.Forbid(ref.component("pkg_preact_devtools")) { reason = "Core must not import preact/devtools." }
        ael.Forbid(ref.component("pkg_preact_test_utils")) { reason = "Core must not import preact/test-utils." }
        ael.Forbid(ref.component("upstream_react")) { reason = "Preact implements its own VNode and Component runtime." }
    ]
}

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

ael.Config(ref.component("core"), "debounce_rendering") {
    title = "Debounce rendering hook"
    set_at = "dynamic"
    values = ["microtask", "custom"]
    default = "microtask"
    statement = "options.debounceRendering overrides the Promise-microtask (setTimeout fallback) scheduler used to flush dirty components."
}

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

ael.State(ref.component("core"), "options_registry") {
    title = "Options callback registry"
    form = "store"
    persistence = "memory"
    access = "shared_write"
    concurrency = "single_owner"
    statement = "Module-singleton options object holding nullable lifecycle hooks that addons wrap at load time and core invokes during rendering."
    preserves = [ref.invariant("options_hooks_chain")]
}

ael.State(ref.component("core"), "rerender_queue") {
    title = "Dirty component queue"
    form = "stream"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Module-level array of dirty components awaiting depth-sorted flush, guarded by process._rerenderCount."
    phases = ["idle", "scheduled", "flushing"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "scheduled"
            via = [ref.component("core").operation("enqueue_render")]
            condition = "First dirty component is pushed and no flush is active."
        }
        ael.Transition {
            from = "scheduled"
            to = "flushing"
            via = [ref.component("core").operation("flush_render_queue")]
            condition = "Deferred microtask or options.debounceRendering invokes process()."
        }
        ael.Transition {
            from = "flushing"
            to = "scheduled"
            via = [ref.component("core").operation("enqueue_render")]
            condition = "A component becomes dirty during an active flush, queuing another pass."
        }
        ael.Transition {
            from = "flushing"
            to = "idle"
            via = [ref.component("core").operation("flush_render_queue")]
            condition = "All queued depth-sorted batches drain and rerenderQueue is empty."
        }
    ]
    preserves = [ref.invariant("render_queue_depth_order")]
}

ael.State(ref.component("core"), "root_vnode_tree") {
    title = "Root VNode pointer"
    form = "model"
    persistence = "memory"
    access = "shared_write"
    concurrency = "single_owner"
    statement = "Last committed root Fragment VNode stored on each container DOM node's mangled _children expando."
}

ael.State(ref.component("core"), "component_lifecycle") {
    title = "Component instance lifecycle"
    form = "model"
    persistence = "memory"
    access = "shared_write"
    concurrency = "single_owner"
    statement = "Per-instance component bookkeeping (_dirty, _nextState, _renderCallbacks, _vnode, _parentDom, _force, _pendingError, _processingException) driving scheduling and reconciliation."
    phases = ["constructed", "rendering", "mounted", "dirty", "unmounted"]
    transitions = [
        ael.Transition {
            from = "constructed"
            to = "rendering"
            via = [ref.component("diff").operation("diff_tree")]
            condition = "New component instance created with _dirty = true and empty _renderCallbacks."
        }
        ael.Transition {
            from = "rendering"
            to = "mounted"
            via = [ref.component("diff").operation("diff_tree"), ref.component("diff").operation("commit_root")]
            condition = "render() completed, _dirty cleared, children diffed, and commit callbacks drained."
        }
        ael.Transition {
            from = "mounted"
            to = "dirty"
            via = [ref.component("core").operation("set_state"), ref.component("core").operation("enqueue_render")]
            condition = "Non-null setState or forceUpdate on a component with a mounted _vnode."
        }
        ael.Transition {
            from = "dirty"
            to = "rendering"
            via = [ref.component("core").operation("flush_render_queue"), ref.component("diff").operation("diff_tree")]
            condition = "Dequeued during flush_render_queue or re-rendered earlier by an ancestor diff."
        }
        ael.Transition {
            from = "mounted"
            to = "unmounted"
            via = [ref.component("diff").operation("unmount")]
            condition = "componentWillUnmount ran and base/_parentDom were cleared to null."
        }
        ael.Transition {
            from = "dirty"
            to = "unmounted"
            via = [ref.component("diff").operation("unmount")]
            condition = "Component unmounted while queued; the subsequent flush skips it."
        }
    ]
    preserves = [ref.invariant("render_queue_depth_order"), ref.invariant("commit_after_diff")]
}

# ---------------------------------------------------------------------------
# Operations
# ---------------------------------------------------------------------------

ael.Operation(ref.component("core"), "render_root") {
    title = "Render root tree"
    interface = ref.interface("preact_public_api")
    statement = "Wraps a root VNode in a Fragment, diffs it against the container's previous tree, and flushes commit callbacks synchronously."
    calls = [ref.component("diff").operation("diff_tree"), ref.component("diff").operation("commit_root")]
    reads = [ref.component("core").state("root_vnode_tree"), ref.component("core").state("options_registry")]
    writes = [ref.component("core").state("root_vnode_tree")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["parentDom is a DOM Element, Document, or DocumentFragment (validated by preact/debug via options._root)."]
    post = [
        "container._children (or replaceNode._children) holds the new Fragment-wrapped root VNode."
        "All didMount, didUpdate, setState callbacks, and layout effects complete before render() returns."
        "When replaceNode is supplied, diffing reuses existing DOM rooted at replaceNode without removing siblings."
    ]
    errors = {
        UnhandledRenderError = "Rethrown to the caller when no error boundary handles it; host DOM may reflect partial mutations."
    }
    satisfies = [ref.requirement("vdom_rendering")]
    preserves = [ref.invariant("json_injection_guard"), ref.invariant("commit_after_diff")]
}

ael.Operation(ref.component("core"), "hydrate_root") {
    title = "Hydrate root tree"
    interface = ref.interface("preact_public_api")
    statement = "Invokes render() with the IS_HYDRATE sentinel so existing server-rendered children are adopted in place."
    calls = [ref.component("core").operation("render_root")]
    reads = [ref.component("core").state("options_registry")]
    writes = [ref.component("core").state("root_vnode_tree")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["parentDom contains server-rendered markup corresponding to the supplied VNode tree."]
    post = [
        "Existing container children are passed as reuse candidates and container._children records the hydrated root."
        "Non-function props on reused nodes are skipped while event listeners, missing nodes, and text fixes apply."
    ]
    satisfies = [ref.requirement("hydration_from_server_markup")]
    preserves = [ref.invariant("hydration_reuses_dom"), ref.invariant("commit_after_diff")]
}

ael.Operation(ref.component("core"), "create_element") {
    title = "Create VNode element"
    interface = ref.interface("preact_public_api")
    statement = "Normalizes JSX props and varargs children, applies component defaultProps, and returns a guarded VNode."
    reads = [ref.component("core").state("options_registry")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Returned VNode has constructor === undefined, _original === itself, and _nextDom === undefined."
        "Caller props object is not mutated; options.vnode runs once before returning."
    ]
    preserves = [ref.invariant("json_injection_guard")]
}

ael.Operation(ref.component("core"), "clone_element") {
    title = "Clone VNode element"
    interface = ref.interface("preact_public_api")
    statement = "Copies an existing VNode with merged props and optional key, ref, or children overrides."
    calls = [ref.component("core").operation("create_element")]
    reads = [ref.component("core").state("options_registry")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["Source VNode was constructed by createElement or createVNode."]
    post = [
        "Source VNode and its props are not mutated; defaultProps are not re-applied."
        "Clone receives a fresh _original identity so the reconciler always diffs it."
    ]
    preserves = [ref.invariant("json_injection_guard")]
}

ael.Operation(ref.component("core"), "set_state") {
    title = "Update component state"
    interface = ref.interface("preact_public_api")
    statement = "Merges a partial state object or updater result into _nextState and enqueues a batched rerender; forceUpdate bypasses shouldComponentUpdate."
    calls = [ref.component("core").operation("enqueue_render")]
    reads = [ref.component("core").state("component_lifecycle")]
    writes = [ref.component("core").state("component_lifecycle")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    pre = ["Component has been mounted (has a _vnode); before mount, state merges into _nextState without scheduling."]
    post = [
        "State is cloned at most once per batch; updater functions receive a fresh copy so frozen state libraries remain safe."
        "An updater returning null or undefined aborts without scheduling a render."
        "Supplied callbacks are appended to _renderCallbacks and execute during commitRoot."
    ]
    satisfies = [ref.requirement("vdom_rendering")]
    preserves = [ref.invariant("render_queue_depth_order")]
}

ael.Operation(ref.component("core"), "enqueue_render") {
    title = "Enqueue component rerender"
    statement = "Marks a clean component dirty, appends it once to rerenderQueue, and schedules one deferred flush."
    reads = [ref.component("core").state("options_registry"), ref.component("core").state("rerender_queue")]
    writes = [ref.component("core").state("rerender_queue"), ref.component("core").state("component_lifecycle")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Already-dirty components are not pushed a second time."
        "A new flush is scheduled only when the queue was idle or options.debounceRendering changed."
    ]
    preserves = [ref.invariant("render_queue_depth_order")]
}

ael.Operation(ref.component("core"), "flush_render_queue") {
    title = "Flush render queue"
    statement = "Drains rerenderQueue shallowest-first by VNode depth, re-diffing each still-dirty mounted component and repairing ancestor DOM pointers."
    calls = [ref.component("diff").operation("diff_tree"), ref.component("diff").operation("commit_root")]
    reads = [ref.component("core").state("rerender_queue"), ref.component("core").state("component_lifecycle")]
    writes = [ref.component("core").state("rerender_queue"), ref.component("core").state("component_lifecycle")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Updates enqueued during a flush execute in subsequent batches within the same drain loop."
        "When a component's first DOM node changes, updateParentDomPointers refreshes ancestor _dom and base pointers."
        "Unmounted components (_parentDom == null) are skipped without error."
    ]
    preserves = [ref.invariant("render_queue_depth_order"), ref.invariant("commit_after_diff")]
}

ael.Operation(ref.component("core"), "create_context") {
    title = "Create context pair"
    interface = ref.interface("preact_public_api")
    statement = "Creates a Provider and Consumer pair keyed by a unique __cC id; Providers enqueue subscribed consumers on value change."
    calls = [ref.component("core").operation("enqueue_render")]
    reads = [ref.component("core").state("component_lifecycle")]
    writes = [ref.component("core").state("component_lifecycle")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Consumers receive the nearest Provider value or defaultValue when no Provider exists."
        "Provider.sub unsubscribes each consumer automatically inside a wrapped componentWillUnmount."
    ]
}

# ---------------------------------------------------------------------------
# Bindings
# ---------------------------------------------------------------------------

impl.Bind(ref.component("core")) {
    owns = [impl.glob("src/*.js", purpose = "Core runtime modules: VNode/ref factories, Component base class, render queue, context, options singleton, and root entrypoints.")]
    code = [
        impl.symbol("constants::EMPTY_OBJ", purpose = "Identity-compared sentinel doubling as IS_HYDRATE in render() and the compute-oldDom marker in diffChildren().")
        impl.symbol("create-element::Fragment", purpose = "Passthrough component returning props.children for multi-node subtrees and root wrappers.")
        impl.symbol("create-element::createRef", purpose = "Allocates a mutable { current: null } object ref container.")
        impl.symbol("create-element::isValidElement", purpose = "Checks that a value is a non-null VNode with constructor === undefined, matching the JSON-injection guard.")
        impl.symbol("component::Component", purpose = "Base class storing props, context, and lifecycle bookkeeping fields.")
        impl.symbol("component::getDomSibling", purpose = "Walks VNode sibling and parent links to locate the next attached host DOM node.")
        impl.symbol("util::assign", purpose = "Shallow property copy helper avoiding Object.assign for IE11 and bundle size.")
        impl.symbol("util::removeNode", purpose = "Detaches a DOM node via parentNode.removeChild to avoid Element.remove on IE11.")
    ]
}

impl.Bind(ref.component("core").config("debounce_rendering")) {
    code = [
        impl.symbol("component::prevDebounce", purpose = "Tracks the last options.debounceRendering reference so enqueueRender() reschedules whenever callers or test-utils swap it.")
        impl.symbol("component::defer", purpose = "Default Promise microtask scheduler falling back to setTimeout when Promise is unavailable (IE11).")
    ]
}

impl.Bind(ref.component("core").state("options_registry")) {
    code = [impl.file("src/options.js", purpose = "Singleton options object initialized with only _catchError and never reset by core.")]
}

impl.Bind(ref.component("core").state("rerender_queue")) {
    code = [
        impl.symbol("component::enqueueRender", purpose = "Pushes dirty components onto rerenderQueue and schedules a flush on idle-to-scheduled transition or debounceRendering change.")
        impl.symbol("component::process", purpose = "Drains rerenderQueue shallowest-first by _vnode._depth until empty.")
    ]
}

impl.Bind(ref.component("core").state("root_vnode_tree")) {
    code = [impl.symbol("render::render", purpose = "Reads container._children (or replaceNode._children) as the previous tree and replaces it with the new root Fragment before diffing.")]
}

impl.Bind(ref.component("core").state("component_lifecycle")) {
    code = [impl.symbol("component::Component", purpose = "Initializes component instance props and context; reconciler and unmount maintain _dirty, _parentDom, and _renderCallbacks.")]
}

impl.Bind(ref.component("core").operation("render_root")) {
    code = [impl.symbol("render::render", purpose = "Invokes options._root, wraps the root VNode in a Fragment, diffs against prior container._children, and calls commitRoot.")]
    verified_by = [
        impl.symbol("test::browser::replaceNode.test::should_not_remove_siblings_of_replacenode", purpose = "Verifies replaceNode reuses the target node without removing sibling DOM nodes.")
        impl.symbol("test::browser::replaceNode.test::should_unmount_existing_components", purpose = "Verifies replacing a root unmounts previously mounted components.")
    ]
}

impl.Bind(ref.component("core").operation("hydrate_root")) {
    code = [impl.symbol("render::hydrate", purpose = "Calls render() with the IS_HYDRATE (EMPTY_OBJ) sentinel to adopt existing server-rendered DOM children.")]
    verified_by = [impl.symbol("test::browser::hydrate.test::should_reuse_existing_dom", purpose = "Verifies hydrate() reuses existing matching DOM elements.")]
}

impl.Bind(ref.component("core").operation("create_element")) {
    code = [
        impl.symbol("create-element::createElement", purpose = "Normalizes props, varargs children, and defaultProps before delegating to createVNode.")
        impl.symbol("create-element::createVNode", purpose = "Constructs a VNode with constructor: undefined (blocking plain JSON objects), self-referential _original, and invokes options.vnode.")
    ]
    verified_by = [impl.symbol("test::shared::createElement.test::should_preserve_raw_props", purpose = "Verifies createElement does not mutate the caller's props object.")]
}

impl.Bind(ref.component("core").operation("clone_element")) {
    code = [impl.symbol("clone-element::cloneElement", purpose = "Clones a VNode with merged props and optional key, ref, or children overrides, assigning a fresh _original.")]
}

impl.Bind(ref.component("core").operation("set_state")) {
    code = [
        impl.symbol("component::Component", purpose = "Prototype owner for setState and forceUpdate on class and functional backing instances.")
        impl.file("src/component.js", purpose = "Defines Component.prototype.setState and forceUpdate, merging _nextState, queuing callbacks, and calling enqueueRender.")
    ]
    verified_by = [
        impl.symbol("test::browser::components.test::should_accurately_call_nested_setstate_callbacks", purpose = "Verifies nested setState callbacks fire after their corresponding commits.")
        impl.symbol("test::browser::components.test::setstate_callbacks_should_have_latest_state_even_when_called_in_render", purpose = "Verifies setState callbacks observe latest merged state even when queued during render.")
        impl.symbol("test::browser::components.test::forceupdate::should_not_error_if_called_on_an_unmounted_component", purpose = "Verifies forceUpdate on an unmounted component is a safe no-op.")
        impl.symbol("test::browser::lifecycles::lifecycle.test::should_abort_if_updater_function_returns_null", purpose = "Verifies a setState updater returning null aborts without scheduling a rerender.")
    ]
}

impl.Bind(ref.component("core").operation("enqueue_render")) {
    code = [impl.symbol("component::enqueueRender", purpose = "Marks a clean component dirty, appends it once to rerenderQueue, and schedules process() when idle or debounceRendering changed.")]
}

impl.Bind(ref.component("core").operation("flush_render_queue")) {
    code = [
        impl.symbol("component::process", purpose = "Sorts rerenderQueue by _vnode._depth and drains batched component updates.")
        impl.symbol("component::renderComponent", purpose = "Re-diffs one still-dirty component in place, skipping instances whose _parentDom is null (unmounted while queued).")
        impl.symbol("component::updateParentDomPointers", purpose = "Walks ancestor VNodes to refresh _dom and component.base whenever a component's first DOM node changes.")
    ]
    verified_by = [impl.symbol("test::browser::components.test::should_update_parent_c_base_to_null_if_last_child_becomes_null", purpose = "Verifies updateParentDomPointers clears parent component base when its last child renders null.")]
}

impl.Bind(ref.component("core").operation("create_context")) {
    code = [impl.symbol("create-context::createContext", purpose = "Creates a Provider/Consumer pair keyed by a unique __cC id, subscribing consumers and unsubscribing them on unmount.")]
    verified_by = [
        impl.symbol("test::browser::createContext.test::class_contexttype::should_use_the_value_of_the_nearest_provider", purpose = "Verifies class contextType resolves the nearest enclosing Provider value.")
        impl.symbol("hooks::test::browser::useContext.test::should_not_rerender_consumers_that_have_been_unmounted", purpose = "Verifies Provider unsubscribes unmounted consumers so they are not re-rendered.")
    ]
}
