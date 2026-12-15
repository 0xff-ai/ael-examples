import ael
import ael.impl
import ael.ref

_repl = ref.component("replication")
_history = _repl.state("history")

ael.Requirement("replica_progress") {
    title = "Replication and acknowledgment"
    statement = "Operators maintain asynchronous copies and clients can wait for replication or disk progress on their own preceding writes."
}

ael.Interface("replica_stream") {
    title = "Replication byte stream"
    statement = "A replication ID identifies a byte history whose offsets coordinate catch-up and acknowledgments across connections."
    mechanism = "stream"
    delivery = "Ordered within one history. A disconnected replica may need a fresh snapshot."
}

ael.State(_repl, "history") {
    title = "Replication history and backlog"
    statement = "Redis tracks the current history, a bounded previous history, the stream offset and a retained suffix of bytes."
    form = "stream"
    description = "The primary shares buffered stream blocks across consumers. A byte offset alone cannot identify a history."
}

ael.Operation(_repl, "feed") {
    title = "Feed downstream replicas"
    statement = "A primary encodes changes in order for its backlog and attached replicas without waiting for acknowledgments."
    interface = ref.interface("replica_stream")
    writes = [_history]
    description = "A cascading replica forwards its upstream stream to keep downstream byte offsets aligned."
}

impl.Bind(_repl.operation("feed")) {
    code = [impl.symbol("replicationFeedSlaves"), impl.symbol("replicationFeedStreamFromMasterStream")]
    verified_by = [impl.file("tests/unit/expire.tcl", purpose="Examines the replica stream and compares absolute expiration times after acknowledgment.")]
    unverified = [impl.Gap {reason = "One downstream hop would not reveal changed byte offsets in a cascading replica."}]
}

ael.Invariant("history_match") {
    title = "Compatible partial synchronization"
    category = "consistency"
    statement = "Partial synchronization requires a recognized history at the requested offset and a backlog covering the requested continuation."
    scope = [_repl.operation("synchronize")]
}

ael.Operation(_repl, "synchronize") {
    title = "Resume or replace a replica"
    statement = "PSYNC resumes from the requested next byte when possible and otherwise requires full synchronization."
    interface = ref.interface("replica_stream")
    reads = [_history]
    description = "Accept the secondary ID only through second_replid_offset. The requested offset may equal backlog start plus history length, meaning the replica needs no retained bytes."
    errors = {full_resync = "On an ID mismatch, missing backlog or out-of-range offset, establish a snapshot baseline and catch up from its stream position."}
    preserves = [ref.invariant("history_match")]
    satisfies = [ref.requirement("replica_progress")]
}

impl.Bind(_repl.operation("synchronize")) {
    code = [impl.symbol("syncCommand"), impl.symbol("masterTryPartialResynchronization")]
    verified_by = [impl.file("tests/integration/psync2-master-restart.tcl", purpose="Checks the previous ID, offset plus one, empty backlog and successful partial sync after an RDB restart.")]
    unverified = [impl.Gap {reason = "This tests the accepted boundary without requesting the following byte under the old ID."}]
}

impl.Bind(ref.invariant("history_match")) {
    verified_by = [impl.file("tests/integration/replication-psync.tcl", purpose="Compares nonempty dataset digests and partial sync counters under ample, tiny and expired backlogs.")]
    unverified = [impl.Gap {reason = "Reconnect stress can miss a one-byte error at the previous replication ID cutoff."}]
}

ael.Decision("history_identity") {
    title = "Qualify offsets by history"
    statement = "Redis compares replication IDs as well as offsets when deciding whether to reuse a replica dataset."
    rationale = "After promotion two histories can contain different writes at the same offsets. The secondary ID preserves the common prefix for reconnecting replicas."
    governs = [_repl.operation("synchronize")]
    motivated_by = [ref.invariant("history_match")]
    rejected_alternatives = {offset_only = "A replica could silently splice a divergent suffix onto its local dataset."}
}

ael.Operation(_repl, "wait") {
    title = "Wait for write progress"
    statement = "WAIT counts online replica acknowledgments and WAITAOF separately reports local and replica fsync coverage of the connection's write offset."
    reads = [_history]
    effects = ["blocking"]
    pre = ["Use the same primary connection as the writes whose progress matters."]
    description = "Return the observed counts immediately if sufficient or blocking is forbidden. A timeout can return smaller counts. WAIT alone says nothing about disk persistence or which replica a future election will promote."
    errors = {
        replica = "Both commands reject execution on a replica."
        disabled = "WAITAOF with a requested local copy requires appendonly enabled."
    }
    post = ["Compare the returned counts with the requested thresholds. A shortfall leaves previous writes in effect."]
    satisfies = [ref.requirement("replica_progress")]
}

impl.Bind(_repl.operation("wait")) {
    code = [impl.symbol("waitCommand"), impl.symbol("waitaofCommand"), impl.symbol("processClientsWaitingReplicas")]
    verified_by = [impl.file("tests/unit/wait.tcl", purpose="Checks replica visibility, paused ACKs, disabled local AOF and WAITAOF after deferred initial rewrite.")]
    unverified = [impl.Gap {reason = "The timeout assertion accepting at most one replica could miss undercounting the one replica that acknowledged."}]
}

ael.Invariant("upstream_resume") {
    title = "Resume deferred replication"
    category = "liveness"
    statement = "A live replica resumes buffered upstream commands after the outermost yielding operation ends without needing new traffic."
    scope = [_repl.operation("resume"), ref.component("network").operation("receive")]
}

impl.Bind(ref.invariant("upstream_resume")) {
    verified_by = [impl.file("tests/integration/replication-iothreads.tcl", purpose="Checks no early ACK, no execution during BUSY, then both increments, the marker, unchanged connection ID and matching digests without another upstream write.")]
    unverified = [impl.Gap {reason = "Correct eventual results cannot detect a worker racing with main-thread script context teardown."}]
}

ael.Operation(_repl, "resume") {
    title = "Resume buffered upstream input"
    statement = "After the final yield Redis queues the main-thread-owned upstream client for reprocessing at a safe event-loop boundary."
    description = "Use the owning thread ID because temporary execution placement can differ. Workers can parse ahead. A worker-owned or in-transit client must stay on the normal handoff path."
    preserves = [ref.invariant("upstream_resume")]
}

impl.Bind(_repl.operation("resume")) {
    code = [impl.symbol("replicationResumeMasterClient")]
    verified_by = [impl.file("tests/integration/replication-iothreads.tcl", purpose="Checks deferred increments survive module cleanup and disconnection during BUSY followed by partial resynchronization.")]
    unverified = [impl.Gap {reason = "A single outstanding yield does not establish that inner cleanup waits for the outermost yield to finish."}]
}

ael.Decision("busy_ownership") {
    title = "Defer upstream execution centrally"
    statement = "The main thread checks yielding execution state and retains a pending upstream command instead of rejecting it with BUSY."
    rationale = "The script context can change during worker parsing. Main-thread deferral avoids a race and explicit rescheduling handles an upstream socket that becomes idle."
    governs = [ref.component("network").operation("receive"), _repl.operation("resume")]
    motivated_by = [ref.invariant("upstream_resume")]
    rejected_alternatives = {worker_busy_check = "Reading script timeout flags from an I/O worker races with cleanup even when the final replicated data looks correct."}
}
