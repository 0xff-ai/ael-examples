# Development diagnostics addon: runtime input checks, owner stacks, propTypes warnings, and auto-attached DevTools.

import ael
import ael.impl
import ael.ref
import ext

ael.Component("debug") {
    title = "Debug diagnostics addon"
    runtime = "browser_es_module"
    statement = "Development addon that installs options hooks and Component.prototype wrappers to validate render targets, VNodes, refs, event handlers, table nesting, keys, hooks, and propTypes, and auto-loads DevTools."
    implements = [ref.interface("options_hooks")]
    consumes = [ref.interface("options_hooks"), ref.interface("mangled_internal_properties")]
    satisfies = [ref.requirement("developer_diagnostics")]
    preserves = [ref.invariant("options_hooks_chain"), ref.invariant("warnings_log_once")]
    uses = [
        ael.Use(ref.component("pkg_preact")) { purpose = "Wraps options hooks and Component.prototype.setState/forceUpdate." }
        ael.Use(ref.component("pkg_preact_devtools")) { purpose = "Side-effect import attaching the browser DevTools bridge." }
    ]
    forbids = [
        ael.Forbid(ref.component("core")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Addons import core only via the bare preact specifier." }
        ael.Forbid(ref.component("diff")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Debug observes diff through options, never internal imports." }
        ael.Forbid(ref.component("hooks")) { reason = "Debug inspects hooks through options._hook and component.__hooks so it works without importing hooks." }
        ael.Forbid(ref.component("compat")) { reason = "Debug detects compat via $$typeof and _forwarded flags without importing compat." }
        ael.Forbid(ref.component("compat_src")) { reason = "Debug detects compat via runtime markers without importing compat." }
        ael.Forbid(ref.component("devtools")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "DevTools loads through the preact/devtools specifier, not relative paths." }
        ael.Forbid(ref.component("test_utils")) { reason = "Test helpers never ship in debug." }
        ael.Forbid(ref.component("demo")) { reason = "Demo apps consume debug, never the reverse." }
        ael.Forbid(ref.component("pkg_preact_hooks")) { reason = "Debug stays independent of preact/hooks." }
        ael.Forbid(ref.component("pkg_preact_compat")) { reason = "Debug stays independent of preact/compat." }
        ael.Forbid(ref.component("pkg_preact_test_utils")) { reason = "Debug stays independent of preact/test-utils." }
    ]
}

# ---------------------------------------------------------------------------
# Invariant and States
# ---------------------------------------------------------------------------

ael.Invariant("warnings_log_once") {
    title = "Deduplicated dev warnings"
    category = "consistency"
    statement = "PropTypes failures and deprecated VNode property accesses are cached by message so each distinct warning logs once until reset."
    scope = [ref.component("debug")]
}

ael.State(ref.component("debug"), "component_stacks") {
    title = "Owner and render stacks"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Module-level ownerStack and renderStack tracking the rendering component so diagnostics include JSX owner traces and source locations."
}

ael.State(ref.component("debug"), "prop_warning_registry") {
    title = "Logged prop warning cache"
    form = "cache"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    invalidation = "Cleared explicitly by resetPropWarnings() or on module reload."
    statement = "Message-keyed map of already-logged PropTypes failure strings."
    preserves = [ref.invariant("warnings_log_once")]
}

# ---------------------------------------------------------------------------
# Operations (using ext.OptionsHook)
# ---------------------------------------------------------------------------

ext.OptionsHook(ref.component("debug"), "init_debug") {
    title = "Install debug validation hooks"
    interface = ref.interface("options_hooks")
    hook_phase = "diff"
    additional_phases = ["root", "vnode", "diffed", "hook", "catch_error"]
    chains_prior_hook = True
    install_timing = "explicit_init"
    statement = "Installs validation wrappers on options hooks (chaining all predecessors) and wraps Component.prototype.setState/forceUpdate to warn on invalid lifecycle calls."
    calls = [
        ref.component("debug").operation("setup_component_stack")
        ref.component("debug").operation("check_prop_types")
    ]
    reads = [ref.component("debug").state("component_stacks")]
    writes = [ref.component("debug").state("component_stacks")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "options._root throws on missing or non-Element/Document/DocumentFragment render containers."
        "options._diff throws on undefined/object/array VNode types, non-function on* handlers, and invalid refs (allowing compat string refs via $$typeof)."
        "options._hook throws when hooks run outside an active render."
        "options._catchError converts an uncaught thrown thenable with no Suspense ancestor into a Missing Suspense Error."
        "options.diffed throws on plain-object rendered children and warns on duplicate keys or useMemo/useCallback without deps."
    ]
    errors = {
        InvalidUsage = "Thrown synchronously from the validating options hook so normal error boundaries or callers observe the failure immediately."
    }
    preserves = [ref.invariant("options_hooks_chain"), ref.invariant("warnings_log_once")]
}

ext.OptionsHook(ref.component("debug"), "setup_component_stack") {
    title = "Track component owner stack"
    interface = ref.interface("options_hooks")
    hook_phase = "vnode"
    additional_phases = ["root", "diff", "render", "diffed"]
    chains_prior_hook = True
    install_timing = "explicit_init"
    statement = "Wraps root, vnode, diff, render, and diffed hooks to maintain ownerStack and renderStack for diagnostic messages."
    reads = [ref.component("debug").state("component_stacks")]
    writes = [ref.component("debug").state("component_stacks")]
    effects = { has = ["allocates"], forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Resets ownerStack on options._root and records vnode._owner in options.vnode."
        "Pushes and pops render/owner frames symmetrically across _diff, _render, and diffed."
    ]
    preserves = [ref.invariant("options_hooks_chain")]
}

ael.Operation(ref.component("debug"), "check_prop_types") {
    title = "Validate component PropTypes"
    statement = "Runs a component's static propTypes validators during options._diff, deduplicating and logging each failure message once."
    reads = [ref.component("debug").state("prop_warning_registry")]
    writes = [ref.component("debug").state("prop_warning_registry")]
    effects = { forbids = ["blocking", "io", "unsafe"] }
    post = [
        "Exceptions thrown by custom propType validators are caught and logged as failures rather than aborting render."
        "ref is stripped from checked props on _forwarded components before validation."
        "resetPropWarnings() replaces the cache so subsequent runs log warnings again."
    ]
    preserves = [ref.invariant("warnings_log_once")]
}

# ---------------------------------------------------------------------------
# Decision
# ---------------------------------------------------------------------------

ael.Decision("debug_auto_install") {
    title = "Auto-install debug on import"
    statement = "Importing preact/debug immediately calls initDebug() and imports preact/devtools as a module side effect."
    rationale = "Matches the single-line `import 'preact/debug'` workflow so diagnostics are active before the application's first render."
    governs = [ref.component("debug"), ref.component("debug").operation("init_debug")]
    motivated_by = [ref.requirement("developer_diagnostics")]
    assumes = [ref.assumption("addons_initialize_before_render")]
    rejected_alternatives = {
        explicit_init_call = "Requiring users to remember an init call misses early renders and breaks ecosystem expectations."
        compile_time_checks_only = "Static checks cannot validate dynamic runtime VNodes, table nesting, or hook call contexts."
    }
}

# ---------------------------------------------------------------------------
# Bindings
# ---------------------------------------------------------------------------

impl.Bind(ref.component("debug")) {
    owns = [impl.glob("debug/**", purpose = "Development diagnostics addon: runtime VNode/hook/PropTypes validators, owner stacks, and debug test suite.")]
    code = [
        impl.file("debug/src/index.js", purpose = "Side-effect entrypoint invoking initDebug() and importing preact/devtools on module load.")
        impl.symbol("debug::isWeakMapSupported", purpose = "Feature-detects WeakMap to avoid crashing on IE11 and legacy runtimes without WeakMap.")
        impl.symbol("debug::serializeVNode", purpose = "Formats a VNode into JSX-like markup for developer error and warning messages.")
        impl.symbol("component-stack::getDisplayName", purpose = "Resolves human-readable component or tag names for diagnostic stacks.")
        impl.symbol("component-stack::getCurrentVNode", purpose = "Returns the top VNode on renderStack for active lifecycle warnings.")
        impl.symbol("debug::src::util::assign", purpose = "Shallow property copy helper avoiding Object.assign in debug diagnostics.")
    ]
}

impl.Bind(ref.component("debug").state("component_stacks")) {
    code = [
        impl.symbol("component-stack::setupComponentStack", purpose = "Clears ownerStack on options._root, stamps vnode._owner in options.vnode, and pushes/pops stack frames across _diff, _render, and diffed.")
        impl.symbol("component-stack::getOwnerStack", purpose = "Walks vnode._owner and renderStack to format JSX owner traces.")
    ]
}

impl.Bind(ref.component("debug").state("prop_warning_registry")) {
    code = [impl.symbol("check-props::checkPropTypes", purpose = "Caches logged PropTypes failure messages in loggedTypeFailures so each distinct warning prints once.")]
}

impl.Bind(ref.component("debug").operation("init_debug")) {
    code = [
        impl.symbol("debug::initDebug", purpose = "Installs chained options validation hooks (_root, vnode, _diff, diffed, _hook, _catchError) and reads component.__hooks._list to warn on missing useMemo/useCallback deps.")
        impl.symbol("debug::setState", "debug/src/debug.js", purpose = "Wraps Component.prototype.setState to warn when called in a constructor or on an unmounted component.")
        impl.symbol("debug::forceUpdate", "debug/src/debug.js", purpose = "Wraps Component.prototype.forceUpdate to warn when called in a constructor or on an unmounted component.")
    ]
    verified_by = [
        impl.symbol("debug::test::browser::debug-hooks.test::should_throw_an_error_when_invoked_inside_an_effect_callback", purpose = "Verifies options._hook throws when a hook is called outside an active render.")
        impl.symbol("debug::test::browser::debug.test::should_print_an_error_on_rendering_on_invalid_parent", purpose = "Verifies options._root rejects missing or invalid DOM render targets.")
    ]
}

impl.Bind(ref.component("debug").operation("setup_component_stack")) {
    code = [
        impl.symbol("component-stack::setupComponentStack", purpose = "Wraps options._root, vnode, _diff, _render, and diffed to keep ownerStack and renderStack balanced.")
        impl.symbol("component-stack::getOwnerStack", purpose = "Renders formatted component owner stack traces including JSX source locations.")
    ]
}

impl.Bind(ref.component("debug").operation("check_prop_types")) {
    code = [
        impl.symbol("check-props::checkPropTypes", purpose = "Executes component propTypes validators, strips ref on _forwarded components, and deduplicates logged failures.")
        impl.symbol("check-props::resetPropWarnings", purpose = "Clears loggedTypeFailures so subsequent checks emit PropTypes warnings again.")
    ]
}

impl.Bind(ref.invariant("warnings_log_once")) {
    verified_by = [impl.symbol("debug::test::browser::debug.test::should_only_log_a_given_prop_type_error_once", purpose = "Verifies repeated PropTypes failures with identical messages log only once.")]
}
