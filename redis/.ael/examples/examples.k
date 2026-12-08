import ael
import ael.impl
import ael.ref
import ext

ael.Component("modules") {
    title = "Example native modules"
    runtime = "shared objects loaded into redis-server via MODULE LOAD"
    statement = "Example modules demonstrating the public module ABI: commands, custom types, blocking, timers, hooks, ACL, and cluster messaging."
    consumes = [ref.interface("module_abi")]
    uses = [ael.Use(ref.component("module_api")) { purpose = "Every call resolves through RedisModule_* function pointers initialized by RedisModule_Init.", via = [ref.interface("module_abi")] }]
    forbids = [
        ael.Forbid(ref.component("lua")) { reason = "Example modules must not depend on server internals or vendored engines." }
    ]
}

impl.Bind(ref.component("modules")) {
    owns = [impl.glob("src/modules/**", purpose = "Standalone example modules built via src/modules/Makefile including only redismodule.h.")]
}

ext.RedisOp(ref.component("modules"), "example_onload") {
    title = "Example module OnLoad"
    interface = ref.interface("module_abi")
    executor = "main_loop"
    statement = "RedisModule_OnLoad entry of the hello-world example: initializes the ABI function table and registers its commands."
    pre = ["Loaded by redis-server via MODULE LOAD with compatible REDISMODULE_APIVER_1."]
    post = ["Returns REDISMODULE_OK after registering example commands."]
    errors = {
        REDISMODULE_ERR = "Returned when RedisModule_Init or command registration fails, causing redis-server to unload the module."
    }
}

impl.Bind(ref.component("modules").operation("example_onload")) {
    code = [impl.symbol("RedisModule_OnLoad", file = "src/modules/helloworld.c")]
}

ael.Component("utils") {
    title = "Offline tooling & generators"
    runtime = "offline developer and release tooling"
    statement = "Code generators, release scripts, install helpers, and standalone experiments never linked into production binaries."
    uses = [ael.Use(ref.component("libs")) { purpose = "Standalone simulations compile against dict.c and zmalloc." }]
}

impl.Bind(ref.component("utils")) {
    owns = [impl.glob("utils/**", purpose = "Command table generator (generate-command-code.py -> src/commands.c), release scripts, and standalone LRU/LFU/rehash/tracking simulations.")]
}
