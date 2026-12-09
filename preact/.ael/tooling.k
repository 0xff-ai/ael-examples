# Build, packaging, and test-runner tooling plus the manual browser demo application.

import ael
import ael.impl
import ael.ref

ael.Component("build_tooling") {
    title = "Build and test tooling"
    runtime = "node_build_tooling"
    statement = "Wires Babel preset-env, the shared mangle.json rename table, Karma package aliases, PR bundle size reporting, jscodeshift codemods, and Node 13 .mjs export staging."
    consumes = [ref.interface("mangled_internal_properties")]
    forbids = [
        ael.Forbid(ref.component("core")) { reason = "Build and test tooling must not import browser runtime source." }
        ael.Forbid(ref.component("diff")) { reason = "Build and test tooling must not import browser runtime source." }
        ael.Forbid(ref.component("hooks")) { reason = "Build tooling stays independent of runtime addons." }
        ael.Forbid(ref.component("compat")) { reason = "Build tooling stays independent of runtime addons." }
        ael.Forbid(ref.component("compat_src")) { reason = "Build tooling stays independent of runtime addons." }
        ael.Forbid(ref.component("debug")) { reason = "Build tooling stays independent of runtime addons." }
        ael.Forbid(ref.component("devtools")) { reason = "Build tooling stays independent of runtime addons." }
        ael.Forbid(ref.component("test_utils")) { reason = "Build tooling stays independent of test-utils." }
    ]
}

ael.Config(ref.component("build_tooling"), "minify") {
    title = "Minified karma test mode"
    set_at = "compile"
    values = ["false", "true"]
    default = "false"
    statement = "When MINIFY=true, Karma aliases preact and preact/* to built mangled dist bundles instead of raw source."
}

ael.Operation(ref.component("build_tooling"), "stage_esm_exports") {
    title = "Stage Node ESM exports"
    statement = "Copies each built *.module.js bundle to the .mjs paths declared in package.json exports."
    effects = ["blocking", "io"]
    pre = ["Microbundle has produced dist/*.module.js for core and all five subpackages."]
    post = ["Writes .mjs copies for core, compat, debug, devtools, hooks, and test-utils (preserving the testUtils basename)."]
    errors = {
        MissingBuildArtifact = "Synchronous fs.copyFileSync throws if any expected .module.js input is missing."
    }
}

ael.Component("demo") {
    title = "Interactive browser demo"
    runtime = "webpack_dev_app"
    statement = "Manual browser demo application exercising core, hooks, compat Suspense/portals, debug, and DevTools via Webpack package aliases."
    uses = [
        ael.Use(ref.component("pkg_preact")) { purpose = "Mounts demo components through the preact specifier." }
        ael.Use(ref.component("pkg_preact_hooks")) { purpose = "Demonstrates hook demos through preact/hooks." }
        ael.Use(ref.component("upstream_react")) { purpose = "Exercises React ecosystem demos aliased to preact/compat." }
    ]
    forbids = [
        ael.Forbid(ref.component("core")) { reason = "Demo consumes Preact through package specifiers rather than relative src/ imports." }
        ael.Forbid(ref.component("diff")) { reason = "Demo consumes Preact through package specifiers rather than relative src/diff/ imports." }
        ael.Forbid(ref.component("test_utils")) { reason = "Manual browser demos do not depend on test-utils." }
        ael.Forbid(ref.component("pkg_preact_test_utils")) { reason = "Manual browser demos do not import preact/test-utils." }
    ]
}

impl.Bind(ref.component("build_tooling")) {
    owns = [
        impl.glob("config/**", purpose = "Node 13 .mjs export staging script and jscodeshift build codemods.")
        impl.glob("*.config.js", purpose = "Root Babel transpilation/mangling and PR bundle size reporting configs.")
        impl.glob("karma.conf.js", purpose = "Karma browser test runner configuration and package alias wiring.")
    ]
    code = [
        impl.file("babel.config.js", purpose = "Configures Babel preset-env for IE11/last-2-versions and applies mangle.json during source-mode tests.")
        impl.file("karma.conf.js", purpose = "Wires Karma test bundles and preact/* aliases for source and minified test runs.")
        impl.file("sizereport.config.js", purpose = "Tracks dist bundle sizes for core, compat, debug, and hooks on every PR as a review-time budget commitment.")
    ]
}

impl.Bind(ref.component("build_tooling").config("minify")) {
    code = [impl.file("karma.conf.js", purpose = "Switches preact and preact/* aliases to mangled dist bundles when MINIFY=true, verifying end-to-end mangle.json agreement across packages.")]
}

impl.Bind(ref.component("build_tooling").operation("stage_esm_exports")) {
    code = [impl.file("config/node-13-exports.js", purpose = "Copies dist/*.module.js bundles to .mjs paths for core and each subpackage; must be updated alongside package.json exports when adding a subpackage.")]
}

impl.Bind(ref.component("demo")) {
    owns = [impl.glob("demo/**", purpose = "Manual interactive browser demo application exercising core, hooks, compat, debug, and DevTools.")]
    code = [
        impl.file("demo/index.js", purpose = "Demo app entrypoint mounting core, hooks, and compat showcase views.")
        impl.file("demo/webpack.config.js", purpose = "Aliases preact, preact/*, react, and react-dom to local workspace source for live demo runs.")
    ]
}
