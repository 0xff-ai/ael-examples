# Preact DevTools browser extension bridge.

import ael
import ael.impl
import ael.ref

ael.Interface("devtools_bridge") {
    title = "DevTools extension bridge"
    mechanism = "plugin"
    compatibility = "Passes the literal core version string ('10.4.8') to window.__PREACT_DEVTOOLS__.attachPreact; bumped on package releases."
    statement = "Hands the live options object, Fragment, and Component constructors to the browser DevTools extension global when present."
}

ael.Component("devtools") {
    title = "DevTools bridge"
    runtime = "browser_es_module"
    statement = "Attaches Preact's live options object, Fragment, and Component to window.__PREACT_DEVTOOLS__ when running in a browser with the extension installed."
    implements = [ref.interface("devtools_bridge")]
    consumes = [ref.interface("options_hooks"), ref.interface("preact_public_api")]
    satisfies = [ref.requirement("developer_diagnostics")]
    uses = [
        ael.Use(ref.component("pkg_preact")) { purpose = "Imports options, Fragment, and Component to pass to the extension." }
    ]
    forbids = [
        ael.Forbid(ref.component("core")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Addons import core only via the bare preact specifier." }
        ael.Forbid(ref.component("diff")) { per = [ref.constraint("addons_peer_on_single_preact")], reason = "Bridge observes diff through options, never internal imports." }
        ael.Forbid(ref.component("hooks")) { reason = "Extension inspects hooks via options._hook and useDebugValue." }
        ael.Forbid(ref.component("compat")) { reason = "Bridge stays addon-agnostic." }
        ael.Forbid(ref.component("compat_src")) { reason = "Bridge stays addon-agnostic." }
        ael.Forbid(ref.component("debug")) { reason = "debug imports devtools, never the reverse." }
        ael.Forbid(ref.component("test_utils")) { reason = "Test helpers never ship in devtools." }
        ael.Forbid(ref.component("demo")) { reason = "Demo apps load devtools, never the reverse." }
        ael.Forbid(ref.component("pkg_preact_hooks")) { reason = "Bridge stays independent of preact/hooks." }
        ael.Forbid(ref.component("pkg_preact_compat")) { reason = "Bridge stays independent of preact/compat." }
        ael.Forbid(ref.component("pkg_preact_debug")) { reason = "debug depends on devtools, not the reverse." }
        ael.Forbid(ref.component("pkg_preact_test_utils")) { reason = "Bridge stays independent of preact/test-utils." }
    ]
}

ael.Operation(ref.component("devtools"), "attach_devtools") {
    title = "Attach DevTools extension"
    interface = ref.interface("devtools_bridge")
    statement = "Calls window.__PREACT_DEVTOOLS__.attachPreact('10.4.8', options, { Fragment, Component }) on import when the extension global exists."
    effects = { forbids = ["blocking", "io", "unsafe"] }
    post = [
        "No-op outside browsers (undefined window) or when window.__PREACT_DEVTOOLS__ is absent."
        "Passes the live options reference so addons loaded later remain visible to the extension."
    ]
}

impl.Bind(ref.component("devtools")) {
    owns = [impl.glob("devtools/**", purpose = "Browser DevTools extension bridge addon and package metadata.")]
    code = [impl.file("devtools/src/index.js", purpose = "Side-effect entrypoint invoking initDevTools() on module import.")]
}

impl.Bind(ref.component("devtools").operation("attach_devtools")) {
    code = [impl.symbol("devtools::initDevTools", purpose = "Passes literal version string, live options object, Fragment, and Component to window.__PREACT_DEVTOOLS__.attachPreact when present.")]
    verified_by = [impl.symbol("debug::test::browser::debug.test::should_initialize_devtools", purpose = "Verifies DevTools bridge attaches Preact to window.__PREACT_DEVTOOLS__.")]
}
