import ael
import ael.impl
import ael.ref
import ext

ael.Component("datatypes") {
    runtime = "in_process_c_module"
    title = "High-level Redis data types and commands (datatypes)"
    statement = "Implements Redis's abstract data types and client commands over compact adaptive encodings: String, List, Set, Hash, Sorted Set, Stream (with consumer groups), Bitops, HyperLogLog, Geospatial index, and SORT."
    implements = [ref.interface("datatype_encoding_api")]
    satisfies = [ref.requirement("memory_efficient_rich_datatypes")]
    preserves = [
        ref.invariant("adaptive_encoding_promotion_preserves_semantics")
        ref.invariant("stream_monotonic_ids_and_shared_pel_nack")
        ref.invariant("blocking_pop_denies_nested_or_replayed_block")
        ref.invariant("string_and_hll_payload_bounds_enforced")
    ]
    uses = [
        ael.Use(ref.component("server")) {
            purpose = "Accesses client arguments, reply APIs, keyspace lookup/mutation helpers, and encoding thresholds via server.h."
        }
        ael.Use(ref.component("containers")) {
            purpose = "Builds streams on rax/listpack and geospatial indexes on geohash_helper."
        }
        ael.Use(ref.component("platform")) {
            purpose = "Uses endian conversion for stream IDs, pqsort for SORT, and debugmacro helpers."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("bio")) {
            reason = "Data-type command implementations never interact directly with background I/O thread queues."
        }
        ael.Forbid(ref.component("cli_tools")) {
            reason = "Server data-type implementations never depend on standalone CLI binaries."
        }
        ael.Forbid(ref.component("dev_utils")) {
            reason = "Server data-type implementations never depend on offline utilities."
        }
        ael.Forbid(ref.component("example_modules")) {
            reason = "Built-in data types never depend on external sample modules."
        }
        ael.Forbid(ref.component("sentinel")) {
            reason = "Data-type implementations stay independent of Sentinel failover orchestration."
        }
        ael.Forbid(ref.component("check_rdb")) {
            reason = "Data-type commands never invoke offline RDB verification."
        }
        ael.Forbid(ref.component("check_aof")) {
            reason = "Data-type commands never invoke offline AOF repair."
        }
    ]
}

ael.Interface("datatype_encoding_api") {
    mechanism = "api"
    compatibility = "Internal C type API consumed by command dispatch, RDB, AOF, and modules; client-visible RESP semantics remain invariant across compact-to-full encoding promotions."
    title = "Adaptive Redis data-type command and encoding API"
    statement = "Exposes String, List, Set, Hash, Sorted Set, Stream, HyperLogLog, Bitops, Geo, and SORT operations over transparently promoted compact and full in-memory representations."
    preserves = [
        ref.invariant("adaptive_encoding_promotion_preserves_semantics")
        ref.invariant("stream_monotonic_ids_and_shared_pel_nack")
    ]
}

ext.RedisConfig(ref.component("datatypes"), "hash_max_listpack_entries") {
    config_name = "hash-max-listpack-entries"
    set_at = "dynamic"
    default = "512"
    mutable_flags = "dynamic"
    title = "Hash listpack entry threshold (hash-max-listpack-entries)"
    statement = "Maximum field count in a listpack-encoded Hash before hashTypeSet promotes the object to OBJ_ENCODING_HT (alias: hash-max-ziplist-entries)."
}

ext.RedisConfig(ref.component("datatypes"), "hash_max_listpack_value") {
    config_name = "hash-max-listpack-value"
    set_at = "dynamic"
    default = "64"
    mutable_flags = "dynamic"
    title = "Hash listpack value byte threshold (hash-max-listpack-value)"
    statement = "Maximum byte length of a Hash field or value before hashTypeTryConversion promotes the Hash to OBJ_ENCODING_HT (alias: hash-max-ziplist-value)."
}

ext.RedisConfig(ref.component("datatypes"), "set_max_intset_entries") {
    config_name = "set-max-intset-entries"
    set_at = "dynamic"
    default = "512"
    mutable_flags = "dynamic"
    title = "Set intset entry threshold (set-max-intset-entries)"
    statement = "Maximum integer element count in an intset-encoded Set (hard-capped at 1<<30) before setTypeAdd promotes it to OBJ_ENCODING_HT."
}

ext.RedisConfig(ref.component("datatypes"), "zset_max_listpack_entries") {
    config_name = "zset-max-listpack-entries"
    set_at = "dynamic"
    default = "128"
    mutable_flags = "dynamic"
    title = "Sorted Set listpack entry threshold (zset-max-listpack-entries)"
    statement = "Maximum element count in a listpack-encoded Sorted Set before zsetAdd promotes it to OBJ_ENCODING_SKIPLIST (alias: zset-max-ziplist-entries)."
}

ext.RedisConfig(ref.component("datatypes"), "zset_max_listpack_value") {
    config_name = "zset-max-listpack-value"
    set_at = "dynamic"
    default = "64"
    mutable_flags = "dynamic"
    title = "Sorted Set listpack value threshold (zset-max-listpack-value)"
    statement = "Maximum member byte length in a listpack-encoded Sorted Set before zsetAdd promotes it to OBJ_ENCODING_SKIPLIST (alias: zset-max-ziplist-value)."
}

ext.RedisConfig(ref.component("datatypes"), "list_max_listpack_size") {
    config_name = "list-max-listpack-size"
    set_at = "dynamic"
    default = "-2"
    mutable_flags = "dynamic"
    title = "Quicklist node fill limit (list-max-listpack-size)"
    statement = "Controls quicklist leaf listpack capacity (negative values -1..-5 select 4 KB..64 KB size caps; positive values cap entry count; alias: list-max-ziplist-size)."
}

ext.RedisConfig(ref.component("datatypes"), "list_compress_depth") {
    config_name = "list-compress-depth"
    set_at = "dynamic"
    default = "0"
    mutable_flags = "dynamic"
    title = "Quicklist LZF interior compression depth (list-compress-depth)"
    statement = "Number of uncompressed quicklist nodes kept at each end before interior nodes are LZF-compressed (0 disables compression)."
}

ext.RedisConfig(ref.component("datatypes"), "stream_node_max_bytes") {
    config_name = "stream-node-max-bytes"
    set_at = "dynamic"
    default = "4096"
    mutable_flags = "dynamic"
    title = "Stream radix macro-node byte cap (stream-node-max-bytes)"
    statement = "Soft byte limit per stream listpack macro-node before streamAppendItem allocates a new radix-tree leaf (hard-capped by STREAM_LISTPACK_MAX_SIZE)."
}

ext.RedisConfig(ref.component("datatypes"), "stream_node_max_entries") {
    config_name = "stream-node-max-entries"
    set_at = "dynamic"
    default = "100"
    mutable_flags = "dynamic"
    title = "Stream radix macro-node entry cap (stream-node-max-entries)"
    statement = "Maximum total entries (live plus tombstone-deleted) per stream listpack macro-node before streamAppendItem shrinks and splits to a new node."
}

ext.RedisConfig(ref.component("datatypes"), "hll_sparse_max_bytes") {
    config_name = "hll-sparse-max-bytes"
    set_at = "dynamic"
    default = "3000"
    mutable_flags = "dynamic"
    title = "HyperLogLog sparse-to-dense byte threshold (hll-sparse-max-bytes)"
    statement = "Maximum sparse run-length byte size before hllSparseSet promotes a HyperLogLog object to the fixed 12 KB HLL_DENSE representation."
}

ael.Invariant("adaptive_encoding_promotion_preserves_semantics") {
    category = "consistency"
    title = "Compact-to-full encoding promotions are lossless and transparent to callers"
    statement = "Promoting Hash (listpack -> hashtable), Set (intset -> hashtable), Sorted Set (listpack -> skiplist+dict), or HyperLogLog (sparse -> dense) when size, entry-count, lpSafeToAdd, or non-integer constraints are crossed preserves exact membership, ordering, scores, and cardinality without changing command semantics."
    scope = [ref.component("datatypes")]
}

ael.Invariant("stream_monotonic_ids_and_shared_pel_nack") {
    category = "safety"
    title = "Stream IDs strictly increase and group/consumer PELs share one streamNACK"
    statement = "streamAppendItem rejects any ID <= s->last_id with EDOM and payloads exceeding STREAM_LISTPACK_MAX_SIZE with ERANGE; every unacknowledged consumer-group delivery references the exact same streamNACK allocation in both cg->pel and consumer->pel so XACK, XCLAIM, XAUTOCLAIM, and streamDup never leak or dangle NACK pointers."
    scope = [ref.component("datatypes")]
}

ael.Invariant("blocking_pop_denies_nested_or_replayed_block") {
    category = "safety"
    title = "Blocking pop commands never block inside MULTI/EXEC, Lua scripts, or AOF replay"
    statement = "List (BLPOP/BRPOP/BLMOVE/BLMPOP), Sorted Set (BZPOPMIN/BZPOPMAX/BZMPOP), and Stream (XREAD/XREADGROUP BLOCK) commands check CLIENT_DENY_BLOCKING and return immediately with nil rather than entering blockForKeys inside transactions, scripts, or replay."
    scope = [ref.component("datatypes")]
}

ael.Invariant("string_and_hll_payload_bounds_enforced") {
    category = "safety"
    title = "String mutations honor proto-max-bulk-len and HLL commands validate HYLL headers"
    statement = "Non-replication String and Bitops mutations enforce checkStringLength against server.proto_max_bulk_len (512 MB default), and all HyperLogLog commands verify the 16-byte HYLL magic header, encoding byte, and sparse/dense register bounds via isHLLObjectOrReply before reading or mutating registers."
    scope = [ref.component("datatypes")]
}

ext.RedisState(ref.component("datatypes"), "adaptive_collection_objects") {
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "evictable_keyspace"
    cow_impact = "low"
    phases = ["compact", "full"]
    transitions = [
        ael.Transition {
            from = "compact"
            to = "full"
            via = [ref.component("datatypes").operation("promote_collection_encoding")]
            condition = "entry count, byte length, lpSafeToAdd, or non-integer member exceeds configured compact encoding limits"
        }
        ael.Transition {
            from = "full"
            to = "compact"
            via = [ref.component("datatypes").operation("promote_collection_encoding")]
            condition = "zsetConvertToListpackIfNeeded compacts a freshly computed multi-zset result that fits listpack limits"
        }
    ]
    title = "Adaptively encoded Hash, Set, Sorted Set, and Quicklist objects"
    statement = "Keyspace robj containers that start in contiguous listpack/intset/quicklist layouts and promote to hashtable or skiplist+dict when configured thresholds are crossed."
    preserves = [ref.invariant("adaptive_encoding_promotion_preserves_semantics")]
}

ext.RedisState(ref.component("datatypes"), "stream_radix_and_pel") {
    form = "stream"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "evictable_keyspace"
    cow_impact = "low"
    phases = ["empty", "active", "trimmed"]
    transitions = [
        ael.Transition {
            from = "empty"
            to = "active"
            via = [ref.component("datatypes").operation("append_and_trim_stream")]
            condition = "first XADD creates head radix macro-node with master entry and advances s->last_id"
        }
        ael.Transition {
            from = "active"
            to = "trimmed"
            via = [ref.component("datatypes").operation("append_and_trim_stream")]
            condition = "XTRIM or XADD MAXLEN/MINID evicts whole macro-nodes or marks entries deleted"
        }
        ael.Transition {
            from = "trimmed"
            to = "active"
            via = [ref.component("datatypes").operation("append_and_trim_stream")]
            condition = "subsequent XADD appends strictly greater IDs while preserving s->last_id monotonicity"
        }
        ael.Transition {
            from = "active"
            to = "empty"
            via = [ref.component("datatypes").operation("append_and_trim_stream")]
            condition = "XDEL or exact trim removes all live stream entries while keeping last_id and cgroups intact"
        }
    ]
    title = "Stream radix tree, listpack macro-nodes, and consumer-group PELs"
    statement = "128-bit big-endian radix tree of delta-encoded listpack macro-nodes paired with consumer groups (streamCG) and dual-indexed shared streamNACK pending entry lists."
    preserves = [ref.invariant("stream_monotonic_ids_and_shared_pel_nack")]
}

ext.RedisState(ref.component("datatypes"), "hll_registers") {
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "evictable_keyspace"
    cow_impact = "low"
    phases = ["sparse", "dense"]
    transitions = [
        ael.Transition {
            from = "sparse"
            to = "dense"
            via = [ref.component("datatypes").operation("update_hll_sketch")]
            condition = "sparse size exceeds hll-sparse-max-bytes, register value exceeds 32, or PFMERGE combines sketches"
        }
    ]
    title = "HyperLogLog 16,384-register sketch stored in OBJ_STRING"
    statement = "String-backed 16-byte HYLL header plus 14-bit precision (16,384 x 6-bit) registers with MSB-flagged 64-bit cached cardinality."
    preserves = [ref.invariant("string_and_hll_payload_bounds_enforced")]
}

ext.RedisOp(ref.component("datatypes"), "promote_collection_encoding") {
    interface = ref.interface("datatype_encoding_api")
    exec_context = "main_thread"
    title = "Promote compact collection encodings on threshold or type crossing"
    statement = "Converts Hash (listpack -> hashtable), Set (intset -> hashtable), and Sorted Set (listpack -> skiplist+dict) transparently when entry count, value size, lpSafeToAdd, or non-integer elements exceed configured thresholds, while quicklist nodes honor list-max-listpack-size and list-compress-depth."
    reads = [ref.component("datatypes").state("adaptive_collection_objects")]
    writes = [ref.component("datatypes").state("adaptive_collection_objects")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    post = ["All existing fields, members, and scores remain intact under the new robj->encoding."]
    preserves = [ref.invariant("adaptive_encoding_promotion_preserves_semantics")]
}

ext.RedisOp(ref.component("datatypes"), "append_and_trim_stream") {
    interface = ref.interface("datatype_encoding_api")
    exec_context = "main_thread"
    title = "Append monotonic stream entries and trim radix macro-nodes"
    statement = "Generates or validates strictly monotonic 128-bit ms-seq IDs, packs delta-encoded entries into listpack macro-nodes split by stream-node-max-bytes/entries, and trims oldest macro-nodes or individual entries via MAXLEN/MINID."
    reads = [ref.component("datatypes").state("stream_radix_and_pel")]
    writes = [ref.component("datatypes").state("stream_radix_and_pel")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    errors = {
        NonMonotonicID = "Returns C_ERR with errno=EDOM when requested ID <= s->last_id or auto-sequence overflows UINT64_MAX."
        EntryTooLarge = "Returns C_ERR with errno=ERANGE when entry byte length exceeds STREAM_LISTPACK_MAX_SIZE."
    }
    preserves = [ref.invariant("stream_monotonic_ids_and_shared_pel_nack")]
}

ext.RedisOp(ref.component("datatypes"), "manage_stream_consumer_group") {
    interface = ref.interface("datatype_encoding_api")
    exec_context = "main_thread"
    title = "Deliver, claim, and acknowledge stream consumer-group entries"
    statement = "Tracks per-group last_id and shared streamNACK records across cg->pel and consumer->pel during XREADGROUP, XCLAIM/XAUTOCLAIM, and XACK, propagating deterministic XCLAIM and XGROUP CREATECONSUMER commands to AOF and replicas."
    reads = [ref.component("datatypes").state("stream_radix_and_pel")]
    writes = [ref.component("datatypes").state("stream_radix_and_pel")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    post = ["Every streamNACK pointer in consumer->pel matches the identical pointer stored in cg->pel and is freed only once on XACK or consumer/group deletion."]
    preserves = [
        ref.invariant("stream_monotonic_ids_and_shared_pel_nack")
        ref.invariant("replica_and_aof_receive_deterministic_effects")
    ]
}

ext.RedisOp(ref.component("datatypes"), "blocking_key_pop") {
    interface = ref.interface("datatype_encoding_api")
    exec_context = "main_thread"
    title = "Serve immediate or blocking key pops for Lists, Sorted Sets, and Streams"
    statement = "Pops or reads immediately if data is available; otherwise suspends the client in blockForKeys with a monotonic timeout until a push/add wakes it, immediately returning nil when CLIENT_DENY_BLOCKING is active."
    reads = [
        ref.component("datatypes").state("adaptive_collection_objects")
        ref.component("datatypes").state("stream_radix_and_pel")
    ]
    writes = [
        ref.component("datatypes").state("adaptive_collection_objects")
        ref.component("datatypes").state("stream_radix_and_pel")
    ]
    effects = ["blocking", "allocates"]
    preserves = [ref.invariant("blocking_pop_denies_nested_or_replayed_block")]
}

ext.RedisOp(ref.component("datatypes"), "update_hll_sketch") {
    interface = ref.interface("datatype_encoding_api")
    exec_context = "main_thread"
    title = "Update, promote, count, and merge HyperLogLog sketches"
    statement = "Validates the HYLL header, hashes elements with MurmurHash64A into 16,384 6-bit registers, promotes sparse run-length buffers to fixed 12 KB dense encoding at hll-sparse-max-bytes or PFMERGE, and caches the estimated cardinality in the header."
    reads = [ref.component("datatypes").state("hll_registers")]
    writes = [ref.component("datatypes").state("hll_registers")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    errors = {
        InvalidHLL = "Rejects malformed or non-HYLL string keys with -INVALIDOBJ Corrupted HLL object detected."
    }
    preserves = [
        ref.invariant("adaptive_encoding_promotion_preserves_semantics")
        ref.invariant("string_and_hll_payload_bounds_enforced")
    ]
}

ext.RedisOp(ref.component("datatypes"), "execute_geo_bitops_and_sort") {
    interface = ref.interface("datatype_encoding_api")
    exec_context = "main_thread"
    title = "Execute Geospatial, Bitops/Bitfield, String, and SORT composite commands"
    statement = "Implements 52-bit geohash spatial queries backed by Sorted Sets (GEOADD/GEOSEARCH), bounded String/bitfield/bitwise operations enforcing proto-max-bulk-len (SET/SETRANGE/BITFIELD/BITOP), and pqsort-backed SORT/SORT_RO with optional STORE."
    reads = [ref.component("datatypes").state("adaptive_collection_objects")]
    writes = [ref.component("datatypes").state("adaptive_collection_objects")]
    effects = { has = ["allocates"], forbids = ["io", "blocking"] }
    errors = {
        StringTooLarge = "Rejects non-replication String/bitops allocations exceeding server.proto_max_bulk_len."
    }
    preserves = [ref.invariant("string_and_hll_payload_bounds_enforced")]
}

ael.Flow("stream_consumer_group_lifecycle") {
    mode = "pipeline"
    trigger = ref.component("datatypes").operation("append_and_trim_stream")
    title = "Stream append, blocking consumer delivery, and PEL acknowledgment flow"
    statement = "Producers append monotonic entries into radix listpack macro-nodes, waking blocked XREAD/XREADGROUP clients; consumer groups record shared streamNACKs in cg->pel and consumer->pel until XACK or XCLAIM."
    steps = [
        ael.Step(ref.component("datatypes").operation("append_and_trim_stream")) {
            action = "Append monotonic entry into tail listpack macro-node (splitting on node limits) and trim if MAXLEN/MINID specified."
        }
        ael.Step(ref.component("datatypes").operation("blocking_key_pop")) {
            action = "Wake blocked XREAD/XREADGROUP clients (or block until data arrives if not CLIENT_DENY_BLOCKING)."
        }
        ael.Step(ref.component("datatypes").operation("manage_stream_consumer_group")) {
            action = "Advance group last_id, link shared streamNACK into cg->pel and consumer->pel, and propagate XCLAIM/XACK effects."
        }
    ]
    preserves = [
        ref.invariant("stream_monotonic_ids_and_shared_pel_nack")
        ref.invariant("blocking_pop_denies_nested_or_replayed_block")
    ]
}

ael.Decision("stream_macro_node_listpack_in_rax") {
    title = "Pack stream entries into delta-encoded listpack macro-nodes inside a radix tree"
    statement = "Streams index macro-node master IDs (128-bit big-endian) in rax and delta-compress subsequent entry IDs and repeated field names inside contiguous listpack leaves."
    rationale = "Reduces memory overhead by an order of magnitude compared to one radix node per message while preserving O(log N) range seeks and O(1) whole-node approximate trimming."
    motivated_by = [ref.requirement("memory_efficient_rich_datatypes")]
    governs = [
        ref.component("datatypes")
        ref.component("datatypes").operation("append_and_trim_stream")
    ]
    rejected_alternatives = {
        per_entry_radix_nodes = "Storing one rax node and duplicated field-name strings per stream entry bloats RAM and allocator fragmentation."
    }
}

ael.Decision("hll_stored_as_string_object") {
    title = "Store HyperLogLog sketches inside standard OBJ_STRING values"
    statement = "HyperLogLog sparse and dense sketches are encoded as binary strings prefixed with the 16-byte HYLL header instead of introducing a separate robj type."
    rationale = "Allows GET, SET, DUMP, and cluster slot migration to handle HyperLogLogs uniformly without adding dedicated RDB object opcodes."
    motivated_by = [ref.requirement("memory_efficient_rich_datatypes")]
    governs = [
        ref.component("datatypes").operation("update_hll_sketch")
        ref.component("datatypes").state("hll_registers")
    ]
    rejected_alternatives = {
        dedicated_hll_robj_type = "Adding a separate OBJ_HLL type breaks direct binary GET/SET serialization and increases RDB/module surface area."
    }
}

ael.Decision("geo_backed_by_zset_52bit_geohash") {
    title = "Back Geospatial indexes with 52-bit geohash scores in Sorted Sets"
    statement = "GEOADD encodes WGS84 longitude/latitude into a 52-bit interleaved geohash stored as an IEEE-754 double score in a standard Sorted Set, and GEOSEARCH scans 9 bounding-box geohash ranges."
    rationale = "Reuses Sorted Set adaptive encodings, RDB/AOF serialization, ZREM, and ZRANGE without maintaining a second spatial tree engine."
    motivated_by = [ref.requirement("memory_efficient_rich_datatypes")]
    governs = [ref.component("datatypes").operation("execute_geo_bitops_and_sort")]
    rejected_alternatives = {
        dedicated_rtree_datatype = "A bespoke R-tree type would duplicate persistence, defragmentation, replication, and member management already solved by Sorted Sets."
    }
}

impl.Bind(ref.component("datatypes")) {
    owns = [
        impl.glob("src/t_*.c")
        impl.glob("src/stream.h")
        impl.glob("src/bitops.c")
        impl.glob("src/hyperloglog.c")
        impl.glob("src/geo.*")
        impl.glob("src/sort.c")
    ]
}

impl.Bind(ref.interface("datatype_encoding_api")) {
    code = [impl.symbol("streamNew", file = "src/t_stream.c")]
}

impl.Bind(ref.component("datatypes").operation("promote_collection_encoding")) {
    code = [
        impl.symbol("hashTypeConvert", file = "src/t_hash.c")
        impl.symbol("setTypeConvert", file = "src/t_set.c")
        impl.symbol("zsetConvert", file = "src/t_zset.c")
    ]
    verified_by = [
        impl.file("tests/unit/type/hash.tcl", purpose = "Tests hash listpack-to-hashtable promotion thresholds and semantics.")
        impl.file("tests/unit/type/set.tcl", purpose = "Tests set intset-to-hashtable promotion on entry count and non-integer elements.")
        impl.file("tests/unit/type/zset.tcl", purpose = "Tests sorted set listpack-to-skiplist conversion and compaction.")
        impl.file("tests/unit/type/list.tcl", purpose = "Tests quicklist listpack sizing and LZF compression depth.")
    ]
}

impl.Bind(ref.component("datatypes").operation("append_and_trim_stream")) {
    code = [impl.symbol("streamAppendItem", file = "src/t_stream.c")]
    verified_by = [
        impl.file("tests/unit/type/stream.tcl", purpose = "Exercises stream ID monotonicity, macro-node splitting, and MAXLEN/MINID trimming.")
    ]
}

impl.Bind(ref.component("datatypes").operation("manage_stream_consumer_group")) {
    code = [impl.symbol("streamReplyWithRange", file = "src/t_stream.c")]
    verified_by = [
        impl.file("tests/unit/type/stream-cgroups.tcl", purpose = "Verifies consumer groups, shared group/consumer PEL NACKs, XACK, XCLAIM, and XAUTOCLAIM.")
    ]
}

impl.Bind(ref.component("datatypes").operation("blocking_key_pop")) {
    code = [
        impl.symbol("blockingPopGenericCommand", file = "src/t_list.c")
        impl.symbol("bzpopminCommand", file = "src/t_zset.c")
        impl.symbol("xreadCommand", file = "src/t_stream.c")
    ]
    verified_by = [
        impl.file("tests/unit/type/list-2.tcl", purpose = "Tests BLPOP/BRPOP/BLMOVE blocking wakeup, timeout, and MULTI/EXEC non-blocking behavior.")
        impl.file("tests/unit/type/zset.tcl", purpose = "Tests BZPOPMIN/BZPOPMAX/BZMPOP blocking semantics.")
        impl.file("tests/unit/type/stream.tcl", purpose = "Tests XREAD BLOCK wakeup and timeout semantics.")
    ]
}

impl.Bind(ref.component("datatypes").operation("update_hll_sketch")) {
    code = [impl.symbol("hllSparseToDense", file = "src/hyperloglog.c")]
    verified_by = [
        impl.file("tests/unit/hyperloglog.tcl", purpose = "Tests HyperLogLog sparse-to-dense promotion, header validation, PFCOUNT caching, and PFMERGE.")
    ]
}

impl.Bind(ref.component("datatypes").operation("execute_geo_bitops_and_sort")) {
    code = [
        impl.symbol("georadiusGeneric", file = "src/geo.c")
        impl.symbol("bitfieldGeneric", file = "src/bitops.c")
        impl.symbol("sortCommandGeneric", file = "src/sort.c")
        impl.symbol("setGenericCommand", file = "src/t_string.c")
    ]
    verified_by = [
        impl.file("tests/unit/geo.tcl", purpose = "Tests GEOADD, GEOSEARCH, GEORADIUS, and zset-backed spatial queries.")
        impl.file("tests/unit/bitops.tcl", purpose = "Tests SETBIT/GETBIT/BITOP/BITCOUNT/BITPOS and proto-max-bulk-len enforcement.")
        impl.file("tests/unit/bitfield.tcl", purpose = "Tests BITFIELD/BITFIELD_RO overflow modes and read-only enforcement.")
        impl.file("tests/unit/sort.tcl", purpose = "Tests SORT/SORT_RO alpha, BY/GET patterns, and STORE.")
        impl.file("tests/unit/type/string.tcl", purpose = "Tests String encodings, SET options, and proto-max-bulk-len limits.")
    ]
}

impl.Bind(ref.invariant("stream_monotonic_ids_and_shared_pel_nack")) {
    verified_by = [
        impl.file("tests/unit/type/stream.tcl", purpose = "Verifies strictly monotonic stream IDs and oversize payload rejection.")
        impl.file("tests/unit/type/stream-cgroups.tcl", purpose = "Verifies shared cg->pel and consumer->pel streamNACK lifecycle across XREADGROUP, XCLAIM, XACK, and COPY.")
    ]
}

impl.Bind(ref.invariant("blocking_pop_denies_nested_or_replayed_block")) {
    verified_by = [
        impl.file("tests/unit/type/list-2.tcl", purpose = "Verifies blocking list pops never block inside MULTI/EXEC or scripts.")
        impl.file("tests/unit/type/stream-cgroups.tcl", purpose = "Verifies XREADGROUP BLOCK respects non-blocking contexts.")
    ]
}

impl.Bind(ref.invariant("string_and_hll_payload_bounds_enforced")) {
    verified_by = [
        impl.file("tests/unit/type/string.tcl", purpose = "Verifies checkStringLength enforces proto-max-bulk-len on String mutations.")
        impl.file("tests/unit/hyperloglog.tcl", purpose = "Verifies corrupted or non-HYLL objects are rejected with INVALIDOBJ.")
    ]
}
