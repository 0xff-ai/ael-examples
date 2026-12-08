import ael
import ael.impl
import ael.ref
import ext

ael.Component("libs") {
    title = "Core data structures & allocator"
    runtime = "linked library (caller thread; no internal threads)"
    statement = "Pure data-structure, allocator, hashing, compression, and platform helpers shared by redis-server, redis-cli, and redis-benchmark."
    implements = [ref.interface("rdb_format")]
    forbids = [
        ael.Forbid(ref.component("server")) { reason = "Libraries must stay linkable into redis-cli/benchmark without server globals." }
        ael.Forbid(ref.component("networking")) { reason = "Libraries never touch client or connection state." }
        ael.Forbid(ref.component("keyspace")) { reason = "Data structures are reused by the keyspace, not the other way round." }
        ael.Forbid(ref.component("datatypes")) { reason = "Encodings are type-agnostic building blocks for t_*.c." }
        ael.Forbid(ref.component("persistence")) { reason = "Encodings expose validators; rdb.c decides when to call them." }
        ael.Forbid(ref.component("replication")) { reason = "Leaf libraries carry no replication state." }
        ael.Forbid(ref.component("cluster")) { reason = "Leaf libraries carry no cluster state." }
        ael.Forbid(ref.component("scripting")) { reason = "Leaf libraries never call into Lua." }
        ael.Forbid(ref.component("module_api")) { reason = "Leaf libraries never call into modules." }
        ael.Forbid(ref.component("acl")) { reason = "Leaf libraries perform no authorization." }
        ael.Forbid(ref.component("cli_tools")) { reason = "CLI tools depend on libs, never the reverse." }
        ael.Forbid(ref.component("lua")) { reason = "Only the scripting engine embeds Lua." }
        ael.Forbid(ref.component("modules")) { reason = "Example modules sit above the ABI, never below shared libraries." }
        ael.Forbid(ref.component("utils")) { reason = "Offline tooling is never linked into binaries." }
        ael.Forbid(ref.component("hiredis")) { reason = "hiredis ships its own sds; mixing it into libs causes symbol clashes." }
    ]
    preserves = [ref.invariant("corrupt_payload_never_crashes")]
}

impl.Bind(ref.component("libs")) {
    owns = [
        impl.glob("src/adlist.*")
        impl.glob("src/dict.*", purpose = "Incrementally rehashed hash table backing keyspaces, sets, hashes, and cluster tables.")
        impl.glob("src/sds*", purpose = "Binary-safe dynamic strings shared by server and CLI binaries without server.h.")
        impl.glob("src/zmalloc.*", purpose = "Allocator wrapper (jemalloc by default) tracking atomic used_memory.")
        impl.glob("src/ziplist.*", purpose = "Legacy compact byte-layout encoding embedded in older rdb_format payloads and deep-validated on load.")
        impl.glob("src/listpack*", purpose = "Compact contiguous byte-layout encoding embedded in rdb_format for small hashes, lists, zsets, and streams.")
        impl.glob("src/quicklist.*", purpose = "Doubly-linked list of listpack nodes backing Redis lists.")
        impl.glob("src/intset.*", purpose = "Compact sorted integer-set byte layout embedded in rdb_format.")
        impl.glob("src/zipmap.*", purpose = "Legacy compact hash byte layout decoded and converted to listpack from old RDB files.")
        impl.glob("src/rax*", purpose = "Radix tree backing streams, ACL users, tracking table, and replication buffer index.")
        impl.glob("src/util.*")
        impl.glob("src/sha1.*")
        impl.glob("src/sha256.*")
        impl.glob("src/siphash.c")
        impl.glob("src/crc64.*")
        impl.glob("src/crcspeed.*")
        impl.glob("src/crc16_slottable.h")
        impl.glob("src/lzf*")
        impl.glob("src/endianconv.*")
        impl.glob("src/mt19937-64.*")
        impl.glob("src/rand.*")
        impl.glob("src/pqsort.*")
        impl.glob("src/monotonic.*")
        impl.glob("src/localtime.c")
        impl.glob("src/redisassert.*")
        impl.glob("src/geohash*")
        impl.glob("src/memtest.c")
        impl.glob("src/setproctitle.c")
        impl.glob("src/setcpuaffinity.c")
        impl.glob("src/release.c")
        impl.glob("src/testhelp.h")
        impl.glob("src/atomicvar.h")
        impl.glob("src/config.h")
        impl.glob("src/fmacros.h")
        impl.glob("src/solarisfixes.h")
        impl.glob("src/debugmacro.h")
        impl.glob("src/version.h")
    ]
}

# --- Config ----------------------------------------------------------------

ext.RedisConfig(ref.component("libs"), "dict_resize_allowed") {
    title = "Dict resize policy flag"
    set_at = "dynamic"
    runtime_mutable = True
    values = ["enabled", "disabled"]
    default = "enabled"
    statement = "Process-wide flag (dictEnableResize/dictDisableResize) suppressing voluntary hash-table growth during active fork children."
}

impl.Bind(ref.component("libs").config("dict_resize_allowed")) {
    code = [
        impl.symbol("dictEnableResize", file = "src/dict.c", purpose = "Re-enables voluntary hash-table growth after snapshot children exit.")
        impl.symbol("dictDisableResize", file = "src/dict.c", purpose = "Suppresses voluntary growth; dicts still force-grow past dict_force_resize_ratio.")
        impl.symbol("updateDictResizePolicy", file = "src/server.c", purpose = "Disables voluntary dict resize while any snapshot child runs to curb COW page churn.")
    ]
}

# --- Operations ------------------------------------------------------------

ext.RedisOp(ref.component("libs"), "dict_rehash") {
    title = "Incremental dict rehash & scan"
    executor = "main_loop"
    statement = "Moves up to n buckets per step from ht[0] to ht[1] for non-blocking growth, while reverse-binary dictScan visits every stable key across resizes."
    pre = ["Called on main_loop; dict iterators marked safe pause incremental rehashing until released."]
    post = ["Lookups probe both ht[0] and ht[1] while rehashing; rehash completes when ht_used[0] reaches 0."]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    when = [ael.ConfigGate { config = ref.component("libs").config("dict_resize_allowed"), any_of = ["enabled"] }]
}

impl.Bind(ref.component("libs").operation("dict_rehash")) {
    code = [
        impl.symbol("dictRehash", file = "src/dict.c", purpose = "Moves up to n buckets per call from ht[0] to ht[1]; paused while any safe iterator is active.")
        impl.symbol("dictExpand", file = "src/dict.c", purpose = "Allocates ht[1] and initiates incremental rehashing.")
        impl.symbol("dictScan", file = "src/dict.c", purpose = "Reverse-binary cursor scan guaranteeing keys present throughout a full scan are never missed across growth or shrinkage (duplicates remain possible).")
    ]
    verified_by = [impl.symbol("dictTest"), impl.file("tests/unit/other.tcl")]
}

ext.RedisOp(ref.component("libs"), "validate_encoding") {
    title = "Compact encoding deep validator"
    executor = "main_loop"
    statement = "Deep-validates a listpack or ziplist byte blob (headers, entry lengths, back-lengths, terminator) before trusting it."
    pre = ["Caller provides untrusted byte buffer and exact byte length."]
    post = ["Returns 0 for any blob whose declared sizes, entry encodings, or terminator disagree with its length."]
    errors = {
        InvalidEncoding = "Returns 0 so caller rejects the payload cleanly instead of asserting or reading out of bounds."
    }
    effects = { forbids = ["io", "blocking"] }
    preserves = [ref.invariant("corrupt_payload_never_crashes")]
}

impl.Bind(ref.component("libs").operation("validate_encoding")) {
    code = [
        impl.symbol("lpValidateIntegrity", file = "src/listpack.c", purpose = "Deep-validates listpack headers, entry lengths, back-lengths, terminator, and optional pairing/duplicate callbacks for rdbLoadObject().")
        impl.symbol("ziplistValidateIntegrity", file = "src/ziplist.c", purpose = "Deep-validates legacy ziplist blobs and optional entry callbacks for rdbLoadObject().")
    ]
    verified_by = [impl.symbol("listpackTest"), impl.symbol("ziplistTest")]
}

ext.RedisOp(ref.component("libs"), "tracked_alloc") {
    title = "Tracked memory allocation"
    executor = "main_loop"
    statement = "Allocates via the configured allocator (jemalloc by default) and atomically updates used_memory for maxmemory and INFO accounting."
    pre = ["Requested allocation size > 0."]
    post = ["Returns aligned pointer and increments atomic used_memory counter by usable allocation size."]
    errors = {
        OutOfMemory = "zmalloc_default_oom aborts the process; ztrymalloc variants return NULL instead."
    }
    effects = { has = ["allocates"] }
}

impl.Bind(ref.component("libs").operation("tracked_alloc")) {
    code = [impl.symbol("zmalloc", file = "src/zmalloc.c")]
    verified_by = [impl.symbol("sdsTest"), impl.symbol("quicklistTest"), impl.symbol("intsetTest")]
}

# --- Decisions -------------------------------------------------------------

ael.Decision("compact_small_encodings") {
    title = "Compact listpack/intset encodings"
    statement = "Store small hashes, sets, sorted sets, and list nodes as contiguous listpack or intset blobs and convert to full structures past size thresholds."
    rationale = "Cuts per-element pointer and allocator header overhead by an order of magnitude for small collections, paying O(N) linear scans up to the threshold and one-time promotion cost."
    governs = [ref.component("libs"), ref.component("datatypes")]
    rejected_alternatives = {
        always_full_structures = "dict or skiplist per small collection wastes memory on pointers and allocator metadata."
        keep_ziplist = "ziplist cascading-update overhead led to listpack; ziplist remains only to load older RDB files."
    }
}
