import ael
import ael.impl
import ael.ref
import ext

ael.Component("modules") {
    runtime = "in_process_c_plugin_runtime"
    title = "Redis Modules C ABI and dynamic plugin runtime (modules)"
    statement = "Defines the stable opaque redismodule.h C ABI and implements dynamic module loading, command/datatype/RDB/defrag registration, RM_Call, blocked module clients, module fork children, GIL thread-safe contexts, and server event hooks."
    implements = [ref.interface("redis_module_c_abi")]
    consumes = [ref.interface("rdb_binary_format")]
    satisfies = [ref.requirement("stable_c_module_extension_abi")]
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("module_abi_excludes_server_internals")
        ref.invariant("module_gil_serializes_threadsafe_mutations")
        ref.invariant("module_unload_guards_active_resources")
        ref.invariant("module_fork_shares_single_child_slot")
        ref.invariant("module_blocked_wakeup_pipe_thread_safe")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Registers module commands, hooks, timers, and server events into global server state via server.h."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Uses monotonic.h timers for module timer queues and execution metrics."
        }
        ael.Use(ref.component("networking")) {
            purpose = "Captures structured RM_Call replies via call_reply.h and integrates blocked module clients."
        }
        ael.Use(ref.component("rdb")) {
            via = [ref.interface("rdb_binary_format")]
            purpose = "Persists and loads custom module data types and AUX sections through rdb.h."
        }
        ael.Use(ref.component("cluster")) {
            purpose = "Exposes cluster messaging, node introspection, and key-slot APIs to modules via cluster.h."
        }
        ael.Use(ref.component("observability")) {
            purpose = "Records slowlog entries for module commands via slowlog.h."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("example_modules")) {
            per = [ref.constraint("module_abi_header_isolation")]
            reason = "The module runtime defines the ABI consumed by external modules, never the reverse."
        }
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Server module runtime never depends on standalone CLI binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Server module runtime never depends on offline utilities."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Module runtime stays decoupled from Sentinel monitoring."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Module runtime never invokes offline RDB checker CLI."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Module runtime never invokes offline AOF repair CLI."
        }
    ]
}

ael.Interface("redis_module_c_abi") {
    mechanism = "plugin"
    compatibility = "REDISMODULE_APIVER_1 opaque function-pointer table initialized via RedisModule_Init; additive backward-compatible ABI with versioned RedisModuleTypeMethods (v1..v4)."
    title = "Stable Redis Modules opaque C ABI (redismodule.h)"
    statement = "Public plugin boundary isolating loadable shared objects from server.h internals while exposing commands, opaque keys, custom data types, timers, GIL thread-safe contexts, blocked clients, forks, auth, and server event hooks."
    preserves = [
        ref.invariant("module_abi_excludes_server_internals")
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("module_gil_serializes_threadsafe_mutations")
    ]
}

ext.RedisConfig(ref.component("modules"), "enable_module_command") {
    config_name = "enable-module-command"
    set_at = "boot"
    values = ["no", "yes", "local"]
    default = "no"
    mutable_flags = "protected"
    security_note = "Gates runtime MODULE LOAD/UNLOAD execution via allowProtectedAction; defaults to no because loading shared objects runs arbitrary native code inside redis-server."
    title = "Runtime MODULE command gate (enable-module-command)"
    statement = "Immutable boot-time policy controlling whether clients may execute protected MODULE commands (no, local connections only, or yes)."
}

ext.RedisConfig(ref.component("modules"), "loadmodule") {
    config_name = "loadmodule"
    set_at = "boot"
    mutable_flags = "protected"
    security_note = "Boot-time directive queuing shared objects into server.loadmodule_queue for dlopen and RedisModule_OnLoad execution; never mutable via CONFIG SET."
    title = "Boot-time module loader directive (loadmodule)"
    statement = "Queues shared object paths and module arguments during startup configuration to be loaded by moduleLoadFromQueue before serving traffic."
}

ael.Invariant("module_gil_serializes_threadsafe_mutations") {
    category = "safety"
    title = "Background module threads serialize all server mutations under moduleGIL"
    statement = "Background module threads must call RM_ThreadSafeContextLock (non-reentrant, asserting server.module_ctx_nesting == 0) before touching keyspace or invoking RM_Call; RM_ThreadSafeContextUnlock decrements module_ctx_nesting and flushes propagatePendingCommands() before releasing pthread_mutex_t moduleGIL."
    scope = [ref.component("modules")]
}

ael.Invariant("module_unload_guards_active_resources") {
    category = "safety"
    title = "moduleUnload refuses to dlclose modules with active types, dependents, or blocked clients"
    statement = "moduleUnload rejects unloading with EBUSY when module->types is non-empty, EPERM when module->usedby is non-empty, EAGAIN when module->blocked_clients > 0, or ECANCELED when RedisModule_OnUnload returns REDISMODULE_ERR, preventing dangling callbacks and type pointers."
    scope = [ref.component("modules")]
}

ael.Invariant("module_fork_shares_single_child_slot") {
    category = "safety"
    title = "Module forks enforce single-child exclusivity with BGSAVE and BGREWRITEAOF"
    statement = "RM_Fork allocates CHILD_TYPE_MODULE through redisFork so at most one background fork child exists server-wide, and RM_ExitFromChild/RM_KillForkChild report COW metrics and reset moduleForkInfo cleanly."
    scope = [ref.component("modules")]
    assumes = [ref.assumption("fork_copy_on_write_semantics")]
}

ael.Invariant("module_blocked_wakeup_pipe_thread_safe") {
    category = "safety"
    title = "Cross-thread client unblocking hands off replies strictly via mutex queue and wakeup pipe"
    statement = "moduleUnblockClientByHandle pushes unblocked handles onto moduleUnblockedClients under moduleUnblockedClientsMutex and writes a wakeup byte to server.module_blocked_pipe[1]; moduleHandleBlockedClients drains handles on the main thread, releasing the mutex before invoking reply_callback and skipping replies if bc->client is NULL after timeout or disconnect."
    scope = [ref.component("modules")]
}

ext.RedisState(ref.component("modules"), "loaded_modules_registry") {
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    phases = ["unloaded", "loaded", "pinned_by_types"]
    transitions = [
        ael.Transition {
            from = "unloaded"
            to = "loaded"
            via = [ref.component("modules").operation("load_or_unload_module")]
            condition = "dlopen(RTLD_NOW|RTLD_LOCAL) and RedisModule_OnLoad return REDISMODULE_OK"
        }
        ael.Transition {
            from = "loaded"
            to = "unloaded"
            via = [ref.component("modules").operation("load_or_unload_module")]
            condition = "moduleUnload checks pass (zero types, zero dependents, zero blocked clients), RedisModule_OnUnload succeeds, and dlclose completes"
        }
        ael.Transition {
            from = "loaded"
            to = "pinned_by_types"
            via = [ref.component("modules").operation("register_module_datatype")]
            condition = "RM_CreateDataType appends a custom moduleType to module->types, pinning the module against unload (EBUSY)"
        }
    ]
    title = "Loaded modules dictionary (modules)"
    statement = "Registry of dynamically loaded RedisModule structs, dlopen handles, registered commands, custom data types, shared APIs, and event subscriptions."
    preserves = [ref.invariant("module_unload_guards_active_resources")]
}

ext.RedisState(ref.component("modules"), "module_gil_and_blocked_queue") {
    form = "pool"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    phases = ["unlocked", "gil_held", "unblock_pending"]
    transitions = [
        ael.Transition {
            from = "unlocked"
            to = "gil_held"
            via = [ref.component("modules").operation("lock_threadsafe_context")]
            condition = "worker thread acquires moduleGIL and increments server.module_ctx_nesting"
        }
        ael.Transition {
            from = "gil_held"
            to = "unlocked"
            via = [ref.component("modules").operation("lock_threadsafe_context")]
            condition = "worker thread flushes propagatePendingCommands() and unlocks moduleGIL"
        }
        ael.Transition {
            from = "unlocked"
            to = "unblock_pending"
            via = [ref.component("modules").operation("block_and_unblock_client")]
            condition = "RM_UnblockClient enqueues handle under moduleUnblockedClientsMutex and writes server.module_blocked_pipe[1]"
        }
        ael.Transition {
            from = "unblock_pending"
            to = "unlocked"
            via = [ref.component("modules").operation("block_and_unblock_client")]
            condition = "main thread moduleHandleBlockedClients drains pipe and runs reply_callback"
        }
    ]
    title = "Module GIL and cross-thread blocked-client wakeup queue"
    statement = "Synchronization boundary pairing pthread_mutex_t moduleGIL (for thread-safe server access) with moduleUnblockedClientsMutex + server.module_blocked_pipe (for lock-free main-loop wakeup)."
    preserves = [
        ref.invariant("module_gil_serializes_threadsafe_mutations")
        ref.invariant("module_blocked_wakeup_pipe_thread_safe")
    ]
}

ext.RedisState(ref.component("modules"), "module_timers_rax") {
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    title = "Coalesced module timer radix tree (Timers)"
    statement = "Radix tree mapping unique big-endian microsecond expiration timestamps to RedisModuleTimer entries, serviced by one coalesced ae time event (aeTimer)."
}

ext.RedisOp(ref.component("modules"), "load_or_unload_module") {
    interface = ref.interface("redis_module_c_abi")
    exec_context = "main_thread"
    title = "Dynamically load or safely unload a native Redis module"
    statement = "Verifies execute permissions, dlopen(RTLD_NOW|RTLD_LOCAL)s the shared object, runs RedisModule_OnLoad (rolling back registered commands and shared APIs on error), or unloads via RedisModule_OnUnload + dlclose after confirming zero active types, API dependents, or blocked clients."
    reads = [ref.component("modules").state("loaded_modules_registry")]
    writes = [ref.component("modules").state("loaded_modules_registry")]
    effects = ["io", "allocates"]
    errors = {
        LoadFailure = "Cleans up partially registered commands/APIs, calls dlclose, and returns C_ERR when permissions, dlopen, RedisModule_OnLoad lookup, or init fails."
        UnloadBlocked = "Returns C_ERR with errno EBUSY (registered types), EPERM (API dependents), EAGAIN (blocked clients), ENOENT (unknown name), or ECANCELED (OnUnload rejected)."
    }
    preserves = [
        ref.invariant("module_unload_guards_active_resources")
        ref.invariant("module_abi_excludes_server_internals")
    ]
}

ext.RedisOp(ref.component("modules"), "lock_threadsafe_context") {
    interface = ref.interface("redis_module_c_abi")
    exec_context = "module_thread"
    handoff_from = "module_thread"
    handoff_to = "main_thread"
    handoff_channel = "pthread_mutex_t moduleGIL + propagatePendingCommands() flushed before unlock"
    lock_discipline = "Non-reentrant acquisition of pthread_mutex_t moduleGIL via RM_ThreadSafeContextLock (asserts server.module_ctx_nesting == 0); must never block on external I/O while held; RM_ThreadSafeContextUnlock decrements nesting and calls propagatePendingCommands() before releasing moduleGIL."
    title = "Acquire and release moduleGIL for thread-safe background server access"
    statement = "Serializes background module thread keyspace access and RM_Call invocations against the main event loop and flushes batched command propagation upon unlock."
    reads = [ref.component("modules").state("module_gil_and_blocked_queue")]
    writes = [ref.component("modules").state("module_gil_and_blocked_queue")]
    effects = ["blocking"]
    preserves = [
        ref.invariant("command_execution_serialized_on_main_thread")
        ref.invariant("module_gil_serializes_threadsafe_mutations")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ext.RedisOp(ref.component("modules"), "block_and_unblock_client") {
    interface = ref.interface("redis_module_c_abi")
    exec_context = "module_thread"
    handoff_from = "module_thread"
    handoff_to = "main_thread"
    handoff_channel = "moduleUnblockedClients list + server.module_blocked_pipe[1]->[0] readable ae event"
    lock_discipline = "Acquire pthread_mutex_t moduleUnblockedClientsMutex strictly while mutating moduleUnblockedClients and signaling module_blocked_pipe; always release before invoking reply_callback on the main thread in moduleHandleBlockedClients."
    title = "Block client for async module work and wake main thread on completion"
    statement = "Suspends a client via RM_BlockClient or RM_BlockClientOnKeys, accepts thread-safe RM_UnblockClient handoffs over the mutex-guarded queue and wakeup pipe, and executes reply/timeout/free callbacks strictly on the main thread."
    reads = [ref.component("modules").state("module_gil_and_blocked_queue")]
    writes = [ref.component("modules").state("module_gil_and_blocked_queue")]
    effects = ["blocking", "io", "allocates"]
    preserves = [ref.invariant("module_blocked_wakeup_pipe_thread_safe")]
}

ext.RedisOp(ref.component("modules"), "register_module_datatype") {
    interface = ref.interface("redis_module_c_abi")
    exec_context = "main_thread"
    title = "Register custom module data type with versioned RDB/AOF/defrag callbacks"
    statement = "Encodes a unique 9-character base64 type ID (rejecting reserved AAAAAAAAA and duplicates), binds versioned v1..v4 callbacks (rdb_load, rdb_save, aof_rewrite, aux_load/save, free_effort, unlink, copy, defrag), and pins the owning module against unload."
    reads = [ref.component("modules").state("loaded_modules_registry")]
    writes = [ref.component("modules").state("loaded_modules_registry")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    errors = {
        InvalidOrDuplicateType = "Returns NULL if name encoding is invalid, reserved, duplicate, or typemethods version is 0."
    }
    preserves = [
        ref.invariant("module_unload_guards_active_resources")
        ref.invariant("module_abi_excludes_server_internals")
    ]
}

ext.RedisOp(ref.component("modules"), "schedule_module_timer") {
    interface = ref.interface("redis_module_c_abi")
    exec_context = "main_thread"
    title = "Schedule and fire coalesced module timers on the main event loop"
    statement = "Inserts a unique big-endian microsecond expiration entry into the Timers radix tree, refreshes the single coalesced ae time event when the new entry becomes earliest, and dispatches expired callbacks on the main thread via moduleTimerHandler."
    reads = [ref.component("modules").state("module_timers_rax")]
    writes = [ref.component("modules").state("module_timers_rax")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
}

ext.RedisOp(ref.component("modules"), "fork_module_child_and_hooks") {
    interface = ref.interface("redis_module_c_abi")
    exec_context = "main_or_fork_child"
    handoff_to = "fork_child"
    handoff_channel = "redisFork(CHILD_TYPE_MODULE) + child_info_pipe COW heartbeat + waitpid ModuleForkDoneHandler"
    cow_safe = True
    title = "Fork COW module child and wire module auth, event hooks, and replication"
    statement = "Spawns an exclusive CHILD_TYPE_MODULE COW background child via RM_Fork (reporting progress via RM_SendChildHeartbeat and reaping via ModuleForkDoneHandler), authenticates clients via RM_AuthenticateClientWithACLUser/User, subscribes to server lifecycle events via RM_SubscribeToServerEvent, and propagates deterministic write effects via RM_Replicate."
    reads = [ref.component("modules").state("loaded_modules_registry")]
    writes = [ref.component("modules").state("loaded_modules_registry")]
    effects = ["io", "blocking", "allocates"]
    errors = {
        ForkBusyOrFailed = "RM_Fork returns -1 when another background child is active or OS fork(2) fails."
        AuthDisabledOrUnknownUser = "RM_AuthenticateClientWithACLUser/User returns REDISMODULE_ERR if the target ACL user does not exist or is disabled."
    }
    preserves = [
        ref.invariant("module_fork_shares_single_child_slot")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ael.Flow("module_background_thread_and_unblock_flow") {
    mode = "pipeline"
    trigger = ref.component("modules").operation("block_and_unblock_client")
    title = "Module blocked client, background GIL execution, and main-thread reply flow"
    statement = "A module command blocks a client and hands the handle to a background pthread; the worker acquires moduleGIL only around server calls, flushes propagation on unlock, and signals the wakeup pipe so the main thread replies safely."
    steps = [
        ael.Step(ref.component("modules").operation("block_and_unblock_client")) {
            action = "Main thread calls RM_BlockClient and passes RedisModuleBlockedClient handle to a worker pthread."
        }
        ael.Step(ref.component("modules").operation("lock_threadsafe_context")) {
            action = "Worker acquires moduleGIL via RM_ThreadSafeContextLock, runs RM_Call/keyspace mutations, flushes propagation on unlock, and wakes the main thread via RM_UnblockClient."
        }
    ]
    preserves = [
        ref.invariant("module_gil_serializes_threadsafe_mutations")
        ref.invariant("module_blocked_wakeup_pipe_thread_safe")
        ref.invariant("command_execution_serialized_on_main_thread")
    ]
}

ael.Decision("opaque_function_pointer_abi_over_direct_symbols") {
    title = "Expose Redis module APIs through opaque redismodule.h function pointers"
    statement = "Loadable modules compile solely against redismodule.h and resolve API entry points dynamically inside RedisModule_Init (REDISMODULE_APIVER_1) rather than linking against internal server.h symbols or struct layouts."
    rationale = "Preserves binary ABI stability across Redis releases even as internal robj, client, and redisServer structs evolve."
    motivated_by = [
        ref.requirement("stable_c_module_extension_abi")
        ref.constraint("module_abi_header_isolation")
    ]
    governs = [
        ref.component("modules")
        ref.interface("redis_module_c_abi")
    ]
    rejected_alternatives = {
        link_against_server_headers = "Direct inclusion of server.h couples external module binaries to internal struct offsets and breaks compatibility on every internal refactor."
    }
}

ael.Decision("forbid_unloading_datatype_modules") {
    title = "Pin modules registering custom data types against runtime MODULE UNLOAD"
    statement = "moduleUnload returns EBUSY if module->types is non-empty rather than scanning and deleting all keys of that custom type."
    rationale = "Keys of a custom moduleType may live across all DBs, in-flight RDB/AOF fork children, or lazyfree queues; unloading the code providing free/rdb_save callbacks would cause use-after-free crashes or silent data destruction."
    motivated_by = [ref.invariant("module_unload_guards_active_resources")]
    governs = [
        ref.component("modules").operation("load_or_unload_module")
        ref.component("modules").operation("register_module_datatype")
    ]
    rejected_alternatives = {
        scan_and_delete_module_keys_on_unload = "Blocking O(N) keyspace purge risks data loss and still cannot safely invalidate in-flight fork children."
    }
}

ael.Decision("single_coalesced_ae_timer_over_rax") {
    title = "Multiplex all module timers through one Timers radix tree and one ae timer"
    statement = "RM_CreateTimer inserts timers keyed by big-endian expiration microsecond into a single radix tree and maintains at most one aeCreateTimeEvent pointing at the earliest entry."
    rationale = "ae stores time events in an unsorted linked list; coalescing module timers into rax keeps timer scheduling and expiration sub-linear even with thousands of module timers."
    motivated_by = [ref.constraint("single_threaded_core_event_loop")]
    governs = [
        ref.component("modules").operation("schedule_module_timer")
        ref.component("modules").state("module_timers_rax")
    ]
    rejected_alternatives = {
        one_ae_time_event_per_module_timer = "Registering each module timer directly with ae degrades processTimeEvents to O(N) per event-loop tick."
    }
}

impl.Bind(ref.component("modules")) {
    owns = [
        impl.glob("src/module.c")
        impl.glob("src/redismodule.h")
    ]
}

impl.Bind(ref.interface("redis_module_c_abi")) {
    code = [
        impl.symbol("REDISMODULE_APIVER_1", file = "src/redismodule.h")
        impl.symbol("REDISMODULE_TYPE_METHOD_VERSION", file = "src/redismodule.h")
    ]
}

impl.Bind(ref.component("modules").operation("load_or_unload_module")) {
    code = [impl.symbol("moduleLoad", file = "src/module.c")]
    verified_by = [
        impl.file("tests/unit/moduleapi/basics.tcl", purpose = "Exercises module load, command registration, and core ABI behavior.")
        impl.file("tests/unit/moduleapi/infra.tcl", purpose = "Exercises MODULE LOAD/UNLOAD lifecycle, error handling, and reload constraints.")
    ]
}

impl.Bind(ref.component("modules").operation("lock_threadsafe_context")) {
    code = [impl.symbol("RM_ThreadSafeContextLock", file = "src/module.c")]
    verified_by = [
        impl.file("tests/unit/moduleapi/blockonbackground.tcl", purpose = "Verifies background thread GIL locking, RM_Call serialization, and pending-command propagation on unlock.")
    ]
}

impl.Bind(ref.component("modules").operation("block_and_unblock_client")) {
    code = [impl.symbol("moduleHandleBlockedClients", file = "src/module.c")]
    verified_by = [
        impl.file("tests/unit/moduleapi/blockedclient.tcl", purpose = "Verifies RM_BlockClient, background unblock, timeout, disconnect, and abort cleanup.")
        impl.file("tests/unit/moduleapi/blockonkeys.tcl", purpose = "Verifies RM_BlockClientOnKeys readiness wakeup and key-unblock behavior.")
    ]
}

impl.Bind(ref.component("modules").operation("register_module_datatype")) {
    code = [impl.symbol("RM_CreateDataType", file = "src/module.c")]
    verified_by = [
        impl.file("tests/unit/moduleapi/datatype.tcl", purpose = "Verifies custom module data type registration, RDB/AOF callbacks, and unload protection.")
        impl.file("tests/unit/moduleapi/testrdb.tcl", purpose = "Verifies module RDB AUX load/save and custom type persistence.")
        impl.file("tests/unit/moduleapi/defrag.tcl", purpose = "Verifies v3/v4 module data type active defragmentation callbacks.")
    ]
}

impl.Bind(ref.component("modules").operation("schedule_module_timer")) {
    code = [impl.symbol("RM_CreateTimer", file = "src/module.c")]
    verified_by = [
        impl.file("tests/unit/moduleapi/timer.tcl", purpose = "Verifies coalesced module timer ordering, firing, info, and stop semantics.")
    ]
}

impl.Bind(ref.component("modules").operation("fork_module_child_and_hooks")) {
    code = [impl.symbol("RM_Fork", file = "src/module.c")]
    verified_by = [
        impl.file("tests/unit/moduleapi/fork.tcl", purpose = "Verifies RM_Fork single-child mutual exclusion, child exit/kill, and done handler.")
        impl.file("tests/unit/moduleapi/auth.tcl", purpose = "Verifies module client ACL authentication and revocation.")
        impl.file("tests/unit/moduleapi/hooks.tcl", purpose = "Verifies module server event subscriptions and lifecycle hooks.")
        impl.file("tests/unit/moduleapi/propagate.tcl", purpose = "Verifies RM_Replicate deterministic effects propagation to AOF and replicas.")
    ]
}

impl.Bind(ref.invariant("module_gil_serializes_threadsafe_mutations")) {
    verified_by = [
        impl.file("tests/unit/moduleapi/blockonbackground.tcl", purpose = "Verifies moduleGIL serialization and propagation on RM_ThreadSafeContextUnlock.")
    ]
}

impl.Bind(ref.invariant("module_unload_guards_active_resources")) {
    verified_by = [
        impl.file("tests/unit/moduleapi/datatype.tcl", purpose = "Verifies modules exporting custom data types cannot be unloaded while active.")
        impl.file("tests/unit/moduleapi/infra.tcl", purpose = "Verifies moduleUnload enforces dependency and blocked-client guards.")
    ]
}

impl.Bind(ref.invariant("module_fork_shares_single_child_slot")) {
    verified_by = [
        impl.file("tests/unit/moduleapi/fork.tcl", purpose = "Verifies RM_Fork rejects concurrent forks and cleans up on exit or RM_KillForkChild.")
    ]
}

impl.Bind(ref.invariant("module_blocked_wakeup_pipe_thread_safe")) {
    verified_by = [
        impl.file("tests/unit/moduleapi/blockedclient.tcl", purpose = "Verifies cross-thread RM_UnblockClient wakeup, disconnect handling, and main-thread reply delivery.")
    ]
}
