"""B-tree layer: the database file format, table/index b-trees, cursors, page allocation, auto-vacuum, shared cache,
plus the btree-level utilities that legitimately see BtShared internals (online backup, unlock-notify, VACUUM).
"""
import ael
import ael.impl
import ael.ref
import ext

# --- Format --------------------------------------------------------------------

ext.FileFormat("database_file_format") {
    title = "SQLite file format"
    min_reader_version = "3.0.0"
    magic = "\"SQLite format 3\\000\" (16 bytes at offset 0); header byte 18 = write version, byte 19 = read version (1 legacy, 2 WAL)"
    integrity = "No page checksums: lockBtree validates the 100-byte header (magic, page size power of two 512..65536, payload fractions 64/32/32, versions); btreeInitPage validates every page header, cell pointer, and free-block chain on load; PRAGMA integrity_check verifies the whole structure."
    compatibility = "Read version > 2 makes the file unreadable and write version > 2 makes it read-only to this library; schema format number (meta 4, values 1..4) gates descending indexes and boolean encoding; newer features must be invisible to older readers or raise these numbers."
    statement = "The main database file: fixed-size pages holding table b+trees (64-bit rowid keys, data in leaves), index b-trees (record keys), overflow chains, freelist trunk/leaf pages, and optional pointer-map pages."
    description = "Page 1 carries the 100-byte header (page size, change counter, freelist head and count, schema cookie, schema format, default cache size, largest root page for auto-vacuum, text encoding, user_version, incremental-vacuum flag, application_id, version-valid-for, SQLITE_VERSION_NUMBER). The page containing PENDING_BYTE is never used."
    preserves = [ref.invariant("page_accounting_consistent"), ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.interface("database_file_format")) {
    code = [impl.symbol("lockBtree", file = "src/btree.c"), impl.symbol("newDatabase", file = "src/btree.c"), impl.symbol("btreeInitPage", file = "src/btree.c")]
}

# --- Components ----------------------------------------------------------------

ael.Component("btree") {
    title = "B-Tree"
    parent = ref.component("sqlite_core")
    runtime = "caller thread holding the connection mutex and, for shared cache, the BtShared mutex (sqlite3BtreeEnter)"
    statement = "Implements tables and indexes as b-trees over pager pages, with cursors, insertion/deletion with sibling rebalancing, overflow chains, free-page management, auto-vacuum, and shared-cache table locks."
    implements = [ref.interface("database_file_format")]
    uses = [
        ael.Use(ref.component("pager")) { purpose = "Page fetch/write, transaction begin/commit/rollback, savepoints, and WAL enablement when header byte 19 == 2." }
        ael.Use(ref.component("mutex")) { purpose = "BtShared mutex and the shared-cache list mutex." }
        ael.Use(ref.component("memory")) { purpose = "Cursor and cell-assembly buffers." }
        ael.Use(ref.component("util")) { purpose = "Varint decoding of cell headers." }
        ael.Use(ref.component("btree_internals")) { purpose = "Own internal layout definitions." }
    ]
    forbids = [
        ael.Forbid(ref.component("posix_os")) { reason = "I/O goes through the pager and VFS." }
        ael.Forbid(ref.component("win32")) { reason = "I/O goes through the pager and VFS." }
        ael.Forbid(ref.component("wal")) { reason = "Journal mode is a pager detail; the b-tree sees the same page API in WAL and rollback mode." }
        ael.Forbid(ref.component("vdbe_internals")) { reason = "Records are opaque payloads to the b-tree; record comparison comes in via KeyInfo/UnpackedRecord callbacks declared in sqliteInt.h." }
    ]
    satisfies = [ref.requirement("acid_transactions"), ref.requirement("untrusted_input_safety")]
    preserves = [
        ref.invariant("page_accounting_consistent")
        ref.invariant("cursors_saved_before_modification")
        ref.invariant("corrupt_input_is_contained")
        ref.invariant("shared_cache_table_locks")
        ref.invariant("oom_never_corrupts")
    ]
}

impl.Bind(ref.component("btree")) {
    owns = [
        impl.glob("src/btree.c", purpose = "B-tree engine: cursors, rebalancing, overflow chains, freelist, auto-vacuum, and shared-cache table locks.")
        impl.glob("src/btree.h", purpose = "Public-to-core B-tree API; the only b-tree header the VDBE and SQL compiler may include.")
        impl.glob("src/btmutex.c", purpose = "Deadlock-free BtShared mutex acquisition ordering across attached databases.")
    ]
    code = [impl.symbol("sqlite3BtreeOpen", file = "src/btree.c")]
}

ael.Component("btree_internals") {
    title = "B-Tree internals"
    parent = ref.component("btree")
    statement = "btreeInt.h: BtShared, Btree, MemPage, BtCursor, BtLock layouts and on-disk header offsets — the private surface that only b-tree-level modules may include."
}

impl.Bind(ref.component("btree_internals")) {
    owns = [impl.glob("src/btreeInt.h", purpose = "Private B-tree layouts visible only to btree.c, btmutex.c, backup.c, and notify.c; isolated so VDBE, compiler, pager, and WAL forbid it.")]
    code = [
        impl.symbol("Btree", file = "src/btreeInt.h", purpose = "One handle per (connection, attached database) referencing a BtShared.")
        impl.symbol("BtShared", file = "src/btreeInt.h", purpose = "One instance per open database file per process when shared cache is enabled, otherwise 1:1 with Btree.")
        impl.symbol("MemPage", file = "src/btreeInt.h", purpose = "Per-page B-tree metadata stored in the page cache's extra area.")
        impl.symbol("BtCursor", file = "src/btreeInt.h", purpose = "Cursor state and page stack for table or index traversal.")
    ]
}

ael.Component("backup") {
    title = "Backup"
    parent = ref.component("btree")
    runtime = "caller thread; source and destination btree mutexes entered together"
    statement = "Online backup API (sqlite3_backup_*): copies a database page-by-page into another, restarting when another connection modifies the source and mirroring same-process writes incrementally."
    uses = [ael.Use(ref.component("btree")) { purpose = "Read transactions on the source, write transaction on the destination." }, ael.Use(ref.component("pager")) { purpose = "Direct page copy and destination truncation." }, ael.Use(ref.component("btree_internals")) { purpose = "BtShared.pBackup list for incremental update notification." }]
    forbids = [ael.Forbid(ref.component("wal")) { reason = "Backup reads pages through the pager, which hides WAL." }]
}

impl.Bind(ref.component("backup")) {
    owns = [impl.glob("src/backup.c")]
    code = [impl.symbol("sqlite3_backup_init", file = "src/backup.c")]
}

ael.Component("unlock_notify") {
    title = "Unlock notify"
    parent = ref.component("btree")
    runtime = "caller thread; global blocked-connection list guarded by SQLITE_MUTEX_STATIC_MAIN"
    statement = "sqlite3_unlock_notify: records which connection blocks which under shared-cache locking and fires callbacks when the blocker's transaction ends, detecting deadlock."
    uses = [ael.Use(ref.component("btree_internals")) { purpose = "Inspects shared-cache lock owners." }]
}

impl.Bind(ref.component("unlock_notify")) {
    owns = [impl.glob("src/notify.c")]
    code = [impl.symbol("sqlite3_unlock_notify", file = "src/notify.c"), impl.symbol("sqlite3ConnectionBlocked", file = "src/notify.c"), impl.symbol("sqlite3ConnectionUnlocked", file = "src/notify.c")]
}

ael.Component("vacuum") {
    title = "VACUUM"
    parent = ref.component("sqlite_core")
    runtime = "caller thread inside a VDBE OP_Vacuum"
    statement = "VACUUM and VACUUM INTO: rebuilds the database into a fresh temporary (or target) database by running SQL, then copies it back page-for-page."
    uses = [
        ael.Use(ref.component("btree")) { purpose = "Meta-value transfer and b-tree access to the temporary database." }
        ael.Use(ref.component("backup")) { purpose = "sqlite3BtreeCopyFile (backup.c) copies the rebuilt database back page-for-page." }
        ael.Use(ref.component("c_api")) { purpose = "Runs CREATE/INSERT...SELECT through sqlite3_exec-like execSql." }
    ]
}

impl.Bind(ref.component("vacuum")) {
    owns = [impl.glob("src/vacuum.c")]
    code = [impl.symbol("sqlite3RunVacuum", file = "src/vacuum.c"), impl.symbol("execSql", file = "src/vacuum.c")]
}

# --- Pragmas -------------------------------------------------------------------

ext.Pragma(ref.component("btree"), "auto_vacuum") {
    title = "PRAGMA auto_vacuum"
    pragma_scope = "database"
    persisted_in_header = True
    set_at = "dynamic"
    values = ["NONE", "FULL", "INCREMENTAL"]
    default = "NONE"
    statement = "Whether the file keeps pointer-map pages so freed pages can be moved to the end and truncated at commit (FULL) or on PRAGMA incremental_vacuum (INCREMENTAL)."
    description = "Switching between NONE and FULL/INCREMENTAL is only possible before the first table is created or by running VACUUM, because ptrmap pages must exist for every page."
}

impl.Bind(ref.component("btree").config("auto_vacuum")) {
    code = [impl.symbol("sqlite3BtreeSetAutoVacuum", file = "src/btree.c"), impl.symbol("sqlite3BtreeGetAutoVacuum", file = "src/btree.c")]
    verified_by = [impl.file("test/autovacuum.test"), impl.file("test/incrvacuum.test")]
}

ext.Pragma(ref.component("btree"), "page_size") {
    title = "PRAGMA page_size"
    pragma_scope = "database"
    persisted_in_header = True
    set_at = "dynamic"
    values = ["512", "1024", "2048", "4096", "8192", "16384", "32768", "65536"]
    default = "4096"
    statement = "Database page size; fixed once the database is created (header offset 16), changeable later only by VACUUM and never while in WAL mode."
}

impl.Bind(ref.component("btree").config("page_size")) {
    code = [impl.symbol("sqlite3BtreeSetPageSize", file = "src/btree.c")]
    verified_by = [impl.file("test/pagesize.test")]
}

ext.Pragma(ref.component("btree"), "secure_delete") {
    title = "PRAGMA secure_delete"
    pragma_scope = "database"
    set_at = "dynamic"
    values = ["OFF", "ON", "FAST"]
    default = "OFF"
    statement = "Overwrites deleted content with zeros: ON zeroes freed cells and freelist pages, FAST zeroes only within b-tree pages (no extra I/O for freelist leaves)."
}

impl.Bind(ref.component("btree").config("secure_delete")) {
    code = [impl.symbol("sqlite3BtreeSecureDelete", file = "src/btree.c")]
    verified_by = [impl.file("test/securedel.test"), impl.file("test/securedel2.test")]
}

ext.Pragma(ref.component("btree"), "shared_cache") {
    title = "PRAGMA shared_cache"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["off", "on"]
    default = "off"
    statement = "SQLITE_OPEN_SHAREDCACHE / sqlite3_enable_shared_cache: connections in one process to the same file share one BtShared page cache and use table-level locks instead of file locks between themselves."
    description = "Discouraged by upstream; compiled out with SQLITE_OMIT_SHARED_CACHE. PRAGMA read_uncommitted lets a shared-cache reader skip table READ locks."
}

impl.Bind(ref.component("btree").config("shared_cache")) {
    code = [impl.symbol("sqlite3_enable_shared_cache", file = "src/btree.c")]
    verified_by = [impl.file("test/shared.test"), impl.file("test/sharedlock.test")]
}

ext.Pragma(ref.component("btree"), "cell_size_check") {
    title = "PRAGMA cell_size_check"
    pragma_scope = "connection"
    set_at = "dynamic"
    values = ["OFF", "ON"]
    default = "OFF"
    statement = "Performs full cell-boundary validation whenever a page is loaded, catching more corruption earlier at some CPU cost."
}

impl.Bind(ref.component("btree").config("cell_size_check")) {
    code = [impl.symbol("btreeComputeFreeSpace", file = "src/btree.c")]
    verified_by = [impl.file("test/corruptC.test")]
}

# --- State ---------------------------------------------------------------------

ael.State(ref.component("btree"), "btree_txn") {
    title = "B-Tree transaction state"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    phases = ["NONE", "READ", "WRITE"]
    transitions = [
        ael.Transition { from = "NONE", to = "READ", via = [ref.component("btree").operation("begin_trans")], condition = "pager shared lock obtained and page 1 validated (lockBtree)" }
        ael.Transition { from = "NONE", to = "WRITE", via = [ref.component("btree").operation("begin_trans")], condition = "wrflag set: shared lock, then pager write lock; no other writer on the BtShared" }
        ael.Transition { from = "READ", to = "WRITE", via = [ref.component("btree").operation("begin_trans")], condition = "upgrade allowed only if no other Btree on the BtShared is writing (else SQLITE_LOCKED) and pager begin succeeds" }
        ael.Transition { from = "WRITE", to = "READ", via = [ref.component("btree").operation("commit")], condition = "commit phase two with active read cursors keeps a read transaction" }
        ael.Transition { from = "WRITE", to = "NONE", via = [ref.component("btree").operation("commit"), ref.component("btree").operation("rollback")], condition = "transaction ends and no statements still read" }
        ael.Transition { from = "READ", to = "NONE", via = [ref.component("btree").operation("commit")], condition = "read transaction ends" }
    ]
    statement = "Btree.inTrans and BtShared.inTransaction: TRANS_NONE / TRANS_READ / TRANS_WRITE, the b-tree view of the pager transaction."
    description = "Under shared cache at most one Btree may be in WRITE per BtShared (BTS_PENDING blocks new readers while a writer waits); this is the in-process analogue of RESERVED/PENDING."
    preserves = [ref.invariant("single_writer"), ref.invariant("shared_cache_table_locks")]
}

ael.State(ref.component("btree"), "cursor_position") {
    title = "B-Tree cursor state"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["INVALID", "VALID", "SKIPNEXT", "REQUIRESEEK", "FAULT"]
    transitions = [
        ael.Transition { from = "INVALID", to = "VALID", via = [ref.component("btree").operation("seek")], condition = "moveto/first/last landed on an entry" }
        ael.Transition { from = "VALID", to = "INVALID", via = [ref.component("btree").operation("seek")], condition = "ran off the end or empty table" }
        ael.Transition { from = "VALID", to = "REQUIRESEEK", via = [ref.component("btree").operation("save_cursors")], condition = "another cursor is about to modify the same b-tree: key saved, pages released" }
        ael.Transition { from = "REQUIRESEEK", to = "VALID", via = [ref.component("btree").operation("seek")], condition = "btreeRestoreCursorPosition re-seeks the saved key" }
        ael.Transition { from = "REQUIRESEEK", to = "SKIPNEXT", via = [ref.component("btree").operation("seek")], condition = "saved key was deleted; the next Next/Prev is skipped or adjusted by skipNext" }
        ael.Transition { from = "SKIPNEXT", to = "VALID", via = [ref.component("btree").operation("seek")], condition = "next step consumes skipNext" }
        ael.Transition { from = "VALID", to = "FAULT", via = [ref.component("btree").operation("rollback")], condition = "transaction rolled back underneath the cursor (sqlite3BtreeTripAllCursors) or OOM while saving" }
    ]
    statement = "BtCursor.eState: whether a cursor points at a live entry, must re-seek a saved key, must skip one step after a delete, or is permanently faulted."
    description = "FAULT is terminal: every later call returns the stored skipNext error code until the cursor is closed."
    preserves = [ref.invariant("cursors_saved_before_modification")]
}

ael.State(ref.component("btree"), "freelist") {
    title = "Database freelist"
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Free pages as a linked list of trunk pages each listing leaf page numbers; head and count in header offsets 32 and 36."
    preserves = [ref.invariant("page_accounting_consistent")]
}

ael.State(ref.component("btree"), "ptrmap") {
    title = "Pointer map pages"
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    derived_from = ref.component("btree").state("freelist")
    statement = "Pointer-map pages (auto_vacuum only): for every page, its type (root, free, overflow1, overflow2, btree) and parent page, allowing any page to be relocated."
    preserves = [ref.invariant("autovacuum_ptrmap_consistent")]
}

ael.State(ref.component("btree"), "shared_cache_locks") {
    title = "Shared-cache table locks"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    statement = "BtShared.pLock list of BtLock (connection, table root, READ_LOCK/WRITE_LOCK) entries plus BTS_EXCLUSIVE/BTS_PENDING flags governing table-level concurrency inside one process."
    preserves = [ref.invariant("shared_cache_table_locks")]
}

# --- Operations ----------------------------------------------------------------

ael.Operation(ref.component("btree"), "open") {
    title = "Open B-Tree"
    statement = "Opens a Btree for a connection, reusing an existing BtShared for the same file when shared cache is enabled, and opens the pager."
    calls = [ref.component("pager").operation("open")]
    effects = ["allocates", "io"]
    errors = {
        SQLITE_CANTOPEN = "Pager could not open the file."
        SQLITE_CONSTRAINT = "Shared cache: same connection already attached this file."
    }
}

impl.Bind(ref.component("btree").operation("open")) {
    code = [impl.symbol("sqlite3BtreeOpen", file = "src/btree.c"), impl.symbol("sqlite3BtreeClose", file = "src/btree.c")]
    verified_by = [impl.file("test/btree01.test"), impl.file("test/shared.test")]
}

ext.StorageOp(ref.component("btree"), "begin_trans") {
    title = "Begin B-Tree transaction"
    statement = "Starts a read or write transaction: obtains the pager shared lock, validates page 1 (lockBtree), opens the WAL if read version is 2, and for writers begins a pager write transaction, invoking the busy handler on SQLITE_BUSY."
    lock = "shared"
    durability = "none"
    calls = [ref.component("pager").operation("begin_read"), ref.component("pager").operation("begin_write"), ref.component("pager").operation("get_page"), ref.component("pager").operation("set_journal_mode")]
    writes = [ref.component("btree").state("btree_txn")]
    reads = [ref.component("btree").state("shared_cache_locks")]
    pre = ["Connection mutex held; for wrflag=2 (BEGIN EXCLUSIVE) the pager is asked for EXCLUSIVE immediately."]
    post = ["Page 1 is loaded and the header validated; usable page size and auto-vacuum flags are cached in BtShared."]
    errors = {
        SQLITE_BUSY = "File lock unavailable after the busy handler gave up."
        SQLITE_BUSY_SNAPSHOT = "WAL: write upgrade from a stale snapshot."
        SQLITE_LOCKED_SHAREDCACHE = "Shared cache: another connection on the same BtShared holds the write transaction or BTS_EXCLUSIVE."
        SQLITE_NOTADB = "Magic header mismatch or page size invalid."
        SQLITE_READONLY = "Write requested on a read-only file or write version > 2."
        SQLITE_CORRUPT = "Header fields inconsistent with file size."
    }
    preserves = [ref.invariant("corrupt_input_is_contained"), ref.invariant("single_writer")]
}

impl.Bind(ref.component("btree").operation("begin_trans")) {
    code = [impl.symbol("sqlite3BtreeBeginTrans", file = "src/btree.c"), impl.symbol("lockBtree", file = "src/btree.c"), impl.symbol("btreeInvokeBusyHandler", file = "src/btree.c")]
    verified_by = [impl.file("test/btree01.test"), impl.file("test/busy.test"), impl.file("test/corrupt.test")]
}

ael.Operation(ref.component("btree"), "cursor_open") {
    title = "Open B-Tree cursor"
    statement = "Opens a cursor on a table or index root page, taking a shared-cache table lock first and refusing write cursors on read-only transactions."
    reads = [ref.component("btree").state("shared_cache_locks")]
    writes = [ref.component("btree").state("cursor_position")]
    pre = ["A read (or, for wrFlag, write) transaction is open on this Btree.", "Shared cache: sqlite3BtreeLockTable already obtained the table lock."]
    errors = {
        SQLITE_CORRUPT = "Root page number out of range or the root is page 1 of a non-schema table."
        SQLITE_READONLY = "Write cursor requested inside a read transaction."
    }
}

impl.Bind(ref.component("btree").operation("cursor_open")) {
    code = [impl.symbol("sqlite3BtreeCursor", file = "src/btree.c"), impl.symbol("sqlite3BtreeLockTable", file = "src/btree.c")]
    verified_by = [impl.file("test/btree01.test")]
}

ael.Operation(ref.component("btree"), "seek") {
    title = "Cursor seek"
    statement = "Positions a cursor by rowid (TableMoveto) or by record key (IndexMoveto) with binary search per page, or steps with Next/Previous, restoring saved cursors first."
    calls = [ref.component("pager").operation("get_page")]
    reads = [ref.component("btree").state("cursor_position")]
    writes = [ref.component("btree").state("cursor_position")]
    errors = {
        SQLITE_CORRUPT_PAGE = "Child page number invalid, cycle, depth over BTCURSOR_MAX_DEPTH, or cell offsets out of range."
        SQLITE_NOMEM = "Cursor could not save/restore its key."
    }
    preserves = [ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("btree").operation("seek")) {
    code = [
        impl.symbol("sqlite3BtreeTableMoveto", file = "src/btree.c")
        impl.symbol("sqlite3BtreeIndexMoveto", file = "src/btree.c")
        impl.symbol("sqlite3BtreeNext", file = "src/btree.c")
        impl.symbol("sqlite3BtreePrevious", file = "src/btree.c")
        impl.symbol("moveToChild", file = "src/btree.c", purpose = "Descends one level on the cursor page stack (iPage, apPage[]), reporting corruption if depth exceeds BTCURSOR_MAX_DEPTH to bound recursion on malicious files.")
        impl.symbol("moveToRoot", file = "src/btree.c", purpose = "Resets the cursor page stack to the b-tree root page.")
        impl.symbol("btreeRestoreCursorPosition", file = "src/btree.c")
    ]
    verified_by = [impl.file("test/btree02.test"), impl.file("test/corruptD.test")]
}

ael.Operation(ref.component("btree"), "read_payload") {
    title = "Read cell payload"
    statement = "Copies a cell's payload into the caller's buffer, following overflow chains (optionally via the overflow-page cache aOverflow) for large records."
    calls = [ref.component("pager").operation("get_page")]
    reads = [ref.component("btree").state("cursor_position")]
    errors = { SQLITE_CORRUPT = "Overflow chain shorter than payload size, or loops." }
    preserves = [ref.invariant("corrupt_input_is_contained")]
}

impl.Bind(ref.component("btree").operation("read_payload")) {
    code = [impl.symbol("accessPayload", file = "src/btree.c"), impl.symbol("getOverflowPage", file = "src/btree.c"), impl.symbol("sqlite3BtreePayload", file = "src/btree.c")]
    verified_by = [impl.file("test/bigrow.test"), impl.file("test/corrupt2.test")]
}

ael.Operation(ref.component("btree"), "save_cursors") {
    title = "Save cursor positions"
    statement = "Before a b-tree is modified, saves the key of every other cursor open on that b-tree and moves it to REQUIRESEEK so page rearrangement cannot leave it pointing at stale cells."
    reads = [ref.component("btree").state("cursor_position")]
    writes = [ref.component("btree").state("cursor_position")]
    effects = ["allocates"]
    errors = { SQLITE_NOMEM = "Key copy failed; the modification is refused before any page changes." }
    preserves = [ref.invariant("cursors_saved_before_modification")]
}

impl.Bind(ref.component("btree").operation("save_cursors")) {
    code = [impl.symbol("saveAllCursors", file = "src/btree.c"), impl.symbol("saveCursorPosition", file = "src/btree.c")]
    verified_by = [impl.file("test/btree02.test"), impl.file("test/delete4.test")]
}

ext.StorageOp(ref.component("btree"), "insert") {
    title = "B-Tree insert"
    statement = "Inserts or overwrites a cell at the cursor's position, building overflow chains for large payloads and calling balance() when the page overflows."
    lock = "reserved"
    durability = "cache"
    calls = [ref.component("btree").operation("save_cursors"), ref.component("btree").operation("balance"), ref.component("btree").operation("allocate_page"), ref.component("pager").operation("write_page")]
    writes = [ref.component("btree").state("cursor_position")]
    pre = ["Write transaction open; cursor opened with wrFlag and positioned (or seekResult supplied).", "Shared cache: WRITE_LOCK held on the table."]
    post = ["Every modified page has been journaled before modification; tree remains a valid b-tree."]
    errors = {
        SQLITE_FULL = "Database reached max_page_count or disk full during page allocation."
        SQLITE_CORRUPT = "Target page structure invalid."
        SQLITE_NOMEM = "Cell buffer allocation failed; transaction must roll back the statement."
    }
    preserves = [ref.invariant("page_accounting_consistent"), ref.invariant("journal_before_overwrite")]
}

impl.Bind(ref.component("btree").operation("insert")) {
    code = [
        impl.symbol("sqlite3BtreeInsert", file = "src/btree.c", purpose = "Makes the target page writable via sqlite3PagerWrite before mutation, inserts or overwrites the cell, and triggers balance on overflow.")
        impl.symbol("fillInCell", file = "src/btree.c")
        impl.symbol("insertCell", file = "src/btree.c")
        impl.symbol("btreeOverwriteCell", file = "src/btree.c", purpose = "Fast path replacing same-size cell content in place without rebalancing.")
    ]
    verified_by = [impl.file("test/btree01.test"), impl.file("test/bigrow.test")]
}

ext.StorageOp(ref.component("btree"), "delete") {
    title = "B-Tree delete"
    statement = "Removes the cell under the cursor, freeing its overflow chain; interior-node deletes pull up a leaf predecessor, then balance() repairs underfull pages."
    lock = "reserved"
    durability = "cache"
    calls = [ref.component("btree").operation("save_cursors"), ref.component("btree").operation("balance"), ref.component("btree").operation("free_page"), ref.component("pager").operation("write_page")]
    writes = [ref.component("btree").state("cursor_position")]
    pre = ["Cursor is VALID on the row to delete within a write transaction."]
    post = ["With BTREE_SAVEPOSITION the cursor is left SKIPNEXT/REQUIRESEEK so the VDBE loop can continue iterating."]
    errors = { SQLITE_CORRUPT = "Cell size or overflow chain invalid." }
    preserves = [ref.invariant("page_accounting_consistent")]
}

impl.Bind(ref.component("btree").operation("delete")) {
    code = [impl.symbol("sqlite3BtreeDelete", file = "src/btree.c"), impl.symbol("dropCell", file = "src/btree.c"), impl.symbol("clearCellOverflow", file = "src/btree.c")]
    verified_by = [impl.file("test/delete.test"), impl.file("test/delete4.test")]
}

ael.Operation(ref.component("btree"), "balance") {
    title = "B-Tree balance"
    statement = "Restores the b-tree after an insert or delete by redistributing cells among up to three siblings (balance_nonroot), deepening the root (balance_deeper), or appending a new rightmost leaf (balance_quick)."
    description = "All touched pages are journaled before modification; failure mid-balance relies on statement or transaction rollback rather than in-place repair."
    calls = [ref.component("btree").operation("allocate_page"), ref.component("btree").operation("free_page"), ref.component("pager").operation("write_page")]
    writes = [ref.component("btree").state("ptrmap")]
    effects = ["allocates"]
    errors = {
        SQLITE_CORRUPT = "Sibling or parent page inconsistent (detected, not repaired)."
        SQLITE_NOMEM = "Scratch space for the cell array could not be allocated."
    }
    preserves = [ref.invariant("page_accounting_consistent"), ref.invariant("autovacuum_ptrmap_consistent")]
}

impl.Bind(ref.component("btree").operation("balance")) {
    code = [
        impl.symbol("balance", file = "src/btree.c")
        impl.symbol("balance_nonroot", file = "src/btree.c", purpose = "Gathers cells from up to three siblings into a temporary array, computes new page boundaries, assigns ascending page numbers when possible, rewrites parent dividers, and updates ptrmaps.")
        impl.symbol("balance_deeper", file = "src/btree.c", purpose = "Deepens the b-tree by moving root cells into a newly allocated child page.")
        impl.symbol("balance_quick", file = "src/btree.c", purpose = "Fast path appending a new rightmost leaf to an intkey table.")
        impl.symbol("defragmentPage", file = "src/btree.c", purpose = "Compacts fragmented free blocks within a single b-tree page.")
    ]
    verified_by = [impl.file("test/btree02.test"), impl.file("test/corruptE.test")]
}

ael.Operation(ref.component("btree"), "allocate_page") {
    title = "Allocate B-Tree page"
    statement = "Takes a page from the freelist (preferring one near the hint) or extends the file, writing ptrmap entries in auto-vacuum databases."
    calls = [ref.component("pager").operation("write_page"), ref.component("pager").operation("get_page")]
    reads = [ref.component("btree").state("freelist")]
    writes = [ref.component("btree").state("freelist"), ref.component("btree").state("ptrmap")]
    errors = {
        SQLITE_FULL = "Would exceed max_page_count."
        SQLITE_CORRUPT = "Freelist trunk count or leaf numbers out of range."
    }
    preserves = [ref.invariant("page_accounting_consistent")]
}

impl.Bind(ref.component("btree").operation("allocate_page")) {
    code = [
        impl.symbol("allocateBtreePage", file = "src/btree.c", purpose = "Prefers a freelist page near the locality hint (or an exact target page for auto-vacuum relocation), or extends the file.")
        impl.symbol("ptrmapPut", file = "src/btree.c")
    ]
    verified_by = [impl.file("test/autovacuum.test"), impl.file("test/corrupt7.test")]
}

ael.Operation(ref.component("btree"), "free_page") {
    title = "Free B-Tree page"
    statement = "Returns a page to the freelist, zeroing it under secure_delete and avoiding journaling free leaf pages whose content no longer matters."
    calls = [ref.component("pager").operation("write_page")]
    writes = [ref.component("btree").state("freelist")]
    errors = { SQLITE_CORRUPT = "Page already free or trunk overflow." }
    preserves = [ref.invariant("page_accounting_consistent"), ref.invariant("secure_delete_zeroes_content")]
}

impl.Bind(ref.component("btree").operation("free_page")) {
    code = [impl.symbol("freePage2", file = "src/btree.c", purpose = "Adds a freed page to the current freelist trunk or makes it a new trunk, zeroing its bytes under secure_delete.")]
    verified_by = [impl.file("test/securedel.test"), impl.file("test/corrupt8.test")]
}

ext.StorageOp(ref.component("btree"), "commit") {
    title = "B-Tree commit"
    statement = "Commits: phase one runs auto-vacuum (relocating pages and truncating) and pager phase one; phase two finalizes the pager transaction and downgrades the btree transaction."
    lock = "exclusive"
    durability = "synced"
    sync_points = ["delegated to pager::commit_phase_one and pager::commit_phase_two"]
    when = [ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("pager").operation("commit_phase_one"), ref.component("pager").operation("commit_phase_two"), ref.component("btree").operation("incremental_vacuum")]
    writes = [ref.component("btree").state("btree_txn"), ref.component("btree").state("shared_cache_locks")]
    pre = ["All write statements on this Btree have finished or been rolled back to a consistent state.", "For multi-database commits, phase one is called on every database before phase two on any."]
    post = ["Shared-cache table locks are released (clearAllSharedCacheTableLocks) and blocked connections notified."]
    errors = {
        SQLITE_BUSY = "Phase one could not get EXCLUSIVE; transaction stays open and COMMIT may be retried."
        SQLITE_IOERR = "Pager failure; see pager::commit_phase_one."
    }
    preserves = [ref.invariant("crash_atomic_commit")]
}

impl.Bind(ref.component("btree").operation("commit")) {
    code = [impl.symbol("sqlite3BtreeCommitPhaseOne", file = "src/btree.c"), impl.symbol("sqlite3BtreeCommitPhaseTwo", file = "src/btree.c"), impl.symbol("autoVacuumCommit", file = "src/btree.c"), impl.symbol("btreeEndTransaction", file = "src/btree.c")]
    verified_by = [impl.file("test/trans.test"), impl.file("test/autovacuum.test")]
}

ext.StorageOp(ref.component("btree"), "rollback") {
    title = "B-Tree rollback"
    statement = "Rolls back the transaction, tripping every open cursor to FAULT with the rollback reason and reloading page 1 so cached header values match the file."
    lock = "reserved"
    durability = "none"
    calls = [ref.component("pager").operation("rollback")]
    writes = [ref.component("btree").state("btree_txn"), ref.component("btree").state("cursor_position")]
    pre = ["Connection mutex held."]
    errors = { SQLITE_IOERR = "Pager rollback failed; the pager remains in ERROR and the hot journal will be replayed later." }
}

impl.Bind(ref.component("btree").operation("rollback")) {
    code = [impl.symbol("sqlite3BtreeRollback", file = "src/btree.c"), impl.symbol("sqlite3BtreeTripAllCursors", file = "src/btree.c")]
    verified_by = [impl.file("test/rollback.test"), impl.file("test/rollback2.test")]
}

ael.Operation(ref.component("btree"), "savepoint") {
    title = "B-Tree savepoint"
    statement = "Opens a statement sub-transaction (sqlite3BtreeBeginStmt) or releases/rolls back a named savepoint, delegating page restore to the pager."
    calls = [ref.component("pager").operation("savepoint")]
    writes = [ref.component("btree").state("btree_txn")]
    errors = { SQLITE_CORRUPT = "Page 1 reload after rollback found an invalid header." }
    preserves = [ref.invariant("statement_atomicity")]
}

impl.Bind(ref.component("btree").operation("savepoint")) {
    code = [impl.symbol("sqlite3BtreeBeginStmt", file = "src/btree.c"), impl.symbol("sqlite3BtreeSavepoint", file = "src/btree.c")]
    verified_by = [impl.file("test/savepoint.test"), impl.file("test/savepoint6.test")]
}

ael.Operation(ref.component("btree"), "incremental_vacuum") {
    title = "Incremental VACUUM step"
    statement = "Moves pages from the end of the file into free slots (relocatePage updates the parent pointer via ptrmap) and truncates the file; one step per page for PRAGMA incremental_vacuum, all at commit for FULL."
    when = [ael.ConfigGate { config = ref.component("btree").config("auto_vacuum"), any_of = ["FULL", "INCREMENTAL"] }]
    calls = [ref.component("btree").operation("allocate_page"), ref.component("pager").operation("write_page")]
    reads = [ref.component("btree").state("ptrmap")]
    writes = [ref.component("btree").state("ptrmap"), ref.component("btree").state("freelist")]
    errors = { SQLITE_CORRUPT = "ptrmap entry disagrees with the page's real parent." }
    preserves = [ref.invariant("autovacuum_ptrmap_consistent")]
}

impl.Bind(ref.component("btree").operation("incremental_vacuum")) {
    code = [impl.symbol("sqlite3BtreeIncrVacuum", file = "src/btree.c"), impl.symbol("incrVacuumStep", file = "src/btree.c"), impl.symbol("relocatePage", file = "src/btree.c"), impl.symbol("ptrmapGet", file = "src/btree.c")]
    verified_by = [impl.file("test/incrvacuum.test"), impl.file("test/incrvacuum2.test")]
}

ael.Operation(ref.component("btree"), "create_drop_table") {
    title = "Create and drop table"
    statement = "Allocates a new root page (choosing the next page after the largest root in auto-vacuum files, moving whatever is there) or clears and frees a b-tree, reporting moved roots so the schema can be rewritten."
    calls = [ref.component("btree").operation("allocate_page"), ref.component("btree").operation("free_page")]
    writes = [ref.component("btree").state("freelist"), ref.component("btree").state("ptrmap")]
    errors = {
        SQLITE_LOCKED = "DROP while another cursor (this connection) is open on the table."
        SQLITE_CORRUPT = "Root page invalid."
    }
}

impl.Bind(ref.component("btree").operation("create_drop_table")) {
    code = [impl.symbol("sqlite3BtreeCreateTable", file = "src/btree.c"), impl.symbol("btreeCreateTable", file = "src/btree.c"), impl.symbol("sqlite3BtreeDropTable", file = "src/btree.c"), impl.symbol("sqlite3BtreeClearTable", file = "src/btree.c")]
    verified_by = [impl.file("test/autovacuum.test"), impl.file("test/table.test")]
}

ael.Operation(ref.component("btree"), "integrity_check") {
    title = "B-Tree integrity check"
    statement = "Walks every b-tree, the freelist, and ptrmap, verifying cell ordering, page accounting, and overflow chains, and reports pages never used or used twice."
    calls = [ref.component("pager").operation("get_page")]
    reads = [ref.component("btree").state("freelist"), ref.component("btree").state("ptrmap")]
    effects = ["allocates", "io"]
    post = ["Read-only: reports problems as text; never repairs."]
    errors = { SQLITE_NOMEM = "Page-usage bitmap allocation failed." }
    preserves = [ref.invariant("page_accounting_consistent")]
}

impl.Bind(ref.component("btree").operation("integrity_check")) {
    code = [impl.symbol("sqlite3BtreeIntegrityCheck", file = "src/btree.c"), impl.symbol("checkTreePage", file = "src/btree.c"), impl.symbol("checkPtrmap", file = "src/btree.c")]
    verified_by = [impl.file("test/corrupt.test"), impl.file("test/pragma.test")]
}

ael.Operation(ref.component("btree"), "shared_cache_lock") {
    title = "Shared-cache table lock"
    statement = "Checks or acquires a table-level READ_LOCK/WRITE_LOCK on a shared BtShared; schema table writes need BTS_EXCLUSIVE semantics."
    when = [ael.ConfigGate { config = ref.component("btree").config("shared_cache"), any_of = ["on"] }]
    reads = [ref.component("btree").state("shared_cache_locks")]
    writes = [ref.component("btree").state("shared_cache_locks")]
    errors = { SQLITE_LOCKED_SHAREDCACHE = "Another connection on the same BtShared holds a conflicting table lock; the caller may register sqlite3_unlock_notify." }
    preserves = [ref.invariant("shared_cache_table_locks")]
}

impl.Bind(ref.component("btree").operation("shared_cache_lock")) {
    code = [impl.symbol("querySharedCacheTableLock", file = "src/btree.c"), impl.symbol("setSharedCacheTableLock", file = "src/btree.c"), impl.symbol("clearAllSharedCacheTableLocks", file = "src/btree.c")]
    verified_by = [impl.file("test/sharedlock.test"), impl.file("test/shared2.test")]
}

ael.Operation(ref.component("btree"), "enter_mutex") {
    title = "Enter B-Tree mutex"
    statement = "Acquires BtShared mutexes for one or all attached databases in a fixed global order to avoid deadlock between connections sharing caches."
    calls = [ref.component("mutex").operation("enter")]
    effects = ["blocking"]
    pre = ["Connection mutex held."]
}

impl.Bind(ref.component("btree").operation("enter_mutex")) {
    code = [impl.symbol("lockBtreeMutex", file = "src/btmutex.c"), impl.symbol("btreeLockCarefully", file = "src/btmutex.c"), impl.symbol("btreeEnterAll", file = "src/btmutex.c")]
    verified_by = [impl.file("test/shared3.test"), impl.file("test/thread002.test")]
}

ext.StorageOp(ref.component("backup"), "backup_step") {
    title = "sqlite3_backup_step"
    statement = "Copies up to N pages from source to destination inside a source read transaction and destination write transaction; on finishing, truncates/extends and commits the destination."
    lock = "exclusive"
    durability = "synced"
    sync_points = ["destination commit via pager phase one/two"]
    when = [ael.ConfigGate { config = ref.component("pager").config("synchronous"), any_of = ["NORMAL", "FULL", "EXTRA"] }]
    calls = [ref.component("btree").operation("begin_trans"), ref.component("pager").operation("get_page"), ref.component("pager").operation("write_page"), ref.component("btree").operation("commit")]
    pre = ["Destination connection is not in a read transaction on the destination database (else SQLITE_ERROR)."]
    post = ["SQLITE_DONE means the destination is a page-exact copy of a consistent source snapshot."]
    errors = {
        SQLITE_BUSY = "Destination or source lock unavailable; retry later."
        SQLITE_LOCKED = "Source is the same connection and in use."
        SQLITE_READONLY = "Destination page size cannot match source (WAL or in-memory destination)."
    }
}

impl.Bind(ref.component("backup").operation("backup_step")) {
    code = [
        impl.symbol("sqlite3_backup_step", file = "src/backup.c")
        impl.symbol("backupOnePage", file = "src/backup.c")
        impl.symbol("sqlite3BackupUpdate", file = "src/backup.c", purpose = "Mirrors same-process source page writes incrementally into active backups.")
        impl.symbol("sqlite3BackupRestart", file = "src/backup.c", purpose = "Restarts the backup from page 1 when another connection writes the source between steps.")
    ]
    verified_by = [impl.file("test/backup.test"), impl.file("test/backup2.test"), impl.file("test/backup_ioerr.test")]
}

ael.Operation(ref.component("backup"), "copy_file") {
    title = "Backup copy file"
    statement = "Copies an entire b-tree file in one shot (used by VACUUM) by running a complete backup to completion."
    calls = [ref.component("backup").operation("backup_step")]
    errors = { SQLITE_BUSY = "Destination could not be locked." }
}

impl.Bind(ref.component("backup").operation("copy_file")) {
    code = [impl.symbol("sqlite3BtreeCopyFile", file = "src/backup.c")]
    verified_by = [impl.file("test/vacuum.test")]
}

ael.Operation(ref.component("unlock_notify"), "register") {
    title = "Register unlock notify"
    statement = "Registers a callback fired when the connection blocking this one under shared cache ends its transaction; returns SQLITE_LOCKED if that would deadlock."
    errors = { SQLITE_LOCKED = "Registering would create a cycle of blocked connections (deadlock)." }
}

impl.Bind(ref.component("unlock_notify").operation("register")) {
    code = [impl.symbol("sqlite3_unlock_notify", file = "src/notify.c")]
    verified_by = [impl.file("test/notify1.test"), impl.file("test/notify2.test")]
}

ael.Operation(ref.component("vacuum"), "run_vacuum") {
    title = "Run VACUUM"
    statement = "Rebuilds the database by creating a temp database with the same page size and auto_vacuum, copying schema and rows via SQL, then copying the result back over the original inside one write transaction."
    calls = [ref.component("backup").operation("copy_file"), ref.component("c_api").operation("exec")]
    pre = ["No other statement on the connection is active and no transaction is open (VACUUM cannot run inside a transaction)."]
    post = ["VACUUM INTO writes only the target file; the source is unchanged."]
    errors = {
        SQLITE_ERROR = "Called within a transaction or with active statements."
        SQLITE_BUSY = "Could not get an exclusive lock on the original database for the copy-back."
    }
}

impl.Bind(ref.component("vacuum").operation("run_vacuum")) {
    code = [impl.symbol("sqlite3RunVacuum", file = "src/vacuum.c"), impl.symbol("sqlite3Vacuum", file = "src/vacuum.c")]
    verified_by = [impl.file("test/vacuum.test"), impl.file("test/vacuum-into.test")]
}

# --- Invariants ----------------------------------------------------------------

ael.Invariant("page_accounting_consistent") {
    title = "Page accounting consistent"
    category = "safety"
    statement = "Every page of the database is exactly one of: the lock-byte page, a b-tree page reachable from one root, an overflow page on one chain, a freelist page, or a ptrmap page."
    scope = [ref.component("btree"), ref.interface("database_file_format")]
}

impl.Bind(ref.invariant("page_accounting_consistent")) {
    verified_by = [impl.file("test/corrupt.test"), impl.file("test/autovacuum.test"), impl.symbol("checkList", file = "src/btree.c")]
}

ael.Invariant("cursors_saved_before_modification") {
    title = "Cursors saved before modification"
    category = "safety"
    statement = "Before any b-tree is structurally modified, every other cursor on that b-tree has its position saved as a key and is re-sought on next use."
    scope = [ref.component("btree").state("cursor_position"), ref.component("btree").operation("insert"), ref.component("btree").operation("delete")]
}

impl.Bind(ref.invariant("cursors_saved_before_modification")) {
    verified_by = [impl.file("test/btree02.test"), impl.file("test/delete4.test")]
}

ael.Invariant("shared_cache_table_locks") {
    title = "Shared-cache table lock rule"
    category = "consistency"
    statement = "With shared cache, a connection writes a table only while holding its WRITE_LOCK, and other connections on the same BtShared cannot read it (unless read_uncommitted) until the writer's transaction ends."
    scope = [ref.component("btree").state("shared_cache_locks"), ref.component("btree").operation("shared_cache_lock")]
    when = [ael.ConfigGate { config = ref.component("btree").config("shared_cache"), any_of = ["on"] }]
}

impl.Bind(ref.invariant("shared_cache_table_locks")) {
    verified_by = [impl.file("test/shared.test"), impl.file("test/sharedlock.test"), impl.file("test/shared_err.test")]
}

ael.Invariant("autovacuum_ptrmap_consistent") {
    title = "Auto-vacuum ptrmap consistent"
    category = "safety"
    statement = "In auto-vacuum databases every non-root page has a ptrmap entry naming its true type and parent, so relocation updates exactly one parent pointer."
    scope = [ref.component("btree").state("ptrmap"), ref.component("btree").operation("incremental_vacuum")]
    when = [ael.ConfigGate { config = ref.component("btree").config("auto_vacuum"), any_of = ["FULL", "INCREMENTAL"] }]
}

impl.Bind(ref.invariant("autovacuum_ptrmap_consistent")) {
    verified_by = [impl.file("test/autovacuum.test"), impl.file("test/autovacuum2.test"), impl.symbol("checkPtrmap", file = "src/btree.c")]
}

ael.Invariant("secure_delete_zeroes_content") {
    title = "Secure delete zeroes content"
    category = "security"
    statement = "With secure_delete=ON, content removed by DELETE or DROP is overwritten with zeros in b-tree and freelist pages before the transaction commits."
    scope = [ref.component("btree").operation("free_page"), ref.component("btree").operation("delete")]
    when = [ael.ConfigGate { config = ref.component("btree").config("secure_delete"), any_of = ["ON"] }]
}

impl.Bind(ref.invariant("secure_delete_zeroes_content")) {
    verified_by = [impl.file("test/securedel.test"), impl.file("test/securedel2.test")]
}

# --- Decisions / tradeoffs -----------------------------------------------------

ael.Decision("bplus_tables_btree_indexes") {
    title = "B+Tree tables, B-Tree indexes"
    statement = "Tables are B+trees keyed by 64-bit rowid with records only in leaves; indexes (and WITHOUT ROWID tables) are B-trees whose keys are full records."
    rationale = "Rowid tables get dense interior pages and fast sequential scans; index keys stay self-contained so covering indexes avoid table lookups."
    governs = [ref.component("btree"), ref.interface("database_file_format")]
    rejected_alternatives = {
        heap_file_plus_index = "A separate heap needs a second lookup for every indexed access and its own free-space map."
        lsm_tree = "Append-friendly but needs background compaction and multi-file state, contradicting the single-file, no-background-thread design."
    }
}

ael.Decision("ptrmap_for_autovacuum") {
    title = "Ptrmap for auto-vacuum"
    statement = "Auto-vacuum is implemented with pointer-map pages recording each page's parent rather than by rewriting trees at VACUUM time only."
    rationale = "Moving a page needs only the ptrmap lookup and one parent update, so free pages can be reclaimed at every commit."
    governs = [ref.component("btree")]
    rejected_alternatives = {
        full_vacuum_only = "Requires rewriting the whole file and twice its size in temporary space to reclaim any space."
        parent_scan = "Finding a page's parent by scanning trees is O(database size) per moved page."
    }
}

ael.Decision("shared_cache_is_opt_in") {
    title = "Shared cache is opt-in"
    statement = "Shared cache is disabled by default and kept only for compatibility; connections normally get private caches and coordinate through file locks."
    rationale = "Table-level locking inside one process adds SQLITE_LOCKED failure modes and mutex contention; WAL mode gives most of the concurrency benefit without them."
    governs = [ref.component("btree"), ref.component("unlock_notify")]
    rejected_alternatives = {
        shared_cache_default = "Would expose every application to SQLITE_LOCKED_SHAREDCACHE and cross-connection mutex contention."
        remove_shared_cache = "Breaks existing applications (and in-memory databases shared via file::memory:?cache=shared)."
    }
}

ael.Tradeoff("auto_vacuum_space_vs_writes") {
    title = "Auto-vacuum space vs writes"
    statement = "auto_vacuum keeps the file compact without VACUUM but adds ptrmap pages, page relocation at commit, and fragmentation of b-tree page order."
    rationale = "Off by default because most databases grow; embedded devices with tight storage opt in."
    via = [ref.component("btree").config("auto_vacuum")]
    sides = [
        ael.TradeoffSide { item = ref.constraint("single_file_database"), direction = "improves", explanation = "File shrinks as data is deleted without a full rebuild." }
        ael.TradeoffSide { item = ref.requirement("embedded_throughput"), direction = "degrades", explanation = "Every allocation updates ptrmap pages and commits may move many pages (more journal I/O)." }
    ]
}
