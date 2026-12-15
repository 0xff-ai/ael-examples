import ael
import ael.impl
import ael.ref

ael.Component("server") {
    title = "Server runtime"
    runtime = "redis-server"
    description = "The server executable also supports Sentinel and persistence-checking entry points. Many internal calls cross subsystem boundaries through declarations in server.h, so direct includes capture only part of the call graph."
    statement = "The main loop admits commands, runs handlers, orders propagation and coordinates configuration, background work and diagnostics."
    uses = [
        ref.component("platform")
        ref.component("containers")
        ref.component("network")
        ref.component("keyspace")
        ref.component("types")
        ref.component("modules")
        ref.component("scripting")
        ref.component("persistence")
        ref.component("cluster")
        ael.Use(ref.component("acl")) {purpose = "Checks permissions before queueing or dispatch"}
        ael.Use(ref.component("transactions")) {purpose = "Queues MULTI members and dispatches EXEC"}
        ael.Use(ref.component("events")) {purpose = "Flushes deferred invalidations"}
        ael.Use(ref.component("replication")) {purpose = "Feeds the replication stream"}
        ael.Use(ref.component("sentinel")) {purpose = "Runs Sentinel mode"}
    ]
}

impl.Bind(ref.component("server")) {
    owns = [
        impl.glob("src/server.*"), impl.glob("src/commands.c"), impl.glob("src/commands.h"),
        impl.glob("src/config.c"), impl.glob("src/debug*"), impl.glob("src/asciilogo.h"),
        impl.glob("src/bio.*"), impl.glob("src/childinfo.c"), impl.glob("src/hotkeys.c"),
        impl.glob("src/latency.*"), impl.glob("src/logreqres.c"), impl.glob("src/lolwut*"),
        impl.glob("src/slowlog.*"), impl.glob("src/sparkline.*"), impl.glob("src/memtest.c"),
        impl.glob("src/syscheck.*"), impl.glob("src/threads_mngr.*")
    ]
}

ael.Component("network") {
    title = "Client sessions"
    statement = "Connection drivers and I/O workers frame requests, manage client lifetimes and drain ordered replies."
    implements = [ref.interface("resp")]
    uses = [
        ref.component("server")
        ref.component("platform")
        ref.component("cluster")
        ref.component("containers")
        ref.component("scripting")
    ]
}

impl.Bind(ref.component("network")) {
    owns = [
        impl.glob("src/networking.c"), impl.glob("src/connection.*"), impl.glob("src/connhelpers.h"),
        impl.glob("src/socket.c"), impl.glob("src/tls.c"), impl.glob("src/unix.c"),
        impl.glob("src/iothread.c"), impl.glob("src/client_comp.*"), impl.glob("src/memory_prefetch.*"),
        impl.glob("src/blocked.c"), impl.glob("src/timeout.c"), impl.glob("src/syncio.c")
    ]
}

ael.Component("acl") {
    title = "Access control"
    statement = "User rules determine which commands, keys and channels an authenticated session may use."
    uses = [ref.component("server"), ref.component("platform"), ref.component("cluster")]
}

impl.Bind(ref.component("acl")) {
    owns = [impl.glob("src/acl.c")]
}

ael.Component("transactions") {
    title = "Watched transactions"
    statement = "Each client can watch keys and accumulate commands for conditional execution as a batch."
    uses = [
        ref.component("server")
        ref.component("cluster")
        ael.Use(ref.component("acl")) {purpose = "Rechecks each queued command at EXEC"}
    ]
}

impl.Bind(ref.component("transactions")) {
    owns = [impl.glob("src/multi.c")]
}

ael.Component("keyspace") {
    title = "Database lifecycle"
    statement = "Databases index keys by slot, track expiry, signal modifications and reclaim memory under pressure."
    uses = [
        ref.component("platform")
        ref.component("containers")
        ref.component("server")
        ref.component("types")
        ref.component("cluster")
        ref.component("scripting")
        ael.Use(ref.component("transactions")) {purpose = "Marks watched keys dirty"}
        ael.Use(ref.component("events")) {purpose = "Invalidates cached reads"}
    ]
}

impl.Bind(ref.component("keyspace")) {
    owns = [
        impl.glob("src/db.c"), impl.glob("src/object.*"), impl.glob("src/expire.c"),
        impl.glob("src/evict.c"), impl.glob("src/defrag.c"), impl.glob("src/lazyfree.c"),
        impl.glob("src/kvstore.*"), impl.glob("src/estore.*"), impl.glob("src/ebuckets.*"),
        impl.glob("src/keymeta.*"), impl.glob("src/fwtree.*")
    ]
}

ael.Component("types") {
    title = "Data type commands"
    statement = "Command handlers interpret Redis values and maintain representation and ordering rules for each data type."
    uses = [
        ref.component("server")
        ref.component("keyspace")
        ref.component("platform")
        ref.component("containers")
        ref.component("cluster")
        ael.Use(ref.component("persistence")) {purpose = "Serializes compressed bitmaps"}
    ]
}

impl.Bind(ref.component("types")) {
    owns = [
        impl.glob("src/t_*.c"), impl.glob("src/bitops.c"), impl.glob("src/bitroar.*"),
        impl.glob("src/bless.c"), impl.glob("src/gcra.c"), impl.glob("src/geo*"),
        impl.glob("src/hash_entry.*"), impl.glob("src/hyperloglog.*"), impl.glob("src/set_entry.*"),
        impl.glob("src/sort.c"), impl.glob("src/sparsearray.*"), impl.glob("src/stream.h"),
        impl.glob("src/vector.*"), impl.glob("src/zset_btree.*")
    ]
}

ael.Component("events") {
    title = "Subscriptions and invalidations"
    statement = "The server fans out published messages, keyspace events and tracking invalidations to interested connections."
    uses = [ref.component("server"), ref.component("cluster")]
}

impl.Bind(ref.component("events")) {
    owns = [impl.glob("src/pubsub.c"), impl.glob("src/notify.c"), impl.glob("src/tracking.c")]
}

ael.Component("persistence") {
    title = "Snapshots and append logs"
    statement = "Redis saves, validates and restores databases through RDB snapshots and multipart append-only files."
    implements = [ref.interface("rdb")]
    uses = [
        ref.component("platform")
        ref.component("server")
        ref.component("cluster")
        ref.component("scripting")
        ref.component("types")
        ref.component("containers")
        ref.component("keyspace")
        ref.component("network")
    ]
}

impl.Bind(ref.component("persistence")) {
    owns = [
        impl.glob("src/aof.c"), impl.glob("src/rdb.*"), impl.glob("src/redis-check-*"),
        impl.glob("src/rio.*")
    ]
}

ael.Component("replication") {
    title = "Replica synchronization"
    statement = "Primaries retain recent changes and synchronize replicas through snapshot transfers and ordered command streams."
    implements = [ref.interface("replica_stream")]
    uses = [
        ref.component("server")
        ref.component("cluster")
        ref.component("network")
        ref.component("scripting")
        ael.Use(ref.component("persistence")) {purpose = "Transfers an RDB for full sync"}
    ]
}

impl.Bind(ref.component("replication")) {
    owns = [impl.glob("src/replication.c")]
}

ael.Component("cluster") {
    title = "Cluster coordination"
    statement = "Nodes assign hash slots, route requests, migrate slot contents and elect replacements for failed primaries."
    uses = [
        ref.component("server")
        ref.component("scripting")
        ref.component("network")
        ref.component("platform")
    ]
}

impl.Bind(ref.component("cluster")) {
    owns = [impl.glob("src/cluster*"), impl.glob("src/crc16.c")]
}

ael.Component("sentinel") {
    title = "Sentinel supervision"
    runtime = "redis-sentinel or redis-server --sentinel"
    statement = "Sentinel processes monitor independent replication groups and coordinate primary discovery and failover for clients."
    uses = [ref.component("platform"), ref.component("server")]
}

impl.Bind(ref.component("sentinel")) {
    owns = [impl.glob("src/sentinel.c")]
}

ael.Component("scripting") {
    title = "Scripts and functions"
    statement = "The Lua runtime runs client scripts and stored functions against the calling server's databases."
    uses = [
        ref.component("server")
        ref.component("cluster")
        ael.Use(ref.component("modules")) {purpose = "Decodes internal command replies"}
        ref.component("platform")
        ref.component("containers")
    ]
}

impl.Bind(ref.component("scripting")) {
    owns = [impl.glob("src/eval.c"), impl.glob("src/function*"), impl.glob("src/script*")]
}

ael.Component("modules") {
    title = "Module host"
    statement = "Redis loads extensions and exposes command registration, execution, data type and lifecycle callbacks through the module API."
    implements = [ref.interface("module_api")]
    uses = [
        ref.component("server")
        ref.component("platform")
        ref.component("cluster")
        ref.component("persistence")
        ref.component("scripting")
        ref.component("types")
    ]
}

impl.Bind(ref.component("modules")) {
    owns = [
        impl.glob("src/module.c"), impl.glob("src/redismodule.h"), impl.glob("src/call_reply.*"),
        impl.glob("src/resp_parser.*")
    ]
}

ael.Component("examples") {
    title = "Example extensions"
    statement = "Sample loadable modules demonstrate command registration, blocking and event hooks for module authors."
    consumes = [ref.interface("module_api")]
    forbids = [ael.Forbid(ref.component("server")) {per = [ref.decision("module_boundary")]}]
    uses = [ref.component("modules")]
}

impl.Bind(ref.component("examples")) {
    owns = [impl.glob("src/modules/**")]
}

ael.Component("vectors") {
    title = "Vector sets"
    statement = "The vector extension indexes named embeddings and searches for neighbors with optional attribute filters."
    consumes = [ref.interface("module_api")]
    forbids = [ael.Forbid(ref.component("server")) {per = [ref.decision("module_boundary")]}]
    uses = [ref.component("modules")]
}

impl.Bind(ref.component("vectors")) {
    owns = [impl.glob("modules/vector-sets/**")]
}

ael.Component("cli") {
    title = "Client programs"
    runtime = "redis-cli and redis-benchmark"
    statement = "The command line client and benchmark driver issue Redis requests and interpret replies for operators."
    consumes = [ref.interface("resp")]
    uses = [
        ref.component("platform")
        ref.component("containers")
        ref.component("network")
        ael.Use(ref.component("server")) {purpose = "Shares command metadata"}
    ]
}

impl.Bind(ref.component("cli")) {
    owns = [
        impl.glob("src/redis-cli.c"), impl.glob("src/redis-benchmark.c"), impl.glob("src/cli_*")
    ]
}

ael.Component("containers") {
    title = "Collection primitives"
    statement = "Shared containers implement dictionaries, lists, radix trees and compact encodings used throughout Redis."
    uses = [ref.component("platform")]
}

impl.Bind(ref.component("containers")) {
    owns = [
        impl.glob("src/adlist.*"), impl.glob("src/dict.*"), impl.glob("src/intset.*"),
        impl.glob("src/listpack*"), impl.glob("src/quicklist.*"), impl.glob("src/rax*"),
        impl.glob("src/zip*")
    ]
}

ael.Component("platform") {
    title = "Portable runtime primitives"
    statement = "Shared C routines provide event polling, sockets, allocation, strings, checksums, clocks and platform adapters."
}

impl.Bind(ref.component("platform")) {
    owns = [
        impl.glob("src/ae.*"), impl.glob("src/ae_*"), impl.glob("src/anet.*"),
        impl.glob("src/atomicvar.h"), impl.glob("src/chk.*"), impl.glob("src/config.h"),
        impl.glob("src/crc64.*"), impl.glob("src/crccombine.*"), impl.glob("src/crcspeed.*"),
        impl.glob("src/lzf*"), impl.glob("src/endianconv.*"), impl.glob("src/eventnotifier.*"),
        impl.glob("src/fast_float_strtod.*"), impl.glob("src/fmacros.h"), impl.glob("src/fmtargs.h"),
        impl.glob("src/localtime.c"), impl.glob("src/monotonic.*"), impl.glob("src/mstr.*"),
        impl.glob("src/mt19937*"), impl.glob("src/pqsort.*"), impl.glob("src/rand.*"),
        impl.glob("src/redisassert.*"), impl.glob("src/release.c"), impl.glob("src/sds*"),
        impl.glob("src/setcpuaffinity.c"), impl.glob("src/setproctitle.c"), impl.glob("src/sha*"),
        impl.glob("src/siphash.c"), impl.glob("src/solarisfixes.h"), impl.glob("src/strl.c"),
        impl.glob("src/testhelp.h"), impl.glob("src/tlshelpers.h"), impl.glob("src/util.*"),
        impl.glob("src/version.h"), impl.glob("src/zmalloc.*")
    ]
}

ael.Component("tools") {
    title = "Development tools"
    statement = "Maintainers generate command metadata, validate replies and measure implementation tradeoffs with standalone utilities."
    uses = [ref.component("platform")]
}

impl.Bind(ref.component("tools")) {
    owns = [impl.glob("utils/**"), impl.glob("tools/**")]
}
