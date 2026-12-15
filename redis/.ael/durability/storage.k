import ael
import ael.impl
import ael.ref

_disk = ref.component("persistence")
_server = ref.component("server")
_repl = ref.component("replication")
_aof = _disk.state("append_files")
_keys = ref.component("keyspace").state("keys")
_enabled = ael.ConfigGate {config = _server.config("appendonly"), any_of = ["yes"]}

ael.Requirement("restart") {
    title = "Recover persisted data"
    statement = "Operators can restore a snapshot or replay an append log and choose how often Redis synchronizes writes to storage."
}

ael.Config(_server, "appendonly") {
    title = "Append-only persistence"
    statement = "Enabling appendonly selects AOF recovery on startup and starts a baseline rewrite when enabled at runtime."
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
}

ael.Config(_server, "appendfsync") {
    title = "Append log synchronization"
    statement = "The appendfsync policy selects synchronous, periodic background or operating-system controlled persistence of append log writes."
    set_at = "dynamic"
    values = ["always", "everysec", "no"]
    default = "everysec"
}

ael.Config(_server, "no_appendfsync_on_rewrite") {
    title = "Child process synchronization exception"
    statement = "The no-appendfsync-on-rewrite option suppresses normal append log synchronization while a background child is active."
    set_at = "dynamic"
    values = ["yes", "no"]
    default = "no"
}

ael.Interface("rdb") {
    title = "RDB snapshot format"
    statement = "Redis encodes a versioned database image for standalone snapshots, append log bases and full replica synchronization."
    mechanism = "format"
    compatibility = "The loader accepts format versions from 1 through RDB_VERSION and requires support for the encoded object types."
}

impl.Bind(ref.interface("rdb")) {
    code = [impl.symbol("rdbLoadRioWithLoadingCtx", file="src/rdb.c"), impl.file("src/rdb.h")]
}

ael.State(_disk, "snapshot") {
    title = "Published RDB image"
    statement = "The configured snapshot path exposes the most recently renamed database image to subsequent loads."
    form = "store"
    persistence = "disk"
    derived_from = _keys
    consistency = "A background save captures the dataset at fork. Later changes can be absent on restart."
}

ael.Operation(_disk, "save") {
    title = "Publish an RDB snapshot"
    statement = "Redis flushes, syncs and closes a temporary image before renaming it and syncing the containing directory."
    interface = ref.interface("rdb")
    reads = [_keys]
    writes = [_disk.state("snapshot")]
    effects = ["io", "blocking"]
    description = "BGSAVE acknowledges starting or scheduling work. Check completion separately. A configured stop-writes policy can reject subsequent writes after a failed save."
    errors = {
        before_rename = "The old snapshot remains at the destination."
        directory_sync = "Failure after rename can leave the destination changed. Check the image before assuming the previous one survived."
    }
    satisfies = [ref.requirement("restart")]
}

impl.Bind(_disk.operation("save")) {
    code = [impl.symbol("rdbSaveInternal"), impl.symbol("rdbSave")]
    verified_by = [impl.file("tests/integration/rdb.tcl", purpose="Reloads the saved value after BGSAVE and checks write refusal following a killed save child.")]
    unverified = [impl.Gap {reason = "Killing a child does not isolate a directory sync failure after successful rename."}]
}

ael.State(_disk, "append_files") {
    title = "Manifest and active segments"
    statement = "The manifest identifies at most one BASE followed by ordered INCR files and separates obsolete HISTORY files."
    form = "log"
    persistence = "disk"
    description = "During a rewrite, the parent continues writing an increment while the child prepares a new base. Failed rewrites can leave multiple required increments."
}

ael.Operation(_disk, "append") {
    title = "Buffer an append record"
    statement = "Redis encodes selected commands and database changes in replay order for the active append log."
    description = "The pending buffer is volatile. During initial enablement Redis needs a rewrite baseline before the new increments form a recoverable dataset."
    when = [_enabled]
}

impl.Bind(_disk.operation("append")) {
    code = [impl.symbol("feedAppendOnlyFile")]
    verified_by = [impl.file("tests/unit/expire.tcl", purpose="Reads SELECT and normalized SET PXAT records in the current increment.")]
}

ael.Operation(_server, "propagate") {
    title = "Propagate command effects"
    statement = "Redis sends selected effects to the append buffer and replication stream according to each effect's target flags."
    description = "An execution unit can produce rewritten commands or multiple effects. Where required group them with MULTI and EXEC. Reads can cause deletions."
    calls = [_disk.operation("append"), _repl.operation("feed")]
}

impl.Bind(_server.operation("propagate")) {
    code = [impl.symbol("propagatePendingCommands"), impl.symbol("propagateNow")]
    verified_by = [impl.file("tests/unit/expire.tcl", purpose="Checks PXAT in both sinks and compares primary and replica deadlines after WAIT.")]
    unverified = [impl.Gap {reason = "Single-key TTL tests could miss a missing EXEC around a multi-effect propagation batch."}]
}

ael.Assumption("storage_sync") {
    title = "Storage honors synchronization"
    statement = "The filesystem and storage device preserve successfully synchronized file data and directory updates across power loss."
    if_broken = "A reported successful sync could lose a segment or its published name after power loss."
}

ael.Invariant("synchronous_flush") {
    title = "Synchronous append flush"
    statement = "With appendfsync always and synchronization enabled, the normal event loop syncs appended bytes before dispatching pending write replies."
    scope = [ref.flow("write_path"), _disk.operation("flush")]
    when = [
        _enabled
        ael.ConfigGate {config = _server.config("appendfsync"), any_of = ["always"]}
        ael.ConfigGate {config = _server.config("no_appendfsync_on_rewrite"), any_of = ["no"]}
    ]
    assumes = [ref.assumption("storage_sync")]
}

impl.Bind(ref.invariant("synchronous_flush")) {
    unverified = [impl.Gap {reason = "WAITAOF tests observe offsets. They do not hold a synchronous fsync pending and check that the original write reply stays off the socket."}]
}

ael.Operation(_disk, "flush") {
    title = "Flush pending append data"
    statement = "Redis attempts to write buffered records and advances synchronization progress according to the active fsync policy."
    when = [_enabled]
    writes = [_aof]
    effects = ["io", "blocking"]
    description = "Everysec can defer writes during an outstanding background sync. A normal command reply then carries no disk guarantee. Publish pending synced offsets to waiters only while AOF is fully on."
    errors = {
        always = "A failed write or synchronous fsync in always mode terminates the process. Inspect recovery before repeating a write."
        write_error = "Other modes retain unwritten bytes for a later flush and surface the write failure to admission control."
    }
    preserves = [ref.invariant("synchronous_flush")]
}

impl.Bind(_disk.operation("flush")) {
    code = [impl.symbol("flushAppendOnlyFile")]
    verified_by = [impl.file("tests/integration/aof-multi-part.tcl", purpose="Stalls a flush, forces an error and recovers the buffered increment after clearing the fault.")]
}

ael.Flow("write_path") {
    title = "From SET to reply"
    statement = "A primary executes an admitted SET, propagates its effects and services pending replies under the configured persistence policy."
    mode = "pipeline"
    trigger = ref.component("network").operation("receive")
    steps = [
        ael.Step(_server.operation("dispatch")) {action = "Stop on rejection, redirection or transaction queueing."}
        ael.Step(ref.component("types").operation("set")) {action = "Apply the conditional change and signal affected watches and tracking clients."}
        _server.operation("propagate")
        ael.Step(_disk.operation("flush")) {action = "Attempt the append flush if enabled before draining pending replies."}
        "Drain client output. Replicas may still lag, and losing the reply leaves the result uncertain."
    ]
    preserves = [ref.invariant("synchronous_flush")]
    satisfies = [ref.requirement("typed_storage")]
}

impl.Bind(ref.flow("write_path")) {
    code = [impl.symbol("beforeSleep", file="src/server.c")]
}

ael.Invariant("rewrite_cut") {
    title = "Clean rewrite boundary"
    statement = "A background rewrite cannot rotate to a new increment while pre-fork command bytes remain in the append buffer."
    scope = [_disk.operation("rewrite")]
}

impl.Bind(ref.invariant("rewrite_cut")) {
    verified_by = [impl.file("tests/integration/aof-multi-part.tcl", purpose="Forces flush failure, checks refusal, unchanged INCR and counter 1 after reload before and after a successful retry.")]
    unverified = [impl.Gap {reason = "A whole-write failure would miss splitting an already partially written command across increments."}]
}

ael.Operation(_disk, "rewrite") {
    title = "Replace the append baseline"
    statement = "A background rewrite builds a new base and publishes the replacement manifest before retiring superseded files."
    reads = [_keys, _aof]
    writes = [_aof]
    calls = [_disk.operation("flush")]
    effects = ["io"]
    description = "BGREWRITEAOF can be scheduled behind a save. A start reply does not confirm completion. Force a flush before forking. With AOF off there is no incremental capture. With AOF on, register the new increment in the current manifest. Initial enablement uses a temporary increment. Rename completed files, persist the candidate manifest, switch the live manifest, then collect history."
    errors = {
        busy = "An existing rewrite prevents another from starting. Check progress before issuing a new request."
        buffered = "Refuse to start if a forced flush leaves bytes behind. Resolve the write error before retrying."
        child = "An established log still needs the old base and all active increments. Keep them for replay."
        publication = "A directory sync failure can follow the manifest rename. Inspect the on-disk manifest and its referenced files before relying on recovery."
    }
    preserves = [ref.invariant("rewrite_cut")]
}

impl.Bind(_disk.operation("rewrite")) {
    code = [
        impl.symbol("bgrewriteaofCommand")
        impl.symbol("rewriteAppendOnlyFileBackground")
        impl.symbol("openNewIncrAofForAppend")
        impl.symbol("backgroundRewriteDoneHandler")
        impl.symbol("persistAofManifest")
    ]
    verified_by = [
        impl.file("tests/unit/aofrw.tcl", purpose="Checks scheduling behind BGSAVE and refusal while a rewrite runs.")
        impl.file("tests/integration/aof-multi-part.tcl", purpose="Kills three rewrite children, checks retained increments and compares reload digests before successful compaction.")
    ]
    unverified = [impl.Gap {reason = "Child termination does not interrupt the parent between manifest rename and directory synchronization."}]
}

ael.Decision("flush_before_rotation") {
    title = "Flush before increment rotation"
    statement = "Redis refuses a rewrite when the current append segment cannot absorb all pending command bytes."
    rationale = "The child snapshot already includes their effects. Moving the bytes to the next increment would replay them twice or split a partial command."
    governs = [_disk.operation("rewrite")]
    motivated_by = [ref.invariant("rewrite_cut")]
    rejected_alternatives = {carry_buffer = "An INCR captured in the base and again in a later increment would double the recovered count."}
}

ael.Operation(_disk, "replay") {
    title = "Replay the append manifest"
    statement = "Redis loads the optional base and active increments in manifest order, excluding history and unreferenced segments."
    reads = [_aof]
    writes = [_keys]
    effects = ["io", "blocking"]
    description = "Only the final file is eligible for configured tail recovery. With truncated loading enabled, retain complete commands and discard an incomplete final transaction."
    errors = {invalid_chain = "An unreadable required segment or unrecoverable corruption prevents normal startup. Preserve the files for diagnosis."}
}

impl.Bind(_disk.operation("replay")) {
    code = [impl.symbol("loadAppendOnlyFiles"), impl.symbol("loadSingleAppendOnlyFile")]
    verified_by = [
        impl.file("tests/integration/aof-multi-part.tcl", purpose="Restarts twice and checks that an unlisted stale increment never appears.")
        impl.file("tests/integration/aof.tcl", purpose="Checks five complete increments survive an incomplete sixth and subsequent appends survive restart.")
    ]
    unverified = [impl.Gap {reason = "Recovery of a truncated tail alone cannot establish rejection of truncation in an earlier increment."}]
}

ael.Flow("startup") {
    title = "Restore the dataset"
    statement = "Normal startup selects the configured persistence source and completes recovery before serving the restored dataset."
    mode = "recovery"
    trigger = "The server starts without an already preloaded dataset."
    recovers = [_keys]
    steps = [
        "With appendonly enabled, read the manifest or handle the legacy single-file layout."
        ael.Step(_disk.operation("replay")) {action = "In AOF mode use the active chain. A fatal load error stops startup without falling back to an older standalone snapshot."}
        "In snapshot mode load the configured RDB if present. A missing image permits an empty start."
        "Complete loading and expiration handling before entering normal command service."
    ]
    satisfies = [ref.requirement("restart")]
}

impl.Bind(ref.flow("startup")) {
    code = [impl.symbol("loadDataFromDisk", file="src/server.c")]
}
