import ael
import ael.impl
import ael.ref
import ext

ael.Component("cli_tools") {
    title = "CLI & benchmark tools"
    runtime = "standalone client processes (redis-cli, redis-benchmark)"
    statement = "Separate client binaries that talk to servers strictly over RESP via hiredis, including the redis-cli cluster manager."
    consumes = [ref.interface("resp_protocol"), ref.interface("cluster_bus")]
    uses = [
        ael.Use(ref.component("libs")) { purpose = "dict, adlist, zmalloc, crc16 slot table, and mt19937 for keys and stats." }
        ael.Use(ref.component("event_loop")) { purpose = "redis-benchmark drives many concurrent connections with ae." }
        ael.Use(ref.component("hiredis")) { purpose = "RESP client connections, TLS, and reply parsing." }
        ael.Use(ref.component("linenoise")) { purpose = "Interactive prompt editing and history in redis-cli." }
        ael.Use(ref.component("hdr_histogram")) { purpose = "Latency percentile reporting in redis-benchmark." }
    ]
    forbids = [
        ael.Forbid(ref.component("server")) { reason = "Client tools must build without server objects and reach servers only over RESP." }
        ael.Forbid(ref.component("networking")) { reason = "Client tools use hiredis connections, not server client structs." }
        ael.Forbid(ref.component("keyspace")) { reason = "Client tools never touch a dataset in-process." }
        ael.Forbid(ref.component("persistence")) { reason = "RDB/AOF inspection lives in redis-check-* inside the server binary." }
        ael.Forbid(ref.component("cluster")) { reason = "The cluster manager inspects nodes over RESP, never via cluster.c state." }
        ael.Forbid(ref.component("lua")) { reason = "redis-cli --eval sends scripts to the server; it does not embed Lua." }
    ]
}

impl.Bind(ref.component("cli_tools")) {
    owns = [
        impl.glob("src/redis-cli.c", purpose = "Interactive/one-shot/pipe CLI, diagnostics, and --cluster slot migration manager over RESP.")
        impl.glob("src/redis-benchmark.c", purpose = "Concurrent ae-driven load generator with HdrHistogram latency reporting.")
        impl.glob("src/cli_common.*", purpose = "Shared CLI connection and TLS helpers; uses hiredis sdscompat.h to prevent sds symbol collisions with libs.")
        impl.glob("src/help.h", purpose = "Generated interactive help text derived from command docs.")
    ]
}

ext.RedisOp(ref.component("cli_tools"), "cli_main") {
    title = "redis-cli entrypoint"
    interface = ref.interface("resp_protocol")
    executor = "main_loop"
    statement = "Parses redis-cli options and runs interactive, one-shot, pipe, cluster-manager, or diagnostic modes over RESP."
    pre = ["Valid CLI flags and reachable target endpoint (unless --version/--help)."]
    post = ["Outputs formatted RESP replies or completes cluster management operations and exits 0."]
    errors = {
        ConnectionOrCommandErr = "Connection failure, auth error, or non-zero cluster check prints diagnostics and exits non-zero."
    }
    effects = { has = ["io", "blocking"] }
}

impl.Bind(ref.component("cli_tools").operation("cli_main")) {
    code = [
        impl.symbol("main", file = "src/redis-cli.c", purpose = "Parses flags and dispatches interactive, pipe, diagnostic, and --cluster (create/fix/reshard/rebalance via CLUSTER SETSLOT and MIGRATE) modes.")
        impl.symbol("cliSendCommand", file = "src/redis-cli.c", purpose = "Sends a formatted RESP command over hiredis and renders the reply.")
    ]
    verified_by = [impl.file("tests/integration/redis-cli.tcl")]
}

ext.RedisOp(ref.component("cli_tools"), "benchmark_main") {
    title = "redis-benchmark entrypoint"
    interface = ref.interface("resp_protocol")
    executor = "main_loop"
    statement = "Drives configurable concurrent request load against a standalone server or cluster and reports throughput and HdrHistogram latency percentiles."
    pre = ["Valid concurrency, pipeline, and target parameters."]
    post = ["Completes configured request count across ae connections and prints throughput and latency percentiles."]
    errors = {
        BenchmarkErr = "Connection refusal, cluster topology failure, or OOM exits non-zero."
    }
    effects = { has = ["io", "blocking"] }
}

impl.Bind(ref.component("cli_tools").operation("benchmark_main")) {
    code = [impl.symbol("main", file = "src/redis-benchmark.c")]
    verified_by = [impl.file("tests/integration/redis-benchmark.tcl")]
}
