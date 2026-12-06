"""Virtual Database Engine: the bytecode interpreter, prepared-statement lifecycle, statement/transaction outcome at halt,
the external merge sorter, built-in SQL functions, and introspection virtual tables.
"""
import ael
import ael.impl
import ael.ref
import ext

ael.Interface("vdbe_bytecode") {
    title = "VDBE bytecode"
    mechanism = "api"
    compatibility = "Internal and unstable: opcode numbers are regenerated (tool/mkopcodeh.tcl) every build and EXPLAIN output may change between releases; only the code generator emits it."
    statement = "VDBE program: an array of VdbeOp {opcode, p1..p5, p4} over numbered registers (Mem) and cursors, produced by the code generator and executed by sqlite3VdbeExec."
}

impl.Bind(ref.interface("vdbe_bytecode")) {
    code = [impl.symbol("sqlite3VdbeAddOp3", file = "src/vdbeaux.c"), impl.symbol("VdbeOp", file = "src/vdbe.h")]
}

ael.Interface("record_format") {
    title = "Record format"
    mechanism = "format"
    compatibility = "Part of the database file format: header-size varint, serial-type varints, then bodies; serial types 10/11 reserved for future use."
    statement = "Row and index-key record encoding stored in b-tree payloads, decoded lazily by OP_Column and compared by sqlite3VdbeRecordCompare."
    preserves = [ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.interface("record_format")) {
    code = [impl.symbol("sqlite3VdbeSerialGet", file = "src/vdbeaux.c"), impl.symbol("sqlite3VdbeRecordUnpack", file = "src/vdbeaux.c"), impl.symbol("sqlite3VdbeRecordCompare", file = "src/vdbeaux.c")]
}

ael.Interface("sql_function_api") {
    title = "SQL function API"
    mechanism = "plugin"
    compatibility = "sqlite3_create_function_v2 / create_window_function callbacks receive sqlite3_context and sqlite3_value handles only; flags (DETERMINISTIC, DIRECTONLY, INNOCUOUS, SUBTYPE) are additive."
    statement = "Scalar, aggregate, and window function callbacks invoked by the VDBE through FuncDef with sqlite3_context/sqlite3_value accessors."
}

impl.Bind(ref.interface("sql_function_api")) {
    code = [impl.symbol("sqlite3_result_text", file = "src/vdbeapi.c"), impl.symbol("sqlite3_value_text", file = "src/vdbeapi.c")]
}

# --- Components ----------------------------------------------------------------

ael.Component("vdbe") {
    title = "VDBE"
    parent = ref.component("sqlite_core")
    runtime = "caller thread inside sqlite3_step, holding the connection mutex and the btree mutexes of every database the program touches (sqlite3VdbeEnter)"
    statement = "Executes prepared-statement bytecode over b-tree cursors and registers, and decides at halt whether the statement, the transaction, or nothing is rolled back and whether to commit."
    implements = [ref.interface("vdbe_bytecode"), ref.interface("record_format")]
    uses = [
        ael.Use(ref.component("btree")) { purpose = "Cursors, seeks, inserts, deletes, transactions, savepoints, and meta values." }
        ael.Use(ref.component("pager")) { purpose = "OP_JournalMode changes journal mode and closes the WAL." }
        ael.Use(ref.component("sorter")) { purpose = "OP_SorterOpen/SorterInsert/SorterSort for ORDER BY, GROUP BY, and CREATE INDEX." }
        ael.Use(ref.component("builtin_functions")) { purpose = "OP_Function/AggStep invoke FuncDef callbacks." , via = [ref.interface("sql_function_api")] }
        ael.Use(ref.component("schema")) { purpose = "OP_ParseSchema reloads schema rows; OP_VOpen etc. dispatch to virtual table modules." }
        ael.Use(ref.component("c_api")) { purpose = "sqlite3RollbackAll and sqlite3Checkpoint (OP_Checkpoint) live in main.c." }
        ael.Use(ref.component("vdbe_internals")) { purpose = "Mem, VdbeCursor, and Vdbe layouts." }
        ael.Use(ref.component("vacuum")) { purpose = "OP_Vacuum calls sqlite3RunVacuum." }
        ael.Use(ref.component("vfs")) { purpose = "vdbeCommit creates, syncs, and deletes the super-journal file directly through sqlite3Os* for multi-database commits.", via = [ref.interface("vfs_api")] }
        ael.Use(ref.component("memory")) { purpose = "Register and record buffers." }
        ael.Use(ref.component("util")) { purpose = "Varints, numeric conversion, UTF translation." }
        ael.Use(ref.component("mutex")) { purpose = "Btree mutex entry through sqlite3VdbeEnter." }
    ]
    forbids = [
        ael.Forbid(ref.component("posix_os")) { reason = "The VM performs no direct I/O." }
        ael.Forbid(ref.component("wal")) { reason = "Journal mode is reached only through pager calls." }
        ael.Forbid(ref.component("btree_internals")) { reason = "Cursors are opaque BtCursor handles; layout changes in btreeInt.h must not ripple into the VM." }
    ]
    satisfies = [ref.requirement("embedded_sql_engine"), ref.requirement("acid_transactions"), ref.requirement("embedded_throughput")]
    preserves = [ref.invariant("statement_atomicity"), ref.invariant("interrupt_is_safe"), ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("vdbe")) {
    owns = [
        impl.glob("src/vdbe.c", purpose = "Bytecode interpreter loop (sqlite3VdbeExec).")
        impl.glob("src/vdbe.h", purpose = "Public-to-core VDBE builder and execution interface used by the SQL compiler.")
        impl.glob("src/vdbeaux.c", purpose = "Builds and finalizes VDBE programs and owns halt/commit, including super-journal multi-database commits.")
        impl.glob("src/vdbeapi.c", purpose = "Implements sqlite3_step, bind, column, reset, and finalize C APIs.")
        impl.glob("src/vdbemem.c", purpose = "Manages Mem register values, type conversions, and text encodings.")
        impl.glob("src/vdbetrace.c", purpose = "Expands bound parameters for sqlite3_expanded_sql and SQL tracing.")
        impl.glob("src/vdbeblob.c", purpose = "Implements incremental BLOB I/O (sqlite3_blob_*).")
        impl.glob("src/rowset.c", purpose = "Implements RowSet sorted integer sets for OR-optimizations and triggers.")
    ]
    code = [impl.symbol("sqlite3VdbeExec", file = "src/vdbe.c")]
}

ael.Component("vdbe_internals") {
    title = "VDBE internals"
    parent = ref.component("vdbe")
    statement = "vdbeInt.h: Vdbe, Mem, VdbeCursor, and sqlite3_context layouts — visible to VDBE sources plus func.c, utf.c, status.c, vacuum.c, and the session extension."
}

impl.Bind(ref.component("vdbe_internals")) {
    owns = [impl.glob("src/vdbeInt.h", purpose = "Private Vdbe, Mem, VdbeCursor, and sqlite3_context layouts isolated so the code generator, planner, btree, pager, and WAL can forbid it.")]
    code = [impl.symbol("VDBE_RUN_STATE", file = "src/vdbeInt.h"), impl.symbol("VdbeCursor", file = "src/vdbeInt.h")]
}

ael.Component("sorter") {
    title = "External sorter"
    parent = ref.component("sqlite_core")
    runtime = "caller thread plus up to PRAGMA threads background worker threads (SQLITE_MAX_WORKER_THREADS) created per sort"
    statement = "External merge sort: accumulates records in memory up to the cache budget, spills sorted runs (PMAs) to temp files, and merges them with an incremental tournament tree, optionally on worker threads."
    uses = [
        ael.Use(ref.component("vfs")) { purpose = "Temp files for PMAs, optionally memory-mapped." }
        ael.Use(ref.component("vdbe_internals")) { purpose = "VdbeCursor and UnpackedRecord for key comparison." }
        ael.Use(ref.component("mutex")) { purpose = "Thread creation wrappers in threads.c." }
        ael.Use(ref.component("memory")) { purpose = "In-memory record lists." }
    ]
    forbids = [ael.Forbid(ref.component("btree_internals")) { reason = "Sorter is independent of b-tree storage." }, ael.Forbid(ref.component("wal")) { reason = "Temp files never use WAL." }]
}

impl.Bind(ref.component("sorter")) {
    owns = [impl.glob("src/vdbesort.c"), impl.glob("src/threads.c")]
    code = [impl.symbol("VdbeSorter", file = "src/vdbesort.c")]
}

ael.Component("builtin_functions") {
    title = "Built-in SQL functions"
    parent = ref.component("sqlite_core")
    runtime = "caller thread inside OP_Function/OP_AggStep"
    statement = "Built-in scalar, aggregate, and window functions: core functions (func.c), date/time (date.c), JSON/JSONB (json.c), and the carray table-valued function."
    implements = [ref.interface("sql_function_api")]
    uses = [ael.Use(ref.component("vdbe_internals")) { purpose = "func.c reads Mem/context internals for fast paths (e.g. sqlite3_value subtype, aggregate context)." }, ael.Use(ref.component("util")) { purpose = "printf, UTF, numeric conversions." }, ael.Use(ref.component("memory")) { purpose = "Result buffers." }]
    forbids = [
        ael.Forbid(ref.component("posix_os")) { reason = "Functions are pure; current time comes from xCurrentTimeInt64." }
        ael.Forbid(ref.component("btree_internals")) { reason = "Functions never touch storage." }
        ael.Forbid(ref.component("wal")) { reason = "Functions never touch storage." }
    ]
    satisfies = [ref.requirement("embedded_sql_engine")]
}

impl.Bind(ref.component("builtin_functions")) {
    owns = [impl.glob("src/func.c"), impl.glob("src/date.c"), impl.glob("src/json.c"), impl.glob("src/carray.c")]
    code = [impl.symbol("sqlite3RegisterBuiltinFunctions", file = "src/func.c"), impl.symbol("sqlite3RegisterDateTimeFunctions", file = "src/date.c"), impl.symbol("sqlite3RegisterJsonFunctions", file = "src/json.c")]
}

ael.Component("introspection_vtabs") {
    title = "Introspection virtual tables"
    parent = ref.component("sqlite_core")
    runtime = "caller thread inside virtual-table xFilter/xNext"
    statement = "Eponymous virtual tables exposing internals: sqlite_dbpage (raw pages, writable), dbstat (b-tree page statistics), and bytecode()/tables_used() (VDBE programs)."
    uses = [ael.Use(ref.component("btree")) { purpose = "dbstat walks b-tree pages; sqlite_dbpage reads/writes pages through the pager." }, ael.Use(ref.component("pager")) { purpose = "sqlite_dbpage page access." }, ael.Use(ref.component("vdbe_internals")) { purpose = "bytecode() decodes another statement's VdbeOp array." }]
    forbids = [ael.Forbid(ref.component("posix_os")) { reason = "Access only through the pager." }, ael.Forbid(ref.component("wal")) { reason = "Pages are read through the pager, which applies the WAL." }]
}

impl.Bind(ref.component("introspection_vtabs")) {
    owns = [impl.glob("src/dbpage.c"), impl.glob("src/dbstat.c"), impl.glob("src/vdbevtab.c")]
    code = [impl.symbol("dbpageConnect", file = "src/dbpage.c"), impl.symbol("statConnect", file = "src/dbstat.c"), impl.symbol("bytecodevtabModule", file = "src/vdbevtab.c")]
}

# --- Configs -------------------------------------------------------------------

ext.Pragma(ref.component("vdbe"), "query_only") {
    title = "PRAGMA query_only"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["OFF", "ON"]
    default = "OFF"
    statement = "Rejects any statement that would write a database file (OP_Transaction with a write flag returns SQLITE_READONLY)."
}

impl.Bind(ref.component("vdbe").config("query_only")) {
    code = [impl.symbol("sqlite3VdbeExec", file = "src/vdbe.c")]
    verified_by = [impl.file("test/pragma3.test")]
}

ext.Pragma(ref.component("sorter"), "threads") {
    title = "PRAGMA threads"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["0", "N"]
    default = "0"
    statement = "Upper bound on auxiliary worker threads a single sort may use, capped by SQLITE_MAX_WORKER_THREADS and sqlite3_limit(SQLITE_LIMIT_WORKER_THREADS)."
}

impl.Bind(ref.component("sorter").config("threads")) {
    code = [impl.symbol("vdbeSorterCreateThread", file = "src/vdbesort.c")]
    verified_by = [impl.file("test/sort4.test")]
}

# --- State ---------------------------------------------------------------------

ael.State(ref.component("vdbe"), "statement_vm") {
    title = "Statement VM state"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["INIT", "READY", "RUN", "HALT"]
    transitions = [
        ael.Transition { from = "INIT", to = "READY", via = [ref.component("vdbe").operation("make_ready")], condition = "code generation finished without error; registers and cursors sized" }
        ael.Transition { from = "READY", to = "RUN", via = [ref.component("vdbe").operation("exec")], condition = "first sqlite3_step: active VM counters bumped, iCurrentTime reset" }
        ael.Transition { from = "RUN", to = "HALT", via = [ref.component("vdbe").operation("halt")], condition = "OP_Halt, an error, SQLITE_DONE, or sqlite3_reset of a running VM" }
        ael.Transition { from = "HALT", to = "READY", via = [ref.component("vdbe").operation("reset_or_finalize")], condition = "sqlite3_reset rewinds the program; bindings are kept" }
        ael.Transition { from = "INIT", to = "READY", via = [ref.component("vdbe").operation("reset_or_finalize")], condition = "sqlite3VdbeRewind on a freshly built VM" }
    ]
    statement = "Vdbe.eVdbeState: the prepared-statement lifecycle INIT -> READY -> RUN -> HALT -> (reset) READY, ending in finalize."
    preserves = [ref.invariant("statement_atomicity")]
}

ael.State(ref.component("vdbe"), "registers_and_cursors") {
    title = "Registers and cursors"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Per-statement Mem register array and VdbeCursor array (b-tree, sorter, pseudo, or virtual-table cursors) plus cached column decodes."
}

ael.State(ref.component("sorter"), "sort_runs") {
    title = "Sorter runs"
    form = "log"
    persistence = "disk"
    access = "owner_only"
    concurrency = "append_only"
    statement = "Sorted runs (packed memory arrays) written to temp files when the in-memory list exceeds the cache budget, merged at SorterRewind."
}

# --- Operations ----------------------------------------------------------------

ael.Operation(ref.component("vdbe"), "make_ready") {
    title = "Make VDBE ready"
    statement = "Finishes a freshly generated program: resolves labels and jump targets, sizes register/cursor arrays, and rewinds it to READY."
    writes = [ref.component("vdbe").state("statement_vm"), ref.component("vdbe").state("registers_and_cursors")]
    effects = ["allocates"]
    errors = { SQLITE_NOMEM = "Arrays could not be allocated; prepare fails and no statement is returned." }
}

impl.Bind(ref.component("vdbe").operation("make_ready")) {
    code = [impl.symbol("sqlite3VdbeMakeReady", file = "src/vdbeaux.c"), impl.symbol("sqlite3VdbeRewind", file = "src/vdbeaux.c")]
    verified_by = [impl.file("test/capi3.test")]
}

ael.Operation(ref.component("vdbe"), "exec") {
    title = "VDBE exec loop"
    interface = ref.interface("vdbe_bytecode")
    statement = "Interprets opcodes until a row is ready (SQLITE_ROW), the program halts, an error occurs, or the connection is interrupted."
    calls = [ref.component("btree").operation("begin_trans"), ref.component("btree").operation("cursor_open"), ref.component("btree").operation("seek"), ref.component("btree").operation("read_payload"), ref.component("btree").operation("insert"), ref.component("btree").operation("delete"), ref.component("btree").operation("savepoint"), ref.component("btree").operation("create_drop_table"), ref.component("btree").operation("integrity_check"), ref.component("btree").operation("incremental_vacuum"), ref.component("sorter").operation("sort"), ref.component("pager").operation("set_journal_mode"), ref.component("vdbe").operation("halt"), ref.component("vacuum").operation("run_vacuum")]
    reads = [ref.component("vdbe").state("registers_and_cursors")]
    writes = [ref.component("vdbe").state("registers_and_cursors"), ref.component("vdbe").state("statement_vm")]
    pre = ["Statement is in RUN; connection mutex and the program's btree mutexes held."]
    post = ["SQLITE_ROW leaves result columns in registers p->pResultRow until the next step/reset."]
    errors = {
        SQLITE_SCHEMA = "Schema cookie changed since prepare; sqlite3_step re-prepares and retries up to SQLITE_MAX_SCHEMA_RETRY times."
        SQLITE_INTERRUPT = "sqlite3_interrupt observed; halt rolls back the statement (and the transaction unless read-only)."
        SQLITE_CONSTRAINT = "Constraint failed; outcome per the statement's ON CONFLICT action."
        SQLITE_CORRUPT = "Malformed record or b-tree."
        SQLITE_BUSY = "Lock contention in OP_Transaction; the statement can be retried after reset."
        SQLITE_NOMEM = "Allocation failed; treated as a special error at halt."
    }
    preserves = [ref.invariant("interrupt_is_safe"), ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("vdbe").operation("exec")) {
    code = [impl.symbol("sqlite3VdbeExec", file = "src/vdbe.c", purpose = "Main opcode interpreter loop (OP_Transaction schema-cookie check, lazy OP_Column decode, b-tree mutations); polls db->u1.isInterrupted at loop/jump opcodes and progress handler.")]
    verified_by = [impl.file("test/interrupt.test"), impl.file("test/schema.test"), impl.file("test/corruptC.test")]
}

ael.Operation(ref.component("vdbe"), "halt") {
    title = "VDBE halt"
    statement = "Ends execution: closes cursors, then by error class and ON CONFLICT action rolls back the statement journal, the whole transaction, or nothing; checks deferred foreign keys; and commits if autocommit and this is the last active writer."
    description = "Special errors (NOMEM, IOERR, INTERRUPT, FULL, TOOBIG) force a statement rollback when a statement journal exists and a full transaction rollback otherwise, except INTERRUPT and TOOBIG on read-only statements."
    calls = [ref.component("btree").operation("commit"), ref.component("btree").operation("rollback"), ref.component("btree").operation("savepoint"), ref.component("c_api").operation("rollback_all"), ref.component("vfs").operation("open_file"), ref.component("vfs").operation("sync"), ref.component("vfs").operation("delete_file")]
    reads = [ref.component("vdbe").state("registers_and_cursors")]
    writes = [ref.component("vdbe").state("statement_vm")]
    pre = ["Statement is in RUN."]
    post = [
        "With ABORT/ROLLBACK/IGNORE/REPLACE semantics, a failed statement leaves no partial changes visible to its transaction.",
        "Autocommit statements are committed (or rolled back) before sqlite3_step returns SQLITE_DONE or the error.",
    ]
    errors = {
        SQLITE_BUSY = "Commit could not obtain EXCLUSIVE; statement stays RUN-halted and the commit is retried by the next step."
        SQLITE_CONSTRAINT_FOREIGNKEY = "Deferred FK violations remain at COMMIT; transaction stays open."
        SQLITE_ABORT_ROLLBACK = "Other statements on the connection were aborted because a special error forced a full rollback."
    }
    preserves = [ref.invariant("statement_atomicity"), ref.invariant("crash_atomic_commit")]
}

impl.Bind(ref.component("vdbe").operation("halt")) {
    code = [
        impl.symbol("sqlite3VdbeHalt", file = "src/vdbeaux.c", purpose = "Sole RUN->HALT transition; applies OE_* and special-error rollback policy and triggers autocommit.")
        impl.symbol("vdbeCommit", file = "src/vdbeaux.c", purpose = "Runs single-database b-tree commit phase one/two or coordinates multi-database super-journal two-phase commit.")
        impl.symbol("sqlite3VdbeCloseStatementIfNeeded", file = "src/vdbeaux.c", purpose = "Commits or rolls back the statement sub-journal per errorAction (SAVEPOINT_ROLLBACK for OE_Abort, release for OE_Fail).")
        impl.symbol("sqlite3VdbeCheckFkDeferred", file = "src/vdbeaux.c", purpose = "Verifies deferred foreign-key violation counters are zero before allowing COMMIT.")
    ]
    verified_by = [impl.file("test/conflict.test"), impl.file("test/conflict2.test"), impl.file("test/fkey2.test"), impl.file("test/attach2.test")]
}

ael.Operation(ref.component("vdbe"), "reset_or_finalize") {
    title = "sqlite3_reset and sqlite3_finalize"
    statement = "sqlite3_reset halts a running VM and rewinds it to READY keeping bindings; sqlite3_finalize halts and frees it, transferring the final error to the connection."
    calls = [ref.component("vdbe").operation("halt")]
    writes = [ref.component("vdbe").state("statement_vm"), ref.component("vdbe").state("registers_and_cursors")]
    post = ["The statement no longer holds read locks or counts as an active reader/writer."]
    errors = { SQLITE_MISUSE = "Statement handle already finalized (detected by the magic number in API armor builds)." }
}

impl.Bind(ref.component("vdbe").operation("reset_or_finalize")) {
    code = [impl.symbol("sqlite3VdbeReset", file = "src/vdbeaux.c"), impl.symbol("sqlite3VdbeFinalize", file = "src/vdbeaux.c"), impl.symbol("sqlite3_reset", file = "src/vdbeapi.c"), impl.symbol("sqlite3_finalize", file = "src/vdbeapi.c")]
    verified_by = [impl.file("test/capi3.test"), impl.file("test/capi3c.test")]
}

ael.Operation(ref.component("vdbe"), "bind_and_column") {
    title = "Bind and column APIs"
    statement = "Binds parameter values before a step and reads result columns after SQLITE_ROW, converting types and text encodings on demand."
    reads = [ref.component("vdbe").state("registers_and_cursors")]
    writes = [ref.component("vdbe").state("registers_and_cursors")]
    effects = ["allocates"]
    pre = ["bind_*: statement is not RUN (else SQLITE_MISUSE).", "column_*: last step returned SQLITE_ROW; returned pointers are valid until the next type conversion, step, reset, or finalize."]
    errors = {
        SQLITE_RANGE = "Parameter index out of range."
        SQLITE_MISUSE = "Binding while the statement is running."
        SQLITE_TOOBIG = "Value exceeds SQLITE_LIMIT_LENGTH."
    }
}

impl.Bind(ref.component("vdbe").operation("bind_and_column")) {
    code = [impl.symbol("vdbeUnbind", file = "src/vdbeapi.c"), impl.symbol("sqlite3_bind_text", file = "src/vdbeapi.c"), impl.symbol("sqlite3_column_text", file = "src/vdbeapi.c"), impl.symbol("sqlite3VdbeChangeEncoding", file = "src/vdbemem.c")]
    verified_by = [impl.file("test/bind.test"), impl.file("test/capi3.test")]
}

ael.Operation(ref.component("vdbe"), "blob_io") {
    title = "Incremental blob I/O"
    statement = "Opens a handle to one BLOB column of one row and reads or writes byte ranges in place; any change to that row by another statement expires the handle."
    calls = [ref.component("btree").operation("seek"), ref.component("btree").operation("read_payload")]
    pre = ["Writes cannot change the BLOB size; the column must not be indexed or a PRIMARY KEY."]
    errors = {
        SQLITE_ABORT = "Row was modified or deleted after the handle was opened."
        SQLITE_ERROR = "Column is not a BLOB/TEXT, or is part of an index."
    }
}

impl.Bind(ref.component("vdbe").operation("blob_io")) {
    code = [impl.symbol("sqlite3_blob_open", file = "src/vdbeblob.c"), impl.symbol("sqlite3_blob_write", file = "src/vdbeblob.c"), impl.symbol("blobSeekToRow", file = "src/vdbeblob.c")]
    verified_by = [impl.file("test/incrblob.test"), impl.file("test/e_blobwrite.test")]
}

ael.Operation(ref.component("sorter"), "sort") {
    title = "External merge sort"
    statement = "Accepts records (SorterWrite), spills sorted runs when over budget, and on Rewind merges runs (multi-threaded when PRAGMA threads > 0) to yield records in key order."
    calls = [ref.component("vfs").operation("open_file"), ref.component("vfs").operation("file_io")]
    writes = [ref.component("sorter").state("sort_runs")]
    effects = ["io", "allocates", "blocking"]
    errors = {
        SQLITE_NOMEM = "In-memory list or merge buffers could not be allocated."
        SQLITE_FULL = "Temp directory filled while writing a PMA."
    }
}

impl.Bind(ref.component("sorter").operation("sort")) {
    code = [impl.symbol("sqlite3VdbeSorterInit", file = "src/vdbesort.c"), impl.symbol("sqlite3VdbeSorterWrite", file = "src/vdbesort.c"), impl.symbol("sqlite3VdbeSorterRewind", file = "src/vdbesort.c"), impl.symbol("vdbeSorterFlushPMA", file = "src/vdbesort.c"), impl.symbol("vdbeIncrMergerNew", file = "src/vdbesort.c")]
    verified_by = [impl.file("test/sort.test"), impl.file("test/sort4.test"), impl.file("test/sortfault.test")]
}

ael.Operation(ref.component("builtin_functions"), "register_builtins") {
    title = "Register built-in functions"
    statement = "Installs built-in FuncDef entries into the global function hash once per process at sqlite3_initialize."
    interface = ref.interface("sql_function_api")
    effects = ["allocates"]
}

impl.Bind(ref.component("builtin_functions").operation("register_builtins")) {
    code = [impl.symbol("sqlite3RegisterBuiltinFunctions", file = "src/func.c")]
    verified_by = [impl.file("test/func.test"), impl.file("test/date.test"), impl.file("test/json101.test")]
}

ael.Operation(ref.component("introspection_vtabs"), "dbpage_write") {
    title = "sqlite_dbpage write"
    statement = "UPDATE/INSERT on sqlite_dbpage overwrites whole database pages through the pager inside a normal write transaction (journaled like any page write)."
    calls = [ref.component("pager").operation("write_page"), ref.component("pager").operation("get_page")]
    pre = ["Connection is not in defensive mode (SQLITE_DBCONFIG_DEFENSIVE makes sqlite_dbpage read-only)."]
    errors = { SQLITE_READONLY = "Defensive mode or read-only database." }
}

impl.Bind(ref.component("introspection_vtabs").operation("dbpage_write")) {
    code = [impl.symbol("dbpageUpdate", file = "src/dbpage.c")]
    verified_by = [impl.file("test/dbpage.test")]
}

# --- Invariants ----------------------------------------------------------------

ael.Invariant("statement_atomicity") {
    title = "Statement atomicity"
    category = "consistency"
    statement = "A statement that fails leaves none of its own changes behind unless its conflict action is FAIL, in which case rows changed before the failure are kept."
    description = "Multi-row writes open a statement sub-journal so ABORT can roll back only the failing statement; REPLACE deletes conflicting rows and fires delete triggers only when recursive_triggers is ON."
    scope = [ref.component("vdbe"), ref.component("vdbe").operation("halt"), ref.component("codegen")]
    when = [ael.ConfigGate { config = ref.component("codegen").config("on_conflict"), any_of = ["ROLLBACK", "ABORT", "IGNORE", "REPLACE"] }]
}

impl.Bind(ref.invariant("statement_atomicity")) {
    verified_by = [impl.file("test/conflict.test"), impl.file("test/conflict3.test"), impl.file("test/stmt.test")]
}

ael.Invariant("interrupt_is_safe") {
    title = "Interrupt is safe"
    category = "safety"
    statement = "sqlite3_interrupt may be called from any thread at any time; the running statement stops at the next check with SQLITE_INTERRUPT and any partial write is rolled back."
    scope = [ref.component("vdbe").operation("exec"), ref.component("c_api").operation("interrupt")]
}

impl.Bind(ref.invariant("interrupt_is_safe")) {
    verified_by = [impl.file("test/interrupt.test"), impl.file("test/interrupt2.test")]
}

# --- Decisions -----------------------------------------------------------------

ael.Decision("bytecode_vm") {
    title = "Bytecode VM"
    statement = "SQL is compiled to a register-based bytecode program executed by a single interpreter loop rather than to a tree of iterator objects."
    rationale = "One flat loop is easy to test to 100% branch coverage, makes EXPLAIN output the true plan, and lets prepared statements be stepped row by row with no recursion."
    governs = [ref.component("vdbe"), ref.component("codegen")]
    rejected_alternatives = {
        volcano_iterators = "Per-operator objects with virtual next() calls add indirection and make step/reset/interrupt state harder to capture."
        jit_compilation = "Platform-specific code generation conflicts with portability and size budgets."
    }
}

ael.Decision("statement_journal_on_demand") {
    title = "Statement journal on demand"
    statement = "Only statements that may modify more than one row (or fire triggers/FKs) open a statement journal; single-row writes rely on the constraint checks running before any change."
    rationale = "Avoids sub-journal I/O on the overwhelmingly common single-row INSERT/UPDATE while keeping ABORT semantics exact."
    governs = [ref.component("vdbe"), ref.component("codegen"), ref.component("pager")]
    rejected_alternatives = {
        always_statement_journal = "Doubles journaling cost for every write statement."
        no_statement_journal = "Makes ON CONFLICT ABORT impossible for multi-row statements without rolling back the whole transaction."
    }
}

ext.ApiEntry(ref.component("vdbe"), "step") {
    title = "sqlite3_step"
    interface = ref.interface("c_api")
    symbols = ["sqlite3_step"]
    serialized_by = "db_mutex"
    result_codes = ["SQLITE_ROW", "SQLITE_DONE", "SQLITE_BUSY", "SQLITE_ERROR", "SQLITE_MISUSE", "SQLITE_SCHEMA", "SQLITE_INTERRUPT", "SQLITE_CONSTRAINT"]
    statement = "Advances a prepared statement by one result row, auto-resetting a halted statement and transparently re-preparing (up to SQLITE_MAX_SCHEMA_RETRY times) when the schema changed."
    calls = [ref.component("vdbe").operation("exec"), ref.component("vdbe").operation("reset_or_finalize"), ref.component("schema").operation("prepare")]
    writes = [ref.component("vdbe").state("statement_vm")]
    pre = ["Statement handle is valid (not finalized); for MULTITHREAD mode, no other thread uses the connection concurrently."]
    post = ["SQLITE_DONE on an autocommit write means the transaction is committed with the durability implied by journal_mode/synchronous."]
    errors = {
        SQLITE_BUSY = "Lock contention; in autocommit mode the caller may simply retry sqlite3_step, inside an explicit transaction it should roll back."
        SQLITE_MISUSE = "Statement finalized, or connection closed."
        SQLITE_SCHEMA = "Schema kept changing beyond the retry budget."
    }
    preserves = [ref.invariant("schema_cookie_guards_plans")]
}

impl.Bind(ref.component("vdbe").operation("step")) {
    code = [
        impl.symbol("sqlite3_step", file = "src/vdbeapi.c", purpose = "Public entry point handling auto-reset of halted statements and transparent SQLITE_SCHEMA re-preparation.")
        impl.symbol("sqlite3Step", file = "src/vdbeapi.c", purpose = "On READY->RUN clears interrupt flag if no other VM is active, increments nVdbeActive/Read/Write, starts statement timer, runs exec, and transfers errors to the connection.")
    ]
    verified_by = [impl.file("test/capi3.test"), impl.file("test/capi3c.test"), impl.file("test/busy.test")]
}
