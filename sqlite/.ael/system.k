"""SQLite system map: externally visible requirements, hard constraints, external dependencies, global invariants,
load-bearing filesystem assumptions, and the cross-subsystem crash-recovery and commit flows.

Pinned to SQLite 3.55.0, check-in 65ceee7c97b1ec3db2c2e76a78f3c254abc1d473.
"""
import ael
import ael.impl
import ael.ref

# --- Requirements -------------------------------------------------------------

ael.Requirement("embedded_sql_engine") {
    title = "Embedded SQL engine"
    statement = "Applications link SQLite as a library and execute SQL against ordinary files with no server, configuration, or separate process."
}

ael.Requirement("acid_transactions") {
    title = "ACID transactions"
    statement = "Every transaction is atomic, consistent, isolated (serializable), and — under the documented journal_mode/synchronous settings — durable."
}

ael.Requirement("crash_recovery") {
    title = "Crash recovery"
    statement = "After a process crash, OS crash, or power loss, the next connection to open the database automatically restores the last committed state."
}

ael.Requirement("concurrent_readers_with_writer") {
    title = "Concurrent readers with writer"
    statement = "Many connections in many processes may read a database concurrently; in WAL mode readers proceed while one writer commits."
}

ael.Requirement("portable_os_layer") {
    title = "Portable OS layer"
    statement = "The same core runs on Unix, Windows, WASM, and embedded targets, with all OS access replaceable at runtime through a VFS."
}

ael.Requirement("bounded_memory") {
    title = "Bounded memory"
    statement = "Applications can cap SQLite's heap use and survive allocation failure without corruption."
}

ael.Requirement("embedded_throughput") {
    title = "Embedded throughput"
    statement = "Common reads and writes complete with minimal syscalls and fsyncs so SQLite is competitive with direct file I/O."
}

ael.Requirement("loadable_extensions") {
    title = "Loadable extensions"
    statement = "SQL functions, collations, virtual tables, VFSes, and tokenizers can be added at runtime by applications or loadable extensions."
}

ael.Requirement("untrusted_input_safety") {
    title = "Untrusted input safety"
    statement = "Malformed SQL text or a maliciously crafted database file produces an error (SQLITE_ERROR/SQLITE_CORRUPT) and never memory corruption."
}

# --- Constraints --------------------------------------------------------------

ael.Constraint("single_file_database") {
    title = "Single-file database"
    category = "compatibility"
    statement = "A complete database is one cross-platform file (plus transient -journal or -wal/-shm files) that can be copied between machines of any endianness and word size."
    scope = [ref.interface("database_file_format")]
}

ael.Constraint("file_format_backward_compatible") {
    title = "Backward-compatible file format"
    category = "compatibility"
    statement = "Every SQLite 3.x release reads and writes databases created by every earlier 3.x release; newer features gate themselves on header version numbers."
    scope = [ref.interface("database_file_format"), ref.interface("rollback_journal_format"), ref.interface("wal_file_format")]
}

ael.Constraint("c_api_abi_stable") {
    title = "Stable C API ABI"
    category = "compatibility"
    statement = "Exported sqlite3_* functions, constants, and object layouts promised in sqlite3.h never change incompatibly within SQLite 3."
    scope = [ref.interface("c_api"), ref.interface("extension_abi")]
}

ael.Constraint("no_external_dependencies") {
    title = "No external dependencies"
    category = "platform"
    statement = "The core library compiles as a single C translation unit (the amalgamation) needing only the C standard library and the host OS APIs used by its VFS."
    scope = [ref.component("sqlite_core")]
}

ael.Constraint("untrusted_database_files") {
    title = "Untrusted database files"
    category = "security"
    statement = "Database files and schema text may be attacker-controlled; every structure read from disk is validated before use."
    scope = [ref.component("btree"), ref.component("schema"), ref.interface("database_file_format")]
}

# --- External components ------------------------------------------------------

ael.Component("posix_os") {
    title = "POSIX OS interfaces"
    external = True
    statement = "POSIX file, locking, mmap, and dynamic-loading system headers."
}

impl.Bind(ref.component("posix_os")) {
    packages = ["unistd.h", "fcntl.h", "sys/mman.h", "sys/file.h", "sys/stat.h", "sys/statvfs.h", "sys/ioctl.h", "sys/mount.h", "dlfcn.h", "utime.h", "semaphore.h"]
}

ael.Component("win32") {
    title = "Win32 API"
    external = True
    statement = "Win32 API headers."
}

impl.Bind(ref.component("win32")) {
    packages = ["windows.h", "Windows.h"]
}

ael.Component("tcl") {
    title = "Tcl library"
    external = True
    statement = "Tcl interpreter C API used by the Tcl binding and the testfixture harness."
}

impl.Bind(ref.component("tcl")) {
    packages = ["tcl.h"]
}

ael.Component("zlib") {
    title = "zlib"
    external = True
    statement = "zlib compression used by the zipfile/sqlar/compress extensions and the Tcl binding."
}

impl.Bind(ref.component("zlib")) {
    packages = ["zlib.h"]
}

# --- Library root -------------------------------------------------------------

ael.Component("sqlite_core") {
    title = "SQLite core"
    statement = "The SQLite library proper: every src/ translation unit concatenated into sqlite3.c by tool/mksqlite3c.tcl."
    forbids = [
        ael.Forbid(ref.component("extensions")) { reason = "Core never includes extension sources; extensions plug in through sqlite3_api_routines or are appended to the amalgamation after the core." }
        ael.Forbid(ref.component("tcl")) { reason = "The library has no Tcl dependency; Tcl is confined to tclsqlite.c and test*.c." }
        ael.Forbid(ref.component("zlib")) { reason = "Compression is an extension concern; the core file format is uncompressed." }
    ]
    satisfies = [ref.requirement("embedded_sql_engine")]
    preserves = [ref.invariant("crash_atomic_commit")]
}

impl.Bind(ref.component("sqlite_core")) {
    code = [impl.symbol("sqlite3", file = "src/sqliteInt.h")]
}

# --- Global invariants --------------------------------------------------------

ael.Invariant("crash_atomic_commit") {
    title = "Crash-atomic commit"
    category = "safety"
    statement = "If the process or OS crashes at any instruction during a transaction, the database afterwards reflects either all of the transaction or none of it."
    description = "Holds regardless of synchronous because the OS page cache survives a process crash; journal_mode=MEMORY or OFF void it because a crash mid-commit can corrupt the database."
    scope = [ref.component("pager"), ref.component("wal")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["DELETE", "TRUNCATE", "PERSIST", "WAL"] }]
}

impl.Bind(ref.invariant("crash_atomic_commit")) {
    verified_by = [
        impl.file("test/crash.test", purpose = "Simulates process crashes during rollback-journal commits via the test6.c crash VFS.")
        impl.file("test/crash2.test", purpose = "Simulates multi-file and edge-case crashes via the test6.c crash VFS.")
        impl.file("test/walcrash.test", purpose = "Simulates crashes during WAL commits and recovery.")
        impl.symbol("writeListSync", file = "src/test6.c", purpose = "Crash-simulation VFS helper that discards unsynced writes at a simulated crash point.")
    ]
}

ael.Invariant("power_loss_atomic_commit") {
    title = "Power-loss atomic commit"
    category = "safety"
    statement = "If power is lost during a transaction, the database afterwards reflects all of it or none of it, provided synchronous is not OFF and the filesystem honors fsync."
    description = "synchronous=OFF removes every barrier, so power loss can reorder journal and database writes and corrupt the file. Rollback NORMAL syncs the journal once instead of twice and is atomic only if the journal header sector is not torn (sector_writes_are_atomic)."
    scope = [ref.component("pager"), ref.component("wal")]
    when = [
        ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["DELETE", "TRUNCATE", "PERSIST", "WAL"] }
        ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }
    ]
    assumes = [ref.assumption("fsync_is_a_write_barrier"), ref.assumption("sector_writes_are_atomic")]
}

impl.Bind(ref.invariant("power_loss_atomic_commit")) {
    verified_by = [impl.file("test/crash3.test"), impl.file("test/crash6.test"), impl.file("test/walcrash2.test"), impl.symbol("cfSync", file = "src/test6.c")]
}

ael.Invariant("serializable_isolation") {
    title = "Serializable isolation"
    category = "consistency"
    statement = "Concurrent transactions on one database are serializable: rollback mode excludes readers during commit, WAL mode gives each reader a fixed snapshot and forbids writes from stale snapshots."
    scope = [ref.component("pager"), ref.component("wal"), ref.component("btree")]
    assumes = [ref.assumption("advisory_locks_are_honored")]
}

impl.Bind(ref.invariant("serializable_isolation")) {
    verified_by = [impl.file("test/wal6.test"), impl.file("test/lock.test"), impl.file("test/shared.test")]
}

ael.Invariant("corrupt_input_is_contained") {
    title = "Corrupt input is contained"
    category = "security"
    statement = "A database whose bytes were altered arbitrarily yields SQLITE_CORRUPT (or a wrong-but-safe result) and never an out-of-bounds read, write, or infinite loop."
    scope = [ref.component("btree"), ref.component("schema"), ref.component("vdbe")]
}

impl.Bind(ref.invariant("corrupt_input_is_contained")) {
    verified_by = [impl.file("test/corruptC.test"), impl.file("test/corruptL.test"), impl.file("test/corruptI.test")]
}

# --- Assumptions --------------------------------------------------------------

ael.Assumption("fsync_is_a_write_barrier") {
    title = "fsync is a write barrier"
    statement = "When xSync returns, every byte previously written to that file is on persistent media, and writes issued after it are not reordered before it."
    if_broken = "Disks or filesystems that ignore flushes (write cache without power-loss protection, some USB/virtualized storage) can persist database pages before the journal, so power loss corrupts the database despite synchronous=FULL."
}

ael.Assumption("sector_writes_are_atomic") {
    title = "Sector writes are atomic"
    statement = "A power loss never leaves a sector partially written with a mix of old and new bytes that still parses as valid (xSectorSize / SQLITE_IOCAP_ATOMIC* describe the true unit)."
    if_broken = "A torn journal header or WAL frame header could pass validation; FULL's double sync and per-record checksums reduce but do not eliminate the risk."
}

ael.Assumption("directory_fsync_persists_unlink") {
    title = "Directory fsync persists unlink"
    statement = "fsync on a directory makes a preceding unlink or create of a file in it durable."
    if_broken = "In DELETE mode even synchronous=EXTRA cannot prevent a deleted journal from reappearing after power loss, rolling back an acknowledged commit."
}

ael.Assumption("advisory_locks_are_honored") {
    title = "Advisory locks are honored"
    statement = "All processes accessing the database use SQLite's locking protocol on a filesystem with working POSIX/Win32 byte-range locks."
    if_broken = "On network filesystems with broken locking (some NFS/SMB setups) or with processes copying/deleting files behind SQLite's back, two writers can interleave and corrupt the database."
}

ael.Assumption("shm_is_coherent_across_processes") {
    title = "SHM is coherent across processes"
    statement = "Memory-mapped -shm regions are coherent between all processes using a WAL database, which requires them to run on the same host."
    if_broken = "Readers on another host see stale wal-index headers, read wrong frames, and checkpoints can overwrite pages a remote reader is using; WAL must not be used over a network filesystem."
}

# --- Flows --------------------------------------------------------------------

ael.Flow("rollback_hot_journal_recovery") {
    title = "Hot-journal recovery"
    mode = "recovery"
    trigger = "First read transaction after a crash finds <db>-journal present, non-empty header, non-empty database, and no RESERVED holder."
    statement = "Detects a hot journal under SHARED, escalates to EXCLUSIVE, replays original page images into the database, syncs, and finalizes the journal before any page is served."
    recovers = [ref.component("pager").state("rollback_journal"), ref.component("pager").state("database_file")]
    steps = [
        ael.Step(ref.component("pager").operation("begin_read")) { action = "SHARED lock; hasHotJournal() probes xAccess and xCheckReservedLock." }
        ael.Step(ref.component("vfs").operation("lock")) { action = "Escalate SHARED -> PENDING -> EXCLUSIVE; on BUSY drop back and let the busy handler retry.", on_error = ref.component("pager").operation("end_read") }
        ael.Step(ref.component("pager").operation("hot_journal_rollback")) { action = "Replay checksummed records, honor super-journal, restore original size, fsync database, finalize journal.", on_error = ref.component("pager").operation("enter_error_state") }
        ael.Step(ref.component("vfs").operation("unlock")) { action = "Drop to SHARED and continue the original read with an empty cache." }
    ]
    satisfies = [ref.requirement("crash_recovery")]
    preserves = [ref.invariant("hot_journal_rolled_back_before_read"), ref.invariant("crash_atomic_commit")]
}

ael.Flow("wal_index_recovery") {
    title = "WAL index recovery"
    mode = "recovery"
    trigger = "A connection opening a read transaction finds the wal-index header invalid (both copies disagree, bad checksum, or isInit=0 after the last process exited or crashed)."
    statement = "Rebuilds the -shm wal-index from the WAL file under exclusive locks, keeping only frames through the last valid commit frame, while other connections receive SQLITE_BUSY_RECOVERY."
    recovers = [ref.component("wal").state("wal_index"), ref.component("wal").state("checkpoint_info")]
    steps = [
        ael.Step(ref.component("wal").operation("begin_read_snapshot")) { action = "walIndexReadHdr sees an invalid header and takes WAL_WRITE_LOCK." }
        ael.Step(ref.component("wal").operation("recover_index")) { action = "Lock all other slots, validate WAL header, replay frame headers checking salts and cumulative checksums, publish header.", on_error = ref.component("wal").operation("end_read_snapshot") }
        ael.Step(ref.component("wal").operation("begin_read_snapshot")) { action = "Retry: choose a read mark for the recovered mxFrame." }
    ]
    satisfies = [ref.requirement("crash_recovery")]
    preserves = [ref.invariant("wal_commit_frame_is_atomic_boundary")]
}

ael.Flow("rollback_commit") {
    title = "Rollback-journal commit"
    mode = "pipeline"
    trigger = "COMMIT (or autocommit statement end) in a rollback journal mode."
    statement = "Journals originals, escalates to EXCLUSIVE, syncs journal, writes and syncs the database, then finalizes the journal as the atomic commit point."
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["DELETE", "TRUNCATE", "PERSIST"] }]
    steps = [
        ael.Step(ref.component("vdbe").operation("halt")) { action = "Autocommit statement ends or COMMIT runs; vdbeCommit chooses single-file or super-journal commit." }
        ael.Step(ref.component("btree").operation("commit")) { action = "Phase one: auto-vacuum truncation computed, pager phase one." }
        ael.Step(ref.component("pager").operation("commit_phase_one")) { action = "change counter -> super-journal name -> journal sync -> page writes -> truncate -> db sync.", on_error = ref.component("pager").operation("rollback") }
        ael.Step(ref.component("pager").operation("commit_phase_two")) { action = "Delete/truncate/zero the journal: the transaction is now committed.", on_error = ref.component("pager").operation("enter_error_state") }
    ]
    satisfies = [ref.requirement("acid_transactions")]
    preserves = [ref.invariant("journal_before_overwrite"), ref.invariant("crash_atomic_commit")]
}

ael.Flow("wal_commit") {
    title = "WAL commit"
    mode = "pipeline"
    trigger = "COMMIT in journal_mode=WAL."
    statement = "Appends dirty pages as frames, marks and optionally syncs the commit frame, publishes the wal-index header, releases the write lock, then runs the auto-checkpoint hook."
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }]
    steps = [
        ael.Step(ref.component("pager").operation("commit_phase_one")) { action = "pagerWalFrames(isCommit=1) with the dirty list sorted by page number." }
        ael.Step(ref.component("wal").operation("append_frames")) { action = "Restart log if possible, write frames, pad+fsync under FULL, append hash entries, publish header.", on_error = ref.component("wal").operation("undo") }
        ael.Step(ref.component("wal").operation("end_write")) { action = "Release WAL_WRITE_LOCK." }
        ael.Step(ref.component("c_api").operation("wal_autocheckpoint_hook")) { action = "sqlite3WalDefaultHook runs a PASSIVE checkpoint when the WAL exceeds wal_autocheckpoint frames." }
    ]
    satisfies = [ref.requirement("acid_transactions"), ref.requirement("concurrent_readers_with_writer")]
    preserves = [ref.invariant("wal_commit_frame_is_atomic_boundary"), ref.invariant("stale_snapshot_cannot_write")]
}

ael.Flow("wal_checkpoint_loop") {
    title = "WAL checkpoint loop"
    mode = "loop"
    trigger = "Auto-checkpoint after a commit that grows the WAL past wal_autocheckpoint frames, or an explicit PRAGMA wal_checkpoint / sqlite3_wal_checkpoint_v2."
    statement = "Backfills WAL frames into the database up to the oldest reader mark, syncing WAL before and database after, and lets the next writer restart the WAL once nothing pins it."
    watches = [ref.component("wal").state("wal_file"), ref.component("wal").state("checkpoint_info")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }]
    steps = [
        ael.Step(ref.component("c_api").operation("wal_checkpoint")) { action = "Resolve database name, take the db mutex, call sqlite3Checkpoint for one or all attached databases." }
        ael.Step(ref.component("pager").operation("checkpoint")) { action = "Hand mode, busy handler, and checkpoint sync flags to the WAL." }
        ael.Step(ref.component("wal").operation("checkpoint")) { action = "CKPT_LOCK, compute mxSafeFrame, fsync WAL, copy pages, fsync db, advance nBackfill; RESTART/TRUNCATE drain readers." }
        ael.Step(ref.component("wal").operation("restart_log")) { action = "Next writer rewinds the WAL to frame 1 if no reader uses it." }
    ]
    preserves = [ref.invariant("checkpoint_respects_reader_marks"), ref.invariant("wal_restart_only_when_unused")]
}

ael.Flow("statement_lifecycle") {
    title = "Statement lifecycle"
    mode = "pipeline"
    trigger = "Application calls sqlite3_prepare_v2, then sqlite3_step until SQLITE_DONE/ROW, then sqlite3_reset or sqlite3_finalize."
    statement = "Compiles SQL to VDBE bytecode against the current schema, executes it step by step over b-tree cursors, and commits or rolls back at halt according to autocommit and the ON CONFLICT action."
    steps = [
        ael.Step(ref.component("schema").operation("prepare")) { action = "Tokenize, parse, resolve names, plan, and generate bytecode under the db mutex and schema locks." }
        ael.Step(ref.component("vdbe").operation("step")) { action = "sqlite3Step: on first step bump active-VM counts, then run sqlite3VdbeExec; SQLITE_SCHEMA triggers sqlite3Reprepare and retry." }
        ael.Step(ref.component("vdbe").operation("exec")) { action = "Execute opcodes; OP_Transaction opens btree transactions, OP_Halt ends the program.", on_error = ref.component("vdbe").operation("halt") }
        ael.Step(ref.component("vdbe").operation("halt")) { action = "Apply statement or transaction rollback per error action, check deferred FKs, commit if autocommit." }
        ael.Step(ref.component("vdbe").operation("reset_or_finalize")) { action = "Transfer error to the connection, rewind or free the VM." }
    ]
    satisfies = [ref.requirement("embedded_sql_engine"), ref.requirement("acid_transactions")]
    preserves = [ref.invariant("statement_atomicity")]
}

ael.Flow("multi_database_commit") {
    title = "Multi-database commit"
    mode = "pipeline"
    trigger = "COMMIT of a transaction that wrote two or more attached non-temp databases in rollback mode."
    statement = "Writes a super-journal listing every child journal, runs phase one on each database (embedding the super-journal name), deletes the super-journal as the commit point, then runs phase two on each."
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["DELETE", "TRUNCATE", "PERSIST"] }]
    steps = [
        ael.Step(ref.component("vdbe").operation("halt")) { action = "vdbeCommit: create <db>-mjXXXXXXXX super-journal with a random name, write child journal names, fsync it and its directory." }
        ael.Step(ref.component("btree").operation("commit")) { action = "sqlite3BtreeCommitPhaseOne(zSuper) on every database." }
        ael.Step(ref.component("vfs").operation("delete_file")) { action = "Delete the super-journal with directory sync: the multi-file transaction commits here.", on_error = ref.component("pager").operation("rollback") }
        ael.Step(ref.component("pager").operation("commit_phase_two")) { action = "Finalize each child journal; a crash before this leaves child journals that hot-journal detection treats as not hot." }
    ]
    satisfies = [ref.requirement("acid_transactions")]
    preserves = [ref.invariant("crash_atomic_commit")]
}

ael.Decision("serverless_file_locking") {
    title = "Serverless file locking"
    statement = "Concurrency control is done entirely with OS file locks (and WAL shared memory) taken by each connection, with no lock manager or server process."
    rationale = "Delivers zero-configuration embedding: any process that can open the file participates correctly."
    governs = [ref.component("pager"), ref.component("vfs"), ref.component("wal")]
    motivated_by = [ref.requirement("embedded_sql_engine")]
    rejected_alternatives = {
        lock_server = "Requires deployment and lifecycle management of another process, contradicting embedded use."
        row_level_locking = "Needs a shared lock table across processes; SQLite instead accepts database-level writer exclusion."
    }
    assumes = [ref.assumption("advisory_locks_are_honored")]
}

ael.Decision("amalgamation_single_translation_unit") {
    title = "Amalgamation translation unit"
    statement = "Ship and build the library as one ~9 MB C file (sqlite3.c) produced from src/ by tool/mksqlite3c.tcl."
    rationale = "Simplifies embedding into any build system and lets the compiler inline across subsystem boundaries (5-10% faster)."
    governs = [ref.component("sqlite_core"), ref.component("build_tools")]
    rejected_alternatives = {
        shared_library_only = "Forces dynamic linking and version skew on platforms without a system SQLite."
        many_translation_units = "Loses cross-module inlining and complicates vendoring."
    }
}
