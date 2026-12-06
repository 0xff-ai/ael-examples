"""Extensions under ext/: full-text search, R-Tree/Geopoly, sessions/changesets, RBU, recovery, integrity check,
index expert, ICU, the misc loadable-extension collection, query-result formatting, vector search, and the
JNI and WASM language bindings.

Every API-only extension forbids core_headers (sqliteInt.h): it must build against sqlite3.h/sqlite3ext.h alone so it
can be compiled as a loadable extension. The session extension is the deliberate exception (see decision
session_uses_core_internals).
"""
import ael
import ael.impl
import ael.ref
import ext

ael.Component("extensions") {
    title = "Extensions"
    runtime = "inside the host connection's thread when registered (compiled-in or loaded)"
    statement = "Catch-all owner of ext/: every extension directory, including new ones, until assigned to a child component."
    uses = [ael.Use(ref.component("c_api")) { purpose = "Extensions call the library through sqlite3.h or the sqlite3_api_routines table.", via = [ref.interface("extension_abi")] }]
    satisfies = [ref.requirement("loadable_extensions")]
}

impl.Bind(ref.component("extensions")) {
    owns = [impl.glob("ext/**")]
}

ael.Component("fts3") {
    title = "FTS3"
    parent = ref.component("extensions")
    runtime = "virtual-table callbacks on the connection thread"
    statement = "FTS3/FTS4 full-text index virtual table storing segment b-trees in shadow tables (%_content, %_segments, %_segdir), with pluggable tokenizers and incremental merge."
    implements = [ref.interface("vtab_module_api")]
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
}

impl.Bind(ref.component("fts3")) {
    owns = [impl.glob("ext/fts3/**")]
    code = [impl.symbol("sqlite3Fts3Init", file = "ext/fts3/fts3.c")]
}

ael.Component("fts5") {
    title = "FTS5"
    parent = ref.component("extensions")
    runtime = "virtual-table callbacks on the connection thread"
    statement = "FTS5 full-text search: LSM-style segment index in %_data/%_idx shadow tables, BM25 and custom auxiliary functions, pluggable tokenizers via fts5_api."
    implements = [ref.interface("vtab_module_api")]
    uses = [ael.Use(ref.component("c_api")) { purpose = "Reads and writes %_data/%_idx shadow tables with prepared statements.", via = [ref.interface("extension_abi")] }]
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
    preserves = [ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("fts5")) {
    owns = [impl.glob("ext/fts5/**")]
    code = [impl.symbol("sqlite3Fts5Init", file = "ext/fts5/fts5_main.c")]
}

ael.Component("rtree") {
    title = "R-Tree and geopoly"
    parent = ref.component("extensions")
    runtime = "virtual-table callbacks on the connection thread"
    statement = "R*Tree spatial index and Geopoly virtual tables storing nodes in %_node/%_parent/%_rowid shadow tables."
    implements = [ref.interface("vtab_module_api")]
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
}

impl.Bind(ref.component("rtree")) {
    owns = [impl.glob("ext/rtree/**")]
    code = [impl.symbol("sqlite3RtreeInit", file = "ext/rtree/rtree.c")]
}

ael.Component("session") {
    title = "Session extension"
    parent = ref.component("extensions")
    runtime = "connection thread via the pre-update hook"
    statement = "Session extension: records row changes through the pre-update hook and produces, inverts, concatenates, and applies changesets/patchsets with application conflict handlers."
    implements = [ref.interface("changeset_format")]
    uses = [ael.Use(ref.component("c_api")) { purpose = "sqlite3_preupdate_hook and statement APIs." }, ael.Use(ref.component("vdbe_internals")) { purpose = "Fast access to pre-update values in non-amalgamation builds." }]
}

impl.Bind(ref.component("session")) {
    owns = [impl.glob("ext/session/**", purpose = "Session extension; unlike API-only extensions, sqlite3session.c deliberately includes sqliteInt.h and vdbeInt.h in non-amalgamation builds (see decision session_uses_core_internals).")]
    code = [impl.symbol("sqlite3session_create", file = "ext/session/sqlite3session.c")]
}

ael.Component("rbu") {
    title = "RBU"
    parent = ref.component("extensions")
    runtime = "application thread driving sqlite3rbu_step; may be resumed in a later process"
    uses = [ael.Use(ref.component("c_api")) { purpose = "Drives the target and RBU databases with prepared statements and installs the rbu VFS shim.", via = [ref.interface("extension_abi")] }]
    statement = "Resumable Bulk Update: applies large updates from an RBU database by building a <db>-oal WAL image in resumable steps, then renaming it to <db>-wal and checkpointing incrementally."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
}

impl.Bind(ref.component("rbu")) {
    owns = [impl.glob("ext/rbu/**")]
    code = [impl.symbol("sqlite3rbu_open", file = "ext/rbu/sqlite3rbu.c")]
}

ael.Component("recover") {
    title = "Recovery extension"
    parent = ref.component("extensions")
    runtime = "application thread"
    statement = "sqlite3_recover: salvages as much data as possible from a corrupt database by scanning raw pages via sqlite_dbpage, into a new database or SQL script."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
}

impl.Bind(ref.component("recover")) {
    owns = [impl.glob("ext/recover/**")]
    code = [impl.symbol("sqlite3_recover_init", file = "ext/recover/sqlite3recover.c")]
}

ael.Component("intck") {
    title = "Incremental integrity check"
    parent = ref.component("extensions")
    runtime = "application thread"
    statement = "Incremental integrity check: runs PRAGMA integrity_check-equivalent work in small resumable steps so long checks do not hold read transactions."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
}

impl.Bind(ref.component("intck")) {
    owns = [impl.glob("ext/intck/**")]
    code = [impl.symbol("sqlite3_intck_open", file = "ext/intck/sqlite3intck.c")]
}

ael.Component("expert") {
    title = "Index expert"
    parent = ref.component("extensions")
    runtime = "application thread"
    statement = "Index expert: proposes indexes for a workload by planning queries against a copy of the schema with candidate indexes declared."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
}

impl.Bind(ref.component("expert")) {
    owns = [impl.glob("ext/expert/**")]
    code = [impl.symbol("sqlite3_expert_new", file = "ext/expert/sqlite3expert.c")]
}

ael.Component("icu") {
    title = "ICU"
    parent = ref.component("extensions")
    runtime = "connection thread"
    statement = "ICU integration: Unicode-aware upper/lower, LIKE, REGEXP, and locale collations backed by the ICU library."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
}

impl.Bind(ref.component("icu")) {
    owns = [impl.glob("ext/icu/**")]
    code = [impl.symbol("sqlite3IcuInit", file = "ext/icu/icu.c")]
}

ael.Component("misc") {
    title = "Misc loadable extensions"
    parent = ref.component("extensions")
    runtime = "connection thread"
    statement = "Independent single-file loadable extensions: functions (decimal, regexp, sha3, uuid...), virtual tables (series, csv, zipfile, fileio...), and shim VFSes (appendvfs, cksumvfs, vfslog...)."
    uses = [ael.Use(ref.component("zlib")) { purpose = "zipfile, sqlar, and compress extensions." }]
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Each file must build standalone against sqlite3ext.h." }]
}

impl.Bind(ref.component("misc")) {
    owns = [impl.glob("ext/misc/**")]
    code = [impl.symbol("sqlite3_series_init", file = "ext/misc/series.c"), impl.symbol("sqlite3_zipfile_init", file = "ext/misc/zipfile.c")]
}

ael.Component("qrf") {
    title = "Query result formatter"
    parent = ref.component("extensions")
    runtime = "caller thread"
    statement = "Query result formatter used by the CLI shell and Tcl binding to render statement output in many text formats."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "API-only client." }]
}

impl.Bind(ref.component("qrf")) {
    owns = [impl.glob("ext/qrf/**")]
    code = [impl.symbol("sqlite3_format_query_result", file = "ext/qrf/qrf.c")]
}

ael.Component("vec1") {
    title = "vec1 vector search"
    parent = ref.component("extensions")
    runtime = "connection thread plus optional pthread worker pool"
    statement = "vec1 vector-search extension with SIMD (AVX2) kernels, loaded through sqlite3_extension_init."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Loadable-extension build must not depend on sqliteInt.h." }]
}

impl.Bind(ref.component("vec1")) {
    owns = [impl.glob("ext/vec1/**")]
    code = [impl.symbol("sqlite3_extension_init", file = "ext/vec1/vec1.c")]
}

ael.Component("jni") {
    title = "JNI binding"
    parent = ref.component("extensions")
    runtime = "JVM threads via JNI"
    statement = "Java Native Interface binding (org.sqlite.jni) wrapping the C API one-to-one plus Java callback adapters."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "Binding uses the public API only." }]
}

impl.Bind(ref.component("jni")) {
    owns = [impl.glob("ext/jni/**")]
    code = [impl.symbol("Java_org_sqlite_jni_capi_CApi_init", file = "ext/jni/src/c/sqlite3-jni.c")]
}

ael.Component("wasm") {
    title = "WASM and JS binding"
    parent = ref.component("extensions")
    runtime = "browser main thread or Web Worker (Emscripten build)"
    statement = "WebAssembly build and JavaScript APIs (oo1, worker1, promiser) with OPFS and kvvfs persistence."
    forbids = [ael.Forbid(ref.component("core_headers")) { reason = "sqlite3-wasm.c exports wrappers over the public API." }]
}

impl.Bind(ref.component("wasm")) {
    owns = [impl.glob("ext/wasm/**")]
    code = [impl.symbol("sqlite3__wasm_pstack_ptr", file = "ext/wasm/api/sqlite3-wasm.c")]
}

# --- Interfaces ----------------------------------------------------------------

ael.Interface("changeset_format") {
    title = "Changeset format"
    mechanism = "format"
    compatibility = "Changesets and patchsets written by any release are readable by later releases; 'T'/'P' table headers and per-row op codes are fixed."
    statement = "Session changeset/patchset binary format: per-table headers (column count, PK flags, name) followed by INSERT/UPDATE/DELETE records with old/new values."
    preserves = [ref.invariant("changeset_apply_is_atomic")]
}

impl.Bind(ref.interface("changeset_format")) {
    code = [impl.symbol("sqlite3changeset_apply_v2", file = "ext/session/sqlite3session.c")]
}

# --- Operations ----------------------------------------------------------------

ael.Operation(ref.component("fts5"), "query_and_merge") {
    title = "FTS5 query and merge"
    interface = ref.interface("vtab_module_api")
    statement = "Answers MATCH queries by merging doclists across index segments and incrementally merges segments on write (automerge/crisismerge), all inside the host transaction."
    calls = [ref.component("c_api").operation("exec")]
    errors = { SQLITE_CORRUPT_VTAB = "Shadow-table records fail structural checks; never trusted blindly." }
    preserves = [ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("fts5").operation("query_and_merge")) {
    code = [impl.symbol("sqlite3Fts5IndexQuery", file = "ext/fts5/fts5_index.c"), impl.symbol("sqlite3Fts5IndexMerge", file = "ext/fts5/fts5_index.c")]
    verified_by = [impl.file("ext/fts5/test/fts5aa.test"), impl.file("ext/fts5/test/fts5corrupt.test")]
}

ael.Operation(ref.component("fts3"), "fts3_query") {
    title = "FTS3 query"
    interface = ref.interface("vtab_module_api")
    statement = "Evaluates FTS3/4 MATCH expressions over segment b-trees and maintains segments on insert/delete."
    errors = { SQLITE_CORRUPT_VTAB = "Malformed segment data detected (sqlite3Fts3Corrupt)." }
}

impl.Bind(ref.component("fts3").operation("fts3_query")) {
    code = [impl.symbol("fts3FilterMethod", file = "ext/fts3/fts3.c"), impl.symbol("sqlite3Fts3Corrupt", file = "ext/fts3/fts3.c")]
    verified_by = [impl.file("test/fts3aa.test"), impl.file("test/fts3corrupt.test")]
}

ael.Operation(ref.component("rtree"), "rtree_search") {
    title = "R-Tree search"
    interface = ref.interface("vtab_module_api")
    statement = "Answers bounding-box and custom geometry queries with a priority-queue descent of R*Tree nodes; inserts use R* split heuristics."
    errors = { SQLITE_CORRUPT_VTAB = "Node depth or parent pointers inconsistent." }
}

impl.Bind(ref.component("rtree").operation("rtree_search")) {
    code = [impl.symbol("rtreeFilter", file = "ext/rtree/rtree.c")]
    verified_by = [impl.file("ext/rtree/rtree1.test"), impl.file("ext/rtree/rtree2.test")]
}

ael.Operation(ref.component("session"), "apply_changeset") {
    title = "sqlite3changeset_apply_v2"
    interface = ref.interface("changeset_format")
    statement = "Applies a changeset inside a SAVEPOINT, invoking the conflict handler for DATA/NOTFOUND/CONFLICT/CONSTRAINT/FOREIGN_KEY cases; SQLITE_CHANGESET_ABORT rolls everything back."
    calls = [ref.component("c_api").operation("exec")]
    errors = {
        SQLITE_ABORT = "Conflict handler returned SQLITE_CHANGESET_ABORT; no changes remain."
        SQLITE_CORRUPT = "Changeset blob malformed."
    }
    preserves = [ref.invariant("changeset_apply_is_atomic")]
}

impl.Bind(ref.component("session").operation("apply_changeset")) {
    code = [impl.symbol("sqlite3changeset_apply_v2", file = "ext/session/sqlite3session.c"), impl.symbol("sqlite3changeset_apply", file = "ext/session/sqlite3session.c")]
    verified_by = [impl.file("ext/session/session1.test"), impl.file("ext/session/changesetfuzz1.test")]
}

ael.Operation(ref.component("rbu"), "rbu_step") {
    title = "sqlite3rbu_step"
    statement = "Performs one unit of RBU work: during the OAL stage writes rows into the *-oal file; at the move stage renames *-oal to *-wal; during the checkpoint stage backfills frames incrementally; progress is saved in the RBU state table for resumption."
    calls = [ref.component("c_api").operation("exec")]
    effects = ["io", "blocking"]
    errors = {
        SQLITE_BUSY = "Another connection holds a lock preventing the rename or checkpoint; retry later."
        SQLITE_ERROR = "RBU database malformed or target schema mismatch."
    }
    preserves = [ref.invariant("rbu_updates_appear_atomically")]
}

impl.Bind(ref.component("rbu").operation("rbu_step")) {
    code = [
        impl.symbol("sqlite3rbu_step", file = "ext/rbu/sqlite3rbu.c", purpose = "Advances OAL construction (invisible to rollback-mode clients), move, or incremental checkpoint stage.")
        impl.symbol("rbuMoveOalFile", file = "ext/rbu/sqlite3rbu.c", purpose = "Renames *-oal to *-wal as the atomic commit point exposing all RBU changes at once.")
        impl.symbol("sqlite3rbu_close", file = "ext/rbu/sqlite3rbu.c")
    ]
    verified_by = [impl.file("ext/rbu/rbu1.test"), impl.file("ext/rbu/rbu10.test")]
}

ael.Operation(ref.component("recover"), "recover_step") {
    title = "sqlite3_recover_step"
    statement = "Scans database pages through sqlite_dbpage, reconstructs schema and rows (lost-and-found for orphans), and writes them to the output database."
    errors = { SQLITE_NOMEM = "Allocation failed; partial output is preserved." }
}

impl.Bind(ref.component("recover").operation("recover_step")) {
    code = [impl.symbol("sqlite3_recover_step", file = "ext/recover/sqlite3recover.c")]
    verified_by = [impl.file("ext/recover/recover1.test"), impl.file("ext/recover/recovercorrupt.test")]
}

ael.Operation(ref.component("intck"), "intck_step") {
    title = "sqlite3_intck_step"
    statement = "Checks one slice of one b-tree per step, saving the last key checked so the next step resumes in a fresh read transaction."
    errors = { SQLITE_BUSY = "Could not open a read transaction for this step." }
}

impl.Bind(ref.component("intck").operation("intck_step")) {
    code = [impl.symbol("sqlite3_intck_step", file = "ext/intck/sqlite3intck.c")]
    verified_by = [impl.file("ext/intck/intck1.test"), impl.file("ext/intck/intckcorrupt.test")]
}

ael.Operation(ref.component("expert"), "analyze_workload") {
    title = "Expert workload analysis"
    statement = "Plans each workload query against a scratch schema with hypothetical indexes and reports the indexes the planner would use."
    errors = { SQLITE_ERROR = "Workload SQL invalid." }
}

impl.Bind(ref.component("expert").operation("analyze_workload")) {
    code = [impl.symbol("sqlite3_expert_analyze", file = "ext/expert/sqlite3expert.c")]
    verified_by = [impl.file("ext/expert/expert1.test")]
}

# --- Invariants / decisions ------------------------------------------------------

ael.Invariant("changeset_apply_is_atomic") {
    title = "Changeset apply is atomic"
    category = "consistency"
    statement = "sqlite3changeset_apply either applies every change it does not explicitly skip or, on SQLITE_CHANGESET_ABORT or error, leaves the target database unchanged."
    scope = [ref.component("session"), ref.interface("changeset_format")]
}

impl.Bind(ref.invariant("changeset_apply_is_atomic")) {
    verified_by = [impl.file("ext/session/session1.test"), impl.file("ext/session/session2.test")]
}

ael.Invariant("rbu_updates_appear_atomically") {
    title = "RBU updates appear atomically"
    category = "safety"
    statement = "Readers see either none of an RBU update (while the *-oal file is built) or all of it (after the rename to *-wal), never a partial update."
    scope = [ref.component("rbu"), ref.component("rbu").operation("rbu_step")]
    assumes = [ref.assumption("rename_is_atomic")]
}

impl.Bind(ref.invariant("rbu_updates_appear_atomically")) {
    verified_by = [impl.file("ext/rbu/rbu1.test"), impl.file("ext/rbu/rbu3.test")]
}

ael.Assumption("rename_is_atomic") {
    title = "Rename is atomic"
    statement = "rename(2) of <db>-oal to <db>-wal is atomic: after a crash exactly one of the two names exists with complete content."
    if_broken = "A crash during the rename could leave a partial WAL that recovery treats as committed frames of a half-applied RBU update (RBU documents this as non-portable)."
}

ael.Decision("session_uses_core_internals") {
    title = "Session uses core internals"
    statement = "The session extension may include sqliteInt.h/vdbeInt.h outside the amalgamation instead of being restricted to the public API like other extensions."
    rationale = "It hooks the pre-update path and reads old/new values at VDBE level for speed; it ships in the amalgamation and is versioned with the core."
    governs = [ref.component("session")]
    rejected_alternatives = {
        public_api_only = "Would need extra public APIs for every internal it touches and slow down capture of old values."
        move_into_core = "Bloats the core for applications that never record changesets."
    }
}

ael.Decision("extensions_as_virtual_tables") {
    title = "Extensions as virtual tables"
    statement = "Full-text, spatial, and introspection features are built as virtual-table modules with shadow tables rather than as new b-tree page types."
    rationale = "Keeps the core file format frozen (shadow tables are ordinary tables) and lets extensions evolve and be omitted independently."
    governs = [ref.component("fts5"), ref.component("fts3"), ref.component("rtree"), ref.interface("vtab_module_api")]
    rejected_alternatives = {
        native_index_types = "New page types would break older readers and the backward-compatible file format."
        external_index_files = "Would split a database across files and lose transactional consistency with the main data."
    }
}
