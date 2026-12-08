import ael
import ael.impl
import ael.ref
import ext

ael.Component("module_api") {
    title = "Redis module ABI"
    runtime = "main_loop; module background threads only while holding moduleGIL (released between beforeSleep and afterSleep)"
    statement = "Implements the RedisModule_* C ABI: dynamic load/unload, contexts, keys API, RM_Call, custom types, blocking, threads, server events, and forks."
    implements = [ref.interface("module_abi")]
    uses = [
        ael.Use(ref.component("server")) { purpose = "call() for RM_Call, command table registration, alsoPropagate for RM_Replicate." }
        ael.Use(ref.component("keyspace")) { purpose = "Key open/read/write APIs operate on databases directly." }
        ael.Use(ref.component("networking")) { purpose = "Blocked clients, reply building, and fake clients." }
        ael.Use(ref.component("acl")) { purpose = "Module users, RM_ACLCheck*, and opt-in ACL checks in RM_Call." }
        ael.Use(ref.component("persistence")) { purpose = "Module type RDB/AOF callbacks and RM_Fork." }
        ael.Use(ref.component("cluster")) { purpose = "Cluster message bus and slot APIs." }
        ael.Use(ref.component("pubsub")) { purpose = "Keyspace notification subscriptions." }
        ael.Use(ref.component("libs")) { purpose = "rax, dict, sds, zmalloc behind RedisModule_Alloc." }
    ]
    forbids = [
        ael.Forbid(ref.component("modules")) { reason = "The ABI implementation must not depend on any particular module; modules depend on it." }
        ael.Forbid(ref.component("utils")) { reason = "Offline tooling is never linked into the server." }
    ]
    satisfies = [ref.requirement("module_extensibility")]
    preserves = [
        ref.invariant("main_thread_owns_dataset")
        ref.invariant("propagation_matches_execution")
        ref.invariant("single_snapshot_child")
        ref.invariant("module_api_lookup_by_name")
    ]
}

impl.Bind(ref.component("module_api")) {
    owns = [
        impl.glob("src/module.c", purpose = "Registers each RM_X as 'RedisModule_X' in server.moduleapi and implements module lifecycle, contexts, RM_Call, GIL, types, and filters.")
        impl.glob("src/redismodule.h", purpose = "Sole public C ABI header included by external modules; resolves RedisModule_* pointers by name.")
    ]
}

# --- Assumptions & Invariants ----------------------------------------------

ael.Assumption("modules_check_api_presence") {
    title = "Modules guard new API pointers"
    statement = "Modules compiled against a newer redismodule.h check RedisModule_X != NULL before calling APIs the running server may lack."
    if_broken = "A module calling an unavailable API dereferences a NULL function pointer and crashes the server."
}

ael.Invariant("module_api_lookup_by_name") {
    title = "Stable name-resolved module ABI"
    category = "consistency"
    statement = "Module API functions resolve by string name at RedisModule_Init, so existing names and C signatures never change meaning."
    description = "Adding new exported APIs is backwards-compatible; renaming, removing, or altering the C signature of an exported RedisModule_X silently breaks compiled modules."
    scope = [ref.interface("module_abi"), ref.component("module_api")]
    assumes = [ref.assumption("modules_check_api_presence"), ref.assumption("modules_are_trusted")]
}

impl.Bind(ref.invariant("module_api_lookup_by_name")) {
    verified_by = [impl.file("tests/unit/moduleapi/basics.tcl"), impl.file("tests/unit/moduleapi/misc.tcl")]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("module_api"), "module_registry") {
    title = "Loaded module registry"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    statement = "Loaded modules with their commands, custom data types, shared APIs, command filters, event subscriptions, and dlopen handles."
}

ext.RedisState(ref.component("module_api"), "module_gil") {
    title = "Module global interpreter lock"
    form = "model"
    persistence = "memory"
    access = "shared_write"
    concurrency = "mutex"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    phases = ["main_holds", "released"]
    transitions = [
        ael.Transition { from = "main_holds", to = "released", via = [ref.component("module_api").operation("gil")], condition = "end of beforeSleep" }
        ael.Transition { from = "released", to = "main_holds", via = [ref.component("module_api").operation("gil")], condition = "start of afterSleep" }
    ]
    statement = "moduleGIL mutex serializing module worker threads (RM_ThreadSafeContextLock) with main_loop command execution."
    preserves = [ref.invariant("main_thread_owns_dataset")]
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("module_api"), "load_module") {
    title = "Dynamic module load"
    interface = ref.interface("module_abi")
    executor = "main_loop"
    statement = "dlopens a shared library (RTLD_NOW|RTLD_LOCAL), invokes RedisModule_OnLoad, and rolls back all registrations on failure."
    writes = [ref.component("module_api").state("module_registry")]
    pre = ["Caller authorized (or boot loadmodule directive) and path points to a readable shared object."]
    post = ["Module commands, types, and hooks are active in module_registry, or rolled back cleanly on error."]
    errors = {
        NoOnLoad = "Shared object lacks RedisModule_OnLoad: dlclose and return error."
        OnLoadFailed = "OnLoad returned REDISMODULE_ERR: commands, shared APIs, and used APIs are unregistered and dlclosed."
    }
    effects = { has = ["io", "unsafe"] }
    satisfies = [ref.requirement("module_extensibility")]
}

impl.Bind(ref.component("module_api").operation("load_module")) {
    code = [
        impl.symbol("moduleLoad", file = "src/module.c", purpose = "dlopens shared object (RTLD_NOW|RTLD_LOCAL), invokes RedisModule_OnLoad, and rolls back registrations on failure.")
        impl.symbol("RM_GetApi", file = "src/module.c", purpose = "Resolves exported RedisModule_* function pointers by string name from server.moduleapi.")
        impl.symbol("moduleRegisterCoreAPI", file = "src/module.c", purpose = "Populates server.moduleapi mapping each 'RedisModule_X' string to its RM_X implementation.")
    ]
    verified_by = [impl.file("tests/unit/moduleapi/basics.tcl"), impl.file("tests/unit/moduleapi/infra.tcl")]
}

ext.RedisOp(ref.component("module_api"), "unload_module") {
    title = "Dynamic module unload"
    executor = "main_loop"
    statement = "Unloads a module only when it exports no custom data types, has no dependent modules using its APIs, and holds no blocked clients."
    writes = [ref.component("module_api").state("module_registry")]
    pre = ["Named module exists in module_registry."]
    post = ["Module OnUnload succeeded, commands/filters/hooks removed, and dlclose completed."]
    errors = {
        EBUSY = "Module exports custom data types (values may exist in keyspace or RDB)."
        EPERM = "Other loaded modules reference its exported APIs."
        EAGAIN = "Module still has active blocked clients."
        ECANCELED = "OnUnload returned REDISMODULE_ERR."
    }
}

impl.Bind(ref.component("module_api").operation("unload_module")) {
    code = [impl.symbol("moduleUnload", file = "src/module.c")]
    verified_by = [impl.file("tests/unit/moduleapi/infra.tcl")]
}

ext.RedisOp(ref.component("module_api"), "rm_call") {
    title = "Module RM_Call dispatch"
    interface = ref.interface("module_abi")
    executor = "main_loop"
    statement = "Executes a Redis command from a module through a fake client and call(), returning a structured CallReply."
    calls = [ref.component("server").operation("call"), ref.component("acl").operation("check_permissions"), ref.component("cluster").operation("route_command")]
    pre = ["Caller holds main_loop execution or moduleGIL with a valid RedisModuleCtx."]
    post = ["Returns non-NULL CallReply on execution (or NULL with errno set on validation/permission/cluster failure)."]
    errors = {
        EBADF = "Invalid format specifier."
        ENOENT = "Unknown command."
        EINVAL = "Wrong arity."
        ENOTSUP = "'C' flag requested but context has no ACL user."
        EACCES = "'C' flag and user lacks permission (logged with context 'module')."
        EPERM = "Cluster mode and key hashes to a non-local slot."
        EROFS = "Cluster down in read-only state and command writes."
        ENETDOWN = "Cluster is down."
    }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("module_api").operation("rm_call")) {
    code = [impl.symbol("RM_Call", file = "src/module.c", purpose = "Runs command filters then dispatches via fake client; format flags govern propagation ('!'/'A'/'R'), RESP version ('3'/'0'), and opt-in ACL checks ('C'), rejecting non-local cluster keys and never blocking.")]
    verified_by = [impl.file("tests/unit/moduleapi/misc.tcl"), impl.file("tests/unit/moduleapi/aclcheck.tcl"), impl.file("tests/unit/moduleapi/propagate.tcl")]
}

ext.RedisOp(ref.component("module_api"), "gil") {
    title = "Module GIL synchronization"
    executor = "main_loop"
    statement = "Acquires and releases moduleGIL around event-loop poll sleep and thread-safe module contexts, draining pending propagation on unlock."
    writes = [ref.component("module_api").state("module_gil")]
    pre = ["Main thread releases strictly at end of beforeSleep and reacquires at start of afterSleep; background threads lock via RM_ThreadSafeContextLock."]
    post = ["At most one thread accesses keyspace/server state at a time, and any effects queued in a thread-safe context propagate on unlock."]
    effects = { has = ["blocking"] }
    preserves = [ref.invariant("main_thread_owns_dataset")]
}

impl.Bind(ref.component("module_api").operation("gil")) {
    code = [
        impl.symbol("moduleAcquireGIL", file = "src/module.c")
        impl.symbol("moduleReleaseGIL", file = "src/module.c")
        impl.symbol("RM_ThreadSafeContextLock", file = "src/module.c")
        impl.symbol("RM_ThreadSafeContextUnlock", file = "src/module.c")
    ]
    verified_by = [impl.file("tests/unit/moduleapi/blockedclient.tcl")]
}

ext.RedisOp(ref.component("module_api"), "create_data_type") {
    title = "Register module data type"
    interface = ref.interface("module_abi")
    executor = "main_loop"
    statement = "Registers a custom module data type with a 9-character name and encoding version mapped to a 64-bit RDB_TYPE_MODULE_2 identifier."
    writes = [ref.component("module_api").state("module_registry")]
    pre = ["Called during RedisModule_OnLoad with unique 9-character charset name and valid encver."]
    post = ["Type handle returned and registered for RDB/AOF serialization and lookup by 64-bit ID."]
    errors = {
        NULLReturn = "Called outside OnLoad, invalid name, duplicate name, or encver out of range."
    }
}

impl.Bind(ref.component("module_api").operation("create_data_type")) {
    code = [
        impl.symbol("RM_CreateDataType", file = "src/module.c", purpose = "Registers rdb_load, rdb_save, aof_rewrite, defrag, and free callbacks at REDISMODULE_TYPE_METHOD_VERSION during OnLoad.")
        impl.symbol("moduleTypeLookupModuleByID", file = "src/module.c", purpose = "Resolves a 64-bit RDB_TYPE_MODULE_2 identifier back to its registered moduleType descriptor.")
    ]
    verified_by = [impl.file("tests/unit/moduleapi/datatype.tcl"), impl.file("tests/unit/moduleapi/testrdb.tcl")]
}

ext.RedisOp(ref.component("module_api"), "block_client") {
    title = "Module blocked client handoff"
    executor = "main_loop"
    statement = "Parks a client via RM_BlockClient or RM_BlockClientOnKeys and produces its reply later on main_loop inside moduleHandleBlockedClients."
    calls = [ref.component("networking").operation("block_client")]
    pre = ["Client is blockable (not inside MULTI or script) and supplies reply/timeout callbacks."]
    post = ["Unblocked client executes its reply callback on main_loop with full context and normal reply/propagation rules."]
}

impl.Bind(ref.component("module_api").operation("block_client")) {
    code = [impl.symbol("RM_BlockClient", file = "src/module.c"), impl.symbol("RM_UnblockClient", file = "src/module.c"), impl.symbol("moduleHandleBlockedClients", file = "src/module.c")]
    verified_by = [impl.file("tests/unit/moduleapi/blockonkeys.tcl"), impl.file("tests/unit/moduleapi/blockonbackground.tcl")]
}

ext.RedisOp(ref.component("module_api"), "fork") {
    title = "Module background fork"
    executor = "forked_child"
    handoff_from = "main_loop"
    statement = "RM_Fork spawns a module-owned child subject to the single exclusive fork child rule alongside RDB and AOF rewrite."
    calls = [ref.component("server").operation("fork_child")]
    pre = ["No exclusive fork child is currently active."]
    post = ["Child executes module work against a COW snapshot and parent invokes exit callback upon reaping."]
    errors = {
        EEXIST = "Another exclusive child is active; returns -1."
    }
    preserves = [ref.invariant("single_snapshot_child")]
}

impl.Bind(ref.component("module_api").operation("fork")) {
    code = [impl.symbol("RM_Fork", file = "src/module.c")]
    verified_by = [impl.file("tests/unit/moduleapi/fork.tcl")]
}

ext.RedisOp(ref.component("module_api"), "command_filters") {
    title = "Module command filters"
    executor = "main_loop"
    statement = "Invokes registered module command filters over argv prior to command lookup for client commands, script calls, and RM_Call."
    pre = ["At least one module command filter is registered."]
    post = ["All active filters have inspected or rewritten the command argument vector."]
}

impl.Bind(ref.component("module_api").operation("command_filters")) {
    code = [impl.symbol("moduleCallCommandFilters", file = "src/module.c", purpose = "Runs registered filters before command lookup so ACL checks and key extraction always observe post-filter argv.")]
    verified_by = [impl.file("tests/unit/moduleapi/commandfilter.tcl")]
}
