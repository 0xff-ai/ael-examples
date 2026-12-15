import ael
import ael.impl
import ael.ref

_network = ref.component("network")
_server = ref.component("server")
_acl = ref.component("acl")
_tx = ref.component("transactions")
_events = ref.component("events")

ael.Requirement("command_service") {
    title = "Redis command service"
    statement = "Applications and operators send commands over persistent connections and receive ordered results, including per-command errors."
}

ael.Interface("resp") {
    title = "Redis serialization protocol"
    statement = "Clients submit argument vectors and receive typed replies in the protocol selected for their connection."
    mechanism = "wire"
    compatibility = "Ordinary connections start in RESP2. HELLO can select RESP2 or RESP3."
    delivery = "In request order on a connection with replies enabled. RESP3 also carries asynchronous pushes."
}

impl.Bind(ref.interface("resp")) {
    code = [impl.symbol("helloCommand", file="src/networking.c")]
}

ael.Operation(ref.component("cli"), "issue") {
    title = "Issue a CLI command"
    statement = "Redis CLI submits arguments and prints the server response in the selected output format."
    description = "In cluster mode follow MOVED or ASK, sending ASKING on the new connection for ASK."
    errors = {disconnect = "A lost reply leaves execution uncertain. Reconcile non-idempotent writes before resubmitting."}
    effects = ["io"]
    satisfies = [ref.requirement("command_service")]
}

impl.Bind(ref.component("cli").operation("issue")) {
    code = [impl.symbol("issueCommandRepeat", file="src/redis-cli.c")]
    verified_by = [impl.file("tests/integration/redis-cli.tcl", purpose="Checks interactive SET, INCR, GET and LRANGE rendering.")]
    unverified = [impl.Gap {reason = "Single-node formatting checks would miss a redirected command sent without ASKING."}]
}

ael.State(_network, "session") {
    title = "Connection state"
    statement = "Each client retains partial input, pending commands, negotiated protocol and queued output until reset or disconnect."
    form = "model"
    concurrency = "single_owner"
    description = "A worker disables reads and writes before transferring its client to the main thread for execution. A command can free its client."
}

ael.Operation(_network, "receive") {
    title = "Frame incoming commands"
    statement = "The connection parser buffers incomplete input and hands complete requests to the main thread in order."
    interface = ref.interface("resp")
    reads = [_network.state("session")]
    writes = [_network.state("session")]
    calls = [_server.operation("dispatch")]
    preserves = [ref.invariant("upstream_resume")]
    errors = {
        protocol = "Report malformed framing and close the connection after the error reply."
        client_freed = "Stop processing immediately when dispatch invalidates the client."
    }
}

impl.Bind(_network.operation("receive")) {
    code = [
        impl.symbol("processInputBuffer")
        impl.symbol("enqueuePendingClientsToMainThread")
        impl.symbol("processClientsFromIOThread")
        impl.symbol("processPendingCommandAndInputBuffer")
        impl.symbol("processCommandAndResetClient")
    ]
    verified_by = [
        impl.file("tests/unit/protocol.tcl", purpose="Splits a SET across reads and checks invalid bulk markers and lengths.")
        impl.file("tests/integration/iothread-client-types.tcl", purpose="Checks connection assignments, matching digests and continued replication after reconnect.")
    ]
    unverified = [impl.Gap {reason = "A worker that executed a complete request before handing it back could return identical replies."}]
}

ael.Decision("main_thread_dispatch") {
    title = "Serialize client command execution"
    statement = "I/O workers may parse ahead while the main thread executes ordinary client commands against the shared dataset."
    rationale = "MANIFESTO section 7 favors a simple core per instance. Separating I/O lets workers overlap socket work while handlers share one mutation order."
    governs = [_network.operation("receive"), _server.operation("dispatch")]
    rejected_alternatives = {parallel_handlers = "Concurrent handlers would need coordination around shared database and execution state."}
}

ael.Operation(_server, "dispatch") {
    title = "Admit and dispatch commands"
    statement = "The server checks each ordinary request before queueing a transaction member or invoking its handler."
    description = "After lookup and arity checks, apply authentication, ACL and applicable routing checks. Memory reclamation can precede a later rejection. Propagate selected effects at the outer execution boundary."
    reads = [_server.state("catalog")]
    calls = [
        _acl.operation("authorize")
        ref.component("cluster").operation("route")
        ref.component("keyspace").operation("evict")
        _tx.operation("queue")
        _tx.operation("execute")
    ]
    errors = {
        NOAUTH = "Authenticate before retrying a protected command."
        MISCONF = "Persistence policy blocks writes after a disk error. Resolve the storage problem before retrying."
        OOM = "The handler of a denied command does not run. Earlier evictions remain effective."
    }
    preserves = [ref.invariant("push_order")]
    satisfies = [ref.requirement("command_service")]
}

impl.Bind(_server.operation("dispatch")) {
    code = [impl.symbol("processCommand"), impl.symbol("call", file="src/server.c")]
    verified_by = [
        impl.file("tests/unit/multi.tcl", purpose="Checks QUEUED replies and EXECABORT after an admission failure.")
        impl.file("tests/integration/rdb.tcl", purpose="Checks MISCONF on a write while reads remain available after a failed BGSAVE.")
    ]
    unverified = [impl.Gap {reason = "These cases do not establish which error wins when several admission checks fail together."}]
}

ael.Constraint("selector_permissions") {
    title = "Complete selector authorization"
    category = "security"
    statement = "An ACL-controlled request needs one selector granting the command and all required key and channel permissions together."
    scope = [_acl, _server.operation("dispatch"), _tx.operation("execute")]
}

ael.Operation(_acl, "authorize") {
    title = "Check current permissions"
    statement = "Redis checks selectors against the actual command arguments and reuses key positions only for that pending command."
    errors = {NOPERM = "Reject the operation if no selector grants the whole request."}
}

impl.Bind(_acl.operation("authorize")) {
    code = [impl.symbol("ACLCheckAllPerm"), impl.symbol("ACLCheckAllUserCommandPerm")]
    verified_by = [impl.file("tests/unit/acl-v2.tcl", purpose="Checks COPY cannot combine read and write permissions from separate selectors.")]
    unverified = [impl.Gap {reason = "Using stale key positions after a command rewrite could pass these fixed-argument cases."}]
}

impl.Bind(ref.constraint("selector_permissions")) {
    verified_by = [
        impl.file("tests/unit/acl-v2.tcl", purpose="Allows writes to write::* and reads from read::* but rejects the crossed combinations.")
        impl.file("tests/unit/acl.tcl", purpose="Rejects unauthorized channel operations before queueing them.")
    ]
    unverified = [impl.Gap {reason = "These cases cannot detect a new command omitting a key or channel from its access metadata."}]
}

ael.Requirement("conditional_batch") {
    title = "Conditional command batches"
    statement = "Clients can condition a batch on watched keys and receive one ordered result per executed transaction member."
}

ael.State(_tx, "batch") {
    title = "Outstanding transaction"
    statement = "The client retains queued arguments, watched database keys and distinct queue-error and conflict flags until execution or discard."
    form = "model"
    concurrency = "single_owner"
}

ael.Operation(_tx, "queue") {
    title = "Queue a transaction member"
    statement = "MULTI defers eligible commands until EXEC and records admission errors that invalidate the batch."
    writes = [_tx.state("batch")]
    post = ["QUEUED confirms deferral only. DISCARD abandons the queue and removes watches."]
}

impl.Bind(_tx.operation("queue")) {
    code = [impl.symbol("queueMultiCommand"), impl.symbol("discardTransaction")]
    verified_by = [impl.file("tests/unit/multi.tcl", purpose="Checks queued results, list contents after DISCARD and cleared watches.")]
}

ael.Invariant("exec_admission") {
    title = "Transaction admission and rechecks"
    category = "security"
    statement = "EXEC skips invalid batches and checks each admitted client command against the permissions in force when it runs."
    description = "This applies to external clients. The internal AOF loading client bypasses the execution-time ACL check."
    scope = [_tx]
}

impl.Bind(ref.invariant("exec_admission")) {
    verified_by = [
        impl.file("tests/unit/acl.tcl", purpose="Revokes a key pattern before EXEC and checks NOPERM and the unchanged value. Deletes a user mid-batch and checks NOAUTH.")
        impl.file("tests/unit/multi.tcl", purpose="Checks both queued writes remain absent after EXECABORT and a watched conflict returns null.")
    ]
    unverified = [impl.Gap {reason = "The lazy-expiry WATCH case checks the null reply without checking that the queued INCR left the expired key absent."}]
}

ael.Operation(_tx, "execute") {
    title = "Execute a transaction"
    statement = "EXEC checks watched expiry and queue flags before running the batch without blocking or interleaving other client commands."
    description = "If a queued command asks to close its own connection after replying, defer the close until the whole EXEC reply is complete."
    reads = [_tx.state("batch")]
    writes = [_tx.state("batch")]
    calls = [_acl.operation("authorize")]
    errors = {
        EXECABORT = "A queue error takes precedence over a watch conflict. Discard the batch without executing it."
        conflict = "Return null and clear the batch. Watch again and reread the inputs before retrying."
        member = "Report a runtime or permission error at that position and continue. Earlier successful writes stand."
    }
    preserves = [ref.invariant("exec_admission")]
    satisfies = [ref.requirement("conditional_batch")]
}

impl.Bind(_tx.operation("execute")) {
    code = [impl.symbol("execCommand"), impl.symbol("touchWatchedKey")]
    verified_by = [impl.file("tests/unit/multi.tcl", purpose="Checks CLIENT KILL followed by GET returns both EXEC results before the connection closes.")]
    unverified = [impl.Gap {reason = "The separate abort cases would miss the wrong reply when a queue error and a watch conflict coincide."}]
}

ael.Decision("recheck_queued_access") {
    title = "Recheck access during EXEC"
    statement = "Redis rechecks authentication and authorization separately for each queued client command during execution."
    rationale = "Another session can revoke a key pattern while the transaction waits. An earlier command can even delete the executing user."
    governs = [_tx.operation("execute"), _acl.operation("authorize")]
    motivated_by = [ref.invariant("exec_admission")]
    rejected_alternatives = {queue_only = "A previously permitted write could run with revoked access."}
}

ael.Flow("optimistic_update") {
    title = "Optimistic read and update"
    statement = "A client watches before reading, queues its derived update and retries from a fresh read on conflict."
    mode = "pipeline"
    trigger = "A client issues WATCH before reading its inputs."
    steps = [
        "Read watched inputs, compute the update and enter MULTI on the same connection."
        _tx.operation("queue")
        ael.Step(_tx.operation("execute")) {action = "Distinguish a null conflict from EXECABORT and from individual errors in an executed batch."}
        "If the EXEC reply is lost, inspect the outcome before repeating any non-idempotent member."
    ]
    satisfies = [ref.requirement("conditional_batch")]
}

ael.Requirement("live_events") {
    title = "Live messages and invalidations"
    statement = "Subscribers receive live publications and tracking clients learn when previously read keys may have changed."
}

ael.Operation(_events, "publish") {
    title = "Publish to subscribers"
    statement = "PUBLISH fans out to matching local channel and pattern subscriptions and returns the local delivery count."
    description = "The same client can match several subscriptions. The count excludes remote cluster deliveries and gives no processing acknowledgment or replay cursor."
    satisfies = [ref.requirement("live_events")]
}

impl.Bind(_events.operation("publish")) {
    code = [impl.symbol("publishCommand"), impl.symbol("pubsubPublishMessageInternal")]
    verified_by = [impl.file("tests/unit/pubsub.tcl", purpose="Checks payloads and counts with two clients and after unsubscribe.")]
    unverified = [impl.Gap {reason = "Local fan-out assertions cannot detect a remote cluster delivery incorrectly included in the count."}]
}

ael.Invariant("push_order") {
    title = "Intact command replies"
    category = "consistency"
    statement = "Key invalidations generated for the executing connection cannot split its current command or transaction reply."
    scope = [_events.operation("invalidate"), _server.operation("dispatch")]
}

ael.Operation(_events, "invalidate") {
    title = "Invalidate tracked keys"
    statement = "Tracking defers invalidations for the current executing client until the outermost command finishes building its reply."
    description = "Other clients may receive pushes immediately. Release queued keys even if the current client disappeared during execution."
    satisfies = [ref.requirement("live_events")]
    preserves = [ref.invariant("push_order")]
}

impl.Bind(_events.operation("invalidate")) {
    code = [impl.symbol("trackingInvalidateKey"), impl.symbol("trackingHandlePendingKeyInvalidations")]
    verified_by = [impl.file("tests/unit/tracking.tcl", purpose="Checks a write from a second client sends the tracked key directly and through a configured redirect.")]
    unverified = [impl.Gap {reason = "Reply ordering would still pass if disconnect leaked queued key references."}]
}

impl.Bind(ref.invariant("push_order")) {
    verified_by = [impl.file("tests/unit/tracking.tcl", purpose="Reads the complete MGET or EXEC result before the next RESP3 invalidation frame.")]
}
