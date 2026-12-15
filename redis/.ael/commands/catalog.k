import ael
import ael.impl
import ael.ref

_server = ref.component("server")
_db = ref.component("keyspace")
_host = ref.component("modules")
_catalog = _server.state("catalog")

ael.Requirement("command_discovery") {
    title = "Discover available commands"
    statement = "Client authors can query the running server for command capabilities, argument descriptions and the keys a request accesses."
}

ael.State(_server, "catalog") {
    title = "Runtime command catalog"
    statement = "Redis combines generated built-ins and module commands with runtime names, access flags, key specifications and ACL identifiers."
    form = "model"
    access = "shared_write"
    description = "Changing a command's argument layout can affect key extraction, ACLs and slot routing before the handler runs. Keep the command declaration, key discovery callback and handler in agreement."
}

impl.Bind(_catalog) {
    code = [impl.symbol("redisCommand", file="src/server.h"), impl.symbol("populateCommandTable"), impl.file("src/commands.c")]
}

ael.Operation(ref.component("tools"), "generate") {
    title = "Generate built-in command definitions"
    statement = "The command generator checks argument references to key specifications and emits definitions for the server and CLI builds."
    description = "Edit the source declarations under src/commands. The build consumes commands.def with different table definitions for the two executables."
    errors = {invalid_specs = "Fix inconsistent key specification indexes or missing flags in the command declaration before regenerating."}
}

impl.Bind(ref.component("tools").operation("generate")) {
    code = [impl.symbol("check_command_key_specs"), impl.symbol("create_command"), impl.file("src/commands/README.md")]
    unverified = [impl.Gap {reason = "Runtime introspection exercises valid declarations only. It cannot show that the generator rejects bad argument indexes."}]
}

ael.Operation(_host, "register") {
    title = "Publish a module command"
    statement = "During module load Redis registers a command proxy, assigns its ACL identity and accepts versioned command metadata."
    interface = ref.interface("module_api")
    writes = [_catalog]
    description = "Pause I/O threads around insertion into the active and original command dictionaries. Module callbacks can provide key positions when static declarations are insufficient."
    errors = {REDISMODULE_ERR = "Reject creation outside OnLoad, invalid names or flags, incompatible cluster mode and duplicate command names."}
    satisfies = [ref.requirement("extensions")]
}

impl.Bind(_host.operation("register")) {
    code = [impl.symbol("RM_CreateCommand"), impl.symbol("RM_SetCommandInfo")]
    verified_by = [impl.file("tests/unit/moduleapi/cmdintrospection.tcl", purpose="Compares a module's XADD equivalent with built-in INFO and DOCS, excluding module-specific differences.")]
    unverified = [impl.Gap {reason = "Introspection after registration cannot expose a concurrent lookup during publication."}]
}

ael.Operation(_db, "extract_keys") {
    title = "Identify key arguments"
    statement = "Redis prefers reliable static key specifications and falls back to native or module callbacks for dynamic requests."
    reads = [_catalog]
    description = "Return positions and access flags for the actual argument vector. Reuse a cached result only while it describes that command."
}

impl.Bind(_db.operation("extract_keys")) {
    code = [impl.symbol("getKeysFromCommandWithSpecs")]
    verified_by = [
        impl.file("tests/unit/introspection-2.tcl", purpose="Checks EVAL with zero or one key and PFMERGE with optional source keys.")
        impl.file("tests/unit/moduleapi/keyspecs.tcl", purpose="Checks module legacy ranges, callback declarations and distinct read and write ranges.")
    ]
    unverified = [impl.Gap {reason = "Correct key positions alone cannot establish that all conditional write flags match handler behavior."}]
}

ael.Operation(_server, "describe") {
    title = "Inspect command metadata"
    statement = "COMMAND INFO and DOCS expose the runtime catalog while COMMAND GETKEYS resolves a specific invocation."
    reads = [_catalog]
    calls = [_db.operation("extract_keys")]
    satisfies = [ref.requirement("command_discovery")]
}

impl.Bind(_server.operation("describe")) {
    code = [impl.symbol("commandInfoCommand"), impl.symbol("commandDocsCommand"), impl.symbol("commandGetKeysCommand")]
    verified_by = [
        impl.file("tests/unit/introspection-2.tcl", purpose="Checks movablekeys and unknown subcommand results.")
        impl.file("tests/unit/moduleapi/subcommands.tcl", purpose="Checks nested module commands and key specifications in INFO and DOCS.")
    ]
}

ael.Decision("runtime_metadata") {
    title = "Expose runtime command metadata"
    statement = "Consumers obtain command descriptions from the running server through COMMAND INFO and COMMAND DOCS."
    rationale = "The command declarations omit fields and flags derived during initialization. Installed modules also affect the available command set."
    governs = [_catalog, _server.operation("describe"), ref.component("tools").operation("generate")]
    motivated_by = [ref.requirement("command_discovery")]
    rejected_alternatives = {raw_json = "Publishing source JSON directly would omit derived flags and the commands supplied by loaded modules."}
}
