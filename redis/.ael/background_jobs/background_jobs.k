import ael
import ael.impl
import ael.ref
import ext

ael.Component("background_jobs") {
    title = "Background I/O threads (BIO)"
    runtime = "bio (three dedicated pthreads: BIO_CLOSE_FILE, BIO_AOF_FSYNC, BIO_LAZY_FREE with one FIFO queue each)"
    statement = "Executes slow blocking work off main_loop: deferred close(2), AOF fdatasync under everysec, and freeing of detached objects."
    uses = [ael.Use(ref.component("libs")) { purpose = "adlist job queues, zmalloc, atomic counters." }]
    preserves = [ref.invariant("main_thread_owns_dataset")]
}

impl.Bind(ref.component("background_jobs")) {
    owns = [impl.glob("src/bio.*", purpose = "Dedicated BIO_CLOSE_FILE, BIO_AOF_FSYNC, and BIO_LAZY_FREE pthread queues and worker loop.")]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("background_jobs"), "job_queues") {
    title = "BIO per-type FIFO queues"
    form = "stream"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    durability_stage = "volatile"
    owner_executor = "bio"
    statement = "Per-type FIFO job lists guarded by bio_mutex[type] with condition variables for new submissions and step completions."
    consistency = "strict FIFO: jobs of a single type execute strictly in submission order on one dedicated pthread"
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("background_jobs"), "submit_job") {
    title = "Enqueue BIO background job"
    executor = "main_loop"
    statement = "Appends a close, AOF fsync, or lazy-free job to the target FIFO queue and signals its worker thread."
    writes = [ref.component("background_jobs").state("job_queues")]
    pre = ["bioInit() has started worker threads; any lazy-free object is already detached from keyspace with refcount == 1."]
    post = ["bioPendingJobsOfType(type) reflects the queued job until the worker completes it; aofFsyncInProgress() reads this count."]
    effects = { has = ["allocates"], forbids = ["io"] }
}

impl.Bind(ref.component("background_jobs").operation("submit_job")) {
    code = [
        impl.symbol("bioSubmitJob", file = "src/bio.c", purpose = "Appends a job to the target FIFO queue under bio_mutex and signals its worker.")
        impl.symbol("bioCreateLazyFreeJob", file = "src/bio.c", purpose = "Submits a detached object or dict callback to BIO_LAZY_FREE.")
        impl.symbol("bioCreateFsyncJob", file = "src/bio.c", purpose = "Submits an AOF fdatasync job to BIO_AOF_FSYNC.")
    ]
    verified_by = [impl.file("tests/unit/lazyfree.tcl")]
}

ext.RedisOp(ref.component("background_jobs"), "worker_loop") {
    title = "BIO worker execution loop"
    executor = "bio"
    handoff_from = "main_loop"
    commits = [
        ext.RedisCommit {
            kind = "fsync"
            durability = "media"
            recovery = "On BIO_AOF_FSYNC error logs warning and records atomic aof_bio_fsync_status=C_ERR and errno without retrying; main_loop enforces MISCONF on writes"
        }
    ]
    statement = "Worker thread body: waits on condition variable, executes close(2), redis_fsync(fd), or lazyfree callback outside bio_mutex, then decrements pending count."
    reads = [ref.component("background_jobs").state("job_queues")]
    writes = [ref.component("background_jobs").state("job_queues")]
    pre = ["Job was handed off by main_loop via bioSubmitJob() and owns its fd or detached object exclusively."]
    post = ["Blocking syscall or free completes off main_loop and bio_pending[type] decrements under bio_mutex."]
    errors = {
        FsyncFailed = "BIO_AOF_FSYNC records C_ERR/errno in atomic server fields rather than retrying or exiting."
    }
    effects = { has = ["io", "blocking"] }
    preserves = [ref.invariant("main_thread_owns_dataset")]
}

impl.Bind(ref.component("background_jobs").operation("worker_loop")) {
    code = [impl.symbol("bioProcessBackgroundJobs", file = "src/bio.c", purpose = "Masks SIGALRM so only main_loop receives watchdog signals, then runs close/fsync/lazyfree jobs in strict FIFO order without touching keyspace.")]
}
