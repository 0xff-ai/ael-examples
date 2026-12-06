"""Build tools, the Tcl binding, the C test harness, and the multi-process test driver."""
import ael
import ael.impl
import ael.ref

ael.Component("tcl_binding") {
    title = "Tcl binding"
    runtime = "Tcl interpreter thread"
    statement = "The Tcl interface (tclsqlite.c): the `sqlite3` Tcl command used by applications and by the testfixture harness that runs every test/*.test script."
    uses = [ael.Use(ref.component("tcl")) { purpose = "Tcl C API." }, ael.Use(ref.component("c_api")) { purpose = "Public sqlite3_* API only." }, ael.Use(ref.component("qrf")) { purpose = "Query result formatting for the `format` method." }]
    forbids = [ael.Forbid(ref.component("btree_internals")) { reason = "The binding is an API client; tests needing internals live in test*.c." }, ael.Forbid(ref.component("vdbe_internals")) { reason = "API client only." }]
}

impl.Bind(ref.component("tcl_binding")) {
    owns = [impl.glob("src/tclsqlite.*")]
    code = [impl.symbol("Sqlite3_Init", file = "src/tclsqlite.c"), impl.symbol("DbObjCmd", file = "src/tclsqlite.c")]
}

ael.Component("test_harness") {
    title = "Tcl test harness"
    runtime = "testfixture process"
    statement = "C test harness linked into testfixture: Tcl commands exposing internals (test1-9.c), fault-injection and crash-simulation VFSes (test6.c crash VFS, test_vfs.c testvfs, test_journal.c journal-ordering checker, test_syscall.c syscall overrides), and allocator/mutex instrumentation."
    uses = [ael.Use(ref.component("tcl")) { purpose = "Registers Tcl commands." }]
}

impl.Bind(ref.component("test_harness")) {
    owns = [impl.glob("src/test*.*", purpose = "C test harness and fault-injection VFSes (test6.c crash VFS, test_vfs.c, test_journal.c, test_syscall.c); excluded from production import checks and cited as checks by invariants.")]
}

ael.Component("lemon") {
    title = "Lemon parser generator"
    parent = ref.component("build_tools")
    runtime = "build host, offline"
    statement = "Lemon LALR(1) parser generator and its parser template (lempar.c) that turn src/parse.y into parse.c/parse.h at build time."
}

impl.Bind(ref.component("lemon")) {
    owns = [impl.glob("tool/lemon.c"), impl.glob("tool/lempar.c")]
    code = [impl.symbol("main", file = "tool/lemon.c")]
}

ael.Component("build_tools") {
    title = "Build tools"
    runtime = "build host, offline"
    statement = "Code generators and utilities run during the build or by developers: amalgamation builder, keyword hash, opcode tables, pragma table, plus dbhash, showdb, and analysis tools."
    description = "Generated outputs (sqlite3.c, sqlite3.h, parse.c, opcodes.h, keywordhash.h, pragma.h) are not checked in and therefore not owned."
    forbids = [ael.Forbid(ref.component("extensions")) { reason = "Build tools must not depend on optional extensions (mksqlite3c.tcl only concatenates their sources)." }]
}

impl.Bind(ref.component("build_tools")) {
    owns = [impl.glob("tool/**")]
    code = [impl.symbol("main", file = "tool/mkkeywordhash.c")]
}

ael.Component("mptest") {
    title = "mptest multi-process tests"
    runtime = "multiple concurrent OS processes"
    statement = "mptest: multi-process stress driver that runs scripted workloads from several processes against one database to exercise file locking and WAL coordination."
    uses = [ael.Use(ref.component("c_api")) { purpose = "Public API only." }]
}

impl.Bind(ref.component("mptest")) {
    owns = [impl.glob("mptest/**")]
}

ael.Operation(ref.component("lemon"), "generate_parser") {
    title = "Generate SQL parser"
    statement = "Reads a grammar, builds LALR(1) tables with conflict reporting, compresses action tables, and emits a push parser from lempar.c; any unresolved conflict fails the build."
    effects = ["io"]
    errors = { exit_nonzero = "Grammar has parsing conflicts or syntax errors; build stops." }
}

impl.Bind(ref.component("lemon").operation("generate_parser")) {
    code = [impl.symbol("main", file = "tool/lemon.c")]
    verified_by = [impl.file("test/parser1.test")]
}

ael.Operation(ref.component("mptest"), "run_scripts") {
    title = "Run mptest scripts"
    statement = "Spawns client processes that execute shared scripts with synchronization points and compare results, detecting locking or WAL coordination bugs that single-process tests miss."
    effects = ["io", "blocking"]
}

impl.Bind(ref.component("mptest").operation("run_scripts")) {
    code = [impl.symbol("main", file = "mptest/mptest.c")]
    verified_by = [impl.file("mptest/multiwrite01.test")]
}
