import ael
import ael.impl
import ael.ref
import ext

ael.Component("cli_tools") {
    runtime = "standalone_c_cli_binaries"
    title = "Standalone CLI and benchmark binaries (redis-cli, redis-benchmark)"
    statement = "Implements the standalone redis-cli interactive/cluster/RDB/scan/stat client and redis-benchmark multi-threaded load generator over hiredis, OpenSSL TLS, linenoise, and HdrHistogram completely isolated from server.h."
    implements = [ref.interface("cli_resp_tls_client")]
    consumes = [ref.interface("anet_socket_api"), ref.interface("ae_event_loop_api")]
    satisfies = [ref.requirement("standalone_cli_and_benchmark_tools")]
    preserves = [
        ref.invariant("cli_binaries_isolated_from_server_h")
        ref.invariant("cli_tls_verifies_peer_by_default")
        ref.invariant("cli_sensitive_commands_redacted_from_history")
    ]
    uses = [
        ael.Use(ref.component("platform")) {
            purpose = "Links zmalloc, atomics, version, fmacros, mt19937-64, monotonic clocks, and checksums standalone."
        }
        ael.Use(ref.component("containers")) {
            purpose = "Uses adlist and dict for CLI/benchmark client pools and cluster state tracking."
        }
        ael.Use(ref.component("anet")) {
            via = [ref.interface("anet_socket_api")]
            purpose = "Uses POSIX socket primitives for raw CLI connections and RDB/replica inspection."
        }
        ael.Use(ref.component("ae")) {
            via = [ref.interface("ae_event_loop_api")]
            purpose = "Drives async event-loop concurrency in redis-benchmark and CLI streaming modes."
        }
        ael.Use(ref.component("dep_hiredis")) {
            purpose = "Communicates with Redis servers over synchronous/async RESP and TLS connections via hiredis.h."
        }
        ael.Use(ref.component("dep_openssl")) {
            purpose = "Configures OpenSSL TLS contexts and error reporting for --tls client and benchmark sessions."
        }
        ael.Use(ref.component("dep_linenoise")) {
            purpose = "Provides interactive terminal line editing, command completion, hints, and history in redis-cli."
        }
        ael.Use(ref.component("dep_hdr_histogram")) {
            purpose = "Computes high-dynamic-range latency percentiles in redis-benchmark."
        }
    ]
    forbids = [
        ael.Forbid(ref.component("server")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "redis-cli and redis-benchmark are standalone client binaries that must never include server.h."
        }
        ael.Forbid(ref.component("bio")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools never link server background I/O thread pools."
        }
        ael.Forbid(ref.component("persistence")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools never link server RDB/AOF persistence modules directly."
        }
        ael.Forbid(ref.component("networking")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools use hiredis rather than server-side client networking."
        }
        ael.Forbid(ref.component("keyspace")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools talk to Redis over RESP rather than accessing server keyspace internals."
        }
        ael.Forbid(ref.component("datatypes")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools do not link server data-type implementations."
        }
        ael.Forbid(ref.component("replication")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools do not link server replication internals."
        }
        ael.Forbid(ref.component("cluster")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI cluster management communicates over RESP commands and uses its own crc16_slottable.h."
        }
        ael.Forbid(ref.component("sentinel")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools never link Sentinel server internals."
        }
        ael.Forbid(ref.component("scripting")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools never embed the server Lua runtime."
        }
        ael.Forbid(ref.component("modules")) {
            per = [ref.decision("multicall_server_and_sentinel_binary")]
            reason = "CLI tools never link the server module runtime."
        }
    ]
}

ext.WireFormat("cli_resp_tls_client") {
    protocol_version = "RESP2 / RESP3 over hiredis TCP, Unix socket, or OpenSSL TLS (redis:// / rediss://)"
    framing = "resp"
    auth_boundary = "Authenticates via --user/--pass/--askpass, REDISCLI_AUTH environment variable, or URI userinfo; enforces OpenSSL SSL_VERIFY_PEER by default on --tls/rediss:// unless --insecure is passed."
    compatibility = "Supports RESP2 default and RESP3 (-3 / HELLO 3) including push invalidation replies, cluster -MOVED/-ASK redirection (-c), and raw SYNC RDB downloads."
    title = "Standalone CLI and benchmark hiredis RESP/TLS client interface"
    statement = "Client-side RESP2/RESP3 and OpenSSL TLS transport layer shared by redis-cli and redis-benchmark via cli_common."
    preserves = [ref.invariant("cli_tls_verifies_peer_by_default"), ref.invariant("cli_binaries_isolated_from_server_h")]
}

ext.RedisConfig(ref.component("cli_tools"), "cli_auth_env") {
    config_name = "REDISCLI_AUTH"
    mutable_flags = "sensitive"
    set_at = "boot"
    security_note = "Supplies authentication password via environment rather than -a CLI arguments so credentials do not appear in process listings; interactive history also redacts sensitive commands."
    title = "CLI authentication environment variable (REDISCLI_AUTH)"
    statement = "Environment variable supplying the Redis authentication password to redis-cli without exposing it in argv."
}

ext.RedisConfig(ref.component("cli_tools"), "cli_tls_verify") {
    config_name = "--tls / --insecure"
    mutable_flags = "protected"
    set_at = "boot"
    values = ["verify_peer", "insecure"]
    default = "verify_peer"
    security_note = "cliSecureConnection enforces SSL_VERIFY_PEER and disables SSLv2/SSLv3 by default; specifying --insecure switches to SSL_VERIFY_NONE and disables peer certificate validation."
    title = "CLI TLS peer certificate verification (--tls / --insecure)"
    statement = "Controls whether OpenSSL client connections verify server certificates against configured or system CA bundles."
}

ael.Invariant("cli_binaries_isolated_from_server_h") {
    category = "consistency"
    title = "redis-cli and redis-benchmark compile strictly without server.h or server internals"
    statement = "redis-cli, redis-benchmark, and cli_common link only hiredis (with sdscompat.h), linenoise, hdr_histogram, OpenSSL, platform, containers, anet, and ae, communicating with servers exclusively over RESP."
    scope = [ref.component("cli_tools")]
}

ael.Invariant("cli_tls_verifies_peer_by_default") {
    category = "security"
    title = "CLI OpenSSL connections verify peer certificates and reject SSLv2/SSLv3 by default"
    statement = "cliSecureConnection configures SSL_OP_NO_SSLv2 | SSL_OP_NO_SSLv3 and SSL_VERIFY_PEER unless --insecure is explicitly set, and parseRedisUri aborts on rediss:// if compiled without OpenSSL."
    scope = [ref.component("cli_tools")]
    when = [ael.ConfigGate { config = ref.component("cli_tools").config("cli_tls_verify"), any_of = ["verify_peer"] }]
}

ael.Invariant("cli_sensitive_commands_redacted_from_history") {
    category = "security"
    title = "Interactive REPL suppresses sensitive auth and ACL commands from disk history"
    statement = "redis-cli checks isSensitiveCommand before appending lines to the linenoise history file so AUTH, ACL SETUSER, MIGRATE AUTH, and credential-bearing commands are not written to ~/.rediscli_history."
    scope = [ref.component("cli_tools")]
}

ext.RedisState(ref.component("cli_tools"), "cli_session_state") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "single_owner"
    memory_accounting = "zmalloc_tracked"
    phases = ["disconnected", "connected", "cluster_managing", "streaming"]
    transitions = [
        ael.Transition {
            from = "disconnected"
            to = "connected"
            via = [ref.component("cli_tools").operation("connect_and_auth")]
            condition = "hiredis TCP/Unix connect, optional OpenSSL TLS handshake, AUTH, and SELECT succeeded"
        }
        ael.Transition {
            from = "connected"
            to = "cluster_managing"
            via = [ref.component("cli_tools").operation("run_cluster_manager")]
            condition = "--cluster subcommand opened multi-node clusterManager links"
        }
        ael.Transition {
            from = "connected"
            to = "streaming"
            via = [ref.component("cli_tools").operation("stream_rdb_or_scan")]
            condition = "--rdb, --scan, --stat, or --replica mode entered continuous stream loop"
        }
        ael.Transition {
            from = "cluster_managing"
            to = "disconnected"
            via = [ref.component("cli_tools").operation("run_cluster_manager")]
            condition = "cluster manager finished and freed all node contexts"
        }
        ael.Transition {
            from = "streaming"
            to = "disconnected"
            via = [ref.component("cli_tools").operation("stream_rdb_or_scan")]
            condition = "RDB transfer completed, scan cursor hit 0, or SIGINT stopped loop"
        }
        ael.Transition {
            from = "connected"
            to = "disconnected"
            via = [ref.component("cli_tools").operation("execute_cli_command")]
            condition = "session closed or server disconnected"
        }
    ]
    title = "CLI client connection and operational mode state"
    statement = "Tracks hiredis connection/TLS/auth lifecycle and transitions into interactive, cluster-manager, or streaming diagnostic modes."
    preserves = [ref.invariant("cli_tls_verifies_peer_by_default")]
}

ext.RedisOp(ref.component("cli_tools"), "connect_and_auth") {
    interface = ref.interface("cli_resp_tls_client")
    exec_context = "offline_cli"
    title = "Connect over TCP/Unix/TLS and authenticate CLI session"
    statement = "Parses redis:// or rediss:// URIs via parseRedisUri, establishes a hiredis context with TCP keepalive, negotiates OpenSSL TLS via cliSecureConnection (SSL_VERIFY_PEER by default), authenticates via AUTH/HELLO, and selects the target database."
    reads = [ref.component("cli_tools").state("cli_session_state")]
    writes = [ref.component("cli_tools").state("cli_session_state")]
    effects = ["io", "blocking", "allocates"]
    errors = {
        TlsOrAuthError = "Prints OpenSSL or AUTH error and returns REDIS_ERR (or exits in non-interactive/URI error paths) without executing commands."
    }
    preserves = [ref.invariant("cli_tls_verifies_peer_by_default"), ref.invariant("cli_binaries_isolated_from_server_h")]
}

ext.RedisOp(ref.component("cli_tools"), "execute_cli_command") {
    interface = ref.interface("cli_resp_tls_client")
    exec_context = "offline_cli"
    title = "Dispatch interactive or scripted RESP commands with cluster redirect and history redaction"
    statement = "Sends commands through hiredis, automatically follows -MOVED/-ASK redirects in cluster mode (-c), formats standard/raw/CSV/JSON/push replies, and filters sensitive commands via isSensitiveCommand before saving linenoise history."
    reads = [ref.component("cli_tools").state("cli_session_state")]
    writes = [ref.component("cli_tools").state("cli_session_state")]
    effects = ["io", "blocking", "allocates"]
    preserves = [ref.invariant("cli_sensitive_commands_redacted_from_history")]
}

ext.RedisOp(ref.component("cli_tools"), "run_cluster_manager") {
    interface = ref.interface("cli_resp_tls_client")
    exec_context = "offline_cli"
    title = "Execute --cluster create, check, fix, reshard, rebalance, and backup workflows"
    statement = "Connects to all cluster nodes over hiredis RESP, computes CRC16 slots via standalone crc16_slottable.h, checks/repairs open or uncovered slots, and migrates keys in pipelined batches without linking server cluster code."
    reads = [ref.component("cli_tools").state("cli_session_state")]
    writes = [ref.component("cli_tools").state("cli_session_state")]
    effects = ["io", "blocking", "allocates"]
    preserves = [ref.invariant("cli_binaries_isolated_from_server_h")]
}

ext.RedisOp(ref.component("cli_tools"), "stream_rdb_or_scan") {
    interface = ref.interface("cli_resp_tls_client")
    exec_context = "offline_cli"
    title = "Run --rdb transfer, --scan iteration, and --stat live telemetry"
    statement = "Downloads full RDB snapshots via SYNC (supporting both length-prefixed and $EOF:<40-hex> diskless transfers) to file or stdout, iterates keyspaces via cursor-based SCAN, or polls periodic INFO stats."
    reads = [ref.component("cli_tools").state("cli_session_state")]
    writes = [ref.component("cli_tools").state("cli_session_state")]
    effects = ["io", "blocking"]
}

ext.RedisOp(ref.component("cli_tools"), "run_benchmark_suite") {
    interface = ref.interface("cli_resp_tls_client")
    exec_context = "offline_cli"
    title = "Drive event-loop and multi-threaded pipelined benchmarks with HdrHistogram reporting"
    statement = "Runs ae-driven pipelined client connections across single or multiple pthreads (--threads), optionally discovers cluster slot topology via CLUSTER NODES (--cluster), and reports throughput and HdrHistogram latency percentiles."
    calls = [
        ref.component("ae").operation("manage_file_events")
        ref.component("ae").operation("process_events")
    ]
    effects = ["io", "blocking", "allocates"]
    preserves = [ref.invariant("cli_binaries_isolated_from_server_h")]
}

ael.Flow("cli_cluster_reshard_flow") {
    mode = "pipeline"
    trigger = ref.component("cli_tools").operation("connect_and_auth")
    title = "Standalone redis-cli --cluster orchestration flow"
    statement = "Authenticates over RESP/TLS, loads cluster topology from seed nodes, and orchestrates slot migrations or repairs purely via RESP commands."
    steps = [
        ael.Step(ref.component("cli_tools").operation("connect_and_auth")) {
            action = "Connect and authenticate to seed node over TCP/Unix or verified OpenSSL TLS."
        }
        ael.Step(ref.component("cli_tools").operation("run_cluster_manager")) {
            action = "Discover cluster nodes, validate slot coverage, and execute SETSLOT/MIGRATE batches."
        }
    ]
    preserves = [ref.invariant("cli_binaries_isolated_from_server_h"), ref.invariant("cli_tls_verifies_peer_by_default")]
}

ael.Decision("cli_hiredis_sds_isolation") {
    title = "Link hiredis sdscompat.h and standalone crc16_slottable.h in CLI tools"
    statement = "redis-cli, redis-benchmark, and cli_common include hiredis's sds.h via sdscompat.h and embed crc16_slottable.h instead of linking server sds.o or cluster.o."
    rationale = "Avoids duplicate sds symbol collisions with hiredis and preserves strict build isolation from server.h across standalone client binaries."
    motivated_by = [ref.requirement("standalone_cli_and_benchmark_tools"), ref.invariant("cli_binaries_isolated_from_server_h")]
    governs = [ref.component("cli_tools"), ref.component("cli_tools").operation("run_cluster_manager")]
    rejected_alternatives = {
        link_server_objects_into_cli = "Linking server sds.o or cluster.o pulls in global server.h state and collides with hiredis sds symbols."
    }
}

impl.Bind(ref.component("cli_tools")) {
    owns = [
        impl.glob("src/redis-cli.c")
        impl.glob("src/redis-benchmark.c")
        impl.glob("src/cli_common.*")
        impl.glob("src/help.h")
        impl.glob("src/crc16_slottable.h")
    ]
}

impl.Bind(ref.interface("cli_resp_tls_client")) {
    code = [impl.symbol("parseRedisUri", file = "src/cli_common.c")]
}

impl.Bind(ref.component("cli_tools").operation("connect_and_auth")) {
    code = [
        impl.symbol("cliConnect", file = "src/redis-cli.c")
        impl.symbol("cliSecureConnection", file = "src/cli_common.c")
    ]
    verified_by = [
        impl.file("tests/integration/redis-cli.tcl", purpose = "Tests redis-cli URI parsing, AUTH, REDISCLI_AUTH, and connection handling.")
        impl.file("tests/unit/tls.tcl", purpose = "Tests OpenSSL TLS client verification and --tls/--insecure options.")
    ]
}

impl.Bind(ref.component("cli_tools").operation("execute_cli_command")) {
    code = [
        impl.symbol("cliSendCommand", file = "src/redis-cli.c")
        impl.symbol("isSensitiveCommand", file = "src/redis-cli.c")
    ]
    verified_by = [impl.file("tests/integration/redis-cli.tcl", purpose = "Tests interactive/non-interactive execution, output formats, cluster redirects, and history redaction.")]
}

impl.Bind(ref.component("cli_tools").operation("run_cluster_manager")) {
    code = [impl.symbol("clusterManagerMode", file = "src/redis-cli.c")]
    verified_by = [impl.file("tests/integration/redis-cli.tcl", purpose = "Exercises redis-cli --cluster management workflows.")]
}

impl.Bind(ref.component("cli_tools").operation("stream_rdb_or_scan")) {
    code = [
        impl.symbol("getRDB", file = "src/redis-cli.c")
        impl.symbol("scanMode", file = "src/redis-cli.c")
        impl.symbol("statMode", file = "src/redis-cli.c")
    ]
    verified_by = [impl.file("tests/integration/redis-cli.tcl", purpose = "Tests --rdb snapshot transfer, --scan iteration, and --stat output modes.")]
}

impl.Bind(ref.component("cli_tools").operation("run_benchmark_suite")) {
    code = [
        impl.symbol("benchmark", file = "src/redis-benchmark.c")
        impl.symbol("startBenchmarkThreads", file = "src/redis-benchmark.c")
    ]
    verified_by = [impl.file("tests/integration/redis-benchmark.tcl", purpose = "Tests single-threaded, multi-threaded, TLS, and cluster redis-benchmark execution.")]
}

impl.Bind(ref.invariant("cli_binaries_isolated_from_server_h")) {
    verified_by = [
        impl.file("tests/integration/redis-cli.tcl", purpose = "Verifies standalone redis-cli binary end-to-end.")
        impl.file("tests/integration/redis-benchmark.tcl", purpose = "Verifies standalone redis-benchmark binary end-to-end.")
    ]
}

impl.Bind(ref.invariant("cli_tls_verifies_peer_by_default")) {
    verified_by = [
        impl.file("tests/unit/tls.tcl", purpose = "Verifies TLS peer certificate verification and error handling on CLI/client connections.")
        impl.file("tests/integration/redis-cli.tcl", purpose = "Exercises rediss:// and --tls CLI connections.")
    ]
}

impl.Bind(ref.invariant("cli_sensitive_commands_redacted_from_history")) {
    verified_by = [impl.file("tests/integration/redis-cli.tcl", purpose = "Tests sensitive command redaction from interactive CLI history.")]
}
