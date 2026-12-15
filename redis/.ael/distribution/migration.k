import ael
import ael.impl
import ael.ref

_cluster = ref.component("cluster")
_slots = _cluster.state("slots")
_task = _cluster.state("migration")

ael.State(_cluster, "migration") {
    title = "Atomic slot migration task"
    statement = "Source and destination track separate migration progress for the same task ID and slot ranges."
    form = "model"
    description = "The snapshot channel transfers the initial image while the main channel carries incremental changes. Imported records can exist locally before the destination owns the slots."
}

ael.Invariant("handoff_barrier") {
    title = "Slot handoff barrier"
    statement = "The migration source sends STREAM-EOF only after pausing writes and draining the stream within the pause deadline."
    scope = [_cluster.operation("handoff"), ref.flow("move_slots")]
}

impl.Bind(ref.invariant("handoff_barrier")) {
    verified_by = [impl.file("tests/unit/cluster/atomic-slot-migration.tcl", purpose="Disables cron and expires the pause before EOF. Checks the failure occurs in handoff and compares post-migration digests under load.")]
    unverified = [impl.Gap {reason = "Equal final digests alone cannot establish that no client observed intermediate ownership during the transfer."}]
}

ael.Operation(_cluster, "import_slots") {
    title = "Start a slot import"
    statement = "The destination validates stable ranges from one source and returns a task ID for tracking asynchronous progress."
    reads = [_slots]
    writes = [_task]
    errors = {invalid_ranges = "Reject overlapping imports, unstable slots and ranges spanning multiple owners before starting transfer."}
    post = ["Use CLUSTER MIGRATION STATUS to determine completion. A task ID only confirms acceptance."]
}

impl.Bind(_cluster.operation("import_slots")) {
    code = [impl.symbol("clusterMigrationCommandImport"), impl.symbol("asmCreateImportTask")]
    verified_by = [impl.file("tests/unit/cluster/atomic-slot-migration.tcl", purpose="Rejects multiple owners and overlapping imports and checks task status by ID.")]
}

ael.Operation(_cluster, "handoff") {
    title = "Close the source stream"
    statement = "The source pauses writes at handoff, appends final module effects and sends the end marker after output drains."
    reads = [_task]
    writes = [_task]
    errors = {pause_timeout = "Fail the handoff if the pause deadline has elapsed before EOF. Failed source tasks release the write pause."}
    preserves = [ref.invariant("handoff_barrier")]
}

impl.Bind(_cluster.operation("handoff")) {
    code = [impl.symbol("clusterAsmHandoff"), impl.symbol("asmSendStreamEofIfDrained"), impl.symbol("asmMigrateSetFailed")]
    verified_by = [impl.file("tests/unit/cluster/atomic-slot-migration.tcl", purpose="Checks the final module counter increments once and the final SET arrives on the destination and its replica.")]
    unverified = [impl.Gap {reason = "The final value does not establish wire order relative to other writes on unrelated keys."}]
}

ael.Operation(_cluster, "takeover") {
    title = "Complete slot takeover"
    statement = "The destination applies buffered changes and signals takeover after the stream ends, allowing slot ownership to change."
    reads = [_task]
    writes = [_task, _slots]
    description = "On configuration completion the source releases its pause and schedules trimming. A failed import clears buffered data and schedules cleanup if the node remains a primary."
    errors = {
        rejected_write = "Rejecting an imported write fails the task before takeover. Automatic retries wait while the replica count or disk policy blocks writes."
        canceled = "Check task status and current ownership before starting a replacement import. Cancellation and physical cleanup can finish at different times."
    }
}

impl.Bind(_cluster.operation("takeover")) {
    code = [
        impl.symbol("asmSyncBufferStreamToDb")
        impl.symbol("asmImportTakeover")
        impl.symbol("clusterAsmDone")
        impl.symbol("asmImportSetFailed")
        impl.symbol("asmImportRetry")
    ]
    verified_by = [impl.file("tests/unit/cluster/atomic-slot-migration.tcl", purpose="Checks transferred appends on both destination nodes, cancellation during buffer application and source retention until NOREPLICAS clears and retry succeeds.")]
    unverified = [impl.Gap {reason = "The digest comparison disables trimming, so it cannot detect premature source deletion."}]
}

ael.Flow("move_slots") {
    title = "Move live hash slots"
    statement = "Cluster nodes transfer a snapshot and concurrent changes before switching slot ownership and reclaiming old copies."
    mode = "pipeline"
    trigger = "An operator submits CLUSTER MIGRATION IMPORT to the destination."
    when = [ael.ConfigGate {config = ref.component("server").config("cluster_enabled"), any_of = ["yes"]}]
    steps = [
        _cluster.operation("import_slots")
        "Transfer the slot snapshot while buffering incremental changes. Apply the buffer and report progress to the source."
        ael.Step(_cluster.operation("handoff")) {action = "Begin handoff once destination lag is within the configured threshold."}
        _cluster.operation("takeover")
    ]
    preserves = [ref.invariant("handoff_barrier")]
    satisfies = [ref.requirement("sharding")]
}
