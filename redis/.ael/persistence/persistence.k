import ael
import ael.impl
import ael.ref
import ext

ael.Component("persistence") {
    title = "AOF & RDB persistence"
    runtime = "main_loop for AOF append/flush/manifest/load; forked_child for RDB save and AOF BASE rewrite; bio for everysec fdatasync and history unlink"
    statement = "Owns RDB snapshot save/load, the multi-part AOF (append, flush, fsync, rewrite, manifest, load), the rio stream abstraction, and offline file checkers."
    implements = [ref.interface("rdb_format"), ref.interface("aof_format")]
    uses = [
        ael.Use(ref.component("keyspace")) { purpose = "Iterates databases when saving and inserts keys when loading." }
        ael.Use(ref.component("server")) { purpose = "redisFork, child info pipe, and loading-state progress events." }
        ael.Use(ref.component("libs")) { purpose = "lzf compression, crc64 checksum, and compact-encoding validators." }
        ael.Use(ref.component("background_jobs")) { purpose = "Background fdatasync under everysec, deferred close of rotated AOF fds, and background unlink of history files." }
        ael.Use(ref.component("scripting")) { purpose = "Saves and restores function libraries in RDB_OPCODE_FUNCTION." }
        ael.Use(ref.component("module_api")) { purpose = "Module type rdb_save/rdb_load/aof_rewrite callbacks and module aux data." }
        ael.Use(ref.component("networking")) { purpose = "Fake AOF client used to replay commands during boot." }
    ]
    satisfies = [ref.requirement("durable_persistence")]
    preserves = [
        ref.invariant("atomic_durable_file_replace")
        ref.invariant("aof_always_durable")
        ref.invariant("corrupt_payload_never_crashes")
        ref.invariant("single_snapshot_child")
        ref.invariant("propagation_matches_execution")
    ]
}

impl.Bind(ref.component("persistence")) {
    owns = [
        impl.glob("src/rdb.*", purpose = "RDB snapshot serialization, loading, CRC64 verification, and disk/diskless BGSAVE.")
        impl.glob("src/rio.*", purpose = "Abstract stream over file, buffer, connection, and fd targets so rdbSaveRio serves disk files, DUMP payloads, and diskless replica sockets identically.")
        impl.glob("src/aof.c", purpose = "Multi-part AOF append, flush/fsync durability policy, background rewrite, atomic manifest publication, and boot replay.")
        impl.glob("src/redis-check-rdb.c", purpose = "Offline RDB validator dispatched via argv[0] inside the server binary.")
        impl.glob("src/redis-check-aof.c", purpose = "Offline AOF validator and --fix truncator dispatched via argv[0] inside the server binary.")
    ]
}

# --- Config ----------------------------------------------------------------

ext.RedisConfig(ref.component("persistence"), "appendonly") {
    title = "appendonly"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["no", "yes"]
    default = "no"
    statement = "Enables the AOF; turning it on at runtime enters AOF_WAIT_REWRITE until the first BASE and manifest succeed."
}

ext.RedisConfig(ref.component("persistence"), "appendfsync") {
    title = "appendfsync"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["always", "everysec", "no"]
    default = "everysec"
    statement = "Controls when AOF writes reach media: synchronous before replies (always), bio worker every second (everysec), or OS page cache (no)."
}

ext.RedisConfig(ref.component("persistence"), "aof_no_fsync_on_rewrite") {
    title = "no-appendfsync-on-rewrite"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["no", "yes"]
    default = "no"
    statement = "Skips AOF fdatasync calls in flushAppendOnlyFile while an RDB or AOF rewrite child process is active."
}

ext.RedisConfig(ref.component("persistence"), "aof_use_rdb_preamble") {
    title = "aof-use-rdb-preamble"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["yes", "no"]
    default = "yes"
    statement = "Writes rewritten AOF BASE files in compact RDB format instead of RESP commands for faster boot loads."
}

ext.RedisConfig(ref.component("persistence"), "aof_load_truncated") {
    title = "aof-load-truncated"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["yes", "no"]
    default = "yes"
    statement = "Trims and loads a truncated tail in the final AOF file instead of aborting boot; never excuses truncated non-last files."
}

ext.RedisConfig(ref.component("persistence"), "stop_writes_on_bgsave_error") {
    title = "stop-writes-on-bgsave-error"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["yes", "no"]
    default = "yes"
    statement = "Rejects client writes with -MISCONF on a master while the last background RDB save failed."
}

ext.RedisConfig(ref.component("persistence"), "sanitize_dump_payload") {
    title = "sanitize-dump-payload"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["no", "yes", "clients"]
    default = "no"
    statement = "Deep-validates compact encodings in RESTORE and RDB loads: never, always, or only for non-master clients."
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("persistence"), "aof_buffer") {
    title = "AOF volatile buffer"
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "append_only"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    derived_from = ref.component("keyspace").state("keyspace")
    consistency = "strict within iteration: holds RESP-encoded mutations queued since the last flushAppendOnlyFile"
    statement = "server.aof_buf: volatile in-memory SDS buffer accumulating RESP-encoded effects of the current event-loop iteration before write(2)."
    preserves = [ref.invariant("propagation_matches_execution")]
}

ext.RedisState(ref.component("persistence"), "aof_files") {
    title = "Multi-part AOF files"
    form = "log"
    persistence = "disk"
    access = "owner_only"
    concurrency = "append_only"
    durability_stage = "media"
    owner_executor = "main_loop"
    phases = ["off", "wait_rewrite", "on"]
    transitions = [
        ael.Transition { from = "off", to = "wait_rewrite", via = [ref.component("persistence").operation("aof_toggle")], condition = "appendonly yes at runtime" }
        ael.Transition { from = "wait_rewrite", to = "on", via = [ref.component("persistence").operation("aof_rewrite_done")], condition = "first rewrite produced a BASE and durable manifest" }
        ael.Transition { from = "wait_rewrite", to = "off", via = [ref.component("persistence").operation("aof_toggle")], condition = "appendonly no; rewrite child killed" }
        ael.Transition { from = "on", to = "off", via = [ref.component("persistence").operation("aof_toggle")], condition = "appendonly no; flushed, fsynced, closed" }
    ]
    statement = "appenddirname directory holding the manifest, one BASE file, ordered INCR files, and HISTORY files pending background deletion."
    preserves = [ref.invariant("atomic_durable_file_replace"), ref.invariant("aof_always_durable")]
}

ext.RedisState(ref.component("persistence"), "aof_manifest") {
    title = "AOF manifest publication state"
    form = "model"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "media"
    owner_executor = "main_loop"
    phases = ["steady", "rewriting", "publishing"]
    transitions = [
        ael.Transition { from = "steady", to = "rewriting", via = [ref.component("persistence").operation("aof_rewrite")], condition = "new INCR persisted in manifest and rewrite child forked" }
        ael.Transition { from = "rewriting", to = "publishing", via = [ref.component("persistence").operation("aof_rewrite_done")], condition = "rewrite child exited 0 and temp BASE renamed" }
        ael.Transition { from = "rewriting", to = "steady", via = [ref.component("persistence").operation("aof_rewrite_done")], condition = "child aborted or signaled; temp BASE removed and prior manifest stays authoritative" }
        ael.Transition { from = "publishing", to = "steady", via = [ref.component("persistence").operation("aof_manifest_persist")], condition = "temp manifest fsynced and renamed (or rolled back on persist failure keeping old manifest)" }
    ]
    statement = "server.aof_manifest: authoritative index of BASE, ordered INCR, and HISTORY files updated atomically via temp-file fsync and rename."
    preserves = [ref.invariant("atomic_durable_file_replace")]
}

impl.Bind(ref.component("persistence").state("aof_manifest")) {
    code = [
        impl.symbol("aofManifestFreeAndUpdate", file = "src/aof.c", purpose = "Swaps server.aof_manifest to the duplicated temp_am only after persistAofManifest(temp_am) succeeds on media.")
    ]
}

ext.RedisState(ref.component("persistence"), "rdb_file") {
    title = "RDB snapshot file"
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "media"
    owner_executor = "forked_child"
    statement = "dir/dbfilename point-in-time snapshot replaced atomically by rename from temp-<pid>.rdb after fflush and fdatasync."
    preserves = [ref.invariant("atomic_durable_file_replace")]
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("persistence"), "aof_feed") {
    title = "AOF volatile append"
    interface = ref.interface("aof_format")
    executor = "main_loop"
    commits = [
        ext.RedisCommit { kind = "append", durability = "volatile" }
    ]
    statement = "Appends a propagated command to volatile server.aof_buf in RESP, emitting SELECT on db switch and optional #TS timestamps."
    writes = [ref.component("persistence").state("aof_buffer")]
    when = [ael.ConfigGate { config = ref.component("persistence").config("appendonly"), any_of = ["yes"] }]
    pre = ["Called on main_loop with server.aof_state != AOF_OFF and deterministic command argv."]
    post = ["Command bytes are appended to volatile aof_buf in exact execution order, preceded by SELECT if dictid != aof_selected_db."]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("persistence").operation("aof_feed")) {
    code = [
        impl.symbol("feedAppendOnlyFile", file = "src/aof.c", purpose = "Pure in-memory append called from propagateNow(); never performs write(2) or fsync(2) so propagation stays non-blocking.")
        impl.symbol("catAppendOnlyGenericCommand", file = "src/aof.c", purpose = "Serializes a command argv vector into RESP multibulk bytes for aof_buf.")
    ]
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Verifies AOF command propagation, flush/fsync policies, and short-write recovery.")]
}

ext.RedisOp(ref.component("persistence"), "aof_flush") {
    title = "AOF write and fsync flush"
    interface = ref.interface("aof_format")
    executor = "main_loop"
    commits = [
        ext.RedisCommit {
            kind = "write"
            durability = "page_cache"
            recovery = "Retry EINTR/short writes in aofWrite(); on residual short write call ftruncate(aof_fd, aof_last_incr_size); if ftruncate fails advance offsets and sdsrange unwritten tail; under always exit(1), under everysec/no set aof_last_write_status=C_ERR and reject writes with MISCONF"
        }
        ext.RedisCommit {
            kind = "fsync"
            durability = "media"
            recovery = "Under always run redis_fsync() inline on main_loop and exit(1) on error; under everysec hand off to bio via aof_background_fsync; skipped when no-appendfsync-on-rewrite=yes and a child is active or policy=no"
        }
    ]
    statement = "Writes volatile aof_buf to the active INCR file (page_cache) and enforces appendfsync durability (inline media sync or bio handoff) before replies leave."
    reads = [ref.component("persistence").state("aof_buffer")]
    writes = [ref.component("persistence").state("aof_buffer"), ref.component("persistence").state("aof_files")]
    calls = [ref.component("persistence").operation("aof_background_fsync")]
    when = [ael.ConfigGate { config = ref.component("persistence").config("appendonly"), any_of = ["yes"] }]
    pre = [
        "Called on main_loop with valid open server.aof_fd before any client reply for this iteration is written to sockets."
        "Under appendfsync=always, no-appendfsync-on-rewrite must be no for strict media durability during child rewrites."
    ]
    post = [
        "On full write, aof_current_size and aof_last_incr_size advance, aof_buf is cleared, and aof_last_write_status resets to C_OK."
        "Under appendfsync=always, redis_fsync() completes to media on main_loop before replies are flushed."
        "Under appendfsync=everysec, fdatasync is handed off to the bio worker at most once per second once no prior fsync is pending."
    ]
    errors = {
        WriteOrFsyncErrorAlways = "exit(1): acknowledged or reply-buffered writes cannot be rolled back, so Redis terminates instead of violating appendfsync=always."
        WriteErrorEverysecOrNo = "Sets aof_last_write_status=C_ERR (triggering -MISCONF on client writes) and retains unwritten bytes in aof_buf for retry on the next beforeSleep."
        ShortWriteTruncateFail = "Logs warning, advances aof_current_size/aof_last_incr_size by nwritten, trims written prefix via sdsrange, and relies on aof-load-truncated on restart."
    }
    effects = { has = ["io", "blocking"] }
    preserves = [ref.invariant("aof_always_durable")]
}

impl.Bind(ref.component("persistence").operation("aof_flush")) {
    code = [
        impl.symbol("flushAppendOnlyFile", file = "src/aof.c", purpose = "Invoked in beforeSleep before reply writes; under everysec postpones writes up to 2s (counting aof_delayed_fsync) when bio fsync is busy and force==0, and triggers due everysec fsync even when aof_buf is empty if aof_fsync_offset != aof_current_size.")
        impl.symbol("aofWrite", file = "src/aof.c", purpose = "Retries EINTR/short write(2) loops to aof_fd; aof_buf is cleared only on success while everysec/no retains unwritten bytes for retry.")
    ]
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Verifies AOF flush, appendfsync policies, delayed-fsync behavior, and write-error MISCONF.")]
}

ext.RedisOp(ref.component("persistence"), "aof_background_fsync") {
    title = "AOF background bio fsync"
    interface = ref.interface("aof_format")
    executor = "bio"
    handoff_from = "main_loop"
    commits = [
        ext.RedisCommit {
            kind = "fsync"
            durability = "media"
            recovery = "Bio worker logs error and sets atomic aof_bio_fsync_status=C_ERR and aof_bio_fsync_errno without retrying; main_loop surfaces MISCONF on subsequent client writes"
        }
    ]
    statement = "Submits an asynchronous fdatasync job on server.aof_fd from main_loop to the dedicated BIO_AOF_FSYNC thread under appendfsync=everysec."
    writes = [ref.component("persistence").state("aof_files")]
    calls = [ref.component("background_jobs").operation("submit_job")]
    when = [
        ael.ConfigGate { config = ref.component("persistence").config("appendonly"), any_of = ["yes"] }
        ael.ConfigGate { config = ref.component("persistence").config("appendfsync"), any_of = ["everysec"] }
    ]
    pre = [
        "aof_fd is open and no BIO_AOF_FSYNC job is currently pending (checked via aofFsyncInProgress())."
        "aof_buf bytes up to aof_current_size have already been written to OS page cache."
    ]
    post = ["BIO_AOF_FSYNC worker invokes redis_fsync(fd) in FIFO order and updates atomic aof_bio_fsync_status."]
    errors = {
        BioFsyncError = "Records C_ERR and errno in atomic server fields; does not crash the server, and subsequent writes fail with -MISCONF until cleared."
    }
    effects = { has = ["io", "blocking"] }
}

impl.Bind(ref.component("persistence").operation("aof_background_fsync")) {
    code = [
        impl.symbol("aof_background_fsync", file = "src/aof.c", purpose = "Enqueues an asynchronous BIO_AOF_FSYNC fdatasync job to decouple disk sync latency from main_loop.")
        impl.symbol("aofFsyncInProgress", file = "src/aof.c", purpose = "Queries bioPendingJobsOfType(BIO_AOF_FSYNC) so flushAppendOnlyFile avoids write(2) stalls for up to 2s.")
    ]
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Tests appendfsync=everysec background bio fsync completion and error handling.")]
}

ext.RedisOp(ref.component("persistence"), "aof_toggle") {
    title = "AOF runtime enable/disable"
    executor = "main_loop"
    statement = "Starts or stops AOF at runtime: enabling enters AOF_WAIT_REWRITE and triggers rewrite; disabling forces flush+fsync, closes fd, and kills any rewrite child."
    writes = [ref.component("persistence").state("aof_files")]
    calls = [ref.component("persistence").operation("aof_rewrite"), ref.component("persistence").operation("aof_flush")]
    pre = ["startAppendOnly requires aof_state == AOF_OFF; stopAppendOnly requires aof_state != AOF_OFF."]
    post = [
        "On enable: aof_state becomes AOF_WAIT_REWRITE and either starts rewrite immediately or sets aof_rewrite_scheduled if another child or EXEC is active."
        "On disable: aof_buf is flushed and fsynced, aof_fd closed, rewrite child killed, and aof_state set to AOF_OFF."
    ]
    errors = {
        StartRewriteFailed = "Reverts aof_state to AOF_OFF and returns C_ERR if opening new INCR or forking fails."
    }
    effects = { has = ["io", "blocking"] }
}

impl.Bind(ref.component("persistence").operation("aof_toggle")) {
    code = [
        impl.symbol("startAppendOnly", file = "src/aof.c", purpose = "Transitions AOF_OFF -> AOF_WAIT_REWRITE and starts or schedules the initial rewrite.")
        impl.symbol("stopAppendOnly", file = "src/aof.c", purpose = "Forces final flush+fsync, closes aof_fd, kills any rewrite child, and transitions to AOF_OFF.")
    ]
    verified_by = [impl.file("tests/unit/aofrw.tcl", purpose = "Verifies runtime appendonly toggling and rewrite scheduling.")]
}

ext.RedisOp(ref.component("persistence"), "aof_rewrite") {
    title = "AOF background rewrite"
    interface = ref.interface("aof_format")
    executor = "forked_child"
    handoff_from = "main_loop"
    commits = [
        ext.RedisCommit {
            kind = "write"
            durability = "page_cache"
            recovery = "Child writes temp-rewriteaof-bg-<pid>.aof; on any write/fsync failure exits 1 and parent unlinks temp file leaving old BASE and new INCR intact"
        }
        ext.RedisCommit {
            kind = "fsync"
            durability = "media"
            recovery = "Child fsyncs temp BASE before exit(0); parent refuses publication on non-zero exit or signal"
        }
    ]
    statement = "Flushes aof_buf, atomically opens and persists a new INCR file, and forks a child that writes and fsyncs a compact temp BASE (RDB preamble or RESP)."
    writes = [ref.component("persistence").state("aof_files"), ref.component("persistence").state("aof_manifest")]
    calls = [
        ref.component("server").operation("fork_child")
        ref.component("persistence").operation("aof_flush")
        ref.component("persistence").operation("aof_manifest_persist")
    ]
    pre = [
        "No exclusive fork child is active (hasActiveChildProcess() == 0); BGREWRITEAOF schedules instead if a child or EXEC is active."
        "appenddirname exists or can be created."
    ]
    post = [
        "Parent appends exclusively to the newly opened INCR file registered in the persisted manifest."
        "Forked child writes a frozen COW snapshot to temp-rewriteaof-bg-<pid>.aof, fsyncs it, sends COW stats, and exits 0."
    ]
    errors = {
        OpenIncrFailed = "openNewIncrAofForAppend() rolls back temp_am and closes newfd before returning C_ERR; prior INCR remains active."
        ForkFailed = "Sets aof_lastbgrewrite_status=C_ERR and returns C_ERR; the newly opened INCR stays valid in the manifest and continues accepting writes."
    }
    effects = { has = ["io", "blocking"] }
    preserves = [ref.invariant("single_snapshot_child")]
}

impl.Bind(ref.component("persistence").operation("aof_rewrite")) {
    code = [
        impl.symbol("rewriteAppendOnlyFileBackground", file = "src/aof.c", purpose = "Coordinates pre-fork INCR rotation, exclusive child fork, and child temp BASE write+fsync.")
        impl.symbol("rewriteAppendOnlyFileRio", file = "src/aof.c", purpose = "Serializes the frozen COW dataset into a temp BASE file (RDB preamble or RESP commands) inside the child.")
        impl.symbol("openNewIncrAofForAppend", file = "src/aof.c", purpose = "Opens a new INCR file and persists the updated manifest before fork so parent appends bypass the legacy rewrite diff buffer.")
        impl.symbol("aofRewriteLimited", file = "src/aof.c", purpose = "Applies exponential backoff after repeated background rewrite failures.")
    ]
    verified_by = [
        impl.file("tests/unit/aofrw.tcl", purpose = "Verifies BGREWRITEAOF concurrency, backoff, and dataset equivalence.")
        impl.file("tests/integration/aof-multi-part.tcl", purpose = "Verifies multi-part BASE/INCR rotation, crash recovery, and manifest atomicity.")
    ]
}

ext.RedisOp(ref.component("persistence"), "aof_rewrite_done") {
    title = "AOF rewrite publication"
    interface = ref.interface("aof_format")
    executor = "main_loop"
    handoff_from = "forked_child"
    commits = [
        ext.RedisCommit {
            kind = "rename"
            durability = "media"
            recovery = "If rename(temp BASE -> new BASE) fails, temp_am is freed and temp file unlinked; prior BASE + all INCRs remain authoritative"
        }
        ext.RedisCommit {
            kind = "rename"
            durability = "media"
            recovery = "If persistAofManifest(temp_am) fails, newly renamed BASE is background-unlinked and old server.aof_manifest stays authoritative"
        }
    ]
    statement = "On child exit 0 renames temp BASE into appenddirname, marks superseded BASE/INCR as history in temp_am, atomically persists the manifest, swaps in-memory manifest, then unlinks history in bio."
    reads = [ref.component("persistence").state("aof_manifest")]
    writes = [ref.component("persistence").state("aof_files"), ref.component("persistence").state("aof_manifest")]
    calls = [ref.component("persistence").operation("aof_manifest_persist"), ref.component("background_jobs").operation("submit_job")]
    pre = ["Invoked on main_loop from checkChildrenDone() after waitpid reaps CHILD_TYPE_AOF with non-NULL server.aof_manifest."]
    post = [
        "server.aof_manifest swaps to temp_am only after persistAofManifest() succeeds; if aof_state was AOF_WAIT_REWRITE it transitions to AOF_ON."
        "aof_selected_db resets to -1 so the next feedAppendOnlyFile() emits SELECT."
        "On child failure while in AOF_WAIT_REWRITE, aof_rewrite_scheduled is re-armed for automatic retry."
    ]
    errors = {
        ChildAbortOrSignal = "Temp BASE unlinked; prior BASE and all INCR files stay authoritative in the unchanged manifest; aof_lastbgrewrite_status=C_ERR unless SIGUSR1."
        BaseRenameFailed = "Temp manifest discarded and temp BASE removed; prior manifest unchanged."
        ManifestPersistFailed = "New BASE file background-unlinked, temp_am freed, prior manifest remains authoritative."
    }
    effects = { has = ["io", "blocking"] }
    preserves = [ref.invariant("atomic_durable_file_replace")]
}

impl.Bind(ref.component("persistence").operation("aof_rewrite_done")) {
    code = [
        impl.symbol("backgroundRewriteDoneHandler", file = "src/aof.c", purpose = "Publishes new BASE and manifest on child exit 0; on child failure or signal (except whitelisted SIGUSR1) sets aof_lastbgrewrite_status=C_ERR, removes temp files, and keeps the old BASE + INCRs authoritative.")
        impl.symbol("markRewrittenIncrAofAsHistory", file = "src/aof.c", purpose = "Moves superseded BASE and pre-fork INCR entries into temp_am's history list prior to manifest persistence.")
        impl.symbol("aofDelHistoryFiles", file = "src/aof.c", purpose = "Unlinks superseded history files in bio strictly after the updated manifest is durable on disk.")
    ]
    verified_by = [impl.file("tests/integration/aof-multi-part.tcl", purpose = "Verifies atomic manifest publication, child-failure rollback, and deferred history cleanup.")]
}

ext.RedisOp(ref.component("persistence"), "aof_manifest_persist") {
    title = "AOF manifest atomic persist"
    interface = ref.interface("aof_format")
    executor = "main_loop"
    commits = [
        ext.RedisCommit {
            kind = "write"
            durability = "page_cache"
            recovery = "Loop on EINTR in writeAofManifestFile(); on error close fd and return C_ERR leaving live manifest untouched"
        }
        ext.RedisCommit {
            kind = "fsync"
            durability = "media"
            recovery = "If redis_fsync(tmp_fd) fails, skip rename and return C_ERR so live manifest stays untouched"
        }
        ext.RedisCommit {
            kind = "rename"
            durability = "media"
            recovery = "Atomic rename(tmp_manifest, live_manifest) publishes the new file set in one filesystem operation"
        }
    ]
    statement = "Serializes an aofManifest to a temporary file, writes all bytes, fdatasyncs to media, and atomically renames it over the live manifest."
    writes = [ref.component("persistence").state("aof_manifest"), ref.component("persistence").state("aof_files")]
    pre = ["Caller passes a validated aofManifest with am->dirty != 0 and appenddirname already created."]
    post = ["Live manifest file reflects the serialized BASE/INCR/HISTORY list on durable media and am->dirty clears to 0."]
    errors = {
        OpenWriteFsyncOrRenameErr = "Returns C_ERR without replacing the previous manifest; callers abort or exit(1) at startup."
    }
    effects = { has = ["io", "blocking"] }
    preserves = [ref.invariant("atomic_durable_file_replace")]
}

impl.Bind(ref.component("persistence").operation("aof_manifest_persist")) {
    code = [
        impl.symbol("persistAofManifest", file = "src/aof.c", purpose = "Serializes a dirty aofManifest to text and clears am->dirty only after writeAofManifestFile() succeeds.")
        impl.symbol("writeAofManifestFile", file = "src/aof.c", purpose = "Writes manifest bytes to a temp file, fdatasyncs to media, and atomically renames over the live manifest.")
    ]
    verified_by = [impl.file("tests/integration/aof-multi-part.tcl", purpose = "Verifies atomic temp-file fsync+rename manifest durability.")]
}

ext.RedisOp(ref.component("persistence"), "aof_load") {
    title = "AOF startup replay"
    interface = ref.interface("aof_format")
    executor = "main_loop"
    statement = "Upgrades a legacy single-file AOF if present, loads the manifest, and replays the BASE (RDB preamble or RESP) and each INCR file in sequence."
    reads = [ref.component("persistence").state("aof_files"), ref.component("persistence").state("aof_manifest")]
    writes = [ref.component("keyspace").state("keyspace")]
    calls = [ref.component("persistence").operation("rdb_load")]
    pre = ["Invoked at boot from loadDataFromDisk() only when appendonly=yes (aof_state == AOF_ON)."]
    post = ["Keyspace reflects the BASE plus all ordered INCR files; aofOpenIfNeededOnServerStart() then opens the last INCR with O_APPEND."]
    errors = {
        AOF_NOT_EXIST = "Manifest has no BASE or INCR entries; server starts with an empty dataset."
        AOF_FAILED = "Malformed manifest, missing listed file, bad RESP/RDB syntax, or truncated non-last file: boot aborts with exit(1)."
        AOF_TRUNCATED = "Final file ends mid-command: ftruncated and loaded if aof-load-truncated=yes, otherwise fatal exit(1)."
    }
    effects = { has = ["io", "blocking", "allocates"] }
    satisfies = [ref.requirement("durable_persistence")]
    preserves = [ref.invariant("atomic_durable_file_replace"), ref.invariant("corrupt_payload_never_crashes")]
}

impl.Bind(ref.component("persistence").operation("aof_load")) {
    code = [
        impl.symbol("loadAppendOnlyFiles", file = "src/aof.c", purpose = "Replays BASE then ordered INCR files; permits tail truncation (aof-load-truncated=yes) only on the final file while treating any missing, corrupt, or truncated non-last file as fatal.")
        impl.symbol("loadSingleAppendOnlyFile", file = "src/aof.c", purpose = "Replays one RDB-preamble or RESP AOF part through a fake client and truncates mid-command tails when permitted.")
        impl.symbol("aofLoadManifestFromDisk", file = "src/aof.c", purpose = "Parses the manifest into BASE, INCR, and HISTORY lists at startup.")
        impl.symbol("aofUpgradePrepare", file = "src/aof.c", purpose = "Performs restartable migration of a legacy single appendonly.aof into the multi-part manifest layout.")
        impl.symbol("aofOpenIfNeededOnServerStart", file = "src/aof.c", purpose = "Opens the last INCR file with O_APPEND once startup replay succeeds.")
    ]
    verified_by = [
        impl.file("tests/integration/aof-multi-part.tcl", purpose = "Verifies multi-part boot replay, legacy upgrade, and truncation rules across BASE/INCR files.")
        impl.file("tests/integration/aof.tcl", purpose = "Verifies single-file and tail-truncation AOF replay behavior.")
    ]
}

ext.RedisOp(ref.component("persistence"), "rdb_save") {
    title = "RDB snapshot save"
    interface = ref.interface("rdb_format")
    executor = "forked_child"
    handoff_from = "main_loop"
    commits = [
        ext.RedisCommit {
            kind = "write"
            durability = "page_cache"
            recovery = "Writes to temp-<pid>.rdb; on I/O error unlinks temp file and returns C_ERR leaving live dump.rdb intact"
        }
        ext.RedisCommit {
            kind = "fsync"
            durability = "media"
            recovery = "fflush + redis_fsync(fileno(fp)) before rename; failure unlinks temp file and leaves prior dump.rdb intact"
        }
        ext.RedisCommit {
            kind = "rename"
            durability = "media"
            recovery = "Atomic rename(temp-<pid>.rdb, filename) swaps snapshot in one operation"
        }
    ]
    statement = "Serializes all databases, functions, module aux data, and replication aux fields to temp-<pid>.rdb, fsyncs to media, and atomically renames it into place."
    reads = [ref.component("keyspace").state("keyspace")]
    writes = [ref.component("persistence").state("rdb_file")]
    pre = ["Invoked either inline (SAVE/shutdown) on main_loop or inside a COW forked_child with frozen keyspace."]
    post = ["On success server.dirty resets to 0 and lastbgsave_status=C_OK; on failure temp file is unlinked and prior RDB remains untouched."]
    errors = {
        SaveIOError = "Returns C_ERR and unlinks temp-<pid>.rdb; lastbgsave_status becomes C_ERR."
    }
    effects = { has = ["io", "blocking"] }
    preserves = [ref.invariant("atomic_durable_file_replace")]
}

impl.Bind(ref.component("persistence").operation("rdb_save")) {
    code = [
        impl.symbol("rdbSave", file = "src/rdb.c", purpose = "Writes temp-<pid>.rdb, flushes and fsyncs to media, then atomically renames over filename.")
        impl.symbol("rdbSaveRio", file = "src/rdb.c", purpose = "Streams RDB header, aux fields, databases, functions, module aux, and CRC64 trailer to any rio target.")
    ]
    verified_by = [impl.file("tests/integration/rdb.tcl")]
}

ext.RedisCommand(ref.component("persistence"), "rdb_bgsave") {
    title = "BGSAVE command"
    interface = ref.interface("resp_protocol")
    arity = -1
    flags = ["admin", "noscript", "no_prop_ok"]
    acl = ["@admin", "@slow", "@dangerous"]
    statement = "Forks an exclusive child running rdb_save to disk (or streaming RDB to replica sockets for diskless sync) and handles child exit."
    calls = [ref.component("server").operation("fork_child"), ref.component("persistence").operation("rdb_save")]
    pre = ["No exclusive fork child is active (unless BGSAVE SCHEDULE defers until active AOF rewrite completes)."]
    post = ["Child serializes COW dataset; backgroundSaveDoneHandler updates lastbgsave_status, lastsave, and waiting replicas."]
    errors = {
        ChildRunning = "Rejects concurrent BGSAVE without SCHEDULE when another child is active."
        ForkFailed = "Sets lastbgsave_status=C_ERR, enabling -MISCONF write refusal when stop-writes-on-bgsave-error=yes."
    }
    preserves = [ref.invariant("single_snapshot_child")]
}

impl.Bind(ref.component("persistence").operation("rdb_bgsave")) {
    code = [
        impl.symbol("rdbSaveBackground", file = "src/rdb.c")
        impl.symbol("backgroundSaveDoneHandler", file = "src/rdb.c")
        impl.symbol("rdbSaveToSlavesSockets", file = "src/rdb.c")
    ]
    verified_by = [impl.file("tests/integration/rdb.tcl"), impl.file("tests/unit/other.tcl")]
}

ext.RedisOp(ref.component("persistence"), "rdb_load") {
    title = "RDB snapshot load"
    interface = ref.interface("rdb_format")
    executor = "main_loop"
    statement = "Parses an RDB stream, validating magic, version, deep compact encodings, and CRC64 trailer, then inserts keys and restores replication aux fields."
    reads = [ref.component("persistence").state("rdb_file")]
    writes = [ref.component("keyspace").state("keyspace")]
    calls = [ref.component("libs").operation("validate_encoding")]
    pre = ["Called during boot, AOF preamble replay, full-sync replica load, or RESTORE with loading context flags set."]
    post = ["Dataset and replication aux metadata (repl-id, repl-offset) are populated and verified against CRC64 when rdbchecksum=yes."]
    errors = {
        BadVersion = "RDB version < 1 or > RDB_VERSION: fails with EINVAL."
        CorruptPayload = "Invalid length or failed encoding validation: rdbReportCorruptRDB aborts load (and server boot)."
        ChecksumMismatch = "CRC64 mismatch when rdbchecksum=yes: aborts load."
    }
    effects = { has = ["io", "blocking", "allocates"] }
    preserves = [ref.invariant("corrupt_payload_never_crashes")]
}

impl.Bind(ref.component("persistence").operation("rdb_load")) {
    code = [
        impl.symbol("rdbLoadRioWithLoadingCtx", file = "src/rdb.c", purpose = "Parses an RDB stream; drops expired keys only on standalone master loads while preserving them on replicas (master propagates DEL) and AOF preambles (later INCRs assume exact prior keys).")
        impl.symbol("rdbLoad", file = "src/rdb.c", purpose = "Opens dump.rdb and runs rdbLoadRioWithLoadingCtx during startup recovery.")
        impl.symbol("rdbLoadObject", file = "src/rdb.c", purpose = "Decodes one RDB value, invoking lpValidateIntegrity/ziplistValidateIntegrity per sanitize-dump-payload and converting legacy zipmap/ziplist blobs to listpack.")
    ]
    verified_by = [
        impl.file("tests/integration/rdb.tcl")
        impl.file("tests/integration/corrupt-dump.tcl")
        impl.file("tests/integration/convert-zipmap-hash-on-load.tcl")
    ]
}

ext.RedisOp(ref.component("persistence"), "offline_check") {
    title = "Offline RDB/AOF checkers"
    executor = "main_loop"
    statement = "redis-check-rdb and redis-check-aof validate (and for AOF optionally truncate) persistence files standalone without starting the server."
    pre = ["Invoked via argv[0] dispatch or DEBUG subcommand on an existing RDB/AOF file path."]
    post = ["Exits 0 on valid file; --fix on AOF truncates from the first corrupt command offset after confirmation."]
    errors = {
        CorruptFile = "Reports failing offset and exits non-zero."
    }
    effects = { has = ["io"] }
}

impl.Bind(ref.component("persistence").operation("offline_check")) {
    code = [impl.symbol("redis_check_rdb_main", file = "src/redis-check-rdb.c"), impl.symbol("redis_check_aof_main", file = "src/redis-check-aof.c")]
}

# --- Decisions -------------------------------------------------------------

ael.Decision("multi_part_aof") {
    title = "Multi-part AOF architecture"
    statement = "Split the AOF into a manifest-tracked BASE plus ordered INCR files instead of a single file rewritten with a parent-to-child diff buffer."
    rationale = "Opening a fresh INCR before fork eliminates the rewrite diff buffer, pipe IPC, and main-loop stall at rewrite end at the cost of directory-plus-manifest lifecycle management."
    governs = [ref.component("persistence"), ref.interface("aof_format"), ref.component("persistence").state("aof_files"), ref.component("persistence").state("aof_manifest")]
    assumes = [ref.assumption("rename_is_atomic")]
    rejected_alternatives = {
        single_file_with_rewrite_buffer = "Pre-7.0 design doubled memory for the diff buffer and blocked the main thread flushing accumulated diffs at rewrite completion."
    }
}

ael.Decision("aof_beats_rdb_at_boot") {
    title = "AOF precedence at boot"
    statement = "When appendonly is yes, boot loads exclusively from the AOF and ignores dump.rdb."
    rationale = "The AOF is at least as fresh as any RDB under every fsync policy, avoiding ambiguous timestamp heuristics at the cost of slower startup without RDB preamble."
    governs = [ref.component("persistence"), ref.flow("startup_recovery")]
    rejected_alternatives = {
        newest_file_wins = "Comparing filesystem mtimes across RDB and AOF is unreliable across clock skew and could silently roll back acknowledged writes."
    }
}
