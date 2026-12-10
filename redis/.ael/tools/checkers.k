import ael
import ael.impl
import ael.ref
import ext

ael.Interface("check_rdb_cli") {
    mechanism = "api"
    compatibility = "multi-call CLI (redis-check-rdb <file>) and embedded C diagnostic entry point (fp != NULL)"
    title = "RDB checker CLI and embedded diagnostic interface"
    statement = "Validates standalone RDB files (exiting 0/1) or already-open AOF RDB preambles (returning C_OK/C_ERR) with offset-precise error reporting."
}

ael.Interface("check_aof_cli") {
    mechanism = "api"
    compatibility = "multi-call CLI (redis-check-aof [--fix|--truncate-to-timestamp <ts>] <file.aof>)"
    title = "AOF checker and truncation repair CLI"
    statement = "Analyzes RESP and RDB-preamble AOF files offline and optionally truncates corrupt tails or timestamps past a target cutoff."
    preserves = [ref.invariant("check_aof_preserves_multi_atomicity")]
}

ael.Invariant("check_aof_preserves_multi_atomicity") {
    category = "safety"
    title = "redis-check-aof never truncates inside an open MULTI/EXEC block"
    statement = "process() advances the safe truncation offset pos only when multi == 0, so --fix truncates an unclosed MULTI transaction back to before MULTI rather than leaving a partial transaction."
    scope = [ref.component("check_aof")]
}

ael.State(ref.component("check_rdb"), "checker_state") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    title = "RDB checker progress and crash context (rdbstate)"
    statement = "Tracks rdbCheckMode, current parsing phase (rdbstate.doing), active key/type, byte offset, and key/expire counts so crash signal handlers print exact failure location."
}

ext.RedisOp(ref.component("check_rdb"), "verify_rdb") {
    interface = ref.interface("check_rdb_cli")
    exec_context = "offline_cli"
    title = "Validate RDB file or open AOF preamble with crash-trapped diagnostics"
    statement = "Forces sanitize_dump_payload=SANITIZE_DUMP_YES, sets rdbCheckMode=1, installs SIGSEGV/SIGBUS/SIGFPE/SIGILL/SIGABRT diagnostic handlers, decodes every RDB record and v5+ CRC64 read-only via rdbLoadObject, and returns C_OK/C_ERR (embedded fp != NULL) or exits(retval)."
    calls = [
        ref.component("rio").operation("read_stream")
        ref.component("rdb").operation("load_rio")
    ]
    reads = [ref.component("check_rdb").state("checker_state")]
    writes = [ref.component("check_rdb").state("checker_state")]
    effects = ["io", "blocking", "allocates"]
    post = ["Read-only inspection: never mutates the inspected RDB file."]
}

ext.RedisOp(ref.component("check_aof"), "verify_and_repair_aof") {
    interface = ref.interface("check_aof_cli")
    exec_context = "offline_cli"
    durability_stage = "page_cache"
    commits = "When --fix is confirmed or #TS exceeds --truncate-to-timestamp, truncates the target AOF via ftruncate(2) at the last complete non-MULTI command boundary."
    rollback_on_error = "Without --fix, opens read-write but never calls ftruncate; aborts with exit(1) on corrupt RDB preamble, empty file, declined [y/N] confirmation, or timestamp preceding byte 0."
    title = "Verify AOF (including RDB preamble) and repair/truncate safely"
    statement = "Delegates any leading REDIS RDB preamble to redis_check_rdb_main(fp), scans RESP frames and MULTI/EXEC balance via process(), and truncates via ftruncate only on explicit --fix confirmation or --truncate-to-timestamp."
    calls = [ref.component("check_rdb").operation("verify_rdb")]
    effects = ["io", "blocking", "allocates"]
    preserves = [ref.invariant("check_aof_preserves_multi_atomicity")]
}

ael.Flow("aof_offline_repair_recovery") {
    mode = "recovery"
    trigger = ref.component("check_aof").operation("verify_and_repair_aof")
    recovers = [ref.component("aof").state("aof_files")]
    title = "Offline AOF inspection and truncation recovery"
    statement = "Operators validate and repair a corrupt or truncated AOF file offline: any leading RDB preamble is verified first via redis-check-rdb, then the RESP tail is scanned to the last complete non-MULTI boundary and optionally truncated."
    steps = [
        ael.Step(ref.component("check_rdb").operation("verify_rdb")) {
            action = "If the AOF starts with REDIS, verify the RDB preamble integrity in-place on the open FILE* stream."
        }
        ael.Step(ref.component("check_aof").operation("verify_and_repair_aof")) {
            action = "Scan RESP commands, #TS annotations, and MULTI/EXEC balance, and ftruncate only on confirmed --fix or timestamp cutoff."
        }
    ]
    preserves = [ref.invariant("check_aof_preserves_multi_atomicity")]
}

ael.Decision("multicall_check_binaries") {
    title = "Ship redis-check-rdb and redis-check-aof as multi-call aliases of redis-server"
    statement = "Makefile installs redis-check-rdb and redis-check-aof as links/copies of redis-server, dispatched from server.c by argv[0]."
    rationale = "Reusing the exact redis-server binary ensures redis-check-rdb executes the identical rdbLoadObject and sanitization code as production loads, eliminating parser drift and enabling in-process diagnostics on boot failure."
    motivated_by = [ref.requirement("offline_persistence_verification_and_repair")]
    governs = [ref.component("check_rdb"), ref.component("check_aof")]
    rejected_alternatives = {
        standalone_duplicate_rdb_parser = "Maintaining a separate RDB parser binary risks silent format divergence whenever new RDB_TYPE_* encodings are added."
    }
}

impl.Bind(ref.component("check_rdb").state("checker_state")) {
    code = [
        impl.symbol("rdbstate", file = "src/redis-check-rdb.c")
        impl.symbol("rdbCheckMode", file = "src/redis-check-rdb.c")
    ]
}

impl.Bind(ref.component("check_rdb").operation("verify_rdb")) {
    code = [impl.symbol("redis_check_rdb_main", file = "src/redis-check-rdb.c")]
    verified_by = [impl.file("tests/integration/aof-multi-part.tcl", purpose = "Exercises RDB-preamble AOF assets and RDB verification paths.")]
}

impl.Bind(ref.component("check_aof").operation("verify_and_repair_aof")) {
    code = [impl.symbol("redis_check_aof_main", file = "src/redis-check-aof.c")]
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Runs src/redis-check-aof, --fix, and --truncate-to-timestamp against corrupt and multi-command AOF files.")]
}

impl.Bind(ref.invariant("check_aof_preserves_multi_atomicity")) {
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Executes src/redis-check-aof --fix and --truncate-to-timestamp against corrupt and multi-command AOFs.")]
}
