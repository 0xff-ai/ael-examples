"""Pager: page-granular transactions, rollback journal, hot-journal recovery, and the WAL hand-off.

The pager is the only layer that knows about journals, locks, and fsync ordering. B-tree code above it
sees numbered pages and a begin/write/commit/rollback API; the WAL and the VFS below it are reached only
from here.
"""
import ael
import ael.impl
import ael.ref
import ext

ael.Component("pager") {
    title = "Pager"
    parent = ref.component("sqlite_core")
    runtime = "caller thread of the owning connection, serialized by the BtShared mutex (sqlite3BtreeEnter)"
    statement = "Turns page reads and writes into atomic, durable transactions using a rollback journal or the WAL, and owns all database-file locking and fsync ordering."
    implements = [ref.interface("rollback_journal_format")]
    uses = [
        ael.Use(ref.component("vfs")) { purpose = "Every file open/read/write/sync/lock goes through sqlite3_io_methods via sqlite3Os* wrappers.", via = [ref.interface("vfs_api")] }
        ael.Use(ref.component("wal")) { purpose = "In journal_mode=WAL, reads consult the WAL index and commits append frames instead of journaling." }
        ael.Use(ref.component("page_cache")) { purpose = "Fetches, pins, dirties, and spills page images held in the pluggable page cache." }
        ael.Use(ref.component("memory")) { purpose = "Allocates Pager, journal buffers, and Bitvec nodes; honors OOM by returning SQLITE_NOMEM." }
    ]
    forbids = [
        ael.Forbid(ref.component("posix_os")) { reason = "All OS I/O is routed through the VFS so the pager runs unchanged on unix, Windows, kvvfs, memdb, and custom VFSes." }
        ael.Forbid(ref.component("win32")) { reason = "Same: platform calls live only in VFS backends." }
        ael.Forbid(ref.component("btree_internals")) { reason = "The pager is below the b-tree and never interprets cell or page-header layout (except the 100-byte file header via change-counter offsets)." }
        ael.Forbid(ref.component("vdbe_internals")) { reason = "The pager never sees VDBE memory cells or cursors." }
    ]
    satisfies = [ref.requirement("acid_transactions"), ref.requirement("crash_recovery")]
    preserves = [
        ref.invariant("journal_before_overwrite")
        ref.invariant("hot_journal_rolled_back_before_read")
        ref.invariant("pager_error_state_is_sticky")
        ref.invariant("crash_atomic_commit")
        ref.invariant("power_loss_atomic_commit")
        ref.invariant("serializable_isolation")
    ]
}

impl.Bind(ref.component("pager")) {
    owns = [
        impl.glob("src/pager.c", purpose = "Transaction state machine, rollback journaling, hot-journal recovery, locking, and WAL hand-off.")
        impl.glob("src/pager.h", purpose = "Internal pager interface exposed to btree, vacuum, and introspection modules.")
        impl.glob("src/memjournal.c", purpose = "In-memory and spilling statement journals and MEMORY-mode rollback journals.")
        impl.glob("src/bitvec.c", purpose = "Tracks pages already journaled (pInJournal) so each page is journaled at most once per transaction.")
    ]
    code = [
        impl.symbol("Pager", file = "src/pager.c", purpose = "One instance per open database file per BtShared.")
        impl.symbol("assert_pager_state", file = "src/pager.c", purpose = "Cross-checks pager state machine (PAGER_OPEN..PAGER_ERROR) against VFS lock level in debug builds.")
    ]
}

ael.Component("page_cache") {
    title = "Page cache"
    parent = ref.component("sqlite_core")
    runtime = "caller thread; pcache1 global LRU guarded by the PCACHE1 mutex when SQLITE_CONFIG_PAGECACHE/shared mode is in effect"
    statement = "Holds page images for one pager, tracks the dirty list in LRU order, and delegates storage to a pluggable sqlite3_pcache_methods2 backend (pcache1 by default)."
    implements = [ref.interface("pcache_methods")]
    uses = [ael.Use(ref.component("memory")) { purpose = "pcache1 allocates page slots from SQLITE_CONFIG_PAGECACHE memory or the heap." }, ael.Use(ref.component("mutex")) { purpose = "pcache1 group mutex for the shared LRU." }]
    forbids = [
        ael.Forbid(ref.component("posix_os")) { reason = "The cache never performs I/O; it asks the pager (xStress) to spill." }
        ael.Forbid(ref.component("wal")) { reason = "Cache is journal-mode agnostic." }
        ael.Forbid(ref.component("btree_internals")) { reason = "Pages are opaque byte images plus an extra area owned by the btree." }
    ]
}

impl.Bind(ref.component("page_cache")) {
    owns = [impl.glob("src/pcache*")]
    code = [impl.symbol("PCache", file = "src/pcache.c"), impl.symbol("PCache1", file = "src/pcache1.c")]
}

ext.FileFormat("rollback_journal_format") {
    title = "Rollback journal format"
    min_reader_version = "3.0.0"
    magic = "8-byte aJournalMagic d9 d5 05 f9 20 a1 63 d7 at the start of every journal header"
    integrity = "Each page record is followed by a 32-bit checksum seeded by the per-header random nonce, so records left over from an earlier transaction in a PERSIST/TRUNCATE journal fail the checksum and end playback; header nRec=0xffffffff means compute the record count from file size."
    compatibility = "Unchanged since 3.0.0; any release can roll back a hot journal written by any other release."
    statement = "The <db>-journal file: sector-aligned headers (magic, record count, checksum nonce, original database size, sector and page size) followed by records of page number, original page image, and checksum, optionally ending with a super-journal name."
    description = "Journal headers are padded to the sector size so a torn header write cannot corrupt the first page record. A zeroed or missing header (PERSIST finalization, TRUNCATE to zero) means the journal is not hot."
    preserves = [ref.invariant("crash_atomic_commit")]
}

impl.Bind(ref.interface("rollback_journal_format")) {
    code = [impl.symbol("aJournalMagic", file = "src/pager.c"), impl.symbol("writeJournalHdr", file = "src/pager.c"), impl.symbol("readJournalHdr", file = "src/pager.c"), impl.symbol("pager_playback_one_page", file = "src/pager.c")]
}

ael.Interface("pcache_methods") {
    title = "Page cache methods"
    mechanism = "plugin"
    compatibility = "sqlite3_pcache_methods2 is ABI-stable since 3.7.10; the original sqlite3_pcache_methods is still accepted via SQLITE_CONFIG_PCACHE."
    statement = "Pluggable page-cache backend installed with SQLITE_CONFIG_PCACHE2: xCreate, xFetch (with create flag 0/1/2), xUnpin, xRekey, xTruncate, xDestroy, plus cache-size and shrink hooks."
    description = "Backends may discard any unpinned page at any time; the pager-facing cache layer keeps dirty pages pinned so only clean pages can be evicted."
}

impl.Bind(ref.interface("pcache_methods")) {
    code = [impl.symbol("sqlite3PCacheSetDefault", file = "src/pcache1.c"), impl.symbol("pcache1Fetch", file = "src/pcache1.c")]
}

# --- Pragmas -----------------------------------------------------------------

ext.Pragma(ref.component("pager"), "journal_mode") {
    title = "PRAGMA journal_mode"
    pragma_scope = "database"
    set_at = "dynamic"
    values = ["DELETE", "TRUNCATE", "PERSIST", "MEMORY", "WAL", "OFF"]
    default = "DELETE"
    statement = "Selects how a committed transaction is finalized: delete, truncate, or zero the rollback journal; keep it in RAM; append to a WAL; or keep no journal."
    description = "WAL persists in file-format bytes 18 and 19 across reconnects while rollback modes are per-connection; MEMORY and OFF forfeit crash atomicity."
}

impl.Bind(ref.component("pager").config("journal_mode")) {
    code = [
        impl.symbol("sqlite3PagerSetJournalMode", file = "src/pager.c", purpose = "Validates and applies journal_mode changes, refusing to enter or leave WAL inside a write transaction.")
        impl.symbol("PAGER_JOURNALMODE_WAL", file = "src/pager.h", purpose = "Persistent WAL journal mode stored in database header bytes 18 and 19.")
    ]
    verified_by = [impl.file("test/jrnlmode.test"), impl.file("test/walmode.test")]
}

ext.Pragma(ref.component("pager"), "synchronous") {
    title = "PRAGMA synchronous"
    pragma_scope = "database"
    set_at = "dynamic"
    values = ["OFF", "NORMAL", "FULL", "EXTRA"]
    default = "FULL"
    statement = "Chooses which fsync barriers the pager and WAL issue: none, the minimum for consistency, per-commit durability, or plus directory sync after journal unlink."
    description = "Rollback NORMAL syncs the journal once without rewriting nRec; FULL syncs it twice; EXTRA also fsyncs the directory after DELETE-mode unlink (defaults from SQLITE_DEFAULT_SYNCHRONOUS and SQLITE_DEFAULT_WAL_SYNCHRONOUS)."
}

impl.Bind(ref.component("pager").config("synchronous")) {
    code = [
        impl.symbol("sqlite3PagerSetFlags", file = "src/pager.c", purpose = "Maps PRAGMA synchronous to noSync/fullSync/extraSync and walSyncFlags (low 2 bits for per-commit WAL sync under FULL/EXTRA; high bits for checkpoint sync unless OFF).")
        impl.symbol("PAGER_SYNCHRONOUS_EXTRA", file = "src/pager.h")
    ]
    verified_by = [impl.file("test/sync.test"), impl.file("test/sync2.test")]
}

ext.Pragma(ref.component("pager"), "locking_mode") {
    title = "PRAGMA locking_mode"
    pragma_scope = "database"
    set_at = "dynamic"
    values = ["NORMAL", "EXCLUSIVE"]
    default = "NORMAL"
    statement = "EXCLUSIVE keeps the database lock after the first read/write transaction instead of dropping to UNLOCKED/SHARED at transaction end."
}

impl.Bind(ref.component("pager").config("locking_mode")) {
    code = [
        impl.symbol("sqlite3PagerLockingMode", file = "src/pager.c", purpose = "Toggles NORMAL/EXCLUSIVE locking; EXCLUSIVE zeroes the rollback journal header on commit instead of unlinking it.")
        impl.symbol("sqlite3WalHeapMemory", file = "src/wal.c", purpose = "Stores the wal-index in private heap memory with no -shm file when EXCLUSIVE is set before entering WAL.")
    ]
    verified_by = [impl.file("test/exclusive.test"), impl.file("test/walnoshm.test")]
}

ext.Pragma(ref.component("pager"), "journal_size_limit") {
    title = "PRAGMA journal_size_limit"
    pragma_scope = "database"
    set_at = "dynamic"
    values = ["-1", "0", "N"]
    default = "-1"
    statement = "Caps the size a persistent journal or WAL file is truncated back to after commit or checkpoint; -1 means no limit."
}

impl.Bind(ref.component("pager").config("journal_size_limit")) {
    code = [impl.symbol("sqlite3PagerJournalSizeLimit", file = "src/pager.c")]
    verified_by = [impl.file("test/jrnlmode.test")]
}

ext.Pragma(ref.component("pager"), "cache_spill") {
    title = "PRAGMA cache_spill"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["ON", "OFF", "N"]
    default = "ON"
    statement = "Allows the page cache to spill dirty pages to the database (or WAL) mid-transaction, which forces the EXCLUSIVE lock early in rollback mode."
}

impl.Bind(ref.component("pager").config("cache_spill")) {
    code = [impl.symbol("pagerStress", file = "src/pager.c")]
    verified_by = [impl.file("test/pragma.test")]
}

ext.Pragma(ref.component("pager"), "mmap_size") {
    title = "PRAGMA mmap_size"
    pragma_scope = "database"
    set_at = "dynamic"
    values = ["0", "N"]
    default = "0"
    statement = "Maximum bytes of the database file the pager may memory-map for reads; writes always go through xWrite."
}

impl.Bind(ref.component("pager").config("mmap_size")) {
    code = [
        impl.symbol("sqlite3PagerSetMmapLimit", file = "src/pager.c", purpose = "Configures the per-database memory-mapping ceiling.")
        impl.symbol("getPageMMap", file = "src/pager.c", purpose = "Serves read-only pages directly from the memory mapping; bypassed when a WAL frame could shadow the page or the VFS lacks xFetch.")
    ]
    verified_by = [impl.file("test/mmap1.test")]
}

ext.Pragma(ref.component("pager"), "atomic_write") {
    title = "PRAGMA atomic_write"
    pragma_scope = "compile_time"
    set_at = "compile"
    values = ["none", "SQLITE_ENABLE_ATOMIC_WRITE", "SQLITE_ENABLE_BATCH_ATOMIC_WRITE"]
    default = "none"
    statement = "Compile-time options letting the pager skip the rollback journal when the VFS reports SQLITE_IOCAP_ATOMIC* or SQLITE_IOCAP_BATCH_ATOMIC (F2FS)."
}

impl.Bind(ref.component("pager").config("atomic_write")) {
    code = [impl.symbol("sqlite3PagerCommitPhaseOne", file = "src/pager.c", purpose = "Under BATCH_ATOMIC_WRITE, wraps pager_write_pagelist in SQLITE_FCNTL_BEGIN/COMMIT_ATOMIC_WRITE and falls back to a journaled commit on batch failure.")]
    verified_by = [impl.file("test/atomic.test"), impl.file("test/atomic2.test")]
}

ext.Pragma(ref.component("page_cache"), "cache_size") {
    title = "PRAGMA cache_size"
    pragma_scope = "database"
    set_at = "dynamic"
    values = ["pages", "kibibytes"]
    default = "kibibytes"
    statement = "Suggested maximum number of pages (positive value) or KiB (negative value) the page cache may hold before spilling or recycling clean pages."
    description = "Default SQLITE_DEFAULT_CACHE_SIZE is -2000, i.e. about 2000 KiB regardless of page size."
}

impl.Bind(ref.component("page_cache").config("cache_size")) {
    code = [impl.symbol("sqlite3PcacheSetCachesize", file = "src/pcache.c"), impl.symbol("pcache1EnforceMaxPage", file = "src/pcache1.c")]
    verified_by = [impl.file("test/pcache.test")]
}

# --- State -------------------------------------------------------------------

ael.State(ref.component("pager"), "pager_state") {
    title = "Pager state machine"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["OPEN", "READER", "WRITER_LOCKED", "WRITER_CACHEMOD", "WRITER_DBMOD", "WRITER_FINISHED", "ERROR"]
    transitions = [
        ael.Transition { from = "OPEN", to = "READER", via = [ref.component("pager").operation("begin_read")], condition = "SHARED lock held (or WAL read snapshot opened) and any hot journal rolled back" }
        ael.Transition { from = "READER", to = "OPEN", via = [ref.component("pager").operation("end_read")], condition = "last page reference dropped and locking_mode=NORMAL" }
        ael.Transition { from = "READER", to = "WRITER_LOCKED", via = [ref.component("pager").operation("begin_write")], condition = "RESERVED lock (rollback) or WAL write lock acquired" }
        ael.Transition { from = "WRITER_LOCKED", to = "WRITER_CACHEMOD", via = [ref.component("pager").operation("write_page")], condition = "first page made writable; journal opened and header written" }
        ael.Transition { from = "WRITER_CACHEMOD", to = "WRITER_DBMOD", via = [ref.component("pager").operation("spill_dirty_page"), ref.component("pager").operation("commit_phase_one")], condition = "journal synced and EXCLUSIVE lock held before the first write to the database file" }
        ael.Transition { from = "WRITER_CACHEMOD", to = "WRITER_FINISHED", via = [ref.component("pager").operation("commit_phase_one")], condition = "WAL commit frames appended, or nothing to write" }
        ael.Transition { from = "WRITER_DBMOD", to = "WRITER_FINISHED", via = [ref.component("pager").operation("commit_phase_one")], condition = "all dirty pages written and database file synced" }
        ael.Transition { from = "WRITER_FINISHED", to = "READER", via = [ref.component("pager").operation("commit_phase_two")], condition = "journal finalized (the commit point) and lock dropped to SHARED" }
        ael.Transition { from = "WRITER_LOCKED", to = "READER", via = [ref.component("pager").operation("rollback")], condition = "nothing journaled; lock released" }
        ael.Transition { from = "WRITER_CACHEMOD", to = "READER", via = [ref.component("pager").operation("rollback")], condition = "cache discarded; journal finalized without playback" }
        ael.Transition { from = "WRITER_DBMOD", to = "READER", via = [ref.component("pager").operation("rollback")], condition = "journal played back into the database file" }
        ael.Transition { from = "WRITER_CACHEMOD", to = "ERROR", via = [ref.component("pager").operation("enter_error_state")], condition = "IOERR or FULL after the cache diverged from disk" }
        ael.Transition { from = "WRITER_DBMOD", to = "ERROR", via = [ref.component("pager").operation("enter_error_state")], condition = "IOERR or FULL while writing or syncing the database or journal" }
        ael.Transition { from = "WRITER_FINISHED", to = "ERROR", via = [ref.component("pager").operation("enter_error_state")], condition = "IOERR while finalizing the journal" }
        ael.Transition { from = "ERROR", to = "OPEN", via = [ref.component("pager").operation("end_read")], condition = "all page references released; pager_unlock discards the cache and drops locks" }
    ]
    statement = "Pager.eState: the seven-phase transaction state machine that gates which page operations are legal and how a failure must be repaired."
    description = "eState and eLock advance together: READER requires SHARED, WRITER_* require RESERVED, and WRITER_DBMOD/FINISHED require EXCLUSIVE in rollback mode; WAL mode never enters WRITER_DBMOD."
    preserves = [ref.invariant("pager_error_state_is_sticky"), ref.invariant("journal_before_overwrite")]
}

ael.State(ref.component("pager"), "rollback_journal") {
    title = "Rollback journal"
    form = "log"
    persistence = "disk"
    access = "owner_only"
    concurrency = "append_only"
    phases = ["absent", "open", "synced", "hot", "finalized"]
    transitions = [
        ael.Transition { from = "absent", to = "open", via = [ref.component("pager").operation("write_page")], condition = "first page journaled in this transaction (pager_open_journal + writeJournalHdr)" }
        ael.Transition { from = "finalized", to = "open", via = [ref.component("pager").operation("write_page")], condition = "PERSIST/TRUNCATE/exclusive mode reuse the existing file" }
        ael.Transition { from = "open", to = "synced", via = [ref.component("pager").operation("spill_dirty_page"), ref.component("pager").operation("commit_phase_one")], condition = "syncJournal wrote nRec and fsynced (twice under FULL unless SAFE_APPEND/SEQUENTIAL)" }
        ael.Transition { from = "synced", to = "open", via = [ref.component("pager").operation("write_page")], condition = "more pages journaled after a spill; a new journal header segment is started" }
        ael.Transition { from = "synced", to = "finalized", via = [ref.component("pager").operation("commit_phase_two")], condition = "deleted (DELETE), truncated (TRUNCATE), or header zeroed (PERSIST/exclusive)" }
        ael.Transition { from = "open", to = "finalized", via = [ref.component("pager").operation("rollback")], condition = "rolled back before any database write" }
        ael.Transition { from = "synced", to = "hot", via = [ref.component("pager").operation("enter_error_state")], condition = "process crash, power loss, or IOERR leaves a journal with a non-zero header and no RESERVED holder" }
        ael.Transition { from = "hot", to = "finalized", via = [ref.component("pager").operation("hot_journal_rollback")], condition = "first connection to see it takes EXCLUSIVE and replays it" }
        ael.Transition { from = "finalized", to = "absent", via = [ref.component("pager").operation("set_journal_mode")], condition = "switching to DELETE or WAL deletes a persisted journal file" }
    ]
    statement = "The <db>-journal file: original images of every page modified by the open transaction, segmented by headers carrying nRec, a random checksum nonce, and the original database size."
    preserves = [ref.invariant("journal_before_overwrite"), ref.invariant("hot_journal_rolled_back_before_read")]
}

ael.State(ref.component("pager"), "database_file") {
    title = "Main database file"
    form = "store"
    persistence = "disk"
    access = "shared_write"
    concurrency = "mvcc"
    statement = "The main database file: fixed-size pages, page 1 starting with the 100-byte header; mutated only by the pager under EXCLUSIVE (rollback) or by the checkpointer (WAL)."
    description = "Shared-write because the WAL checkpointer writes backfilled pages directly to the pager's database file descriptor while all other writes come from the pager."
    preserves = [ref.invariant("crash_atomic_commit")]
}

ael.State(ref.component("pager"), "statement_journal") {
    title = "Statement journal"
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "append_only"
    statement = "The sub-journal: images of pages first modified inside an open savepoint or multi-row statement, used to undo a statement (OE_Abort) or ROLLBACK TO without touching the main journal."
}

ael.State(ref.component("page_cache"), "page_images") {
    title = "Cached page images"
    form = "cache"
    persistence = "memory"
    access = "shared_read"
    concurrency = "single_owner"
    derived_from = ref.component("pager").state("database_file")
    invalidation = "Clean pages recycled LRU by pcache1 when over cache_size; whole cache discarded by pager_reset when the change counter or WAL index header shows another writer committed; dirty pages pinned until written or rolled back."
    consistency = "snapshot of the pager's current read transaction plus this connection's uncommitted writes"
    statement = "In-memory page images keyed by page number with a dirty list ordered by first modification, consulted before any file read."
}

impl.Bind(ref.component("page_cache").state("page_images")) {
    code = [
        impl.symbol("PgHdr", file = "src/pcache.h", purpose = "Per-page cache header whose flags govern dirty tracking, writability, and spill eligibility.")
        impl.symbol("PGHDR_DIRTY", file = "src/pcache.h", purpose = "Page has uncommitted modifications and stays pinned until written or rolled back.")
        impl.symbol("PGHDR_NEED_SYNC", file = "src/pcache.h", purpose = "Original page image is not yet synced in the rollback journal; spilled last and never before journal sync.")
        impl.symbol("PGHDR_WRITEABLE", file = "src/pcache.h", purpose = "Page has been journaled and is safe for caller mutation.")
        impl.symbol("PGHDR_DONT_WRITE", file = "src/pcache.h", purpose = "Suppresses writing a freed or obsolete page back to disk.")
    ]
}

# --- Operations --------------------------------------------------------------

ext.StorageOp(ref.component("pager"), "open") {
    title = "Open pager"
    statement = "Opens the database file through the VFS, sizes the page cache, and reads nothing until the first shared lock."
    lock = "none"
    durability = "none"
    calls = [ref.component("vfs").operation("open_file"), ref.component("page_cache").operation("open_cache")]
    writes = [ref.component("pager").state("pager_state")]
    post = ["Pager is in PAGER_OPEN with eLock=NO_LOCK; page size is provisional until page 1 is read."]
    errors = {
        SQLITE_CANTOPEN = "File cannot be opened; no Pager is returned."
        SQLITE_NOMEM = "Allocation failed; nothing opened."
    }
}

impl.Bind(ref.component("pager").operation("open")) {
    code = [impl.symbol("sqlite3PagerOpen", file = "src/pager.c")]
    verified_by = [impl.file("test/pager1.test")]
}

ext.StorageOp(ref.component("pager"), "begin_read") {
    title = "Pager begin read"
    statement = "Takes a SHARED lock, rolls back any hot journal, opens WAL if a -wal file exists, and discards the cache if another connection committed since it was filled."
    lock = "shared"
    durability = "none"
    calls = [ref.component("vfs").operation("lock"), ref.component("vfs").operation("check_reserved_lock"), ref.component("pager").operation("hot_journal_rollback"), ref.component("wal").operation("begin_read_snapshot")]
    reads = [ref.component("pager").state("rollback_journal"), ref.component("pager").state("database_file")]
    writes = [ref.component("pager").state("pager_state")]
    pre = ["Pager is in PAGER_OPEN (no read transaction yet)."]
    post = [
        "Pager is in PAGER_READER holding SHARED (rollback) or a WAL read mark (WAL).",
        "No hot journal remains for this database; the cache matches the committed snapshot being read.",
    ]
    errors = {
        SQLITE_BUSY = "Another connection holds PENDING/EXCLUSIVE, or a hot journal is being recovered by someone else; caller's busy handler decides whether to retry."
        SQLITE_IOERR = "I/O failure while probing or replaying the journal; pager unlocks and returns to OPEN."
        SQLITE_CORRUPT = "Page 1 header or WAL header fails validation."
    }
    preserves = [ref.invariant("hot_journal_rolled_back_before_read")]
}

impl.Bind(ref.component("pager").operation("begin_read")) {
    code = [
        impl.symbol("sqlite3PagerSharedLock", file = "src/pager.c", purpose = "Acquires SHARED, runs hot-journal recovery when needed, and validates cache freshness against header bytes 24..39 (change counter) or the wal-index header.")
        impl.symbol("pager_wait_on_lock", file = "src/pager.c", purpose = "Acquires a VFS file lock, retrying via the connection busy handler on SQLITE_BUSY.")
        impl.symbol("pagerOpenWalIfPresent", file = "src/pager.c", purpose = "Opens the WAL subsystem automatically when a -wal file is present on disk.")
        impl.symbol("pagerBeginReadTransaction", file = "src/pager.c", purpose = "Starts a WAL read snapshot and discards the page cache if the wal-index header changed.")
    ]
    verified_by = [impl.file("test/lock.test"), impl.file("test/pager1.test")]
}

ext.StorageOp(ref.component("pager"), "end_read") {
    title = "Pager end read"
    statement = "Drops the last page reference: releases the WAL read mark or SHARED lock unless locking_mode=EXCLUSIVE, and clears an ERROR state by discarding the cache."
    lock = "shared"
    durability = "none"
    calls = [ref.component("vfs").operation("unlock"), ref.component("wal").operation("end_read_snapshot")]
    writes = [ref.component("pager").state("pager_state")]
    post = ["Pager is back in PAGER_OPEN; the next read re-validates the cache."]
    errors = { SQLITE_IOERR = "Unlock failure is ignored for correctness: eLock is set to UNKNOWN_LOCK so the next lock attempt re-establishes a known state." }
}

impl.Bind(ref.component("pager").operation("end_read")) {
    code = [impl.symbol("pager_unlock", file = "src/pager.c"), impl.symbol("pagerUnlockIfUnused", file = "src/pager.c")]
    verified_by = [impl.file("test/pager1.test")]
}

ext.StorageOp(ref.component("pager"), "hot_journal_rollback") {
    title = "Hot journal rollback"
    statement = "Upgrades SHARED to EXCLUSIVE, replays every valid page record from the hot journal into the database file, syncs it, then finalizes the journal."
    description = "Playback is idempotent (an interrupted rollback leaves the journal hot for the next opener) and runs regardless of the opener's own journal_mode; database sync is skipped under synchronous=OFF."
    lock = "exclusive"
    durability = "synced"
    sync_points = ["database file fsync after all journal pages are written back", "journal finalization (delete/truncate/zero) only after the database sync"]
    when = [ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("vfs").operation("lock"), ref.component("vfs").operation("file_io"), ref.component("vfs").operation("sync"), ref.component("vfs").operation("delete_file")]
    reads = [ref.component("pager").state("rollback_journal")]
    writes = [ref.component("pager").state("database_file"), ref.component("pager").state("rollback_journal")]
    pre = ["Caller holds SHARED and hasHotJournal() reported a hot journal.", "No page of this database has been served from the cache."]
    post = ["The database file holds the last committed state and is synced; the journal is no longer hot."]
    errors = {
        SQLITE_BUSY = "Another connection won the race to EXCLUSIVE (or PENDING); this connection unlocks and retries via the busy handler without reading stale pages."
        SQLITE_IOERR = "Playback stopped; the journal stays hot and the next open retries the rollback."
    }
    preserves = [ref.invariant("hot_journal_rolled_back_before_read"), ref.invariant("crash_atomic_commit")]
}

impl.Bind(ref.component("pager").operation("hot_journal_rollback")) {
    code = [
        impl.symbol("hasHotJournal", file = "src/pager.c", purpose = "Reports a hot journal when the file exists with a non-zero first byte, the database is non-empty, and no connection holds RESERVED.")
        impl.symbol("pager_playback", file = "src/pager.c", purpose = "Reads segment headers, stops at the first torn or zero record, restores original database size, syncs the database, and finalizes the journal.")
        impl.symbol("pager_playback_one_page", file = "src/pager.c", purpose = "Verifies one page record's nonce-seeded checksum and writes the original image back into the database file.")
        impl.symbol("readSuperJournal", file = "src/pager.c", purpose = "Reads a trailing super-journal filename; if that super-journal no longer exists, skips playback and finalizes the child journal.")
        impl.symbol("pager_delsuper", file = "src/pager.c", purpose = "Deletes a super-journal once all referenced child journals are gone.")
    ]
    verified_by = [impl.file("test/pager1.test"), impl.file("test/pendingrace.test"), impl.file("test/pagerfault.test")]
}

ext.StorageOp(ref.component("pager"), "begin_write") {
    title = "Pager begin write"
    statement = "Opens a write transaction: takes RESERVED (rollback) or the WAL write lock, optionally EXCLUSIVE for BEGIN EXCLUSIVE, and records the original database size."
    lock = "reserved"
    durability = "none"
    calls = [ref.component("vfs").operation("lock"), ref.component("wal").operation("begin_write")]
    writes = [ref.component("pager").state("pager_state")]
    pre = ["Pager is in PAGER_READER (a read transaction is open)."]
    post = ["Pager is in PAGER_WRITER_LOCKED; no journal has been written yet."]
    errors = {
        SQLITE_BUSY = "Another connection holds RESERVED or the WAL write lock."
        SQLITE_BUSY_SNAPSHOT = "WAL mode only: another writer committed after this connection's read snapshot began; the caller must end the read transaction and retry."
        SQLITE_READONLY = "Database or WAL opened read-only."
    }
}

impl.Bind(ref.component("pager").operation("begin_write")) {
    code = [impl.symbol("sqlite3PagerBegin", file = "src/pager.c")]
    verified_by = [impl.file("test/lock.test"), impl.file("test/wal6.test")]
}

ext.StorageOp(ref.component("pager"), "write_page") {
    title = "Journal and write page"
    statement = "Makes a page writable: opens the journal on first use and appends the page's original image to it (and to the statement journal) before the caller mutates the in-cache copy."
    lock = "reserved"
    durability = "journaled"
    calls = [ref.component("vfs").operation("open_file"), ref.component("vfs").operation("file_io"), ref.component("page_cache").operation("make_dirty")]
    reads = [ref.component("pager").state("database_file")]
    writes = [ref.component("pager").state("rollback_journal"), ref.component("pager").state("statement_journal"), ref.component("pager").state("pager_state")]
    pre = ["Pager is in a WRITER_* state and the page reference is held.", "Page has not been handed to the caller as writable before this call in this transaction."]
    post = ["Original page image is in the journal (rollback modes) before PGHDR_WRITEABLE is set.", "Page is on the dirty list; the database file is not touched."]
    errors = {
        SQLITE_NOMEM = "Journal buffer allocation failed; page stays read-only, transaction can roll back."
        SQLITE_IOERR = "Journal write failed; pager_error moves the pager to ERROR."
        SQLITE_FULL = "Disk full writing the journal."
    }
    preserves = [ref.invariant("journal_before_overwrite")]
}

impl.Bind(ref.component("pager").operation("write_page")) {
    code = [
        impl.symbol("sqlite3PagerWrite", file = "src/pager.c", purpose = "Makes a page writable and journals all sibling pages sharing its disk sector so a torn sector cannot corrupt an unrelated page.")
        impl.symbol("pager_write", file = "src/pager.c", purpose = "Appends original page image to the rollback and statement journals, skipping pages already in pInJournal or beyond the original database size.")
        impl.symbol("pager_open_journal", file = "src/pager.c", purpose = "Lazily opens or reuses the rollback journal on the first writable page of a transaction.")
        impl.symbol("writeJournalHdr", file = "src/pager.c", purpose = "Writes a sector-aligned journal segment header carrying magic, nRec, random checksum nonce, and original database size.")
        impl.symbol("sqlite3BitvecSet", file = "src/bitvec.c", purpose = "Marks the page in pInJournal so each page is journaled at most once per transaction.")
    ]
    verified_by = [impl.file("test/journal1.test"), impl.symbol("jtWrite", file = "src/test_journal.c")]
}

ext.StorageOp(ref.component("pager"), "spill_dirty_page") {
    title = "Spill dirty page"
    statement = "Cache-pressure callback (xStress): syncs the journal and writes one dirty page to the database file mid-transaction, or appends it as a non-commit WAL frame."
    lock = "exclusive"
    durability = "synced"
    sync_points = ["journal fsync (and nRec header rewrite + second fsync under FULL) before the page is written to the database file"]
    when = [ael.ConfigGate { config = ref.component("pager").config("cache_spill"), any_of = ["ON", "N"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("vfs").operation("lock"), ref.component("vfs").operation("sync"), ref.component("vfs").operation("file_io"), ref.component("wal").operation("append_frames")]
    reads = [ref.component("page_cache").state("page_images")]
    writes = [ref.component("pager").state("database_file"), ref.component("pager").state("rollback_journal"), ref.component("pager").state("pager_state")]
    pre = ["Pager is in WRITER_CACHEMOD or WRITER_DBMOD; called from page_cache under memory pressure."]
    post = ["The spilled page's original image is durable in the journal before its new image reaches the database file."]
    errors = {
        SQLITE_BUSY = "EXCLUSIVE could not be obtained because readers hold SHARED; the page stays in cache (spill is best-effort)."
        SQLITE_IOERR = "Write or sync failed; pager enters ERROR and the statement must roll back."
    }
    preserves = [ref.invariant("journal_before_overwrite")]
}

impl.Bind(ref.component("pager").operation("spill_dirty_page")) {
    code = [
        impl.symbol("pagerStress", file = "src/pager.c", purpose = "xStress spill callback; inhibited by doNotSpill flags SPILLFLAG_OFF/ROLLBACK, and skips PGHDR_NEED_SYNC pages under SPILLFLAG_NOSYNC.")
        impl.symbol("syncJournal", file = "src/pager.c", purpose = "Acquires EXCLUSIVE in rollback mode, updates nRec, and fsyncs the journal before any dirty page is written to the database file.")
        impl.symbol("pager_write_pagelist", file = "src/pager.c", purpose = "Writes a sorted list of dirty pages to the database file (every non-checkpoint database write goes through here).")
    ]
    verified_by = [impl.file("test/pager1.test"), impl.file("test/journal3.test")]
}

ext.StorageOp(ref.component("pager"), "commit_phase_one") {
    title = "Commit phase one"
    statement = "Prepares a durable commit: bumps the change counter, writes the super-journal name, syncs the journal, writes all dirty pages, truncates, and syncs the database file — or appends commit frames to the WAL."
    lock = "exclusive"
    durability = "synced"
    sync_points = ["journal fsync (twice under FULL: data, then nRec header)", "database file fsync after all pages written", "WAL fsync of the commit frame only when synchronous=FULL/EXTRA"]
    when = [ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("vfs").operation("lock"), ref.component("vfs").operation("file_io"), ref.component("vfs").operation("sync"), ref.component("wal").operation("append_frames"), ref.component("page_cache").operation("collect_dirty")]
    reads = [ref.component("page_cache").state("page_images")]
    writes = [ref.component("pager").state("database_file"), ref.component("pager").state("rollback_journal"), ref.component("pager").state("pager_state")]
    pre = ["Pager is in WRITER_LOCKED, WRITER_CACHEMOD or WRITER_DBMOD.", "For a multi-database commit the caller passes the super-journal name and calls phase one on every database before any phase two."]
    post = [
        "Rollback: every dirty page is in the synced database file but the journal still exists, so a crash here rolls the transaction BACK (not yet committed).",
        "WAL: commit frame appended and the wal-index header published; visible to new readers immediately.",
        "Pager is in WRITER_FINISHED.",
    ]
    errors = {
        SQLITE_BUSY = "EXCLUSIVE not obtainable because readers hold SHARED (rollback mode); PENDING stays held so no new readers arrive, and the caller may retry COMMIT."
        SQLITE_FULL = "Disk full; transaction must roll back."
        SQLITE_IOERR = "Write/sync failure; pager enters ERROR, journal becomes hot, and the next reader rolls it back."
    }
    preserves = [ref.invariant("journal_before_overwrite"), ref.invariant("crash_atomic_commit"), ref.invariant("power_loss_atomic_commit")]
}

impl.Bind(ref.component("pager").operation("commit_phase_one")) {
    code = [
        impl.symbol("sqlite3PagerCommitPhaseOne", file = "src/pager.c", purpose = "Drives rollback commit sequence (change counter -> super-journal -> journal sync -> page writes -> truncate -> db sync) or delegates WAL commits to pagerWalFrames.")
        impl.symbol("pager_incr_changecounter", file = "src/pager.c", purpose = "Bumps database header bytes 24..27 on each rollback commit so peer connections invalidate their caches.")
        impl.symbol("writeSuperJournal", file = "src/pager.c", purpose = "Appends the super-journal filename to the rollback journal for multi-database atomic commits.")
        impl.symbol("sqlite3PagerSync", file = "src/pager.c", purpose = "Fsyncs the database file after dirty pages are written (skipped when noSync / synchronous=OFF).")
        impl.symbol("pager_truncate", file = "src/pager.c", purpose = "Truncates the database file to its committed size after auto-vacuum or shrink.")
        impl.symbol("pagerWalFrames", file = "src/pager.c", purpose = "Appends dirty pages to the WAL; with isCommit=1 publishes the commit frame and syncs per synchronous.")
    ]
    verified_by = [impl.file("test/crash.test"), impl.file("test/crash8.test"), impl.symbol("jtSync", file = "src/test_journal.c")]
}

ext.StorageOp(ref.component("pager"), "commit_phase_two") {
    title = "Commit phase two"
    statement = "Commits by finalizing the journal — delete, truncate, or zero its header per journal_mode — then drops to SHARED; this single step is the rollback-mode commit point."
    description = "Without the mode-specific finalization sync, power loss can resurrect the journal and roll back an acknowledged commit."
    lock = "exclusive"
    durability = "synced"
    sync_points = ["directory fsync after unlink (DELETE + EXTRA)", "journal fsync after truncate (TRUNCATE + FULL/EXTRA)", "journal fsync after header zeroing (PERSIST + NORMAL/FULL/EXTRA)"]
    when = [ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("vfs").operation("delete_file"), ref.component("vfs").operation("file_io"), ref.component("vfs").operation("sync"), ref.component("vfs").operation("unlock"), ref.component("wal").operation("end_write")]
    writes = [ref.component("pager").state("rollback_journal"), ref.component("pager").state("pager_state")]
    pre = ["Pager is in WRITER_FINISHED (phase one succeeded on this and every other database in the transaction)."]
    post = ["The transaction is committed; Pager is in PAGER_READER (or OPEN after the read ends)."]
    errors = { SQLITE_IOERR = "Journal finalization failed; pager enters ERROR. The journal may still be hot, so the next reader rolls the transaction back." }
    preserves = [ref.invariant("rollback_commit_durable_delete"), ref.invariant("rollback_commit_durable_truncate"), ref.invariant("rollback_commit_durable_persist")]
}

impl.Bind(ref.component("pager").operation("commit_phase_two")) {
    code = [
        impl.symbol("sqlite3PagerCommitPhaseTwo", file = "src/pager.c", purpose = "Public phase-two entry point finalizing the transaction via pager_end_transaction.")
        impl.symbol("pager_end_transaction", file = "src/pager.c", purpose = "Unlinks (DELETE), truncates (TRUNCATE), or zeroes (PERSIST/EXCLUSIVE) the journal with mode-specific syncs and drops the lock to SHARED.")
        impl.symbol("zeroJournalHdr", file = "src/pager.c", purpose = "Zeroes the 28-byte rollback journal header for PERSIST and EXCLUSIVE-mode finalization.")
    ]
    verified_by = [impl.file("test/journal2.test"), impl.file("test/jrnlmode.test"), impl.file("test/sync2.test")]
}

ext.StorageOp(ref.component("pager"), "rollback") {
    title = "Pager rollback"
    statement = "Abandons the write transaction: discards dirty cache pages and, if the database file was already modified, replays the journal into it; in WAL mode undoes uncommitted frames from the index."
    lock = "reserved"
    durability = "none"
    calls = [ref.component("pager").operation("hot_journal_rollback"), ref.component("wal").operation("undo"), ref.component("vfs").operation("unlock")]
    writes = [ref.component("pager").state("database_file"), ref.component("pager").state("rollback_journal"), ref.component("pager").state("pager_state")]
    pre = ["Pager is in a WRITER_* state or ERROR."]
    post = ["Database file and cache equal the pre-transaction snapshot; Pager is in READER."]
    errors = { SQLITE_IOERR = "Playback failed; pager stays in ERROR and the journal stays hot so the next opener repeats the rollback." }
    preserves = [ref.invariant("crash_atomic_commit")]
}

impl.Bind(ref.component("pager").operation("rollback")) {
    code = [impl.symbol("sqlite3PagerRollback", file = "src/pager.c")]
    verified_by = [impl.file("test/rollback.test"), impl.file("test/rollbackfault.test")]
}

ext.StorageOp(ref.component("pager"), "savepoint") {
    title = "Pager savepoint"
    statement = "Opens, releases, or rolls back a nested savepoint by recording journal/sub-journal offsets and replaying pages written since that mark."
    lock = "reserved"
    durability = "cache"
    calls = [ref.component("wal").operation("undo")]
    reads = [ref.component("pager").state("statement_journal"), ref.component("pager").state("rollback_journal")]
    writes = [ref.component("pager").state("statement_journal")]
    pre = ["Savepoint index is valid for the connection's open savepoints."]
    post = ["ROLLBACK TO restores every page modified after the savepoint while keeping the outer transaction open."]
    errors = {
        SQLITE_NOMEM = "Savepoint array allocation failed."
        SQLITE_IOERR = "Sub-journal read failed during playback; transaction must roll back."
    }
}

impl.Bind(ref.component("pager").operation("savepoint")) {
    code = [
        impl.symbol("sqlite3PagerSavepoint", file = "src/pager.c")
        impl.symbol("pagerPlaybackSavepoint", file = "src/pager.c")
        impl.symbol("sqlite3PagerOpenSavepoint", file = "src/pager.c")
        impl.symbol("openSubJournal", file = "src/pager.c", purpose = "Lazily opens the statement sub-journal via sqlite3JournalOpen on the first savepoint page modification.")
        impl.symbol("sqlite3JournalOpen", file = "src/memjournal.c", purpose = "Opens an in-memory sub-journal that spills to a VFS temp file once it exceeds SQLITE_STMTJRNL_SPILL.")
    ]
    verified_by = [impl.file("test/savepoint.test"), impl.file("test/savepointfault.test")]
}

ext.StorageOp(ref.component("pager"), "enter_error_state") {
    title = "Enter pager error state"
    statement = "Latches the pager into PAGER_ERROR after an IOERR or FULL that may have left cache and disk out of step, refusing further reads and writes until all references drop."
    lock = "none"
    durability = "none"
    writes = [ref.component("pager").state("pager_state"), ref.component("pager").state("rollback_journal")]
    post = ["pPager->errCode is returned by every subsequent page acquire until pager_unlock resets the pager."]
    errors = {
        SQLITE_IOERR = "Stored as errCode; returned by every later page fetch."
        SQLITE_FULL = "Stored as errCode; returned by every later page fetch."
    }
    preserves = [ref.invariant("pager_error_state_is_sticky")]
}

impl.Bind(ref.component("pager").operation("enter_error_state")) {
    code = [impl.symbol("pager_error", file = "src/pager.c"), impl.symbol("setGetterMethod", file = "src/pager.c")]
    verified_by = [impl.file("test/ioerr.test"), impl.file("test/pagerfault.test")]
}

ext.StorageOp(ref.component("pager"), "set_journal_mode") {
    title = "Set journal mode"
    statement = "Switches journal_mode, opening or closing the WAL and deleting a persisted rollback journal; WAL transitions require no open transaction and an EXCLUSIVE lock to close the WAL."
    lock = "exclusive"
    durability = "none"
    calls = [ref.component("wal").operation("open_wal"), ref.component("wal").operation("close_wal"), ref.component("vfs").operation("delete_file"), ref.component("vfs").operation("lock")]
    writes = [ref.component("pager").state("rollback_journal"), ref.component("pager").state("pager_state")]
    pre = ["No write transaction is open when entering or leaving WAL (enforced in OP_JournalMode)."]
    post = ["Leaving WAL checkpoints and deletes the -wal file before the new mode is used."]
    errors = {
        SQLITE_BUSY = "Other connections are reading the WAL; the mode switch is refused and the old mode stays."
        SQLITE_CANTOPEN = "VFS lacks xShmMap support and locking_mode is not EXCLUSIVE, so WAL cannot be entered."
    }
}

impl.Bind(ref.component("pager").operation("set_journal_mode")) {
    code = [impl.symbol("sqlite3PagerSetJournalMode", file = "src/pager.c"), impl.symbol("sqlite3PagerOpenWal", file = "src/pager.c"), impl.symbol("sqlite3PagerCloseWal", file = "src/pager.c")]
    verified_by = [impl.file("test/walmode.test"), impl.file("test/jrnlmode.test")]
}

ext.StorageOp(ref.component("pager"), "checkpoint") {
    title = "Pager WAL checkpoint"
    statement = "Forwards a checkpoint request (PASSIVE/FULL/RESTART/TRUNCATE/NOOP) with the connection's busy handler and checkpoint sync flags to the WAL."
    lock = "wal_checkpoint"
    durability = "synced"
    sync_points = ["delegated to wal::checkpoint (WAL fsync before backfill, database fsync after)"]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("wal").operation("checkpoint")]
    pre = ["Pager is not in a write transaction on this connection."]
    errors = {
        SQLITE_BUSY = "Another checkpoint or (for FULL/RESTART/TRUNCATE) a writer/reader blocked completion; partial progress is kept."
        SQLITE_IOERR = "Backfill or sync failed; nBackfill is not advanced."
    }
}

impl.Bind(ref.component("pager").operation("checkpoint")) {
    code = [impl.symbol("sqlite3PagerCheckpoint", file = "src/pager.c")]
    verified_by = [impl.file("test/wal5.test")]
}

ext.StorageOp(ref.component("pager"), "close") {
    title = "Close pager"
    statement = "Closes the pager: in WAL mode attempts a final checkpoint and deletes the WAL when this is the last connection; otherwise rolls back any open transaction and closes files."
    lock = "exclusive"
    durability = "none"
    calls = [ref.component("wal").operation("close_wal"), ref.component("vfs").operation("unlock"), ref.component("page_cache").operation("close_cache")]
    writes = [ref.component("pager").state("pager_state")]
    errors = { SQLITE_BUSY = "Last-connection checkpoint skipped because other connections still use the WAL; the WAL is left in place (safe)." }
}

impl.Bind(ref.component("pager").operation("close")) {
    code = [impl.symbol("sqlite3PagerClose", file = "src/pager.c")]
    verified_by = [impl.file("test/walpersist.test")]
}

ael.Operation(ref.component("pager"), "get_page") {
    title = "Pager get page"
    statement = "Returns a referenced page: cache hit, mmap'd page, WAL frame, or a fresh read from the database file."
    calls = [ref.component("page_cache").operation("fetch"), ref.component("wal").operation("find_frame"), ref.component("vfs").operation("file_io")]
    reads = [ref.component("pager").state("database_file"), ref.component("page_cache").state("page_images")]
    pre = ["Pager is in READER or a WRITER_* state (a read transaction is open)."]
    post = ["Returned image reflects this connection's snapshot plus its own uncommitted writes."]
    errors = {
        SQLITE_CORRUPT_BKPT = "Requested page 0 or the locking (PENDING_BYTE) page."
        SQLITE_NOMEM = "No cache slot available and spilling failed."
    }
    effects = ["io", "allocates"]
}

impl.Bind(ref.component("pager").operation("get_page")) {
    code = [
        impl.symbol("sqlite3PagerGet", file = "src/pager.c", purpose = "Dispatches page acquisition to getPageMMap, getPageNormal, or the error getter.")
        impl.symbol("getPageNormal", file = "src/pager.c", purpose = "Checks page cache, then sqlite3WalFindFrame for the newest frame <= mxFrame, then reads the database file; zero-fills pages beyond db size.")
        impl.symbol("getPageMMap", file = "src/pager.c", purpose = "Returns a read-only page directly from the memory-mapped database region when eligible.")
    ]
    verified_by = [impl.file("test/pager1.test"), impl.file("test/mmap1.test")]
}

ael.Operation(ref.component("page_cache"), "open_cache") {
    title = "Open page cache"
    statement = "Creates the per-pager cache with page size, extra bytes for the btree MemPage, and the pager's xStress spill callback."
    effects = ["allocates"]
}

impl.Bind(ref.component("page_cache").operation("open_cache")) {
    code = [impl.symbol("sqlite3PcacheOpen", file = "src/pcache.c"), impl.symbol("pcache1Create", file = "src/pcache1.c")]
    verified_by = [impl.file("test/pcache.test")]
}

ael.Operation(ref.component("page_cache"), "close_cache") {
    title = "Close page cache"
    statement = "Destroys the cache and returns its page slots to pcache1."
    writes = [ref.component("page_cache").state("page_images")]
}

impl.Bind(ref.component("page_cache").operation("close_cache")) {
    code = [impl.symbol("sqlite3PcacheClose", file = "src/pcache.c")]
    verified_by = [impl.file("test/pcache.test")]
}

ael.Operation(ref.component("page_cache"), "fetch") {
    title = "Page cache fetch"
    statement = "Looks up or allocates a page slot; when over budget, recycles a clean unpinned page or asks the pager to spill a dirty one."
    reads = [ref.component("page_cache").state("page_images")]
    writes = [ref.component("page_cache").state("page_images")]
    effects = ["allocates"]
    errors = { SQLITE_NOMEM = "No slot available even after recycling and spilling." }
}

impl.Bind(ref.component("page_cache").operation("fetch")) {
    code = [
        impl.symbol("sqlite3PcacheFetch", file = "src/pcache.c", purpose = "Stage 1: fast lookup for an already cached page slot.")
        impl.symbol("sqlite3PcacheFetchStress", file = "src/pcache.c", purpose = "Stage 2: calls the pager xStress callback to spill a dirty page when the cache is over budget.")
        impl.symbol("sqlite3PcacheFetchFinish", file = "src/pcache.c", purpose = "Stage 3: initializes the PgHdr wrapper for a newly allocated or recycled slot.")
        impl.symbol("pcache1Fetch", file = "src/pcache1.c", purpose = "Default backend fast-path lookup in the per-cache hash table.")
        impl.symbol("pcache1FetchStage2", file = "src/pcache1.c", purpose = "Enforces nMax and recycles clean unpinned pages from the global LRU.")
    ]
    verified_by = [impl.symbol("installTestPCache", file = "src/test_pcache.c"), impl.file("test/pcache.test")]
}

ael.Operation(ref.component("page_cache"), "make_dirty") {
    title = "Mark page dirty"
    statement = "Moves a page onto the head of the dirty list so commit and spill visit pages in modification order."
    writes = [ref.component("page_cache").state("page_images")]
    effects = { forbids = ["io", "blocking"] }
}

impl.Bind(ref.component("page_cache").operation("make_dirty")) {
    code = [impl.symbol("sqlite3PcacheMakeDirty", file = "src/pcache.c"), impl.symbol("pcacheManageDirtyList", file = "src/pcache.c")]
    verified_by = [impl.file("test/pcache.test")]
}

ael.Operation(ref.component("page_cache"), "collect_dirty") {
    title = "Collect dirty pages"
    statement = "Returns every dirty page sorted by page number so commit writes the database file sequentially."
    reads = [ref.component("page_cache").state("page_images")]
    effects = { forbids = ["io", "blocking"] }
}

impl.Bind(ref.component("page_cache").operation("collect_dirty")) {
    code = [impl.symbol("sqlite3PcacheDirtyList", file = "src/pcache.c"), impl.symbol("sqlite3PcacheCleanAll", file = "src/pcache.c")]
    verified_by = [impl.file("test/pcache.test")]
}

# --- Invariants --------------------------------------------------------------

ael.Invariant("journal_before_overwrite") {
    title = "Journal before overwrite"
    category = "safety"
    statement = "In rollback journal modes, a page's original image is in the journal and the journal is synced before that page is overwritten in the database file."
    description = "Under synchronous=OFF the write ordering is still respected in the syscall stream without an fsync barrier, so the guarantee holds against process crashes only."
    scope = [ref.component("pager")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["DELETE", "TRUNCATE", "PERSIST"] }]
    assumes = [ref.assumption("fsync_is_a_write_barrier")]
}

impl.Bind(ref.invariant("journal_before_overwrite")) {
    verified_by = [
        impl.symbol("jtWrite", file = "src/test_journal.c", purpose = "Journal-ordering test VFS verifying every database write is preceded by a synced journal record.")
        impl.file("test/journal3.test")
        impl.file("test/crash.test")
    ]
}

ael.Invariant("hot_journal_rolled_back_before_read") {
    title = "Hot journal rolled back first"
    category = "safety"
    statement = "No connection serves a database page while a hot journal exists; the first to detect it takes EXCLUSIVE and replays it before any read."
    description = "Races with a concurrently committing writer are resolved by re-checking under the EXCLUSIVE lock: a false-positive hot journal is finalized without playback."
    scope = [ref.component("pager")]
    assumes = [ref.assumption("advisory_locks_are_honored")]
}

impl.Bind(ref.invariant("hot_journal_rolled_back_before_read")) {
    verified_by = [
        impl.file("test/pendingrace.test", purpose = "Regression test pinning a race where SHARED->EXCLUSIVE upgrade failed after PENDING was taken.")
        impl.file("test/pager1.test")
        impl.file("test/tkt3457.test")
    ]
}

ael.Invariant("pager_error_state_is_sticky") {
    title = "Pager error state is sticky"
    category = "safety"
    statement = "Once an I/O error leaves cache and disk possibly inconsistent, the pager refuses every page request until all references drop and the cache is discarded."
    scope = [ref.component("pager").state("pager_state")]
}

impl.Bind(ref.invariant("pager_error_state_is_sticky")) {
    verified_by = [impl.file("test/ioerr.test"), impl.file("test/pagerfault.test"), impl.file("test/pagerfault2.test")]
}

ael.Invariant("rollback_commit_durable_delete") {
    title = "DELETE journal commit durability"
    category = "consistency"
    statement = "With journal_mode=DELETE, a COMMIT that returned SQLITE_OK survives power loss only under synchronous=EXTRA, which fsyncs the directory after unlinking the journal."
    description = "Under FULL the unlink may not be durable; after power loss the journal can reappear, be judged hot, and roll back the acknowledged transaction (still atomic, not durable)."
    scope = [ref.component("pager").operation("commit_phase_two")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["DELETE"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["EXTRA"] }]
    assumes = [ref.assumption("fsync_is_a_write_barrier"), ref.assumption("directory_fsync_persists_unlink")]
}

impl.Bind(ref.invariant("rollback_commit_durable_delete")) {
    verified_by = [impl.file("test/sync2.test")]
}

ael.Invariant("rollback_commit_durable_truncate") {
    title = "TRUNCATE journal commit durability"
    category = "consistency"
    statement = "With journal_mode=TRUNCATE, an acknowledged COMMIT survives power loss under synchronous=FULL or EXTRA because the zero-length journal is fsynced."
    scope = [ref.component("pager").operation("commit_phase_two")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["TRUNCATE"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["FULL", "EXTRA"] }]
    assumes = [ref.assumption("fsync_is_a_write_barrier")]
}

impl.Bind(ref.invariant("rollback_commit_durable_truncate")) {
    verified_by = [impl.file("test/sync2.test"), impl.file("test/jrnlmode.test")]
}

ael.Invariant("rollback_commit_durable_persist") {
    title = "PERSIST journal commit durability"
    category = "consistency"
    statement = "With journal_mode=PERSIST, an acknowledged COMMIT survives power loss unless synchronous=OFF, because the zeroed journal header is fsynced."
    scope = [ref.component("pager").operation("commit_phase_two")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["PERSIST"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    assumes = [ref.assumption("fsync_is_a_write_barrier"), ref.assumption("sector_writes_are_atomic")]
}

impl.Bind(ref.invariant("rollback_commit_durable_persist")) {
    verified_by = [impl.file("test/jrnlmode.test"), impl.file("test/sync2.test")]
}

# --- Decisions / tradeoffs ---------------------------------------------------

ael.Decision("undo_journal_not_redo") {
    title = "Undo journal, not redo"
    statement = "Rollback mode journals original page images (undo) and writes new images in place, making the database file itself the committed state."
    rationale = "Readers never consult a second file in the common case; recovery is a pure page copy driven by the hot-journal test; the database is always a valid standalone file after recovery."
    governs = [ref.component("pager")]
    rejected_alternatives = {
        redo_log_only = "Would require every reader to merge a log (the cost WAL accepts), and would require shared memory or a coordinated index for multi-process readers."
        shadow_paging = "Copy-on-write to fresh pages needs a free-space map and root switch on every commit, inflating the file and breaking the fixed-page-number b-tree pointers used by auto_vacuum ptrmaps."
    }
    assumes = [ref.assumption("fsync_is_a_write_barrier")]
}

ael.Decision("two_phase_commit_with_super_journal") {
    title = "Two-phase commit with super-journal"
    statement = "Transactions spanning attached databases use a super-journal whose name is written into each child journal; the transaction commits atomically when the super-journal is deleted."
    rationale = "Each child journal stays independently hot until the super-journal disappears, so a crash between per-database commits rolls all of them back consistently."
    governs = [ref.component("pager"), ref.component("vdbe")]
    rejected_alternatives = {
        independent_commits = "Committing each database file separately lets a crash leave one attached database committed and another not."
        single_combined_journal = "One journal for many files breaks the one-journal-per-database hot-journal discovery that other processes rely on."
    }
}

ael.Tradeoff("synchronous_full_vs_normal") {
    title = "synchronous FULL vs NORMAL"
    statement = "synchronous=FULL adds per-commit fsyncs to guarantee durability; NORMAL keeps atomicity but may lose the last transactions on power loss (WAL) or risk rollback-journal resurrection."
    rationale = "Applications choose per database whether losing the last acknowledged commit after power loss is acceptable in exchange for fewer fsyncs."
    via = [ref.component("pager").config("synchronous")]
    sides = [
        ael.TradeoffSide { item = ref.invariant("power_loss_atomic_commit"), direction = "improves", explanation = "FULL rewrites nRec and syncs the journal twice so a torn journal header cannot replay garbage." }
        ael.TradeoffSide { item = ref.requirement("embedded_throughput"), direction = "degrades", explanation = "Each fsync costs milliseconds on rotating media and flushes device caches on SSDs." }
    ]
    assumes = [ref.assumption("fsync_is_a_write_barrier")]
}
