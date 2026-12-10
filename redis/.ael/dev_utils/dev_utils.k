import ael
import ael.impl
import ael.ref
import ext

ael.Component("dev_utils") {
    runtime = "offline_build_and_analysis_tools"
    title = "Build-time command generators and offline analysis utilities (dev_utils)"
    statement = "Contains Python code generators translating src/commands/*.json into src/commands.c and standalone C simulation/benchmark tools (RDB corrupter, dict rehashing, LFU decay simulator, tracking hash-collision analyzer)."
    implements = [ref.interface("command_table_codegen_cli")]
    satisfies = [
        ref.requirement("runtime_observability_and_diagnostics")
        ref.requirement("atomic_command_execution_and_transactions")
    ]
    preserves = [ref.invariant("command_codegen_single_source_of_truth")]
    uses = [
        ael.Use(ref.component("containers")) {
            via = [ref.interface("dict_and_sds_api")]
            purpose = "Standalone hashtable rehashing benchmark includes dict.h directly."
        }
        ael.Use(ref.component("platform")) {
            via = [ref.interface("platform_primitives_api")]
            purpose = "Tracking collision analyzer includes crc64.h and sha1.h directly."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("server")) {
            reason = "Offline generators and micro-simulators must remain decoupled from server.h."
        }
        ael.Forbid(ref.component("persistence")) {
            reason = "Offline utilities never link server persistence internals."
        }
        ael.Forbid(ref.component("networking")) {
            reason = "Offline utilities never link server client networking."
        }
        ael.Forbid(ref.component("cluster")) {
            reason = "Offline utilities never link cluster internals."
        }
        ael.Forbid(ref.component("replication")) {
            reason = "Offline utilities never link replication internals."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Offline utilities never link Sentinel internals."
        }
        ael.Forbid(ref.component("modules")) {
            reason = "Offline utilities never link the module runtime."
        }
    ]
}

ael.Interface("command_table_codegen_cli") {
    mechanism = "api"
    compatibility = "build-time Makefile target: src/commands/*.json -> utils/generate-command-code.py -> src/commands.c"
    title = "Declarative command table code generator"
    statement = "Compiles declarative JSON command definitions into the static C redisCommandTable, argument tables, history, tips, and keyspecs compiled into redis-server."
    preserves = [ref.invariant("command_codegen_single_source_of_truth")]
}

ael.Invariant("command_codegen_single_source_of_truth") {
    category = "consistency"
    title = "src/commands.c is deterministically generated from src/commands/*.json"
    statement = "generate-command-code.py validates command groups, subcommand-container group alignment, and begin_search/find_keys keyspecs, emitting src/commands.c deterministically sorted by (group, name) so runtime dispatch, COMMAND introspection, ACLs, and cluster key extraction never drift."
    scope = [ref.component("dev_utils")]
}

ext.RedisOp(ref.component("dev_utils"), "generate_command_table") {
    interface = ref.interface("command_table_codegen_cli")
    exec_context = "offline_cli"
    title = "Compile src/commands/*.json into deterministic src/commands.c"
    statement = "Loads all declarative JSON command specs, links subcommands to container commands, validates GROUPS, ARG_TYPES, and KeySpec begin_search/find_keys definitions, and writes src/commands.c with sorted redisCommandTable entries."
    effects = ["io", "allocates"]
    errors = {
        InvalidKeySpec = "Exits with status 1 on unrecognized begin_search or find_keys schema fields."
        GroupMismatch = "Assertion fails if a command lacks a group or a subcommand's group conflicts with its container."
    }
    satisfies = [ref.requirement("atomic_command_execution_and_transactions")]
    preserves = [ref.invariant("command_codegen_single_source_of_truth")]
}

ext.RedisOp(ref.component("dev_utils"), "corrupt_rdb_fuzzer") {
    exec_context = "offline_cli"
    title = "Inject random byte corruptions into an RDB file for offline fault testing"
    statement = "Opens a target RDB file and overwrites random offsets with 1..31 random bytes for N cycles to exercise redis-check-rdb diagnostics and server RDB load error paths without linking server runtime code."
    effects = ["io"]
}

ext.RedisOp(ref.component("dev_utils"), "offline_algorithm_simulators") {
    exec_context = "offline_cli"
    title = "Run standalone dict rehashing, LFU decay, and tracking-hash simulators"
    statement = "Executes isolated C micro-simulators linking only leaf containers/platform headers (dict.h, crc64.h, sha1.h) to measure incremental dict rehashing latency, logarithmic LFU counter decay, and client-side tracking slot hash collisions."
    effects = ["allocates", "io"]
}

ael.Flow("command_json_to_c_codegen_pipeline") {
    mode = "pipeline"
    trigger = ref.component("dev_utils").operation("generate_command_table")
    title = "Build-time JSON command specification to C table pipeline"
    statement = "Makefile invokes utils/generate-command-code.py whenever src/commands/*.json changes, validating schemas and regenerating src/commands.c before compiling redis-server."
    steps = [
        ael.Step(ref.component("dev_utils").operation("generate_command_table")) {
            action = "Parse src/commands/*.json, link subcommands, validate KeySpec and argument tables, and write sorted src/commands.c."
        }
    ]
    preserves = [ref.invariant("command_codegen_single_source_of_truth")]
}

impl.Bind(ref.component("dev_utils")) {
    owns = [impl.glob("utils/**")]
}

impl.Bind(ref.interface("command_table_codegen_cli")) {
    code = [impl.file("utils/generate-command-code.py")]
}

impl.Bind(ref.component("dev_utils").operation("generate_command_table")) {
    code = [impl.symbol("create_command", file = "utils/generate-command-code.py")]
    verified_by = [
        impl.file("tests/unit/introspection-2.tcl", purpose = "Verifies generated COMMAND GETKEYS and command table metadata.")
        impl.file("tests/unit/moduleapi/keyspecs.tcl", purpose = "Exercises command keyspec semantics aligned with generated tables.")
    ]
}

impl.Bind(ref.component("dev_utils").operation("corrupt_rdb_fuzzer")) {
    code = [impl.symbol("main", file = "utils/corrupt_rdb.c")]
}

impl.Bind(ref.component("dev_utils").operation("offline_algorithm_simulators")) {
    code = [
        impl.symbol("main", file = "utils/hashtable/rehashing.c")
        impl.symbol("main", file = "utils/lru/lfu-simulation.c")
        impl.symbol("testHashingFunction", file = "utils/tracking_collisions.c")
    ]
}

impl.Bind(ref.invariant("command_codegen_single_source_of_truth")) {
    verified_by = [
        impl.file("tests/unit/introspection-2.tcl", purpose = "Verifies generated COMMAND GETKEYS matches declarative command definitions.")
        impl.file("tests/unit/moduleapi/keyspecs.tcl", purpose = "Verifies keyspec begin_search and find_keys metadata contracts.")
    ]
}
