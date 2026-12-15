import ael
import ael.impl
import ael.ref

_host = ref.component("modules")
_lua = ref.component("scripting")
_vec = ref.component("vectors")

ael.Requirement("extensions") {
    title = "Native extensions"
    statement = "Module authors can register commands and callbacks and operators can unload eligible dynamic extensions when their resources permit."
}

ael.Interface("module_api") {
    title = "Redis module API"
    statement = "Extensions use opaque handles and named API functions to register callbacks and interact with server data."
    mechanism = "plugin"
    compatibility = "RedisModule_Init resolves API pointers through the host. Module data type method tables carry a separate version."
}

impl.Bind(ref.interface("module_api")) {
    code = [impl.file("src/redismodule.h"), impl.symbol("RM_GetApi", file="src/module.c")]
}

ael.Decision("module_boundary") {
    title = "Resolve module APIs by name"
    statement = "The example modules and vector extension use the public module header and keep private server declarations outside their implementations."
    rationale = "Redis exposes RedisModule_ function pointers backed by RM_ implementations. Distinct names prevent the dynamic linker from overriding module pointers with executable symbols."
    governs = [_host, ref.component("examples"), _vec]
    rejected_alternatives = {matching_symbols = "Identically named exported functions and module pointer variables can collide during dynamic linking."}
}

ael.Invariant("module_lifetime") {
    title = "Live module resources"
    statement = "Ordinary module unload cannot unregister a module with blocked clients, outstanding timers or retained reply buffers."
    scope = [_host.operation("unload")]
}

impl.Bind(ref.invariant("module_lifetime")) {
    verified_by = [
        impl.file("tests/unit/moduleapi/moduleauth.tcl", purpose="Checks a blocked authentication prevents unloading its owner while unrelated modules unload.")
        impl.file("tests/unit/moduleapi/timer.tcl", purpose="Checks refusal while a timer is live and success after firing or cancellation.")
        impl.file("tests/unit/moduleapi/reply.tcl", purpose="Checks OnUnload can create a blocking buffer or release a retained one.")
    ]
}

ael.Operation(_host, "unload") {
    title = "Unload a dynamic module"
    statement = "Redis checks dependencies, invokes optional teardown and checks owned buffers before unregistering the module and closing its library."
    description = "OnUnload can release or create reply buffers. Performing the last check before the callback could leave a dangling pointer after unload."
    errors = {
        ineligible = "Built-ins and ordinary modules exporting data types cannot be unloaded through MODULE UNLOAD."
        busy = "Release dependent API consumers, blocked clients, timers and buffers before retrying."
        veto = "A failing teardown callback cancels unloading. Its own side effects can remain."
    }
    satisfies = [ref.requirement("extensions")]
    preserves = [ref.invariant("module_lifetime")]
}

impl.Bind(_host.operation("unload")) {
    code = [impl.symbol("moduleUnload")]
    verified_by = [impl.file("tests/unit/moduleapi/moduleconfigs.tcl", purpose="Checks unloading removes module settings and reloading restores their declared defaults.")]
    unverified = [impl.Gap {reason = "The lifetime checks do not establish that a teardown veto leaves the module callable."}]
}

ael.Requirement("programmability") {
    title = "Server-side programmability"
    statement = "Applications execute Lua scripts and deploy named function libraries for repeated operations close to the data."
}

ael.State(_lua, "libraries") {
    title = "Registered function libraries"
    statement = "The active library context maps library names and globally callable function names to their engine implementations."
    form = "store"
    concurrency = "single_owner"
}

ael.Operation(_lua, "replace") {
    title = "Replace a function library"
    statement = "FUNCTION LOAD REPLACE publishes a compiled library only after checking registrations and name conflicts with other libraries."
    reads = [_lua.state("libraries")]
    writes = [_lua.state("libraries")]
    description = "Unlink the original temporarily so the candidate can reuse its names. Release the original only after linking the replacement."
    errors = {invalid_candidate = "On compilation failure, no registered functions or a name conflict, discard the candidate and relink the original."}
    satisfies = [ref.requirement("programmability")]
}

impl.Bind(_lua.operation("replace")) {
    code = [impl.symbol("functionsCreateWithLibraryCtx")]
    verified_by = [impl.file("tests/unit/functions.tcl", purpose="Calls the original after a compile failure and both existing functions after a cross-library name collision.")]
    unverified = [impl.Gap {reason = "Calling only old names would miss a unique function leaked from a rejected candidate."}]
}

ael.Operation(_lua, "interrupt") {
    title = "Interrupt a busy execution"
    statement = "SCRIPT KILL and FUNCTION KILL request interruption of eligible executions of the matching kind."
    description = "A timeout permits intervention. The write flag is set before cluster validation and dispatch, so even a rejected write can make the execution unkillable."
    errors = {
        NOTBUSY = "There is no running script or function."
        UNKILLABLE = "Replication-originated or write-dirty executions must continue. Redis cannot roll back earlier script writes."
    }
    satisfies = [ref.requirement("programmability")]
}

impl.Bind(_lua.operation("interrupt")) {
    code = [impl.symbol("scriptCall"), impl.symbol("scriptKill")]
    verified_by = [impl.file("tests/unit/scripting.tcl", purpose="Kills a timed-out read-only loop and checks UNKILLABLE followed by BUSY after SET.")]
    unverified = [impl.Gap {reason = "A successful SET does not exercise a write rejected after the dirty flag was set or a replication-originated script."}]
}

ael.Requirement("vector_search") {
    title = "Vector similarity search"
    statement = "Applications store named embeddings with attributes and retrieve approximate neighbors with similarity scores in vector-enabled builds."
}

ael.State(_vec, "index") {
    title = "Vector set index"
    statement = "A vector set ties member names and attributes to graph nodes under a distinct set instance ID."
    form = "store"
}

ael.Operation(_vec, "insert") {
    title = "Commit a vector insertion"
    statement = "VADD can prepare neighbors in the background and revalidates the target set and member before committing on the main thread."
    reads = [_vec.state("index")]
    writes = [_vec.state("index")]
    description = "For CAS, reopen the key and check type, instance ID and member absence. A stale target returns success without inserting or propagating. An unusable plan on a valid target falls back to synchronous insertion."
    satisfies = [ref.requirement("vector_search")]
}

impl.Bind(_vec.operation("insert")) {
    code = [impl.symbol("VADD_RedisCommand"), impl.symbol("VADD_CASReply")]
    verified_by = [impl.symbol("VAddCASSetAttrAccounting::test", file="modules/vector-sets/tests/vadd_cas_setattr.py", purpose="Checks CAS insertion and attribute accounting across reload.")]
    unverified = [impl.Gap {reason = "A successful uncontended insertion would miss stale completion overwriting a recreated set or propagating a discarded change."}]
}

ael.Decision("ordered_vector_replay") {
    title = "Keep vector replay ordered"
    statement = "Redis disables asynchronous VADD preparation during replicated execution, Lua calls and MULTI execution."
    rationale = "A background result can arrive after a later deletion. Replicas need the primary's add and delete order, and nested callers need synchronous completion."
    governs = [_vec.operation("insert")]
    rejected_alternatives = {async_replay = "Different worker completion times could leave primary and replica membership inconsistent."}
}

ael.Operation(_vec, "search") {
    title = "Search vector neighbors"
    statement = "VSIM searches the graph for similar members and can return scores alongside the member names."
    reads = [_vec.state("index")]
    satisfies = [ref.requirement("vector_search")]
}

impl.Bind(_vec.operation("search")) {
    code = [impl.symbol("VSIM_RedisCommand"), impl.symbol("VSIM_execute")]
    verified_by = [impl.symbol("BasicSimilarity::test", file="modules/vector-sets/tests/basic_similarity.py", purpose="Checks two high similarity scores and a lower score for a dissimilar vector.")]
    unverified = [impl.Gap {reason = "Converting three results to a dictionary cannot detect ranking errors or poor recall on larger indexes."}]
}
