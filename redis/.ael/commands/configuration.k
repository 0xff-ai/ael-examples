import ael
import ael.impl
import ael.ref

_server = ref.component("server")
_live = _server.state("settings")

ael.Requirement("configuration") {
    title = "Manage server settings"
    statement = "Operators can change mutable settings on a running instance and explicitly rewrite the main configuration for future starts."
}

ael.State(_server, "settings") {
    title = "Effective server settings"
    statement = "The running server retains effective configuration values and their startup origins, including late-registered module options."
    form = "model"
    description = "A live change and an edit to the startup file have different lifetimes. CONFIG SET alone leaves the file untouched."
}

ael.Operation(_server, "configure") {
    title = "Change live settings"
    statement = "CONFIG SET saves old values and runs all setters before applying changed settings and notifying module listeners."
    reads = [_live]
    writes = [_live]
    errors = {
        setter = "Restore the attempted prefix including the failing setting."
        apply = "Restore all previous values and rerun their apply callbacks. Restoration failures are logged, so inspect live settings and external effects before retrying."
    }
    satisfies = [ref.requirement("configuration")]
}

impl.Bind(_server.operation("configure")) {
    code = [impl.symbol("configSetCommand"), impl.symbol("restoreBackupConfig")]
    verified_by = [impl.file("tests/unit/introspection.tcl", purpose="Checks old values after invalid input and a port bind failure, then opens a new connection on the original port.")]
    unverified = [impl.Gap {reason = "Successful restoration cannot show whether a failure in a rollback callback leaves partially applied external state."}]
}

ael.Config(_server, "config_rewrite_source_aware") {
    title = "Configuration source tracking"
    statement = "The experimental config-rewrite-source-aware option changes how CONFIG REWRITE treats startup overrides and included files."
    values = ["yes", "no"]
    default = "no"
}

ael.Invariant("configuration_origins") {
    title = "Preserve startup overrides"
    category = "consistency"
    statement = "Source-aware CONFIG REWRITE excludes CLI and stdin overrides and writes changed included settings after includes in the main file."
    scope = [_server.operation("rewrite_config")]
    when = [ael.ConfigGate {config = _server.config("config_rewrite_source_aware"), any_of = ["yes"]}]
}

impl.Bind(ref.invariant("configuration_origins")) {
    verified_by = [
        impl.file("tests/unit/introspection.tcl", purpose="Reads the rewritten file after changing a CLI override and restarts to verify include precedence and the untouched include file.")
        impl.file("tests/unit/moduleapi/configrewrite.tcl", purpose="Checks nested loadmodule directives stay in their source files and changed module settings survive restart.")
    ]
    unverified = [impl.Gap {reason = "Sequential file edits do not exercise an include changing between baseline comparison and publication."}]
}

ael.Operation(_server, "rewrite_config") {
    title = "Publish startup settings"
    statement = "CONFIG REWRITE serializes eligible settings into a temporary file and replaces the configured main file by rename."
    description = "By default Redis uses legacy serialization. Source-aware mode rereads the effective file values in load order and skips equivalent settings. Success follows file synchronization, rename and directory synchronization."
    reads = [_live]
    effects = ["io", "blocking"]
    errors = {
        no_path = "A server started without a configuration file has no rewrite target."
        disk = "The live settings remain active. A directory sync error can occur after replacement, so inspect the main file before retrying."
    }
    preserves = [ref.invariant("configuration_origins")]
    satisfies = [ref.requirement("configuration")]
}

impl.Bind(_server.operation("rewrite_config")) {
    code = [impl.symbol("configRewriteCommand"), impl.symbol("rewriteConfig"), impl.symbol("rewriteConfigOverwriteFile")]
    verified_by = [impl.file("tests/unit/introspection.tcl", purpose="Checks default serialization copies CLI and included values and still succeeds after an include disappears.")]
    unverified = [impl.Gap {reason = "Restart tests after a successful rewrite cannot demonstrate how the caller sees a post-rename sync failure."}]
}

ael.Decision("respect_config_sources") {
    title = "Retain configuration source precedence"
    statement = "Source-aware rewrites treat startup overrides separately and compare live values against the current files before writing."
    rationale = "Copying a package-managed loadmodule directive or command-line module into the main file can load it twice and block restart."
    governs = [_server.operation("rewrite_config")]
    motivated_by = [ref.invariant("configuration_origins")]
    rejected_alternatives = {flatten_sources = "Flattening every effective setting loses include precedence and can permanently capture temporary deployment overrides."}
}
