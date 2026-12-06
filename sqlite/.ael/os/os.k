"""OS portability layer: the sqlite3_vfs / sqlite3_io_methods plugin boundary, its backends, mutexes, memory allocators, and leaf utilities."""
import ael
import ael.impl
import ael.ref
import ext

# --- Interfaces ----------------------------------------------------------------

ael.Interface("vfs_api") {
    title = "VFS interface"
    mechanism = "plugin"
    compatibility = "Versioned structs: sqlite3_vfs.iVersion 1..3 and sqlite3_io_methods.iVersion 1..4; new methods are only appended and callers check iVersion before using them."
    statement = "sqlite3_vfs (open/delete/access/fullpath/dlopen/randomness/time) and sqlite3_io_methods (read/write/truncate/sync/size/lock/unlock/check-reserved/file-control/sector-size/device-characteristics/shm*/fetch) — the only path from the core to the OS."
    description = "Contract: xRead must zero-fill short reads and return SQLITE_IOERR_SHORT_READ; xLock only raises and xUnlock only lowers the five-level lock; xSync must not return before data is on media; xShmLock locks byte slots 0..SQLITE_SHM_NLOCK-1."
    preserves = [ref.invariant("single_writer")]
}

impl.Bind(ref.interface("vfs_api")) {
    code = [impl.symbol("sqlite3OsOpen", file = "src/os.c"), impl.symbol("sqlite3_vfs_register", file = "src/os.c"), impl.symbol("sqlite3_vfs_find", file = "src/os.c")]
}

ael.Interface("mutex_methods") {
    title = "Mutex methods"
    mechanism = "plugin"
    compatibility = "sqlite3_mutex_methods is frozen; replaced only before sqlite3_initialize via SQLITE_CONFIG_MUTEX."
    statement = "Pluggable recursive/fast mutex implementation (pthreads, Win32, no-op) selected at initialization."
}

ael.Interface("mem_methods") {
    title = "Memory allocator methods"
    mechanism = "plugin"
    compatibility = "sqlite3_mem_methods frozen; replaced via SQLITE_CONFIG_MALLOC before sqlite3_initialize."
    statement = "Pluggable low-level allocator (system malloc, debug memsys, or the zero-malloc memsys3/memsys5 pool) behind sqlite3Malloc."
}

# --- Components ----------------------------------------------------------------

ael.Component("vfs") {
    title = "VFS"
    parent = ref.component("sqlite_core")
    runtime = "caller thread; VFS registry guarded by SQLITE_MUTEX_STATIC_MAIN"
    statement = "Wraps every OS call behind sqlite3Os* inline dispatchers to the registered sqlite3_vfs, and owns the five-level database lock protocol and the PENDING/RESERVED/SHARED byte layout."
    implements = [ref.interface("vfs_api")]
    uses = [
        ael.Use(ref.component("vfs_unix")) { purpose = "Default VFS on POSIX hosts (unix, unix-dotfile, unix-excl, unix-none ...)." }
        ael.Use(ref.component("vfs_win")) { purpose = "Default VFS on Windows." }
        ael.Use(ref.component("memdb")) { purpose = "In-memory VFS for sqlite3_deserialize and 'memdb' URIs." }
        ael.Use(ref.component("vfs_kv")) { purpose = "Key-value VFS for WASM/localStorage builds." }
        ael.Use(ref.component("mutex")) { purpose = "VFS registry list mutex." }
    ]
    satisfies = [ref.requirement("portable_os_layer")]
    preserves = [ref.invariant("single_writer")]
}

impl.Bind(ref.component("vfs")) {
    owns = [
        impl.glob("src/os.c", purpose = "sqlite3Os* VFS dispatchers with DO_OS_MALLOC_TEST fault-injection hooks and the global VFS registry.")
        impl.glob("src/os.h", purpose = "Five-level lock constants and byte-range lock offsets.")
        impl.glob("src/os_setup.h", purpose = "Compile-time platform detection selecting the default OS VFS backend.")
        impl.glob("src/os_common.h", purpose = "Shared VFS debug tracing and I/O fault-injection macros (DO_OS_MALLOC_TEST).")
    ]
    code = [
        impl.symbol("PENDING_LOCK", file = "src/os.h", purpose = "Lock level and byte at PENDING_BYTE (0x40000000); the database page containing this byte is never used for data.")
        impl.symbol("RESERVED_BYTE", file = "src/os.h", purpose = "Byte offset PENDING_BYTE+1 locked exclusively by a writer holding RESERVED.")
        impl.symbol("SHARED_FIRST", file = "src/os.h", purpose = "Start of the 510-byte shared-lock range at PENDING_BYTE+2.")
        impl.symbol("SHARED_SIZE", file = "src/os.h", purpose = "510-byte width of the shared byte-range lock region.")
    ]
}

ael.Component("vfs_unix") {
    title = "Unix VFS"
    parent = ref.component("vfs")
    runtime = "caller thread; process-wide inode table guarded by unixBigLock"
    statement = "POSIX VFS: fcntl advisory locks with per-inode lock sharing, fsync/F_FULLFSYNC, mmap reads, and -shm shared memory with dms (dead-man switch) recovery."
    implements = [ref.interface("vfs_api")]
    uses = [ael.Use(ref.component("posix_os")) { purpose = "open/pread/pwrite/fcntl(F_SETLK)/fsync/mmap/unlink." }, ael.Use(ref.component("mutex")) { purpose = "unixBigLock and per-inode mutexes." }]
    forbids = [
        ael.Forbid(ref.component("btree_internals")) { reason = "Backends see byte offsets, never b-tree structures." }
        ael.Forbid(ref.component("wal")) { reason = "Backends implement xShm* primitives; WAL semantics stay above the VFS boundary." }
    ]
    preserves = [ref.invariant("single_writer")]
}

impl.Bind(ref.component("vfs_unix")) {
    owns = [impl.glob("src/os_unix.c")]
    code = [
        impl.symbol("unixInodeInfo", file = "src/os_unix.c", purpose = "Per-(device, inode) lock aggregator tracking process-wide POSIX fcntl lock counts and deferring close() via pUnused while locks are held.")
        impl.symbol("findInodeInfo", file = "src/os_unix.c", purpose = "Looks up or allocates the process-wide unixInodeInfo entry under unixBigLock.")
    ]
}

ael.Component("vfs_win") {
    title = "Windows VFS"
    parent = ref.component("vfs")
    runtime = "caller thread"
    statement = "Win32 VFS: LockFileEx byte-range locks emulating the five-level ladder, FlushFileBuffers sync, and file-mapping shared memory; also builds under Cygwin."
    implements = [ref.interface("vfs_api")]
    uses = [ael.Use(ref.component("win32")) { purpose = "Win32 file, lock, and mapping APIs." }]
}

impl.Bind(ref.component("vfs_win")) {
    owns = [impl.glob("src/os_win.c"), impl.glob("src/os_win.h")]
    code = [impl.symbol("winLock", file = "src/os_win.c"), impl.symbol("winSync", file = "src/os_win.c"), impl.symbol("winShmNode", file = "src/os_win.c")]
}

ael.Component("vfs_kv") {
    title = "KV VFS"
    parent = ref.component("vfs")
    runtime = "caller thread (single-threaded WASM/browser builds)"
    statement = "kvvfs: stores database and journal pages as encoded key/value records (browser localStorage/sessionStorage or files) for WASM builds."
    implements = [ref.interface("vfs_api")]
}

impl.Bind(ref.component("vfs_kv")) {
    owns = [impl.glob("src/os_kv.c")]
    code = [impl.symbol("sqlite3KvvfsInit", file = "src/os_kv.c")]
}

ael.Component("memdb") {
    title = "memdb VFS"
    parent = ref.component("vfs")
    runtime = "caller thread; shared memdb instances guarded by a static mutex"
    statement = "In-memory VFS backing sqlite3_serialize/sqlite3_deserialize and file:/name?vfs=memdb databases, with its own lock emulation."
    implements = [ref.interface("vfs_api")]
    forbids = [ael.Forbid(ref.component("posix_os")) { reason = "memdb never touches the filesystem." }]
}

impl.Bind(ref.component("memdb")) {
    owns = [impl.glob("src/memdb.c")]
    code = [impl.symbol("sqlite3_serialize", file = "src/memdb.c"), impl.symbol("sqlite3_deserialize", file = "src/memdb.c"), impl.symbol("sqlite3MemdbInit", file = "src/memdb.c")]
}

ael.Component("mutex") {
    title = "Mutex subsystem"
    parent = ref.component("sqlite_core")
    runtime = "any thread"
    statement = "Selects and wraps the mutex implementation (pthreads, Win32, or no-op) according to SQLITE_THREADSAFE and the runtime threading mode."
    implements = [ref.interface("mutex_methods")]
}

impl.Bind(ref.component("mutex")) {
    owns = [impl.glob("src/mutex*")]
    code = [impl.symbol("sqlite3MutexInit", file = "src/mutex.c"), impl.symbol("sqlite3DefaultMutex", file = "src/mutex_unix.c"), impl.symbol("noopMutexEnter", file = "src/mutex_noop.c")]
}

ael.Component("memory") {
    title = "Memory allocation"
    parent = ref.component("sqlite_core")
    runtime = "any thread; statistics guarded by SQLITE_MUTEX_STATIC_MEM when memstatus is on"
    statement = "sqlite3Malloc front end with soft/hard heap limits, usage statistics, OOM fault propagation, and selectable back ends (mem1 system, mem2 debug, mem3/mem5 fixed pools, mem0 none)."
    implements = [ref.interface("mem_methods")]
    uses = [ael.Use(ref.component("mutex")) { purpose = "Memory statistics mutex." }]
    forbids = [ael.Forbid(ref.component("posix_os")) { reason = "Allocators never perform file I/O." }]
    satisfies = [ref.requirement("bounded_memory")]
    preserves = [ref.invariant("oom_never_corrupts")]
}

impl.Bind(ref.component("memory")) {
    owns = [impl.glob("src/malloc.c"), impl.glob("src/mem[0-9].c"), impl.glob("src/fault.c")]
    code = [impl.symbol("sqlite3MemSetDefault", file = "src/mem1.c"), impl.file("src/malloc.c")]
}

ael.Component("util") {
    title = "Core utilities"
    parent = ref.component("sqlite_core")
    runtime = "any thread; pure helpers except the PRNG (guarded by SQLITE_MUTEX_STATIC_PRNG)"
    statement = "Leaf helpers: varint and float codecs, UTF-8/16 conversion, the string-keyed hash table, printf/sqlite3_str, and the ChaCha20 PRNG."
    uses = [ael.Use(ref.component("memory")) { purpose = "sqlite3_str and hash tables allocate through sqlite3Malloc." }]
    forbids = [ael.Forbid(ref.component("posix_os")) { reason = "Utilities are pure; randomness seeding goes through xRandomness." }]
}

impl.Bind(ref.component("util")) {
    owns = [impl.glob("src/util.c"), impl.glob("src/utf.c"), impl.glob("src/hash.c"), impl.glob("src/hash.h"), impl.glob("src/printf.c"), impl.glob("src/random.c")]
    code = [impl.symbol("sqlite3PutVarint", file = "src/util.c"), impl.symbol("sqlite3GetVarint", file = "src/util.c"), impl.symbol("sqlite3HashInsert", file = "src/hash.c"), impl.symbol("sqlite3_str_vappendf", file = "src/printf.c"), impl.symbol("sqlite3AtoF", file = "src/util.c")]
}

# --- Configs -------------------------------------------------------------------

ext.Pragma(ref.component("mutex"), "threadsafe") {
    title = "SQLITE_THREADSAFE"
    pragma_scope = "compile_time"
    set_at = "compile"
    values = ["0", "1", "2"]
    default = "1"
    statement = "SQLITE_THREADSAFE: 0 compiles out all mutexes (single-thread), 1 defaults to serialized, 2 defaults to multi-thread (no per-connection mutex)."
}

impl.Bind(ref.component("mutex").config("threadsafe")) {
    code = [impl.symbol("sqlite3MutexInit", file = "src/mutex.c")]
    verified_by = [impl.file("test/mutex1.test")]
}

ael.Config(ref.component("mutex"), "threading_mode") {
    title = "Threading mode"
    set_at = "boot"
    values = ["SINGLETHREAD", "MULTITHREAD", "SERIALIZED"]
    default = "SERIALIZED"
    statement = "sqlite3_config(SQLITE_CONFIG_*THREAD) / SQLITE_OPEN_FULLMUTEX|NOMUTEX: whether each connection carries its own recursive mutex taken by every API call."
    description = "Must be set before sqlite3_initialize (or per-open via flags). MULTITHREAD makes the application responsible for never using one connection or its statements from two threads at once."
}

impl.Bind(ref.component("mutex").config("threading_mode")) {
    code = [impl.symbol("sqlite3_config", file = "src/main.c")]
    verified_by = [impl.file("test/mutex1.test"), impl.file("test/thread1.test")]
}

ext.Pragma(ref.component("memory"), "memsys") {
    title = "Memory allocator selection"
    pragma_scope = "compile_time"
    set_at = "compile"
    values = ["SQLITE_SYSTEM_MALLOC", "SQLITE_MEMDEBUG", "SQLITE_ENABLE_MEMSYS3", "SQLITE_ENABLE_MEMSYS5", "SQLITE_ZERO_MALLOC"]
    default = "SQLITE_SYSTEM_MALLOC"
    statement = "Compile-time choice of the default allocator back end; memsys5 gives a power-of-two buddy pool with a provable no-fragmentation bound for embedded use."
}

impl.Bind(ref.component("memory").config("memsys")) {
    code = [impl.symbol("sqlite3MemSetDefault", file = "src/mem2.c")]
    verified_by = [impl.file("test/memsubsys1.test")]
}

ael.Config(ref.component("memory"), "hard_heap_limit") {
    title = "Hard heap limit"
    set_at = "dynamic"
    values = ["0", "N"]
    default = "0"
    statement = "sqlite3_hard_heap_limit64 / PRAGMA hard_heap_limit: allocations that would exceed N bytes fail with SQLITE_NOMEM; soft_heap_limit instead triggers sqlite3_release_memory."
}

impl.Bind(ref.component("memory").config("hard_heap_limit")) {
    code = [impl.file("src/malloc.c"), impl.symbol("sqlite3_release_memory", file = "src/malloc.c")]
    verified_by = [impl.file("test/softheap1.test"), impl.file("test/memdb1.test")]
}

# --- State ---------------------------------------------------------------------

ael.State(ref.component("vfs"), "file_lock") {
    title = "File lock level"
    form = "model"
    persistence = "kernel"
    access = "owner_only"
    concurrency = "mutex"
    phases = ["UNLOCKED", "SHARED", "RESERVED", "PENDING", "EXCLUSIVE"]
    transitions = [
        ael.Transition { from = "UNLOCKED", to = "SHARED", via = [ref.component("vfs").operation("lock")], condition = "no PENDING holder: briefly read-lock PENDING_BYTE, then read-lock the SHARED range" }
        ael.Transition { from = "SHARED", to = "RESERVED", via = [ref.component("vfs").operation("lock")], condition = "write-lock RESERVED_BYTE; fails with BUSY if another connection holds RESERVED" }
        ael.Transition { from = "SHARED", to = "PENDING", via = [ref.component("vfs").operation("lock")], condition = "EXCLUSIVE requested (hot-journal rollback): PENDING_BYTE write-locked, other SHARED holders still present" }
        ael.Transition { from = "RESERVED", to = "PENDING", via = [ref.component("vfs").operation("lock")], condition = "EXCLUSIVE requested at commit/spill while readers remain; PENDING is kept on BUSY so no new SHARED lock is granted" }
        ael.Transition { from = "PENDING", to = "EXCLUSIVE", via = [ref.component("vfs").operation("lock")], condition = "all SHARED holders gone: write-lock the whole SHARED range" }
        ael.Transition { from = "EXCLUSIVE", to = "SHARED", via = [ref.component("vfs").operation("unlock")], condition = "transaction end with locking_mode=NORMAL" }
        ael.Transition { from = "RESERVED", to = "SHARED", via = [ref.component("vfs").operation("unlock")], condition = "write transaction ended without database writes" }
        ael.Transition { from = "PENDING", to = "SHARED", via = [ref.component("vfs").operation("unlock")], condition = "caller gives up on EXCLUSIVE after BUSY" }
        ael.Transition { from = "SHARED", to = "UNLOCKED", via = [ref.component("vfs").operation("unlock")], condition = "read transaction ended" }
        ael.Transition { from = "EXCLUSIVE", to = "UNLOCKED", via = [ref.component("vfs").operation("unlock")], condition = "connection closes or pager error reset" }
    ]
    statement = "The five-level database-file lock held by one sqlite3_file (eFileLock), realized as OS byte-range locks on PENDING/RESERVED/SHARED bytes."
    description = "xLock only increases and may stop at an intermediate level (e.g. PENDING) when a later step fails; xUnlock only decreases to SHARED or NONE. The ladder is advisory: it protects only against cooperating SQLite processes."
    preserves = [ref.invariant("single_writer")]
}

ael.State(ref.component("vfs"), "vfs_registry") {
    title = "VFS registry"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    statement = "Process-global linked list of registered sqlite3_vfs objects with the default at the head."
}

ael.State(ref.component("memory"), "heap_accounting") {
    title = "Heap accounting"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    statement = "Global sqlite3Stat counters (memory used, high-water marks) and the soft/hard heap limits consulted by every allocation."
}

# --- Operations ----------------------------------------------------------------

ael.Operation(ref.component("vfs"), "open_file") {
    title = "xOpen file"
    interface = ref.interface("vfs_api")
    statement = "Opens a database, journal, WAL, temp, or sub-journal file through xOpen with SQLITE_OPEN_* type flags so the VFS can choose locking and sync policy per file type."
    effects = ["io", "blocking"]
    errors = { SQLITE_CANTOPEN = "File missing or permission denied; readonly fallback may be attempted by the caller." }
}

impl.Bind(ref.component("vfs").operation("open_file")) {
    code = [impl.symbol("sqlite3OsOpen", file = "src/os.c"), impl.symbol("unixOpen", file = "src/os_unix.c")]
    verified_by = [impl.file("test/e_uri.test")]
}

ael.Operation(ref.component("vfs"), "file_io") {
    title = "xRead and xWrite"
    interface = ref.interface("vfs_api")
    statement = "Reads, writes, truncates, and sizes files at absolute offsets; short reads are zero-filled and reported as SQLITE_IOERR_SHORT_READ."
    effects = ["io", "blocking"]
    errors = {
        SQLITE_IOERR_SHORT_READ = "Read past EOF; buffer zero-filled — the pager treats it as an empty page."
        SQLITE_FULL = "ENOSPC on write."
        SQLITE_IOERR_WRITE = "Any other write failure."
    }
}

impl.Bind(ref.component("vfs").operation("file_io")) {
    code = [impl.symbol("sqlite3OsRead", file = "src/os.c"), impl.symbol("sqlite3OsWrite", file = "src/os.c"), impl.symbol("sqlite3OsTruncate", file = "src/os.c"), impl.symbol("unixRead", file = "src/os_unix.c"), impl.symbol("unixWrite", file = "src/os_unix.c")]
    verified_by = [impl.file("test/ioerr.test"), impl.file("test/ioerr2.test")]
}

ael.Operation(ref.component("vfs"), "sync") {
    title = "xSync"
    interface = ref.interface("vfs_api")
    statement = "Flushes file content (and with SQLITE_SYNC_DATAONLY not necessarily metadata) to persistent media; on macOS SQLITE_SYNC_FULL uses F_FULLFSYNC."
    effects = ["io", "blocking"]
    errors = { SQLITE_IOERR_FSYNC = "fsync failed; callers treat the file as possibly not durable and propagate the error." }
}

impl.Bind(ref.component("vfs").operation("sync")) {
    code = [
        impl.symbol("sqlite3OsSync", file = "src/os.c", purpose = "VFS dispatcher invoking sqlite3_io_methods.xSync.")
        impl.symbol("unixSync", file = "src/os_unix.c", purpose = "Calls full_fsync and, for newly created files with UNIXFILE_DIRSYNC set, fsyncs the containing directory once.")
        impl.symbol("full_fsync", file = "src/os_unix.c", purpose = "Flushes file data via fsync/fdatasync or macOS F_FULLFSYNC under SQLITE_SYNC_FULL.")
    ]
    verified_by = [impl.file("test/sync.test"), impl.symbol("jtSync", file = "src/test_journal.c")]
}

ext.StorageOp(ref.component("vfs"), "lock") {
    title = "xLock"
    interface = ref.interface("vfs_api")
    statement = "Raises the file lock one or more levels (SHARED, RESERVED, PENDING, EXCLUSIVE), inserting PENDING on the way to EXCLUSIVE."
    lock = "shared"
    durability = "none"
    effects = ["io"]
    writes = [ref.component("vfs").state("file_lock")]
    pre = ["Requested level is above the current level; RESERVED requires SHARED already held."]
    post = ["On BUSY the lock may be left at an intermediate level (notably PENDING), which still blocks new readers."]
    errors = {
        SQLITE_BUSY = "A conflicting byte-range lock is held by another process or connection."
        SQLITE_IOERR_LOCK = "fcntl/LockFileEx failed for a reason other than contention."
    }
    preserves = [ref.invariant("single_writer")]
}

impl.Bind(ref.component("vfs").operation("lock")) {
    code = [impl.symbol("sqlite3OsLock", file = "src/os.c"), impl.symbol("unixLock", file = "src/os_unix.c"), impl.symbol("unixFileLock", file = "src/os_unix.c")]
    verified_by = [impl.file("test/lock.test"), impl.file("test/lock2.test"), impl.file("test/lock5.test")]
}

ext.StorageOp(ref.component("vfs"), "unlock") {
    title = "xUnlock"
    interface = ref.interface("vfs_api")
    statement = "Lowers the file lock to SHARED or NONE; on unix, closes fds deferred while locks were held once the inode's lock count reaches zero."
    lock = "shared"
    releases_only = True
    durability = "none"
    effects = ["io"]
    writes = [ref.component("vfs").state("file_lock")]
    post = ["Lock level is exactly the requested lower level, or the pager marks it UNKNOWN_LOCK on error."]
}

impl.Bind(ref.component("vfs").operation("unlock")) {
    code = [impl.symbol("sqlite3OsUnlock", file = "src/os.c"), impl.symbol("unixUnlock", file = "src/os_unix.c"), impl.symbol("posixUnlock", file = "src/os_unix.c")]
    verified_by = [impl.file("test/lock.test")]
}

ael.Operation(ref.component("vfs"), "check_reserved_lock") {
    title = "xCheckReservedLock"
    interface = ref.interface("vfs_api")
    statement = "Reports whether any connection holds RESERVED or higher, used by the hot-journal test."
    reads = [ref.component("vfs").state("file_lock")]
    effects = ["io"]
    errors = { SQLITE_IOERR_CHECKRESERVEDLOCK = "fcntl(F_GETLK) failed." }
}

impl.Bind(ref.component("vfs").operation("check_reserved_lock")) {
    code = [impl.symbol("sqlite3OsCheckReservedLock", file = "src/os.c"), impl.symbol("unixCheckReservedLock", file = "src/os_unix.c")]
    verified_by = [impl.file("test/pager1.test")]
}

ael.Operation(ref.component("vfs"), "delete_file") {
    title = "xDelete"
    interface = ref.interface("vfs_api")
    statement = "Unlinks a file and, when dirSync is requested (synchronous=EXTRA journal deletes), fsyncs the containing directory so the unlink is durable."
    effects = ["io", "blocking"]
    errors = {
        SQLITE_IOERR_DELETE = "unlink failed."
        SQLITE_IOERR_DIR_FSYNC = "Directory fsync failed after unlink."
    }
}

impl.Bind(ref.component("vfs").operation("delete_file")) {
    code = [impl.symbol("sqlite3OsDelete", file = "src/os.c"), impl.symbol("unixDelete", file = "src/os_unix.c")]
    verified_by = [impl.file("test/sync2.test")]
}

ael.Operation(ref.component("vfs"), "shm_map") {
    title = "xShmMap"
    interface = ref.interface("vfs_api")
    statement = "Maps a 32 KiB region of the -shm wal-index into memory, creating and (on first opener) truncating it under the dead-man-switch lock."
    effects = ["io", "allocates"]
    errors = {
        SQLITE_READONLY_CANTINIT = "Read-only connection found an uninitialized -shm it may not initialize."
        SQLITE_IOERR_SHMMAP = "mmap failed."
    }
}

impl.Bind(ref.component("vfs").operation("shm_map")) {
    code = [impl.symbol("sqlite3OsShmMap", file = "src/os.c"), impl.symbol("unixShmRegionPerMap", file = "src/os_unix.c"), impl.symbol("unixOpenSharedMemory", file = "src/os_unix.c")]
    verified_by = [impl.file("test/walro.test"), impl.file("test/walroshm.test")]
}

ael.Operation(ref.component("vfs"), "shm_lock") {
    title = "xShmLock"
    interface = ref.interface("vfs_api")
    statement = "Takes or releases SHARED/EXCLUSIVE locks on contiguous wal-index lock slots, combining in-process counts with OS byte-range locks on the -shm file."
    effects = ["io"]
    errors = { SQLITE_BUSY = "Conflicting slot lock held; never blocks unless SETLK_TIMEOUT is enabled." }
}

impl.Bind(ref.component("vfs").operation("shm_lock")) {
    code = [impl.symbol("sqlite3OsShmLock", file = "src/os.c"), impl.symbol("unixShmNode", file = "src/os_unix.c"), impl.symbol("unixShmSystemLock", file = "src/os_unix.c")]
    verified_by = [impl.file("test/walprotocol.test"), impl.file("test/walsetlk.test")]
}

ael.Operation(ref.component("vfs"), "shm_barrier") {
    title = "xShmBarrier"
    interface = ref.interface("vfs_api")
    statement = "Full memory barrier between the two wal-index header copy writes (and between frame writes and header publication)."
    effects = { forbids = ["io", "blocking"] }
}

impl.Bind(ref.component("vfs").operation("shm_barrier")) {
    code = [impl.symbol("sqlite3OsShmBarrier", file = "src/os.c")]
    verified_by = [impl.file("test/walthread.test")]
}

ael.Operation(ref.component("vfs"), "dl_open") {
    title = "xDlOpen"
    interface = ref.interface("vfs_api")
    statement = "Loads a shared library and resolves a symbol through xDlOpen/xDlSym so extension loading obeys the VFS too."
    effects = ["io", "unsafe"]
    errors = { SQLITE_ERROR = "dlopen/dlsym failed; message from xDlError." }
}

impl.Bind(ref.component("vfs").operation("dl_open")) {
    code = [impl.symbol("sqlite3OsDlOpen", file = "src/os.c"), impl.symbol("sqlite3OsDlSym", file = "src/os.c")]
    verified_by = [impl.file("test/loadext.test")]
}

ael.Operation(ref.component("vfs"), "register_vfs") {
    title = "sqlite3_vfs_register"
    interface = ref.interface("vfs_api")
    statement = "Adds or removes a sqlite3_vfs in the process-global registry, optionally making it the default."
    writes = [ref.component("vfs").state("vfs_registry")]
    calls = [ref.component("mutex").operation("enter")]
    errors = { SQLITE_MISUSE = "NULL VFS pointer (API armor builds)." }
}

impl.Bind(ref.component("vfs").operation("register_vfs")) {
    code = [impl.symbol("sqlite3_vfs_register", file = "src/os.c"), impl.symbol("sqlite3_vfs_unregister", file = "src/os.c")]
    verified_by = [impl.symbol("vfs_unlink_test", file = "src/test1.c"), impl.file("test/capi3.test")]
}

ael.Operation(ref.component("mutex"), "enter") {
    title = "sqlite3_mutex_enter"
    interface = ref.interface("mutex_methods")
    statement = "Acquires a recursive or fast mutex; a no-op when mutexing is compiled out or the connection was opened NOMUTEX."
    effects = ["blocking"]
}

impl.Bind(ref.component("mutex").operation("enter")) {
    code = [impl.symbol("sqlite3_mutex_enter", file = "src/mutex.c"), impl.symbol("sqlite3_mutex_alloc", file = "src/mutex.c")]
    verified_by = [impl.file("test/mutex1.test"), impl.symbol("Sqlitetest_mutex_Init", file = "src/test_mutex.c")]
}

ael.Operation(ref.component("memory"), "malloc") {
    title = "sqlite3_malloc"
    interface = ref.interface("mem_methods")
    statement = "Allocates through the configured back end, enforcing the hard heap limit and invoking sqlite3_release_memory when over the soft limit."
    writes = [ref.component("memory").state("heap_accounting")]
    effects = ["allocates"]
    post = ["Returns NULL instead of aborting; the caller records the OOM with sqlite3OomFault so the statement fails with SQLITE_NOMEM."]
    errors = { SQLITE_NOMEM = "Allocation failed or hard heap limit reached." }
    preserves = [ref.invariant("oom_never_corrupts")]
}

impl.Bind(ref.component("memory").operation("malloc")) {
    code = [
        impl.file("src/malloc.c", purpose = "Defines sqlite3Malloc, mallocWithAlarm, and sqlite3OomFault (file-anchored because C macros hide them from the symbol extractor).")
        impl.symbol("sqlite3MemSetDefault", file = "src/mem1.c", purpose = "Installs the default system-malloc backend.")
    ]
    verified_by = [impl.file("test/malloc.test"), impl.file("test/mallocA.test")]
}

ael.Operation(ref.component("util"), "randomness") {
    title = "sqlite3_randomness"
    statement = "Fills a buffer from the ChaCha20-based PRNG, seeded once from the default VFS xRandomness."
    effects = { forbids = ["blocking"] }
}

impl.Bind(ref.component("util").operation("randomness")) {
    code = [impl.symbol("sqlite3_randomness", file = "src/random.c"), impl.symbol("chacha_block", file = "src/random.c")]
    verified_by = [impl.file("test/func.test")]
}

# --- Invariants / assumptions --------------------------------------------------

ael.Invariant("oom_never_corrupts") {
    title = "OOM never corrupts"
    category = "safety"
    statement = "Any allocation failure surfaces as SQLITE_NOMEM and rolls back the statement or transaction; it never leaves a database or in-memory schema inconsistent."
    scope = [ref.component("memory"), ref.component("pager"), ref.component("btree")]
}

impl.Bind(ref.invariant("oom_never_corrupts")) {
    verified_by = [
        impl.file("test/malloc.test", purpose = "Repeatedly injects OOM at every Nth allocation and verifies PRAGMA integrity_check passes.")
        impl.file("test/mallocC.test", purpose = "Extended OOM-injection scenarios across pager, btree, and compiler paths followed by integrity checks.")
        impl.symbol("sqlite3BeginBenignMalloc", file = "src/fault.c", purpose = "Marks optional allocations whose failure is harmless and excluded from OOM-failure reporting.")
    ]
}

ael.Invariant("serialized_connection_mutex") {
    title = "Serialized connection mutex"
    category = "safety"
    statement = "In SERIALIZED mode every public API call that touches a connection or its statements runs while holding that connection's recursive db->mutex."
    scope = [ref.component("c_api"), ref.component("mutex")]
    when = [ael.ConfigGate { config = ref.component("mutex").config("threading_mode"), any_of = ["SERIALIZED"] }]
}

impl.Bind(ref.invariant("serialized_connection_mutex")) {
    verified_by = [impl.file("test/thread1.test"), impl.file("test/mutex1.test")]
}

ael.Decision("posix_lock_inode_sharing") {
    title = "POSIX lock inode sharing"
    statement = "The unix VFS keeps one unixInodeInfo per (device, inode) that aggregates lock state for every sqlite3_file on that file in the process, and defers close() while locks exist."
    rationale = "POSIX fcntl locks are per process and released on any close() of the file, so naive per-fd locking would silently drop another connection's locks."
    governs = [ref.component("vfs_unix")]
    rejected_alternatives = {
        per_fd_fcntl_locks = "A second connection closing its fd would release the first connection's SHARED/RESERVED locks, allowing concurrent writers."
        flock_only = "flock() cannot express byte ranges, so RESERVED and PENDING could not coexist with SHARED readers; offered only as the unix-flock VFS."
        ofd_locks_everywhere = "Open-file-description locks are not portable to all supported Unixes."
    }
    assumes = [ref.assumption("advisory_locks_are_honored")]
}

ael.Decision("pluggable_vfs_boundary") {
    title = "Pluggable VFS boundary"
    statement = "All OS interaction is funneled through registered sqlite3_vfs objects chosen per connection, with backends compiled into the same library."
    rationale = "Lets one core run on Unix, Windows, WASM kvvfs, in-memory images, and application VFSes (encryption, multiplexing, test fault injection) without conditional code in the pager."
    governs = [ref.component("vfs"), ref.component("pager"), ref.component("wal")]
    rejected_alternatives = {
        direct_syscalls_in_pager = "Ties the storage engine to one OS and makes crash/IO-error injection testing (test6.c, test_vfs.c) impossible."
        compile_time_os_shim_only = "Prevents applications from shimming I/O at runtime (e.g. checksum or encryption VFSes)."
    }
}
