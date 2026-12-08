import ael
import ael.impl
import ael.ref
import ext

ael.Component("datatypes") {
    title = "Redis data types"
    runtime = "main_loop (command procs invoked by call())"
    statement = "Implements command procs and encodings for strings, lists, hashes, sets, sorted sets, streams with consumer groups, bitmaps, HyperLogLog, geo, and SORT."
    description = "Collections promote one-way from compact encodings (listpack/intset) to full structures (quicklist/dict/skiplist) at *-max-listpack-* thresholds."
    uses = [
        ael.Use(ref.component("keyspace")) { purpose = "lookupKey*/dbAdd/setKey/dbDelete and signalModifiedKey." }
        ael.Use(ref.component("libs")) { purpose = "listpack, quicklist, intset, rax, dict, geohash encodings." }
        ael.Use(ref.component("networking")) { purpose = "addReply* builders and blockForKeys." }
        ael.Use(ref.component("server")) { purpose = "alsoPropagate/rewriteClientCommandVector for deterministic replication of relative or random commands." }
        ael.Use(ref.component("pubsub")) { purpose = "Keyspace notifications per mutation." }
    ]
    satisfies = [ref.requirement("resp_command_service")]
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("datatypes")) {
    owns = [
        impl.glob("src/t_*.c", purpose = "Per-type command procs and encoding promotions for strings, lists, hashes, sets, sorted sets, and streams.")
        impl.glob("src/stream.h", purpose = "Stream, consumer group (streamCG), consumer, and shared PEL streamNACK structs.")
        impl.glob("src/bitops.c", purpose = "Bitmap and BITFIELD commands operating on string values.")
        impl.glob("src/geo.*", purpose = "Geospatial commands backed by sorted sets and geohash scoring.")
        impl.glob("src/hyperloglog.c", purpose = "Sparse and dense HYLL string register encoding and PF* commands.")
        impl.glob("src/sort.c", purpose = "SORT/SORT_RO command over lists, sets, and sorted sets.")
    ]
}

# --- State -----------------------------------------------------------------

ext.RedisState(ref.component("datatypes"), "stream_cgroups") {
    title = "Stream consumer groups & PEL"
    form = "store"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    durability_stage = "volatile"
    owner_executor = "main_loop"
    derived_from = ref.component("keyspace").state("keyspace")
    consistency = "strict: per-stream s->cgroups rax and shared group/consumer PEL streamNACK entries mutate synchronously within stream commands"
    statement = "Per-stream streamCG consumer groups tracking last_id, per-consumer metadata, and shared pending entries list (PEL) streamNACK records."
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("datatypes").state("stream_cgroups")) {
    code = [
        impl.symbol("streamCG", file = "src/stream.h", purpose = "Consumer group state holding last_id, group-wide PEL rax, and consumer map.")
        impl.symbol("streamConsumer", file = "src/stream.h", purpose = "Per-consumer metadata and consumer-local PEL rax sharing streamNACK pointers with cg->pel.")
        impl.symbol("streamNACK", file = "src/stream.h", purpose = "Shared pending-entry record inserted into both cg->pel and consumer->pel, tracking owner and delivery_count until XACK frees it.")
    ]
}

# --- Operations ------------------------------------------------------------

ext.RedisCommand(ref.component("datatypes"), "string_set") {
    title = "String write commands"
    interface = ref.interface("resp_protocol")
    arity = -3
    flags = ["write", "denyoom"]
    acl = ["@write", "@string"]
    statement = "Implements SET/SETEX/GETEX-family writes, rewriting relative TTL options (EX/PX) to absolute PXAT before propagation."
    calls = [ref.component("keyspace").operation("mutate_key")]
    pre = ["Valid option combination (NX/XX and TTL flags mutually consistent) and sufficient memory."]
    post = ["Key is updated, signalModifiedKey fires, and replicas/AOF receive absolute expire deadlines so replays never extend TTLs."]
    errors = {
        SyntaxError = "Conflicting NX/XX or multiple expiration options reject the write without modifying the key."
    }
    effects = { has = ["allocates"] }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("datatypes").operation("string_set")) {
    code = [impl.symbol("setGenericCommand", file = "src/t_string.c")]
    verified_by = [impl.file("tests/unit/type/string.tcl"), impl.file("tests/unit/expire.tcl")]
}

ext.RedisOp(ref.component("datatypes"), "encoding_conversion") {
    title = "Compact-to-full encoding promotion"
    executor = "main_loop"
    statement = "Converts hash, set, sorted set, and list values from compact (listpack/intset) to full structures when entry count or element size thresholds are crossed."
    description = "Promotion runs before inserting the triggering element; RDB load also promotes oversized compact blobs after deep validation."
    calls = [ref.component("libs").operation("tracked_alloc")]
    pre = ["Value holds a compact encoding and an upcoming write exceeds the configured threshold or type constraint."]
    post = ["robj->encoding and robj->ptr are upgraded in place with all existing elements preserved."]
    effects = { has = ["allocates"] }
}

impl.Bind(ref.component("datatypes").operation("encoding_conversion")) {
    code = [
        impl.symbol("hashTypeConvert", file = "src/t_hash.c", purpose = "Promotes a listpack hash to a dict when entry count or value size crosses thresholds.")
        impl.symbol("setTypeConvert", file = "src/t_set.c", purpose = "Promotes an intset to a dict on non-integer insert or set-max-intset-entries overflow.")
        impl.symbol("zsetConvert", file = "src/t_zset.c", purpose = "Promotes a listpack sorted set to a dict + skiplist.")
        impl.symbol("listTypePush", file = "src/t_list.c", purpose = "Promotes listpack lists to quicklist nodes as entries grow.")
    ]
    verified_by = [
        impl.file("tests/unit/type/hash.tcl")
        impl.file("tests/unit/type/set.tcl")
        impl.file("tests/unit/type/zset.tcl")
        impl.file("tests/unit/type/list.tcl")
    ]
}

ext.RedisCommand(ref.component("datatypes"), "stream_append") {
    title = "XADD stream append"
    interface = ref.interface("resp_protocol")
    arity = -5
    flags = ["write", "denyoom", "fast"]
    acl = ["@write", "@stream", "@fast"]
    statement = "Appends a field-value entry to a stream's rax of listpacks with a strictly monotonic 128-bit ID and optional MAXLEN/MINID trimming."
    calls = [ref.component("keyspace").operation("mutate_key")]
    pre = ["Key is absent (unless NOMKSTREAM) or OBJ_STREAM, and field-value argument count is even."]
    post = ["stream.last_id strictly advances and XADD propagates with the concrete materialized ID so replicas and AOF store identical IDs."]
    errors = {
        WRONGTYPE = "Existing key holds a non-stream type."
        ERR_ID = "Explicit ID <= last_id, 0-0 ID, or auto-ID sequence overflow rejects the append."
    }
    effects = { has = ["allocates"] }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("datatypes").operation("stream_append")) {
    code = [impl.symbol("streamAppendItem", file = "src/t_stream.c"), impl.symbol("xaddCommand", file = "src/t_stream.c"), impl.symbol("streamIncrID", file = "src/t_stream.c")]
    verified_by = [impl.file("tests/unit/type/stream.tcl"), impl.file("tests/unit/type/stream-cgroups.tcl")]
}

ext.RedisCommand(ref.component("datatypes"), "stream_cgroup_deliver_ack") {
    title = "Stream consumer group & PEL"
    interface = ref.interface("resp_protocol")
    arity = -3
    flags = ["write"]
    acl = ["@write", "@stream"]
    statement = "Manages stream consumer groups (XGROUP), pending-entry tracking on XREADGROUP delivery, acknowledgment (XACK), and idle ownership transfer (XCLAIM/XAUTOCLAIM)."
    reads = [ref.component("datatypes").state("stream_cgroups")]
    writes = [ref.component("datatypes").state("stream_cgroups")]
    pre = ["Target key is OBJ_STREAM (or MKSTREAM specified for XGROUP CREATE) and named consumer group exists for delivery/ack/claim."]
    post = [
        "XACK removes acknowledged IDs from both cg->pel and consumer->pel and frees each streamNACK."
        "XCLAIM/XAUTOCLAIM reassigns idle PEL entries to the new consumer, increments delivery_count, and propagates deterministic claim records."
    ]
    errors = {
        NOGROUP = "Stream key or named consumer group does not exist."
        BUSYGROUP = "XGROUP CREATE attempted with an already-existing consumer group name."
    }
    effects = { has = ["allocates"] }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("datatypes").operation("stream_cgroup_deliver_ack")) {
    code = [
        impl.symbol("xgroupCommand", file = "src/t_stream.c", purpose = "Creates, destroys, or updates consumer groups and propagates deterministic XGROUP effects.")
        impl.symbol("xreadCommand", file = "src/t_stream.c", purpose = "Handles XREAD and XREADGROUP; '>' advances cg->last_id, records streamNACKs in both group and consumer PELs unless NOACK, and propagates deterministic XCLAIM/XGROUP effects.")
        impl.symbol("xackCommand", file = "src/t_stream.c", purpose = "Deletes acknowledged entry IDs from both cg->pel and consumer->pel and frees each streamNACK.")
        impl.symbol("xclaimCommand", file = "src/t_stream.c", purpose = "Transfers idle PEL ownership between consumers, increments delivery_count, and propagates deterministic claims.")
        impl.symbol("xautoclaimCommand", file = "src/t_stream.c", purpose = "Scans idle PEL entries and claims batches deterministically via alsoPropagate.")
    ]
    verified_by = [impl.file("tests/unit/type/stream-cgroups.tcl")]
}

ext.RedisCommand(ref.component("datatypes"), "blocking_pop") {
    title = "Blocking list/ZSet/stream pop"
    interface = ref.interface("resp_protocol")
    arity = -3
    flags = ["write", "noscript"]
    acl = ["@write", "@blocking"]
    statement = "Serves BLPOP/BLMOVE/BZPOP*/XREAD BLOCK immediately when data exists, otherwise parks the client via block_client."
    description = "When unblocked later, the pop propagates as its deterministic non-blocking equivalent (LPOP/LMOVE/ZPOP*) so replicas and AOF never block."
    calls = [ref.component("networking").operation("block_client")]
    pre = ["Valid timeout >= 0; inside MULTI/EXEC (CLIENT_DENY_BLOCKING) returns nil immediately without parking."]
    post = ["Either serves an element immediately or registers client in db->blocking_keys with timeout."]
    errors = {
        WRONGTYPE = "Target key holds an incompatible data type."
    }
    preserves = [ref.invariant("propagation_matches_execution")]
}

impl.Bind(ref.component("datatypes").operation("blocking_pop")) {
    code = [impl.symbol("blmoveGenericCommand", file = "src/t_list.c"), impl.symbol("xreadCommand", file = "src/t_stream.c")]
    verified_by = [impl.file("tests/unit/type/list.tcl"), impl.file("tests/integration/block-repl.tcl")]
}

ext.RedisCommand(ref.component("datatypes"), "hyperloglog") {
    title = "HyperLogLog commands"
    interface = ref.interface("resp_protocol")
    arity = -2
    flags = ["write", "denyoom", "fast"]
    acl = ["@write", "@hyperloglog", "@fast"]
    statement = "Maintains sparse and dense HyperLogLog strings for PFADD/PFCOUNT/PFMERGE, validating every HLL header before mutating or estimating."
    pre = ["Target keys are absent or valid HYLL-encoded strings."]
    post = ["Updates registers and promotes sparse to dense when size crosses hll-sparse-max-bytes."]
    errors = {
        INVALIDOBJ = "isHLLObjectOrReply rejects strings lacking a valid HYLL header or containing corrupt sparse opcodes."
    }
    effects = { has = ["allocates"] }
}

impl.Bind(ref.component("datatypes").operation("hyperloglog")) {
    code = [impl.symbol("pfaddCommand", file = "src/hyperloglog.c"), impl.symbol("isHLLObjectOrReply", file = "src/hyperloglog.c")]
    verified_by = [impl.file("tests/unit/hyperloglog.tcl")]
}
