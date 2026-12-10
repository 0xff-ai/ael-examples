import ael
import ael.impl
import ael.ref
import ext

ael.Component("platform") {
    runtime = "c_static_library"
    title = "Platform portability, allocator, clocks, crypto, and compression (platform)"
    statement = "Provides zero-server-dependency primitives shared across all Redis binaries: zmalloc memory accounting, C11/compiler atomics, monotonic clocks, PRNGs, SHA1/SHA256/SipHash/CRC64, endian conversion, LZF compression, pqsort, and POSIX/OS feature macros."
    implements = [ref.interface("zmalloc_allocator_api"), ref.interface("platform_primitives_api")]
    satisfies = [ref.requirement("portable_zero_server_dep_core_libs")]
    preserves = [
        ref.invariant("zmalloc_atomic_accounting_and_oom")
        ref.invariant("platform_endian_and_checksum_portability")
    ]
    uses = [
        ael.Use(ref.component("dep_jemalloc")) {
            purpose = "Delegates heap allocation, usable-size accounting, and active-defrag fragmentation hints to vendored jemalloc when MALLOC=jemalloc."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("containers")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "platform is the bottom-level leaf layer beneath containers; reverse edges create a cycle."
        }
        ael.Forbid(ref.component("anet")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "platform sits strictly below networking socket primitives."
        }
        ael.Forbid(ref.component("ae")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "platform sits strictly below the event loop."
        }
        ael.Forbid(ref.component("server")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "platform must stay free of server.h so redis-cli, redis-benchmark, and offline utilities link it standalone."
        }
        ael.Forbid(ref.component("persistence")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "platform provides checksums and compression below persistence engines."
        }
        ael.Forbid(ref.component("bio")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "platform primitives must not couple to server background worker pools."
        }
        ael.Forbid(ref.component("cli_tools")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "platform is a reusable library below standalone CLI binaries."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Core platform code never depends on sample external modules."
        }
    ]
}

ael.Interface("zmalloc_allocator_api") {
    mechanism = "api"
    compatibility = "internal zero-server-dep C allocator API (zmalloc.h)"
    title = "Tracked heap allocator API (zmalloc)"
    statement = "Wraps jemalloc, tcmalloc, or libc malloc with atomic used_memory accounting, OOM abort/handler hooks, usable-size reporting, tcache-bypassing defrag allocation, and MADV_DONTNEED page release."
    preserves = [ref.invariant("zmalloc_atomic_accounting_and_oom")]
}

ael.Interface("platform_primitives_api") {
    mechanism = "api"
    compatibility = "internal zero-server-dep C utility APIs (crc64.h, sha256.h, endianconv.h, monotonic.h, lzf.h)"
    title = "Integrity, endianness, monotonic clock, and CPU affinity primitives"
    statement = "Exposes architecture-independent CRC64, SHA256, SipHash-1-2, endianness conversion, LZF compression, monotonic microsecond clocks, and thread CPU affinity pinning without server.h dependencies."
    preserves = [ref.invariant("platform_endian_and_checksum_portability")]
}

ael.Invariant("zmalloc_atomic_accounting_and_oom") {
    category = "safety"
    title = "Every zmalloc allocation atomically tracks usable bytes and aborts on infallible OOM"
    statement = "All zmalloc/zcalloc/zrealloc/zfree paths atomically update used_memory by exact allocator usable size (or PREFIX_SIZE-prefixed size when HAVE_MALLOC_SIZE is absent), guard against size multiplication/prefix overflow, and invoke zmalloc_oom_handler (default abort()) rather than returning NULL from infallible entry points."
    scope = [ref.component("platform")]
}

ael.Invariant("platform_endian_and_checksum_portability") {
    category = "consistency"
    title = "Checksums, SipHash, SHA256, and endian conversions are portable across 32/64-bit CPUs"
    statement = "CRC64 (Jones polynomial 0xad93d23594c935a9 with 8x256 lookup tables), SipHash-1-2, SHA256, and memrev/intrev endian helpers produce identical outputs on big- and little-endian 32/64-bit platforms without server dependencies."
    scope = [ref.component("platform")]
}

ext.RedisState(ref.component("platform"), "zmalloc_accounting") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "atomic"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "low"
    title = "Atomic tracked heap counter and OOM handler (used_memory)"
    statement = "Global redisAtomic size_t used_memory counter and configurable zmalloc_oom_handler callback updated lock-free across main, BIO, I/O, and module threads."
    preserves = [ref.invariant("zmalloc_atomic_accounting_and_oom")]
}

ext.RedisOp(ref.component("platform"), "alloc_tracked") {
    interface = ref.interface("zmalloc_allocator_api")
    exec_context = "main_or_fork_child"
    cow_safe = True
    title = "Allocate tracked heap memory with OOM handler or fallible NULL return"
    statement = "Allocates memory via zmalloc/zcalloc/zrealloc (or ztrymalloc/ztryrealloc fallible variants and MALLOCX_TCACHE_NONE zmalloc_no_tcache for defrag), atomically increments used_memory by usable size, and invokes zmalloc_oom_handler on OOM or overflow."
    writes = [ref.component("platform").state("zmalloc_accounting")]
    effects = ["allocates"]
    post = [
        "used_memory reflects the exact usable allocation size before returning."
        "Infallible zmalloc/zcalloc/zrealloc never return NULL for non-zero sizes."
    ]
    errors = {
        OutOfMemory = "Infallible variants invoke zmalloc_oom_handler (default abort()); ztry* variants return NULL without changing used_memory."
        SizeOverflow = "zcalloc_num detects num > SIZE_MAX/size and invokes zmalloc_oom_handler(SIZE_MAX)."
    }
    preserves = [ref.invariant("zmalloc_atomic_accounting_and_oom")]
}

ext.RedisOp(ref.component("platform"), "free_tracked") {
    interface = ref.interface("zmalloc_allocator_api")
    exec_context = "main_or_fork_child"
    cow_safe = True
    title = "Free tracked heap memory and optionally release pages to OS"
    statement = "Atomically decrements used_memory by exact usable size before freeing via zfree/zfree_no_tcache; zmadvise_dontneed releases aligned full pages via MADV_DONTNEED in fork children, while zlibc_free bypasses accounting for raw libc allocations."
    writes = [ref.component("platform").state("zmalloc_accounting")]
    effects = { forbids = ["io", "blocking"] }
    pre = ["Pointer was allocated by zmalloc* (never raw libc malloc; use zlibc_free for libc pointers such as backtrace_symbols)."]
    preserves = [ref.invariant("zmalloc_atomic_accounting_and_oom")]
}

ext.RedisOp(ref.component("platform"), "init_monotonic_clock") {
    interface = ref.interface("platform_primitives_api")
    exec_context = "main_thread"
    title = "Select and verify non-decreasing microsecond monotonic clock"
    statement = "Initializes the getMonotonicUs function pointer once at startup (optional x86 constant_tsc RDTSC or ARM64 CNTVCT when built with USE_PROCESSOR_CLOCK, otherwise asserting POSIX clock_gettime(CLOCK_MONOTONIC))."
    effects = ["io"]
    post = ["getMonotonicUs is non-NULL and returns strictly non-decreasing microseconds."]
}

ext.RedisOp(ref.component("platform"), "compute_integrity_hashes") {
    interface = ref.interface("platform_primitives_api")
    exec_context = "main_or_fork_child"
    cow_safe = True
    title = "Compute CRC64, SipHash-1-2, SHA256, and endian conversions"
    statement = "Provides zero-allocation integrity and hashing primitives: table-accelerated CRC64 for RDB/rio streams, keyed SipHash-1-2 (case-sensitive and ASCII-folded) for dict DoS resistance, SHA256 for ACL digests, and byte-order conversion helpers."
    effects = { forbids = ["allocates", "io", "blocking"] }
    pre = ["crc64_init() has initialized the 8x256 lookup table before calling crc64()."]
    preserves = [ref.invariant("platform_endian_and_checksum_portability")]
}

ext.RedisOp(ref.component("platform"), "set_cpu_affinity") {
    interface = ref.interface("platform_primitives_api")
    exec_context = "main_or_fork_child"
    cow_safe = True
    title = "Pin calling thread or fork child to parsed CPU core list"
    statement = "Parses util-linux cpulist syntax (e.g. '0,2-3', '0-20:2') and applies sched_setaffinity / BSD cpuset_setaffinity / pthread_setaffinity_np to the calling thread or fork child, returning cleanly without applying partial masks on syntax errors."
    effects = { forbids = ["allocates", "io", "blocking"] }
}

ael.Decision("zmalloc_abort_on_infallible_oom") {
    title = "Abort via zmalloc_oom_handler on infallible allocation failure; opt into ztry* for speculative paths"
    statement = "Default zmalloc/zcalloc/zrealloc invoke zmalloc_oom_handler (defaulting to abort()) on OS allocation failure, while explicit ztry* entry points return NULL for large speculative allocations."
    rationale = "Centralizing OOM handling prevents unchecked NULL dereferences across hundreds of internal data-structure mutations while allowing untrusted input paths (RDB loads, client buffers, dictTryExpand) to fail gracefully."
    motivated_by = [ref.requirement("portable_zero_server_dep_core_libs"), ref.invariant("zmalloc_atomic_accounting_and_oom")]
    governs = [ref.component("platform"), ref.component("platform").operation("alloc_tracked")]
    rejected_alternatives = {
        return_null_from_every_zmalloc = "Propagating NULL errors through every internal dict, sds, and listpack call site adds pervasive rollback bugs with little benefit once OS memory is exhausted."
    }
}

ael.Decision("siphash_1_2_over_2_4_and_murmur2") {
    title = "Use keyed SipHash-1-2 with inline ASCII case folding for hash tables"
    statement = "Redis embeds a custom uint64_t-returning SipHash-1-2 implementation (plus siphash_nocase) rather than MurmurHash2 or full SipHash-2-4."
    rationale = "Keyed SipHash resists hash-flooding collision DoS attacks that break unkeyed MurmurHash2, while the 1-2 round variant avoids the ~4% Redis throughput regression measured with SipHash-2-4 and eliminates temporary lowercase copies."
    motivated_by = [ref.requirement("portable_zero_server_dep_core_libs")]
    governs = [ref.component("platform").operation("compute_integrity_hashes")]
    rejected_alternatives = {
        murmurhash2 = "Vulnerable to adversarial hash-collision DoS against server hash tables."
        siphash_2_4 = "Measured ~4% overall Redis throughput slowdown on hot key lookups."
    }
}

impl.Bind(ref.component("platform")) {
    owns = [
        impl.glob("src/fmacros.h")
        impl.glob("src/config.h")
        impl.glob("src/solarisfixes.h")
        impl.glob("src/version.h")
        impl.glob("src/atomicvar.h")
        impl.glob("src/debugmacro.h")
        impl.glob("src/testhelp.h")
        impl.glob("src/redisassert.*")
        impl.glob("src/zmalloc.*")
        impl.glob("src/memtest.c")
        impl.glob("src/monotonic.*")
        impl.glob("src/localtime.c")
        impl.glob("src/mt19937-64.*")
        impl.glob("src/rand.*")
        impl.glob("src/setproctitle.c")
        impl.glob("src/setcpuaffinity.c")
        impl.glob("src/release.c")
        impl.glob("src/sha1.*")
        impl.glob("src/sha256.*")
        impl.glob("src/siphash.c")
        impl.glob("src/crc64.*")
        impl.glob("src/crcspeed.*")
        impl.glob("src/endianconv.*")
        impl.glob("src/lzf*")
        impl.glob("src/pqsort.*")
    ]
}

impl.Bind(ref.interface("zmalloc_allocator_api")) {
    code = [impl.file("src/zmalloc.h")]
}

impl.Bind(ref.interface("platform_primitives_api")) {
    code = [
        impl.file("src/crc64.h")
        impl.file("src/sha256.h")
        impl.file("src/endianconv.h")
        impl.file("src/monotonic.h")
    ]
}

impl.Bind(ref.component("platform").state("zmalloc_accounting")) {
    code = [
        impl.symbol("used_memory", file = "src/zmalloc.c")
        impl.symbol("zmalloc_oom_handler", file = "src/zmalloc.c")
    ]
}

impl.Bind(ref.component("platform").operation("alloc_tracked")) {
    code = [impl.symbol("zmalloc", file = "src/zmalloc.c")]
    verified_by = [impl.symbol("zmalloc_test", file = "src/zmalloc.c", purpose = "Unit-tests zmalloc/ztry*/zcalloc_num accounting and usable-size invariants.")]
}

impl.Bind(ref.component("platform").operation("free_tracked")) {
    code = [impl.symbol("zfree", file = "src/zmalloc.c")]
    verified_by = [
        impl.symbol("zmalloc_test", file = "src/zmalloc.c", purpose = "Exercises tracked zfree accounting symmetry.")
        impl.file("tests/integration/dismiss-mem.tcl", purpose = "Verifies fork-child MADV_DONTNEED page dismissal reduces child RSS.")
    ]
}

impl.Bind(ref.component("platform").operation("init_monotonic_clock")) {
    code = [impl.symbol("monotonicInit", file = "src/monotonic.c")]
}

impl.Bind(ref.component("platform").operation("compute_integrity_hashes")) {
    code = [
        impl.symbol("crc64", file = "src/crc64.c")
        impl.symbol("siphash", file = "src/siphash.c")
        impl.symbol("sha256_transform", file = "src/sha256.c")
        impl.symbol("memrev64", file = "src/endianconv.c")
    ]
    verified_by = [
        impl.symbol("crc64Test", file = "src/crc64.c", purpose = "Verifies CRC64 table-accelerated digest against canonical check vector.")
        impl.symbol("siphash_test", file = "src/siphash.c", purpose = "Verifies SipHash-1-2 output against reference test vectors.")
        impl.symbol("endianconvTest", file = "src/endianconv.c", purpose = "Verifies 16/32/64-bit byte-order reversal helpers.")
    ]
}

impl.Bind(ref.component("platform").operation("set_cpu_affinity")) {
    code = [impl.symbol("setcpuaffinity", file = "src/setcpuaffinity.c")]
    verified_by = [impl.file("tests/unit/introspection.tcl", purpose = "Validates server/bio/rewrite/bgsave cpulist configuration handling.")]
}

impl.Bind(ref.invariant("zmalloc_atomic_accounting_and_oom")) {
    verified_by = [
        impl.symbol("zmalloc_test", file = "src/zmalloc.c", purpose = "Exercises zmalloc/zcalloc/zrealloc/zfree accounting and overflow checks.")
        impl.file("tests/integration/dismiss-mem.tcl", purpose = "Exercises fork-child memory dismissal via zmadvise_dontneed.")
    ]
}

impl.Bind(ref.invariant("platform_endian_and_checksum_portability")) {
    verified_by = [
        impl.symbol("crc64Test", file = "src/crc64.c", purpose = "Verifies CRC64 polynomial and lookup-table output.")
        impl.symbol("siphash_test", file = "src/siphash.c", purpose = "Verifies SipHash-1-2 portable test vectors.")
        impl.symbol("endianconvTest", file = "src/endianconv.c", purpose = "Verifies memrev16/32/64 and intrev16/32/64 helpers.")
    ]
}
