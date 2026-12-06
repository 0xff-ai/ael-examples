"""SQL compiler: tokenizer + Lemon parser, name resolution, query planner/optimizer, and bytecode generation for
DML, DDL, transactions, PRAGMA, ALTER, ANALYZE, ATTACH, authorization, and virtual-table hosting.

The compiler never executes storage operations itself; it emits VDBE programs. Its only runtime reads are of the
in-memory schema cache, which is reloaded (by running SQL against sqlite_schema) whenever the schema cookie moves.
"""
import ael
import ael.impl
import ael.ref
import ext

ael.Interface("sql_language") {
    title = "SQL dialect"
    mechanism = "api"
    compatibility = "SQL accepted by earlier 3.x releases keeps its meaning; new keywords are fallback-able identifiers (%fallback ID in parse.y) so old schemas keep parsing."
    statement = "The SQL dialect accepted by sqlite3_prepare: DML with UPSERT/RETURNING, DDL, triggers, views, CTEs, window functions, PRAGMA, ATTACH, VACUUM, and EXPLAIN."
}

impl.Bind(ref.interface("sql_language")) {
    code = [impl.file("src/parse.y"), impl.file("tool/mkkeywordhash.c")]
}

ael.Interface("vtab_module_api") {
    title = "Virtual table module API"
    mechanism = "plugin"
    compatibility = "sqlite3_module.iVersion 1..4: xSavepoint/xRelease/xRollbackTo (v2), xShadowName (v3), xIntegrity (v4) appended; hosts check iVersion."
    statement = "Virtual table modules (xCreate/xConnect/xBestIndex/xFilter/xNext/xColumn/xUpdate/xBegin/xSync/xCommit...) registered with sqlite3_create_module_v2 and used by FTS, R-Tree, JSON, dbstat, and application tables."
}

impl.Bind(ref.interface("vtab_module_api")) {
    code = [impl.symbol("sqlite3_create_module_v2", file = "src/vtab.c"), impl.symbol("sqlite3_declare_vtab", file = "src/vtab.c")]
}

# --- Components ----------------------------------------------------------------

ael.Component("sql_compiler") {
    title = "SQL compiler"
    parent = ref.component("sqlite_core")
    runtime = "caller thread inside sqlite3_prepare*, holding the connection mutex and schema btree mutexes"
    statement = "Turns SQL text into a VDBE program against the current in-memory schema; owns no persistent state other than the schema cache it rebuilds."
    forbids = [
        ael.Forbid(ref.component("posix_os")) { reason = "Compilation performs no I/O; schema is read by running SQL through the VDBE." }
        ael.Forbid(ref.component("win32")) { reason = "Compilation performs no I/O." }
        ael.Forbid(ref.component("wal")) { reason = "Journal mode is a runtime pager concern." }
        ael.Forbid(ref.component("btree_internals")) { reason = "The compiler addresses b-trees only by root page number through btree.h." }
        ael.Forbid(ref.component("vdbe_internals")) { reason = "Code generation uses only the vdbe.h builder API; VM internals may change freely." }
    ]
    satisfies = [ref.requirement("embedded_sql_engine"), ref.requirement("untrusted_input_safety")]
}

ael.Component("parser") {
    title = "SQL parser"
    parent = ref.component("sql_compiler")
    runtime = "caller thread"
    statement = "Hand-written tokenizer feeding a Lemon-generated LALR(1) push parser whose grammar actions call code-generator entry points directly."
    uses = [ael.Use(ref.component("codegen")) { purpose = "Grammar actions call sqlite3Insert, sqlite3Update, sqlite3Select ..." }, ael.Use(ref.component("schema")) { purpose = "DDL actions call sqlite3StartTable, sqlite3CreateIndex ..." }, ael.Use(ref.component("lemon")) { purpose = "Build-time parser generator for parse.y." }, ael.Use(ref.component("planner")) { purpose = "The `cmd ::= select` reduction calls sqlite3Select to plan and code a top-level SELECT." }]
    implements = [ref.interface("sql_language")]
}

impl.Bind(ref.component("parser")) {
    owns = [
        impl.glob("src/tokenize.c", purpose = "Hand-written SQL tokenizer and Lemon push-parser driver.")
        impl.glob("src/complete.c", purpose = "Implements sqlite3_complete with a lightweight state machine over the same SQL tokens.")
    ]
    code = [
        impl.file("src/tokenize.c", purpose = "Tokenizer and parser entry point (sqlite3RunParser and sqlite3GetToken).")
        impl.file("src/parse.y", purpose = "SQL grammar source (not indexed as C; compiled at build time into parse.c/parse.h by tool/lemon.c alongside keywordhash.h from tool/mkkeywordhash.c).")
    ]
}

ael.Component("resolver") {
    title = "Name resolver"
    parent = ref.component("sql_compiler")
    runtime = "caller thread"
    statement = "Binds identifiers in expressions and SELECTs to tables, columns, aliases, and functions using NameContext scopes, and walks ASTs generically."
    uses = [ael.Use(ref.component("schema")) { purpose = "Looks up tables, columns, and FuncDefs in the schema cache." }]
}

impl.Bind(ref.component("resolver")) {
    owns = [
        impl.glob("src/resolve.c", purpose = "Binds identifiers in expressions and SELECTs to tables, columns, aliases, and functions.")
        impl.glob("src/walker.c", purpose = "Generic AST traversal helpers shared across resolution and optimization.")
        impl.glob("src/treeview.c", purpose = "Debug-only AST printer compiled under SQLITE_DEBUG.")
    ]
    code = [impl.symbol("sqlite3ResolveExprNames", file = "src/resolve.c"), impl.symbol("sqlite3WalkExpr", file = "src/walker.c")]
}

ael.Component("planner") {
    title = "Query planner"
    parent = ref.component("sql_compiler")
    runtime = "caller thread"
    statement = "Optimizes and codes SELECT: subquery flattening, WHERE push-down, window rewriting, and the WHERE-clause planner that picks index/loop order with a cost-based N-best path solver."
    description = "Cost estimates use sqlite_stat1/stat4 statistics from ANALYZE when present and fall back to heuristics otherwise; transient automatic indexes are built when cheaper than full scans."
    uses = [
        ael.Use(ref.component("resolver")) { purpose = "Names resolved before planning." }
        ael.Use(ref.component("codegen")) { purpose = "Expression and DML code generation." }
        ael.Use(ref.component("schema")) { purpose = "Index definitions and ANALYZE statistics." }
        ael.Use(ref.component("vdbe")) { purpose = "Emits opcodes via the vdbe.h builder." , via = [ref.interface("vdbe_bytecode")] }
    ]
}

impl.Bind(ref.component("planner")) {
    owns = [
        impl.glob("src/where*.c", purpose = "WHERE-clause analysis, loop enumeration, N-best join solver, and loop bytecode generation.")
        impl.glob("src/whereInt.h", purpose = "Private WHERE-planner types and helpers visible only to where*.c.")
        impl.glob("src/select.c", purpose = "SELECT optimization (subquery flattening, WHERE push-down, compounds, aggregates) and codegen.")
        impl.glob("src/window.c", purpose = "Window-function AST rewriting and execution planning.")
    ]
    code = [impl.symbol("sqlite3WhereBegin", file = "src/where.c"), impl.symbol("sqlite3Select", file = "src/select.c")]
}

ael.Component("codegen") {
    title = "Code generator"
    parent = ref.component("sql_compiler")
    runtime = "caller thread"
    statement = "Generates bytecode for expressions, INSERT/UPDATE/DELETE/UPSERT, constraint checks with ON CONFLICT handling, triggers, and foreign-key enforcement."
    uses = [
        ael.Use(ref.component("planner")) { purpose = "WHERE loops for UPDATE/DELETE and INSERT ... SELECT." }
        ael.Use(ref.component("resolver")) { purpose = "Resolve CHECK, DEFAULT, generated columns, and RETURNING." }
        ael.Use(ref.component("schema")) { purpose = "Table/index/trigger/FK definitions." }
        ael.Use(ref.component("vdbe")) { purpose = "Emits opcodes.", via = [ref.interface("vdbe_bytecode")] }
    ]
    satisfies = [ref.requirement("acid_transactions")]
    preserves = [ref.invariant("statement_atomicity"), ref.invariant("foreign_keys_enforced")]
}

impl.Bind(ref.component("codegen")) {
    owns = [impl.glob("src/expr.c"), impl.glob("src/insert.c"), impl.glob("src/update.c"), impl.glob("src/delete.c"), impl.glob("src/upsert.c"), impl.glob("src/trigger.c"), impl.glob("src/fkey.c")]
    code = [impl.symbol("sqlite3ExprCodeTarget", file = "src/expr.c")]
}

ael.Component("schema") {
    title = "Schema and DDL"
    parent = ref.component("sql_compiler")
    runtime = "caller thread; Schema objects shared across shared-cache connections are guarded by the BtShared mutex"
    statement = "Owns prepare/reprepare and the in-memory schema cache, and generates code for DDL, transactions, savepoints, PRAGMA, ALTER, ANALYZE, ATTACH/DETACH, authorization, and virtual-table lifecycle."
    uses = [
        ael.Use(ref.component("parser")) { purpose = "sqlite3Prepare runs the parser." }
        ael.Use(ref.component("codegen")) { purpose = "DDL emits inserts into sqlite_schema." }
        ael.Use(ref.component("vdbe")) { purpose = "Finishes and runs programs; schema load runs SQL.", via = [ref.interface("vdbe_bytecode")] }
        ael.Use(ref.component("btree")) { purpose = "Reads meta values (schema cookie, encoding) and enters btree mutexes during prepare." }
        ael.Use(ref.component("builtin_functions")) { purpose = "Function lookup (sqlite3FindFunction) for user and built-in FuncDefs." }
    ]
    implements = [ref.interface("vtab_module_api")]
    satisfies = [ref.requirement("loadable_extensions"), ref.requirement("untrusted_input_safety")]
    preserves = [ref.invariant("schema_cookie_guards_plans"), ref.invariant("authorizer_checks_every_access"), ref.invariant("untrusted_schema_cannot_call_unsafe_functions"), ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("schema")) {
    owns = [impl.glob("src/build.c"), impl.glob("src/prepare.c"), impl.glob("src/callback.c"), impl.glob("src/alter.c"), impl.glob("src/analyze.c"), impl.glob("src/attach.c"), impl.glob("src/auth.c"), impl.glob("src/pragma.c"), impl.glob("src/vtab.c")]
    code = [impl.symbol("sqlite3InitOne", file = "src/prepare.c"), impl.symbol("sqlite3FinishCoding", file = "src/build.c")]
}

# --- Configs -------------------------------------------------------------------

ael.Config(ref.component("codegen"), "on_conflict") {
    title = "ON CONFLICT resolution"
    set_at = "dynamic"
    values = ["ROLLBACK", "ABORT", "FAIL", "IGNORE", "REPLACE"]
    default = "ABORT"
    statement = "Constraint-violation policy per statement (INSERT OR x / UPDATE OR x) or per constraint (ON CONFLICT clause): roll back the transaction, undo the statement, stop keeping prior rows, skip the row, or delete conflicting rows."
}

impl.Bind(ref.component("codegen").config("on_conflict")) {
    code = [
        impl.symbol("sqlite3GenerateConstraintChecks", file = "src/insert.c", purpose = "Emits constraint checks honoring each constraint's OE_* resolution action.")
        impl.symbol("OE_Rollback", file = "src/sqliteInt.h", purpose = "Start of the OE_Rollback..OE_Replace encoding carried into Vdbe.errorAction and OP_Halt p2.")
        impl.symbol("OE_Replace", file = "src/sqliteInt.h", purpose = "End of the OE_Rollback..OE_Replace conflict action encoding.")
        impl.symbol("OE_Update", file = "src/sqliteInt.h", purpose = "Separate conflict encoding for UPSERT (ON CONFLICT DO UPDATE/NOTHING).")
    ]
    verified_by = [impl.file("test/conflict.test"), impl.file("test/conflict2.test")]
}

ext.Pragma(ref.component("codegen"), "foreign_keys") {
    title = "PRAGMA foreign_keys"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["OFF", "ON"]
    default = "OFF"
    statement = "Enables foreign-key constraint enforcement and actions; off by default for backwards compatibility and cannot change inside a transaction."
}

impl.Bind(ref.component("codegen").config("foreign_keys")) {
    code = [impl.symbol("sqlite3FkCheck", file = "src/fkey.c"), impl.symbol("sqlite3FkActions", file = "src/fkey.c")]
    verified_by = [impl.file("test/fkey1.test"), impl.file("test/e_fkey.test")]
}

ext.Pragma(ref.component("codegen"), "recursive_triggers") {
    title = "PRAGMA recursive_triggers"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["OFF", "ON"]
    default = "OFF"
    statement = "Allows triggers to fire recursively and makes REPLACE conflict deletes fire DELETE triggers."
}

impl.Bind(ref.component("codegen").config("recursive_triggers")) {
    code = [impl.symbol("sqlite3CodeRowTrigger", file = "src/trigger.c")]
    verified_by = [impl.file("test/triggerC.test")]
}

ext.Pragma(ref.component("schema"), "trusted_schema") {
    title = "PRAGMA trusted_schema"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["ON", "OFF"]
    default = "ON"
    statement = "When OFF, SQL functions and virtual tables not marked SQLITE_INNOCUOUS cannot be invoked from views, triggers, CHECK/DEFAULT/generated-column expressions read from the schema."
    description = "Compile-time default is SQLITE_TRUSTED_SCHEMA; security-sensitive applications turn it OFF or enable SQLITE_DBCONFIG_DEFENSIVE."
}

impl.Bind(ref.component("schema").config("trusted_schema")) {
    code = [impl.symbol("sqlite3FindFunction", file = "src/callback.c")]
    verified_by = [impl.file("test/trustschema1.test")]
}

ext.Pragma(ref.component("planner"), "automatic_index") {
    title = "PRAGMA automatic_index"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["ON", "OFF"]
    default = "ON"
    statement = "Lets the planner build a transient index for one statement when that beats repeated full scans."
}

impl.Bind(ref.component("planner").config("automatic_index")) {
    code = [impl.symbol("whereLoopAddBtree", file = "src/where.c")]
    verified_by = [impl.file("test/autoindex1.test")]
}

# --- State ---------------------------------------------------------------------

ael.State(ref.component("schema"), "schema_cache") {
    title = "Schema cache"
    form = "cache"
    persistence = "memory"
    access = "shared_read"
    concurrency = "mutex"
    derived_from = ref.component("pager").state("database_file")
    invalidation = "Reloaded lazily by sqlite3Init when DB_SchemaLoaded is clear; cleared by sqlite3ResetOneSchema when OP_Transaction finds the schema cookie (meta 1) changed, after DDL, or on SQLITE_SCHEMA; shared across connections only with shared cache."
    consistency = "snapshot of sqlite_schema at the start of the read transaction that loaded it"
    statement = "Per-database Schema object: hash tables of Table, Index, Trigger, and FK definitions parsed from sqlite_schema, plus the schema cookie and file format it was loaded at."
    preserves = [ref.invariant("schema_cookie_guards_plans")]
}

ael.State(ref.component("parser"), "parse_tree") {
    title = "Parse tree"
    form = "ir"
    persistence = "memory"
    access = "shared_write"
    concurrency = "single_owner"
    statement = "Parse context and AST (Expr, ExprList, Select, SrcList) built by grammar actions; freed at the end of sqlite3Prepare or kept by RETURNING/triggers as needed."
}

ael.State(ref.component("planner"), "where_plan") {
    title = "WHERE plan"
    form = "ir"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "WhereInfo / WhereLoop candidates and the chosen path: per-table access method, index, and loop nesting order for one WHERE clause."
}

# --- Operations ----------------------------------------------------------------

ael.Operation(ref.component("schema"), "prepare") {
    title = "sqlite3_prepare_v2"
    interface = ref.interface("sql_language")
    statement = "Compiles one SQL statement: ensures the schema is loaded, runs the parser (whose actions resolve, plan, and generate code), and returns a READY VDBE or an error."
    description = "v2/v3 entry points retain the SQL text so sqlite3_step can re-prepare transparently on SQLITE_SCHEMA."
    calls = [ref.component("schema").operation("load_schema"), ref.component("parser").operation("parse"), ref.component("vdbe").operation("make_ready")]
    reads = [ref.component("schema").state("schema_cache")]
    writes = [ref.component("parser").state("parse_tree")]
    pre = ["Connection mutex held (entered by sqlite3LockAndPrepare)."]
    post = ["Returned statement was generated against the schema cookie it will verify in OP_Transaction."]
    errors = {
        SQLITE_ERROR = "Syntax error, unknown table/column/function, or semantic error."
        SQLITE_SCHEMA = "Schema changed during prepare and the single retry failed."
        SQLITE_AUTH = "Authorizer denied an access."
        SQLITE_TOOBIG = "SQL text longer than SQLITE_LIMIT_SQL_LENGTH."
        SQLITE_NOMEM = "Parser or code-generator allocation failed."
    }
    preserves = [ref.invariant("schema_cookie_guards_plans")]
}

impl.Bind(ref.component("schema").operation("prepare")) {
    code = [
        impl.symbol("sqlite3Prepare", file = "src/prepare.c", purpose = "Ensures schema load and drives parsing and code generation for one statement.")
        impl.file("src/prepare.c", purpose = "Defines sqlite3LockAndPrepare (retries once on SQLITE_SCHEMA after schema reset) and schemaIsValid (compares schema cookies on error); file-anchored because C macros hide them from the symbol extractor.")
    ]
    verified_by = [impl.file("test/capi3.test"), impl.file("test/schema.test"), impl.file("test/schema2.test")]
}

ael.Operation(ref.component("schema"), "load_schema") {
    title = "Load schema"
    statement = "Reads sqlite_schema for each attached database by running SELECT through the VDBE and parsing each CREATE statement into the schema cache (sqlite3InitCallback)."
    calls = [ref.component("btree").operation("begin_trans"), ref.component("parser").operation("parse")]
    writes = [ref.component("schema").state("schema_cache")]
    errors = {
        SQLITE_CORRUPT = "A sqlite_schema row is malformed (bad root page, unparsable SQL in non-writable_schema mode)."
        SQLITE_ERROR = "Unsupported file format number or text encoding mismatch."
        SQLITE_BUSY = "Could not get a read lock to load the schema."
    }
    preserves = [ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("schema").operation("load_schema")) {
    code = [impl.symbol("sqlite3InitOne", file = "src/prepare.c"), impl.symbol("sqlite3InitCallback", file = "src/prepare.c")]
    verified_by = [impl.file("test/schema3.test"), impl.file("test/corruptI.test")]
}

ael.Operation(ref.component("parser"), "parse") {
    title = "Tokenize and parse SQL"
    interface = ref.interface("sql_language")
    statement = "Tokenizes SQL with sqlite3GetToken and drives the Lemon parser, checking sqlite3_interrupt and SQLITE_LIMIT_SQL_LENGTH; grammar reductions invoke code generation."
    writes = [ref.component("parser").state("parse_tree")]
    calls = [ref.component("codegen").operation("code_dml"), ref.component("schema").operation("code_ddl"), ref.component("planner").operation("plan_select"), ref.component("schema").operation("code_transaction"), ref.component("schema").operation("code_pragma")]
    effects = ["allocates"]
    errors = {
        SQLITE_ERROR = "near \"x\": syntax error, or parser stack overflow (YYSTACKDEPTH)."
        SQLITE_INTERRUPT = "Interrupted during parsing."
    }
    preserves = [ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("parser").operation("parse")) {
    code = [
        impl.file("src/tokenize.c", purpose = "Defines sqlite3RunParser and sqlite3GetToken (file-anchored because C macros hide them from the symbol extractor).")
        impl.file("src/parse.y", purpose = "Lemon SQL grammar whose generated push parser is driven by sqlite3RunParser.")
    ]
    verified_by = [impl.file("test/tokenize.test"), impl.file("test/parser1.test")]
}

ael.Operation(ref.component("parser"), "complete") {
    title = "sqlite3_complete"
    statement = "sqlite3_complete: reports whether text ends a full SQL statement (semicolon outside strings, comments, and CREATE TRIGGER bodies) without parsing it."
    effects = { forbids = ["io", "blocking"] }
}

impl.Bind(ref.component("parser").operation("complete")) {
    code = [impl.symbol("sqlite3_complete", file = "src/complete.c")]
    verified_by = [impl.file("test/main.test")]
}

ael.Operation(ref.component("resolver"), "resolve_names") {
    title = "Resolve names"
    statement = "Resolves column references, aliases, aggregate/window usage, and function names in expressions and SELECTs, reporting ambiguous or unknown names."
    calls = [ref.component("schema").operation("authorize")]
    reads = [ref.component("schema").state("schema_cache")]
    writes = [ref.component("parser").state("parse_tree")]
    errors = { SQLITE_ERROR = "no such column / ambiguous column name / misuse of aggregate." }
    effects = { forbids = ["io", "blocking"] }
}

impl.Bind(ref.component("resolver").operation("resolve_names")) {
    code = [impl.symbol("sqlite3ResolveExprNames", file = "src/resolve.c"), impl.symbol("sqlite3ResolveSelectNames", file = "src/resolve.c"), impl.symbol("lookupName", file = "src/resolve.c"), impl.symbol("resolveSelectStep", file = "src/resolve.c")]
    verified_by = [impl.file("test/e_resolve.test"), impl.file("test/resolver01.test")]
}

ael.Operation(ref.component("planner"), "plan_select") {
    title = "Plan SELECT"
    statement = "Codes a SELECT: rewrites window functions, flattens or co-routines subqueries, pushes WHERE terms down, handles compound SELECTs, and generates aggregate/sort loops."
    calls = [ref.component("resolver").operation("resolve_names"), ref.component("planner").operation("plan_where"), ref.component("codegen").operation("code_expr")]
    writes = [ref.component("parser").state("parse_tree")]
    errors = { SQLITE_ERROR = "Too many terms in compound SELECT, or invalid window specification." }
}

impl.Bind(ref.component("planner").operation("plan_select")) {
    code = [impl.symbol("sqlite3Select", file = "src/select.c"), impl.symbol("flattenSubquery", file = "src/select.c"), impl.symbol("pushDownWhereTerms", file = "src/select.c"), impl.symbol("sqlite3WindowRewrite", file = "src/window.c"), impl.symbol("multiSelect", file = "src/select.c")]
    verified_by = [impl.file("test/select1.test"), impl.file("test/selectA.test"), impl.file("test/window1.test")]
}

ael.Operation(ref.component("planner"), "plan_where") {
    title = "Plan WHERE loops"
    statement = "Analyzes WHERE terms, enumerates WhereLoop access paths per table (full scan, rowid, index, automatic index, virtual-table xBestIndex), chooses the cheapest join order with an N-best path solver, and emits the nested loops."
    reads = [ref.component("schema").state("schema_cache")]
    writes = [ref.component("planner").state("where_plan")]
    calls = [ref.component("codegen").operation("code_expr")]
    errors = { SQLITE_ERROR = "No query solution (e.g. virtual table rejected every plan) or too many tables in a join (> 64)." }
    effects = { forbids = ["io", "blocking"] }
}

impl.Bind(ref.component("planner").operation("plan_where")) {
    code = [impl.symbol("sqlite3WhereBegin", file = "src/where.c"), impl.symbol("sqlite3WhereEnd", file = "src/where.c"), impl.symbol("wherePathSolver", file = "src/where.c"), impl.symbol("whereLoopAddAll", file = "src/where.c"), impl.symbol("sqlite3WhereCodeOneLoopStart", file = "src/wherecode.c"), impl.symbol("sqlite3WhereExprAnalyze", file = "src/whereexpr.c")]
    verified_by = [impl.file("test/where.test"), impl.file("test/whereA.test"), impl.file("test/analyze3.test")]
}

ael.Operation(ref.component("codegen"), "code_expr") {
    title = "Code expressions"
    statement = "Generates register code for expressions, including subqueries, IN operators (with ephemeral tables), CASE, collations, and constant factoring."
    effects = { forbids = ["io", "blocking"] }
    errors = { SQLITE_ERROR = "Expression tree too deep (SQLITE_LIMIT_EXPR_DEPTH) or wrong number of function arguments." }
}

impl.Bind(ref.component("codegen").operation("code_expr")) {
    code = [impl.symbol("sqlite3ExprCodeTarget", file = "src/expr.c")]
    verified_by = [impl.file("test/e_expr.test"), impl.file("test/in.test")]
}

ael.Operation(ref.component("codegen"), "code_dml") {
    title = "Code INSERT/UPDATE/DELETE"
    statement = "Generates INSERT/UPDATE/DELETE/UPSERT programs: opens write cursors, emits constraint checks honoring each constraint's ON CONFLICT action, maintains indexes, fires triggers, and enforces foreign keys."
    description = "RETURNING rows are buffered in an ephemeral table before being yielded."
    calls = [ref.component("planner").operation("plan_where"), ref.component("codegen").operation("code_expr"), ref.component("codegen").operation("code_triggers"), ref.component("codegen").operation("code_foreign_keys"), ref.component("schema").operation("authorize")]
    reads = [ref.component("schema").state("schema_cache")]
    errors = {
        SQLITE_ERROR = "Table is read-only (shadow table, view without INSTEAD OF trigger), or UPSERT target does not match a unique index."
        SQLITE_AUTH = "Authorizer denied the write."
    }
    preserves = [ref.invariant("statement_atomicity")]
}

impl.Bind(ref.component("codegen").operation("code_dml")) {
    code = [
        impl.symbol("sqlite3Insert", file = "src/insert.c")
        impl.symbol("sqlite3GenerateConstraintChecks", file = "src/insert.c", purpose = "Orders checks NOT NULL -> CHECK -> rowid/PK uniqueness -> unique indexes, deferring REPLACE deletes until all ABORT-class checks pass.")
        impl.symbol("sqlite3CompleteInsertion", file = "src/insert.c")
        impl.symbol("sqlite3Update", file = "src/update.c")
        impl.symbol("sqlite3DeleteFrom", file = "src/delete.c")
        impl.symbol("sqlite3GenerateRowDelete", file = "src/delete.c")
        impl.symbol("sqlite3UpsertDoUpdate", file = "src/upsert.c")
        impl.symbol("sqlite3MultiWrite", file = "src/build.c", purpose = "Marks statements that may modify multiple rows so a statement journal is opened when needed.")
        impl.symbol("sqlite3MayAbort", file = "src/build.c", purpose = "Flags that a statement can abort mid-flight, requiring statement-journal rollback capability.")
    ]
    verified_by = [impl.file("test/insert.test"), impl.file("test/update.test"), impl.file("test/upsert1.test"), impl.file("test/conflict.test")]
}

ael.Operation(ref.component("codegen"), "code_triggers") {
    title = "Code triggers"
    statement = "Compiles BEFORE/AFTER/INSTEAD OF row triggers into sub-programs (OP_Program) invoked per row, with recursion depth bounded by SQLITE_LIMIT_TRIGGER_DEPTH."
    errors = { SQLITE_ERROR = "too many levels of trigger recursion." }
}

impl.Bind(ref.component("codegen").operation("code_triggers")) {
    code = [impl.symbol("sqlite3CodeRowTrigger", file = "src/trigger.c"), impl.symbol("sqlite3CodeRowTriggerDirect", file = "src/trigger.c")]
    verified_by = [impl.file("test/trigger1.test"), impl.file("test/triggerC.test")]
}

ael.Operation(ref.component("codegen"), "code_foreign_keys") {
    title = "Code foreign key checks"
    statement = "Emits parent/child lookups and counter updates for FK constraints: immediate violations fail the statement, deferred violations are counted and checked at COMMIT; ON DELETE/UPDATE actions run as generated triggers."
    when = [ael.ConfigGate { config = ref.component("codegen").config("foreign_keys"), any_of = ["ON"] }]
    errors = { SQLITE_CONSTRAINT_FOREIGNKEY = "Immediate FK violation at statement end, or deferred violations at COMMIT." }
    preserves = [ref.invariant("foreign_keys_enforced")]
}

impl.Bind(ref.component("codegen").operation("code_foreign_keys")) {
    code = [impl.symbol("sqlite3FkCheck", file = "src/fkey.c"), impl.symbol("sqlite3FkActions", file = "src/fkey.c")]
    verified_by = [impl.file("test/fkey2.test"), impl.file("test/e_fkey.test")]
}

ael.Operation(ref.component("schema"), "code_ddl") {
    title = "Code DDL"
    statement = "Generates CREATE/DROP TABLE/INDEX/VIEW/TRIGGER programs that allocate or free root pages, write sqlite_schema rows, bump the schema cookie, and reparse the schema."
    calls = [ref.component("schema").operation("authorize")]
    writes = [ref.component("schema").state("schema_cache")]
    errors = {
        SQLITE_ERROR = "Object already exists, reserved name (sqlite_*), or invalid definition."
        SQLITE_LOCKED = "DROP of a table with an open cursor on the same connection."
    }
    preserves = [ref.invariant("schema_cookie_guards_plans")]
}

impl.Bind(ref.component("schema").operation("code_ddl")) {
    code = [impl.symbol("sqlite3StartTable", file = "src/build.c"), impl.symbol("sqlite3EndTable", file = "src/build.c"), impl.symbol("sqlite3CreateIndex", file = "src/build.c"), impl.symbol("sqlite3ChangeCookie", file = "src/build.c")]
    verified_by = [impl.file("test/e_createtable.test"), impl.file("test/index.test")]
}

ael.Operation(ref.component("schema"), "code_transaction") {
    title = "Code BEGIN/COMMIT/SAVEPOINT"
    statement = "Generates BEGIN [DEFERRED|IMMEDIATE|EXCLUSIVE], COMMIT/END, ROLLBACK, SAVEPOINT, RELEASE, and ROLLBACK TO programs (OP_AutoCommit, OP_Transaction, OP_Savepoint)."
    errors = {
        SQLITE_ERROR = "cannot start a transaction within a transaction / no such savepoint."
        SQLITE_BUSY = "IMMEDIATE/EXCLUSIVE could not obtain RESERVED/EXCLUSIVE at BEGIN (raised at execution)."
    }
}

impl.Bind(ref.component("schema").operation("code_transaction")) {
    code = [impl.symbol("sqlite3BeginTransaction", file = "src/build.c"), impl.symbol("sqlite3Savepoint", file = "src/build.c"), impl.symbol("sqlite3BeginWriteOperation", file = "src/build.c"), impl.symbol("sqlite3MayAbort", file = "src/build.c")]
    verified_by = [impl.file("test/trans.test"), impl.file("test/savepoint.test")]
}

ael.Operation(ref.component("schema"), "code_pragma") {
    title = "Code PRAGMA"
    statement = "Generates code for PRAGMA statements, many of which call pager/btree setters directly at compile time (synchronous, cache_size, locking_mode) or emit OP_JournalMode, OP_IntegrityCk, OP_Checkpoint."
    errors = { SQLITE_ERROR = "Unknown pragma is silently ignored; invalid argument values raise errors for some pragmas." }
}

impl.Bind(ref.component("schema").operation("code_pragma")) {
    code = [impl.symbol("sqlite3Pragma", file = "src/pragma.c")]
    verified_by = [impl.file("test/pragma.test"), impl.file("test/pragma2.test")]
}

ael.Operation(ref.component("schema"), "alter_analyze_attach") {
    title = "ALTER, ANALYZE, ATTACH"
    statement = "ALTER TABLE rewrites stored CREATE text via SQL functions and verifies the new schema parses; ANALYZE writes sqlite_stat1/stat4; ATTACH/DETACH add or remove Btrees on the connection."
    errors = {
        SQLITE_ERROR = "ALTER would leave a schema that no longer parses (error, nothing changed); too many attached databases; database is locked on DETACH."
    }
}

impl.Bind(ref.component("schema").operation("alter_analyze_attach")) {
    code = [impl.symbol("sqlite3AlterRenameTable", file = "src/alter.c"), impl.symbol("sqlite3Analyze", file = "src/analyze.c"), impl.symbol("attachFunc", file = "src/attach.c")]
    verified_by = [impl.file("test/alter.test"), impl.file("test/analyze.test"), impl.file("test/attach.test")]
}

ael.Operation(ref.component("schema"), "authorize") {
    title = "Authorizer callback"
    statement = "Invokes the sqlite3_set_authorizer callback at compile time for every table/column read, write, DDL, PRAGMA, and function use; DENY fails prepare, IGNORE substitutes NULL reads or skips writes."
    errors = { SQLITE_AUTH = "Callback returned SQLITE_DENY." }
    preserves = [ref.invariant("authorizer_checks_every_access")]
}

impl.Bind(ref.component("schema").operation("authorize")) {
    code = [impl.symbol("sqlite3AuthCheck", file = "src/auth.c"), impl.symbol("sqlite3_set_authorizer", file = "src/auth.c")]
    verified_by = [impl.file("test/auth.test"), impl.file("test/auth2.test")]
}

ael.Operation(ref.component("schema"), "vtab_lifecycle") {
    title = "Virtual table lifecycle"
    interface = ref.interface("vtab_module_api")
    statement = "Creates/connects virtual tables (xCreate/xConnect + sqlite3_declare_vtab) and drives their transaction callbacks xBegin/xSync/xCommit/xRollback alongside the b-tree commit."
    errors = {
        SQLITE_ERROR = "Module not found or declare_vtab schema invalid."
        SQLITE_LOCKED = "Virtual table in use during DROP."
    }
}

impl.Bind(ref.component("schema").operation("vtab_lifecycle")) {
    code = [impl.symbol("sqlite3VtabCallCreate", file = "src/vtab.c"), impl.symbol("sqlite3VtabBegin", file = "src/vtab.c"), impl.symbol("sqlite3VtabSync", file = "src/vtab.c"), impl.symbol("sqlite3VtabFinishParse", file = "src/vtab.c")]
    verified_by = [impl.file("test/vtab1.test"), impl.file("test/vtabA.test")]
}

# --- Invariants ----------------------------------------------------------------

ael.Invariant("schema_cookie_guards_plans") {
    title = "Schema cookie guards plans"
    category = "consistency"
    statement = "A prepared statement only executes against the schema it was compiled for: OP_Transaction compares the schema cookie and fails with SQLITE_SCHEMA (auto-reprepared for v2/v3) if it moved."
    scope = [ref.component("schema"), ref.component("schema").state("schema_cache"), ref.component("vdbe").operation("exec")]
}

impl.Bind(ref.invariant("schema_cookie_guards_plans")) {
    verified_by = [impl.file("test/schema.test"), impl.file("test/schema5.test"), impl.file("test/capi3.test")]
}

ael.Invariant("authorizer_checks_every_access") {
    title = "Authorizer checks every access"
    category = "security"
    statement = "When an authorizer is registered, every table and column access and every schema-changing action compiled into a statement is reported to it before the statement can run."
    scope = [ref.component("schema"), ref.component("resolver"), ref.component("codegen")]
}

impl.Bind(ref.invariant("authorizer_checks_every_access")) {
    verified_by = [impl.file("test/auth.test"), impl.file("test/auth3.test")]
}

ael.Invariant("untrusted_schema_cannot_call_unsafe_functions") {
    title = "Untrusted schema blocks unsafe functions"
    category = "security"
    statement = "With trusted_schema=OFF, functions and virtual tables not marked SQLITE_INNOCUOUS cannot be reached from expressions stored in the schema (views, triggers, CHECK, DEFAULT, generated columns)."
    scope = [ref.component("schema"), ref.component("resolver")]
    when = [ael.ConfigGate { config = ref.component("schema").config("trusted_schema"), any_of = ["OFF"] }]
}

impl.Bind(ref.invariant("untrusted_schema_cannot_call_unsafe_functions")) {
    verified_by = [impl.file("test/trustschema1.test")]
}

ael.Invariant("foreign_keys_enforced") {
    title = "Foreign keys enforced"
    category = "consistency"
    statement = "With foreign_keys=ON, no committed transaction leaves a child row whose parent key does not exist (immediate constraints at statement end, deferred at COMMIT)."
    scope = [ref.component("codegen"), ref.component("vdbe").operation("halt")]
    when = [ael.ConfigGate { config = ref.component("codegen").config("foreign_keys"), any_of = ["ON"] }]
}

impl.Bind(ref.invariant("foreign_keys_enforced")) {
    verified_by = [impl.file("test/fkey2.test"), impl.file("test/e_fkey.test")]
}

# --- Decisions -----------------------------------------------------------------

ael.Decision("lemon_parser_generator") {
    title = "Lemon-generated LALR(1) parser"
    statement = "The SQL grammar is compiled by SQLite's own Lemon LALR(1) generator into a re-entrant push parser driven by the tokenizer."
    rationale = "Push parsing lets the tokenizer control flow (interrupt checks, length limits), Lemon parsers are thread-safe and never leak on syntax errors, and the generator ships in-tree so builds need no yacc/bison."
    governs = [ref.component("parser"), ref.component("lemon")]
    rejected_alternatives = {
        yacc_bison = "Pull parsers with global state are not re-entrant and leak semantic values on error recovery."
        hand_written_recursive_descent = "Harder to keep unambiguous as the grammar grows; recursion depth tied to input nesting."
    }
}

ael.Decision("cost_based_nbest_planner") {
    title = "Cost-based n-best planner"
    statement = "Join order and index choice are made by a cost-based N-best path search (NGQP) over WhereLoop candidates, informed by optional ANALYZE statistics."
    rationale = "Keeps planning polynomial for many-way joins while avoiding the greedy planner's bad join orders; stats remain optional so plans are stable without ANALYZE."
    governs = [ref.component("planner")]
    rejected_alternatives = {
        greedy_nearest_neighbor = "The pre-3.8.0 planner picked locally best loops and produced catastrophic plans for some joins."
        exhaustive_dynamic_programming = "Exponential in tables; too slow for embedded prepare latency budgets."
    }
}

ael.Tradeoff("foreign_keys_off_by_default") {
    title = "Foreign keys off by default"
    statement = "Foreign keys are off unless enabled per connection, preserving behavior of pre-3.6.19 applications at the cost of silent referential violations."
    rationale = "Backward compatibility of existing schemas that declared FKs but never relied on enforcement."
    via = [ref.component("codegen").config("foreign_keys")]
    sides = [
        ael.TradeoffSide { item = ref.constraint("file_format_backward_compatible"), direction = "improves", explanation = "Old applications keep working unchanged." }
        ael.TradeoffSide { item = ref.requirement("acid_transactions"), direction = "degrades", explanation = "Consistency of declared FK relationships is not enforced by default." }
    ]
}
