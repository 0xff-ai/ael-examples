# Cross-cutting runtime flows tracing high-risk edits from public entrypoints through reconciliation, commit, and recovery.

import ael
import ael.ref

ael.Flow("initial_mount") {
    title = "Initial root mount"
    mode = "pipeline"
    trigger = ref.component("core").operation("render_root")
    statement = "Wraps the root VNode in a Fragment, diffs against any cached container tree, and synchronously flushes commit callbacks."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    steps = [
        ael.Step(ref.component("core").operation("render_root")) {
            action = "Invoke options._root, read container._children as oldVNode, wrap root in Fragment, and publish container._children."
        }
        ael.Step(ref.component("diff").operation("diff_tree")) {
            action = "Recursively diff components and host DOM elements, placing children, unmounting leftovers, applying refs, and queuing commit callbacks."
            on_error = ref.component("diff").operation("catch_error")
        }
        ael.Step(ref.component("diff").operation("commit_root")) {
            action = "Invoke options._commit (layout effects) then drain each queued component's _renderCallbacks."
            on_error = ref.component("diff").operation("catch_error")
        }
    ]
    satisfies = [ref.requirement("vdom_rendering")]
    preserves = [ref.invariant("json_injection_guard"), ref.invariant("commit_after_diff")]
}

ael.Flow("hydration_mount") {
    title = "Server markup hydration"
    mode = "pipeline"
    trigger = ref.component("core").operation("hydrate_root")
    statement = "Adopts matching server-rendered DOM nodes in place, attaches event listeners, inserts missing subtrees, and commits lifecycles."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    steps = [
        ael.Step(ref.component("core").operation("hydrate_root")) {
            action = "Pass IS_HYDRATE to render_root so existing container.childNodes become reuse candidates."
        }
        ael.Step(ref.component("diff").operation("diff_tree")) {
            action = "Reuse matching DOM nodes without diffing non-function props, attach event proxies, deopt newly created subtrees, and remove excess nodes."
            on_error = ref.component("diff").operation("catch_error")
        }
        ael.Step(ref.component("diff").operation("commit_root")) {
            action = "Flush layout effects and mount callbacks after hydrated DOM and refs are wired."
            on_error = ref.component("diff").operation("catch_error")
        }
    ]
    satisfies = [ref.requirement("hydration_from_server_markup")]
    preserves = [ref.invariant("hydration_reuses_dom"), ref.invariant("commit_after_diff")]
}

ael.Flow("batched_rerender") {
    title = "Batched state rerender"
    mode = "loop"
    trigger = ref.component("core").operation("set_state")
    watches = [ref.component("core").state("rerender_queue")]
    statement = "Coalesces state and forceUpdate requests into one depth-sorted flush and commits callbacks after each component diff."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    steps = [
        ael.Step(ref.component("core").operation("set_state")) {
            action = "Merge update into _nextState (cloning state once per batch) and push optional callback onto _renderCallbacks."
        }
        ael.Step(ref.component("core").operation("enqueue_render")) {
            action = "Mark component _dirty, append once to rerenderQueue, and schedule process() via options.debounceRendering or microtask."
        }
        ael.Step(ref.component("core").operation("flush_render_queue")) {
            action = "Sort dirty components by _vnode._depth and re-render each still-dirty mounted component in place."
        }
        ael.Step(ref.component("diff").operation("diff_tree")) {
            action = "Diff the component's VNode against a shallow copy and repair parent DOM pointers if the first DOM node changed."
            on_error = ref.component("diff").operation("catch_error")
        }
        ael.Step(ref.component("diff").operation("commit_root")) {
            action = "Flush layout effects and render callbacks for the updated subtree."
            on_error = ref.component("diff").operation("catch_error")
        }
    ]
    satisfies = [ref.requirement("vdom_rendering")]
    preserves = [ref.invariant("render_queue_depth_order"), ref.invariant("keyed_child_identity"), ref.invariant("unchanged_vnode_bailout"), ref.invariant("commit_after_diff")]
}

ael.Flow("error_boundary_recovery") {
    title = "Error boundary recovery"
    mode = "recovery"
    trigger = ref.component("diff").operation("catch_error")
    recovers = [ref.component("core").state("component_lifecycle"), ref.component("diff").state("mounted_vnode_tree")]
    statement = "Bubbles a render, commit, ref, or unmount error to the nearest eligible boundary, marks it dirty with error state, and re-renders its fallback."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    steps = [
        ael.Step(ref.component("diff").operation("catch_error")) {
            action = "Walk vnode._parent to the nearest boundary not already processing an exception and invoke getDerivedStateFromError or componentDidCatch."
        }
        ael.Step(ref.component("core").operation("set_state")) {
            action = "Boundary schedules error-state update and records _pendingError and _hydrating bailout state."
        }
        ael.Step(ref.component("core").operation("flush_render_queue")) {
            action = "Re-render the boundary with its recovery UI and clear _processingException once diff succeeds."
        }
    ]
    preserves = [ref.invariant("error_boundary_propagation"), ref.invariant("render_queue_depth_order")]
}

ael.Flow("passive_effect_flush") {
    title = "Passive effect flush"
    mode = "loop"
    trigger = ref.component("hooks").operation("flush_after_paint_effects")
    watches = [ref.component("hooks").state("after_paint_queue")]
    statement = "Drains queued passive effects after browser paint (or before a component's next render), running prior cleanups before new effects."
    effects = { forbids = ["blocking", "io", "unsafe"] }
    steps = [
        ael.Step(ref.component("hooks").operation("flush_after_paint_effects")) {
            action = "For each still-mounted queued component, invoke stored cleanups then replacement effects and clear _pendingEffects."
            on_error = ref.component("diff").operation("catch_error")
        }
    ]
    satisfies = [ref.requirement("hooks_api")]
    preserves = [ref.invariant("effects_after_paint"), ref.invariant("error_boundary_propagation")]
}

ael.Flow("suspense_suspend_resume") {
    title = "Suspense suspend and resume"
    mode = "recovery"
    trigger = ref.component("compat_src").operation("suspend")
    recovers = [ref.component("compat_src").state("suspense_boundary"), ref.component("diff").state("mounted_vnode_tree")]
    statement = "Intercepts a thrown thenable, parks the child subtree behind fallback, and restores it with force-updated suspenders once all promises settle."
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    steps = [
        ael.Step(ref.component("compat_src").operation("suspend")) {
            action = "Track the suspender, wrap its unmount handler, park the child VNode in state._suspended, and show fallback."
        }
        ael.Step(ref.component("compat_src").operation("resolve_suspension")) {
            action = "When the last pending promise settles (and any SuspenseList releases), restore the parked child without _original and clear fallback."
        }
        ael.Step(ref.component("core").operation("set_state")) {
            action = "Queue boundary restoration and forceUpdate on every surviving suspender."
        }
        ael.Step(ref.component("core").operation("flush_render_queue")) {
            action = "Reconcile the restored subtree and commit lifecycles through the standard render queue."
        }
    ]
    satisfies = [ref.requirement("react_ecosystem_compat")]
    preserves = [ref.invariant("suspense_settles_all_suspenders"), ref.invariant("error_boundary_propagation"), ref.invariant("commit_after_diff")]
}
