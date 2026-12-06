"""Write-ahead log: frame appends, the shared-memory wal-index, reader marks, checkpointing, and recovery.

Only the pager calls into this component. Everything here coordinates multiple processes through
eight-plus shared-memory lock slots (xShmLock) rather than the database-file lock ladder.
"""
import ael
import ael.impl
import ael.ref
import ext

ael.Component("wal") {
    title = "WAL"
    parent = ref.component("sqlite_core")
    runtime = "caller thread of each connection; cross-process coordination via xShmMap/xShmLock on the -shm file (or heap memory in EXCLUSIVE locking mode)"
    statement = "Appends committed page images to <db>-wal, publishes them through the -shm hash index, serves snapshot reads, and checkpoints frames back into the database file."
    description = "Readers hold a SHARED read-lock slot whose aReadMark pins the WAL prefix they use; writers take the write lock exclusively; checkpointers take the checkpoint lock and briefly hold read slot 0 exclusively while backfilling. Under SQLITE_ENABLE_SETLK_TIMEOUT locks may block instead of returning BUSY."
    implements = [ref.interface("wal_file_format"), ref.interface("wal_index_format")]
    uses = [
        ael.Use(ref.component("vfs")) { purpose = "WAL file I/O, fsync, and the xShmMap/xShmLock/xShmBarrier shared-memory primitives.", via = [ref.interface("vfs_api")] }
        ael.Use(ref.component("memory")) { purpose = "Allocates Wal objects, iterators, and heap-mode wal-index pages." }
        ael.Use(ref.component("util")) { purpose = "sqlite3_randomness for new salt-1 values on WAL restart." }
    ]
    forbids = [
        ael.Forbid(ref.component("posix_os")) { reason = "Shared memory and locks come only from the VFS xShm* methods, so custom VFSes (and walnoshm heap mode) work." }
        ael.Forbid(ref.component("btree_internals")) { reason = "The WAL stores opaque page images; it never parses b-tree pages." }
        ael.Forbid(ref.component("vdbe_internals")) { reason = "The WAL is two layers below the VM." }
    ]
    satisfies = [ref.requirement("concurrent_readers_with_writer"), ref.requirement("crash_recovery")]
    preserves = [
        ref.invariant("wal_snapshot_isolation")
        ref.invariant("checkpoint_respects_reader_marks")
        ref.invariant("wal_restart_only_when_unused")
        ref.invariant("stale_snapshot_cannot_write")
        ref.invariant("wal_commit_frame_is_atomic_boundary")
        ref.invariant("single_writer")
        ref.invariant("serializable_isolation")
    ]
}

impl.Bind(ref.component("wal")) {
    owns = [
        impl.glob("src/wal.c", purpose = "WAL frame append, -shm hash index, reader marks, checkpoint backfill, and crash recovery.")
        impl.glob("src/wal.h", purpose = "Internal WAL interface called exclusively by the pager.")
    ]
    code = [
        impl.symbol("Wal", file = "src/wal.c", purpose = "Per-connection WAL handle holding read-lock slot, write-lock flag, and private WalIndexHdr snapshot.")
        impl.symbol("WAL_WRITE_LOCK", file = "src/wal.c", purpose = "Shm lock slot 0 held exclusively by the active writer.")
        impl.symbol("WAL_CKPT_LOCK", file = "src/wal.c", purpose = "Shm lock slot 1 held exclusively by the active checkpointer.")
        impl.symbol("WAL_RECOVER_LOCK", file = "src/wal.c", purpose = "Shm lock slot 2 guarding wal-index recovery.")
        impl.symbol("WAL_NREADER", file = "src/wal.c", purpose = "Number of reader lock slots (WAL_READ_LOCK(0..WAL_NREADER-1) occupy shm slots 3..7).")
    ]
}

# --- Formats -----------------------------------------------------------------

ext.FileFormat("wal_file_format") {
    title = "WAL file format"
    min_reader_version = "3.7.0"
    magic = "0x377f0682 or 0x377f0683 (low bit selects big/little-endian checksums), file-format version 3007000"
    integrity = "Each 24-byte frame header carries the header's salt-1/salt-2 and a cumulative Fletcher-style checksum over all prior frames; a frame is valid only if salts match and its checksum chains, so stale frames from an older WAL generation are rejected."
    compatibility = "Unchanged since 3.7.0; a database whose header bytes 18/19 equal 2 cannot be opened by pre-3.7.0 libraries."
    statement = "The <db>-wal file: a 32-byte header (magic, version, page size, checkpoint sequence, salts, checksum) followed by frames of a 24-byte header plus one page image."
    description = "A commit frame has a non-zero 'database size after commit' field. Under synchronous=FULL with no POWERSAFE_OVERWRITE the last commit frame is repeated to pad to a sector boundary so the sync covers it."
    preserves = [ref.invariant("wal_commit_frame_is_atomic_boundary")]
}

impl.Bind(ref.interface("wal_file_format")) {
    code = [impl.symbol("WAL_MAGIC", file = "src/wal.c"), impl.symbol("walEncodeFrame", file = "src/wal.c"), impl.symbol("walDecodeFrame", file = "src/wal.c"), impl.symbol("walChecksumBytes", file = "src/wal.c")]
}

ext.FileFormat("wal_index_format") {
    title = "WAL index format"
    min_reader_version = "3.7.0"
    magic = "WalIndexHdr.iVersion = WALINDEX_MAX_VERSION (3007000) with isInit set"
    integrity = "Two copies of WalIndexHdr each carry aCksum; readers retry until both copies match and the checksum verifies, otherwise run recovery."
    compatibility = "Shared-memory layout fixed since 3.7.0 so different library versions in different processes interoperate on one database."
    statement = "The -shm wal-index: two copies of WalIndexHdr, WalCkptInfo (nBackfill, aReadMark[], lock bytes), then 32 KiB hash-table pages mapping page numbers to frame indexes."
    description = "Not durable: rebuilt from the WAL file after a crash or when the header is invalid."
}

impl.Bind(ref.interface("wal_index_format")) {
    code = [
        impl.symbol("WalIndexHdr", file = "src/wal.c")
        impl.symbol("WalCkptInfo", file = "src/wal.c")
        impl.symbol("walIndexWriteHdr", file = "src/wal.c", purpose = "Publishes the two WalIndexHdr copies separated by xShmBarrier.")
        impl.symbol("WALINDEX_MAX_VERSION", file = "src/wal.c")
    ]
}

# --- Pragmas -----------------------------------------------------------------

ext.Pragma(ref.component("wal"), "wal_checkpoint") {
    title = "PRAGMA wal_checkpoint"
    pragma_scope = "database"
    set_at = "dynamic"
    values = ["NOOP", "PASSIVE", "FULL", "RESTART", "TRUNCATE"]
    default = "PASSIVE"
    statement = "Checkpoint mode for PRAGMA wal_checkpoint / sqlite3_wal_checkpoint_v2: copy what is possible without waiting, wait for writers and readers, additionally force the next writer to restart the WAL, or also truncate it to zero bytes."
    description = "PASSIVE never invokes the busy handler. FULL takes the writer lock (with busy handler) and waits for readers on older marks. RESTART also waits until no reader uses the WAL so the next writer restarts it. TRUNCATE additionally truncates the WAL file and resets the wal-index header. NOOP only reports progress. Autocheckpoints are always PASSIVE."
}

impl.Bind(ref.component("wal").config("wal_checkpoint")) {
    code = [impl.symbol("sqlite3WalCheckpoint", file = "src/wal.c")]
    verified_by = [impl.file("test/wal5.test"), impl.file("test/walckptnoop.test"), impl.file("test/e_walckpt.test")]
}

ext.Pragma(ref.component("wal"), "setlk_timeout") {
    title = "PRAGMA setlk_timeout"
    pragma_scope = "compile_time"
    set_at = "compile"
    values = ["off", "SQLITE_ENABLE_SETLK_TIMEOUT"]
    default = "off"
    statement = "Compile-time option letting WAL lock acquisition block in the OS (F_SETLKW) for up to the busy timeout instead of polling."
}

impl.Bind(ref.component("wal").config("setlk_timeout")) {
    code = [impl.symbol("walEnableBlocking", file = "src/wal.c"), impl.symbol("walEnableBlockingMs", file = "src/wal.c")]
    verified_by = [impl.file("test/walsetlk.test")]
}

# --- State -------------------------------------------------------------------

ael.State(ref.component("wal"), "wal_file") {
    title = "WAL file"
    form = "log"
    persistence = "disk"
    access = "owner_only"
    concurrency = "append_only"
    phases = ["absent", "empty", "has_frames", "fully_backfilled"]
    transitions = [
        ael.Transition { from = "absent", to = "empty", via = [ref.component("wal").operation("open_wal")], condition = "journal_mode=WAL entered or an existing -wal file opened" }
        ael.Transition { from = "empty", to = "has_frames", via = [ref.component("wal").operation("append_frames")], condition = "first transaction's frames written" }
        ael.Transition { from = "has_frames", to = "fully_backfilled", via = [ref.component("wal").operation("checkpoint")], condition = "every frame up to mxFrame copied into the database file and the db synced (nBackfill == mxFrame)" }
        ael.Transition { from = "fully_backfilled", to = "has_frames", via = [ref.component("wal").operation("append_frames")], condition = "a reader still pins the log, so the writer appends after the backfilled prefix" }
        ael.Transition { from = "fully_backfilled", to = "empty", via = [ref.component("wal").operation("restart_log"), ref.component("wal").operation("checkpoint")], condition = "no reader uses slots 1..N-1: next writer rewrites from frame 1 with new salts, or a TRUNCATE checkpoint truncated the file" }
        ael.Transition { from = "fully_backfilled", to = "absent", via = [ref.component("wal").operation("close_wal")], condition = "last connection closed after a successful final checkpoint (unless SQLITE_FCNTL_PERSIST_WAL)" }
        ael.Transition { from = "empty", to = "absent", via = [ref.component("wal").operation("close_wal")], condition = "last connection closed" }
    ]
    statement = "The <db>-wal file: the redo log of committed (and in-flight) page images that readers overlay on the database file."
    description = "Frames beyond mxFrame belong to uncommitted or rolled-back transactions and are overwritten; the file shrinks only on TRUNCATE checkpoints or under journal_size_limit."
    preserves = [ref.invariant("wal_commit_frame_is_atomic_boundary"), ref.invariant("wal_restart_only_when_unused")]
}

ael.State(ref.component("wal"), "wal_index") {
    title = "WAL index"
    form = "cache"
    persistence = "kernel"
    access = "owner_only"
    concurrency = "atomic"
    derived_from = ref.component("wal").state("wal_file")
    invalidation = "Rebuilt from wal_file by walIndexRecover when both header copies disagree, a checksum fails, or isInit is 0 (first open after crash); per-connection copies (Wal.hdr) are refreshed by walIndexReadHdr at each read-transaction start."
    consistency = "header published last with a memory barrier between the two copies, so readers either see the old or the new committed mxFrame"
    statement = "The -shm shared-memory index: wal-index header (mxFrame, nPage, salts, checksums) plus hash tables locating the newest frame for each page."
    preserves = [ref.invariant("wal_snapshot_isolation")]
}

ael.State(ref.component("wal"), "checkpoint_info") {
    title = "WAL checkpoint info"
    form = "model"
    persistence = "kernel"
    access = "owner_only"
    concurrency = "mutex"
    statement = "WalCkptInfo in the shm: nBackfill (frames already copied to the db file), nBackfillAttempted, and aReadMark[] — the WAL prefix length each read-lock slot pins."
    description = "aReadMark[0] is special: a reader holding READ_LOCK(0) ignores the WAL entirely (only valid when nBackfill == mxFrame). Slot values change only while the writer of the value holds that slot's lock exclusively; concurrency is the xShmLock byte-range lock per slot."
    preserves = [ref.invariant("checkpoint_respects_reader_marks")]
}

ael.State(ref.component("wal"), "connection_snapshot") {
    title = "WAL read snapshot"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["idle", "reading", "writing"]
    transitions = [
        ael.Transition { from = "idle", to = "reading", via = [ref.component("wal").operation("begin_read_snapshot")], condition = "header copied, read-lock slot k held SHARED with aReadMark[k] <= mxFrame, and the header unchanged after locking" }
        ael.Transition { from = "reading", to = "writing", via = [ref.component("wal").operation("begin_write")], condition = "WAL_WRITE_LOCK obtained AND the live wal-index header still equals this connection's snapshot header" }
        ael.Transition { from = "writing", to = "reading", via = [ref.component("wal").operation("end_write")], condition = "commit frames published (or undone) and WAL_WRITE_LOCK released" }
        ael.Transition { from = "reading", to = "idle", via = [ref.component("wal").operation("end_read_snapshot")], condition = "read-lock slot released" }
    ]
    statement = "Per-connection Wal object: readLock slot, writeLock flag, and the private copy of the wal-index header defining the snapshot this connection reads."
    preserves = [ref.invariant("stale_snapshot_cannot_write"), ref.invariant("wal_snapshot_isolation")]
}

# --- Operations --------------------------------------------------------------

ext.StorageOp(ref.component("wal"), "open_wal") {
    title = "Open WAL"
    statement = "Opens or creates <db>-wal and maps the wal-index; in heap-memory mode (EXCLUSIVE locking, no shm) the index lives in private memory."
    lock = "none"
    durability = "none"
    calls = [ref.component("vfs").operation("open_file"), ref.component("vfs").operation("shm_map")]
    writes = [ref.component("wal").state("wal_file")]
    post = ["Wal object exists; no read or write lock is held and no recovery has run yet."]
    errors = {
        SQLITE_CANTOPEN = "The -wal file cannot be created (e.g., read-only directory)."
        SQLITE_NOMEM = "Allocation failed."
    }
}

impl.Bind(ref.component("wal").operation("open_wal")) {
    code = [impl.symbol("sqlite3WalOpen", file = "src/wal.c"), impl.symbol("sqlite3WalHeapMemory", file = "src/wal.c")]
    verified_by = [impl.file("test/walmode.test"), impl.file("test/walnoshm.test")]
}

ext.StorageOp(ref.component("wal"), "recover_index") {
    title = "Recover WAL index"
    statement = "Rebuilds the wal-index from the WAL file under all exclusive shm locks, accepting frames only up to the last valid commit frame."
    lock = "wal_recover"
    durability = "none"
    calls = [ref.component("vfs").operation("shm_lock"), ref.component("vfs").operation("file_io")]
    reads = [ref.component("wal").state("wal_file")]
    writes = [ref.component("wal").state("wal_index"), ref.component("wal").state("checkpoint_info")]
    pre = ["Caller holds WAL_WRITE_LOCK; recovery takes every other lock slot except READ_LOCK(0) range it already owns."]
    post = ["wal-index reflects exactly the committed prefix of the WAL file."]
    errors = {
        SQLITE_BUSY_RECOVERY = "Returned to readers that find another connection running recovery; they retry."
        SQLITE_CANTOPEN = "WAL page size or version invalid; file treated as unusable."
        SQLITE_IOERR = "WAL read failed mid-recovery; index stays invalid and the next reader retries recovery."
    }
    preserves = [ref.invariant("wal_commit_frame_is_atomic_boundary")]
}

impl.Bind(ref.component("wal").operation("recover_index")) {
    code = [
        impl.symbol("walIndexRecover", file = "src/wal.c", purpose = "Validates the WAL header, walks frames checking salts and cumulative checksums up to the first invalid frame, sets mxFrame to the last commit frame, and resets nBackfill=0 and aReadMark[1]=mxFrame.")
        impl.symbol("walIndexReadHdr", file = "src/wal.c", purpose = "Reads a consistent wal-index header or escalates to walIndexRecover if invalid.")
        impl.symbol("walIndexTryHdr", file = "src/wal.c", purpose = "Compares both WalIndexHdr copies and verifies the header checksum without locking.")
        impl.symbol("walIndexAppend", file = "src/wal.c", purpose = "Inserts a recovered or newly appended frame into the wal-index hash tables.")
    ]
    verified_by = [impl.file("test/walcrash.test"), impl.file("test/walcrash2.test"), impl.file("test/walcksum.test")]
}

ext.StorageOp(ref.component("wal"), "begin_read_snapshot") {
    title = "WAL begin read"
    statement = "Opens a read transaction: reads a consistent wal-index header, takes a SHARED read-lock slot whose mark covers mxFrame, then rechecks the header to close the race with a concurrent writer or checkpointer."
    lock = "wal_read"
    durability = "none"
    calls = [ref.component("vfs").operation("shm_lock"), ref.component("vfs").operation("shm_barrier"), ref.component("wal").operation("recover_index")]
    reads = [ref.component("wal").state("wal_index")]
    writes = [ref.component("wal").state("connection_snapshot"), ref.component("wal").state("checkpoint_info")]
    pre = ["Connection holds no WAL read lock (Wal.readLock < 0)."]
    post = ["Connection reads frames <= its snapshot mxFrame and the database file; no later commit becomes visible until the read ends."]
    errors = {
        SQLITE_BUSY_RECOVERY = "Another connection is running wal-index recovery."
        SQLITE_PROTOCOL = "Lock/header race persisted beyond the retry budget."
        SQLITE_BUSY = "All read-mark slots are pinned at other values and none could be raised."
        SQLITE_IOERR_SHORT_READ = "WAL header unreadable during recovery."
    }
    preserves = [ref.invariant("wal_snapshot_isolation")]
}

impl.Bind(ref.component("wal").operation("begin_read_snapshot")) {
    code = [
        impl.symbol("sqlite3WalBeginReadTransaction", file = "src/wal.c", purpose = "Public entry point opening a WAL read snapshot and reporting whether the pager cache must reset.")
        impl.symbol("walBeginReadTransaction", file = "src/wal.c", purpose = "Retries walTryBeginRead across transient header races up to ~100 attempts before returning SQLITE_PROTOCOL.")
        impl.symbol("walTryBeginRead", file = "src/wal.c", purpose = "Takes slot 0 if fully backfilled, else picks or raises the largest aReadMark <= mxFrame, returning WAL_RETRY if the header moves.")
    ]
    verified_by = [impl.file("test/walprotocol.test"), impl.file("test/wal3.test"), impl.file("test/walthread.test")]
}

ext.StorageOp(ref.component("wal"), "end_read_snapshot") {
    title = "WAL end read"
    statement = "Releases the connection's read-lock slot, allowing checkpoints to backfill past its mark."
    lock = "wal_read"
    releases_only = True
    durability = "none"
    calls = [ref.component("vfs").operation("shm_lock")]
    writes = [ref.component("wal").state("connection_snapshot")]
    post = ["xShmLock(UNLOCK) results are ignored; the slot is free for checkpointers and for raising aReadMark."]
}

impl.Bind(ref.component("wal").operation("end_read_snapshot")) {
    code = [impl.symbol("sqlite3WalEndReadTransaction", file = "src/wal.c"), impl.symbol("walUnlockShared", file = "src/wal.c")]
    verified_by = [impl.file("test/wal3.test")]
}

ael.Operation(ref.component("wal"), "find_frame") {
    title = "WAL find frame"
    statement = "Returns the newest frame number <= the reader's snapshot mxFrame that holds a page, by probing wal-index hash tables from newest to oldest."
    reads = [ref.component("wal").state("wal_index"), ref.component("wal").state("connection_snapshot")]
    pre = ["Read transaction is open."]
    post = ["Frame 0 means the page is read from the database file; frames above the snapshot are never returned."]
    effects = { forbids = ["blocking"] }
    errors = { SQLITE_CORRUPT = "Hash chain longer than the table (shm corruption detected)." }
    preserves = [ref.invariant("wal_snapshot_isolation")]
}

impl.Bind(ref.component("wal").operation("find_frame")) {
    code = [impl.symbol("sqlite3WalFindFrame", file = "src/wal.c"), impl.symbol("walFindFrame", file = "src/wal.c"), impl.symbol("walHashGet", file = "src/wal.c")]
    verified_by = [impl.file("test/wal.test"), impl.file("test/wal64k.test")]
}

ext.StorageOp(ref.component("wal"), "begin_write") {
    title = "WAL begin write"
    statement = "Takes WAL_WRITE_LOCK exclusively and refuses the write with SQLITE_BUSY_SNAPSHOT if any commit happened after this connection's read snapshot began."
    description = "With SETLK_TIMEOUT the write lock may already be held from read-transaction start."
    lock = "wal_write"
    durability = "none"
    calls = [ref.component("vfs").operation("shm_lock")]
    reads = [ref.component("wal").state("wal_index")]
    writes = [ref.component("wal").state("connection_snapshot")]
    pre = ["Connection holds a WAL read lock (readLock >= 0) and no write lock."]
    post = ["Exactly one connection across all processes holds WAL_WRITE_LOCK; its snapshot is the latest committed state."]
    errors = {
        SQLITE_BUSY = "Another connection holds WAL_WRITE_LOCK; retry via busy handler is safe because the snapshot is unchanged."
        SQLITE_BUSY_SNAPSHOT = "Snapshot is stale; the busy handler is NOT useful — the read transaction must be restarted."
        SQLITE_READONLY = "WAL opened read-only."
    }
    preserves = [ref.invariant("stale_snapshot_cannot_write"), ref.invariant("single_writer")]
}

impl.Bind(ref.component("wal").operation("begin_write")) {
    code = [
        impl.symbol("sqlite3WalBeginWriteTransaction", file = "src/wal.c", purpose = "Acquires WAL_WRITE_LOCK and memcmps the private header against the live wal-index header, dropping the lock with SQLITE_BUSY_SNAPSHOT on mismatch.")
        impl.symbol("walLockExclusive", file = "src/wal.c", purpose = "Acquires an exclusive shm byte-range lock on one or more WAL lock slots.")
    ]
    verified_by = [impl.file("test/wal6.test"), impl.file("test/walprotocol2.test")]
}

ext.StorageOp(ref.component("wal"), "end_write") {
    title = "WAL end write"
    statement = "Releases WAL_WRITE_LOCK after the commit (or rollback) has already been published."
    lock = "wal_write"
    releases_only = True
    durability = "none"
    calls = [ref.component("vfs").operation("shm_lock")]
    writes = [ref.component("wal").state("connection_snapshot")]
    pre = ["The commit header was already published by append_frames, or the transaction was undone."]
}

impl.Bind(ref.component("wal").operation("end_write")) {
    code = [impl.symbol("sqlite3WalEndWriteTransaction", file = "src/wal.c"), impl.symbol("walUnlockExclusive", file = "src/wal.c")]
    verified_by = [impl.file("test/wal.test")]
}

ext.StorageOp(ref.component("wal"), "restart_log") {
    title = "WAL restart log"
    statement = "At the first write after a complete checkpoint, rewinds the WAL to frame 1 with a new salt-1 if no reader holds slots 1..N-1, so the file does not grow without bound."
    lock = "wal_write"
    durability = "none"
    calls = [ref.component("vfs").operation("shm_lock")]
    writes = [ref.component("wal").state("wal_file"), ref.component("wal").state("wal_index"), ref.component("wal").state("checkpoint_info")]
    pre = ["Writer holds WAL_WRITE_LOCK and READ_LOCK(0) (its snapshot ignores the WAL) and nBackfill == mxFrame."]
    post = ["Either the WAL restarted (mxFrame=0, checkpoint sequence+1, new salts) or, if any reader is active, frames are appended after the existing ones."]
    errors = {
        SQLITE_IOERR = "Re-reading the wal-index after the restart failed; the write transaction aborts."
        SQLITE_PROTOCOL = "walTryBeginRead could not settle on a read-mark slot after restart."
    }
    preserves = [ref.invariant("wal_restart_only_when_unused")]
}

impl.Bind(ref.component("wal").operation("restart_log")) {
    code = [
        impl.symbol("walRestartLog", file = "src/wal.c", purpose = "Attempts exclusive locks on read slots 1..N-1 to rewind the WAL; absorbs SQLITE_BUSY (appending instead) and calls walTryBeginRead(useWal=1) to move off READ_LOCK(0).")
        impl.symbol("walRestartHdr", file = "src/wal.c", purpose = "Resets mxFrame=0, increments the checkpoint sequence, generates fresh salts, and writes the restarted header.")
    ]
    verified_by = [impl.file("test/walrestart.test"), impl.file("test/wal2.test")]
}

ext.StorageOp(ref.component("wal"), "append_frames") {
    title = "WAL append frames"
    statement = "Writes dirty pages as WAL frames; for a commit, marks the last frame with the new database size, pads/syncs per synchronous, then appends hash entries and publishes the new wal-index header."
    lock = "wal_write"
    durability = "synced"
    sync_points = ["WAL fsync covering the commit frame (padded to a sector boundary unless POWERSAFE_OVERWRITE) when synchronous=FULL/EXTRA", "wal-index header publication strictly after the frames (and sync) are written"]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["FULL", "EXTRA"] }]
    calls = [ref.component("wal").operation("restart_log"), ref.component("vfs").operation("file_io"), ref.component("vfs").operation("sync"), ref.component("vfs").operation("shm_barrier")]
    writes = [ref.component("wal").state("wal_file"), ref.component("wal").state("wal_index")]
    pre = ["Connection holds WAL_WRITE_LOCK (begin_write succeeded).", "Pages are passed in page-number order with PGHDR flags intact."]
    post = [
        "Commit frames are visible to readers that start after the header publish; existing readers keep their snapshot.",
        "Under synchronous=NORMAL the commit is atomic and consistent but NOT durable until the next checkpoint syncs the WAL.",
    ]
    errors = {
        SQLITE_IOERR = "Frame write or sync failed; mxFrame is not advanced, so the partial frames are invisible and later overwritten."
        SQLITE_FULL = "Disk full; transaction rolls back via wal::undo."
    }
    preserves = [ref.invariant("wal_commit_frame_is_atomic_boundary"), ref.invariant("wal_commit_durable"), ref.invariant("wal_normal_consistent_not_durable")]
}

impl.Bind(ref.component("wal").operation("append_frames")) {
    code = [
        impl.symbol("sqlite3WalFrames", file = "src/wal.c", purpose = "Public entry point appending dirty pages as WAL frames and publishing commits.")
        impl.symbol("walFrames", file = "src/wal.c", purpose = "Restarts log if eligible, writes header on frame 1, syncs commit frames when WAL_SYNC_FLAGS is set (FULL/EXTRA), and publishes walIndexWriteHdr only after hash entries.")
        impl.symbol("walWriteOneFrame", file = "src/wal.c", purpose = "Encodes and writes one frame header plus page image to the WAL file.")
        impl.symbol("walWriteToLog", file = "src/wal.c", purpose = "Low-level WAL write helper appending encoded bytes at a file offset.")
        impl.symbol("walRewriteChecksums", file = "src/wal.c", purpose = "Recomputes chained checksums from iReCksum when a frame already written by this transaction is overwritten in place.")
    ]
    verified_by = [impl.file("test/walcrash3.test"), impl.file("test/wal.test"), impl.file("test/walhook.test")]
}

ext.StorageOp(ref.component("wal"), "undo") {
    title = "WAL undo"
    statement = "Rolls back uncommitted frames by resetting the private header to the last committed mxFrame and invoking the pager's undo callback for each page touched."
    lock = "wal_write"
    durability = "none"
    writes = [ref.component("wal").state("connection_snapshot")]
    reads = [ref.component("wal").state("wal_index")]
    pre = ["Connection holds WAL_WRITE_LOCK."]
    post = ["Frames past the committed mxFrame are logically discarded and will be overwritten; the hash tables are trimmed (walCleanupHash)."]
    errors = { SQLITE_IOERR = "Undo callback could not reload a page; pager enters ERROR." }
}

impl.Bind(ref.component("wal").operation("undo")) {
    code = [impl.symbol("sqlite3WalUndo", file = "src/wal.c"), impl.symbol("sqlite3WalSavepointUndo", file = "src/wal.c"), impl.symbol("walCleanupHash", file = "src/wal.c")]
    verified_by = [impl.file("test/wal.test"), impl.file("test/savepoint.test")]
}

ext.StorageOp(ref.component("wal"), "checkpoint") {
    title = "WAL checkpoint"
    statement = "Copies WAL frames up to the smallest reader mark (mxSafeFrame) into the database file, syncing the WAL before and the database after, then advances nBackfill."
    lock = "wal_checkpoint"
    durability = "synced"
    sync_points = ["WAL fsync before the first page is copied (CKPT_SYNC_FLAGS)", "database fsync after the final page when the whole WAL was backfilled", "nBackfill advanced only after the database sync succeeds"]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("vfs").operation("shm_lock"), ref.component("vfs").operation("sync"), ref.component("vfs").operation("file_io")]
    reads = [ref.component("wal").state("wal_file"), ref.component("wal").state("wal_index")]
    writes = [ref.component("wal").state("checkpoint_info"), ref.component("wal").state("wal_file"), ref.component("pager").state("database_file")]
    pre = ["Caller is not inside a write transaction on this connection.", "Busy handler supplied only for FULL/RESTART/TRUNCATE (PASSIVE asserts xBusy==0)."]
    post = [
        "Database file contains every frame <= nBackfill and is synced before nBackfill moves.",
        "pnLog/pnCkpt report WAL size and frames checkpointed; partial progress is retained on BUSY.",
    ]
    errors = {
        SQLITE_BUSY = "Another checkpointer holds CKPT_LOCK, or FULL/RESTART/TRUNCATE could not obtain the writer lock or drain readers; frames copied so far stay copied."
        SQLITE_IOERR = "Write or sync failed; nBackfill not advanced, so the work is redone by the next checkpoint."
    }
    preserves = [ref.invariant("checkpoint_respects_reader_marks"), ref.invariant("wal_normal_consistent_not_durable")]
}

impl.Bind(ref.component("wal").operation("checkpoint")) {
    code = [
        impl.symbol("sqlite3WalCheckpoint", file = "src/wal.c", purpose = "Takes CKPT_LOCK (and WRITE_LOCK for FULL/RESTART/TRUNCATE), runs walCheckpoint, drains read slots 1..N-1 for RESTART/TRUNCATE, and truncates/resets on TRUNCATE.")
        impl.symbol("walCheckpoint", file = "src/wal.c", purpose = "Computes mxSafeFrame, takes READ_LOCK(0) exclusively, verifies salts, sets nBackfillAttempted, fsyncs WAL, backfills pages in order, truncates and fsyncs db, and advances nBackfill.")
        impl.symbol("walBusyLock", file = "src/wal.c", purpose = "Retries exclusive shm lock acquisition via the busy handler for FULL/RESTART/TRUNCATE checkpoints.")
        impl.symbol("walIteratorInit", file = "src/wal.c", purpose = "Builds a page-ordered iterator over unique WAL frames so backfill writes database pages sequentially.")
    ]
    verified_by = [impl.file("test/wal5.test"), impl.file("test/e_walckpt.test"), impl.file("test/walckptnoop.test")]
}

ext.StorageOp(ref.component("wal"), "close_wal") {
    title = "Close WAL"
    statement = "On last close, takes an EXCLUSIVE database lock, runs a final checkpoint, and deletes (or truncates per journal_size_limit / PERSIST_WAL) the WAL and unmaps the shm."
    lock = "exclusive"
    durability = "synced"
    sync_points = ["final checkpoint's WAL and database fsyncs before the -wal file is deleted"]
    when = [ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("wal").operation("checkpoint"), ref.component("vfs").operation("lock"), ref.component("vfs").operation("delete_file")]
    writes = [ref.component("wal").state("wal_file")]
    pre = ["No read or write transaction is open on this connection."]
    post = ["If another connection still has the database open, the WAL is left intact (lock not obtainable) — never deleted under a reader."]
    errors = { SQLITE_BUSY = "Other connections exist; close proceeds without checkpoint or delete." }
    preserves = [ref.invariant("wal_restart_only_when_unused")]
}

impl.Bind(ref.component("wal").operation("close_wal")) {
    code = [
        impl.symbol("sqlite3WalClose", file = "src/wal.c")
        impl.symbol("walIndexClose", file = "src/wal.c")
        impl.symbol("walLimitSize", file = "src/wal.c", purpose = "Shrinks the WAL file to journal_size_limit when configured.")
    ]
    verified_by = [impl.file("test/walpersist.test"), impl.file("test/wal.test")]
}

ael.Operation(ref.component("wal"), "snapshot") {
    title = "sqlite3_snapshot APIs"
    statement = "Captures or reopens a historical read snapshot (sqlite3_snapshot_get/open) identified by the wal-index header, valid only while the frames it needs have not been checkpointed over and restarted."
    reads = [ref.component("wal").state("wal_index"), ref.component("wal").state("checkpoint_info")]
    writes = [ref.component("wal").state("connection_snapshot")]
    errors = { SQLITE_ERROR_SNAPSHOT = "Requested snapshot's frames were overwritten by a WAL restart; it can no longer be opened." }
}

impl.Bind(ref.component("wal").operation("snapshot")) {
    code = [impl.symbol("sqlite3WalSnapshotGet", file = "src/wal.c"), impl.symbol("sqlite3WalSnapshotOpen", file = "src/wal.c"), impl.symbol("sqlite3WalSnapshotCheck", file = "src/wal.c"), impl.symbol("sqlite3WalSnapshotRecover", file = "src/wal.c")]
    verified_by = [impl.file("test/snapshot.test"), impl.file("test/snapshot2.test")]
}

# --- Invariants --------------------------------------------------------------

ael.Invariant("wal_snapshot_isolation") {
    title = "WAL snapshot isolation"
    category = "consistency"
    statement = "A WAL reader sees exactly the commits whose frames are <= the mxFrame it captured at read start, and no later commit, until it ends the read transaction."
    scope = [ref.component("wal"), ref.component("wal").state("connection_snapshot")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }]
    assumes = [ref.assumption("shm_is_coherent_across_processes")]
}

impl.Bind(ref.invariant("wal_snapshot_isolation")) {
    verified_by = [impl.file("test/wal3.test"), impl.file("test/walthread.test"), impl.file("test/snapshot.test")]
}

ael.Invariant("checkpoint_respects_reader_marks") {
    title = "Checkpoint respects reader marks"
    category = "safety"
    statement = "A checkpoint never copies a frame beyond the smallest aReadMark held by a live reader, so no reader's database-file pages are overwritten with newer content."
    description = "Checkpoints bound mxSafeFrame by the lowest read-mark slot they cannot exclusively lock; slot 0 readers are excluded by holding READ_LOCK(0) exclusively during backfill."
    scope = [ref.component("wal").operation("checkpoint"), ref.component("wal").state("checkpoint_info")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }]
    assumes = [ref.assumption("shm_is_coherent_across_processes")]
}

impl.Bind(ref.invariant("checkpoint_respects_reader_marks")) {
    verified_by = [impl.file("test/wal5.test"), impl.file("test/walthread.test")]
}

ael.Invariant("wal_restart_only_when_unused") {
    title = "WAL restart only when unused"
    category = "safety"
    statement = "The WAL is rewound to frame 1 or truncated only after every frame is backfilled and no reader holds read-lock slots 1..N-1."
    scope = [ref.component("wal").operation("restart_log"), ref.component("wal").operation("checkpoint"), ref.component("wal").operation("close_wal")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }]
}

impl.Bind(ref.invariant("wal_restart_only_when_unused")) {
    verified_by = [impl.file("test/walrestart.test"), impl.file("test/wal5.test")]
}

ael.Invariant("stale_snapshot_cannot_write") {
    title = "Stale snapshot cannot write"
    category = "consistency"
    statement = "A connection may upgrade a WAL read transaction to a write transaction only if no commit happened since its snapshot; otherwise it gets SQLITE_BUSY_SNAPSHOT."
    description = "This is what makes WAL transactions serializable: no write is ever based on a stale read. Retrying the busy handler cannot help; the application must restart the transaction."
    scope = [ref.component("wal").operation("begin_write")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }]
}

impl.Bind(ref.invariant("stale_snapshot_cannot_write")) {
    verified_by = [impl.file("test/wal6.test"), impl.file("test/walprotocol2.test")]
}

ael.Invariant("wal_commit_frame_is_atomic_boundary") {
    title = "WAL commit frame is atomic"
    category = "safety"
    statement = "Readers and recovery treat as committed only frames up to the last frame with a non-zero commit size whose salts match and whose cumulative checksum chains."
    scope = [ref.component("wal"), ref.interface("wal_file_format")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }]
}

impl.Bind(ref.invariant("wal_commit_frame_is_atomic_boundary")) {
    verified_by = [impl.file("test/walcrash.test"), impl.file("test/walcksum.test"), impl.file("test/walcrash4.test")]
}

ael.Invariant("wal_commit_durable") {
    title = "WAL commit durability"
    category = "consistency"
    statement = "Under journal_mode=WAL with synchronous=FULL or EXTRA, a COMMIT that returned SQLITE_OK survives power loss because the commit frame is fsynced before the header is published."
    scope = [ref.component("wal").operation("append_frames")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["FULL", "EXTRA"] }]
    assumes = [ref.assumption("fsync_is_a_write_barrier")]
}

impl.Bind(ref.invariant("wal_commit_durable")) {
    verified_by = [impl.file("test/walcrash3.test"), impl.file("test/walcrash.test")]
}

ael.Invariant("wal_normal_consistent_not_durable") {
    title = "WAL NORMAL: consistent, not durable"
    category = "consistency"
    statement = "Under journal_mode=WAL with synchronous=NORMAL, power loss may discard the most recent commits but never corrupts the database, because the WAL is fsynced before any checkpoint writes the database file."
    scope = [ref.component("wal").operation("checkpoint"), ref.component("wal").operation("append_frames")]
    when = [ael.ConfigGate { config = ref.component("pager").config("journal_mode"), any_of = ["WAL"] }, ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL"] }]
    assumes = [ref.assumption("fsync_is_a_write_barrier")]
}

impl.Bind(ref.invariant("wal_normal_consistent_not_durable")) {
    verified_by = [impl.file("test/walcrash.test"), impl.file("test/walcrash2.test")]
}

ael.Invariant("single_writer") {
    title = "Single writer"
    category = "safety"
    statement = "At most one connection across all processes holds a write transaction on a database: RESERVED (rollback) or WAL_WRITE_LOCK (WAL)."
    scope = [ref.component("wal"), ref.component("pager"), ref.component("vfs")]
    assumes = [ref.assumption("advisory_locks_are_honored")]
}

impl.Bind(ref.invariant("single_writer")) {
    verified_by = [impl.file("test/lock.test"), impl.file("test/wal.test"), impl.file("test/lock5.test")]
}

# --- Decisions / tradeoffs ---------------------------------------------------

ael.Decision("wal_index_in_shared_memory") {
    title = "WAL index in shared memory"
    statement = "Coordinate WAL readers, writers, and checkpointers through a memory-mapped -shm file with per-slot byte-range locks instead of a server or lock file."
    rationale = "Readers find the newest frame for a page with an in-memory hash probe and agree on snapshots without syscalls on the hot path, while staying serverless."
    governs = [ref.component("wal")]
    rejected_alternatives = {
        scan_wal_per_read = "Searching the WAL file on every page read is O(WAL size) I/O per lookup."
        coordinator_process = "A lock/index server violates the zero-configuration, serverless requirement."
        database_file_locks_only = "The five-level file lock ladder cannot express multiple readers pinning different snapshots."
    }
    assumes = [ref.assumption("shm_is_coherent_across_processes")]
}

ael.Decision("salted_cumulative_checksums") {
    title = "Salted cumulative checksums"
    statement = "Every WAL frame carries the header salts and a checksum chained over all previous frames."
    rationale = "A restarted WAL reuses the file without truncation; salts reject leftover frames from the previous generation and the chained checksum rejects torn or reordered writes during recovery."
    governs = [ref.interface("wal_file_format")]
    rejected_alternatives = {
        per_frame_crc_only = "Would accept a valid-looking stale frame left from before a restart, resurrecting old data."
        truncate_on_restart = "Truncating and regrowing the file on every restart costs metadata syncs that the reuse design avoids."
    }
}

ael.Decision("busy_snapshot_instead_of_merge") {
    title = "SQLITE_BUSY_SNAPSHOT instead of merge"
    statement = "A read transaction that is overtaken by another commit cannot become a writer; it fails with SQLITE_BUSY_SNAPSHOT rather than rebasing."
    rationale = "Keeps WAL transactions serializable with a single writer and no row-level conflict detection."
    governs = [ref.component("wal")]
    rejected_alternatives = {
        optimistic_rebase = "Re-running reads against the new snapshot would require tracking read sets across the b-tree."
        block_writers_during_reads = "Rollback-mode behavior; defeats the purpose of WAL concurrency."
    }
}

ael.Tradeoff("wal_vs_rollback_journal") {
    title = "WAL vs rollback journal"
    statement = "WAL lets readers proceed during a write and makes commits a sequential append, at the cost of shared memory, same-host-only access, and periodic checkpoints."
    rationale = "Rollback mode stays the default for maximum compatibility (network filesystems, single-file state); WAL is opt-in where concurrency matters."
    via = [ref.component("pager").config("journal_mode")]
    sides = [
        ael.TradeoffSide { item = ref.requirement("concurrent_readers_with_writer"), direction = "improves", explanation = "Readers never block on the writer and vice versa." }
        ael.TradeoffSide { item = ref.requirement("embedded_throughput"), direction = "improves", explanation = "One sequential append and at most one fsync per commit." }
        ael.TradeoffSide { item = ref.constraint("single_file_database"), direction = "degrades", explanation = "Database state is split across db, -wal and -shm until checkpoint." }
    ]
    assumes = [ref.assumption("shm_is_coherent_across_processes")]
}

ael.Tradeoff("autocheckpoint_interval") {
    title = "WAL autocheckpoint interval"
    statement = "A larger wal_autocheckpoint threshold amortizes checkpoint cost but lengthens WAL lookups and recovery and grows the file."
    rationale = "The 1000-page default bounds the WAL to a few MiB while keeping checkpoints infrequent."
    via = [ref.component("c_api").config("wal_autocheckpoint")]
    sides = [
        ael.TradeoffSide { item = ref.requirement("embedded_throughput"), direction = "improves", explanation = "Fewer checkpoints and fsyncs per committed frame." }
        ael.TradeoffSide { item = ref.requirement("crash_recovery"), direction = "degrades", explanation = "walIndexRecover must scan more frames after a crash." }
    ]
}
