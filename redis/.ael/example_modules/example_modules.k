import ael
import ael.impl
import ael.ref
import ext

ael.Component("example_modules") {
    runtime = "loadable_c_shared_objects"
    title = "Reference loadable Redis modules (example_modules)"
    statement = "Reference external modules (helloworld, hellotype, helloblock, helloacl, hellocluster, hellodict, hellohook, hellotimer) built strictly against the public redismodule.h ABI to demonstrate and validate ABI isolation."
    consumes = [ref.interface("redis_module_c_abi")]
    satisfies = [ref.requirement("stable_c_module_extension_abi")]
    preserves = [ref.invariant("module_abi_excludes_server_internals")]
    uses = [
        ael.Use(ref.component("modules")) {
            via = [ref.interface("redis_module_c_abi")]
            purpose = "Includes only the public src/redismodule.h ABI header to register commands, types, hooks, timers, and ACLs."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("server")) {
            per = [ref.constraint("module_abi_header_isolation"), ref.invariant("module_abi_excludes_server_internals")]
            reason = "External modules must never include server.h or depend on internal Redis server structures."
        }
        ael.Forbid(ref.component("platform")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules must use RedisModule_* allocator/time APIs rather than internal platform headers."
        }
        ael.Forbid(ref.component("containers")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules must use RedisModuleDict/String APIs rather than internal container headers."
        }
        ael.Forbid(ref.component("anet")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules must not depend on internal socket libraries."
        }
        ael.Forbid(ref.component("ae")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules must not depend on internal event-loop headers."
        }
        ael.Forbid(ref.component("persistence")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules use RedisModuleIO callbacks rather than direct RDB/AOF headers."
        }
        ael.Forbid(ref.component("networking")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules use RedisModule reply/client APIs rather than internal networking headers."
        }
        ael.Forbid(ref.component("keyspace")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules access keys solely through RedisModule_OpenKey."
        }
        ael.Forbid(ref.component("datatypes")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules must not include internal data-type headers."
        }
        ael.Forbid(ref.component("cluster")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "External modules use RedisModule cluster APIs rather than cluster.h."
        }
    ]
}

ext.RedisOp(ref.component("example_modules"), "init_reference_module_abi") {
    exec_context = "main_thread"
    title = "Initialize reference modules strictly via redismodule.h"
    statement = "Calls RedisModule_Init(..., REDISMODULE_APIVER_1) in RedisModule_OnLoad to register commands, timers, server hooks, cluster receivers, and opaque dicts using only public redismodule.h function pointers and standard libc headers."
    calls = [
        ref.component("modules").operation("schedule_module_timer")
        ref.component("modules").operation("fork_module_child_and_hooks")
    ]
    effects = ["allocates"]
    preserves = [ref.invariant("module_abi_excludes_server_internals")]
}

ext.RedisOp(ref.component("example_modules"), "register_reference_datatype") {
    exec_context = "main_thread"
    title = "Register reference custom data type with RDB/AOF/free callbacks"
    statement = "Demonstrates opaque custom type persistence in hellotype.c by registering HelloTypeRdbLoad, HelloTypeRdbSave, HelloTypeAofRewrite, HelloTypeMemUsage, HelloTypeDigest, and HelloTypeFree strictly through RedisModule_CreateDataType."
    calls = [ref.component("modules").operation("register_module_datatype")]
    effects = ["allocates"]
    preserves = [ref.invariant("module_abi_excludes_server_internals")]
}

ext.RedisOp(ref.component("example_modules"), "run_reference_blocked_thread") {
    exec_context = "module_thread"
    handoff_from = "module_thread"
    handoff_to = "main_thread"
    handoff_channel = "RedisModule_BlockClient -> pthread -> RedisModule_ThreadSafeContextLock / RedisModule_UnblockClient"
    lock_discipline = "Worker pthreads in helloblock.c (HelloKeys_ThreadMain) acquire RedisModule_ThreadSafeContextLock strictly around RedisModule_Call(SCAN), release before reply formatting, and call RedisModule_UnblockClient; helloacl.c defers ACL authentication to main-thread HelloACL_Reply."
    title = "Exercise thread-safe GIL locking, async blocking, and ACL auth in reference modules"
    statement = "Validates background pthread handoff, GIL locking, disconnect cleanup, and asynchronous ACL client authentication strictly over the public redismodule.h ABI."
    calls = [
        ref.component("modules").operation("block_and_unblock_client")
        ref.component("modules").operation("lock_threadsafe_context")
    ]
    effects = ["blocking", "allocates"]
    preserves = [
        ref.invariant("module_abi_excludes_server_internals")
        ref.invariant("command_execution_serialized_on_main_thread")
    ]
}

ael.Decision("reference_modules_enforce_public_abi_boundary") {
    title = "Maintain src/modules/*.c as strict redismodule.h-only ABI canaries"
    statement = "Every reference module under src/modules/ includes exclusively ../redismodule.h and standard POSIX/libc headers, forbidding all internal Redis headers."
    rationale = "Compiling reference modules that exercise commands, custom data types, threads, timers, hooks, cluster messages, and ACLs guarantees the public ABI stays self-contained for external module authors."
    motivated_by = [
        ref.requirement("stable_c_module_extension_abi")
        ref.constraint("module_abi_header_isolation")
    ]
    governs = [ref.component("example_modules")]
    rejected_alternatives = {
        allow_internal_headers_in_samples = "Including server.h or internal container headers in reference modules hides missing public ABI symbols and breaks out-of-tree module builds."
    }
}

impl.Bind(ref.component("example_modules")) {
    owns = [impl.glob("src/modules/*.c")]
}

impl.Bind(ref.component("example_modules").operation("init_reference_module_abi")) {
    code = [
        impl.symbol("RedisModule_OnLoad", file = "src/modules/helloworld.c")
        impl.symbol("RedisModule_OnLoad", file = "src/modules/hellohook.c")
        impl.symbol("RedisModule_OnLoad", file = "src/modules/hellotimer.c")
    ]
    verified_by = [
        impl.file("tests/unit/moduleapi/basics.tcl", purpose = "Validates core public redismodule.h command and API behavior.")
        impl.file("tests/unit/moduleapi/hooks.tcl", purpose = "Validates public server-event hook registration via redismodule.h.")
        impl.file("tests/unit/moduleapi/timer.tcl", purpose = "Validates public timer registration via redismodule.h.")
    ]
}

impl.Bind(ref.component("example_modules").operation("register_reference_datatype")) {
    code = [impl.symbol("RedisModule_OnLoad", file = "src/modules/hellotype.c")]
    verified_by = [
        impl.file("tests/unit/moduleapi/datatype.tcl", purpose = "Validates custom module data type RDB/AOF callbacks via public ABI.")
    ]
}

impl.Bind(ref.component("example_modules").operation("run_reference_blocked_thread")) {
    code = [
        impl.symbol("HelloKeys_ThreadMain", file = "src/modules/helloblock.c")
        impl.symbol("HelloACL_ThreadMain", file = "src/modules/helloacl.c")
    ]
    verified_by = [
        impl.file("tests/unit/moduleapi/blockedclient.tcl", purpose = "Validates blocked client thread handoff and timeout/disconnect callbacks.")
        impl.file("tests/unit/moduleapi/auth.tcl", purpose = "Validates synchronous and asynchronous module ACL authentication.")
    ]
}
