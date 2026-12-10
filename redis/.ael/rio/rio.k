import ael
import ael.impl
import ael.ref
import ext

ael.Interface("rio_stream_api") {
    mechanism = "api"
    compatibility = "internal polymorphic stream vtable (buffer, file, conn, fd backends)"
    title = "Polymorphic Redis I/O stream API (rio)"
    statement = "Provides uniform read, write, tell, flush, incremental CRC64 checksum, file autosync, and RESP bulk serialization over four concrete I/O backends."
    preserves = [ref.invariant("rio_sticky_error_latches"), ref.invariant("rio_conn_read_limit_bounded")]
}

ael.Invariant("rio_sticky_error_latches") {
    category = "safety"
    title = "RIO read and write errors latch until explicitly cleared"
    statement = "Once a backend read or write returns 0, rioRead/rioWrite sets RIO_FLAG_READ_ERROR or RIO_FLAG_WRITE_ERROR and short-circuits all subsequent operations to 0 until rioClearErrors is called."
    scope = [ref.component("rio")]
}

ael.Invariant("rio_conn_read_limit_bounded") {
    category = "safety"
    title = "Socket-backed rioConnRead enforces read_limit ceiling"
    statement = "When initialized with a non-zero read_limit, rioConnRead refuses to read or buffer past read_limit bytes and fails with EOVERFLOW, preserving trailing replication stream bytes."
    scope = [ref.component("rio")]
}

ael.State(ref.component("rio"), "stream_handle") {
    form = "stream"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    phases = ["ready", "read_error", "write_error"]
    transitions = [
        ael.Transition {
            from = "ready"
            to = "read_error"
            via = [ref.component("rio").operation("read_stream")]
            condition = "backend read returned 0 (EOF, short read, or EOVERFLOW)"
        }
        ael.Transition {
            from = "ready"
            to = "write_error"
            via = [ref.component("rio").operation("write_stream")]
            condition = "backend write or autosync returned 0"
        }
    ]
    title = "RIO stream state (struct _rio)"
    statement = "Holds backend vtable pointers, incremental CRC64 checksum, sticky error flags, processed byte counter, max_processing_chunk, and backend-specific I/O union."
    preserves = [ref.invariant("rio_sticky_error_latches"), ref.invariant("rio_conn_read_limit_bounded")]
}

ext.RedisOp(ref.component("rio"), "read_stream") {
    interface = ref.interface("rio_stream_api")
    exec_context = "main_or_fork_child"
    title = "Read exact byte count with sticky error latch, CRC64, and read_limit"
    statement = "Reads len bytes in max_processing_chunk increments, updates incremental CRC64 on each chunk, enforces rioConnRead read_limit (returning EOVERFLOW without over-reading trailing replication bytes), and latches RIO_FLAG_READ_ERROR on any short read."
    reads = [ref.component("rio").state("stream_handle")]
    writes = [ref.component("rio").state("stream_handle")]
    effects = ["io"]
    errors = {
        ZeroReturn = "Short read, EOF, conn read_limit overflow (EOVERFLOW), or unsupported read on write-only fd backend; latches RIO_FLAG_READ_ERROR."
    }
    preserves = [ref.invariant("rio_sticky_error_latches"), ref.invariant("rio_conn_read_limit_bounded")]
}

ext.RedisOp(ref.component("rio"), "write_stream") {
    interface = ref.interface("rio_stream_api")
    exec_context = "main_or_fork_child"
    durability_stage = "page_cache"
    commits = "Writes len bytes to buffer, stdio file (with double-window sync_file_range/fsync every autosync bytes), or buffered pipe fd while updating CRC64."
    rollback_on_error = "Latches RIO_FLAG_WRITE_ERROR so all subsequent rioWrite calls return 0 immediately; callers unlink incomplete temp files or abort diskless pipe streams."
    title = "Write exact byte count with sticky error latch, CRC64, and autosync"
    statement = "Updates CRC64 and writes len bytes in max_processing_chunk increments; file backend flushes and pipelines sync_file_range/fsync at autosync boundaries, fd backend retries EINTR and maps EWOULDBLOCK to ETIMEDOUT, and any error latches RIO_FLAG_WRITE_ERROR."
    reads = [ref.component("rio").state("stream_handle")]
    writes = [ref.component("rio").state("stream_handle")]
    effects = ["io"]
    errors = {
        ZeroReturn = "Disk write, sync_file_range/fsync, pipe write timeout (ETIMEDOUT), or unsupported write on read-only conn backend; latches RIO_FLAG_WRITE_ERROR."
    }
    preserves = [ref.invariant("rio_sticky_error_latches")]
}

ael.Decision("sync_file_range_double_window") {
    title = "Double-window sync_file_range for incremental RDB/AOF autosync on Linux"
    statement = "When HAVE_SYNC_FILE_RANGE is available, rioFileWrite starts async writeout of the current autosync chunk and waits on the prior chunk (one window behind) rather than calling blocking fsync on every chunk."
    rationale = "Pipelining one autosync chunk ahead bounds dirty page-cache accumulation while keeping disk write throughput high during large BGSAVE and BGREWRITEAOF runs; non-Linux platforms fall back to redis_fsync."
    motivated_by = [ref.constraint("posix_c_portability")]
    governs = [ref.component("rio"), ref.component("rio").operation("write_stream")]
    rejected_alternatives = {
        defer_all_sync_to_close = "Relying purely on OS page-cache flush causes massive dirty-page writeback spikes that stall concurrent event-loop latency."
        sync_every_chunk_synchronously = "Blocking on each chunk immediately stalls the child writer between every 4 MiB write."
    }
}

impl.Bind(ref.interface("rio_stream_api")) {
    code = [impl.file("src/rio.h")]
}

impl.Bind(ref.component("rio").state("stream_handle")) {
    code = [impl.symbol("rio", file = "src/rio.h")]
}

impl.Bind(ref.component("rio").operation("read_stream")) {
    code = [impl.symbol("rioConnRead", file = "src/rio.c")]
}

impl.Bind(ref.component("rio").operation("write_stream")) {
    code = [impl.symbol("rioFileWrite", file = "src/rio.c")]
}

impl.Bind(ref.invariant("rio_sticky_error_latches")) {
    verified_by = [impl.file("tests/integration/corrupt-dump.tcl", purpose = "Exercises truncated and corrupt RDB/DUMP streams where short rioRead errors must latch and abort decoding.")]
}

impl.Bind(ref.invariant("rio_conn_read_limit_bounded")) {
    verified_by = [
        impl.file("tests/integration/replication-psync.tcl", purpose = "Exercises diskless RDB socket streaming over rioInitWithConn with bounded read_limit.")
        impl.file("tests/integration/replication.tcl", purpose = "Tests repl-diskless-sync and replica socket RDB consumption boundaries.")
    ]
}
