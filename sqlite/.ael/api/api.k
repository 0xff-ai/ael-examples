"""Public C API: library lifecycle, connections, busy handling, interrupts, checkpoint/WAL hooks, function and
collation registration, limits/configuration, and loadable-extension ABI.
"""
import ael
import ael.impl
import ael.ref
import ext

ael.Interface("c_api") {
    title = "SQLite C API"
    mechanism = "api"
    compatibility = "Stable C ABI for SQLite 3 (sqlite3.h generated from src/sqlite.h.in): functions are added, never removed or changed incompatibly; _v2/_v3 variants carry new behavior."
    statement = "The sqlite3_* C interface: sqlite3_open_v2, sqlite3_prepare_v2/v3, sqlite3_step, sqlite3_finalize, sqlite3_close_v2, configuration, hooks, and error reporting."
    description = "sqlite3_initialize must precede other calls except pre-init configuration APIs, and invalid handles return SQLITE_MISUSE when API armor is enabled."
    preserves = [ref.invariant("serialized_connection_mutex")]
}

impl.Bind(ref.interface("c_api")) {
    code = [
        impl.symbol("sqlite3_open_v2", file = "src/main.c")
        impl.symbol("sqlite3_close_v2", file = "src/main.c")
        impl.file("src/sqlite.h.in", purpose = "Source template for the public sqlite3.h header (file-anchored because ownership globs only claim indexed source files).")
    ]
}

ael.Interface("extension_abi") {
    title = "Loadable extension ABI"
    mechanism = "plugin"
    compatibility = "sqlite3_api_routines only grows at the end; extensions compiled against older sqlite3ext.h keep working with newer libraries."
    statement = "Loadable-extension ABI: an entry point sqlite3_extension_init(db, pzErrMsg, pApi) that calls the library only through the sqlite3_api_routines function-pointer table defined in sqlite3ext.h."
}

impl.Bind(ref.interface("extension_abi")) {
    code = [impl.symbol("sqlite3Apis", file = "src/loadext.c"), impl.symbol("sqlite3_api_routines", file = "src/sqlite3ext.h")]
}

# --- Components ----------------------------------------------------------------

ael.Component("c_api") {
    title = "C API layer"
    parent = ref.component("sqlite_core")
    runtime = "any application thread; each call enters the connection mutex (serialized mode) or relies on the application (multi-thread mode)"
    statement = "Implements sqlite3_initialize/config, connection open/close with zombie deferral, busy handling, interrupts, WAL checkpoint and hook APIs, function/collation registration, limits, error reporting, and extension loading."
    implements = [ref.interface("c_api"), ref.interface("extension_abi")]
    uses = [
        ael.Use(ref.component("schema")) { purpose = "sqlite3_prepare* and schema reset." }
        ael.Use(ref.component("vdbe")) { purpose = "sqlite3_exec steps statements; close finalizes them." }
        ael.Use(ref.component("btree")) { purpose = "openDatabase opens main/temp Btrees; rollback-all and checkpoint iterate attached Btrees." }
        ael.Use(ref.component("pager")) { purpose = "sqlite3Checkpoint reaches the pager through sqlite3BtreeCheckpoint." }
        ael.Use(ref.component("vfs")) { purpose = "VFS lookup at open; xDlOpen for extensions." }
        ael.Use(ref.component("mutex")) { purpose = "Connection and static mutexes." }
        ael.Use(ref.component("memory")) { purpose = "Allocation, lookaside configuration, heap limits." }
        ael.Use(ref.component("builtin_functions")) { purpose = "Registers built-ins at initialize." }
        ael.Use(ref.component("page_cache")) { purpose = "sqlite3_config(SQLITE_CONFIG_PCACHE2) and pcache initialization." }
        ael.Use(ref.component("util")) { purpose = "Error string formatting." }
    ]
    forbids = [
        ael.Forbid(ref.component("posix_os")) { reason = "Even dlopen goes through the VFS xDlOpen so applications can sandbox extension loading." }
        ael.Forbid(ref.component("wal")) { reason = "Checkpoint and WAL hooks reach the WAL only through btree/pager." }
        ael.Forbid(ref.component("btree_internals")) { reason = "API code uses btree.h only." }
    ]
    satisfies = [ref.requirement("embedded_sql_engine"), ref.requirement("loadable_extensions"), ref.requirement("bounded_memory")]
    preserves = [ref.invariant("serialized_connection_mutex"), ref.invariant("interrupt_is_safe"), ref.invariant("close_never_frees_live_statements")]
}

impl.Bind(ref.component("c_api")) {
    owns = [
        impl.glob("src/main.c", purpose = "Core C API entry points: lifecycle, open/close, busy handling, interrupts, checkpoints, functions, limits, and errors.")
        impl.glob("src/legacy.c", purpose = "Implements the sqlite3_exec convenience wrapper.")
        impl.glob("src/table.c", purpose = "Implements the legacy sqlite3_get_table result-table wrapper.")
        impl.glob("src/global.c", purpose = "Process-global configuration (sqlite3GlobalConfig) and static lookup tables.")
        impl.glob("src/status.c", purpose = "Implements sqlite3_status and sqlite3_db_status runtime counters.")
        impl.glob("src/loadext.c", purpose = "Implements sqlite3_load_extension, auto-extensions, and the sqlite3Apis dispatch table.")
        impl.glob("src/sqlite3ext.h", purpose = "Public loadable-extension header defining sqlite3_api_routines.")
    ]
    code = [
        impl.symbol("openDatabase", file = "src/main.c", purpose = "Internal connection initializer shared by sqlite3_open, sqlite3_open_v2, and sqlite3_open16.")
        impl.file("src/sqlite.h.in", purpose = "Source template for the public sqlite3.h header (file-anchored because ownership globs only claim indexed source files).")
    ]
}

ael.Component("core_headers") {
    title = "Core internal headers"
    parent = ref.component("sqlite_core")
    statement = "Umbrella internal headers: sqliteInt.h (every internal type and prototype), sqliteLimit.h, msvc.h, vxworks.h, hwtime.h."
    description = "Boundaries between core subsystems are enforced through private headers (btreeInt.h, vdbeInt.h, wal.h, whereInt.h) rather than this umbrella; API-only extensions forbid this component so they build against sqlite3.h and sqlite3ext.h only."
}

impl.Bind(ref.component("core_headers")) {
    owns = [
        impl.glob("src/sqliteInt.h", purpose = "Umbrella internal header transitively including os.h, pager.h, btree.h, vdbe.h, pcache.h, mutex.h, and hash.h.")
        impl.glob("src/sqliteLimit.h")
        impl.glob("src/msvc.h")
        impl.glob("src/vxworks.h")
        impl.glob("src/hwtime.h")
    ]
    code = [impl.symbol("SQLITE_STATE_ZOMBIE", file = "src/sqliteInt.h"), impl.symbol("OE_Replace", file = "src/sqliteInt.h")]
}

# --- Configs -------------------------------------------------------------------

ext.Pragma(ref.component("c_api"), "wal_autocheckpoint") {
    title = "PRAGMA wal_autocheckpoint"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["0", "N"]
    default = "N"
    statement = "Installs sqlite3WalDefaultHook so a PASSIVE checkpoint runs after any commit that leaves the WAL with at least N frames (default 1000, SQLITE_DEFAULT_WAL_AUTOCHECKPOINT); 0 disables."
}

impl.Bind(ref.component("c_api").config("wal_autocheckpoint")) {
    code = [impl.symbol("sqlite3_wal_autocheckpoint", file = "src/main.c"), impl.symbol("sqlite3WalDefaultHook", file = "src/main.c")]
    verified_by = [impl.file("test/e_walauto.test"), impl.file("test/walhook.test")]
}

ext.Pragma(ref.component("c_api"), "busy_timeout") {
    title = "PRAGMA busy_timeout"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["0", "N"]
    default = "0"
    statement = "Installs the default busy handler that sleeps with backoff (1,2,5,10,15,20,25,25,25,50,50,100 ms) up to N ms total before giving up with SQLITE_BUSY; 0 fails immediately."
}

impl.Bind(ref.component("c_api").config("busy_timeout")) {
    code = [impl.symbol("sqlite3_busy_timeout", file = "src/main.c"), impl.symbol("sqliteDefaultBusyCallback", file = "src/main.c")]
    verified_by = [impl.file("test/busy.test"), impl.file("test/busy2.test")]
}

ael.Config(ref.component("c_api"), "defensive") {
    title = "SQLITE_DBCONFIG_DEFENSIVE"
    set_at = "dynamic"
    values = ["off", "on"]
    default = "off"
    statement = "SQLITE_DBCONFIG_DEFENSIVE: disables features that let ordinary SQL corrupt the database (writable_schema, writes to sqlite_dbpage and shadow tables, journal_mode=OFF)."
}

impl.Bind(ref.component("c_api").config("defensive")) {
    code = [impl.symbol("sqlite3_db_config", file = "src/main.c")]
    verified_by = [impl.file("test/dbpage.test")]
}

ael.Config(ref.component("c_api"), "load_extension") {
    title = "SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION"
    set_at = "dynamic"
    values = ["off", "c_api_only", "on"]
    default = "off"
    statement = "Whether sqlite3_load_extension (c_api_only) and the SQL function load_extension() (on) may load shared libraries; off by default since SQL-reachable loading is a code-execution vector."
}

impl.Bind(ref.component("c_api").config("load_extension")) {
    code = [impl.symbol("sqlite3_enable_load_extension", file = "src/loadext.c")]
    verified_by = [impl.file("test/loadext.test")]
}

# --- State ---------------------------------------------------------------------

ael.State(ref.component("c_api"), "connection") {
    title = "Connection lifecycle"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    phases = ["BUSY", "OPEN", "SICK", "ZOMBIE", "ERROR", "CLOSED"]
    transitions = [
        ael.Transition { from = "BUSY", to = "OPEN", via = [ref.component("c_api").operation("open")], condition = "main/temp btrees opened, built-ins registered, auto-extensions loaded" }
        ael.Transition { from = "BUSY", to = "SICK", via = [ref.component("c_api").operation("open")], condition = "open failed after the handle was allocated; only sqlite3_close is valid" }
        ael.Transition { from = "OPEN", to = "ZOMBIE", via = [ref.component("c_api").operation("close")], condition = "sqlite3_close_v2 while statements or backups are outstanding" }
        ael.Transition { from = "OPEN", to = "ERROR", via = [ref.component("c_api").operation("close")], condition = "no outstanding statements: sqlite3LeaveMutexAndCloseZombie begins teardown" }
        ael.Transition { from = "ZOMBIE", to = "ERROR", via = [ref.component("c_api").operation("close")], condition = "last statement finalized (sqlite3VdbeDelete -> sqlite3LeaveMutexAndCloseZombie)" }
        ael.Transition { from = "SICK", to = "ERROR", via = [ref.component("c_api").operation("close")], condition = "close of a failed open" }
        ael.Transition { from = "ERROR", to = "CLOSED", via = [ref.component("c_api").operation("close")], condition = "btrees closed and memory released; handle freed immediately after" }
    ]
    statement = "sqlite3.eOpenState: the connection object lifecycle guarded by magic values so misuse of a closed or half-open handle returns SQLITE_MISUSE."
    preserves = [ref.invariant("close_never_frees_live_statements")]
}

ael.State(ref.component("c_api"), "library_config") {
    title = "Library global configuration"
    form = "model"
    persistence = "memory"
    access = "shared_read"
    concurrency = "mutex"
    phases = ["uninitialized", "initialized"]
    transitions = [
        ael.Transition { from = "uninitialized", to = "initialized", via = [ref.component("c_api").operation("initialize")], condition = "mutex subsystem, malloc, pcache, OS (sqlite3_os_init), and built-in functions initialized under the static main mutex" }
        ael.Transition { from = "initialized", to = "uninitialized", via = [ref.component("c_api").operation("initialize")], condition = "sqlite3_shutdown after all connections are closed" }
    ]
    statement = "sqlite3GlobalConfig (Sqlite3Config): threading mode, allocator, page cache, mmap limits, lookaside defaults, and isInit flags; settable via sqlite3_config only while uninitialized."
}

# --- Operations ----------------------------------------------------------------

ext.ApiEntry(ref.component("c_api"), "initialize") {
    title = "sqlite3_initialize"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_initialize", "sqlite3_shutdown", "sqlite3_config"]
    serialized_by = "global_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_MISUSE", "SQLITE_NOMEM"]
    statement = "Initializes process-global subsystems exactly once (idempotent, thread-safe via the static main and recursive init mutexes); sqlite3_config is legal only before it or after shutdown."
    calls = [ref.component("mutex").operation("enter"), ref.component("builtin_functions").operation("register_builtins"), ref.component("memory").operation("malloc")]
    writes = [ref.component("c_api").state("library_config")]
    errors = { SQLITE_MISUSE = "sqlite3_config called while the library is initialized." }
}

impl.Bind(ref.component("c_api").operation("initialize")) {
    code = [impl.symbol("sqlite3_initialize", file = "src/main.c"), impl.symbol("sqlite3_shutdown", file = "src/main.c"), impl.symbol("sqlite3_config", file = "src/main.c")]
    verified_by = [impl.file("test/mutex1.test"), impl.file("test/memsubsys1.test")]
}

ext.ApiEntry(ref.component("c_api"), "open") {
    title = "sqlite3_open_v2"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_open", "sqlite3_open_v2", "sqlite3_open16"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_CANTOPEN", "SQLITE_NOMEM", "SQLITE_MISUSE", "SQLITE_PERM"]
    statement = "Allocates a connection, parses URI filenames, selects the VFS and threading mode, opens main and temp b-trees, registers built-ins, and runs auto-extensions; no file I/O happens until the first statement reads the schema."
    calls = [ref.component("btree").operation("open"), ref.component("c_api").operation("load_extension"), ref.component("mutex").operation("enter")]
    writes = [ref.component("c_api").state("connection")]
    post = ["A handle is returned even on most errors (state SICK) and must be passed to sqlite3_close."]
    errors = {
        SQLITE_CANTOPEN = "File cannot be opened/created with the requested flags."
        SQLITE_MISUSE = "Conflicting flags (e.g. READONLY|CREATE) or invalid VFS name."
    }
}

impl.Bind(ref.component("c_api").operation("open")) {
    code = [impl.symbol("sqlite3_open_v2", file = "src/main.c"), impl.symbol("openDatabase", file = "src/main.c")]
    verified_by = [impl.file("test/e_uri.test"), impl.file("test/capi3.test")]
}

ext.ApiEntry(ref.component("c_api"), "close") {
    title = "sqlite3_close_v2"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_close", "sqlite3_close_v2"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_BUSY"]
    statement = "Closes a connection: v1 refuses (SQLITE_BUSY) while statements or backups exist; v2 marks it ZOMBIE and frees it when the last statement is finalized; any open transaction is rolled back."
    calls = [ref.component("c_api").operation("rollback_all"), ref.component("pager").operation("close")]
    writes = [ref.component("c_api").state("connection")]
    errors = { SQLITE_BUSY = "sqlite3_close with unfinalized statements or unfinished backups; nothing is freed." }
    preserves = [ref.invariant("close_never_frees_live_statements")]
}

impl.Bind(ref.component("c_api").operation("close")) {
    code = [
        impl.symbol("sqlite3Close", file = "src/main.c", purpose = "Shared close implementation: v1 returns SQLITE_BUSY when statements remain; v2 marks the handle ZOMBIE.")
        impl.symbol("sqlite3_close_v2", file = "src/main.c", purpose = "Defers connection teardown via SQLITE_STATE_ZOMBIE until the last statement or backup is finalized.")
        impl.symbol("sqlite3LeaveMutexAndCloseZombie", file = "src/main.c", purpose = "Completes teardown once the final live statement or backup releases a ZOMBIE connection.")
    ]
    verified_by = [impl.file("test/close.test"), impl.file("test/capi3.test")]
}

ael.Operation(ref.component("c_api"), "rollback_all") {
    title = "Rollback all transactions"
    statement = "Rolls back every attached database's transaction, aborting all active statements on the connection (SQLITE_ABORT_ROLLBACK) and resetting schema if DDL was uncommitted."
    calls = [ref.component("btree").operation("rollback")]
    post = ["Connection is in autocommit mode; deferred FK counters cleared."]
    errors = { SQLITE_IOERR = "Rollback I/O failed; pagers are left in ERROR and hot journals remain for later recovery." }
}

impl.Bind(ref.component("c_api").operation("rollback_all")) {
    code = [impl.symbol("sqlite3RollbackAll", file = "src/main.c")]
    verified_by = [impl.file("test/rollback.test"), impl.file("test/capi3e.test")]
}

ext.ApiEntry(ref.component("c_api"), "exec") {
    title = "sqlite3_exec"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_exec", "sqlite3_get_table"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_ABORT", "SQLITE_ERROR", "SQLITE_BUSY"]
    statement = "Convenience wrapper that prepares, steps, and finalizes each statement in a string, invoking a row callback; a non-zero callback return aborts with SQLITE_ABORT."
    calls = [ref.component("schema").operation("prepare"), ref.component("vdbe").operation("step"), ref.component("vdbe").operation("reset_or_finalize")]
    errors = { SQLITE_ABORT = "Callback requested abort; remaining statements are not run." }
}

impl.Bind(ref.component("c_api").operation("exec")) {
    code = [impl.symbol("sqlite3_exec", file = "src/legacy.c"), impl.symbol("sqlite3_get_table", file = "src/table.c")]
    verified_by = [impl.file("test/capi2.test"), impl.file("test/tableapi.test")]
}

ext.ApiEntry(ref.component("c_api"), "interrupt") {
    title = "sqlite3_interrupt"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_interrupt", "sqlite3_is_interrupted"]
    serialized_by = "none"
    result_codes = ["SQLITE_INTERRUPT"]
    statement = "Sets an atomic flag (without taking the connection mutex) that makes every running statement on the connection stop at its next check with SQLITE_INTERRUPT."
    description = "Safe to call from another thread or a signal handler while the connection is open. The flag is cleared when no statement remains active (nVdbeActive==0), so statements started after the interrupt completes are unaffected."
    effects = { forbids = ["blocking", "io", "allocates"] }
    preserves = [ref.invariant("interrupt_is_safe")]
}

impl.Bind(ref.component("c_api").operation("interrupt")) {
    code = [impl.symbol("sqlite3_interrupt", file = "src/main.c")]
    verified_by = [impl.file("test/interrupt.test"), impl.file("test/interrupt2.test")]
}

ext.ApiEntry(ref.component("c_api"), "busy_handler") {
    title = "sqlite3_busy_handler"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_busy_handler", "sqlite3_busy_timeout"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_BUSY"]
    statement = "Registers the callback the pager/btree invoke on lock contention; returning non-zero retries, zero returns SQLITE_BUSY to the caller."
    description = "Not invoked when retrying cannot help: SQLITE_BUSY_SNAPSHOT, deadlock-prone upgrades in rollback mode where another connection holds RESERVED and this one holds SHARED inside an explicit transaction, and PASSIVE checkpoints."
    errors = { SQLITE_BUSY = "Handler gave up (timeout elapsed)." }
}

impl.Bind(ref.component("c_api").operation("busy_handler")) {
    code = [impl.symbol("sqlite3_busy_handler", file = "src/main.c"), impl.symbol("sqlite3InvokeBusyHandler", file = "src/main.c")]
    verified_by = [impl.file("test/busy.test"), impl.file("test/lock.test")]
}

ext.ApiEntry(ref.component("c_api"), "wal_checkpoint") {
    title = "sqlite3_wal_checkpoint_v2"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_wal_checkpoint", "sqlite3_wal_checkpoint_v2"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_BUSY", "SQLITE_ERROR", "SQLITE_MISUSE", "SQLITE_LOCKED"]
    statement = "Runs a checkpoint of the given mode on one or all attached WAL databases and reports WAL size and frames backfilled."
    calls = [ref.component("pager").operation("checkpoint")]
    pre = ["Connection is not inside an active write statement (SQLITE_LOCKED if statements are running on that database)."]
    errors = {
        SQLITE_BUSY = "A blocking mode could not complete; partial progress retained."
        SQLITE_ERROR = "Unknown database name."
        SQLITE_MISUSE = "Invalid checkpoint mode."
    }
}

impl.Bind(ref.component("c_api").operation("wal_checkpoint")) {
    code = [impl.symbol("sqlite3_wal_checkpoint_v2", file = "src/main.c"), impl.symbol("sqlite3Checkpoint", file = "src/main.c")]
    verified_by = [impl.file("test/wal5.test"), impl.file("test/e_walckpt.test")]
}

ael.Operation(ref.component("c_api"), "wal_autocheckpoint_hook") {
    title = "WAL autocheckpoint hook"
    statement = "After each WAL commit, invokes the registered wal_hook; the default hook runs a PASSIVE checkpoint when the WAL holds at least wal_autocheckpoint frames."
    calls = [ref.component("c_api").operation("wal_checkpoint")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }]
    post = ["A failed autocheckpoint never fails the commit that triggered it."]
}

impl.Bind(ref.component("c_api").operation("wal_autocheckpoint_hook")) {
    code = [impl.symbol("sqlite3WalDefaultHook", file = "src/main.c"), impl.symbol("sqlite3_wal_hook", file = "src/main.c")]
    verified_by = [impl.file("test/walhook.test"), impl.file("test/e_walauto.test")]
}

ext.ApiEntry(ref.component("c_api"), "create_function") {
    title = "sqlite3_create_function_v2"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_create_function_v2", "sqlite3_create_window_function", "sqlite3_create_collation_v2"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_BUSY", "SQLITE_MISUSE", "SQLITE_NOMEM"]
    statement = "Registers or replaces an application SQL function or collation on a connection; replacing one in use by running statements is refused, and replacement expires prepared statements."
    errors = {
        SQLITE_BUSY = "A statement using the function/collation is active."
        SQLITE_MISUSE = "Invalid argument count, encoding, or callback combination."
    }
}

impl.Bind(ref.component("c_api").operation("create_function")) {
    code = [impl.symbol("sqlite3CreateFunc", file = "src/main.c"), impl.symbol("sqlite3_create_function_v2", file = "src/main.c"), impl.symbol("createCollation", file = "src/main.c")]
    verified_by = [impl.file("test/func.test"), impl.file("test/collate1.test")]
}

ext.ApiEntry(ref.component("c_api"), "load_extension") {
    title = "sqlite3_load_extension"
    interface = ref.interface("extension_abi")
    symbols = ["sqlite3_load_extension", "sqlite3_auto_extension", "sqlite3_enable_load_extension"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_ERROR"]
    statement = "Loads a shared library via xDlOpen and calls its init function with the sqlite3Apis table; auto-extensions run on every new connection."
    when = [ael.ConfigGate { config = ref.component("c_api").config("load_extension"), any_of = ["c_api_only", "on"] }]
    calls = [ref.component("vfs").operation("dl_open")]
    effects = ["unsafe"]
    errors = { SQLITE_ERROR = "Loading disabled, library not found, entry point missing, or init returned an error." }
}

impl.Bind(ref.component("c_api").operation("load_extension")) {
    code = [impl.symbol("sqlite3LoadExtension", file = "src/loadext.c"), impl.symbol("sqlite3_load_extension", file = "src/loadext.c"), impl.symbol("sqlite3AutoExtList", file = "src/loadext.c")]
    verified_by = [impl.file("test/loadext.test"), impl.file("test/loadext2.test")]
}

ext.ApiEntry(ref.component("c_api"), "limits_and_errors") {
    title = "Limits and error reporting"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_limit", "sqlite3_errmsg", "sqlite3_extended_result_codes", "sqlite3_db_status"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_OK", "SQLITE_MISUSE"]
    statement = "Per-connection run-time limits (length, SQL length, columns, expression depth, attached databases, ...), error message/code retrieval, and memory/status counters."
    errors = { SQLITE_MISUSE = "Invalid limit id or closed connection." }
}

impl.Bind(ref.component("c_api").operation("limits_and_errors")) {
    code = [impl.symbol("sqlite3_limit", file = "src/main.c"), impl.symbol("sqlite3_errmsg", file = "src/main.c"), impl.symbol("sqlite3_db_status", file = "src/status.c")]
    verified_by = [impl.file("test/sqllimits1.test"), impl.file("test/dbstatus.test")]
}

# --- Invariants / decisions ----------------------------------------------------

ael.Invariant("close_never_frees_live_statements") {
    title = "Close never frees live statements"
    category = "safety"
    statement = "A connection's memory is never freed while any prepared statement or backup object still references it; sqlite3_close returns SQLITE_BUSY and sqlite3_close_v2 defers via the ZOMBIE state."
    scope = [ref.component("c_api"), ref.component("c_api").state("connection")]
}

impl.Bind(ref.invariant("close_never_frees_live_statements")) {
    verified_by = [impl.file("test/close.test"), impl.file("test/capi3.test")]
}

ael.Decision("busy_returns_instead_of_blocking") {
    title = "SQLITE_BUSY instead of blocking"
    statement = "Lock contention returns SQLITE_BUSY to the caller (optionally after a polling busy handler) rather than blocking in the OS by default."
    rationale = "Rollback-mode lock upgrades can deadlock (two SHARED holders both wanting EXCLUSIVE); returning BUSY lets one transaction roll back. Blocking locks are opt-in via SETLK_TIMEOUT where the WAL protocol makes them safe."
    governs = [ref.component("c_api"), ref.component("pager"), ref.component("wal")]
    rejected_alternatives = {
        blocking_fcntl_locks = "F_SETLKW has no deadlock detection across SQLite's lock ladder and cannot be interrupted portably."
        lock_queue = "Would need shared state between processes, i.e. a lock server."
    }
}

ael.Decision("sql_load_extension_off_by_default") {
    title = "SQL load_extension off by default"
    statement = "The load_extension() SQL function is disabled unless the application explicitly enables it; the C API can be enabled separately (SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION)."
    rationale = "SQL injection or an untrusted schema must not be able to load arbitrary native code."
    governs = [ref.component("c_api")]
    rejected_alternatives = {
        always_enabled = "Turns any SQL injection into remote code execution."
        compile_time_only = "Prevents trusted applications from enabling extensions per connection."
    }
}
