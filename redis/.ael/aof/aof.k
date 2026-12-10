import ael
import ael.impl
import ael.ref
import ext

ext.DiskFormat("aof_manifest_format") {
    format_version = "Redis 7 Multi-Part AOF Manifest v1"
    checksum = "none"
    compatibility = "forward-compatible line parser accepting >= 6 even key-value tokens; seamless upgrade from legacy single-file AOF"
    forward_compat_rule = "Each line is 'file <basename> seq <n> type <b|h|i>' (optional trailing k-v pairs ignored); at most one BASE entry precedes HISTORY and strictly monotonic INCR entries."
    title = "Multi-part AOF manifest file format"
    statement = "Line-oriented metadata manifest tracking the active BASE snapshot, ordered INCR append logs, and pending-GC HISTORY files inside appenddirname."
    preserves = [ref.invariant("aof_manifest_atomic_and_monotonic")]
}

ext.DiskFormat("aof_stream_format") {
    format_version = "RESP2 command stream + optional RDB v10 preamble + #TS annotations"
    checksum = "delegated"
    compatibility = "backward-compatible with legacy RESP-only and RDB-preamble AOF files"
    forward_compat_rule = "Files starting with 'REDIS' delegate preamble decoding to RDB v10 before replaying trailing RESP commands; '#' comment lines carry timestamp annotations (#TS:<unix>) skipped during replay."
    title = "AOF command and hybrid RDB-preamble stream format"
    statement = "Append-only sequence of RESP-encoded write commands optionally prefixed by a binary RDB base image and interleaved with #TS annotations."
    preserves = [ref.invariant("aof_multi_exec_replay_atomicity")]
}

ael.Config(ref.component("aof"), "appendfsync") {
    set_at = "dynamic"
    values = ["always", "everysec", "no"]
    default = "everysec"
    title = "AOF fsync policy (appendfsync)"
    statement = "Selects whether flushAppendOnlyFile calls synchronous fdatasync/fsync before replying (always), offloads fsync once per second to BIO (everysec), or leaves flushing to the OS (no)."
}

ael.Config(ref.component("aof"), "aof_use_rdb_preamble") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "RDB preamble in AOF base files (aof-use-rdb-preamble)"
    statement = "Controls whether AOF rewrites emit a compact binary RDB base file via rdbSaveRio or pure RESP commands via rewriteAppendOnlyFileRio."
}

ael.Config(ref.component("aof"), "aof_load_truncated") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "Truncate final AOF on unexpected EOF (aof-load-truncated)"
    statement = "Controls whether startup replay truncates a partial trailing command or incomplete MULTI/EXEC in the final AOF file instead of aborting boot."
}

ael.Config(ref.component("aof"), "no_appendfsync_on_rewrite") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
    title = "Skip AOF fsync while child active (no-appendfsync-on-rewrite)"
    statement = "When yes, flushAppendOnlyFile skips fsync while any BGSAVE or BGREWRITEAOF child is running to avoid disk-contention latency spikes."
}

ael.Config(ref.component("aof"), "aof_rewrite_incremental_fsync") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "yes"
    title = "Incremental autosync during AOF rewrite (aof-rewrite-incremental-fsync)"
    statement = "Enables rioSetAutoSync(REDIS_AUTOSYNC_BYTES) during AOF rewrite child writes to smooth disk writeback."
}

ael.Config(ref.component("aof"), "aof_disable_auto_gc") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
    title = "Disable automatic HISTORY AOF cleanup (aof-disable-auto-gc)"
    statement = "When yes, superseded HISTORY AOF files remain on disk and in the manifest after successful rewrites instead of being unlinked."
}

ael.Config(ref.component("aof"), "aof_timestamp_enabled") {
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
    title = "Emit AOF timestamp annotations (aof-timestamp-enabled)"
    statement = "When yes, feedAppendOnlyFile emits '#TS:<unixtime>' comments enabling point-in-time recovery via redis-check-aof --truncate-to-timestamp."
}

ael.Invariant("aof_durable_before_reply_always") {
    category = "safety"
    title = "Under appendfsync=always, writes are fsynced before client reply or process exits"
    statement = "When appendfsync=always and no-appendfsync-on-rewrite=no, flushAppendOnlyFile writes and synchronously fsyncs server.aof_buf before the event loop sends client replies; any write or fsync failure exits(1) immediately rather than acknowledging unpersisted state."
    scope = [ref.component("aof"), ref.component("ae")]
    when = [
        ael.ConfigGate { config = ref.component("aof").config("appendfsync"), any_of = ["always"] }
        ael.ConfigGate { config = ref.component("aof").config("no_appendfsync_on_rewrite"), any_of = ["no"] }
    ]
    assumes = [ref.assumption("fsync_persists_to_media")]
}

ael.Invariant("aof_manifest_atomic_and_monotonic") {
    category = "safety"
    title = "AOF manifest updates are atomic and enforce strictly monotonic INCR sequences"
    statement = "persistAofManifest writes a temp manifest file, calls redis_fsync, and atomically rename(2)s it over the live manifest; aofLoadManifestFromDisk rejects empty manifests, duplicate BASE files, path traversal filenames, or non-monotonic sequence numbers."
    scope = [ref.component("aof")]
    assumes = [ref.assumption("fsync_persists_to_media"), ref.assumption("posix_rename_atomic_same_fs")]
}

ael.Invariant("aof_no_truncation_on_non_final_part") {
    category = "safety"
    title = "Unexpected EOF truncation is permitted only on the final manifest AOF file"
    statement = "Even when aof-load-truncated=yes, loadAppendOnlyFiles treats a missing file or a truncated non-final BASE/INCR file as fatal AOF_FAILED so silent mid-history data gaps cannot occur."
    scope = [ref.component("aof")]
}

ael.Invariant("aof_multi_exec_replay_atomicity") {
    category = "safety"
    title = "Incomplete MULTI without EXEC at EOF rolls back to valid_before_multi"
    statement = "If loadSingleAppendOnlyFile hits EOF while fakeClient is inside CLIENT_MULTI, it resets valid_up_to to valid_before_multi and truncates (when aof-load-truncated=yes) or aborts rather than applying a partial transaction."
    scope = [ref.component("aof")]
}

ael.Invariant("aof_replay_no_feedback_or_blocking") {
    category = "safety"
    title = "AOF startup replay suppresses re-appending and forbids client blocking"
    statement = "loadSingleAppendOnlyFile temporarily sets server.aof_state=AOF_OFF and executes replayed commands through a fake client flagged CLIENT_DENY_BLOCKING (asserting no reply and no CLIENT_BLOCKED state)."
    scope = [ref.component("aof")]
}

ael.State(ref.component("aof"), "aof_state_machine") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["off", "wait_rewrite", "on"]
    transitions = [
        ael.Transition {
            from = "off"
            to = "wait_rewrite"
            via = [ref.component("aof").operation("rewrite_aof_background")]
            condition = "CONFIG SET appendonly yes enabled AOF; awaiting initial base rewrite"
        }
        ael.Transition {
            from = "wait_rewrite"
            to = "on"
            via = [ref.component("aof").operation("background_rewrite_done")]
            condition = "initial BGREWRITEAOF child succeeded and manifest persisted"
        }
        ael.Transition {
            from = "on"
            to = "off"
            via = [ref.component("aof").operation("background_rewrite_done")]
            condition = "stopAppendOnly flushed/fsynced/closed aof_fd and killed any rewrite child"
        }
    ]
    title = "AOF enablement state machine (server.aof_state)"
    statement = "Tracks whether AOF logging is disabled (AOF_OFF), awaiting an initial base snapshot (AOF_WAIT_REWRITE), or actively appending (AOF_ON)."
    preserves = [ref.invariant("aof_replay_no_feedback_or_blocking")]
}

ael.State(ref.component("aof"), "aof_manifest") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["absent", "clean", "dirty"]
    transitions = [
        ael.Transition {
            from = "absent"
            to = "clean"
            via = [ref.component("aof").operation("load_aof_files")]
            condition = "manifest loaded from disk or initialized during legacy single-file AOF upgrade"
        }
        ael.Transition {
            from = "clean"
            to = "dirty"
            via = [ref.component("aof").operation("open_new_incr_aof"), ref.component("aof").operation("background_rewrite_done")]
            condition = "cloned temp manifest updated with new INCR, new BASE, or HISTORY entries"
        }
        ael.Transition {
            from = "dirty"
            to = "clean"
            via = [ref.component("aof").operation("open_new_incr_aof"), ref.component("aof").operation("background_rewrite_done")]
            condition = "temp_<manifest> written, redis_fsynced, and atomically renamed over live manifest"
        }
    ]
    title = "Multi-part AOF manifest (server.aof_manifest)"
    statement = "Authoritative ordered index of the single BASE snapshot, active INCR sequence files, and superseded HISTORY files."
    preserves = [ref.invariant("aof_manifest_atomic_and_monotonic")]
}

ael.State(ref.component("aof"), "aof_write_buffer") {
    form = "log"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["empty", "buffered", "postponed", "write_error"]
    transitions = [
        ael.Transition {
            from = "empty"
            to = "buffered"
            via = [ref.component("aof").operation("feed_aof")]
            condition = "write command serialized into server.aof_buf while AOF_ON or CHILD_TYPE_AOF"
        }
        ael.Transition {
            from = "buffered"
            to = "empty"
            via = [ref.component("aof").operation("flush_aof")]
            condition = "aofWrite wrote full buffer to server.aof_fd"
        }
        ael.Transition {
            from = "buffered"
            to = "postponed"
            via = [ref.component("aof").operation("flush_aof")]
            condition = "appendfsync=everysec, !force, and BIO fsync still running for < 2 seconds"
        }
        ael.Transition {
            from = "postponed"
            to = "empty"
            via = [ref.component("aof").operation("flush_aof")]
            condition = "BIO fsync finished, 2-second grace window elapsed, or force=1"
        }
        ael.Transition {
            from = "buffered"
            to = "write_error"
            via = [ref.component("aof").operation("flush_aof")]
            condition = "non-always write error or short write (sets aof_last_write_status=C_ERR, attempts ftruncate rollback)"
        }
        ael.Transition {
            from = "write_error"
            to = "empty"
            via = [ref.component("aof").operation("flush_aof")]
            condition = "subsequent write succeeded and cleared aof_last_write_status"
        }
    ]
    title = "In-memory AOF accumulation buffer (server.aof_buf)"
    statement = "Accumulates RESP-encoded mutations executed during one event-loop tick until flushed to the active INCR file before replying."
    preserves = [ref.invariant("aof_durable_before_reply_always")]
}

ael.State(ref.component("aof"), "aof_files") {
    form = "log"
    persistence = "disk"
    access = "owner_only"
    concurrency = "append_only"
    phases = ["none", "active_incr", "rewriting", "truncated"]
    transitions = [
        ael.Transition {
            from = "none"
            to = "active_incr"
            via = [ref.component("aof").operation("open_new_incr_aof"), ref.component("aof").operation("load_aof_files")]
            condition = "active INCR file opened for appending in appenddirname"
        }
        ael.Transition {
            from = "active_incr"
            to = "rewriting"
            via = [ref.component("aof").operation("rewrite_aof_background")]
            condition = "new INCR opened and BGREWRITEAOF child forked to build temp BASE"
        }
        ael.Transition {
            from = "rewriting"
            to = "active_incr"
            via = [ref.component("aof").operation("background_rewrite_done")]
            condition = "new BASE atomically installed and old files moved to HISTORY, or rewrite child killed/reaped"
        }
        ael.Transition {
            from = "active_incr"
            to = "truncated"
            via = [ref.component("aof").operation("load_aof_files")]
            condition = "unexpected EOF or incomplete MULTI on final AOF truncated under aof-load-truncated=yes"
        }
        ael.Transition {
            from = "truncated"
            to = "active_incr"
            via = [ref.component("aof").operation("open_new_incr_aof"), ref.component("aof").operation("flush_aof")]
            condition = "server resumed appending after truncating final AOF"
        }
    ]
    title = "On-disk BASE, INCR, and HISTORY AOF files"
    statement = "Multi-part AOF files stored under appenddirname; new mutations append exclusively to the latest INCR file while rewrites produce a replacement BASE file."
    preserves = [ref.invariant("aof_no_truncation_on_non_final_part"), ref.invariant("aof_multi_exec_replay_atomicity")]
}

ext.RedisOp(ref.component("aof"), "feed_aof") {
    interface = ref.interface("aof_stream_format")
    exec_context = "main_thread"
    durability_stage = "memory_buffer"
    title = "Serialize write command into aof_buf without disk I/O"
    statement = "Emits optional #TS annotation and SELECT when dictid changes, formats argv as RESP, and appends to server.aof_buf without touching disk."
    reads = [ref.component("aof").state("aof_state_machine")]
    writes = [ref.component("aof").state("aof_write_buffer")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    post = ["Serialized command sits in server.aof_buf pending beforeSleep flushAppendOnlyFile."]
}

ext.RedisOp(ref.component("aof"), "flush_aof") {
    interface = ref.interface("aof_stream_format")
    exec_context = "main_thread"
    handoff_to = "bio_worker"
    handoff_channel = "bioCreateFsyncJob(server.aof_fd) -> BIO_AOF_FSYNC queue (when appendfsync=everysec)"
    durability_stage = "fsynced"
    commits = "Writes server.aof_buf via EINTR-retrying aofWrite to server.aof_fd; under appendfsync=always synchronously calls redis_fsync before client reply; under everysec enqueues BIO_AOF_FSYNC (postponing writes up to 2s while a prior BIO fsync runs unless force=1)."
    rollback_on_error = "On short write, calls ftruncate(aof_fd, aof_last_incr_size) to strip partial trailing bytes. Under appendfsync=always, any write or redis_fsync error calls exit(1) immediately. Under everysec/no, sets aof_last_write_status=C_ERR (blocking new writes) and preserves unsent bytes in aof_buf for retry (trimming only un-truncated partial bytes)."
    title = "Flush aof_buf to disk and enforce appendfsync durability"
    statement = "Flushes server.aof_buf to the active INCR file before replying to clients, executing synchronous fdatasync (always), BIO-offloaded fsync with 2s postpone window (everysec), or OS-buffered write (no)."
    calls = [ref.component("bio").operation("submit_job")]
    reads = [ref.component("aof").state("aof_write_buffer")]
    writes = [ref.component("aof").state("aof_write_buffer"), ref.component("aof").state("aof_files")]
    effects = ["io", "blocking"]
    errors = {
        AlwaysExit = "Under appendfsync=always, any write or redis_fsync error exits(1) immediately to uphold zero-loss ack contract."
        DeferredWriteError = "Under everysec/no, failed/partial writes set aof_last_write_status=C_ERR and attempt ftruncate rollback."
    }
    preserves = [ref.invariant("aof_durable_before_reply_always")]
}

ext.RedisOp(ref.component("aof"), "open_new_incr_aof") {
    interface = ref.interface("aof_manifest_format")
    exec_context = "main_thread"
    handoff_to = "bio_worker"
    handoff_channel = "bioCreateCloseJob(old server.aof_fd) -> BIO_CLOSE_FILE queue"
    durability_stage = "atomic_rename"
    commits = "Opens next-sequence INCR file, formats cloned temp manifest to temp_<manifest>, calls redis_fsync, atomically rename(2)s over live manifest, and swaps server.aof_fd and server.aof_manifest."
    rollback_on_error = "If open() or persistAofManifest() fails, closes newfd, frees temp_am, and returns C_ERR without mutating server.aof_fd, server.aof_last_incr_size, or live manifest."
    title = "Atomically rotate active INCR AOF file and persist manifest"
    statement = "Creates a new INCR AOF file and atomically updates the on-disk manifest via temp-file + fsync + rename before swapping server.aof_fd and offloading the old fd close to BIO."
    calls = [ref.component("bio").operation("submit_job")]
    reads = [ref.component("aof").state("aof_manifest")]
    writes = [ref.component("aof").state("aof_manifest"), ref.component("aof").state("aof_files")]
    effects = ["io", "blocking", "allocates"]
    preserves = [ref.invariant("aof_manifest_atomic_and_monotonic")]
}

ext.RedisOp(ref.component("aof"), "rewrite_aof_background") {
    interface = ref.interface("aof_stream_format")
    exec_context = "main_or_fork_child"
    handoff_to = "fork_child"
    handoff_channel = "redisFork(CHILD_TYPE_AOF) -> temp-rewriteaof-bg-<pid>.aof + child_info_pipe COW metrics"
    durability_stage = "atomic_rename"
    cow_safe = True
    commits = "Parent force-flushes aof_buf and atomically rotates to a new INCR file before fork; COW child writes RDB preamble (rdbSaveRio) or COW-safe RESP (rioWriteBulkObject) with autosync, fflush, fsync, fclose, and renames temp file to temp-rewriteaof-bg-<pid>.aof."
    rollback_on_error = "If fork fails, sets aof_lastbgrewrite_status=C_ERR while newly rotated INCR file continues logging safely; if child write/fsync/rename fails, unlinks temp file and exits(1); after 3+ accumulated INCRs from failed rewrites, aofRewriteLimited applies 1m..60m exponential backoff."
    title = "Rotate INCR file, fork AOF rewrite child, and write temp BASE"
    statement = "Guards single-child exclusivity, rotates to a fresh INCR file before fork, and runs the COW-safe child rewrite (RDB preamble or RESP commands) into a fsynced temp BASE file."
    calls = [
        ref.component("aof").operation("flush_aof")
        ref.component("aof").operation("open_new_incr_aof")
        ref.component("rio").operation("write_stream")
        ref.component("rdb").operation("save_disk")
    ]
    writes = [ref.component("aof").state("aof_files"), ref.component("aof").state("aof_state_machine")]
    effects = ["io", "blocking"]
    pre = ["hasActiveChildProcess() is false."]
    preserves = [ref.invariant("rdb_single_active_child")]
}

ext.RedisOp(ref.component("aof"), "background_rewrite_done") {
    interface = ref.interface("aof_manifest_format")
    exec_context = "main_thread"
    handoff_from = "fork_child"
    handoff_channel = "waitpid(CHILD_TYPE_AOF) + temp-rewriteaof-bg-<pid>.aof -> atomic manifest swap"
    durability_stage = "atomic_rename"
    commits = "On child exit 0, renames temp-rewriteaof-bg-<pid>.aof to new BASE inside appenddirname, marks prior BASE and pre-fork INCRs as HISTORY in temp_am, atomically persists manifest (temp + fsync + rename), promotes AOF_WAIT_REWRITE->AOF_ON, and unlinks HISTORY files unless aof-disable-auto-gc=yes."
    rollback_on_error = "If rename fails, frees temp_am and unlinks temp file leaving old manifest + INCRs intact. If persistAofManifest fails after rename, bg_unlinks the newly renamed BASE file and frees temp_am so prior BASE + INCRs remain authoritative. On non-SIGUSR1 child error, marks aof_lastbgrewrite_status=C_ERR and reschedules if AOF_WAIT_REWRITE."
    title = "Atomically install rewritten BASE AOF and reap/cancel rewrite child"
    statement = "Reaps CHILD_TYPE_AOF (or kills it via SIGUSR1 + waitpid during stopAppendOnly), atomically swaps the new BASE into the persisted manifest, garbage-collects HISTORY files, and transitions AOF_WAIT_REWRITE to AOF_ON."
    writes = [
        ref.component("aof").state("aof_manifest")
        ref.component("aof").state("aof_files")
        ref.component("aof").state("aof_state_machine")
    ]
    effects = ["io", "blocking"]
    preserves = [ref.invariant("aof_manifest_atomic_and_monotonic")]
}

ext.RedisOp(ref.component("aof"), "load_aof_files") {
    interface = ref.interface("aof_manifest_format")
    exec_context = "main_thread"
    durability_stage = "atomic_rename"
    commits = "Crash-restartably migrates any legacy single-file AOF (create appenddirname -> persist BASE seq 1 manifest -> rename legacy file), then replays BASE and ordered INCR files via CLIENT_DENY_BLOCKING fake client with aof_state=AOF_OFF."
    rollback_on_error = "Aborts startup on corrupt manifest, missing file, or truncated non-final BASE/INCR file. On the final AOF file only, rolls back incomplete MULTI to valid_before_multi and truncates via truncate(2) + lseek(SEEK_END) if aof-load-truncated=yes, else returns AOF_FAILED instructing offline redis-check-aof --fix."
    title = "Validate manifest, upgrade legacy AOF, and replay crash-recovery sequence"
    statement = "Loads and strictly validates the manifest, completes any interrupted legacy upgrade, replays BASE then ordered INCR files (delegating leading REDIS preambles to rdbLoadRio), and enforces final-file-only truncation and MULTI/EXEC atomicity."
    calls = [ref.component("rdb").operation("load_rio")]
    reads = [ref.component("aof").state("aof_manifest"), ref.component("aof").state("aof_files")]
    writes = [ref.component("aof").state("aof_manifest"), ref.component("aof").state("aof_files")]
    effects = ["io", "blocking", "allocates"]
    preserves = [
        ref.invariant("aof_manifest_atomic_and_monotonic")
        ref.invariant("aof_no_truncation_on_non_final_part")
        ref.invariant("aof_multi_exec_replay_atomicity")
        ref.invariant("aof_replay_no_feedback_or_blocking")
    ]
}

ael.Flow("aof_command_durability_pipeline") {
    mode = "pipeline"
    trigger = ref.component("aof").operation("feed_aof")
    title = "Write-command to AOF durability pipeline"
    statement = "Write commands serialize into aof_buf without disk I/O; before replying to clients, ae beforeSleep invokes flushAppendOnlyFile which writes to disk and fsyncs synchronously (always) or offloads to BIO (everysec)."
    steps = [
        ael.Step(ref.component("aof").operation("feed_aof")) {
            action = "Append RESP command (plus SELECT / #TS if needed) into server.aof_buf."
        }
        ael.Step(ref.component("aof").operation("flush_aof")) {
            action = "Write server.aof_buf to active INCR file before replying and enforce appendfsync policy."
        }
        ael.Step(ref.component("bio").operation("submit_job")) {
            action = "Under appendfsync=everysec, enqueue deferred fdatasync/fsync on BIO_AOF_FSYNC worker."
        }
    ]
    preserves = [ref.invariant("aof_durable_before_reply_always"), ref.invariant("ae_barrier_write_before_reply")]
}

ael.Flow("aof_multipart_rewrite_pipeline") {
    mode = "pipeline"
    trigger = ref.component("aof").operation("rewrite_aof_background")
    title = "Multi-part AOF background rewrite pipeline"
    statement = "Rotates to a new INCR file before forking so parent writes stream directly to disk with zero rewrite diff buffers, while the child builds a replacement BASE file installed atomically via the manifest."
    steps = [
        ael.Step(ref.component("aof").operation("open_new_incr_aof")) {
            action = "Open next-sequence INCR file, persist manifest, and offload closing old fd to BIO."
        }
        ael.Step(ref.component("aof").operation("rewrite_aof_background")) {
            action = "Fork CHILD_TYPE_AOF after flushing pre-fork buffer; child writes RDB preamble or RESP commands and fsyncs temp BASE."
        }
        ael.Step(ref.component("aof").operation("background_rewrite_done")) {
            action = "Rename new BASE into appenddirname, mark old BASE/INCR as HISTORY, persist manifest, and GC history."
        }
    ]
    preserves = [ref.invariant("aof_manifest_atomic_and_monotonic"), ref.invariant("rdb_single_active_child")]
}

ael.Flow("aof_startup_crash_recovery") {
    mode = "recovery"
    trigger = ref.component("aof").operation("load_aof_files")
    recovers = [ref.component("aof").state("aof_manifest"), ref.component("aof").state("aof_files")]
    title = "Multi-part AOF startup and crash-recovery replay"
    statement = "Validates the manifest, completes any interrupted legacy upgrade, replays BASE then ordered INCR files with RDB preamble support, and safely rolls back or truncates only a partial final file."
    steps = [
        ael.Step(ref.component("aof").operation("load_aof_files")) {
            action = "Validate manifest, upgrade legacy AOF if present, decode optional RDB preamble via rdbLoadRio, and replay RESP commands via non-blocking fake client."
        }
    ]
    preserves = [
        ref.invariant("aof_manifest_atomic_and_monotonic")
        ref.invariant("aof_no_truncation_on_non_final_part")
        ref.invariant("aof_multi_exec_replay_atomicity")
        ref.invariant("aof_replay_no_feedback_or_blocking")
    ]
}

ael.Decision("multipart_aof_over_rewrite_buf") {
    title = "Multi-part BASE/INCR/HISTORY manifest instead of parent-child rewrite diff pipe"
    statement = "Before forking BGREWRITEAOF, the parent opens a new INCR AOF file tracked by an atomic manifest rather than buffering rewrite diffs in memory and piping them to the child."
    rationale = "Eliminates double memory consumption (aof_rewrite_buf), cross-process diff pipe traffic, and duplicate disk I/O during heavy write workloads while keeping crash recovery deterministic via manifest ordering."
    motivated_by = [ref.requirement("crash_resilient_aof_durability")]
    governs = [ref.component("aof"), ref.interface("aof_manifest_format"), ref.flow("aof_multipart_rewrite_pipeline")]
    assumes = [ref.assumption("posix_rename_atomic_same_fs"), ref.assumption("fork_copy_on_write_semantics")]
    rejected_alternatives = {
        single_file_rewrite_diff_pipe = "Buffering post-fork diffs in parent memory and streaming them to the rewrite child causes severe memory/CPU/disk amplification under write load."
    }
}

ael.Decision("aof_always_exit_on_write_error") {
    title = "Terminate immediately on AOF write or fsync failure under appendfsync=always"
    statement = "When appendfsync=always, flushAppendOnlyFile calls exit(1) on any short write, write error, or redis_fsync error instead of deferring the error."
    rationale = "Commands have already mutated the in-memory dataset and queued client replies; continuing without durability would violate the appendfsync=always zero-loss contract."
    motivated_by = [ref.invariant("aof_durable_before_reply_always")]
    governs = [ref.component("aof").operation("flush_aof")]
    rejected_alternatives = {
        return_error_and_keep_serving = "In-memory mutations cannot be rolled back and queued replies would acknowledge unpersisted writes."
    }
}

ael.Decision("aof_cow_safe_bulk_writer") {
    title = "Avoid getDecodedObject during AOF rewrite serialization"
    statement = "rioWriteBulkObject converts OBJ_ENCODING_INT directly on the stack via rioWriteBulkLongLong instead of calling getDecodedObject."
    rationale = "Mutating or allocating decoded string representations on shared keyspace objects inside a fork child triggers copy-on-write page faults across the parent dataset."
    motivated_by = [ref.constraint("single_threaded_core_event_loop")]
    governs = [ref.component("aof").operation("rewrite_aof_background")]
    assumes = [ref.assumption("fork_copy_on_write_semantics")]
    rejected_alternatives = {
        use_get_decoded_object = "Calling getDecodedObject in a rewrite child increases refcounts and dirties COW pages."
    }
}

ael.Decision("aof_rewrite_exponential_backoff") {
    title = "Exponentially back off automatic AOF rewrites after repeated failures"
    statement = "Once 3 or more INCR AOF files accumulate from failed rewrites, aofRewriteLimited delays automatic retries exponentially from 1 minute up to 60 minutes (manual BGREWRITEAOF still runs immediately)."
    rationale = "Prevents a persistent fork or disk error from spawning an unbounded cascade of empty INCR files on every serverCron tick."
    motivated_by = [ref.requirement("crash_resilient_aof_durability")]
    governs = [ref.component("aof"), ref.component("aof").operation("rewrite_aof_background")]
    rejected_alternatives = {
        retry_every_cron_tick = "Unthrottled retries open a new INCR file on every failed attempt, exhausting inodes and bloating the manifest."
    }
}

impl.Bind(ref.interface("aof_manifest_format")) {
    code = [impl.symbol("writeAofManifestFile", file = "src/aof.c")]
}

impl.Bind(ref.interface("aof_stream_format")) {
    code = [impl.symbol("catAppendOnlyGenericCommand", file = "src/aof.c")]
}

impl.Bind(ref.component("aof").operation("feed_aof")) {
    code = [impl.symbol("feedAppendOnlyFile", file = "src/aof.c")]
}

impl.Bind(ref.component("aof").operation("flush_aof")) {
    code = [impl.symbol("flushAppendOnlyFile", file = "src/aof.c")]
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Exercises appendfsync=always barrier ordering, #TS annotations, and flush durability.")]
}

impl.Bind(ref.component("aof").operation("open_new_incr_aof")) {
    code = [impl.symbol("openNewIncrAofForAppend", file = "src/aof.c")]
    verified_by = [impl.file("tests/integration/aof-multi-part.tcl", purpose = "Verifies atomic INCR rotation and manifest persistence.")]
}

impl.Bind(ref.component("aof").operation("rewrite_aof_background")) {
    code = [impl.symbol("rewriteAppendOnlyFileBackground", file = "src/aof.c")]
    verified_by = [
        impl.file("tests/unit/aofrw.tcl", purpose = "Tests BGREWRITEAOF scheduling, BGSAVE mutual exclusion, and write amplification during rewrite.")
        impl.file("tests/integration/aof-multi-part.tcl", purpose = "Tests multi-part AOF rewrites with RDB preamble and RESP modes.")
    ]
}

impl.Bind(ref.component("aof").operation("background_rewrite_done")) {
    code = [impl.symbol("backgroundRewriteDoneHandler", file = "src/aof.c")]
    verified_by = [
        impl.file("tests/integration/aof-race.tcl", purpose = "Tests concurrent writes during BGREWRITEAOF completion and replay consistency.")
        impl.file("tests/unit/aofrw.tcl", purpose = "Verifies turning off AOF kills the active rewrite child cleanly.")
    ]
}

impl.Bind(ref.component("aof").operation("load_aof_files")) {
    code = [impl.symbol("loadAppendOnlyFiles", file = "src/aof.c")]
    verified_by = [
        impl.file("tests/integration/aof-multi-part.tcl", purpose = "Tests manifest validation, legacy upgrade recovery, and multi-part replay.")
        impl.file("tests/integration/aof.tcl", purpose = "Tests truncated AOF handling, MULTI/EXEC rollback, and #TS replay.")
    ]
}

impl.Bind(ref.invariant("aof_durable_before_reply_always")) {
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Tests appendfsync=always barrier ordering so replies never outpace AOF persistence.")]
}

impl.Bind(ref.invariant("aof_manifest_atomic_and_monotonic")) {
    verified_by = [impl.file("tests/integration/aof-multi-part.tcl", purpose = "Tests manifest validation, monotonic sequences, duplicate BASE rejection, and interrupted legacy upgrades.")]
}

impl.Bind(ref.invariant("aof_no_truncation_on_non_final_part")) {
    verified_by = [impl.file("tests/integration/aof-multi-part.tcl", purpose = "Verifies missing or invalid non-final multi-part AOF files abort startup.")]
}

impl.Bind(ref.invariant("aof_multi_exec_replay_atomicity")) {
    verified_by = [impl.file("tests/integration/aof.tcl", purpose = "Tests incomplete MULTI/EXEC rollback and truncation under aof-load-truncated=yes and no.")]
}

impl.Bind(ref.invariant("aof_replay_no_feedback_or_blocking")) {
    verified_by = [
        impl.file("tests/integration/aof.tcl", purpose = "Exercises AOF startup command replay via fake client.")
        impl.file("tests/integration/aof-race.tcl", purpose = "Verifies concurrent BGREWRITEAOF and restart replay produce zero duplicate or dropped commands.")
    ]
}
