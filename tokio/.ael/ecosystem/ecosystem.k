# Ecosystem crates layered on tokio: tokio-macros, tokio-util, tokio-stream, and tokio-test.

import ael
import ael.impl
import ael.ref
import ext

# ===================================================================
# tokio-macros
# ===================================================================

ael.Component("tokio_macros") {
    title = "Tokio proc-macros"
    runtime = "proc_macro crate executed by rustc at compile time"
    statement = "Proc-macro crate: `#[tokio::main]` and `#[tokio::test]` rewrite an async fn into a runtime builder plus `block_on`, and `select!` helpers generate output enums and clean patterns."
    implements = [ref.interface("runtime_entry_macros")]
    uses = [
        ael.Use(ref.component("rust_macro_tooling")) { purpose = "Parses attribute tokens and emits generated Rust AST." }
    ]
    forbids = [ael.Forbid(ref.component("tokio")) { reason = "A proc-macro crate must not depend on the runtime it generates code for; tokio depends on tokio-macros." }]
    satisfies = [ref.requirement("deterministic_testing")]
    preserves = [ref.invariant("pause_requires_current_thread")]
}

impl.Bind(ref.component("tokio_macros")) {
    owns = [impl.glob("tokio-macros/**", purpose = "Proc-macro crate emitting `tokio::runtime::Builder` entrypoints and `select!` helper AST without linking `tokio`.")]
    code = [
        impl.symbol("entry::main", purpose = "Expands `#[tokio::main]` into a `Builder` + `block_on` wrapper targeting public `tokio::runtime::Builder` paths.")
        impl.symbol("entry::test", purpose = "Expands `#[tokio::test]` into a `#[test]` function defaulting to `current_thread`.")
        impl.symbol("select::declare_output_enum", purpose = "Generates the private output enum consumed by Tokio's declarative `select!` macro.")
    ]
}

ael.Operation(ref.component("tokio_macros"), "expand_entry") {
    title = "Expand entry attribute"
    interface = ref.interface("runtime_entry_macros")
    statement = "Parses attribute args into a runtime Configuration and wraps the fn body as `Builder::new_<flavor>()[.worker_threads(n)][.start_paused(b)].enable_all().build().unwrap().block_on(body)`."
    when = [ael.ConfigGate { config = ref.component("tokio").config("macros"), any_of = ["on"] }]
    pre = ["Annotated item is an `async fn` and the consumer crate enables `rt` (plus `rt-multi-thread` for `multi_thread`)."]
    post = [
        "`main` defaults to `multi_thread`; `test` defaults to `current_thread` and adds `#[test]`."
        "Without `rt-multi-thread`, tokio re-exports `main_rt`/`test_rt`, which reject `multi_thread`; without `rt`, `main_fail`/`test_fail` emit a compile error."
    ]
    errors = {
        InvalidFlavor = "Compile error naming the valid flavors (and renamed basic_scheduler/threaded_scheduler)."
        WorkerThreadsOnCurrentThread = "Compile error: `worker_threads` requires the `multi_thread` flavor."
        StartPausedOnMultiThread = "Compile error: `start_paused` requires the `current_thread` flavor."
        NotAsync = "Compile error when the annotated fn is not `async`."
    }
    preserves = [ref.invariant("pause_requires_current_thread")]
}

impl.Bind(ref.component("tokio_macros").operation("expand_entry")) {
    code = [
        impl.symbol("entry::build_config", purpose = "Validates `flavor`, `worker_threads`, and `start_paused` attribute combinations at compile time.")
        impl.symbol("entry::parse_knobs", purpose = "Emits `Builder` setup and `block_on` tokens around the user's `async fn` body.")
    ]
    verified_by = [
        impl.symbol("tests-build::tests::macros::compile_fail_full", purpose = "trybuild suite pinning compile-fail diagnostics for invalid entry attributes.")
        impl.symbol("tests-integration::tests::macros_main::main_with_spawn", purpose = "Integration test verifying expanded `#[tokio::main]` executes spawned tasks.")
    ]
}

# ===================================================================
# tokio-util
# ===================================================================

ael.Component("tokio_util") {
    title = "Tokio util crate"
    runtime = "in_process_rust_crate (0.7, pre-1.0)"
    statement = "Utilities on top of tokio: codecs and `Framed` transports, `CancellationToken`, `PollSemaphore`, `ReusableBoxFuture`, `DelayQueue`, `UdpFramed`, io stream/reader bridges, and `futures-io` compat."
    consumes = [ref.interface("tokio_public_api"), ref.interface("async_io_traits")]
    uses = [ref.component("tokio")]
    forbids = [ael.Forbid(ref.component("tokio_stream")) { reason = "tokio-stream depends on tokio-util (optional); the reverse edge would create a crate cycle." }]
    satisfies = [ref.requirement("framed_and_stream_utilities")]
}

impl.Bind(ref.component("tokio_util")) {
    owns = [impl.glob("tokio-util/**", purpose = "Pre-1.0 ecosystem utilities layered strictly on Tokio's public API.")]
    code = [impl.file("tokio-util/src/lib.rs", purpose = "Crate root gating `codec`, `net`, `compat`, `io`, `rt`, and `time` behind Cargo features.")]
}

ael.Component("tokio_util_codec") {
    title = "Framed byte codecs"
    parent = ref.component("tokio_util")
    statement = "`Decoder`/`Encoder` traits and `Framed`/`FramedRead`/`FramedWrite` adapters turning `AsyncRead`/`AsyncWrite` byte streams into `Stream`/`Sink` of frames."
    implements = [ref.interface("framed_transport"), ref.interface("length_delimited_frames")]
    consumes = [ref.interface("async_io_traits")]
    satisfies = [ref.requirement("framed_and_stream_utilities")]
    preserves = [ref.invariant("length_delimited_frame_limit"), ref.invariant("framed_eof_drains")]
}

impl.Bind(ref.component("tokio_util_codec")) {
    owns = [impl.glob("tokio-util/src/codec/**", purpose = "Codec traits, framed adapters, and built-in codecs (bytes, lines, any-delimiter, length-delimited) over reusable `BytesMut` buffers.")]
    code = [
        impl.symbol("decoder::Decoder", purpose = "Stateful byte-stream decoder resuming across partial reads and EOF.")
        impl.symbol("encoder::Encoder", purpose = "Frame serializer appending encoded bytes into a reusable outbound `BytesMut`.")
        impl.file("tokio-util/src/codec/framed_impl.rs", purpose = "Shared `FramedImpl` state machine implementing `Stream` and `Sink` over buffered transports.")
    ]
}

ael.Config(ref.component("tokio_util_codec"), "max_frame_length") {
    title = "Max frame length"
    set_at = "dynamic"
    default = "8 MiB"
    statement = "`LengthDelimitedCodec`'s maximum frame payload, set by the builder or `set_max_frame_length` (takes effect on the next frame head)."
}

ael.State(ref.component("tokio_util_codec"), "read_frame_buffer") {
    title = "Framed read buffer"
    form = "stream"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Reusable `BytesMut` retaining undecoded input alongside readability, EOF, and error flags across polls."
    phases = ["reading", "framing", "draining_eof", "paused", "errored"]
    transitions = [
        ael.Transition {
            from = "reading"
            to = "framing"
            via = [ref.component("tokio_util_codec").operation("read_frame")]
            condition = "Transport read yields additional bytes."
        }
        ael.Transition {
            from = "framing"
            to = "reading"
            via = [ref.component("tokio_util_codec").operation("read_frame")]
            condition = "`Decoder::decode` returns `Ok(None)` needing more bytes."
        }
        ael.Transition {
            from = "reading"
            to = "draining_eof"
            via = [ref.component("tokio_util_codec").operation("read_frame")]
            condition = "Transport read returns 0 bytes at a new EOF."
        }
        ael.Transition {
            from = "draining_eof"
            to = "paused"
            via = [ref.component("tokio_util_codec").operation("read_frame")]
            condition = "`Decoder::decode_eof` emits no more frames."
        }
        ael.Transition {
            from = "paused"
            to = "framing"
            via = [ref.component("tokio_util_codec").operation("read_frame")]
            condition = "Underlying reader resumes after EOF and supplies fresh bytes."
        }
        ael.Transition {
            from = "reading"
            to = "errored"
            via = [ref.component("tokio_util_codec").operation("read_frame")]
            condition = "Underlying transport returns an I/O error."
        }
        ael.Transition {
            from = "framing"
            to = "errored"
            via = [ref.component("tokio_util_codec").operation("read_frame")]
            condition = "`Decoder::decode` or `decode_eof` returns an error."
        }
        ael.Transition {
            from = "errored"
            to = "paused"
            via = [ref.component("tokio_util_codec").operation("read_frame")]
            condition = "Poll following an error yields `None` and clears the error flag."
        }
    ]
    preserves = [ref.invariant("framed_eof_drains")]
}

ext.AsyncOp(ref.component("tokio_util_codec"), "read_frame") {
    title = "Read framed item"
    interface = ref.interface("framed_transport")
    cancel_safe = "yes"
    coop_budgeted = False
    wakeup_guarantee = "single_waiter"
    statement = "Attempts decoding buffered bytes before reading more from the transport, draining `decode_eof` frames on EOF and resuming if more bytes later arrive."
    reads = [ref.component("tokio_util_codec").state("read_frame_buffer")]
    writes = [ref.component("tokio_util_codec").state("read_frame_buffer")]
    post = [
        "Incomplete frame bytes stay buffered across `Pending` polls and dropped `next()` futures."
        "After EOF drains, a transport yielding new bytes resumes framing."
    ]
    errors = {
        ReadOrDecode = "Yields the I/O or codec error once, then returns `None` on the next poll."
    }
    preserves = [ref.invariant("framed_eof_drains")]
}

impl.Bind(ref.component("tokio_util_codec").operation("read_frame")) {
    code = [
        impl.symbol("FramedImpl::poll_next", file = "tokio-util/src/codec/framed_impl.rs", purpose = "Drives read/framing/EOF/error state transitions while retaining partial frames in `BytesMut`.")
        impl.symbol("Decoder::decode_eof", file = "tokio-util/src/codec/decoder.rs", purpose = "Emits final buffered frames once the transport reaches EOF.")
    ]
}

ext.AsyncOp(ref.component("tokio_util_codec"), "flush_frames") {
    title = "Flush framed writes"
    interface = ref.interface("framed_transport")
    cancel_safe = "yes"
    coop_budgeted = False
    wakeup_guarantee = "single_waiter"
    statement = "Drains encoded outbound bytes by actual write progress, flushes the inner transport, and shuts it down on `poll_close`."
    effects = ["io"]
    post = [
        "Partial writes consume only the written prefix; `Pending` retains the unwritten suffix."
        "`poll_close` finishes flushing all buffered bytes before polling transport shutdown."
    ]
    errors = {
        WriteZero = "A zero-byte transport write while bytes remain buffered returns `io::ErrorKind::WriteZero`."
    }
}

impl.Bind(ref.component("tokio_util_codec").operation("flush_frames")) {
    code = [
        impl.symbol("FramedImpl::poll_ready", file = "tokio-util/src/codec/framed_impl.rs", purpose = "Applies outbound backpressure by flushing when the write buffer reaches the high-water mark.")
        impl.symbol("FramedImpl::start_send", file = "tokio-util/src/codec/framed_impl.rs", purpose = "Encodes one item into the reusable outbound `BytesMut` buffer.")
        impl.symbol("FramedImpl::poll_flush", file = "tokio-util/src/codec/framed_impl.rs", purpose = "Drains buffered outbound bytes by actual write progress and flushes the inner transport.")
        impl.symbol("FramedImpl::poll_close", file = "tokio-util/src/codec/framed_impl.rs", purpose = "Flushes all remaining buffered bytes before polling transport shutdown.")
    ]
    verified_by = [impl.symbol("tokio-util::tests::framed_write::write_hits_backpressure", purpose = "Verifies `FramedWrite` applies backpressure and preserves partial write suffixes.")]
}

ael.Operation(ref.component("tokio_util_codec"), "decode_length_delimited") {
    title = "Decode length-delimited frame"
    interface = ref.interface("length_delimited_frames")
    statement = "Reads the length header, rejects lengths above `max_frame_length` before reserving payload space, then returns the frame once fully buffered."
    effects = ["allocates"]
    pre = ["Both peers agree on length-field width, endianness, header offset, skip, and adjustment."]
    post = ["Returns `Ok(None)` and reserves capacity when the frame is incomplete; decode state persists between calls."]
    errors = {
        FrameTooBig = "`io::ErrorKind::InvalidData` wrapping `LengthDelimitedCodecError` ('frame size too big') on decode or encode."
        InvalidAdjustment = "`io::ErrorKind::InvalidInput` if the configured length adjustment overflows or underflows."
    }
    preserves = [ref.invariant("length_delimited_frame_limit")]
}

impl.Bind(ref.component("tokio_util_codec").operation("decode_length_delimited")) {
    code = [
        impl.symbol("LengthDelimitedCodec::decode_head", purpose = "Parses the wire length prefix and rejects frames exceeding `max_frame_length` before reserving buffer space.")
        impl.symbol("LengthDelimitedCodec::decode", purpose = "Transitions between header and payload parsing while retaining partial frame bytes across polls.")
    ]
}

ael.Invariant("length_delimited_frame_limit") {
    title = "Length-delimited frame limit"
    category = "security"
    statement = "`LengthDelimitedCodec` never allocates for, decodes, or encodes a frame whose declared length exceeds `max_frame_length`."
    description = "Protects peers from memory exhaustion by a hostile wire length prefix."
    scope = [ref.component("tokio_util_codec")]
}

impl.Bind(ref.invariant("length_delimited_frame_limit")) {
    verified_by = [
        impl.symbol("tokio-util::tests::length_delimited::read_max_frame_len", purpose = "Verifies oversized incoming wire headers fail before allocating payload space.")
        impl.symbol("tokio-util::tests::length_delimited::write_max_frame_len", purpose = "Verifies encoding a payload above `max_frame_length` fails with `InvalidData`.")
        impl.symbol("tokio-util::tests::length_delimited::read_update_max_frame_len_in_flight", purpose = "Verifies dynamic `set_max_frame_length` applies cleanly to the next frame head.")
    ]
}

ael.Invariant("framed_eof_drains") {
    title = "Framed EOF drains cleanly"
    category = "consistency"
    statement = "At a new transport EOF, `FramedRead` emits all remaining `decode_eof` items before returning `None` and resumes if more bytes later arrive."
    scope = [ref.component("tokio_util_codec")]
}

impl.Bind(ref.invariant("framed_eof_drains")) {
    verified_by = [
        impl.symbol("tokio-util::tests::framed_read::multi_frames_on_eof", purpose = "Verifies multiple trailing frames emit from `decode_eof` before stream termination.")
        impl.symbol("tokio-util::tests::framed_read::read_eof_then_resume", purpose = "Verifies framing resumes if the transport supplies fresh bytes after EOF.")
    ]
}

ael.Decision("framed_buffer_reuse") {
    title = "Reusable framed BytesMut"
    statement = "Retain partial inbound and outbound bytes in reusable `BytesMut` buffers owned by `FramedImpl` rather than allocating per poll."
    rationale = "Amortizes allocation across polls, lets decoders reserve exact frame capacity once headers arrive, and preserves partial frames across `Pending` and EOF."
    governs = [ref.component("tokio_util_codec"), ref.component("tokio_util_codec").state("read_frame_buffer")]
    rejected_alternatives = {
        per_poll_buffer = "Allocating per read loses partial frames and adds heap traffic on every socket poll."
        unbounded_buffer = "Allowing arbitrary wire lengths without checking `max_frame_length` first enables peer OOM attacks."
    }
}

ael.Component("tokio_util_sync") {
    title = "Tokio util sync"
    parent = ref.component("tokio_util")
    statement = "`CancellationToken` trees, `PollSemaphore`, `PollSender`, and `ReusableBoxFuture` layered on `tokio::sync`."
    uses = [ref.component("sync"), ref.component("sync_mpsc")]
    satisfies = [ref.requirement("framed_and_stream_utilities")]
    preserves = [ref.invariant("cancellation_flows_downward")]
}

impl.Bind(ref.component("tokio_util_sync")) {
    owns = [impl.glob("tokio-util/src/sync/**", purpose = "Hierarchical `CancellationToken`, `PollSemaphore`, `PollSender`, and `ReusableBoxFuture`.")]
    code = [impl.symbol("cancellation_token::CancellationToken", purpose = "Cloneable handle to a node in a hierarchical cancellation tree.")]
}

ext.AtomicBitfieldState(ref.component("tokio_util_sync"), "cancellation_tree") {
    title = "Cancellation token tree"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    word_type = "AtomicU32"
    flags = ["IS_CANCELLED", "IS_CANCELLING", "REF_COUNT"]
    exclusive_bits = ["IS_CANCELLING vs IS_CANCELLED"]
    ref_counted = True
    loom_verified = True
    statement = "Reference-counted token tree node packing cancellation phase bits with ref-count, paired with per-node mutexes guarding waiter and child lists."
    phases = ["active", "cancelling", "cancelled"]
    transitions = [
        ael.Transition {
            from = "active"
            to = "cancelling"
            via = [ref.component("tokio_util_sync").operation("cancel")]
            condition = "First caller wins the atomic CAS to enter cancelling."
        }
        ael.Transition {
            from = "cancelling"
            to = "cancelled"
            via = [ref.component("tokio_util_sync").operation("cancel")]
            condition = "Waiters are woken, child list is detached under lock, and downward propagation completes."
        }
    ]
    preserves = [ref.invariant("cancellation_flows_downward")]
}

impl.Bind(ref.component("tokio_util_sync").state("cancellation_tree")) {
    code = [
        impl.symbol("cancellation_token::CancellationToken", purpose = "Public tree handle referencing an atomic `CancellationTokenState` node.")
        impl.symbol("CancellationTokenState", file = "tokio-util/src/sync/cancellation_token.rs", purpose = "Packed `AtomicU32` phase/ref-count node paired with per-node waiter and child mutexes.")
    ]
}

ael.Operation(ref.component("tokio_util_sync"), "cancel") {
    title = "Cancel token subtree"
    statement = "CAS-transitions the token to `Cancelling`, then under its mutex marks it cancelled, wakes all waiters, and detaches the child list; children cancel after the lock drops."
    writes = [ref.component("tokio_util_sync").state("cancellation_tree")]
    post = [
        "Idempotent: a second cancel returns immediately."
        "Child tokens created after the parent was cancelled start cancelled."
    ]
    preserves = [ref.invariant("cancellation_flows_downward")]
}

impl.Bind(ref.component("tokio_util_sync").operation("cancel")) {
    code = [
        impl.symbol("CancellationToken::cancel", purpose = "Public idempotent subtree cancellation entrypoint.")
        impl.symbol("CancellationToken::child_token", purpose = "Creates a linked child token, or a pre-cancelled token if the parent is already cancelled.")
        impl.symbol("CancellationTokenState::cancel", file = "tokio-util/src/sync/cancellation_token.rs", purpose = "CAS-enters cancelling, wakes waiters, detaches children under lock, and cancels children after unlocking to avoid recursive locking.")
        impl.symbol("CancellationTokenState::unregister_child", file = "tokio-util/src/sync/cancellation_token.rs", purpose = "Unlinks a dropping child token, deferring cleanup to the parent if the child list was already detached during cancellation.")
    ]
}

ext.AsyncOp(ref.component("tokio_util_sync"), "await_cancellation") {
    title = "Await token cancellation"
    cancel_safe = "yes"
    coop_budgeted = False
    wakeup_guarantee = "broadcast_all"
    loom_tested = True
    statement = "Registers a pinned waiter in the token's intrusive list and completes immediately once the token enters `cancelling` or `cancelled`."
    reads = [ref.component("tokio_util_sync").state("cancellation_tree")]
    writes = [ref.component("tokio_util_sync").state("cancellation_tree")]
    post = ["Dropping the future unlinks any pending waiter without cancelling the token."]
    preserves = [ref.invariant("cancellation_flows_downward")]
}

impl.Bind(ref.component("tokio_util_sync").operation("await_cancellation")) {
    code = [
        impl.symbol("CancellationToken::cancelled", file = "tokio-util/src/sync/cancellation_token.rs", purpose = "Creates a cancel-safe future awaiting cancellation of this token or any ancestor.")
        impl.symbol("WaitForCancellationFuture::poll", file = "tokio-util/src/sync/cancellation_token.rs", purpose = "Registers the pinned waiter node or completes immediately if already cancelling/cancelled.")
        impl.symbol("WaitForCancellationFuture::drop", file = "tokio-util/src/sync/cancellation_token.rs", purpose = "Unlinks a pending waiter node cleanly without cancelling the token.")
    ]
    verified_by = [impl.symbol("tokio-util::tests::sync_cancellation_token::cancel_token", purpose = "Verifies awaiting `cancelled()` completes when the token is cancelled.")]
}

ael.Invariant("cancellation_flows_downward") {
    title = "Cancellation flows downward"
    category = "consistency"
    statement = "Cancelling a token cancels all its descendants and wakes every waiter; cancelling a child never cancels its parent or siblings."
    scope = [ref.component("tokio_util_sync")]
}

impl.Bind(ref.invariant("cancellation_flows_downward")) {
    verified_by = [
        impl.symbol("tokio-util::tests::sync_cancellation_token::cancel_child_token_through_parent", purpose = "Verifies parent cancellation propagates to child tokens.")
        impl.symbol("tokio-util::tests::sync_cancellation_token::cancel_child_token_without_parent", purpose = "Verifies cancelling a child leaves its parent and siblings active.")
        impl.symbol("tokio-util::tests::sync_cancellation_token::create_child_token_after_parent_was_cancelled", purpose = "Verifies child tokens created under a cancelled parent start cancelled.")
        impl.symbol("tokio-util::src::sync::tests::loom_cancellation_token::cancel_parent_and_child", purpose = "Loom check for racing parent and child cancellation and drops.")
    ]
}

ael.Component("tokio_util_time") {
    title = "DelayQueue"
    parent = ref.component("tokio_util")
    statement = "`DelayQueue`: a slab-backed queue of values that become available at their deadlines, using a private timing wheel driven by one `tokio::time::Sleep`."
    uses = [ref.component("time")]
    satisfies = [ref.requirement("timers"), ref.requirement("framed_and_stream_utilities")]
    preserves = [ref.invariant("delay_queue_deadline_order")]
}

impl.Bind(ref.component("tokio_util_time")) {
    owns = [impl.glob("tokio-util/src/time/**", purpose = "`DelayQueue` slab-backed private timing wheel driven by one `tokio::time::Sleep`.")]
    code = [impl.symbol("delay_queue::DelayQueue", purpose = "Keyed delay queue yielding values as their deadlines expire.")]
}

ael.State(ref.component("tokio_util_time"), "delayed_entries") {
    title = "DelayQueue entries"
    form = "pool"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Slab of keyed values, private hierarchical wheel, expired stack, and a single active `Sleep` armed for the earliest deadline."
    preserves = [ref.invariant("delay_queue_deadline_order")]
}

ext.AsyncOp(ref.component("tokio_util_time"), "delay_queue_poll_expired") {
    title = "Poll expired DelayQueue"
    cancel_safe = "yes"
    coop_budgeted = False
    wakeup_guarantee = "single_waiter"
    statement = "Yields and removes the earliest expired entry, or arms the internal `Sleep` for the next scheduled deadline."
    reads = [ref.component("tokio_util_time").state("delayed_entries")]
    writes = [ref.component("tokio_util_time").state("delayed_entries")]
    post = [
        "`Ready(None)` means the queue is currently empty; subsequent inserts allow it to yield again."
        "Entries yield in deadline order (order among equal deadlines is unspecified) and free their slab slot on removal."
    ]
    preserves = [ref.invariant("delay_queue_deadline_order")]
}

impl.Bind(ref.component("tokio_util_time").operation("delay_queue_poll_expired")) {
    code = [
        impl.symbol("DelayQueue::poll_expired", file = "tokio-util/src/time/delay_queue.rs", purpose = "Pops the earliest expired entry or arms the single internal `Sleep` for the next deadline.")
        impl.symbol("DelayQueue::reset_at", file = "tokio-util/src/time/delay_queue.rs", purpose = "Moves a keyed entry to a new deadline without invalidating other keys.")
    ]
    verified_by = [
        impl.symbol("tokio-util::tests::time_delay_queue::delay_queue_poll_expired_when_empty", purpose = "Verifies empty `DelayQueue` returns `Ready(None)` and resumes on later inserts.")
        impl.symbol("tokio-util::tests::time_delay_queue::expire_first_key_when_reset_to_expire_earlier", purpose = "Verifies resetting a key earlier preempts the armed `Sleep` deadline.")
    ]
}

ael.Invariant("delay_queue_deadline_order") {
    title = "DelayQueue deadline order"
    category = "consistency"
    statement = "`DelayQueue` yields expired entries in deadline order, and resetting or removing an entry preserves all other keys."
    scope = [ref.component("tokio_util_time")]
}

impl.Bind(ref.invariant("delay_queue_deadline_order")) {
    verified_by = [
        impl.symbol("tokio-util::tests::time_delay_queue::single_short_delay", purpose = "Verifies basic short delay insertion and expiration.")
        impl.symbol("tokio-util::tests::time_delay_queue::reset_entry", purpose = "Verifies resetting a key preserves ordering and all sibling keys.")
        impl.symbol("tokio-util::tests::time_delay_queue::expires_before_last_insert", purpose = "Verifies inserting an earlier deadline fires before a previously inserted later deadline.")
    ]
}

# ===================================================================
# tokio-stream
# ===================================================================

ael.Component("tokio_stream") {
    title = "Tokio stream crate"
    runtime = "in_process_rust_crate (0.1, pre-1.0)"
    statement = "Stream utilities for tokio: `StreamExt` combinators, `StreamMap`, iter/once/empty/pending sources, and wrappers adapting tokio types (channels, intervals, listeners, signals, lines) to `futures_core::Stream`."
    consumes = [ref.interface("tokio_public_api"), ref.interface("async_io_traits")]
    uses = [
        ael.Use(ref.component("tokio")) { purpose = "Wraps tokio sync, time, net, fs, io, and signal types." }
        ael.Use(ref.component("tokio_util")) { purpose = "Optional: ReusableBoxFuture for broadcast/watch wrappers." }
    ]
    forbids = [ael.Forbid(ref.component("tokio_test")) { reason = "tokio-test depends on tokio-stream; production stream code must not depend on test helpers." }]
    satisfies = [ref.requirement("framed_and_stream_utilities")]
}

impl.Bind(ref.component("tokio_stream")) {
    owns = [impl.glob("tokio-stream/**", purpose = "Pre-1.0 `StreamExt` combinators, `StreamMap`, and Tokio-to-`Stream` adapters kept outside `tokio` 1.x.")]
    code = [
        impl.symbol("stream_ext::StreamExt", purpose = "Extension trait adding async stream combinators (`next`, `timeout`, `merge`, `throttle`).")
        impl.symbol("stream_map::StreamMap", purpose = "Keyed dynamic set of multiplexed `Stream`s yielding `(K, V)` items.")
    ]
}

# ===================================================================
# tokio-test
# ===================================================================

ael.Component("tokio_test") {
    title = "Tokio test helpers"
    runtime = "in_process_rust_crate used as a dev-dependency"
    statement = "Test helpers: `task::spawn` mock-waker harness, `io::Mock` scripted reader/writer, `block_on`, and `assert_ready!`/`assert_pending!` macros."
    consumes = [ref.interface("tokio_public_api"), ref.interface("async_io_traits")]
    uses = [ref.component("tokio"), ref.component("tokio_stream")]
    forbids = [ael.Forbid(ref.component("fs")) { reason = "Mocks stay in memory and deterministic; they never touch the real filesystem." }]
    satisfies = [ref.requirement("deterministic_testing")]
}

impl.Bind(ref.component("tokio_test")) {
    owns = [impl.glob("tokio-test/**", purpose = "Deterministic unit-test harnesses (`task::Spawn`, `io::Mock`, and poll assertion macros).")]
    code = [
        impl.symbol("task::Spawn", purpose = "Mock-waker future polling harness tracking notifications without spawning a runtime.")
        impl.symbol("io::Mock", purpose = "Scripted `AsyncRead`/`AsyncWrite` mock that panics on unexpected I/O and drives `wait` steps via Tokio time for deterministic paused-clock tests.")
    ]
}
