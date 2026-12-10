import ael
import ael.impl
import ael.ref
import ext

ael.Component("scripting") {
    runtime = "in_process_embedded_lua_engine"
    title = "Lua scripting (EVAL) and Redis Functions engine (scripting)"
    statement = "Provides the unified script execution runtime (script.c), sandboxed Lua 5.1 bridge (script_lua.c), EVAL/EVALSHA script cache (eval.c), and persistent replicated Redis Functions registry and Lua engine (functions.c, function_lua.c)."
    implements = [ref.interface("scripting_runtime_api")]
    satisfies = [ref.requirement("deterministic_server_side_scripting_and_functions")]
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
        ref.invariant("lua_sandbox_blocks_bytecode_and_os_escape")
        ref.invariant("script_timeout_and_write_dirty_kill_safety")
        ref.invariant("script_command_gates_acl_cluster_oom_and_no_block")
        ref.invariant("function_library_atomic_load_and_persistence")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Executes redis.call/pcall commands through server command dispatch and enforces script timeout/OOM rules via server.h."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Uses SHA1 script hashing, deterministic PRNG (rand.h), and monotonic timers for script time-limit enforcement."
        }
        ael.Use(ref.component("containers")) {
            purpose = "Stores function libraries, engines, and script caches in dict, adlist, and sds."
        }
        ael.Use(ref.component("networking")) {
            purpose = "Parses RESP replies returned from internal redis.call invocations via resp_parser.h."
        }
        ael.Use(ref.component("cluster")) {
            purpose = "Validates cross-slot key access from within scripts and functions via cluster.h."
        }
        ael.Use(ref.component("modules")) {
            purpose = "Exposes RedisModuleCtx integration for Redis Functions engines via redismodule.h."
        }
        ael.Use(ref.component("dep_lua")) {
            purpose = "Embeds the patched vendored Lua 5.1 interpreter (lua.h, lauxlib.h, lualib.h) for EVAL and Lua Functions."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Server scripting runtime never depends on standalone CLI binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Server scripting runtime never depends on offline utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Server scripting runtime never depends on external sample modules."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Scripting engine stays independent of Sentinel HA orchestration."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Scripting engine never invokes offline RDB verification."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Scripting engine never invokes offline AOF repair."
        }
    ]
}

ael.Interface("scripting_runtime_api") {
    mechanism = "api"
    compatibility = "Sandboxed Lua 5.1 bridge supporting legacy EVAL/EVALSHA and Redis 7 persistent FUNCTION/FCALL libraries with RESP2/RESP3 reply conversion."
    title = "Sandboxed server-side scripting and Functions runtime API"
    statement = "Exposes EVAL/EVALSHA/EVAL_RO, FUNCTION LOAD/DELETE/FLUSH/DUMP/RESTORE, FCALL/FCALL_RO, and SCRIPT/FUNCTION KILL over a unified scriptRunCtx execution contract."
    preserves = [
        ref.invariant("lua_sandbox_blocks_bytecode_and_os_escape")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
        ref.invariant("script_timeout_and_write_dirty_kill_safety")
    ]
}

ext.RedisConfig(ref.component("scripting"), "script_time_limit") {
    config_name = "script-time-limit"
    set_at = "dynamic"
    default = "5000"
    mutable_flags = "dynamic"
    title = "Busy script timeout threshold in ms (script-time-limit)"
    statement = "Elapsed milliseconds before a running EVAL script or FCALL function enters busy-event processing so operators can inspect or kill it (0 disables; alias: lua-time-limit)."
}

ael.Invariant("script_timeout_and_write_dirty_kill_safety") {
    category = "safety"
    title = "Timed-out scripts allow kill only before writes and never drop their caller"
    statement = "Once elapsedMs >= script-time-limit, scriptInterrupt marks SCRIPT_TIMEDOUT, calls protectClient(original_client), and services busy-safe commands via processEventsWhileBlocked; scriptKill rejects with -UNKILLABLE once SCRIPT_WRITE_DIRTY is set (or for primary-replicated scripts), requiring completion or SHUTDOWN NOSAVE, and switches the Lua hook to LUA_MASKLINE on kill to defeat pcall capture."
    scope = [ref.component("scripting")]
}

ael.Invariant("script_command_gates_acl_cluster_oom_and_no_block") {
    category = "security"
    title = "Every redis.call/pcall enforces ACL, Cluster slot, OOM, and non-blocking guards"
    statement = "scriptCall runs commands on a CLIENT_SCRIPT | CLIENT_DENY_BLOCKING client under original_client->user, checking module command filters, CMD_NOSCRIPT, ACLCheckAllPerm, read-only and disk-error write guards, first-write CMD_DENYOOM OOM rejection, and Cluster getNodeByQuery before call(), asserting CLIENT_BLOCKED == 0 afterward."
    scope = [ref.component("scripting")]
}

ael.Invariant("function_library_atomic_load_and_persistence") {
    category = "safety"
    title = "FUNCTION LOAD compiles in a restricted sandbox with atomic rollback and RDB/AOF durability"
    statement = "luaEngineCreate compiles each library in a fresh global table exposing only redis.register_function and redis.log under a 500 ms luaEngineLoadHook timeout; functionsCreateWithLibraryCtx restores any unlinked old_li on compile, empty-library, or duplicate-function error, and bumps server.dirty on commit so libraries persist via RDB_OPCODE_FUNCTION and replicate to AOF/replicas."
    scope = [ref.component("scripting")]
}

ext.RedisState(ref.component("scripting"), "eval_script_cache") {
    form = "cache"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    invalidation = "Cleared atomically (SYNC or ASYNC via freeLuaScriptsAsync) by SCRIPT FLUSH -> scriptingReset(async); never persisted to RDB or AOF."
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    title = "Ephemeral EVAL/EVALSHA Lua script cache (lctx.lua_scripts)"
    statement = "In-memory SHA1-to-body dictionary and compiled f_<sha1> globals in the EVAL lua_State enabling cached EVALSHA execution without persisting ad-hoc scripts."
}

ext.RedisState(ref.component("scripting"), "function_library_registry") {
    form = "store"
    persistence = "replicated"
    access = "shared_read"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    phases = ["empty", "loaded"]
    transitions = [
        ael.Transition {
            from = "empty"
            to = "loaded"
            via = [ref.component("scripting").operation("manage_function_library")]
            condition = "FUNCTION LOAD or FUNCTION RESTORE registers one or more engine libraries"
        }
        ael.Transition {
            from = "loaded"
            to = "loaded"
            via = [ref.component("scripting").operation("manage_function_library")]
            condition = "FUNCTION LOAD [REPLACE], FUNCTION RESTORE [APPEND|REPLACE], or partial FUNCTION DELETE updates registry atomically"
        }
        ael.Transition {
            from = "loaded"
            to = "empty"
            via = [ref.component("scripting").operation("manage_function_library")]
            condition = "FUNCTION FLUSH [SYNC|ASYNC] or final FUNCTION DELETE clears curr_functions_lib_ctx"
        }
    ]
    title = "Persistent Redis Functions library registry (curr_functions_lib_ctx)"
    statement = "Authoritative dictionary of engine-backed libraries and named functions persisted in RDB (RDB_OPCODE_FUNCTION), serialized in RESP AOF rewrites as FUNCTION LOAD, and replicated as database state."
    preserves = [ref.invariant("function_library_atomic_load_and_persistence")]
}

ext.RedisState(ref.component("scripting"), "active_script_run") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    phases = ["idle", "running", "timed_out", "killed"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "running"
            via = [
                ref.component("scripting").operation("execute_eval_script")
                ref.component("scripting").operation("execute_function_call")
            ]
            condition = "scriptPrepareForRun sets curr_run_ctx, server.in_script=1, monotonic start_time, and PROPAGATE_AOF|PROPAGATE_REPL"
        }
        ael.Transition {
            from = "running"
            to = "timed_out"
            via = [ref.component("scripting").operation("handle_script_interrupt_and_kill")]
            condition = "elapsedMs(start_time) >= server.script_time_limit triggers enterScriptTimedoutMode and protectClient"
        }
        ael.Transition {
            from = "timed_out"
            to = "killed"
            via = [ref.component("scripting").operation("handle_script_interrupt_and_kill")]
            condition = "matching SCRIPT KILL or FUNCTION KILL accepted while SCRIPT_WRITE_DIRTY is clear"
        }
        ael.Transition {
            from = "running"
            to = "idle"
            via = [
                ref.component("scripting").operation("execute_eval_script")
                ref.component("scripting").operation("execute_function_call")
            ]
            condition = "script completes or raises Lua error; scriptResetRun clears curr_run_ctx and suppresses verbatim propagation"
        }
        ael.Transition {
            from = "timed_out"
            to = "idle"
            via = [
                ref.component("scripting").operation("execute_eval_script")
                ref.component("scripting").operation("execute_function_call")
            ]
            condition = "slow script finishes naturally; scriptResetRun calls exitScriptTimedoutMode and unprotectClient"
        }
        ael.Transition {
            from = "killed"
            to = "idle"
            via = [
                ref.component("scripting").operation("execute_eval_script")
                ref.component("scripting").operation("execute_function_call")
            ]
            condition = "luaMaskCountHook raises kill error under LUA_MASKLINE and scriptResetRun restores normal state"
        }
    ]
    title = "Active script execution context (curr_run_ctx)"
    statement = "Singleton main-thread execution context tracking the active EVAL or FCALL invocation, write-dirty flag, replication bitmask, timeout mode, and kill state."
    preserves = [ref.invariant("script_timeout_and_write_dirty_kill_safety")]
}

ext.RedisOp(ref.component("scripting"), "init_lua_sandbox") {
    interface = ref.interface("scripting_runtime_api")
    exec_context = "main_thread"
    title = "Initialize sandboxed Lua 5.1 VM and read-only global protection"
    statement = "Loads safe Lua libraries (base, table, string, math, cjson, struct, cmsgpack, bit), omits os/io/package, strips loadfile/dofile and raw bytecode loading, replaces math.random with deterministic redisLrand48, and installs strict _G metatables preventing accidental global creation."
    writes = [ref.component("scripting").state("eval_script_cache")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    post = ["Lua global table _G rejects non-C writes/reads of undeclared globals and exposes no host filesystem or process primitives."]
    preserves = [ref.invariant("lua_sandbox_blocks_bytecode_and_os_escape")]
}

ext.RedisOp(ref.component("scripting"), "execute_eval_script") {
    interface = ref.interface("scripting_runtime_api")
    exec_context = "main_thread"
    title = "Compile and execute ephemeral EVAL/EVALSHA scripts"
    statement = "Resolves SHA1 or compiles Lua source into lctx.lua_scripts, sets KEYS/ARGV globals inside scriptPrepareForRun(SCRIPT_EVAL_MODE), executes luaCallFunction with periodic incremental Lua GC, converts the reply to RESP, and suppresses verbatim propagation via preventCommandPropagation so only write effects replicate."
    reads = [ref.component("scripting").state("eval_script_cache")]
    writes = [
        ref.component("scripting").state("eval_script_cache")
        ref.component("scripting").state("active_script_run")
    ]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    errors = {
        NoScript = "EVALSHA/EVALSHA_RO returns -NOSCRIPT when SHA1 is absent from lctx.lua_scripts."
        CompileOrRuntimeError = "Returns Lua compilation or runtime error message without leaving curr_run_ctx active."
    }
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
        ref.invariant("lua_sandbox_blocks_bytecode_and_os_escape")
    ]
}

ext.RedisOp(ref.component("scripting"), "manage_function_library") {
    interface = ref.interface("scripting_runtime_api")
    exec_context = "main_thread"
    title = "Load, replace, restore, delete, and flush persistent Function libraries"
    statement = "Compiles Lua libraries in a per-library environment exposing only redis.register_function and redis.log under a 500 ms load timeout, validates library/function names and collisions with atomic rollback to old_li on error, supports RDB-formatted FUNCTION DUMP/RESTORE (FLUSH|APPEND|REPLACE) with CRC64 verification, and marks server.dirty for replication and persistence."
    reads = [ref.component("scripting").state("function_library_registry")]
    writes = [ref.component("scripting").state("function_library_registry")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    errors = {
        LibraryOrFunctionCollision = "Rejects duplicate library names without REPLACE or cross-library function name collisions and restores old_li."
        LoadTimeoutOrCompileError = "Aborts compilation after 500 ms or on syntax/registration error without mutating curr_functions_lib_ctx."
        CorruptRestorePayload = "FUNCTION RESTORE rejects invalid RDB version or CRC64 via verifyDumpPayload before mutating libraries."
    }
    preserves = [
        ref.invariant("function_library_atomic_load_and_persistence")
        ref.invariant("lua_sandbox_blocks_bytecode_and_os_escape")
    ]
}

ext.RedisOp(ref.component("scripting"), "execute_function_call") {
    interface = ref.interface("scripting_runtime_api")
    exec_context = "main_thread"
    title = "Invoke registered persistent Redis Function via FCALL/FCALL_RO"
    statement = "Looks up the compiled function in curr_functions_lib_ctx->functions, prepares scriptRunCtx (with SCRIPT_READ_ONLY for FCALL_RO), invokes engine->call passing KEYS and ARGV as function arguments rather than globals, and cleans up curr_run_ctx while propagating only deterministic command effects."
    reads = [ref.component("scripting").state("function_library_registry")]
    writes = [ref.component("scripting").state("active_script_run")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    errors = {
        FunctionNotFound = "Returns error when the requested function name is not registered in curr_functions_lib_ctx."
    }
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ext.RedisOp(ref.component("scripting"), "dispatch_script_command") {
    interface = ref.interface("scripting_runtime_api")
    exec_context = "main_thread"
    title = "Validate and execute redis.call/pcall commands from active scripts"
    statement = "Runs internal Redis commands via scriptCall on a CLIENT_DENY_BLOCKING client inheriting caller ACL user, enforcing command filters, CMD_NOSCRIPT, ACLCheckAllPerm, SCRIPT_READ_ONLY and disk-error guards, first-write CMD_DENYOOM OOM rejection, and Cluster slot locality before propagating effects per run_ctx->repl_flags."
    reads = [ref.component("scripting").state("active_script_run")]
    writes = [ref.component("scripting").state("active_script_run")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    errors = {
        DeniedByACLOrCluster = "Rejects unauthorized commands/keys/channels or cross-slot cluster access before invoking call()."
        WriteDeniedOrOOM = "Rejects writes in _RO scripts, read-only replicas, disk-error state, or first-write OOM without marking SCRIPT_WRITE_DIRTY."
    }
    preserves = [
        ref.invariant("script_command_gates_acl_cluster_oom_and_no_block")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ext.RedisOp(ref.component("scripting"), "handle_script_interrupt_and_kill") {
    interface = ref.interface("scripting_runtime_api")
    exec_context = "main_thread"
    title = "Enforce busy-script timeout, event pumping, and SCRIPT/FUNCTION KILL"
    statement = "Invoked every 100,000 Lua instructions by luaMaskCountHook; enters timed-out mode past script-time-limit to pump busy-safe commands with original_client protected, rejects kill with -UNKILLABLE if SCRIPT_WRITE_DIRTY or primary-replicated, and escalates to LUA_MASKLINE on kill so pcall cannot swallow termination."
    reads = [ref.component("scripting").state("active_script_run")]
    writes = [ref.component("scripting").state("active_script_run")]
    effects = ["blocking"]
    errors = {
        NotBusy = "SCRIPT KILL / FUNCTION KILL returns -NOTBUSY when curr_run_ctx is NULL."
        Unkillable = "Returns -UNKILLABLE when SCRIPT_WRITE_DIRTY is set or script originated from replication master; operator must wait or run SHUTDOWN NOSAVE."
        ModeMismatch = "Rejects killing an FCALL with SCRIPT KILL or an EVAL with FUNCTION KILL."
    }
    preserves = [ref.invariant("script_timeout_and_write_dirty_kill_safety")]
}

ael.Flow("script_execution_and_effects_flow") {
    mode = "pipeline"
    trigger = ref.component("scripting").operation("execute_eval_script")
    title = "EVAL/EVALSHA execution, command dispatch, and busy-timeout flow"
    statement = "Compiles or looks up the script by SHA1, dispatches validated redis.call/pcall effects into replication/AOF, and periodically checks monotonic timeout/kill status via the Lua count hook."
    steps = [
        ael.Step(ref.component("scripting").operation("execute_eval_script")) {
            action = "Resolve SHA1 in lctx.lua_scripts, prepare scriptRunCtx, and enter luaCallFunction."
        }
        ael.Step(ref.component("scripting").operation("dispatch_script_command")) {
            action = "Validate ACL/cluster/OOM/read-only guards on each redis.call and propagate deterministic write effects."
        }
        ael.Step(ref.component("scripting").operation("handle_script_interrupt_and_kill")) {
            action = "Every 100,000 VM instructions, check script-time-limit, pump busy-safe events if timed out, and honor safe kill requests."
        }
    ]
    preserves = [
        ref.invariant("lua_sandbox_blocks_bytecode_and_os_escape")
        ref.invariant("script_command_gates_acl_cluster_oom_and_no_block")
        ref.invariant("script_timeout_and_write_dirty_kill_safety")
    ]
}

ael.Flow("function_load_and_fcall_flow") {
    mode = "pipeline"
    trigger = ref.component("scripting").operation("manage_function_library")
    title = "Redis Functions library load, persistence, and FCALL execution flow"
    statement = "Compiles and atomically registers a persistent library under load-only sandboxing, then serves replicated FCALL/FCALL_RO invocations through the same validated scriptCall pipeline."
    steps = [
        ael.Step(ref.component("scripting").operation("manage_function_library")) {
            action = "Compile library in isolated load table (500 ms cap), verify unique function names, link into curr_functions_lib_ctx, and bump server.dirty."
        }
        ael.Step(ref.component("scripting").operation("execute_function_call")) {
            action = "Look up compiled function and invoke engine->call with explicit KEYS/ARGV arguments."
        }
        ael.Step(ref.component("scripting").operation("dispatch_script_command")) {
            action = "Execute guarded Redis commands and propagate resolved write effects to AOF and replicas."
        }
    ]
    preserves = [
        ref.invariant("function_library_atomic_load_and_persistence")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ael.Decision("ephemeral_eval_vs_persistent_functions") {
    title = "Keep EVAL cache ephemeral while persisting Redis Functions as database metadata"
    statement = "EVAL/EVALSHA scripts live only in an ephemeral in-memory SHA1 cache cleared by SCRIPT FLUSH and replicate solely via write effects, whereas FUNCTION libraries persist in RDB (RDB_OPCODE_FUNCTION), AOF, and replication with isolated per-library environments."
    rationale = "Ad-hoc client scripts should not bloat snapshots or survive restarts unexpectedly, whereas server-managed domain logic requires durable library lifecycle, versioning, and RDB/AOF portability."
    motivated_by = [ref.requirement("deterministic_server_side_scripting_and_functions")]
    governs = [
        ref.component("scripting")
        ref.component("scripting").state("eval_script_cache")
        ref.component("scripting").state("function_library_registry")
    ]
    rejected_alternatives = {
        persist_eval_script_cache_in_rdb = "Persisting the unbounded SHA1 EVAL cache in RDB would carry stale client scripts across upgrades without named library management."
    }
}

ael.Decision("deny_kill_after_script_write_dirty") {
    title = "Refuse SCRIPT KILL and FUNCTION KILL after any write command executes"
    statement = "Once scriptCall executes a CMD_WRITE command and sets SCRIPT_WRITE_DIRTY, scriptKill rejects termination with -UNKILLABLE so operators must either wait for completion or issue SHUTDOWN NOSAVE."
    rationale = "Redis has no rollback undo log for in-memory keyspace mutations; aborting a dirty script mid-flight would break script atomicity and leave primary, replicas, and AOF inconsistent."
    motivated_by = [
        ref.invariant("script_timeout_and_write_dirty_kill_safety")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
    governs = [ref.component("scripting").operation("handle_script_interrupt_and_kill")]
    rejected_alternatives = {
        abort_dirty_script_mid_execution = "Killing a script after partial keyspace mutations leaves torn state that cannot be rolled back."
    }
}

impl.Bind(ref.component("scripting")) {
    owns = [
        impl.glob("src/script.*")
        impl.glob("src/script_lua.*")
        impl.glob("src/eval.c")
        impl.glob("src/functions.*")
        impl.glob("src/function_lua.c")
    ]
}

impl.Bind(ref.interface("scripting_runtime_api")) {
    code = [impl.symbol("scriptPrepareForRun", file = "src/script.c")]
}

impl.Bind(ref.component("scripting").operation("init_lua_sandbox")) {
    code = [
        impl.symbol("luaRegisterRedisAPI", file = "src/script_lua.c")
        impl.symbol("scriptingInit", file = "src/eval.c")
    ]
    verified_by = [
        impl.file("tests/unit/scripting.tcl", purpose = "Tests Lua sandbox global protection, disabled os/io/loadfile/dofile, and deterministic math.random.")
    ]
}

impl.Bind(ref.component("scripting").operation("execute_eval_script")) {
    code = [
        impl.symbol("evalGenericCommand", file = "src/eval.c")
        impl.symbol("luaCallFunction", file = "src/script_lua.c")
    ]
    verified_by = [
        impl.file("tests/unit/scripting.tcl", purpose = "Exercises EVAL/EVALSHA/EVAL_RO/EVALSHA_RO, script cache management, RESP2/RESP3 conversion, and effects replication.")
    ]
}

impl.Bind(ref.component("scripting").operation("manage_function_library")) {
    code = [
        impl.symbol("functionsCreateWithLibraryCtx", file = "src/functions.c")
        impl.symbol("luaEngineCreate", file = "src/function_lua.c")
    ]
    verified_by = [
        impl.file("tests/unit/functions.tcl", purpose = "Tests FUNCTION LOAD/REPLACE/DELETE/FLUSH/DUMP/RESTORE, load-time sandboxing, rollback on error, and RDB/AOF persistence.")
    ]
}

impl.Bind(ref.component("scripting").operation("execute_function_call")) {
    code = [
        impl.symbol("fcallCommandGeneric", file = "src/functions.c")
        impl.symbol("luaEngineCall", file = "src/function_lua.c")
    ]
    verified_by = [
        impl.file("tests/unit/functions.tcl", purpose = "Tests FCALL/FCALL_RO execution, KEYS/ARGV argument passing, and effects replication.")
    ]
}

impl.Bind(ref.component("scripting").operation("dispatch_script_command")) {
    code = [impl.symbol("scriptCall", file = "src/script.c")]
    verified_by = [
        impl.file("tests/unit/scripting.tcl", purpose = "Tests redis.call/pcall ACL checks, CMD_NOSCRIPT, read-only guards, OOM rejection, and replication flags.")
        impl.file("tests/unit/functions.tcl", purpose = "Tests FCALL/FCALL_RO redis.call validation and error propagation.")
    ]
}

impl.Bind(ref.component("scripting").operation("handle_script_interrupt_and_kill")) {
    code = [
        impl.symbol("scriptInterrupt", file = "src/script.c")
        impl.symbol("luaMaskCountHook", file = "src/script_lua.c")
    ]
    verified_by = [
        impl.file("tests/unit/scripting.tcl", purpose = "Tests script-time-limit timeout, busy-mode commands, SCRIPT KILL, UNKILLABLE after write, and pcall-resistant kill.")
        impl.file("tests/unit/functions.tcl", purpose = "Tests FUNCTION KILL timeout handling, UNKILLABLE after write, and eval/function kill cross-check.")
    ]
}

impl.Bind(ref.invariant("script_timeout_and_write_dirty_kill_safety")) {
    verified_by = [
        impl.file("tests/unit/scripting.tcl", purpose = "Verifies SCRIPT KILL succeeds before writes, returns UNKILLABLE after writes, and cannot be trapped by pcall.")
        impl.file("tests/unit/functions.tcl", purpose = "Verifies FUNCTION KILL enforces write-dirty safety and mode matching.")
    ]
}

impl.Bind(ref.invariant("script_command_gates_acl_cluster_oom_and_no_block")) {
    verified_by = [
        impl.file("tests/unit/scripting.tcl", purpose = "Verifies ACL enforcement, CMD_NOSCRIPT, OOM gating, and non-blocking assertions inside redis.call.")
        impl.file("tests/unit/functions.tcl", purpose = "Verifies FCALL_RO write rejection and ACL enforcement inside Redis Functions.")
    ]
}

impl.Bind(ref.invariant("function_library_atomic_load_and_persistence")) {
    verified_by = [
        impl.file("tests/unit/functions.tcl", purpose = "Verifies load-only sandbox, 500 ms load timeout, atomic rollback on duplicate/compile error, and DUMP/RESTORE/RDB/AOF durability.")
    ]
}
