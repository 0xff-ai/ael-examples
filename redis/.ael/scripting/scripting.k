import ael
import ael.impl
import ael.ref
import ext

ael.Component("scripting") {
    title = "Lua scripting & functions"
    runtime = "main_loop; Lua VM re-enters event loop only via processEventsWhileBlocked after script-time-limit"
    statement = "Runs EVAL scripts and persisted FUNCTION libraries through a shared script-run context that gates every redis.call."
    uses = [
        ael.Use(ref.component("server")) { purpose = "lookupCommand and call() for redis.call; processEventsWhileBlocked during busy scripts." }
        ael.Use(ref.component("acl")) { purpose = "Per-call permission check as the calling user." }
        ael.Use(ref.component("networking")) { purpose = "Fake Lua client and RESP reply decoding (resp_parser)." }
        ael.Use(ref.component("cluster")) { purpose = "Verifies keys touched by a script belong to this node." }
        ael.Use(ref.component("lua")) { purpose = "Embedded Lua 5.1 interpreter with cjson/cmsgpack/bit libraries." }
        ael.Use(ref.component("libs")) { purpose = "dict script cache, sha1 script IDs." }
    ]
    satisfies = [ref.requirement("server_side_scripting")]
    preserves = [ref.invariant("script_atomicity"), ref.invariant("acl_checked_before_execution"), ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("scripting")) {
    owns = [
        impl.glob("src/eval.c", purpose = "EVAL/EVALSHA commands and the ephemeral SHA1 script cache.")
        impl.glob("src/script.*", purpose = "Engine-agnostic scriptRunCtx enforcing ACL, write, OOM, cluster, and kill/timeout gates.")
        impl.glob("src/script_lua.*", purpose = "Shared Lua 5.1 bridge, reply translation, and instruction-hook helpers.")
        impl.glob("src/functions.*", purpose = "FUNCTION library registry persisted in RDB (RDB_OPCODE_FUNCTION) and replicated via FUNCTION LOAD.")
        impl.glob("src/function_lua.c", purpose = "Lua engine backend registering and invoking persisted FUNCTION libraries.")
    ]
}

# --- Config & State --------------------------------------------------------

ext.RedisConfig(ref.component("scripting"), "script_time_limit") {
    title = "script-time-limit"
    set_at = "dynamic"
    runtime_mutable = True
    default = "5000"
    statement = "script-time-limit (alias lua-time-limit): milliseconds before a running script enters timed-out mode and returns -BUSY to other clients."
}

ext.RedisState(ref.component("scripting"), "run_context") {
    title = "Active script run context"
    form = "model"
    persistence = "memory"
    access = "shared_read"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    phases = ["idle", "running", "timedout", "killed"]
    transitions = [
        ael.Transition { from = "idle", to = "running", via = [ref.component("scripting").operation("run_script")] }
        ael.Transition { from = "running", to = "timedout", via = [ref.component("scripting").operation("interrupt_check")], condition = "elapsed >= script-time-limit" }
        ael.Transition { from = "timedout", to = "killed", via = [ref.component("scripting").operation("kill_script")], condition = "script has not written and did not come from the master" }
        ael.Transition { from = "running", to = "idle", via = [ref.component("scripting").operation("run_script")] }
        ael.Transition { from = "timedout", to = "idle", via = [ref.component("scripting").operation("run_script")] }
        ael.Transition { from = "killed", to = "idle", via = [ref.component("scripting").operation("run_script")], condition = "Lua hook raised the kill error" }
    ]
    statement = "curr_run_ctx: the single active scriptRunCtx tracking flags (EVAL_MODE, WRITE_DIRTY, TIMEDOUT, KILLED, READ_ONLY) and propagation state."
    preserves = [ref.invariant("script_atomicity")]
}

ext.RedisState(ref.component("scripting"), "function_libraries") {
    title = "Persisted function libraries"
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "media"
    owner_executor = "main_loop"
    statement = "functionsLibCtx of loaded libraries and functions, saved in RDB (RDB_OPCODE_FUNCTION) and replicated via FUNCTION LOAD."
    description = "FLUSHALL and FLUSHDB do not clear loaded function libraries."
}

# --- Operations ------------------------------------------------------------

ext.RedisCommand(ref.component("scripting"), "run_script") {
    title = "EVAL and FCALL execution"
    interface = ref.interface("resp_protocol")
    arity = -3
    flags = ["noscript", "no_prop_ok"]
    acl = ["@slow", "@scripting"]
    statement = "Prepares curr_run_ctx, runs the Lua EVAL script or FUNCTION atomically, and resets context and propagation flags."
    writes = [ref.component("scripting").state("run_context")]
    calls = [ref.component("scripting").operation("script_call")]
    pre = ["No script is currently executing (run_context in idle phase) and numkeys <= argc."]
    post = ["run_context returns to idle and all mutations produced during the script are queued for atomic MULTI/EXEC propagation."]
    errors = {
        NOSCRIPT = "EVALSHA with an unknown SHA1 or FCALL with an unknown function name."
    }
    preserves = [ref.invariant("script_atomicity"), ref.invariant("propagation_matches_execution")]
    satisfies = [ref.requirement("server_side_scripting")]
}

impl.Bind(ref.component("scripting").operation("run_script")) {
    code = [
        impl.symbol("evalGenericCommand", file = "src/eval.c", purpose = "Compiles/looks up an ephemeral SHA1 EVAL script and runs it; script source is never sent to replicas or AOF.")
        impl.symbol("fcallCommandGeneric", file = "src/functions.c", purpose = "Dispatches a persisted FUNCTION call under curr_run_ctx; effects propagate individually rather than as FCALL.")
        impl.symbol("scriptPrepareForRun", file = "src/script.c", purpose = "Initializes curr_run_ctx so every redis.call effect queues for MULTI/EXEC wrapping in propagatePendingCommands().")
        impl.symbol("luaCallFunction", file = "src/script_lua.c", purpose = "Invokes the Lua VM entrypoint with instruction-count interrupt hooks armed.")
    ]
    verified_by = [impl.file("tests/unit/scripting.tcl"), impl.file("tests/unit/functions.tcl")]
}

ext.RedisOp(ref.component("scripting"), "script_call") {
    title = "Script redis.call gate"
    executor = "main_loop"
    statement = "Executes one redis.call from a script after arity, NOSCRIPT, ACL, write-allowed, OOM, and cluster-slot checks."
    pre = ["A scriptRunCtx is active; argv have already passed module command filters."]
    post = [
        "The first write sets SCRIPT_WRITE_DIRTY, locking out SCRIPT/FUNCTION KILL."
        "OOM rejects DENYOOM calls only prior to the script's first write so a script is never aborted half-applied for memory."
    ]
    errors = {
        NOPERM = "Calling user lacks permission; logged with context 'lua'."
        READONLY = "Write on a read-only replica from a non-master caller, or inside a read-only script (EVAL_RO/FCALL_RO)."
        MISCONF = "Persistence error state denies writes."
        OOM = "Over maxmemory before the script's first write."
    }
    calls = [ref.component("acl").operation("check_permissions"), ref.component("server").operation("call")]
    reads = [ref.component("scripting").state("run_context")]
    writes = [ref.component("scripting").state("run_context")]
    preserves = [ref.invariant("acl_checked_before_execution"), ref.invariant("script_atomicity")]
}

impl.Bind(ref.component("scripting").operation("script_call")) {
    code = [impl.symbol("scriptCall", file = "src/script.c")]
    verified_by = [impl.file("tests/unit/scripting.tcl"), impl.file("tests/unit/acl.tcl")]
}

ext.RedisOp(ref.component("scripting"), "interrupt_check") {
    title = "Busy script interrupt hook"
    executor = "main_loop"
    statement = "Periodic Lua instruction hook: transitions to timedout after script-time-limit and serves allow-busy commands via processEventsWhileBlocked."
    writes = [ref.component("scripting").state("run_context")]
    pre = ["Invoked by Lua line/count hook while run_context is running."]
    post = ["If elapsed >= script-time-limit, marks SCRIPT_TIMEDOUT and pumps allow-busy events without interleaving writes."]
}

impl.Bind(ref.component("scripting").operation("interrupt_check")) {
    code = [
        impl.symbol("scriptInterrupt", file = "src/script.c", purpose = "Checks elapsed time against script-time-limit, sets SCRIPT_TIMEDOUT, and pumps allow-busy commands via processEventsWhileBlocked().")
        impl.symbol("processEventsWhileBlocked", file = "src/networking.c", purpose = "Serves only allow-busy commands during a timed-out script (or loading) without interleaving client writes.")
    ]
    verified_by = [impl.file("tests/unit/scripting.tcl")]
}

ext.RedisCommand(ref.component("scripting"), "kill_script") {
    title = "SCRIPT and FUNCTION KILL"
    interface = ref.interface("resp_protocol")
    arity = 2
    flags = ["noscript", "allow_busy", "no_prop_ok"]
    acl = ["@slow", "@scripting"]
    statement = "Marks a timed-out read-only script as killed unless it already wrote or originated from the master."
    writes = [ref.component("scripting").state("run_context")]
    pre = ["A script is currently timed out and invoked via processEventsWhileBlocked."]
    post = ["Sets SCRIPT_KILLED so the Lua hook raises a termination error on resume."]
    errors = {
        NOTBUSY = "No script is currently running."
        UNKILLABLE = "Script already set SCRIPT_WRITE_DIRTY (SHUTDOWN NOSAVE is the only exit) or runs on behalf of the master."
    }
    preserves = [ref.invariant("script_atomicity")]
}

impl.Bind(ref.component("scripting").operation("kill_script")) {
    code = [impl.symbol("scriptKill", file = "src/script.c", purpose = "Flags SCRIPT_KILLED on a timed-out read-only script; refuses with UNKILLABLE once SCRIPT_WRITE_DIRTY is set or when the script came from the master.")]
    verified_by = [impl.file("tests/unit/scripting.tcl"), impl.file("tests/unit/functions.tcl")]
}

ext.RedisCommand(ref.component("scripting"), "load_library") {
    title = "FUNCTION LOAD and RESTORE"
    interface = ref.interface("resp_protocol")
    arity = -3
    flags = ["write", "denyoom"]
    acl = ["@write", "@slow", "@scripting"]
    statement = "Compiles a FUNCTION library in a fresh engine context and swaps it into function_libraries only if every function registers cleanly."
    writes = [ref.component("scripting").state("function_libraries")]
    pre = ["Valid engine name, library header, and non-conflicting names (unless REPLACE specified)."]
    post = ["Increments server.dirty so FUNCTION LOAD propagates to AOF and replicas; on failure existing libraries stay untouched."]
    errors = {
        ERR = "Compile error, duplicate library or function name without REPLACE, or corrupt RESTORE payload."
    }
    effects = { has = ["allocates"] }
}

impl.Bind(ref.component("scripting").operation("load_library")) {
    code = [
        impl.symbol("functionLoadCommand", file = "src/functions.c", purpose = "Loads a library via FUNCTION LOAD and bumps server.dirty for replication/AOF propagation.")
        impl.symbol("functionsCreateWithLibraryCtx", file = "src/functions.c", purpose = "Compiles and registers a library inside a staging context before committing.")
        impl.symbol("functionRestoreCommand", file = "src/functions.c", purpose = "Builds a fresh functionsLibCtx from a serialized payload and swaps it atomically only on success.")
    ]
    verified_by = [impl.file("tests/unit/functions.tcl")]
}

# --- Decisions -------------------------------------------------------------

ael.Decision("functions_as_persistent_state") {
    title = "Persistent function libraries"
    statement = "Treat FUNCTION libraries as persisted, replicated dataset state while keeping EVAL scripts as an ephemeral SHA1 cache."
    rationale = "Applications rely on functions surviving restarts and failovers without NOSCRIPT retries, at the cost of RDB opcode and library namespace management."
    governs = [ref.component("scripting"), ref.component("scripting").state("function_libraries")]
    rejected_alternatives = {
        persist_eval_cache = "Persisting the EVAL cache would create unbounded durable state keyed by anonymous SHA hashes with no lifecycle or ownership."
    }
}
