import ael
import ael.impl
import ael.ref
import ext

ext.DiskFormat("rdb_binary_format") {
    format_version = "RDB_VERSION 10 (REDIS0010)"
    checksum = "crc64_le"
    compatibility = "backward-compatible reader for RDB v1..v10; fixed RDB_TYPE_* tags decoupled from in-memory OBJ_* encodings"
    forward_compat_rule = "Loaders accept RDB versions 1..10, skip unknown AUX string-string metadata fields, preserve native endianness for pre-v9 millisecond expires while using little-endian for v9+, and verify the trailing 8-byte little-endian CRC64 when non-zero and rdbchecksum=yes."
    title = "Redis RDB binary snapshot format"
    statement = "Versioned binary format encoding Redis databases, functions, module auxiliary payloads, TTL/LRU/LFU metadata, and trailing CRC64 checksum."
    preserves = [ref.invariant("rdb_crc64_integrity"), ref.invariant("rdb_deep_payload_sanitization")]
}

ael.Config(ref.component("rdb"), "rdb_checksum") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "RDB CRC64 checksum (rdbchecksum)"
    statement = "Controls whether RDB saves compute a trailing CRC64 checksum and whether loads verify non-zero trailing checksums."
}

ael.Config(ref.component("rdb"), "rdb_compression") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "RDB LZF string compression (rdbcompression)"
    statement = "Controls whether string objects longer than 20 bytes are compressed with LZF when written to RDB."
}

ael.Config(ref.component("rdb"), "rdb_save_incremental_fsync") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "RDB incremental autosync (rdb-save-incremental-fsync)"
    statement = "Controls whether disk RDB saves enable rioSetAutoSync(REDIS_AUTOSYNC_BYTES) to avoid large OS dirty-page writeback spikes."
}

ael.Config(ref.component("rdb"), "sanitize_dump_payload") {
    set_at = "dynamic"
    values = ["no", "yes", "clients"]
    default = "no"
    title = "Deep RDB/RESTORE payload sanitization (sanitize-dump-payload)"
    statement = "Controls deep structural validation of ziplist, listpack, stream, and zset encodings during RDB and RESTORE decoding."
}

ael.Invariant("rdb_atomic_publish") {
    category = "safety"
    title = "Disk RDB snapshots publish atomically via fsync and rename"
    statement = "rdbSave writes to temp-<pid>.rdb, calls fflush, fsync, and fclose, and only then atomically rename(2)s over the target dbfilename; any failure unlinks the temp file leaving the previous snapshot intact."
    scope = [ref.component("rdb")]
    assumes = [ref.assumption("fsync_persists_to_media"), ref.assumption("posix_rename_atomic_same_fs")]
}

ael.Invariant("rdb_crc64_integrity") {
    category = "safety"
    title = "RDB v5+ CRC64 mismatch aborts corrupt loads"
    statement = "When rdbchecksum is yes and an RDB v5+ payload carries a non-zero trailing CRC64 that differs from the incremental checksum computed over all preceding bytes, loading rejects the payload via rdbReportCorruptRDB."
    scope = [ref.component("rdb"), ref.component("rio")]
    when = [ael.ConfigGate { config = ref.component("rdb").config("rdb_checksum"), any_of = ["yes"] }]
}

ael.Invariant("rdb_deep_payload_sanitization") {
    category = "security"
    title = "Deep payload validation rejects malformed encoded structures"
    statement = "When sanitize-dump-payload is yes (or clients for RESTORE), rdbLoadObject validates ziplist/listpack lengths, duplicate hash/zset entries, NaN scores, and stream invariants before inserting objects into the keyspace."
    scope = [ref.component("rdb")]
    when = [ael.ConfigGate { config = ref.component("rdb").config("sanitize_dump_payload"), any_of = ["yes", "clients"] }]
}

ael.Invariant("rdb_single_active_child") {
    category = "safety"
    title = "At most one background persistence child runs at once"
    statement = "rdbSaveBackground and rdbSaveToSlavesSockets refuse to fork while hasActiveChildProcess() is true (or while rdb_pipe_conns is still draining), preventing concurrent disk contention and temp-file or state races."
    scope = [ref.component("rdb"), ref.component("aof")]
}

ael.Invariant("rdb_signal_safe_temp_cleanup") {
    category = "safety"
    title = "Signal-context RDB temp cleanup stays async-signal-safe"
    statement = "When rdbRemoveTempFile is invoked from sigShutdownHandler (from_signal=1), it formats temp-<pid>.rdb with async-signal-safe primitives and unlinks directly instead of calling bg_unlink or BIO mutexes."
    scope = [ref.component("rdb")]
}

ael.State(ref.component("rdb"), "snapshot_file") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["absent", "writing_temp", "committed"]
    transitions = [
        ael.Transition {
            from = "absent"
            to = "writing_temp"
            via = [ref.component("rdb").operation("save_disk")]
            condition = "temp-<pid>.rdb opened for writing"
        }
        ael.Transition {
            from = "committed"
            to = "writing_temp"
            via = [ref.component("rdb").operation("save_disk")]
            condition = "new temp-<pid>.rdb opened while prior dbfilename remains intact"
        }
        ael.Transition {
            from = "writing_temp"
            to = "committed"
            via = [ref.component("rdb").operation("save_disk")]
            condition = "fflush, fsync, fclose, and atomic rename(temp, dbfilename) succeeded"
        }
        ael.Transition {
            from = "writing_temp"
            to = "absent"
            via = [ref.component("rdb").operation("remove_temp_file"), ref.component("rdb").operation("save_disk")]
            condition = "write/fsync/rename failed or child was signaled; temp file unlinked"
        }
    ]
    title = "On-disk RDB snapshot (dump.rdb)"
    statement = "Point-in-time binary snapshot file published atomically from temp-<pid>.rdb."
    preserves = [ref.invariant("rdb_atomic_publish"), ref.invariant("rdb_crc64_integrity")]
}

ael.State(ref.component("rdb"), "bgsave_child") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["idle", "saving_disk", "streaming_sockets"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "saving_disk"
            via = [ref.component("rdb").operation("save_background")]
            condition = "no active child process; redisFork(CHILD_TYPE_RDB) succeeded"
        }
        ael.Transition {
            from = "saving_disk"
            to = "idle"
            via = [ref.component("rdb").operation("save_background")]
            condition = "backgroundSaveDoneHandler reaped child (or SIGUSR1 cancel) and updated dirty/lastsave"
        }
        ael.Transition {
            from = "idle"
            to = "streaming_sockets"
            via = [ref.component("rdb").operation("save_to_slaves_sockets")]
            condition = "no active child and rdb_pipe_conns drained; pipes and fork child created"
        }
        ael.Transition {
            from = "streaming_sockets"
            to = "idle"
            via = [ref.component("rdb").operation("save_background")]
            condition = "backgroundSaveDoneHandler closed rdb_pipe_read, removed ae event, and freed pipe state"
        }
    ]
    title = "Background RDB child lifecycle (rdb_child_type)"
    statement = "Tracks whether an RDB fork child is writing to disk (RDB_CHILD_TYPE_DISK) or streaming to replicas over a parent pipe (RDB_CHILD_TYPE_SOCKET)."
    preserves = [ref.invariant("rdb_single_active_child")]
}

ext.RedisOp(ref.component("rdb"), "save_disk") {
    interface = ref.interface("rdb_binary_format")
    exec_context = "main_or_fork_child"
    durability_stage = "atomic_rename"
    cow_safe = True
    commits = "Writes REDIS0010 stream + CRC64 to temp-<pid>.rdb with optional incremental autosync, then fflush -> fsync -> fclose -> atomic rename(temp, filename)."
    rollback_on_error = "Closes fp and unlinks temp-<pid>.rdb on any write, fflush, fsync, fclose, or rename failure, leaving the previously committed dbfilename untouched."
    title = "Atomically serialize and publish RDB snapshot to disk"
    statement = "Serializes all databases, functions, and module aux via rdbSaveRio to temp-<pid>.rdb, fsyncs, and atomically rename(2)s over dbfilename."
    calls = [ref.component("rio").operation("write_stream")]
    writes = [ref.component("rdb").state("snapshot_file")]
    effects = ["io", "blocking"]
    errors = {
        C_ERR = "Temp open, rio write, fflush, fsync, fclose, or rename failed; temp-<pid>.rdb unlinked."
    }
    preserves = [ref.invariant("rdb_atomic_publish"), ref.invariant("rdb_crc64_integrity")]
}

ext.RedisOp(ref.component("rdb"), "save_background") {
    interface = ref.interface("rdb_binary_format")
    exec_context = "main_thread"
    handoff_to = "fork_child"
    handoff_channel = "redisFork(CHILD_TYPE_RDB) -> child_info_pipe COW metrics + waitpid -> backgroundSaveDoneHandler"
    title = "Fork BGSAVE child and reap completion/cancellation"
    statement = "Refuses concurrent forks via hasActiveChildProcess(), spawns CHILD_TYPE_RDB running rdbSave, and on reap subtracts dirty_before_bgsave, cleans temp-<pid>.rdb on signal kill (whitelisting SIGUSR1), and wakes replicas."
    calls = [
        ref.component("rdb").operation("save_disk")
        ref.component("rdb").operation("remove_temp_file")
        ref.component("ae").operation("manage_file_events")
    ]
    reads = [ref.component("rdb").state("bgsave_child")]
    writes = [ref.component("rdb").state("bgsave_child")]
    effects = ["io"]
    pre = ["hasActiveChildProcess() is false."]
    errors = {
        C_ERR = "Active child exists or fork failed (records lastbgsave_status=C_ERR; no child state mutated)."
    }
    preserves = [ref.invariant("rdb_single_active_child")]
}

ext.RedisOp(ref.component("rdb"), "save_to_slaves_sockets") {
    interface = ref.interface("rdb_binary_format")
    exec_context = "main_thread"
    handoff_to = "fork_child"
    handoff_channel = "anetPipe(rdb_pipe_read/write) + ae readable handler + blocking safe_to_exit_pipe barrier"
    title = "Fork diskless RDB transfer child over parent pipe"
    statement = "Creates data and safe-to-exit pipes via anetPipe, forks a COW child streaming $EOF:<40-hex>-framed RDB bytes through rioInitWithFd, registers an ae readable event in the parent so TLS state stays parent-owned, and holds child exit until parent closes safe_to_exit_pipe."
    calls = [
        ref.component("anet").operation("create_pipe")
        ref.component("rio").operation("write_stream")
        ref.component("ae").operation("manage_file_events")
    ]
    reads = [ref.component("rdb").state("bgsave_child")]
    writes = [ref.component("rdb").state("bgsave_child")]
    effects = ["io", "allocates"]
    pre = ["hasActiveChildProcess() is false and server.rdb_pipe_conns is NULL."]
    errors = {
        C_ERR = "On fork failure, reverts WAIT_BGSAVE_END replicas back to WAIT_BGSAVE_START, closes all pipe fds, and frees server.rdb_pipe_conns."
    }
    preserves = [ref.invariant("rdb_single_active_child"), ref.invariant("rdb_crc64_integrity")]
}

ext.RedisOp(ref.component("rdb"), "remove_temp_file") {
    exec_context = "signal_handler"
    async_signal_safe = True
    rollback_on_error = "Formats temp-<pid>.rdb with async-signal-safe ll2string/strcpy and unlinks directly when from_signal=1 (never calling bg_unlink/BIO); uses bg_unlink otherwise."
    title = "Remove temporary RDB file (async-signal-safe when from_signal=1)"
    statement = "Removes temp-<pid>.rdb safely from either sigShutdownHandler (from_signal=1, lock-free direct unlink) or normal child reap (bg_unlink)."
    writes = [ref.component("rdb").state("snapshot_file")]
    effects = ["io"]
    preserves = [ref.invariant("rdb_signal_safe_temp_cleanup")]
}

ext.RedisOp(ref.component("rdb"), "load_rio") {
    interface = ref.interface("rdb_binary_format")
    exec_context = "main_thread"
    title = "Decode, sanitize, and verify RDB stream (v1..v10)"
    statement = "Validates REDIS header and version 1..10, applies pre-v9 endianness compatibility on millisecond expires, decodes opcodes/functions/objects with deep ziplist/listpack/stream/NaN-zset validation under sanitize-dump-payload, rejects duplicate keys unless RDBFLAGS_ALLOW_DUP, and verifies v5+ CRC64."
    calls = [
        ref.component("rio").operation("read_stream")
        ref.component("rdb").operation("report_error")
    ]
    reads = [ref.component("rdb").state("snapshot_file")]
    effects = ["io", "blocking", "allocates"]
    errors = {
        C_ERR = "Wrong signature, unsupported version, corrupt encoded structure, CRC64 mismatch, or unexpected EOF; frees partial allocations and dispatches to rdbReportError."
    }
    preserves = [ref.invariant("rdb_crc64_integrity"), ref.invariant("rdb_deep_payload_sanitization")]
}

ext.RedisOp(ref.component("rdb"), "report_error") {
    exec_context = "main_thread"
    title = "Dispatch RDB decode error by caller context"
    statement = "Returns error without exiting in RESTORE or diskless-socket short-read contexts, delegates to rdbCheckError under rdbCheckMode, invokes redis_check_rdb_main on disk load failure, and calls exit(1) on unrecoverable corruption."
    calls = [ref.component("check_rdb").operation("verify_rdb")]
    effects = ["io"]
}

ael.Flow("rdb_background_save") {
    mode = "pipeline"
    trigger = ref.component("rdb").operation("save_background")
    title = "Fork-based atomic BGSAVE pipeline"
    statement = "Forks a copy-on-write child to serialize the dataset to temp-<pid>.rdb with incremental autosync, fsyncs and atomically renames over dbfilename, then reaps the child in the parent."
    steps = [
        ael.Step(ref.component("rdb").operation("save_background")) {
            action = "Verify no active persistence child and fork CHILD_TYPE_RDB."
        }
        ael.Step(ref.component("rdb").operation("save_disk")) {
            action = "Serialize dataset via rdbSaveRio, fflush, fsync, fclose, and atomic rename(2) over dbfilename."
            on_error = ref.component("rdb").operation("remove_temp_file")
        }
    ]
    preserves = [ref.invariant("rdb_atomic_publish"), ref.invariant("rdb_crc64_integrity"), ref.invariant("rdb_single_active_child")]
}

ael.Flow("rdb_diskless_replication_stream") {
    mode = "pipeline"
    trigger = ref.component("rdb").operation("save_to_slaves_sockets")
    title = "Diskless RDB replication pipe stream"
    statement = "Streams an EOF-marked RDB snapshot from a fork child through a non-blocking pipe to the parent event loop so the parent preserves continuous TLS/socket state for replicas."
    steps = [
        ael.Step(ref.component("anet").operation("create_pipe")) {
            action = "Create non-blocking RDB data pipe and blocking safe-to-exit handshake pipe."
        }
        ael.Step(ref.component("rdb").operation("save_to_slaves_sockets")) {
            action = "Fork child streaming $EOF:<40-hex> RDB over pipe while parent reads via ae readable event and holds child exit until safe_to_exit_pipe closes."
        }
        ael.Step(ref.component("rdb").operation("save_background")) {
            action = "Reap diskless child in backgroundSaveDoneHandler, remove ae pipe event, and wake waiting replicas."
        }
    ]
    preserves = [ref.invariant("rdb_crc64_integrity"), ref.invariant("rdb_single_active_child")]
}

ael.Flow("rdb_disk_load_recovery") {
    mode = "recovery"
    trigger = ref.component("rdb").operation("load_rio")
    recovers = [ref.component("rdb").state("snapshot_file")]
    title = "RDB startup load and corruption diagnostic recovery"
    statement = "Loads dump.rdb into memory verifying header, object encodings, and CRC64; on disk corruption invokes embedded redis-check-rdb diagnostics before aborting startup."
    steps = [
        ael.Step(ref.component("rdb").operation("load_rio")) {
            action = "Decode versioned opcodes, sanitize objects, and verify trailing CRC64 checksum."
            on_error = ref.component("rdb").operation("report_error")
        }
    ]
    preserves = [ref.invariant("rdb_crc64_integrity"), ref.invariant("rdb_deep_payload_sanitization")]
}

ael.Decision("rdb_fixed_on_disk_type_tags") {
    title = "Decouple fixed RDB_TYPE_* disk tags from in-memory OBJ_* constants"
    statement = "On-disk RDB object type numbers (RDB_TYPE_*) are permanently frozen and mapped explicitly from in-memory OBJ_* / OBJ_ENCODING_* values."
    rationale = "Allows Redis to evolve internal memory representations (e.g., ziplist to listpack) without invalidating existing RDB files on disk."
    motivated_by = [ref.requirement("point_in_time_rdb_snapshots")]
    governs = [ref.component("rdb"), ref.interface("rdb_binary_format")]
    rejected_alternatives = {
        serialize_raw_obj_enums = "Persisting raw OBJ_* enum values couples disk compatibility to internal refactoring."
    }
}

ael.Decision("rdb_v9_endian_compat_gate") {
    title = "Gate little-endian expire-time conversion on RDB version >= 9"
    statement = "rdbLoadMillisecondTime applies memrev64ifbe only when rdbver >= 9, preserving historical native endianness when loading RDB v1..v8 files."
    rationale = "Before Redis 5 (RDB v9), millisecond expires were stored without endian conversion; converting all versions retroactively would break big-endian servers upgrading with existing RDB files."
    motivated_by = [ref.constraint("posix_c_portability")]
    governs = [ref.interface("rdb_binary_format"), ref.component("rdb").operation("load_rio")]
    rejected_alternatives = {
        convert_all_rdb_versions = "Retroactively swapping pre-v9 timestamps corrupts existing TTLs on big-endian deployments."
    }
}

ael.Decision("rdb_diskless_pipe_via_parent") {
    title = "Route diskless RDB child bytes through a parent pipe instead of direct replica socket writes"
    statement = "In rdbSaveToSlavesSockets, the fork child writes RDB bytes to an anetPipe read by the parent event loop, and waits on a safe_to_exit_pipe before exiting."
    rationale = "TLS connections maintain stateful cipher contexts in the parent process; letting a forked child write directly to replica sockets corrupts TLS state when the parent resumes replication streaming."
    motivated_by = [ref.requirement("point_in_time_rdb_snapshots")]
    governs = [ref.component("rdb").operation("save_to_slaves_sockets"), ref.flow("rdb_diskless_replication_stream")]
    assumes = [ref.assumption("fork_copy_on_write_semantics")]
    rejected_alternatives = {
        child_writes_replica_sockets_directly = "Direct socket writes from the child break TLS session continuity when handing the connection back to the parent."
    }
}

impl.Bind(ref.interface("rdb_binary_format")) {
    code = [impl.symbol("RDB_VERSION", file = "src/rdb.h")]
    verified_by = [
        impl.file("tests/integration/convert-ziplist-hash-on-load.tcl", purpose = "Verifies backward-compatible RDB loading converts legacy ziplist hashes to listpack/hashtable.")
        impl.file("tests/integration/convert-ziplist-zset-on-load.tcl", purpose = "Verifies backward-compatible RDB loading converts legacy ziplist zsets to listpack/skiplist.")
        impl.file("tests/integration/convert-zipmap-hash-on-load.tcl", purpose = "Verifies backward-compatible RDB loading converts legacy zipmap hashes to listpack/hashtable.")
    ]
}

impl.Bind(ref.component("rdb").operation("save_disk")) {
    code = [impl.symbol("rdbSave", file = "src/rdb.c")]
    verified_by = [impl.file("tests/integration/rdb.tcl", purpose = "Exercises atomic disk RDB saves, stream encodings, and reload verification.")]
}

impl.Bind(ref.component("rdb").operation("save_background")) {
    code = [impl.symbol("rdbSaveBackground", file = "src/rdb.c")]
}

impl.Bind(ref.component("rdb").operation("save_to_slaves_sockets")) {
    code = [impl.symbol("rdbSaveToSlavesSockets", file = "src/rdb.c")]
    verified_by = [
        impl.file("tests/integration/replication.tcl", purpose = "Exercises repl-diskless-sync parent-pipe RDB streaming and EOF marker framing.")
        impl.file("tests/integration/replication-psync.tcl", purpose = "Exercises diskless full resync and partial resync handoffs.")
    ]
}

impl.Bind(ref.component("rdb").operation("remove_temp_file")) {
    code = [impl.symbol("rdbRemoveTempFile", file = "src/rdb.c")]
}

impl.Bind(ref.component("rdb").operation("load_rio")) {
    code = [impl.symbol("rdbLoadRioWithLoadingCtx", file = "src/rdb.c")]
    verified_by = [
        impl.file("tests/unit/moduleapi/testrdb.tcl", purpose = "Verifies RDB module types, AUX before/after sections, and diskless loading short-read recovery.")
    ]
}

impl.Bind(ref.component("rdb").operation("report_error")) {
    code = [impl.symbol("rdbReportError", file = "src/rdb.c")]
    verified_by = [impl.file("tests/unit/dump.tcl", purpose = "Verifies RESTORE context propagates RDB decode errors cleanly without terminating the server.")]
}

impl.Bind(ref.invariant("rdb_atomic_publish")) {
    verified_by = [impl.file("tests/integration/rdb.tcl", purpose = "Exercises BGSAVE completion, dirty-counter reset, FLUSHALL abort, and startup RDB loading.")]
}

impl.Bind(ref.invariant("rdb_crc64_integrity")) {
    verified_by = [
        impl.file("tests/integration/rdb.tcl", purpose = "Verifies server refuses startup on corrupted RDB files.")
        impl.file("tests/integration/corrupt-dump.tcl", purpose = "Tests corrupted RDB CRC and payload error handling.")
    ]
}

impl.Bind(ref.invariant("rdb_deep_payload_sanitization")) {
    verified_by = [
        impl.file("tests/integration/corrupt-dump.tcl", purpose = "Runs 50+ fuzzer regression payloads covering ziplist, listpack, stream, LZF, and NaN zset sanitization.")
        impl.file("tests/integration/corrupt-dump-fuzzer.tcl", purpose = "Fuzzes RDB/RESTORE deserialization for crash and memory-safety regressions.")
        impl.file("tests/unit/dump.tcl", purpose = "Exercises DUMP/RESTORE round-trips and sanitization boundaries.")
    ]
}

impl.Bind(ref.invariant("rdb_single_active_child")) {
    verified_by = [impl.file("tests/unit/aofrw.tcl", purpose = "Verifies BGREWRITEAOF is deferred while BGSAVE is active and duplicate rewrites are refused.")]
}

impl.Bind(ref.invariant("rdb_signal_safe_temp_cleanup")) {
    verified_by = [impl.file("tests/unit/shutdown.tcl", purpose = "Tests temp-<pid>.rdb deletion both via bg_unlink on shutdown and async-signal-safe unlink inside signal handler.")]
}
