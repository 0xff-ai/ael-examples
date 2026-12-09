# Deterministic test utilities: act() and setupRerender()/teardown() scheduler overrides.

import ael
import ael.impl
import ael.ref

ael.Component("test_utils") {
    title = "Test utilities addon"
    runtime = "browser_es_module"
    statement = "Captures options.debounceRendering and options.requestAnimationFrame so tests can synchronously flush queued renders and passive effects."
    implements = [ref.interface("options_hooks")]
    consumes = [ref.interface("options_hooks")]
    satisfies = [ref.requirement("deterministic_test_flush")]
    preserves = [ref.invariant("act_restores_schedulers"), ref.invariant("options_hooks_chain")]
    uses = [
        ael.Use(ref.component("pkg_preact")) { purpose = "Swaps options.debounceRendering and options.requestAnimationFrame to capture flush callbacks." }
    ]
    forbids = [
        ael.Forbid(ref.component("core")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Addons import core only via the bare preact specifier." }
        ael.Forbid(ref.component("diff")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Test utils intercept scheduling via options, never src/diff." }
        ael.Forbid(ref.component("hooks")) { reason = "Passive effects drain through options.requestAnimationFrame without importing hooks." }
        ael.Forbid(ref.component("compat")) { reason = "compat/test-utils re-exports test-utils, never the reverse." }
        ael.Forbid(ref.component("compat_src")) { reason = "Test utils stay independent of compat." }
        ael.Forbid(ref.component("debug")) { reason = "Test utils stay independent of debug." }
        ael.Forbid(ref.component("devtools")) { reason = "Test utils stay independent of devtools." }
        ael.Forbid(ref.component("demo")) { reason = "Demo apps never become a test-utils dependency." }
        ael.Forbid(ref.component("pkg_preact_hooks")) { reason = "Effects flush via options.requestAnimationFrame." }
        ael.Forbid(ref.component("pkg_preact_compat")) { reason = "compat re-exports test-utils, not the reverse." }
        ael.Forbid(ref.component("pkg_preact_debug")) { reason = "Test helpers stay independent of debug." }
    ]
}

ael.Invariant("act_restores_schedulers") {
    title = "Act restores schedulers"
    category = "consistency"
    statement = "Nested act() calls flush renders and effects only when the outermost call finishes, and always restore options.requestAnimationFrame and options.debounceRendering."
    scope = [ref.component("test_utils")]
}

ael.State(ref.component("test_utils"), "act_scope") {
    title = "Active test flush scope"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Module-level actDepth counter plus captured rerender drain (__test__drainQueue) and requestAnimationFrame effect callback."
    phases = ["idle", "active", "flushing"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "active"
            via = [ref.component("test_utils").operation("act"), ref.component("test_utils").operation("setup_rerender")]
            condition = "Outermost act() increments actDepth to 1 or setupRerender() installs scheduler captures."
        }
        ael.Transition {
            from = "active"
            to = "flushing"
            via = [ref.component("test_utils").operation("act"), ref.component("test_utils").operation("teardown")]
            condition = "Outermost act callback settles or teardown() begins draining queued renders and effects."
        }
        ael.Transition {
            from = "flushing"
            to = "idle"
            via = [ref.component("test_utils").operation("act"), ref.component("test_utils").operation("teardown")]
            condition = "Captured queues empty, previous debounceRendering and requestAnimationFrame restore, and actDepth returns to 0."
        }
    ]
    preserves = [ref.invariant("act_restores_schedulers")]
}

ael.Operation(ref.component("test_utils"), "act") {
    title = "Run deterministic act scope"
    statement = "Executes a sync or async test callback, drains all queued renders and passive effects at the outermost call, and restores scheduler options."
    calls = [ref.component("test_utils").operation("setup_rerender"), ref.component("test_utils").operation("teardown")]
    reads = [ref.component("test_utils").state("act_scope")]
    writes = [ref.component("test_utils").state("act_scope")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    pre = ["Callback returns a Promise for async updates so the outermost act() awaits completion before draining."]
    post = [
        "Nested act() calls only run cb() and decrement actDepth without flushing early."
        "Synchronous callbacks finish flushing before act() returns its resolved Promise."
        "Outermost finish() alternates rerender and effect drains until no flush callbacks remain, then restores options.requestAnimationFrame and debounceRendering."
    ]
    errors = {
        CallbackError = "Original callback error is preserved and rethrown after finish() restores scheduler options."
        DrainError = "Thrown drain errors are recorded and options.requestAnimationFrame is still restored."
    }
    preserves = [ref.invariant("act_restores_schedulers"), ref.invariant("options_hooks_chain")]
}

ael.Operation(ref.component("test_utils"), "setup_rerender") {
    title = "Capture render queue drain"
    statement = "Overrides options.debounceRendering to capture pending render flushes and returns a synchronous trigger."
    writes = [ref.component("test_utils").state("act_scope")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    pre = ["Paired with teardown() on the same Preact options singleton."]
    post = [
        "Saves prior options.debounceRendering into options.__test__previousDebounce."
        "Captures the next scheduled render drain into options.__test__drainQueue and returns a synchronous trigger."
    ]
    preserves = [ref.invariant("act_restores_schedulers")]
}

ael.Operation(ref.component("test_utils"), "teardown") {
    title = "Restore debounce scheduler"
    statement = "Drains any remaining captured render queue and restores the saved options.debounceRendering callback."
    reads = [ref.component("test_utils").state("act_scope")]
    writes = [ref.component("test_utils").state("act_scope")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Flushes any remaining options.__test__drainQueue before deleting it."
        "Restores options.debounceRendering to the saved callback or undefined."
    ]
    preserves = [ref.invariant("act_restores_schedulers")]
}

impl.Bind(ref.component("test_utils")) {
    owns = [impl.glob("test-utils/**", purpose = "Deterministic test scheduler addon (act, setupRerender, teardown) and test suite.")]
}

impl.Bind(ref.component("test_utils").state("act_scope")) {
    code = [impl.symbol("src::act", "test-utils/src/index.js", purpose = "Maintains actDepth nesting counter and captured requestAnimationFrame/debounceRendering drain callbacks.")]
}

impl.Bind(ref.component("test_utils").operation("act")) {
    code = [impl.symbol("src::act", "test-utils/src/index.js", purpose = "Swaps options.requestAnimationFrame and debounceRendering to capture passive effects and renders; finish() drains pending work and restores prior hooks even when the callback throws or rejects.")]
    verified_by = [impl.symbol("test-utils::test::shared::act.test::should_await_thenable_result_of_callback_before_flushing", purpose = "Verifies async act() awaits returned promises before draining queued renders and effects.")]
}

impl.Bind(ref.component("test_utils").operation("setup_rerender")) {
    code = [impl.symbol("src::setupRerender", "test-utils/src/index.js", purpose = "Saves prior options.debounceRendering and swaps in a capture hook returning a synchronous queue drain trigger.")]
}

impl.Bind(ref.component("test_utils").operation("teardown")) {
    code = [impl.symbol("src::teardown", "test-utils/src/index.js", purpose = "Drains any remaining captured render queue and restores the saved options.debounceRendering callback.")]
    verified_by = [impl.symbol("test-utils::test::shared::rerender.test::setuprerender_teardown::teardown_should_flush_the_queue", purpose = "Verifies teardown() flushes remaining queued renders before restoring options.")]
}

impl.Bind(ref.invariant("act_restores_schedulers")) {
    verified_by = [
        impl.symbol("test-utils::test::shared::act.test::should_reset_options_after_act_finishes", purpose = "Verifies act() restores options.debounceRendering and options.requestAnimationFrame upon completion.")
        impl.symbol("test-utils::test::shared::act.test::should_only_flush_updates_when_outer_act_call_returns", purpose = "Verifies nested act() calls defer flushing until the outermost call settles.")
        impl.symbol("test-utils::test::shared::rerender.test::setuprerender_teardown::should_restore_previous_debounce", purpose = "Verifies teardown() restores the previously installed options.debounceRendering callback.")
    ]
}
