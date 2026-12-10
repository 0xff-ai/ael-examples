import ael
import ael.impl
import ael.ref
import ext

ael.Interface("bio_job_queue_api") {
    mechanism = "api"
    compatibility = "internal server C API (BIO_CLOSE_FILE, BIO_AOF_FSYNC, BIO_LAZY_FREE)"
    delivery = "FIFO ordered per job opcode"
    title = "Background I/O worker API"
    statement = "Submits deferred close(2), AOF fsync, and lazy-free jobs to dedicated per-opcode worker threads and exposes pending counts and step barriers."
    preserves = [ref.invariant("bio_fifo_per_opcode")]
}

ael.Invariant("bio_fifo_per_opcode") {
    category = "consistency"
    title = "Dedicated FIFO ordering per background job opcode"
    statement = "Each BIO opcode (BIO_CLOSE_FILE, BIO_AOF_FSYNC, BIO_LAZY_FREE) owns an isolated mutex, condition variables, linked queue, and worker thread that executes jobs strictly in insertion order without head-of-line blocking across opcodes."
    scope = [ref.component("bio")]
}

ael.Assumption("bio_sigalrm_masked_on_workers") {
    title = "BIO worker threads mask SIGALRM"
    statement = "Each bioProcessBackgroundJobs thread masks SIGALRM via pthread_sigmask so Redis software watchdog signals always deliver exclusively to the main event-loop thread."
    if_broken = "Watchdog stack traces fire on a background thread instead of capturing the stalled main thread."
}

ael.State(ref.component("bio"), "job_queues") {
    form = "pool"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    phases = ["idle", "processing", "terminated"]
    transitions = [
        ael.Transition {
            from = "idle"
            to = "processing"
            via = [ref.component("bio").operation("submit_job")]
            condition = "job appended to bio_jobs[type], bio_pending incremented, and bio_newjob_cond signaled"
        }
        ael.Transition {
            from = "processing"
            to = "idle"
            via = [ref.component("bio").operation("process_background_jobs")]
            condition = "last queued job finished, node removed, bio_pending decremented, bio_step_cond broadcast"
        }
        ael.Transition {
            from = "idle"
            to = "terminated"
            via = [ref.component("bio").operation("kill_threads")]
            condition = "crash handler canceled and joined worker threads"
        }
        ael.Transition {
            from = "processing"
            to = "terminated"
            via = [ref.component("bio").operation("kill_threads")]
            condition = "crash handler canceled and joined worker threads"
        }
    ]
    title = "Per-opcode BIO queues and worker threads"
    statement = "Holds the per-opcode mutexes, condition variables, FIFO job lists (bio_jobs), pending counters (bio_pending), and worker thread handles (bio_threads)."
    preserves = [ref.invariant("bio_fifo_per_opcode")]
}

ext.RedisOp(ref.component("bio"), "submit_job") {
    interface = ref.interface("bio_job_queue_api")
    exec_context = "main_thread"
    handoff_to = "bio_worker"
    handoff_channel = "bio_mutex[type] + bio_jobs[type] FIFO list + bio_newjob_cond[type]"
    title = "Enqueue deferred close, AOF fsync, or lazy-free job"
    statement = "Allocates a job payload (fd or lazy_free_fn + variadic args), appends it to bio_jobs[type], increments bio_pending[type] under bio_mutex[type], and signals bio_newjob_cond[type]."
    writes = [ref.component("bio").state("job_queues")]
    effects = ["allocates"]
    post = ["bio_pending[type] reflects the enqueued job before releasing bio_mutex[type] so bioPendingJobsOfType never under-reports in-flight work."]
    preserves = [ref.invariant("bio_fifo_per_opcode")]
}

ext.RedisOp(ref.component("bio"), "process_background_jobs") {
    exec_context = "bio_worker"
    handoff_from = "main_thread"
    handoff_channel = "bio_mutex[type] + bio_jobs[type] -> atomic server.aof_bio_fsync_status / bio_step_cond[type]"
    durability_stage = "fsynced"
    commits = "Under BIO_AOF_FSYNC, executes redis_fsync(job->fd) and publishes C_OK or C_ERR+errno atomically to server.aof_bio_fsync_status."
    rollback_on_error = "Ignores EBADF/EINVAL when main thread closed/reused the old AOF fd; on real I/O error sets atomic server.aof_bio_fsync_status=C_ERR so main thread rejects new client writes until cleared."
    title = "BIO worker thread loop"
    statement = "Masks SIGALRM, pops jobs FIFO under bio_mutex[type], unlocks during close/redis_fsync/free_fn execution, publishes atomic AOF fsync status, then deletes the queue node, decrements bio_pending[type], and broadcasts bio_step_cond[type]."
    reads = [ref.component("bio").state("job_queues")]
    writes = [ref.component("bio").state("job_queues")]
    effects = ["blocking", "io"]
    post = [
        "bio_pending[type] is decremented strictly after job completion so main-thread flush postponing and bioWaitStepOfType see accurate in-flight state."
    ]
    preserves = [ref.invariant("bio_fifo_per_opcode")]
}

ext.RedisOp(ref.component("bio"), "kill_threads") {
    interface = ref.interface("bio_job_queue_api")
    exec_context = "main_thread"
    handoff_to = "bio_worker"
    handoff_channel = "pthread_cancel + pthread_join (skipping pthread_self)"
    title = "Uncleanly cancel BIO workers on fatal crash"
    statement = "Cancels and joins all BIO worker threads (skipping pthread_self) during crash reporting so fast memory checks run without concurrent heap mutations."
    writes = [ref.component("bio").state("job_queues")]
    effects = ["blocking"]
}

ael.Decision("dedicated_thread_per_opcode") {
    title = "One dedicated FIFO worker thread per BIO opcode"
    statement = "BIO spawns separate queues and threads for BIO_CLOSE_FILE, BIO_AOF_FSYNC, and BIO_LAZY_FREE instead of a shared work-stealing thread pool."
    rationale = "A slow lazy-free of a multi-gigabyte hash or a blocking unlink close must never delay BIO_AOF_FSYNC, which directly controls AOF durability latency and the 2-second flush postpone window."
    motivated_by = [ref.requirement("non_blocking_background_io"), ref.invariant("bio_fifo_per_opcode")]
    governs = [ref.component("bio"), ref.component("bio").state("job_queues")]
    assumes = [ref.assumption("bio_sigalrm_masked_on_workers")]
    rejected_alternatives = {
        shared_bio_thread_pool = "A shared FIFO queue allows large UNLINK/FLUSHDB ASYNC frees to stall AOF fsync jobs."
    }
}

impl.Bind(ref.interface("bio_job_queue_api")) {
    code = [impl.file("src/bio.h")]
}

impl.Bind(ref.component("bio").state("job_queues")) {
    code = [
        impl.symbol("bio_jobs", file = "src/bio.c")
        impl.symbol("bio_pending", file = "src/bio.c")
        impl.symbol("bio_threads", file = "src/bio.c")
    ]
}

impl.Bind(ref.component("bio").operation("submit_job")) {
    code = [impl.symbol("bioSubmitJob", file = "src/bio.c")]
}

impl.Bind(ref.component("bio").operation("process_background_jobs")) {
    code = [impl.symbol("bioProcessBackgroundJobs", file = "src/bio.c")]
    verified_by = [
        impl.file("tests/unit/lazyfree.tcl", purpose = "Verifies asynchronous UNLINK, FLUSHDB ASYNC, and stream lazy-free reclamation via BIO_LAZY_FREE.")
        impl.file("tests/unit/moduleapi/test_lazyfree.tcl", purpose = "Verifies module-allocated memory reclamation on BIO_LAZY_FREE.")
    ]
}

impl.Bind(ref.component("bio").operation("kill_threads")) {
    code = [impl.symbol("bioKillThreads", file = "src/bio.c")]
}

impl.Bind(ref.invariant("bio_fifo_per_opcode")) {
    verified_by = [
        impl.file("tests/unit/lazyfree.tcl", purpose = "Exercises asynchronous UNLINK and FLUSHDB ASYNC reclamation through BIO_LAZY_FREE.")
        impl.file("tests/unit/moduleapi/test_lazyfree.tcl", purpose = "Verifies FIFO module lazy-free execution on BIO_LAZY_FREE.")
    ]
}
