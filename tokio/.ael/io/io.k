# Async I/O traits, the I/O driver (reactor), io utilities, networking, and filesystem.

import ael
import ael.impl
import ael.ref
import ext

# ===================================================================
# io: traits and resource adapters
# ===================================================================

ael.Component("io") {
    title = "Async I/O layer"
    parent = ref.component("tokio")
    statement = "Defines `AsyncRead`, `AsyncWrite`, `AsyncBufRead`, `AsyncSeek`, and `ReadBuf`, and adapts OS resources to them via `PollEvented`, `AsyncFd`, stdio, and `Blocking`."
    implements = [ref.interface("async_io_traits")]
    uses = [
        ael.Use(ref.component("io_driver")) { purpose = "Registration and readiness for PollEvented and AsyncFd." }
        ael.Use(ref.component("blocking_shim")) { purpose = "Stdin/Stdout/Stderr run std I/O on blocking threads (`io::blocking::Blocking`)." }
        ael.Use(ref.component("mio_crate")) { purpose = "`mio::event::Source` bound for PollEvented." }
        ael.Use(ref.component("util")) { purpose = "Linked list and error strings." }
        ael.Use(ref.component("loom")) { purpose = "Mutex for split halves." }
    ]
    forbids = [
        ael.Forbid(ref.component("fs")) { reason = "fs implements the io traits; the trait layer never depends on concrete resources." }
        ael.Forbid(ref.component("net")) { reason = "net implements the io traits; the trait layer never depends on concrete resources." }
        ael.Forbid(ref.component("process")) { reason = "process pipes implement the io traits; the trait layer never depends on them." }
        ael.Forbid(ref.component("tokio_test")) { reason = "Production I/O code never depends on the test-helper crate." }
    ]
    preserves = [ref.invariant("readbuf_initialized_prefix")]
}

impl.Bind(ref.component("io")) {
    owns = [impl.glob("tokio/src/io/**", purpose = "Async I/O traits, `ReadBuf`, `PollEvented`, `AsyncFd`, stdio wrappers, and I/O combinators.")]
    code = [
        impl.symbol("async_read::AsyncRead", purpose = "Poll-based byte reader; `poll_read` only appends initialized bytes to `ReadBuf` and signals EOF by returning `Ready(Ok(()))` with zero bytes filled.")
        impl.symbol("async_write::AsyncWrite", purpose = "Poll-based byte writer supporting partial writes, flush, and shutdown.")
        impl.symbol("read_buf::ReadBuf", purpose = "Tracked read buffer preserving the filled <= initialized <= capacity prefix invariant.")
        impl.symbol("ReadBuf::assume_init", file = "tokio/src/io/read_buf.rs", purpose = "Unsafe boundary advancing initialized length after OS writes populate uninitialized bytes.")
        impl.symbol("ReadBuf::set_filled", file = "tokio/src/io/read_buf.rs", purpose = "Panicking boundary setting filled cursor within the initialized prefix.")
        impl.symbol("poll_evented::PollEvented::new_with_interest_and_handle", purpose = "Registers a mio source for single-reader/single-writer readiness polling.")
        impl.symbol("async_fd::AsyncFd", purpose = "Unix readiness wrapper supporting multiple concurrent waiters via `readiness()`.")
    ]
}

ael.Invariant("readbuf_initialized_prefix") {
    title = "ReadBuf initialized prefix"
    category = "safety"
    statement = "A `ReadBuf`'s filled region is always within its initialized region, which is within capacity; safe code can never expose uninitialized bytes."
    scope = [ref.component("io"), ref.interface("async_io_traits")]
}

impl.Bind(ref.invariant("readbuf_initialized_prefix")) {
    verified_by = [
        impl.symbol("tokio::tests::io_read_buf::read_buf", purpose = "Unit test verifying `ReadBuf` filled/initialized prefix bounds and panics.")
        impl.file("tokio/tests/io_read.rs", purpose = "Integration tests verifying `AsyncRead` implementations respect `ReadBuf` initialization.")
    ]
}

ext.AsyncOp(ref.component("io"), "poll_evented_read") {
    title = "PollEvented read"
    interface = ref.interface("async_io_traits")
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "single_waiter"
    statement = "Waits for read readiness, attempts the non-blocking read, and on `WouldBlock` clears exactly the observed readiness tick before retrying."
    calls = [ref.component("io_driver").operation("poll_io")]
    pre = ["At most one task reads (and one writes) a given `PollEvented` concurrently, and the OS descriptor is non-blocking."]
    post = ["Appends newly read initialized bytes into `ReadBuf`, or returns `Ready(Ok(()))` with zero bytes filled at EOF."]
    errors = {
        DriverGone = "Returns `io::Error` 'IO driver has terminated' once the runtime's I/O driver has shut down."
    }
    preserves = [ref.invariant("readbuf_initialized_prefix"), ref.invariant("would_block_rearms_readiness")]
}

impl.Bind(ref.component("io").operation("poll_evented_read")) {
    code = [impl.file("tokio/src/io/poll_evented.rs", purpose = "Polls single-reader readiness, calls `ReadBuf::assume_init` only after the OS writes `n` bytes, and clears readiness on `WouldBlock`.")]
}

ael.Assumption("poll_evented_one_reader_one_writer") {
    title = "PollEvented single reader/writer"
    statement = "Callers use a `PollEvented`-backed resource from at most one reading task and one writing task at a time."
    if_broken = "Wakers overwrite each other; notifications are lost and the displaced task hangs (memory-safe but a liveness failure)."
}

# ===================================================================
# io_driver: reactor
# ===================================================================

ael.Component("io_driver") {
    title = "I/O reactor driver"
    parent = ref.component("io")
    runtime = "driven inline by whichever scheduler thread parks on the driver stack"
    statement = "Reactor wrapping `mio::Poll`: a slab of `ScheduledIo` entries holds packed readiness, tick, and generation, plus reader/writer wakers, keyed by mio token."
    implements = [ref.interface("park_trait")]
    uses = [
        ael.Use(ref.component("mio_crate")) { purpose = "Poll, Registry, Waker, and Events." }
        ael.Use(ref.component("util")) { purpose = "Paged slab, bit packing, linked list of readiness waiters, WakeList." }
        ael.Use(ref.component("runtime")) { purpose = "Reads the thread-local context for `Handle::current`." }
        ael.Use(ref.component("coop")) { purpose = "Each readiness poll spends coop budget." }
        ael.Use(ref.component("park")) { purpose = "Implements Park and Unpark." }
        ael.Use(ref.component("loom")) { purpose = "Mutex and atomics." }
    ]
    forbids = [
        ael.Forbid(ref.component("signal")) { reason = "The signal driver layers on top of the I/O driver, never the reverse." }
        ael.Forbid(ref.component("time_driver")) { reason = "Driver layers only nest through the Park trait." }
    ]
    satisfies = [ref.requirement("nonblocking_network_io")]
    preserves = [
        ref.invariant("stale_readiness_discarded")
        ref.invariant("would_block_rearms_readiness")
        ref.invariant("driver_shutdown_wakes_waiters")
        ref.invariant("wake_outside_locks")
    ]
}

impl.Bind(ref.component("io_driver")) {
    owns = [impl.glob("tokio/src/io/driver/**", purpose = "mio-backed I/O reactor, `ScheduledIo` slab entries, and `Registration` handles.")]
    code = [
        impl.symbol("Driver", file = "tokio/src/io/driver/mod.rs", purpose = "Owns `mio::Poll`, event buffer, and tick counter; implements `Park` as the innermost driver layer.")
        impl.symbol("Handle", file = "tokio/src/io/driver/mod.rs", purpose = "Holds a `Weak` reference to driver `Inner` so I/O resources detect driver shutdown.")
        impl.symbol("scheduled_io::ScheduledIo", purpose = "Slab entry packing readiness, driver tick, and generation alongside per-entry waiter storage.")
        impl.symbol("registration::Registration::poll_read_io", purpose = "Bridges registered mio sources to readiness-driven non-blocking read syscalls.")
    ]
}

ext.AtomicBitfieldState(ref.component("io_driver"), "readiness_slab") {
    title = "I/O readiness slab"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    word_type = "AtomicUsize"
    flags = ["READINESS_16", "DRIVER_TICK_8", "GENERATION_7"]
    loom_verified = False
    statement = "Paged slab of `ScheduledIo`; each entry's `AtomicUsize` packs 16 readiness bits, an 8-bit driver tick, and a 7-bit generation."
    phases = ["open", "shut_down"]
    transitions = [
        ael.Transition {
            from = "open"
            to = "shut_down"
            via = [ref.component("io_driver").operation("shutdown")]
            condition = "Driver drop moves the slab into `Inner`; `Inner::drop` calls `ScheduledIo::shutdown` on every entry."
        }
    ]
    preserves = [ref.invariant("stale_readiness_discarded"), ref.invariant("would_block_rearms_readiness"), ref.invariant("driver_shutdown_wakes_waiters")]
}

impl.Bind(ref.component("io_driver").state("readiness_slab")) {
    code = [
        impl.symbol("scheduled_io::ScheduledIo", purpose = "Slab entry packing 16 readiness bits, 8-bit tick, and 7-bit generation.")
        impl.symbol("ADDRESS", file = "tokio/src/io/driver/mod.rs", purpose = "Bitfield packing the 24-bit slab address alongside the 7-bit generation in mio tokens.")
        impl.symbol("Waiters", file = "tokio/src/io/driver/scheduled_io.rs", purpose = "Per-entry mutex storing the single reader waker, single writer waker, and multi-waiter `readiness()` list.")
    ]
}

ext.DriverOp(ref.component("io_driver"), "register") {
    title = "Register I/O source"
    driver_layer = "io"
    delegates_park = False
    wakes_outside_lock = True
    on_driver_shutdown = "error"
    statement = "Allocates a slab slot and registers the mio source with a token encoding `(generation, address)` and the requested `Interest`."
    writes = [ref.component("io_driver").state("readiness_slab")]
    effects = ["io", "allocates"]
    when = [ael.ConfigGate { config = ref.component("runtime").config("enable_io"), any_of = ["on"] }]
    pre = ["Source is configured non-blocking and a live runtime I/O driver handle is available."]
    post = ["The source receives readiness events matching its interest until deregistration; slot reuse bumps generation."]
    errors = {
        SlabFull = "Returns 'reactor at max registered I/O resources' when the slab is exhausted."
        NoIoDriver = "`Handle::current` panics 'A Tokio 1.x context was found, but IO is disabled' when the runtime lacks `enable_io`."
        DriverGone = "Registering or deregistering after shutdown returns 'reactor gone'."
    }
    preserves = [ref.invariant("stale_readiness_discarded")]
}

impl.Bind(ref.component("io_driver").operation("register")) {
    code = [
        impl.symbol("Inner::add_source", purpose = "Allocates a slab slot, encodes `(generation, address)` into a mio token, and registers the OS source.")
        impl.symbol("Registration::new_with_interest_and_handle", purpose = "Public-internal constructor registering a mio source on a driver handle.")
    ]
}

ext.DriverOp(ref.component("io_driver"), "turn") {
    title = "I/O reactor turn"
    interface = ref.interface("park_trait")
    driver_layer = "io"
    delegates_park = False
    wakes_outside_lock = True
    on_driver_shutdown = "drain_and_wake"
    statement = "Blocks in `mio::Poll::poll` up to the given timeout, then ORs each event's readiness into the matching `ScheduledIo` and wakes interested waiters."
    writes = [ref.component("io_driver").state("readiness_slab")]
    effects = ["blocking", "io"]
    pre = ["Called by the single scheduler thread currently holding the driver lock."]
    post = [
        "Events whose token generation no longer matches the slot are dropped."
        "EINTR is treated as a successful empty turn; collected wakers fire after releasing per-entry waiter locks."
    ]
    preserves = [ref.invariant("stale_readiness_discarded"), ref.invariant("wake_outside_locks")]
}

impl.Bind(ref.component("io_driver").operation("turn")) {
    code = [
        impl.symbol("Driver::turn", purpose = "Blocks in `mio::Poll::poll`, compacts the slab every 255 turns, and dispatches readiness events.")
        impl.symbol("Driver::dispatch", purpose = "Maps a mio token to its slab slot and applies readiness to the matching `ScheduledIo`.")
        impl.symbol("ScheduledIo::set_readiness", purpose = "Updates readiness bits while rejecting mismatched generation (ABA) and stale-tick updates.")
        impl.symbol("ScheduledIo::wake0", purpose = "Drains matching reader, writer, and `readiness()` waiters into a `WakeList` and wakes them after dropping the mutex.")
    ]
}

ext.DriverOp(ref.component("io_driver"), "poll_io") {
    title = "Poll readiness I/O"
    driver_layer = "io"
    delegates_park = False
    wakes_outside_lock = True
    on_driver_shutdown = "error"
    statement = "Spends coop budget, waits for the direction's readiness, runs the non-blocking syscall, and clears readiness for that tick on `WouldBlock`."
    reads = [ref.component("io_driver").state("readiness_slab")]
    writes = [ref.component("io_driver").state("readiness_slab")]
    calls = [ref.component("coop").operation("poll_proceed")]
    pre = ["The syscall targets the registered non-blocking descriptor and direction matching the observed readiness."]
    post = [
        "A clear only applies if the driver tick still equals the event's tick, so readiness set by a newer turn survives."
        "Terminal closed readiness bits remain intact across `WouldBlock` clears."
    ]
    errors = {
        DriverGone = "Returns 'IO driver has terminated' when the driver handle no longer upgrades."
    }
    preserves = [ref.invariant("stale_readiness_discarded"), ref.invariant("would_block_rearms_readiness")]
}

impl.Bind(ref.component("io_driver").operation("poll_io")) {
    code = [
        impl.symbol("Registration::poll_io", purpose = "Spends coop budget, polls readiness, invokes the non-blocking syscall, and clears readiness on `WouldBlock`.")
        impl.symbol("Registration::poll_ready", purpose = "Polls cached readiness for a direction and registers the caller's waker when not ready.")
        impl.symbol("Registration::try_io", purpose = "Attempts a non-blocking syscall immediately and clears the observed tick on `WouldBlock`.")
        impl.symbol("ScheduledIo::clear_readiness", purpose = "Clears eligible readiness bits only if the driver tick matches the observed event, preserving terminal closed bits.")
    ]
}

ext.DriverOp(ref.component("io_driver"), "shutdown") {
    title = "I/O driver shutdown"
    driver_layer = "io"
    delegates_park = False
    wakes_outside_lock = True
    on_driver_shutdown = "drain_and_wake"
    statement = "On driver drop, every registered `ScheduledIo` sets `is_shutdown` on its waiter list and wakes all reader, writer, and readiness waiters as if fully ready."
    writes = [ref.component("io_driver").state("readiness_slab")]
    post = ["Subsequent readiness polls return the 'IO driver has terminated' error instead of hanging."]
    preserves = [ref.invariant("driver_shutdown_wakes_waiters")]
}

impl.Bind(ref.component("io_driver").operation("shutdown")) {
    code = [
        impl.symbol("ScheduledIo::shutdown", purpose = "Marks the entry's waiter list shut down and wakes all reader, writer, and readiness waiters.")
        impl.symbol("Inner::drop", purpose = "Iterates every registered slab entry on driver drop and calls `ScheduledIo::shutdown`.")
    ]
}

ael.Invariant("stale_readiness_discarded") {
    title = "Stale readiness discarded"
    category = "safety"
    statement = "Readiness is never applied to a resource registered after the event's token was issued, and never cleared using an event older than the current driver tick."
    scope = [ref.component("io_driver")]
    assumes = [ref.assumption("mio_edge_triggered_readiness")]
}

impl.Bind(ref.invariant("stale_readiness_discarded")) {
    verified_by = [
        impl.symbol("tokio::src::io::driver::scheduled_io::test_generations_assert_same", purpose = "Unit test verifying generation mismatch rejects stale tokens.")
        impl.symbol("tokio::src::util::slab::test::issue_3014", purpose = "Regression test for slab slot reuse generation tagging.")
        impl.symbol("tokio::tests::io_driver::test_drop_on_notify", purpose = "Verifies dropping a resource during readiness dispatch does not corrupt reused slots.")
    ]
}

ael.Invariant("would_block_rearms_readiness") {
    title = "WouldBlock rearms readiness"
    category = "liveness"
    statement = "A non-blocking syscall returning `WouldBlock` clears eligible cached readiness for the observed driver tick so subsequent polls re-arm on fresh OS events."
    scope = [ref.component("io_driver"), ref.component("io"), ref.component("net")]
    assumes = [ref.assumption("registered_sources_are_nonblocking"), ref.assumption("mio_edge_triggered_readiness")]
}

impl.Bind(ref.invariant("would_block_rearms_readiness")) {
    verified_by = [
        impl.symbol("tokio::tests::tcp_stream::try_read_write", purpose = "Verifies `WouldBlock` clears cached TCP readiness and re-arms on subsequent data.")
        impl.symbol("tokio::tests::io_async_fd::reset_readable", purpose = "Verifies `AsyncFd` readiness clearing re-arms on the next OS edge.")
    ]
}

ael.Invariant("driver_shutdown_wakes_waiters") {
    title = "Driver shutdown wakes waiters"
    category = "liveness"
    statement = "Shutting down a driver wakes every task waiting on it with an error result instead of leaving it pending forever."
    scope = [ref.component("io_driver"), ref.component("time_driver")]
}

impl.Bind(ref.invariant("driver_shutdown_wakes_waiters")) {
    verified_by = [
        impl.symbol("tokio::tests::io_driver_drop::drop_wakes", purpose = "Verifies dropping the I/O driver wakes pending waiters immediately.")
        impl.symbol("tokio::tests::io_driver_drop::tcp_doesnt_block", purpose = "Verifies pending TCP operations return an error instead of hanging after runtime drop.")
        impl.symbol("tokio::tests::io_async_fd::driver_shutdown_wakes_pending_race", purpose = "Regression test for waiter registration racing I/O driver shutdown.")
    ]
}

ael.Decision("generation_tagged_tokens") {
    title = "Generation-tagged slab tokens"
    statement = "mio tokens encode a slab address plus a 7-bit generation that is bumped whenever the slot is released."
    rationale = "The driver can receive events for a socket that was just closed and whose slot was reused; the generation check rejects them without extra locking."
    motivated_by = [ref.invariant("stale_readiness_discarded")]
    governs = [ref.component("io_driver").state("readiness_slab")]
    rejected_alternatives = {
        plain_slab_index = "A bare index would deliver readiness for the old socket to its replacement (ABA), causing spurious or lost wakeups."
        hashmap_registry = "A locked map from token to resource adds a lock and a hash on every dispatched event."
    }
}

# ===================================================================
# io_util
# ===================================================================

ael.Component("io_util") {
    title = "I/O combinators"
    parent = ref.component("io")
    statement = "Extension traits and combinators over the io traits: read/write helpers, `BufReader`/`BufWriter`, `copy`, `copy_bidirectional`, `split`, `duplex`, `lines`, `take`, `chain`, `empty`, and `sink`."
    consumes = [ref.interface("async_io_traits")]
    uses = [ref.component("io"), ref.component("util"), ref.component("loom"), ref.component("future"), ref.component("coop")]
    forbids = [
        ael.Forbid(ref.component("io_driver")) { reason = "Utilities work on any AsyncRead/AsyncWrite, not on reactor internals." }
        ael.Forbid(ref.component("mio_crate")) { reason = "Utilities work on any AsyncRead/AsyncWrite, not on OS resources." }
    ]
}

impl.Bind(ref.component("io_util")) {
    owns = [impl.glob("tokio/src/io/util/**", purpose = "Pure `AsyncRead`/`AsyncWrite` combinators and buffered adapters decoupled from the reactor.")]
    code = [
        impl.file("tokio/src/io/util/async_read_ext.rs", purpose = "Future-returning read helper methods layered on `AsyncRead`.")
        impl.file("tokio/src/io/util/async_write_ext.rs", purpose = "Future-returning write, flush, and shutdown helpers layered on `AsyncWrite`.")
        impl.file("tokio/src/io/util/copy.rs", purpose = "Byte copy loops that yield cooperatively through the wrapped resources' coop budget.")
    ]
}

# ===================================================================
# net
# ===================================================================

ael.Component("net") {
    title = "Async networking"
    parent = ref.component("tokio")
    statement = "TCP listener/stream/socket, UDP, Unix stream/datagram/listener with credentials, Windows named pipes, and async DNS lookup."
    implements = [ref.interface("async_io_traits")]
    uses = [
        ael.Use(ref.component("io")) { purpose = "PollEvented, Interest, Ready, and ReadBuf." }
        ael.Use(ref.component("io_driver")) { purpose = "Registration of sockets with the reactor." }
        ael.Use(ref.component("mio_crate")) { purpose = "Non-blocking socket types." }
        ael.Use(ref.component("blocking_shim")) { purpose = "Blocking DNS resolution in `to_socket_addrs`." }
        ael.Use(ref.component("future")) { purpose = "poll_fn." }
    ]
    forbids = [
        ael.Forbid(ref.component("runtime")) { reason = "Sockets reach the runtime only through io/io_driver handles and the blocking shim." }
        ael.Forbid(ref.component("fs")) { reason = "Networking does not depend on filesystem types." }
    ]
    satisfies = [ref.requirement("nonblocking_network_io")]
    preserves = [ref.invariant("would_block_rearms_readiness")]
}

impl.Bind(ref.component("net")) {
    owns = [impl.glob("tokio/src/net/**", purpose = "Reactor-backed TCP/UDP sockets, platform-gated Unix sockets and Windows named pipes, and blocking DNS resolution.")]
    code = [
        impl.symbol("listener::TcpListener::bind", purpose = "Resolves addresses and wraps a non-blocking mio listener in `PollEvented`.")
        impl.file("tokio/src/net/tcp/stream.rs", purpose = "`TcpStream` wrapping a mio socket in `PollEvented` with `AsyncRead`/`AsyncWrite` and split halves.")
        impl.file("tokio/src/net/udp.rs", purpose = "`UdpSocket` wrapping a mio UDP socket in `PollEvented`.")
        impl.symbol("ToSocketAddrs", file = "tokio/src/net/addr.rs", purpose = "Async address-resolution trait offloading hostname lookups (`lookup_host`) to the blocking pool.")
    ]
}

ext.AsyncOp(ref.component("net"), "accept") {
    title = "TCP accept"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "single_waiter"
    statement = "Awaits read readiness on the listener and accepts one connection, registering the new stream with the same reactor."
    calls = [ref.component("io_driver").operation("poll_io"), ref.component("io_driver").operation("register")]
    pre = ["Listener is bound inside a runtime with `enable_io`."]
    post = ["Cancel-safe: dropping the future before readiness consumes no queued connection; returns `(TcpStream, SocketAddr)` registered on the same reactor."]
    errors = {
        DriverGone = "Pending accepts complete with an I/O error when the runtime shuts down."
        AcceptError = "Propagates OS socket accept errors directly to the caller."
    }
    preserves = [ref.invariant("would_block_rearms_readiness")]
}

impl.Bind(ref.component("net").operation("accept")) {
    code = [
        impl.symbol("TcpListener::poll_accept", purpose = "Awaits listener read readiness and registers accepted connections on the same reactor.")
        impl.symbol("TcpListener::accept", purpose = "Cancel-safe async wrapper around `poll_accept`.")
    ]
    verified_by = [impl.symbol("tokio::tests::tcp_accept::accept_many", purpose = "Integration test verifying repeated TCP accepts across concurrent clients.")]
}

ext.AsyncOp(ref.component("net"), "connect") {
    title = "TCP connect"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "yes"
    coop_budgeted = True
    wakeup_guarantee = "single_waiter"
    statement = "Resolves target addresses, initiates a non-blocking TCP connect, awaits writability, and checks `SO_ERROR` before returning the stream."
    calls = [ref.component("blocking_shim").operation("spawn_blocking"), ref.component("io_driver").operation("register"), ref.component("io_driver").operation("poll_io")]
    pre = ["Called within an entered runtime with `enable_io` enabled."]
    post = ["Tries each resolved address in order and verifies `SO_ERROR` after writability before reporting connected."]
    errors = {
        ConnectError = "Returns the final OS connect or address-resolution error when all candidates fail."
    }
    preserves = [ref.invariant("would_block_rearms_readiness")]
}

impl.Bind(ref.component("net").operation("connect")) {
    code = [impl.symbol("TcpStream::connect", file = "tokio/src/net/tcp/stream.rs", purpose = "Resolves target addresses, initiates non-blocking TCP connect, awaits writability, and checks `SO_ERROR`.")]
    verified_by = [impl.symbol("tokio::tests::tcp_connect::connect_v4", purpose = "Integration test verifying IPv4 TCP connect handshake and `SO_ERROR` check.")]
}

# ===================================================================
# fs
# ===================================================================

ael.Component("fs") {
    title = "Async filesystem"
    parent = ref.component("tokio")
    statement = "Async filesystem API: free functions plus `File`, `OpenOptions`, `ReadDir`, and `DirBuilder` running `std::fs` calls on the blocking pool."
    implements = [ref.interface("async_io_traits")]
    uses = [
        ael.Use(ref.component("blocking_shim")) { purpose = "Every fs call is a spawn_blocking task." }
        ael.Use(ref.component("io")) { purpose = "AsyncRead/AsyncWrite/AsyncSeek and the shared blocking Buf." }
        ael.Use(ref.component("sync")) { purpose = "`File` guards its inner state with an async Mutex." }
        ael.Use(ref.component("tokio_test")) { purpose = "Dev-only: `fs::file` unit tests use tokio-test task/io mocks." }
    ]
    forbids = [
        ael.Forbid(ref.component("mio_crate")) { reason = "Filesystem I/O is blocking-pool based, never reactor based." }
        ael.Forbid(ref.component("io_driver")) { reason = "Regular files are not pollable; fs must not register with the reactor." }
    ]
    satisfies = [ref.requirement("blocking_offload")]
    preserves = [ref.invariant("file_write_completion_boundary")]
}

impl.Bind(ref.component("fs")) {
    owns = [impl.glob("tokio/src/fs/**", purpose = "Async filesystem APIs offloading `std::fs` operations to the blocking pool.")]
    code = [impl.symbol("file::File", file = "tokio/src/fs/file.rs", purpose = "Async file handle driving an `Idle`/`Busy` state machine over a reusable 16 KiB buffer (`io::blocking::MAX_BUF`).")]
}

ael.State(ref.component("fs"), "buffered_operation") {
    title = "File in-flight operation"
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    statement = "Reusable 16 KiB buffer, cursor offset, `last_write_err`, and at most one in-flight blocking task per `File`."
    phases = ["idle", "busy"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "busy"
            via = [ref.component("fs").operation("file_write")]
            condition = "Copies bytes into the reusable buffer and submits a blocking task."
        }
        ael.Transition {
            from = "busy"
            to = "idle"
            via = [ref.component("fs").operation("file_flush"), ref.component("fs").operation("sync_to_storage")]
            condition = "Joins the in-flight blocking task and reclaims the buffer plus any error."
        }
    ]
    preserves = [ref.invariant("file_write_completion_boundary")]
}

impl.Bind(ref.component("fs").state("buffered_operation")) {
    code = [impl.symbol("State", file = "tokio/src/fs/file.rs", purpose = "`Idle`/`Busy` state machine holding the reusable 16 KiB buffer or the single in-flight blocking `JoinHandle`.")]
}

ext.AsyncOp(ref.component("fs"), "file_write") {
    title = "Buffered file write"
    interface = ref.interface("async_io_traits")
    cancel_safe = "no"
    cancel_note = "Dropping a `write` future after it dispatches leaves the in-flight blocking task running in `File`'s busy slot; bytes may still reach the file."
    coop_budgeted = False
    wakeup_guarantee = "single_waiter"
    statement = "`File::poll_write` copies up to 16 KiB into the internal buffer, dispatches the blocking write, and returns `Ready` before the OS write finishes."
    calls = [ref.component("blocking_shim").operation("spawn_blocking")]
    writes = [ref.component("fs").state("buffered_operation")]
    pre = ["Runtime supports `spawn_blocking` and no incompatible seek is pending."]
    post = [
        "A write error surfaces on the next write or flush call (`last_write_err`), not on the call that queued it."
        "Dropping a `File` with an in-flight operation closes the OS handle only after that operation finishes."
    ]
    errors = {
        PriorWriteFailed = "Surfaces a deferred `last_write_err` from the preceding write before accepting new bytes."
        SeekWhileBusy = "`start_seek` panics 'must wait for poll_complete before calling start_seek' if an operation is in flight."
    }
    preserves = [ref.invariant("file_write_completion_boundary")]
}

impl.Bind(ref.component("fs").operation("file_write")) {
    code = [impl.symbol("File::poll_write", purpose = "Compensates for unread buffered-read bytes, copies up to 16 KiB into the reusable buffer, and dispatches `std::fs::File::write` on the blocking pool.")]
    verified_by = [
        impl.symbol("tokio::src::fs::file::tests::write_write_err", purpose = "Verifies deferred `last_write_err` surfaces on the subsequent write.")
        impl.symbol("tokio::src::fs::file::tests::write_twice_before_dispatch", purpose = "Verifies back-to-back writes wait for the single in-flight operation.")
    ]
}

ext.AsyncOp(ref.component("fs"), "file_flush") {
    title = "File flush"
    interface = ref.interface("async_io_traits")
    cancel_safe = "yes"
    coop_budgeted = False
    wakeup_guarantee = "single_waiter"
    statement = "Joins any in-flight blocking file operation and returns completion or any saved `last_write_err`."
    reads = [ref.component("fs").state("buffered_operation")]
    writes = [ref.component("fs").state("buffered_operation")]
    post = ["Returns `Ready(Ok(()))` only after the in-flight OS write has completed and the buffer is back in `idle`."]
    errors = {
        WriteFailed = "Returns the completed blocking write error or deferred `last_write_err`."
    }
    preserves = [ref.invariant("file_write_completion_boundary")]
}

impl.Bind(ref.component("fs").operation("file_flush")) {
    code = [
        impl.symbol("File::poll_flush", purpose = "Drains any in-flight blocking write and returns deferred `last_write_err`.")
        impl.symbol("Inner::complete_inflight", purpose = "Awaits the active blocking `JoinHandle`, reclaims the buffer, and preserves any write error.")
    ]
    verified_by = [
        impl.symbol("tokio::src::fs::file::tests::write_read_flush_err", purpose = "Verifies deferred write errors survive an intervening read and surface on flush.")
        impl.symbol("tokio::src::fs::file::tests::flush_while_idle", purpose = "Verifies flushing an idle file returns ready immediately.")
    ]
}

ext.AsyncOp(ref.component("fs"), "sync_to_storage") {
    title = "File sync to storage"
    interface = ref.interface("tokio_public_api")
    cancel_safe = "no"
    cancel_note = "Once the `sync_all`/`sync_data` blocking closure is dispatched, dropping the future does not cancel the OS fsync."
    coop_budgeted = False
    wakeup_guarantee = "single_waiter"
    statement = "Completes any in-flight file operation first, then offloads `std::fs::File::sync_all` or `sync_data` to the blocking pool."
    calls = [ref.component("blocking_shim").operation("spawn_blocking")]
    reads = [ref.component("fs").state("buffered_operation")]
    writes = [ref.component("fs").state("buffered_operation")]
    post = ["Storage sync is strictly ordered after any earlier accepted write; any prior write error remains preserved for the next write/flush."]
    errors = {
        SyncFailed = "Propagates the underlying OS sync error or blocking task cancellation error."
    }
    preserves = [ref.invariant("file_write_completion_boundary")]
}

impl.Bind(ref.component("fs").operation("sync_to_storage")) {
    code = [
        impl.symbol("File::sync_all", purpose = "Completes in-flight file operations then offloads `std::fs::File::sync_all` to the blocking pool.")
        impl.symbol("File::sync_data", purpose = "Completes in-flight file operations then offloads `std::fs::File::sync_data` to the blocking pool.")
    ]
    verified_by = [
        impl.symbol("tokio::src::fs::file::tests::sync_all_ordered_after_write", purpose = "Verifies `sync_all` strictly serializes after an in-flight buffered write.")
        impl.symbol("tokio::src::fs::file::tests::sync_all_err_ordered_after_write", purpose = "Verifies a prior write error is preserved across `sync_all`.")
    ]
}

ael.Invariant("file_write_completion_boundary") {
    title = "File write completion boundary"
    category = "consistency"
    statement = "`File::poll_write` may return before physical OS write completion; `flush`, `sync_all`, and `sync_data` serialize after any in-flight write and preserve deferred write errors."
    scope = [ref.component("fs")]
}

impl.Bind(ref.invariant("file_write_completion_boundary")) {
    verified_by = [
        impl.symbol("tokio::src::fs::file::tests::write_write_err", purpose = "Verifies deferred write errors surface on the next write.")
        impl.symbol("tokio::src::fs::file::tests::write_read_flush_err", purpose = "Verifies deferred write errors surface on flush even after a read.")
        impl.symbol("tokio::src::fs::file::tests::sync_all_ordered_after_write", purpose = "Verifies `sync_all` completes only after prior in-flight writes finish.")
    ]
}
