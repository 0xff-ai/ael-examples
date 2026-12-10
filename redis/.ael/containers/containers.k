import ael
import ael.impl
import ael.ref
import ext

ael.Component("containers") {
    runtime = "c_static_library"
    title = "Standalone in-memory data-structure libraries (containers)"
    statement = "Implements Redis's reusable server-independent data structures and string/encoding helpers: sds, adlist, incremental-rehashing dict, intset, ziplist, zipmap, listpack, quicklist, radix tree (rax), geohash, and util."
    implements = [ref.interface("dict_and_sds_api"), ref.interface("compact_container_validators_api")]
    satisfies = [ref.requirement("portable_zero_server_dep_core_libs")]
    preserves = [
        ref.invariant("dict_cow_safe_iteration_and_pause")
        ref.invariant("sds_binary_safe_null_terminated")
        ref.invariant("compact_containers_reject_malformed_payloads")
    ]
    uses = [
        ael.Use(ref.component("platform")) {
            via = [ref.interface("zmalloc_allocator_api"), ref.interface("platform_primitives_api")]
            purpose = "Allocates via zmalloc, uses SipHash, endian conversion, LZF compression, SHA256/PRNG helpers, assertions, and POSIX feature macros."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("server")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "Container libraries must never include server.h so redis-cli, redis-benchmark, and standalone tools link them cleanly."
        }
        ael.Forbid(ref.component("anet")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "In-memory container libraries must remain free of socket I/O."
        }
        ael.Forbid(ref.component("ae")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "In-memory container libraries must remain free of event-loop coupling."
        }
        ael.Forbid(ref.component("bio")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "Pure data-structure containers never enqueue server background thread jobs."
        }
        ael.Forbid(ref.component("persistence")) {
            per = [ref.decision("layered_zero_server_dep_libraries")]
            reason = "Containers expose serialization/validation helpers consumed by RDB/AOF, never the reverse."
        }
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Container libraries sit below standalone CLI and benchmark binaries."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Core containers never depend on external sample modules."
        }
    ]
}

ael.Interface("dict_and_sds_api") {
    mechanism = "api"
    compatibility = "internal zero-server-dep C container APIs (dict.h, sds.h, quicklist.h, rax.h)"
    title = "Core hash table, dynamic string, quicklist, and radix tree APIs"
    statement = "Provides incremental-rehashing hash tables with COW-safe iterators, binary-safe packed SDS strings, LZF-compressed quicklists, and path-compressed radix trees."
    preserves = [
        ref.invariant("dict_cow_safe_iteration_and_pause")
        ref.invariant("sds_binary_safe_null_terminated")
    ]
}

ael.Interface("compact_container_validators_api") {
    mechanism = "api"
    compatibility = "internal validation boundary consumed by RDB and RESTORE loaders (listpack.h, ziplist.h, intset.h)"
    title = "Compact container structural integrity validators"
    statement = "Validates untrusted serialized listpack, ziplist, and intset blobs before admitting them into live Redis objects during RDB load or RESTORE."
    preserves = [ref.invariant("compact_containers_reject_malformed_payloads")]
}

ael.Invariant("dict_cow_safe_iteration_and_pause") {
    category = "safety"
    title = "Safe dict iterators pause rehashing for COW safety; unsafe iterators enforce fingerprint immutability"
    statement = "dictGetSafeIterator increments d->pauserehash on first dictNext (blocking _dictRehashStep and dictRehashMilliseconds so fork children and mutating callers never trigger bucket migration or miss/duplicate entries) and resumes on dictReleaseIterator; unsafe iterators assert an unchanged 64-bit dictFingerprint on release."
    scope = [ref.component("containers")]
    assumes = [ref.assumption("fork_copy_on_write_semantics")]
}

ael.Invariant("sds_binary_safe_null_terminated") {
    category = "safety"
    title = "SDS buffers pack length/alloc headers at s[-1] while preserving binary safety and NUL termination"
    statement = "Every sds string selects the smallest packed header (sdshdr5/8/16/32/64) encoded in the 3 LSBs of s[-1], supports arbitrary embedded NUL bytes in O(1) sdslen, and always maintains a trailing '\\0' terminator."
    scope = [ref.component("containers")]
}

ael.Invariant("compact_containers_reject_malformed_payloads") {
    category = "security"
    title = "Deep structural validators reject corrupt listpack, ziplist, and intset payloads before keyspace insertion"
    statement = "lpValidateIntegrity, ziplistValidateIntegrity, and intsetValidateIntegrity verify header byte counts against allocation size, EOF terminators, per-entry decode bounds, backlen/prevrawlen consistency, and strictly ascending intset ordering (plus caller entry callbacks) before untrusted RDB or RESTORE blobs are accepted."
    scope = [ref.component("containers")]
}

ext.RedisState(ref.component("containers"), "dict_rehash_state") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    cow_impact = "high_write_amplification"
    fork_isolation_note = "During active BGSAVE or BGREWRITEAOF children, the parent calls dictDisableResize() (deferring non-forced expansions up to dict_force_resize_ratio=5x) and fork children iterate via safe iterators (dictPauseRehashing) so bucket migrations do not dirty shared copy-on-write pages."
    phases = ["steady", "rehashing", "paused_rehashing"]
    transitions = [
        ael.Transition {
            from = "steady"
            to = "rehashing"
            via = [ref.component("containers").operation("dict_expand_and_rehash")]
            condition = "table load exceeded threshold (or forced 5x ratio while resize disabled) and ht_table[1] allocated with rehashidx=0"
        }
        ael.Transition {
            from = "rehashing"
            to = "steady"
            via = [ref.component("containers").operation("dict_expand_and_rehash")]
            condition = "ht_used[0] reached 0, ht_table[0] freed, ht_table[1] promoted to ht_table[0], and rehashidx reset to -1"
        }
        ael.Transition {
            from = "rehashing"
            to = "paused_rehashing"
            via = [ref.component("containers").operation("dict_iterate")]
            condition = "safe iterator invoked dictPauseRehashing (pauserehash > 0) to freeze table migration during traversal"
        }
        ael.Transition {
            from = "paused_rehashing"
            to = "rehashing"
            via = [ref.component("containers").operation("dict_iterate")]
            condition = "last active safe iterator released via dictReleaseIterator calling dictResumeRehashing (pauserehash == 0)"
        }
    ]
    title = "Dual-table incremental dict rehashing state (ht_table[0..1], rehashidx, pauserehash)"
    statement = "Tracks power-of-two dual hash tables during incremental migration, the current rehash bucket cursor, and the nested pauserehash reference counter."
    preserves = [ref.invariant("dict_cow_safe_iteration_and_pause")]
}

ext.RedisOp(ref.component("containers"), "dict_expand_and_rehash") {
    interface = ref.interface("dict_and_sds_api")
    exec_context = "main_thread"
    title = "Expand hash table and execute bounded incremental rehash steps"
    statement = "Allocates power-of-two ht_table[1] (fallibly via dictTryExpand or infallibly via dictExpand) and incrementally migrates up to n non-empty buckets per call (bounded by n*10 empty-bucket visits) until ht_used[0] drains and ht_table[1] promotes."
    calls = [
        ref.component("platform").operation("alloc_tracked")
        ref.component("platform").operation("free_tracked")
        ref.component("platform").operation("compute_integrity_hashes")
    ]
    writes = [ref.component("containers").state("dict_rehash_state")]
    effects = ["allocates"]
    post = [
        "Each dictRehash(d, n) call visits at most n*10 empty buckets so single-threaded latency stays bounded."
        "When ht_used[0] reaches 0, old ht_table[0] is freed and rehashidx resets to -1."
    ]
    errors = {
        DictErr = "dictExpand/dictTryExpand returns DICT_ERR if already rehashing, target size overflows, or fallible ztrycalloc fails."
    }
    preserves = [ref.invariant("dict_cow_safe_iteration_and_pause")]
}

ext.RedisOp(ref.component("containers"), "dict_iterate") {
    interface = ref.interface("dict_and_sds_api")
    exec_context = "main_or_fork_child"
    cow_safe = True
    title = "Traverse dict entries with COW-safe pause or fingerprint-checked unsafe iterator"
    statement = "Iterates across ht_table[0] and (if rehashing) ht_table[1] via dictNext/dictReleaseIterator, saving nextEntry before yield so callers may delete the current entry; safe iterators pause rehashing on first step while unsafe iterators verify dictFingerprint on release."
    reads = [ref.component("containers").state("dict_rehash_state")]
    writes = [ref.component("containers").state("dict_rehash_state")]
    effects = { forbids = ["io", "blocking"] }
    pre = ["Unsafe iterators must not mutate the dictionary (dictAdd/dictDelete/rehash) between first dictNext and dictReleaseIterator."]
    preserves = [ref.invariant("dict_cow_safe_iteration_and_pause")]
}

ext.RedisOp(ref.component("containers"), "sds_grow_and_pack") {
    interface = ref.interface("dict_and_sds_api")
    exec_context = "main_or_fork_child"
    cow_safe = True
    title = "Allocate, grow, and header-pack binary-safe SDS strings"
    statement = "Selects minimal sdshdr8/16/32/64 headers on allocation and growth (greedy doubling up to SDS_MAX_PREALLOC=1MiB or exact non-greedy sizing), migrating headers when capacity crosses type boundaries and maintaining trailing '\\0'."
    calls = [ref.component("platform").operation("alloc_tracked")]
    effects = ["allocates"]
    preserves = [ref.invariant("sds_binary_safe_null_terminated")]
}

ext.RedisOp(ref.component("containers"), "validate_compact_payloads") {
    interface = ref.interface("compact_container_validators_api")
    exec_context = "main_thread"
    title = "Validate untrusted listpack, ziplist, and intset binary encodings"
    statement = "Performs shallow header/terminator checks and deep per-entry bounds, backlen/prevrawlen, encoding-width, and sorted-order verification (lpValidateIntegrity, ziplistValidateIntegrity, intsetValidateIntegrity) against hostile RDB and RESTORE blobs."
    effects = { forbids = ["allocates", "io", "blocking"] }
    errors = {
        InvalidPayload = "Returns 0 immediately on truncated header, mismatched byte length, missing EOF/ZIP_END byte, out-of-bounds entry, or failed caller entry_cb."
    }
    preserves = [ref.invariant("compact_containers_reject_malformed_payloads")]
}

ext.RedisOp(ref.component("containers"), "quicklist_and_rax_mutate") {
    interface = ref.interface("dict_and_sds_api")
    exec_context = "main_thread"
    title = "Mutate compressed quicklists and path-compressed radix trees"
    statement = "Inserts, splits, merges, and optionally LZF-compresses listpack-backed quicklist nodes honoring fill/compress depth, and maintains path-compressed rax radix trees (splitting/recompressing single-child chains) for streams, cluster slot maps, and tracking tables."
    calls = [ref.component("platform").operation("alloc_tracked")]
    effects = ["allocates"]
}

ael.Decision("incremental_two_table_dict_rehashing") {
    title = "Amortize hash-table resizing across two tables and defer expansion during fork"
    statement = "dict maintains ht_table[0] and ht_table[1] with bounded per-operation _dictRehashStep migrations, pauses rehashing under safe iterators, and raises the load-factor resize threshold to 5x via dictDisableResize while a fork child runs."
    rationale = "Stop-the-world resizing of multi-million-key dictionaries blocks the single-threaded event loop for seconds and triggers severe copy-on-write memory amplification when a BGSAVE or BGREWRITEAOF child shares the address space."
    motivated_by = [ref.constraint("single_threaded_core_event_loop"), ref.invariant("dict_cow_safe_iteration_and_pause")]
    governs = [
        ref.component("containers")
        ref.component("containers").state("dict_rehash_state")
        ref.component("containers").operation("dict_expand_and_rehash")
    ]
    assumes = [ref.assumption("fork_copy_on_write_semantics")]
    rejected_alternatives = {
        stop_the_world_rehash = "Migrating all buckets in one call introduces multi-second latency spikes and dirties every shared COW page during background persistence."
    }
}

ael.Decision("listpack_over_ziplist_for_compact_encodings") {
    title = "Adopt listpack self-contained entry back-lengths to eliminate ziplist cascade updates"
    statement = "Compact encodings for hashes, sorted sets, streams, and quicklist nodes use listpack (storing each entry's own length at its tail) while retaining ziplist only for backward-compatible RDB/RESTORE validation and conversion."
    rationale = "Ziplist encodes the previous entry's length at the start of the next entry (1 or 5 bytes), causing O(N) cascading reallocations when an entry grows past 254 bytes; listpack bounds each update locally and simplifies safe validation."
    motivated_by = [ref.requirement("memory_efficient_rich_datatypes"), ref.invariant("compact_containers_reject_malformed_payloads")]
    governs = [ref.component("containers"), ref.component("containers").operation("validate_compact_payloads")]
    rejected_alternatives = {
        keep_ziplist_everywhere = "Previous-entry length coupling causes worst-case O(N) cascade updates and complex pointer arithmetic vulnerable to malformed-payload bugs."
    }
}

impl.Bind(ref.component("containers")) {
    owns = [
        impl.glob("src/sds*")
        impl.glob("src/adlist.*")
        impl.glob("src/dict.*")
        impl.glob("src/intset.*")
        impl.glob("src/ziplist.*")
        impl.glob("src/zipmap.*")
        impl.glob("src/listpack*")
        impl.glob("src/quicklist.*")
        impl.glob("src/rax*")
        impl.glob("src/geohash*")
        impl.glob("src/util.*")
    ]
}

impl.Bind(ref.interface("dict_and_sds_api")) {
    code = [
        impl.file("src/dict.h")
        impl.file("src/sds.h")
        impl.file("src/quicklist.h")
        impl.file("src/rax.h")
    ]
}

impl.Bind(ref.interface("compact_container_validators_api")) {
    code = [
        impl.symbol("lpValidateIntegrity", file = "src/listpack.c")
        impl.symbol("ziplistValidateIntegrity", file = "src/ziplist.c")
        impl.symbol("intsetValidateIntegrity", file = "src/intset.c")
    ]
}

impl.Bind(ref.component("containers").state("dict_rehash_state")) {
    code = [
        impl.symbol("dict", file = "src/dict.h")
        impl.symbol("dict_can_resize", file = "src/dict.c")
    ]
}

impl.Bind(ref.component("containers").operation("dict_expand_and_rehash")) {
    code = [impl.symbol("dictRehash", file = "src/dict.c")]
    verified_by = [impl.symbol("dictTest", file = "src/dict.c", purpose = "Benchmarks and exercises dict expansion, incremental rehashing, and lookups.")]
}

impl.Bind(ref.component("containers").operation("dict_iterate")) {
    code = [impl.symbol("dictNext", file = "src/dict.c")]
    verified_by = [
        impl.symbol("dictTest", file = "src/dict.c", purpose = "Exercises dict traversal and rehashing behavior.")
        impl.file("tests/unit/scan.tcl", purpose = "Verifies cursor-based dictScan iteration consistency across active rehashing.")
    ]
}

impl.Bind(ref.component("containers").operation("sds_grow_and_pack")) {
    code = [impl.symbol("sdsMakeRoomFor", file = "src/sds.c")]
    verified_by = [impl.symbol("sdsTest", file = "src/sds.c", purpose = "Unit-tests SDS header packing, binary safety, resizing, and string formatting.")]
}

impl.Bind(ref.component("containers").operation("validate_compact_payloads")) {
    code = [
        impl.symbol("lpValidateIntegrity", file = "src/listpack.c")
        impl.symbol("ziplistValidateIntegrity", file = "src/ziplist.c")
        impl.symbol("intsetValidateIntegrity", file = "src/intset.c")
    ]
    verified_by = [
        impl.file("tests/integration/corrupt-dump.tcl", purpose = "Verifies deep sanitization rejects malformed listpack, ziplist, quicklist, and intset RESTORE payloads.")
        impl.file("tests/integration/corrupt-dump-fuzzer.tcl", purpose = "Fuzzes compact container payload decoders against truncated and mutated dumps.")
        impl.symbol("listpackTest", file = "src/listpack.c", purpose = "Unit-tests listpack encoding, iteration, and integrity validation.")
        impl.symbol("ziplistTest", file = "src/ziplist.c", purpose = "Unit-tests ziplist mutations and integrity validation.")
        impl.symbol("intsetTest", file = "src/intset.c", purpose = "Unit-tests intset encoding upgrades and integrity checks.")
    ]
}

impl.Bind(ref.component("containers").operation("quicklist_and_rax_mutate")) {
    code = [
        impl.symbol("quicklistPush", file = "src/quicklist.c")
        impl.symbol("raxGenericInsert", file = "src/rax.c")
    ]
    verified_by = [
        impl.symbol("quicklistTest", file = "src/quicklist.c", purpose = "Unit-tests quicklist node splitting, compression depth, and iteration.")
        impl.file("tests/unit/type/list.tcl", purpose = "Exercises quicklist-backed Redis list operations and fill/compress limits.")
        impl.file("tests/unit/type/stream-cgroups.tcl", purpose = "Exercises rax-backed stream radix trees and consumer-group PELs.")
    ]
}

impl.Bind(ref.invariant("dict_cow_safe_iteration_and_pause")) {
    verified_by = [
        impl.symbol("dictTest", file = "src/dict.c", purpose = "Verifies dict incremental rehashing and lookup invariants.")
        impl.file("tests/unit/scan.tcl", purpose = "Verifies dictScan stability while tables expand and shrink.")
    ]
}

impl.Bind(ref.invariant("sds_binary_safe_null_terminated")) {
    verified_by = [
        impl.symbol("sdsTest", file = "src/sds.c", purpose = "Verifies all sdshdr tiers, embedded NUL binary safety, and trailing NUL invariants.")
    ]
}

impl.Bind(ref.invariant("compact_containers_reject_malformed_payloads")) {
    verified_by = [
        impl.file("tests/integration/corrupt-dump.tcl", purpose = "Tests regression corpus of malformed ziplist/listpack/quicklist/intset dumps.")
        impl.file("tests/integration/corrupt-dump-fuzzer.tcl", purpose = "Fuzzes malformed compact encodings under RESTORE sanitize-dump-payload.")
        impl.symbol("listpackTest", file = "src/listpack.c", purpose = "Exercises listpack validation self-tests.")
        impl.symbol("ziplistTest", file = "src/ziplist.c", purpose = "Exercises ziplist validation self-tests.")
        impl.symbol("intsetTest", file = "src/intset.c", purpose = "Exercises intset validation self-tests.")
    ]
}
